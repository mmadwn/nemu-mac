import Foundation
import NemuCore

let store = InstanceStore.shared

func find(_ needle: String) -> Instance? {
    guard let inst = store.get(needle) else {
        FileHandle.standardError.write(Data("No instance named \(needle)\n".utf8))
        return nil
    }
    return inst
}

func printUsage() {
    print("""
    nemuctl — Android emulator instance manager

      nemuctl list
      nemuctl create <name> [--cores N] [--ram MB] [--width W] [--height H] [--dpi D]
      nemuctl config <name> [--cores N] [--ram MB] [--width W] [--height H] [--dpi D]
                         [--preset 720p|1080p|1440p]
      nemuctl presets
      nemuctl boot <name> [--windowed] [--cold] [--snapshot NAME] [--wait]
      nemuctl stop <name>
      nemuctl delete <name>
      nemuctl rename <name> <new name>
      nemuctl status <name>
      nemuctl snapshots <name>
      nemuctl snapshot-save <name> <snapshot>
      nemuctl snapshot-delete <name> <snapshot>
      nemuctl shot <name> <out.png>
      nemuctl install <name> <app.apk>
      nemuctl apps <name>
      nemuctl launch <name> <package>
    """)
}

var args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else { printUsage(); exit(1) }
args.removeFirst()

func option(_ name: String) -> String? {
    guard let idx = args.firstIndex(of: name), idx + 1 < args.count else { return nil }
    return args[idx + 1]
}

switch command {
case "list":
    if store.all.isEmpty { print("no instances") }
    for inst in store.all {
        let state = inst.isRunning ? "running" : "stopped"
        print("\(inst.id)\t\(inst.name)\t\(inst.avdName)\t\(inst.width)x\(inst.height)\t\(inst.cores)c/\(inst.memoryMB)MB\t\(state)\tport \(inst.port)")
    }

case "create":
    guard let name = args.first, !name.hasPrefix("--") else { printUsage(); exit(1) }
    do {
        let inst = try Engine.create(
            name: name,
            cores: Int(option("--cores") ?? "4") ?? 4,
            memoryMB: Int(option("--ram") ?? "4096") ?? 4096,
            width: Int(option("--width") ?? "720") ?? 720,
            height: Int(option("--height") ?? "1600") ?? 1600,
            dpi: Int(option("--dpi") ?? "320") ?? 320
        )
        print("created \(inst.id) \(inst.name) (\(inst.avdName)), port \(inst.port)")
    } catch {
        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
        exit(1)
    }

case "presets":
    for preset in ResolutionPreset.all {
        print("\(preset.name)\t\(preset.label)")
    }

case "config":
    guard let inst = find(args[0]) else { exit(1) }
    var preset: ResolutionPreset?
    if let wanted = option("--preset") {
        guard let found = ResolutionPreset.named(wanted) else {
            FileHandle.standardError.write(Data("Unknown preset \(wanted). Use nemuctl presets.\n".utf8))
            exit(1)
        }
        preset = found
    }
    do {
        let updated = try Engine.updateSettings(
            inst,
            cores: option("--cores").flatMap { Int($0) },
            memoryMB: option("--ram").flatMap { Int($0) },
            width: option("--width").flatMap { Int($0) } ?? preset?.width,
            height: option("--height").flatMap { Int($0) } ?? preset?.height,
            dpi: option("--dpi").flatMap { Int($0) } ?? preset?.dpi)
        print("\(updated.name): \(updated.cores)c/\(updated.memoryMB)MB \(updated.width)x\(updated.height)@\(updated.dpi)")
    } catch {
        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
        exit(1)
    }

case "boot":
    guard let inst = find(args[0]) else { exit(1) }
    do {
        let pid = try Engine.boot(inst, headless: !args.contains("--windowed"),
                                  cold: args.contains("--cold"),
                                  snapshot: option("--snapshot"))
        print("booted pid \(pid) on \(inst.serial)")
        if args.contains("--wait"), let adb = Engine.adb(inst) {
            print(adb.waitForBootBlocking() ? "ready" : "timeout")
        }
    } catch {
        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
        exit(1)
    }

case "stop":
    guard let inst = find(args[0]) else { exit(1) }
    Engine.stop(inst) { phase in print(phase) }
    print("stopped \(inst.name)")

case "delete":
    guard let inst = find(args[0]) else { exit(1) }
    try? Engine.delete(inst)
    print("deleted \(inst.name)")

case "snapshot-save":
    guard args.count >= 2, let inst = find(args[0]) else { printUsage(); exit(1) }
    do {
        try Engine.saveSnapshot(inst, name: args[1]) { print($0) }
    } catch {
        FileHandle.standardError.write(Data("snapshot save failed: \(error.localizedDescription)\n".utf8))
        exit(1)
    }

case "snapshot-delete":
    guard args.count >= 2, let inst = find(args[0]) else { printUsage(); exit(1) }
    do {
        try Engine.deleteSnapshot(inst, name: args[1]) { print($0) }
    } catch {
        FileHandle.standardError.write(Data("snapshot delete failed: \(error.localizedDescription)\n".utf8))
        exit(1)
    }

case "snapshots":
    guard let inst = find(args.first ?? "") else { exit(1) }
    let infos = Engine.snapshotInfos(inst)
    if infos.isEmpty { print("no snapshots") }
    for info in infos { print(info.label) }

case "rename":
    guard args.count >= 2, let inst = find(args[0]) else { printUsage(); exit(1) }
    do {
        let updated = try Engine.rename(inst, to: args[1])
        print("renamed \(inst.name) -> \(updated.name)")
    } catch {
        FileHandle.standardError.write(Data("rename failed: \(error.localizedDescription)\n".utf8))
        exit(1)
    }

case "status":
    guard let inst = find(args[0]) else { exit(1) }
    let adb = Engine.adb(inst)
    print("running: \(inst.isRunning)")
    print("booted:  \(adb?.isBooted() ?? false)")
    if let adb, adb.isBooted() {
        print("model:   \((try? adb.shell("getprop ro.product.model")) ?? "")")
        print("android: \((try? adb.shell("getprop ro.build.version.release")) ?? "")")
    }

case "shot":
    guard args.count >= 2, let inst = find(args[0]), let adb = Engine.adb(inst) else { exit(1) }
    do {
        let png = try adb.screenshotPNG()
        try png.write(to: URL(fileURLWithPath: args[1]))
        print("wrote \(args[1]) (\(png.count) bytes)")
    } catch {
        FileHandle.standardError.write(Data("screenshot failed: \(error.localizedDescription)\n".utf8))
        exit(1)
    }

case "install":
    guard args.count >= 2, let inst = find(args[0]), let adb = Engine.adb(inst) else { exit(1) }
    let apk = URL(fileURLWithPath: args[1])
    do {
        let result = try adb.install(apk: apk)
        print(result.combined)
        exit(result.ok ? 0 : 1)
    } catch {
        FileHandle.standardError.write(Data("install failed: \(error.localizedDescription)\n".utf8))
        exit(1)
    }

case "apps":
    guard let inst = find(args[0]), let adb = Engine.adb(inst) else { exit(1) }
    print((try? adb.thirdPartyPackages().joined(separator: "\n")) ?? "")

case "launch":
    guard args.count >= 2, let inst = find(args[0]), let adb = Engine.adb(inst) else { exit(1) }
    let result = try? adb.launch(package: args[1])
    print(result?.combined ?? "launch failed")

default:
    printUsage()
    exit(1)
}
