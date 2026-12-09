import Foundation

/// What can't go to the Trash, and moving several things there at once.
extension DiskLensTests {
    @MainActor
    static func trashRuleTests(_ c: Checks) {
        c.section("What stays out of the Trash")
        let home = NSHomeDirectory()
        let cloudDocs = home + "/Library/Mobile Documents/com~apple~CloudDocs"
        let googleDrive = home + "/Library/CloudStorage/GoogleDrive-someone@example.com"
        for path in [home + "/Documents", home + "/Desktop", home + "/Downloads", home + "/Pictures",
                     home + "/Library/Mobile Documents", cloudDocs, home + "/Library/Mobile Documents/iCloud~com~apple~Pages",
                     home + "/Library/CloudStorage", googleDrive, googleDrive + "/My Drive"] {
            c.expect(FileActions.refusal(for: path) != nil, "\(path) stays")
        }
        for path in [home + "/Documents/Old", cloudDocs + "/Old", googleDrive + "/My Drive/Old",
                     home + "/Library/CloudStorage/Dropbox/Old", home + "/Library/Caches/com.example.app",
                     home + "/Library/Developer"] {
            c.expect(FileActions.refusal(for: path) == nil, "\(path) can go")
        }

        c.section("Cloud folders going to the Trash")
        c.equal(FileActions.cloudService(of: cloudDocs + "/Old"), "iCloud Drive", "in iCloud Drive")
        c.equal(FileActions.cloudService(of: googleDrive + "/My Drive/Old"), "Google Drive", "in Google Drive")
        c.equal(FileActions.cloudService(of: home + "/Library/CloudStorage/Dropbox/Old"), "Dropbox", "in Dropbox")
        c.equal(FileActions.cloudService(of: home + "/Library/CloudStorage/OneDrive-Personal/Old"), "OneDrive", "in OneDrive")
        c.equal(FileActions.cloudService(of: "/Volumes/Backup/Old"), nil, "not in the cloud")

        c.section("What macOS won't let go")
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("DiskLensTrash-\(UUID().uuidString)").path
        let guarded = base + "/Guarded"
        let locked = base + "/locked.txt"
        let fixed = base + "/Fixed"
        defer {
            _ = run("/bin/chmod", ["-a", "everyone deny delete", guarded])
            chflags(locked, 0)
            chmod(fixed, 0o755)
            try? fm.removeItem(atPath: base)
        }
        guard (try? fm.createDirectory(atPath: guarded + "/inside", withIntermediateDirectories: true)) != nil,
              (try? fm.createDirectory(atPath: fixed, withIntermediateDirectories: true)) != nil,
              fm.createFile(atPath: locked, contents: Data("x".utf8)) else {
            c.fail("couldn't make the test folder")
            return
        }
        c.equal(FileActions.refusalOnDisk(guarded), nil, "an ordinary folder can go")
        // The rule macOS puts on ~/Library/Caches, Documents, Downloads and others.
        if run("/bin/chmod", ["+a", "everyone deny delete", guarded]) {
            c.expect(FileActions.refusalOnDisk(guarded) != nil, "a folder with a \"deny delete\" rule stays")
            c.equal(FileActions.refusalOnDisk(guarded + "/inside"), nil, "what is inside it can go")
        } else {
            c.fail("couldn't add a \"deny delete\" rule")
        }
        if chflags(locked, UInt32(UF_IMMUTABLE)) == 0 {
            c.expect(FileActions.refusalOnDisk(locked) != nil, "a locked file stays")
        }
        chmod(fixed, 0o555)
        c.expect(FileActions.refusalOnDisk(fixed) != nil, "a folder that can't be changed stays (it can't be moved)")
        c.equal(FileActions.refusalOnDisk(base + "/gone"), nil, "something already gone is left to the move to say so")
        c.expect(FileActions.check(base, findLink: false).refusal == nil, "the check passes an ordinary folder")

        batchTrashTests(c)
    }

