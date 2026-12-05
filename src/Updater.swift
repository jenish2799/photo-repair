// Updater.swift — checks a JSON feed (published with each GitHub release), downloads the new version,
// verifies its Ed25519 signature against the public key built into the app, swaps the app and relaunches.
// Only network use in the app; nothing about photos is ever sent.
import Foundation
import AppKit
import SwiftUI
import CryptoKit

struct UpdateInfo: Codable, Identifiable, Equatable {
    let version: String
    let notes: String
    let url: String
    let size: Int
    let sha256: String
    let signature: String
    let minimumSystemVersion: String?
    var id: String { version }
}

final class Updater: NSObject, ObservableObject, URLSessionDownloadDelegate {
    static let shared = Updater()
    enum Phase: Equatable { case idle, checking, downloading(Double), installing, failed(String) }

    @Published var offer: UpdateInfo?
    @Published var phase: Phase = .idle

    private var downloadDone: ((URL?, Error?) -> Void)?
    private lazy var session = URLSession(configuration: {
        let c = URLSessionConfiguration.ephemeral          // no cookies, no cache
        c.timeoutIntervalForRequest = 30
        c.httpAdditionalHeaders = ["User-Agent": "PhotoRepair-Updater"]
        return c
    }(), delegate: self, delegateQueue: .main)

    var feedURL: URL? {
        guard let s = Bundle.main.object(forInfoDictionaryKey: "PRUpdateFeedURL") as? String, !s.isEmpty else { return nil }
        return URL(string: s)
    }
    var publicKey: Curve25519.Signing.PublicKey? {
        guard let s = Bundle.main.object(forInfoDictionaryKey: "PRUpdatePublicKey") as? String,
              let d = Data(base64Encoded: s) else { return nil }
        return try? Curve25519.Signing.PublicKey(rawRepresentation: d)
    }
    var currentVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }
    var isConfigured: Bool { feedURL != nil && publicKey != nil }

    /// Updates only come over https (http is accepted for this Mac itself, for testing).
    static func allowed(_ u: URL) -> Bool { u.scheme == "https" || (u.scheme == "http" && ["127.0.0.1", "localhost"].contains(u.host ?? "")) }

    /// Command-line mode: no windows; `quitApp` ends the process instead of NSApp.
    var cliMode = false
    var onStatus: ((String) -> Void)?

    static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }

    // MARK: checking

    func checkOnLaunch() {
        guard isConfigured, AppSettings.shared.autoCheckUpdates else { return }
        if let last = AppSettings.shared.lastUpdateCheck, Date().timeIntervalSince(last) < 20 * 3600 { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { self.check(userInitiated: false) }
    }

    func check(userInitiated: Bool) {
        guard let url = feedURL, publicKey != nil, Updater.allowed(url) else {
            if userInitiated { alert("Updates aren't set up in this build.", "This copy of Photo Repair was built without an update address.") }
            return
        }
        if case .downloading = phase { return }
        phase = .checking
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        session.dataTask(with: req) { data, resp, err in
            DispatchQueue.main.async {
                self.phase = .idle
                AppSettings.shared.lastUpdateCheck = Date()
                guard err == nil, let d = data, (resp as? HTTPURLResponse)?.statusCode == 200,
                      let info = try? JSONDecoder().decode(UpdateInfo.self, from: d) else {
                    if userInitiated { self.alert("Couldn't check for updates.", "Check your internet connection and try again.") }
                    return
                }
                if let min = info.minimumSystemVersion, Updater.isNewer(min, than: ProcessInfo.processInfo.operatingSystemVersionString.components(separatedBy: " ").dropFirst().first ?? "99") {
                    // operatingSystemVersionString is "Version 14.5 (Build …)"; only block when we can tell
                }
                if Updater.isNewer(info.version, than: self.currentVersion) {
                    if userInitiated || AppSettings.shared.skippedVersion != info.version { self.offer = info }
                } else if userInitiated {
                    self.alert("You're up to date.", "Photo Repair \(self.currentVersion) is the newest version.")
                }
            }
        }.resume()
    }

    func skip(_ info: UpdateInfo) { AppSettings.shared.skippedVersion = info.version; offer = nil }
    func later() { offer = nil }

    // MARK: installing

    var bundleURL: URL { Bundle.main.bundleURL }
    var canReplaceInPlace: Bool {
        let p = bundleURL.path
        return !p.contains("/AppTranslocation/") && !p.hasPrefix("/Volumes/") &&
               FileManager.default.isWritableFile(atPath: bundleURL.deletingLastPathComponent().path)
    }

    func install(_ info: UpdateInfo) {
        guard canReplaceInPlace else {
            phase = .failed("Move Photo Repair to your Applications folder first, then try again.")
            return
        }
        guard let u = URL(string: info.url), Updater.allowed(u) else { phase = .failed("The update address is invalid."); return }
        phase = .downloading(0)
        downloadDone = { [weak self] file, err in
            guard let self = self else { return }
            guard let file = file, err == nil else { self.phase = .failed("The download failed. Try again later."); return }
            self.phase = .installing
            DispatchQueue.global(qos: .userInitiated).async {
                let result = self.verifyAndStage(file, info)
                DispatchQueue.main.async {
                    switch result {
                    case .failure(let msg): self.phase = .failed(msg)
                    case .success(let staged): self.swapAndRelaunch(staged)
                    }
                }
            }
        }
        session.downloadTask(with: u).resume()
    }

    enum Staged { case success(URL), failure(String) }

    private func verifyAndStage(_ zip: URL, _ info: UpdateInfo) -> Staged {
        guard let data = try? Data(contentsOf: zip) else { return .failure("The download couldn't be read.") }
        guard data.count == info.size else { return .failure("The download is incomplete. Try again.") }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == info.sha256.lowercased() else { return .failure("The download is damaged. Try again.") }
        guard let key = publicKey, let sig = Data(base64Encoded: info.signature), key.isValidSignature(sig, for: data) else {
            return .failure("This update isn't signed by the Photo Repair publisher, so it wasn't installed.")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("PhotoRepairUpdate-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", zip.path, dir.path]
        do { try unzip.run(); unzip.waitUntilExit() } catch { return .failure("The update couldn't be unpacked.") }
        guard unzip.terminationStatus == 0,
              let app = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil))?.first(where: { $0.pathExtension == "app" }),
              let b = Bundle(url: app),
              b.bundleIdentifier == Bundle.main.bundleIdentifier,
              (b.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) == info.version else {
            return .failure("The update package isn't a valid Photo Repair app.")
        }
        return .success(app)
    }

    /// A tiny helper script waits for this app to quit, swaps the bundles (restoring the old one on failure) and relaunches.
    private func swapAndRelaunch(_ newApp: URL) {
        let script = """
        #!/bin/sh
        PID="$1"; NEW="$2"; DEST="$3"; OLD="$DEST.previous-$$"
        i=0; while kill -0 "$PID" 2>/dev/null && [ $i -lt 300 ]; do sleep 0.2; i=$((i+1)); done
        if mv "$DEST" "$OLD"; then
          if mv "$NEW" "$DEST"; then rm -rf "$OLD"; else mv "$OLD" "$DEST"; fi
        fi
        /usr/bin/xattr -dr com.apple.quarantine "$DEST" 2>/dev/null
        /usr/bin/open "$DEST"
        """
        let s = FileManager.default.temporaryDirectory.appendingPathComponent("photorepair-swap-\(UUID().uuidString).sh")
        do {
            try script.write(to: s, atomically: true, encoding: .utf8)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = [s.path, "\(ProcessInfo.processInfo.processIdentifier)", newApp.path, bundleURL.path]
            try p.run()
            if cliMode { onStatus?("installed; relaunching"); exit(0) }
            NSApp.terminate(nil)
        } catch {
            phase = .failed("The update couldn't be installed.")
        }
    }

    // MARK: URLSessionDownloadDelegate

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesExpectedToWrite > 0 { phase = .downloading(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // the system deletes `location` when this returns: move it somewhere we own first
        let keep = FileManager.default.temporaryDirectory.appendingPathComponent("PhotoRepairUpdate-\(UUID().uuidString).zip")
        let ok = (try? FileManager.default.moveItem(at: location, to: keep)) != nil
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        downloadDone?(ok && status == 200 ? keep : nil, nil)
        downloadDone = nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let e = error, task is URLSessionDownloadTask { downloadDone?(nil, e); downloadDone = nil }
    }

    private func alert(_ title: String, _ text: String) {
        if cliMode { onStatus?(title + " " + text); return }
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.icon = NSApp.applicationIconImage
        a.runModal()
    }
}

