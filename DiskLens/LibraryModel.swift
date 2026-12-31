import AppKit
import SwiftUI

@MainActor
final class LibraryModel: ObservableObject {
    static let didChange = Notification.Name("DiskLens.LibraryModel.didChange")
    let store: LibraryStore
    @Published var snapshot = LibrarySnapshot()
    @Published var report = LibraryReport()
    @Published var compareReport = LibraryCompareReport()
    @Published var health: LibraryHealth?
    @Published var query = LibraryQuery(page: .overview) {
        didSet { if oldValue != query { loadRows() } }
    }
    @Published var sheet: Form?
    @Published var removing: LibrarySource?
    @Published var error: String?
    @Published var message = ""
    @Published var activity = ""
    @Published var detail = ""
    @Published var reading = false
    @Published var loading = true
    @Published private(set) var refreshing = false
    @Published var logical = false
    @Published var byDrive = false
    @Published var expanded = Set<String>()
    @Published var filter = ""
    @Published var searchRequested = 0
    // Watch Folder Auto-Sync (Phase 1)
    @Published var syncEnabled = Prefs.syncEnabledValue {
        didSet { UserDefaults.standard.set(syncEnabled, forKey: Prefs.syncEnabled) }
    }
    @Published var syncFolder = Prefs.syncFolderValue {
        didSet { UserDefaults.standard.set(syncFolder, forKey: Prefs.syncFolder) }
    }
    @Published var syncAutoExport = Prefs.syncAutoExportValue {
        didSet { UserDefaults.standard.set(syncAutoExport, forKey: Prefs.syncAutoExport) }
    }
    @Published var syncHasPassphrase = WatchSyncKeychain.load() != nil
    @Published var syncMessage = ""
    @Published var syncWarnings: [String] = []
    @Published var smartFilters: [SmartFilterPreset] = SmartFilterPreset.loadAll()
    private var didAutoSyncOnLaunch = false
    // Tailnet / LAN Peers (Phases 2 & 3)
    @Published var peerIdentity: PeerIdentity?
    @Published var tailscale = TailscaleStatusInfo(available: false, note: nil, peers: [])
    @Published var pairedPeers: [PairedPeerInfo] = []
    @Published var localShares: [PeerShareInfo] = []
    @Published var remoteSourcesByPeer: [String: [RemoteSourceInfo]] = [:]
    @Published var activePairCode: PeerPairCodeInfo?
    @Published var peerNote = ""
    let peerServer = PeerServerController()
    private var active: ScanProgress?
    private var searchStop: ScanProgress?
    private var searchTask: Task<Void, Never>?
    private var snapshotRevision = 0
    private var closed = false

    enum Form: Identifiable {
        case source(LibrarySource, Bool)
        case project(LibraryPart)
        case cloud(LibraryCloud.Accounts)
        case oauthClient(String)
        case connectS3
        case verify([LibrarySource])
        case detail(LibraryFile, LibrarySource)
        case export(LibrarySource)
        case unlock(URL)
        case maintenance
        case pairPeer(address: String, name: String)
        var id: String {
            switch self {
            case .source(let source, _): source.id
            case .project(let part): part.id
            case .cloud: "cloud"
            case .oauthClient(let p): "oauth-client-" + p
            case .connectS3: "connect-s3"
            case .verify: "verify"
            case .detail: "detail"
            case .export(let source): "export-" + source.id
            case .unlock(let url): "unlock-" + url.path
            case .maintenance: "maintenance"
            case .pairPeer(let address, _): "pair-" + address
            }
        }
    }

    init(store: LibraryStore = .standard) { self.store = store }

    var busy: Bool { !activity.isEmpty }
    var selection: LibrarySource? { snapshot.sources.first { $0.id == query.source } }
    func includes(_ id: String) -> Bool {
        query.source.isEmpty || id == query.source || snapshot.contained[query.source]?.contains(id) == true
    }
    var eligible: [LibrarySource] { snapshot.sources.filter { includes($0.id) && $0.online } }
    var parts: [LibraryPart] { snapshot.parts.filter { includes($0.source) } }

    func show(_ page: LibraryPage, source: String = "") {
        query = LibraryQuery(page: page, source: page == .overview ? "" : source)
        expanded.removeAll()
    }

