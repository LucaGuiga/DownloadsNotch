import AppKit
import SwiftUI
import UniformTypeIdentifiers
import Quartz
import CoreWLAN
import CoreLocation
import Carbon.HIToolbox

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

        let newItems: [DownloadItem] = urls.map { url in
            let v = try? url.resourceValues(forKeys: Set(keys))
            let ext = url.pathExtension.lowercased()
            let partial = Self.partialExts.contains(ext)
            let isFolder = (v?.isDirectory ?? false) && !(v?.isPackage ?? false) && !partial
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

        // Animate changes so remaining tiles glide into place when one is removed or added.
        // A newly arrived file gets a bouncier spring so it drops in.
        let oldIDs = Set(items.map(\.id))
        let arrived = loadedOnce && newItems.contains { !$0.isPartial && !oldIDs.contains($0.id) }
        if newItems != items {
            willChange?(items, newItems)
            withAnimation(arrived ? .spring(response: 0.5, dampingFraction: 0.6)
                                  : .spring(response: 0.42, dampingFraction: 0.82)) { items = newItems }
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
        if let cached = iconCache[url] { return cached }
        let img = NSWorkspace.shared.icon(forFile: url.path)
        iconCache[url] = img
        return img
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
        guard !isInFolder(src) else { return }
        let base = src.deletingPathExtension().lastPathComponent, ext = src.pathExtension
        var dest = folder.appendingPathComponent(src.lastPathComponent)
        var n = 2
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = folder.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try FileManager.default.copyItem(at: src, to: dest); log("saved \(src.path) -> \(dest.lastPathComponent)")
                UndoStack.shared.push("copy in \(dest.lastPathComponent)") {
                    guard FileManager.default.fileExists(atPath: dest.path) else { return false }
                    NSWorkspace.shared.recycle([dest]) { [weak self] _, _ in self?.reload() }
                    return true
                }
            }
            catch { log("save failed \(src.path): \(error)") }
        }
    }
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
    @Published var todoDraft = ""               // text in the "Add a task" field
    // Time editor for one task (no @State available: these live here)
    @Published var editingTodo: String?         // the raw line of the task being edited
    @Published var editDue = Date()
    @Published var editDoBy = Date()
    @Published var editDueSet = true
    @Published var editDoBySet = true
    var onTrashDrop: ((NSImage) -> Void)?
    var onAction: (() -> Void)?       // a file was opened or revealed
    var onDismiss: (() -> Void)?      // clicked empty space around the split panels
}

