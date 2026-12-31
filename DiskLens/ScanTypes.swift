import Foundation

/// Identifies one file on one disk. Every hard link to a file has the same key.
struct FileKey: Hashable, Sendable {
    let device: UInt64
    let inode: UInt64
}

/// Totals for one file extension.
struct ExtensionTotals: Equatable, Sendable {
    var size: Int64 = 0
    var allocated: Int64 = 0
    var count: Int = 0

    mutating func add(size: Int64, allocated: Int64) {
        self.size += size
        self.allocated += allocated
        self.count += 1
    }

    mutating func merge(_ other: ExtensionTotals) {
        size += other.size
        allocated += other.allocated
        count += other.count
    }

    mutating func subtract(_ other: ExtensionTotals) {
        size = max(0, size - other.size)
        allocated = max(0, allocated - other.allocated)
        count = max(0, count - other.count)
    }
}

/// What a set of files adds to the File Types and Ages views.
struct FileTally: Equatable, Sendable {
    var extensions: [String: ExtensionTotals] = [:]
    var ageAllocated = [Int64](repeating: 0, count: AgeBands.count)
    var ageCounts = [Int](repeating: 0, count: AgeBands.count)

    /// `now` is the scan's clock, so a file always falls in the same age band.
    mutating func add(ext: String, size: Int64, allocated: Int64, modified: Int64, now: Int64) {
        extensions[ext, default: ExtensionTotals()].add(size: size, allocated: allocated)
        let band = AgeBands.index(ageSeconds: max(0, now - modified))
        ageAllocated[band] += allocated
        ageCounts[band] += 1
    }

    mutating func merge(_ other: FileTally) {
        for (ext, totals) in other.extensions {
            extensions[ext, default: ExtensionTotals()].merge(totals)
        }
        for i in ageAllocated.indices {
            ageAllocated[i] += other.ageAllocated[i]
            ageCounts[i] += other.ageCounts[i]
        }
    }
}

/// One of the largest files found in a scan.
struct TopFile: Identifiable, Hashable {
    let path: String
    let size: Int64
    let allocated: Int64
    let modified: Int64
    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
    var folder: String { (path as NSString).deletingLastPathComponent }
    var modifiedDate: Date { Date(timeIntervalSince1970: TimeInterval(modified)) }
}

/// Keeps the N largest files (by allocated space) with a min-heap.
struct TopFileHeap {
    let capacity: Int
    private(set) var items: [TopFile] = []

    init(capacity: Int) { self.capacity = max(0, capacity) }

    @inline(__always)
    func wants(_ allocated: Int64) -> Bool {
        capacity > 0 && (items.count < capacity || allocated > items[0].allocated)
    }

    mutating func insert(_ file: TopFile) {
        guard capacity > 0 else { return }
        if items.count < capacity {
            items.append(file)
            siftUp(items.count - 1)
        } else if file.allocated > items[0].allocated {
            items[0] = file
            siftDown(0)
        }
    }

    mutating func merge(_ other: TopFileHeap) {
        for file in other.items where wants(file.allocated) { insert(file) }
    }

    /// Largest first; files of the same size by path, so they come out the same way every scan
    /// (the folders are read several at a time, in no fixed order).
    func sortedDescending() -> [TopFile] {
        items.sorted { $0.allocated != $1.allocated ? $0.allocated > $1.allocated : $0.path < $1.path }
    }

    private mutating func siftUp(_ index: Int) {
        var child = index
        while child > 0 {
            let parent = (child - 1) / 2
            if items[child].allocated < items[parent].allocated {
                items.swapAt(child, parent)
                child = parent
            } else {
                break
            }
        }
    }

    private mutating func siftDown(_ index: Int) {
        var parent = index
        while true {
            let left = 2 * parent + 1
            let right = left + 1
            var smallest = parent
            if left < items.count && items[left].allocated < items[smallest].allocated { smallest = left }
            if right < items.count && items[right].allocated < items[smallest].allocated { smallest = right }
            if smallest == parent { return }
            items.swapAt(parent, smallest)
            parent = smallest
        }
    }
}

