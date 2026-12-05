// UI.swift — Photo Repair main window, library, viewer and app scene.
import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Model

enum JobStatus: String {
    case queued, working, repaired, partial, ok, failed, error, unsupported, skipped
    var label: String {
        switch self {
        case .queued: return "Waiting"
        case .working: return "Repairing"
        case .repaired: return "Repaired"
        case .partial: return "Partial"
        case .ok: return "No damage"
        case .failed: return "Can't repair"
        case .error: return "Error"
        case .unsupported: return "Not supported"
        case .skipped: return "Skipped"
        }
    }
    var symbol: String {
        switch self {
        case .queued: return "clock"
        case .working: return "wand.and.stars"
        case .repaired: return "checkmark.seal.fill"
        case .partial: return "exclamationmark.triangle.fill"
        case .ok: return "checkmark.circle.fill"
        case .failed, .error: return "xmark.octagon.fill"
        case .unsupported: return "nosign"
        case .skipped: return "arrow.uturn.right.circle"
        }
    }
    var tint: Color {
        switch self {
        case .repaired: return Color(red: 0.20, green: 0.74, blue: 0.45)
        case .ok: return Color(red: 0.30, green: 0.62, blue: 0.95)
        case .partial: return .orange
        case .failed, .error, .unsupported: return Color(red: 0.94, green: 0.33, blue: 0.33)
        default: return .secondary
        }
    }
    var busy: Bool { self == .queued || self == .working }
    var needsAttention: Bool { [.partial, .failed, .error, .unsupported].contains(self) }
    var sortRank: Int { [.failed, .error, .unsupported, .partial, .repaired, .working, .queued, .skipped, .ok].firstIndex(of: self) ?? 9 }
}

final class Job: ObservableObject, Identifiable {
    let id = UUID()
    let source: URL
    let added = Date()
    @Published var status: JobStatus = .queued
    @Published var stage = ""
    @Published var message = ""
    @Published var output: URL?
    @Published var missingPct: Double?
    @Published var mismatchPct: Double?
    @Published var colorFixedPct: Double = 0
    @Published var spots: Int?
    @Published var pixelSize: String?
    @Published var seconds: Double?
    @Published var damageMap: CGImage?
    @Published var before: CGImage?
    @Published var after: CGImage?
    @Published var hiBefore: CGImage?
    @Published var hiAfter: CGImage?
    @Published var comparePos: CGFloat = 0.5
    @Published var hovered = false
    @Published var enhance = EnhanceSettings()
    @Published var enhanced: CGImage?
    @Published var enhancedOutput: URL?
    @Published var savingEnhanced = false
    var renderGen = 0
    init(source: URL) { self.source = source }
    /// What the viewer shows as "after": the enhanced image when enhancing, otherwise the repaired photo.
    var enhancing: Bool { !enhance.isIdentity && enhanced != nil }
    var geometryChanged: Bool { enhance.rotation % 4 != 0 || enhance.flip }
    /// First sentence for cards; the viewer shows the full explanation.
    var shortMessage: String {
        guard let r = message.range(of: ". ") else { return message }
        return String(message[..<r.lowerBound]) + "."
    }
    var name: String { source.lastPathComponent }
    /// Share of the photo that is right: neither lost nor different from the camera's preview.
    var goodPct: Double? { missingPct.map { max(0, 100 - max($0, mismatchPct ?? 0)) } }
    var checkedAgainstPreview: Bool { mismatchPct != nil }
    var goodLabel: String {
        guard let g = goodPct else { return "" }
        let n = g >= 99.995 ? "100%" : String(format: g >= 99 ? "%.2f%%" : "%.1f%%", g)
        return checkedAgainstPreview ? "\(n) matches the original" : "\(n) recovered"
    }
    var hasAfter: Bool { after != nil && (status == .repaired || status == .partial) }
    var fileSize: String {
        let n = (try? FileManager.default.attributesOfItem(atPath: source.path)[.size] as? Int) ?? 0
        return ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file)
    }
}

enum LibraryFilter: String, CaseIterable, Identifiable {
    case all, repaired, attention, fine, working
    var id: String { rawValue }
    var title: String {
        switch self { case .all: return "All Photos"; case .repaired: return "Repaired"; case .attention: return "Needs Attention"; case .fine: return "Already Fine"; case .working: return "In Progress" }
    }
    var symbol: String {
        switch self { case .all: return "photo.on.rectangle.angled"; case .repaired: return "checkmark.seal"; case .attention: return "exclamationmark.triangle"; case .fine: return "checkmark.circle"; case .working: return "hourglass" }
    }
    func matches(_ s: JobStatus) -> Bool {
        switch self {
        case .all: return true
        case .repaired: return s == .repaired
        case .attention: return s.needsAttention
        case .fine: return s == .ok || s == .skipped
        case .working: return s.busy
        }
    }
}

final class Store: ObservableObject {
    static let shared = Store()
    @Published var jobs: [Job] = []
    @Published var filter: LibraryFilter = .all
    @Published var search = ""
    @Published var dropTargeted = false
    @Published var viewerJob: Job?
    @Published var viewerMode = 1          // 0 original, 1 compare, 2 repaired
    @Published var showLostAreas = false
    @Published var selectedID: UUID?
    @Published var windowSize = CGSize(width: 1320, height: 880)
    @Published var effectiveColumns = 3
    @Published var batchTotal = 0
    @Published var batchDone = 0
    let queue = OperationQueue()
    private let thumbs = DispatchQueue(label: "photorepair.thumbs", qos: .utility, attributes: .concurrent)
    private var batchOutputs = Set<URL>()

