import Foundation
import SQLite3

enum LibraryPage: String, CaseIterable, Identifiable, Sendable {
    case overview = "Overview"
    case files = "Inventory"
    case footprint = "Footprint"
    case duplicates = "Duplicates"
    case protection = "Protection"
    case compare = "Compare"
    case peers = "Peers"
    case history = "History"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .overview: "square.grid.2x2"
        case .footprint: "chart.pie"
        case .files: "doc.text.magnifyingglass"
        case .duplicates: "square.on.square"
        case .protection: "shield"
        case .compare: "arrow.left.arrow.right"
        case .peers: "network"
        case .history: "clock.arrow.circlepath"
        }
    }
}

extension LibrarySnapshot {
    /// Only use the live, identity-checked mount. A snapshot or an old path may describe another disk.
    func inventory(for path: String, device: UInt64? = nil) -> LibraryQuery? {
        var match: LibraryQuery?
        var length = 0
        for source in sources {
            guard let root = source.onlinePath, !source.isRemote, !source.isImported else { continue }
            if let device, source.onlineDevice != device { continue }
            // The startup scanner sees /System/Volumes/Data/Users while Finder shows /Users.
            let candidate = device == nil ? path : ScanResult.path(path, inScanOf: root)
            guard let candidate else { continue }
            if candidate == root { return LibraryQuery(page: .files, source: source.id) }
            let prefix = root == "/" ? "/" : root + "/"
            guard prefix.count > length, candidate.hasPrefix(prefix) else { continue }
            length = prefix.count
            match = LibraryQuery(page: .files, source: source.id, folder: String(candidate.dropFirst(length)))
        }
        return match
    }
}

struct LibraryQuery: Equatable, Sendable {
    var page: LibraryPage = .footprint
    var source = "", compareSource = "", text = "", ext = "", section: String?, folder: String?, hash = ""
    var compareSources: [String] = []
    var kind = 0, compareFilter = 0, offset = 0, sort = 0, minAgeDays = 0
    var minSize: Int64 = 0
    static let limit = 150

