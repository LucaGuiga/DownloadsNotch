import AppKit
import SwiftUI
import UniformTypeIdentifiers
import Quartz
import CoreWLAN
import CoreLocation
import Carbon.HIToolbox
import AVFoundation
import QuickLookThumbnailing
import EventKit

/// DN_SLOWMO=<n> plays the effects n times slower, for recording them frame by frame.
let slowmo = Double(ProcessInfo.processInfo.environment["DN_SLOWMO"] ?? "") ?? 1
extension Animation {
    var slowed: Animation { slowmo == 1 ? self : speed(1 / slowmo) }
}

// MARK: - Log (~/Library/Logs/DownloadsNotch.log)

func log(_ msg: String) {
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DownloadsNotch.log")
    let line = "\(Date()) \(msg)\n"
    if let h = try? FileHandle(forWritingTo: url) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.closeFile()
    } else {
        try? line.write(to: url, atomically: true, encoding: .utf8)
    }
}

/// Cmd+Z in the open notch undoes the last change made from it: to do edits, trashed downloads,
/// files copied in by a drop. Each entry checks the world still looks like it did right after the change,
/// so it never undoes over something edited elsewhere since.
final class UndoStack {
    static let shared = UndoStack()
    private var entries: [(label: String, undo: () -> Bool)] = []
    func push(_ label: String, _ undo: @escaping () -> Bool) {
        let add = { self.entries.append((label, undo)); if self.entries.count > 50 { self.entries.removeFirst() } }
        if Thread.isMainThread { add() } else { DispatchQueue.main.async(execute: add) }
    }
    /// Returns the label of what was undone, or nil if there was nothing (or it could not be undone).
    func undo() -> String? {
        while let e = entries.popLast() {
            if e.undo() { log("undo: \(e.label)"); return e.label }
            log("undo: skipped \(e.label), changed since")
        }
        return nil
    }
}

/// Puts trashed files back where they were. `moved` maps original location to location in the Trash.
func untrash(_ moved: [URL: URL]) -> Bool {
    var any = false
    for (orig, inTrash) in moved where !FileManager.default.fileExists(atPath: orig.path) {
        if (try? FileManager.default.moveItem(at: inTrash, to: orig)) != nil { any = true }
    }
    return any
}

// MARK: - Model

struct DownloadItem: Identifiable, Equatable {
    let url: URL
    let displayName: String
    let kind: String
    let size: Int64?
    let date: Date          // latest of: added to Downloads, last opened
    let isFolder: Bool
    let isPartial: Bool
    let opened: Date?       // last opened, if ever
    let lastTouch: Date     // latest of: added, opened, previewed or opened from the notch
    var id: URL { url }
}

final class DownloadsModel: ObservableObject {
    @Published var items: [DownloadItem] = []
    var willChange: ((_ old: [DownloadItem], _ new: [DownloadItem]) -> Void)?
    var onTrashed: (() -> Void)?
    @Published var progress: [String: Double] = [:]   // download progress by file name, 0...1
    private var progressToken: Any?
    private var touched: [String: Date] = (UserDefaults.standard.dictionary(forKey: "touched") as? [String: Date]) ?? [:]

    /// Remember that the file was opened, previewed or revealed from the notch (clears the stale fade).
    func markTouched(_ url: URL) {
        touched[url.path] = Date()
        let live = Set(items.map(\.url.path))
        touched = touched.filter { live.contains($0.key) }
        UserDefaults.standard.set(touched, forKey: "touched")
        reload()
    }
    private var loadedOnce = false
    let folder: URL = ProcessInfo.processInfo.environment["DN_FOLDER"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]

    private var source: DispatchSourceFileSystemObject?
    private var pending: DispatchWorkItem?
    private var progressTimer: Timer?
    private var iconCache: [URL: NSImage] = [:]
    // Finder style previews (the photo, a PDF's first page, a video frame) for the tiles.
    // The file type icon shows until one is ready, and stays for files that have no preview.
    private var thumbs: [URL: NSImage] = [:]
    private var thumbStamp: [URL: Date] = [:]   // file version each preview (or failed try) was made for
    private var stamps: [URL: Date] = [:]       // current version (modification date) of each file in Downloads
    private var thumbPublish: DispatchWorkItem?
    static let thumbSide: CGFloat = 64

    static let partialExts: Set<String> = ["crdownload", "download", "part", "partial", "opdownload", "tmp"]

    init() {
        reload()
        watch()
        watchProgress()
    }

    /// Browsers (Chrome, Arc, Safari) publish download progress for files in Downloads; listen for it.
    private func watchProgress() {
        progressToken = Progress.addSubscriber(forFileURL: folder) { [weak self] p in
            // Progress from another app carries its file in userInfo (fileURL is nil on the received copy).
            guard let url = p.fileURL ?? (p.userInfo[.fileURLKey] as? URL) else { return nil }
            let key = Self.baseName(url)
            let obs = p.observe(\.fractionCompleted, options: [.initial, .new]) { p, _ in
                let f = p.fractionCompleted
                DispatchQueue.main.async { self?.progress[key] = f }
            }
            return {
                obs.invalidate()
                DispatchQueue.main.async { self?.progress[key] = nil }
            }
        }
    }

    static func baseName(_ url: URL) -> String {
        partialExts.contains(url.pathExtension.lowercased()) ? url.deletingPathExtension().lastPathComponent
                                                               : url.lastPathComponent
    }

    private func watch() {
        let fd = Darwin.open(folder.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .rename, .delete, .extend, .attrib], queue: .main)
        src.setEventHandler { [weak self] in self?.scheduleReload() }
        src.setCancelHandler { close(fd) }
        src.resume()
        source = src
    }

    private func scheduleReload() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.reload() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    /// When the file was last opened, from Spotlight (the same date Finder shows as "Last opened").
    static func lastOpened(_ url: URL) -> Date? {
        guard let md = MDItemCreate(nil, url.path as CFString) else { return nil }
        return MDItemCopyAttribute(md, kMDItemLastUsedDate) as? Date
    }

    func reload() {
        let keys: [URLResourceKey] = [.fileSizeKey, .totalFileSizeKey, .addedToDirectoryDateKey,
                                      .contentModificationDateKey, .isDirectoryKey, .isPackageKey]
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []

        var newStamps: [URL: Date] = [:]
        let newItems: [DownloadItem] = urls.map { url in
            let v = try? url.resourceValues(forKeys: Set(keys))
            let ext = url.pathExtension.lowercased()
            let partial = Self.partialExts.contains(ext)
            let isFolder = (v?.isDirectory ?? false) && !(v?.isPackage ?? false) && !partial
            if !partial && !isFolder { newStamps[url] = v?.contentModificationDate ?? .distantPast }
            let name = partial ? url.deletingPathExtension().lastPathComponent : url.lastPathComponent
            let size: Int64? = isFolder ? nil : (v?.totalFileSize ?? v?.fileSize).map(Int64.init)
            let added = v?.addedToDirectoryDate ?? v?.contentModificationDate ?? .distantPast
            let opened = partial ? nil : Self.lastOpened(url)
            let date = max(added, opened ?? .distantPast)
            let realExt = partial ? url.deletingPathExtension().pathExtension : url.pathExtension
            let kind = partial ? "Downloading" : isFolder ? "Folder" : realExt.isEmpty ? "File" : realExt.uppercased()
            let touch = max(date, touched[url.path] ?? .distantPast)
            return DownloadItem(url: url, displayName: name, kind: kind, size: size, date: date,
                                isFolder: isFolder, isPartial: partial, opened: opened, lastTouch: touch)
        }
        .sorted { $0.date > $1.date }

        // Drop previews of files that changed (a conversion can reuse the name) or left.
        stamps = newStamps
        for (u, s) in thumbStamp where newStamps[u] != s { thumbStamp[u] = nil; thumbs[u] = nil }

        // Animate changes so remaining tiles glide into place when one is removed or added.
        // A newly arrived file gets a bouncier spring so it drops in.
        let oldIDs = Set(items.map(\.id))
        let arrived = loadedOnce && newItems.contains { !$0.isPartial && !oldIDs.contains($0.id) }
        if newItems != items {
            willChange?(items, newItems)
            withAnimation((arrived ? Animation.spring(response: 0.5, dampingFraction: 0.6)
                                   : .spring(response: 0.42, dampingFraction: 0.82)).slowed) { items = newItems }
        }
        loadedOnce = true

        // While something is still downloading, refresh every second so sizes update.
        let downloading = newItems.contains { $0.isPartial }
        if downloading && progressTimer == nil {
            progressTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.reload() }
        } else if !downloading {
            progressTimer?.invalidate()
            progressTimer = nil
        }
    }

    func icon(for url: URL) -> NSImage {
        if let t = thumbs[url] { return t }
        if let stamp = stamps[url], thumbStamp[url] != stamp { makeThumb(url, stamp: stamp) }
        if let cached = iconCache[url] { return cached }
        let img = NSWorkspace.shared.icon(forFile: url.path)
        iconCache[url] = img
        return img
    }

    /// Ask Quick Look for the preview Finder shows, once per version of the file.
    private func makeThumb(_ url: URL, stamp: Date) {
        thumbStamp[url] = stamp
        let side = Self.thumbSide
        let req = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: side, height: side),
                                               scale: NSScreen.screens.map(\.backingScaleFactor).max() ?? 2,
                                               representationTypes: .thumbnail)
        req.iconMode = true   // Finder's look: a border on photos, a page edge on documents
        QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { [weak self] rep, _ in
            guard let img = rep?.nsImage, img.size.width > 0, img.size.height > 0 else { return }   // no preview: keep the icon
            let square = Self.squared(img, side: side)
            DispatchQueue.main.async {
                guard let self, self.stamps[url] == stamp else { return }   // changed or gone meanwhile
                self.thumbs[url] = square
                self.publishThumbs()
            }
        }
    }

    /// Previews are rarely square; center them on a square canvas so every icon frame keeps their shape.
    static func squared(_ img: NSImage, side: CGFloat) -> NSImage {
        let k = min(side / img.size.width, side / img.size.height)
        let w = img.size.width * k, h = img.size.height * k
        return NSImage(size: NSSize(width: side, height: side), flipped: false) { _ in
            img.draw(in: NSRect(x: (side - w) / 2, y: (side - h) / 2, width: w, height: h)); return true
        }
    }

    /// Redraw once for a burst of finished previews, not once per file.
    private func publishThumbs() {
        guard thumbPublish == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.thumbPublish = nil
            withAnimation(.easeOut(duration: 0.2)) { self?.objectWillChange.send() }
        }
        thumbPublish = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
    }

    func open(_ item: DownloadItem) { NSWorkspace.shared.open(item.url); markTouched(item.url) }
    func reveal(_ item: DownloadItem) { NSWorkspace.shared.activateFileViewerSelecting([item.url]); markTouched(item.url) }
    func openFolder() { NSWorkspace.shared.open(folder) }
    func trash(_ item: DownloadItem) {
        NSWorkspace.shared.recycle([item.url]) { [weak self] done, err in
            if err == nil { self?.onTrashed?() }
            if !done.isEmpty { UndoStack.shared.push("trash \(item.url.lastPathComponent)") { [weak self] in
                defer { self?.reload() }; return untrash(done) } }
            self?.reload()
        }
    }

    static let installerExts: Set<String> = ["dmg", "pkg", "mpkg"]
    /// Installers (.dmg, .pkg) that have been opened at least once.
    var openedInstallers: [DownloadItem] {
        items.filter { Self.installerExts.contains($0.url.pathExtension.lowercased()) && $0.opened != nil && !$0.isPartial }
    }
    func tidyInstallers() {
        let urls = openedInstallers.map(\.url)
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.recycle(urls) { [weak self] done, err in
            log("tidy: trashed \(done.count) installer(s)" + (err.map { ", error \($0)" } ?? ""))
            if !done.isEmpty { self?.onTrashed?() }
            if !done.isEmpty { UndoStack.shared.push("tidy installers") { [weak self] in
                defer { self?.reload() }; return untrash(done) } }
            self?.reload()
        }
    }

    func isInFolder(_ url: URL) -> Bool {
        let file = (url as NSURL).filePathURL ?? url
        return file.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
            == folder.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Copy a file dropped on the notch into Downloads. The original stays where it was.
    func importFile(_ url: URL) {
        let src = (url as NSURL).filePathURL ?? url
        guard !isInFolder(src) else { log("save: skipped \(src.lastPathComponent), already in Downloads"); return }
        let dest = Self.freeURL(in: folder, for: src.lastPathComponent)
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try FileManager.default.copyItem(at: src, to: dest); log("saved \(src.path) -> \(dest.lastPathComponent)")
                self.pushCopyUndo(dest)
            }
            catch { log("save failed \(src.path): \(error)") }
        }
    }

    /// Cmd+Z for a file copied in by a drop: it goes to the Trash.
    private func pushCopyUndo(_ dest: URL) {
        UndoStack.shared.push("copy in \(dest.lastPathComponent)") { [weak self] in
            guard FileManager.default.fileExists(atPath: dest.path) else { return false }
            NSWorkspace.shared.recycle([dest]) { _, _ in self?.reload() }
            return true
        }
    }

    /// A drag item that promises its file instead of handing it over (the screenshot thumbnail does this).
    static func isPromise(_ item: NSPasteboardItem) -> Bool {
        item.types.contains(.init("com.apple.pasteboard.promised-file-content-type"))
            || item.types.contains(.init("com.apple.NSFilePromiseItemMetaData"))
    }

    /// Save a promised drag item into Downloads, right now, while the drag is still alive.
    /// The promise itself can't be collected from a SwiftUI drop (AppKit only allows it inside its own drop call,
    /// and throws anywhere else), but the screenshot thumbnail also carries a link to a temporary copy of the file
    /// and the picture's data. Copy the file if it is there, else write the picture. False if neither worked,
    /// so the drop is refused and the screenshot stays with macOS instead of vanishing.
    func saveDragged(_ item: NSPasteboardItem) -> Bool {
        let fm = FileManager.default
        let suggested = (item.string(forType: .init("com.apple.pasteboard.promised-suggested-file-name"))
            ?? item.string(forType: .init("com.apple.pasteboard.promised-file-name")))?
            .replacingOccurrences(of: "/", with: "-")
        if let s = item.string(forType: .fileURL), let raw = URL(string: s), raw.isFileURL {
            let src = (raw as NSURL).filePathURL ?? raw
            if isInFolder(src) { log("save: \(src.lastPathComponent) is already in Downloads"); return true }
            if fm.fileExists(atPath: src.path) {
                let dest = Self.freeURL(in: folder, for: src.lastPathComponent)
                do { try fm.copyItem(at: src, to: dest); log("saved dragged \(src.path) -> \(dest.lastPathComponent)"); pushCopyUndo(dest); return true }
                catch { log("save failed (dragged \(src.path)): \(error)") }
            } else { log("save: dragged file \(src.path) is not there, trying the picture data") }
        }
        let png = item.data(forType: .png)
            ?? item.data(forType: .tiff).flatMap { NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }
        guard let png else { log("save failed (promise \(suggested ?? "?")): no file and no picture in the drag"); return false }
        var name = suggested ?? "Screenshot \(Self.stampFormatter.string(from: Date())).png"
        if (name as NSString).pathExtension.lowercased() != "png" { name = (name as NSString).deletingPathExtension + ".png" }
        let dest = Self.freeURL(in: folder, for: name)
        do { try png.write(to: dest, options: .withoutOverwriting); log("saved dragged picture -> \(dest.lastPathComponent)"); pushCopyUndo(dest); return true }
        catch { log("save failed (picture \(name)): \(error)"); return false }
    }
    static let stampFormatter: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"; return f }()
    func openTrash() {
        if let t = FileManager.default.urls(for: .trashDirectory, in: .userDomainMask).first {
            NSWorkspace.shared.open(t)
        }
    }
    /// Only files sitting directly in the Downloads folder can be trashed from here.
    func trashIfInFolder(_ url: URL) {
        let file = (url as NSURL).filePathURL ?? url          // drags can carry a file reference URL
        let parent = file.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
        guard parent == folder.resolvingSymlinksInPath().standardizedFileURL.path else {
            log("trash: skipped \(file.path), not in \(folder.path)"); return
        }
        NSWorkspace.shared.recycle([file]) { [weak self] done, err in
            log(err == nil ? "trash: moved \(file.lastPathComponent)" : "trash: failed \(file.path): \(err!)")
            if err == nil { self?.onTrashed?() }
            if !done.isEmpty { UndoStack.shared.push("trash \(file.lastPathComponent)") { [weak self] in
                defer { self?.reload() }; return untrash(done) } }
            self?.reload()
        }
    }
    func copy(_ item: DownloadItem) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([item.url as NSURL])
    }

    /// A free name in `dir`: "name", then "name 2", "name 3"... before the extension. Nothing is overwritten.
    static func freeURL(in dir: URL, for name: String) -> URL {
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var dest = dir.appendingPathComponent(name)
        var n = 2
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = dir.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        return dest
    }

    // MARK: Zip archives

    @Published var converting: [URL: ConvertKind] = [:]  // files being converted right now, and into what
    @Published var convertFailed: [URL: String] = [:]    // files whose conversion just failed, with a short reason
    /// Called on the main thread when a conversion ends, before the list reloads (drives the animation).
    var onConverted: ((_ src: URL, _ kind: ConvertKind, _ result: Result<Converter.Made, Error>, _ placed: [URL]) -> Void)?

    @Published var extracting: Set<URL> = []             // zips being unpacked right now
    @Published var extractFailed: [URL: String] = [:]    // zips that just failed, with a short reason
    /// Called on the main thread right after a zip unpacked, before the list reloads (drives the animation).
    var onExtracted: ((_ zip: URL, _ placed: [URL], _ clean: Bool) -> Void)?

    enum ExtractMode { case folder, clean }

    enum ExtractError: Error {
        case tool(String), empty, move(String)
        var short: String {
            switch self {
            case .tool: return "Couldn't unzip"
            case .empty: return "Zip is empty"
            case .move: return "Couldn't move files"
            }
        }
    }

    static func isZip(_ item: DownloadItem) -> Bool {
        !item.isFolder && !item.isPartial && item.url.pathExtension.lowercased() == "zip"
    }

    /// Unzip a zip sitting in Downloads.
    /// `.folder` keeps the zip and puts what was inside in one folder: the zip's own top folder if it has
    /// exactly one, else a new folder named after the zip.
    /// `.clean` puts the files themselves in Downloads (wrapper folders dropped) and moves the zip to the Trash.
    /// Cmd+Z undoes either one.
    func extract(_ item: DownloadItem, mode: ExtractMode) {
        let zip = item.url
        guard Self.isZip(item), isInFolder(zip), !extracting.contains(zip) else { return }
        extracting.insert(zip)
        extractFailed[zip] = nil
        let dest = folder
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try Self.unpack(zip, into: dest, mode: mode) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.extracting.remove(zip)
                switch result {
                case .failure(let err):
                    log("unzip failed \(zip.lastPathComponent): \(err)")
                    self.extractFailed[zip] = (err as? ExtractError)?.short ?? "Couldn't unzip"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in self?.extractFailed[zip] = nil }
                case .success(let placed):
                    log("unzip \(mode == .clean ? "clean" : "folder") \(zip.lastPathComponent) -> \(placed.map(\.lastPathComponent))")
                    self.onExtracted?(zip, placed, mode == .clean)
                    if mode == .clean {
                        NSWorkspace.shared.recycle([zip]) { [weak self] done, err in
                            if let err { log("unzip: kept \(zip.lastPathComponent), trash failed: \(err)") }
                            UndoStack.shared.push("extract & clean \(zip.lastPathComponent)") { [weak self] in
                                defer { self?.reload() }
                                return Self.undoExtract(placed: placed, zipMoved: done)
                            }
                            self?.reload()
                        }
                    } else {
                        UndoStack.shared.push("unzip \(zip.lastPathComponent)") { [weak self] in
                            defer { self?.reload() }
                            return Self.undoExtract(placed: placed, zipMoved: [:])
                        }
                    }
                }
                self.reload()
            }
        }
    }

    /// Undo for an extract: what it put in Downloads goes to the Trash and a trashed zip comes back.
    static func undoExtract(placed: [URL], zipMoved: [URL: URL]) -> Bool {
        let still = placed.filter { FileManager.default.fileExists(atPath: $0.path) }
        let back = untrash(zipMoved)
        if !still.isEmpty { NSWorkspace.shared.recycle(still) { _, _ in } }
        return back || !still.isEmpty
    }

    /// Unpack into a private temp folder, tidy it, then move the result into `dest`. Returns what landed in `dest`.
    /// ditto keeps every entry inside the temp folder (it neutralises ../ paths and refuses to write through
    /// symlinks), and nothing reaches Downloads until the whole zip unpacked cleanly.
    static func unpack(_ zip: URL, into dest: URL, mode: ExtractMode) throws -> [URL] {
        let fm = FileManager.default
        let tmp = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: dest, create: true)
        defer { try? fm.removeItem(at: tmp) }
        let raw = tmp.appendingPathComponent("raw")

        /// Runs ditto into a fresh `raw`; returns nil on success, else its error text.
        func ditto(_ extra: [String]) throws -> String? {
            try? fm.removeItem(at: raw)
            try fm.createDirectory(at: raw, withIntermediateDirectories: false)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            p.arguments = ["-x", "-k"] + extra + [zip.path, raw.path]
            let errPipe = Pipe()
            p.standardError = errPipe
            p.standardOutput = FileHandle.nullDevice
            try p.run()
            let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            p.waitUntilExit()
            return p.terminationStatus == 0 ? nil : err.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // First pass keeps Mac metadata. Zips with broken __MACOSX entries make that fail, so retry
        // treating them as plain files (removeJunk drops them). That mode skips the quarantine flag,
        // so copy it over from the zip by hand and Gatekeeper still checks anything that came from the web.
        if let first = try ditto([]) {
            if let second = try ditto(["--norsrc"]) {
                throw ExtractError.tool(first + " / without metadata: " + second)
            }
            copyQuarantine(from: zip, into: raw)
        }
        removeJunk(in: raw)

        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey]
        func children(_ dir: URL) -> [URL] {
            ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys)) ?? [])
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        }
        func isPlainFolder(_ u: URL) -> Bool {
            let v = try? u.resourceValues(forKeys: Set(keys))
            return v?.isDirectory == true && v?.isPackage != true && v?.isSymbolicLink != true
        }

        var top = children(raw)
        guard !top.isEmpty else { throw ExtractError.empty }
        var toMove: [URL]
        switch mode {
        case .folder:
            if top.count == 1, isPlainFolder(top[0]) {
                toMove = top
            } else {
                let base = zip.deletingPathExtension().lastPathComponent
                let wrapParent = tmp.appendingPathComponent("wrap")
                try fm.createDirectory(at: wrapParent, withIntermediateDirectories: false)
                let wrap = wrapParent.appendingPathComponent(base.isEmpty ? "Archive" : base)
                try fm.moveItem(at: raw, to: wrap)
                toMove = [wrap]
            }
        case .clean:
            while top.count == 1, isPlainFolder(top[0]) { top = children(top[0]) }   // drop wrapper folders
            guard !top.isEmpty else { throw ExtractError.empty }
            toMove = top
        }

        var placed: [URL] = []
        for src in toMove {
            let to = freeURL(in: dest, for: src.lastPathComponent)
            do { try fm.moveItem(at: src, to: to); placed.append(to) }
            catch {
                log("unzip: placed \(placed.map(\.lastPathComponent)) before failing on \(src.lastPathComponent)")
                throw ExtractError.move("\(error)")
            }
        }
        return placed
    }

    /// Put the zip's "downloaded from the internet" flag on everything extracted into `dir`.
    static func copyQuarantine(from zip: URL, into dir: URL) {
        let name = "com.apple.quarantine"
        let size = getxattr(zip.path, name, nil, 0, 0, 0)
        guard size > 0 else { return }
        var value = [UInt8](repeating: 0, count: size)
        guard getxattr(zip.path, name, &value, size, 0, 0) == size,
              let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else { return }
        for case let u as URL in e { _ = setxattr(u.path, name, value, size, 0, XATTR_NOFOLLOW) }
    }

    /// Mac zip leftovers that nobody wants: __MACOSX folders, ._ resource files, .DS_Store.
    static func removeJunk(in dir: URL) {
        guard let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil) else { return }
        var junk: [URL] = []
        for case let u as URL in e {
            let n = u.lastPathComponent
            if n == "__MACOSX" || n == ".DS_Store" || n.hasPrefix("._") { junk.append(u); e.skipDescendants() }
        }
        for u in junk { try? FileManager.default.removeItem(at: u) }
    }
}

// MARK: - File converter (card below the files in the open notch)

enum ConvertKind: String, CaseIterable, Identifiable {
    case pdf, jpg, png, smaller
    var id: String { rawValue }
    var title: String { self == .smaller ? "Smaller" : rawValue.uppercased() }
    var symbol: String {
        switch self {
        case .pdf: return "doc.richtext"
        case .jpg: return "photo"
        case .png: return "square.on.square.dashed"
        case .smaller: return "arrow.down.right.and.arrow.up.left"
        }
    }
    var tint: Color {
        switch self {
        case .pdf: return Palette.todoOpen
        case .jpg: return Palette.gold
        case .png: return Palette.cyan
        case .smaller: return Palette.violet
        }
    }
    var help: String {
        switch self {
        case .pdf: return "Drop a picture or a document to turn it into a PDF"
        case .jpg: return "Drop a picture (HEIC, PNG...) or a PDF to turn it into JPG"
        case .png: return "Drop a picture or a PDF to turn it into PNG"
        case .smaller: return "Drop any file to shrink it: photos, PDFs and videos get lighter, anything else is zipped"
        }
    }
}

extension DownloadsModel {
    /// Convert a file sitting in Downloads. The new file lands in Downloads and the original goes to the Trash
    /// (Cmd+Z puts it back). "Smaller" changes nothing unless the result is clearly smaller.
    func convert(_ dropped: URL, to kind: ConvertKind) {
        let url = items.first { $0.url.standardizedFileURL == dropped.standardizedFileURL }?.url ?? dropped
        guard isInFolder(url), converting[url] == nil, Converter.supports(url, kind) else {
            log("convert: skipped \(dropped.lastPathComponent) -> \(kind.rawValue)"); return
        }
        converting[url] = kind
        convertFailed[url] = nil
        let folder = self.folder
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let fm = FileManager.default
            let tmp = try? fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: folder, create: true)
            let result: Result<Converter.Made, Error> = Result {
                guard let tmp else { throw Converter.Failure.write }
                return try Converter.make(url, kind, in: tmp)
            }
            DispatchQueue.main.async {
                defer { if let tmp { try? fm.removeItem(at: tmp) } }
                guard let self else { return }
                self.converting[url] = nil
                var placed: [URL] = []
                switch result {
                case .failure(let err):
                    log("convert \(kind.rawValue) \(url.lastPathComponent): \(err)")
                    self.convertFailed[url] = (err as? Converter.Failure)?.short ?? "Couldn't convert"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in self?.convertFailed[url] = nil }
                case .success(let made):
                    // The original goes to the Trash first, so the new file can take its name.
                    var moved: [URL: URL] = [:]
                    var inTrash: NSURL?
                    do { try fm.trashItem(at: url, resultingItemURL: &inTrash); if let t = inTrash as URL? { moved[url] = t } }
                    catch { log("convert: kept \(url.lastPathComponent), trash failed: \(error)") }
                    for f in made.files {
                        let to = Self.freeURL(in: folder, for: f.lastPathComponent)
                        do { try fm.moveItem(at: f, to: to); placed.append(to) }
                        catch { log("convert: could not place \(f.lastPathComponent): \(error)") }
                    }
                    guard !placed.isEmpty else {           // nothing landed: put the original back
                        _ = untrash(moved)
                        self.convertFailed[url] = "Couldn't convert"
                        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in self?.convertFailed[url] = nil }
                        break
                    }
                    log("convert \(kind.rawValue) \(url.lastPathComponent) -> \(placed.map(\.lastPathComponent)) \(made.chip)")
                    UndoStack.shared.push("convert \(url.lastPathComponent)") { [weak self] in
                        defer { self?.reload() }
                        return Self.undoConvert(placed: placed, original: moved)
                    }
                }
                self.onConverted?(url, kind, result, placed)
                self.reload()
            }
        }
    }

    /// Undo for a conversion: the new file goes to the Trash (right away, so its name is free) and the original comes back.
    static func undoConvert(placed: [URL], original: [URL: URL]) -> Bool {
        var any = false
        for p in placed where FileManager.default.fileExists(atPath: p.path) {
            if (try? FileManager.default.trashItem(at: p, resultingItemURL: nil)) != nil { any = true }
        }
        return untrash(original) || any
    }
}