    init() {
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
        NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in self?.applyConcurrency() }
    }

    /// The Settings value, but never more than one photo at a time in Low Power Mode.
    func applyConcurrency() {
        queue.maxConcurrentOperationCount = ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : AppSettings.shared.concurrency
    }

    var settings: AppSettings { AppSettings.shared }

    func count(_ f: LibraryFilter) -> Int { jobs.filter { f.matches($0.status) }.count }

    var visibleJobs: [Job] {
        var list = jobs.filter { filter.matches($0.status) }
        let q = search.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty { list = list.filter { $0.name.localizedCaseInsensitiveContains(q) } }
        switch settings.sortOrder {
        case .added: break
        case .name: list.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .status: list.sort { $0.status.sortRank < $1.status.sortRank }
        case .damage: list.sort { (100 - ($0.goodPct ?? 101)) > (100 - ($1.goodPct ?? 101)) }
        }
        return list
    }

    var activeJob: Job? { jobs.first { $0.status == .working } }

    func add(_ urls: [URL]) {
        let s = settings
        let files = Engine.collectJPEGs(urls, skipping: s.saveLocation == .folder ? s.outDir : nil)
            .filter { u in !(s.saveLocation == .besideOriginal && u.deletingLastPathComponent().lastPathComponent == s.subfolderName) }
        if files.isEmpty { NSSound.beep(); return }
        if queue.operationCount == 0 { batchTotal = 0; batchDone = 0; batchOutputs = [] }
        for f in files {
            let job = Job(source: f)
            jobs.append(job)
            loadBefore(job)
            enqueue(job)
        }
    }

    private func loadBefore(_ job: Job) {
        thumbs.async {
            let t = Engine.thumbnail(url: job.source, maxPixel: 1400)
            DispatchQueue.main.async { job.before = t }
        }
    }

    private func enqueue(_ job: Job) {
        batchTotal += 1
        updateBadge()
        queue.addOperation { [weak self] in self?.process(job) }
    }

    private func process(_ job: Job) {
        let (outDir, opts) = DispatchQueue.main.sync { (self.settings.outputDir(for: job.source), self.settings.options) }
        DispatchQueue.main.async { self.objectWillChange.send(); job.status = .working; job.stage = "Starting" }
        let r = Engine.repair(source: job.source, outDir: outDir, options: opts) { stage in
            DispatchQueue.main.async { job.stage = stage }
        }
        let after = (r.status == .repaired || r.status == .partial) ? r.output.flatMap { Engine.thumbnail(url: $0, maxPixel: 1400) } : nil
        DispatchQueue.main.async {
            self.objectWillChange.send()
            withAnimation(.easeOut(duration: 0.25)) {
                job.status = JobStatus(rawValue: r.status.rawValue) ?? .error
                job.message = r.message
                job.output = r.output
                job.missingPct = r.missingPct
                job.mismatchPct = r.mismatchPct
                job.colorFixedPct = r.colorFixedPct
                job.spots = r.spots
                job.pixelSize = r.pixelSize
                job.seconds = r.seconds
                job.damageMap = r.damageMap
                job.after = after
                job.stage = ""
            }
            self.batchDone += 1
            if let o = r.output { self.batchOutputs.insert(o.deletingLastPathComponent()) }
            self.updateBadge()
            if self.batchDone >= self.batchTotal { self.batchFinished() }
        }
    }

    private func batchFinished() {
        if settings.playSound { NSSound(named: NSSound.Name("Glass"))?.play() }
        if settings.revealWhenDone { for dir in batchOutputs { NSWorkspace.shared.open(dir) } }
        batchOutputs = []
    }

    func updateBadge() {
        let n = jobs.filter { $0.status.busy }.count
        NSApp.dockTile.badgeLabel = n > 0 ? "\(n)" : nil
    }

    func retry(_ job: Job) {
        guard !job.status.busy else { return }
        if queue.operationCount == 0 { batchTotal = 0; batchDone = 0 }
        objectWillChange.send()
        job.status = .queued; job.message = ""; job.output = nil; job.missingPct = nil; job.mismatchPct = nil; job.colorFixedPct = 0; job.spots = nil
        job.after = nil; job.hiAfter = nil; job.damageMap = nil
        enqueue(job)
    }

    func retryFailed() { for j in jobs where j.status.needsAttention && j.status != .partial { retry(j) } }
    func remove(_ job: Job) { guard !job.status.busy else { return }; jobs.removeAll { $0 === job } }
    func clearFinished() { viewerJob = nil; jobs.removeAll { !$0.status.busy } }

    func choosePhotos() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = true; p.allowsMultipleSelection = true
        p.allowedContentTypes = [.image, .rawImage, .folder]
        p.prompt = "Repair"; p.message = "Choose damaged photos (JPEG, HEIC, PNG, TIFF, WebP, RAW…) or folders"
        if p.runModal() == .OK { add(p.urls) }
    }

    func openOutputFolder() {
        let dir = settings.saveLocation == .folder ? settings.outDir : (jobs.last?.output?.deletingLastPathComponent() ?? settings.outDir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    private let enhanceQ = DispatchQueue(label: "photorepair.enhance", qos: .userInitiated)

    func select(_ job: Job?) { withAnimation(.easeOut(duration: 0.12)) { selectedID = job?.id } }
    var selectedJob: Job? { jobs.first { $0.id == selectedID } }

    func moveSelection(_ delta: Int) {
        let list = visibleJobs
        guard !list.isEmpty else { return }
        guard let cur = selectedJob, let i = list.firstIndex(where: { $0 === cur }) else { select(list.first); return }
        select(list[max(0, min(list.count - 1, i + delta))])
    }

    func renderEnhance(_ job: Job) {
        job.renderGen += 1
        let gen = job.renderGen, s = job.enhance
        if s.isIdentity { job.enhanced = nil; return }
        guard let base = job.hasAfter ? (job.hiAfter ?? job.after) : (job.hiBefore ?? job.before) else { return }
        enhanceQ.async {
            let out = Enhancer.render(Enhancer.apply(CIImage(cgImage: base), s))
            DispatchQueue.main.async { if job.renderGen == gen { job.enhanced = out } }
        }
    }

    func saveEnhanced(_ job: Job) {
        let src = (job.hasAfter ? job.output : nil) ?? job.source
        let dir = settings.outputDir(for: job.source)
        let stem = job.source.deletingPathExtension().lastPathComponent
        var dest = dir.appendingPathComponent("\(stem) (enhanced).jpg")
        var n = 1
        while FileManager.default.fileExists(atPath: dest.path) { dest = dir.appendingPathComponent("\(stem) (enhanced \(n)).jpg"); n += 1 }
        let s = job.enhance, original = job.source, target = dest
        job.savingEnhanced = true
        enhanceQ.async {
            do {
                let u = try Enhancer.save(from: src, settings: s, to: target, keepDatesFrom: original)
                DispatchQueue.main.async { job.savingEnhanced = false; job.enhancedOutput = u; NSSound(named: NSSound.Name("Pop"))?.play() }
            } catch {
                DispatchQueue.main.async { job.savingEnhanced = false; NSSound.beep() }
            }
        }
    }

    func openViewer(_ job: Job) {
        viewerMode = (job.hasAfter || job.enhancing) ? 1 : 0
        selectedID = job.id
        viewerJob = job
        if job.hiBefore == nil || (job.output != nil && job.hiAfter == nil) {
            thumbs.async {
                let b = Engine.thumbnail(url: job.source, maxPixel: 2600)
                let a = job.output.flatMap { Engine.thumbnail(url: $0, maxPixel: 2600) }
                DispatchQueue.main.async {
                    job.hiBefore = b; if job.hasAfter { job.hiAfter = a }
                    if !job.enhance.isIdentity { self.renderEnhance(job) }
                }
            }
        }
    }

    func step(_ delta: Int) {
        let list = visibleJobs
        guard let cur = viewerJob, let i = list.firstIndex(where: { $0 === cur }) else { return }
        let n = i + delta
        if n >= 0 && n < list.count { openViewer(list[n]) }
    }
}

// MARK: - Shared pieces

let brandGradient = LinearGradient(colors: [Color(red: 0.24, green: 0.48, blue: 0.96), Color(red: 0.42, green: 0.31, blue: 0.88)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)

struct StatusPill: View {
    let status: JobStatus
    var compact = false
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: status.symbol).font(.system(size: 10, weight: .bold))
            if !compact { Text(status.label).font(.system(size: 11, weight: .semibold)) }
        }
        .help(status.label)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Capsule().fill(status.tint.opacity(0.16)))
        .foregroundColor(status.tint)
    }
}

