import CommonCrypto
import CryptoKit
import Foundation
import Security
import SQLite3

struct LibraryRecord: Codable, Sendable {
    var path: String, original: String, kind: Int
    var size: Int64, disk: Int64, modified: Int64
    var stamp: String, multi: Int
    var hash: String?
    var checked: Int64?

    var section: String {
        if let slash = path.firstIndex(of: "/") { return String(path[..<slash]) }
        return kind == 1 || kind == 3 ? path : ""
    }

    static func stamp(_ st: stat) -> String {
        "\(st.st_mtimespec.tv_nsec)-\(st.st_ctimespec.tv_sec)-\(st.st_ctimespec.tv_nsec)-\(st.st_birthtimespec.tv_sec)-\(st.st_birthtimespec.tv_nsec)"
    }
}

extension LibraryRecord {
    init?(_ full: String, root: String, stat st: stat) {
        let f = FileFacts(st)
        guard f.isDirectory || f.isSymbolicLink || (st.st_mode & S_IFMT == S_IFREG) else { return nil }
        let offset = root.utf8.count + (root == "/" ? 0 : 1)
        let relative = String(decoding: full.utf8.dropFirst(offset), as: UTF8.self)
        let kind = f.isDirectory ? (f.isDataless ? 3 : 1) : f.isSymbolicLink ? 4 : f.isDataless ? 2 : 0
        self.init(
            path: relative, original: String(f.inode), kind: kind, size: f.isDirectory ? 0 : f.size,
            disk: f.allocated, modified: f.modified, stamp: Self.stamp(st), multi: kind == 0 && f.links > 1 ? 1 : 0)
    }
}

// Disk-backed staging keeps the working set bounded and leaves the previous
// inventory searchable during long traversals. No main DB write lock until publish.
final class LibrarySink: @unchecked Sendable {
    let root: String, excluded: String, excludedDataPath: String
    private let prefix: String
    private let interactive: Bool
    private(set) var gaps = 0
    private let lock = NSLock()
    private let insert: LibrarySQL.Statement
    private(set) var failure: Error?

    init(_ db: LibrarySQL, root: String, prefix: String = "", interactive: Bool = false) throws {
        self.root = root
        self.prefix = prefix
        self.interactive = interactive
        excluded = db.url.deletingLastPathComponent().resolvingSymlinksInPath().path
        excludedDataPath = "/System/Volumes/Data" + excluded
        try db.script("stage")
        insert = try LibrarySQL.Statement(db, "INSERT INTO incoming VALUES(?,?,?,?,?,?,?,?,?,?,?)")
    }

    func noteGaps(_ count: Int) {
        if count > 0 { lock.withLock { gaps += count } }
    }

    func flush(_ records: inout [LibraryRecord], progress: ScanProgress) {
        guard !records.isEmpty else { return }
        lock.lock()
        defer {
            lock.unlock()
            records.removeAll(keepingCapacity: true)
        }
        guard failure == nil, !progress.isCancelled else { return }
        do {
            for var r in records {
                if !prefix.isEmpty { r.path = r.path.isEmpty ? prefix : prefix + "/" + r.path }
                try insert.run([
                    r.path, r.section, r.original, r.kind, r.size, r.disk, r.modified, r.stamp, r.multi,
                    r.hash as Any? ?? NSNull(), r.checked as Any? ?? NSNull(),
                ])
            }
        } catch {
            failure = error
            if !interactive { progress.cancel() }
        }
    }
}

/// The scan worker owns this connection. Only the locked sink is shared with readers.
/// Nothing reaches the persistent catalogue until the last worker succeeds.
final class LibraryCapture {
    private let store: LibraryStore, db: LibrarySQL
    private let root: LibrarySource, owner: LibrarySource, folder: String
    private let existing: [LibrarySource]
    private let adding: Bool, supplement: Bool
    let sink: LibrarySink

