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


/// Named display configurations for instance hardware settings.
public struct ResolutionPreset: Sendable {
    public let name: String
    public let width: Int
    public let height: Int
    public let dpi: Int

    public var label: String { "\(name) (\(width)x\(height) @ \(dpi))" }

    public init(name: String, width: Int, height: Int, dpi: Int) {
        self.name = name
        self.width = width
        self.height = height
        self.dpi = dpi
    }

    public static let all: [ResolutionPreset] = [
        ResolutionPreset(name: "720p", width: 720, height: 1600, dpi: 320),
        ResolutionPreset(name: "1080p", width: 1080, height: 1920, dpi: 440),
        ResolutionPreset(name: "1440p", width: 1440, height: 2560, dpi: 560),
        ResolutionPreset(name: "720p-land", width: 1600, height: 720, dpi: 320),
        ResolutionPreset(name: "1080p-land", width: 1920, height: 1080, dpi: 440),
        ResolutionPreset(name: "1440p-land", width: 2560, height: 1440, dpi: 560),
        // 16:9 landscape with a lower density: larger UI, cheaper guest work.
        ResolutionPreset(name: "720p-land-ld", width: 1280, height: 720, dpi: 240),
        ResolutionPreset(name: "1080p-land-ld", width: 1920, height: 1080, dpi: 320),
        ResolutionPreset(name: "1440p-land-ld", width: 2560, height: 1440, dpi: 420),
    ]

    public static func named(_ value: String) -> ResolutionPreset? {
        let needle = value.lowercased()
        return all.first { preset in
            preset.name.lowercased() == needle ||
            preset.label.lowercased() == needle ||
            preset.label.lowercased().hasPrefix(needle)
        }
    }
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
