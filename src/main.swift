// main.swift — entry point. Normal launch opens the app window;
// `--cli` runs the command-line version:  PhotoRepair --cli PHOTO_OR_FOLDER [...] [-o OUTPUT_FOLDER]
import Foundation
import Combine

let argv = Array(CommandLine.arguments.dropFirst())
if argv.first == "--cli" {
    var inputs: [URL] = []
    var out = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop/Repaired Photos")
    var i = 1
    while i < argv.count {
        if argv[i] == "-o" || argv[i] == "--output", i + 1 < argv.count {
            out = URL(fileURLWithPath: (argv[i + 1] as NSString).expandingTildeInPath); i += 2
        } else if argv[i] == "-h" || argv[i] == "--help" {
            print("Usage: PhotoRepair --cli PHOTO_OR_FOLDER [...] [-o OUTPUT_FOLDER]"); exit(0)
        } else {
            inputs.append(URL(fileURLWithPath: (argv[i] as NSString).expandingTildeInPath)); i += 1
        }
    }
    let files = Engine.collectJPEGs(inputs, skipping: out)
    if files.isEmpty { print("No JPEG files found."); exit(1) }
    print("Repairing \(files.count) photo(s) -> \(out.path)\n")
    for f in files {
        let name = f.lastPathComponent
        let padded = name.count >= 28 ? String(name.prefix(28)) : name.padding(toLength: 28, withPad: " ", startingAt: 0)
        let r = Engine.repair(source: f, outDir: out)
        print("\(padded) \(r.status.rawValue.uppercased().padding(toLength: 11, withPad: " ", startingAt: 0)) \(r.message)")
        fflush(stdout)
    }
    exit(0)
}
if argv.first == "--update-check" || argv.first == "--update-install" {
    let up = Updater.shared
    up.cliMode = true
    up.onStatus = { print($0); exit(0) }
    print("Photo Repair \(up.currentVersion); feed: \(up.feedURL?.absoluteString ?? "not configured")")
    let install = argv.first == "--update-install"
    var seen = false
    let watch = up.$offer.sink { info in
        guard let info = info, !seen else { return }
        seen = true
        print("Update available: \(info.version)")
        if install { up.install(info) } else { exit(0) }
    }
    let phaseWatch = up.$phase.sink { p in if case .failed(let m) = p { print("Failed: \(m)"); exit(1) } }
    up.check(userInitiated: true)
    _ = (watch, phaseWatch)
    RunLoop.main.run(until: Date().addingTimeInterval(300))
    print("Timed out"); exit(1)
}
PhotoRepairApp.main()
