import Foundation
import SQLite3

enum LibraryPage: String, CaseIterable, Identifiable, Sendable {
    case overview = "Overview"
    case files = "Inventory"
    case footprint = "Footprint"
    case duplicates = "Duplicates"
    case protection = "Protection"
    case compare = "Compare"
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
    var kind = 0, compareFilter = 0, offset = 0, sort = 0, minAgeDays = 0
    var minSize: Int64 = 0
    static let limit = 150
}

struct LibraryCompareRow: Identifiable, Sendable {
    enum Status: Int, Sendable {
        case onlyLeft = 0
        case onlyRight = 1
        case changed = 2
        case same = 3
        var label: String {
            switch self {
            case .onlyLeft: "Only on left"
            case .onlyRight: "Only on right"
            case .changed: "Different"
            case .same: "Matching"
            }
        }
    }
    let path: String
    let status: Status
    let leftSize: Int64?
    let rightSize: Int64?
    let leftModified: Int64?
    let rightModified: Int64?
    let leftHash: String
    let rightHash: String
    let verifiedMatch: Bool
    var id: String { path }
}

struct LibraryCompareReport: Sendable {
    var rows: [LibraryCompareRow] = []
    var more = false
    var onlyLeftCount: Int64 = 0, onlyLeftBytes: Int64 = 0
    var onlyRightCount: Int64 = 0, onlyRightBytes: Int64 = 0
    var changedCount: Int64 = 0, changedBytes: Int64 = 0
    var sameCount: Int64 = 0, sameBytes: Int64 = 0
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
        let cleanExt = q.ext.trimmingCharacters(in: CharacterSet(charactersIn: " .\t\n")).lowercased()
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

