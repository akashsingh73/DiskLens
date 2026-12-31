import SwiftUI
import AppKit
import os

/// Live numbers for the scan in progress. Kept apart from AppModel so the four-times-a-second
/// updates redraw only the progress panel, not the whole window. Main thread only.
final class ScanStatus: ObservableObject {
    @Published var snapshot = ScanProgress.Snapshot()
    @Published var elapsed: TimeInterval = 0
    /// Roughly how much space the scan will find, for a progress percentage: the last scan of
    /// the same folder, or the space in use when scanning a whole disk. nil when unknown.
    @Published var expected: Int64?
    /// Nothing has been read for a few seconds: the disk is busy (another app copying, a backup)
    /// or waking up, or a network drive isn't answering.
    @Published var stalled = false

    /// How far the scan has got (0…0.99), or nil when there is nothing to measure it against.
    var fraction: Double? {
        guard let expected, expected > 0 else { return nil }
        return min(0.99, Double(snapshot.bytes) / Double(expected))
    }
}

/// How far reading the folders only in the cloud has got, after a scan. Kept apart from AppModel,
/// like ScanStatus, so its twice-a-second updates redraw only the strip that shows them.
/// Main thread only.
final class CloudReadStatus: ObservableObject {
    struct Progress: Equatable {
        var total = 0
        var done = 0
        /// The folders being read right now, longest-running first.
        var reading: [String] = []
    }

    @Published fileprivate(set) var progress = Progress()
}

/// The state of one window: its scan, where the user is, navigation history, and scan control.
/// Each window has a model of its own (see `ScanWindow`), so windows scan independently.
/// Everything here runs on the main thread; the scan itself runs on background threads.
@MainActor
final class AppModel: ObservableObject {
    // Each window has an independent scan and library query. Only the catalogue on disk is shared.
    enum Workspace { case library, scanner }
    @Published var workspace: Workspace = .library {
        didSet {
            if workspace == .library { search.isPresented = false }
        }
    }
    let library: LibraryModel

    func find() {
        switch workspace {
        case .library: library.searchRequested += 1
        case .scanner: search.show()
        }
    }

    enum InventoryState: Sendable {
        case saved(LibraryQuery, partial: Bool)
        case failed(String)
    }
    @Published private(set) var inventoryState: InventoryState?

    func showScanInLibrary(_ path: String? = nil) {
        // The committed source ID survives mount changes and Finder path aliases.
        if case .saved(let query, _) = inventoryState {
            library.query = query
        } else if let path = path ?? result?.rootPath,
                  let inventory = library.snapshot.inventory(for: path, device: result?.rootDevice) {
            library.query = inventory
        } else { return }
        workspace = .library
    }

    @Published private(set) var result: ScanResult?
    @Published private(set) var isScanning = false
    @Published private(set) var scanningName = ""
    /// The folder (or "[Files]" entry) shown in the right-hand views.
    @Published private(set) var selection: Node?
    /// The view shown on the right. A new window starts with the one used last.
    @Published var tab = DetailTab(rawValue: UserDefaults.standard.string(forKey: AppModel.tabKey) ?? "") ?? .details {
        didSet { UserDefaults.standard.set(tab.rawValue, forKey: Self.tabKey) }
    }
    private static let tabKey = "detailTab"
    /// Changes whenever the folder tree should expand down to `selection` and scroll to it.
    @Published private(set) var revealToken = 0
    /// Bumped whenever the tree changes after a scan (for example after moving something to the Trash).
    @Published private(set) var version = 0
    @Published private(set) var history: [HistoryEntry] = []
    /// Earlier scans the current one can be compared with, newest first (see `SnapshotStore.record`).
    /// nil while they're being read, just after a scan.
    @Published private(set) var comparisonBases: [FolderSnapshot]?
    /// Which of `comparisonBases` the changes are measured against.
    @Published var comparisonIndex = 0 {
        didSet { refreshChanges() }
    }
    /// Which folders grew or shrank since that earlier scan. nil when there's nothing to compare with.
    @Published private(set) var changes: FolderComparison?
    /// The latest scan of each folder scanned before, newest first (shown before the first scan).
    @Published private(set) var recentScans: [HistoryEntry] = HistoryStore.recent()
    @Published private(set) var backStack: [Node] = []
    @Published private(set) var forwardStack: [Node] = []
    /// The folder shown before the current one. After going up, Details highlights the folder
    /// you came out of, the way Finder does.
    private(set) var cameFrom: Node?
    /// Checked off the main thread (see `checkFullDiskAccess`); assumed on until then, so no notice flashes.
    @Published var fullDiskAccess = true
    @Published var showingError = false
    @Published private(set) var errorText = ""
    @Published private(set) var errorTitle = "Couldn't scan"
    @Published var showingUnreadable = false
    /// What is being moved to the Trash, deleted or put back, while the files of the folders are
    /// counted for File Types and Ages and it goes: "Moving “Caches” to the Trash…", "Deleting 12 items…".
    @Published private(set) var busyText: String?
    /// Folders put back from the Trash (Undo), or left after a delete, are being read again.
    @Published private(set) var isReadingBack = false
    /// A file Details should select once it lists the folder being shown (a search result).
    @Published private(set) var fileToHighlight: String?

    /// Folders that were only in the cloud are being read, after a scan (how far: `cloud`).
    @Published private(set) var isReadingCloud = false
    let cloud = CloudReadStatus()

    /// Size and free space of the scanned disk, and of the startup disk (for the welcome screen).
    /// Each lookup takes several milliseconds, so they are made in the background when something
    /// changes the disk (a scan, a move to the Trash) rather than whenever the window redraws.
    @Published private(set) var volume: VolumeInfo?
    @Published private(set) var startupVolume: VolumeInfo?
    private var volumeTask: Task<Void, Never>?
    private var volumeAgain = false

    /// While the tree is still changing (a scan, or cloud folders being read after it), things
    /// that rely on it staying put, like Move to Trash and search, wait.
    var isReadingTree: Bool { isScanning || isReadingCloud || isReadingBack }
    /// The scan on screen is the one still being read (its tree is filling in).
    var isShowingLiveScan: Bool { isScanning && result != nil && result === liveScan }

    let status = ScanStatus()
    let search = SearchModel()

    static func initialWorkspace(for store: LibraryStore) -> Workspace {
        switch Prefs.startupViewValue {
        case .library: return .library
        case .scanner: return .scanner
        case .automatic: return store.hasSavedSources() ? .library : .scanner
        }
    }

    init(store: LibraryStore = .standard) {
        library = LibraryModel(store: store)
        workspace = Self.initialWorkspace(for: store)
        search.app = self
        refreshVolumes()
        checkFullDiskAccess()
        // Another window finished a scan: keep the recent scans and History up to date here too.
        historyObserver = NotificationCenter.default.addObserver(forName: HistoryStore.didChange, object: nil,
                                                                 queue: .main) { [weak self] note in
            let changedHere = note.object as AnyObject? === self
            MainActor.assumeIsolated {
                guard let self, !changedHere else { return }
                self.recentScans = HistoryStore.recent()
                if let path = self.result?.rootPath { self.history = HistoryStore.entries(for: path) }
            }
        }
    }

    /// Looks up whether DiskLens has Full Disk Access, without the main thread asking the disk.
    func checkFullDiskAccess() {
        Task { @MainActor [weak self] in
            let granted = await DiskThreads.value { FullDiskAccess.isGranted }
            if let self, self.fullDiskAccess != granted { self.fullDiskAccess = granted }
        }
    }

    /// The window this model belongs to, and what it watches there.
    private(set) weak var window: NSWindow?
    private var windowObserver: NSObjectProtocol?
    private var historyObserver: NSObjectProtocol?

