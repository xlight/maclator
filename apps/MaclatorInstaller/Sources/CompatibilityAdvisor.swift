// CompatibilityAdvisor — read-only compatibility plan used by --compat-plan.
//
// Mirrors the electron-repack strategy matrix without requiring python3: the
// arch/identity comes from installer-tool.sh, Electron/minOS are read from the
// bundle itself (grep on the framework version string; Mach-O load commands
// for the minimum macOS version), and the host version comes from Foundation.
import Foundation

enum CompatibilityAdvisor {
    struct Plan {
        var architecture: String
        var electronVersion: String?
        var minimumMacOS: String?
        var hostMacOS: String
        var runtimeAvailable: Bool
        var strategy: String
        var reason: String
    }

    static func run(path: String) -> Int32 {
        let app = URL(fileURLWithPath: path, isDirectory: true)
        guard FileManager.default.fileExists(atPath: app.path) else {
            FileHandle.standardError.write(Data("error: app not found: \(path)\n".utf8))
            return 2
        }
        let plan = makePlan(app: app)
        let payload: [String: Any] = [
            "source_app": app.path,
            "bundle_id": bundleID(app) ?? NSNull(),
            "architecture": plan.architecture,
            "electron_version": plan.electronVersion ?? NSNull(),
            "minimum_macos": plan.minimumMacOS ?? NSNull(),
            "host_macos": plan.hostMacOS,
            "runtime_available": plan.runtimeAvailable,
            "python3_available": python3Available(),
            "strategy": plan.strategy,
            "reason": plan.reason,
        ]
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data()
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
        return 0
    }

    static func makePlan(app: URL) -> Plan {
        let host = hostVersion()
        let arch = architecture(app: app)
        let electron = electronVersion(app: app)
        let minOS = minimumMacOS(app: app)
        let runtime = runtimeAvailable()
        let matrix = strategy(arch: arch, electron: electron, minimum: minOS, host: host, runtime: runtime)
        return Plan(architecture: arch, electronVersion: electron, minimumMacOS: minOS,
                    hostMacOS: host, runtimeAvailable: runtime,
                    strategy: matrix.0, reason: matrix.1)
    }

    static func strategy(arch: String, electron: String?, minimum: String?, host: String?, runtime: Bool) -> (String, String) {
        let maclatorMin = "10.12"
        if arch == "arm64-only" {
            if let h = versionTuple(host), let m = versionTuple(maclatorMin), versionLE(m, h) {
                return ("maclator", "arm64_only_maclator_supported")
            }
            return ("refuse", "maclator_unavailable_on_host")
        }
        if arch == "universal" { return ("native", "universal_has_x86_64") }
        if arch == "x86_64-only" {
            guard let minV = versionTuple(minimum), let hostV = versionTuple(host) else {
                return ("refuse", "minimum_or_host_unknown")
            }
            if versionLE(minV, hostV) { return ("refuse", "x86_64_runs_natively_no_install_needed") }
            if electron != nil && runtime { return ("repack", "older_macos_electron_downgrade") }
            if electron == nil { return ("refuse", "not_electron_cannot_downgrade") }
            return ("refuse", "runtime_unavailable")
        }
        return ("refuse", "unknown_architecture")
    }

    static func architecture(app: URL) -> String {
        let tool = InstallerTool.bundled()
        if let fields = try? tool.run("arch", app.path), let arch = fields["arch"] { return arch }
        return "unknown"
    }

    static func electronVersion(app: URL) -> String? {
        let framework = app.appendingPathComponent("Contents/Frameworks/Electron Framework.framework/Versions/A/Electron Framework")
        guard FileManager.default.fileExists(atPath: framework.path) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/grep")
        process.arguments = ["-a", "-m1", "-oE", "Electron/[0-9]+\\.[0-9]+\\.[0-9]+", framework.path]
        let pipe = Pipe(); process.standardOutput = pipe; process.standardError = Pipe()
        do { try process.run() } catch { return nil }
        process.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let firstLine = out.split(separator: "\n").first.map(String.init) ?? ""
        let value = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.hasPrefix("Electron/") else { return nil }
        return String(value.dropFirst("Electron/".count))
    }

    static func bundleID(_ app: URL) -> String? {
        let plist = app.appendingPathComponent("Contents/Info.plist")
        return (NSDictionary(contentsOfFile: plist.path)?["CFBundleIdentifier"] as? String)
    }

    static func minimumMacOS(app: URL) -> String? {
        let plist = app.appendingPathComponent("Contents/Info.plist")
        if let value = NSDictionary(contentsOfFile: plist.path)?["LSMinimumSystemVersion"] as? String {
            return value == "" ? nil : value
        }
        return nil
    }

    static func hostVersion() -> String {
        let env = ProcessInfo.processInfo.environment
        if let fake = env["MACLATOR_COMPAT_FAKE_HOST"], !fake.isEmpty {
            return fake
        }
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    static func python3Available() -> Bool {
        for candidate in ["/usr/bin/python3", "/usr/local/bin/python3", "/opt/homebrew/bin/python3"] {
            if FileManager.default.isExecutableFile(atPath: candidate) { return true }
        }
        return false
    }

    static func runtimeAvailable() -> Bool {
        let env = ProcessInfo.processInfo.environment
        if let explicit = env["E43_RUNTIME"], !explicit.isEmpty {
            if FileManager.default.fileExists(atPath: explicit) { return true }
        }
        if let explicit = env["MACLATOR_REPACK_RUNTIME_DIR"], !explicit.isEmpty {
            let root = URL(fileURLWithPath: explicit)
            return FileManager.default.fileExists(atPath: root.appendingPathComponent("43.9.1/Electron.app").path)
                || FileManager.default.fileExists(atPath: root.appendingPathComponent("Electron.app").path)
        }
        let home = env["HOME"] ?? NSHomeDirectory()
        let candidate = URL(fileURLWithPath: home).appendingPathComponent(".maclator/repack-runtimes/43.9.1/Electron.app")
        return FileManager.default.fileExists(atPath: candidate.path)
    }

    static func versionLE(_ a: [Int], _ b: [Int]) -> Bool {
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x < y { return true }
            if x > y { return false }
        }
        return true
    }

    static func versionTuple(_ value: String?) -> [Int]? {
        guard let value else { return nil }
        let parts = value.split(separator: ".").prefix(3).compactMap { Int($0) }
        guard !parts.isEmpty else { return nil }
        var result = Array(parts)
        while result.count < 3 { result.append(0) }
        return result
    }
}