    private static func contains(_ base: String, _ path: String) -> Bool {
        base.isEmpty || base == path || path.hasPrefix(base + "/")
    }
    private static func related(_ sources: [LibrarySource], to root: LibrarySource) -> [LibrarySource] {
        sources.filter {
            $0.volume == root.volume && ($0.identity == root.identity || contains($0.base, root.base)
                || contains(root.base, $0.base))
        }.sorted { $0.id < $1.id }
    }
    private static func relative(_ path: String, to base: String) -> String {
        base.isEmpty ? path : String(path.dropFirst(base.count + 1))
    }
    init(store: LibraryStore, path: String, name: String, required: LibrarySource? = nil,
         supplementing sourceID: String? = nil) throws {
        let db = try store.connect()
        var root = try LibrarySource.inspect(path)
        if !name.isEmpty { root.name = name }
        let existing = Self.related(try store.sources(db), to: root)
        let mounts = LibrarySource.mounts()
        guard (mounts[root.volume]?.count ?? 0) <= 1, existing.allSatisfy({ $0.origin.isEmpty }) else {
            throw LibraryError("This volume matches multiple disks or an imported inventory. Check the sources in Library.")
        }
        let enclosing = existing.filter { Self.contains($0.base, root.base) }.max { $0.base.count < $1.base.count }
        var owner = root
        if let known = enclosing {
            guard let live = known.resolve(mounts: mounts),
                  let current = try? LibrarySource.inspect(live), current.onlineDevice == root.onlineDevice,
                  current.base == known.base, known.base != root.base || current.identity == root.identity else {
                throw LibraryError("“\(known.name)” has changed identity. Check its saved source in Library before rescanning.")
            }
            owner = current
            owner.id = known.id
            owner.scanned = known.scanned
        } else if existing.contains(where: { $0.identity == root.identity }) {
            throw LibraryError("This folder has moved. Check the previous location in Library before rescanning.")
        }
        if let required, required.id != owner.id || required.scanned != owner.scanned {
            throw LibraryError("This source has changed. Refresh Library and try again.")
        }
        if let sourceID, owner.id != sourceID { throw LibraryError("The original source is no longer in Library.") }
        let folder = Self.relative(root.base, to: owner.base)
        self.db = db
        self.store = store
        self.root = root
        self.existing = existing
        self.owner = owner
        self.folder = folder
        adding = enclosing == nil
        supplement = sourceID != nil
        sink = try LibrarySink(db, root: path, prefix: folder, interactive: required == nil)
        guard ![sink.excluded, sink.excludedDataPath].contains(where: { Self.contains($0, path) }) else {
            throw LibraryError("DiskLens keeps its own catalogue out of the inventory.")
        }
        try db.exec("BEGIN")
    }

    func finish(_ progress: ScanProgress) throws -> LibraryQuery {
        if let error = sink.failure { throw error }
        if progress.isCancelled { throw CancellationError() }
        try db.exec("COMMIT")
        func valid(_ s: LibrarySource) -> Bool {
            guard let live = try? LibrarySource.inspect(s.path) else { return false }
            return live.volume == s.volume && live.identity == s.identity && live.base == s.base
        }
        guard valid(root), folder.isEmpty || valid(owner) else {
            throw LibraryError("The disk changed during the scan. The previous inventory is intact.")
        }
        var branches = [(source: LibrarySource, path: String)]()
        for var s in existing where s.id != owner.id && Self.contains(root.base, s.base) {
            let branch = Self.relative(s.base, to: owner.base)
            if supplement {
                if try db.scalar("SELECT EXISTS(SELECT 1 FROM incoming WHERE path>=? AND path<?)",
                                 [branch + "/", branch + "0"]) == 0 { continue }
            } else if try db.scalar("SELECT count(*) FROM incoming WHERE path=?", [branch]) == 0 {
                sink.noteGaps(1)
                continue
            }
            s.path = URL(fileURLWithPath: owner.path).appendingPathComponent(branch).path
            s.capacity = owner.capacity
            guard valid(s) else {
                throw LibraryError("“\(s.name)” was replaced. Check its saved source before rescanning.")
            }
            branches.append((s, branch))
        }
        db.interruptWhenCancelled(progress)
        defer { db.clearInterrupt() }
        try db.transaction {
            let current = Self.related(try store.sources(db), to: root)
            guard current.count == existing.count, zip(current, existing).allSatisfy({
                $0.id == $1.id && $0.scanned == $1.scanned && $0.identity == $1.identity && $0.base == $1.base
            }) else { throw LibraryError("Another window updated this inventory. Rescan to refresh it.") }
            if adding { try store.insertRoot(owner, into: db) }
            if supplement { try db.exec("UPDATE scope SET supplement=1") }
            for (s, path) in branches.sorted(by: { $0.path.count > $1.path.count }) {
                try db.write("UPDATE scope SET branch=?", [path])
                try store.merge(s, into: db, gaps: sink.gaps)
            }
            try db.write("UPDATE scope SET branch='',folder=?", [folder])
            try store.merge(owner, into: db, gaps: sink.gaps)
            try db.script("summarize")
            if progress.isCancelled { throw CancellationError() }
        }
        return LibraryQuery(page: .files, source: owner.id, folder: folder.isEmpty ? nil : folder)
    }
}