enum Layout {
    static let perPanel = 6
    static let columns = 3
    static let tileHeight: CGFloat = 104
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

/// Sounds load and play on a background queue, so they never hold up an animation.
enum Sound {
    static let names = ["Tink", "Bottle", "Blow", "Glass"]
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
    let todoDone: Int
    let notch: CGSize
    var body: some View {
        let tuck: CGFloat = 12                     // part hidden under the notch, so the join is seamless
        let slot: CGFloat = 22                     // one number (fits 3 digits)
        let width = todoOpen == nil ? Layout.countWing : Layout.countWing + slot * 2
        HStack(spacing: 0) {
            if let todoOpen {
                num(todoOpen, Palette.todoOpen).frame(width: slot)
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
    func dropEntered(info: DropInfo) { state.saveTargeted = true }
    func dropExited(info: DropInfo) { state.saveTargeted = false }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .copy) }
    func performDrop(info: DropInfo) -> Bool {
        state.saveTargeted = false
        for p in info.itemProviders(for: [.fileURL]) {
            p.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                var url: URL?
                if let d = item as? Data { url = URL(dataRepresentation: d, relativeTo: nil) }
                else if let u = item as? URL { url = u }
                if let url { DispatchQueue.main.async { model.importFile(url) } }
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

    var subtitle: String {
        var parts = [item.kind]
        if let f = fraction { parts[0] = "\(Int(f * 100))%" }
        if let s = item.size { parts.append(Self.sizeFormatter.string(fromByteCount: s)) }
        if stale { parts.append("\(ageDays)d old") }
        return parts.joined(separator: " · ")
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
                    .opacity(item.isPartial ? 0.5 : 1)
                if item.isPartial { ProgressRing(fraction: fraction) }
            }
            .frame(width: 48, height: 48)
            VStack(spacing: 2) {
                Text(item.displayName)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(.white)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .truncationMode(.middle)
                Text(subtitle)
                    .font(.system(size: 10))
                    .foregroundColor(.white.opacity(0.5))
                    .lineLimit(1)
            }
        }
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
        .opacity(hidden ? 0 : 1)
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { state.hoveredID = item.id } else if state.hoveredID == item.id { state.hoveredID = nil }
        }
        .onTapGesture(perform: open)
        .onDrag {
            state.draggingURL = item.url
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
            Divider()
            Button("Move to Trash") { model.trash(item) }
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
    let notch: CGSize
    let side: CGFloat            // -1 left, +1 right
    @ObservedObject var model: DownloadsModel
    @ObservedObject var state: NotchState

    // Closed, each panel is one half of the notch. Open, it springs out and down into place.
    var body: some View {
        let w = open ? Layout.panelWidth : notch.width / 2
        let h = open ? Layout.panelHeight : notch.height
        let x = open ? side * (Layout.panelWidth + Layout.panelGap) / 2 : side * notch.width / 4
        let y = open ? notch.height + Layout.panelTopGap : 0
        let top: CGFloat = open ? 22 : 0
        let bottom: CGFloat = open ? 22 : 10
        let shape = UnevenRoundedRectangle(topLeadingRadius: top, bottomLeadingRadius: bottom,
                                           bottomTrailingRadius: bottom, topTrailingRadius: top,
                                           style: .continuous)
        return content
            .frame(width: Layout.panelWidth, height: Layout.panelHeight, alignment: .top)
            .opacity(open ? 1 : 0)
            .blur(radius: open ? 0 : 6)
            .scaleEffect(open ? 1 : 0.94, anchor: .top)
            .animation(open ? .easeOut(duration: 0.24).delay(0.12) : .easeIn(duration: 0.1), value: open)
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

    static let spring = Animation.spring(response: 0.38, dampingFraction: 0.86)
    static let splitOpen = Animation.spring(response: 0.55, dampingFraction: 0.62)    // loose, a little overshoot
    static let splitClose = Animation.spring(response: 0.4, dampingFraction: 0.86)    // settles without wobble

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
            TrashBubble(open: (state.expanded || state.split) && !state.dragHint,
                        y: (state.split ? Layout.splitBottom(notch) : Layout.notchExpanded(notch).height)
                            + Layout.trashGap,
                        model: model, state: state)
            TeleportLayer(state: state)
            if let p = state.pulse, p.kind == .clean, !state.expanded {
                SparkleBurst(start: p.start)
                    .padding(.top, notch.height - 66)
            }
            // Always on download count, left of the closed notch. Hidden while open (the header shows it)
            // and while the arrival pulse or download wings use the sides.
            if !state.expanded && !state.split && state.pulse == nil && !model.items.contains(where: \.isPartial) {
                CountWing(count: model.items.count,
                          todoOpen: state.showTodos ? todos.items.filter { !$0.done }.count : nil,
                          todoDone: todos.items.filter(\.done).count, notch: notch)
                    .transition(.opacity)
            }
            notchBody      // drawn on top, so the wing's inner edge tucks under the notch
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .coordinateSpace(name: "notch")
        .onPreferenceChange(TileFramesKey.self) { state.tileFrames = $0 }
        .animation(Self.spring, value: state.expanded)
        .animation(state.split ? Self.splitOpen : Self.splitClose, value: state.split)
        .animation(.spring(response: 0.45, dampingFraction: 0.62), value: state.pulse)
        .animation(.easeOut(duration: 0.15), value: state.saveTargeted)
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
                notchContent.transition(.opacity)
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
    }

    var splitPanels: some View {
        let recent = Array(model.items.prefix(Layout.perPanel))
        let earlier = state.frozenRight ?? Array(model.items.dropFirst(Layout.perPanel))
        return ZStack(alignment: .top) {
            SplitPanel(title: "Recent", count: recent.count, items: recent, scrolls: false,
                       showButtons: false, hidden: state.teleporting, open: state.split, notch: notch, side: -1,
                       model: model, state: state)
            SplitPanel(title: "Earlier", count: earlier.count, items: earlier, scrolls: true,
                       showButtons: true, hidden: state.rightHidden, open: state.split, notch: notch, side: 1,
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
                    TileGrid(items: model.items, model: model, state: state)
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

/// One task line in TASKS.md: `- [ ] **Title** - Due: <when> | Do by: <when> | details`
struct TodoItem: Identifiable, Equatable {
    let id: Int            // line index in the file when it was read
    let line: String       // the raw line, to check nothing changed before editing it
    var done: Bool
    var title: String
    var due: String?
    var doBy: String?
    var details: String
    var category = ""      // the "### Category" heading the task sits under ("" = not sorted yet)
}

/// Reads and writes the ToDo folder in iCloud Drive (iCloud Drive/ToDo/TASKS.md) (override with DN_TODO_FILE). The file stays the source of truth,
/// so Claude or a text editor can change it too; the panel reloads within a second when it changes.
final class TodoStore: ObservableObject {
    static let url = URL(fileURLWithPath: ProcessInfo.processInfo.environment["DN_TODO_FILE"]
                         ?? NSHomeDirectory() + "/Library/Mobile Documents/com~apple~CloudDocs/ToDo/TASKS.md")
    @Published var items: [TodoItem] = []
    @Published var error: String?
    @Published var categories: [String] = []   // in file order
    private var lines: [String] = []
    private var mtime: Date?
    private var timer: Timer?

    func start() {
        load()
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.reloadIfChanged() }
    }
    func stop() { timer?.invalidate(); timer = nil }

    private func modDate() -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: Self.url.path))?[.modificationDate] as? Date
    }
    func reloadIfChanged() { if modDate() != mtime { load() } }

    func load() {
        guard let text = try? String(contentsOf: Self.url, encoding: .utf8) else {
            error = "Can't read \(Self.url.path)"; items = []; lines = []; return
        }
        error = nil
        mtime = modDate()
        lines = text.components(separatedBy: "\n")
        var cat = ""
        var out: [TodoItem] = []
        for (i, l) in lines.enumerated() {
            let t = l.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("### ") { cat = String(t.dropFirst(4)).trimmingCharacters(in: .whitespaces); continue }
            if t.hasPrefix("## ") || t.hasPrefix("# ") { cat = ""; continue }
            if var item = Self.parse(l, i) { item.category = cat; out.append(item) }
        }
        items = out
        categories = lines.compactMap { l -> String? in
            let t = l.trimmingCharacters(in: .whitespaces)
            return t.hasPrefix("### ") ? String(t.dropFirst(4)).trimmingCharacters(in: .whitespaces) : nil
        }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
    }

    static func parse(_ raw: String, _ i: Int) -> TodoItem? {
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
        var due: String?, doBy: String?, details: [String] = []
        for part in tail.components(separatedBy: "|") {
            let p = part.trimmingCharacters(in: .whitespaces)
            if p.hasPrefix("Due:") { due = p.dropFirst(4).trimmingCharacters(in: .whitespaces) }
            else if p.hasPrefix("Do by:") { doBy = p.dropFirst(6).trimmingCharacters(in: .whitespaces) }
            else if !p.isEmpty { details.append(p) }
        }
        return TodoItem(id: i, line: raw, done: closed, title: title, due: due, doBy: doBy,
                        details: details.joined(separator: " · "))
    }

    /// Re-read the file and find the item's current line, so an edit never lands on a line that changed.
    private func currentIndex(of item: TodoItem) -> Int? {
        load()
        if item.id < lines.count, lines[item.id] == item.line { return item.id }
        return lines.firstIndex(of: item.line)
    }

    private var text: String { lines.joined(separator: "\n") }

    /// Write the file. With an undo label, Cmd+Z can put back `before` (only if nobody changed the file since).
    private func save(_ label: String? = nil, before: String? = nil) {
        do {
            let after = text
            try after.write(to: Self.url, atomically: true, encoding: .utf8)
            log("todo: saved")
            if let label, let before, before != after {
                UndoStack.shared.push(label) { [weak self] in self?.restore(before, ifStill: after) ?? false }
            }
        } catch {
            self.error = "Couldn't save: \(error.localizedDescription)"
            log("todo: save failed \(error)")
        }
        load()
    }

    private func restore(_ old: String, ifStill expected: String) -> Bool {
        guard let cur = try? String(contentsOf: Self.url, encoding: .utf8), cur == expected else { return false }
        lines = old.components(separatedBy: "\n")
        save()
        return true
    }

    /// Times are written as "Dec 3, 2026 5:00 PM"; anything else (like "TBD") is left as text.
    static let stored: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MMM d, yyyy h:mm a"; return f }()
    static func date(_ s: String?) -> Date? { s.flatMap { stored.date(from: $0) } }
    static func show(_ s: String) -> String {
        guard let d = stored.date(from: s) else { return s }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
        let thisYear = Calendar.current.isDate(d, equalTo: Date(), toGranularity: .year)
        f.dateFormat = thisYear ? "EEE MMM d, h:mm a" : "EEE MMM d yyyy, h:mm a"
        return f.string(from: d)
    }

    /// Replace the Due and Do by parts of a task's line (nil = TBD). Other details stay as they are.
    func setTimes(_ item: TodoItem, due: Date?, doBy: Date?) {
        guard let i = currentIndex(of: item) else { return }
        let before = text
        let l = lines[i]
        guard let end = l.range(of: "**", range: (l.range(of: "**")?.upperBound ?? l.startIndex)..<l.endIndex) else { return }
        let head = String(l[..<end.upperBound])
        var tail = String(l[end.upperBound...]).trimmingCharacters(in: .whitespaces)
        if tail.hasPrefix("- ") { tail = String(tail.dropFirst(2)) }
        let rest = tail.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("Due:") && !$0.hasPrefix("Do by:") }
        let parts = ["Due: " + (due.map(Self.stored.string) ?? "TBD"), "Do by: " + (doBy.map(Self.stored.string) ?? "TBD")] + rest
        lines[i] = head + " - " + parts.joined(separator: " | ")
        save("times for \(item.title)", before: before)
    }

    func toggle(_ item: TodoItem) {
        guard let i = currentIndex(of: item) else { return }
        let before = text
        let l = lines[i]
        if let r = l.range(of: "- [ ] ") { lines[i] = l.replacingCharacters(in: r, with: "- [x] ") }
        else if let r = l.range(of: "- [x] ") ?? l.range(of: "- [X] ") { lines[i] = l.replacingCharacters(in: r, with: "- [ ] ") }
        save("check \(item.title)", before: before)
    }

    func delete(_ item: TodoItem) {
        guard let i = currentIndex(of: item) else { return }
        let before = text
        lines.remove(at: i)
        save("delete \(item.title)", before: before)
    }

    /// New tasks go at the end of the "## To Do" section, in the list's format, with times left as TBD.
    /// Returns the new line, so the panel can open the time editor for it.
    @discardableResult
    func add(_ title: String) -> String? {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        load()
        let before = text
        let newLine = "- [ ] **\(t)** - Due: TBD | Do by: TBD"
        if let header = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).lowercased() == "## to do" }) {
            var at = header + 1
            var i = header + 1
            while i < lines.count, !lines[i].hasPrefix("## "), !lines[i].hasPrefix("### ") {
                if lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("- [") { at = i + 1 }
                i += 1
            }
            lines.insert(newLine, at: at)
        } else {
            if lines.last == "" { lines.insert(newLine, at: lines.count - 1) } else { lines.append(newLine) }
        }
        save("add \(t)", before: before)
        return newLine
    }

    /// Move a task to the end of a "### category" section inside "## To Do" (section created if missing).
    func move(_ item: TodoItem, to category: String) {
        guard let from = currentIndex(of: item) else { return }
        let before = text
        let line = lines.remove(at: from)
        let isHeading = { (l: String) in l.trimmingCharacters(in: .whitespaces) == "### \(category)" }
        if let h = lines.firstIndex(where: isHeading) {
            var at = h + 1
            while at < lines.count, lines[at].trimmingCharacters(in: .whitespaces).hasPrefix("- [") { at += 1 }
            lines.insert(line, at: at)
        } else {
            let end = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).lowercased() == "## done" }) ?? lines.count
            var at = end
            while at > 0, lines[at - 1].trimmingCharacters(in: .whitespaces).isEmpty { at -= 1 }
            lines.insert(contentsOf: ["", "### \(category)", line], at: at)
        }
        save("move \(item.title)", before: before)
    }

    /// Delete every checked task (any section).
    func clearDone(undoable: Bool = true) {
        load()
        let before = text
        let doneIdx = lines.indices.filter { Self.parse(lines[$0], $0)?.done == true }
        guard !doneIdx.isEmpty else { return }
        for i in doneIdx.reversed() { lines.remove(at: i) }
        log("todo: cleared \(doneIdx.count) checked")
        save(undoable ? "clear checked" : nil, before: before)
    }

    /// Checked tasks only last for the day they were checked: on the first check after midnight
    /// (or the first launch on a new day) they are deleted. Called every minute by the app.
    static let dayKey = "todoCleanDay"
    func clearDoneIfNewDay() {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        let today = f.string(from: Date())
        let last = UserDefaults.standard.string(forKey: Self.dayKey)
        UserDefaults.standard.set(today, forKey: Self.dayKey)
        if let last, last != today { clearDone(undoable: false) }
    }
}

