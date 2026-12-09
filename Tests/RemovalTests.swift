import AppKit

/// Asking before things go, deleting at once rather than moving to the Trash, a drive's own
/// Trash, and putting things back (Undo): on the disk, and in the scan.
extension DiskLensTests {
    @MainActor
    static func removalTests(_ c: Checks) {
        wordingTests(c)
        keyTests(c)
        driveTrashTests(c)
        readBackTests(c)
        partialDeleteTests(c)
        driveRemovalTests(c)
    }

    // MARK: - What the question says

    @MainActor
    private static func wordingTests(_ c: Checks) {
        c.section("What the Trash and Delete questions say")
        typealias Question = FileActions.RemovalQuestion
        let undoLine = "You can put it back with Edit ▸ Undo (⌘Z), or from the Trash until you empty it."

        var one = Question(names: ["Old"], sizeText: "1.2 GB")
        var words = FileActions.wording(for: one)
        c.equal(words.title, "Move “Old” to the Trash?", "one item: named in the title")
        c.equal(words.message, "It takes 1.2 GB. " + undoLine, "its size, and how to put it back")
        c.equal(words.button, "Move to Trash", "the button says what it does")
        c.expect(!words.offersDelete, "on the startup disk, no Delete Immediately button")

        one.drive = "Backup"
        words = FileActions.wording(for: one)
        c.expect(words.offersDelete, "on a drive, Delete Immediately is offered")
        c.equal(words.message, "It takes 1.2 GB. The Trash keeps it on “Backup” until you empty it, so the space doesn't come back until then. Delete Immediately frees it at once. " + undoLine,
                "on a drive, it says the space stays taken until the Trash is emptied")

        one.deleting = true
        words = FileActions.wording(for: one)
        c.equal(words.title, "Delete “Old” immediately?", "deleting: the title says so")
        c.equal(words.message, "It takes 1.2 GB. It's deleted at once, without going to the Trash. You can't undo this.",
                "deleting: no Trash and no Undo")
        c.equal(words.button, "Delete", "deleting: the button is Delete")
        c.expect(!words.offersDelete, "deleting: no second Delete button")

        let link = Question(names: ["copy.bin"], sizeText: "0 bytes", freesNothing: true, drive: "Backup")
        words = FileActions.wording(for: link)
        c.expect(words.message.hasPrefix("It's a hard link"), "a hard link frees nothing, and it says so")
        c.expect(!words.offersDelete, "deleting a hard link at once frees nothing either: not offered")

        let several = Question(names: ["a", "b", "c"], sizeText: "3 MB", left: 2, cloud: ["iCloud Drive"])
        words = FileActions.wording(for: several)
        c.equal(words.title, "Move 3 items to the Trash?", "several: counted in the title")
        c.equal(words.message, "They take 3 MB. Some are in iCloud Drive: moving them to the Trash removes them from iCloud Drive on all your devices too. 2 items that can't be moved stay where they are. You can put them back with Edit ▸ Undo (⌘Z), or from the Trash until you empty it.",
                "several: size, the cloud, what stays, and Undo")
        var deletingSeveral = several
        deletingSeveral.deleting = true
        words = FileActions.wording(for: deletingSeveral)
        c.equal(words.title, "Delete 3 items immediately?", "several deleted: counted in the title")
        c.equal(words.message, "They take 3 MB. Some are in iCloud Drive: deleting them removes them from iCloud Drive on all your devices too. 2 items that can't be deleted stay where they are. They're deleted at once, without going to the Trash. You can't undo this.",
                "several deleted: the same, without the Trash")

        let caches = Question(names: ["x", "y"], container: "“Caches”", sizeText: "40 MB",
                              advice: "Apps make their caches again as needed; quit them first.")
        words = FileActions.wording(for: caches)
        c.equal(words.title, "Move everything in “Caches” to the Trash?", "a folder's contents: the folder is named")
        c.expect(words.message.hasPrefix("That's 2 items, 40 MB in all. Apps make their caches again as needed; quit them first. "),
                 "a folder's contents: how many, and the advice")

        let emptying = Question(deleting: true, names: ["one.zip"], container: "the Trash on “Backup”", sizeText: "5 GB",
                                drive: "Backup")
        words = FileActions.wording(for: emptying)
        c.equal(words.title, "Delete everything in the Trash on “Backup” immediately?", "emptying a drive's Trash")
        c.equal(words.message, "That's 1 item, 5 GB in all. It's all deleted at once. You can't undo this.",
                "emptying a Trash doesn't say it skips the Trash")
    }