    // Read-only Drive A vs Drive B comparison by relative path (works offline).
    // Prefers verified SHA-256 when both sides have hashes; falls back to size + mtime.
    func compare(_ q: LibraryQuery, stop: ScanProgress = ScanProgress()) throws -> LibraryCompareReport {
        guard !q.source.isEmpty, !q.compareSource.isEmpty, q.source != q.compareSource else {
            return LibraryCompareReport()
        }
        let db = try connect()
        db.interruptWhenCancelled(stop)
        defer { withExtendedLifetime(stop) { db.clearInterrupt() } }
        try db.exec("BEGIN")
        var textFilter = ""
        var filterArgs: [Any] = []
        for word in q.text.split(whereSeparator: \.isWhitespace).prefix(12) {
            textFilter += " AND instr(lower(c.path),lower(?))>0"
            filterArgs.append(String(word))
        }
        let baseCTE = """
            WITH lhs AS (
              SELECT path,size,modified,coalesce(hash,'') AS hash FROM entries
              WHERE source=? AND fresh=1 AND kind IN (0,2) AND path<>''
            ),
            rhs AS (
              SELECT path,size,modified,coalesce(hash,'') AS hash FROM entries
              WHERE source=? AND fresh=1 AND kind IN (0,2) AND path<>''
            ),
            joined AS (
              SELECT l.path AS path,
                     l.size AS lsize, l.modified AS lmod, l.hash AS lhash,
                     r.size AS rsize, r.modified AS rmod, r.hash AS rhash,
                     CASE
                       WHEN r.path IS NULL THEN 0
                       WHEN l.hash<>'' AND r.hash<>'' THEN CASE WHEN l.hash=r.hash THEN 3 ELSE 2 END
                       WHEN l.size=r.size AND l.modified=r.modified THEN 3
                       ELSE 2
                     END AS status,
                     CASE WHEN l.hash<>'' AND r.hash<>'' AND l.hash=r.hash THEN 1 ELSE 0 END AS verified
              FROM lhs l LEFT JOIN rhs r ON r.path=l.path
              UNION ALL
              SELECT r.path AS path,
                     NULL AS lsize, NULL AS lmod, '' AS lhash,
                     r.size AS rsize, r.modified AS rmod, r.hash AS rhash,
                     1 AS status, 0 AS verified
              FROM rhs r LEFT JOIN lhs l ON l.path=r.path
              WHERE l.path IS NULL
            )
            """
        var out = LibraryCompareReport()
        let baseArgs: [Any] = [q.source, q.compareSource]
        let summarySQL = """
            \(baseCTE)
            SELECT c.status, count(*), coalesce(sum(coalesce(c.lsize, c.rsize, 0)), 0)
            FROM joined c WHERE 1=1 \(textFilter)
            GROUP BY c.status
            """
        let buckets = try db.read(summarySQL, baseArgs + filterArgs) {
            ($0.number(0), $0.number(1), $0.number(2))
        }
        for (status, count, totalBytes) in buckets {
            switch status {
            case 0:
                out.onlyLeftCount = count
                out.onlyLeftBytes = totalBytes
            case 1:
                out.onlyRightCount = count
                out.onlyRightBytes = totalBytes
            case 2:
                out.changedCount = count
                out.changedBytes = totalBytes
            case 3:
                out.sameCount = count
                out.sameBytes = totalBytes
            default: break
            }
        }
        var statusFilter = ""
        switch q.compareFilter {
        case 1: statusFilter = " AND c.status=0"
        case 2: statusFilter = " AND c.status=1"
        case 3: statusFilter = " AND c.status=2"
        case 4: statusFilter = " AND c.status=3"
        default: statusFilter = " AND c.status<>3"
        }
        let rowsSQL = """
            \(baseCTE)
            SELECT c.path,c.status,c.lsize,c.rsize,c.lmod,c.rmod,c.lhash,c.rhash,c.verified
            FROM joined c WHERE 1=1 \(textFilter) \(statusFilter)
            ORDER BY c.status ASC, max(coalesce(c.lsize,0),coalesce(c.rsize,0)) DESC, c.path
            LIMIT ? OFFSET ?
            """
        let rows = try db.read(rowsSQL, baseArgs + filterArgs + [LibraryQuery.limit + 1, q.offset]) { r in
            LibraryCompareRow(
                path: r.text(0),
                status: LibraryCompareRow.Status(rawValue: Int(r.number(1))) ?? .changed,
                leftSize: sqlite3_column_type(r.ptr, 2) == SQLITE_NULL ? nil : r.number(2),
                rightSize: sqlite3_column_type(r.ptr, 3) == SQLITE_NULL ? nil : r.number(3),
                leftModified: sqlite3_column_type(r.ptr, 4) == SQLITE_NULL ? nil : r.number(4),
                rightModified: sqlite3_column_type(r.ptr, 5) == SQLITE_NULL ? nil : r.number(5),
                leftHash: r.text(6),
                rightHash: r.text(7),
                verifiedMatch: r.number(8) > 0)
        }
        out.rows = rows
        if out.rows.count > LibraryQuery.limit {
            out.more = true
            out.rows.removeLast()
        }
        return out
    }