struct TodoRow: View {
    let item: TodoItem
    @ObservedObject var store: TodoStore
    @ObservedObject var state: NotchState
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            rowBody
            if state.editingTodo == item.line { TimeEditor(item: item, store: store, state: state) }
        }
    }
    func beginEdit() {
        let five = Calendar.current.date(bySettingHour: 17, minute: 0, second: 0, of: Date()) ?? Date()
        state.editDue = TodoStore.date(item.due) ?? five
        state.editDoBy = TodoStore.date(item.doBy) ?? TodoStore.date(item.due) ?? five
        state.editDueSet = true
        state.editDoBySet = true
        state.editingTodo = item.line
    }
    var overdue: Bool { !item.done && (TodoStore.date(item.due).map { $0 < Date() } ?? false) }
    var rowBody: some View {
        let when = [item.due.map { "Due \(TodoStore.show($0))" }, item.doBy.map { "Do by \(TodoStore.show($0))" }]
            .compactMap { $0 }.joined(separator: " · ")
        return HStack(alignment: .top, spacing: 9) {
            Button { store.toggle(item) } label: {
                Image(systemName: item.done ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 15))
                    .foregroundColor(item.done ? Palette.todoDone : Palette.todoOpen)
            }
            .buttonStyle(.plain)
            .help(item.done ? "Mark as not done" : "Mark as done")
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(item.done ? Palette.todoDone : Palette.todoOpen)
                    .strikethrough(item.done, color: Palette.todoDone.opacity(0.7))
                    .lineLimit(2)
                Button { state.editingTodo == item.line ? (state.editingTodo = nil) : beginEdit() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "clock").font(.system(size: 9))
                        Text(when.isEmpty ? "Set times" : when).lineLimit(1)
                        if overdue { Text("overdue").fontWeight(.semibold).foregroundColor(Palette.todoOpen) }
                    }
                    .font(.system(size: 10))
                    .foregroundColor(.white.opacity(0.45))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Set the due and do by times")
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .help(item.details.isEmpty ? item.title : item.details)
        .contextMenu {
            Button(item.done ? "Mark as not done" : "Mark as done") { store.toggle(item) }
            Button("Set times…") { beginEdit() }
            Menu("Move to") {
                ForEach(store.categories.filter { $0 != item.category }, id: \.self) { c in
                    Button(c) { store.move(item, to: c) }
                }
            }
            Button("Delete", role: .destructive) { store.delete(item) }
        }
    }
}

