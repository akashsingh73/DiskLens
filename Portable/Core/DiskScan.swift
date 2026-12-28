import Foundation
import CDiskLens

// Node.swift uses this key for hard links. Windows file IDs can be 128 bits.
struct FileKey: Hashable {
    let device: UInt64
    let low: UInt64
    let high: UInt64
    let created: UInt64
    var label: String { "\(device)-\(high)-\(low)-\(created)" }

    init(_ info: DLInfo) {
        device = info.device
        low = info.file_low
        high = info.file_high
        created = info.created
    }
}

public enum ScanError: Error, CustomStringConvertible {
    case invalidRoot, cancelled, invalidLimit

    public var description: String {
        switch self {
        case .invalidRoot: "Choose a readable local folder. Links and offline folders cannot be scan roots."
        case .cancelled: "Scan cancelled."
        case .invalidLimit: "The number of top files must be between 0 and 2000."
        }
    }
}

public struct ProgressUpdate: Encodable {
    public let files: Int
    public let folders: Int
    public let allocated: Int64
    public let reading: String
    public let branches: [LiveBranch]?
}

public struct LiveBranch: Encodable {
    let name: String
    var allocated: Int64 = 0
    var size: Int64 = 0
    var files: Int = 0
}

/// A compact record for the desktop outline. Children use the preceding
/// record numbers as parent IDs. Only the root needs an absolute path.
public struct Branch: Encodable {
    public let name, key: String
    public let parent, files, folders, directFiles, unreadable: Int
    public let size, allocated, directSize, directAllocated, modified: Int64
    public let hidden: Bool
}

public struct Folder: Encodable {
    public let id: Int
    public let parent: Int?
    public let name: String
    public let path: String
    public let size, allocated, directSize, directAllocated, directoryAllocated: Int64
    public let files, folders, directFiles, childCount, unreadable: Int
    public let hidden: Bool
}

public struct Summary: Encodable {
    public let root: Folder
    public let topFiles: [LargeFile]
    public let types, ages: [Group]
    public let duplicateLinks, skipped, metadataErrors: Int
}

public struct Group: Encodable {
    public let name: String
    public private(set) var count = 0
    public private(set) var size: Int64 = 0
    public private(set) var allocated: Int64 = 0

    mutating func add(_ info: DLInfo) {
        count += 1
        size += info.size
        allocated += info.allocated
    }
}

public struct LargeFile: Encodable {
    public let path: String
    public let size, allocated: Int64
    public let parent: Int
    public let modified: Int64
    public let hidden: Bool
    public let key: String

    init(_ info: DLInfo, name: String, in folder: String, parent: Int) {
        path = folder + (folder.hasSuffix("/") ? "" : "/") + name
        self.parent = parent
        size = info.size
        allocated = info.allocated
        modified = info.modified
        hidden = info.hidden != 0
        key = FileKey(info).label
    }
}

// Only keep paths for the largest N files, with the smallest candidate at the root.
private struct Largest {
    let limit: Int
    var heap: [LargeFile] = []

    static func precedes(_ a: LargeFile, _ b: LargeFile) -> Bool {
        if a.allocated != b.allocated { return a.allocated < b.allocated }
        if a.size != b.size { return a.size < b.size }
        return a.path > b.path
    }

    mutating func consider(_ info: DLInfo, name: String, in folder: String, parent: Int) {
        guard limit > 0 else { return }
        if heap.count == limit && info.allocated < heap[0].allocated { return }
        let file = LargeFile(info, name: name, in: folder, parent: parent)
        if heap.count < limit {
            var i = heap.count
            heap.append(file)
            while i > 0 {
                let p = (i - 1) / 2
                guard Self.precedes(heap[i], heap[p]) else { break }
                heap.swapAt(i, p)
                i = p
            }
        } else if Self.precedes(heap[0], file) {
            heap[0] = file
            var i = 0
            while i * 2 + 1 < heap.count {
                var child = i * 2 + 1
                if child + 1 < heap.count && Self.precedes(heap[child + 1], heap[child]) { child += 1 }
                guard Self.precedes(heap[child], heap[i]) else { break }
                heap.swapAt(i, child)
                i = child
            }
        }
    }
}

/// Read-only snapshot. The scanner owns the tree and only exports values to clients.
public final class DiskScan {
    private var nodes: [Node] = []
    private var expected: [FileKey] = []
    private var ids: [ObjectIdentifier: Int] = [:]
    private var largest: Largest
    private var types: [String: Group] = [:]
    private static let ageLimits: [Int64] = [7, 30, 91, 182, 365, 730, 1826]
    private var ages = ["Last 7 days", "1–4 weeks", "1–3 months", "3–6 months", "6–12 months",
                        "1–2 years", "2–5 years", "Over 5 years"].map { Group(name: $0) }
    private var duplicateLinks = 0
    private var skipped = 0
    private var metadataErrors = 0

