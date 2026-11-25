#!/usr/bin/env python3
"""Convert super-resolution networks to Core ML (.mlpackage) for MosaicoCam.

Run through scripts/convert_models.sh, which creates the Python environment and
downloads the weights. Each model is converted with a fixed input size (the
Neural Engine needs static shapes), fp16 weights and activations, image input
(RGB, 0-255) and image output, so the app can feed and read CVPixelBuffers.

The network definitions below are small re-implementations of the original
inference code, kept here so no third-party Python is imported:
  - SRVGGNetCompact (Real-ESRGAN, BSD-3-Clause, (c) 2021 Xintao Wang)
  - SPANV2_ESR (NTIRE 2026 ESR team 22 / XiaomiMM, MIT, (c) 2026 BinRen)
  - RT4KSR (Zamfir et al., Apache-2.0), with re-parameterised blocks
See THIRD_PARTY_NOTICES.md for the licences.

The script also checks every converted model: it downsamples a test photo,
upscales it with PyTorch and with Core ML, and prints PSNR against the
original and against plain bicubic upscaling.
"""

import argparse
import json
import math
import sys
from pathlib import Path

import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F
from PIL import Image

import coremltools as ct

ROOT = Path(__file__).resolve().parent.parent
DOWNLOADS = ROOT / "Models" / "downloads"
OUTPUT = ROOT / "Models"


# --------------------------------------------------------------------------
# Real-ESRGAN SRVGGNetCompact
# --------------------------------------------------------------------------

class SRVGGNetCompact(nn.Module):
    def __init__(self, num_feat=64, num_conv=32, upscale=4):
        super().__init__()
        self.upscale = upscale
        self.body = nn.ModuleList()
        self.body.append(nn.Conv2d(3, num_feat, 3, 1, 1))
        self.body.append(nn.PReLU(num_parameters=num_feat))
        for _ in range(num_conv):
            self.body.append(nn.Conv2d(num_feat, num_feat, 3, 1, 1))
            self.body.append(nn.PReLU(num_parameters=num_feat))
        self.body.append(nn.Conv2d(num_feat, 3 * upscale * upscale, 3, 1, 1))
        self.upsampler = nn.PixelShuffle(upscale)

    def forward(self, x):
        out = x
        for layer in self.body:
            out = layer(out)
        out = self.upsampler(out)
        return out + F.interpolate(x, scale_factor=self.upscale, mode="nearest")


def load_realesrgan(denoise: float):
    """realesr-general-x4v3 blended with its 'wdn' twin, like Real-ESRGAN's --denoise_strength."""
    sharp = torch.load(DOWNLOADS / "realesr-general-x4v3.pth", map_location="cpu", weights_only=True)["params"]
    wdn = torch.load(DOWNLOADS / "realesr-general-wdn-x4v3.pth", map_location="cpu", weights_only=True)["params"]
    convs = [k for k in sharp if k.endswith(".weight") and sharp[k].dim() == 4]
    num_conv = len(convs) - 2
    blended = {k: denoise * sharp[k] + (1 - denoise) * wdn[k] for k in sharp}
    model = SRVGGNetCompact(num_feat=64, num_conv=num_conv, upscale=4)
    model.load_state_dict(blended, strict=True)
    return model.eval(), 4


# --------------------------------------------------------------------------
# SPANV2 (NTIRE 2026 efficient SR winner), pure-PyTorch attention path
# --------------------------------------------------------------------------

class SPABV2(nn.Module):
    def __init__(self, in_c, mid_c=None, out_c=None):
        super().__init__()
        mid_c = mid_c or in_c
        out_c = out_c or in_c
        self.in_c, self.out_c = in_c, out_c
        self.c1 = nn.Module(); self.c1.conv = nn.Conv2d(in_c, mid_c, 3, padding=1, bias=False)
        self.c2 = nn.Module(); self.c2.conv = nn.Conv2d(mid_c, mid_c, 3, padding=1, bias=False)
        self.c3 = nn.Module(); self.c3.conv = nn.Conv2d(mid_c, out_c, 3, padding=1, bias=False)
        if in_c == out_c:
            self.guidance_map_conv = nn.Conv2d(out_c, out_c, 1, bias=True)

    def forward(self, x):
        f1 = F.relu(self.c1.conv(x))
        f2 = F.relu(self.c2.conv(f1))
        f3 = self.c3.conv(f2)
        if self.in_c == self.out_c:
            return (x + f3) * self.guidance_map_conv(f3)
        return F.relu(f3)