    /// Called once the window's views are in place (see `WindowReader`): the mouse's back and
    /// forward buttons work in this window, and closing it stops whatever it is still reading.
    func attach(to window: NSWindow) {
        guard self.window !== window else { return }
        self.window = window
        if let observer = windowObserver { NotificationCenter.default.removeObserver(observer) }
        windowObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window,
                                                                queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.windowWillClose() }
        }
        installMouseNavigation()
    }

    /// The window is closing: stop the scan, the cloud folders and search, and stop listening.
    private func windowWillClose() {
        cancel()
        library.close()
        stopReadingCloud()
        search.isPresented = false
        search.scanStarted()
        if let monitor = mouseMonitor {
            NSEvent.removeMonitor(monitor)
            mouseMonitor = nil
        }
        for observer in [windowObserver, historyObserver].compactMap({ $0 }) {
            NotificationCenter.default.removeObserver(observer)
        }
        windowObserver = nil
        historyObserver = nil
    }

    private var activeProgress: ScanProgress?
    private var activeInbox: ScanInbox?
    private var pollTask: Task<Void, Never>?
    private var scanActivity: NSObjectProtocol?
    /// The scan shown while it is still being read (its tree fills in as folders finish).
    private var liveScan: ScanResult?
    private var lastRedraw = Date.distantPast
    private var needsRedraw = false
    /// Where the user was, to go back there when a rescan of the same folder finishes.
    private var placeToKeep: String?
    private var cloudProgress: ScanProgress?
    private var cloudInbox: ScanInbox?
    private var cloudScan: ScanResult?
    /// The scan on screen finished while the last scan's cloud read was still stopping (it waits on
    /// the internet): read this scan's cloud folders, and record its snapshot, once that one stops.
    private var readCloudWhenStopped = false
    private var cloudPoll: Task<Void, Never>?
    private var cloudActivity: NSObjectProtocol?
    private var mouseMonitor: Any?
    private var snapshotTask: Task<Void, Never>?
    private static let historyLimit = 500

    struct Target: Identifiable {
        let title: String
        let systemImage: String
        let path: String
        var id: String { path }
    }

    static let quickTargets: [Target] = [
        Target(title: "Home Folder", systemImage: "house", path: NSHomeDirectory()),
        Target(title: "Applications", systemImage: "square.grid.2x2", path: "/Applications"),
        Target(title: DisplayNames.startupDisk, systemImage: "internaldrive", path: "/"),
    ]

    // MARK: - Scanning

    /// Scans a folder. The tree appears as soon as the folder itself is read (a fraction of a
    /// second); the folders in it fill in as they finish, then any folders only in the cloud are
    /// read in the background (unless Settings says to skip them).
    func scan(path requested: String) {
        guard !isScanning else { return }
        // A folder being moved to the Trash is taken out of the tree once its files are counted.
        guard !trashBusy else {
            NSSound.beep()
            return
        }
        workspace = .scanner
        stopReadingCloud()
        readCloudWhenStopped = false
        let progress = ScanProgress()
        let inbox = ScanInbox()
        let started = Date()
        let topCount = Prefs.topFilesCountValue
        let store = library.store

        search.scanStarted()
        activeProgress = progress
        activeInbox = inbox
        liveScan = nil
        isScanning = true
        // The folder's own name comes from the disk, with the rest (see below); until then, its last part.
        scanningName = requested == "/" ? "/" : (requested as NSString).lastPathComponent
        status.snapshot = ScanProgress.Snapshot()
        status.elapsed = 0
        status.expected = nil
        status.stalled = false
        showingError = false
        placeToKeep = nil
        // Keeps macOS from slowing the scan down while DiskLens is in the background.
        scanActivity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Scanning a folder")

        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self] in
            var lastChange = Date()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self, self.activeProgress === progress else { return }
                let snapshot = progress.read()
                let before = self.status.snapshot
                if snapshot.files != before.files || snapshot.folders != before.folders
                    || snapshot.branchesDone != before.branchesDone || snapshot.phase != before.phase {
                    lastChange = Date()
                }
                let stalled = snapshot.phase != .finishing && Date().timeIntervalSince(lastChange) > Self.stallAfter
                if self.status.stalled != stalled { self.status.stalled = stalled }
                self.status.snapshot = snapshot
                self.status.elapsed = Date().timeIntervalSince(started)
                if let scan = self.liveScan { self.fillIn(from: inbox, into: scan, redrawEvery: 0.5) }
            }
        }

        // Everything that asks the disk happens on the scan's thread, the folder's name and size
        // included: on a disk that is busy or waking up, any of it can wait, and the window must not.
        DiskThreads.start { [weak self] in
            guard let model = self else { return }
            let target = Self.resolve(requested)
            let path = target.path
            let name = target.displayName
            let expected = Self.expectedSize(of: path)
            let access = FullDiskAccess.isGranted
            Log.scan.info("Scan started: \(path, privacy: .public)")
            DispatchQueue.main.async {
                // Before the tree is shown: that is queued after this.
                MainActor.assumeIsolated { model.resolved(path: path, name: name, expected: expected, access: access,
                                                          progress: progress) }
            }
            // The catalogue is optional to the live analysis. A full or unavailable
            // database should never prevent a user from finding what is using space.
            let capture = Result {
                try CloudFiles.withoutFetching { try LibraryCapture(store: store, path: path, name: name) }
            }
            progress.library = try? capture.get().sink
            let outcome = ScanEngine.stream(path: path, displayName: name, topCount: topCount, progress: progress,
                                            showTree: { tree in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { model.show(tree, progress: progress) }
                }
            }, deliver: { inbox.add($0) })
            progress.library = nil
            let inventory: InventoryState?
            if case .finished = outcome, !progress.isCancelled {
                do {
                    let stage = try capture.get()
                    let destination = try CloudFiles.withoutFetching { try stage.finish(progress) }
                    inventory = .saved(destination, partial: stage.sink.gaps > 0)
                } catch {
                    inventory = .failed(error.localizedDescription)
                }
            } else { inventory = nil }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    model.finish(outcome, progress: progress, inbox: inbox, inventory: inventory)
                }
            }
        }
    }

    /// The scan's folder is found: what to show while it is read.
    private func resolved(path: String, name: String, expected: Int64?, access: Bool, progress: ScanProgress) {
        guard progress === activeProgress else { return }
        scanningName = name
        status.expected = expected
        if fullDiskAccess != access { fullDiskAccess = access }
        // Rescanning the same folder keeps your place once the scan gets there.
        if let old = result, old.rootPath == path, let current = selection {
            placeToKeep = current.directory.path
        }
    }

    /// How long a scan goes without reading anything before it says it's waiting for the disk.
    static let stallAfter: TimeInterval = 4

    /// The folder itself is read: show the tree, with the folders in it still to come.
    private func show(_ tree: ScanResult, progress: ScanProgress) {
        guard progress === activeProgress else { return }
        liveScan = tree
        inventoryState = nil
        install(tree)
    }

    /// Adds the folders that finished since last time to the tree on screen. Redraws at most
    /// every `redrawEvery` seconds: each redraw rebuilds the tree's rows and the views.
    private func fillIn(from inbox: ScanInbox, into scan: ScanResult, redrawEvery interval: TimeInterval) {
        let pieces = inbox.takeAll()
        if !pieces.isEmpty, scan.fillIn(pieces) > 0 {
            needsRedraw = true
        }
        guard needsRedraw, result === scan, Date().timeIntervalSince(lastRedraw) >= interval else { return }
        needsRedraw = false
        lastRedraw = Date()
        version += 1
    }

    func rescan() {
        if let current = result, current.isRemote,
           let peerID = current.remotePeerID,
           let shareID = current.remoteShareID {
            let peer = library.pairedPeers.first(where: { $0.id == peerID })
                ?? PairedPeerInfo(id: peerID, name: current.remotePeerName ?? "Remote", address: "", added_at: 0)
            let share = RemoteSourceInfo(
                id: shareID,
                name: current.root.name,
                kind: "share",
                size: nil,
                modified: nil)
            scanRemote(peer: peer, share: share)
            return
        }
        guard let path = result?.rootPath else { return }
        scan(path: path)
    }

    /// Streams a live read-only scan from a paired DiskLens peer over Tailscale / LAN (mTLS).
    func scanRemote(
        peer: PairedPeerInfo,
        share: RemoteSourceInfo,
        dataDir: String? = nil,
        helper: URL? = PeerHelper.executable
    ) {
        guard !isScanning else { return }
        guard !trashBusy else {
            NSSound.beep()
            return
        }
        workspace = .scanner
        stopReadingCloud()
        readCloudWhenStopped = false
        let progress = ScanProgress()
        let started = Date()
        let topCount = Prefs.topFilesCountValue
        search.scanStarted()
        activeProgress = progress
        activeInbox = nil
        liveScan = nil
        inventoryState = nil
        isScanning = true
        scanningName = "\(peer.name) · \(share.name)"
        status.snapshot = ScanProgress.Snapshot()
        status.elapsed = 0
        status.expected = nil
        status.stalled = false
        showingError = false
        placeToKeep = nil
        scanActivity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Scanning a remote peer")

        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self] in
            var lastChange = Date()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self, self.activeProgress === progress else { return }
                let snapshot = progress.read()
                let before = self.status.snapshot
                if snapshot.files != before.files || snapshot.folders != before.folders {
                    lastChange = Date()
                }
                self.status.stalled = Date().timeIntervalSince(lastChange) > Self.stallAfter
                self.status.snapshot = snapshot
                self.status.elapsed = Date().timeIntervalSince(started)
            }
        }

        // Seed a live remote ScanResult so incoming folder completion events render immediately.
        let displayRoot = "peer://\(peer.name)/\(share.name)"
        let liveRoot = Node(name: share.name, parent: nil)
        liveRoot.rootPath = displayRoot
        let liveResult = ScanResult(
            root: liveRoot,
            rootPath: displayRoot,
            displayName: "\(peer.name) · \(share.name)",
            started: started,
            rootDevice: 0,
            topCount: max(100, topCount))
        liveResult.remotePeerID = peer.id
        liveResult.remoteShareID = share.id
        liveResult.remotePeerName = peer.name
        liveScan = liveResult
        result = liveResult
        selection = liveRoot
        backStack = []
        forwardStack = []

        DiskThreads.start { [weak self] in
            guard let model = self else { return }
            do {
                let report = try PeerHelper.streamScan(
                    peer: peer.id, shareID: share.id, top: topCount, progress: progress,
                    dataDir: dataDir, helper: helper
                ) { update in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard model.activeProgress === progress, model.liveScan === liveResult else { return }
                            let parts = update.path.split(separator: "/").map(String.init)
                            guard !parts.isEmpty else { return }
                            var parent = liveResult.root
                            for component in parts.dropLast() {
                                if let existing = parent.children.first(where: { $0.name == component }) {
                                    parent = existing
                                } else {
                                    let placeholder = Node(name: component, parent: parent)
                                    parent.children.append(placeholder)
                                    parent = placeholder
                                }
                            }
                            let leafName = parts.last!
                            let node: Node
                            if let existing = parent.children.first(where: { $0.name == leafName }) {
                                node = existing
                            } else {
                                let created = Node(name: leafName, parent: parent)
                                parent.children.append(created)
                                node = created
                            }
                            node.size = update.size
                            node.allocated = update.allocated
                            node.fileCount = update.files
                            node.folderCount = update.folders
                            node.ownSize = update.own_size
                            node.ownAllocated = update.own_allocated
                            node.ownFileCount = update.own_files
                            node.newest = update.newest
                            node.ownNewest = update.own_newest
                            node.hidden = update.hidden ?? false
                            node.unreadable = update.unreadable ?? false
                            parent.children.sort { $0.allocated > $1.allocated }
                            // Recompute ancestor totals up to root for responsive treemap/bars.
                            var cur: Node? = parent
                            while let ancestor = cur {
                                ancestor.size = ancestor.ownSize + ancestor.children.reduce(0) { $0 + $1.size }
                                ancestor.allocated = ancestor.ownAllocated + ancestor.children.reduce(0) { $0 + $1.allocated }
                                ancestor.fileCount = ancestor.ownFileCount + ancestor.children.reduce(0) { $0 + $1.fileCount }
                                ancestor.folderCount = ancestor.children.reduce(0) { $0 + 1 + $1.folderCount }
                                ancestor.children.sort { $0.allocated > $1.allocated }
                                cur = ancestor.parent
                            }
                            model.version += 1
                        }
                    }
                }
                let scanResult = report.toScanResult(peer: peer)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard model.activeProgress === progress else { return }
                        model.pollTask?.cancel()
                        model.pollTask = nil
                        model.activeProgress = nil
                        if let activity = model.scanActivity {
                            ProcessInfo.processInfo.endActivity(activity)
                            model.scanActivity = nil
                        }
                        model.isScanning = false
                        model.inventoryState = nil
                        model.install(scanResult)
                        model.version += 1
                    }
                }
            } catch is CancellationError {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard model.activeProgress === progress else { return }
                        model.finish(.cancelled, progress: progress, inbox: ScanInbox())
                    }
                }
            } catch {
                let msg = error.localizedDescription
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard model.activeProgress === progress else { return }
                        model.finish(.failed(msg), progress: progress, inbox: ScanInbox())
                    }
                }
            }
        }
    }

    /// Stops the scan. The window lets go of it at once, without waiting for its threads: on a disk
    /// that is busy or waking up, they can be stuck in macOS for a long time before they notice.
    /// What was read so far stays; anything they finish afterwards is dropped.
    func cancel() {
        guard let progress = activeProgress else { return }
        progress.cancel()
        finish(.cancelled, progress: progress, inbox: activeInbox ?? ScanInbox())
    }

    func chooseFolder() {
        guard !isScanning else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Scan"
        panel.message = "Scan a folder or disk. DiskLens saves its file names, paths, dates and sizes in Library on this Mac."
        if panel.runModal() == .OK, let url = panel.url {
            scan(path: url.path)
        }
    }

    private func finish(_ outcome: ScanOutcome, progress: ScanProgress, inbox: ScanInbox,
                        inventory: InventoryState? = nil) {
        if case .saved(_, let partial) = inventory {
            library.message = partial ? "Partial inventory saved for \(scanningName). Some folders couldn’t be read."
                                      : "Inventory updated for \(scanningName)."
            library.refresh()
            NotificationCenter.default.post(name: LibraryModel.didChange, object: library)
            if Prefs.syncEnabledValue && Prefs.syncAutoExportValue && !Prefs.syncFolderValue.isEmpty {
                library.autoSyncWatchFolder()
            }
        }
        guard progress === activeProgress else { return }
        pollTask?.cancel()
        pollTask = nil
        activeProgress = nil
        activeInbox = nil
        if let activity = scanActivity {
            ProcessInfo.processInfo.endActivity(activity)
            scanActivity = nil
        }
        let scan = liveScan
        liveScan = nil
        if let scan { fillIn(from: inbox, into: scan, redrawEvery: 0) }
        isScanning = false

        switch outcome {
        case .cancelled:
            Log.scan.info("Scan stopped")
            // What was read so far stays on screen; folders not read yet are marked as such.
            if let scan, result === scan { version += 1 }
        case .failed(let message):
            Log.scan.error("Scan failed: \(message, privacy: .public)")
            errorTitle = "Couldn't scan"
            errorText = message
            showingError = true
        case .finished(let finished):
            inventoryState = inventory
            if case .failed(let reason) = inventory {
                errorTitle = "Scan complete, inventory couldn’t be saved"
                errorText = reason + "\n\nYour scan is still available. Rescan to retry the inventory update."
                showingError = true
            }
            finished.duration = Date().timeIntervalSince(finished.started)
            finished.isComplete = true
            complete(finished)
        }
    }

    /// Puts a scan on screen: the tree (possibly still filling in), with the whole scan selected.
    private func install(_ newResult: ScanResult) {
        // Freeing a big tree takes a moment: let the old one go off the main thread.
        let previous = result
        result = newResult
        if let previous { DispatchQueue.global(qos: .utility).async { _ = previous } }
        if previous?.rootPath != newResult.rootPath { volume = nil }
        refreshVolumes()
        search.scanChanged()
        backStack.removeAll()
        forwardStack.removeAll()
        cameFrom = nil
        fileHighlightHandled()
        selection = newResult.root
        comparisonBases = nil
        changes = nil
        lastRedraw = Date()
        needsRedraw = false
        revealToken += 1
        version += 1
    }

    /// The scan is read in full (everything on this Mac): record it, go back to where the user was
    /// on a rescan, and read any folders only in the cloud.
    private func complete(_ scan: ScanResult) {
        let root = scan.root
        let seconds = scan.duration
        Log.scan.info("Scan finished: \(root.fileCount) files, \(root.folderCount) folders, \(scan.unreadableFolders) unreadable, \(scan.cloudOnlyFolders) only in the cloud, \(seconds, format: .fixed(precision: 1)) s")
        guard result === scan else { return }

        if let keep = placeToKeep, selection === root, let node = root.descendant(atPath: keep) {
            selection = node
            revealToken += 1
        }
        placeToKeep = nil
        version += 1

        HistoryStore.append(historyEntry(for: scan))
        history = HistoryStore.entries(for: scan.rootPath)
        recentScans = HistoryStore.recent()
        NotificationCenter.default.post(name: HistoryStore.didChange, object: self)
        refreshVolumes()

        if Prefs.cloudFolderMode == .read && scan.cloudOnlyFolders > 0 {
            if cloudProgress != nil {
                readCloudWhenStopped = true      // see `cloudFinished`
            } else if !readCloudFolders() {      // records the snapshot when it's done
                recordSnapshot(of: scan)
            }
        } else {
            recordSnapshot(of: scan)
        }
    }

    private func historyEntry(for scan: ScanResult) -> HistoryEntry {
        HistoryEntry(path: scan.rootPath, date: scan.started, size: scan.root.size,
                     allocated: scan.root.allocated, files: scan.root.fileCount)
    }

    // MARK: - Folders only in the cloud

    /// Reads the scan's folders that are only in the cloud, fetching them from the internet, in
    /// the background. They fill in on screen as they arrive; `stopReadingCloud` stops.
    /// False if there was nothing to read, or it can't start now.
    @discardableResult
    func readCloudFolders() -> Bool {
        guard let scan = result, scan.isComplete, !isScanning, cloudProgress == nil, !trashBusy else { return false }
        let folders = scan.cloudFolders
        guard !folders.isEmpty else { return false }
        let progress = ScanProgress()
        let inbox = ScanInbox()
        cloudProgress = progress
        cloudInbox = inbox
        cloudScan = scan
        cloud.progress = CloudReadStatus.Progress(total: folders.count)
        isReadingCloud = true
        cloudActivity = ProcessInfo.processInfo.beginActivity(options: .userInitiated,
                                                               reason: "Reading folders from the cloud")
        Log.scan.info("Reading \(folders.count) folders from the cloud")
        let rootDevice = scan.rootDevice
        let links = scan.links
        let topCount = scan.topCount
        let now = scan.scanTime
        let store = library.store
        let path = scan.rootPath
        let saved: String? = if case .saved(let query, _) = inventoryState { query.source } else { nil }

        cloudPoll?.cancel()
        cloudPoll = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, self.cloudProgress === progress else { return }
                let snapshot = progress.read()
                let next = CloudReadStatus.Progress(total: max(snapshot.branchesTotal, folders.count),
                                                    done: snapshot.branchesDone, reading: snapshot.reading)
                if self.cloud.progress != next { self.cloud.progress = next }
                self.fillIn(from: inbox, into: scan, redrawEvery: 1)
            }
        }

        DiskThreads.start(qos: .utility) { [weak self] in
            // Read only what the user requested from the provider. The initial
            // local inventory remains available if this optional read stops.
            let stage = saved.map { id in
                Result { try CloudFiles.withoutFetching {
                    try LibraryCapture(store: store, path: path, name: "", supplementing: id)
                } }
            }
            progress.library = try? stage?.get().sink
            ScanEngine.readCloudFolders(folders, rootDevice: rootDevice, links: links, topCount: topCount,
                                        now: now, progress: progress, deliver: { inbox.add($0) })
            progress.library = nil
            let update = stage.map { stage in
                Result { try CloudFiles.withoutFetching { try stage.get().finish(progress) } }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if case .success = update {
                        self.library.refresh()
                        NotificationCenter.default.post(name: LibraryModel.didChange, object: self.library)
                    } else if case .failure(let error) = update, self.cloudProgress === progress, !progress.isCancelled {
                        self.library.error = "Couldn’t save the additional cloud listings. " + error.localizedDescription
                    }
                    self.cloudFinished(progress: progress, inbox: inbox, scan: scan)
                }
            }
        }
        return true
    }

    /// Stops reading cloud folders. What arrived so far stays; the rest stay marked as in the cloud.
    /// Doesn't wait for the threads reading: one waiting on the internet can take minutes to
    /// notice, and Move to Trash and Find wait until the tree stops changing.
    func stopReadingCloud() {
        guard let progress = cloudProgress, let inbox = cloudInbox, let scan = cloudScan else { return }
        progress.cancel()
        cloudFinished(progress: progress, inbox: inbox, scan: scan)
    }

    private func cloudFinished(progress: ScanProgress, inbox: ScanInbox, scan: ScanResult) {
        guard progress === cloudProgress else {
            // A read let go of when it was stopped: what its threads finished since is dropped, so
            // the hard links it counted first must count when those folders are read again.
            scan.links.forget(inbox.takeAll().flatMap(\.stats.firstSightings))
            return
        }
        cloudInbox = nil
        cloudScan = nil
        cloudPoll?.cancel()
        cloudPoll = nil
        cloudProgress = nil
        if let activity = cloudActivity {
            ProcessInfo.processInfo.endActivity(activity)
            cloudActivity = nil
        }
        if progress.isCancelled {
            _ = scan.fillIn(inbox.takeAll())
            scan.putBackUnread()
            needsRedraw = true
        }
        fillIn(from: inbox, into: scan, redrawEvery: 0)
        isReadingCloud = false
        Log.scan.info("Cloud folders read; \(scan.cloudOnlyFolders) left unread")
        guard result === scan else {
            // A newer scan finished while this read was stopping: its turn now.
            if readCloudWhenStopped, let current = result {
                readCloudWhenStopped = false
                if !readCloudFolders() { recordSnapshot(of: current) }
            }
            return
        }
        version += 1
        HistoryStore.update(historyEntry(for: scan))
        history = HistoryStore.entries(for: scan.rootPath)
        recentScans = HistoryStore.recent()
        NotificationCenter.default.post(name: HistoryStore.didChange, object: self)
        refreshVolumes()
        recordSnapshot(of: scan)
    }

    // MARK: - Changes since an earlier scan

    /// Saves the sizes of the scan's biggest folders, then compares the scan with the earlier ones.
    /// The snapshot is taken here (the tree belongs to the main thread); the file is read and
    /// written in the background.
    private func recordSnapshot(of scan: ScanResult) {
        let snapshot = FolderSnapshot(root: scan.root, path: scan.rootPath, date: scan.started)
        comparisonBases = nil
        changes = nil
        snapshotTask?.cancel()
        snapshotTask = Task { @MainActor [weak self] in
            let bases = await DiskThreads.value(qos: .utility) {
                SnapshotStore.standard.record(snapshot)
            }
            guard let self, self.result === scan else { return }
            self.comparisonBases = bases
            self.comparisonIndex = 0   // compares (didSet)
        }
    }

    /// Compares the current tree with the chosen earlier scan. Cheap: it only looks at the folders
    /// that scan recorded. Called after every change to the tree, so moving things to the Trash
    /// shows up here too.
    private func refreshChanges() {
        guard let scan = result, let bases = comparisonBases, bases.indices.contains(comparisonIndex) else {
            changes = nil
            return
        }
        let base = bases[comparisonIndex]
        let now = FolderSnapshot(root: scan.root, path: scan.rootPath, date: scan.started, opening: base)
        changes = FolderComparison(base: base, current: now)
    }

    /// Roughly how much a scan of `path` will find: what the last scan of it found, or for a
    /// whole disk, the space in use on it.
    nonisolated static func expectedSize(of path: String) -> Int64? {
        if let last = HistoryStore.entries(for: path).last, last.allocated > 0 { return last.allocated }
        let components = (path as NSString).pathComponents
        let isDisk = path == "/" || path == "/System/Volumes/Data"
            || (components.count == 3 && components[1] == "Volumes")
        if isDisk, let volume = volumeInfo(at: path), volume.total > volume.available {
            return volume.total - volume.available
        }
        return nil
    }

    /// The folder to scan for a path the user picked, and the name to show for it.
    /// Symbolic links are followed, and a dropped file scans the folder it is in.
    /// Since macOS 10.15 the startup disk is two volumes and "/" shows the data volume through
    /// firmlinks; scanning the data volume counts every user byte exactly once.
    nonisolated static func resolve(_ requested: String) -> (path: String, displayName: String) {
        var path = canonicalPath(requested)
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue {
            path = (path as NSString).deletingLastPathComponent
        }
        let dataVolume = "/System/Volumes/Data"
        if path == "/" || path == dataVolume {
            var dataIsDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: dataVolume, isDirectory: &dataIsDirectory), dataIsDirectory.boolValue {
                return (dataVolume, FileManager.default.displayName(atPath: "/"))
            }
            return ("/", FileManager.default.displayName(atPath: "/"))
        }
        return (path, FileManager.default.displayName(atPath: path))
    }

    nonisolated private static func canonicalPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    // MARK: - Navigation

    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }
    var canGoUp: Bool { selection?.parent != nil }

    /// Shows a folder and remembers where the user came from, for Back.
    /// `reveal` also expands the folder tree down to it. `file` (a path in that folder) is selected
    /// in Details once it lists the folder.
    func navigate(to node: Node, reveal: Bool = true, highlightingFile file: String? = nil) {
        guard belongsToCurrentScan(node) else { return }
        if fileToHighlight != file { fileToHighlight = file }
        if let current = selection, current !== node {
            cameFrom = current
            backStack.append(current)
            if backStack.count > Self.historyLimit {
                backStack.removeFirst(backStack.count - Self.historyLimit)
            }
            forwardStack.removeAll()
        }
        selection = node
        if reveal { revealToken += 1 }
    }

    func goBack() {
        guard let target = backStack.popLast() else { return }
        fileHighlightHandled()
        cameFrom = selection
        if let current = selection { forwardStack.append(current) }
        selection = target
        revealToken += 1
    }

    func goForward() {
        guard let target = forwardStack.popLast() else { return }
        fileHighlightHandled()
        cameFrom = selection
        if let current = selection { backStack.append(current) }
        selection = target
        revealToken += 1
    }

    /// Details calls this once it has selected (or given up on) `fileToHighlight`.
    func fileHighlightHandled() {
        if fileToHighlight != nil { fileToHighlight = nil }
    }

    /// Goes to the folder that contains the current one.
    func goUp() {
        guard let parent = selection?.parent else { return }
        navigate(to: parent)
    }

    func goToTop() {
        guard let root = result?.root else { return }
        navigate(to: root)
    }

    /// Lets the back and forward buttons on a mouse move through the folder history, in this
    /// model's window only.
    private func installMouseNavigation() {
        guard mouseMonitor == nil else { return }
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .otherMouseUp) { [weak self] event in
            let handled: Bool = MainActor.assumeIsolated {
                let button = event.buttonNumber
                guard button == 3 || button == 4, let self, event.window === self.window,
                      self.workspace == .scanner, self.result != nil, !self.isScanning else { return false }
                if button == 3 { self.goBack() } else { self.goForward() }
                return true
            }
            return handled ? nil : event
        }
    }

    private func belongsToCurrentScan(_ node: Node) -> Bool {
        guard let root = result?.root else { return false }
        return node === root || node.isInside(root)
    }

    // MARK: - Trash, and deleting

    /// Moving things to the Trash, deleting them and putting them back (`what`) wait until the
    /// tree stops changing.
    private func explainWaitForScan(_ what: String) {
        errorTitle = "Wait for the scan to finish"
        errorText = isReadingCloud
            ? "DiskLens is still reading folders from the cloud. \(what) works once it's done, or stop reading them in the summary above the folder tree."
            : isReadingBack
            ? "DiskLens is still reading folders that were put back or only partly deleted. \(what) works in a moment."
            : "DiskLens is still reading folders. \(what) works once the scan is done."
        showingError = true
    }

    private func explainWaitForScan(deleting: Bool) {
        explainWaitForScan(deleting ? "Deleting things" : "Moving things to the Trash")
    }

    /// Something to move to the Trash or delete: a folder of the scan, or a file in one of its folders.
    enum TrashItem {
        case folder(Node)
        /// `uncountedLink` is set for a hard link whose space the scan counted through another link.
        case file(path: String, size: Int64, allocated: Int64, modified: Int64, uncountedLink: FileKey?)

        var path: String {
            switch self {
            case .folder(let node): return node.path
            case .file(let path, _, _, _, _): return path
            }
        }

        var name: String { (path as NSString).lastPathComponent }

        /// The order the scan takes them out in: hard links whose space is counted through another
        /// link first, then folders, then files. Each then finds the scan as the ones before it left
        /// it: a link counted from now on because another went (see `ScanResult.removeFile`) is
        /// never one that is going too.
        fileprivate var order: Int {
            switch self {
            case .file(_, _, _, _, let uncountedLink?): _ = uncountedLink; return 0
            case .folder: return 1
            case .file: return 2
            }
        }
    }

    /// How moving or deleting one item went: why not, if it didn't; where it is in the Trash; and
    /// for a folder that couldn't be deleted in full, what's left of it. `onTheWay`: the folders
    /// between the top of the scan and the item in the Trash (see `foldersOnTheWay`).
    private struct Outcome: Sendable {
        var error: (any Error)?
        var moved: FileActions.TrashedItem?
        var left: FileFacts?
        var onTheWay: [String: FileFacts] = [:]
    }

    /// The folders between the top of a scan of `scanRoot` and `path`, where something went in
    /// the Trash, by their paths in the scan: a Trash folder the scan doesn't have yet is read
    /// with them (see `ScanResult.arrival`). Reads the disk.
    nonisolated private static func foldersOnTheWay(to path: String, scanRoot: String) -> [String: FileFacts] {
        guard let inScan = ScanResult.path(path, inScanOf: scanRoot) else { return [:] }
        var facts: [String: FileFacts] = [:]
        var folder = (inScan as NSString).deletingLastPathComponent
        while folder.count > scanRoot.count {
            var st = stat()
            if lstat(folder, &st) == 0 { facts[folder] = FileFacts(st) }
            folder = (folder as NSString).deletingLastPathComponent
        }
        return facts
    }

    /// Asking about, moving, deleting or putting back things: a second request waits (beeps) meanwhile.
    private var preparingRemoval = false
    private var trashBusy: Bool { preparingRemoval || busyText != nil || isReadingBack }

    /// Moves a folder to the Trash (see `remove`).
    func trash(node: Node) {
        trash([.folder(node)])
    }

    /// Moves a file to the Trash (see `remove`).
    func trashFile(path: String, size: Int64, allocated: Int64, modified: Int64, uncountedLink: FileKey? = nil) {
        trash([.file(path: path, size: size, allocated: allocated, modified: modified, uncountedLink: uncountedLink)])
    }

    /// Moves `requested` to the Trash, asking first (see `remove`).
    func trash(_ requested: [TrashItem]) {
        remove(requested, deleting: false)
    }

    /// Deletes `requested` at once, without the Trash, asking first (see `remove`).
    func delete(_ requested: [TrashItem]) {
        remove(requested, deleting: true)
    }

    /// Moves everything in `folder` to the Trash but not the folder itself: for the folders macOS
    /// keeps, like ~/Library/Caches, which can't go. `advice` is said when asking.
    func trashContents(of folder: Node, advice: String? = nil) {
        removeContents(of: folder, deleting: false, naming: nil, advice: advice)
    }

    /// Deletes everything in `folder` at once: for a Trash, to empty it. `naming`: how the question
    /// names the folder ("the Trash on “Backup”").
    func deleteContents(of folder: Node, naming: String? = nil, advice: String? = nil) {
        removeContents(of: folder, deleting: true, naming: naming, advice: advice)
    }

    private func removeContents(of folder: Node, deleting: Bool, naming: String?, advice: String?) {
        guard !isReadingTree else { return explainWaitForScan(deleting: deleting) }
        guard !trashBusy, folder.kind == .directory, let scan = result, belongsToCurrentScan(folder) else {
            NSSound.beep()
            return
        }
        let path = folder.path
        let uncounted = folder.uncountedLinks
        preparingRemoval = true
        Task { @MainActor in
            // The tree has the folder's own files only as totals: they are listed from the disk.
            let files = await DiskThreads.value { FolderReader.files(in: path, uncounted: uncounted) ?? [] }
            preparingRemoval = false
            guard result === scan, belongsToCurrentScan(folder) else { return }
            let folders = folder.children.filter { $0.kind == .directory }.map(TrashItem.folder)
            let items = folders + files.map { file in
                TrashItem.file(path: (path as NSString).appendingPathComponent(file.name), size: file.facts.size,
                               allocated: file.facts.allocated, modified: file.facts.modified,
                               uncountedLink: file.counted ? nil : file.facts.key)
            }
            guard !items.isEmpty else {
                NSSound.beep()
                return
            }
            remove(items, deleting: deleting, contentsOf: folder, naming: naming ?? "“\(folder.name)”", advice: advice)
        }
    }

    /// Moves `requested` to the Trash, or deletes them at once (`deleting`), after asking once, and
    /// takes them out of the scan, including the File Types and Ages totals. Those come from each
    /// folder's files, which are read again while the user answers (the scan keeps only folder
    /// totals), using the scan's rules.
    ///
    /// What DiskLens won't touch (see `FileActions.refusal(for:)`) and what macOS won't let go
    /// (`FileActions.refusalOnDisk`) is found out first, before anything is counted, and stays;
    /// what can't go after all is said at the end. Things moved to the Trash can be put back with
    /// Undo. A folder that could only partly be deleted is read again, so the scan shows what's
    /// left. `contentsOf`: everything in that folder, named `naming` in the question.
    private func remove(_ requested: [TrashItem], deleting: Bool, contentsOf container: Node? = nil,
                        naming: String? = nil, advice: String? = nil) {
        guard !isReadingTree else { return explainWaitForScan(deleting: deleting) }
        guard !trashBusy, let scan = result else {
            NSSound.beep()
            return
        }
        guard !scan.isRemote else {
            errorTitle = "Read-only remote scan"
            errorText = "Scans streamed from a paired peer are strictly read-only and cannot move or delete files."
            showingError = true
            return
        }
        // Only the scan's own folders, and nothing twice: what is inside a folder goes with it.
        let items = Self.outermost(requested.filter { item in
            guard case .folder(let node) = item else { return true }
            return node.kind == .directory && node.parent != nil && !node.pending && !node.otherVolume
                && belongsToCurrentScan(node)
        })
        guard !items.isEmpty else {
            NSSound.beep()
            return
        }
        preparingRemoval = true
        Task { @MainActor in
            // Asking the disk about each item (what macOS allows, hard links) happens off the main thread.
            let paths = items.map(\.path)
            let linkChecks = items.map { item -> Bool in
                if case .file(_, _, _, _, nil) = item { return true }
                return false
            }
            let checks = await DiskThreads.value {
                zip(paths, linkChecks).map { FileActions.check($0, findLink: $1) }
            }
            guard result === scan else {
                preparingRemoval = false
                return
            }
            var movable: [(item: TrashItem, check: FileActions.TrashCheck)] = []
            var refused: [(name: String, reason: String)] = []
            for (item, check) in zip(items, checks) {
                if let reason = check.refusal {
                    refused.append((item.name, reason))
                } else {
                    movable.append((item, check))
                }
            }
            guard !movable.isEmpty else {
                preparingRemoval = false
                FileActions.explainRefusal(refused, deleting: deleting)
                return
            }
            movable = movable.enumerated()
                .sorted { ($0.element.item.order, $0.offset) < ($1.element.item.order, $1.offset) }
                .map(\.element)

            // The folders' files are counted while the user reads the question.
            let now = scan.scanTime
            let tallies = movable.map { entry -> [TallyFolder] in
                guard case .folder(let node) = entry.item else { return [] }
                return FileTally.folders(in: node, path: node.path)
            }
            let reading = ScanProgress()
            let counting = Task {
                await DiskThreads.value {
                    tallies.map { $0.isEmpty ? CountedFiles() : CountedFiles.read($0, now: now, progress: reading) }
                }
            }

            var freed: Int64 = 0
            var freesNothing = true
            for entry in movable {
                switch entry.item {
                case .folder(let node):
                    freed += node.allocated
                    freesNothing = false
                case .file(let path, _, let allocated, _, let uncountedLink):
                    let folder = scan.root.descendant(atPath: (path as NSString).deletingLastPathComponent)
                    let elsewhere = uncountedLink != nil
                        || entry.check.link.flatMap { scan.folderHoldingLink(to: $0, near: folder) } != nil
                    if !elsewhere {
                        freed += allocated
                        freesNothing = false
                    }
                }
            }
            let drives = movable.map { FileActions.externalDrive(of: $0.item.path) }
            var question = FileActions.RemovalQuestion(
                deleting: deleting, names: movable.map(\.item.name), container: container.map { naming ?? "“\($0.name)”" },
                sizeText: SizeFormat.bytes(freed), freesNothing: freesNothing, left: refused.count,
                cloud: movable.compactMap(\.check.cloud),
                drive: drives.allSatisfy { $0 == drives.first } ? drives.first ?? nil : nil, advice: advice)
            preparingRemoval = false
            var answer = FileActions.ask(question)
            if answer == .deleteInstead {
                // "Delete Immediately…" from the Trash's question: asked again, in a deleting one.
                question.deleting = true
                answer = FileActions.ask(question)
            }
            guard answer == .go else {
                reading.cancel()
                return
            }
            let deleteNow = question.deleting

            let what = container.map { "everything in \(naming ?? "“\($0.name)”")" }
                ?? (movable.count == 1 ? "“\(movable[0].item.name)”" : SizeFormat.count(movable.count, "item"))
            busyText = deleteNow ? "Deleting \(what)…" : "Moving \(what) to the Trash…"
            let counted = await Self.counted(counting, progress: reading, folders: movable.count)
            let movePaths = movable.map(\.item.path)
            let scanRoot = scan.rootPath
            let outcomes: [Outcome] = await DiskThreads.value {
                movePaths.map { path in
                    guard deleteNow else {
                        switch FileActions.moveToTrash(path) {
                        case .success(let moved):
                            return Outcome(moved: moved,
                                           onTheWay: moved.map { Self.foldersOnTheWay(to: $0.trashed, scanRoot: scanRoot) } ?? [:])
                        case .failure(let error): return Outcome(error: error)
                        }
                    }
                    guard let error = FileActions.deleteImmediately(path) else { return Outcome() }
                    var st = stat()
                    return Outcome(error: error, left: lstat(path, &st) == 0 ? FileFacts(st) : nil)
                }
            }
            busyText = nil

            var failed: [(name: String, error: any Error)] = []
            for (entry, outcome) in zip(movable, outcomes) {
                if let error = outcome.error { failed.append((entry.item.name, error)) }
            }
            defer { FileActions.explainFailures(failed, doing: deleteNow ? "deleted" : "moved to the Trash") }
            // A rescan may have replaced the tree meanwhile: it no longer has them, or soon won't.
            guard result === scan else { return }
            let topFiles = Set(scan.topFiles.map(\.path))
            var kept: [(file: LinkedFile, folder: Node)] = []
            var partlyGone: [(parent: Node, path: String, facts: FileFacts)] = []
            // Folders of a Trash the scan doesn't have yet (a drive's first Trash, say): read below.
            var trashFolders: [(parent: Node, path: String, facts: FileFacts)] = []
            func readTrashFolder(_ arrival: ScanResult.Arrival, _ outcome: Outcome) {
                guard case .below(let parent, let path) = arrival, let facts = outcome.onTheWay[path],
                      !trashFolders.contains(where: { $0.path == path }) else { return }
                trashFolders.append((parent, path, facts))
            }
            for (index, entry) in movable.enumerated() {
                let outcome = outcomes[index]
                let done = deleteNow ? "Deleted" : "Moved to Trash:"
                // What went to the Trash is still on the disk: a scan that holds that Trash keeps it,
                // there (see `ScanResult.arrival`).
                let arrival = outcome.moved.map { scan.arrival(at: $0.trashed) } ?? .outside
                let place = outcome.moved.flatMap { scan.pathInScan($0.trashed) }
                switch entry.item {
                case .folder(let node):
                    // A folder that couldn't be deleted in full is taken out and read again (below).
                    guard outcome.error == nil || outcome.left?.isDirectory == true else { continue }
                    if outcome.error == nil {
                        Log.files.info("\(done, privacy: .public) folder \(entry.item.path, privacy: .public)")
                    }
                    guard let parent = node.parent, belongsToCurrentScan(node) else { continue }
                    leave(node)
                    if case .into(let trash) = arrival, let place, trash !== node, !trash.isInside(node),
                       !trash.children.contains(where: { $0 !== node && $0.name == (place as NSString).lastPathComponent }) {
                        scan.moveFolder(node, from: entry.item.path, to: place, into: trash)
                        continue
                    }
                    kept += scan.removeFolder(node, path: entry.item.path, files: counted[index])
                    if let left = outcome.left { partlyGone.append((parent, entry.item.path, left)) }
                    readTrashFolder(arrival, outcome)
                case .file(let path, let size, let allocated, let modified, let uncountedLink):
                    guard outcome.error == nil else { continue }
                    Log.files.info("\(done, privacy: .public) file \(path, privacy: .public)")
                    let folder = scan.root.descendant(atPath: (path as NSString).deletingLastPathComponent)
                    if case .into(let trash) = arrival, let place, let folder {
                        scan.moveFile(from: path, in: folder, to: place, into: trash, size: size, allocated: allocated,
                                      modified: modified, uncountedLink: uncountedLink)
                        filesGone(from: folder)
                        continue
                    }
                    trashedFile(path, scan: scan, folder: folder, size: size, allocated: allocated, modified: modified,
                                uncountedLink: uncountedLink, link: entry.check.link)
                    readTrashFolder(arrival, outcome)
                }
            }
            showInTopFiles(kept.filter { topFiles.contains($0.file.path) }, of: scan)
            let trashed = outcomes.compactMap(\.moved)
            if !trashed.isEmpty { registerUndo(trashed) }
            let toRead = partlyGone + trashFolders.filter { belongsToCurrentScan($0.parent) }
            if !toRead.isEmpty { readBack(folders: toRead, files: [], into: scan) }
            refreshChanges()
            refreshVolumes()
            version += 1
        }
    }

    // MARK: - Undo

    /// Lets Edit ▸ Undo (⌘Z) put `items` back from the Trash.
    private func registerUndo(_ items: [FileActions.TrashedItem]) {
        guard let undoManager = window?.undoManager else { return }
        undoManager.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated { model.putBack(items) }
        }
        undoManager.setActionName("Move to Trash")
    }

    /// Undo for a move to the Trash: moves the items back where they were, and back in the scan.
    /// What the scan has in its Trash moves back with everything in it; anything else is read
    /// again (folders as when they were first found).
    private func putBack(_ items: [FileActions.TrashedItem]) {
        guard !isReadingTree, !trashBusy else {
            // Not now: kept to try again. Registered once this undo is over, so it stays an undo
            // (registered during it, it would become a redo).
            if isReadingTree { explainWaitForScan("Undo") } else { NSSound.beep() }
            Task { @MainActor [weak self] in self?.registerUndo(items) }
            return
        }
        let names = items.map { ($0.original as NSString).lastPathComponent }
        busyText = items.count == 1 ? "Putting “\(names[0])” back…" : "Putting \(SizeFormat.count(items.count, "item")) back…"
        // The folders as the scan has them in its Trash, if it holds that. One whose own folder the
        // scan doesn't have leaves the scan, its files counted for that (see `ScanResult.removeFolder`):
        // listed now, counted once they're back.
        let scan = result
        let copies = items.map { $0.isFolder ? scan?.readFolder(at: $0.trashed, includingCloud: true) : nil }
        /// Where a folder the scan has in its Trash (`copy`) goes back to in the scan: its own folder,
        /// if the scan has that, with nothing of its name in it.
        func placeBack(of item: FileActions.TrashedItem, copy: Node, in scan: ScanResult) -> Node? {
            guard let home = scan.readFolder(at: (item.original as NSString).deletingLastPathComponent),
                  home !== copy, !home.isInside(copy),
                  !home.children.contains(where: { $0.name == (item.original as NSString).lastPathComponent })
            else { return nil }
            return home
        }
        let tallies: [[TallyFolder]] = zip(items, copies).map { item, copy in
            guard let copy, let scan, placeBack(of: item, copy: copy, in: scan) == nil else { return [] }
            return FileTally.folders(in: copy, path: item.original)
        }
        let now = scan?.scanTime ?? 0
        Task { @MainActor in
            let outcomes: [(outcome: Outcome, files: CountedFiles)] = await DiskThreads.value {
                zip(items, tallies).map { move, folders in
                    if let error = FileActions.putBack(move) {
                        return (outcome: Outcome(error: error), files: CountedFiles())
                    }
                    var st = stat()
                    let facts = lstat(move.original, &st) == 0 ? FileFacts(st) : nil
                    let files = folders.isEmpty ? CountedFiles()
                        : CountedFiles.read(folders, now: now, progress: ScanProgress())
                    return (outcome: Outcome(left: facts), files: files)
                }
            }
            busyText = nil
            var failed: [(name: String, error: any Error)] = []
            var folders: [(parent: Node, path: String, facts: FileFacts)] = []
            var files: [(folder: Node, path: String, facts: FileFacts)] = []
            var changed = false
            for (index, item) in items.enumerated() {
                let (outcome, counted) = outcomes[index]
                if let error = outcome.error {
                    failed.append((names[index], error))
                    continue
                }
                Log.files.info("Put back from Trash: \(item.original, privacy: .public)")
                // Into the scan on screen, if it holds the folder the item is back in; out of its
                // Trash, if it holds that.
                guard let scan, result === scan, let facts = outcome.left else { continue }
                let home = scan.readFolder(at: (item.original as NSString).deletingLastPathComponent)
                let original = scan.pathInScan(item.original) ?? item.original
                if item.isFolder {
                    if let copy = copies[index], copy.isInside(scan.root) {
                        if let home = placeBack(of: item, copy: copy, in: scan) {
                            scan.moveFolder(copy, from: copy.path, to: original, into: home)
                        } else {
                            leave(copy)
                            scan.removeFolder(copy, path: copy.path, files: counted)
                        }
                        changed = true
                    } else if let home, !home.children.contains(where: { $0.name == names[index] }) {
                        folders.append((home, original, facts))
                    }
                } else if let trash = scan.readFolder(at: (item.trashed as NSString).deletingLastPathComponent),
                          let trashed = scan.pathInScan(item.trashed) {
                    let uncounted = scan.uncountedLink(facts, in: trash)
                    if let home {
                        scan.moveFile(from: trashed, in: trash, to: original, into: home, size: facts.size,
                                      allocated: facts.allocated, modified: facts.modified, uncountedLink: uncounted)
                        filesGone(from: trash)
                    } else {
                        trashedFile(trashed, scan: scan, folder: trash, size: facts.size, allocated: facts.allocated,
                                    modified: facts.modified, uncountedLink: uncounted,
                                    link: uncounted == nil && facts.links > 1 ? facts.key : nil)
                    }
                    changed = true
                } else if let home {
                    files.append((home, original, facts))
                }
            }
            if let scan = result, !folders.isEmpty || !files.isEmpty {
                readBack(folders: folders, files: files, into: scan)
            } else if changed {
                refreshChanges()
                version += 1
            }
            refreshVolumes()
            FileActions.explainFailures(failed, doing: "put back")
        }
    }

    /// Puts things back into the scan: files at once, folders as placeholders read in the
    /// background, as cloud folders are, filling in when they're read. For Undo, and for what's
    /// left of folders that couldn't be deleted in full.
    private func readBack(folders: [(parent: Node, path: String, facts: FileFacts)],
                          files: [(folder: Node, path: String, facts: FileFacts)], into scan: ScanResult) {
        for file in files { scan.addFile(file.path, in: file.folder, facts: file.facts) }
        let placeholders = folders.map {
            scan.addFolder(named: ($0.path as NSString).lastPathComponent, path: $0.path, in: $0.parent, facts: $0.facts)
        }
        refreshChanges()
        version += 1
        guard !placeholders.isEmpty else { return }
        isReadingBack = true
        let progress = ScanProgress()
        let inbox = ScanInbox()
        let rootDevice = scan.rootDevice
        let links = scan.links
        let topCount = scan.topCount
        let now = scan.scanTime
        Task { @MainActor [weak self] in
            await DiskThreads.value {
                ScanEngine.readAgain(placeholders, rootDevice: rootDevice, links: links, topCount: topCount,
                                     now: now, progress: progress, deliver: { inbox.add($0) })
            }
            scan.fillIn(inbox.takeAll())
            guard let self else { return }
            self.isReadingBack = false
            guard self.result === scan else { return }
            self.refreshChanges()
            self.refreshVolumes()
            self.version += 1
        }
    }

    /// The items not inside another of them, each once (a folder takes what is in it along).
    private static func outermost(_ items: [TrashItem]) -> [TrashItem] {
        var folders = Set<String>()
        for case .folder(let node) in items { folders.insert(node.path) }
        var seen = Set<String>()
        return items.filter { item in
            guard seen.insert(item.path).inserted else { return false }
            var above = (item.path as NSString).deletingLastPathComponent
            while above.count > 1 {
                if folders.contains(above) { return false }
                above = (above as NSString).deletingLastPathComponent
            }
            return true
        }
    }

    /// A folder going to the Trash: nothing may point at it, or at anything in it, any more.
    private func leave(_ node: Node) {
        if let current = selection, current === node || current.isInside(node), let parent = node.parent {
            selection = parent
        }
        backStack.removeAll { $0 === node || $0.isInside(node) }
        forwardStack.removeAll { $0 === node || $0.isInside(node) }
        if let previous = cameFrom, previous === node || previous.isInside(node) {
            cameFrom = nil
        }
    }

    /// How long counting a folder's files for the Trash may go without reading any, before it is
    /// given up: the disk has stopped answering (a network drive gone, say).
    static let countGivesUpAfter: TimeInterval = 20

    /// The files `counting` counts for each of `folders` items, or none if the disk stops answering
    /// (see `countGivesUpAfter`). The folders are still moved to the Trash then, and their space
    /// taken out of the scan; only File Types and Ages keep their files, rather than the window
    /// waiting for good to move them.
    private static func counted(_ counting: Task<[CountedFiles], Never>, progress: ScanProgress,
                                folders: Int) async -> [CountedFiles] {
        let done = ScanProgress()      // its cancel flag says the count is done
        Task {
            _ = await counting.value
            done.cancel()
        }
        var files = -1
        var lastRead = Date()
        while !done.isCancelled {
            try? await Task.sleep(nanoseconds: 200_000_000)
            let now = progress.read().files
            if now != files {
                files = now
                lastRead = Date()
            } else if Date().timeIntervalSince(lastRead) > countGivesUpAfter {
                progress.cancel()
                Log.files.error("Counting the files of folders for the Trash stopped: the disk isn't answering. File Types and Ages keep them.")
                return Array(repeating: CountedFiles(), count: folders)
            }
        }
        return await counting.value
    }

    /// Takes a file moved to the Trash out of the scan (see `ScanResult.removeFile`), and out of
    /// everything that points at its "[Files]" entry once the folder has no files left.
    private func trashedFile(_ path: String, scan: ScanResult, folder: Node?, size: Int64, allocated: Int64,
                             modified: Int64, uncountedLink: FileKey?, link: FileKey?) {
        guard let folder else {
            scan.topFiles.removeAll { $0.path == path }
            return
        }
        let wasTopFile = scan.topFiles.contains { $0.path == path }
        let holder = scan.removeFile(path, in: folder, size: size, allocated: allocated, modified: modified,
                                     uncountedLink: uncountedLink, link: link)
        filesGone(from: folder)
        if wasTopFile, let holder, let link {
            let file = LinkedFile(path: path, key: link, size: size, allocated: allocated, modified: modified)
            showInTopFiles([(file, holder)], of: scan)
        }
    }

    /// A file left `folder`: once it has none left, its "[Files]" entry is gone, and nothing may
    /// point at that any more.
    private func filesGone(from folder: Node) {
        guard folder.ownFileCount == 0 else { return }
        if let current = selection, current.kind == .files, current.parent === folder {
            selection = folder
        }
        backStack.removeAll { $0.kind == .files && $0.parent === folder }
        forwardStack.removeAll { $0.kind == .files && $0.parent === folder }
    }

    /// Largest files moved to the Trash whose space is still taken through another hard link, now
    /// counted in `folder`: they stay in Top Files under that link's name, read from its folder in
    /// the background.
    private func showInTopFiles(_ kept: [(file: LinkedFile, folder: Node)], of scan: ScanResult) {
        let wanted = kept.map { (file: $0.file, folder: $0.folder.path) }
        guard !wanted.isEmpty else { return }
        Task { @MainActor [weak self] in
            let found = await DiskThreads.value {
                wanted.compactMap { item -> TopFile? in
                    guard let name = FolderReader.firstLink(to: item.file.key, in: item.folder) else { return nil }
                    return TopFile(path: (item.folder as NSString).appendingPathComponent(name), size: item.file.size,
                                   allocated: item.file.allocated, modified: item.file.modified)
                }
            }
            guard let self, self.result === scan, !found.isEmpty else { return }
            let shown = Set(scan.topFiles.map(\.path))
            scan.topFiles = (scan.topFiles + found.filter { !shown.contains($0.path) }).sorted { $0.allocated > $1.allocated }
            self.version += 1
        }
    }

    // MARK: - Volume

    struct VolumeInfo: Equatable, Sendable {
        let total: Int64
        /// Free space as Finder counts it: really free, plus what macOS can free up on its own.
        let available: Int64
        /// Of `available`, what macOS frees up on its own when space runs low (purgeable): local
        /// Time Machine snapshots, iCloud files it can download again, caches. 0 when unknown.
        var purgeable: Int64 = 0

        /// Really free right now.
        var free: Int64 { available - purgeable }
    }

    /// Looks up `volume` and `startupVolume` again, in the background.
    /// One lookup at a time: with the disk busy, asking how much space is free can take seconds,
    /// and asking again meanwhile only piled up waiting threads. A lookup asked for meanwhile runs
    /// once this one is back.
    func refreshVolumes() {
        guard volumeTask == nil else {
            volumeAgain = true
            return
        }
        let path = result?.rootPath
        volumeTask = Task { @MainActor [weak self] in
            let (scanned, startup) = await DiskThreads.value(qos: .utility) {
                (path.flatMap { AppModel.volumeInfo(at: $0) }, AppModel.volumeInfo(at: "/"))
            }
            guard let self else { return }
            self.volumeTask = nil
            if self.result?.rootPath == path {
                if self.volume != scanned { self.volume = scanned }
                if self.startupVolume != startup { self.startupVolume = startup }
            }
            if self.volumeAgain {
                self.volumeAgain = false
                self.refreshVolumes()
            }
        }
    }

    /// Size and free space of the disk that holds `path`. Takes several milliseconds.
    nonisolated static func volumeInfo(at path: String) -> VolumeInfo? {
        let keys: Set<URLResourceKey> = [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
                                         .volumeAvailableCapacityKey]
        guard let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: keys),
              let total = values.volumeTotalCapacity else { return nil }
        // "For important usage" also counts space macOS can free up on its own (purgeable files), as
        // Finder does, but external drives report it as 0: there the plain free space is the right one.
        let important = values.volumeAvailableCapacityForImportantUsage ?? 0
        let free = Int64(values.volumeAvailableCapacity ?? 0)
        guard important > 0 else { return VolumeInfo(total: Int64(total), available: free) }
        return VolumeInfo(total: Int64(total), available: important, purgeable: max(0, important - free))
    }
}