/// Inline editor under a task: a date and time for Due and for Do by, each can be left as TBD.
struct TimeEditor: View {
    let item: TodoItem
    @ObservedObject var store: TodoStore
    @ObservedObject var state: NotchState
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            line("Due", $state.editDue, $state.editDueSet)
            line("Do by", $state.editDoBy, $state.editDoBySet)
            HStack {
                Spacer()
                Button("Cancel") { state.editingTodo = nil }
                Button("Save") {
                    store.setTimes(item, due: state.editDueSet ? state.editDue : nil,
                                   doBy: state.editDoBySet ? state.editDoBy : nil)
                    state.editingTodo = nil
                }
                .keyboardShortcut(.defaultAction)
            }
            .controlSize(.small)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.white.opacity(0.07)))
        .padding(.leading, 24)
    }
    func line(_ label: String, _ date: Binding<Date>, _ on: Binding<Bool>) -> some View {
        HStack(spacing: 6) {
            Text(label).font(.system(size: 11)).foregroundColor(.white.opacity(0.7)).frame(width: 38, alignment: .leading)
            if on.wrappedValue {
                DatePicker("", selection: date, displayedComponents: [.date, .hourAndMinute])
                    .labelsHidden()
                    .datePickerStyle(.stepperField)
                    .controlSize(.small)
                Button { on.wrappedValue = false } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundColor(.white.opacity(0.4)).help("Set to TBD")
            } else {
                Text("TBD").font(.system(size: 11)).foregroundColor(.white.opacity(0.5))
                Button("Set") { on.wrappedValue = true }.controlSize(.small)
            }
            Spacer(minLength: 0)
        }
    }
}