/// Age bands for the "Ages" view, by last modification date.
enum AgeBands {
    static let labels = [
        "Last 7 days", "1–4 weeks", "1–3 months", "3–6 months",
        "6–12 months", "1–2 years", "2–5 years", "Over 5 years",
    ]
    /// Upper bounds in days for every band except the last.
    private static let limitsInDays: [Int64] = [7, 30, 91, 182, 365, 730, 1826]
    static var count: Int { labels.count }

    @inline(__always)
    static func index(ageSeconds: Int64) -> Int {
        let days = ageSeconds / 86_400
        for (i, limit) in limitsInDays.enumerated() where days < limit { return i }
        return labels.count - 1
    }
}

/// Everything a finished scan produced. Built on a background thread, then handed to the
/// main thread, which is the only thread that touches it afterwards.
final class ScanResult: @unchecked Sendable {
    let root: Node
    let rootPath: String
    let displayName: String
    let started: Date
    var duration: TimeInterval = 0
    var extensions: [String: ExtensionTotals] = [:]
    var ageAllocated = [Int64](repeating: 0, count: AgeBands.count)
    var ageCounts = [Int](repeating: 0, count: AgeBands.count)
    var topFiles: [TopFile] = []
    var unreadableFolders = 0
    var unreadableSamples: [String] = []
    var otherVolumeFolders = 0
    /// Track unread folders by node. Moving a folder into the Trash or back can change every
    /// path below it. Take a snapshot of the current paths only when handing work to readers.
    private var cloudNodes: [ObjectIdentifier: Node] = [:]
    var cloudOnlyFolders: Int { cloudNodes.count }
    var cloudFolders: [CloudFolder] {
        cloudNodes.values.map { CloudFolder(path: $0.path, name: $0.name, node: $0) }
    }
    var hardLinkDuplicates = 0
    var statErrors = 0
    /// False while the scan is still running, and for a scan that was stopped before it finished.
    var isComplete = false
    /// Set for live scans streamed from a paired remote DiskLens peer (strictly read-only).
    var remotePeerID: String?
    var remoteShareID: String?
    var remotePeerName: String?
    var isRemote: Bool { remotePeerID != nil }

    // For reading more of the tree later (cloud folders) the same way the scan did.
    let rootDevice: UInt64
    let topCount: Int
    let links: HardLinkRegistry

    init(root: Node, rootPath: String, displayName: String, started: Date,
         rootDevice: UInt64 = 0, topCount: Int = 100, links: HardLinkRegistry = HardLinkRegistry()) {
        self.root = root
        self.rootPath = rootPath
        self.displayName = displayName
        self.started = started
        self.rootDevice = rootDevice
        self.topCount = topCount
        self.links = links
        if root.cloudOnly { cloudNodes[root.id] = root }
    }

    /// Adds a part of the scan read later: its file types, ages, largest files and counts.
    /// (Its folders are added to the tree with `Node.adopt(contentsOf:)`.)
    func absorb(_ stats: ScanAccumulator) {
        for (ext, totals) in stats.tally.extensions {
            extensions[ext, default: ExtensionTotals()].merge(totals)
        }
        for i in ageAllocated.indices {
            ageAllocated[i] += stats.tally.ageAllocated[i]
            ageCounts[i] += stats.tally.ageCounts[i]
        }
        if !stats.top.items.isEmpty {
            var heap = TopFileHeap(capacity: topCount)
            for file in topFiles + stats.top.items where heap.wants(file.allocated) { heap.insert(file) }
            topFiles = heap.sortedDescending()
        }
        unreadableFolders += stats.unreadable
        for sample in stats.unreadableSamples where unreadableSamples.count < ScanAccumulator.sampleLimit {
            unreadableSamples.append(sample)
        }
        otherVolumeFolders += stats.otherVolumes
        for node in stats.cloudFolders { cloudNodes[node.id] = node }
        hardLinkDuplicates += stats.hardLinkDuplicates
        statErrors += stats.statErrors
    }

