import Foundation
import SQLite3

enum LibraryPage: String, CaseIterable, Identifiable, Sendable {
    case overview = "Overview"
    case files = "Inventory"
    case footprint = "Footprint"
    case duplicates = "Duplicates"
    case protection = "Protection"
    case history = "History"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .overview: "square.grid.2x2"
        case .footprint: "chart.pie"
        case .files: "doc.text.magnifyingglass"
        case .duplicates: "square.on.square"
        case .protection: "shield"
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
    var source = "", text = "", section: String?, folder: String?, hash = ""
    var kind = 0, offset = 0, sort = 0
    static let limit = 150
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
        if protection { whereParts.append("e.kind IN(0,2) AND e.size>0 AND coalesce(c.devices,0)<2") }
        if q.page == .duplicates { whereParts.append("c.copies>1") }

        return (whereParts.joined(separator: " AND "), values)
    }
    private func inventoryOrder(_ q: LibraryQuery) -> String {
        switch q.sort {
        case 1: return "e.size DESC,e.rowid"
        case 2: return "e.path COLLATE NOCASE,e.rowid"
        case 3: return "e.modified DESC,e.rowid"
        default: return "e.disk DESC,e.rowid"
        }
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