extension LibraryStore {
    func index(_ source: LibrarySource, progress: ScanProgress) throws {
        try CloudFiles.withoutFetching {
            guard !progress.isCancelled else { throw CancellationError() }
            defer { progress.library = nil }
            if source.isRemote {
                let db = try connect()
                let sink = try LibrarySink(db, root: source.path)
                if source.managedProvider != nil {
                    let includeShared = source.managedProvider == "drive" && Prefs.cloudSharedDrives(for: source.id)
                    try db.exec("BEGIN")
                    let mode: String
                    do {
                        mode = try LibraryCloud.scanDeltaStream(
                            source, sink: sink, includeShared: includeShared, progress: progress,
                            onDeltaItem: { r in
                                if !r.original.isEmpty {
                                    try db.write("DELETE FROM entries WHERE source=? AND original=?", [source.id, r.original])
                                }
                                try db.write(
                                    """
                                    INSERT OR REPLACE INTO entries(source,path,section,original,kind,size,disk,modified,stamp,multi,fresh,owner,hash,checked)
                                    VALUES(?,?,?,?,?,?,?,?,?,?,1,1,NULL,NULL)
                                    """,
                                    [source.id, r.path, r.section, r.original, r.kind, r.size, r.disk, r.modified, r.stamp, r.multi])
                            },
                            onDeltaDeleted: { delID in
                                try db.write("DELETE FROM entries WHERE source=? AND original=?", [source.id, delID])
                            })
                    } catch {
                        try? db.exec("ROLLBACK")
                        throw error
                    }
                    if mode == "delta" {
                        try db.exec("CREATE TEMP TABLE IF NOT EXISTS target(id TEXT,volume TEXT,scanned INTEGER,gaps INTEGER)")
                        try db.exec("DELETE FROM target")
                        let now = Int64(Date().timeIntervalSince1970 * 1000)
                        let stamp = max(source.scanned + 1, now)
                        try db.write("UPDATE sources SET scanned=?,gaps=0 WHERE id=?", [stamp, source.id])
                        try db.write("INSERT INTO target VALUES(?,?,?,0)", [source.id, source.volume, stamp])
                        try db.script("summarize")
                        try db.exec("COMMIT")
                    } else {
                        try db.exec("COMMIT")
                        try publish(source, into: db, gaps: 0, progress: progress)
                    }
                    return
                }
                try db.exec("BEGIN")
                try LibraryCloud.scan(source, sink: sink, progress: progress)
                try db.exec("COMMIT")
                try publish(source, into: db, gaps: 0, progress: progress)
                return
            }
            guard let path = source.resolve(mounts: LibrarySource.mounts()) else {
                throw LibraryError("Connect “\(source.name)” at its registered location. Its saved index is unchanged.")
            }
            let capture = try LibraryCapture(store: self, path: path, name: source.name, required: source)
            progress.library = capture.sink
            let outcome = ScanEngine.stream(path: path, displayName: source.name, topCount: 0, progress: progress,
                                            showTree: { _ in }, deliver: { _ in })
            if let error = capture.sink.failure { throw error }
            switch outcome {
            case .cancelled: throw CancellationError()
            case .failed(let message): throw LibraryError(message)
            case .finished: _ = try capture.finish(progress)
            }
        }
    }

    func applyCloudDelta(
        _ s: LibrarySource,
        items: [LibraryRecord],
        deletedIDs: [String],
        into db: LibrarySQL,
        progress: ScanProgress
    ) throws {
        if progress.isCancelled { throw CancellationError() }
        try db.exec("CREATE TEMP TABLE IF NOT EXISTS target(id TEXT,volume TEXT,scanned INTEGER,gaps INTEGER)")
        try db.exec("DELETE FROM target")
        try db.transaction {
            guard
                try db.scalar(
                    "SELECT count(*) FROM sources WHERE id=? AND scanned=? AND volume=? AND identity=?",
                    [s.id, s.scanned, s.volume, s.identity]) == 1
            else {
                throw LibraryError("This source was updated in another window. Refresh the library.")
            }
            for delID in deletedIDs where !delID.isEmpty {
                try db.write("DELETE FROM entries WHERE source=? AND original=?", [s.id, delID])
            }
            for r in items {
                if progress.isCancelled { throw CancellationError() }
                if !r.original.isEmpty {
                    // Remove any prior path for this cloud object ID so renames/moves never leave duplicates.
                    try db.write("DELETE FROM entries WHERE source=? AND original=?", [s.id, r.original])
                }
                try db.write(
                    """
                    INSERT OR REPLACE INTO entries(source,path,section,original,kind,size,disk,modified,stamp,multi,fresh,owner,hash,checked)
                    VALUES(?,?,?,?,?,?,?,?,?,?,1,1,NULL,NULL)
                    """,
                    [s.id, r.path, r.section, r.original, r.kind, r.size, r.disk, r.modified, r.stamp, r.multi])
            }
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            let stamp = max(s.scanned + 1, now)
            try db.write("UPDATE sources SET scanned=?,gaps=0 WHERE id=?", [stamp, s.id])
            try db.write("INSERT INTO target VALUES(?,?,?,0)", [s.id, s.volume, stamp])
            try db.script("summarize")
        }
    }

