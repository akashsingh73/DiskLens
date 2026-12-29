import Foundation
import SQLite3

struct LibraryError: LocalizedError {
    let message: String
    let needsPassphrase: Bool
    init(_ message: String, needsPassphrase: Bool = false) {
        self.message = message
        self.needsPassphrase = needsPassphrase
    }
    var errorDescription: String? { message }
}

// One connection per operation, confined to its disk thread. During traversal the
// scanner's bounded batches share just one prepared statement under a lock.
final class LibrarySQL {
    fileprivate let db: OpaquePointer
    let url: URL

    init(_ url: URL) throws {
        self.url = url
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var ptr: OpaquePointer?
        guard
            sqlite3_open_v2(url.path, &ptr, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
                == SQLITE_OK,
            let ptr
        else {
            sqlite3_close(ptr)
            throw LibraryError("Couldn’t open the library at \(url.path).")
        }
        db = ptr
        sqlite3_busy_timeout(db, 4500)
        try exec("PRAGMA foreign_keys=ON; PRAGMA temp_store=FILE; PRAGMA synchronous=NORMAL; PRAGMA cache_size=-16384;")
        let version = try scalar("PRAGMA user_version")
        guard version <= 2 else { throw LibraryError("A newer DiskLens is needed to open this library.") }
        if version == 0 {
            try exec("PRAGMA journal_mode=WAL")
            try transaction {
                try script("schema")
                // Keep a compact substring index. The source text lives in entries.
                try exec(
                    """
                    CREATE VIRTUAL TABLE IF NOT EXISTS paths USING fts5(path,content='entries',tokenize='trigram',detail=none);
                    CREATE TRIGGER IF NOT EXISTS index_path AFTER INSERT ON entries BEGIN
                      INSERT INTO paths(rowid,path) VALUES(new.rowid,new.path);
                    END;
                    CREATE TRIGGER IF NOT EXISTS forget_path AFTER DELETE ON entries BEGIN
                      INSERT INTO paths(paths,rowid,path) VALUES('delete',old.rowid,old.path);
                    END;
                    """)
            }
        } else if version == 1 {
            try transaction {
                try script("migrate_v2")
            }
        }
    }

    deinit { sqlite3_close_v2(db) }

    func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw error }
    }

    func script(_ name: String) throws {
        guard let resource = Bundle.main.url(forResource: name, withExtension: "sql", subdirectory: "Library") else {
            throw LibraryError("Missing Library/\(name).sql. Rebuild the app with its resources.")
        }
        try exec(String(contentsOf: resource, encoding: .utf8))
    }

    static func reportQuery(_ name: String, scope: String) throws -> String {
        guard let resource = Bundle.main.url(forResource: "reports", withExtension: "sql", subdirectory: "Library")
        else {
            throw LibraryError("Missing Library/reports.sql. Rebuild the app with its resources.")
        }
        let marker = "-- @\(name)"
        let content = try String(contentsOf: resource, encoding: .utf8)
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
        var capturing = false
        var collected: [Substring] = []
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("-- @") {
                if capturing { break }
                capturing = trimmed == marker
                continue
            }
            if capturing && !trimmed.hasPrefix("--") {
                collected.append(line)
            }
        }
        var sql = collected.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if sql.hasSuffix(";") { sql.removeLast() }
        guard !sql.isEmpty else { throw LibraryError("Missing report query \(name) in Library/reports.sql.") }
        return sql.replacingOccurrences(of: "{{SCOPE}}", with: scope)
    }

    func transaction(_ body: () throws -> Void) throws {
        try exec("BEGIN IMMEDIATE")
        do {
            try body()
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    var error: LibraryError { LibraryError(String(cString: sqlite3_errmsg(db))) }

    final class Statement {
        let connection: LibrarySQL
        let ptr: OpaquePointer
        init(_ db: LibrarySQL, _ sql: String) throws {
            var raw: OpaquePointer?
            guard sqlite3_prepare_v2(db.db, sql, -1, &raw, nil) == SQLITE_OK, let raw else { throw db.error }
            ptr = raw
            connection = db
        }
        deinit { sqlite3_finalize(ptr) }
        func bind(_ args: [Any]) throws {
            sqlite3_reset(ptr)
            guard sqlite3_bind_parameter_count(ptr) == args.count else { throw LibraryError("Invalid library query.") }
            for (i, arg) in args.enumerated() {
                let n = Int32(i + 1)
                let result: Int32
                switch arg {
                case let v as String:
                    result = sqlite3_bind_text(ptr, n, v, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                case let v as Int64: result = sqlite3_bind_int64(ptr, n, v)
                case let v as Int: result = sqlite3_bind_int64(ptr, n, Int64(v))
                case is NSNull: result = sqlite3_bind_null(ptr, n)
                default: throw LibraryError("Unknown library field.")
                }
                if result != SQLITE_OK { throw connection.error }
            }
        }
        func next() throws -> Bool {
            switch sqlite3_step(ptr) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            default: throw connection.error
            }
        }
        func run(_ args: [Any]) throws {
            try bind(args)
            _ = try next()
        }
        func text(_ i: Int32) -> String {
            sqlite3_column_text(ptr, i).map { String(cString: $0) } ?? ""
        }
        func number(_ i: Int32) -> Int64 { sqlite3_column_int64(ptr, i) }
    }

    func write(_ sql: String, _ args: [Any] = []) throws { try Statement(self, sql).run(args) }
    func read<T>(_ sql: String, _ args: [Any] = [], _ map: (Statement) throws -> T) throws -> [T] {
        let q = try Statement(self, sql)
        try q.bind(args)
        var rows: [T] = []
        while try q.next() { rows.append(try map(q)) }
        return rows
    }
    func scalar(_ sql: String, _ args: [Any] = []) throws -> Int64 {
        try read(sql, args) { $0.number(0) }.first ?? 0
    }
}

struct LibrarySource: Identifiable, Hashable, Sendable {
    var id = UUID().uuidString
    var name = "", place = "", project = "", device = ""
    var volume = "", base = "", identity = "", path = ""
    var capacity: Int64 = 0, scanned: Int64 = 0, gaps: Int64 = 0
    var origin = ""
    var onlinePath: String?
    // Session-only device number, for comparing a live scan with a resolved source.
    var onlineDevice: UInt64?
    var online: Bool { onlinePath != nil }
    var isRemote: Bool { origin.hasPrefix("remote:") }
    var isImported: Bool { origin.hasPrefix("snapshot:") }
    var code: String { String(id.prefix(6)).uppercased() }
    var location: String { place.isEmpty ? (onlinePath ?? path) : place }

    static func inspect(_ path: String) throws -> Self {
        var st = stat()
        guard lstat(path, &st) == 0, FileFacts(st).isDirectory, !FileFacts(st).isDataless else {
            throw LibraryError("Choose an available local folder or volume. Links and online-only folders are skipped.")
        }
        // Foundation shortens /private/var to /var, which would introduce a
        // symlink into a path later opened with O_NOFOLLOW_ANY.
        guard let real = realpath(path, nil) else { throw LibraryError("Cannot resolve the source folder.") }
        defer { free(real) }
        let url = URL(fileURLWithPath: String(cString: real), isDirectory: true)
        let v = try url.resourceValues(forKeys: [
            .volumeURLKey, .volumeUUIDStringKey, .volumeTotalCapacityKey, .volumeNameKey,
        ])
        let mount = v.volume?.path ?? "/"
        // Finder and the startup scanner can see the same directory through different firmlinks.
        let data = "/System/Volumes/Data"
        let root = mount == "/" && url.path.hasPrefix(data + "/") ? data : mount
        let base = url.path == root ? "" : String(url.path.dropFirst(root == "/" ? 1 : root.count + 1))
        let label = base.isEmpty ? (v.volumeName ?? url.lastPathComponent) : url.lastPathComponent
        let media = v.volumeUUIDString?.lowercased() ?? "local:\(st.st_dev):\(mount)"
        // Birth time prevents a replaced folder with a reused inode inheriting a catalogue.
        let identity = "\(st.st_ino)-\(st.st_birthtimespec.tv_sec)-\(st.st_birthtimespec.tv_nsec)"
        return Self(
            name: label.isEmpty ? url.path : label, volume: media, base: base, identity: identity,
            path: url.path, capacity: Int64(v.volumeTotalCapacity ?? 0),
            onlinePath: url.path, onlineDevice: FileFacts(st).device)
    }

    func resolve(mounts: [String: [String]]) -> String? {
        resolvedSource(mounts: mounts)?.path
    }

    fileprivate func resolvedSource(mounts: [String: [String]]) -> Self? {
        guard !isRemote && !isImported else { return nil }
        let mounted = mounts[volume] ?? []
        guard mounted.count <= 1 else { return nil }  // cloned volumes
        let choices =
            [path] + mounted.map { base.isEmpty ? $0 : URL(fileURLWithPath: $0).appendingPathComponent(base).path }
        for candidate in choices {
            if let found = try? Self.inspect(candidate), found.volume == volume, found.identity == identity {
                return found
            }
        }
        return nil
    }

    static func mounts() -> [String: [String]] {
        var values: [String: [String]] = [:]
        for url in FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: [.volumeUUIDStringKey],
            options: [.skipHiddenVolumes]) ?? []
        {
            if let key = try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString {
                values[key.lowercased(), default: []].append(url.path)
            }
        }
        return values
    }
}