/// The conversions themselves. Everything is written into a private temp folder first; nothing reaches
/// Downloads unless it worked.
enum Converter {
    enum Source { case image, pdf, document, media, folder, other }
    enum Failure: Error {
        case unreadable, locked, tooManyPages(Int), noGain, tool(String), write
        var short: String {
            switch self {
            case .unreadable: return "Couldn't read this file"
            case .locked: return "PDF is password locked"
            case .tooManyPages(let n): return "Too many pages (\(n))"
            case .noGain: return "Already as small as it gets"
            case .tool, .write: return "Couldn't convert"
            }
        }
    }
    /// What a conversion made (still in the temp folder), and the label that rides along with it ("JPG", "-64%").
    struct Made { var files: [URL]; var chip: String }

    static let maxPages = 30
    static let archiveExts: Set<String> = ["zip", "gz", "tgz", "bz2", "xz", "7z", "rar", "dmg", "sit", "sitx", "zst",
                                           "lz", "lzma", "jar", "ipa", "apk", "xip", "pkg", "mpkg"]
    static let lossyAudioExts: Set<String> = ["mp3", "m4a", "aac", "ogg", "opus"]
    static let docTypes: [UTType] = ([.rtf, .rtfd, .flatRTFD, .plainText,
                                      UTType("org.openxmlformats.wordprocessingml.document"),
                                      UTType("com.microsoft.word.doc"),
                                      UTType("org.oasis-open.opendocument.text")] as [UTType?]).compactMap { $0 }
    static let readableImages = Set((CGImageSourceCopyTypeIdentifiers() as? [String]) ?? [])

    static func type(of url: URL) -> UTType? {
        (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType ?? UTType(filenameExtension: url.pathExtension)
    }

    static func source(_ url: URL) -> Source {
        let v = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentTypeKey])
        if let t = v?.contentType ?? UTType(filenameExtension: url.pathExtension) {
            if t.conforms(to: .pdf) { return .pdf }
            if t.conforms(to: .image) { return readableImages.contains(t.identifier) ? .image : .other }
            if docTypes.contains(where: { t.conforms(to: $0) }) { return .document }
            if t.conforms(to: .audiovisualContent) { return .media }
        }
        return v?.isDirectory == true ? .folder : .other
    }

    static func supports(_ url: URL, _ kind: ConvertKind) -> Bool {
        let ext = url.pathExtension.lowercased()
        guard !DownloadsModel.partialExts.contains(ext) else { return false }
        let s = source(url), t = type(of: url)
        switch kind {
        case .pdf: return s == .image || s == .document
        case .jpg: return s == .pdf || (s == .image && t?.conforms(to: .jpeg) != true)
        case .png: return s == .pdf || (s == .image && t?.conforms(to: .png) != true)
        case .smaller: return !archiveExts.contains(ext) && !lossyAudioExts.contains(ext)
        }
    }

    static func make(_ src: URL, _ kind: ConvertKind, in tmp: URL) throws -> Made {
        let base = src.deletingPathExtension().lastPathComponent
        switch (kind, source(src)) {
        case (.pdf, .image):
            let out = tmp.appendingPathComponent(base + ".pdf")
            try imageToPDF(src, out)
            return Made(files: [out], chip: "PDF")
        case (.pdf, .document):
            let out = tmp.appendingPathComponent(base + ".pdf")
            try documentToPDF(src, out)
            return Made(files: [out], chip: "PDF")
        case (.jpg, .image), (.png, .image):
            let out = tmp.appendingPathComponent(base + "." + kind.rawValue)
            let (img, meta) = try readImage(src, maxPixel: nil)
            try write(img, to: out, type: kind == .jpg ? .jpeg : .png, quality: 0.9, meta: meta)
            return Made(files: [out], chip: kind.title)
        case (.jpg, .pdf), (.png, .pdf):
            let files = try pdfToImages(src, base: base, type: kind == .jpg ? .jpeg : .png, ext: kind.rawValue, in: tmp)
            return Made(files: files, chip: kind.title)
        case (.smaller, let s):
            return try shrink(src, s, base: base, in: tmp)
        default:
            throw Failure.unreadable
        }
    }

    // MARK: Pictures

    /// Reads a picture upright (its EXIF rotation applied), scaled down so the long side is at most `maxPixel`.
    /// Also returns the photo details worth keeping (camera, date, place), minus the old size and rotation.
    static func readImage(_ url: URL, maxPixel: Int?) throws -> (CGImage, [CFString: Any]) {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(src) > 0 else {
            throw Failure.unreadable
        }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] ?? [:]
        let w = props[kCGImagePropertyPixelWidth] as? Int ?? 0, h = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        let long = max(w, h) > 0 ? max(w, h) : 16384
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceShouldCacheImmediately: true,
                                     kCGImageSourceThumbnailMaxPixelSize: min(long, maxPixel ?? long)]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { throw Failure.unreadable }
        var meta: [CFString: Any] = [:]
        if var exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            exif[kCGImagePropertyExifPixelXDimension] = nil
            exif[kCGImagePropertyExifPixelYDimension] = nil
            meta[kCGImagePropertyExifDictionary] = exif
        }
        for k in [kCGImagePropertyGPSDictionary, kCGImagePropertyIPTCDictionary] { if let d = props[k] { meta[k] = d } }
        if var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            meta[kCGImagePropertyTIFFDictionary] = tiff
        }
        meta[kCGImagePropertyOrientation] = 1
        return (img, meta)
    }

    static func hasAlphaChannel(_ img: CGImage) -> Bool {
        switch img.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        default: return true
        }
    }

    /// True if any pixel is see-through. Many pictures carry an alpha channel that is fully opaque.
    static func isTransparent(_ img: CGImage) -> Bool {
        guard hasAlphaChannel(img) else { return false }
        let w = img.width, h = img.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data else { return true }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        let px = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        var i = 3
        while i < w * h * 4 { if px[i] < 255 { return true }; i += 4 }
        return false
    }

    /// JPG has no transparency: see-through parts go white (not black).
    static func flatten(_ img: CGImage) -> CGImage {
        guard hasAlphaChannel(img) else { return img }
        let space = img.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let rect = CGRect(x: 0, y: 0, width: img.width, height: img.height)
        guard let ctx = CGContext(data: nil, width: img.width, height: img.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return img }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(rect)
        ctx.draw(img, in: rect)
        return ctx.makeImage() ?? img
    }

    static func write(_ img: CGImage, to url: URL, type: UTType, quality: Double?, meta: [CFString: Any]) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
            throw Failure.write
        }
        var p = meta
        if let quality { p[kCGImageDestinationLossyCompressionQuality] = quality }
        CGImageDestinationAddImage(dest, type == .jpeg ? flatten(img) : img, p as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw Failure.write }
    }

    static func jpegData(_ img: CGImage, quality: Double) -> Data? {
        let d = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(d, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, flatten(img), [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? d as Data : nil
    }

    /// One page, sized like a sheet of Letter paper turned to match the picture. Photos go in as JPG so the
    /// PDF stays small; screenshots and graphics stay sharp (lossless).
    static func imageToPDF(_ src: URL, _ out: URL) throws {
        let (img, _) = try readImage(src, maxPixel: nil)
        var art = img
        if let t = type(of: src), t.conforms(to: .jpeg) || t.conforms(to: .heic) || t.conforms(to: .heif),
           let data = jpegData(img, quality: 0.85), let provider = CGDataProvider(data: data as CFData),
           let jpg = CGImage(jpegDataProviderSource: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) {
            art = jpg
        }
        let w = CGFloat(img.width), h = CGFloat(img.height)
        let (pw, ph): (CGFloat, CGFloat) = h >= w ? (612, 792) : (792, 612)
        let s = min(pw / w, ph / h)
        var box = CGRect(x: 0, y: 0, width: (w * s).rounded(), height: (h * s).rounded())
        guard let ctx = CGContext(out as CFURL, mediaBox: &box, nil) else { throw Failure.write }
        ctx.beginPDFPage(nil)
        ctx.interpolationQuality = .high
        ctx.draw(art, in: box)
        ctx.endPDFPage()
        ctx.closePDF()
    }

    /// Each page becomes a picture at 144 dpi. One page: one picture. More: a folder named after the PDF.
    static func pdfToImages(_ src: URL, base: String, type: UTType, ext: String, in tmp: URL) throws -> [URL] {
        guard let doc = PDFDocument(url: src) else { throw Failure.unreadable }
        if doc.isLocked { throw Failure.locked }
        let n = doc.pageCount
        guard n > 0 else { throw Failure.unreadable }
        guard n <= maxPages else { throw Failure.tooManyPages(n) }
        var dir = tmp
        if n > 1 {
            dir = tmp.appendingPathComponent(base)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        }
        let scale: CGFloat = 2
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        for i in 0..<n {
            guard let page = doc.page(at: i) else { continue }
            let b = page.bounds(for: .cropBox)
            let turned = page.rotation % 180 != 0
            let size = CGSize(width: ((turned ? b.height : b.width) * scale).rounded(),
                              height: ((turned ? b.width : b.height) * scale).rounded())
            guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { throw Failure.write }
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.fill(CGRect(origin: .zero, size: size))
            ctx.scaleBy(x: scale, y: scale)
            page.draw(with: .cropBox, to: ctx)
            guard let img = ctx.makeImage() else { throw Failure.write }
            let name = n == 1 ? "\(base).\(ext)" : "\(base) page \(i + 1).\(ext)"
            try write(img, to: dir.appendingPathComponent(name), type: type, quality: 0.9, meta: [:])
        }
        return [n == 1 ? dir.appendingPathComponent("\(base).\(ext)") : dir]
    }

    // MARK: Documents

    /// Word, RTF and text files, laid out on Letter pages with 0.75 inch margins. AppKit text layout runs on
    /// the main thread.
    static func documentToPDF(_ src: URL, _ out: URL) throws {
        var failure: Error?
        let work = {
            do {
                let text: NSAttributedString
                if let t = type(of: src), t.conforms(to: .plainText) {
                    var enc = String.Encoding.utf8
                    let s = try String(contentsOf: src, usedEncoding: &enc)
                    text = NSAttributedString(string: s, attributes: [.font: NSFont.systemFont(ofSize: 11),
                                                                     .foregroundColor: NSColor.black])
                } else {
                    text = try NSAttributedString(url: src, options: [:], documentAttributes: nil)
                }
                try printPDF(text, to: out)
            } catch { failure = error }
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.sync(execute: work) }
        if let failure { throw failure }
        guard FileManager.default.fileExists(atPath: out.path) else { throw Failure.write }
    }

    static func printPDF(_ text: NSAttributedString, to out: URL) throws {
        let paper = NSSize(width: 612, height: 792), margin: CGFloat = 54
        let info = NSPrintInfo(dictionary: [.jobSavingURL: out])
        info.jobDisposition = .save
        info.paperSize = paper
        info.topMargin = margin; info.bottomMargin = margin
        info.leftMargin = margin; info.rightMargin = margin
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        let width = paper.width - margin * 2
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: width, height: 10))
        view.appearance = NSAppearance(named: .aqua)        // black text, whatever the system look
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.isVerticallyResizable = true
        view.textStorage?.setAttributedString(text)
        if let lm = view.layoutManager, let tc = view.textContainer {
            lm.ensureLayout(for: tc)
            view.setFrameSize(NSSize(width: width, height: max(10, ceil(lm.usedRect(for: tc).height))))
        }
        let op = NSPrintOperation(view: view, printInfo: info)
        op.showsPrintPanel = false
        op.showsProgressPanel = false
        guard op.run() else { throw Failure.write }
    }

    // MARK: Smaller

    static func size(of url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .fileSizeKey, .totalFileSizeKey]
        let v = try? url.resourceValues(forKeys: keys)
        if v?.isDirectory != true { return Int64(v?.totalFileSize ?? v?.fileSize ?? 0) }
        var total: Int64 = 0
        let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys))
        while let u = e?.nextObject() as? URL {
            let uv = try? u.resourceValues(forKeys: keys)
            total += Int64(uv?.totalFileSize ?? uv?.fileSize ?? 0)
        }
        return total
    }

    /// Photos: re-saved lighter (at most 4096 px on the long side). PNGs and other pictures with nothing
    /// see-through become JPG. PDFs: their pictures re-compressed for screen. Videos: HEVC 1080p. Audio: AAC.
    /// Anything else (folders too) is zipped. Kept only if clearly smaller, except folders, which always zip.
    static func shrink(_ src: URL, _ s: Source, base: String, in tmp: URL) throws -> Made {
        let before = size(of: src)
        var out: URL
        switch s {
        case .image:
            let t = type(of: src)
            let (img, meta) = try readImage(src, maxPixel: 4096)
            if t?.conforms(to: .jpeg) == true {
                out = tmp.appendingPathComponent(src.lastPathComponent)
                try write(img, to: out, type: .jpeg, quality: 0.7, meta: meta)
            } else if let t, t.conforms(to: .heic) || t.conforms(to: .heif) {
                out = tmp.appendingPathComponent(src.lastPathComponent)
                try write(img, to: out, type: t, quality: 0.6, meta: meta)
            } else if isTransparent(img) {
                let (small, m) = try readImage(src, maxPixel: 2560)
                out = tmp.appendingPathComponent(base + ".png")
                try write(small, to: out, type: .png, quality: nil, meta: m)
            } else {
                out = tmp.appendingPathComponent(base + ".jpg")
                try write(img, to: out, type: .jpeg, quality: 0.75, meta: meta)
            }
        case .pdf:
            guard let doc = PDFDocument(url: src) else { throw Failure.unreadable }
            if doc.isLocked { throw Failure.locked }
            out = tmp.appendingPathComponent(src.lastPathComponent)
            guard doc.write(to: out, withOptions: [.saveImagesAsJPEGOption: true, .optimizeImagesForScreenOption: true])
            else { throw Failure.write }
        case .media:
            out = try exportMedia(src, base: base, in: tmp)
        default:
            out = tmp.appendingPathComponent(src.lastPathComponent + ".zip")
            try zip(src, to: out)
        }
        let after = size(of: out)
        if s != .folder {
            guard before > 0, after > 0, Double(after) <= Double(before) * 0.92 else { throw Failure.noGain }
        }
        let saved = before > 0 ? Int(((1 - Double(after) / Double(before)) * 100).rounded()) : 0
        return Made(files: [out], chip: saved > 0 ? "−\(saved)%" : "ZIP")
    }

    static func zip(_ src: URL, to out: URL) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", src.path, out.path]
        let errPipe = Pipe()
        p.standardError = errPipe
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw Failure.tool(err) }
    }

    final class Box: @unchecked Sendable { var result: Result<URL, Error> = .failure(Failure.unreadable) }

    /// Video to HEVC 1080p (.mp4), audio to AAC (.m4a). Waits for the export (this runs off the main thread).
    static func exportMedia(_ src: URL, base: String, in tmp: URL) throws -> URL {
        guard #available(macOS 15, *) else { throw Failure.unreadable }
        let box = Box(), done = DispatchSemaphore(value: 0)
        Task.detached {
            do {
                let asset = AVURLAsset(url: src)
                let video = try await !asset.loadTracks(withMediaType: .video).isEmpty
                let out = tmp.appendingPathComponent(base + (video ? ".mp4" : ".m4a"))
                guard let session = AVAssetExportSession(asset: asset, presetName: video ? AVAssetExportPresetHEVC1920x1080
                                                                                         : AVAssetExportPresetAppleM4A)
                else { throw Failure.unreadable }
                try await session.export(to: out, as: video ? .mp4 : .m4a)
                box.result = .success(out)
            } catch { box.result = .failure(error) }
            done.signal()
        }
        done.wait()
        return try box.result.get()
    }
}

// MARK: - UI state and layout

final class NotchState: ObservableObject {
    @Published var expanded = false   // notch grows into one panel (6 or fewer files)
    @Published var split = false      // two drop down panels (more than 6 files)
    @Published var hoveredID: URL?
    @Published var trashTargeted = false   // a file is being dragged over the trash
    var draggingURL: URL?                  // the tile currently being dragged
    var tileFrames: [URL: CGRect] = [:]    // where each tile is on screen, in the "notch" space
    @Published var teleporting: Set<URL> = []   // left tiles hidden until the file arrives
    @Published var rightHidden: Set<URL> = []   // right tiles hidden once the file has left
    @Published var frozenRight: [DownloadItem]? // right panel held still while a teleport plays
    @Published var frozenSingle: [DownloadItem]?   // the single panel's files, held still while it splits
    @Published var merging = false              // the split panels are sliding back into the single panel
    var activeTeleports = 0
    @Published var teleports: [Teleport] = []
    @Published var pulse: Pulse?                // notch briefly widens: a file arrived, or all clean
    @Published var celebrateAt: Date?           // sparkle burst in the empty panel
    @Published var trashFx: TrashFx?            // file crumpling into the trash
    @Published var trashBounce = false
    @Published var saveTargeted = false         // a file from elsewhere is over the notch
    @Published var dragHint = false             // a file is being dragged near the notch
    @Published var soundsOn: Bool = UserDefaults.standard.object(forKey: "sounds") as? Bool ?? true {
        didSet { UserDefaults.standard.set(soundsOn, forKey: "sounds") }
    }
    @Published var showStats: Bool = UserDefaults.standard.object(forKey: "stats") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showStats, forKey: "stats") }
    }
    @Published var showTodos: Bool = UserDefaults.standard.object(forKey: "todos") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showTodos, forKey: "todos") }
    }
    @Published var hoveredZipButton: String?    // which Unzip / Extract & Clean button the pointer is on
    @Published var unzipFx: [UnzipFx] = []      // unzip effects playing
    @Published var unzipHidden: Set<URL> = []   // tiles hidden until their file lands (and the zip while it rips)
    // File converter
    @Published var showConverter: Bool = UserDefaults.standard.object(forKey: "converter") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showConverter, forKey: "converter") }
    }
    @Published var convertTarget: ConvertKind?      // the format well a file is held over
    @Published var dragKinds: Set<ConvertKind>?     // while a tile is dragged: what it can become (nil: no drag)
    @Published var convertFx: [ConvertFx] = []      // converted files flying back to their tiles
    @Published var convertHidden: Set<URL> = []     // new tiles hidden until their file lands
    @Published var convertNote: ConvertNote?        // last result, shown under the wells
    var wellFrames: [ConvertKind: CGRect] = [:]     // where each well is, in the "notch" space
    var onTrashDrop: ((NSImage) -> Void)?
    var onAction: (() -> Void)?       // a file was opened or revealed
    var onDismiss: (() -> Void)?      // clicked empty space around the split panels
}

enum Layout {
    static let perPanel = 6
    static let columns = 3
    static let tileHeight: CGFloat = 116                     // icon, name (up to 2 lines), type and size, last opened
    static let spacing: CGFloat = 6
    static let gridHeight = tileHeight * 2 + spacing          // two rows of tiles

    static let notchWidth: CGFloat = 540                      // single panel from the notch
    static func notchExpanded(_ notch: CGSize) -> CGSize {
        CGSize(width: notchWidth, height: notch.height + 4 + gridHeight + 14)
    }

    static let panelWidth: CGFloat = 420                      // each split panel
    static let panelHeader: CGFloat = 36
    static let panelHeight = panelHeader + gridHeight + 12
    static let panelGap: CGFloat = 18
    static let panelTopGap: CGFloat = 8                       // space below the menu bar
    static func splitBottom(_ notch: CGSize) -> CGFloat { notch.height + panelTopGap + panelHeight }

    static let wing: CGFloat = 40                             // notch side extensions for a pulse
    static let dlWing: CGFloat = 48                           // notch side extensions while downloading
    static let countWing: CGFloat = 36                        // always on download count, left of the notch
    static let dlBar: CGFloat = 7                             // extra notch height for the download bar
    static let dropCard = CGSize(width: 460, height: 132)     // drop-to-save box below the panels
    static let trashSize: CGFloat = 46
    static let trashGap: CGFloat = 10                         // space above the trash bubble
    // File converter: below the files, between the to do side and the trash bubble.
    static let converterSize = CGSize(width: 224, height: 126)
    static let converterX: CGFloat = -(trashSize / 2 + 22 + converterSize.width / 2)   // center, from the screen's center

    // System stats panel, to the right of the files.
    static var statsWidth: CGFloat = 300                      // shrunk in buildPanel on narrow screens
    static let statsHeight: CGFloat = 535
    static func statsTop(_ notch: CGSize) -> CGFloat { notch.height + panelTopGap }
    /// Center of the stats panel, measured from the screen's center.
    static func statsX(split: Bool) -> CGFloat {
        (split ? panelGap / 2 + panelWidth : notchWidth / 2) + panelGap + statsWidth / 2
    }
}

// MARK: - Views

struct NotchShape: Shape {
    var radius: CGFloat
    var animatableData: CGFloat {
        get { radius }
        set { radius = newValue }
    }
    func path(in r: CGRect) -> Path {
        var p = Path()
        let rad = min(radius, r.height / 2, r.width / 2)
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - rad))
        p.addQuadCurve(to: CGPoint(x: r.maxX - rad, y: r.maxY), control: CGPoint(x: r.maxX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX + rad, y: r.maxY))
        p.addQuadCurve(to: CGPoint(x: r.minX, y: r.maxY - rad), control: CGPoint(x: r.minX, y: r.maxY))
        p.closeSubpath()
        return p
    }
}

struct Teleport: Identifiable {
    let id = UUID()
    let url: URL
    let icon: NSImage
    let from: CGPoint
    let to: CGPoint
    var sourceOpen = false
    var destOpen = false
    var ghostAtDest = false
    var ghostShown = true
}

struct Pulse: Identifiable, Equatable {
    enum Kind { case arrival, clean }
    let id = UUID()
    let kind: Kind
    let icon: NSImage?
    let start = Date()
    static func == (a: Pulse, b: Pulse) -> Bool { a.id == b.id }
}

struct TrashFx: Identifiable, Equatable {
    let id = UUID()
    let icon: NSImage
    var phase = 0
    static func == (a: TrashFx, b: TrashFx) -> Bool { a.id == b.id && a.phase == b.phase }
}

/// Unzip effect: a zipper runs down the zip, it rips open with a flash, and the files inside fly out on
/// glowing arcs to their new tiles. Extract & Clean: the empty shell falls apart. Unzip: it zips back up
/// and glides to its new spot. Times are seconds from `start`.
struct UnzipFx: Identifiable {
    struct Flyer: Identifiable {
        let id = UUID()
        let url: URL
        let icon: NSImage
        let to: CGPoint
        let delay: Double
    }
    let id = UUID()
    var start = Date()
    let zip: URL
    let zipIcon: NSImage
    let from: CGPoint
    let clean: Bool
    var zipTo: CGPoint?          // Unzip only: where the zip's tile sits once the new files are in
    var flyers: [Flyer] = []

    static let rip = 0.14        // zipper reaches the bottom, the icon tears open
    static let launch0 = 0.18    // first file leaves
    static let stagger = 0.055
    static let flight = 0.44
    static let maxFlyers = 8

    func launch(_ f: Flyer) -> Double { Self.launch0 + f.delay }
    func land(_ f: Flyer) -> Double { launch(f) + Self.flight }
    var lastDelay: Double { flyers.last?.delay ?? 0 }
    var closeAt: Double { Self.launch0 + lastDelay + 0.1 }       // Unzip: halves start zipping back up
    var zipLand: Double { closeAt + 0.12 + 0.26 }
    var duration: Double { max(Self.launch0 + lastDelay + Self.flight, clean ? 0.7 : zipLand) + 0.35 }
}

/// Sounds load and play on a background queue, so they never hold up an animation.
enum Sound {
    static let names = ["Tink", "Bottle", "Blow", "Glass", "Pop"]
    private static let queue = DispatchQueue(label: "notch.sound", qos: .userInitiated)
    private static var cache: [String: NSSound] = [:]

    /// Load every sound and start the audio system once at launch (silently).
    static func warmUp() {
        queue.async {
            for n in names { cache[n] = NSSound(named: NSSound.Name(n)) }
            if let s = cache[names[0]]?.copy() as? NSSound { s.volume = 0; s.play() }
        }
    }

    static func play(_ name: String, _ on: Bool, volume: Float = 0.35) {
        guard on else { return }
        queue.async {
            let base = cache[name] ?? NSSound(named: NSSound.Name(name))
            cache[name] = base
            guard let s = base?.copy() as? NSSound else { return }
            s.volume = volume
            s.play()
        }
    }
}

enum Palette {
    static let cyan = Color(red: 0.35, green: 0.85, blue: 1)
    static let violet = Color(red: 0.62, green: 0.4, blue: 1)
    static let green = Color(red: 0.35, green: 0.9, blue: 0.5)
    static let todoOpen = Color(red: 1.0, green: 0.42, blue: 0.40)   // to do: not done (red)
    static let todoDone = Color(red: 0.38, green: 0.66, blue: 1.0)   // to do: checked (blue)
    static let todoFar = Color(red: 0.35, green: 0.85, blue: 1.0)    // to do: far out, shown early by the project rule (light cyan)
    static let gold = Color(red: 1, green: 0.84, blue: 0.35)
}

/// A one-shot burst of sparkles flying outward from the center.
struct SparkleBurst: View {
    let start: Date
    var radius: CGFloat = 46
    var body: some View {
        TimelineView(.animation) { ctx in
            let t = min(1, ctx.date.timeIntervalSince(start) / 0.9)
            let e = 1 - pow(1 - t, 3)
            ZStack {
                ForEach(0..<12, id: \.self) { i in
                    let a = Double(i) / 12 * 2 * .pi + (i.isMultiple(of: 2) ? 0 : 0.2)
                    let r = radius * (i.isMultiple(of: 3) ? 1 : 0.75) * e
                    Image(systemName: i.isMultiple(of: 2) ? "sparkle" : "circle.fill")
                        .font(.system(size: i.isMultiple(of: 2) ? 10 : 4))
                        .foregroundColor([Palette.gold, Palette.cyan, Palette.green][i % 3])
                        .offset(x: cos(a) * r, y: sin(a) * r)
                        .scaleEffect(1 - t * 0.5)
                        .opacity(1 - t)
                }
            }
        }
        .frame(width: radius * 2 + 20, height: radius * 2 + 20)
        .allowsHitTesting(false)
    }
}

/// Ring around a downloading file's icon: fills with progress, or spins if progress is unknown.
struct ProgressRing: View {
    let fraction: Double?
    var body: some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.12), lineWidth: 3)
            if let f = fraction {
                Circle().trim(from: 0, to: max(0.02, f))
                    .stroke(AngularGradient(colors: [Palette.cyan, Palette.violet, Palette.cyan], center: .center),
                            style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.easeOut(duration: 0.4), value: f)
            } else {
                TimelineView(.animation) { ctx in
                    Circle().trim(from: 0, to: 0.28)
                        .stroke(Palette.cyan, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1) * 360))
                }
            }
        }
        .frame(width: 58, height: 58)
        .shadow(color: Palette.cyan.opacity(0.6), radius: 4)
    }
}

