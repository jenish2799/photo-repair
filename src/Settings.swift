// Settings.swift — user preferences (persisted) and the Settings window.
import SwiftUI
import AppKit

final class AppSettings: ObservableObject {
    static let shared = AppSettings()
    private let d = UserDefaults.standard

    enum SaveLocation: String, CaseIterable, Identifiable {
        case folder, besideOriginal
        var id: String { rawValue }
    }
    enum Theme: String, CaseIterable, Identifiable {
        case system, light, dark
        var id: String { rawValue }
        var label: String { rawValue.capitalized }
    }
    enum CardPreview: String, CaseIterable, Identifiable {
        case compare, repaired, original
        var id: String { rawValue }
        var label: String {
            switch self { case .compare: return "Compare slider"; case .repaired: return "Repaired photo"; case .original: return "Original photo" }
        }
    }
    enum ViewMode: String, CaseIterable, Identifiable { case grid, list; var id: String { rawValue } }
    enum SortOrder: String, CaseIterable, Identifiable {
        case added, name, status, damage
        var id: String { rawValue }
        var label: String {
            switch self { case .added: return "Date Added"; case .name: return "Name"; case .status: return "Result"; case .damage: return "Most Damaged" }
        }
    }

    // General
    @Published var saveLocation: SaveLocation { didSet { d.set(saveLocation.rawValue, forKey: "saveLocation") } }
    @Published var outDir: URL { didSet { d.set(outDir.path, forKey: "outDir") } }
    @Published var subfolderName: String { didSet { d.set(subfolderName, forKey: "subfolderName") } }
    @Published var addSuffix: Bool { didSet { d.set(addSuffix, forKey: "addSuffix") } }
    @Published var suffixText: String { didSet { d.set(suffixText, forKey: "suffixText") } }
    @Published var conflict: ConflictPolicy { didSet { d.set(conflict.rawValue, forKey: "conflict") } }
    @Published var copyUndamaged: Bool { didSet { d.set(copyUndamaged, forKey: "copyUndamaged") } }
    @Published var keepDates: Bool { didSet { d.set(keepDates, forKey: "keepDates") } }
    // Processing
    @Published var concurrency: Int {
        didSet { d.set(concurrency, forKey: "concurrency"); Store.shared.applyConcurrency() }
    }
    @Published var playSound: Bool { didSet { d.set(playSound, forKey: "playSound") } }
    @Published var revealWhenDone: Bool { didSet { d.set(revealWhenDone, forKey: "revealWhenDone") } }
    // Appearance
    @Published var theme: Theme { didSet { d.set(theme.rawValue, forKey: "theme"); applyTheme() } }
    @Published var columns: Int { didSet { d.set(columns, forKey: "columns") } }
    @Published var cardPreview: CardPreview { didSet { d.set(cardPreview.rawValue, forKey: "cardPreview") } }
    @Published var showDetails: Bool { didSet { d.set(showDetails, forKey: "showDetails") } }
    @Published var viewMode: ViewMode { didSet { d.set(viewMode.rawValue, forKey: "viewMode") } }
    @Published var sortOrder: SortOrder { didSet { d.set(sortOrder.rawValue, forKey: "sortOrder") } }
    // Updates
    @Published var autoCheckUpdates: Bool { didSet { d.set(autoCheckUpdates, forKey: "autoCheckUpdates") } }
    var skippedVersion: String? { get { d.string(forKey: "skippedVersion") } set { d.set(newValue, forKey: "skippedVersion") } }
    var lastUpdateCheck: Date? { get { d.object(forKey: "lastUpdateCheck") as? Date } set { d.set(newValue, forKey: "lastUpdateCheck") } }

    static var defaultOutDir: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop/Repaired Photos") }