struct LibraryPart: Identifiable, Sendable {
    let source: String, section: String, project: String
    let files: Int64, disk: Int64, logical: Int64, placeholders: Int64
    var id: String { source + "/" + section }
}

struct LibraryHistory: Identifiable, Sendable {
    let id: Int64, source: String, scanned: Int64, files: Int64, disk: Int64, gaps: Int64
}

struct LibrarySnapshot: Sendable {
    var sources: [LibrarySource] = []
    var parts: [LibraryPart] = []
    var history: [LibraryHistory] = []
    struct Usage: Sendable {
        var files: Int64 = 0, logical: Int64 = 0, disk: Int64 = 0
        mutating func add(_ part: LibraryPart) {
            files += part.files
            logical += part.logical
            disk += part.disk
        }
    }
    private(set) var totals = Usage()
    private(set) var usage = [String: Usage]()
    private(set) var contained = [String: Set<String>]()
    mutating func summarize() {
        totals = Usage()
        usage.removeAll()
        contained.removeAll()
        // Per-location sizes include previously saved folders. The headline
        // total always comes from the disjoint sections, never these rollups.
        var roots = [String: [String: String]]()
        for source in sources where source.origin.isEmpty {
            roots[source.volume, default: [:]][source.base] = source.id
        }
        for source in sources where source.origin.isEmpty {
            var base = source.base
            while !base.isEmpty {
                base = base.lastIndex(of: "/").map { String(base[..<$0]) } ?? ""
                if let ancestor = roots[source.volume]?[base] {
                    contained[ancestor, default: []].insert(source.id)
                }
            }
        }
        for part in parts {
            totals.add(part)
            usage[part.source, default: Usage()].add(part)
        }
        let direct = usage
        for (ancestor, children) in contained {
            for child in children {
                guard let sub = direct[child] else { continue }
                usage[ancestor, default: Usage()].files += sub.files
                usage[ancestor, default: Usage()].logical += sub.logical
                usage[ancestor, default: Usage()].disk += sub.disk
            }
        }
    }
    var capacity: Int64 {
        Dictionary(grouping: sources, by: \.volume).values.reduce(0) { $0 + ($1.first?.capacity ?? 0) }
    }
}

