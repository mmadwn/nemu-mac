import Foundation

/// Minimal key=value editor for emulator `config.ini` files.
public struct ConfigFile {
    public private(set) var lines: [String]
    public init(contents: String) {
        lines = contents.components(separatedBy: "\n")
    }

    public init(url: URL) throws {
        self.init(contents: try String(contentsOf: url, encoding: .utf8))
    }

    public subscript(key: String) -> String? {
        get {
            for line in lines {
                if let eq = line.firstIndex(of: "=") {
                    if line[line.startIndex..<eq] == key {
                        return String(line[line.index(after: eq)...])
                    }
                }
            }
            return nil
        }
        set {
            guard let value = newValue else { return }
            let entry = "\(key)=\(value)"
            if let idx = lines.firstIndex(where: { $0.hasPrefix(key + "=") }) {
                lines[idx] = entry
            } else {
                if lines.last?.isEmpty == true { lines.insert(entry, at: lines.count - 1) }
                else { lines.append(entry) }
            }
        }
    }

    public func text() -> String { lines.joined(separator: "\n") }

    public mutating func remove(where predicate: (String) -> Bool) {
        lines.removeAll(where: predicate)
    }

    public func write(to url: URL) throws {
        try text().write(to: url, atomically: true, encoding: .utf8)
    }
}