    private init(top: Int) { largest = Largest(limit: top) }

    public static func scan(_ path: String, top: Int = 100,
                            progress: (ProgressUpdate) -> Bool = { _ in true }) throws -> DiskScan {
        guard (0...2000).contains(top) else { throw ScanError.invalidLimit }
        guard !path.utf8.contains(0), let absolute = dl_absolute(path) else { throw ScanError.invalidRoot }
        defer { dl_free(absolute) }
        let scan = DiskScan(top: top)
        try scan.walk(String(cString: absolute), progress: progress)
        return scan
    }

    private func walk(_ rootPath: String, progress: (ProgressUpdate) -> Bool) throws {
        let root = Node(name: rootPath.split(separator: "/").last.map(String.init) ?? rootPath, parent: nil)
        root.rootPath = rootPath
        nodes = [root]
        ids[root.id] = 0
        var branches = [LiveBranch(name: "[Files]")]
        var ancestor = [0]
        var lastPreview = Date()
        var reading = rootPath
        var links = Set<FileKey>()
        var visited = Set<FileKey>()
        var files = 0, entries = 0
        var bytes: Int64 = 0
        let now = Int64(Date().timeIntervalSince1970)
        func report() throws {
            let showPreview = Date().timeIntervalSince(lastPreview) >= 0.35
            if showPreview { lastPreview = Date() }
            let preview = showPreview ? Array(branches.sorted { $0.allocated > $1.allocated }.prefix(100)) : nil
            if !progress(ProgressUpdate(files: files, folders: nodes.count - 1, allocated: bytes,
                                        reading: reading, branches: preview)) {
                throw ScanError.cancelled
            }
        }

        // Breadth first. Reopen by path and check the directory identity before
        // enumerating it. Only one directory handle is live, even on deep trees.
        var index = 0
        while index < nodes.count {
            let folder = nodes[index]
            let path = folder.path
            reading = path
            let id = index
            let branch = ancestor[id]
            index += 1
            var current = DLInfo()
            guard let cursor = dl_open(path, &current) else {
                if id == 0 { throw ScanError.invalidRoot }
                folder.unreadable = true
                continue
            }
            defer { dl_close(cursor) }
            if id == 0 {
                visited.insert(FileKey(current))
                expected.append(FileKey(current))
                try report()
            } else if FileKey(current) != expected[id] {
                folder.unreadable = true
                continue
            }
            folder.folderAllocated = current.allocated
            bytes += current.allocated
            if id > 0 { branches[branch].allocated += current.allocated }
            while true {
                var info = DLInfo()
                var raw: UnsafePointer<CChar>?
                let status = dl_next(cursor, &info, &raw)
                if status == 0 { break }
                if status < 0 { folder.unreadable = true; break }
                entries += 1
                if entries.isMultiple(of: 1024) { try report() }
                guard status == 1, let raw, let name = String(validatingCString: raw) else {
                    metadataErrors += 1
                    continue
                }
                guard info.skipped == 0, current.device == info.device, current.mount_id == info.mount_id else {
                    skipped += 1
                    continue
                }
                let key = FileKey(info)
                if info.directory != 0 {
                    guard visited.insert(key).inserted else { skipped += 1; continue }
                    let child = Node(name: name, parent: folder)
                    child.hidden = info.hidden != 0
                    folder.children.append(child)
                    ids[child.id] = nodes.count
                    nodes.append(child)
                    expected.append(key)
                    if id == 0 {
                        ancestor.append(branches.count)
                        branches.append(LiveBranch(name: name))
                    } else {
                        ancestor.append(branch)
                    }
                    continue
                }
                if info.links > 1 && !links.insert(key).inserted {
                    folder.noteUncountedLink(key)
                    duplicateLinks += 1
                    continue
                }
                folder.ownFileCount += 1
                folder.ownSize += info.size
                folder.ownAllocated += info.allocated
                folder.ownNewest = max(folder.ownNewest, info.modified)
                files += 1
                bytes += info.allocated
                branches[branch].files += 1
                branches[branch].allocated += info.allocated
                branches[branch].size += info.size
                largest.consider(info, name: name, in: path, parent: id)
                let kind = info.symlink != 0 ? "Symbolic link" : Self.fileType(name)
                types[kind, default: Group(name: kind)].add(info)
                let days = max(0, now - info.modified) / 86_400
                let band = Self.ageLimits.firstIndex { days < $0 } ?? Self.ageLimits.count
                ages[band].add(info)
            }
        }
        for node in nodes.reversed() { node.finalize() }
        try report()
    }