    var effectiveCompareSources: [String] {
        var seen = Set<String>()
        let raw = compareSources.isEmpty ? [source, compareSource] : compareSources
        return raw.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}

struct LibraryCompareCell: Sendable {
    let sourceID: String
    let size: Int64?
    let modified: Int64?
    let hash: String
}

struct LibraryCompareRow: Identifiable, Sendable {
    enum Status: Int, Sendable {
        case onlyOne = 0
        case missingSome = 1
        case changed = 2
        case same = 3
        var label: String {
            switch self {
            case .onlyOne: "Only on 1 drive"
            case .missingSome: "Missing from some"
            case .changed: "Different"
            case .same: "Matching"
            }
        }
    }
    let path: String
    let status: Status
    let presentCount: Int
    let totalCount: Int
    let maxSize: Int64
    let verifiedMatch: Bool
    let cells: [LibraryCompareCell]
    var id: String { path }
}

struct LibraryCompareReport: Sendable {
    var sourceIDs: [String] = []
    var rows: [LibraryCompareRow] = []
    var more = false
    var totalMatches: Int64 = 0
    var onlyOneCount: Int64 = 0, onlyOneBytes: Int64 = 0
    var missingSomeCount: Int64 = 0, missingSomeBytes: Int64 = 0
    var changedCount: Int64 = 0, changedBytes: Int64 = 0
    var sameCount: Int64 = 0, sameBytes: Int64 = 0
    var missingBySource: [String: Int64] = [:]
    var uniqueBySource: [String: Int64] = [:]
    // Convenience fields when comparing exactly two drives (index 0 = left, index 1 = right).
    var onlyLeftCount: Int64 = 0, onlyLeftBytes: Int64 = 0
    var onlyRightCount: Int64 = 0, onlyRightBytes: Int64 = 0
}

struct LibraryFile: Identifiable, Sendable {
    let id: Int64, source: String, path: String, kind: Int64, size: Int64, disk: Int64, modified: Int64
    let fresh: Bool, hash: String, checked: Int64, copies: Int64, devices: Int64
    let original: String
    var type: String { ["File", "Folder", "Cloud file", "Cloud folder", "Symbolic link"][Int(kind)] }
    var folder: Bool { kind == 1 || kind == 3 }
    var placeholder: Bool { kind == 2 || kind == 3 }
    var name: String { (path as NSString).lastPathComponent }
}

struct LibraryReport: Sendable {
    var rows: [LibraryFile] = []
    var more = false
    var matches: Int64 = 0
    var checked: Int64 = 0, unique: Int64 = 0, extra: Int64 = 0, multiple: Int64 = 0
    var uncertain: Int64 = 0, exposed: Int64 = 0, protected: Int64 = 0
}

extension LibraryStore {
    // Use FTS trigram LIKE for ordinary terms. Treat user-supplied SQL wildcards
    // literally, and never evaluate user text as an FTS expression.
    func report(_ q: LibraryQuery, stop: ScanProgress = ScanProgress()) throws -> LibraryReport {
        let db = try connect()
        db.interruptWhenCancelled(stop)
        defer { withExtendedLifetime(stop) { db.clearInterrupt() } }
        try db.exec("BEGIN")
        var output = LibraryReport()
        let protection = q.page == .protection
        let evidence = protection || q.page == .duplicates
        let key = evidence ? "e.eid" : "e.rowid"
        let args: [Any] = q.source.isEmpty ? [] : [q.source]
        // Failure of one disk affects all of its roots, even on different partitions.
        let location =
            protection
            ? """
            e.source IN (SELECT r.id FROM sources r JOIN sources selected ON selected.id=?
            WHERE r.volume=selected.volume OR (selected.device<>'' AND r.device=selected.device))
            """ : "e.source=?"
        let scope = q.source.isEmpty ? "" : " AND " + location
        if evidence {
            let coverageSQL = try LibrarySQL.reportQuery("coverage", scope: scope)
            let stats = try db.read(coverageSQL, args) { r in
                (r.number(0), r.number(1), r.number(2), r.number(3), r.number(4), r.number(5))
            }
            if let t = stats.first {
                (output.unique, output.extra, output.checked, output.multiple, output.exposed, output.protected) = t
            }
            let uncertainSQL = try LibrarySQL.reportQuery("uncertain", scope: scope)
            output.uncertain = try db.scalar(uncertainSQL, args)
        }
        var (condition, values) = fileFilter(q, location: location, key: key)
        if !evidence {
            output.matches = try db.scalar("SELECT count(*) FROM entries e WHERE " + condition, values)
        }
        let join =
            evidence
            ? """
            LEFT JOIN contents c ON c.hash=e.hash AND c.size=e.size
            """ : ""
        let order =
            q.page == .duplicates
            ? "e.size DESC,e.hash,e.path,e.eid"
            : protection
                ? "c.devices DESC,e.size DESC,e.eid" : inventoryOrder(q)
        values.append(LibraryQuery.limit + 1)
        values.append(q.offset)
        output.rows = try db.read(
            """
            SELECT \(key),e.source,e.path,e.kind,e.size,e.disk,e.modified,e.fresh,e.hash,e.checked,
                   \(evidence ? "coalesce(c.copies,0),coalesce(c.devices,0)" : "0,0")
            ,e.original FROM \(evidence ? "owners" : "entries") e \(join)
            WHERE \(condition)
            ORDER BY \(order) LIMIT ? OFFSET ?
            """, values
        ) { r in
            LibraryFile(
                id: r.number(0), source: r.text(1), path: r.text(2), kind: r.number(3),
                size: r.number(4), disk: r.number(5), modified: r.number(6), fresh: r.number(7) > 0,
                hash: r.text(8), checked: r.number(9), copies: r.number(10), devices: r.number(11), original: r.text(12)
            )
        }
        if output.rows.count > LibraryQuery.limit {
            output.more = true
            output.rows.removeLast()
        }
        return output
    }