    // MARK: - The keys

    @MainActor
    private static func keyTests(_ c: Checks) {
        c.section("⌘⌫ and ⌥⌘⌫")
        func press(_ characters: String, _ flags: NSEvent.ModifierFlags) -> Bool? {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                               windowNumber: 0, context: nil, characters: characters,
                                               charactersIgnoringModifiers: characters, isARepeat: false,
                                               keyCode: 51) else {
                c.fail("couldn't make a key press")
                return nil
            }
            return KeyPress.removal(event)
        }
        c.equal(press("\u{7F}", .command), false, "⌘⌫ moves to the Trash")
        c.equal(press("\u{7F}", [.command, .option]), true, "⌥⌘⌫ deletes at once")
        c.equal(press("\u{7F}", []), nil, "⌫ alone does neither")
        c.equal(press("\u{7F}", [.command, .shift]), nil, "⇧⌘⌫ (Empty Trash in Finder) does neither")
        c.equal(press("a", .command), nil, "⌘A does neither")
    }

    // MARK: - A drive's own Trash

    @MainActor
    private static func driveTrashTests(_ c: Checks) {
        c.section("A drive's own Trash")
        c.equal(FileActions.externalDrive(of: "/Volumes/Backup/Photos/2019"), "Backup", "a folder on a drive")
        c.equal(FileActions.externalDrive(of: "/Volumes/Backup"), nil, "the drive itself")
        c.equal(FileActions.externalDrive(of: NSHomeDirectory() + "/Downloads/a.zip"), nil, "the startup disk")
        c.equal(FileActions.externalDrive(of: "/System/Volumes/Data/Users/someone/a.zip"), nil,
                "the startup disk, as a scan of / names it")

        let user = getuid()
        let drive = SuggestionTree.make(rootPath: "/Volumes/Backup", folders: [
            (".Trashes/\(user)/old.zip", 4_000_000), (".Trashes/\(user + 1)/theirs.zip", 2_000_000),
            ("Photos/a.jpg", 1_000_000),
        ])
        c.equal(Suggestions.driveTrash(in: drive)?.path, "/Volumes/Backup/.Trashes/\(user)",
                "found under the user's own number, not someone else's")
        let trash = Suggestions.find(in: drive, home: "/Users/nobody").first { $0.kind == .trash }
        c.equal(trash?.nodes.map(\.path) ?? [], ["/Volumes/Backup/.Trashes/\(user)"], "suggested, to empty")
        c.equal(trash?.allocated, 4_000_000, "with what it holds")

        let empty = SuggestionTree.make(rootPath: "/Volumes/Backup", folders: [(".Trashes/\(user)", 0), ("a.jpg", 1_000)])
        c.expect(Suggestions.driveTrash(in: empty) == nil, "an empty Trash isn't suggested")
        let folder = SuggestionTree.make(rootPath: "/Volumes/Backup/Photos", folders: [("a.jpg", 1_000)])
        c.expect(Suggestions.driveTrash(in: folder) == nil, "a scan of a folder on the drive doesn't hold its Trash")
        let home = SuggestionTree.make(rootPath: "/Users/someone", folders: [(".Trashes/\(user)/x.zip", 1_000)])
        c.expect(Suggestions.driveTrash(in: home) == nil, "only drives in /Volumes have one")
    }

    // MARK: - Putting things back into a scan

    /// A temporary folder to scan, inside one that stands in for the Trash: on the same disk,
    /// outside the scan.
    @MainActor
    private struct Playground {
        let top: String
        var root: String { top + "/Scanned" }
        var away: String { top + "/Away" }

        init?() {
            let fm = FileManager.default
            let base = fm.temporaryDirectory.appendingPathComponent("DiskLensRemoval-\(UUID().uuidString)")
            guard (try? fm.createDirectory(at: base.appendingPathComponent("Scanned"), withIntermediateDirectories: true)) != nil,
                  (try? fm.createDirectory(at: base.appendingPathComponent("Away"), withIntermediateDirectories: true)) != nil,
                  let real = realpath(base.path, nil) else { return nil }
            top = String(cString: real)
            free(real)
        }

        func write(_ relative: String, _ bytes: Int) {
            let path = root + "/" + relative
            try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                     withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: path, contents: Data(repeating: 0x64, count: bytes))
        }

        func scan() -> ScanResult? {
            guard case .finished(let result) = ScanEngine.scan(path: root, displayName: "Removal", topCount: 20,
                                                               progress: ScanProgress()) else { return nil }
            return result
        }

        func facts(_ path: String) -> FileFacts? {
            var st = stat()
            return lstat(path, &st) == 0 ? FileFacts(st) : nil
        }

        func remove() {
            try? FileManager.default.removeItem(atPath: top)
        }
    }

    /// Counts a folder's files for File Types and Ages, as the Trash flow does before anything goes.
    @MainActor
    private static func count(_ node: Node, in result: ScanResult) -> CountedFiles {
        CountedFiles.read(FileTally.folders(in: node, path: node.path), now: result.scanTime, progress: ScanProgress())
    }

    /// Takes a folder out of a scan as the Trash flow does, counting its files first.
    @MainActor
    private static func takeOut(_ node: Node, of result: ScanResult) {
        result.removeFolder(node, path: node.path, files: count(node, in: result))
    }

    /// Puts folders back as the app does: placeholders, read again, filled in.
    @MainActor
    private static func readBack(_ paths: [String], into result: ScanResult, using playground: Playground) -> Bool {
        var placeholders: [CloudFolder] = []
        for path in paths {
            guard let facts = playground.facts(path),
                  let parent = result.root.descendant(atPath: (path as NSString).deletingLastPathComponent) else {
                return false
            }
            placeholders.append(result.addFolder(named: (path as NSString).lastPathComponent, path: path, in: parent,
                                                 facts: facts))
        }
        let inbox = ScanInbox()
        ScanEngine.readAgain(placeholders, rootDevice: result.rootDevice, links: result.links, topCount: result.topCount,
                             now: result.scanTime, progress: ScanProgress(), deliver: { inbox.add($0) })
        result.fillIn(inbox.takeAll())
        return true
    }

    @MainActor
    private static func matches(_ result: ScanResult, _ fresh: ScanResult, _ c: Checks, _ what: String) {
        c.equal(result.root.allocated, fresh.root.allocated, "\(what): space on disk matches a new scan")
        c.equal(result.root.size, fresh.root.size, "\(what): sizes match")
        c.equal(result.root.fileCount, fresh.root.fileCount, "\(what): files match")
        c.equal(result.root.folderCount, fresh.root.folderCount, "\(what): folders match")
        c.equal(result.hardLinkDuplicates, fresh.hardLinkDuplicates, "\(what): extra hard links match")
        c.equal(result.root.uncountedLinksBelow, fresh.root.uncountedLinksBelow, "\(what): extra links in the tree match")
        c.expect(result.extensions == fresh.extensions && result.ageAllocated == fresh.ageAllocated,
                 "\(what): File Types and Ages match")
    }

    /// Undo puts folders and files back into the scan: it must then match a new scan, hard links
    /// included, whichever link of each file the scan had counted.
    @MainActor
    private static func readBackTests(_ c: Checks) {
        c.section("Putting things back from the Trash (Undo)")
        guard let place = Playground() else {
            c.fail("couldn't make the test folder")
            return
        }
        defer { place.remove() }
        let root = place.root
        place.write("back/deep/a.bin", 300_000)
        place.write("back/b.txt", 4_000)
        link(root + "/back/b.txt", root + "/back/deep/b-link.txt")         // both links in the folder
        place.write("other/shared.bin", 150_000)
        link(root + "/other/shared.bin", root + "/back/shared-link.bin")   // one link outside it
        place.write("files/solo.bin", 120_000)
        place.write("files/pair.bin", 60_000)
        link(root + "/files/pair.bin", root + "/other/pair-link.bin")
        place.write("files/kept.txt", 2_000)

        guard let result = place.scan(), let back = result.root.descendant(atPath: root + "/back"),
              let files = result.root.descendant(atPath: root + "/files"),
              let solo = place.facts(root + "/files/solo.bin"), let pair = place.facts(root + "/files/pair.bin") else {
            c.fail("the test folder scan didn't finish")
            return
        }

        // Out, as the Trash flow takes them out: the folder, and two files.
        takeOut(back, of: result)
        let pairUncounted = (files.uncountedLinks?[pair.key] ?? 0) > 0
        for (name, facts) in [("solo.bin", solo), ("pair.bin", pair)] {
            let linked = facts.links > 1
            result.removeFile(root + "/files/" + name, in: files, size: facts.size, allocated: facts.allocated,
                              modified: facts.modified, uncountedLink: linked && pairUncounted ? facts.key : nil,
                              link: linked && !pairUncounted ? facts.key : nil)
        }
        let moves = [("back", "back"), ("files/solo.bin", "solo.bin"), ("files/pair.bin", "pair.bin")]
        for (from, to) in moves { rename(root + "/" + from, place.away + "/" + to) }
        guard let gone = place.scan() else {
            c.fail("couldn't scan again")
            return
        }
        matches(result, gone, c, "in the Trash")

        // Back: files at once, the folder read again.
        for (from, to) in moves { rename(place.away + "/" + to, root + "/" + from) }
        for name in ["solo.bin", "pair.bin"] {
            let path = root + "/files/" + name
            if let facts = place.facts(path) { result.addFile(path, in: files, facts: facts) }
        }
        guard readBack([root + "/back"], into: result, using: place), let fresh = place.scan() else {
            c.fail("couldn't put the folder back")
            return
        }
        matches(result, fresh, c, "put back")
        c.expect(result.root.descendant(atPath: root + "/back/deep")?.pending == false,
                 "the folder put back is read in full")
        c.equal(result.piecesWaiting, 0, "nothing is left waiting")
        let top = Set(result.topFiles.map(\.path))
        c.expect(top.contains(root + "/back/deep/a.bin") && top.contains(root + "/files/solo.bin"),
                 "what came back is in Top Files again")
    }

    /// A folder only partly deleted (something in it is locked): what's left is read again.
    @MainActor
    private static func partialDeleteTests(_ c: Checks) {
        c.section("Deleting at once")
        guard let place = Playground() else {
            c.fail("couldn't make the test folder")
            return
        }
        let root = place.root
        let locked = root + "/part/sub/locked.txt"
        defer {
            chflags(locked, 0)
            place.remove()
        }
        place.write("gone/a.bin", 80_000)
        place.write("part/b.bin", 40_000)
        place.write("part/sub/locked.txt", 3_000)
        place.write("part/sub/c.bin", 25_000)
        place.write("stay/d.bin", 10_000)
        guard chflags(locked, UInt32(UF_IMMUTABLE)) == 0 else {
            c.fail("couldn't lock a test file")
            return
        }
        guard let result = place.scan(), let gone = result.root.descendant(atPath: root + "/gone"),
              let part = result.root.descendant(atPath: root + "/part") else {
            c.fail("the test folder scan didn't finish")
            return
        }

        // Their files are counted before they go, as when the app asks.
        let goneFiles = count(gone, in: result)
        let partFiles = count(part, in: result)
        c.expect(FileActions.deleteImmediately(root + "/gone") == nil, "a folder is deleted at once")
        c.expect(!FileManager.default.fileExists(atPath: root + "/gone"), "it's gone")
        c.expect(FileActions.deleteImmediately(root + "/gone") != nil, "deleting something already gone says so")
        result.removeFolder(gone, path: root + "/gone", files: goneFiles)

        c.expect(FileActions.deleteImmediately(root + "/part") != nil, "a folder holding a locked file can't all go")
        guard let left = place.facts(root + "/part"), left.isDirectory else {
            c.fail("the partly deleted folder should still be there")
            return
        }
        c.expect(FileManager.default.fileExists(atPath: locked), "the locked file stays")
        result.removeFolder(part, path: root + "/part", files: partFiles)
        guard readBack([root + "/part"], into: result, using: place), let fresh = place.scan() else {
            c.fail("couldn't read the partly deleted folder again")
            return
        }
        matches(result, fresh, c, "after a partial delete")
    }

    // MARK: - On a drive

    /// On a drive (an exFAT disk image, as most USB drives are), the Trash is a folder on the drive
    /// itself, `.Trashes/<user id>`: what goes there keeps taking the drive's space until it's
    /// emptied. Moving there, putting back (Undo), and deleting at once.
    @MainActor
    private static func driveRemovalTests(_ c: Checks) {
        c.section("The Trash, Undo and Delete Immediately on a drive (disk image)")
        let drive: DiskImage
        do {
            drive = try DiskImage(fileSystem: "ExFAT", megabytes: 32)
        } catch {
            print("  skipped: couldn't make and mount an exFAT disk image here (\(error))")
            return
        }
        defer { drive.remove() }
        let root = drive.mountPoint
        let fm = FileManager.default
        var made = fm.createFile(atPath: root + "/old.bin", contents: Data(repeating: 0x61, count: 200_000))
        made = made && (try? fm.createDirectory(atPath: root + "/Folder/inner", withIntermediateDirectories: true)) != nil
        made = made && fm.createFile(atPath: root + "/Folder/inner/b.bin", contents: Data(repeating: 0x62, count: 70_000))
        made = made && fm.createFile(atPath: root + "/gone.bin", contents: Data(repeating: 0x63, count: 90_000))
        guard made else {
            c.fail("couldn't write the test files to the disk image")
            return
        }

        let trash = root + "/.Trashes/\(getuid())"
        var trashed: [String: String] = [:]
        for name in ["old.bin", "Folder"] {
            switch FileActions.moveToTrash(root + "/" + name) {
            case .success(let place?):
                trashed[name] = place
                c.equal((place as NSString).deletingLastPathComponent, trash, "“\(name)” goes to the drive's own Trash")
            case .success(nil):
                c.fail("moving “\(name)” to the Trash didn't say where it went")
            case .failure(let error):
                c.fail("couldn't move “\(name)” to the Trash: \(error.localizedDescription)")
            }
            c.expect(!fm.fileExists(atPath: root + "/" + name), "“\(name)” isn't where it was")
        }

        if let place = trashed["old.bin"] {
            c.expect(FileActions.putBack(place, to: root + "/old.bin") == nil, "a file goes back where it was")
            c.equal((try? fm.attributesOfItem(atPath: root + "/old.bin"))?[.size] as? Int, 200_000, "all of it")
            c.equal(FileActions.putBack(place, to: root + "/old2.bin")?.localizedDescription,
                    "“old2.bin” isn't in the Trash any more.", "putting back twice says it's gone from the Trash")
        }
        if let place = trashed["Folder"] {
            fm.createFile(atPath: root + "/Folder", contents: Data("new".utf8))
            c.equal(FileActions.putBack(place, to: root + "/Folder")?.localizedDescription,
                    "“Folder” can't be put back: there's already an item with that name where it was.",
                    "nothing new is replaced by what comes back")
            c.expect(fm.fileExists(atPath: place), "the folder stays in the Trash meanwhile")
            try? fm.removeItem(atPath: root + "/Folder")
            c.expect(FileActions.putBack(place, to: root + "/Folder") == nil, "a folder goes back")
            c.expect(fm.fileExists(atPath: root + "/Folder/inner/b.bin"), "with what was in it")
        }

        c.expect(FileActions.deleteImmediately(root + "/gone.bin") == nil, "deleting at once works on a drive")
        c.expect(!fm.fileExists(atPath: root + "/gone.bin") && !fm.fileExists(atPath: trash + "/gone.bin"),
                 "it's gone, and not in the drive's Trash")
    }
}
