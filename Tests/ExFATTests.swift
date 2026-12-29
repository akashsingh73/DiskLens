import Foundation

/// Scans a real exFAT drive: a small disk image made and mounted for the test (`hdiutil`, no
/// administrator password needed). Two things are different there. Folders take space of their
/// own and say they hold a single link, so how much one holds can't be told before reading it.
/// And macOS finds a file by name by searching its whole folder, so reading a big folder file by
/// file takes time that grows with the square of its size: a folder of 88,000 files near the top
/// of a USB drive once kept the tree from appearing for over a minute.
extension DiskLensTests {
    @MainActor
    static func exFATTests(_ c: Checks) {
        c.section("A real exFAT drive (disk image)")
        let drive: DiskImage
        do {
            drive = try DiskImage(fileSystem: "ExFAT")
        } catch {
            print("  skipped: couldn't make and mount an exFAT disk image here (\(error))")
            return
        }
        defer { drive.remove() }
        let root = drive.mountPoint
        guard drive.fileSystemName == "exfat" else {
            print("  skipped: the disk image is \(drive.fileSystemName), not exFAT")
            return
        }

        // A big folder, a few folders inside each other, and a file at the top.
        let fm = FileManager.default
        let bigCount = 2_000
        var made = true
        made = made && (try? fm.createDirectory(atPath: root + "/Big", withIntermediateDirectories: true)) != nil
        for i in 0..<bigCount {
            made = made && fm.createFile(atPath: root + "/Big/file \(i).txt", contents: Data(repeating: 0x61, count: 1_000 + i))
        }
        made = made && (try? fm.createDirectory(atPath: root + "/Small/a/b", withIntermediateDirectories: true)) != nil
        made = made && fm.createFile(atPath: root + "/Small/a/b/deep.bin", contents: Data(repeating: 0x62, count: 50_000))
        made = made && fm.createFile(atPath: root + "/top.bin", contents: Data(repeating: 0x63, count: 100_000))
        guard made else {
            c.fail("couldn't write the test files to the exFAT disk image")
            return
        }

        // Exercise automatic registration at an actual volume boundary. Keep
        // the catalogue, history and folder snapshots off the test volume.
        do {
            let home = fm.temporaryDirectory.appendingPathComponent("volume-scan-\(UUID())")
            let store = LibraryStore(url: home.appendingPathComponent("Library/catalogue.sqlite"))
            HistoryStore.testFolder = home
            let app = AppModel(store: store)
            defer {
                app.library.close()
                HistoryStore.waitForWrites()
                HistoryStore.testFolder = nil
                try? fm.removeItem(at: home)
            }
            app.scan(path: root)
            guard runMainLoop(until: { !app.isScanning }), case .saved(let q, _) = app.inventoryState else {
                c.fail("couldn't save the exFAT inventory: \(app.errorText)")
                return
            }
            let first = try store.snapshot()
            c.equal(first.sources.count, 1, "one source for the entire drive")
            c.equal(first.sources.first?.base, "", "the drive is a volume root")
            c.expect(try store.report(.init(page: .files, source: q.source, folder: "Big")).matches >= bigCount,
                     "the full drive inventory includes every file in Big")
            app.rescan()
            c.expect(runMainLoop(until: { !app.isScanning }), "drive rescan finished")
            let second = try store.snapshot()
            c.equal(second.sources.map(\.id), [q.source], "drive rescan reuses the same source")
            c.equal(second.history.count, 2, "both completed scans recorded")
        } catch { c.fail("exFAT automatic inventory: \(error)") }

        /// The files a folder holds, as the disk lists them. That includes the "._" files macOS keeps
        /// there for details exFAT can't store (FileManager leaves them out), which take space like
        /// any file, and which du counts too.
        func files(in path: String) -> Int {
            guard let dir = opendir(path) else { return -1 }
            defer { closedir(dir) }
            var count = 0
            while let entry = readdir(dir) {
                let name = NameTools.name(of: entry)
                var st = stat()
                guard name != ".", name != "..", lstat(path + "/" + name, &st) == 0 else { continue }
                if (st.st_mode & S_IFMT) != S_IFDIR { count += 1 }
            }
            return count
        }

        var big = stat()
        guard lstat(root + "/Big", &big) == 0 else {
            c.fail("couldn't look at the big folder")
            return
        }
        c.equal(big.st_nlink, 1, "an exFAT folder says it holds one link, whatever is in it")
        c.expect(big.st_blocks > 0, "an exFAT folder takes space of its own")

        // The tree appears once the drive's own top is read: the big folder is read after that.
        let inbox = ScanInbox()
        var pendingAtShow: [String] = []
        var filesAtShow = -1
        var shown: ScanResult?
        let outcome = ScanEngine.stream(path: root, displayName: "Drive", topCount: 10, progress: ScanProgress(),
                                        showTree: { tree in
            shown = tree
            pendingAtShow = tree.root.children.filter(\.pending).map(\.name).sorted()
            filesAtShow = tree.root.fileCount
        }, deliver: { inbox.add($0) })
        guard case .finished(let result) = outcome, shown === result else {
            c.fail("the exFAT scan didn't finish with the tree it showed")
            return
        }
        c.expect(pendingAtShow.contains("Big") && pendingAtShow.contains("Small"),
                 "the folders at the top are still to read when the tree appears (\(pendingAtShow))")
        c.equal(filesAtShow, files(in: root), "only the files at the top are counted when the tree appears")
        result.fillIn(inbox.takeAll())
        c.equal(result.piecesWaiting, 0, "every folder arrives")

        guard let bigNode = result.root.descendant(atPath: root + "/Big") else {
            c.fail("the big folder isn't in the tree")
            return
        }
        let bigFiles = files(in: root + "/Big")
        c.expect(bigFiles >= bigCount, "the big folder holds the files written to it")
        c.equal(bigNode.fileCount, bigFiles, "every file in the big folder is counted")
        c.equal(bigNode.folderAllocated, Int64(big.st_blocks) * 512, "the space the big folder takes itself is counted")
        c.equal(result.root.descendant(atPath: root + "/Small/a/b")?.fileCount, files(in: root + "/Small/a/b"),
                "folders inside each other are read")
        c.equal(result.unreadableFolders, 0, "every folder can be read")
        if let du = Du.kilobytes(root) {
            c.equal((result.root.allocated + 1023) / 1024, du, "space on disk matches du -skx (KiB)")
        } else {
            c.fail("couldn't run du on the exFAT disk image")
        }

        // Details reads a folder in one pass there too, with the same details as file by file.
        guard let fast = FolderReader.files(in: root + "/Big", uncounted: nil) else {
            c.fail("couldn't read the big folder in one pass")
            return
        }
        var slow: [FolderFile] = []
        _ = FolderReader.readFileByFile(root + "/Big") { slow += $0; return true }
        func describe(_ files: [FolderFile]) -> [String] {
            files.map { f in "\(f.name) \(f.facts.size) \(f.facts.allocated) \(f.facts.modified) \(f.facts.links)" }.sorted()
        }
        c.equal(fast.count, bigFiles, "reading the big folder in one pass finds every file")
        c.expect(describe(fast) == describe(slow), "each file's details match asking for it by name")
    }
}