struct RecoveryBar: View {
    let pct: Double
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.18))
                Capsule().fill(LinearGradient(colors: [Color(red: 0.2, green: 0.74, blue: 0.45), Color(red: 0.36, green: 0.84, blue: 0.62)],
                                              startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(4, g.size.width * CGFloat(pct / 100)))
            }
        }.frame(height: 5)
    }
}

func fittedRect(_ img: CGSize, in box: CGSize) -> CGRect {
    guard img.width > 0, img.height > 0 else { return CGRect(origin: .zero, size: box) }
    let s = min(box.width / img.width, box.height / img.height)
    let w = img.width * s, h = img.height * s
    return CGRect(x: (box.width - w) / 2, y: (box.height - h) / 2, width: w, height: h)
}

/// A photo with an optional before/after compare handle and lost-area overlay, all perfectly aligned.
struct PhotoCanvas: View {
    @ObservedObject var job: Job
    var mode: Int                 // 0 original, 1 compare, 2 repaired
    var before: CGImage?
    var after: CGImage?
    var overlay: CGImage? = nil
    var handleSize: CGFloat = 26
    var beforeLabel = "ORIGINAL"
    var afterLabel = "REPAIRED"

    var body: some View {
        GeometryReader { g in
            let base = after ?? before
            let r = fittedRect(CGSize(width: base?.width ?? 3, height: base?.height ?? 2), in: g.size)
            ZStack(alignment: .topLeading) {
                if mode == 0 || after == nil { beforePic(r) }
                else if mode == 2 { pic(after, r) }
                else {
                    pic(after, r)
                    beforePic(r).mask(
                        Rectangle().frame(width: max(0, r.width * job.comparePos), height: r.height)
                            .position(x: r.minX + r.width * job.comparePos / 2, y: r.midY)
                    )
                }
                if let o = overlay, mode != 0 {
                    Image(decorative: o, scale: 1).resizable().interpolation(.none)
                        .frame(width: r.width, height: r.height).opacity(0.7)
                        .position(x: r.midX, y: r.midY).allowsHitTesting(false)
                }
                if mode == 1 && after != nil { handle(r) }
            }
            .contentShape(Rectangle())
            .gesture(mode == 1 && after != nil ? DragGesture(minimumDistance: 1).onChanged { v in
                job.comparePos = min(1, max(0, (v.location.x - r.minX) / max(1, r.width)))
            } : nil)
        }
    }

    /// The original, or — when the damaged file can't be decoded at all — an honest placeholder
    /// (otherwise the compare slider would silently show the repaired photo on both sides).
    @ViewBuilder func beforePic(_ r: CGRect) -> some View {
        if before != nil { pic(before, r) }
        else if !job.status.busy && after != nil {
            ZStack {
                Rectangle().fill(Color(white: 0.16))
                VStack(spacing: 6) {
                    Image(systemName: "eye.slash").font(.system(size: max(14, min(28, r.height * 0.1))))
                    if r.height > 120 && mode == 0 { Text("Original can't be displayed").font(.caption.weight(.medium)) }
                }.foregroundColor(.white.opacity(0.55))
            }
            .frame(width: r.width, height: r.height).position(x: r.midX, y: r.midY)
        }
    }

    @ViewBuilder func pic(_ img: CGImage?, _ r: CGRect) -> some View {
        if let img = img {
            Image(decorative: img, scale: 1).resizable().interpolation(.high)
                .frame(width: r.width, height: r.height).position(x: r.midX, y: r.midY)
        }
    }

    func handle(_ r: CGRect) -> some View {
        let x = r.minX + r.width * job.comparePos
        return ZStack {
            Rectangle().fill(Color.white).frame(width: 2, height: r.height).shadow(color: .black.opacity(0.4), radius: 2)
                .position(x: x, y: r.midY)
            Circle().fill(Color.white).frame(width: handleSize, height: handleSize).shadow(color: .black.opacity(0.35), radius: 4, y: 1)
                .overlay(Image(systemName: "arrow.left.and.right").font(.system(size: handleSize * 0.42, weight: .bold)).foregroundColor(.black.opacity(0.75)))
                .position(x: x, y: r.midY)
            if r.width >= 230 && job.comparePos > 0.25 { corner(beforeLabel).position(x: r.minX + 38, y: r.minY + 16) }
            if r.width >= 230 && job.comparePos < 0.75 { corner(afterLabel).position(x: r.maxX - 38, y: r.minY + 16) }
        }
    }