    private func fileFilter(_ q: LibraryQuery, location: String = "e.source=?", key: String = "e.rowid") -> (
        String, [Any]
    ) {
        let protection = q.page == .protection
        var whereParts = ["e.path<>''"]
        var values: [Any] = []
        if q.page == .files, !q.source.isEmpty, q.section == nil {
            // A wider scan can contain previously catalogued folders. Each
            // keeps its own relative paths, labels, verification and history.
            var own = "e.source=?"
            values.append(q.source)
            if let folder = q.folder {
                own += " AND e.path>=? AND e.path<?"
                values += [folder + "/", folder + "0"]
            }
            whereParts.append("""
                ((\(own)) OR e.source IN (
                  SELECT child.id FROM sources child JOIN
                    (SELECT id,volume,CASE WHEN ?='' THEN base WHEN base='' THEN ? ELSE base||'/'||? END AS root
                     FROM sources WHERE id=? AND origin='') parent
                  ON child.volume=parent.volume
                  WHERE child.id<>parent.id AND child.origin='' AND
                    (parent.root='' OR child.base=parent.root OR
                     (child.base>=parent.root||'/' AND child.base<parent.root||'0'))))
                """)
            let folder = q.folder ?? ""
            values += [folder, folder, folder, q.source]
        } else if !q.source.isEmpty {
            whereParts.append(location)
            values.append(q.source)
        }
        if let folder = q.folder, q.page != .files || q.source.isEmpty || q.section != nil {
            // Binary prefix range on (source,path). The byte following / is 0.
            whereParts.append("e.path>=? AND e.path<?")
            values += [folder + "/", folder + "0"]
        }
        if let section = q.section {
            whereParts.append("e.section=?")
            values.append(section)
        }
        if !q.hash.isEmpty {
            whereParts.append("e.hash=?")
            values.append(q.hash)
        }
        for word in q.text.split(whereSeparator: \.isWhitespace).prefix(12) {
            if word.contains("%") || word.contains("_") {
                whereParts.append("instr(lower(e.path),lower(?))>0")
                values.append(String(word))
            } else {
                whereParts.append("\(key) IN (SELECT rowid FROM paths WHERE path LIKE ?)")
                values.append("%" + word + "%")
            }
        }
        if q.kind == 1 { whereParts.append("e.kind=0") }
        if q.kind == 2 { whereParts.append("e.kind IN (2,3)") }
        if q.kind == 3 { whereParts.append("e.kind IN (1,3)") }
        if q.kind == 4 { whereParts.append("e.fresh=0") }
        if q.kind == 5 { whereParts.append("e.hash IS NULL") }
        if q.kind == 6 { whereParts.append("c.devices=1") }
        if q.minSize > 0 {
            whereParts.append("e.kind IN (0,2) AND e.size>=?")
            values.append(q.minSize)
        }
        if q.minAgeDays > 0 {
            let cutoff = Int64(Date().timeIntervalSince1970) - Int64(q.minAgeDays) * 86_400
            whereParts.append("e.kind IN (0,2) AND e.modified>0 AND e.modified<=?")
            values.append(cutoff)
        }
        let cleanExt = q.ext.trimmingCharacters(in: CharacterSet(charactersIn: " *.\t\n")).lowercased()
        if !cleanExt.isEmpty {
            whereParts.append("e.kind IN (0,2) AND lower(substr(e.path, -?))=?")
            let suffix = "." + cleanExt
            values.append(suffix.count)
            values.append(suffix)
        }
        if protection { whereParts.append("e.kind IN(0,2) AND e.size>0 AND coalesce(c.devices,0)<2") }
        if q.page == .duplicates { whereParts.append("c.copies>1") }

        return (whereParts.joined(separator: " AND "), values)
    }
    private func inventoryOrder(_ q: LibraryQuery) -> String {
        switch q.sort {
        case 1: return "e.size DESC,e.rowid"
        case 2: return "e.path COLLATE NOCASE,e.rowid"
        case 3: return "e.modified DESC,e.rowid"
        case 4: return "coalesce(e.checked,0) DESC,e.rowid"
        default: return "e.disk DESC,e.rowid"
        }
    }

