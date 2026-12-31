import Foundation
import SQLite3

extension DiskLensTests {
    @MainActor
    static func workspaceTests(_ c: Checks) {
        c.section("One window for saved inventories and live scans")
        let store = LibraryStore(url: FileManager.default.temporaryDirectory
            .appendingPathComponent("unused-\(UUID().uuidString).sqlite"))
        let app = AppModel(store: store)
        let another = AppModel(store: store)
        defer {
            app.library.close()
            another.library.close()
        }
        c.expect(app.workspace == .scanner && app.library.query.page == .overview,
                 "empty Library opens straight into Scanner")
        let root = LibrarySource(name: "Photos", path: "/Volumes/Old", onlinePath: "/Volumes/Travel")
        let nested = LibrarySource(name: "Other disk", path: "/Volumes/Travel/New", onlinePath: "/Volumes/Travel/New")
        let offline = LibrarySource(name: "Old", path: "/Volumes/Offline")
        app.library.snapshot = LibrarySnapshot(sources: [root, nested, offline])
        let indexed = app.library.snapshot
        c.equal(indexed.inventory(for: "/Volumes/Travel")?.source, root.id, "remounted folder opens its inventory")
        c.expect(indexed.inventory(for: "/Volumes/Old") == nil, "old mount is not assumed connected")
        c.expect(indexed.inventory(for: "/Volumes/Travel2") == nil, "unrelated path sharing a prefix")
        c.expect(indexed.inventory(for: "/Volumes/Offline") == nil, "offline source cannot launch a local scan")
        c.equal(indexed.inventory(for: "/Volumes/Travel/New/Images")?.source, nested.id, "most specific root")
        let startup = LibrarySource(name: "Startup", onlinePath: "/System/Volumes/Data", onlineDevice: 4)
        let startupIndex = LibrarySnapshot(sources: [startup])
        c.equal(startupIndex.inventory(for: "/Users/test", device: 4)?.folder, "Users/test", "startup disk alias")
        c.expect(startupIndex.inventory(for: "/Volumes/Other", device: 5) == nil, "mounted disks stay separate")
        app.workspace = .scanner
        app.showScanInLibrary("/Volumes/Travel/Raw data")
        c.expect(app.workspace == .library && app.library.query.page == .files, "view inventory switches in place")
        c.equal(app.library.query.folder, "Raw data", "nested scan opens the corresponding inventory folder")
        app.library.query.text = "specimen"
        let query = app.library.query
        app.workspace = .scanner
        app.workspace = .library
        c.equal(app.library.query, query, "returning from Scanner keeps the inventory query")
        app.find()
        c.equal(app.library.searchRequested, 1, "Find goes to the active inventory")
        c.expect(another.library !== app.library && another.library.query.page == .overview,
                 "another window has an independent query")
        automaticInventoryTests(c)
    }

    @MainActor
    static func automaticInventoryTests(_ c: Checks) {
        c.section("Scanner publishes inventories without a second scan or add form")
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("test-scan-\(UUID())").resolvingSymlinksInPath()
        let store = LibraryStore(url: work.appendingPathComponent("library/catalogue.sqlite"))
        let root = work.appendingPathComponent("Drive")
        let photos = root.appendingPathComponent("Photos")
        let raw = photos.appendingPathComponent("Raw_%")
        let sibling = photos.appendingPathComponent("Raw_%2")
        HistoryStore.testFolder = work.appendingPathComponent("history")
        let app = AppModel(store: store)
        defer {
            app.library.close()
            HistoryStore.waitForWrites()
            HistoryStore.testFolder = nil
            try? fm.removeItem(at: work)
        }
        do {
            try fm.createDirectory(at: raw, withIntermediateDirectories: true)
            try fm.createDirectory(at: sibling, withIntermediateDirectories: true)
            let old = raw.appendingPathComponent("before.txt")
            let other = sibling.appendingPathComponent("preserved.txt")
            try Data("old".utf8).write(to: old)
            try Data("unchanged".utf8).write(to: other)
            try Data("disk".utf8).write(to: root.appendingPathComponent("root.txt"))
            func scan(_ url: URL) throws {
                let previous = try store.snapshot().history.count
                app.scan(path: url.path)
                guard runMainLoop(upTo: 8, until: { !app.isScanning }),
                      case .saved = app.inventoryState else { throw LibraryError(app.errorText) }
                c.expect(runMainLoop(upTo: 5, until: { app.library.snapshot.history.count > previous }),
                         "saved summaries refresh even in Scanner")
                c.expect(app.library.sheet == nil && app.workspace == .scanner, "no add sheet or view change")
                app.showScanInLibrary(url.path)
                c.expect(app.library.query.page == .files && !app.library.query.source.isEmpty,
                         "direct link to inventory")
            }
            try scan(photos)
            let returning = AppModel(store: store)
            defer { returning.library.close() }
            c.expect(returning.workspace == .library && returning.library.query.page == .overview,
                     "saved sources launch on Library Overview")
            var s = try app.library.snapshot.sources.first.unwrap()
            let id = s.id
            s.name = "Photography"
            s.place = "Shelf 3"
            try store.edit(s)
            try store.verify(s, candidatesOnly: false, progress: ScanProgress())
            try fm.removeItem(at: old)
            try Data("new".utf8).write(to: raw.appendingPathComponent("after.txt"))
            try scan(raw)
            c.equal(app.library.query.folder, "Raw_%", "folder scan opens the exact subfolder")
            c.equal(try store.report(app.library.query).rows.map(\.name), ["after.txt"], "subtree replaced")
            c.equal(try store.snapshot().sources.count, 1, "no extra source for a nested scan")
            c.expect(try store.report(.init(page: .files, text: "preserved")).rows.first?.hash.isEmpty == false,
                     "sibling verification preserved")
            try scan(photos)
            c.equal(app.library.query.source, id, "an exact rescan reuses the same identity")
            try scan(root)
            let all = app.library.query
            c.equal(try store.snapshot().totals.files, 3, "broader scan counts each file once")
            c.equal(try store.snapshot().usage[all.source]?.files, 3, "drive row includes its saved subfolders")
            c.equal(try store.report(.init(page: .files, source: all.source, kind: 1)).matches, 3,
                    "parent inventory includes existing sources")
            c.equal(try store.snapshot().sources.first(where: { $0.id == id })?.place, "Shelf 3",
                    "broader scan preserves customized locations")
            try fm.removeItem(at: other)
            try scan(root)
            c.equal(try store.report(.init(page: .files, text: "preserved")).matches, 0, "parent refreshes child")
            let count = try store.snapshot().history.count
            app.scan(path: root.path)
            app.cancel()
            c.equal(try store.snapshot().history.count, count, "cancelled scan keeps previous history")
            let cancelled = ScanProgress()
            let stage = try LibraryCapture(store: store, path: raw.path, name: "Raw")
            cancelled.cancel()
            do {
                _ = try stage.finish(cancelled)
                c.fail("cancelled capture published")
            } catch is CancellationError { c.pass() }
            c.equal(try store.snapshot().totals.files, 2, "cancellation preserves files")
            let extra = try LibraryCapture(store: store, path: photos.path, name: "", supplementing: id)
            var more = [LibraryRecord(path: "listing/online.txt", original: "provider", kind: 2,
                                      size: 27, disk: 0, modified: 1, stamp: "one", multi: 0)]
            let flag = ScanProgress()
            extra.sink.flush(&more, progress: flag)
            _ = try extra.finish(flag)
            c.equal(try store.snapshot().totals.files, 3, "later cloud metadata supplements the local listing")
            c.equal(try store.report(.init(page: .files, source: all.source, folder: "Photos", kind: 2)).matches, 1,
                    "browse from a larger source into a saved child")
            let obsolete = try LibraryCapture(store: store, path: photos.path, name: "Photos")
            let current = try store.snapshot().sources.first(where: { $0.id == id }).unwrap()
            try store.index(current, progress: ScanProgress())
            do {
                _ = try obsolete.finish(ScanProgress())
                c.fail("obsolete scan replaced a newer inventory")
            } catch is LibraryError { c.pass() }
            c.equal(try store.snapshot().totals.files, 2, "obsolete stage cannot wipe out the current inventory")
            let never = work.appendingPathComponent("Cancelled")
            try fm.createDirectory(at: never, withIntermediateDirectories: true)
            let staged = try LibraryCapture(store: store, path: never.path, name: "Cancelled")
            do {
                _ = try staged.finish(cancelled)
                c.fail("published stopped first scan")
            } catch is CancellationError { c.pass() }
            c.equal(try store.snapshot().sources.count, 2, "no empty source for a cancelled first scan")
        } catch { c.fail("Automatic inventory failed: \(error)") }
    }