/// The notch briefly grows wings: the new file's icon and a download arrow, or sparkles and a check.
/// A small black extension on the left of the closed notch showing how many files are in Downloads.
struct CountWing: View {
    let count: Int
    let todoOpen: Int?      // nil when the to do list is turned off
    let todoSoon: Int       // Coming up events (gold), so a day with only events doesn't read as empty
    var meeting = MeetingAlert.none   // a gold glow behind that number: still today, breathing when it's near
    let todoDone: Int
    let notch: CGSize
    var body: some View {
        let tuck: CGFloat = 12                     // part hidden under the notch, so the join is seamless
        let slot: CGFloat = 22                     // one number (fits 3 digits)
        let width = todoOpen == nil ? Layout.countWing : Layout.countWing + slot * 3
        HStack(spacing: 0) {
            if let todoOpen {
                num(todoOpen, Palette.todoOpen).frame(width: slot)
                num(todoSoon, Palette.gold).frame(width: slot)
                    .background {
                        if meeting != .none {
                            GoldBreath(shape: Capsule().fill(Palette.gold.opacity(0.55)).frame(width: 18, height: 14).blur(radius: 4),
                                       pulse: meeting == .soon)
                        }
                    }
                num(todoDone, Palette.todoDone).frame(width: slot)
            }
            num(count, .white.opacity(0.85)).frame(width: todoOpen == nil ? Layout.countWing : slot + 6)
        }
            .frame(width: width, height: notch.height, alignment: .trailing)
            .padding(.trailing, tuck)
            .background(UnevenRoundedRectangle(bottomLeadingRadius: 10, style: .continuous).fill(Color.black))
            .offset(x: -(notch.width / 2 + width / 2 - tuck / 2))
            .allowsHitTesting(false)
    }
    private func num(_ n: Int, _ c: Color) -> some View {
        Text("\(n)")
            .font(.system(size: 12, weight: .semibold).monospacedDigit())
            .foregroundColor(c)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
    }
}

struct PulseWings: View {
    let pulse: Pulse
    let height: CGFloat
    var body: some View {
        HStack(spacing: 0) {
            Group {
                if pulse.kind == .arrival, let icon = pulse.icon {
                    Image(nsImage: icon).resizable().frame(width: 22, height: 22)
                } else {
                    Image(systemName: "sparkles").font(.system(size: 14, weight: .semibold)).foregroundColor(Palette.gold)
                }
            }
            .frame(width: Layout.wing)
            Spacer(minLength: 0)
            Group {
                if pulse.kind == .arrival {
                    Image(systemName: "arrow.down.circle.fill").font(.system(size: 15)).foregroundColor(Palette.cyan)
                } else {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 15)).foregroundColor(Palette.green)
                }
            }
            .frame(width: Layout.wing)
        }
        .frame(height: height)
        .padding(.horizontal, 2)
    }
}

/// While downloading: the file's icon and percent on the notch, with a progress bar under it.
struct DownloadWings: View {
    let items: [DownloadItem]
    let fraction: Double?
    let icon: NSImage
    let height: CGFloat
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ZStack(alignment: .bottomTrailing) {
                    Image(nsImage: icon).resizable().frame(width: 20, height: 20)
                    if items.count > 1 {
                        Text("\(items.count)")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 3)
                            .background(Capsule().fill(Palette.cyan))
                            .offset(x: 5, y: 3)
                    }
                }
                .frame(width: Layout.dlWing)
                Spacer(minLength: 0)
                Group {
                    if let f = fraction {
                        Text("\(Int(f * 100))%")
                            .font(.system(size: 11, weight: .semibold).monospacedDigit())
                            .foregroundColor(Palette.cyan)
                    } else {
                        ProgressRing(fraction: nil).scaleEffect(0.26).frame(width: 16, height: 16)
                    }
                }
                .frame(width: Layout.dlWing)
            }
            .frame(height: height)
            DownloadBar(fraction: fraction)
                .frame(height: 3)
                .padding(.horizontal, 16)
                .padding(.top, 2)
        }
        .padding(.horizontal, 2)
    }
}

struct DownloadBar: View {
    let fraction: Double?
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.15))
                if let f = fraction {
                    Capsule()
                        .fill(LinearGradient(colors: [Palette.cyan, Palette.violet], startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(4, g.size.width * f))
                        .animation(.easeOut(duration: 0.4), value: f)
                } else {
                    // Unknown progress: a glowing segment sweeps across.
                    TimelineView(.animation) { ctx in
                        let t = ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4
                        Capsule().fill(Palette.cyan)
                            .frame(width: g.size.width * 0.28)
                            .offset(x: (g.size.width * 1.28) * t - g.size.width * 0.28)
                    }
                    .frame(width: g.size.width, alignment: .leading)   // clip to the whole bar, not the segment
                    .clipShape(Capsule())
                }
            }
        }
        .shadow(color: Palette.cyan.opacity(0.6), radius: 3)
    }
}

/// Shown while a file is dragged near the top: a big target well below the screen edge,
/// so the drop happens before the pointer reaches the top (which would open Mission Control).
struct DropHereOverlay: View {
    let active: Bool
    var body: some View {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(Color.black)
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Palette.cyan.opacity(active ? 1 : 0.7),
                              style: StrokeStyle(lineWidth: active ? 3 : 2, dash: active ? [] : [7, 6])))
            .overlay {
                VStack(spacing: 6) {
                    TimelineView(.animation) { ctx in
                        let bob = sin(ctx.date.timeIntervalSinceReferenceDate * 5) * 4
                        Image(systemName: "arrow.down.doc.fill")
                            .font(.system(size: 30))
                            .foregroundColor(Palette.cyan)
                            .offset(y: active ? 2 : bob)
                    }
                    Text(active ? "Let go to save to Downloads" : "Drop here to save to Downloads")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white)
                    Text("No need to reach the top of the screen")
                        .font(.system(size: 10.5))
                        .foregroundColor(.white.opacity(0.55))
                }
            }
            .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
            .scaleEffect(active ? 1.03 : 1)
            .animation(.spring(response: 0.3, dampingFraction: 0.6), value: active)
            .allowsHitTesting(false)
    }
}

/// Drop files from anywhere onto the notch to copy them into Downloads.
struct SaveDrop: DropDelegate {
    let model: DownloadsModel
    let state: NotchState
    func validateDrop(info: DropInfo) -> Bool {
        state.draggingURL == nil && info.hasItemsConforming(to: [.fileURL])
    }
    func dropEntered(info: DropInfo) {
        state.saveTargeted = true
        log("save drop: entered, accepts \(validateDrop(info: info)) (tile drag \(state.draggingURL != nil), file \(info.hasItemsConforming(to: [.fileURL])))")
    }
    func dropExited(info: DropInfo) { state.saveTargeted = false; log("save drop: left without dropping") }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .copy) }
    func performDrop(info: DropInfo) -> Bool {
        state.saveTargeted = false
        // Read the drag itself, item by item. Promised items (the screenshot thumbnail) are saved now, while
        // the drag still holds them; plain files are copied as before.
        let pb = NSPasteboard(name: .drag)
        let items = pb.pasteboardItems ?? []
        log("save drop: \(items.count) item(s), types \(pb.types?.map(\.rawValue) ?? [])")
        if !items.isEmpty {
            var took = false
            for item in items {
                if DownloadsModel.isPromise(item) { if model.saveDragged(item) { took = true } }
                else if let s = item.string(forType: .fileURL), let u = URL(string: s), u.isFileURL { model.importFile(u); took = true }
            }
            if !took { log("save drop: nothing saved, drop refused") }
            return took
        }
        let providers = info.itemProviders(for: [.fileURL])
        guard !providers.isEmpty else { log("save drop: nothing readable"); return false }
        for p in providers {
            p.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, err in
                var url: URL?
                if let d = item as? Data { url = URL(dataRepresentation: d, relativeTo: nil) }
                else if let u = item as? URL { url = u }
                if let url { DispatchQueue.main.async { model.importFile(url) } }
                else { log("save drop: could not read file (\(String(describing: err)))") }
            }
        }
        return true
    }
}

struct TileFramesKey: PreferenceKey {
    static var defaultValue: [URL: CGRect] = [:]
    static func reduce(value: inout [URL: CGRect], nextValue: () -> [URL: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

/// A spinning glowing ring the file disappears into, or comes out of.
struct PortalView: View {
    let open: Bool
    var colors: [Color] = [Color(red: 0.35, green: 0.85, blue: 1), Color(red: 0.62, green: 0.4, blue: 1),
                           Color(red: 1, green: 0.45, blue: 0.85)]
    var size: CGFloat = 68

    var body: some View {
        TimelineView(.animation) { ctx in
            let spin = ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1) * 360
            ZStack {
                Circle().fill(RadialGradient(colors: [colors[0].opacity(0.55), colors[1].opacity(0.25), .clear],
                                             center: .center, startRadius: 0, endRadius: size / 2))
                Circle().strokeBorder(AngularGradient(colors: [colors[0], colors[1], colors[2], colors[0]],
                                                      center: .center), lineWidth: 3)
                    .rotationEffect(.degrees(spin))
                Circle().strokeBorder(AngularGradient(colors: [.white.opacity(0.9), .clear, .white.opacity(0.6), .clear],
                                                      center: .center), lineWidth: 1.2)
                    .padding(9)
                    .rotationEffect(.degrees(-spin * 1.6))
            }
        }
        .frame(width: size, height: size)
        .shadow(color: colors[0].opacity(0.8), radius: 12)
        .scaleEffect(open ? 1 : 0.01)
        .opacity(open ? 1 : 0)
    }
}

struct TeleportLayer: View {
    @ObservedObject var state: NotchState
    var body: some View {
        ZStack {
            ForEach(state.teleports) { t in
                PortalView(open: t.sourceOpen).position(t.from)
                PortalView(open: t.destOpen).position(t.to)
                Image(nsImage: t.icon)
                    .resizable()
                    .frame(width: 48, height: 48)
                    .brightness(t.ghostShown ? 0 : 0.5)
                    .scaleEffect(t.ghostShown ? 1 : 0.05)
                    .rotationEffect(.degrees(t.ghostShown ? 0 : (t.ghostAtDest ? -240 : 240)))
                    .opacity(t.ghostShown ? 1 : 0)
                    .position(t.ghostAtDest ? t.to : t.from)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }
}

enum Ease {
    static func clamp(_ x: Double) -> Double { min(1, max(0, x)) }
    static func out(_ x: Double) -> Double { 1 - pow(1 - clamp(x), 3) }
    static func inn(_ x: Double) -> Double { pow(clamp(x), 3) }
    static func inOut(_ x: Double) -> Double {
        let x = clamp(x); return x < 0.5 ? 4 * x * x * x : 1 - pow(-2 * x + 2, 3) / 2
    }
    static func back(_ x: Double) -> Double {            // overshoots a little, then settles
        let x = clamp(x), c1 = 1.70158, c3 = c1 + 1
        return 1 + c3 * pow(x - 1, 3) + c1 * pow(x - 1, 2)
    }
}

/// Draws every unzip effect in progress, above the tiles.
struct UnzipLayer: View {
    @ObservedObject var state: NotchState
    var body: some View {
        ZStack {
            if state.expanded || state.split {
                ForEach(state.unzipFx) { fx in
                    TimelineView(.animation) { ctx in
                        UnzipFrame(fx: fx, t: ctx.date.timeIntervalSince(fx.start))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }
}

/// One frame of the unzip effect at `t` seconds. Depends only on `t`, so DN_RENDER_UNZIP can draw a filmstrip.
struct UnzipFrame: View {
    let fx: UnzipFx
    let t: Double

    static let sparkColors = [Palette.gold, Palette.cyan, Palette.green, Palette.violet]

    func lerp(_ a: CGPoint, _ b: CGPoint, _ e: Double) -> CGPoint {
        CGPoint(x: a.x + (b.x - a.x) * e, y: a.y + (b.y - a.y) * e)
    }
    /// Point on the arc from `a` to `b` (a curve that rises above both).
    func arc(_ a: CGPoint, _ b: CGPoint, _ e: Double, lift: CGFloat = 50) -> CGPoint {
        let c = CGPoint(x: (a.x + b.x) / 2, y: min(a.y, b.y) - lift - abs(b.x - a.x) * 0.12)
        let u = 1 - e
        return CGPoint(x: u * u * a.x + 2 * u * e * c.x + e * e * b.x,
                       y: u * u * a.y + 2 * u * e * c.y + e * e * b.y)
    }

    var body: some View {
        ZStack {
            halo
            rings
            sparks
            if fx.clean { dust }
            shell
            zipper
            ForEach(Array(fx.flyers.enumerated()), id: \.element.id) { i, f in flyer(f, i) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // Soft light behind the zip: builds while the zipper runs, flashes on the rip, then fades.
    var halo: some View {
        let p = t / UnzipFx.rip
        let o = t < UnzipFx.rip ? 0.45 * Ease.clamp(p) : 0.95 * (1 - Ease.clamp((t - UnzipFx.rip) / 0.35))
        let s = t < UnzipFx.rip ? 0.7 + 0.2 * Ease.clamp(p) : 0.9 + 0.5 * Ease.out((t - UnzipFx.rip) / 0.35)
        return Circle()
            .fill(RadialGradient(colors: [.white.opacity(0.9), Palette.cyan.opacity(0.6), Palette.violet.opacity(0.25), .clear],
                                 center: .center, startRadius: 0, endRadius: 50))
            .frame(width: 100, height: 100)
            .scaleEffect(s)
            .opacity(o)
            .position(fx.from)
    }

    // Two shockwaves out of the rip.
    var rings: some View {
        ZStack {
            ForEach(0..<2, id: \.self) { k in
                let g = Ease.clamp((t - UnzipFx.rip - Double(k) * 0.07) / 0.4)
                let e = Ease.out(g)
                Circle()
                    .stroke(k == 0 ? AnyShapeStyle(AngularGradient(colors: [Palette.cyan, Palette.violet, Color(red: 1, green: 0.45, blue: 0.85), Palette.cyan], center: .center))
                                   : AnyShapeStyle(Color.white.opacity(0.8)),
                            lineWidth: (k == 0 ? 3.5 : 1.5) * (1 - g) + 0.3)
                    .frame(width: 34 + 130 * e, height: 34 + 130 * e)
                    .opacity(g > 0 && g < 1 ? 1 - g : 0)
                    .position(fx.from)
            }
        }
    }

    // Sparkles thrown out by the rip.
    var sparks: some View {
        let s = Ease.clamp((t - UnzipFx.rip) / 0.6)
        let e = Ease.out(s)
        return ZStack {
            ForEach(0..<14, id: \.self) { i in
                let a = Double(i) / 14 * 2 * .pi + (i.isMultiple(of: 2) ? 0.15 : -0.1)
                let r = 58 * (i.isMultiple(of: 3) ? 1 : 0.72) * e
                Image(systemName: i.isMultiple(of: 2) ? "sparkle" : "circle.fill")
                    .font(.system(size: i.isMultiple(of: 2) ? 11 : 4))
                    .foregroundColor(Self.sparkColors[i % 4])
                    .scaleEffect(1 - s * 0.6)
                    .opacity(s > 0 && s < 1 ? 1 - s : 0)
                    .position(x: fx.from.x + cos(a) * r, y: fx.from.y + sin(a) * r)
            }
        }
    }

    // Extract & Clean: the empty shell crumbles into dust that drifts down.
    var dust: some View {
        let s = Ease.clamp((t - 0.24) / 0.55)
        let e = Ease.out(s)
        return ZStack {
            ForEach(0..<12, id: \.self) { i in
                let a = .pi * (0.1 + 0.8 * Double((i * 7) % 12) / 11)      // spread across the lower half
                let reach = 0.45 + 0.55 * Double((i * 5) % 12) / 11         // uneven, so it scatters
                Circle()
                    .fill(Color.white.opacity(i.isMultiple(of: 2) ? 0.55 : 0.3))
                    .frame(width: i.isMultiple(of: 3) ? 4 : 2.5, height: i.isMultiple(of: 3) ? 4 : 2.5)
                    .position(x: fx.from.x + cos(a) * 36 * reach * e,
                              y: fx.from.y + sin(a) * 18 * reach * e + (22 + 14 * reach) * s * s)
                    .opacity(s > 0 && s < 1 ? 1 - s : 0)
            }
        }
    }

    // The zip itself: whole while the zipper runs, then two halves.
    @ViewBuilder var shell: some View {
        let icon = Image(nsImage: fx.zipIcon).resizable()
        if t < UnzipFx.rip {
            let p = Ease.clamp(t / UnzipFx.rip)
            icon.frame(width: 48, height: 48)
                .scaleEffect(1 + 0.1 * p)
                .brightness(0.25 * p)
                .offset(x: sin(t * 130) * 1.8 * p)
                .position(fx.from)
        } else if fx.clean {
            let open = Ease.out((t - UnzipFx.rip) / 0.1)
            let d = Ease.clamp((t - 0.24) / 0.42)
            ForEach([-1.0, 1.0], id: \.self) { side in
                half(icon, side)
                    .rotationEffect(.degrees(side * (20 * open + 75 * d)), anchor: .bottom)
                    .scaleEffect(1 - 0.4 * d)
                    .brightness(-0.35 * d)
                    .offset(x: side * (14 * open + 12 * d), y: 28 * Ease.inn(d))
                    .opacity((1 - d) * (1 - d))
                    .position(fx.from)
            }
        } else if t < fx.zipLand {
            let open = Ease.out((t - UnzipFx.rip) / 0.1) * (1 - Ease.back((t - fx.closeAt) / 0.12))
            let tr = Ease.inOut((t - fx.closeAt - 0.12) / 0.26)
            let at = arc(fx.from, fx.zipTo ?? fx.from, tr, lift: 18)
            ForEach([-1.0, 1.0], id: \.self) { side in
                half(icon, side)
                    .rotationEffect(.degrees(side * 20 * open), anchor: .bottom)
                    .offset(x: side * 14 * open)
                    .position(at)
            }
        }
    }

    func half(_ icon: Image, _ side: Double) -> some View {
        icon.frame(width: 48, height: 48)
            .mask(alignment: side < 0 ? .leading : .trailing) { Rectangle().frame(width: 24) }
            .frame(width: 48, height: 48)
            .shadow(color: Palette.cyan.opacity(0.6), radius: 6)
    }

    // The zipper: a bright line with a pull tab running down the middle of the icon.
    @ViewBuilder var zipper: some View {
        let p = Ease.out(t / UnzipFx.rip)
        let fade = 1 - Ease.clamp((t - UnzipFx.rip) / 0.08)
        if fade > 0 {
            let h = 46 * p
            ZStack {
                Capsule()
                    .fill(LinearGradient(colors: [.white, Palette.cyan], startPoint: .top, endPoint: .bottom))
                    .frame(width: 3, height: max(h, 1))
                    .position(x: fx.from.x, y: fx.from.y - 23 + h / 2)
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.white)
                    .frame(width: 7, height: 10)
                    .position(x: fx.from.x, y: fx.from.y - 23 + h)
            }
            .shadow(color: Palette.cyan, radius: 5)
            .opacity(fade)
        }
    }

    // One extracted file: pops out of the rip, spins along an arc with a comet trail, lands with a ping.
    @ViewBuilder func flyer(_ f: UnzipFx.Flyer, _ i: Int) -> some View {
        let lt = t - fx.launch(f)
        let dir: Double = i.isMultiple(of: 2) ? 1 : -1
        if lt >= 0 && lt <= UnzipFx.flight {
            let g = lt / UnzipFx.flight
            let e = Ease.inOut(g)
            let pos = arc(fx.from, f.to, e)
            let scale = g < 0.3 ? 0.3 + 0.85 * Ease.back(g / 0.3) : 1.15 - 0.15 * Ease.inn((g - 0.3) / 0.7)
            ZStack {
                ForEach(1..<8, id: \.self) { k in
                    let gk = g - Double(k) * 0.035
                    if gk > 0 {
                        let q = arc(fx.from, f.to, Ease.inOut(gk))
                        Circle()
                            .fill(k < 3 ? Color.white : (k < 5 ? Palette.cyan : Palette.violet))
                            .frame(width: 13 * (1 - Double(k) / 8), height: 13 * (1 - Double(k) / 8))
                            .blur(radius: 1.5)
                            .opacity(0.75 * (1 - Double(k) / 8))
                            .position(q)
                    }
                }
                Image(nsImage: f.icon)
                    .resizable()
                    .frame(width: 48, height: 48)
                    .scaleEffect(scale)
                    .rotationEffect(.degrees((1 - e) * 220 * dir))
                    .shadow(color: Palette.cyan.opacity(0.9), radius: 8)
                    .position(pos)
            }
        } else if lt > UnzipFx.flight && lt < UnzipFx.flight + 0.34 {
            let g = (lt - UnzipFx.flight) / 0.34
            ZStack {
                Circle()
                    .fill(RadialGradient(colors: [Palette.green.opacity(0.55), .clear], center: .center,
                                         startRadius: 0, endRadius: 34))
                    .frame(width: 68, height: 68)
                    .opacity(1 - g)
                Circle()
                    .stroke(LinearGradient(colors: [Palette.green, Palette.cyan], startPoint: .top, endPoint: .bottom),
                            lineWidth: 2.5 * (1 - g) + 0.3)
                    .frame(width: 30 + 62 * Ease.out(g), height: 30 + 62 * Ease.out(g))
                    .opacity(1 - g)
            }
            .position(f.to)
        }
    }
}

struct TileView: View {
    let item: DownloadItem
    var hidden = false
    @ObservedObject var model: DownloadsModel
    @ObservedObject var state: NotchState
    var hovering: Bool { state.hoveredID == item.id }

    static let sizeFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter(); f.countStyle = .file; return f
    }()

    var ageDays: Int { Int(Date().timeIntervalSince(item.lastTouch) / 86400) }
    static let staleDays = Int(ProcessInfo.processInfo.environment["DN_STALE_DAYS"] ?? "") ?? 7
    var stale: Bool { !item.isPartial && ageDays >= Self.staleDays }   // untouched for a week
    var fraction: Double? { item.isPartial ? model.progress[item.displayName] : nil }
    var isZip: Bool { DownloadsModel.isZip(item) }
    var extracting: Bool { model.extracting.contains(item.url) }
    var converting: ConvertKind? { model.converting[item.url] }
    var failure: String? { model.extractFailed[item.url] ?? model.convertFailed[item.url] }
    var busy: Bool { extracting || converting != nil }
    var showZipActions: Bool { hovering && isZip && !busy }

    var subtitle: String {
        if extracting { return "Unzipping…" }
        if let c = converting { return c == .smaller ? "Shrinking…" : "Making \(c.title)…" }
        if let failure { return failure }
        var parts = [item.kind]
        if let f = fraction { parts[0] = "\(Int(f * 100))%" }
        if let s = item.size { parts.append(Self.sizeFormatter.string(fromByteCount: s)) }
        return parts.joined(separator: " · ")
    }

    /// When it was last opened (Finder's "Last opened"); never opened files show when they arrived.
    var when: String? {
        guard !item.isPartial else { return nil }
        if let o = item.opened { return "Opened " + Self.ago(o) }
        return "Added " + Self.ago(item.date)
    }

    static let dayFormatter: DateFormatter = { let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("EEEE"); return f }()
    static let dateFormatter: DateFormatter = { let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("MMMd"); return f }()
    static let yearFormatter: DateFormatter = { let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("MMMdyyyy"); return f }()

    /// "just now", "5m ago", "3h ago", "yesterday", "Tuesday", "Nov 28", "Nov 28, 2025".
    static func ago(_ d: Date, now: Date = Date()) -> String {
        let s = now.timeIntervalSince(d), cal = Calendar.current
        if s < 60 { return "just now" }
        if s < 3600 { return "\(Int(s / 60))m ago" }
        if cal.isDateInToday(d) { return "\(Int(s / 3600))h ago" }
        if cal.isDateInYesterday(d) { return "yesterday" }
        if s < 6 * 86400 { return dayFormatter.string(from: d) }
        if cal.isDate(d, equalTo: now, toGranularity: .year) { return dateFormatter.string(from: d) }
        return yearFormatter.string(from: d)
    }

    func open() {
        guard !item.isPartial else { return }
        model.open(item)
        state.onAction?()
    }

    func reveal() {
        model.reveal(item)
        state.onAction?()
    }

    var body: some View {
        VStack(spacing: 1) {
            ZStack {
                Image(nsImage: model.icon(for: item.url))
                    .resizable()
                    .frame(width: 48, height: 48)
                    .opacity(item.isPartial || busy ? 0.5 : 1)
                if item.isPartial || extracting { ProgressRing(fraction: fraction) }
            }
            .frame(width: 48, height: 48)
            if showZipActions {
                ZipActions(item: item, model: model, state: state)
                    .transition(.opacity)
            } else {
                VStack(spacing: 2) {
                    Text(item.displayName)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(.white)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    Text(subtitle)
                        .font(.system(size: 10))
                        .foregroundColor(failure != nil ? Palette.todoOpen : .white.opacity(0.5))
                        .lineLimit(1)
                    if let when {
                        Text(when)
                            .font(.system(size: 9.5))
                            .foregroundColor(.white.opacity(0.35))
                            .lineLimit(1)
                    }
                }
            }
        }
        .animation(.easeOut(duration: 0.15), value: showZipActions)
        .saturation(stale ? 0 : 1)
        .opacity(stale ? 0.5 : 1)
        .animation(.easeOut(duration: 0.3), value: stale)
        .padding(.horizontal, 8)
        .padding(.top, 9)
        .frame(maxWidth: .infinity)
        .frame(height: Layout.tileHeight, alignment: .top)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color.white.opacity(hovering ? 0.1 : 0)))
        .overlay(alignment: .topTrailing) {
            if hovering && !item.isPartial {
                Button(action: reveal) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.white.opacity(0.7))
                }
                .buttonStyle(.plain)
                .help("Show in Finder  (Space to preview)")
                .padding(7)
            }
        }
        .background(GeometryReader { g in
            Color.clear.preference(key: TileFramesKey.self, value: [item.id: g.frame(in: .named("notch"))])
        })
        .opacity(hidden || state.unzipHidden.contains(item.id) || state.convertHidden.contains(item.id) ? 0 : 1)
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { state.hoveredID = item.id } else if state.hoveredID == item.id { state.hoveredID = nil }
        }
        .onTapGesture(perform: open)
        .onDrag {
            state.draggingURL = item.url
            // The converter's wells show what this file can become while it is held (cleared on mouse up).
            if state.showConverter && !busy {
                state.dragKinds = Set(ConvertKind.allCases.filter { Converter.supports(item.url, $0) })
            }
            // Hand over the real file's path. NSItemProvider(object: NSURL) made SwiftUI copy the file
            // into ~/Library/Caches/com.apple.SwiftUI.Drag-* and offer that copy instead, which
            // Terminal (and others) did not receive in time.
            let p = NSItemProvider()
            p.suggestedName = item.url.lastPathComponent
            let urlData = item.url.dataRepresentation
            p.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { done in
                done(urlData, nil); return nil
            }
            return p
        }
        .contextMenu {
            Button("Open", action: open).disabled(item.isPartial)
            Button("Show in Finder", action: reveal)
            Button("Copy") { model.copy(item) }
            if isZip {
                Divider()
                Button("Unzip") { model.extract(item, mode: .folder) }.disabled(extracting)
                Button("Extract & Clean") { model.extract(item, mode: .clean) }.disabled(extracting)
            }
            let kinds = ConvertKind.allCases.filter { Converter.supports(item.url, $0) }
            if !item.isPartial && !kinds.isEmpty {
                Menu("Convert") {
                    ForEach(kinds) { k in
                        Button(k == .smaller ? "Make smaller" : "To \(k.title)") { model.convert(item.url, to: k) }
                    }
                }
                .disabled(busy)
            }
            Divider()
            Button("Move to Trash") { model.trash(item) }
        }
    }
}

/// Hovering a zip shows these two in place of its name.
struct ZipActions: View {
    let item: DownloadItem
    @ObservedObject var model: DownloadsModel
    @ObservedObject var state: NotchState
    var body: some View {
        VStack(spacing: 4) {
            ZipButton(title: "Unzip", symbol: "folder", tint: .white,
                      key: item.url.path + "#unzip", state: state) { model.extract(item, mode: .folder) }
                .help("Unzip into a folder in Downloads. The zip stays.")
            ZipButton(title: "Extract & Clean", symbol: "sparkles", tint: Palette.cyan,
                      key: item.url.path + "#clean", state: state) { model.extract(item, mode: .clean) }
                .help("Put the files straight into Downloads and move the zip to the Trash  (Cmd+Z undoes)")
        }
        .padding(.top, 3)
    }
}

struct ZipButton: View {
    let title: String
    let symbol: String
    let tint: Color
    let key: String
    @ObservedObject var state: NotchState     // hover lives in NotchState (no @State available)
    let action: () -> Void
    var over: Bool { state.hoveredZipButton == key }
    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 9, weight: .semibold))
                Text(title).font(.system(size: 10.5, weight: .semibold)).lineLimit(1)
            }
            .foregroundColor(tint)
            .padding(.horizontal, 9)
            .frame(height: 19)
            .background(Capsule().fill(tint.opacity(over ? 0.28 : 0.15)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { state.hoveredZipButton = key } else if state.hoveredZipButton == key { state.hoveredZipButton = nil }
        }
        .animation(.easeOut(duration: 0.12), value: over)
    }
}

// MARK: - Converter card

struct ConvertNote: Equatable {
    let id = UUID()
    let text: String
    let color: Color
}

struct WellFramesKey: PreferenceKey {
    static var defaultValue: [ConvertKind: CGRect] = [:]
    static func reduce(value: inout [ConvertKind: CGRect], nextValue: () -> [ConvertKind: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

/// Below the files, left of the trash. Drag a file from the notch onto a format; the new file replaces it
/// in Downloads (the original goes to the Trash, Cmd+Z undoes). Opens with the notch; the ... menu turns it off.
struct ConverterCard: View {
    @ObservedObject var model: DownloadsModel
    @ObservedObject var state: NotchState

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Palette.cyan)
                Text("Convert").font(.system(size: 13, weight: .semibold)).foregroundColor(.white)
                Spacer()
            }
            .frame(height: 18)
            HStack(spacing: 6) {
                ForEach(ConvertKind.allCases) { FormatWell(kind: $0, model: model, state: state) }
            }
            Text(status.text)
                .font(.system(size: 10.5))
                .foregroundColor(status.color)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .animation(nil, value: status.text)
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .frame(width: Layout.converterSize.width, height: Layout.converterSize.height, alignment: .top)
        .background(shape.fill(Color.black))
        .overlay(shape.strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
        .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
        .contentShape(shape)
        .onTapGesture {}          // clicks on the card do not dismiss the split view
        .onPreferenceChange(WellFramesKey.self) { state.wellFrames = $0 }
    }

    var status: (text: String, color: Color) {
        if let k = state.convertTarget, let url = state.draggingURL {
            return (k == .smaller ? "Shrink \(url.lastPathComponent)" : "\(url.lastPathComponent) to \(k.title)", k.tint)
        }
        if let kinds = state.dragKinds {
            return (kinds.isEmpty ? "This file can't be converted" : "Drop it on a format", .white.opacity(0.6))
        }
        if let busy = model.converting.first {
            return ("Converting \(busy.key.lastPathComponent)…", .white.opacity(0.6))
        }
        if let n = state.convertNote { return (n.text, n.color) }
        return ("Drag a file onto a format", .white.opacity(0.4))
    }
}

struct FormatWell: View {
    let kind: ConvertKind
    @ObservedObject var model: DownloadsModel
    @ObservedObject var state: NotchState
    static var forRender = false      // DN_RENDER_CONVERT: drop targets can't be drawn offscreen