class SPANV2(nn.Module):
    def __init__(self, feats=32, upscale=4):
        super().__init__()
        self.block_1 = SPABV2(3, feats, feats)
        self.block_2 = SPABV2(feats)
        self.block_3 = SPABV2(feats)
        self.block_4 = SPABV2(feats)
        self.block_5 = SPABV2(feats)
        self.conv_near = nn.Conv2d(3, 3 * upscale ** 2, 3, padding=1, groups=3, bias=False)
        cat = 3 * upscale ** 2 + feats
        self.depthwise_conv = nn.Conv2d(cat, cat, 3, padding=1, groups=cat, bias=False)
        self.pointwise_conv = nn.Conv2d(cat, 3 * upscale ** 2, 1, bias=False)
        self.depth_to_space = nn.PixelShuffle(upscale)

    def forward(self, x):
        near = self.conv_near(x)
        b = self.block_5(self.block_4(self.block_3(self.block_2(self.block_1(x)))))
        out = self.pointwise_conv(self.depthwise_conv(torch.cat([near, b], dim=1)))
        return self.depth_to_space(out)


def load_spanv2():
    state = torch.load(DOWNLOADS / "team22_spanv2_c2.pth", map_location="cpu", weights_only=True)
    feats = state["block_1.c1.conv.weight"].shape[0]
    model = SPANV2(feats=feats, upscale=4)
    model.load_state_dict(state, strict=True)
    return model.eval(), 4


# --------------------------------------------------------------------------
# RT4KSR (NTIRE 2023 real-time 4K SR), inference graph with folded blocks
# --------------------------------------------------------------------------

class LayerNorm2d(nn.Module):
    def __init__(self, c, eps=1e-6):
        super().__init__()
        self.weight = nn.Parameter(torch.ones(c))
        self.bias = nn.Parameter(torch.zeros(c))
        self.eps = eps

    def forward(self, x):
        mu = x.mean(1, keepdim=True)
        var = (x - mu).pow(2).mean(1, keepdim=True)
        y = (x - mu) / torch.sqrt(var + self.eps)
        return self.weight.view(1, -1, 1, 1) * y + self.bias.view(1, -1, 1, 1)


def fold_resblock(sd, prefix):
    """Folds RT4KSR's ResBlock (1x1 expand -> bias-padded 3x3 + identity -> 1x1 reduce, + input)
    into one 3x3 convolution with zero padding. Exact up to float rounding."""
    w1 = sd[prefix + "expand_conv.weight"][:, :, 0, 0]          # [2C, C]
    b1 = sd[prefix + "expand_conv.bias"]                         # [2C]
    w2 = sd[prefix + "fea_conv.weight"]                          # [2C, 2C, 3, 3]
    b2 = sd[prefix + "fea_conv.bias"]
    w3 = sd[prefix + "reduce_conv.weight"][:, :, 0, 0]           # [C, 2C]
    b3 = sd[prefix + "reduce_conv.bias"]
    k12 = torch.einsum("omhw,mi->oihw", w2, w1)
    bias12 = b2 + torch.einsum("omhw,m->o", w2, b1)
    k12[:, :, 1, 1] += w1
    bias12 = bias12 + b1
    k = torch.einsum("co,oihw->cihw", w3, k12)
    b = w3 @ bias12 + b3
    c = k.shape[0]
    k[torch.arange(c), torch.arange(c), 1, 1] += 1.0
    return k, b