    /// Several things at once, as `AppModel.trash(_:)` takes them out of the scan: hard links whose
    /// space is counted through another link first, then folders, then files. With both links to
    /// one file going together, the scan must still match a new scan afterwards.
    @MainActor
    private static func batchTrashTests(_ c: Checks) {
        c.section("Moving several things to the Trash at once")
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("DiskLensBatch-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: base) }
        guard (try? fm.createDirectory(at: base, withIntermediateDirectories: true)) != nil,
              let real = realpath(base.path, nil) else {
            c.fail("couldn't make the test folder")
            return
        }
        let root = String(cString: real)
        free(real)
        func write(_ relative: String, _ bytes: Int) {
            try? fm.createDirectory(atPath: ((root + "/" + relative) as NSString).deletingLastPathComponent,
                                    withIntermediateDirectories: true)
            fm.createFile(atPath: root + "/" + relative, contents: Data(repeating: 0x63, count: bytes))
        }
        write("one/pair.bin", 200_000)                 // a file with a link in another folder: both go
        try? fm.createDirectory(atPath: root + "/two", withIntermediateDirectories: true)
        link(root + "/one/pair.bin", root + "/two/pair-link.bin")
        write("gone/inner.bin", 90_000)                // a folder holding a link whose other link goes too
        try? fm.createDirectory(atPath: root + "/three", withIntermediateDirectories: true)
        link(root + "/gone/inner.bin", root + "/three/inner-link.bin")
        write("gone/plain.txt", 5_000)
        write("stay/kept.txt", 7_000)

        func scan() -> ScanResult? {
            guard case .finished(let result) = ScanEngine.scan(path: root, displayName: "Batch", topCount: 20,
                                                               progress: ScanProgress()) else { return nil }
            return result
        }
        guard let result = scan(), let gone = result.root.descendant(atPath: root + "/gone") else {
            c.fail("the batch folder scan didn't finish")
            return
        }
        func facts(_ path: String) -> FileFacts? {
            var st = stat()
            return lstat(path, &st) == 0 ? FileFacts(st) : nil
        }
        guard let pair = facts(root + "/one/pair.bin"), let inner = facts(root + "/gone/inner.bin") else {
            c.fail("couldn't look at the test files")
            return
        }
        // Which link of each file the scan counted depends on which folder it read first.
        let pairCountedIn = result.root.descendant(atPath: root + "/one")?.uncountedLinks == nil ? "one" : "two"
        let pairCounted = pairCountedIn == "one" ? "one/pair.bin" : "two/pair-link.bin"
        let pairUncounted = pairCountedIn == "one" ? "two/pair-link.bin" : "one/pair.bin"

        // Going: both links of "pair", the folder "gone", and the other link of the file in it.
        let counted = CountedFiles.read(FileTally.folders(in: gone, path: gone.path), now: result.scanTime,
                                        progress: ScanProgress())
        for relative in [pairCounted, pairUncounted, "three/inner-link.bin"] { unlink(root + "/" + relative) }
        try? fm.removeItem(atPath: root + "/gone")

        // Hard links counted elsewhere first: the uncounted link of "pair", and of the file in "gone" if
        // the scan counted it there.
        func removeFile(_ relative: String, _ facts: FileFacts, uncounted: Bool) {
            let path = root + "/" + relative
            guard let folder = result.root.descendant(atPath: (path as NSString).deletingLastPathComponent) else {
                c.fail("no folder for \(relative)")
                return
            }
            result.removeFile(path, in: folder, size: facts.size, allocated: facts.allocated, modified: facts.modified,
                              uncountedLink: uncounted ? facts.key : nil, link: uncounted ? nil : facts.key)
        }
        removeFile(pairUncounted, pair, uncounted: true)
        let innerLinkUncounted = result.root.descendant(atPath: root + "/three")?.uncountedLinks?[inner.key] != nil
        if innerLinkUncounted { removeFile("three/inner-link.bin", inner, uncounted: true) }
        // Then the folder, then the files left.
        result.removeFolder(gone, path: root + "/gone", files: counted)
        removeFile(pairCounted, pair, uncounted: false)
        if !innerLinkUncounted { removeFile("three/inner-link.bin", inner, uncounted: false) }

        guard let fresh = scan() else {
            c.fail("couldn't scan again")
            return
        }
        c.equal(result.root.allocated, fresh.root.allocated, "space on disk matches a new scan")
        c.equal(result.root.fileCount, fresh.root.fileCount, "files match")
        c.equal(result.hardLinkDuplicates, fresh.hardLinkDuplicates, "extra hard links match")
        c.equal(result.root.uncountedLinksBelow, fresh.root.uncountedLinksBelow, "extra links in the tree match")
        c.expect(result.extensions == fresh.extensions && result.ageAllocated == fresh.ageAllocated,
                 "File Types and Ages match")
    }

    /// Runs a command; true if it worked.
    private static func run(_ tool: String, _ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}