    init() {
        let ud = UserDefaults.standard
        func str(_ k: String) -> String? { ud.string(forKey: k) }
        func bool(_ k: String, _ def: Bool) -> Bool { ud.object(forKey: k) == nil ? def : ud.bool(forKey: k) }
        func int(_ k: String, _ def: Int) -> Int { ud.object(forKey: k) == nil ? def : ud.integer(forKey: k) }
        saveLocation = SaveLocation(rawValue: str("saveLocation") ?? "") ?? .folder
        outDir = str("outDir").map { URL(fileURLWithPath: $0) } ?? AppSettings.defaultOutDir
        subfolderName = str("subfolderName") ?? "Repaired"
        addSuffix = bool("addSuffix", false)
        suffixText = str("suffixText") ?? " (repaired)"
        conflict = ConflictPolicy(rawValue: str("conflict") ?? "") ?? .number
        copyUndamaged = bool("copyUndamaged", false)
        keepDates = bool("keepDates", true)
        concurrency = min(4, max(1, int("concurrency", 1)))
        playSound = bool("playSound", true)
        revealWhenDone = bool("revealWhenDone", false)
        theme = Theme(rawValue: str("theme") ?? "") ?? .system
        columns = min(6, max(1, int("columns", 3)))
        cardPreview = CardPreview(rawValue: str("cardPreview") ?? "") ?? .compare
        showDetails = bool("showDetails", true)
        viewMode = ViewMode(rawValue: str("viewMode") ?? "") ?? .grid
        sortOrder = SortOrder(rawValue: str("sortOrder") ?? "") ?? .added
        autoCheckUpdates = bool("autoCheckUpdates", true)
    }

    func restoreDefaults() {
        for k in ["saveLocation", "outDir", "subfolderName", "addSuffix", "suffixText", "conflict", "copyUndamaged", "keepDates",
                  "concurrency", "playSound", "revealWhenDone", "theme", "columns", "cardPreview", "showDetails", "viewMode", "sortOrder", "autoCheckUpdates"] {
            d.removeObject(forKey: k)
        }
        let fresh = AppSettings()
        saveLocation = fresh.saveLocation; outDir = fresh.outDir; subfolderName = fresh.subfolderName
        addSuffix = fresh.addSuffix; suffixText = fresh.suffixText; conflict = fresh.conflict
        copyUndamaged = fresh.copyUndamaged; keepDates = fresh.keepDates; concurrency = fresh.concurrency
        playSound = fresh.playSound; revealWhenDone = fresh.revealWhenDone; theme = fresh.theme
        columns = fresh.columns; cardPreview = fresh.cardPreview; showDetails = fresh.showDetails
        viewMode = fresh.viewMode; sortOrder = fresh.sortOrder; autoCheckUpdates = fresh.autoCheckUpdates
    }