    /// Pieces that arrived before the piece holding their folder; see `fillIn(_ pieces:)`.
    private var waitingPieces: [ObjectIdentifier: ScanPiece] = [:]

    /// Pieces that couldn't be filled in yet (their folder is inside a piece not in the tree yet).
    var piecesWaiting: Int { waitingPieces.count }

    /// Fills in folders read later (during the scan, or cloud folders after it), in an order that
    /// works: a piece whose folder was handed off from inside another piece waits until that one
    /// is in the tree. Returns how many pieces went in.
    @discardableResult
    func fillIn(_ pieces: [ScanPiece]) -> Int {
        var ready: [ScanPiece] = []
        for piece in pieces {
            if contains(piece.placeholder) {
                ready.append(piece)
            } else {
                waitingPieces[ObjectIdentifier(piece.placeholder)] = piece
            }
        }
        var added = 0
        while let piece = ready.popLast() {
            fillIn(piece)
            added += 1
            guard !waitingPieces.isEmpty else { continue }
            // Pieces waiting for this one: their placeholders are now in the tree.
            var stack = piece.placeholder.children
            while let node = stack.popLast() {
                if node.pending, let next = waitingPieces.removeValue(forKey: ObjectIdentifier(node)) {
                    ready.append(next)
                }
                stack.append(contentsOf: node.children)
            }
        }
        return added
    }

    /// True when `node` is part of this scan's tree (not of a piece still on its way).
    func contains(_ node: Node) -> Bool {
        var current: Node? = node
        while let candidate = current {
            if candidate === root { return true }
            current = candidate.parent
        }
        return false
    }

    /// Fills in one folder read later. Its placeholder must already be in the tree.
    func fillIn(_ piece: ScanPiece) {
        let wasCloud = piece.placeholder.cloudOnly
        piece.placeholder.adopt(contentsOf: piece.contents)
        if piece.placeholder.cloudOnly {
            cloudNodes[piece.placeholder.id] = piece.placeholder
        } else if wasCloud {
            cloudNodes.removeValue(forKey: piece.placeholder.id)
        }
        absorb(piece.stats)
    }

    /// After reading the cloud folders was stopped without waiting for its threads (see
    /// `AppModel.stopReadingCloud`): what it never delivered is put back the way it was. Folders
    /// handed off inside a folder that did arrive, still waiting to be read, become folders in the
    /// cloud again (to read next time); pieces waiting for a piece that never came are dropped, and
    /// the hard links they counted first are forgotten, so a new read counts them. Main thread.
    func putBackUnread() {
        let dropped = Array(waitingPieces.values)
        waitingPieces.removeAll()
        links.forget(dropped.flatMap(\.stats.firstSightings))
        var stack = [root]
        while let node = stack.popLast() {
            if node.pending {
                node.pending = false
                node.cloudOnly = true
                cloudNodes[node.id] = node
                continue
            }
            stack.append(contentsOf: node.children)
        }
    }

    /// The clock the scan measured file ages against (seconds since 1970).
    var scanTime: Int64 { Int64(started.timeIntervalSince1970) }

    /// Adds files to the File Types and Ages totals: back from the Trash.
    func add(_ tally: FileTally) {
        for (ext, totals) in tally.extensions {
            extensions[ext, default: ExtensionTotals()].merge(totals)
        }
        for i in ageAllocated.indices {
            ageAllocated[i] += tally.ageAllocated[i]
            ageCounts[i] += tally.ageCounts[i]
        }
    }

    /// Takes files out of the File Types and Ages totals, after they were moved to the Trash.
    func remove(_ tally: FileTally) {
        for (ext, totals) in tally.extensions {
            guard var current = extensions[ext] else { continue }
            current.subtract(totals)
            extensions[ext] = current.count > 0 ? current : nil
        }
        for i in ageAllocated.indices {
            ageAllocated[i] = max(0, ageAllocated[i] - tally.ageAllocated[i])
            ageCounts[i] = max(0, ageCounts[i] - tally.ageCounts[i])
        }
    }