    // Single-pass streaming comparison across 2 or more drives by relative path (works offline).
    // Uses verified SHA-256 whenever hashes are present; falls back to size + modified time.
    private static func classifyCompare(
        path: String,
        sourceIDs: [String],
        entriesBySource: [String: (size: Int64, modified: Int64, hash: String)]
    ) -> LibraryCompareRow {
        var cells: [LibraryCompareCell] = []
        cells.reserveCapacity(sourceIDs.count)
        var present: [(size: Int64, modified: Int64, hash: String)] = []
        var maxSize: Int64 = 0
        for id in sourceIDs {
            if let item = entriesBySource[id] {
                cells.append(LibraryCompareCell(sourceID: id, size: item.size, modified: item.modified, hash: item.hash))
                present.append(item)
                if item.size > maxSize { maxSize = item.size }
            } else {
                cells.append(LibraryCompareCell(sourceID: id, size: nil, modified: nil, hash: ""))
            }
        }
        let status: LibraryCompareRow.Status
        var verifiedMatch = false
        if present.count <= 1 {
            status = .onlyOne
        } else if present.count < sourceIDs.count {
            status = .missingSome
        } else {
            let hashes = Set(present.map(\.hash).filter { !$0.isEmpty })
            if hashes.count > 1 {
                status = .changed
            } else if present.allSatisfy({ !$0.hash.isEmpty }) {
                status = .same
                verifiedMatch = true
            } else {
                let first = present[0]
                let allMetaMatch = present.dropFirst().allSatisfy {
                    $0.size == first.size && $0.modified == first.modified
                }
                status = allMetaMatch ? .same : .changed
            }
        }
        return LibraryCompareRow(
            path: path,
            status: status,
            presentCount: present.count,
            totalCount: sourceIDs.count,
            maxSize: maxSize,
            verifiedMatch: verifiedMatch,
            cells: cells)
    }

    private static func matchesCompareFilter(_ status: LibraryCompareRow.Status, filter: Int) -> Bool {
        switch filter {
        case 1: return status == .onlyOne
        case 2: return status == .missingSome
        case 3: return status == .changed
        case 4: return status == .same
        default: return status != .same
        }
    }

    private func streamCompare(
        db: LibrarySQL,
        sourceIDs: [String],
        text: String,
        progress: ScanProgress,
        visit: (LibraryCompareRow) throws -> Void
    ) throws {
        let placeholders = Array(repeating: "?", count: sourceIDs.count).joined(separator: ",")
        var args: [Any] = sourceIDs
        var whereSQL = "source IN (\(placeholders)) AND fresh=1 AND kind IN (0,2) AND path<>''"
        for word in text.split(whereSeparator: \.isWhitespace).prefix(12) {
            whereSQL += " AND instr(lower(path),lower(?))>0"
            args.append(String(word))
        }
        let cursor = try LibrarySQL.Statement(
            db,
            """
            SELECT path,source,size,modified,coalesce(hash,'') FROM entries
            WHERE \(whereSQL)
            ORDER BY path,source
            """)
        try cursor.bind(args)
        var currentPath: String?
        var bucket: [String: (size: Int64, modified: Int64, hash: String)] = [:]
        func flush() throws {
            guard let path = currentPath else { return }
            try visit(Self.classifyCompare(path: path, sourceIDs: sourceIDs, entriesBySource: bucket))
            bucket.removeAll(keepingCapacity: true)
        }
        while try cursor.next() {
            if progress.isCancelled { throw CancellationError() }
            let path = cursor.text(0)
            if currentPath != nil && currentPath != path {
                try flush()
            }
            currentPath = path
            bucket[cursor.text(1)] = (cursor.number(2), cursor.number(3), cursor.text(4))
        }
        try flush()
    }

