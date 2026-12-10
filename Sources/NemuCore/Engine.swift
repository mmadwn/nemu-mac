import Foundation
import Darwin

public enum Engine {
    // MARK: - Ports

    static func portIsFree(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return bound == 0
    }

    static func allocatePort(excluding: Set<Int>) -> Int {
        var port = 5572
        while port < 5700 {
            if !excluding.contains(port), portIsFree(port) { return port }
            port += 2
        }
        return 5572
    }

    // MARK: - Create

    public static func create(
        name: String,
        systemImage: String = "system-images;android-36.1;google_apis_playstore;arm64-v8a",
        device: String = "medium_phone",
        cores: Int = 4,
        memoryMB: Int = 3072,
        width: Int = 720,
        height: Int = 1600,
        dpi: Int = 320
    ) throws -> Instance {
        try NemuPaths.ensure()
        guard let avdmanager = Sdk.avdmanager, let javaHome = Sdk.javaHome else {
            throw NemuError.missingTool("Android SDK cmdline-tools or Java (Android Studio JBR)")
        }

        var imageComponents = systemImage.split(separator: ";").map(String.init)
        if imageComponents.first == "system-images" { imageComponents.removeFirst() }
        let imagePath = imageComponents.joined(separator: "/")
        guard let images = Sdk.systemImages,
              FileManager.default.fileExists(atPath: images.appendingPathComponent(imagePath).path) else {
            throw NemuError.failed("System image not installed: \(systemImage).\nInstall it with sdkmanager first.")
        }

        let existing = InstanceStore.shared.all
        let nextID = (existing.compactMap { Int($0.id) }.max() ?? 0) + 1
        let id = String(nextID)
        let avdName = "nemu_\(id)"

        // Replace leftovers with the same AVD name.
        try? FileManager.default.removeItem(at: NemuPaths.avdRoot.appendingPathComponent("\(avdName).avd"))
        try? FileManager.default.removeItem(at: NemuPaths.avdRoot.appendingPathComponent("\(avdName).ini"))
        _ = try? Shell.run(avdmanager, ["delete", "avd", "-n", avdName], env: ["JAVA_HOME": javaHome.path])

        let result = try Shell.run(
            avdmanager,
            ["create", "avd", "-n", avdName, "-k", systemImage, "-d", device, "--force"],
            env: ["JAVA_HOME": javaHome.path],
            input: "no\n"
        )
        let configURL = NemuPaths.avdRoot.appendingPathComponent("\(avdName).avd/config.ini")
        guard FileManager.default.fileExists(atPath: configURL.path) else {
            throw NemuError.failed("avdmanager failed to create \(avdName):\n\(result.combined)")
        }

        // avdmanager (cmdline-tools vs SDK XML v4) writes `target=android-0`, which
        // makes the emulator think the ABI is unknown and silently falls back to TCG.
        // The target string is what enables HVF on Apple Silicon.
        let iniURL = NemuPaths.avdRoot.appendingPathComponent("\(avdName).ini")
        var ini = try ConfigFile(contents: String(contentsOf: iniURL, encoding: .utf8))
        let apiName = systemImage.split(separator: ";").dropFirst().first.map(String.init) ?? "android-36.1"
        ini["target"] = apiName.hasPrefix("android-") ? apiName : "android-" + apiName
        try ini.write(to: iniURL)

        var cfg = try ConfigFile(contents: String(contentsOf: configURL, encoding: .utf8))
        cfg["avd.id"] = avdName
        cfg["avd.name"] = avdName
        cfg["hw.cpu.ncore"] = String(cores)
        cfg["hw.ramSize"] = String(memoryMB)
        cfg["hw.gpu.enabled"] = "yes"
        cfg["hw.gpu.mode"] = "host"
        cfg["hw.keyboard"] = "yes"
        cfg["PlayStore.enabled"] = "true"
        cfg["hw.lcd.width"] = String(width)
        cfg["hw.lcd.height"] = String(height)
        cfg["hw.lcd.density"] = String(dpi)
        cfg["disk.dataPartition.size"] = "8G"
        cfg["fastboot.forceColdBoot"] = "no"
        cfg["fastboot.forceFastBoot"] = "yes"
        cfg.remove { line in
            let key = line.split(separator: "=", maxSplits: 1).first.map(String.init) ?? line
            return key.hasPrefix("skin.") || key == "disk.dataPartition.path"
        }
        try cfg.write(to: configURL)

        let port = allocatePort(excluding: Set(existing.map(\.port)))
        let instance = Instance(
            id: id, name: name, avdName: avdName, port: port,
            cores: cores, memoryMB: memoryMB, width: width, height: height, dpi: dpi,
            systemImage: systemImage, device: device,
            createdAt: Date(), lastPid: 0
        )
        InstanceStore.shared.upsert(instance)
        return instance
    }