    fileprivate func merge(_ s: LibrarySource, into db: LibrarySQL, gaps: Int) throws {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        try db.write("UPDATE sources SET path=?,capacity=?,base=? WHERE id=?", [s.path, s.capacity, s.base, s.id])
        try db.write("INSERT INTO target VALUES(?,?,?,?)", [s.id, s.volume, max(s.scanned + 1, now), gaps])
        try db.script("publish")
    }

    func publish(_ s: LibrarySource, into db: LibrarySQL, gaps: Int, progress: ScanProgress) throws {
        if progress.isCancelled { throw CancellationError() }
        try db.transaction {
            guard
                try db.scalar(
                    "SELECT count(*) FROM sources WHERE id=? AND scanned=? AND volume=? AND identity=?",
                    [s.id, s.scanned, s.volume, s.identity]) == 1
            else {
                throw LibraryError("This source was updated in another window. Refresh the library.")
            }
            try merge(s, into: db, gaps: gaps)
            try db.script("summarize")
            if progress.isCancelled { throw CancellationError() }
        }
    }

    // SHA-256 uses CryptoKit on macOS and Qt's built-in implementation on portable
    // systems. Only read local regular files, and check the same descriptor and
    // directory entry both before and after streaming. Never follow symlinks.
    private func digest(
        _ record: LibraryRecord, root: String, device: dev_t,
        progress: ScanProgress
    ) throws -> String? {
        let full = root == "/" ? "/" + record.path : root + "/" + record.path
        func matches(_ st: stat) -> Bool {
            st.st_dev == device && st.st_mode & S_IFMT == S_IFREG && !FileFacts(st).isDataless
                && String(st.st_ino) == record.original && st.st_size == record.size
                && st.st_mtimespec.tv_sec == record.modified && LibraryRecord.stamp(st) == record.stamp
        }
        var st = stat()
        guard lstat(full, &st) == 0, matches(st) else { return nil }
        let fd = open(full, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard fstat(fd, &st) == 0, matches(st) else { return nil }
        var hasher = SHA256()
        var bytes: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: min(1 << 20, Int(record.size)))
        while bytes < record.size {
            if progress.isCancelled { throw CancellationError() }
            let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { return nil }
            buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[..<n])) }
            bytes += Int64(n)
            progress.add(files: 0, folders: 0, bytes: Int64(n), currentPath: full)
        }
        guard bytes == record.size, fstat(fd, &st) == 0, matches(st), lstat(full, &st) == 0, matches(st) else {
            return nil
        }
        return Data(hasher.finalize()).base64EncodedString()
    }

    private static let sampleChunk = 65_536
    private static let sampleThreshold: Int64 = Int64(sampleChunk) * 3

    // Fast head/middle/tail sample hash for large same-size candidate files.
    // Returns nil for small files (<= 192 KB) or if the file changed/cannot be read.
    private func sampleDigest(
        _ record: LibraryRecord, root: String, device: dev_t,
        progress: ScanProgress
    ) throws -> String? {
        guard record.size > Self.sampleThreshold else { return nil }
        let full = root == "/" ? "/" + record.path : root + "/" + record.path
        func matches(_ st: stat) -> Bool {
            st.st_dev == device && st.st_mode & S_IFMT == S_IFREG && !FileFacts(st).isDataless
                && String(st.st_ino) == record.original && st.st_size == record.size
                && st.st_mtimespec.tv_sec == record.modified && LibraryRecord.stamp(st) == record.stamp
        }
        var st = stat()
        guard lstat(full, &st) == 0, matches(st) else { return nil }
        let fd = open(full, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard fstat(fd, &st) == 0, matches(st) else { return nil }
        let chunk = Self.sampleChunk
        let offsets: [off_t] = [
            0,
            off_t((record.size - Int64(chunk)) / 2),
            off_t(record.size - Int64(chunk)),
        ]
        var hasher = SHA256()
        var bigSize = record.size.bigEndian
        withUnsafeBytes(of: &bigSize) { hasher.update(bufferPointer: $0) }
        var buffer = [UInt8](repeating: 0, count: chunk)
        for offset in offsets {
            if progress.isCancelled { throw CancellationError() }
            var readTotal = 0
            while readTotal < chunk {
                let n = buffer.withUnsafeMutableBytes {
                    pread(fd, $0.baseAddress!.advanced(by: readTotal), chunk - readTotal, offset + off_t(readTotal))
                }
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return nil }
                readTotal += n
            }
            buffer.withUnsafeBytes { hasher.update(bufferPointer: $0) }
        }
        guard fstat(fd, &st) == 0, matches(st), lstat(full, &st) == 0, matches(st) else {
            return nil
        }
        return Data(hasher.finalize()).base64EncodedString()
    }

    @discardableResult
    func verify(_ s: LibrarySource, candidatesOnly: Bool, recheck: Bool = false, progress: ScanProgress) throws -> Int {
        try verifySummary(s, candidatesOnly: candidatesOnly, recheck: recheck, progress: progress).skipped
    }

    func verifySummary(
        _ s: LibrarySource, candidatesOnly: Bool, recheck: Bool = false, progress: ScanProgress
    ) throws -> (skipped: Int, prefiltered: Int) {
        try CloudFiles.withoutFetching {
            guard let root = s.resolve(mounts: LibrarySource.mounts()) else {
                throw LibraryError("Reconnect “\(s.name)” to verify its files.")
            }
            var st = stat()
            guard lstat(root, &st) == 0 else { throw LibraryError("The folder is unavailable.") }
            let db = try connect()
            var cursor: Int64 = 0
            var skipped = 0
            var prefiltered = 0
            var sampleCache: [Int64: String] = [:]
            var unmatchableSample = Set<Int64>()
            let filter =
                candidatesOnly
                ? """
                AND EXISTS (SELECT 1 FROM entries x WHERE x.size=o.size AND x.kind=0 AND x.fresh=1 AND x.owner=1 AND x.rowid<>o.eid)
                """ : ""
            let peerQuery = try LibrarySQL.Statement(
                db,
                """
                SELECT rowid,path,original,size,modified,stamp,source,coalesce(hash,'') FROM entries
                WHERE size=? AND kind=0 AND fresh=1 AND owner=1 AND rowid<>?
                """)
            let update = try LibrarySQL.Statement(
                db,
                """
                UPDATE entries SET hash=?,checked=? WHERE rowid=? AND source=? AND path=? AND stamp=? AND fresh=1
                AND EXISTS(SELECT 1 FROM sources WHERE id=? AND scanned=?)
                """)
            func cachedSample(_ row: Int64, _ rec: LibraryRecord) throws -> String? {
                if let cached = sampleCache[row] { return cached }
                if unmatchableSample.contains(row) { return nil }
                guard let computed = try sampleDigest(rec, root: root, device: st.st_dev, progress: progress) else {
                    unmatchableSample.insert(row)
                    return nil
                }
                sampleCache[row] = computed
                return computed
            }
            while true {
                let batch = try db.read(
                    """
                    SELECT eid,path,original,size,modified,stamp FROM owners o
                    WHERE source=? AND eid>? AND kind=0 AND size>0 AND fresh=1
                    \(recheck ? "" : "AND hash IS NULL") \(filter) ORDER BY eid LIMIT 128
                    """, [s.id, cursor]
                ) { r in
                    (
                        r.number(0),
                        LibraryRecord(
                            path: r.text(1), original: r.text(2), kind: 0, size: r.number(3),
                            disk: 0, modified: r.number(4), stamp: r.text(5), multi: 0)
                    )
                }
                if batch.isEmpty { break }
                var updates: [(Int64, LibraryRecord, String?)] = []
                func commit() throws {
                    if updates.isEmpty { return }
                    try db.transaction {
                        for (row, file, hash) in updates {
                            try update.run([
                                hash as Any? ?? NSNull(), Int64(Date().timeIntervalSince1970), row,
                                s.id, file.path, file.stamp, s.id, s.scanned,
                            ])
                        }
                    }
                    updates.removeAll(keepingCapacity: true)
                }
                do {
                    for (row, file) in batch {
                        cursor = row
                        if candidatesOnly && file.size > Self.sampleThreshold {
                            var canPrefilter = true
                            var peers: [(Int64, LibraryRecord)] = []
                            try peerQuery.bind([file.size, row])
                            while try peerQuery.next() {
                                if peerQuery.text(6) != s.id || !peerQuery.text(7).isEmpty {
                                    canPrefilter = false
                                    break
                                }
                                peers.append((
                                    peerQuery.number(0),
                                    LibraryRecord(
                                        path: peerQuery.text(1), original: peerQuery.text(2), kind: 0,
                                        size: peerQuery.number(3), disk: 0, modified: peerQuery.number(4),
                                        stamp: peerQuery.text(5), multi: 0)
                                ))
                            }
                            if canPrefilter && !peers.isEmpty {
                                if let ownSample = try cachedSample(row, file) {
                                    var matched = false
                                    for (peerRow, peerRec) in peers {
                                        if let peerSample = try cachedSample(peerRow, peerRec) {
                                            if peerSample == ownSample {
                                                matched = true
                                                break
                                            }
                                        } else {
                                            matched = true
                                            break
                                        }
                                    }
                                    if !matched {
                                        prefiltered += 1
                                        progress.add(files: 1, folders: 0, bytes: 0, currentPath: file.path)
                                        continue
                                    }
                                }
                            }
                        }
                        let hash = try digest(file, root: root, device: st.st_dev, progress: progress)
                        if hash == nil { skipped += 1 }
                        updates.append((row, file, hash))
                        progress.add(files: 1, folders: 0, bytes: 0, currentPath: file.path)
                        if file.size > 32_000_000 { try commit() }
                    }
                } catch {
                    try commit()
                    throw error
                }
                try commit()
            }
            return (skipped, prefiltered)
        }
    }
}

