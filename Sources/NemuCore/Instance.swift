import Foundation

public struct Instance: Codable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var avdName: String
    public var port: Int
    public var cores: Int
    public var memoryMB: Int
    public var width: Int
    public var height: Int
    public var dpi: Int
    public var systemImage: String
    public var device: String
    public var createdAt: Date
    public var lastPid: Int32

    public var serial: String { "emulator-\(port)" }
    public var grpcPort: Int { port + 1000 }
    public var isRunning: Bool { pidAlive(lastPid) }
    public var avdDir: URL { NemuPaths.avdRoot.appendingPathComponent("\(avdName).avd") }
    public var avdIni: URL { NemuPaths.avdRoot.appendingPathComponent("\(avdName).ini") }
    public var configFile: URL { avdDir.appendingPathComponent("config.ini") }
    public var logFile: URL { NemuPaths.logFile(avdName) }
}

public final class InstanceStore {
    public static let shared = InstanceStore()
    private let lock = NSLock()
    private var items: [Instance] = []

    private init() { load() }

    public var all: [Instance] {
        lock.lock(); defer { lock.unlock() }
        return items.sorted { $0.createdAt < $1.createdAt }
    }

    public func get(_ id: String) -> Instance? {
        lock.lock(); defer { lock.unlock() }
        return items.first { $0.id == id || $0.name == id }
    }

    public func upsert(_ instance: Instance) {
        lock.lock(); defer { lock.unlock() }
        if let idx = items.firstIndex(where: { $0.id == instance.id }) {
            items[idx] = instance
        } else {
            items.append(instance)
        }
        persistLocked()
    }

    public func remove(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        items.removeAll { $0.id == id }
        persistLocked()
    }

    private func load() {
        guard let data = try? Data(contentsOf: NemuPaths.instances) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode([Instance].self, from: data) else { return }
        items = decoded
    }

    private func persistLocked() {
        try? NemuPaths.ensure()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(items) {
            try? data.write(to: NemuPaths.instances, options: .atomic)
        }
    }
}