    func close() {
        closed = true
        snapshotRevision += 1
        searchStop?.cancel()
        searchTask?.cancel()
        peerServer.stop()
        stop()
    }

    func refresh() {
        guard !closed else { return }
        refreshing = true
        snapshotRevision += 1
        let ticket = snapshotRevision
        Task { [store] in
            let result = await DiskThreads.value { Result { try CloudFiles.withoutFetching { try store.snapshot() } } }
            guard ticket == snapshotRevision else { return }
            refreshing = false
            loading = false
            switch result {
            case .success(let value):
                snapshot = value
                let validIDs = Set(value.sources.map(\.id))
                if query.page == .compare && query.compareSources.contains(where: { !validIDs.contains($0) }) {
                    var q = query
                    q.compareSources.removeAll { !validIDs.contains($0) }
                    q.offset = 0
                    query = q
                } else if !query.source.isEmpty && selection == nil {
                    show(.overview)
                } else {
                    loadRows()
                }
                autoSyncWatchFolderOnce()
            case .failure(let problem): error = problem.localizedDescription
            }
        }
    }

    private func loadRows() {
        searchStop?.cancel()
        searchTask?.cancel()
        reading = false
        report = LibraryReport()
        compareReport = LibraryCompareReport()
        if query.page == .compare {
            let stop = ScanProgress()
            let request = query
            searchStop = stop
            reading = true
            searchTask = Task { [store] in
                if !request.text.isEmpty { try? await Task.sleep(for: .milliseconds(200)) }
                guard !Task.isCancelled else { return }
                let result = await DiskThreads.value { Result { try store.compare(request, stop: stop) } }
                guard !Task.isCancelled else { return }
                reading = false
                switch result {
                case .success(let value): compareReport = value
                case .failure(let problem): error = problem.localizedDescription
                }
            }
            return
        }
        guard [.files, .duplicates, .protection].contains(query.page) else { return }
        let stop = ScanProgress()
        let request = query
        searchStop = stop
        reading = true
        searchTask = Task { [store] in
            if !request.text.isEmpty { try? await Task.sleep(for: .milliseconds(200)) }
            guard !Task.isCancelled else { return }
            let result = await DiskThreads.value { Result { try store.report(request, stop: stop) } }
            guard !Task.isCancelled else { return }
            reading = false
            switch result {
            case .success(let rows):
                if request.page == .files && request.offset > 0 && rows.rows.isEmpty && rows.matches > 0 {
                    var reset = query
                    reset.offset = 0
                    query = reset
                } else {
                    report = rows
                }
            case .failure(let problem): error = problem.localizedDescription
            }
        }
    }

    func tick() {
        guard let active else { return }
        let read = active.read()
        if active.isCancelled {
            detail = "Stopping…"
            return
        }
        if read.phase == .finishing {
            detail = "Updating the index…"
            return
        }
        detail = SizeFormat.count(read.files, "file") + " · " + SizeFormat.bytes(read.bytes)
        if let path = read.reading.first ?? (read.currentPath.isEmpty ? nil : read.currentPath) {
            detail += "    " + path
        }
    }
    func stop() { active?.cancel() }

    private func perform<T: Sendable>(
        _ title: String,
        changesIndex: Bool = true,
        action: @escaping @Sendable (LibraryStore, ScanProgress) throws -> T,
        done: @escaping (T) -> Void,
        onError: ((Error) -> Bool)? = nil
    ) {
        guard !closed, !busy else { return }
        let flag = ScanProgress()
        activity = title
        detail = ""
        message = ""
        active = flag
        Task { [store] in
            let result = await DiskThreads.value(qos: .utility) {
                Result { try CloudFiles.withoutFetching { try action(store, flag) } }
            }
            active = nil
            activity = ""
            // A stopped batch can still have saved individual sources or verification results.
            if changesIndex {
                NotificationCenter.default.post(name: Self.didChange, object: self)
            }
            guard !closed else { return }
            switch result {
            case .success(let value): done(value)
            case .failure(let problem):
                if let onError, onError(problem) { return }
                if problem is CancellationError {
                    message = "Stopped. Completed work is saved."
                } else {
                    error = problem.localizedDescription
                }
            }
            if changesIndex { refresh() }
        }
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add to Library"
        panel.message = "Choose folders or drives. Library saves names, paths, dates and sizes locally."
        guard panel.runModal() == .OK else { return }
        prepare(panel.urls.map(\.path))
    }