    func exportCompareCSV(_ q: LibraryQuery, to url: URL, progress: ScanProgress) throws -> Int {
        guard !q.source.isEmpty, !q.compareSource.isEmpty, q.source != q.compareSource else {
            throw LibraryError("Select two different sources to compare.")
        }
        let db = try connect()
        db.interruptWhenCancelled(progress)
        defer { withExtendedLifetime(progress) { db.clearInterrupt() } }
        try db.exec("BEGIN")
        let allSources = try sources(db)
        let leftName = allSources.first(where: { $0.id == q.source })?.name ?? q.source
        let rightName = allSources.first(where: { $0.id == q.compareSource })?.name ?? q.compareSource
        var filterSQL = ""
        var filterArgs: [Any] = [q.source, q.compareSource]
        for word in q.text.split(whereSeparator: \.isWhitespace).prefix(12) {
            filterSQL += " AND instr(lower(c.path),lower(?))>0"
            filterArgs.append(String(word))
        }
        switch q.compareFilter {
        case 1: filterSQL += " AND c.status=0"
        case 2: filterSQL += " AND c.status=1"
        case 3: filterSQL += " AND c.status=2"
        case 4: filterSQL += " AND c.status=3"
        default: filterSQL += " AND c.status<>3"
        }
        let cursor = try LibrarySQL.Statement(
            db,
            """
            WITH lhs AS (
              SELECT path,size,modified,coalesce(hash,'') AS hash FROM entries
              WHERE source=? AND fresh=1 AND kind IN (0,2) AND path<>''
            ),
            rhs AS (
              SELECT path,size,modified,coalesce(hash,'') AS hash FROM entries
              WHERE source=? AND fresh=1 AND kind IN (0,2) AND path<>''
            ),
            joined AS (
              SELECT l.path AS path,
                     l.size AS lsize, l.modified AS lmod, l.hash AS lhash,
                     r.size AS rsize, r.modified AS rmod, r.hash AS rhash,
                     CASE
                       WHEN r.path IS NULL THEN 0
                       WHEN l.hash<>'' AND r.hash<>'' THEN CASE WHEN l.hash=r.hash THEN 3 ELSE 2 END
                       WHEN l.size=r.size AND l.modified=r.modified THEN 3
                       ELSE 2
                     END AS status
              FROM lhs l LEFT JOIN rhs r ON r.path=l.path
              UNION ALL
              SELECT r.path AS path,
                     NULL AS lsize, NULL AS lmod, '' AS lhash,
                     r.size AS rsize, r.modified AS rmod, r.hash AS rhash,
                     1 AS status
              FROM rhs r LEFT JOIN lhs l ON l.path=r.path
              WHERE l.path IS NULL
            )
            SELECT c.status,c.path,c.lsize,c.lmod,c.lhash,c.rsize,c.rmod,c.rhash
            FROM joined c WHERE 1=1 \(filterSQL)
            ORDER BY c.status ASC, c.path
            """)
        try cursor.bind(filterArgs)
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).compare.partial")
        let fd = open(temp.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw LibraryError("Couldn’t create the comparison CSV.") }
        defer { try? FileManager.default.removeItem(at: temp) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var buffer = Data(
            "Status,Relative path,Left source,Left bytes,Left modified UTC,Left SHA-256,Right source,Right bytes,Right modified UTC,Right SHA-256\r\n"
                .utf8)
        let date = ISO8601DateFormatter()
        func ts(_ seconds: Int64?) -> String {
            guard let seconds, seconds > 0 else { return "" }
            return date.string(from: Date(timeIntervalSince1970: Double(seconds)))
        }
        var count = 0
        while try cursor.next() {
            if progress.isCancelled { throw CancellationError() }
            let statusLabel = (LibraryCompareRow.Status(rawValue: Int(cursor.number(0))) ?? .changed).label
            let lsize = sqlite3_column_type(cursor.ptr, 2) == SQLITE_NULL ? "" : cursor.text(2)
            let lmod = sqlite3_column_type(cursor.ptr, 3) == SQLITE_NULL ? nil : cursor.number(3)
            let rsize = sqlite3_column_type(cursor.ptr, 5) == SQLITE_NULL ? "" : cursor.text(5)
            let rmod = sqlite3_column_type(cursor.ptr, 6) == SQLITE_NULL ? nil : cursor.number(6)
            let fields = [
                statusLabel, cursor.text(1),
                leftName, lsize, ts(lmod), cursor.text(4),
                rightName, rsize, ts(rmod), cursor.text(7),
            ]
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
        try FileManager.default.moveItem(at: temp, to: url)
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
        try FileManager.default.moveItem(at: temp, to: url)
        return count
    }
    static func csvField(_ raw: String) -> String {
        let first = raw.drop(while: { $0.isWhitespace }).first
        let prefix = first.map { "=+-@".contains($0) } == true ? "'" : ""
        return "\"" + prefix + raw.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