    /// Updates hardware settings for a stopped instance. Changes apply on the
    /// next boot; any change invalidates the existing snapshot.
    @discardableResult
    public static func updateSettings(_ instance: Instance, cores: Int? = nil,
                                      memoryMB: Int? = nil, width: Int? = nil,
                                      height: Int? = nil, dpi: Int? = nil) throws -> Instance {
        if instance.isRunning {
            throw NemuError.failed("Stop \(instance.name) before changing hardware settings.")
        }
        if let cores, !(1...16).contains(cores) {
            throw NemuError.failed("Cores must be between 1 and 16.")
        }
        if let memoryMB, !(1024...16384).contains(memoryMB) {
            throw NemuError.failed("Memory must be between 1024 and 16384 MB.")
        }
        if let width, !(320...4096).contains(width) {
            throw NemuError.failed("Width must be between 320 and 4096.")
        }
        if let height, !(320...4096).contains(height) {
            throw NemuError.failed("Height must be between 320 and 4096.")
        }
        if let dpi, !(120...640).contains(dpi) {
            throw NemuError.failed("DPI must be between 120 and 640.")
        }

        var cfg = try ConfigFile(contents: String(contentsOf: instance.configFile, encoding: .utf8))
        var updated = instance
        var changed = false
        if let cores { cfg["hw.cpu.ncore"] = String(cores); updated.cores = cores; changed = true }
        if let memoryMB { cfg["hw.ramSize"] = String(memoryMB); updated.memoryMB = memoryMB; changed = true }
        if let width { cfg["hw.lcd.width"] = String(width); updated.width = width; changed = true }
        if let height { cfg["hw.lcd.height"] = String(height); updated.height = height; changed = true }
        if let dpi { cfg["hw.lcd.density"] = String(dpi); updated.dpi = dpi; changed = true }
        guard changed else { return instance }

        try cfg.write(to: instance.configFile)
        // Hardware changes no longer match the saved device state.
        try? FileManager.default.removeItem(at: instance.avdDir.appendingPathComponent("snapshots"))
        InstanceStore.shared.upsert(updated)
        return updated
    }

    // MARK: - Boot / stop