    func corner(_ t: String) -> some View {
        Text(t).font(.system(size: 9.5, weight: .heavy)).kerning(0.6).foregroundColor(.white)
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.55)))
    }
}

// MARK: - Root

struct RootView: View {
    @ObservedObject var store = Store.shared
    @ObservedObject var settings = AppSettings.shared

    var body: some View {
        NavigationSplitView {
            Sidebar(store: store, settings: settings)
                .navigationSplitViewColumnWidth(min: 210, ideal: 230, max: 300)
        } detail: {
            Library(store: store, settings: settings)
        }
        .frame(minWidth: 960, minHeight: 620)
        .background(GeometryReader { g in
            Color.clear
                .onAppear { store.windowSize = g.size }
                .onChange(of: g.size) { store.windowSize = $0 }
        })
        .sheet(item: $store.viewerJob) { job in Viewer(job: job, store: store) }
        .background(UpdatePresenter())
        .onAppear { settings.applyTheme(); store.applyConcurrency() }
    }
}

struct Sidebar: View {
    @ObservedObject var store: Store
    @ObservedObject var settings: AppSettings

    var selection: Binding<LibraryFilter?> {
        Binding(get: { store.filter }, set: { if let v = $0 { store.filter = v } })
    }

    var body: some View {
        List(selection: selection) {
            Section("Library") {
                ForEach(LibraryFilter.allCases) { f in
                    HStack {
                        Label(f.title, systemImage: f.symbol)
                        Spacer()
                        let n = store.count(f)
                        if n > 0 { Text("\(n)").font(.caption.monospacedDigit()).foregroundColor(.secondary) }
                    }.tag(f)
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .top) { brand }
        .safeAreaInset(edge: .bottom) { saveBox }
    }

    var brand: some View {
        HStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 1) {
                Text("Photo Repair").font(.system(size: 14, weight: .bold))
                Text("Offline · Private").font(.system(size: 10.5)).foregroundColor(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 14).padding(.top, 6).padding(.bottom, 4)
    }

    var saveBox: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("SAVING TO").font(.system(size: 10, weight: .semibold)).foregroundColor(.secondary)
            HStack(spacing: 6) {
                Image(systemName: "folder.fill").foregroundStyle(brandGradient)
                Text(settings.saveLocation == .folder ? settings.outDir.lastPathComponent : "Beside originals")
                    .font(.system(size: 12, weight: .medium)).lineLimit(1)
            }
            .help(settings.locationDescription)
            HStack(spacing: 6) {
                Button("Change…") { settings.chooseOutputFolder() }
                Button("Open") { store.openOutputFolder() }
            }.controlSize(.small)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
        .padding(10)
    }
}

// MARK: - Library (detail area)

struct Library: View {
    @ObservedObject var store: Store
    @ObservedObject var settings: AppSettings

    var body: some View {
        ZStack {
            if store.jobs.isEmpty { EmptyState(store: store) }
            else if store.visibleJobs.isEmpty { noMatches }
            else if settings.viewMode == .grid { grid }
            else { list }
            if store.dropTargeted && !store.jobs.isEmpty {
                RoundedRectangle(cornerRadius: 16).strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [9, 6]))
                    .background(RoundedRectangle(cornerRadius: 16).fill(Color.accentColor.opacity(0.06)))
                    .padding(12).allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .underPageBackgroundColor).opacity(0.35))
        .safeAreaInset(edge: .bottom) { if !store.jobs.isEmpty { StatusBar(store: store, settings: settings) } }
        .navigationTitle(store.filter.title)
        .navigationSubtitle(store.jobs.isEmpty ? "" : "\(store.visibleJobs.count) photo\(store.visibleJobs.count == 1 ? "" : "s")")
        .toolbar { LibraryToolbar(store: store, settings: settings) }
        .searchable(text: $store.search, placement: .toolbar, prompt: "Search photos")
        .onDrop(of: [.fileURL], isTargeted: $store.dropTargeted) { providers in
            loadURLs(providers) { store.add($0) }
            return true
        }
    }

    var columns: [GridItem] { Array(repeating: GridItem(.flexible(), spacing: 18, alignment: .top), count: settings.columns) }

    /// The column setting is a maximum; the window width decides the rest.
    func effective(_ width: CGFloat) -> Int {
        // asking for more columns allows smaller cards; the window width still caps it so cards never get unreadable
        let minCard: CGFloat = [260, 260, 260, 230, 185, 150][max(0, min(5, settings.columns - 1))]
        return max(1, min(settings.columns, Int((width - 44 + 18) / (minCard + 18))))
    }

    var grid: some View {
        GeometryReader { geo in
            let eff = effective(geo.size.width)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 18, alignment: .top), count: eff), spacing: 18) {
                        ForEach(store.visibleJobs) { job in
                            JobCard(job: job, store: store, settings: settings)
                                .id(job.id)
                                .transition(.opacity.combined(with: .scale(scale: 0.97)))
                        }
                    }
                    .padding(22)
                    .animation(.easeInOut(duration: 0.22), value: eff)
                    .animation(.easeOut(duration: 0.2), value: store.visibleJobs.map(\.id))
                }
                .onChange(of: store.selectedID) { id in if let id = id { withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(id) } } }
            }
            .onAppear { store.effectiveColumns = eff }
            .onChange(of: eff) { store.effectiveColumns = $0 }
        }
    }

    var list: some View {
        ScrollView {
            ScrollViewReader { proxy in
                LazyVStack(spacing: 8) {
                    ForEach(store.visibleJobs) { JobRow(job: $0, store: store).id($0.id) }
                }
                .padding(18)
                .onChange(of: store.selectedID) { id in if let id = id { withAnimation { proxy.scrollTo(id) } } }
            }
        }
    }

    var noMatches: some View {
        VStack(spacing: 8) {
            Image(systemName: "magnifyingglass").font(.system(size: 30)).foregroundColor(.secondary)
            Text("No photos here").font(.headline)
            Text("Try another section or search.").foregroundColor(.secondary)
        }
    }
}