    // MARK: - Moving things to the Trash

    /// Takes a file moved to the Trash out of `folder`. `uncountedLink` is set for a hard link the
    /// scan didn't count: only the count of extra links changes. `link` is set for a file the scan
    /// counted that has other hard links: if one of them is in the scan, nothing was freed, and that
    /// link is counted from now on (see `countLink`). Returns the folder holding it, if so.
    @discardableResult
    func removeFile(_ path: String, in folder: Node, size: Int64, allocated: Int64, modified: Int64,
                    uncountedLink: FileKey?, link: FileKey?) -> Node? {
        topFiles.removeAll { $0.path == path }
        if let key = uncountedLink {
            folder.forgetUncountedLink(key)
            hardLinkDuplicates = max(0, hardLinkDuplicates - 1)
            return nil
        }
        if let key = link, let holder = folderHoldingLink(to: key, near: folder) {
            if holder !== folder { folder.removeOwnFile(size: size, allocated: allocated) }
            countLink(to: key, in: holder, size: size, allocated: allocated, modified: modified,
                      replacing: holder === folder)
            return holder
        }
        // No other link in the scan: if one comes back (Undo), it is counted, not taken as a copy.
        if let key = link { links.forget([key]) }
        folder.removeOwnFile(size: size, allocated: allocated)
        var tally = FileTally()
        tally.add(ext: NameTools.fileExtension(of: (path as NSString).lastPathComponent),
                  size: size, allocated: allocated, modified: modified, now: scanTime)
        remove(tally)
        return nil
    }

    /// Takes a folder moved to the Trash (at `path`) out of the scan: its totals, its extra hard links,
    /// and the File Types and Ages of its files (`files`, counted before it went). A file of it whose
    /// other link is still in the scan freed nothing: that link is counted from now on (see
    /// `countLink`). Returns those files with the folders now holding them.
    @discardableResult
    func removeFolder(_ node: Node, path: String, files: CountedFiles) -> [(file: LinkedFile, folder: Node)] {
        guard let parent = node.parent else { return [] }
        parent.removeChild(node)              // from here on, walks through the tree don't see it
        topFiles.removeAll { $0.path.hasPrefix(path + "/") }
        if !cloudNodes.isEmpty {
            var stack = [node]
            while let folder = stack.popLast() {
                if folder.cloudOnly { cloudNodes.removeValue(forKey: folder.id) }
                stack.append(contentsOf: folder.children)
            }
        }
        hardLinkDuplicates = max(0, hardLinkDuplicates - node.uncountedLinksBelow)
        var freed = files.tally
        let holders = foldersHoldingLinks(to: Set(files.linked.map(\.key)))
        var kept: [(file: LinkedFile, folder: Node)] = []
        var gone: [FileKey] = []
        for file in files.linked {
            if let holder = holders[file.key] {
                countLink(to: file.key, in: holder, size: file.size, allocated: file.allocated, modified: file.modified)
                kept.append((file, holder))
            } else {
                file.add(to: &freed, now: scanTime)
                gone.append(file.key)
            }
        }
        // No other link in the scan: if one comes back (Undo), it is counted, not taken as a copy.
        links.forget(gone)
        remove(freed)
        return kept
    }

    // MARK: - Moving within the scan (into its Trash, and back)

    /// `path` as this scan has it: itself, or with or without the startup disk's data volume in
    /// front ("/Users/…" in a scan of "/System/Volumes/Data", and the other way round). nil
    /// outside the scan.
    func pathInScan(_ path: String) -> String? {
        Self.path(path, inScanOf: rootPath)
    }