// One newline-delimited inventory per source. No local bookmark, login or file
// contents ever travel. The trailer detects interrupted transfers, not authenticity.
private struct ArchiveHeader: Codable {
    let format: Int
    let id, name, place, project, volume, base, identity, path: String
    let scanned, capacity, gaps: Int64
    let labels: [String: String]?
}

// Optional encrypted envelope wraps the exact v1 plaintext archive with PBKDF2-HMAC-SHA256 + AES-256-GCM.
private let encryptedMagic = Data("DISKLENS-ENC-1\n".utf8)
private let pbkdf2Iterations: UInt32 = 200_000
private let maxEncryptedArchiveBytes: Int64 = 512 * 1024 * 1024

private struct EncryptedHeader: Codable {
    let salt: String
    let nonce: String
    let iterations: UInt32
}

private func randomBytes(_ count: Int) throws -> Data {
    var data = Data(count: count)
    let status = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
    guard status == errSecSuccess else { throw LibraryError("Couldn’t generate encryption randomness.") }
    return data
}

private func deriveArchiveKey(passphrase: String, salt: Data, iterations: UInt32) throws -> SymmetricKey {
    let password = Data(passphrase.utf8)
    var derived = Data(count: 32)
    let status = derived.withUnsafeMutableBytes { outBuf in
        password.withUnsafeBytes { pwdBuf in
            salt.withUnsafeBytes { saltBuf in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    pwdBuf.bindMemory(to: Int8.self).baseAddress, password.count,
                    saltBuf.bindMemory(to: UInt8.self).baseAddress, salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    iterations,
                    outBuf.bindMemory(to: UInt8.self).baseAddress, 32)
            }
        }
    }
    guard status == kCCSuccess else { throw LibraryError("Couldn’t derive encryption key.") }
    defer { derived.resetBytes(in: 0..<derived.count) }
    return SymmetricKey(data: derived)
}