struct LibraryToolbar: ToolbarContent {
    @ObservedObject var store: Store
    @ObservedObject var settings: AppSettings

    var columnsBinding: Binding<Double> {
        Binding(get: { Double(settings.columns) }, set: { settings.columns = Int($0.rounded()) })
    }

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if settings.viewMode == .grid {
                HStack(spacing: 6) {
                    Image(systemName: "square.fill").font(.system(size: 12)).foregroundColor(.secondary)
                    Slider(value: columnsBinding, in: 1...6, step: 1).frame(width: 96)
                    Image(systemName: "square.grid.3x3.fill").font(.system(size: 11)).foregroundColor(.secondary)
                }
                .help("Grid columns: \(settings.columns)")
            }
            Picker("View", selection: $settings.viewMode) {
                Image(systemName: "square.grid.2x2").tag(AppSettings.ViewMode.grid)
                Image(systemName: "list.bullet").tag(AppSettings.ViewMode.list)
            }
            .pickerStyle(.segmented).help("Show as grid or list")
            Menu {
                Picker("Sort By", selection: $settings.sortOrder) {
                    ForEach(AppSettings.SortOrder.allCases) { Text($0.label).tag($0) }
                }.pickerStyle(.inline)
            } label: { Label("Sort", systemImage: "arrow.up.arrow.down") }
            .help("Sort photos")
            Menu {
                Button("Retry Failed Photos") { store.retryFailed() }
                Button("Clear Finished") { store.clearFinished() }
                Divider()
                Button("Open Output Folder") { store.openOutputFolder() }
                Button("Change Output Folder…") { settings.chooseOutputFolder() }
            } label: { Label("More", systemImage: "ellipsis.circle") }
            Button { store.choosePhotos() } label: { Label("Add Photos", systemImage: "plus") }
                .help("Add photos or folders (⌘O)")
        }
    }
}

struct EmptyState: View {
    @ObservedObject var store: Store
    var body: some View {
        VStack(spacing: 18) {
            ZStack {
                Circle().fill(brandGradient).frame(width: 96, height: 96).shadow(color: Color(red: 0.3, green: 0.4, blue: 0.95).opacity(0.35), radius: 18, y: 8)
                Image(systemName: "wand.and.stars").font(.system(size: 40, weight: .medium)).foregroundColor(.white)
            }
            VStack(spacing: 6) {
                Text("Bring your photos back").font(.system(size: 26, weight: .bold))
                Text("Drop damaged photos or whole folders here — JPEG, HEIC, PNG, TIFF, WebP and RAW.\nGray blocks, shifted colours, cut-off files and photos that won't open — repaired at full resolution.")
                    .multilineTextAlignment(.center).foregroundColor(.secondary)
            }
            Button { store.choosePhotos() } label: {
                Label("Choose Photos…", systemImage: "plus").padding(.horizontal, 10).padding(.vertical, 3)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            HStack(spacing: 22) {
                feature("lock.shield.fill", "Offline & private")
                feature("doc.on.doc.fill", "Originals untouched")
                feature("arrow.up.left.and.arrow.down.right", "Full resolution")
            }.padding(.top, 6)
        }
        .padding(44)
        .frame(maxWidth: 640)
        .background(
            RoundedRectangle(cornerRadius: 24)
                .strokeBorder(store.dropTargeted ? Color.accentColor : Color.secondary.opacity(0.3), style: StrokeStyle(lineWidth: 2, dash: [9, 7]))
                .background(RoundedRectangle(cornerRadius: 24).fill(store.dropTargeted ? Color.accentColor.opacity(0.06) : Color.clear))
        )
        .padding(30)
    }
    func feature(_ icon: String, _ text: String) -> some View {
        Label(text, systemImage: icon).font(.callout.weight(.medium)).foregroundColor(.secondary)
    }
}

struct StatusBar: View {
    @ObservedObject var store: Store
    @ObservedObject var settings: AppSettings
    var body: some View {
        HStack(spacing: 12) {
            if store.batchDone < store.batchTotal {
                ProgressView(value: Double(store.batchDone), total: Double(max(1, store.batchTotal))).frame(width: 150)
                Text("Repairing \(min(store.batchDone + 1, store.batchTotal)) of \(store.batchTotal)")
                    .font(.callout.weight(.medium))
                if let j = store.activeJob { Text(j.name).font(.callout).foregroundColor(.secondary).lineLimit(1) }
            } else {
                Image(systemName: "checkmark.circle.fill").foregroundColor(JobStatus.repaired.tint)
                Text(summary).font(.callout).foregroundColor(.secondary)
            }
            Spacer()
            Button { store.openOutputFolder() } label: {
                Label(settings.saveLocation == .folder ? settings.outDir.lastPathComponent : "Beside originals", systemImage: "folder")
            }
            .buttonStyle(.borderless).help(settings.locationDescription)
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(.bar)
        .overlay(Divider(), alignment: .top)
    }
    var summary: String {
        var p: [String] = ["\(store.jobs.count) photo\(store.jobs.count == 1 ? "" : "s")"]
        let r = store.count(.repaired), a = store.count(.attention), f = store.count(.fine)
        if r > 0 { p.append("\(r) repaired") }
        if a > 0 { p.append("\(a) need attention") }
        if f > 0 { p.append("\(f) already fine") }
        return p.joined(separator: " · ")
    }
}

// MARK: - Cards & rows

struct JobCard: View {
    @ObservedObject var job: Job
    @ObservedObject var store: Store
    @ObservedObject var settings: AppSettings