    func saveInventory(_ s: LibrarySource, passphrase: String? = nil) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = s.name.replacingOccurrences(of: "/", with: "-") + ".disklens"
        panel.message =
            (passphrase?.isEmpty == false)
            ? "Choose a new filename. This inventory will be AES-256-GCM encrypted with your passphrase."
            : "Choose a new filename. This inventory includes paths and checksums. Keep it private."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        perform("Exporting inventory", changesIndex: false) { store, flag in
            try store.export(s, to: url, passphrase: passphrase, progress: flag)
        } done: { [self] in
            message =
                (passphrase?.isEmpty == false)
                ? "Saved encrypted \(url.lastPathComponent)"
                : "Saved " + url.lastPathComponent
        }
    }

    func importInventory(url providedURL: URL? = nil, passphrase: String? = nil) {
        let url: URL
        if let providedURL {
            url = providedURL
        } else {
            let panel = NSOpenPanel()
            panel.message = "Choose a trusted .disklens inventory. Imported locations remain offline."
            panel.prompt = "Import Inventory"
            guard panel.runModal() == .OK, let chosen = panel.url else { return }
            url = chosen
        }
        perform("Importing inventory") { store, flag in
            try store.importIndex(url, passphrase: passphrase, progress: flag)
        } done: { [self] in
            show(.footprint)
            message = "Imported an offline inventory."
        }
    }

    func exportCompareCSV() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "DiskLens compare.csv"
        panel.message = "Export the full comparison matching the current filter."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let request = query
        perform("Writing comparison CSV", changesIndex: false) { store, flag in
            try store.exportCompareCSV(request, to: url, progress: flag)
        } done: { [self] count in
            message = "Saved \(SizeFormat.count(count,"row")) to \(url.lastPathComponent)"
        }
    }

    func checkHealth() {
        perform("Checking catalogue integrity", changesIndex: false) { store, _ in
            try store.checkHealth()
        } done: { [self] result in
            health = result
            sheet = .maintenance
        }
    }

    func compact() {
        perform("Compacting catalogue", changesIndex: false) { store, _ in
            let saved = try store.compact()
            return (saved.before, saved.after, try store.checkHealth())
        } done: { [self] before, after, result in
            health = result
            let delta = max(0, before - after)
            message = "Compacted catalogue (\(SizeFormat.bytes(before)) → \(SizeFormat.bytes(after)), reclaimed \(SizeFormat.bytes(delta)))."
        }
    }

    // MARK: - Watch Folder Auto-Sync & Tailnet Peers

    func chooseSyncFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose Sync Folder"
        panel.message = "Choose a folder synced by Syncthing, iCloud Drive, Tailscale Drive, or SMB."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        syncFolder = url.path
        syncEnabled = true
        syncWatchFolder()
    }

    func syncWatchFolder(passphrase: String? = nil) {
        let folderPath = syncFolder
        guard !folderPath.isEmpty else {
            syncMessage = "Choose a sync folder first."
            return
        }
        let exportLocal = syncAutoExport
        let effectivePass = (passphrase?.isEmpty == false) ? passphrase : WatchSyncKeychain.load()
        let folderURL = URL(fileURLWithPath: folderPath, isDirectory: true)
        perform("Syncing watch folder") { store, flag in
            try LibraryWatchSync.sync(
                store: store, folder: folderURL, exportLocal: exportLocal,
                passphrase: effectivePass, progress: flag)
        } done: { [self] result in
            syncMessage = result.summary
            syncWarnings = result.warnings
            message = result.summary
        }
    }

    func saveSyncPassphrase(_ passphrase: String) {
        if WatchSyncKeychain.save(passphrase) {
            syncHasPassphrase = !passphrase.isEmpty
            syncMessage = passphrase.isEmpty
                ? "Removed Watch Folder passphrase from Keychain."
                : "Saved Watch Folder passphrase in macOS Keychain."
        } else {
            error = "Could not save passphrase to macOS Keychain."
        }
    }

    func clearSyncPassphrase() {
        _ = WatchSyncKeychain.delete()
        syncHasPassphrase = false
        syncMessage = "Removed Watch Folder passphrase from Keychain."
    }

    func autoSyncWatchFolder() {
        guard !busy, syncEnabled, !syncFolder.isEmpty else { return }
        syncWatchFolder()
    }

    func autoSyncWatchFolderOnce() {
        guard !didAutoSyncOnLaunch else { return }
        didAutoSyncOnLaunch = true
        autoSyncWatchFolder()
    }

    func saveCurrentSmartFilter(name: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let preset = SmartFilterPreset(
            id: UUID().uuidString,
            name: clean,
            page: query.page,
            kind: query.kind,
            minSize: query.minSize,
            minAgeDays: query.minAgeDays,
            ext: query.ext.trimmingCharacters(in: .whitespacesAndNewlines),
            sort: query.sort)
        smartFilters.removeAll { $0.name.lowercased() == clean.lowercased() }
        smartFilters.append(preset)
        SmartFilterPreset.saveAll(smartFilters)
    }

    func deleteSmartFilter(_ preset: SmartFilterPreset) {
        smartFilters.removeAll { $0.id == preset.id }
        SmartFilterPreset.saveAll(smartFilters)
    }

    func applySmartFilter(_ preset: SmartFilterPreset) {
        var q = LibraryQuery(page: preset.page, source: query.source)
        q.kind = preset.kind
        q.minSize = preset.minSize
        q.minAgeDays = preset.minAgeDays
        q.ext = preset.ext
        q.sort = preset.sort
        q.offset = 0
        query = q
    }

    func collidingSources(for warning: String) -> [LibrarySource] {
        // Match quoted source name from LibraryWatchSync cross-OS collision warning.
        guard let start = warning.firstIndex(of: "“"),
              let end = warning.firstIndex(of: "”"),
              start < end
        else { return [] }
        let target = String(warning[warning.index(after: start)..<end]).lowercased()
        return snapshot.sources.filter { $0.device.isEmpty && !$0.isRemote && $0.name.lowercased() == target }
    }

    func loadPeers() {
        Task { [weak self] in
            let loaded = await DiskThreads.value {
                let id = try? PeerHelper.initIdentity()
                let ts = (try? PeerHelper.tailscaleStatus())
                    ?? TailscaleStatusInfo(available: false, note: "Peer helper unavailable.", peers: [])
                let peers = (try? PeerHelper.listPeers()) ?? []
                let shares = (try? PeerHelper.listShares()) ?? []
                return (id, ts, peers, shares)
            }
            guard let self, !self.closed else { return }
            self.peerIdentity = loaded.0
            self.tailscale = loaded.1
            self.pairedPeers = loaded.2
            self.localShares = loaded.3
        }
    }

    func togglePeerServer(_ enabled: Bool) {
        if enabled {
            peerServer.start(snapshotDir: syncFolder)
        } else {
            peerServer.stop()
        }
    }

    func addLocalShare() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Share Read-Only"
        panel.message = "Select a folder or drive to expose read-only to paired peers."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let label = url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
        perform("Adding shared folder", changesIndex: false) { _, _ in
            try PeerHelper.addShare(name: label, path: url.path)
        } done: { [self] _ in
            peerNote = "Shared “\(label)” read-only."
            loadPeers()
        }
    }

    func removeLocalShare(_ share: PeerShareInfo) {
        perform("Removing shared folder", changesIndex: false) { _, _ in
            try PeerHelper.removeShare(id: share.id)
        } done: { [self] _ in
            peerNote = "Stopped sharing “\(share.name)”."
            loadPeers()
        }
    }

    func generatePairCode() {
        perform("Creating pairing code", changesIndex: false) { _, _ in
            try PeerHelper.createPairCode()
        } done: { [self] code in
            activePairCode = code
            peerNote = "Share this one-time code with the other computer (expires in 5 minutes)."
        }
    }

    func pairPeer(address: String, code: String, name: String) {
        perform("Pairing with \(address)", changesIndex: false) { _, _ in
            try PeerHelper.pair(address: address, code: code, name: name)
        } done: { [self] peer in
            peerNote = "Paired with \(peer.name)."
            loadPeers()
            fetchRemoteSources(for: peer)
        }
    }

    func unpairPeer(_ peer: PairedPeerInfo) {
        perform("Unpairing \(peer.name)", changesIndex: false) { _, _ in
            try PeerHelper.unpair(id: peer.id)
        } done: { [self] _ in
            remoteSourcesByPeer.removeValue(forKey: peer.id)
            peerNote = "Unpaired \(peer.name)."
            loadPeers()
        }
    }

    func fetchRemoteSources(for peer: PairedPeerInfo) {
        perform("Checking \(peer.name)", changesIndex: false) { _, _ in
            try PeerHelper.remoteSources(peer: peer.id)
        } done: { [self] list in
            remoteSourcesByPeer[peer.id] = list
            peerNote = "\(peer.name): \(list.count) shared item(s)."
        }
    }

    func pullFromPeer(_ peer: PairedPeerInfo) {
        perform("Pulling snapshots from \(peer.name)") { store, flag in
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent("disklens-pull-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: temp) }
            let files = try PeerHelper.pullSnapshots(peer: peer.id, into: temp, includeLive: true)
            var imported = 0
            for file in files {
                if flag.isCancelled { throw CancellationError() }
                do {
                    try store.importIndex(file, progress: flag)
                    imported += 1
                } catch {
                    if !error.localizedDescription.contains("already current")
                        && !error.localizedDescription.contains("This source is local") {
                        throw error
                    }
                }
            }
            return (files.count, imported)
        } done: { [self] fetched, imported in
            peerNote = "Pulled \(fetched) snapshot(s) from \(peer.name) (\(imported) new/updated)."
            message = peerNote
        }
    }

    func prepare(_ paths: [String]) {
        let known = snapshot.sources
        perform("Checking locations", changesIndex: false) { _, _ in
            try paths.map { path in
                var s = try LibrarySource.inspect(AppModel.resolve(path).path)
                if let existing = known.first(where: { $0.volume == s.volume }) {
                    s.device = existing.device
                    s.place = existing.place
                }
                return s
            }
        } done: { [self] sources in
            if sources.count == 1, let first = sources.first {
                sheet = .source(first, true)
            } else {
                add(sources, scan: true)
            }
        }
    }
    @Published var cloudClientStatus: [String: LibraryCloud.ClientStatusEntry] = [:]

    func refreshCloudClientStatus() {
        Task { [weak self] in
            let status = await DiskThreads.value { LibraryCloud.clientStatus() }
            guard let self, !self.closed else { return }
            self.cloudClientStatus = status
        }
    }

    func chooseGoogleClient() {
        let panel = NSOpenPanel()
        panel.message =
            "Choose the downloaded Google Desktop app OAuth JSON. DiskLens saves it encrypted and reuses it for future Google accounts."
        panel.prompt = "Sign In"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        login("drive", client: url)
    }

    func saveOAuthClient(_ provider: String, clientID: String, clientSecret: String, tenant: String = "") {
        perform("Saving OAuth client", changesIndex: false) { _, flag in
            try LibraryCloud.setClient(provider, clientID: clientID, clientSecret: clientSecret, tenant: tenant, progress: flag)
        } done: { [self] _ in
            refreshCloudClientStatus()
            message = "Saved custom OAuth client in encrypted vault."
            cloud()
        }
    }

    func clearOAuthClient(_ provider: String) {
        perform("Clearing OAuth client", changesIndex: false) { _, flag in
            try LibraryCloud.clearClient(provider, progress: flag)
        } done: { [self] _ in
            refreshCloudClientStatus()
            message = "Removed saved OAuth client."
        }
    }

    func connectS3(_ creds: LibraryCloud.S3Credentials) {
        perform("Connecting S3 bucket") { store, flag in
            let account = try LibraryCloud.loginS3(creds, progress: flag)
            return try store.mapAccount(account)
        } done: { [self] source in
            logical = true
            show(.files, source: source.id)
            index([source])
        }
    }

    func login(_ provider: String, client: URL? = nil) {
        let name: String
        switch provider {
        case "drive": name = "Google Drive"
        case "onedrive": name = "OneDrive"
        case "dropbox": name = "Dropbox"
        default: name = provider
        }
        perform("Finish signing in to \(name) in your browser") { store, flag in
            let account = try LibraryCloud.login(provider, client: client, progress: flag)
            return try store.mapAccount(account)
        } done: { [self] source in
            refreshCloudClientStatus()
            logical = true
            show(.files, source: source.id)
            index([source])
        }
    }

    func exportCSV() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "DiskLens inventory.csv"
        panel.message =
            "Export every matching row, including other pages. This CSV contains private paths and exact byte sizes."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let request = query
        perform("Writing inventory CSV", changesIndex: false) { store, flag in
            try store.exportCSV(request, to: url, progress: flag)
        } done: { [self] count in
            message = "Saved \(SizeFormat.count(count,"row")) to \(url.lastPathComponent)"
        }
    }

    func cloud() {
        perform("Finding connected accounts", changesIndex: false) { _, _ in
            (LibraryCloud.discover(), LibraryCloud.clientStatus())
        } done: { [self] accounts, status in
            cloudClientStatus = status
            sheet = .cloud(accounts)
        }
    }
    func add(_ sources: [LibrarySource], scan: Bool) {
        perform(scan ? "Indexing \(sources.count == 1 ? sources[0].name : "new locations")" : "Registering") {
            store, flag in
            let db = try store.connect()
            try db.transaction {
                for s in sources { try store.insert(s, into: db) }
            }
            if scan {
                for source in sources { try store.index(source, progress: flag) }
            }
        } done: { [self] in
            if sources.count == 1, let source = sources.first {
                show(.files, source: source.id)
            } else {
                show(.overview)
            }
            if sources.contains(where: \.isRemote) { logical = true }
            message = scan ? "Index saved on this Mac." : "Registered. Index when you’re ready."
        }
    }
    func update(_ s: LibrarySource) {
        perform("Saving source") { store, _ in
            try store.edit(s)
        } done: {
        }
    }
    func tag(_ p: LibraryPart, title: String) {
        perform("Updating project") { store, _ in
            try store.tag(p, project: title)
        } done: {
        }
    }
    func fullResyncCloud(_ s: LibrarySource) {
        perform("Resetting sync cursor") { _, flag in
            try LibraryCloud.resetDelta(s, progress: flag)
        } done: { [self] _ in
            message = "Sync cursor reset. Refreshing “\(s.name)”…"
            index([s])
        }
    }

    func forget(_ s: LibrarySource) {
        perform("Removing saved index") { store, flag in
            try LibraryCloud.disconnect(s, progress: flag)
            try store.forget(s)
        } done: { [self] in
            show(.overview)
        }
    }
    func index(_ sources: [LibrarySource]) {
        perform("Indexing " + (sources.count == 1 ? sources[0].name : "connected sources")) { store, flag in
            var failed: [String] = []
            for s in sources {
                // A parent refresh updates every child source in one walk.
                if s.origin.isEmpty && sources.contains(where: {
                    $0.id != s.id && $0.origin.isEmpty && $0.volume == s.volume
                        && ($0.base.isEmpty || s.base.hasPrefix($0.base + "/"))
                }) { continue }
                do { try store.index(s, progress: flag) } catch is CancellationError { throw CancellationError() } catch
                { failed.append(s.name + " — " + error.localizedDescription) }
            }
            if !failed.isEmpty { throw LibraryError(failed.prefix(5).joined(separator: "\n")) }
        } done: { [self] in
            message = "Index updated."
        }
    }
    func verify(_ sources: [LibrarySource], mode: Int) {
        perform("Verifying file contents") { store, flag in
            var skipped = 0
            var prefiltered = 0
            for source in sources {
                if flag.isCancelled { throw CancellationError() }
                let stats = try store.verifySummary(
                    source, candidatesOnly: mode == 0, recheck: mode == 2, progress: flag)
                skipped += stats.skipped
                prefiltered += stats.prefiltered
            }
            return (skipped, prefiltered, flag.read().files)
        } done: { [self] skipped, prefiltered, total in
            let verified = max(0, total - skipped - prefiltered)
            var parts = ["\(SizeFormat.count(verified,"file")) verified."]
            if prefiltered > 0 { parts.append("\(prefiltered) skipped by sample check.") }
            if skipped > 0 { parts.append("\(skipped) changed or unavailable.") }
            message = parts.joined(separator: " ")
        }
    }
    func reveal(_ file: LibraryFile, in s: LibrarySource) {
        guard let path = s.onlinePath else { return }
        let url = URL(fileURLWithPath: path).appendingPathComponent(file.path)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