struct LibraryStore: Sendable {
    let url: URL
    static var standard: Self {
        Self(url: HistoryStore.folderURL.appendingPathComponent("Library/catalogue.sqlite"))
    }
    func connect() throws -> LibrarySQL { try LibrarySQL(url) }

    func hasSavedSources() -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        var ptr: OpaquePointer?
        guard sqlite3_open_v2(url.path, &ptr, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let ptr else {
            sqlite3_close(ptr)
            return false
        }
        defer { sqlite3_close(ptr) }
        sqlite3_busy_timeout(ptr, 200)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(ptr, "SELECT EXISTS(SELECT 1 FROM sources)", -1, &stmt, nil) == SQLITE_OK, let stmt
        else { return false }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return false }
        return sqlite3_column_int64(stmt, 0) > 0
    }

    func sources(_ db: LibrarySQL) throws -> [LibrarySource] {
        try db.read(
            """
            SELECT id,name,place,project,device,volume,base,identity,path,capacity,scanned,gaps,origin
            FROM sources ORDER BY name COLLATE NOCASE,id
            """
        ) { r in
            LibrarySource(
                id: r.text(0), name: r.text(1), place: r.text(2), project: r.text(3), device: r.text(4),
                volume: r.text(5), base: r.text(6), identity: r.text(7), path: r.text(8), capacity: r.number(9),
                scanned: r.number(10), gaps: r.number(11), origin: r.text(12))
        }
    }

    func snapshot() throws -> LibrarySnapshot {
        let db = try connect()
        try db.exec("BEGIN")
        var result = LibrarySnapshot(sources: try sources(db))
        result.parts = try db.read(
            "SELECT source,section,project,files,disk,logical,placeholders FROM footprint ORDER BY disk DESC"
        ) {
            LibraryPart(
                source: $0.text(0), section: $0.text(1), project: $0.text(2), files: $0.number(3),
                disk: $0.number(4), logical: $0.number(5), placeholders: $0.number(6))
        }
        result.history = try db.read(
            """
            SELECT rowid,source,scanned,files,disk,gaps FROM history ORDER BY scanned DESC,rowid DESC
            """
        ) {
            LibraryHistory(
                id: $0.number(0), source: $0.text(1), scanned: $0.number(2), files: $0.number(3),
                disk: $0.number(4), gaps: $0.number(5))
        }
        try db.exec("COMMIT")
        result.summarize()
        let mounts = LibrarySource.mounts()
        for i in result.sources.indices {
            let current = result.sources[i].resolvedSource(mounts: mounts)
            result.sources[i].onlinePath = current?.path
            result.sources[i].onlineDevice = current?.onlineDevice
        }
        return result
    }

    func register(_ source: LibrarySource) throws {
        let db = try connect()
        try db.transaction { try insert(source, into: db) }
    }

    func insert(_ s: LibrarySource, into db: LibrarySQL) throws {
        for other in try sources(db) where other.volume == s.volume {
            func under(_ a: String, _ b: String) -> Bool {
                b.isEmpty || a == b || a.hasPrefix(b + "/")
            }
            if s.identity == other.identity || under(s.base, other.base) || under(other.base, s.base) {
                throw LibraryError(
                    "This selection overlaps “\(other.name)”. Refresh that source or choose a separate folder.")
            }
        }
        try insertRoot(s, into: db)
    }

    // A wider live scan can include existing roots. Its caller partitions rows by
    // source in the same transaction so no file is ever owned by two roots.
    func insertRoot(_ s: LibrarySource, into db: LibrarySQL) throws {
        try db.write(
            """
            INSERT INTO sources(id,name,place,project,device,volume,base,identity,path,capacity,origin)
            VALUES(?,?,?,?,?,?,?,?,?,?,?)
            """,
            [s.id, s.name, s.place, s.project, s.device, s.volume, s.base, s.identity, s.path, s.capacity, s.origin])
        if s.device.isEmpty {
            try db.write(
                "UPDATE sources SET device=coalesce((SELECT device FROM sources WHERE volume=? AND id<>? LIMIT 1),'') WHERE id=?",
                [s.volume, s.id, s.id])
        } else {
            try setDevice(s, in: db)
        }
    }

    private func setDevice(_ s: LibrarySource, in db: LibrarySQL) throws {
        let device = s.device.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        try db.write("UPDATE sources SET device=? WHERE volume=?", [device, s.volume])
    }

    func edit(_ s: LibrarySource) throws {
        let cleanName = s.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else {
            throw LibraryError("Source name cannot be empty.")
        }
        let cleanPlace = s.place.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanProject = s.project.trimmingCharacters(in: .whitespacesAndNewlines)
        let db = try connect()
        try db.transaction {
            try db.write(
                "UPDATE sources SET name=?,place=?,project=? WHERE id=?",
                [cleanName, cleanPlace, cleanProject, s.id])
            try setDevice(s, in: db)
        }
    }
    func tag(_ part: LibraryPart, project: String) throws {
        let db = try connect()
        if project.isEmpty {
            try db.write("DELETE FROM labels WHERE source=? AND section=?", [part.source, part.section])
        } else {
            try db.write("INSERT OR REPLACE INTO labels VALUES(?,?,?)", [part.source, part.section, project])
        }
    }
    func forget(_ s: LibrarySource) throws {
        let db = try connect()
        try db.script("stage")
        try db.transaction {
            try db.write("INSERT INTO target VALUES(?,?,0,0)", [s.id, s.volume])
            try db.write("DELETE FROM sources WHERE id=?", [s.id])
            try db.script("summarize")
        }
    }
}

