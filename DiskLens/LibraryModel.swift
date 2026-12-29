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
    private var active: ScanProgress?
    private var searchStop: ScanProgress?
    private var searchTask: Task<Void, Never>?
    private var snapshotRevision = 0
    private var closed = false

    enum Form: Identifiable {
        case source(LibrarySource, Bool)
        case project(LibraryPart)
        case cloud(LibraryCloud.Accounts)
        case verify([LibrarySource])
        case detail(LibraryFile, LibrarySource)
        case export(LibrarySource)
        case unlock(URL)
        case maintenance
        var id: String {
            switch self {
            case .source(let source, _): source.id
            case .project(let part): part.id
            case .cloud: "cloud"
            case .verify: "verify"
            case .detail: "detail"
            case .export(let source): "export-" + source.id
            case .unlock(let url): "unlock-" + url.path
            case .maintenance: "maintenance"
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
    func chooseGoogleClient() {
        let panel = NSOpenPanel()
        panel.message =
            "Choose the downloaded Google Desktop app OAuth JSON. DiskLens will reuse it for future Google accounts."
        panel.prompt = "Sign In"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        login("drive", client: url)
    }

    func login(_ provider: String, client: URL? = nil) {
        let name = provider == "drive" ? "Google Drive" : "OneDrive"
        perform("Finish signing in to \(name) in your browser") { store, flag in
            let account = try LibraryCloud.login(provider, client: client, progress: flag)
            return try store.mapAccount(account)
        } done: { [self] source in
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
            LibraryCloud.discover()
        } done: { [self] accounts in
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