    @discardableResult
    public static func boot(_ instance: Instance, headless: Bool = true,
                            cold: Bool = false,
                            snapshot: String? = nil) throws -> Int32 {
        // NEMU_ENGINE_BIN lets the app boot with the locally built engine.
        let env = ProcessInfo.processInfo.environment
        let engineURL = env["NEMU_ENGINE_BIN"].map { URL(fileURLWithPath: $0) } ?? Sdk.emulator
        guard let emulator = engineURL else { throw NemuError.missingTool("emulator") }
        if instance.isRunning { throw NemuError.alreadyRunning }

        // The emulator registers with the adb server at launch; without a live
        // server it comes up unreachable (no console port, no adb device).
        if let adb = Sdk.adb {
            _ = try? Shell.run(adb, ["start-server"])
        }

        // A killed instance can leave its AVD lock behind; a live one must keep it.
        if !avdProcessRunning(instance.avdName) {
            for lock in ["multiinstance.lock", "hardware-qemu.ini.lock"] {
                try? FileManager.default.removeItem(at: instance.avdDir.appendingPathComponent(lock))
            }
        }

        var args = [
            "-avd", instance.avdName,
            "-port", String(instance.port),
            "-gpu", "host",
            "-no-boot-anim",
            "-netdelay", "none",
            "-netspeed", "full",
            "-grpc", String(instance.grpcPort),
        ]
        // Snapshots are enabled by default: the guest resumes from the last
        // clean shutdown and saves again on the next stop.
        if ProcessInfo.processInfo.environment["NEMU_NO_SNAPSHOT"] == "1" {
            args.append("-no-snapshot")
        } else if cold {
            // Boot without restoring, but still save a fresh snapshot on exit.
            args.append("-no-snapshot-load")
        } else if let snapshot, !snapshot.isEmpty {
            args.append(contentsOf: ["-snapshot", snapshot])
        }
        if headless { args.append("-no-window") }
        // Audio shares the host device through QEMU's CoreAudio backend; the
        // guest goldfish audio device is enabled by hw.audioOutput/Input.
        if ProcessInfo.processInfo.environment["NEMU_NO_AUDIO"] == "1" { args.append("-no-audio") }

        var childEnv = ProcessInfo.processInfo.environment
        if childEnv["GFXSTREAM_CAPTURE_LAYER"] == nil { childEnv["GFXSTREAM_CAPTURE_LAYER"] = "1" }
        if let sdk = Sdk.root { childEnv["ANDROID_SDK_ROOT"] = sdk.path }
        if let dyld = childEnv["NEMU_ENGINE_DYLD_LIBRARY_PATH"] { childEnv["DYLD_LIBRARY_PATH"] = dyld }
        if childEnv["NEMU_ENGINE_BIN"] != nil, childEnv["ANDROID_EMULATOR_LAUNCHER_DIR"] == nil {
            // Built engine lives at <objs>/qemu/<os>-<arch>/qemu-system-*; the
            // launcher dir is <objs>.
            let objs = emulator.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            childEnv["ANDROID_EMULATOR_LAUNCHER_DIR"] = objs.path
        }

        try NemuPaths.ensure()
        let log = instance.logFile
        let pid = try spawnDetached(executable: emulator, arguments: args,
                                    environment: childEnv, log: log)

        var updated = instance
        updated.lastPid = pid
        InstanceStore.shared.upsert(updated)
        return pid
    }

    /// Spawns the engine in its own session (`POSIX_SPAWN_SETSID`) so closing
    /// the launching terminal cannot deliver SIGHUP to an emulator that is
    /// still running.
    private static func spawnDetached(executable: URL,
                                      arguments: [String],
                                      environment: [String: String],
                                      log: URL) throws -> Int32 {
        var actions: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }

        let logPath = log.path
        let openPath: (UnsafePointer<CChar>) -> Void = { path in
            posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, path,
                                             O_WRONLY | O_CREAT | O_APPEND, 0o644)
            posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, path,
                                             O_WRONLY | O_CREAT | O_APPEND, 0o644)
        }
        logPath.withCString(openPath)

        var attributes: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID))

        let argStrings: [String] = [executable.path] + arguments
        var argv = argStrings.map { strdup($0) }
        defer { argv.forEach { free($0) } }
        var argvPointers: [UnsafeMutablePointer<CChar>?] = argv.map { $0 }
        argvPointers.append(nil)

        let envStrings: [String] = environment.map { "\($0.key)=\($0.value)" }
        var envp = envStrings.map { strdup($0) }
        defer { envp.forEach { free($0) } }
        var envPointers: [UnsafeMutablePointer<CChar>?] = envp.map { $0 }
        envPointers.append(nil)

        var pid: pid_t = 0
        let result = argvPointers.withUnsafeMutableBufferPointer { argvBuffer in
            envPointers.withUnsafeMutableBufferPointer { envBuffer in
                posix_spawn(&pid, executable.path, &actions, &attributes,
                            argvBuffer.baseAddress, envBuffer.baseAddress)
            }
        }
        guard result == 0 else {
            throw NemuError.failed("posix_spawn failed: \(String(cString: strerror(result)))")
        }
        return pid
    }

    /// PID of the actual qemu process for an AVD. The SDK `emulator` wrapper
    /// exits after spawning qemu, so its PID cannot be used for liveness.
    public static func runningEnginePid(_ avdName: String) -> Int32? {
        let result = try? Shell.run(URL(fileURLWithPath: "/usr/bin/pgrep"),
                                    ["-f", "qemu-system-aarch64.*-avd \(avdName)"])
        guard let out = result?.out else { return nil }
        for line in out.split(separator: "\n") {
            if let pid = Int32(line.trimmingCharacters(in: .whitespaces)), pid > 0 {
                return pid
            }
        }
        return nil
    }

    static func avdProcessRunning(_ avdName: String) -> Bool {
        runningEnginePid(avdName) != nil
    }

    @discardableResult
    public static func stop(_ instance: Instance, progress: ((String) -> Void)? = nil,
                            discardState: Bool = false,
                            shouldCancel: (() -> Bool)? = nil) -> Bool {
        let logPath = instance.logFile.path
        let startSize = (try? FileManager.default.attributesOfItem(atPath: logPath)[.size] as? Int) ?? 0
        var logOffset = startSize
        var phase = "stopping"
        func report(_ next: String) {
            guard next != phase else { return }
            phase = next
            progress?(next)
        }
        func scanLog() {
            guard let handle = try? FileHandle(forReadingFrom: instance.logFile) else { return }
            defer { try? handle.close() }
            do {
                try handle.seek(toOffset: UInt64(logOffset))
                guard let data = try handle.readToEnd() else { return }
                logOffset += data.count
                guard let text = String(data: data, encoding: .utf8) else { return }
                if text.contains("Saving with gfxstream") {
                    report("saving snapshot")
                } else if text.contains("Not saving state") || text.contains("Deleting snapshot") {
                    report("snapshot skipped")
                }
            } catch {}
        }

        var pid = instance.lastPid
        if !pidAlive(pid), let live = runningEnginePid(instance.avdName) {
            pid = live
        }
        var forced = false
        var cancelled = false

        if discardState {
            // Deleting the instance: skip the snapshot write it would never
            // load, and kill only after the guest filesystem is flushed.
            report("discarding state")
            if let adb = Adb(serial: instance.serial) {
                _ = try? adb.shell("sync")
            }
            if shouldCancel?() == true {
                report("delete cancelled")
                return true
            }
            if pidAlive(pid) {
                kill(pid, SIGKILL)
                for _ in 0..<40 {
                    if !pidAlive(pid) { break }
                    usleep(250_000)
                }
                forced = true
            }
        } else {
            if let adb = Adb(serial: instance.serial) {
                // Flush the guest filesystem before shutdown so installs
                // survive even if the snapshot save is interrupted.
                _ = try? adb.shell("sync")
                report("flushing disk")
                adb.kill()
            }
            report("waiting for shutdown")
            if pidAlive(pid) {
                // A graceful stop also writes the quick boot snapshot (RAM +
                // disk metadata). Saving can take well over 15 s for a 3-4 GB
                // guest, so give it up to a minute before escalating.
                for _ in 0..<240 {
                    if !pidAlive(pid) { break }
                    if shouldCancel?() == true { cancelled = true; break }
                    scanLog()
                    usleep(250_000)
                }
                if cancelled {
                    report("cancelling")
                    kill(pid, SIGKILL)
                    forced = true
                    for _ in 0..<40 {
                        if !pidAlive(pid) { break }
                        usleep(250_000)
                    }
                } else if pidAlive(pid) {
                    kill(pid, SIGTERM)
                    for _ in 0..<120 {
                        if !pidAlive(pid) { break }
                        if shouldCancel?() == true { cancelled = true; break }
                        scanLog()
                        usleep(250_000)
                    }
                    if cancelled {
                        report("cancelling")
                        kill(pid, SIGKILL)
                        forced = true
                        for _ in 0..<40 {
                            if !pidAlive(pid) { break }
                            usleep(250_000)
                        }
                    } else if pidAlive(pid) {
                        report("forcing shutdown")
                        kill(pid, SIGKILL)
                        forced = true
                    }
                }
            }
        }

        if forced {
            // A snapshot killed mid-write must not be restored next boot.
            try? FileManager.default.removeItem(at: instance.avdDir.appendingPathComponent("snapshots"))
        }
        for lock in ["multiinstance.lock", "hardware-qemu.ini.lock"] {
            try? FileManager.default.removeItem(at: instance.avdDir.appendingPathComponent(lock))
        }
        var updated = instance
        updated.lastPid = 0
        InstanceStore.shared.upsert(updated)
        report("stopped")
        return cancelled
    }

    public struct TrashRecord {
        public let instance: Instance
        public let avdTrash: URL
        public let iniTrash: URL?
    }

    @discardableResult
    public static func delete(_ instance: Instance, progress: ((String) -> Void)? = nil,
                              shouldCancel: (() -> Bool)? = nil) throws -> TrashRecord? {
        let cancelled = stop(instance, progress: progress, discardState: true,
                             shouldCancel: shouldCancel)
        if cancelled || shouldCancel?() == true {
            progress?("delete cancelled")
            return nil
        }
        progress?("moving to Trash")
        let avdTrash = try moveToTrash(instance.avdDir)
        let iniTrash = try? moveToTrash(instance.avdIni)
        try? FileManager.default.removeItem(at: instance.logFile)
        InstanceStore.shared.remove(instance.id)
        progress?("deleted")
        return TrashRecord(instance: instance, avdTrash: avdTrash, iniTrash: iniTrash)
    }

    /// Restores an AVD that `delete` moved to the Trash. Fails without touching
    /// anything when an instance with the same id already exists again.
    @discardableResult
    public static func restore(_ record: TrashRecord, progress: ((String) -> Void)? = nil) throws -> Bool {
        let fm = FileManager.default
        let instance = record.instance
        guard InstanceStore.shared.get(instance.id) == nil,
              !fm.fileExists(atPath: instance.avdDir.path) else { return false }
        progress?("restoring files")
        try fm.moveItem(at: record.avdTrash, to: instance.avdDir)
        if let ini = record.iniTrash, fm.fileExists(atPath: ini.path),
           !fm.fileExists(atPath: instance.avdIni.path) {
            try? fm.moveItem(at: ini, to: instance.avdIni)
        }
        var restored = instance
        restored.lastPid = 0
        InstanceStore.shared.upsert(restored)
        progress?("restored")
        return true
    }

    /// Deletes only Nemu-owned entries from the Trash (`nemu_<id>.avd`,
    /// `nemu_<id>.ini`, and Finder's duplicate suffixes); anything else stays.
    @discardableResult
    public static func emptyTrash(progress: ((String) -> Void)? = nil) throws -> Int {
        let fm = FileManager.default
        let trash = fm.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")
        let items = try fm.contentsOfDirectory(atPath: trash.path)
        let pattern = try NSRegularExpression(pattern: "^nemu_[0-9]+\\.(avd|ini)( \\([0-9]+\\))?$")
        var removed = 0
        for item in items {
            let range = NSRange(item.startIndex..., in: item)
            guard pattern.firstMatch(in: item, range: range) != nil else { continue }
            progress?("removing \(item)")
            if (try? fm.removeItem(at: trash.appendingPathComponent(item))) != nil {
                removed += 1
            }
        }
        progress?("emptied \(removed) items")
        return removed
    }

    private static func moveToTrash(_ url: URL) throws -> URL {
        let fm = FileManager.default
        let trash = fm.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")
        try fm.createDirectory(at: trash, withIntermediateDirectories: true)
        var dest = trash.appendingPathComponent(url.lastPathComponent)
        var n = 2
        while fm.fileExists(atPath: dest.path) {
            dest = trash.appendingPathComponent("\(url.lastPathComponent) (\(n))")
            n += 1
        }
        try fm.moveItem(at: url, to: dest)
        return dest
    }

    private static func validateSnapshotName(_ raw: String) throws -> String {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.range(of: "^[A-Za-z0-9_.-]+$", options: .regularExpression) != nil else {
            throw NSError(domain: "Nemu", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Snapshot name may only contain letters, digits, dot, dash and underscore"])
        }
        return name
    }

    /// Runs one command through the emulator console and returns its output.
    private static func consoleCommand(_ instance: Instance, _ command: String) throws -> String {
        let tokenURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".emulator_console_auth_token")
        guard let token = try? String(contentsOf: tokenURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else {
            throw NSError(domain: "Nemu", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "Emulator console auth token not found"])
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        process.arguments = ["-w", "300", "127.0.0.1", String(instance.port)]
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = Pipe()
        try process.run()
        input.fileHandleForWriting.write(
            "auth \(token)\r\n\(command)\r\nquit\r\n".data(using: .utf8)!)
        try? input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// Saves the running guest to a named snapshot through the emulator console.
    public static func saveSnapshot(_ instance: Instance, name raw: String,
                                    progress: ((String) -> Void)? = nil) throws {
        let name = try validateSnapshotName(raw)
        progress?("saving snapshot")
        let text = try consoleCommand(instance, "avd snapshot save \(name)")
        guard text.contains("OK"), !text.contains("KO") else {
            throw NSError(domain: "Nemu", code: 4, userInfo: [
                NSLocalizedDescriptionKey: text.isEmpty ? "No response from the emulator console" : text])
        }
        progress?("saved snapshot \(name)")
    }

    /// Deletes a stored snapshot through the emulator console.
    public static func deleteSnapshot(_ instance: Instance, name raw: String,
                                      progress: ((String) -> Void)? = nil) throws {
        let name = try validateSnapshotName(raw)
        guard Engine.refresh(instance).isRunning else {
            throw NSError(domain: "Nemu", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "Boot the instance first: snapshots are deleted through the emulator console"])
        }
        progress?("deleting snapshot")
        let text = try consoleCommand(instance, "avd snapshot del \(name)")
        guard text.contains("OK"), !text.contains("KO") else {
            throw NSError(domain: "Nemu", code: 6, userInfo: [
                NSLocalizedDescriptionKey: text.isEmpty ? "No response from the emulator console" : text])
        }
        progress?("deleted snapshot \(name)")
    }

    public struct SnapshotInfo {
        public let name: String
        public let bytes: UInt64
        public let modified: Date?

        public var sizeLabel: String {
            let gb = Double(bytes) / 1_000_000_000
            if gb >= 1 { return String(format: "%.1f GB", gb) }
            return String(format: "%.0f MB", Double(bytes) / 1_000_000)
        }

        public var label: String {
            guard let modified else { return name + " — " + sizeLabel }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd HH:mm"
            return name + " — " + sizeLabel + " · " + formatter.string(from: modified)
        }
    }

    public static func snapshotInfos(_ instance: Instance) -> [SnapshotInfo] {
        let dir = instance.avdDir.appendingPathComponent("snapshots")
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        var infos: [SnapshotInfo] = []
        for name in names {
            let path = dir.appendingPathComponent(name).path
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { continue }
            let attrs = try? fm.attributesOfItem(atPath: path)
            var bytes: UInt64 = 0
            var newest: Date?
            if let enumerator = fm.enumerator(atPath: path) {
                while let item = enumerator.nextObject() as? String {
                    let full = (path as NSString).appendingPathComponent(item)
                    guard let fileAttrs = try? fm.attributesOfItem(atPath: full) else { continue }
                    if let size = fileAttrs[.size] as? NSNumber {
                        bytes += size.uint64Value
                    }
                    if let date = fileAttrs[.modificationDate] as? Date,
                       newest == nil || date > newest! {
                        newest = date
                    }
                }
            }
            infos.append(SnapshotInfo(name: name, bytes: bytes,
                                      modified: newest ?? (attrs?[.modificationDate] as? Date)))
        }
        return infos.sorted { $0.name < $1.name }
    }

    public static func snapshotNames(_ instance: Instance) -> [String] {
        snapshotInfos(instance).map { $0.name }
    }

    @discardableResult
    public static func rename(_ instance: Instance, to raw: String) throws -> Instance {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            throw NSError(domain: "Nemu", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Name cannot be empty"])
        }
        var updated = instance
        updated.name = name
        InstanceStore.shared.upsert(updated)
        return updated
    }

    // MARK: - Convenience

    public static func adb(_ instance: Instance) -> Adb? { Adb(serial: instance.serial) }

    public static func refresh(_ instance: Instance) -> Instance {
        var copy = instance
        if !pidAlive(copy.lastPid) {
            copy.lastPid = runningEnginePid(instance.avdName) ?? 0
        }
        return copy
    }
}