    func compare(_ q: LibraryQuery, stop: ScanProgress = ScanProgress()) throws -> LibraryCompareReport {
        let sourceIDs = q.effectiveCompareSources
        guard sourceIDs.count >= 2 else { return LibraryCompareReport() }
        let db = try connect()
        db.interruptWhenCancelled(stop)
        defer { withExtendedLifetime(stop) { db.clearInterrupt() } }
        try db.exec("BEGIN")
        var out = LibraryCompareReport(sourceIDs: sourceIDs)
        for id in sourceIDs {
            out.missingBySource[id] = 0
            out.uniqueBySource[id] = 0
        }
        let topLimit = max(0, q.offset) + LibraryQuery.limit
        let pruneThreshold = max(topLimit * 2, 1024)
        func comesBefore(_ a: LibraryCompareRow, _ b: LibraryCompareRow) -> Bool {
            if a.status != b.status { return a.status.rawValue < b.status.rawValue }
            if a.maxSize != b.maxSize { return a.maxSize > b.maxSize }
            return a.path < b.path
        }
        var filtered: [LibraryCompareRow] = []
        var totalMatches: Int64 = 0
        try streamCompare(db: db, sourceIDs: sourceIDs, text: q.text, progress: stop) { row in
            switch row.status {
            case .onlyOne:
                out.onlyOneCount += 1
                out.onlyOneBytes += row.maxSize
                if let only = row.cells.first(where: { $0.size != nil }) {
                    out.uniqueBySource[only.sourceID, default: 0] += 1
                    if sourceIDs.count == 2 {
                        if only.sourceID == sourceIDs[0] {
                            out.onlyLeftCount += 1
                            out.onlyLeftBytes += row.maxSize
                        } else if only.sourceID == sourceIDs[1] {
                            out.onlyRightCount += 1
                            out.onlyRightBytes += row.maxSize
                        }
                    }
                }
            case .missingSome:
                out.missingSomeCount += 1
                out.missingSomeBytes += row.maxSize
            case .changed:
                out.changedCount += 1
                out.changedBytes += row.maxSize
            case .same:
                out.sameCount += 1
                out.sameBytes += row.maxSize
            }
            for cell in row.cells where cell.size == nil {
                out.missingBySource[cell.sourceID, default: 0] += 1
            }
            if Self.matchesCompareFilter(row.status, filter: q.compareFilter) {
                totalMatches += 1
                filtered.append(row)
                if filtered.count > pruneThreshold {
                    filtered.sort(by: comesBefore)
                    filtered.removeSubrange(topLimit...)
                }
            }
        }
        out.totalMatches = totalMatches
        filtered.sort(by: comesBefore)
        if filtered.count > topLimit {
            filtered.removeSubrange(topLimit...)
        }
        let start = min(max(0, q.offset), filtered.count)
        let end = min(start + LibraryQuery.limit, filtered.count)
        out.rows = Array(filtered[start..<end])
        out.more = Int64(end) < totalMatches
        return out
    }

    func exportCompareCSV(_ q: LibraryQuery, to url: URL, progress: ScanProgress) throws -> Int {
        let sourceIDs = q.effectiveCompareSources
        guard sourceIDs.count >= 2 else {
            throw LibraryError("Select at least two different sources to compare.")
        }
        let db = try connect()
        db.interruptWhenCancelled(progress)
        defer { withExtendedLifetime(progress) { db.clearInterrupt() } }
        try db.exec("BEGIN")
        let allSources = try sources(db)
        let rawNames = sourceIDs.map { id in allSources.first(where: { $0.id == id })?.name ?? id }
        var nameCounts: [String: Int] = [:]
        for name in rawNames { nameCounts[name, default: 0] += 1 }
        let names = zip(sourceIDs, rawNames).map { id, name in
            guard (nameCounts[name] ?? 0) > 1 else { return name }
            let code = allSources.first(where: { $0.id == id })?.code ?? String(id.prefix(6)).uppercased()
            return "\(name) [\(code)]"
        }
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).compare.partial")
        let fd = open(temp.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw LibraryError("Couldn’t create the comparison CSV.") }
        defer { try? FileManager.default.removeItem(at: temp) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var headerFields = ["Status", "Present", "Relative path"]
        for name in names {
            headerFields += ["\(name) bytes", "\(name) modified UTC", "\(name) SHA-256"]
        }
        var buffer = Data((headerFields.map(Self.csvField).joined(separator: ",") + "\r\n").utf8)
        let date = ISO8601DateFormatter()
        func ts(_ seconds: Int64?) -> String {
            guard let seconds, seconds > 0 else { return "" }
            return date.string(from: Date(timeIntervalSince1970: Double(seconds)))
        }
        var count = 0
        try streamCompare(db: db, sourceIDs: sourceIDs, text: q.text, progress: progress) { row in
            guard Self.matchesCompareFilter(row.status, filter: q.compareFilter) else { return }
            var fields = [row.status.label, "\(row.presentCount)/\(row.totalCount)", row.path]
            for cell in row.cells {
                fields += [cell.size.map(String.init) ?? "", ts(cell.modified), cell.hash]
            }
            buffer.append(Data((fields.map(Self.csvField).joined(separator: ",") + "\r\n").utf8))
            if buffer.count >= 262_144 {
                try file.write(contentsOf: buffer)
                buffer.removeAll(keepingCapacity: true)
            }
            count += 1
        }
        if progress.isCancelled { throw CancellationError() }
        try file.write(contentsOf: buffer)
        try file.close()
        try LibraryStore.commitFile(from: temp, to: url)
        return count
    }

