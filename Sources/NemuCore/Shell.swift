import Foundation
import Darwin

public struct CommandResult: Sendable {
    public let status: Int32
    public let out: String
    public let err: String
    public var ok: Bool { status == 0 }

    public var combined: String {
        [out, err].filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

public enum NemuError: LocalizedError {
    case tooShort(String)
    case missingTool(String)
    case failed(String)
    case notBooted
    case alreadyRunning

    public var errorDescription: String? {
        switch self {
        case .tooShort(let msg): return msg
        case .missingTool(let tool): return "Missing \(tool). Install Android SDK cmdline-tools / emulator."
        case .failed(let msg): return msg
        case .notBooted: return "Instance is not booted yet."
        case .alreadyRunning: return "Instance is already running."
        }
    }
}

public enum Shell {
    @discardableResult
    public static func run(
        _ exe: URL,
        _ args: [String],
        env: [String: String] = [:],
        input: String? = nil
    ) throws -> CommandResult {
        let p = Process()
        p.executableURL = exe
        p.arguments = args
        if !env.isEmpty {
            p.environment = ProcessInfo.processInfo.environment.merging(env) { _, new in new }
        }
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        if let input {
            let inp = Pipe()
            p.standardInput = inp
            inp.fileHandleForWriting.write(Data(input.utf8))
            try? inp.fileHandleForWriting.close()
        }
        try p.run()
        p.waitUntilExit()
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        return CommandResult(
            status: p.terminationStatus,
            out: String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
            err: String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    public static func data(_ exe: URL, _ args: [String]) throws -> Data {
        let p = Process()
        p.executableURL = exe
        p.arguments = args
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        _ = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return data
    }
}

public func pidAlive(_ pid: Int32) -> Bool {
    guard pid > 0 else { return false }
    // A child that exited but was not reaped stays a zombie and still answers
    // kill(pid, 0); reap it here so stop/boot waits see it as dead at once.
    var status: Int32 = 0
    let reaped = waitpid(pid, &status, WNOHANG)
    if reaped == pid { return false }
    if reaped == 0 { return true }
    return kill(pid, 0) == 0
}
