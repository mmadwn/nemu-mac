import Foundation

public enum Sdk {
    public static var root: URL? {
        let env = ProcessInfo.processInfo.environment
        let candidates = [env["ANDROID_SDK_ROOT"], env["ANDROID_HOME"]]
            .compactMap { $0 }
            .map { URL(fileURLWithPath: $0) }
            + [FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Android/sdk")]
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    public static var emulator: URL? {
        root?.appendingPathComponent("emulator/emulator")
    }

    public static var adb: URL? {
        root?.appendingPathComponent("platform-tools/adb")
    }

    public static var avdmanager: URL? {
        root?.appendingPathComponent("cmdline-tools/latest/bin/avdmanager")
    }

    public static var systemImages: URL? {
        root?.appendingPathComponent("system-images")
    }

    public static var javaHome: URL? {
        let env = ProcessInfo.processInfo.environment
        var candidates: [URL] = []
        if let jh = env["JAVA_HOME"] { candidates.append(URL(fileURLWithPath: jh)) }
        candidates.append(URL(fileURLWithPath: "/Applications/Android Studio.app/Contents/jbr/Contents/Home"))
        candidates.append(URL(fileURLWithPath: "/opt/homebrew/opt/openjdk/bin/.."))
        if let path = env["PATH"] {
            for dir in path.split(separator: ":") {
                let bin = URL(fileURLWithPath: String(dir)).appendingPathComponent("java")
                candidates.append(bin)
            }
        }
        for c in candidates {
            let java = c.lastPathComponent == "java" ? c : c.appendingPathComponent("bin/java")
            if FileManager.default.isExecutableFile(atPath: java.path) {
                return java.lastPathComponent == "java" ? java.deletingLastPathComponent().deletingLastPathComponent() : c
            }
        }
        return nil
    }

    public static var isReady: Bool {
        emulator != nil && adb != nil && avdmanager != nil
    }
}

public enum NemuPaths {
    public static let support: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Nemu")
    public static let logs: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Nemu")
    public static var instances: URL { support.appendingPathComponent("instances.json") }
    public static var keymaps: URL { support.appendingPathComponent("keymaps") }
    public static var avdRoot: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".android/avd") }

    public static func ensure() throws {
        for dir in [support, logs, keymaps] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    public static func logFile(_ avd: String) -> URL {
        logs.appendingPathComponent("\(avd).log")
    }

    public static func keymapFile(_ avd: String) -> URL {
        keymaps.appendingPathComponent("\(avd).json")
    }
}