struct TodoPanel: View {
    @ObservedObject var store: TodoStore
    @ObservedObject var state: NotchState
    var body: some View {
        let open = store.items.filter { !$0.done }, done = store.items.filter(\.done)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("To Do").font(.system(size: 13, weight: .semibold)).foregroundColor(.white)
                Text("\(open.count)").font(.system(size: 11, weight: .medium)).foregroundColor(.white.opacity(0.5))
                Spacer()
                Menu {
                    Button("Clear checked items now") { store.clearDone() }
                        .disabled(done.isEmpty)
                    Button("Open TASKS.md") { NSWorkspace.shared.open(TodoStore.url) }
                } label: {
                    Image(systemName: "ellipsis").foregroundColor(.white.opacity(0.8))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }
            .frame(height: 22)

            if let e = store.error {
                Text(e).font(.system(size: 11)).foregroundColor(.orange)
            }
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 9) {
                    if open.isEmpty && store.error == nil {
                        Text("Nothing to do.").font(.system(size: 11)).foregroundColor(.white.opacity(0.45))
                    }
                    let groups = ([""] + store.categories).filter { c in open.contains { $0.category == c } }
                    ForEach(groups, id: \.self) { c in
                        Text(c.isEmpty ? "Not sorted" : c)
                            .font(.system(size: 10, weight: .semibold)).foregroundColor(.white.opacity(0.5))
                            .padding(.top, 2)
                        ForEach(open.filter { $0.category == c }) { TodoRow(item: $0, store: store, state: state) }
                    }
                    if !done.isEmpty {
                        Text("Done today · clears at midnight").font(.system(size: 10, weight: .semibold)).foregroundColor(.white.opacity(0.35))
                            .padding(.top, 4)
                        ForEach(done) { TodoRow(item: $0, store: store, state: state) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack(spacing: 8) {
                Image(systemName: "plus").font(.system(size: 11, weight: .semibold)).foregroundColor(.white.opacity(0.5))
                TextField("Add a task", text: $state.todoDraft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundColor(.white)
                    .onSubmit {
                        // A new task has no times yet: open its time editor right away.
                        if let line = store.add(state.todoDraft), let item = store.items.first(where: { $0.line == line }) {
                            let five = Calendar.current.date(bySettingHour: 17, minute: 0, second: 0, of: Date()) ?? Date()
                            state.editDue = five; state.editDoBy = five
                            state.editDueSet = true; state.editDoBySet = true
                            state.editingTodo = item.line
                        }
                        state.todoDraft = ""
                    }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.07)))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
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
    var keyMonitor: Any?
    var previewing = false
    var lastTrashSound = Date.distantPast
    var dragBaseline = NSPasteboard(name: .drag).changeCount
    var fileDragging = false
    var dropZone: NSRect = .zero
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
        state.onTrashDrop = { [weak self] icon in self?.crumple(icon) }
        Sound.warmUp()
        buildPanel()
        todos.start()                                // live all the time: the top bar shows the counts
        todos.clearDoneIfNewDay()                    // checked tasks are deleted once the day is over
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.todos.clearDoneIfNewDay() }
        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self else { return e }
            if self.panel.firstResponder is NSTextView { return e }               // typing in "Add a task"
            if e.keyCode == 49, self.togglePreview() { return nil }                // Space: Quick Look
            if e.keyCode == 53, self.escapePressed() { return nil }               // Esc
            return e
        }
        if let preview = ProcessInfo.processInfo.environment["DN_PREVIEW"] {
            switch preview {
            case "split": openSplit()
            case "todoedit":                   // split view with the time editor open on the first open task
                openSplit()
                todos.load()
                if let first = todos.items.first(where: { !$0.done }) { state.editingTodo = first.line }
            case "pulse": showPulse(Pulse(kind: .arrival, icon: model.items.first.map { model.icon(for: $0.url) }))
            case "clean": showPulse(Pulse(kind: .clean, icon: nil))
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
        setEscHotKey(state.expanded || state.split)
        let mouse = NSEvent.mouseLocation
        // Is a file being dragged (from Finder or anywhere)? The drag pasteboard changes when a drag starts.
        let dragPB = NSPasteboard(name: .drag)
        if NSEvent.pressedMouseButtons == 0 {
            dragBaseline = dragPB.changeCount
            fileDragging = false
        } else if !fileDragging && dragPB.changeCount != dragBaseline {
            fileDragging = dragPB.types?.contains(.fileURL) ?? false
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
        if on { model.reload() }
        state.expanded = on
        panel.ignoresMouseEvents = !on
        if on {
            panel.makeKey()   // so Space can open Quick Look
        } else {
            state.saveTargeted = false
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
        let oldIDs = Set(old.map(\.id))
        let arrived = new.filter { !$0.isPartial && !oldIDs.contains($0.id) }
        if let first = arrived.first {
            sound("Tink")
            if !state.expanded && !state.split { showPulse(Pulse(kind: .arrival, icon: model.icon(for: first.url))) }
        }
        if !old.isEmpty && new.isEmpty {
            sound("Glass")
            if state.expanded {
                state.celebrateAt = Date()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.state.celebrateAt = nil }
            } else { showPulse(Pulse(kind: .clean, icon: nil)) }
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

    func openSplit() {
        state.draggingURL = nil
        model.reload()
        state.hoveredID = nil
        state.split = true
        panel.ignoresMouseEvents = false
        panel.makeKey()   // so Esc reaches us; the panel does not activate the app
        clickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            self?.closeSplit()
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
        state.editingTodo = nil
        if UndoStack.shared.undo() != nil {
            if state.soundsOn { NSSound(named: "Pop")?.play() }
            model.reload(); todos.load()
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
        if let m = clickMonitor { NSEvent.removeMonitor(m); clickMonitor = nil }
        state.split = false
        state.hoveredID = nil
        state.draggingURL = nil
        state.teleports.removeAll()
        state.teleporting.removeAll()
        state.rightHidden.removeAll()
        state.frozenRight = nil
        state.activeTeleports = 0
        state.saveTargeted = false
        if previewVisible { QLPreviewPanel.shared().orderOut(nil) }
        previewing = false
        panel.ignoresMouseEvents = true
        waitForLeave = true
        giveBackKeyboard()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