    var body: some View {
        if Self.forRender { well } else {
            well.onDrop(of: [.fileURL], delegate: ConvertDrop(kind: kind, model: model, state: state))
        }
    }

    @ViewBuilder var well: some View {
        let target = state.convertTarget == kind
        let usable = state.dragKinds.map { $0.contains(kind) }      // nil while nothing is held
        let busy = model.converting.first { $0.value == kind }?.key
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        ZStack {
            if let busy {
                // The dropped file sits in the well while it converts.
                ZStack {
                    Image(nsImage: model.icon(for: busy)).resizable().frame(width: 28, height: 28)
                    ProgressRing(fraction: nil).scaleEffect(0.8)
                }
                .transition(.scale(scale: 1.3).combined(with: .opacity))
            } else {
                VStack(spacing: 5) {
                    Image(systemName: kind.symbol).font(.system(size: 15, weight: .medium))
                    Text(kind.title).font(.system(size: 10, weight: .semibold))
                }
                .foregroundColor(kind.tint)
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 58)
        .background(shape.fill(kind.tint.opacity(target ? 0.3 : usable == true ? 0.16 : 0.09)))
        .overlay(shape.strokeBorder(kind.tint.opacity(target ? 0.95 : usable == true ? 0.5 : 0), lineWidth: target ? 1.5 : 1))
        .background(GeometryReader { g in
            Color.clear.preference(key: WellFramesKey.self, value: [kind: g.frame(in: .named("notch"))])
        })
        .shadow(color: kind.tint.opacity(target ? 0.55 : 0), radius: 9)
        .scaleEffect(target ? 1.07 : 1)
        .opacity(usable == false ? 0.3 : 1)
        .saturation(usable == false ? 0 : 1)
        .animation(.spring(response: 0.22, dampingFraction: 0.75), value: target)
        .animation(.easeOut(duration: 0.15), value: usable)
        .animation(.easeOut(duration: 0.18), value: busy)
        .contentShape(shape)
        .help(kind.help)
    }
}

/// A well takes only a tile from the notch, and only if the file can become this format.
struct ConvertDrop: DropDelegate {
    let kind: ConvertKind
    let model: DownloadsModel
    let state: NotchState
    func validateDrop(info: DropInfo) -> Bool { state.dragKinds?.contains(kind) ?? false }
    func dropEntered(info: DropInfo) { if validateDrop(info: info) { state.convertTarget = kind } }
    func dropExited(info: DropInfo) { if state.convertTarget == kind { state.convertTarget = nil } }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func performDrop(info: DropInfo) -> Bool {
        state.convertTarget = nil
        state.dragKinds = nil
        let fallback = state.draggingURL
        state.draggingURL = nil
        guard let p = info.itemProviders(for: [.fileURL]).first else { return false }
        // Read the file from the drag itself; the tile being dragged is only the fallback.
        p.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            var url: URL?
            if let d = item as? Data { url = URL(dataRepresentation: d, relativeTo: nil) }
            else if let u = item as? URL { url = u }
            DispatchQueue.main.async {
                guard let u = url.map({ ($0 as NSURL).filePathURL ?? $0 }) ?? fallback else { return }
                model.convert(u, to: kind)
            }
        }
        return true
    }
}

/// A converted file pops out of the well (or out of its old tile) and arcs to its new tile, with its new
/// format riding along underneath ("JPG", "-64%"). Times are seconds from `start`.
struct ConvertFx: Identifiable {
    let id = UUID()
    var start = Date()
    let icon: NSImage
    let from: CGPoint
    var to: CGPoint?                 // nil: no visible tile to fly to, so it just pops and floats off
    let tint: Color
    let chip: String

    static let pop = 0.12            // grows out of the well
    static let flight = 0.42
    static let land = pop + flight - 0.02
    static let duration = land + 0.34
}

struct ConvertLayer: View {
    @ObservedObject var state: NotchState
    var body: some View {
        ZStack {
            if state.expanded || state.split {
                ForEach(state.convertFx) { fx in
                    TimelineView(.animation) { ctx in
                        ConvertFrame(fx: fx, t: ctx.date.timeIntervalSince(fx.start))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }
}

/// One frame of the convert effect at `t` seconds (pure, so DN_RENDER_CONVERT can draw a filmstrip).
struct ConvertFrame: View {
    let fx: ConvertFx
    let t: Double

    func arc(_ a: CGPoint, _ b: CGPoint, _ e: Double) -> CGPoint {
        let c = CGPoint(x: (a.x + b.x) / 2 - (b.x - a.x) * 0.15, y: min(a.y, b.y) - 36 - abs(b.x - a.x) * 0.1)
        let u = 1 - e
        return CGPoint(x: u * u * a.x + 2 * u * e * c.x + e * e * b.x, y: u * u * a.y + 2 * u * e * c.y + e * e * b.y)
    }

    var body: some View {
        ZStack {
            burst
            if let to = fx.to { flight(to); ping(to) } else { drift }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    var chip: some View {
        Text(fx.chip)
            .font(.system(size: 9.5, weight: .bold))
            .foregroundColor(.black)
            .padding(.horizontal, 6)
            .frame(height: 15)
            .background(Capsule().fill(fx.tint))
    }

    // A ring leaves the well as the file comes out.
    var burst: some View {
        let g = Ease.clamp(t / 0.32)
        return Circle()
            .stroke(fx.tint, lineWidth: 2.5 * (1 - g) + 0.3)
            .frame(width: 26 + 58 * Ease.out(g), height: 26 + 58 * Ease.out(g))
            .opacity(g > 0 && g < 1 ? 1 - g : 0)
            .position(fx.from)
    }

    var popScale: Double { 0.45 + 0.65 * Ease.back(t / ConvertFx.pop) }

    @ViewBuilder func flight(_ to: CGPoint) -> some View {
        if t < ConvertFx.land {
            let g = Ease.clamp((t - ConvertFx.pop + 0.02) / ConvertFx.flight)
            let e = Ease.inOut(g)
            let pos = arc(fx.from, to, e)
            let scale = t < ConvertFx.pop ? popScale : 1.1 - 0.1 * g
            ZStack {
                ForEach(1..<6, id: \.self) { k in
                    let gk = g - Double(k) * 0.04
                    if gk > 0 {
                        Circle()
                            .fill(k < 3 ? Color.white : fx.tint)
                            .frame(width: 11 * (1 - Double(k) / 6), height: 11 * (1 - Double(k) / 6))
                            .blur(radius: 1.5)
                            .opacity(0.7 * (1 - Double(k) / 6))
                            .position(arc(fx.from, to, Ease.inOut(gk)))
                    }
                }
                Image(nsImage: fx.icon)
                    .resizable()
                    .frame(width: 48, height: 48)
                    .scaleEffect(scale)
                    .shadow(color: fx.tint.opacity(0.85), radius: 8)
                    .position(pos)
                chip
                    .scaleEffect(scale)
                    .opacity(Ease.clamp(t / 0.1) * (1 - Ease.clamp((g - 0.7) / 0.3)))
                    .position(x: pos.x, y: pos.y + 31 * scale)
            }
        }
    }

    // Lands: a soft flash and a ring on the new tile.
    @ViewBuilder func ping(_ to: CGPoint) -> some View {
        if t >= ConvertFx.land && t < ConvertFx.duration {
            let g = (t - ConvertFx.land) / (ConvertFx.duration - ConvertFx.land)
            ZStack {
                Circle()
                    .fill(RadialGradient(colors: [fx.tint.opacity(0.5), .clear], center: .center, startRadius: 0, endRadius: 34))
                    .frame(width: 68, height: 68)
                    .opacity(1 - g)
                Circle()
                    .stroke(LinearGradient(colors: [fx.tint, Palette.green], startPoint: .top, endPoint: .bottom),
                            lineWidth: 2.5 * (1 - g) + 0.3)
                    .frame(width: 30 + 60 * Ease.out(g), height: 30 + 60 * Ease.out(g))
                    .opacity(1 - g)
            }
            .position(to)
        }
    }

    // Nowhere to fly (the new tile is scrolled away): pop out, then float up and fade.
    @ViewBuilder var drift: some View {
        if t < ConvertFx.duration {
            let g = Ease.clamp((t - ConvertFx.pop) / (ConvertFx.duration - ConvertFx.pop))
            let scale = t < ConvertFx.pop ? popScale : 1.1 - 0.1 * g
            let pos = CGPoint(x: fx.from.x, y: fx.from.y - 34 * Ease.out(g))
            ZStack {
                Image(nsImage: fx.icon).resizable().frame(width: 40, height: 40)
                    .scaleEffect(scale)
                    .shadow(color: fx.tint.opacity(0.85), radius: 8)
                    .position(pos)
                chip.position(x: pos.x, y: pos.y + 28)
            }
            .opacity(1 - Ease.inn(g))
        }
    }
}

struct TileGrid: View {
    let items: [DownloadItem]
    var hidden: Set<URL> = []
    @ObservedObject var model: DownloadsModel
    @ObservedObject var state: NotchState

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Layout.spacing), count: Layout.columns),
                  spacing: Layout.spacing) {
            ForEach(items) {
                TileView(item: $0, hidden: hidden.contains($0.id), model: model, state: state)
                    .transition(.asymmetric(
                        insertion: .offset(y: -34).combined(with: .scale(scale: 0.7)).combined(with: .opacity),
                        removal: .scale(scale: 0.6).combined(with: .opacity)))
            }
        }
    }
}

struct HeaderButtons: View {
    @ObservedObject var model: DownloadsModel
    @ObservedObject var state: NotchState
    var body: some View {
        let installers = model.openedInstallers.count
        HStack(spacing: 12) {
            Button { model.openFolder() } label: {
                Image(systemName: "folder").foregroundColor(.white.opacity(0.8))
            }
            .buttonStyle(.plain)
            .help("Open Downloads in Finder")
            Menu {
                Button("Refresh") { model.reload() }
                Button(installers == 0 ? "No used installers to clean up"
                       : "Clean up \(installers) used installer\(installers == 1 ? "" : "s") (.dmg, .pkg)") {
                    model.tidyInstallers()
                }
                .disabled(installers == 0)
                Toggle("Sounds", isOn: $state.soundsOn)
                Toggle("System stats", isOn: $state.showStats)
                Toggle("To do list", isOn: $state.showTodos)
                Toggle("File converter", isOn: $state.showConverter)
                Divider()
                Button("Quit Downloads Notch") { NSApp.terminate(nil) }
            } label: {
                Image(systemName: "ellipsis").foregroundColor(.white.opacity(0.8))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }
}

struct SplitPanel: View {
    let title: String
    let count: Int
    let items: [DownloadItem]
    let scrolls: Bool
    let showButtons: Bool
    let hidden: Set<URL>
    let open: Bool
    var parkedIn: CGSize? = nil  // closed while the single panel is open: sit under it as one of its halves
    let notch: CGSize
    let side: CGFloat            // -1 left, +1 right
    @ObservedObject var model: DownloadsModel
    @ObservedObject var state: NotchState

    // Closed, each panel is one half of the notch, or of the single panel while that is open (a hair
    // smaller, with rounder outer corners, so no edge shows past it). Open, it springs out and down into place.
    var body: some View {
        let parked = open ? nil : parkedIn
        let w = open ? Layout.panelWidth : parked.map { $0.width / 2 - 1 } ?? notch.width / 2
        let h = open ? Layout.panelHeight : parked.map { $0.height - 1 } ?? notch.height
        let x = open ? side * (Layout.panelWidth + Layout.panelGap) / 2 : side * (parked?.width ?? notch.width) / 4
        let y = open ? notch.height + Layout.panelTopGap : 0
        let top: CGFloat = open ? 22 : 0
        let outer: CGFloat = open ? 22 : parked != nil ? 24 : 10
        let inner: CGFloat = open ? 22 : parked != nil ? 0 : 10   // the halves meet along a straight seam
        let shape = UnevenRoundedRectangle(topLeadingRadius: top, bottomLeadingRadius: side < 0 ? outer : inner,
                                           bottomTrailingRadius: side < 0 ? inner : outer, topTrailingRadius: top,
                                           style: .continuous)
        return content
            .frame(width: Layout.panelWidth, height: Layout.panelHeight, alignment: .top)
            .opacity(open ? 1 : 0)
            .blur(radius: open ? 0 : 6)
            .scaleEffect(open ? 1 : 0.94, anchor: .top)
            .animation((open ? Animation.easeOut(duration: 0.24).delay(0.12) : .easeIn(duration: 0.1)).slowed, value: open)
            .frame(width: w, height: h, alignment: .top)
            .background(shape.fill(Color.black))
            .overlay(shape.strokeBorder(state.saveTargeted && open ? Palette.cyan : Color.white.opacity(open ? 0.08 : 0),
                                        lineWidth: state.saveTargeted && open ? 2 : 1))
            .clipShape(shape)
            .shadow(color: .black.opacity(open ? 0.45 : 0), radius: 16, y: 8)
            .contentShape(shape)
            .onTapGesture {}   // clicks on the panel itself do not dismiss
            .onDrop(of: [.fileURL], delegate: SaveDrop(model: model, state: state))
            .offset(x: x, y: y)
            .allowsHitTesting(open)
    }

    var content: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white)
                Text("\(count)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white.opacity(0.5))
                Spacer()
                if showButtons { HeaderButtons(model: model, state: state) }
            }
            .padding(.horizontal, 16)
            .frame(height: Layout.panelHeader)

            Group {
                if scrolls {
                    ScrollView(.vertical, showsIndicators: true) {
                        TileGrid(items: items, hidden: hidden, model: model, state: state)
                    }
                } else {
                    TileGrid(items: items, hidden: hidden, model: model, state: state)
                        .frame(maxHeight: .infinity, alignment: .top)
                }
            }
            .frame(height: Layout.gridHeight)
            .padding(.horizontal, 10)
        }
    }
}

struct TrashBubble: View {
    let open: Bool
    let y: CGFloat
    @ObservedObject var model: DownloadsModel
    @ObservedObject var state: NotchState
    var targeted: Bool { state.trashTargeted }

    var body: some View {
        let d = Layout.trashSize
        let portal = targeted || state.trashFx != nil
        Image(systemName: portal ? "trash.fill" : "trash")
            .font(.system(size: 16, weight: .medium))
            .foregroundColor(portal ? .white.opacity(0.95) : .white.opacity(0.8))
            .scaleEffect(portal ? 0.85 : 1)
            .frame(width: d, height: d)
            .background(Circle().fill(Color.black.opacity(portal ? 0.35 : 1)))
            .overlay(Circle().strokeBorder(Color.white.opacity(portal ? 0 : 0.08), lineWidth: 1))
            .background {
                if portal {
                    TrashPortal(open: true)
                        .transition(.scale(scale: 0.2).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.35, dampingFraction: 0.55), value: portal)
            .rotationEffect(.degrees(state.trashBounce ? -14 : 0))
            .shadow(color: .black.opacity(open ? 0.45 : 0), radius: 12, y: 6)
            .overlay { if let fx = state.trashFx { CrumpleView(fx: fx) } }
            .scaleEffect(open ? (targeted ? 1.08 : state.trashBounce ? 1.16 : 1) : 0.3)
            .opacity(open ? 1 : 0)
            .animation(.spring(response: 0.3, dampingFraction: 0.5), value: targeted)
            .contentShape(Circle())
            .onTapGesture { model.openTrash() }
            .padding(18)                       // a forgiving drop area around the bubble
            .contentShape(Rectangle())
            .onDrop(of: [.fileURL], isTargeted: $state.trashTargeted) { providers in
                log("drop: \(providers.count) item(s)")
                // Read the file URL from the drag. If that fails, fall back to the tile being dragged.
                let fallback = state.draggingURL
                state.draggingURL = nil
                for p in providers {
                    p.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, err in
                        var url: URL?
                        if let d = item as? Data { url = URL(dataRepresentation: d, relativeTo: nil) }
                        else if let u = item as? URL { url = u }
                        else if let s = item as? String { url = URL(string: s) }
                        DispatchQueue.main.async {
                            if let url = url ?? fallback {
                                if model.isInFolder(url) { state.onTrashDrop?(model.icon(for: url)) }
                                model.trashIfInFolder(url)
                            }
                            else { log("drop: could not read file (\(String(describing: err)))") }
                        }
                    }
                }
                return true
            }
            .help("Drag a file here to move it to the Trash")
            // Real layout position (not .offset), so the drop area is where the bubble is drawn.
            .padding(.top, open ? y - 18 : 0)
            .allowsHitTesting(open)
    }
}

/// A fiery portal that opens around the trash while a file is held over it.
struct TrashPortal: View {
    let open: Bool
    static let colors = [Color(red: 1, green: 0.55, blue: 0.2), Color(red: 1, green: 0.22, blue: 0.25),
                         Color(red: 1, green: 0.4, blue: 0.75)]
    var body: some View {
        ZStack {
            PortalView(open: open, colors: Self.colors, size: 84)
            // Outline of the portal: a dashed ring that turns the other way and breathes.
            TimelineView(.animation) { ctx in
                let t = ctx.date.timeIntervalSinceReferenceDate
                Circle()
                    .stroke(Self.colors[0].opacity(0.85), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [5, 7]))
                    .frame(width: 106 + sin(t * 6) * 4, height: 106 + sin(t * 6) * 4)
                    .rotationEffect(.degrees(-(t * 80).truncatingRemainder(dividingBy: 360)))
            }
            .scaleEffect(open ? 1 : 0.3)
            .opacity(open ? 1 : 0)
        }
        .allowsHitTesting(false)
    }
}

/// The dropped file crumples up and spirals into the trash portal.
struct CrumpleView: View {
    let fx: TrashFx
    var body: some View {
        let p = min(fx.phase, 3)
        let sx: [CGFloat] = [0.9, 0.55, 0.3, 0.02], sy: [CGFloat] = [0.9, 0.75, 0.3, 0.02]
        let rot: [Double] = [0, 25, 200, 420], oy: [CGFloat] = [-6, -8, -2, 0], br: [Double] = [0, -0.1, 0.2, 0.5]
        Image(nsImage: fx.icon)
            .resizable()
            .frame(width: 40, height: 40)
            .brightness(br[p])
            .scaleEffect(x: sx[p], y: sy[p])
            .rotationEffect(.degrees(rot[p]))
            .offset(y: oy[p])
            .opacity(p == 3 ? 0 : 1)
            .allowsHitTesting(false)
    }
}

struct NotchView: View {
    @ObservedObject var model: DownloadsModel
    @ObservedObject var state: NotchState
    let stats: SystemStats
    @ObservedObject var todos: TodoStore
    let notch: CGSize

    static let spring = Animation.spring(response: 0.38, dampingFraction: 0.86).slowed
    static let splitOpen = Animation.spring(response: 0.55, dampingFraction: 0.62).slowed    // loose, a little overshoot
    static let splitClose = Animation.spring(response: 0.4, dampingFraction: 0.86).slowed    // settles without wobble

    var body: some View {
        ZStack(alignment: .top) {
            if state.split {
                // Clicking empty space around the panels closes them.
                Color.black.opacity(0.001)
                    .contentShape(Rectangle())
                    .onTapGesture { state.onDismiss?() }
            }
            splitPanels      // sits behind the notch, so closed it is hidden inside it
            if state.showStats && (state.expanded || state.split) {
                StatsSide(split: state.split, notch: notch, stats: stats, state: state)
                    .transition(.scale(scale: 0.9, anchor: .leading).combined(with: .opacity))
            }
            if state.showTodos && (state.expanded || state.split) {
                TodoSide(split: state.split, notch: notch, store: todos, state: state)
                    .transition(.scale(scale: 0.9, anchor: .trailing).combined(with: .opacity))
            }
            if state.dragHint && (state.expanded || state.split) {
                // Drop box below the panels, well away from the top edge of the screen.
                ZStack {
                    Color.black.opacity(0.001)
                    DropHereOverlay(active: state.saveTargeted)
                }
                .frame(width: Layout.dropCard.width, height: Layout.dropCard.height)
                .contentShape(Rectangle())
                .onDrop(of: [.fileURL], delegate: SaveDrop(model: model, state: state))
                .padding(.top, (state.split ? Layout.splitBottom(notch) : Layout.notchExpanded(notch).height) + Layout.trashGap + 6)
                .transition(.scale(scale: 0.9, anchor: .top).combined(with: .opacity))
            }
            if state.showConverter && (state.expanded || state.split) && !state.dragHint {
                // Placed with padding (real layout, not .offset), so each well takes drops where it is drawn.
                ConverterCard(model: model, state: state)
                    .padding(.trailing, -Layout.converterX * 2)
                    .padding(.top, (state.split ? Layout.splitBottom(notch) : Layout.notchExpanded(notch).height)
                                   + Layout.trashGap)
                    // Opens with the notch, like the side panels: hangs from the files and grows into place.
                    .transition(.scale(scale: 0.9, anchor: .top).combined(with: .opacity))
            }
            TrashBubble(open: (state.expanded || state.split) && !state.dragHint,
                        y: (state.split ? Layout.splitBottom(notch) : Layout.notchExpanded(notch).height)
                            + Layout.trashGap,
                        model: model, state: state)
            TeleportLayer(state: state)
            UnzipLayer(state: state)
            ConvertLayer(state: state)
            if let p = state.pulse, p.kind == .clean, !state.expanded {
                SparkleBurst(start: p.start)
                    .padding(.top, notch.height - 66)
            }
            // Always on download count, left of the closed notch. Hidden while open (the header shows it)
            // and while the arrival pulse or download wings use the sides.
            if !state.expanded && !state.split && state.pulse == nil && !model.items.contains(where: \.isPartial) {
                CountWing(count: model.items.count,
                          todoOpen: state.showTodos ? todos.dueSoon.count : nil,
                          todoSoon: todos.comingUp.count, meeting: todos.meeting,
                          todoDone: todos.doneToday.count, notch: notch)
                    .transition(.opacity)
            }
            notchBody      // drawn on top, so the wing's inner edge tucks under the notch
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .coordinateSpace(name: "notch")
        .onPreferenceChange(TileFramesKey.self) { state.tileFrames = $0 }
        // Split before expanded: when the single panel splits both change, and the inner (split) spring wins.
        .animation(state.split ? Self.splitOpen : Self.splitClose, value: state.split)
        .animation(Self.spring, value: state.expanded)
        .animation(.spring(response: 0.45, dampingFraction: 0.62), value: state.pulse)
        .animation(.easeOut(duration: 0.15), value: state.saveTargeted)
        .animation(.easeOut(duration: 0.15), value: state.showConverter)   // turned on or off from the ... menu
        .animation(.spring(response: 0.35, dampingFraction: 0.75), value: state.dragHint)
        .animation(.spring(response: 0.45, dampingFraction: 0.7), value: model.items.contains(where: \.isPartial))
        .environment(\.colorScheme, .dark)
    }

    var notchBody: some View {
        let pulsing = state.pulse != nil && !state.expanded
        let downloads = model.items.filter(\.isPartial)
        let downloading = !state.expanded && !pulsing && !downloads.isEmpty
        let known = downloads.compactMap { model.progress[$0.displayName] }
        let fraction: Double? = known.isEmpty ? nil : known.reduce(0, +) / Double(known.count)
        let size = state.expanded ? Layout.notchExpanded(notch)
                 : pulsing ? CGSize(width: notch.width + Layout.wing * 2, height: notch.height)
                 : downloading ? CGSize(width: notch.width + Layout.dlWing * 2, height: notch.height + Layout.dlBar)
                 : notch
        let saving = state.saveTargeted && state.expanded
        return VStack(spacing: 0) {
            if state.expanded {
                // Merging from the split: the grid waits for the panels' files to fade, then shows as the halves meet.
                notchContent.transition(state.merging ? .opacity.animation(Animation.easeOut(duration: 0.2).delay(0.1).slowed)
                                                      : .opacity)
            } else if let p = state.pulse {
                PulseWings(pulse: p, height: notch.height).transition(.opacity)
            } else if downloading, let first = downloads.first {
                DownloadWings(items: downloads, fraction: fraction, icon: model.icon(for: first.url), height: notch.height)
                    .transition(.opacity)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .top)
        .background(Color.black)
        .overlay(NotchShape(radius: 24).stroke(Palette.cyan, lineWidth: saving ? 3 : 0))
        .overlay(alignment: .bottom) {

        }
        .clipShape(NotchShape(radius: state.expanded ? 24 : (pulsing || downloading) ? 12 : 10))
        .shadow(color: (pulsing ? Palette.cyan : .black).opacity(state.expanded ? 0.45 : pulsing ? 0.35 : 0),
                radius: 14, y: pulsing ? 2 : 6)
        .onDrop(of: [.fileURL], delegate: SaveDrop(model: model, state: state))
        .animation(Self.spring, value: state.expanded)   // its own spring, also when the split panels take over
    }

    var splitPanels: some View {
        let recent = Array(model.items.prefix(Layout.perPanel))
        let earlier = state.frozenRight ?? Array(model.items.dropFirst(Layout.perPanel))
        // While the single panel is open, the two panels wait underneath it as its left and right halves,
        // so when a 7th file makes it split, the halves slide apart and grow into Recent and Earlier.
        let parked = state.expanded ? Layout.notchExpanded(notch) : nil
        return ZStack(alignment: .top) {
            SplitPanel(title: "Recent", count: recent.count, items: recent, scrolls: false,
                       showButtons: false, hidden: state.teleporting, open: state.split, parkedIn: parked, notch: notch, side: -1,
                       model: model, state: state)
            SplitPanel(title: "Earlier", count: earlier.count, items: earlier, scrolls: true,
                       showButtons: true, hidden: state.rightHidden, open: state.split, parkedIn: parked, notch: notch, side: 1,
                       model: model, state: state)
        }
    }

    var notchContent: some View {
        VStack(spacing: 4) {
            // Header sits in the menu bar row, on either side of the camera notch.
            HStack {
                Text("Downloads")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white)
                Text("\(model.items.count)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white.opacity(0.5))
                Spacer(minLength: notch.width + 16)
                HeaderButtons(model: model, state: state)
            }
            .padding(.horizontal, 20)
            .frame(height: notch.height)

            if model.items.isEmpty {
                Spacer()
                ZStack {
                    if let c = state.celebrateAt { SparkleBurst(start: c, radius: 60) }
                    VStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 30))
                            .foregroundColor(Palette.green)
                        Text("All clean. Downloads is empty.")
                            .font(.system(size: 12))
                            .foregroundColor(.white.opacity(0.6))
                    }
                    .transition(.scale(scale: 0.5).combined(with: .opacity))
                }
                Spacer()
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    TileGrid(items: state.frozenSingle ?? model.items, model: model, state: state)
                }
                .frame(height: Layout.gridHeight)
                .padding(.horizontal, 12)
            }
        }
    }
}