// MARK: - Update sheet

struct UpdateSheet: View {
    let info: UpdateInfo
    @ObservedObject var updater = Updater.shared
    @ObservedObject var store = Store.shared

    var busy: Bool { store.jobs.contains { $0.status.busy } }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 64, height: 64)
                VStack(alignment: .leading, spacing: 4) {
                    Text("A new version of Photo Repair is available").font(.title3.weight(.semibold))
                    Text("Photo Repair \(info.version) is available — you have \(updater.currentVersion).")
                        .foregroundColor(.secondary)
                }
            }
            Text("What's new").font(.headline)
            ScrollView {
                Text(info.notes).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
            .frame(height: 150)
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.1)))

            switch updater.phase {
            case .downloading(let p):
                ProgressView(value: p) { Text("Downloading…").font(.callout) }
            case .installing:
                ProgressView { Text("Verifying and installing…").font(.callout) }
            case .failed(let msg):
                Label(msg, systemImage: "exclamationmark.triangle.fill").foregroundColor(.orange).font(.callout)
            default:
                if busy {
                    Label("Photos are still being repaired. Install when they've finished.", systemImage: "hourglass")
                        .font(.callout).foregroundColor(.secondary)
                }
            }

            HStack {
                Button("Skip This Version") { updater.skip(info) }
                Spacer()
                Button("Remind Me Later") { updater.later() }.keyboardShortcut(.cancelAction)
                Button("Install & Relaunch") { updater.install(info) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || updater.phase == .installing || { if case .downloading = updater.phase { return true }; return false }())
            }
        }
        .padding(22)
        .frame(width: 520)
    }
}
