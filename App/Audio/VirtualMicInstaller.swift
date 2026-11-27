import Foundation

/// Installs the "MosaicoCam Microphone" Core Audio driver that ships inside the app
/// (Contents/PlugIns/MosaicoCamMicrophone.driver) into /Library/Audio/Plug-Ins/HAL.
/// Core Audio only loads drivers from there, so macOS asks for an administrator's password.
enum VirtualMicInstaller {
    static let bundleName = "MosaicoCamMicrophone.driver"
    static let installedURL = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/HAL").appendingPathComponent(bundleName)

    /// Read once: the app's own bundle doesn't change while it runs.
    static let bundledURL: URL? = {
        let url = Bundle.main.builtInPlugInsURL?.appendingPathComponent(bundleName)
        return url.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }()

    static let bundledVersion: String? = bundledURL.flatMap { version(of: $0) }
    /// Reads the installed driver's Info.plist (call when devices change, not from a view body).
    static var installedVersion: String? { version(of: installedURL) }

    private static func version(of url: URL) -> String? {
        let plist = url.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        return info["CFBundleVersion"] as? String
    }

    /// Copies the driver and restarts Core Audio (sound stops for a second; apps keep running).
    /// `remove` uninstalls instead. Calls back on the main queue with an error message or nil.
    static func run(remove: Bool = false, completion: @escaping @Sendable (String?) -> Void) {
        let target = shellQuote(installedURL.path)
        var command = "/bin/rm -rf \(target)"
        if !remove {
            guard let source = bundledURL else {
                completion("This build of MosaicoCam doesn't contain the microphone driver.")
                return
            }
            command += " && /bin/cp -R \(shellQuote(source.path)) \(target) && /usr/sbin/chown -R root:wheel \(target)"
        }
        command += " && /usr/bin/killall coreaudiod"
        let prompt = remove ? "MosaicoCam wants to remove its microphone driver." : "MosaicoCam wants to install its microphone driver."
        let script = "do shell script \(appleScriptQuote(command)) with prompt \(appleScriptQuote(prompt)) with administrator privileges"

        DispatchQueue.global(qos: .userInitiated).async {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            task.arguments = ["-e", script]
            let errors = Pipe()
            task.standardError = errors
            var message: String?
            do {
                try task.run()
                task.waitUntilExit()
                if task.terminationStatus != 0 {
                    let text = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    message = text.contains("-128") ? "Cancelled" : "Couldn't \(remove ? "remove" : "install") the driver: \(text.trimmingCharacters(in: .whitespacesAndNewlines))"
                }
            } catch {
                message = error.localizedDescription
            }
            let result = message
            // Core Audio takes a moment to come back with the new device.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { completion(result) }
        }
    }

    private static func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    private static func appleScriptQuote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}