    static func libraryTests(_ c: Checks) {
        c.section("Persistent Library, independent roots and content verification")
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("disklens-catalog-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: base) }
        do {
            let a = base.appendingPathComponent("A")
            let b = base.appendingPathComponent("B")
            let images = a.appendingPathComponent("Research")
            try fm.createDirectory(at: images, withIntermediateDirectories: true)
            try fm.createDirectory(at: b, withIntermediateDirectories: true)
            let file = images.appendingPathComponent("Specimen_100%.tiff")
            try Data("alpha".utf8).write(to: file)
            try Data("bravo".utf8).write(to: images.appendingPathComponent("same-size"))
            try fm.linkItem(at: file, to: b.appendingPathComponent("another-link"))
            let copy = b.appendingPathComponent("renamed.tiff")
            try Data("alpha".utf8).write(to: copy)
            try fm.createSymbolicLink(at: b.appendingPathComponent("shortcut"), withDestinationURL: images)
            let store = LibraryStore(url: base.appendingPathComponent("db/catalogue.sqlite"))
            var one = try LibrarySource.inspect(a.path)
            var two = try LibrarySource.inspect(b.path)
            one.device = "drive A"
            two.device = "drive A"
            try store.register(one)
            try store.register(two)
            do {
                try store.register(LibrarySource.inspect(images.path))
                c.fail("allowed an overlapping root")
            } catch is LibraryError { c.pass() }
            try store.index(one, progress: ScanProgress())
            try store.index(two, progress: ScanProgress())
            var snap = try store.snapshot()
            c.equal(snap.sources.count, 2, "two independent roots")
            c.equal(snap.totals.files, 3, "overview counts hard links once")
            c.equal(snap.totals.logical, 15, "overview counts copies and keeps logical bytes separate")
            c.equal(snap.totals.disk, snap.usage.values.reduce(0) { $0 + $1.disk }, "overview matches saved sources")
            c.equal(snap.parts.map(\.files).reduce(0, +), 3, "one hard-linked file across roots")
            c.equal(snap.capacity, one.capacity, "volume capacity counted once")
            c.equal(snap.sources.map(\.gaps), [0, 0], "complete coverage")
            one = snap.sources[0]
            two = snap.sources[1]
            c.equal(try store.report(.init(page: .files, text: "100%_")).rows.count, 0, "escaped wildcards")
            c.equal(try store.report(.init(page: .files, text: "100%")).rows.count, 1, "literal percent")
            c.equal(try store.report(.init(page: .files, text: "TIF research")).rows.count, 1, "multiword path search")
            c.equal(
                try store.report(.init(page: .files, text: "another-link")).rows.count, 1, "secondary name searchable")
            c.equal(try store.report(.init(page: .duplicates)).rows.count, 0, "same size alone is not evidence")
            try store.verify(one, candidatesOnly: true, progress: ScanProgress())
            try store.verify(two, candidatesOnly: false, progress: ScanProgress())
            let duplicates = try store.report(.init(page: .duplicates))
            c.equal(duplicates.rows.count, 2, "renamed exact copies")
            c.equal(duplicates.extra, 5, "extra content bytes")
            c.equal(duplicates.unique, 10, "unique verified data")
            c.equal(duplicates.rows.first?.devices, 1, "one physical device, despite two roots")
            c.equal(try store.report(.init(page: .protection)).protected, 0, "no independent copy")
            c.equal(
                try store.report(.init(page: .protection)).rows.count, 3, "risk report ignores other hard link names")
            c.equal(
                try store.report(.init(page: .protection, source: one.id)).rows.count, 3,
                "failure scope covers sibling roots")
            let research = try snap.parts.first { $0.section == "Research" }.unwrap()
            try store.tag(research, project: "Microscopy")
            c.expect(try store.snapshot().parts.contains { $0.project == "Microscopy" }, "project assignment")
            let other = LibraryStore(url: base.appendingPathComponent("other/catalogue.sqlite"))
            let archive = base.appendingPathComponent("one.disklens")
            try store.export(one, to: archive, progress: ScanProgress())
            try other.importIndex(archive, progress: ScanProgress())
            let imported = try other.snapshot()
            c.equal(imported.sources.count, 1, "one source imported")
            c.expect(imported.sources[0].isImported && !imported.sources[0].online, "imported paths are metadata only")
            c.expect(imported.parts.contains { $0.project == "Microscopy" }, "project survives exchange")
            c.equal(
                try other.report(.init(page: .files, text: "specimen")).rows.count, 1, "imported file is searchable")
            c.equal(
                try other.report(.init(page: .files, source: one.id, folder: "Research")).rows.count, 2,
                "browse offline subtree")
            // Model a second medium without relying on two mounted test disks.
            let second = LibrarySource(
                name: "Spare", device: "B", volume: "test-2", identity: "copy", origin: "snapshot:fixture")
            try other.register(second)
            let spareDB = try other.connect()
            try spareDB.script("stage")
            try spareDB.write(
                """
                INSERT INTO incoming SELECT 'extra.tiff','','123',kind,size,disk,modified,stamp,0,hash,checked
                FROM entries WHERE source=? AND path='Research/Specimen_100%.tiff'
                """, [one.id])
            try other.publish(second, into: spareDB, gaps: 0, progress: ScanProgress())
            c.equal(
                try other.report(.init(page: .protection)).protected, 0, "import does not presume physical independence"
            )
            try other.edit(one)
            let coverage = try other.report(.init(page: .protection, source: one.id))
            c.equal(coverage.protected, 5, "two labelled disks cover one content group")
            c.equal(coverage.exposed, 5, "remaining bytes need a second copy")
            c.equal(coverage.rows.map(\.name), ["same-size"], "equal size without matching checksum stays exposed")
            do {
                try other.importIndex(archive, progress: ScanProgress())
                c.fail("duplicate import accepted")
            } catch is LibraryError { c.pass() }
            let damaged = base.appendingPathComponent("damaged.disklens")
            try Data(contentsOf: archive).dropLast(10).write(to: damaged)
            do {
                try other.importIndex(damaged, progress: ScanProgress())
                c.fail("incomplete import accepted")
            } catch is LibraryError { c.pass() }
            let stop = ScanProgress()
            stop.cancel()
            do {
                try store.index(two, progress: stop)
                c.fail("cancelled scan published")
            } catch is CancellationError { c.pass() }
            try fm.moveItem(at: a, to: base.appendingPathComponent("disconnected"))
            try fm.createDirectory(at: a, withIntermediateDirectories: true)
            snap = try store.snapshot()
            c.expect(!snap.sources[0].online, "replacement at same path treated as offline")
            c.equal(
                try store.report(.init(page: .files, text: "specimen")).rows.count, 1,
                "search after disconnect and reopen")
            do {
                try store.index(one, progress: ScanProgress())
                c.fail("wrong folder accepted")
            } catch is LibraryError { c.pass() }
            c.equal(try store.snapshot().history.count, 2, "no cancelled or disconnected history")
            try Data("delta".utf8).write(to: copy)
            try store.index(two, progress: ScanProgress())
            c.equal(try store.report(.init(page: .duplicates)).rows.count, 0, "modification invalidates hash")
            two = try store.snapshot().sources[1]
            let db = try store.connect()
            try db.script("stage")
            try store.publish(two, into: db, gaps: 1, progress: ScanProgress())
            c.equal(
                try store.report(.init(page: .files, text: "renamed", kind: 4)).rows.count, 1,
                "partial scan keeps old entries stale")
            two = try store.snapshot().sources[1]
            try fm.removeItem(at: copy)
            try store.index(two, progress: ScanProgress())
            c.equal(
                try store.report(.init(page: .files, text: "renamed")).rows.count, 0,
                "complete rescan removes obsolete paths")
            if let exe = LibraryCloud.executable {
                c.section("Local rclone fixture with an isolated configuration")
                let env = [
                    "RCLONE_CONFIG": "/dev/null", "RCLONE_CONFIG_FIXTURE_TYPE": "alias",
                    "RCLONE_CONFIG_FIXTURE_REMOTE": b.path,
                ]
                let remote = try LibraryCloud.list(exe, environment: env).first { $0.name == "fixture" }.unwrap()
                let s = try remote.source(folder: "")
                try store.register(s)
                let cloudDB = try store.connect()
                let sink = try LibrarySink(cloudDB, root: s.path)
                try LibraryCloud.scan(s, sink: sink, progress: ScanProgress(), program: exe, environment: env)
                try store.publish(s, into: cloudDB, gaps: 0, progress: ScanProgress())
                let cloud = try store.report(.init(page: .files, source: s.id, kind: 2))
                c.equal(cloud.rows.count, 1, "remote listing metadata")
                c.equal(cloud.rows.first?.disk, 0, "remote contents use no local space")
                c.equal(cloud.rows.first?.size, 5, "remote logical size retained")
                try store.forget(s)
            }
            try store.forget(one)
            c.equal(try store.snapshot().parts.map(\.files).reduce(0, +), 1, "remaining hard link becomes owner")
            c.expect(fm.fileExists(atPath: b.appendingPathComponent("another-link").path), "forget never deletes data")
            try store.forget(two)
            c.equal(try store.snapshot().sources.count, 0, "remove source")
            c.section("Managed browser connections, account identity and exact inventories")
            let helper = base.appendingPathComponent("connector")
            let key = String(repeating: "a", count: 64)
            let script = """
                #!/bin/sh
                case "$1" in
                    login) echo '{"id":"\(key)","name":"person@example.test","provider":"drive"}' ;;
                    list)
                        echo '['
                        echo '{"ID":"folder-id","Path":"Science","Size":0,"IsDir":true}'
                        i=0
                        while [ "$i" -lt 161 ]; do
                          echo "{\\"ID\\":\\"n$i\\",\\"Path\\":\\"Science/record $i\\",\\"Size\\":8123456789,\\"IsDir\\":false}"
                          i=$((i+1))
                        done
                        echo ']'
                        ;;
                    forget) exit 0 ;;
                    *) exit 1 ;;
                esac
                """
            try script.write(to: helper, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
            let account = try LibraryCloud.login("drive", client: nil, progress: ScanProgress(), helper: helper)
            var managed = try store.mapAccount(account)
            c.equal(managed.managedProvider, "drive", "managed Google source")
            managed.name = "Lab"
            try store.edit(managed)
            let existing = try store.mapAccount(account)
            c.equal(existing.id, managed.id, "same account is not added twice")
            c.equal(existing.name, "Lab", "custom label retained on reconnect")
            let third = try store.mapAccount(
                .init(id: String(repeating: "b", count: 64), name: account.name, provider: "drive"))
            let fourth = try store.mapAccount(
                .init(id: String(repeating: "c", count: 64), name: account.name, provider: "onedrive"))
            c.equal(try store.snapshot().sources.count, 3, "two Google identities plus OneDrive")
            c.expect(fourth.id != third.id, "shared display names can be separate accounts")
            func list() throws {
                let remoteDB = try store.connect()
                let sink = try LibrarySink(remoteDB, root: managed.path)
                try LibraryCloud.scan(managed, sink: sink, progress: ScanProgress(), program: nil, helper: helper)
                try store.publish(managed, into: remoteDB, gaps: 0, progress: ScanProgress())
            }
            try list()
            let inventory = LibraryQuery(page: .files, source: managed.id, folder: "Science", offset: 150, sort: 1)
            let finalPage = try store.report(inventory)
            c.equal(finalPage.matches, 161, "matching record count across pages")
            c.equal(finalPage.rows.count, 11, "final inventory page")
            c.equal(finalPage.rows.first?.size, 8_123_456_789, "exact 64 bit remote length")
            c.equal(finalPage.rows.first?.disk, 0, "zero local bytes")
            c.expect(finalPage.rows.first?.original.hasPrefix("n") == true, "item ID in details")
            let csv = base.appendingPathComponent("inventory.csv")
            c.equal(
                try store.exportCSV(inventory, to: csv, progress: ScanProgress()), 161,
                "CSV contains every filtered page")
            let text = try String(contentsOf: csv, encoding: .utf8)
            c.expect(
                text.contains("Science/record 160") && text.contains("Science/record 0") && text.contains("8123456789"),
                "first and last rows with exact bytes")
            c.equal(LibraryStore.csvField("=x\""), "\"'=x\"\"\"", "formula and quote handling")
            try "#!/bin/sh\necho '['\nexit 4\n".write(to: helper, atomically: false, encoding: .utf8)
            do {
                try list()
                c.fail("incomplete managed list published")
            } catch is LibraryError { c.pass() }
            c.equal(try store.report(inventory).matches, 161, "a rejected grant preserves the complete inventory")

            c.section("Schema v1 to v2 migration materializes hard-link ownership")
            let v1URL = base.appendingPathComponent("v1/catalogue.sqlite")
            try fm.createDirectory(at: v1URL.deletingLastPathComponent(), withIntermediateDirectories: true)
            var rawDB: OpaquePointer?
            guard sqlite3_open_v2(v1URL.path, &rawDB, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
                  let rawDB else { throw LibraryError("Could not create v1 fixture.") }
            let v1SQL = """
                CREATE TABLE sources(
                    id TEXT PRIMARY KEY, name TEXT NOT NULL, place TEXT NOT NULL DEFAULT '',
                    project TEXT NOT NULL DEFAULT '', device TEXT NOT NULL DEFAULT '',
                    volume TEXT NOT NULL, base TEXT NOT NULL, identity TEXT NOT NULL, path TEXT NOT NULL,
                    capacity INTEGER NOT NULL, scanned INTEGER NOT NULL DEFAULT 0,
                    gaps INTEGER NOT NULL DEFAULT 0, origin TEXT NOT NULL DEFAULT '',
                    UNIQUE(volume,base)
                );
                CREATE TABLE entries(
                    source TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE,
                    path TEXT NOT NULL, section TEXT NOT NULL, original TEXT NOT NULL, kind INTEGER NOT NULL,
                    size INTEGER NOT NULL, disk INTEGER NOT NULL, modified INTEGER NOT NULL, stamp TEXT NOT NULL,
                    multi INTEGER NOT NULL, fresh INTEGER NOT NULL DEFAULT 1,
                    hash TEXT, checked INTEGER, UNIQUE(source,path)
                );
                CREATE TABLE labels(source TEXT NOT NULL, section TEXT NOT NULL, title TEXT NOT NULL, PRIMARY KEY(source,section));
                CREATE TABLE history(source TEXT NOT NULL, scanned INTEGER NOT NULL, files INTEGER NOT NULL, disk INTEGER NOT NULL, gaps INTEGER NOT NULL);
                CREATE TABLE sections(source TEXT NOT NULL, section TEXT NOT NULL, files INTEGER NOT NULL, disk INTEGER NOT NULL, logical INTEGER NOT NULL, placeholders INTEGER NOT NULL, PRIMARY KEY(source,section));
                CREATE VIEW owners AS SELECT e.rowid AS eid,e.* FROM entries e;
                CREATE VIEW footprint AS SELECT t.*,coalesce(l.title,nullif(s.project,''),nullif(t.section,''),s.name) AS project FROM sections t JOIN sources s ON s.id=t.source LEFT JOIN labels l ON t.source=l.source AND l.section=t.section;
                CREATE VIEW copies AS SELECT o.*,s.volume,s.device FROM owners o JOIN sources s ON s.id=o.source WHERE o.kind=0 AND o.fresh=1 AND o.hash IS NOT NULL AND o.size>0;
                CREATE VIEW contents AS SELECT hash,size,count(*) AS copies,count(DISTINCT nullif(device,'')) AS devices,min(checked) AS oldest,sum(disk) AS occupied FROM copies GROUP BY hash,size;
                INSERT INTO sources VALUES('s1','A','','','D1','vol1','a','id1','/a',1000,1,0,'');
                INSERT INTO sources VALUES('s2','B','','','D1','vol1','b','id2','/b',1000,1,0,'');
                INSERT INTO entries VALUES('s1','stale','' ,'ino1',0,10,4096,1,'st',1,0,NULL,NULL);
                INSERT INTO entries VALUES('s2','fresh','' ,'ino1',0,10,4096,1,'st',1,1,'h1',10);
                INSERT INTO entries VALUES('s1','tie1','' ,'ino2',0,20,4096,1,'st',1,1,'h2',10);
                INSERT INTO entries VALUES('s2','tie2','' ,'ino2',0,20,4096,1,'st',1,1,'h2',10);
                PRAGMA user_version=1;
                """
            let execRC = sqlite3_exec(rawDB, v1SQL, nil, nil, nil)
            sqlite3_close(rawDB)
            guard execRC == SQLITE_OK else { throw LibraryError("Could not seed v1 fixture.") }
            let migrated = try LibrarySQL(v1URL)
            c.equal(try migrated.scalar("PRAGMA user_version"), 2, "upgraded to schema v2")
            c.equal(try migrated.scalar("SELECT owner FROM entries WHERE path='stale'"), 0, "stale hard link loses ownership")
            c.equal(try migrated.scalar("SELECT owner FROM entries WHERE path='fresh'"), 1, "fresh hard link wins ownership")
            c.equal(try migrated.scalar("SELECT owner FROM entries WHERE path='tie1'"), 1, "lowest rowid wins tie")
            c.equal(try migrated.scalar("SELECT owner FROM entries WHERE path='tie2'"), 0, "higher rowid yields tie")
            c.equal(try migrated.scalar("SELECT count(*) FROM owners"), 2, "owners view reflects materialized column")

            c.section("Partial-hash Verify pre-filter skips non-matching large same-size candidates")
            let preDir = base.appendingPathComponent("Prefilter")
            try fm.createDirectory(at: preDir, withIntermediateDirectories: true)
            let chunk = 262_144
            let dataA = Data(repeating: 0x11, count: chunk)
            var dataB = Data(repeating: 0x11, count: chunk)
            dataB[chunk / 2] = 0x99 // differ only in the middle sample window
            let dataACopy = dataA
            try dataA.write(to: preDir.appendingPathComponent("bigA"))
            try dataB.write(to: preDir.appendingPathComponent("bigB"))
            var preSrc = try LibrarySource.inspect(preDir.path)
            try store.register(preSrc)
            try store.index(preSrc, progress: ScanProgress())
            preSrc = try store.snapshot().sources.first(where: { $0.id == preSrc.id }).unwrap()
            let preStats = try store.verifySummary(preSrc, candidatesOnly: true, progress: ScanProgress())
            c.equal(preStats.prefiltered, 2, "two same-size files differing in middle skipped before full hash")
            c.equal(preStats.skipped, 0, "prefiltered files are not reported as unavailable")
            c.equal(try store.report(.init(page: .duplicates, source: preSrc.id)).rows.count, 0, "no false duplicates")
            // Now make a true duplicate pair and verify they pass the pre-filter and full-hash.
            try dataACopy.write(to: preDir.appendingPathComponent("bigACopy"))
            try store.index(preSrc, progress: ScanProgress())
            preSrc = try store.snapshot().sources.first(where: { $0.id == preSrc.id }).unwrap()
            let matchStats = try store.verifySummary(preSrc, candidatesOnly: true, progress: ScanProgress())
            c.equal(matchStats.prefiltered, 1, "only bigB skipped; bigA and bigACopy match sample")
            c.equal(try store.report(.init(page: .duplicates, source: preSrc.id)).rows.count, 2, "true duplicate pair verified")

            c.section("Compare Drive A vs Drive B, rich Inventory filters, encrypted export, and DB maintenance")
            let cmpA = base.appendingPathComponent("CmpA")
            let cmpB = base.appendingPathComponent("CmpB")
            try fm.createDirectory(at: cmpA, withIntermediateDirectories: true)
            try fm.createDirectory(at: cmpB, withIntermediateDirectories: true)
            let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
            try Data("hello".utf8).write(to: cmpA.appendingPathComponent("same.txt"))
            try Data("hello".utf8).write(to: cmpB.appendingPathComponent("same.txt"))
            try fm.setAttributes([.modificationDate: fixedDate], ofItemAtPath: cmpA.appendingPathComponent("same.txt").path)
            try fm.setAttributes([.modificationDate: fixedDate], ofItemAtPath: cmpB.appendingPathComponent("same.txt").path)
            try Data("only-a".utf8).write(to: cmpA.appendingPathComponent("left.raw"))
            try Data("only-b".utf8).write(to: cmpB.appendingPathComponent("right.raw"))
            try Data("v1".utf8).write(to: cmpA.appendingPathComponent("diff.bin"))
            try Data("v22".utf8).write(to: cmpB.appendingPathComponent("diff.bin"))
            var srcA = try LibrarySource.inspect(cmpA.path)
            var srcB = try LibrarySource.inspect(cmpB.path)
            try store.register(srcA)
            try store.register(srcB)
            try store.index(srcA, progress: ScanProgress())
            try store.index(srcB, progress: ScanProgress())
            srcA = try store.snapshot().sources.first(where: { $0.id == srcA.id }).unwrap()
            srcB = try store.snapshot().sources.first(where: { $0.id == srcB.id }).unwrap()
            let cmp = try store.compare(.init(page: .compare, source: srcA.id, compareSource: srcB.id))
            c.equal(cmp.onlyLeftCount, 1, "one file only on left")
            c.equal(cmp.onlyRightCount, 1, "one file only on right")
            c.equal(cmp.changedCount, 1, "one changed file")
            c.equal(cmp.sameCount, 1, "one matching file")
            c.equal(cmp.rows.count, 3, "default compare filter shows all differences")
            let cmpCSV = base.appendingPathComponent("compare.csv")
            c.equal(try store.exportCompareCSV(.init(page: .compare, source: srcA.id, compareSource: srcB.id), to: cmpCSV, progress: ScanProgress()), 3, "compare CSV exports differences")
            // Multi-drive comparison across 3 sources (A, B, C)
            let cmpC = base.appendingPathComponent("CmpC")
            try fm.createDirectory(at: cmpC, withIntermediateDirectories: true)
            try Data("hello".utf8).write(to: cmpC.appendingPathComponent("same.txt"))
            try fm.setAttributes([.modificationDate: fixedDate], ofItemAtPath: cmpC.appendingPathComponent("same.txt").path)
            try Data("only-a".utf8).write(to: cmpC.appendingPathComponent("left.raw"))
            try Data("v333".utf8).write(to: cmpC.appendingPathComponent("diff.bin"))
            try Data("only-c".utf8).write(to: cmpC.appendingPathComponent("third.mov"))
            var srcC = try LibrarySource.inspect(cmpC.path)
            try store.register(srcC)
            try store.index(srcC, progress: ScanProgress())
            srcC = try store.snapshot().sources.first(where: { $0.id == srcC.id }).unwrap()
            let triQuery = LibraryQuery(page: .compare, compareSources: [srcA.id, srcB.id, srcC.id])
            let tri = try store.compare(triQuery)
            c.equal(tri.sourceIDs.count, 3, "three drives compared")
            c.equal(tri.sameCount, 1, "same.txt matches on all 3 drives")
            c.equal(tri.missingSomeCount, 1, "left.raw is on 2 of 3 drives")
            c.equal(tri.onlyOneCount, 2, "right.raw and third.mov are each on 1 drive")
            c.equal(tri.changedCount, 1, "diff.bin differs across all 3 drives")
            c.equal(tri.missingBySource[srcB.id], 2, "drive B missing left.raw and third.mov")
            c.equal(tri.uniqueBySource[srcC.id], 1, "drive C has 1 unique file")
            c.equal(tri.rows.count, 4, "all differences across 3 drives")
            let triPartial = try store.compare(.init(page: .compare, compareSources: [srcA.id, srcB.id, srcC.id], compareFilter: 2))
            c.equal(triPartial.rows.map(\.path), ["left.raw"], "missing-from-some filter isolates 2-of-3 file")
            let triOnlyOne = try store.compare(.init(page: .compare, compareSources: [srcA.id, srcB.id, srcC.id], compareFilter: 1))
            c.equal(Set(triOnlyOne.rows.map(\.path)), Set(["right.raw", "third.mov"]), "only-on-1 filter")
            let triSame = try store.compare(.init(page: .compare, compareSources: [srcA.id, srcB.id, srcC.id], compareFilter: 4))
            c.equal(triSame.rows.map(\.path), ["same.txt"], "matching-all filter")
            // Verify hash disagreement beats identical size + mtime in multi-drive compare.
            try store.verify(srcA, candidatesOnly: false, progress: ScanProgress())
            try store.verify(srcB, candidatesOnly: false, progress: ScanProgress())
            try store.verify(srcC, candidatesOnly: false, progress: ScanProgress())
            let triVerified = try store.compare(.init(page: .compare, compareSources: [srcA.id, srcB.id, srcC.id], compareFilter: 4))
            c.expect(triVerified.rows.first?.verifiedMatch == true, "verified SHA-256 match across all 3 drives")
            let triCSV = base.appendingPathComponent("compare3.csv")
            c.equal(try store.exportCompareCSV(triQuery, to: triCSV, progress: ScanProgress()), 4, "3-drive matrix CSV exports all diffs")
            let triCSVText = try String(contentsOf: triCSV, encoding: .utf8)
            c.expect(triCSVText.contains("\"Present\"") && triCSVText.contains("2/3") && triCSVText.contains("1/3"), "matrix CSV includes per-row presence ratios")
            // Hash disagreement must beat matching size + modified timestamp.
            let sameC = cmpC.appendingPathComponent("same.txt")
            try Data("hxllo".utf8).write(to: sameC)
            try fm.setAttributes([.modificationDate: fixedDate], ofItemAtPath: sameC.path)
            try store.index(srcC, progress: ScanProgress())
            srcC = try store.snapshot().sources.first(where: { $0.id == srcC.id }).unwrap()
            try store.verify(srcC, candidatesOnly: false, progress: ScanProgress())
            let triConflict = try store.compare(triQuery)
            c.equal(triConflict.sameCount, 0, "hash conflict flips identical size+mtime out of matching")
            c.equal(triConflict.changedCount, 2, "both diff.bin and conflicted same.txt marked different")
            let filteredExt = try store.report(.init(page: .files, source: srcA.id, ext: "RAW"))
            c.equal(filteredExt.rows.map(\.name), ["left.raw"], "case-insensitive extension filter")
            let filteredSize = try store.report(.init(page: .files, source: srcA.id, minSize: 6))
            c.equal(filteredSize.rows.map(\.name), ["left.raw"], "minSize filter")
            let encArchive = base.appendingPathComponent("secret.disklens")
            try store.export(srcA, to: encArchive, passphrase: "correct horse battery staple", progress: ScanProgress())
            let encDest = LibraryStore(url: base.appendingPathComponent("enc-dest/catalogue.sqlite"))
            do {
                try encDest.importIndex(encArchive, progress: ScanProgress())
                c.fail("encrypted archive imported without passphrase")
            } catch let err as LibraryError {
                c.expect(err.needsPassphrase, "missing passphrase requests unlock")
            }
            do {
                try encDest.importIndex(encArchive, passphrase: "wrong", progress: ScanProgress())
                c.fail("encrypted archive imported with wrong passphrase")
            } catch let err as LibraryError {
                c.expect(err.needsPassphrase, "wrong passphrase rejected")
            }
            try encDest.importIndex(encArchive, passphrase: "correct horse battery staple", progress: ScanProgress())
            c.equal(try encDest.snapshot().sources.count, 1, "encrypted archive decrypted and imported")
            let health = try store.checkHealth()
            c.expect(health.ok && health.dbBytes > 0, "catalogue integrity check passes")
            let compacted = try store.compact()
            c.expect(compacted.after > 0, "catalogue compaction succeeds")

            c.section("Deep audit regressions: hard-link Verify, overwrite exports, *.ext, duplicate CSV headers")
            // Single inode with 2 hard links must NOT count as a duplicate candidate.
            let hlDir = base.appendingPathComponent("HardlinkOnly")
            try fm.createDirectory(at: hlDir, withIntermediateDirectories: true)
            let hlOrig = hlDir.appendingPathComponent("only-one-inode.bin")
            try Data(repeating: 0x42, count: 128).write(to: hlOrig)
            try fm.linkItem(at: hlOrig, to: hlDir.appendingPathComponent("second-name.bin"))
            var hlSrc = try LibrarySource.inspect(hlDir.path)
            try store.register(hlSrc)
            try store.index(hlSrc, progress: ScanProgress())
            hlSrc = try store.snapshot().sources.first(where: { $0.id == hlSrc.id }).unwrap()
            _ = try store.verifySummary(hlSrc, candidatesOnly: true, progress: ScanProgress())
            let hlRows = try store.report(.init(page: .files, source: hlSrc.id, kind: 1)).rows
            c.expect(hlRows.allSatisfy { $0.hash.isEmpty }, "hard link to same inode is not falsely treated as duplicate candidate")
            // Overwrite existing CSV and .disklens exports atomically.
            try Data("old".utf8).write(to: cmpCSV)
            c.equal(try store.exportCompareCSV(triQuery, to: cmpCSV, progress: ScanProgress()), 5, "compare CSV overwrites existing file")
            let invCSV = base.appendingPathComponent("inv-overwrite.csv")
            try Data("old".utf8).write(to: invCSV)
            c.equal(try store.exportCSV(.init(page: .files, source: srcA.id, ext: "*.RAW"), to: invCSV, progress: ScanProgress()), 1, "*.RAW filter and overwrite CSV succeed")
            try Data("old".utf8).write(to: encArchive)
            try store.export(srcA, to: encArchive, passphrase: "pw2", progress: ScanProgress())
            c.expect(fm.fileExists(atPath: encArchive.path), "encrypted export overwrites existing file")
            // Duplicate drive names get disambiguated with [CODE] in matrix CSV headers.
            var origBName = srcB
            origBName.name = srcA.name
            try store.edit(origBName)
            let dupHeaderCSV = base.appendingPathComponent("dup-header.csv")
            _ = try store.exportCompareCSV(.init(page: .compare, compareSources: [srcA.id, srcB.id]), to: dupHeaderCSV, progress: ScanProgress())
            let dupHeader = try String(contentsOf: dupHeaderCSV, encoding: .utf8).components(separatedBy: "\r\n").first ?? ""
            c.expect(dupHeader.contains("[\(srcA.code)]") && dupHeader.contains("[\(srcB.code)]"), "duplicate drive names disambiguated in CSV header")
            // FTS5 integrity check runs cleanly inside checkHealth().
            let postHealth = try store.checkHealth()
            c.expect(postHealth.ok && postHealth.details.contains("search index"), "checkHealth validates FTS5 search index")
            // edit() rejects blank names and trims surrounding whitespace.
            var badEdit = srcA
            badEdit.name = "   "
            do {
                try store.edit(badEdit)
                c.fail("blank source name accepted")
            } catch is LibraryError { c.pass() }
            var paddedEdit = srcA
            paddedEdit.name = "  Drive A  "
            paddedEdit.place = "  Shelf 1  "
            try store.edit(paddedEdit)
            let reloadedA = try store.snapshot().sources.first(where: { $0.id == srcA.id }).unwrap()
            c.equal(reloadedA.name, "Drive A", "source name trimmed on edit")
            c.equal(reloadedA.place, "Shelf 1", "source place trimmed on edit")
            // Out-of-range offset returns empty rows with accurate totals instead of crashing.
            let pastEnd = try store.compare(.init(page: .compare, compareSources: [srcA.id, srcB.id], offset: 9_999))
            c.expect(pastEnd.rows.isEmpty && !pastEnd.more && pastEnd.totalMatches > 0, "compare handles out-of-range offset cleanly")

            c.section("Phase 1: Watch Folder Auto-Sync (.disklens export/import and cross-OS disk warning)")
            let watchDir = base.appendingPathComponent("WatchSync")
            try fm.createDirectory(at: watchDir, withIntermediateDirectories: true)
            let syncExport = try LibraryWatchSync.sync(store: store, folder: watchDir, exportLocal: true)
            c.expect(syncExport.exported >= 1, "watch sync exports local indexed sources")
            // Second independent computer syncs the same folder.
            let peerStoreB = LibraryStore(url: base.appendingPathComponent("peerB-lib/catalogue.sqlite"))
            let syncImport = try LibraryWatchSync.sync(store: peerStoreB, folder: watchDir, exportLocal: false)
            c.equal(syncImport.imported, syncExport.exported, "second computer imports all exported snapshots")
            let syncRepeat = try LibraryWatchSync.sync(store: peerStoreB, folder: watchDir, exportLocal: false)
            c.equal(syncRepeat.imported, 0, "unchanged snapshots are not re-imported")
            // Encrypted snapshot in watch folder is skipped without passphrase, imported with passphrase.
            let encWatchFile = watchDir.appendingPathComponent("encrypted-peer.disklens")
            try store.export(srcA, to: encWatchFile, passphrase: "watch-secret", progress: ScanProgress())
            let peerStoreC = LibraryStore(url: base.appendingPathComponent("peerC-lib/catalogue.sqlite"))
            let skipEnc = try LibraryWatchSync.sync(store: peerStoreC, folder: watchDir, exportLocal: false)
            c.equal(skipEnc.encryptedSkipped, 1, "encrypted snapshot skipped when no passphrase provided")
            let encOnlyDir = base.appendingPathComponent("WatchEncOnly")
            try fm.createDirectory(at: encOnlyDir, withIntermediateDirectories: true)
            try fm.copyItem(at: encWatchFile, to: encOnlyDir.appendingPathComponent("enc.disklens"))
            let peerStoreD = LibraryStore(url: base.appendingPathComponent("peerD-lib/catalogue.sqlite"))
            let importedEnc = try LibraryWatchSync.sync(
                store: peerStoreD, folder: encOnlyDir, exportLocal: false, passphrase: "watch-secret")
            c.equal(importedEnc.imported, 1, "encrypted snapshot imported with matching passphrase")

            // Phases 2 & 3: Real multi-process virtual two-peer mTLS integration via disklens-peer binary.
            let peerBinary = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("build/peer/darwin-arm64/disklens-peer")
            if fm.isExecutableFile(atPath: peerBinary.path) {
                c.section("Phases 2 & 3: Live two-process mTLS peer sync and remote Scanner")
                let serverDir = base.appendingPathComponent("peer-server-data")
                let clientDir = base.appendingPathComponent("peer-client-data")
                let remoteShare = base.appendingPathComponent("RemoteShare")
                let remoteSnaps = base.appendingPathComponent("RemoteSnaps")
                try fm.createDirectory(at: remoteShare.appendingPathComponent("Media"), withIntermediateDirectories: true)
                try fm.createDirectory(at: remoteSnaps, withIntermediateDirectories: true)
                let origMedia = remoteShare.appendingPathComponent("Media/clip.mp4")
                try Data(repeating: 0x55, count: 16_384).write(to: origMedia)
                try fm.linkItem(at: origMedia, to: remoteShare.appendingPathComponent("Media/clip-link.mp4"))
                try Data("readme".utf8).write(to: remoteShare.appendingPathComponent("info.txt"))
                try fm.createSymbolicLink(atPath: remoteShare.appendingPathComponent("sym").path, withDestinationPath: "/etc")
                try store.export(srcA, to: remoteSnaps.appendingPathComponent("drive-a.disklens"), progress: ScanProgress())
                _ = try PeerHelper.initIdentity(dataDir: serverDir.path, helper: peerBinary)
                _ = try PeerHelper.initIdentity(dataDir: clientDir.path, helper: peerBinary)
                let addedShare = try PeerHelper.addShare(
                    name: "Remote Lab", path: remoteShare.path, dataDir: serverDir.path, helper: peerBinary)
                let codeInfo = try PeerHelper.createPairCode(dataDir: serverDir.path, helper: peerBinary)

                // Pick a free loopback port.
                let sock = socket(AF_INET, SOCK_STREAM, 0)
                var sin = sockaddr_in()
                sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                sin.sin_family = sa_family_t(AF_INET)
                sin.sin_addr.s_addr = inet_addr("127.0.0.1")
                sin.sin_port = 0
                let bindOK = withUnsafePointer(to: &sin) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                    }
                }
                var actualLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                _ = withUnsafeMutablePointer(to: &sin) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        getsockname(sock, $0, &actualLen)
                    }
                }
                let port = Int(UInt16(bigEndian: sin.sin_port))
                close(sock)
                c.expect(bindOK && port > 0, "allocated free loopback port for virtual peer")

                let serverProc = Process()
                serverProc.executableURL = peerBinary
                serverProc.arguments = [
                    "--data-dir", serverDir.path,
                    "serve", "--listen", "127.0.0.1:\(port)",
                    "--snapshot-dir", remoteSnaps.path,
                ]
                serverProc.standardOutput = FileHandle.nullDevice
                serverProc.standardError = FileHandle.nullDevice
                try serverProc.run()
                defer {
                    serverProc.terminate()
                    serverProc.waitUntilExit()
                }
                Thread.sleep(forTimeInterval: 0.35)

                let addr = "127.0.0.1:\(port)"
                let paired = try PeerHelper.pair(
                    address: addr, code: codeInfo.code, name: "Virtual Lab",
                    dataDir: clientDir.path, helper: peerBinary)
                c.equal(paired.name, "Virtual Lab", "paired over mTLS with one-time code")

                let remoteList = try PeerHelper.remoteSources(
                    peer: paired.id, dataDir: clientDir.path, helper: peerBinary)
                c.equal(remoteList.count, 2, "remote peer exposes 1 share and 1 snapshot")

                // Pull snapshots including on-demand live share snapshot (v1 .disklens) and import both!
                let pulledDir = base.appendingPathComponent("PulledSnaps")
                try fm.createDirectory(at: pulledDir, withIntermediateDirectories: true)
                let pulled = try PeerHelper.pullSnapshots(
                    peer: paired.id, into: pulledDir, includeLive: true, dataDir: clientDir.path, helper: peerBinary)
                c.equal(pulled.count, 2, "pulled static + on-demand live share snapshot over mTLS+gzip")
                let pullLib = LibraryStore(url: base.appendingPathComponent("pulled-lib/catalogue.sqlite"))
                for snap in pulled {
                    try pullLib.importIndex(snap, progress: ScanProgress())
                }
                c.equal(try pullLib.snapshot().sources.count, 2, "both static and live share snapshots imported into Library")

                // Stream live read-only remote scan into native ScanResult and confirm incremental folder callbacks!
                var streamedFolders: [String] = []
                let liveReport = try PeerHelper.streamScan(
                    peer: paired.id, shareID: addedShare.id, top: 20, progress: ScanProgress(),
                    dataDir: clientDir.path, helper: peerBinary
                ) { update in
                    streamedFolders.append(update.path)
                }
                c.expect(streamedFolders.contains("Media"), "remote scan streamed incremental Media folder update")
                let liveResult = liveReport.toScanResult(peer: paired)
                c.expect(liveResult.isRemote, "remote scan marked strictly read-only")
                c.equal(liveResult.root.fileCount, 3, "remote scan found 3 files and skipped symlink")
                c.equal(liveResult.hardLinkDuplicates, 1, "remote scan counted hard link once")
                c.equal(liveResult.extensions["mp4"]?.count, 1, "remote mp4 extension deduplicated")
                c.equal(liveResult.extensions["txt"]?.count, 1, "remote txt extension tallied")
                c.expect(liveResult.topFiles.first?.path.contains("clip") == true, "top file mapped with peer prefix")

                // Unpair immediately revokes remote access.
                try PeerHelper.unpair(id: paired.id, dataDir: clientDir.path, helper: peerBinary)
                do {
                    _ = try PeerHelper.remoteSources(peer: paired.id, dataDir: clientDir.path, helper: peerBinary)
                    c.fail("unpaired peer still allowed access")
                } catch is LibraryError { c.pass() }
            }

            // Incremental cloud delta apply + SmartFilterPreset round-trip.
            c.section("Cloud delta apply and SmartFilterPreset")
            let deltaStore = LibraryStore(url: base.appendingPathComponent("delta-lib/catalogue.sqlite"))
            let cloudSrc = LibrarySource(
                name: "Google Drive · Test",
                volume: "account:drive:" + String(repeating: "a", count: 64),
                identity: String(repeating: "a", count: 64),
                path: "Google Drive · Test:",
                origin: "remote:login:drive")
            try deltaStore.register(cloudSrc)
            let deltaDB = try deltaStore.connect()
            let initialRecs = [
                LibraryRecord(path: "Docs/old.txt", original: "cid-1", kind: 2, size: 100, disk: 0, modified: 10, stamp: "t1", multi: 0),
                LibraryRecord(path: "Docs/remove.txt", original: "cid-2", kind: 2, size: 50, disk: 0, modified: 10, stamp: "t1", multi: 0),
            ]
            try deltaStore.applyCloudDelta(cloudSrc, items: initialRecs, deletedIDs: [], into: deltaDB, progress: ScanProgress())
            let savedCloud = try deltaStore.snapshot().sources.first.unwrap()
            let movedRecs = [
                LibraryRecord(path: "Archive/renamed.txt", original: "cid-1", kind: 2, size: 220, disk: 0, modified: 20, stamp: "t2", multi: 0),
                LibraryRecord(path: "New/added.raw", original: "cid-3", kind: 2, size: 900, disk: 0, modified: 25, stamp: "t2", multi: 0),
            ]
            try deltaStore.applyCloudDelta(savedCloud, items: movedRecs, deletedIDs: ["cid-2"], into: deltaDB, progress: ScanProgress())
            let afterSnap = try deltaStore.snapshot()
            c.equal(afterSnap.totals.files, 2, "delta rename+delete+add leaves 2 live cloud files")
            c.equal(afterSnap.totals.logical, 1120, "delta logical total updated accurately")
            let deltaQuery = try deltaStore.report(LibraryQuery(page: .files, source: savedCloud.id, sort: 2))
            c.equal(deltaQuery.rows.map(\.path), ["Archive/renamed.txt", "New/added.raw"], "rename removed old path with no duplicate")

            let preset = SmartFilterPreset(
                id: "p1", name: "Big RAW", page: .files, kind: 1, minSize: 50_000_000, minAgeDays: 365, ext: "raw", sort: 0)
            let encodedPreset = try JSONEncoder().encode([preset])
            let decodedPreset = try JSONDecoder().decode([SmartFilterPreset].self, from: encodedPreset)
            c.equal(decodedPreset, [preset], "SmartFilterPreset encodes and decodes cleanly")

        } catch { c.fail("Library: \(error.localizedDescription) \(error)") }
    }
}

extension Optional {
    fileprivate func unwrap() throws -> Wrapped {
        guard let self else { throw LibraryError("Missing test fixture.") }
        return self
    }
}