struct LibraryHealth: Sendable {
    let dbBytes: Int64
    let walBytes: Int64
    let ok: Bool
    let details: String
    var totalBytes: Int64 { dbBytes + walBytes }
}

extension LibraryStore {
    /// Atomically move a completed temp file into place, replacing an existing destination if needed.
    static func commitFile(from temp: URL, to destination: URL) throws {
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: temp)
        } else {
            try FileManager.default.moveItem(at: temp, to: destination)
        }
    }

    func checkHealth() throws -> LibraryHealth {
        let fm = FileManager.default
        func fileSize(_ path: String) -> Int64 {
            ((try? fm.attributesOfItem(atPath: path)[.size]) as? NSNumber)?.int64Value ?? 0
        }
        let dbBytes = fileSize(url.path)
        let walBytes = fileSize(url.path + "-wal")
        guard fm.fileExists(atPath: url.path) else {
            return LibraryHealth(dbBytes: 0, walBytes: 0, ok: true, details: "No catalogue file yet.")
        }
        let db = try connect()
        let lines = try db.read("PRAGMA integrity_check(10)") { $0.text(0) }
        var issues: [String] = []
        if !(lines.count == 1 && lines[0].lowercased() == "ok") {
            issues.append(contentsOf: lines)
        }
        do {
            try db.exec("INSERT INTO paths(paths) VALUES('integrity-check')")
        } catch {
            issues.append("Search index (FTS5): " + error.localizedDescription)
        }
        let ok = issues.isEmpty
        return LibraryHealth(
            dbBytes: dbBytes, walBytes: walBytes, ok: ok,
            details: ok ? "Integrity and search index checks passed." : issues.joined(separator: "\n"))
    }

    func compact() throws -> (before: Int64, after: Int64) {
        let fm = FileManager.default
        func total() -> Int64 {
            let dbSize = ((try? fm.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
            let walSize = ((try? fm.attributesOfItem(atPath: url.path + "-wal")[.size]) as? NSNumber)?.int64Value ?? 0
            return dbSize + walSize
        }
        let before = total()
        let db = try connect()
        try db.exec("PRAGMA wal_checkpoint(TRUNCATE); VACUUM;")
        let after = total()
        return (before, after)
    }
}

extension LibrarySQL {
    func interruptWhenCancelled(_ stop: ScanProgress) {
        sqlite3_progress_handler(
            db, 8000,
            { raw in
                guard let raw else { return 0 }
                return Unmanaged<ScanProgress>.fromOpaque(raw).takeUnretainedValue().isCancelled ? 1 : 0
            }, Unmanaged.passUnretained(stop).toOpaque())
    }
    func clearInterrupt() { sqlite3_progress_handler(db, 0, nil, nil) }
}
