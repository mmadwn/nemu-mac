import Foundation

public struct Adb {
    public let exe: URL
    public let serial: String

    public init?(serial: String) {
        guard let exe = Sdk.adb else { return nil }
        self.exe = exe
        self.serial = serial
    }

    private func base(_ args: [String]) -> [String] { ["-s", serial] + args }

    public func run(_ args: [String]) throws -> CommandResult {
        try Shell.run(exe, base(args))
    }

    public func shell(_ command: String) throws -> String {
        try run(["shell", command]).out
    }

    public func shellData(_ command: String) throws -> Data {
        try Shell.data(exe, base(["exec-out", command]))
    }

    public func isBooted() -> Bool {
        guard let r = try? run(["shell", "getprop", "sys.boot_completed"]) else { return false }
        return r.out.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
    }

    public func waitForBoot(timeout: TimeInterval = 180) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if isBooted() { return true }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        return isBooted()
    }

    public func waitForBootBlocking(timeout: TimeInterval = 180) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if isBooted() { return true }
            Thread.sleep(forTimeInterval: 1)
        }
        return isBooted()
    }

    public func screenshotPNG() throws -> Data {
        try shellData("screencap -p")
    }

    public func install(apk: URL) throws -> CommandResult {
        try run(["install", "-r", apk.path])
    }

    public func thirdPartyPackages() throws -> [String] {
        let out = try shell("pm list packages -3")
        return out.split(separator: "\n")
            .map { $0.replacingOccurrences(of: "package:", with: "") }
            .filter { !$0.isEmpty }
            .sorted()
    }

    public func launch(package: String) throws -> CommandResult {
        try run(["shell", "monkey", "-p", package, "-c", "android.intent.category.LAUNCHER", "1"])
    }

    public func kill() {
        _ = try? run(["emu", "kill"])
    }

    public func tap(x: Int, y: Int) throws {
        _ = try shell("input tap \(x) \(y)")
    }

    public func text(_ value: String) throws {
        let escaped = value.replacingOccurrences(of: " ", with: "%s")
        _ = try shell("input text \(escaped)")
    }
}