    private static func fileType(_ name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "No extension" }
        let ext = name[name.index(after: dot)...]
        return ext.isEmpty || ext.utf8.count > 12 ? "No extension" : "." + ext.lowercased()
    }

    private func describe(_ node: Node) -> Folder {
        Folder(id: ids[node.id]!, parent: node.parent.flatMap { ids[$0.id] }, name: node.name, path: node.path,
               size: node.size, allocated: node.allocated, directSize: node.ownSize, directAllocated: node.ownAllocated,
               directoryAllocated: node.folderAllocated, files: node.fileCount, folders: node.folderCount,
               directFiles: node.ownFileCount, childCount: node.children.count,
               unreadable: node.unreadableCount, hidden: node.hidden)
    }

    public var summary: Summary {
        Summary(root: describe(nodes[0]), topFiles: largest.heap.sorted { Largest.precedes($1, $0) },
                types: types.values.sorted {
                    $0.allocated == $1.allocated ? $0.name < $1.name : $0.allocated > $1.allocated
                }, ages: ages, duplicateLinks: duplicateLinks, skipped: skipped, metadataErrors: metadataErrors)
    }

    public func folder(_ id: Int) -> Folder? {
        nodes.indices.contains(id) ? describe(nodes[id]) : nil
    }

    public var folderCount: Int { nodes.count }

    public func outline(_ range: Range<Int>) -> [Branch] {
        range.clamped(to: nodes.indices).map { id in
            let n = nodes[id]
            return Branch(name: n.name, key: expected[id].label,
                          parent: n.parent.flatMap { ids[$0.id] } ?? -1,
                          files: n.fileCount, folders: n.folderCount, directFiles: n.ownFileCount,
                          unreadable: n.unreadableCount, size: n.size, allocated: n.allocated,
                          directSize: n.ownSize, directAllocated: n.ownAllocated,
                          modified: n.newest, hidden: n.hidden)
        }
    }

    /// Re-read a single directory for Details or Search. Do not follow a
    /// directory that has been replaced since the scan. No file contents are read.
    @discardableResult
    public func visitFiles(in id: Int, matching query: String = "",
                           _ visit: (LargeFile) throws -> Void) rethrows -> Bool {
        guard nodes.indices.contains(id) else { return false }
        let path = nodes[id].path
        var current = DLInfo()
        guard let cursor = dl_open(path, &current) else { return false }
        defer { dl_close(cursor) }
        guard FileKey(current) == expected[id] else { return false }
        var complete = true
        while true {
            var info = DLInfo()
            var raw: UnsafePointer<CChar>?
            let status = dl_next(cursor, &info, &raw)
            if status <= 0 { return status == 0 && complete }
            guard status == 1, let raw, let name = String(validatingCString: raw) else {
                complete = false
                continue
            }
            guard info.directory == 0, info.skipped == 0, info.device == current.device,
                  info.mount_id == current.mount_id,
                  query.isEmpty || name.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            else { continue }
            try visit(LargeFile(info, name: name, in: path, parent: id))
        }
    }

    /// The desktop requests another batch only while this query is current.
    public func fileMatches(_ text: String, startingAt start: Int) -> (files: [LargeFile], next: Int) {
        guard !text.isEmpty, nodes.indices.contains(start) else { return ([], -1) }
        var matches: [LargeFile] = []
        var i = start
        let deadline = Date().addingTimeInterval(0.12)
        func trim() {
            matches.sort { Largest.precedes($1, $0) }
            if matches.count > 500 { matches.removeLast(matches.count - 500) }
        }
        repeat {
            if nodes[i].ownFileCount > 0 || nodes[i].uncountedLinks != nil {
                visitFiles(in: i, matching: text) { file in
                    matches.append(file)
                    if matches.count == 1000 { trim() }
                }
            }
            i += 1
        } while i < nodes.count && Date() < deadline
        trim()
        return (matches, i == nodes.count ? -1 : i)
    }

    public func children(of id: Int, offset: Int = 0, limit: Int = 250) -> [Folder] {
        guard nodes.indices.contains(id), offset >= 0, limit > 0 else { return [] }
        return nodes[id].children.dropFirst(offset).prefix(limit).map(describe)
    }

    public func searchFolders(_ term: String, limit: Int = 200) -> [Folder] {
        guard !term.isEmpty, limit > 0 else { return [] }
        return nodes.dropFirst().lazy.filter {
            $0.name.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }.prefix(limit).map(describe)
    }
}