class RT4KSR(nn.Module):
    def __init__(self, sd, upscale):
        super().__init__()
        feats = sd["head.0.weight"].shape[0]
        self.down = nn.PixelUnshuffle(2)
        self.head = nn.Conv2d(12, feats, 3, padding=1)
        self.head.weight.data, self.head.bias.data = sd["head.0.weight"], sd["head.0.bias"]
        self.norms = nn.ModuleList()
        self.convs = nn.ModuleList()
        i = 0
        while f"body.{i}.norm.weight" in sd:
            norm = LayerNorm2d(feats)
            norm.weight.data, norm.bias.data = sd[f"body.{i}.norm.weight"], sd[f"body.{i}.norm.bias"]
            conv = nn.Conv2d(feats, feats, 3, padding=1)
            conv.weight.data, conv.bias.data = fold_resblock(sd, f"body.{i}.conv1.")
            self.norms.append(norm)
            self.convs.append(conv)
            i += 1
        self.tail_norm = LayerNorm2d(feats)
        self.tail_norm.weight.data, self.tail_norm.bias.data = sd["tail.0.weight"], sd["tail.0.bias"]
        self.tail_conv = nn.Conv2d(feats, feats, 3, padding=1)
        self.tail_conv.weight.data, self.tail_conv.bias.data = fold_resblock(sd, "tail.1.")
        self.up_conv = nn.Conv2d(feats, 3 * (2 * upscale) ** 2, 3, padding=1)
        self.up_conv.weight.data, self.up_conv.bias.data = sd["upsample.0.weight"], sd["upsample.0.bias"]
        self.up = nn.PixelShuffle(2 * upscale)

    def forward(self, x):
        f = self.head(self.down(x))
        for norm, conv in zip(self.norms, self.convs):
            f = F.gelu(conv(norm(f)))
        f = self.tail_conv(self.tail_norm(f))
        return self.up(self.up_conv(f))


def load_rt4ksr():
    raw = torch.load(DOWNLOADS / "rt4ksr_x3.pth", map_location="cpu", weights_only=True)["state_dict"]
    sd = {k.removeprefix("module."): v.float() for k, v in raw.items()}
    return RT4KSR(sd, upscale=3).eval(), 3


# --------------------------------------------------------------------------
# Conversion
# --------------------------------------------------------------------------

class ImageIO(nn.Module):
    """Takes RGB in 0..1 (Core ML scales the 0..255 image input), returns RGB in 0..255."""

    def __init__(self, net):
        super().__init__()
        self.net = net

    def forward(self, x):
        return torch.clamp(self.net(x) * 255.0, 0.0, 255.0)


MODELS = {
    # name: (loader, licence, description, default input sizes (w, h))
    "realesrgan-x4v3": (
        "realesrgan",
        "BSD-3-Clause (code). Weights: no separate terms stated by the authors.",
        "Real-ESRGAN realesr-general-x4v3 (SRVGGNetCompact, real-world degradations, denoise blend)",
        [(480, 270), (640, 360), (960, 540)],
    ),
    "spanv2-x4": (
        "spanv2",
        "MIT (NTIRE 2026 ESR repository). Trained on DIV2K/LSDIR (research-only datasets).",
        "SPANV2 x4, NTIRE 2026 efficient SR winner (XiaomiMM), bicubic degradations",
        [(480, 270), (640, 360), (960, 540)],
    ),
    "rt4ksr-x3": (
        "rt4ksr",
        "Apache-2.0. Weights: no separate terms stated. Trained on DIV2K/Flickr2K bicubic.",
        "RT4KSR x3, NTIRE 2023 real-time 4K SR baseline (Zamfir et al.)",
        [(640, 360), (1280, 720)],
    ),
}


def load(kind, denoise):
    if kind == "realesrgan":
        return load_realesrgan(denoise)
    if kind == "spanv2":
        return load_spanv2()
    if kind == "rt4ksr":
        return load_rt4ksr()
    raise ValueError(kind)