    // One read transaction and one streaming cursor across the entire filter.
    // Never export a single displayed page as if it were the inventory.
    func exportCSV(_ q: LibraryQuery, to url: URL, progress: ScanProgress) throws -> Int {
        guard q.page == .files else { throw LibraryError("Select Inventory to export.") }
        let db = try connect()
        db.interruptWhenCancelled(progress)
        defer { withExtendedLifetime(progress) { db.clearInterrupt() } }
        try db.exec("BEGIN")
        let (filter, args) = fileFilter(q)
        let cursor = try LibrarySQL.Statement(
            db,
            """
            SELECT s.name,s.path,e.path,e.kind,e.size,e.disk,e.modified,s.scanned,e.fresh,
              coalesce(l.title,nullif(s.project,''),nullif(e.section,''),s.name),
              s.place,s.device,e.hash,e.checked,e.original,s.id
            FROM entries e JOIN sources s ON s.id=e.source
            LEFT JOIN labels l ON l.source=e.source AND l.section=e.section
            WHERE \(filter) ORDER BY \(inventoryOrder(q))
            """)
        try cursor.bind(args)
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).csv.partial")
        let fd = open(temp.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw LibraryError("Couldn’t create the inventory CSV.") }
        defer { try? FileManager.default.removeItem(at: temp) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var buffer = Data(
            "Source,Full path,Relative path,Kind,Logical bytes,Allocated bytes,Modified UTC,Indexed UTC,Status,Project,Location,Physical disk ID,SHA-256 (Base64),Verified UTC,Item ID,Source ID\r\n"
                .utf8)
        let date = ISO8601DateFormatter()
        func timestamp(_ seconds: Int64) -> String {
            seconds > 0 ? date.string(from: Date(timeIntervalSince1970: Double(seconds))) : ""
        }
        var count = 0
        while try cursor.next() {
            if progress.isCancelled { throw CancellationError() }
            let root = cursor.text(1)
            let rel = cursor.text(2)
            let path = root + (root.hasSuffix("/") || root.hasSuffix(":") ? "" : "/") + rel
            let type = ["File", "Folder", "Cloud file", "Cloud folder", "Symbolic link"][Int(cursor.number(3))]
            let fields = [
                cursor.text(0), path, rel, type, cursor.text(4), cursor.text(5), timestamp(cursor.number(6)),
                timestamp(cursor.number(7) / 1000), cursor.number(8) == 1 ? "Indexed" : "Previously seen",
                cursor.text(9), cursor.text(10), cursor.text(11), cursor.text(12), timestamp(cursor.number(13)),
                cursor.text(14), cursor.text(15),
            ]
            let line = fields.map(Self.csvField).joined(separator: ",") + "\r\n"
            buffer.append(contentsOf: line.utf8)
            if buffer.count >= 262144 {
                try file.write(contentsOf: buffer)
                buffer.removeAll(keepingCapacity: true)
            }
            count += 1
            progress.add(files: 1, folders: 0, bytes: 0, currentPath: rel)
        }
        if progress.isCancelled { throw CancellationError() }
        try file.write(contentsOf: buffer)
        try file.close()
        try LibraryStore.commitFile(from: temp, to: url)
        return count
    }
    static func csvField(_ raw: String) -> String {
        let first = raw.drop(while: { $0.isWhitespace }).first
        let prefix = first.map { "=+-@".contains($0) } == true ? "'" : ""
        return "\"" + prefix + raw.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