// MARK: - System stats (panel to the right of the files while the notch is open)

struct StatsSnapshot {
    var cpu: Double?, cpuUser: Double?, cpuSystem: Double?
    var load: Double?
    var memUsed: UInt64?
    var memTotal = ProcessInfo.processInfo.physicalMemory
    var pressure: Int32?                 // 1 normal, 2 warning, 4 critical
    var swapUsed: UInt64?
    var gpu: Double?
    var diskFree: Int64?, diskTotal: Int64?
    var diskRead: Double?, diskWrite: Double?   // bytes per second
    var netIn: Double?, netOut: Double?
    var ip: String?
    var battery: Int?, charging = false, onAC = false
    var minutesLeft: Int?
    var watts: Double?, adapterWatts: Int?
    var health: Int?, cycles: Int?
    var batteryCondition: String?        // macOS's own verdict: "Good", "Check Battery", ...
    var wifiOn = false
    var wifiName: String?                // macOS hides this unless the app has Location access
    var wifiRSSI: Int?, wifiNoise: Int?  // dBm
    var wifiRate: Double?                // link speed, Mbps
    var wifiBand: String?, wifiChannel: Int?
    var topApps: [TopApp]?               // busiest processes by CPU
    var thermal = ProcessInfo.ThermalState.nominal
    var uptime: TimeInterval = 0
}

struct TopApp: Hashable {
    let name: String
    let cpu: Double        // percent of one core, like Activity Monitor (can pass 100)
    let mem: UInt64        // bytes
}

/// Asks once for Location access: macOS only reveals the Wi-Fi network name to apps that have it.
final class LocationAsk: NSObject, CLLocationManagerDelegate {
    static let shared = LocationAsk()
    let manager = CLLocationManager()
    func askIfNeeded() {
        guard manager.authorizationStatus == .notDetermined else { return }
        manager.delegate = self
        manager.requestWhenInUseAuthorization()
    }
}

/// Reads CPU, memory, GPU, disk, network and power once a second, only while the panel is showing.
final class SystemStats: ObservableObject {
    @Published var snap = StatsSnapshot()
    private var timer: Timer?
    private var lastCPU: [UInt32]?
    private var lastNet: [String: (UInt32, UInt32)] = [:]
    private var lastDisk: (UInt64, UInt64)?
    private var lastTime = Date()
    private var slowAt = Date.distantPast
    private var topAt = Date.distantPast
    private var topRunning = false

    func start() {
        guard timer == nil else { return }
        sample()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in self?.sample() }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.sample() }
    }

    func stop() {
        timer?.invalidate(); timer = nil
        lastCPU = nil; lastNet = [:]; lastDisk = nil; slowAt = .distantPast; topAt = .distantPast
    }

    func sample() {
        var s = snap
        let now = Date()
        let dt = max(now.timeIntervalSince(lastTime), 0.05)
        lastTime = now
        readCPU(&s)
        readMemory(&s)
        s.gpu = Self.gpuUtilization()
        readDiskIO(&s, dt)
        readNetwork(&s, dt)
        s.thermal = ProcessInfo.processInfo.thermalState
        s.uptime = ProcessInfo.processInfo.systemUptime
        if now.timeIntervalSince(slowAt) > 10 {       // these change slowly
            slowAt = now
            readDiskSpace(&s)
            s.ip = Self.localIP()
        }
        readPower(&s)
        readWiFi(&s)
        if now.timeIntervalSince(topAt) > 3 { topAt = now; readTopApps() }
        s.batteryCondition = Self.condition
        if now.timeIntervalSince(Self.conditionAt) > 3600 { Self.conditionAt = now; Self.readCondition() }
        snap = s
    }

    private func readWiFi(_ s: inout StatsSnapshot) {
        guard let i = CWWiFiClient.shared().interface() else { s.wifiOn = false; return }
        s.wifiOn = i.powerOn()
        let rssi = i.rssiValue()
        s.wifiRSSI = rssi != 0 ? rssi : nil
        let noise = i.noiseMeasurement()
        s.wifiNoise = noise != 0 ? noise : nil
        let rate = i.transmitRate()
        s.wifiRate = rate > 0 ? rate : nil
        s.wifiName = i.ssid()
        if let ch = i.wlanChannel() {
            s.wifiChannel = ch.channelNumber
            s.wifiBand = switch ch.channelBand {
                case .band2GHz: "2.4 GHz"
                case .band5GHz: "5 GHz"
                case .band6GHz: "6 GHz"
                default: nil
            }
        } else { s.wifiChannel = nil; s.wifiBand = nil }
    }

    /// The battery "Condition" (Normal, Service Recommended, ...) only comes from System Information,
    /// which takes about a second, so it is read in the background at most once an hour.
    static var condition: String?
    static var conditionAt = Date.distantPast
    static func readCondition() {
        DispatchQueue.global(qos: .utility).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
            p.arguments = ["SPPowerDataType"]
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return }
            let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            let c = out.split(separator: "\n").first { $0.contains("Condition:") }
                .map { $0.components(separatedBy: "Condition:")[1].trimmingCharacters(in: .whitespaces) }
            DispatchQueue.main.async { condition = c }
        }
    }

    /// `ps` sees every process (including system ones), sorted by CPU. Runs off the main thread every 3 s.
    private func readTopApps() {
        guard !topRunning else { return }
        topRunning = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/ps")
            p.arguments = ["-Acro", "pcpu=,rss=,comm="]
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
            var apps: [TopApp]? = nil
            if (try? p.run()) != nil {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                let me = ProcessInfo.processInfo.processName
                apps = String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line -> TopApp? in
                    let f = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
                    guard f.count == 3, let c = Double(f[0]), let kb = UInt64(f[1]) else { return nil }
                    let name = String(f[2])
                    return name == "ps" || name == me ? nil : TopApp(name: name, cpu: c, mem: kb * 1024)
                }.prefix(3).map { $0 }
                if p.terminationStatus != 0 { apps = nil }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.topRunning = false
                guard self.timer != nil else { return }
                self.snap.topApps = apps ?? []
                if apps == nil { self.snap.topApps = nil }
            }
        }
    }

    private func readCPU(_ s: inout StatsSnapshot) {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        var avg = [Double](repeating: 0, count: 3)
        s.load = getloadavg(&avg, 3) > 0 ? avg[0] : nil
        guard kr == KERN_SUCCESS else { s.cpu = nil; return }
        let t = [info.cpu_ticks.0, info.cpu_ticks.1, info.cpu_ticks.2, info.cpu_ticks.3]  // user, system, idle, nice
        if let l = lastCPU {
            let d = zip(t, l).map { Double($0 &- $1) }
            let total = d.reduce(0, +)
            if total > 0 {
                s.cpuUser = (d[0] + d[3]) / total
                s.cpuSystem = d[1] / total
                s.cpu = (d[0] + d[1] + d[3]) / total
            }
        }
        lastCPU = t
    }

    private func readMemory(_ s: inout StatsSnapshot) {
        var vm = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        if kr == KERN_SUCCESS {
            // Same as Activity Monitor's "Memory Used": app memory + wired + compressed.
            let page = UInt64(vm_kernel_page_size)
            let inUse = UInt64(vm.internal_page_count), purgeable = UInt64(vm.purgeable_count)
            let app = inUse > purgeable ? inUse - purgeable : 0
            s.memUsed = (app + UInt64(vm.wire_count) + UInt64(vm.compressor_page_count)) * page
        } else { s.memUsed = nil }
        var level: Int32 = 0; var size = MemoryLayout<Int32>.size
        s.pressure = sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 ? level : nil
        var swap = xsw_usage(); var swapSize = MemoryLayout<xsw_usage>.size
        s.swapUsed = sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0) == 0 ? swap.xsu_used : nil
    }

    private static func forEachService(_ cls: String, _ body: (io_registry_entry_t) -> Void) {
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(cls), &iter) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iter) }
        var e = IOIteratorNext(iter)
        while e != 0 { body(e); IOObjectRelease(e); e = IOIteratorNext(iter) }
    }

    private static func property(_ e: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(e, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    static func gpuUtilization() -> Double? {
        var best: Int?
        forEachService("IOAccelerator") { e in
            if let stats = property(e, "PerformanceStatistics") as? [String: Any],
               let u = stats["Device Utilization %"] as? Int { best = max(best ?? 0, u) }
        }
        return best.map { Double($0) / 100 }
    }

    private func readDiskIO(_ s: inout StatsSnapshot, _ dt: Double) {
        var r: UInt64 = 0, w: UInt64 = 0, found = false
        Self.forEachService("IOBlockStorageDriver") { e in
            guard let st = Self.property(e, "Statistics") as? [String: Any] else { return }
            found = true
            r += (st["Bytes (Read)"] as? UInt64) ?? UInt64((st["Bytes (Read)"] as? Int) ?? 0)
            w += (st["Bytes (Write)"] as? UInt64) ?? UInt64((st["Bytes (Write)"] as? Int) ?? 0)
        }
        guard found else { s.diskRead = nil; s.diskWrite = nil; return }
        if let (lr, lw) = lastDisk, r >= lr, w >= lw {
            s.diskRead = Double(r - lr) / dt
            s.diskWrite = Double(w - lw) / dt
        }
        lastDisk = (r, w)
    }

    private func readDiskSpace(_ s: inout StatsSnapshot) {
        let v = try? URL(fileURLWithPath: "/").resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
        s.diskFree = v?.volumeAvailableCapacityForImportantUsage
        s.diskTotal = v?.volumeTotalCapacity.map(Int64.init)
    }

    private func readNetwork(_ s: inout StatsSnapshot, _ dt: Double) {
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { s.netIn = nil; s.netOut = nil; return }
        defer { freeifaddrs(ifap) }
        var now: [String: (UInt32, UInt32)] = [:]
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let a = p {
            let name = String(cString: a.pointee.ifa_name)
            if name.hasPrefix("en"), a.pointee.ifa_addr?.pointee.sa_family == UInt8(AF_LINK),
               (a.pointee.ifa_flags & UInt32(IFF_UP)) != 0, let data = a.pointee.ifa_data {
                let d = data.assumingMemoryBound(to: if_data.self).pointee
                now[name] = (d.ifi_ibytes, d.ifi_obytes)
            }
            p = a.pointee.ifa_next
        }
        if !lastNet.isEmpty {
            var i = 0.0, o = 0.0
            for (k, v) in now { if let l = lastNet[k] { i += Double(v.0 &- l.0); o += Double(v.1 &- l.1) } }
            s.netIn = i / dt; s.netOut = o / dt
        }
        lastNet = now
    }

    static func localIP() -> String? {
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return nil }
        defer { freeifaddrs(ifap) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let a = p {
            if String(cString: a.pointee.ifa_name).hasPrefix("en"), let addr = a.pointee.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: host)
                    if !ip.hasPrefix("169.254") { return ip }
                }
            }
            p = a.pointee.ifa_next
        }
        return nil
    }

    private func readPower(_ s: inout StatsSnapshot) {
        let e = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceNameMatching("AppleSmartBattery"))
        guard e != 0 else { s.battery = nil; return }
        defer { IOObjectRelease(e) }
        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(e, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let d = props?.takeRetainedValue() as? [String: Any] else { s.battery = nil; return }
        s.battery = d["CurrentCapacity"] as? Int
        s.onAC = d["ExternalConnected"] as? Bool ?? false
        s.charging = d["IsCharging"] as? Bool ?? false
        if let t = d["TimeRemaining"] as? Int, t > 0, t < 65535 { s.minutesLeft = t } else { s.minutesLeft = nil }
        s.cycles = d["CycleCount"] as? Int
        if let b = d["BatteryData"] as? [String: Any], let full = b["FullChargeCapacity"] as? Int,
           let design = b["DesignCapacity"] as? Int, design > 0 {
            s.health = Int((Double(full) / Double(design) * 100).rounded())
        } else { s.health = nil }
        // Whole system power draw, in milliwatts.
        if let t = d["PowerTelemetryData"] as? [String: Any], let mw = t["SystemLoad"] as? Int, mw > 0 {
            s.watts = Double(mw) / 1000
        } else { s.watts = nil }
        s.adapterWatts = (d["AdapterDetails"] as? [String: Any])?["Watts"] as? Int
    }
}

enum Fmt {
    static func pct(_ v: Double?) -> String { v.map { "\(Int(($0 * 100).rounded()))%" } ?? "unavailable" }
    static func bytes(_ v: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(v), countStyle: .memory) }
    static func disk(_ v: Int64) -> String { ByteCountFormatter.string(fromByteCount: v, countStyle: .file) }
    static func rate(_ v: Double?) -> String {
        guard let v else { return "measuring" }
        return ByteCountFormatter.string(fromByteCount: Int64(v), countStyle: .file) + "/s"
    }
    static func uptime(_ t: TimeInterval) -> String {
        let m = Int(t) / 60, h = m / 60, d = h / 24
        return d > 0 ? "\(d)d \(h % 24)h" : h > 0 ? "\(h)h \(m % 60)m" : "\(m)m"
    }
    static func level(_ f: Double) -> Color { f < 0.6 ? Palette.green : f < 0.85 ? .orange : .red }
}

struct StatRow: View {
    let icon: String
    let title: String
    let value: String
    var detail: String? = nil
    var fraction: Double? = nil
    var tint: Color? = nil
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(.white.opacity(0.7))
                .frame(width: 18)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(title).font(.system(size: 12, weight: .medium)).foregroundColor(.white.opacity(0.85))
                        .lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 6)
                    Text(value).font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundColor(tint ?? .white)
                        .lineLimit(1)
                }
                if let f = fraction {
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.1))
                            Capsule().fill(tint ?? Fmt.level(f))
                                .frame(width: max(3, g.size.width * min(max(f, 0), 1)))
                        }
                    }
                    .frame(height: 4)
                    .animation(.easeOut(duration: 0.4), value: f)
                }
                if let detail {
                    Text(detail).font(.system(size: 10).monospacedDigit())
                        .foregroundColor(.white.opacity(0.5))
                        .lineLimit(1)
                }
            }
        }
    }
}

struct StatsPanel: View {
    @ObservedObject var stats: SystemStats
    @ObservedObject var state: NotchState

    var body: some View {
        let s = stats.snap
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Text("System").font(.system(size: 13, weight: .semibold)).foregroundColor(.white)
                Text("up \(Fmt.uptime(s.uptime))").font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white.opacity(0.5))
                Spacer()
                Image(systemName: "arrow.up.right.square").foregroundColor(.white.opacity(0.5))
                    .help("Open Stats")
            }
            .frame(height: 22)

            StatRow(icon: "cpu", title: "CPU", value: s.cpu == nil ? "measuring" : Fmt.pct(s.cpu),
                    detail: "user \(Fmt.pct(s.cpuUser)) · system \(Fmt.pct(s.cpuSystem)) · load "
                        + (s.load.map { String(format: "%.2f", $0) } ?? "unavailable"),
                    fraction: s.cpu)
            topAppsRow(s)
            memoryRow(s)
            StatRow(icon: "square.stack.3d.up", title: "GPU", value: Fmt.pct(s.gpu), fraction: s.gpu)
            diskRow(s)
            StatRow(icon: "network", title: "Network",
                    value: s.netIn == nil ? "measuring" : "↓ \(Fmt.rate(s.netIn))  ↑ \(Fmt.rate(s.netOut))",
                    detail: "IP \(s.ip ?? "unavailable")")
            wifiRow(s)
            powerRow(s)
            batteryHealthRow(s)
            heatRow(s)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    func memoryRow(_ s: StatsSnapshot) -> some View {
        let total = s.memTotal
        let frac = s.memUsed.map { Double($0) / Double(total) }
        let pressure: (String, Color?) = switch s.pressure {
            case 1: ("normal", nil)
            case 2: ("warning", .orange)
            case 4: ("critical", .red)
            default: ("unavailable", nil)
        }
        return StatRow(icon: "memorychip", title: "Memory",
                       value: s.memUsed.map { "\(Fmt.bytes($0)) of \(Fmt.bytes(total))" } ?? "unavailable",
                       detail: "pressure \(pressure.0) · swap \(s.swapUsed.map(Fmt.bytes) ?? "unavailable")",
                       fraction: frac, tint: pressure.1)
    }

    func diskRow(_ s: StatsSnapshot) -> some View {
        let frac: Double? = {
            guard let f = s.diskFree, let t = s.diskTotal, t > 0 else { return nil }
            return 1 - Double(f) / Double(t)
        }()
        return StatRow(icon: "internaldrive", title: "Storage",
                       value: s.diskFree.map { "\(Fmt.disk($0)) free" } ?? "unavailable",
                       detail: "read \(Fmt.rate(s.diskRead)) · write \(Fmt.rate(s.diskWrite))",
                       fraction: frac)
    }

    func powerRow(_ s: StatsSnapshot) -> some View {
        guard let b = s.battery else {
            return StatRow(icon: "bolt", title: "Power", value: "unavailable")
        }
        let source = s.charging ? "charging" : s.onAC ? "plugged in" : "on battery"
        var parts: [String] = []
        if let w = s.watts { parts.append(String(format: "%.1f W", w)) }
        if s.onAC, let a = s.adapterWatts { parts.append("\(a) W charger") }
        if let m = s.minutesLeft { parts.append(String(format: "%d:%02d %@", m / 60, m % 60, s.charging ? "to full" : "left")) }
        let icon = s.charging ? "battery.100.bolt" : b > 60 ? "battery.75" : b > 30 ? "battery.50" : "battery.25"
        return StatRow(icon: icon, title: "Battery", value: "\(b)% · \(source)",
                       detail: parts.joined(separator: " · "),
                       fraction: Double(b) / 100,
                       tint: b <= 20 && !s.onAC ? .red : Palette.green)
    }

    func topAppsRow(_ s: StatsSnapshot) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "list.number")
                .font(.system(size: 13, weight: .medium)).foregroundColor(.white.opacity(0.7))
                .frame(width: 18).padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text("Top apps").font(.system(size: 12, weight: .medium)).foregroundColor(.white.opacity(0.85))
                    Spacer(minLength: 6)
                    Text("CPU · memory").font(.system(size: 10)).foregroundColor(.white.opacity(0.5))
                }
                if let apps = s.topApps {
                    ForEach(apps, id: \.self) { a in
                        HStack(spacing: 6) {
                            Text(a.name).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 4)
                            Text("\(Int(a.cpu.rounded()))%").foregroundColor(Fmt.level(min(a.cpu / 100, 1)))
                            Text(Fmt.bytes(a.mem)).frame(width: 58, alignment: .trailing)
                        }
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundColor(.white.opacity(0.7))
                    }
                } else {
                    Text("unavailable").font(.system(size: 10)).foregroundColor(.white.opacity(0.5))
                }
            }
        }
    }

    func wifiRow(_ s: StatsSnapshot) -> some View {
        guard s.wifiOn else { return StatRow(icon: "wifi.slash", title: "Wi-Fi", value: "off") }
        guard let rssi = s.wifiRSSI else {
            return StatRow(icon: "wifi.exclamationmark", title: "Wi-Fi", value: "not connected")
        }
        let (word, tint): (String, Color) = rssi >= -60 ? ("strong", Palette.green) : rssi >= -70 ? ("good", Palette.green)
            : rssi >= -80 ? ("weak", .orange) : ("very weak", .red)
        var parts = ["\(rssi) dBm"]
        if let n = s.wifiNoise { parts.append("noise \(n) dBm") }
        if let r = s.wifiRate { parts.append("\(Int(r)) Mbps link") }
        if let b = s.wifiBand { parts.append(b + (s.wifiChannel.map { " ch \($0)" } ?? "")) }
        return StatRow(icon: "wifi", title: s.wifiName.map { "Wi-Fi · \($0)" } ?? "Wi-Fi · name unavailable",
                       value: "signal \(word)", detail: parts.joined(separator: " · "),
                       fraction: min(max(Double(rssi + 90) / 50, 0), 1), tint: tint)
    }

    func batteryHealthRow(_ s: StatsSnapshot) -> some View {
        guard s.battery != nil else {
            return StatRow(icon: "heart", title: "Battery health", value: "unavailable")
        }
        let tint: Color = (s.health ?? 100) >= 80 ? Palette.green : (s.health ?? 100) >= 70 ? .orange : .red
        return StatRow(icon: "heart", title: "Battery health",
                       value: s.health.map { "\($0)% of new" } ?? "unavailable",
                       detail: "\(s.cycles.map { "\($0) cycles" } ?? "cycles unavailable") · condition \(s.batteryCondition ?? "unavailable")",
                       fraction: s.health.map { Double(min($0, 100)) / 100 }, tint: tint)
    }

    func heatRow(_ s: StatsSnapshot) -> some View {
        let (word, tint): (String, Color) = switch s.thermal {
            case .nominal: ("Normal", Palette.green)
            case .fair: ("Warm", Palette.gold)
            case .serious: ("Hot, slowing down", .orange)
            case .critical: ("Too hot", .red)
            @unknown default: ("unavailable", .white)
        }
        return StatRow(icon: "thermometer.medium", title: "Heat", value: word, tint: tint)
    }
}

/// The stats panel, beside the single panel or beside the right split panel.
struct StatsSide: View {
    let split: Bool
    let notch: CGSize
    @ObservedObject var stats: SystemStats
    @ObservedObject var state: NotchState

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        StatsPanel(stats: stats, state: state)
            .frame(width: Layout.statsWidth, height: Layout.statsHeight, alignment: .top)
            .background(shape.fill(Color.black))
            .overlay(shape.strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
            .clipShape(shape)
            .shadow(color: .black.opacity(0.45), radius: 16, y: 8)
            .contentShape(shape)
            .onTapGesture { SystemStats.openStatsApp(); state.onAction?() }
            .onAppear { stats.start(); LocationAsk.shared.askIfNeeded() }
            .onDisappear { stats.stop() }
            .offset(x: Layout.statsX(split: split), y: Layout.statsTop(notch))
    }
}

extension SystemStats {
    static func openStatsApp() {
        let ws = NSWorkspace.shared
        if let url = ws.urlForApplication(withBundleIdentifier: "eu.exelban.Stats")
            ?? ws.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor") {
            ws.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }
}

// MARK: - To do list (panel to the left of the files while the notch is open)

/// Which calendars feed the to do panel and how far ahead it looks. Lives in
/// ~/Library/Application Support/DownloadsNotch/todo-settings.json (override with DN_TODO_SETTINGS), made with
/// these defaults the first time and read again on every reload, so it can change without a rebuild.
struct TodoSettings: Codable, Equatable {
    var classesCalendar = "School"
    var assignmentsCalendar = "Assignments"
    var canvasCalendarContains = "Canvas"          // Google calls it "Luca Guiga Calendar (Canvas)", the Mac "Canvas Assignments"
    var academicCalendarContains = "Academic"
    var enrolledCourses = ["ECE-151", "ECE-174", "THEA-61B", "ECE-129B"]
    var showOfficeHours = false
    var assignmentDays = 7
    var eventDays = 3
    var projectDays = 14                          // anything with "project" in its title shows this far ahead
    var showTasksFile = false

    init() {}
    /// A key left out of the file keeps its default.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = TodoSettings()
        classesCalendar = try c.decodeIfPresent(String.self, forKey: .classesCalendar) ?? d.classesCalendar
        assignmentsCalendar = try c.decodeIfPresent(String.self, forKey: .assignmentsCalendar) ?? d.assignmentsCalendar
        canvasCalendarContains = try c.decodeIfPresent(String.self, forKey: .canvasCalendarContains) ?? d.canvasCalendarContains
        academicCalendarContains = try c.decodeIfPresent(String.self, forKey: .academicCalendarContains) ?? d.academicCalendarContains
        enrolledCourses = try c.decodeIfPresent([String].self, forKey: .enrolledCourses) ?? d.enrolledCourses
        showOfficeHours = try c.decodeIfPresent(Bool.self, forKey: .showOfficeHours) ?? d.showOfficeHours
        assignmentDays = try c.decodeIfPresent(Int.self, forKey: .assignmentDays) ?? d.assignmentDays
        eventDays = try c.decodeIfPresent(Int.self, forKey: .eventDays) ?? d.eventDays
        projectDays = try c.decodeIfPresent(Int.self, forKey: .projectDays) ?? d.projectDays
        showTasksFile = try c.decodeIfPresent(Bool.self, forKey: .showTasksFile) ?? d.showTasksFile
    }

    /// Written as text so the file keeps this order and layout.
    static let defaultFile = """
    {
      "classesCalendar": "School",
      "assignmentsCalendar": "Assignments",
      "canvasCalendarContains": "Canvas",
      "academicCalendarContains": "Academic",
      "enrolledCourses": ["ECE-151", "ECE-174", "THEA-61B", "ECE-129B"],
      "showOfficeHours": false,
      "assignmentDays": 7,
      "eventDays": 3,
      "projectDays": 14,
      "showTasksFile": false
    }

    """
}

