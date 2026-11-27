# Third-party notices

MosaicoCam's own code depends on one bundled library: Xiph's RNNoise (BSD-3-Clause,
`App/Audio/RNNoise`, text below), the light engine of the microphone's noise removal.

**DeepFilterNet 3** (optional, the microphone's main noise removal):
https://github.com/Rikorose/DeepFilterNet, release v0.5.6, © 2021 Hendrik Schröter,
dual-licensed MIT or Apache-2.0. `scripts/build_deepfilternet.sh` builds `libdeepfilter.dylib`
from libDF's C API and copies the pretrained model `models/DeepFilterNet3_onnx.tar.gz`
(SHA-256 pinned), from the same repository under the same licences, with the licence texts
(`Models/DeepFilterNet/LICENSE-MIT`, `LICENSE-APACHE`). Neither is committed. The dylib also
includes Rust crates (tract, ndarray, rustfft and realfft, prost, flate2 and miniz_oxide, tar,
rust-ini and others) under MIT and/or Apache-2.0. The repository doesn't name the model's
training data; its papers describe public speech and noise sets (the DNS Challenge data), so
check those terms before distributing commercially. Cite: Schröter et al., "DeepFilterNet:
Perceptually Motivated Real-Time Speech Enhancement", INTERSPEECH 2023. The optional super-resolution
models are converted from the projects below by `scripts/convert_models.py`, which
re-implements their small inference graphs. Converted models are not committed; the
script downloads the original weights (pinned by SHA-256).

| Model | Source | Code licence | Weights | Training data |
|---|---|---|---|---|
| Real-ESRGAN `realesr-general-x4v3` (+ `wdn` blend) | https://github.com/xinntao/Real-ESRGAN (release v0.2.5.0) | BSD-3-Clause | No separate terms stated | DF2K + OST (DIV2K is "for academic research only") |
| SPANV2 x4 (NTIRE 2026 ESR, team 22 / XiaomiMM) | https://github.com/Amazingren/NTIRE2026_ESR (`model_zoo/team22_spanv2_c2.pth`) | MIT (challenge repository) | No separate terms stated | DIV2K + LSDIR (research-use datasets) |
| RT4KSR x3 (Zamfir et al., NTIRE 2023 real-time 4K SR) | https://github.com/eduardzamfir/RT4KSR (`code/checkpoints/rt4ksr_x3.pth`) | Apache-2.0 | No separate terms stated | DIV2K / Flickr2K, bicubic |

**Commercial use:** the code licences above are permissive, but none of the authors state
terms for the weights, and the training sets restrict use to research. Treat the converted
models as fine for personal use; for anything you distribute or sell, retrain or fine-tune
on data you are licensed to use, or get the authors' permission.

Apple's VideoToolbox super-resolution (`VTLowLatencySuperResolutionScaler`,
`VTSuperResolutionScaler`) and MetalFX are system frameworks; no model files are shipped.

---

## Real-ESRGAN — BSD 3-Clause License

```
BSD 3-Clause License

Copyright (c) 2021, Xintao Wang
All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright notice, this
   list of conditions and the following disclaimer.

2. Redistributions in binary form must reproduce the above copyright notice,
   this list of conditions and the following disclaimer in the documentation
   and/or other materials provided with the distribution.

3. Neither the name of the copyright holder nor the names of its
   contributors may be used to endorse or promote products derived from
   this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

## NTIRE2026_ESR (SPANV2) — MIT License

```
MIT License

Copyright (c) 2026 BinRen

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## RT4KSR — Apache License 2.0

Full text: https://www.apache.org/licenses/LICENSE-2.0 (copy in the RT4KSR repository).

---

## RNNoise — BSD 3-Clause License

`App/Audio/RNNoise`: https://github.com/xiph/rnnoise, tag `v0.1.1`, unmodified, including its
trained model (`src/rnn_data.c`).

```
Copyright (c) 2017, Mozilla
Copyright (c) 2007-2017, Jean-Marc Valin
Copyright (c) 2005-2017, Xiph.Org Foundation
Copyright (c) 2003-2004, Mark Borgerding

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions
are met:

- Redistributions of source code must retain the above copyright
notice, this list of conditions and the following disclaimer.

- Redistributions in binary form must reproduce the above copyright
notice, this list of conditions and the following disclaimer in the
documentation and/or other materials provided with the distribution.

- Neither the name of the Xiph.Org Foundation nor the names of its
contributors may be used to endorse or promote products derived from
this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
``AS IS'' AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
A PARTICULAR PURPOSE ARE DISCLAIMED.  IN NO EVENT SHALL THE FOUNDATION
OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
(INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```