    var mode: Int {
        if !job.hasAfter { return 0 }
        switch settings.cardPreview { case .compare: return 1; case .repaired: return 2; case .original: return 0 }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            imageArea
            info
        }
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(nsColor: .controlBackgroundColor)))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.primary.opacity(job.hovered ? 0.16 : 0.07)))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.accentColor, lineWidth: 2.5).opacity(store.selectedID == job.id ? 1 : 0))
        .shadow(color: .black.opacity(job.hovered ? 0.18 : 0.07), radius: job.hovered ? 14 : 6, y: job.hovered ? 6 : 2)
        .scaleEffect(job.hovered ? 1.008 : 1)
        .animation(.easeOut(duration: 0.15), value: job.hovered)
        .onHover { job.hovered = $0 }
        .onTapGesture(count: 2) { store.openViewer(job) }
        .simultaneousGesture(TapGesture().onEnded { store.select(job) })
        .contextMenu { JobMenu(job: job, store: store) }
        .onDrag { NSItemProvider(contentsOf: job.output ?? job.source) ?? NSItemProvider() }
    }

    var roomy: Bool { store.effectiveColumns <= 4 }

    var imageArea: some View {
        ZStack(alignment: .topTrailing) {
            LinearGradient(colors: [Color.black.opacity(0.82), Color.black.opacity(0.7)], startPoint: .top, endPoint: .bottom)
            PhotoCanvas(job: job, mode: mode, before: job.before, after: job.hasAfter ? job.after : nil,
                        handleSize: settings.columns >= 5 ? 20 : 26)
            if job.status.busy { busyOverlay }
            if job.hovered && !job.status.busy {
                Button { store.openViewer(job) } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 11, weight: .bold))
                        .foregroundColor(.white).frame(width: 26, height: 26)
                        .background(Circle().fill(Color.black.opacity(0.55)))
                }
                .buttonStyle(.plain).padding(8).help("View larger")
            }
        }
        .aspectRatio(3 / 2, contentMode: .fit)
        .clipped()
    }

    var busyOverlay: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial)
            VStack(spacing: 10) {
                if job.status == .queued {
                    Image(systemName: "clock").font(.system(size: 20, weight: .medium)).foregroundColor(.secondary)
                } else {
                    ProgressView().controlSize(.regular)
                }
                Text(job.stage.isEmpty ? job.status.label : job.stage).font(.callout.weight(.medium))
            }
        }
    }

    var info: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(job.name).font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                    .help(job.name).layoutPriority(1)
                Spacer(minLength: 4)
                StatusPill(status: job.status, compact: !roomy).fixedSize()
            }
            if settings.showDetails && !job.message.isEmpty && roomy {
                Text(job.shortMessage).font(.callout).foregroundColor(.secondary).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true).help(job.message)
            }
            if let rec = job.goodPct {
                RecoveryBar(pct: rec)
                HStack {
                    Text(job.goodLabel)
                    Spacer()
                    if roomy { Text("\(job.spots ?? 0) spots fixed") }
                }.font(.caption.monospacedDigit()).foregroundColor(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: settings.showDetails && roomy ? 118 : 0, alignment: .topLeading)
        .contentShape(Rectangle())
    }
}

struct JobRow: View {
    @ObservedObject var job: Job
    @ObservedObject var store: Store
    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                Color.black.opacity(0.8)
                if let img = job.hasAfter ? job.after : job.before {
                    Image(decorative: img, scale: 1).resizable().aspectRatio(contentMode: .fit)
                }
                if job.status.busy { ProgressView().controlSize(.small) }
            }
            .frame(width: 96, height: 64).clipShape(RoundedRectangle(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 3) {
                Text(job.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Text(job.status.busy ? (job.stage.isEmpty ? job.status.label : job.stage) : job.shortMessage)
                    .font(.callout).foregroundColor(.secondary).lineLimit(1).help(job.message)
            }
            Spacer()
            if let g = job.goodPct {
                VStack(alignment: .trailing, spacing: 4) {
                    Text(String(format: "%.2f%%", g)).font(.callout.monospacedDigit().weight(.medium))
                        .help(job.checkedAgainstPreview ? "Matches the camera's own preview" : "Recovered")
                    RecoveryBar(pct: g).frame(width: 90)
                }
            }
            StatusPill(status: job.status).frame(width: 130, alignment: .trailing)
            if let o = job.output {
                Button { NSWorkspace.shared.activateFileViewerSelecting([o]) } label: { Image(systemName: "folder") }
                    .buttonStyle(.borderless).help("Show in Finder").accessibilityLabel("Show in Finder")
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor).opacity(job.hovered ? 1 : 0.75)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.accentColor, lineWidth: 2).opacity(store.selectedID == job.id ? 1 : 0))
        .onHover { job.hovered = $0 }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { store.openViewer(job) }
        .simultaneousGesture(TapGesture().onEnded { store.select(job) })
        .contextMenu { JobMenu(job: job, store: store) }
        .onDrag { NSItemProvider(contentsOf: job.output ?? job.source) ?? NSItemProvider() }
    }
}

struct JobMenu: View {
    @ObservedObject var job: Job
    @ObservedObject var store: Store
    var body: some View {
        Button("View Larger") { store.openViewer(job) }
        Button("Enhance…") { store.openViewer(job) }
        if let o = job.output {
            Button("Open") { NSWorkspace.shared.open(o) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([o]) }
        }
        Button("Show Original in Finder") { NSWorkspace.shared.activateFileViewerSelecting([job.source]) }
        Divider()
        Button("Repair Again") { store.retry(job) }.disabled(job.status.busy)
        Button("Remove from List") { store.remove(job) }.disabled(job.status.busy)
    }
}

// MARK: - Viewer