/// One line in the to do panel: a task (Assignments or Canvas), a class, an event, or a TASKS.md note.
struct TodoItem: Identifiable, Equatable {
    enum Kind { case task, classMeeting, event, note }
    let id: String            // events: done key (event id + occurrence date); notes: line number
    let kind: Kind
    let title: String         // without the "✓ " done mark
    let calendar: String      // calendar title ("TASKS.md" for notes)
    let start: Date
    let due: Date             // all-day: end of that day; timed: the start time
    let allDay: Bool
    var end: Date?            // events: when it ends (a meeting stops glowing then)
    var location = ""
    var detail = ""           // notes: the Due and Do by text as written
    var done = false
    var doneToday = false
    var canWrite = false      // on Assignments: done is also written to the calendar as "✓ " before the title
    var eventID: String?      // calendarItemIdentifier, to find the event again
    var course: String?       // enrolled course it belongs to ("ECE-151"), from a "[ECE-151-01]" code in the title
    var early = false         // past the usual window, shown only because "project" is in the title: drawn in todoFar
}

/// Fills the to do panel from Calendar (EventKit): today's classes, what's due soon, what's coming up.
/// The only change the app ever makes to a calendar is "✓ " before the title of an Assignments event marked done.
/// Done marks for read only calendars (Canvas) live in todo-done.json next to the settings.
final class TodoStore: ObservableObject {
    static let folder = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support/DownloadsNotch")
    static let settingsURL = ProcessInfo.processInfo.environment["DN_TODO_SETTINGS"].map { URL(fileURLWithPath: $0) }
        ?? folder.appendingPathComponent("todo-settings.json")
    static let doneURL = folder.appendingPathComponent("todo-done.json")
    static let tasksURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["DN_TODO_FILE"]
                              ?? NSHomeDirectory() + "/Library/Mobile Documents/com~apple~CloudDocs/ToDo/TASKS.md")
    static let mark = "✓ "
    static let overdueDays = 60      // how far back to look for Assignments tasks that are overdue and not done
    /// DN_TODO_NOW=2026-12-01T09:00 pretends it is that time (local), for testing the dump on past weeks.
    static let fakeNow: Date? = ProcessInfo.processInfo.environment["DN_TODO_NOW"].flatMap {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd'T'HH:mm"
        return f.date(from: $0)
    }
    static var now: Date { fakeNow ?? Date() }

    enum Access { case asking, granted, denied }
    struct Snapshot {
        var access = Access.asking
        var settings = TodoSettings()
        var classes: [TodoItem] = []
        var dayNotes: [String] = []
        var dueSoon: [TodoItem] = []
        var comingUp: [TodoItem] = []
        var doneToday: [TodoItem] = []
        var notes: [TodoItem] = []
        var meeting = MeetingAlert.none
        var nextChange: Date?
        var found: [String] = []
        var missing: [String] = []
        var problem: String?
    }

    @Published var access = Access.asking
    @Published var settings = TodoSettings()
    @Published var classes: [TodoItem] = []      // today's class meetings
    @Published var dayNotes: [String] = []       // holiday or no class day today (Academic calendar)
    @Published var dueSoon: [TodoItem] = []      // open tasks, soonest first, overdue included
    @Published var comingUp: [TodoItem] = []     // other events in the next few days
    @Published var doneToday: [TodoItem] = []    // checked today; gone after midnight
    @Published var notes: [TodoItem] = []        // TASKS.md, read only (showTasksFile)
    @Published var meeting = MeetingAlert.none   // a meeting still ahead today: the closed notch glows
    @Published var hoveredTodo: String?          // the Coming up row under the pointer shows its x (no @State available)
    @Published var found: [String] = []          // calendar titles in use
    @Published var missing: [String] = []        // "Assignments calendar not found"
    @Published var problem: String?

    let ek = EKEventStore()
    private let queue = DispatchQueue(label: "local.downloadsnotch.todo")   // every calendar read and write
    private var timers: [Timer] = []
    private var day = TodoStore.dayString(Date())
    private var pending: DispatchWorkItem?
    private var observer: Any?
    private var wakeObserver: Any?
    private var nextTimer: Timer?          // one reload the moment something shown changes (an event ends)
    private(set) var nextChange: Date?
    private var hadAccess = false          // queue only
    private var writeProblem: String?      // queue only: the last write to Assignments that failed

    // MARK: Refreshing

    func start() {
        requestAccess { [weak self] in self?.reload() }
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: ek, queue: .main) { [weak self] _ in
            self?.reloadSoon()
        }
        // After sleep the list may be hours old: read again as soon as the Mac wakes.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                                                                         object: nil, queue: .main) { [weak self] _ in
            self?.reloadSoon()
        }
        timers = [
            Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in self?.reload() },
            // Right after midnight: yesterday's done items drop off and the due labels move on a day.
            Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.checkDay() },
        ]
    }

    private func checkDay() {
        let d = Self.dayString(Date())
        if d != day { day = d; reload() }
    }

    /// Asks once (macOS shows its own prompt); later answers come from System Settings.
    func requestAccess(_ then: @escaping () -> Void) {
        guard EKEventStore.authorizationStatus(for: .event) == .notDetermined else { then(); return }
        ek.requestFullAccessToEvents { ok, err in
            if let err { log("todo: calendar access error \(err.localizedDescription)") }
            log("todo: calendar access \(ok ? "granted" : "denied")")
            DispatchQueue.main.async(execute: then)
        }
    }

    /// Calendar changes arrive in bursts while syncing: wait for a quiet second.
    func reloadSoon() {
        pending?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.reload() }
        pending = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: w)
    }

    func reload(_ then: (() -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            let snap = self.read()
            DispatchQueue.main.async { self.apply(snap); then?() }
        }
    }

    private func apply(_ s: Snapshot) {
        if access != s.access { access = s.access }
        if settings != s.settings { settings = s.settings }
        if classes != s.classes { classes = s.classes }
        if dayNotes != s.dayNotes { dayNotes = s.dayNotes }
        if dueSoon != s.dueSoon { dueSoon = s.dueSoon }
        if comingUp != s.comingUp { comingUp = s.comingUp }
        if doneToday != s.doneToday { doneToday = s.doneToday }
        if notes != s.notes { notes = s.notes }
        if meeting != s.meeting { meeting = s.meeting }
        if found != s.found { found = s.found }
        if missing != s.missing { missing = s.missing }
        if problem != s.problem { problem = s.problem }
        schedule(s.nextChange)
    }

    /// One reload a second after `at`, so a meeting leaves the list when it ends, not up to 5 minutes later.
    /// Added for every run loop mode, so scrolling the panel doesn't hold it back. The 5 minute timer stays as a backstop.
    private func schedule(_ at: Date?) {
        nextTimer?.invalidate(); nextTimer = nil
        nextChange = at
        guard Self.fakeNow == nil, let at else { return }
        let t = Timer(fire: max(at, Date()).addingTimeInterval(1), interval: 0, repeats: false) { [weak self] _ in self?.reload() }
        t.tolerance = 1
        RunLoop.main.add(t, forMode: .common)
        nextTimer = t
    }

    // MARK: Reading the calendars (on the queue)

    private func read() -> Snapshot {
        var s = Snapshot()
        let now = Self.now
        s.settings = loadSettings(&s.problem)
        let set = s.settings
        if set.showTasksFile { s.notes = Self.readTasksFile() }
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: s.access = .granted
        case .notDetermined: return s
        default: s.access = .denied; hadAccess = false; return s
        }
        if !hadAccess { ek.reset(); hadAccess = true }     // access granted since the store was made
        if s.problem == nil { s.problem = writeProblem }

        let cal = Calendar.current
        let today = cal.startOfDay(for: now)
        func dayStart(_ n: Int) -> Date { cal.date(byAdding: .day, value: n, to: today) ?? today.addingTimeInterval(Double(n) * 86400) }
        // "The next N days" runs to the end of the Nth day after today.
        let tasksEnd = dayStart(max(0, set.assignmentDays) + 1)
        let eventsEnd = dayStart(max(0, set.eventDays) + 1)
        // Anything with "project" in its title shows from further out (projectDays), in Due soon and Coming up.
        let projectEnd = dayStart(max(0, set.projectDays) + 1)
        func inReach(_ e: EKEvent, _ end: Date) -> Bool { e.startDate < end || (e.startDate < projectEnd && Self.isProject(e.title ?? "")) }

        // Calendars are found by title, never by id. A writable match wins over a read only one.
        let all = ek.calendars(for: .event)
        func pick(_ role: String, _ key: String, exact: Bool) -> EKCalendar? {
            let hits = key.isEmpty ? [] : all.filter { exact ? $0.title == key : $0.title.localizedCaseInsensitiveContains(key) }
            guard let c = hits.first(where: \.allowsContentModifications) ?? hits.first else {
                s.missing.append("\(role) calendar not found"); return nil
            }
            s.found.append(c.title)
            return c
        }
        let school = pick(set.classesCalendar.isEmpty ? "Classes" : set.classesCalendar, set.classesCalendar, exact: true)
        let assignments = pick(set.assignmentsCalendar.isEmpty ? "Assignments" : set.assignmentsCalendar,
                               set.assignmentsCalendar, exact: true)
        let canvas = pick("Canvas", set.canvasCalendarContains, exact: false)
        let academic = pick("Academic", set.academicCalendarContains, exact: false)

        func events(_ c: EKCalendar?, _ from: Date, _ to: Date) -> [EKEvent] {
            guard let c, from < to else { return [] }
            return ek.events(matching: ek.predicateForEvents(withStart: from, end: to, calendars: [c]))
        }
        let doneAt = loadDone()
        func item(_ e: EKEvent, _ kind: TodoItem.Kind) -> TodoItem {
            let raw = (e.title ?? "").trimmingCharacters(in: .whitespaces)
            let marked = raw.hasPrefix("✓")
            let title = marked ? String(raw.dropFirst()).trimmingCharacters(in: .whitespaces) : raw
            let start: Date = e.startDate
            let occurrence: Date = e.occurrenceDate ?? start
            let key = (e.calendarItemExternalIdentifier ?? e.calendarItemIdentifier) + "@" + Self.iso.string(from: occurrence)
            let due = e.isAllDay ? cal.startOfDay(for: start).addingTimeInterval(86400 - 1) : start
            var it = TodoItem(id: key, kind: kind, title: title.isEmpty ? "(No title)" : title,
                              calendar: e.calendar?.title ?? "", start: start, due: due, allDay: e.isAllDay)
            it.end = e.endDate
            it.location = (e.location ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            it.eventID = e.calendarItemIdentifier
            it.course = Self.course(of: title, in: set.enrolledCourses)
            it.canWrite = assignments.map { e.calendar?.calendarIdentifier == $0.calendarIdentifier && $0.allowsContentModifications } ?? false
            let at = doneAt[key]
            if it.canWrite {
                // The calendar says whether it's done; the local file only says when.
                it.done = marked
                it.doneToday = marked && (at.map { cal.isDate($0, inSameDayAs: now) }
                                          ?? e.lastModifiedDate.map { cal.isDate($0, inSameDayAs: now) } ?? false)
            } else {
                it.done = at != nil || marked
                it.doneToday = at.map { cal.isDate($0, inSameDayAs: now) } ?? false
            }
            return it
        }
        // Far out: starts after the usual window ends, so only the project rule let it in.
        func tagEarly(_ i: TodoItem, _ usualEnd: Date) -> TodoItem { var i = i; i.early = i.start >= usualEnd; return i }
        func unique(_ items: [TodoItem]) -> [TodoItem] {
            var seen = Set<String>()
            return items.filter { seen.insert($0.title + "|" + Self.iso.string(from: $0.start)).inserted }
        }

        // 1. Today's classes, plus a line when the Academic calendar says there are none.
        s.classes = unique(events(school, today, dayStart(1)).filter(Self.isClass).map { item($0, .classMeeting) })
            .sorted { $0.start < $1.start }
        let academicSoon = events(academic, today, eventsEnd)
        let offToday = academicSoon.filter { $0.startDate < dayStart(1) && Self.isNoClassDay($0.title ?? "") }
        s.dayNotes = offToday.map { ($0.title ?? "").trimmingCharacters(in: .whitespaces) }
            .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }

        // 2. Due soon: Assignments (overdue ones too) and enrolled Canvas courses, one copy of each.
        let mine = events(assignments, dayStart(-Self.overdueDays), max(tasksEnd, projectEnd))
            .filter { inReach($0, tasksEnd) }.map { tagEarly(item($0, .task), tasksEnd) }
            .filter { $0.due >= today || !$0.done || $0.doneToday }
        let theirs = events(canvas, today, max(tasksEnd, projectEnd)).filter { e in
            guard inReach(e, tasksEnd) else { return false }
            let t = (e.title ?? "").trimmingCharacters(in: .whitespaces)
            if !set.showOfficeHours && t.lowercased().hasPrefix("office hours") { return false }
            return Self.course(of: t, in: set.enrolledCourses) != nil
        }.map { tagEarly(item($0, .task), tasksEnd) }.filter { $0.due >= today }
        func sameKey(_ i: TodoItem) -> String { [i.course ?? "", Self.dayString(i.due), Self.plain(i.title)].joined(separator: "|") }
        let mineKeys = Set(mine.filter { $0.course != nil }.map(sameKey))
        let tasks = unique(mine + theirs.filter { !mineKeys.contains(sameKey($0)) })
        let soonest: (TodoItem, TodoItem) -> Bool = { ($0.due, $0.title) < ($1.due, $1.title) }
        s.dueSoon = tasks.filter { !$0.done }.sorted(by: soonest)
        s.doneToday = tasks.filter(\.doneToday).sorted(by: soonest)

        // 3. Coming up: other School events, and Academic days off and first days of classes in the next few days
        //    (the registrar's deadlines and "quarter ends" dates are left out).
        let schoolSoon = events(school, now, max(eventsEnd, projectEnd))
            .filter { !Self.isClass($0) && $0.endDate > now && inReach($0, eventsEnd) }
        let offKeys = Set(offToday.map { $0.calendarItemIdentifier + Self.iso.string(from: $0.startDate) })
        let academicDates = academicSoon.filter { $0.startDate >= today && Self.isKeyDate($0.title ?? "")
            && !offKeys.contains($0.calendarItemIdentifier + Self.iso.string(from: $0.startDate)) }
        // An event hidden with its x (a done mark in todo-done.json) stays out, along with its glow and count.
        s.comingUp = unique((schoolSoon + academicDates).map { tagEarly(item($0, .event), eventsEnd) }).filter { !$0.done }
            .sorted { ($0.start, $0.title) < ($1.start, $1.title) }

        // 4. The closed notch glows on a day with a meeting still ahead, and pulses from an hour before it until it ends.
        let todays = (s.comingUp + s.dueSoon).filter { Self.isMeeting($0.title) && cal.isDate($0.start, inSameDayAs: now) && ($0.end ?? $0.due) > now }
        s.meeting = todays.contains { $0.allDay || $0.start.timeIntervalSince(now) <= 3600 } ? .soon : todays.isEmpty ? .none : .today

        // 5. Read again the moment something shown changes: an event ends and leaves Coming up, a class starts and dims,
        //    a task's time passes and it turns Overdue, a meeting's last hour starts and the closed notch breathes.
        let moments = (s.classes + s.dueSoon + s.comingUp).flatMap { i in
            [i.start, i.due, i.end ?? i.due] + (Self.isMeeting(i.title) ? [i.start.addingTimeInterval(-3600)] : [])
        }
        s.nextChange = moments.filter { $0 > now }.min()
        return s
    }

    // MARK: Done marks

    /// Mark done or not done. Read only calendars keep the mark in todo-done.json;
    /// Assignments also gets "✓ " written before its title, so Claude can see it.
    func setDone(_ item: TodoItem, _ on: Bool, undoable: Bool = true, then: (() -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            var rec = self.loadDone()
            rec[item.id] = on ? Date() : nil
            self.saveDone(rec)
            let ok = item.canWrite ? self.writeMark(item, on) : true
            let event = item.kind == .event
            log("todo: \(event ? (on ? "hid" : "unhid") : (on ? "done" : "not done")) \(item.title)\(ok ? "" : " (calendar write failed)")")
            let snap = self.read()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.apply(snap)
                defer { then?() }
                guard ok, undoable else { return }
                UndoStack.shared.push("\(event ? (on ? "hide" : "unhide") : (on ? "check" : "uncheck")) \(item.title)") { [weak self] in
                    guard let self else { return false }
                    // A hidden event lives only in todo-done.json, so putting it back is always safe.
                    if event { self.setDone(item, !on, undoable: false); return true }
                    // Only while it still looks the way this change left it.
                    guard let cur = (self.dueSoon + self.doneToday).first(where: { $0.id == item.id }),
                          cur.done == on else { return false }
                    self.setDone(cur, !on, undoable: false)
                    return true
                }
            }
        }
    }

    /// Click away an event in Coming up (only this occurrence). Cmd+Z brings it back.
    func hide(_ item: TodoItem) { setDone(item, true) }

    private func writeMark(_ item: TodoItem, _ on: Bool) -> Bool {
        guard let id = item.eventID, let first = ek.calendarItem(withIdentifier: id) as? EKEvent else {
            writeProblem = "Couldn't find \(item.title) in Assignments"; return false
        }
        var ev = first
        if first.hasRecurrenceRules {     // a repeating event: change only this occurrence
            let near = ek.events(matching: ek.predicateForEvents(withStart: item.start.addingTimeInterval(-60),
                                                                 end: item.start.addingTimeInterval(60), calendars: [first.calendar]))
            guard let one = near.first(where: { $0.calendarItemIdentifier == id && $0.startDate == item.start }) else {
                writeProblem = "Couldn't find \(item.title) in Assignments"; return false
            }
            ev = one
        }
        let raw = (ev.title ?? "").trimmingCharacters(in: .whitespaces)
        let bare = raw.hasPrefix("✓") ? String(raw.dropFirst()).trimmingCharacters(in: .whitespaces) : raw
        ev.title = on ? Self.mark + bare : bare
        do {
            try ek.save(ev, span: .thisEvent, commit: true)
            writeProblem = nil
            return true
        } catch {
            log("todo: couldn't write to Assignments: \(error)")
            writeProblem = "Couldn't save to Assignments: \(error.localizedDescription)"
            return false
        }
    }

    private func loadDone() -> [String: Date] {
        guard let data = try? Data(contentsOf: Self.doneURL) else { return [:] }
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        return (try? d.decode([String: Date].self, from: data)) ?? [:]
    }

    private func saveDone(_ rec: [String: Date]) {
        let cutoff = Date().addingTimeInterval(-120 * 86400)       // marks this old belong to items long gone
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
            try e.encode(rec.filter { $0.value > cutoff }).write(to: Self.doneURL, options: .atomic)
        } catch { log("todo: couldn't save done marks: \(error)") }
    }

    // MARK: Settings and TASKS.md

    static func makeSettingsFile() {
        guard !FileManager.default.fileExists(atPath: settingsURL.path) else { return }
        do {
            try FileManager.default.createDirectory(at: settingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try TodoSettings.defaultFile.write(to: settingsURL, atomically: true, encoding: .utf8)
            log("todo: made \(settingsURL.path)")
        } catch { log("todo: couldn't make settings file: \(error)") }
    }

    private func loadSettings(_ problem: inout String?) -> TodoSettings {
        Self.makeSettingsFile()
        guard let data = try? Data(contentsOf: Self.settingsURL) else {
            problem = "Can't read todo-settings.json, using defaults"; return TodoSettings()
        }
        do { return try JSONDecoder().decode(TodoSettings.self, from: data) } catch {
            log("todo: settings file: \(error)")
            problem = "todo-settings.json has a mistake, using defaults"
            return TodoSettings()
        }
    }

    /// TASKS.md lines (`- [ ] **Title** - Due: <when> | Do by: <when> | details`), read only.
    static func readTasksFile() -> [TodoItem] {
        guard let text = try? String(contentsOf: tasksURL, encoding: .utf8) else { return [] }
        return text.components(separatedBy: "\n").enumerated().compactMap { i, raw in
            let t = raw.trimmingCharacters(in: .whitespaces)
            let open = t.hasPrefix("- [ ] "), closed = t.hasPrefix("- [x] ") || t.hasPrefix("- [X] ")
            guard open || closed else { return nil }
            let rest = String(t.dropFirst(6))
            var title = rest, tail = ""
            if rest.hasPrefix("**"), let end = rest.range(of: "**", range: rest.index(rest.startIndex, offsetBy: 2)..<rest.endIndex) {
                title = String(rest[rest.index(rest.startIndex, offsetBy: 2)..<end.lowerBound])
                tail = String(rest[end.upperBound...]).trimmingCharacters(in: .whitespaces)
                if tail.hasPrefix("- ") { tail = String(tail.dropFirst(2)) }
            }
            var it = TodoItem(id: "note-\(i)", kind: .note, title: title, calendar: "TASKS.md",
                              start: .distantFuture, due: .distantFuture, allDay: true)
            it.detail = tail.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }.joined(separator: " · ")
            it.done = closed
            return it
        }
    }

    // MARK: Rules and labels

    static let iso = ISO8601DateFormatter()
    static func dayString(_ d: Date) -> String { fmt("yyyy-MM-dd", d) }
    static func fmt(_ pattern: String, _ d: Date) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = pattern   // local time zone
        return f.string(from: d)
    }
    static func daysFromToday(_ d: Date) -> Int {
        let c = Calendar.current
        return c.dateComponents([.day], from: c.startOfDay(for: now), to: c.startOfDay(for: d)).day ?? 0
    }

    /// "meeting" anywhere in the title ("IEEE Club meeting", "Meeting with Dr. Lee"): the row glows.
    static func isMeeting(_ title: String) -> Bool {
        title.range(of: #"\bmeeting"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// "project" anywhere in the title ("IEEE prototype project"): shows projectDays ahead instead of the usual window.
    static func isProject(_ title: String) -> Bool {
        title.range(of: #"\bproject"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// A meeting row pulses while the meeting is still ahead today; on later days it glows without moving.
    static func meetingPulses(_ i: TodoItem) -> Bool {
        Calendar.current.isDate(i.start, inSameDayAs: now) && (i.end ?? i.due) > now
    }

    /// A class meeting: a repeating event whose title starts with a course code ("ECE 174 Lab", "THEA 61B").
    static func isClass(_ e: EKEvent) -> Bool {
        guard e.hasRecurrenceRules || e.isDetached else { return false }
        let t = (e.title ?? "").trimmingCharacters(in: .whitespaces)
        return t.range(of: #"^[A-Za-z]+ [0-9]+[A-Za-z]?(?![A-Za-z0-9])"#, options: .regularExpression) != nil
    }

    /// Academic calendar titles that mean no regular classes: holidays ("Labor Day", "Winter Holidays"),
    /// campus closure, finals.
    /// Academic dates worth seeing ahead: days off, and the first day of instruction.
    static func isKeyDate(_ title: String) -> Bool {
        isNoClassDay(title) || title.lowercased().trimmingCharacters(in: .whitespaces).hasPrefix("instruction begins")
    }

    /// The event's title as saved in the calendar database (with any "✓ "), read with a fresh store. For tests.
    func storedTitle(_ item: TodoItem) -> String {
        guard let id = item.eventID else { return "(no event)" }
        return (EKEventStore().calendarItem(withIdentifier: id) as? EKEvent)?.title ?? "(not found)"
    }

    static func isNoClassDay(_ title: String) -> Bool {
        let t = title.lowercased().trimmingCharacters(in: .whitespaces)
        return ["holiday", "closure", "closed", "no class", "no instruction", "final exam", "juneteenth"].contains { t.contains($0) }
            || t.hasSuffix(" day")
    }

    /// The enrolled course a title belongs to, from its bracket code: "Homework 6 [ECE-151-01]" is "ECE-151".
    static func course(of title: String, in enrolled: [String]) -> String? {
        guard let open = title.lastIndex(of: "["), let close = title[open...].firstIndex(of: "]") else { return nil }
        let code = title[title.index(after: open)..<close].trimmingCharacters(in: .whitespaces).uppercased()
        return enrolled.first { c in
            let c = c.trimmingCharacters(in: .whitespaces).uppercased()
            return !c.isEmpty && (code == c || code.hasPrefix(c + "-"))
        }
    }

    /// Title for matching copies: lowercased, without the bracket code.
    static func plain(_ title: String) -> String {
        var t = title
        if let open = t.lastIndex(of: "["), let close = t[open...].firstIndex(of: "]") { t.removeSubrange(open...close) }
        return t.trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// "Overdue", "Due today", "Due tomorrow", "Due Fri", then "Due Dec 17" a week or more out.
    static func dueLabel(_ i: TodoItem) -> String {
        let n = daysFromToday(i.due)
        if !i.done && i.due < now { return n == 0 ? "Overdue" : "Overdue, \(fmt("MMM d", i.due))" }
        switch n {
        case 0: return "Due today"
        case 1: return "Due tomorrow"
        case 2...6: return "Due " + fmt("EEE", i.due)
        default: return "Due " + fmt("MMM d", i.due)
        }
    }
    static func dueTime(_ i: TodoItem) -> String { i.allDay ? "" : fmt("h:mm a", i.due) }
    /// The chip on a far out row: "in 11 days".
    static func farLabel(_ i: TodoItem) -> String { "in \(daysFromToday(i.kind == .task ? i.due : i.start)) days" }

    /// Coming up: "Today", "Tomorrow" or the weekday, "Dec 24" a week or more out, then the time.
    static func whenLabel(_ i: TodoItem) -> String {
        let n = daysFromToday(max(i.start, Calendar.current.startOfDay(for: now)))
        let day = n <= 0 ? "Today" : n == 1 ? "Tomorrow" : n <= 6 ? fmt("EEE", i.start) : fmt("MMM d", i.start)
        return i.allDay ? day : day + " " + fmt("h:mm a", i.start)
    }

    static func openCalendar(_ item: TodoItem?) {
        if let id = item?.eventID?.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
           let url = URL(string: "ical://ekevent/\(id)?method=show&options=more"), NSWorkspace.shared.open(url) { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Calendar.app"))
    }

    /// DN_PREVIEW=todos-dump: the groups as the panel would show them, to the log (and stdout).
    func dump() {
        var out = ["todos-dump: now \(Self.fmt("EEE MMM d yyyy h:mm a", Self.now)), access \(access)",
                   "calendars found: " + (found.isEmpty ? "none" : found.joined(separator: ", "))]
        out += missing
        if let problem { out.append("problem: \(problem)") }
        func group(_ name: String, _ items: [TodoItem], _ info: (TodoItem) -> String) {
            out.append("\(name) (\(items.count))")
            out += items.map { i in
                let tag = Self.isMeeting(i.title) ? (Self.meetingPulses(i) ? " | meeting, pulsing" : " | meeting") : ""
                let far = i.early ? " | far out, \(Self.farLabel(i))" : ""
                return "  \(i.title) | \(i.calendar) | \(info(i))" + tag + far
            }
        }
        out.append("meeting glow on the closed notch: \(meeting)")
        out.append("next reload: " + (nextChange.map { Self.fmt("EEE MMM d h:mm:ss a", $0) } ?? "only the 5 minute timer"))
        out += dayNotes.map { "No classes today: \($0)" }
        group("Today's classes", classes) { Self.fmt("h:mm a", $0.start) + ($0.location.isEmpty ? "" : " | \($0.location)") }
        group("Due soon", dueSoon) { Self.dueLabel($0) + " | " + (Self.dueTime($0).isEmpty ? "all day" : Self.dueTime($0)) }
        group("Coming up", comingUp) { Self.whenLabel($0) }
        group("Done today", doneToday) { Self.dueLabel($0) + " | " + (Self.dueTime($0).isEmpty ? "all day" : Self.dueTime($0)) }
        if settings.showTasksFile { group("Notes", notes) { $0.detail } }
        for l in out { log(l); print(l) }
    }
}

/// What the closed notch shows for today's meetings: nothing, a still gold glow, or a pulse (an hour before until it ends).
enum MeetingAlert: Equatable { case none, today, soon }

/// A slow gold breath: only its opacity moves, about 1.4 s each way. Holds still with Reduce Motion.
struct GoldBreath<S: View>: View {
    let shape: S
    let pulse: Bool
    var body: some View {
        if pulse && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            shape.phaseAnimator([0.25, 1.0]) { v, o in v.opacity(o) } animation: { _ in .easeInOut(duration: 1.4) }
        } else {
            shape.opacity(pulse ? 0.8 : 0.45)
        }
    }
}

/// A meeting row: a gold outline and wash, and while the meeting is still ahead today, a breathing glow.
/// The row keeps its place: the frame grows out to the sides, the words don't move.
struct MeetingGlow: ViewModifier {
    let on: Bool
    let pulse: Bool
    func body(content: Content) -> some View {
        if on {
            let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
            content
                .padding(.vertical, 4)
                .padding(.horizontal, 6)
                .background {
                    ZStack {
                        shape.fill(Palette.gold.opacity(0.08))
                        GoldBreath(shape: shape.strokeBorder(Palette.gold, lineWidth: 1.2)
                                    .shadow(color: Palette.gold.opacity(0.7), radius: 6), pulse: pulse)
                    }
                }
                .padding(.horizontal, -6)
        } else {
            content
        }
    }
}

/// "in 11 days" on a far out row, in light cyan, so it can't pass for one due this week.
struct FarChip: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 9, weight: .semibold))
            .foregroundColor(Palette.todoFar)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Capsule().fill(Palette.todoFar.opacity(0.16)))
            .overlay(Capsule().strokeBorder(Palette.todoFar.opacity(0.45), lineWidth: 0.6))
    }
}