    /// `pathInScan` for a scan of `rootPath`. Any thread.
    static func path(_ path: String, inScanOf rootPath: String) -> String? {
        let dataVolume = "/System/Volumes/Data"
        let other = path.hasPrefix(dataVolume + "/") ? String(path.dropFirst(dataVolume.count)) : dataVolume + path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return [path, other].first { $0 == rootPath || $0.hasPrefix(prefix) }
    }

    /// Undo can move a cloud placeholder itself, even though it can't put items inside one.
    func readFolder(at path: String, includingCloud: Bool = false) -> Node? {
        guard let inScan = pathInScan(path), let node = root.descendant(atPath: inScan), node.kind == .directory,
              !node.pending, (includingCloud || !node.cloudOnly), !node.otherVolume else { return nil }
        return node
    }

    /// Where something that moved to a path comes into the scan (see `arrival(at:)`).
    enum Arrival {
        /// Into this folder, which the scan has read.
        case into(Node)
        /// A folder on the way isn't in the scan (the move made it: a drive's first Trash, say):
        /// the folder at `path`, new in `parent`, is to be read.
        case below(parent: Node, path: String)
        /// Not at all: outside the scan, or into a folder the scan doesn't read (yet).
        case outside
    }

    /// Where something that moved to `path` (as the system names it: where the Trash put it)
    /// comes into the scan. A scan that holds the Trash keeps what goes there: it's still on the
    /// disk. Main thread.
    func arrival(at path: String) -> Arrival {
        guard let inScan = pathInScan(path), inScan != rootPath else { return .outside }
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        var folder = root
        var folderPath = rootPath
        for name in inScan.dropFirst(prefix.count).split(separator: "/").dropLast() {
            guard !folder.pending, !folder.cloudOnly, !folder.otherVolume else { return .outside }
            folderPath = (folderPath as NSString).appendingPathComponent(String(name))
            guard let next = folder.children.first(where: { $0.name == name }) else {
                return .below(parent: folder, path: folderPath)
            }
            folder = next
        }
        guard !folder.pending, !folder.cloudOnly, !folder.otherVolume else { return .outside }
        return .into(folder)
    }

    /// A folder that moved within the scan, into its Trash or back (`oldPath`, `newPath`: where
    /// it was and is, as the scan names them): it goes into `destination` with everything in it,
    /// under its new name. File Types, Ages and hard links don't change: its files are all still
    /// on the disk. Main thread.
    func moveFolder(_ node: Node, from oldPath: String, to newPath: String, into destination: Node) {
        guard let parent = node.parent else { return }
        parent.removeChild(node)
        node.name = (newPath as NSString).lastPathComponent
        destination.addChild(node)
        let oldPrefix = oldPath + "/"
        let newPrefix = newPath + "/"
        topFiles = topFiles.map { file in
            guard file.path.hasPrefix(oldPrefix) else { return file }
            return TopFile(path: newPrefix + file.path.dropFirst(oldPrefix.count), size: file.size,
                           allocated: file.allocated, modified: file.modified)
        }
    }

    /// A file that moved within the scan, into its Trash or back, from `folder` into
    /// `destination`. It counts as it did: `uncountedLink` is set for a hard link the scan didn't
    /// count (see `uncountedLink(_:in:)`). Main thread.
    func moveFile(from oldPath: String, in folder: Node, to newPath: String, into destination: Node,
                  size: Int64, allocated: Int64, modified: Int64, uncountedLink: FileKey?) {
        if let key = uncountedLink {
            folder.forgetUncountedLink(key)
            destination.noteUncountedLink(key)
            return
        }
        guard folder.ownFileCount > 0 else { return }
        folder.removeOwnFile(size: size, allocated: allocated)
        destination.addOwnFile(size: size, allocated: allocated, modified: modified)
        if let index = topFiles.firstIndex(where: { $0.path == oldPath }) {
            let file = topFiles[index]
            topFiles[index] = TopFile(path: newPath, size: file.size, allocated: file.allocated, modified: file.modified)
        }
    }