struct Viewer: View {
    @ObservedObject var job: Job
    @ObservedObject var store: Store

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()
            HStack(spacing: 0) {
                ZStack {
                    Color.black
                    PhotoCanvas(job: job, mode: canvasMode, before: canvasBefore, after: canvasAfter,
                                overlay: store.showLostAreas && !job.enhancing ? job.damageMap : nil, handleSize: 34,
                                beforeLabel: job.enhancing ? "BEFORE" : "ORIGINAL", afterLabel: job.enhancing ? "ENHANCED" : "REPAIRED")
                        .padding(14)
                }
                Divider()
                inspector.frame(width: 270)
            }
        }
        // fill most of the window, like Photos' detail view
        .frame(width: max(820, store.windowSize.width - 70), height: max(560, store.windowSize.height - 60))
    }

    /// Before/after pairs: repair (original vs repaired), or enhancement (current photo vs enhanced).
    var canvasBefore: CGImage? {
        if job.enhancing { return job.hasAfter ? (job.hiAfter ?? job.after) : (job.hiBefore ?? job.before) }
        return job.hiBefore ?? job.before
    }
    var canvasAfter: CGImage? {
        if job.enhancing { return job.enhanced }
        return job.hasAfter ? (job.hiAfter ?? job.after) : nil
    }
    var canvasMode: Int {
        if canvasAfter == nil { return 0 }
        if job.enhancing && job.geometryChanged { return 2 }      // rotated/flipped: before/after can't line up
        return store.viewerMode
    }
    var afterLabel: String { job.enhancing ? "Enhanced" : "Repaired" }

    var topBar: some View {
        HStack(spacing: 12) {
            Button { store.step(-1) } label: { Image(systemName: "chevron.left") }
                .keyboardShortcut(.leftArrow, modifiers: []).help("Previous photo")
            Button { store.step(1) } label: { Image(systemName: "chevron.right") }
                .keyboardShortcut(.rightArrow, modifiers: []).help("Next photo")
            Text(job.name).font(.headline).lineLimit(1)
            StatusPill(status: job.status)
            Spacer()
            if canvasAfter != nil && !(job.enhancing && job.geometryChanged) {
                Picker("", selection: $store.viewerMode) {
                    Text(job.enhancing ? "Before" : "Original").tag(0)
                    Text("Compare").tag(1)
                    Text(afterLabel).tag(2)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 260)
            }
            Spacer()
            Button("Done") { store.viewerJob = nil }.keyboardShortcut(.cancelAction).buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    var recovered: Double { job.goodPct ?? 100 }

    var inspector: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if job.missingPct != nil {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(recovered >= 99.995 ? "100%" : String(format: "%.2f%%", recovered))
                            .font(.system(size: 34, weight: .bold, design: .rounded))
                        Text(job.checkedAgainstPreview ? "of the photo matches the camera's own preview" : "of the photo recovered").foregroundColor(.secondary)
                        RecoveryBar(pct: recovered)
                    }
                }
                if !job.message.isEmpty { Text(job.message).font(.callout).fixedSize(horizontal: false, vertical: true) }
                if job.damageMap != nil {
                    Toggle(isOn: $store.showLostAreas) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Show lost areas")
                            Text("Red: lost and filled in. Orange: still differs from the camera's preview.").font(.caption).foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }.toggleStyle(.switch)
                }
                EnhancePanel(job: job, store: store)
                Divider()
                VStack(alignment: .leading, spacing: 9) {
                    row("Damaged spots fixed", job.spots.map { "\($0)" })
                    row("Lost area", job.missingPct.map { String(format: "%.3f%%", $0) })
                    row("Colors corrected", job.colorFixedPct >= 0.05 ? String(format: "%.1f%%", job.colorFixedPct) : nil)
                    row("Differs from preview", job.mismatchPct.map { String(format: "%.2f%%", $0) })
                    row("Dimensions", job.pixelSize)
                    row("File size", job.fileSize)
                    row("Repair time", job.seconds.map { String(format: "%.1f s", $0) })
                }
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("ORIGINAL").font(.system(size: 10, weight: .semibold)).foregroundColor(.secondary)
                    Text(job.source.path).font(.caption).textSelection(.enabled).lineLimit(3)
                    if let o = job.output {
                        Text("SAVED TO").font(.system(size: 10, weight: .semibold)).foregroundColor(.secondary).padding(.top, 6)
                        Text(o.path).font(.caption).textSelection(.enabled).lineLimit(3)
                    }
                }
                VStack(spacing: 8) {
                    if let o = job.output {
                        Button { NSWorkspace.shared.open(o) } label: { Label("Open", systemImage: "photo").frame(maxWidth: .infinity) }
                        Button { NSWorkspace.shared.activateFileViewerSelecting([o]) } label: { Label("Show in Finder", systemImage: "folder").frame(maxWidth: .infinity) }
                    }
                    Button { store.retry(job) } label: { Label("Repair Again", systemImage: "arrow.clockwise").frame(maxWidth: .infinity) }
                        .disabled(job.status.busy)
                }.controlSize(.large).padding(.top, 4)
            }
            .padding(18)
        }
    }

    func row(_ k: String, _ v: String?) -> some View {
        HStack { Text(k).foregroundColor(.secondary); Spacer(); Text(v ?? "—").monospacedDigit() }.font(.callout)
    }
}


struct EnhancePanel: View {
    @ObservedObject var job: Job
    @ObservedObject var store: Store

    func bind<T>(_ kp: WritableKeyPath<EnhanceSettings, T>) -> Binding<T> {
        Binding(get: { job.enhance[keyPath: kp] }, set: { job.enhance[keyPath: kp] = $0; store.renderEnhance(job) })
    }