/// A task in Due soon or Done today: click the circle to mark it done.
struct TodoRow: View {
    let item: TodoItem
    @ObservedObject var store: TodoStore
    var body: some View {
        let overdue = !item.done && item.due < TodoStore.now
        let far = !item.done && item.early
        let ink = item.done ? Palette.todoDone : far ? Palette.todoFar : Palette.todoOpen
        let time = TodoStore.dueTime(item)
        HStack(alignment: .top, spacing: 9) {
            Button { store.setDone(item, !item.done) } label: {
                Image(systemName: item.done ? "checkmark.circle.fill" : far ? "circle.dashed" : "circle")
                    .font(.system(size: 15))
                    .foregroundColor(ink)
            }
            .buttonStyle(.plain)
            .help(item.done ? "Mark as not done" : "Mark as done")
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(ink)
                    .strikethrough(item.done, color: Palette.todoDone.opacity(0.7))
                    .lineLimit(2)
                HStack(spacing: 4) {
                    if far { FarChip(text: TodoStore.farLabel(item)) }
                    Text(TodoStore.dueLabel(item))
                        .fontWeight(overdue ? .semibold : .regular)
                        .foregroundColor(overdue ? Palette.todoOpen : .white.opacity(0.45))
                    if !time.isEmpty { Text(time) }
                    Text("· " + (item.course ?? item.calendar))
                }
                .font(.system(size: 10))
                .foregroundColor(.white.opacity(0.45))
                .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .modifier(MeetingGlow(on: !item.done && TodoStore.isMeeting(item.title), pulse: TodoStore.meetingPulses(item)))
        .help(item.calendar)
        .contextMenu {
            Button(item.done ? "Mark as not done" : "Mark as done") { store.setDone(item, !item.done) }
            Button("Open in Calendar") { TodoStore.openCalendar(item) }
        }
    }
}

/// A class or an event: nothing to check off. Coming up rows (given the store) show an x on hover to hide them.
struct TodoEventRow: View {
    let item: TodoItem
    let when: String
    var store: TodoStore? = nil
    var hover = false
    var body: some View {
        let over = item.kind == .classMeeting && item.start < TodoStore.now   // classes that already started are dimmed
        let meeting = TodoStore.isMeeting(item.title)
        let far = item.early
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: meeting ? "person.2.fill" : far ? "calendar.badge.clock" : item.kind == .classMeeting ? "book.closed" : "calendar")
                .font(.system(size: meeting ? 10 : 11))
                .foregroundColor(meeting ? Palette.gold : far ? Palette.todoFar : .white.opacity(0.5))
                .frame(width: 15, height: 15)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(far ? Palette.todoFar : .white.opacity(over ? 0.45 : 0.9))
                    .lineLimit(2)
                HStack(spacing: 4) {
                    if far { FarChip(text: TodoStore.farLabel(item)) }
                    Text([when, item.location].filter { !$0.isEmpty }.joined(separator: " · "))
                }
                    .font(.system(size: 10))
                    .foregroundColor(.white.opacity(0.45))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if let store {
                Button { store.hoveredTodo = nil; store.hide(item) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(.white.opacity(0.6))
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(hover ? 1 : 0)
                .allowsHitTesting(hover)
                .help("Hide this one (\(when)). Cmd+Z brings it back.")
            }
        }
        .contentShape(Rectangle())
        .onHover { inside in
            guard let store else { return }
            if inside { store.hoveredTodo = item.id } else if store.hoveredTodo == item.id { store.hoveredTodo = nil }
        }
        .animation(.easeOut(duration: 0.12), value: hover)
        .modifier(MeetingGlow(on: meeting, pulse: TodoStore.meetingPulses(item)))
        .help(item.calendar)
        .contextMenu {
            if let store { Button("Hide this one") { store.hide(item) } }
            Button("Open in Calendar") { TodoStore.openCalendar(item) }
        }
    }
}

/// A TASKS.md line, read only.
struct TodoNoteRow: View {
    let item: TodoItem
    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "note.text").font(.system(size: 11)).foregroundColor(.white.opacity(0.5)).frame(width: 15, height: 15)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.white.opacity(item.done ? 0.4 : 0.8))
                    .strikethrough(item.done)
                    .lineLimit(2)
                if !item.detail.isEmpty {
                    Text(item.detail).font(.system(size: 10)).foregroundColor(.white.opacity(0.45)).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .contextMenu { Button("Open TASKS.md") { NSWorkspace.shared.open(TodoStore.tasksURL) } }
    }
}

struct TodoPanel: View {
    @ObservedObject var store: TodoStore
    @ObservedObject var state: NotchState
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("To Do").font(.system(size: 13, weight: .semibold)).foregroundColor(.white)
                Text("\(store.dueSoon.count)").font(.system(size: 11, weight: .medium)).foregroundColor(.white.opacity(0.5))
                Spacer()
                Menu {
                    Button("Open to do settings") { TodoStore.makeSettingsFile(); NSWorkspace.shared.open(TodoStore.settingsURL) }
                    Button("Open Calendar") { TodoStore.openCalendar(nil) }
                    Button("Reload") { store.reload() }
                    if store.settings.showTasksFile { Button("Open TASKS.md") { NSWorkspace.shared.open(TodoStore.tasksURL) } }
                } label: {
                    Image(systemName: "ellipsis").foregroundColor(.white.opacity(0.8))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }
            .frame(height: 22)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 9) {
                    switch store.access {
                    case .asking:
                        quiet("Waiting for calendar access…")
                    case .denied:
                        Text("Calendar access is off, so this list can't read your calendars.")
                            .font(.system(size: 11)).foregroundColor(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Open Privacy & Security") {
                            if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
                                NSWorkspace.shared.open(u)
                            }
                        }
                        .controlSize(.small)
                    case .granted:
                        calendarGroups
                    }
                    if store.settings.showTasksFile {
                        heading("Notes")
                        if store.notes.isEmpty { quiet("Nothing in TASKS.md.") }
                        ForEach(store.notes) { TodoNoteRow(item: $0) }
                    }
                    if !store.doneToday.isEmpty {
                        heading("Done today · clears at midnight", 0.35)
                        ForEach(store.doneToday) { TodoRow(item: $0, store: store) }
                    }
                    if let p = store.problem {
                        Text(p).font(.system(size: 10)).foregroundColor(.orange).padding(.top, 4)
                    }
                    ForEach(store.missing, id: \.self) { quiet($0) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    @ViewBuilder var calendarGroups: some View {
        heading("Today's classes")
        ForEach(store.dayNotes, id: \.self) { n in
            Text(n).font(.system(size: 11, weight: .medium)).foregroundColor(Palette.todoDone)
        }
        if store.classes.isEmpty { quiet("No classes today.") }
        ForEach(store.classes) { TodoEventRow(item: $0, when: TodoStore.fmt("h:mm a", $0.start)) }

        heading("Due soon")
        if store.dueSoon.isEmpty { quiet("Nothing due in the next \(store.settings.assignmentDays) days.") }
        ForEach(store.dueSoon) { TodoRow(item: $0, store: store) }

        heading("Coming up")
        if store.comingUp.isEmpty { quiet("Nothing in the next \(store.settings.eventDays) days.") }
        ForEach(store.comingUp) { TodoEventRow(item: $0, when: TodoStore.whenLabel($0), store: store, hover: store.hoveredTodo == $0.id) }
    }

    func heading(_ s: String, _ opacity: Double = 0.5) -> some View {
        Text(s).font(.system(size: 10, weight: .semibold)).foregroundColor(.white.opacity(opacity)).padding(.top, 2)
    }
    func quiet(_ s: String) -> some View {
        Text(s).font(.system(size: 11)).foregroundColor(.white.opacity(0.4))
    }
}

/// The to do panel, mirrored on the left: beside the single panel, or beside the left split panel.
struct TodoSide: View {
    let split: Bool
    let notch: CGSize
    @ObservedObject var store: TodoStore
    @ObservedObject var state: NotchState
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        TodoPanel(store: store, state: state)
            .frame(width: Layout.statsWidth, height: Layout.statsHeight, alignment: .top)
            .background(shape.fill(Color.black))
            .overlay(shape.strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
            .clipShape(shape)
            .shadow(color: .black.opacity(0.45), radius: 16, y: 8)
            .contentShape(shape)
            .onTapGesture {}          // clicks on the panel itself do not dismiss the split view
            .offset(x: -Layout.statsX(split: split), y: Layout.statsTop(notch))
    }
}

// MARK: - Window

final class Previewer: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    var url: URL?
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { url == nil ? 0 : 1 }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! { url as NSURL? }
}

final class NotchPanel: NSPanel {
    let previewer = Previewer()
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = previewer
        panel.delegate = previewer
    }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        panel.delegate = nil
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = DownloadsModel()
    let state = NotchState()
    let stats = SystemStats()
    let todos = TodoStore()
    var statsRect: NSRect = .zero     // stats panel beside the single view, in screen coordinates
    var todoRect: NSRect = .zero      // to do panel (left) beside the single view, in screen coordinates
    var panel: NotchPanel!
    var timer: Timer?
    var notchRect: NSRect = .zero
    var expandedRect: NSRect = .zero
    var outsideSince: Date?
    var waitForLeave = false          // after closing, the pointer must leave the notch before it reopens
    var clickMonitor: Any?
    var holdAfterMerge = false        // merged from the split view: stays open like the split did until the pointer visits it
    var keyMonitor: Any?
    var previewing = false
    var lastTrashSound = Date.distantPast
    var dragBaseline = NSPasteboard(name: .drag).changeCount
    var fileDragging = false
    var dropZone: NSRect = .zero
    var converterRect: NSRect = .zero // converter card below the single view, in screen coordinates
    func sound(_ name: String, volume: Float = 0.35) { Sound.play(name, state.soundsOn, volume: volume) }
    func trashSound() {
        guard Date().timeIntervalSince(lastTrashSound) > 1.5 else { return }
        lastTrashSound = Date()
        sound("Blow", volume: 0.6)
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        state.onAction = { [weak self] in self?.closeSplit() }
        state.onDismiss = { [weak self] in self?.closeSplit() }
        model.willChange = { [weak self] old, new in self?.itemsWillChange(old: old, new: new) }
        model.onTrashed = { [weak self] in self?.trashSound() }
        model.onExtracted = { [weak self] zip, placed, clean in self?.unzipped(zip: zip, placed: placed, clean: clean) }
        model.onConverted = { [weak self] src, kind, result, placed in
            self?.converted(src: src, kind: kind, result: result, placed: placed)
        }
        state.onTrashDrop = { [weak self] icon in self?.crumple(icon) }
        if let out = ProcessInfo.processInfo.environment["DN_RENDER_UNZIP"] {   // draw the unzip effect to PNGs and quit
            MainActor.assumeIsolated { renderUnzipFilmstrips(prefix: out) }
            exit(0)
        }
        if let out = ProcessInfo.processInfo.environment["DN_RENDER_CONVERT"] { // draw the converter to PNGs and quit
            MainActor.assumeIsolated { renderConverter(prefix: out) }
            exit(0)
        }
        Sound.warmUp()
        buildPanel()
        todos.start()                                // live all the time: the top bar shows the counts
        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self else { return e }
            if self.panel.firstResponder is NSTextView { return e }               // typing in a text field
            if e.keyCode == 49, self.togglePreview() { return nil }                // Space: Quick Look
            if e.keyCode == 53, self.escapePressed() { return nil }               // Esc
            return e
        }
        if let preview = ProcessInfo.processInfo.environment["DN_PREVIEW"] {
            switch preview {
            case "split": openSplit()
            case "todos-toggle":               // marks a writable Due soon item done (DN_TODO_PICK: part of its title),
                                               // then Cmd+Z; groups and saved titles go to the log, then quits
                func say(_ s: String) { log("todos-toggle: " + s); print("todos-toggle: " + s) }
                todos.requestAccess { [weak self] in
                    guard let self else { return }
                    self.todos.reload {
                        let want = ProcessInfo.processInfo.environment["DN_TODO_PICK"] ?? ""
                        guard let it = self.todos.dueSoon.first(where: { $0.canWrite && (want.isEmpty || $0.title.contains(want)) }) else {
                            say("no Assignments item in Due soon to test"); NSApp.terminate(nil); return
                        }
                        say("before, saved title: \(self.todos.storedTitle(it))")
                        self.todos.setDone(it, true) {
                            say("after marking done, saved title: \(self.todos.storedTitle(it))")
                            self.todos.dump()
                            say("Cmd+Z undid: \(UndoStack.shared.undo() ?? "nothing")")
                            self.todos.reload {
                                say("after undo, saved title: \(self.todos.storedTitle(it))")
                                self.todos.dump()
                                NSApp.terminate(nil)
                            }
                        }
                    }
                }
            case "todos-hide":                 // hides a Coming up event (DN_TODO_PICK: part of its title), then Cmd+Z;
                                               // the groups after each step go to the log, then quits
                func say(_ s: String) { log("todos-hide: " + s); print("todos-hide: " + s) }
                todos.requestAccess { [weak self] in
                    guard let self else { return }
                    self.todos.reload {
                        let want = ProcessInfo.processInfo.environment["DN_TODO_PICK"] ?? ""
                        guard let it = self.todos.comingUp.first(where: { want.isEmpty || $0.title.contains(want) }) else {
                            say("nothing in Coming up to test"); NSApp.terminate(nil); return
                        }
                        say("hiding \(it.title) (\(TodoStore.whenLabel(it)))")
                        self.todos.setDone(it, true) {
                            self.todos.dump()
                            say("Cmd+Z undid: \(UndoStack.shared.undo() ?? "nothing")")
                            self.todos.reload { self.todos.dump(); NSApp.terminate(nil) }
                        }
                    }
                }
            case "todos-dump":                 // reads the calendars, writes the to do groups to the log, quits
                todos.requestAccess { [weak self] in
                    self?.todos.reload { self?.todos.dump(); NSApp.terminate(nil) }
                }
            case "pulse": showPulse(Pulse(kind: .arrival, icon: model.items.first.map { model.icon(for: $0.url) }))
            case "clean": showPulse(Pulse(kind: .clean, icon: nil))
            case "openclose":                  // opens the single panel a moment after launch, then closes it (for recordings)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.setExpanded(true) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1 + 1.2 * slowmo) { self.setExpanded(false) }
            case "grow":                       // with DN_FOLDER (6 files): opens the single panel, copies DN_GROW_FILE in, splits
                setExpanded(true)
                Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.growToSplitIfNeeded() }
                if let f = ProcessInfo.processInfo.environment["DN_GROW_FILE"] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1 + 0.8 * slowmo) {   // once the panel has opened
                        let src = URL(fileURLWithPath: f)
                        try? FileManager.default.copyItem(at: src, to: self.model.folder.appendingPathComponent(src.lastPathComponent))
                    }
                }
            case "shrink":                     // with DN_FOLDER (7 files): opens the split, removes one file, merges
                openSplit()
                removeClickMonitor()           // a recording: clicks in other apps should not close it
                NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: panel)
                Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.shrinkToSingleIfNeeded() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1 + 0.8 * slowmo) {   // once the split has opened
                    let pick = ProcessInfo.processInfo.environment["DN_SHRINK_PICK"] == "newest"
                        ? self.model.items.first : self.model.items.last   // newest: the Earlier file teleports in first
                    if let f = pick { try? FileManager.default.removeItem(at: f.url) }
                }
            case "savedragged":                // with DN_FOLDER: fake screenshot drag items through saveDragged, results in the log
                let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("dn-shot-\(getpid()).png")
                let png = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
                                           hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
                    .representation(using: .png, properties: [:])!
                try? png.write(to: tmp)
                func fake(_ file: URL?, _ data: Bool) -> NSPasteboardItem {
                    let it = NSPasteboardItem()
                    it.setString("public.png", forType: .init("com.apple.pasteboard.promised-file-content-type"))
                    it.setString("Screenshot test drop.png", forType: .init("com.apple.pasteboard.promised-suggested-file-name"))
                    if let file { it.setString(file.absoluteString, forType: .fileURL) }
                    if data { it.setData(png, forType: .png) }
                    return it
                }
                log("savedragged test: file link -> \(model.saveDragged(fake(tmp, true)))")
                log("savedragged test: missing file, picture only -> \(model.saveDragged(fake(URL(fileURLWithPath: "/nonexistent/x.png"), true)))")
                log("savedragged test: nothing usable -> \(model.saveDragged(fake(nil, false)))")
                try? FileManager.default.removeItem(at: tmp)
                NSApp.terminate(nil)
            case "quicklook":
                setExpanded(true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    self.state.hoveredID = self.model.items.first?.id
                    log("quicklook test: toggled=\(self.togglePreview()) visible=\(self.previewVisible)")
                }
            case "drophint", "drophint-split":
                if preview == "drophint" { setExpanded(true) } else { openSplit() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self.state.dragHint = true }
            case "portal":
                setExpanded(true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.state.trashTargeted = true }
            case "unzip", "extract-clean":     // runs on the first zip in the folder (use with DN_FOLDER); result in the log
                setExpanded(true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {      // once the panel has opened
                    if let z = self.model.items.first(where: DownloadsModel.isZip) {
                        self.model.extract(z, mode: preview == "unzip" ? .folder : .clean)
                    } else { log("unzip test: no zip in \(self.model.folder.path)") }
                }
            case _ where preview.hasPrefix("convert-"):
                // convert-pdf, convert-jpg, convert-png, convert-smaller: converts the first file that can (use with
                // DN_FOLDER, optionally DN_CONVERT_FILE=<name>); the result is in the log.
                setExpanded(true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    guard let kind = ConvertKind(rawValue: String(preview.dropFirst("convert-".count))) else { return }
                    let want = ProcessInfo.processInfo.environment["DN_CONVERT_FILE"]
                    if let f = self.model.items.first(where: { (want == nil || $0.url.lastPathComponent == want)
                                                               && Converter.supports($0.url, kind) }) {
                        self.model.convert(f.url, to: kind)
                    } else { log("convert test: nothing in \(self.model.folder.path) can become \(kind.rawValue)") }
                }
                if ProcessInfo.processInfo.environment["DN_CONVERT_UNDO"] != nil {   // then Cmd+Z
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                        log("convert test: undo -> \(UndoStack.shared.undo() ?? "nothing to undo")")
                        self.model.reload()
                    }
                }
            case "ziphover":                   // the hover buttons on the first zip
                setExpanded(true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    self.state.hoveredID = self.model.items.first(where: DownloadsModel.isZip)?.id
                }
            case "crumple":
                setExpanded(true)
                if let f = model.items.first { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.crumple(self.model.icon(for: f.url)) } }
            default: setExpanded(true)
            }
            return
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.tick() }
    }

    @objc func screensChanged() {
        closeSplit()
        panel?.orderOut(nil)
        buildPanel()
    }

    static func targetScreen() -> NSScreen {
        NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    static func notchSize(on s: NSScreen) -> CGSize {
        if s.safeAreaInsets.top > 0, let l = s.auxiliaryTopLeftArea, let r = s.auxiliaryTopRightArea {
            return CGSize(width: s.frame.width - l.width - r.width, height: s.safeAreaInsets.top)
        }
        // No notch: use a small pill in the middle of the menu bar.
        return CGSize(width: 180, height: NSStatusBar.system.thickness)
    }

    func buildPanel() {
        let screen = Self.targetScreen()
        let notch = Self.notchSize(on: screen)
        let expanded = Layout.notchExpanded(notch)
        let splitWidth = Layout.panelWidth * 2 + Layout.panelGap
        let splitHeight = Layout.splitBottom(notch)
        let trashRoom = Layout.trashGap + Layout.trashSize
        let below = max(trashRoom, Layout.trashGap + 6 + Layout.dropCard.height)
        // Fit the stats panel beside the right split panel, keeping 12 pt from the screen edge.
        let roomRight = screen.frame.width / 2 - 12 - (Layout.panelGap / 2 + Layout.panelWidth + Layout.panelGap)
        Layout.statsWidth = min(300, max(240, roomRight))
        let statsRight = Layout.statsX(split: true) + Layout.statsWidth / 2
        let winSize = CGSize(width: min(screen.frame.width, max(max(expanded.width, splitWidth) + 60, statsRight * 2 + 24)),
                             height: max(expanded.height, splitHeight, Layout.statsTop(notch) + Layout.statsHeight) + below + 50)
        let frame = NSRect(x: screen.frame.midX - winSize.width / 2,
                           y: screen.frame.maxY - winSize.height,
                           width: winSize.width, height: winSize.height)

        notchRect = NSRect(x: screen.frame.midX - notch.width / 2 - 8,
                           y: screen.frame.maxY - notch.height - 4,
                           width: notch.width + 16, height: notch.height + 4)
        // The hover area includes the trash bubble below the panel.
        // Dragging a file into this area opens the panel, so you never need to reach the
        // very top edge of the screen (dragging there opens Mission Control).
        dropZone = NSRect(x: screen.frame.midX - 480, y: screen.frame.maxY - 320, width: 960, height: 320)
        expandedRect = NSRect(x: screen.frame.midX - expanded.width / 2,
                              y: screen.frame.maxY - expanded.height - trashRoom,
                              width: expanded.width, height: expanded.height + trashRoom).insetBy(dx: -12, dy: -12)
        statsRect = NSRect(x: screen.frame.midX + Layout.statsX(split: false) - Layout.statsWidth / 2,
                           y: screen.frame.maxY - Layout.statsTop(notch) - Layout.statsHeight,
                           width: Layout.statsWidth, height: Layout.statsHeight).insetBy(dx: -12, dy: -12)
        todoRect = NSRect(x: screen.frame.midX - Layout.statsX(split: false) - Layout.statsWidth / 2,
                          y: screen.frame.maxY - Layout.statsTop(notch) - Layout.statsHeight,
                          width: Layout.statsWidth, height: Layout.statsHeight).insetBy(dx: -12, dy: -12)
        let conv = Layout.converterSize
        converterRect = NSRect(x: screen.frame.midX + Layout.converterX - conv.width / 2,
                               y: screen.frame.maxY - expanded.height - Layout.trashGap - conv.height,
                               width: conv.width, height: conv.height).insetBy(dx: -12, dy: -12)

        let p = NotchPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                           backing: .buffered, defer: false)
        p.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.isMovable = false
        p.ignoresMouseEvents = true
        p.contentView = NSHostingView(rootView: NotchView(model: model, state: state, stats: stats, todos: todos, notch: notch))
        p.setFrame(frame, display: true)
        p.orderFrontRegardless()
        panel = p
        state.expanded = false
        state.split = false
    }

    var previewVisible: Bool { QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible }

    /// Space while hovering a file opens Quick Look; Space again closes it.
    func togglePreview() -> Bool {
        guard state.expanded || state.split || previewVisible else { return false }
        if previewVisible { QLPreviewPanel.shared().orderOut(nil); return true }
        guard let url = state.hoveredID else { return false }
        model.markTouched(url)
        panel.previewer.url = url
        previewing = true
        panel.makeKey()
        let ql = QLPreviewPanel.shared()!
        ql.updateController()
        ql.reloadData()
        ql.makeKeyAndOrderFront(nil)
        ql.level = NSWindow.Level(rawValue: panel.level.rawValue + 1)
        return true
    }

    func tick() {
        if previewing && !previewVisible {       // Quick Look was closed: take keyboard focus back for Esc
            previewing = false
            if state.split { panel.makeKey() }
        }
        growToSplitIfNeeded()
        shrinkToSingleIfNeeded()
        setEscHotKey(state.expanded || state.split)
        if NSEvent.pressedMouseButtons == 0 && (state.dragKinds != nil || state.convertTarget != nil) {
            state.dragKinds = nil            // the drag ended somewhere other than a well
            state.convertTarget = nil
        }
        let mouse = NSEvent.mouseLocation
        // Is a file being dragged (from Finder or anywhere)? The drag pasteboard changes when a drag starts.
        let dragPB = NSPasteboard(name: .drag)
        if NSEvent.pressedMouseButtons == 0 {
            if fileDragging {
                log("drag: let go at \(Int(mouse.x)),\(Int(mouse.y)), notch \(state.split ? "split" : state.expanded ? "open" : "closed"), "
                    + "drop box \(state.dragHint ? "shown" : "hidden"), tile drag \(state.draggingURL != nil)")
            }
            dragBaseline = dragPB.changeCount
            fileDragging = false
        } else if !fileDragging && dragPB.changeCount != dragBaseline {
            fileDragging = dragPB.types?.contains(.fileURL) ?? false
            if fileDragging {
                let promised = dragPB.types?.contains(.init("com.apple.pasteboard.promised-file-content-type")) ?? false
                log("drag: started (\(promised ? "promised file, e.g. screenshot" : "file")), notch \(state.split ? "split" : state.expanded ? "open" : "closed"), tile drag \(state.draggingURL != nil)")
            }
        }
        let hint = fileDragging && state.draggingURL == nil && (state.expanded || state.split)
        if state.dragHint != hint { state.dragHint = hint }
        if fileDragging && state.draggingURL == nil && !state.expanded && !state.split && dropZone.contains(mouse) {
            waitForLeave = false
            open()
            return
        }
        if waitForLeave {
            if !notchRect.contains(mouse) { waitForLeave = false }
            return
        }
        if state.split { return }   // split panels stay until a click, a click away, or Esc
        if !state.expanded {
            if notchRect.contains(mouse) { open() }
            return
        }
        // Stay open while the pointer is over the panel or a button is held (e.g. dragging a file out).
        // The side panels and the gaps between them and the files count as "over the panel" too.
        let over = expandedRect.contains(mouse)
            || (state.showStats && statsRect.union(expandedRect.insetBy(dx: 0, dy: 40)).contains(mouse))
            || (state.showTodos && todoRect.union(expandedRect.insetBy(dx: 0, dy: 40)).contains(mouse))
            || (state.showConverter && converterRect.union(expandedRect).contains(mouse))
        if holdAfterMerge {   // just merged from the split: the pointer may be where a split panel was
            if over { holdAfterMerge = false; removeClickMonitor() }   // from here on, the usual hover rules
            outsideSince = nil
            return
        }
        if over || NSEvent.pressedMouseButtons != 0 {
            outsideSince = nil
        } else if let since = outsideSince {
            if Date().timeIntervalSince(since) > 0.25 { setExpanded(false) }
        } else {
            outsideSince = Date()
        }
    }

    func open() {
        state.pulse = nil
        model.reload()
        if model.items.count > Layout.perPanel { openSplit() } else { setExpanded(true) }
    }

    func setExpanded(_ on: Bool) {
        outsideSince = nil
        state.draggingURL = nil
        state.frozenSingle = nil
        holdAfterMerge = false
        removeClickMonitor()
        if on { model.reload(); todos.reload() } else { todos.hoveredTodo = nil }
        state.expanded = on
        panel.ignoresMouseEvents = !on
        if on {
            panel.makeKey()   // so Space can open Quick Look
        } else {
            state.saveTargeted = false
            stopUnzipFx()
            resetConverter()
            giveBackKeyboard()
        }
    }

    /// Hand keyboard focus back to the app underneath once the closing animation is done.
    func giveBackKeyboard() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, !self.state.split, !self.state.expanded, self.panel.isKeyWindow else { return }
            self.panel.orderOut(nil)
            self.panel.orderFrontRegardless()
        }
    }

    // MARK: Reacting to changes in the folder

    func itemsWillChange(old: [DownloadItem], new: [DownloadItem]) {
        teleportIfNeeded(old: old, new: new)
        // The file that makes it 7 splits the single panel: its grid holds its 6 still and fades,
        // instead of shuffling to make room; the new file shows up in Recent.
        if canGrow && old.count <= Layout.perPanel && new.count > Layout.perPanel {
            state.frozenSingle = old
            DispatchQueue.main.async { [weak self] in self?.growToSplitIfNeeded() }
        }
        let oldIDs = Set(old.map(\.id))
        // Files from an unzip have their own effect and sound.
        let arrived = new.filter { !$0.isPartial && !oldIDs.contains($0.id) && !state.unzipHidden.contains($0.id) }
        if let first = arrived.first {
            sound("Tink")
            if !state.expanded && !state.split { showPulse(Pulse(kind: .arrival, icon: model.icon(for: first.url))) }
        }
        if !old.isEmpty && new.isEmpty {
            sound("Glass")
            if state.expanded { celebrate() }
            else if !state.split { showPulse(Pulse(kind: .clean, icon: nil)) }   // split: celebrates once it merges
        }
    }

    /// Sparkles in the empty single panel.
    func celebrate() {
        let at = Date()
        state.celebrateAt = at
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            if self?.state.celebrateAt == at { self?.state.celebrateAt = nil }
        }
    }

    func showPulse(_ p: Pulse) {
        state.pulse = p
        DispatchQueue.main.asyncAfter(deadline: .now() + (p.kind == .clean ? 2.4 : 2.0)) { [weak self] in
            guard let self, self.state.pulse?.id == p.id else { return }
            withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { self.state.pulse = nil }
        }
    }

    func crumple(_ icon: NSImage) {
        trashSound()
        state.trashFx = TrashFx(icon: icon)
        func at(_ t: Double, _ anim: Animation, _ change: @escaping () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + t) { withAnimation(anim, change) }
        }
        at(0.02, .easeOut(duration: 0.12)) { self.state.trashFx?.phase = 1 }
        at(0.14, .easeIn(duration: 0.16)) { self.state.trashFx?.phase = 2 }       // spirals in
        at(0.30, .easeIn(duration: 0.16)) { self.state.trashFx?.phase = 3 }
        at(0.46, .spring(response: 0.18, dampingFraction: 0.4)) { self.state.trashBounce = true }
        at(0.60, .spring(response: 0.35, dampingFraction: 0.45)) { self.state.trashBounce = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { self.state.trashFx = nil }   // portal closes
    }

    /// The single panel holds 6 files. When it is open and a 7th arrives (a drop, a download, an unzip), it splits
    /// into Recent and Earlier instead of pushing the oldest file out of sight. Waits for the mouse to be let go
    /// and for unzip and convert effects to land, since those fly to tile positions that move.
    var canGrow: Bool {
        state.expanded && !state.split && NSEvent.pressedMouseButtons == 0 && state.draggingURL == nil
            && state.unzipFx.isEmpty && state.convertFx.isEmpty && model.extracting.isEmpty && model.converting.isEmpty
    }

    func growToSplitIfNeeded() {
        guard canGrow, model.items.count > Layout.perPanel else { return }
        log("grow: \(model.items.count) files, the single panel splits")
        outsideSince = nil
        state.expanded = false      // handed over to the split panels, so none of setExpanded(false)'s closing work
        openSplit()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8 * slowmo) { [weak self] in self?.state.frozenSingle = nil }
    }

    /// The reverse: the split view is open and files leave (trashed, dragged out, tidied) until 6 or fewer are left.
    /// The two panels slide back together and become the single panel. Waits for the mouse to be let go and for
    /// a file flying into Recent or crumpling into the trash to land, so the cause plays out before the merge.
    var canShrink: Bool {
        state.split && !state.expanded && NSEvent.pressedMouseButtons == 0 && state.draggingURL == nil
            && state.activeTeleports == 0 && state.teleporting.isEmpty && (state.trashFx?.phase ?? 3) >= 3
            && state.unzipFx.isEmpty && state.convertFx.isEmpty && model.extracting.isEmpty && model.converting.isEmpty
            && !previewVisible
    }

    func shrinkToSingleIfNeeded() {
        guard canShrink, model.items.count <= Layout.perPanel else { return }
        log("shrink: \(model.items.count) files, the split panels merge into one")
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: panel)
        state.teleports.removeAll()      // any landed teleport's file already sits in its tile
        state.teleporting.removeAll()
        state.rightHidden.removeAll()
        state.frozenRight = nil
        state.hoveredID = nil
        state.saveTargeted = false
        outsideSince = nil
        // Handed over to the single panel, so none of closeSplit's closing work. The click away monitor stays:
        // until the pointer visits the single panel, it closes the way the split did.
        holdAfterMerge = true
        state.merging = true
        state.split = false
        state.expanded = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6 * slowmo) { [weak self] in self?.state.merging = false }
        panel.makeKey()
        if model.items.isEmpty { celebrate() }
    }

    func removeClickMonitor() {
        if let m = clickMonitor { NSEvent.removeMonitor(m); clickMonitor = nil }
    }

    /// A click in another app: closes the split view, or the single panel it just merged into.
    func clickedAway() {
        if state.split { closeSplit() }
        else if holdAfterMerge && state.expanded { setExpanded(false); waitForLeave = true }
    }

    func openSplit() {
        state.draggingURL = nil
        model.reload()
        todos.reload()
        state.hoveredID = nil
        state.split = true
        panel.ignoresMouseEvents = false
        panel.makeKey()   // so Esc reaches us; the panel does not activate the app
        removeClickMonitor()
        holdAfterMerge = false
        clickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            self?.clickedAway()
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(panelResigned), name: NSWindow.didResignKeyNotification, object: panel)
    }

    @objc func panelResigned() {
        if previewing { return }   // Quick Look took focus; keep the panels open
        closeSplit()
    }

    // MARK: Teleport (split view: a file moving from the right panel into the left one)

    func teleportIfNeeded(old: [DownloadItem], new: [DownloadItem]) {
        guard state.split else { return }
        let n = Layout.perPanel
        let oldLeft = old.prefix(n).map(\.id)
        let oldRight = Set(old.dropFirst(n).map(\.id))
        let rightBefore = Array(old.dropFirst(n))
        for (slot, item) in new.prefix(n).enumerated() where oldRight.contains(item.id) {
            // Source: where the tile sits in the right panel. Destination: the left slot it lands in.
            guard slot < oldLeft.count,
                  let src = state.tileFrames[item.id],
                  let dst = state.tileFrames[oldLeft[slot]] else { continue }
            let iconCenter = { (r: CGRect) in CGPoint(x: r.midX, y: r.minY + 9 + 24) }
            if state.frozenRight == nil { state.frozenRight = rightBefore }   // hold the right panel still
            startTeleport(item.id, icon: model.icon(for: item.url), from: iconCenter(src), to: iconCenter(dst))
        }
    }

    func startTeleport(_ url: URL, icon: NSImage, from: CGPoint, to: CGPoint) {
        let t = Teleport(url: url, icon: icon, from: from, to: to)
        // Skip the teleport sound when it was set off by a trash, so the trash sound is heard.
        if state.activeTeleports == 0, Date().timeIntervalSince(lastTrashSound) > 1.5 { sound("Bottle") }
        state.teleporting.insert(url)
        state.rightHidden.insert(url)
        state.activeTeleports += 1
        state.teleports.append(t)
        let slow = Double(ProcessInfo.processInfo.environment["DN_SLOWMO"] ?? "") ?? 1
        func step(_ at: Double, _ anim: Animation?, _ change: @escaping (inout Teleport) -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + at * slow) { [weak self] in
                guard let self, let i = self.state.teleports.firstIndex(where: { $0.id == t.id }) else { return }
                if let anim { withAnimation(anim) { change(&self.state.teleports[i]) } }
                else { change(&self.state.teleports[i]) }
            }
        }
        step(0.02, .spring(response: 0.25, dampingFraction: 0.6)) { $0.sourceOpen = true }        // portal opens
        step(0.12, .easeIn(duration: 0.15)) { $0.ghostShown = false }                            // file zips in
        step(0.25, .easeOut(duration: 0.12)) { $0.sourceOpen = false }                           // portal closes
        step(0.25, .spring(response: 0.25, dampingFraction: 0.6)) { $0.destOpen = true }          // other one opens
        step(0.28, nil) { $0.ghostAtDest = true }
        step(0.34, .spring(response: 0.34, dampingFraction: 0.58)) { $0.ghostShown = true }      // file pops out
        step(0.53, .easeIn(duration: 0.15)) { $0.destOpen = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55 * slow) { [weak self] in
            withAnimation(.easeOut(duration: 0.2)) { _ = self?.state.teleporting.remove(url) }  // name fades in
        }
        // Once the file has landed, let the right panel slide its files up into the gap.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3 * slow) { [weak self] in
            guard let self else { return }
            self.state.activeTeleports -= 1
            if self.state.activeTeleports <= 0 {
                self.state.activeTeleports = 0
                withAnimation(.spring(response: 0.45, dampingFraction: 0.8)) { self.state.frozenRight = nil }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.3 * slow) { [weak self] in
            guard let self else { return }
            self.state.teleports.removeAll { $0.id == t.id }
            if self.state.frozenRight == nil { self.state.rightHidden.remove(url) }
        }
    }

    // MARK: Esc closes the notch from anywhere
    // While the notch is open, Esc is registered as a system hot key, so it works even when another app
    // has the keyboard (no Accessibility permission needed). It is released as soon as the notch closes,
    // so Esc goes back to normal everywhere else.
    // Cmd+Z works the same way: registered only while the notch is open.
    var escHotKey: EventHotKeyRef?
    var undoHotKey: EventHotKeyRef?
    var hotKeyHandler: EventHandlerRef?

    func setEscHotKey(_ on: Bool) {
        if on, escHotKey == nil {
            if hotKeyHandler == nil {
                var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
                InstallEventHandler(GetApplicationEventTarget(), { _, event, ud in
                    guard let ud, let event else { return OSStatus(eventNotHandledErr) }
                    var hk = EventHotKeyID()
                    GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                      nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
                    let me = Unmanaged<AppDelegate>.fromOpaque(ud).takeUnretainedValue()
                    DispatchQueue.main.async { if hk.id == 2 { me.undoPressed() } else { _ = me.escapePressed() } }
                    return noErr
                }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &hotKeyHandler)
            }
            var err = RegisterEventHotKey(UInt32(kVK_Escape), 0, EventHotKeyID(signature: OSType(0x444E_4553), id: 1),
                                          GetApplicationEventTarget(), 0, &escHotKey)
            if err != noErr { escHotKey = nil; log("esc hot key failed \(err)") }
            err = RegisterEventHotKey(UInt32(kVK_ANSI_Z), UInt32(cmdKey), EventHotKeyID(signature: OSType(0x444E_4553), id: 2),
                                      GetApplicationEventTarget(), 0, &undoHotKey)
            if err != noErr { undoHotKey = nil; log("undo hot key failed \(err)") }
        } else if !on {
            if let k = escHotKey { UnregisterEventHotKey(k); escHotKey = nil }
            if let k = undoHotKey { UnregisterEventHotKey(k); undoHotKey = nil }
        }
    }

    func undoPressed() {
        if UndoStack.shared.undo() != nil {
            if state.soundsOn { NSSound(named: "Pop")?.play() }
            model.reload()
        } else {
            NSSound.beep()
        }
    }

    /// Esc: close Quick Look first, then the notch. The notch stays shut until the pointer leaves it.
    @discardableResult
    func escapePressed() -> Bool {
        if previewVisible { QLPreviewPanel.shared().orderOut(nil); return true }
        if state.split { closeSplit(); return true }
        if state.expanded { setExpanded(false); waitForLeave = true; return true }
        return false
    }

    func closeSplit() {
        guard state.split else { return }
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: panel)
        removeClickMonitor()
        state.split = false
        state.hoveredID = nil
        todos.hoveredTodo = nil
        state.draggingURL = nil
        state.teleports.removeAll()
        state.teleporting.removeAll()
        state.rightHidden.removeAll()
        state.frozenRight = nil
        state.activeTeleports = 0
        state.saveTargeted = false
        stopUnzipFx()
        resetConverter()
        if previewVisible { QLPreviewPanel.shared().orderOut(nil) }
        previewing = false
        panel.ignoresMouseEvents = true
        waitForLeave = true
        giveBackKeyboard()
    }
}