/// A disk image made for a test and mounted, until `remove()`.
final class DiskImage {
    let mountPoint: String
    private let folder: String

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    /// Throws where an image can't be made or mounted (hdiutil missing or not allowed), saying why.
    init(fileSystem: String, megabytes: Int = 64) throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("DiskLensImage-\(UUID().uuidString)")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        guard let real = realpath(base.path, nil) else { throw Failure(description: "no temporary folder") }
        folder = String(cString: real)
        free(real)
        mountPoint = folder + "/Drive"
        let image = folder + "/drive.dmg"
        do {
            try Self.hdiutil(["create", "-size", "\(megabytes)m", "-fs", fileSystem, "-volname", "DLTEST",
                              "-type", "UDIF", "-quiet", image])
            try fm.createDirectory(atPath: mountPoint, withIntermediateDirectories: true)
            try Self.hdiutil(["attach", "-nobrowse", "-noverify", "-noautoopen", "-mountpoint", mountPoint,
                              "-quiet", image])
        } catch {
            try? fm.removeItem(atPath: folder)
            throw error
        }
    }

    /// The kind of file system mounted ("exfat", "msdos", "apfs"…).
    var fileSystemName: String {
        var info = statfs()
        guard statfs(mountPoint, &info) == 0 else { return "unknown" }
        return withUnsafeBytes(of: &info.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    func remove() {
        try? Self.hdiutil(["detach", mountPoint, "-force", "-quiet"])
        try? FileManager.default.removeItem(atPath: folder)
    }

    /// Runs hdiutil; throws its complaint if it fails. (Its warnings about newer ways to do the
    /// same, in `diskutil image`, are left out.)
    private static func hdiutil(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        let errors = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        try process.run()
        let output = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus != 0 else { return }
        let complaint = output.split(separator: "\n").filter { !$0.contains("WARNING") }.joined(separator: " ")
        throw Failure(description: "hdiutil \(arguments[0]): " + (complaint.isEmpty ? "failed" : complaint))
    }
}