    func applyTheme() {
        switch theme {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    func outputDir(for source: URL) -> URL {
        switch saveLocation {
        case .folder: return outDir
        case .besideOriginal:
            let name = subfolderName.trimmingCharacters(in: .whitespaces)
            return source.deletingLastPathComponent().appendingPathComponent(name.isEmpty ? "Repaired" : name)
        }
    }

    var options: RepairOptions {
        var o = RepairOptions()
        o.suffix = addSuffix ? suffixText : ""
        o.conflict = conflict
        o.copyUndamaged = copyUndamaged
        o.keepDates = keepDates
        return o
    }

    var locationDescription: String {
        saveLocation == .folder ? outDir.path : "Next to each original, in “\(subfolderName)”"
    }

    func chooseOutputFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
        p.prompt = "Choose"; p.message = "Save repaired photos to:"
        p.directoryURL = outDir
        if p.runModal() == .OK, let u = p.url { outDir = u; saveLocation = .folder }
    }
}

// MARK: - Settings window

struct SettingsView: View {
    @ObservedObject var s = AppSettings.shared
    var body: some View {
        TabView {
            GeneralSettings(s: s).tabItem { Label("General", systemImage: "gearshape") }
            ProcessingSettings(s: s).tabItem { Label("Processing", systemImage: "cpu") }
            AppearanceSettings(s: s).tabItem { Label("Appearance", systemImage: "paintpalette") }
        }
        .frame(width: 560, height: 580)
    }
}

struct GeneralSettings: View {
    @ObservedObject var s: AppSettings
    var example: String { "N_B_0001\(s.addSuffix ? s.suffixText : "").JPG" }
    var body: some View {
        Form {
            Section("Save repaired photos") {
                Picker("Location", selection: $s.saveLocation) {
                    Text("In one folder").tag(AppSettings.SaveLocation.folder)
                    Text("Next to each original").tag(AppSettings.SaveLocation.besideOriginal)
                }
                if s.saveLocation == .folder {
                    HStack {
                        Text(s.outDir.path).lineLimit(1).truncationMode(.head).foregroundColor(.secondary)
                        Spacer()
                        Button("Choose…") { s.chooseOutputFolder() }
                    }
                } else {
                    TextField("Subfolder name", text: $s.subfolderName)
                }
            }
            Section("File names") {
                Toggle("Add text to the file name", isOn: $s.addSuffix)
                TextField("Text to add", text: $s.suffixText).disabled(!s.addSuffix)
                LabeledContent("Example", value: example)
                Picker("If the file already exists", selection: $s.conflict) {
                    ForEach(ConflictPolicy.allCases) { Text($0.label).tag($0) }
                }
            }
            Section("Also") {
                Toggle("Copy photos that aren't damaged to the output too", isOn: $s.copyUndamaged)
                Toggle("Keep the original file dates", isOn: $s.keepDates)
            }
        }
        .formStyle(.grouped)
    }
}

struct ProcessingSettings: View {
    @ObservedObject var s: AppSettings
    var body: some View {
        Form {
            Section {
                Stepper(value: $s.concurrency, in: 1...4) {
                    LabeledContent("Repair at the same time", value: "\(s.concurrency) photo\(s.concurrency == 1 ? "" : "s")")
                }
                Text("1 keeps your Mac cool and quiet; more finishes big batches sooner but works the Mac harder. Low Power Mode always uses 1.")
                    .font(.caption).foregroundColor(.secondary)
            }
            Section("When a batch finishes") {
                Toggle("Play a sound", isOn: $s.playSound)
                Toggle("Open the output folder", isOn: $s.revealWhenDone)
            }
            Section("Updates") {
                Toggle("Check for updates automatically", isOn: $s.autoCheckUpdates)
                    .disabled(!Updater.shared.isConfigured)
                HStack {
                    Text(Updater.shared.isConfigured
                         ? (s.lastUpdateCheck.map { "Version \(Updater.shared.currentVersion) · last checked \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "Version \(Updater.shared.currentVersion)")
                         : "Version \(Updater.shared.currentVersion) · updates aren't set up in this build")
                        .font(.caption).foregroundColor(.secondary)
                    Spacer()
                    Button("Check Now") { Updater.shared.check(userInitiated: true) }.disabled(!Updater.shared.isConfigured)
                }
            }
            Section("Privacy") {
                Label("Your photos never leave this Mac. The only connection Photo Repair makes is the update check, which sends nothing about you or your photos.", systemImage: "lock.shield")
                    .foregroundColor(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

struct AppearanceSettings: View {
    @ObservedObject var s: AppSettings
    var body: some View {
        Form {
            Section {
                Picker("Theme", selection: $s.theme) {
                    ForEach(AppSettings.Theme.allCases) { Text($0.label).tag($0) }
                }.pickerStyle(.segmented)
            }
            Section("Library") {
                Stepper(value: $s.columns, in: 1...6) {
                    LabeledContent("Grid columns", value: "\(s.columns)")
                }
                Picker("Photo cards show", selection: $s.cardPreview) {
                    ForEach(AppSettings.CardPreview.allCases) { Text($0.label).tag($0) }
                }
                Toggle("Show repair details on cards", isOn: $s.showDetails)
            }
            Section {
                HStack { Spacer(); Button("Restore Defaults") { s.restoreDefaults() } }
            }
        }
        .formStyle(.grouped)
    }
}