def convert(name, size, denoise):
    kind, licence, description, _ = MODELS[name]
    net, scale = load(kind, denoise)
    wrapped = ImageIO(net).eval()
    w, h = size
    example = torch.rand(1, 3, h, w)
    with torch.no_grad():
        traced = torch.jit.trace(wrapped, example)
    mlmodel = ct.convert(
        traced,
        inputs=[ct.ImageType(name="input", shape=(1, 3, h, w), scale=1 / 255.0, color_layout=ct.colorlayout.RGB)],
        outputs=[ct.ImageType(name="output", color_layout=ct.colorlayout.RGB)],
        convert_to="mlprogram",
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=ct.target.macOS15,
    )
    mlmodel.short_description = f"{description}. Input {w}x{h}, output {w * scale}x{h * scale}."
    mlmodel.license = licence
    mlmodel.author = "Converted for MosaicoCam by scripts/convert_models.py"
    mlmodel.user_defined_metadata.update({
        "com.mosaicocam.scale": str(scale),
        "com.mosaicocam.family": name,
        "com.mosaicocam.input": f"{w}x{h}",
        "com.mosaicocam.denoise": str(denoise) if kind == "realesrgan" else "",
    })
    path = OUTPUT / f"{name}-{w}x{h}.mlpackage"
    mlmodel.save(str(path))
    return net, mlmodel, scale, path


def psnr(a, b):
    mse = np.mean((a.astype(np.float64) - b.astype(np.float64)) ** 2)
    return 99.0 if mse == 0 else 10 * math.log10(255.0 ** 2 / mse)


def mosaic(images, width, height):
    """Tiles real photos (never upscaled) into a width x height ground-truth canvas."""
    canvas = Image.new("RGB", (width, height))
    tiles = [Image.open(p).convert("RGB") for p in images]
    x = y = i = 0
    row_h = 0
    while y < height:
        tile = tiles[i % len(tiles)]
        canvas.paste(tile, (x, y))
        row_h = max(row_h, tile.height)
        x += tile.width
        i += 1
        if x >= width:
            x, y, row_h = 0, y + row_h, 0
    return canvas


def check(name, net, mlmodel, scale, size, test_images):
    """Downsample real photos, upscale them, compare with the originals."""
    w, h = size
    hr_w, hr_h = w * scale, h * scale
    hr = mosaic(test_images, hr_w, hr_h)
    lr = hr.resize((w, h), Image.BICUBIC)
    bicubic = np.asarray(lr.resize((hr_w, hr_h), Image.BICUBIC))
    with torch.no_grad():
        t = torch.from_numpy(np.asarray(lr)).permute(2, 0, 1)[None].float() / 255
        torch_out = (ImageIO(net)(t)[0].permute(1, 2, 0).round().byte().numpy())
    coreml_out = np.asarray(mlmodel.predict({"input": lr})["output"].convert("RGB"))
    hr_np = np.asarray(hr)
    result = {
        "model": name,
        "input": f"{w}x{h}",
        "psnr_bicubic_db": round(psnr(bicubic, hr_np), 2),
        "psnr_torch_db": round(psnr(torch_out, hr_np), 2),
        "psnr_coreml_db": round(psnr(coreml_out, hr_np), 2),
        "coreml_vs_torch_db": round(psnr(coreml_out, torch_out), 2),
    }
    print("  check:", json.dumps(result))
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--models", nargs="*", default=list(MODELS), choices=list(MODELS))
    parser.add_argument("--sizes", nargs="*", help="override input sizes, e.g. 640x360 960x540")
    parser.add_argument("--denoise", type=float, default=0.5,
                        help="Real-ESRGAN denoise strength 0..1 (0 = strongest denoise, 1 = sharpest)")
    parser.add_argument("--test-images", type=Path, nargs="*", help="photos used for the accuracy check")
    parser.add_argument("--report", type=Path, default=OUTPUT / "conversion-report.json")
    args = parser.parse_args()

    results = []
    for name in args.models:
        sizes = MODELS[name][3]
        if args.sizes:
            sizes = [tuple(int(v) for v in s.split("x")) for s in args.sizes]
        for size in sizes:
            print(f"Converting {name} at {size[0]}x{size[1]} ...", flush=True)
            net, mlmodel, scale, path = convert(name, size, args.denoise)
            print(f"  saved {path}")
            if args.test_images:
                results.append(check(name, net, mlmodel, scale, size, args.test_images))
    if results:
        args.report.write_text(json.dumps(results, indent=2) + "\n")
        print(f"Wrote {args.report}")


if __name__ == "__main__":
    sys.exit(main())