    /// The file's key if it's a hard link the scan left uncounted in `folder`, by its facts; nil
    /// for a file it counted.
    func uncountedLink(_ facts: FileFacts, in folder: Node) -> FileKey? {
        facts.links > 1 && (folder.uncountedLinks?[facts.key] ?? 0) > 0 ? facts.key : nil
    }

    // MARK: - Things coming back (Undo, or a folder only partly deleted)

    /// Puts a folder back into `parent` as a placeholder, to be read with `ScanEngine.readAgain`
    /// and filled in (`fillIn`), as cloud folders are. `facts`: the folder's own, from `lstat`.
    /// Main thread.
    func addFolder(named name: String, path: String, in parent: Node, facts: FileFacts) -> CloudFolder {
        let node = Node(name: name, parent: parent)
        node.hidden = HiddenFiles.isHidden(name: name, flags: facts.flags)
        node.pending = true
        if facts.device == rootDevice { node.folderAllocated = facts.allocated }
        node.finalize()
        parent.children.append(node)
        var current: Node? = parent
        while let folder = current {
            folder.allocated += node.allocated
            folder.folderCount += 1
            current = folder.parent
        }
        return CloudFolder(path: path, name: name, node: node)
    }

    /// Puts a file back into `folder`, counted as a scan counts it: a hard link to a file the scan
    /// already counts is noted, not counted again. `facts`: the file's own, from `lstat`. Main thread.
    func addFile(_ path: String, in folder: Node, facts: FileFacts) {
        if facts.links > 1, !links.isFirstSighting(facts.key) {
            folder.noteUncountedLink(facts.key)
            hardLinkDuplicates += 1
            return
        }
        folder.addOwnFile(size: facts.size, allocated: facts.allocated, modified: facts.modified)
        var tally = FileTally()
        tally.add(ext: NameTools.fileExtension(of: (path as NSString).lastPathComponent), size: facts.size,
                  allocated: facts.allocated, modified: facts.modified, now: scanTime)
        add(tally)
        var heap = TopFileHeap(capacity: topCount)
        for file in topFiles where heap.wants(file.allocated) { heap.insert(file) }
        if heap.wants(facts.allocated) {
            heap.insert(TopFile(path: path, size: facts.size, allocated: facts.allocated, modified: facts.modified))
            topFiles = heap.sortedDescending()
        }
    }

    /// A folder of the scan holding a hard link to the file `key` that the scan left uncounted,
    /// looking in `near` first.
    func folderHoldingLink(to key: FileKey, near: Node?) -> Node? {
        if let near, (near.uncountedLinks?[key] ?? 0) > 0 { return near }
        return foldersHoldingLinks(to: [key])[key]
    }

    /// The same for several files, in one walk through the tree.
    func foldersHoldingLinks(to keys: Set<FileKey>) -> [FileKey: Node] {
        var found: [FileKey: Node] = [:]
        guard !keys.isEmpty else { return found }
        var stack = [root]
        while let node = stack.popLast() {
            if let links = node.uncountedLinks {
                for key in links.keys where found[key] == nil && keys.contains(key) { found[key] = node }
                if found.count == keys.count { break }
            }
            stack.append(contentsOf: node.children)
        }
        return found
    }

    /// The link the scan counted for the file `key` went to the Trash, but `folder` holds another
    /// link to it, which the scan left uncounted: the file still takes its space, through that link,
    /// counted from now on. (`replacing`: the two links were in the same folder, whose totals stay.)
    /// File Types and Ages keep the file as they had it; a new scan may file it under that link's
    /// extension instead, if the two names have different ones.
    func countLink(to key: FileKey, in folder: Node, size: Int64, allocated: Int64, modified: Int64,
                   replacing: Bool = false) {
        folder.forgetUncountedLink(key)
        if !replacing { folder.addOwnFile(size: size, allocated: allocated, modified: modified) }
        hardLinkDuplicates = max(0, hardLinkDuplicates - 1)
    }
}

/// How a scan ended.
enum ScanOutcome: @unchecked Sendable {
    case finished(ScanResult)
    case cancelled
    case failed(String)
}