    func slider(_ title: String, _ kp: WritableKeyPath<EnhanceSettings, Double>, _ icon: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Label(title, systemImage: icon).font(.callout)
                Spacer()
                Text(job.enhance[keyPath: kp] == 0 ? "Off" : "\(Int(job.enhance[keyPath: kp] * 100))%")
                    .font(.caption.monospacedDigit()).foregroundColor(.secondary)
            }
            Slider(value: bind(kp), in: 0...1).controlSize(.small)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Divider()
            HStack {
                Text("ENHANCE").font(.system(size: 10, weight: .semibold)).foregroundColor(.secondary)
                Spacer()
                if !job.enhance.isIdentity {
                    Button("Reset") { job.enhance = EnhanceSettings(); store.renderEnhance(job) }
                        .buttonStyle(.borderless).font(.caption)
                }
            }
            HStack {
                Label("Auto light & colour", systemImage: "wand.and.rays").font(.callout)
                Spacer()
                Toggle("Auto light & colour", isOn: bind(\.autoAdjust)).toggleStyle(.switch).labelsHidden()
            }
            slider("Reduce noise", \.denoise, "aqi.low")
            slider("Sharpen", \.sharpen, "triangle.lefthalf.filled")
            slider("Restore faded colours", \.restoreColor, "paintpalette")
            HStack(spacing: 6) {
                Button { job.enhance.rotation -= 1; store.renderEnhance(job) } label: { Image(systemName: "rotate.left") }.help("Rotate left")
                Button { job.enhance.rotation += 1; store.renderEnhance(job) } label: { Image(systemName: "rotate.right") }.help("Rotate right")
                Button { job.enhance.flip.toggle(); store.renderEnhance(job) } label: { Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right") }.help("Flip horizontally")
                Spacer()
            }
            Button {
                store.saveEnhanced(job)
            } label: {
                HStack {
                    if job.savingEnhanced { ProgressView().controlSize(.small) } else { Image(systemName: "square.and.arrow.down") }
                    Text(job.savingEnhanced ? "Saving…" : "Save Enhanced Copy")
                }.frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .tint(job.enhance.isIdentity ? Color.gray.opacity(0.5) : Color.accentColor)
            .disabled(job.enhance.isIdentity || job.savingEnhanced || job.status.busy)
            if let e = job.enhancedOutput {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill").foregroundColor(JobStatus.repaired.tint)
                    Text(e.lastPathComponent).font(.caption).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Show") { NSWorkspace.shared.activateFileViewerSelecting([e]) }.buttonStyle(.borderless).font(.caption)
                }
            }
            Text("Saved as a new full-resolution JPEG with a standard sRGB colour profile. Classic filters — they reduce noise and softness but can't invent lost detail.")
                .font(.caption2).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Drop helper

func loadURLs(_ providers: [NSItemProvider], _ done: @escaping ([URL]) -> Void) {
    let group = DispatchGroup()
    var urls: [URL] = []
    let lock = NSLock()
    for p in providers where p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
        group.enter()
        p.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            defer { group.leave() }
            var url: URL?
            if let d = item as? Data { url = URL(dataRepresentation: d, relativeTo: nil) }
            else if let u = item as? URL { url = u }
            if let u = url { lock.lock(); urls.append(u); lock.unlock() }
        }
    }
    group.notify(queue: .main) { done(urls) }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    var pending: [URL] = []
    var ready = false
    func application(_ application: NSApplication, open urls: [URL]) {
        if ready { Store.shared.add(urls) } else { pending += urls }
    }
    var keyMonitor: Any?
    func applicationDidFinishLaunching(_ notification: Notification) {
        ready = true
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            let store = Store.shared
            guard let w = e.window ?? NSApp.keyWindow, w.attachedSheet == nil, store.viewerJob == nil,
                  !(w.firstResponder is NSText), e.modifierFlags.intersection([.command, .option, .control]).isEmpty,
                  w.identifier?.rawValue.hasPrefix("main") ?? false || w.title.contains("Photo") || w.title.contains("All") || w.title.contains("Repaired") || w.title.contains("Needs") || w.title.contains("Already") || w.title.contains("In Progress")
            else { return e }
            let cols = AppSettings.shared.viewMode == .grid ? store.effectiveColumns : 1
            switch e.keyCode {
            case 123: store.moveSelection(-1); return nil                 // ←
            case 124: store.moveSelection(1); return nil                  // →
            case 126: store.moveSelection(-cols); return nil              // ↑
            case 125: store.moveSelection(cols); return nil               // ↓
            case 49: if let j = store.selectedJob { store.openViewer(j); return nil }          // space: look at it
            case 36, 76: if let j = store.selectedJob { NSWorkspace.shared.open(j.output ?? j.source); return nil }  // return: open file
            case 51, 117:                                                  // delete: remove from list (file untouched)
                if let j = store.selectedJob, !j.status.busy {
                    let list = store.visibleJobs
                    let i = list.firstIndex(where: { $0 === j }) ?? 0
                    let next = i + 1 < list.count ? list[i + 1] : (i > 0 ? list[i - 1] : nil)
                    store.remove(j); store.select(next); return nil
                }
            default: break
            }
            return e
        }
        AppSettings.shared.applyTheme()
        if !pending.isEmpty { Store.shared.add(pending); pending = [] }
        Updater.shared.checkOnLaunch()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

struct PhotoRepairApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene {
        Window("Photo Repair", id: "main") {
            RootView()
        }
        .defaultSize(width: 1320, height: 880)
        .windowToolbarStyle(.unified(showsTitle: true))
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { Updater.shared.check(userInitiated: true) }
            }
            CommandGroup(replacing: .newItem) {
                Button("Add Photos…") { Store.shared.choosePhotos() }.keyboardShortcut("o")
                Button("Change Output Folder…") { AppSettings.shared.chooseOutputFolder() }.keyboardShortcut("o", modifiers: [.command, .shift])
                Button("Open Output Folder") { Store.shared.openOutputFolder() }.keyboardShortcut("o", modifiers: [.command, .option])
                Divider()
                Button("Retry Failed Photos") { Store.shared.retryFailed() }.keyboardShortcut("r")
                Button("Clear Finished") { Store.shared.clearFinished() }.keyboardShortcut("k")
            }
            CommandGroup(after: .toolbar) {
                Button("as Grid") { AppSettings.shared.viewMode = .grid }.keyboardShortcut("1", modifiers: [.command, .option])
                Button("as List") { AppSettings.shared.viewMode = .list }.keyboardShortcut("2", modifiers: [.command, .option])
                Divider()
                Button("More Columns") { AppSettings.shared.columns = min(6, AppSettings.shared.columns + 1) }.keyboardShortcut("-")
                Button("Fewer Columns") { AppSettings.shared.columns = max(1, AppSettings.shared.columns - 1) }.keyboardShortcut("=")
                Menu("Columns") {
                    ForEach(1...6, id: \.self) { n in
                        Button("\(n) Column\(n == 1 ? "" : "s")") { AppSettings.shared.columns = n }
                            .keyboardShortcut(KeyEquivalent(Character("\(n)")), modifiers: .command)
                    }
                }
                Divider()
            }
        }
        Settings { SettingsView() }
    }
}


/// Hosts the update sheet separately from the viewer's sheet (one sheet per view).
struct UpdatePresenter: View {
    @ObservedObject var updater = Updater.shared
    var body: some View {
        Color.clear.sheet(item: $updater.offer) { info in UpdateSheet(info: info) }
    }
}