extension LibraryStore {
    func export(_ s: LibrarySource, to file: URL, passphrase: String? = nil, progress: ScanProgress) throws {
        let db = try connect()
        try db.exec("BEGIN")
        guard let saved = try sources(db).first(where: { $0.id == s.id }), saved.scanned > 0 else {
            throw LibraryError("Index this source first.")
        }
        let labels = try db.read("SELECT section,title FROM labels WHERE source=?", [s.id]) { ($0.text(0), $0.text(1)) }
        let header = ArchiveHeader(
            format: 1, id: saved.id, name: saved.name, place: saved.place, project: saved.project,
            volume: saved.volume, base: saved.base, identity: saved.identity, path: saved.path, scanned: saved.scanned,
            capacity: saved.capacity, gaps: saved.gaps, labels: Dictionary(uniqueKeysWithValues: labels))
        let plainTemp = file.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).partial")
        let fd = open(plainTemp.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw LibraryError("Couldn’t create the export.") }
        let stream = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? FileManager.default.removeItem(at: plainTemp) }
        var hash = SHA256()
        var count = 0
        var buffer = Data()
        let encoder = JSONEncoder()
        func line<T: Encodable>(_ value: T) throws {
            buffer.append(try encoder.encode(value))
            buffer.append(10)
            if buffer.count >= 262144 {
                hash.update(data: buffer)
                try stream.write(contentsOf: buffer)
                buffer.removeAll(keepingCapacity: true)
            }
        }
        try line(header)
        let q = try LibrarySQL.Statement(
            db,
            """
            SELECT path,original,kind,size,disk,modified,stamp,multi,hash,checked FROM entries
            WHERE source=? AND fresh=1 ORDER BY path
            """)
        try q.bind([s.id])
        while try q.next() {
            if progress.isCancelled { throw CancellationError() }
            let digest = q.text(8)
            let record = LibraryRecord(
                path: q.text(0), original: q.text(1), kind: Int(q.number(2)), size: q.number(3),
                disk: q.number(4), modified: q.number(5), stamp: q.text(6), multi: Int(q.number(7)),
                hash: digest.isEmpty ? nil : digest, checked: digest.isEmpty ? nil : q.number(9))
            try line(record)
            count += 1
            progress.add(files: 1, folders: 0, bytes: 0, currentPath: record.path)
        }
        hash.update(data: buffer)
        buffer.append(Data("END \(count) \(Data(hash.finalize()).base64EncodedString())\n".utf8))
        try stream.write(contentsOf: buffer)
        try stream.synchronize()
        try stream.close()
        if let passphrase, !passphrase.isEmpty {
            let plainSize =
                ((try? FileManager.default.attributesOfItem(atPath: plainTemp.path)[.size]) as? NSNumber)?.int64Value
                ?? 0
            guard plainSize <= maxEncryptedArchiveBytes else {
                throw LibraryError("This inventory is too large for encrypted export (over 512 MB).")
            }
            let plainData = try Data(contentsOf: plainTemp)
            let salt = try randomBytes(32)
            let nonceBytes = try randomBytes(12)
            let nonce = try AES.GCM.Nonce(data: nonceBytes)
            let key = try deriveArchiveKey(passphrase: passphrase, salt: salt, iterations: pbkdf2Iterations)
            let meta = EncryptedHeader(
                salt: salt.base64EncodedString(), nonce: nonceBytes.base64EncodedString(), iterations: pbkdf2Iterations)
            var headerLine = try JSONEncoder().encode(meta)
            headerLine.append(10)
            let aad = encryptedMagic + headerLine
            let sealed = try AES.GCM.seal(plainData, using: key, nonce: nonce, authenticating: aad)
            let encTemp = file.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).enc.partial")
            let efd = open(encTemp.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
            guard efd >= 0 else { throw LibraryError("Couldn’t create the encrypted export.") }
            let encStream = FileHandle(fileDescriptor: efd, closeOnDealloc: true)
            defer { try? FileManager.default.removeItem(at: encTemp) }
            try encStream.write(contentsOf: aad)
            try encStream.write(contentsOf: sealed.ciphertext)
            try encStream.write(contentsOf: sealed.tag)
            try encStream.synchronize()
            try encStream.close()
            try LibraryStore.commitFile(from: encTemp, to: file)
        } else {
            try LibraryStore.commitFile(from: plainTemp, to: file)
        }
    }

    func importIndex(_ file: URL, passphrase: String? = nil, progress: ScanProgress) throws {
        var sourceURL = file
        var decryptedTemp: URL?
        defer { if let decryptedTemp { try? FileManager.default.removeItem(at: decryptedTemp) } }
        let peekHandle = try FileHandle(forReadingFrom: file)
        let prefix = try peekHandle.read(upToCount: encryptedMagic.count) ?? Data()
        try? peekHandle.close()
        if prefix == encryptedMagic {
            guard let passphrase, !passphrase.isEmpty else {
                throw LibraryError("This inventory is encrypted. Enter its passphrase to import.", needsPassphrase: true)
            }
            let fileSize =
                ((try? FileManager.default.attributesOfItem(atPath: file.path)[.size]) as? NSNumber)?.int64Value ?? 0
            guard fileSize <= maxEncryptedArchiveBytes + 4096 else {
                throw LibraryError("This encrypted inventory exceeds the 512 MB limit.")
            }
            let raw = try Data(contentsOf: file)
            let afterMagic = raw.dropFirst(encryptedMagic.count)
            guard let newline = afterMagic.firstIndex(of: 10) else {
                throw LibraryError("This encrypted inventory is damaged.", needsPassphrase: true)
            }
            let headerLine = Data(afterMagic[...newline])
            guard let meta = try? JSONDecoder().decode(EncryptedHeader.self, from: headerLine),
                let salt = Data(base64Encoded: meta.salt), salt.count == 32,
                let nonceData = Data(base64Encoded: meta.nonce), nonceData.count == 12,
                (10_000...2_000_000).contains(meta.iterations)
            else {
                throw LibraryError("This encrypted inventory header is invalid.")
            }
            let payload = raw[(newline + 1)...]
            guard payload.count >= 16 else {
                throw LibraryError("This encrypted inventory is incomplete.")
            }
            let key = try deriveArchiveKey(passphrase: passphrase, salt: salt, iterations: meta.iterations)
            let nonce = try AES.GCM.Nonce(data: nonceData)
            let ciphertext = payload.prefix(payload.count - 16)
            let tag = payload.suffix(16)
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
            let plainData: Data
            do {
                plainData = try AES.GCM.open(box, using: key, authenticating: encryptedMagic + headerLine)
            } catch {
                throw LibraryError("Incorrect passphrase or damaged encrypted inventory.", needsPassphrase: true)
            }
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent(".\(UUID().uuidString).disklens")
            let tfd = open(temp.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
            guard tfd >= 0 else { throw LibraryError("Couldn’t stage the decrypted inventory.") }
            decryptedTemp = temp
            let tStream = FileHandle(fileDescriptor: tfd, closeOnDealloc: true)
            try tStream.write(contentsOf: plainData)
            try tStream.close()
            sourceURL = temp
        }
        let db = try connect()
        let sink = try LibrarySink(db, root: "")
        let input = try FileHandle(forReadingFrom: sourceURL)
        defer { try? input.close() }
        let decoder = JSONDecoder()
        var pending = Data()
        var hash = SHA256()
        var batch: [LibraryRecord] = []
        var count = 0
        var header: ArchiveHeader?
        var end = false
        let invalid = LibraryError(
            "This inventory is incomplete or invalid. Export it again from its original computer.")
        try db.exec("BEGIN")
        while let chunk = try input.read(upToCount: 262144), !chunk.isEmpty {
            pending.append(chunk)
            while let i = pending.firstIndex(of: 10) {
                if progress.isCancelled { throw CancellationError() }
                let line = pending[...i]
                pending.removeSubrange(...i)
                guard !end else { throw invalid }
                if line.starts(with: "END ".utf8) {
                    let expected = "END \(count) \(Data(hash.finalize()).base64EncodedString())\n"
                    guard line.elementsEqual(expected.utf8) else { throw invalid }
                    end = true
                    break
                }
                hash.update(data: line)
                if header == nil {
                    header = try decoder.decode(ArchiveHeader.self, from: line)
                    continue
                }
                let r = try decoder.decode(LibraryRecord.self, from: line)
                guard (0...4).contains(r.kind), (0...1).contains(r.multi), r.size >= 0, r.disk >= 0,
                    !r.path.contains("\0"), !r.path.hasPrefix("/"), !r.path.split(separator: "/").contains(".."),
                    r.hash == nil
                        || (r.kind == 0 && Data(base64Encoded: r.hash ?? "")?.count == 32
                            && (1...253_402_300_799).contains(r.checked ?? 0))
                else { throw invalid }
                batch.append(r)
                count += 1
                progress.add(files: 1, folders: 0, bytes: 0, currentPath: r.path)
                if batch.count >= 512 { sink.flush(&batch, progress: progress) }
                if let error = sink.failure { throw error }
            }
            if pending.count > 8_388_608 { throw invalid }
        }
        guard pending.isEmpty, end, let h = header, h.format == 1, UUID(uuidString: h.id) != nil,
            (1...253_402_300_799_000).contains(h.scanned), h.capacity >= 0, h.gaps >= 0,
            !h.name.isEmpty, !h.volume.isEmpty,
            [h.id, h.name, h.volume, h.path, h.base, h.project, h.place, h.identity].allSatisfy({ !$0.contains("\0") })
        else { throw invalid }
        sink.flush(&batch, progress: progress)
        if let error = sink.failure { throw error }
        try db.exec("COMMIT")
        let s = LibrarySource(
            id: h.id, name: h.name, place: h.place, project: h.project,
            volume: h.volume, base: h.base, identity: h.identity, path: h.path, capacity: h.capacity,
            origin: "snapshot:" + h.id)
        try db.transaction {
            if let old = try sources(db).first(where: { $0.id == s.id }) {
                guard old.isImported, old.volume == s.volume, old.identity == s.identity, old.scanned < h.scanned else {
                    throw LibraryError("This source is local or its saved inventory is already current.")
                }
            } else {
                try insert(s, into: db)
                for (section, label) in h.labels ?? [:] {
                    try db.write("INSERT INTO labels VALUES(?,?,?)", [s.id, section, label])
                }
            }
            try db.write("INSERT INTO target VALUES(?,?,?,?)", [s.id, s.volume, h.scanned, h.gaps])
            try db.script("publish")
            try db.script("summarize")
            if progress.isCancelled { throw CancellationError() }
        }
    }
}