// MARK: - Unzip effect

extension AppDelegate {
    func iconCenter(_ r: CGRect) -> CGPoint { CGPoint(x: r.midX, y: r.minY + 9 + 24) }

    /// A zip just unpacked: rip it open where its tile is and send the new files flying to their tiles.
    /// Runs before the list reloads, so the zip's tile is still where the pointer clicked.
    func unzipped(zip: URL, placed: [URL], clean: Bool) {
        sound("Pop", volume: 0.5)
        guard state.expanded || state.split, let src = state.tileFrames[zip] else { return }
        let fx = UnzipFx(zip: zip, zipIcon: model.icon(for: zip), from: iconCenter(src), clean: clean)
        let hidden = Set(placed + [zip])
        state.unzipHidden.formUnion(hidden)
        state.unzipFx.append(fx)
        let n = Self.notchSize(on: Self.targetScreen())
        let bottom = state.split ? Layout.splitBottom(n) : Layout.notchExpanded(n).height   // lower edge of the files

        // The new tiles get their places once the grid lays them out.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self, let i = self.state.unzipFx.firstIndex(where: { $0.id == fx.id }) else { return }
            var flyers: [UnzipFx.Flyer] = []
            for url in placed {
                guard flyers.count < UnzipFx.maxFlyers, let r = self.state.tileFrames[url], r.midY < bottom else { continue }
                flyers.append(.init(url: url, icon: self.model.icon(for: url), to: self.iconCenter(r),
                                    delay: Double(flyers.count) * UnzipFx.stagger))
            }
            self.state.unzipFx[i].flyers = flyers
            if !clean, let r = self.state.tileFrames[zip], r.midY < bottom { self.state.unzipFx[i].zipTo = self.iconCenter(r) }
            let live = self.state.unzipFx[i]
            let stillPlaying = { [weak self] in self?.state.unzipFx.contains { $0.id == fx.id } ?? false }
            func at(_ t: Double, _ run: @escaping () -> Void) {
                let wait = max(0, live.start.addingTimeInterval(t).timeIntervalSinceNow)
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) { if stillPlaying() { run() } }
            }
            // Each real tile appears the moment its file lands.
            for (k, f) in flyers.enumerated() {
                at(live.land(f)) { [weak self] in
                    if k == 0 { self?.sound("Tink", volume: 0.2) }
                    withAnimation(.easeOut(duration: 0.1)) { _ = self?.state.unzipHidden.remove(f.url) }
                }
            }
            if !clean {
                at(live.zipLand) { [weak self] in
                    withAnimation(.easeOut(duration: 0.1)) { _ = self?.state.unzipHidden.remove(zip) }
                }
            }
            // Done: drop the effect and show anything that had no flight (off screen, or past the first few).
            at(live.duration) { [weak self] in
                guard let self else { return }
                self.state.unzipFx.removeAll { $0.id == fx.id }
                withAnimation(.easeOut(duration: 0.15)) { self.state.unzipHidden.subtract(hidden) }
            }
        }
    }

    func stopUnzipFx() {
        state.unzipFx.removeAll()
        state.unzipHidden.removeAll()
    }

    /// DN_RENDER_UNZIP=<path prefix>: draws both unzip effects frame by frame into
    /// <prefix>-clean.png (Extract & Clean, three files) and <prefix>-unzip.png (Unzip, one folder).
    @MainActor func renderUnzipFilmstrips(prefix: String) {
        let zipIcon = NSWorkspace.shared.icon(for: .zip)
        let stl = NSWorkspace.shared.icon(for: UTType(filenameExtension: "stl") ?? .data)
        let folderIcon = NSWorkspace.shared.icon(for: .folder)
        // A 3 x 2 grid of tiles like the open notch; the zip sits in the middle of the second row.
        func slot(_ i: Int) -> CGPoint { CGPoint(x: 72 + CGFloat(i % 3) * 138, y: 64 + CGFloat(i / 3) * 110) }
        let times = [0.03, 0.08, 0.13, 0.17, 0.22, 0.3, 0.4, 0.5, 0.62, 0.8]
        for clean in [true, false] {
            var fx = UnzipFx(zip: URL(fileURLWithPath: "/tmp/x.zip"), zipIcon: zipIcon, from: slot(4), clean: clean)
            if clean {
                fx.flyers = (0..<3).map {
                    .init(url: URL(fileURLWithPath: "/tmp/\($0).stl"), icon: stl, to: slot($0), delay: Double($0) * UnzipFx.stagger)
                }
            } else {
                fx.flyers = [.init(url: URL(fileURLWithPath: "/tmp/f"), icon: folderIcon, to: slot(0), delay: 0)]
                fx.zipTo = slot(5)
            }
            let strip = VStack(spacing: 6) {
                ForEach(0..<2, id: \.self) { row in
                    HStack(spacing: 6) {
                        ForEach(0..<5, id: \.self) { col in
                            let t = times[row * 5 + col]
                            ZStack(alignment: .topLeading) {
                                RoundedRectangle(cornerRadius: 18).fill(Color.black)
                                ForEach(0..<6, id: \.self) { i in
                                    RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.06))
                                        .frame(width: 128, height: 100)
                                        .position(x: slot(i).x, y: slot(i).y + 18)
                                }
                                UnzipFrame(fx: fx, t: t)
                                Text(String(format: "t = %.2fs", t))
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundColor(.white.opacity(0.6))
                                    .padding(10)
                            }
                            .frame(width: 420, height: 250)
                        }
                    }
                }
            }
            .padding(6)
            .background(Color(white: 0.15))
            .environment(\.colorScheme, .dark)
            let r = ImageRenderer(content: strip)
            r.scale = 1
            guard let cg = r.cgImage,
                  let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else {
                log("unzip render failed"); continue
            }
            try? png.write(to: URL(fileURLWithPath: prefix + (clean ? "-clean.png" : "-unzip.png")))
        }
    }
}

// MARK: - Converter and its effect

extension AppDelegate {
    /// The notch closed: drop any drag state, message and effect in flight (the card itself stays on).
    func resetConverter() {
        state.dragKinds = nil
        state.convertTarget = nil
        state.convertNote = nil
        state.convertFx.removeAll()
        state.convertHidden.removeAll()
    }

    func showNote(_ n: ConvertNote) {
        state.convertNote = n
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            if self?.state.convertNote?.id == n.id { self?.state.convertNote = nil }
        }
    }

    /// A conversion finished (before the list reloads). The new file pops out of the well it was dropped on
    /// (or out of its old tile, from the right click menu) and arcs to its new tile, which shows when it lands.
    func converted(src: URL, kind: ConvertKind, result: Result<Converter.Made, Error>, placed: [URL]) {
        let made: Converter.Made
        switch result {
        case .failure(let err):
            if case .noGain? = err as? Converter.Failure {
                showNote(ConvertNote(text: "\(src.lastPathComponent) is already as small as it gets", color: .white.opacity(0.6)))
            } else {
                let why = (err as? Converter.Failure)?.short ?? "Couldn't convert"
                showNote(ConvertNote(text: "\(why): \(src.lastPathComponent)", color: Palette.todoOpen))
                sound("Basso", volume: 0.3)
            }
            return
        case .success(let m): made = m
        }
        guard let first = placed.first else {
            showNote(ConvertNote(text: "Couldn't convert: \(src.lastPathComponent)", color: Palette.todoOpen)); return
        }
        let saved = made.chip.hasPrefix("−") ? ", \(made.chip.dropFirst()) smaller" : ""
        showNote(ConvertNote(text: "Saved \(first.lastPathComponent)\(saved)", color: Palette.green))
        sound("Pop", volume: 0.45)

        guard state.expanded || state.split, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let origin = state.showConverter ? state.wellFrames[kind].map { CGPoint(x: $0.midX, y: $0.midY) }
                                         : state.tileFrames[src].map(iconCenter)
        guard let from = origin else { return }
        let fx = ConvertFx(icon: model.icon(for: first), from: from, tint: kind.tint, chip: made.chip)
        state.convertHidden.insert(first)
        state.convertFx.append(fx)
        let n = Self.notchSize(on: Self.targetScreen())
        let bottom = state.split ? Layout.splitBottom(n) : Layout.notchExpanded(n).height   // lower edge of the files

        // The new tile gets its place once the grid lays it out.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self, let i = self.state.convertFx.firstIndex(where: { $0.id == fx.id }) else { return }
            if let r = self.state.tileFrames[first], r.midY < bottom, r.midY > n.height {
                self.state.convertFx[i].to = self.iconCenter(r)
            } else {
                withAnimation(.easeOut(duration: 0.15)) { _ = self.state.convertHidden.remove(first) }
            }
            let live = self.state.convertFx[i]
            let playing = { [weak self] in self?.state.convertFx.contains { $0.id == fx.id } ?? false }
            func at(_ t: Double, _ run: @escaping () -> Void) {
                let wait = max(0, live.start.addingTimeInterval(t).timeIntervalSinceNow)
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) { if playing() { run() } }
            }
            if live.to != nil {
                at(ConvertFx.land) { [weak self] in
                    self?.sound("Tink", volume: 0.2)
                    withAnimation(.easeOut(duration: 0.1)) { _ = self?.state.convertHidden.remove(first) }
                }
            }
            at(ConvertFx.duration) { [weak self] in
                self?.state.convertFx.removeAll { $0.id == fx.id }
                self?.state.convertHidden.remove(first)
            }
        }
    }

    /// DN_RENDER_CONVERT=<path prefix>: draws the converter card in each state (<prefix>-card.png), the flight
    /// frame by frame (<prefix>-flight.png) and the first six tiles of the folder (<prefix>-tiles.png).
    @MainActor func renderConverter(prefix: String) {
        func save(_ view: some View, _ suffix: String) {
            let r = ImageRenderer(content: view.environment(\.colorScheme, .dark))
            r.scale = 2
            guard let cg = r.cgImage, let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
            else { log("converter render failed: \(suffix)"); return }
            try? png.write(to: URL(fileURLWithPath: prefix + suffix))
        }
        FormatWell.forRender = true
        let sample = model.items.first?.url ?? URL(fileURLWithPath: "/tmp/IMG_2041.heic")
        func card(_ label: String, _ setup: (NotchState) -> Void) -> some View {
            let s = NotchState()
            s.showConverter = true
            setup(s)
            return VStack(alignment: .leading, spacing: 4) {
                Text(label).font(.system(size: 11)).foregroundColor(.white.opacity(0.6))
                ConverterCard(model: model, state: s)
            }
        }
        let busyModel = DownloadsModel()
        busyModel.converting[sample] = .jpg
        save(HStack(alignment: .top, spacing: 14) {
            card("Idle") { _ in }
            card("Dragging a HEIC over JPG") { s in
                s.draggingURL = sample; s.dragKinds = [.pdf, .jpg, .png, .smaller]; s.convertTarget = .jpg
            }
            card("Dragging a zip (only Smaller... none)") { s in s.draggingURL = sample; s.dragKinds = [] }
            card("Dragging a JPG") { s in s.draggingURL = sample; s.dragKinds = [.pdf, .png, .smaller] }
            VStack(alignment: .leading, spacing: 4) {
                Text("Converting").font(.system(size: 11)).foregroundColor(.white.opacity(0.6))
                ConverterCard(model: busyModel, state: { let s = NotchState(); s.showConverter = true; return s }())
            }
            card("Done") { s in s.convertNote = ConvertNote(text: "Saved IMG_2041.jpg", color: Palette.green) }
        }.padding(14).background(Color(white: 0.15)), "-card.png")

        let icon = NSWorkspace.shared.icon(for: .jpeg)
        var fx = ConvertFx(icon: icon, from: CGPoint(x: 120, y: 330), tint: ConvertKind.jpg.tint, chip: "JPG")
        fx.to = CGPoint(x: 90, y: 60)
        let times = [0.02, 0.06, 0.1, 0.16, 0.24, 0.32, 0.42, 0.5, 0.58, 0.72]
        save(VStack(spacing: 6) {
            ForEach(0..<2, id: \.self) { row in
                HStack(spacing: 6) {
                    ForEach(0..<5, id: \.self) { col in
                        let t = times[row * 5 + col]
                        ZStack(alignment: .topLeading) {
                            RoundedRectangle(cornerRadius: 18).fill(Color.black)
                            ForEach(0..<3, id: \.self) { i in
                                RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.06))
                                    .frame(width: 120, height: 104).position(x: 90 + CGFloat(i) * 126, y: 78)
                            }
                            RoundedRectangle(cornerRadius: 12).fill(ConvertKind.jpg.tint.opacity(0.16))
                                .frame(width: 46, height: 58).position(fx.from)
                            ConvertFrame(fx: fx, t: t)
                            Text(String(format: "t = %.2fs", t)).font(.system(size: 12, weight: .medium))
                                .foregroundColor(.white.opacity(0.6)).padding(10).frame(maxWidth: .infinity, alignment: .trailing)
                        }
                        .frame(width: 420, height: 380)
                    }
                }
            }
        }.padding(6).background(Color(white: 0.15)), "-flight.png")

        save(TileGrid(items: Array(model.items.prefix(6)), model: model, state: NotchState())
                .frame(width: Layout.notchWidth - 24)
                .padding(12).background(Color.black), "-tiles.png")
    }
}

/// AppKit catches errors thrown while it handles an event (a drop included), cancels that event and keeps going.
/// Write them to the log so a cancelled drop says why.
final class NotchApplication: NSApplication {
    override func reportException(_ e: NSException) {
        log("exception: \(e.name.rawValue): \(e.reason ?? "")")
        super.reportException(e)
    }
}

let app = NotchApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
