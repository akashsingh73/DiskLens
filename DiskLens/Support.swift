import AppKit
import Darwin
import UniformTypeIdentifiers
import os

// MARK: - Logging

/// Diagnostics go to the system log. To read them: open Console, start streaming,
/// and search for "local.disklens.app".
enum Log {
    static let app = Logger(subsystem: "local.disklens.app", category: "app")
    static let scan = Logger(subsystem: "local.disklens.app", category: "scan")
    static let files = Logger(subsystem: "local.disklens.app", category: "files")
}

// MARK: - File type groups

enum FileGroup: String, CaseIterable, Identifiable {
    case images = "Images"
    case video = "Video"
    case audio = "Audio"
    case documents = "Documents"
    case archives = "Archives & Disk Images"
    case code = "Code & Data"
    case apps = "Apps & Libraries"
    case other = "Other"

    var id: String { rawValue }

    @MainActor private static var cache: [String: FileGroup] = [:]

    /// Groups an extension using the system's type registry (UTType).
    @MainActor
    static func group(forExtension ext: String) -> FileGroup {
        if let cached = cache[ext] { return cached }
        let group = classify(ext)
        cache[ext] = group
        return group
    }

    private static func classify(_ ext: String) -> FileGroup {
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext) else { return .other }
        if type.conforms(to: .image) { return .images }
        if type.conforms(to: .movie) || type.conforms(to: .video) { return .video }
        if type.conforms(to: .audio) { return .audio }
        if type.conforms(to: .archive) || type.conforms(to: .diskImage) { return .archives }
        if type.conforms(to: .sourceCode) || type.conforms(to: .script) || type.conforms(to: .json)
            || type.conforms(to: .xml) || type.conforms(to: .database) || type.conforms(to: .propertyList) {
            return .code
        }
        if type.conforms(to: .application) || type.conforms(to: .executable) || type.conforms(to: .framework) {
            return .apps
        }
        if type.conforms(to: .pdf) || type.conforms(to: .text) || type.conforms(to: .spreadsheet)
            || type.conforms(to: .presentation) || type.conforms(to: .compositeContent) {
            return .documents
        }
        return .other
    }
}

// MARK: - Sorting table rows quickly

/// The value a table column sorts by, read from a row.
enum SortKey<Row> {
    case integer((Row) -> Int64)
    case real((Row) -> Double)
    /// Sorted the way Finder sorts names (and `KeyPathComparator` sorts text): "File 2" before "File 10".
    case text((Row) -> String)
}

/// A row type that can tell `FastSort` what its sortable columns hold.
protocol FastSortable {
    /// The value behind the column `keyPath` sorts by; nil for a column it doesn't know,
    /// which then sorts the slow way.
    static func sortKey(for keyPath: PartialKeyPath<Self>) -> SortKey<Self>?
}

/// Sorts table rows in the order of SwiftUI's `KeyPathComparator`s, much faster.
/// `sorted(using:)` reads two values through key paths for every comparison. Here each row's
/// value is read once, then only those values are compared and the rows put in that order.
/// For 50,000 rows: by size 6 ms instead of 340 ms; by name 190 ms instead of 1 s (comparing
/// names the way Finder does is the slow part there). The order is the same, ties included
/// (both use the standard library's stable sort).
enum FastSort {
    private enum Column {
        case integer([Int64])
        case real([Double])
        case text([String])

        @inline(__always)
        func compare(_ a: Int, _ b: Int) -> ComparisonResult {
            switch self {
            case .integer(let values):
                return values[a] < values[b] ? .orderedAscending : values[a] > values[b] ? .orderedDescending : .orderedSame
            case .real(let values):
                return values[a] < values[b] ? .orderedAscending : values[a] > values[b] ? .orderedDescending : .orderedSame
            case .text(let values):
                return values[a].localizedStandardCompare(values[b])
            }
        }
    }

    static func sorted<Row: FastSortable>(_ rows: [Row], using comparators: [KeyPathComparator<Row>]) -> [Row] {
        var columns: [(column: Column, ascending: Bool)] = []
        for comparator in comparators {
            guard let key = Row.sortKey(for: comparator.keyPath) else { return rows.sorted(using: comparators) }
            let column: Column
            switch key {
            case .integer(let value): column = .integer(rows.map(value))
            case .real(let value): column = .real(rows.map(value))
            case .text(let value): column = .text(rows.map(value))
            }
            columns.append((column, comparator.order == .forward))
        }
        guard !columns.isEmpty else { return rows }
        var order = Array(rows.indices)
        // The usual case, a single column of numbers, compares the numbers directly.
        if columns.count == 1, case .integer(let values) = columns[0].column {
            if columns[0].ascending { order.sort { values[$0] < values[$1] } } else { order.sort { values[$0] > values[$1] } }
        } else {
            order.sort { a, b in
                for (column, ascending) in columns {
                    let result = column.compare(a, b)
                    if result != .orderedSame { return result == (ascending ? .orderedAscending : .orderedDescending) }
                }
                return false
            }
        }
        return order.map { rows[$0] }
    }

    /// Two lists of rows, each sorted in `order`, as one: the order sorting `rows + more` would give,
    /// with `rows` first where they tie. Where each of `more` goes is found by galloping through
    /// `rows`, so a few new rows among many take a few comparisons, not one per row; the rows are
    /// copied once. (A list growing while it is read is kept sorted this way, rather than sorted
    /// again in full each time it is shown.)
    static func merged<Row>(_ rows: [Row], _ more: [Row], in order: RowOrder<Row>) -> [Row] {
        if more.isEmpty { return rows }
        if rows.isEmpty { return more }
        var result: [Row] = []
        result.reserveCapacity(rows.count + more.count)
        var start = 0
        for row in more {
            // The rows `row` doesn't come before stay in front of it, ties included.
            let end = firstIndex(from: start, to: rows.count) { order.precedes(row, rows[$0]) }
            result.append(contentsOf: rows[start..<end])
            result.append(row)
            start = end
        }
        result.append(contentsOf: rows[start...])
        return result
    }

    /// The first index in `start..<end` where `isPast` holds (`end` if none), for a test that, once
    /// it holds, holds for every later index, as "comes after this row" does in a sorted list.
    /// Looks 1, 2, 4, 8… ahead, then halves the last step: a nearby answer takes few looks.
    static func firstIndex(from start: Int, to end: Int, where isPast: (Int) -> Bool) -> Int {
        var low = start      // Everything before `low` is known not to be past.
        var probe = start
        var step = 1
        while probe < end, !isPast(probe) {
            low = probe + 1
            probe = low + step
            step *= 2
        }
        var high = min(probe, end)
        while low < high {
            let middle = low + (high - low) / 2
            if isPast(middle) { high = middle } else { low = middle + 1 }
        }
        return low
    }
}

/// The order of a list of `KeyPathComparator`s, for comparing two rows at a time (merging sorted
/// lists, finding where a row goes in one) the way `FastSort` compares them: the same values,
/// names compared the same way, and ties left as they are.
struct RowOrder<Row: FastSortable> {
    private enum Key {
        case integer((Row) -> Int64)
        case real((Row) -> Double)
        case text((Row) -> String)
        /// A column `FastSort` has no key for, compared through its key path (in its own order).
        case other(KeyPathComparator<Row>)
    }

    private let keys: [(key: Key, ascending: Bool)]

    init(_ comparators: [KeyPathComparator<Row>]) {
        keys = comparators.map { comparator in
            let ascending = comparator.order == .forward
            switch Row.sortKey(for: comparator.keyPath) {
            case .integer(let value): return (.integer(value), ascending)
            case .real(let value): return (.real(value), ascending)
            case .text(let value): return (.text(value), ascending)
            case nil: return (.other(comparator), true)
            }
        }
    }

    /// Whether `a` comes before `b`. False when they tie: a stable sort keeps those as they came.
    func precedes(_ a: Row, _ b: Row) -> Bool {
        for (key, ascending) in keys {
            let result: ComparisonResult
            switch key {
            case .integer(let value):
                let (x, y) = (value(a), value(b))
                result = x < y ? .orderedAscending : x > y ? .orderedDescending : .orderedSame
            case .real(let value):
                let (x, y) = (value(a), value(b))
                result = x < y ? .orderedAscending : x > y ? .orderedDescending : .orderedSame
            case .text(let value):
                result = value(a).localizedStandardCompare(value(b))
            case .other(let comparator):
                result = comparator.compare(a, b)
            }
            if result != .orderedSame { return result == (ascending ? .orderedAscending : .orderedDescending) }
        }
        return false
    }
}

// MARK: - Paths as Finder shows them

/// Finder's names for folders: "Macintosh HD" for the startup disk, "Programme" for /Applications
/// on a Mac set to German. Asking for one reads the disk, which can wait for seconds on a drive
/// that is waking up or on a slow network, so it is asked on a thread of its own; until the answer
/// comes, the folder's own name stands in, and views showing names redraw when it arrives.
@MainActor
final class DisplayNames: ObservableObject {
    static let shared = DisplayNames()

    /// The startup disk's name, asked once (it is the disk DiskLens itself runs from).
    nonisolated static let startupDisk = FileManager.default.displayName(atPath: "/")

    @Published private var known: [String: String] = [:]
    private var asking: Set<String> = []

    /// Finder's name for `path` if known yet, else the folder's own name (and it is asked for).
    func name(of path: String) -> String {
        if path == "/" || path == "/System/Volumes/Data" { return Self.startupDisk }
        if let name = known[path] { return name }
        if asking.insert(path).inserted {
            Task { @MainActor [weak self] in
                let name = await DiskThreads.value(qos: .utility) { FileManager.default.displayName(atPath: path) }
                self?.known[path] = name
            }
        }
        let own = (path as NSString).lastPathComponent
        return own.isEmpty ? path : own
    }
}

enum PathDisplay {
    private static let dataVolume = "/System/Volumes/Data"

    /// "/System/Volumes/Data/Users/me" becomes "/Users/me" when both name the same folder
    /// (the startup disk's firmlinks), so paths look the way they do in Finder.
    static func friendly(_ path: String) -> String {
        guard path.hasPrefix(dataVolume + "/") else { return path }
        let candidate = String(path.dropFirst(dataVolume.count))
        if let known = Firmlinks.sameFolder(candidate) { return known ? candidate : path }
        return sameFile(path, candidate) ? candidate : path
    }

    /// The other way round: "/Users/me" becomes "/System/Volumes/Data/Users/me" when both name the
    /// same folder, which is where a scan of the startup disk keeps it. Nil when they don't.
    static func onDataVolume(_ path: String) -> String? {
        guard path.hasPrefix("/"), path != "/", !path.hasPrefix(dataVolume + "/"), path != dataVolume else { return nil }
        let candidate = dataVolume + path
        if let known = Firmlinks.sameFolder(path) { return known ? candidate : nil }
        return sameFile(path, candidate) ? candidate : nil
    }

    fileprivate static func sameFile(_ a: String, _ b: String) -> Bool {
        var first = stat()
        var second = stat()
        return lstat(a, &first) == 0 && lstat(b, &second) == 0
            && first.st_dev == second.st_dev && first.st_ino == second.st_ino
    }

    /// The startup disk's firmlinks (/Users, /Applications, …: listed in /usr/share/firmlinks), each
    /// checked once. Asking the disk every time cost two lookups per path shown, several times a
    /// second while a scan redraws its progress, on the main thread: with the disk busy (another app
    /// copying, a backup running) each one could wait, and the window froze.
    private enum Firmlinks {
        private static let lock = NSLock()
        /// The firmlinked folders, as paths from "/"; nil if the list can't be read.
        nonisolated(unsafe) private static var roots: [String]?
        nonisolated(unsafe) private static var loaded = false
        /// Whether each firmlinked folder and its copy on the data volume were found to be one.
        nonisolated(unsafe) private static var checked: [String: Bool] = [:]

        /// For a path from "/": whether it names the same thing as on the data volume, as far as
        /// the firmlinks tell (true inside a firmlinked folder that checked out, false outside
        /// every firmlink). Nil when the firmlinks aren't known: ask the disk.
        static func sameFolder(_ path: String) -> Bool? {
            lock.lock()
            defer { lock.unlock() }
            if !loaded {
                loaded = true
                roots = (try? String(contentsOfFile: "/usr/share/firmlinks", encoding: .utf8))
                    .map { list in
                        list.split(separator: "\n").compactMap { line in
                            line.split(separator: "\t").first.map(String.init)
                        }.filter { $0.hasPrefix("/") && $0.count > 1 }
                    }
                if roots?.isEmpty ?? true { roots = nil }
            }
            guard let roots else { return nil }
            // The longest firmlink the path is in (or is).
            guard let root = roots.filter({ path == $0 || path.hasPrefix($0 + "/") }).max(by: { $0.count < $1.count })
            else { return false }
            if let known = checked[root] { return known }
            let same = PathDisplay.sameFile(root, dataVolume + root)
            checked[root] = same
            return same
        }
    }
}

// MARK: - Finder actions

@MainActor
enum FileActions {
    static func reveal(_ path: String) {
        reveal([path])
    }

    static func reveal(_ paths: [String]) {
        NSWorkspace.shared.activateFileViewerSelecting(paths.map { URL(fileURLWithPath: PathDisplay.friendly($0)) })
    }

    static func open(_ path: String) {
        NSWorkspace.shared.open(URL(fileURLWithPath: PathDisplay.friendly(path)))
    }

    static func copyPath(_ path: String) {
        copyText(PathDisplay.friendly(path))
    }

    static func copyText(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    // MARK: Moving to the Trash, or deleting

    /// The folders macOS makes in a home folder. It doesn't let most of them be deleted, and
    /// moving one to the Trash is never what cleaning up means: what's inside them goes instead.
    nonisolated private static let homeFolders: Set<String> = ["Desktop", "Documents", "Downloads", "Library", "Movies",
                                                    "Music", "Pictures", "Public"]

    /// Whether DiskLens refuses to move `path` to the Trash or delete it, decided from the path
    /// alone (no disk).
    nonisolated static func isProtected(_ path: String) -> Bool {
        refusal(for: path) != nil
    }

    /// Why DiskLens won't move `path` to the Trash or delete it, decided from the path alone (no
    /// disk); nil if it will. The system, the top of any disk, the home folder and the folders
    /// holding it, the folders macOS makes in it, and the folders holding all of iCloud Drive or of
    /// a cloud storage account, which would take everything in them off every device.
    nonisolated static func refusal(for path: String) -> String? {
        let friendly = PathDisplay.friendly(path)
        let home = NSHomeDirectory()
        if friendly == home || home.hasPrefix(friendly + "/") || friendly == "/System" || friendly.hasPrefix("/System/") {
            return "It's a system folder, your home folder, or a folder that contains it. Delete things inside it instead."
        }
        let components = (friendly as NSString).pathComponents
        if components.count <= 2 || (components.count == 3 && components[1] == "Volumes") {
            return "It's at the top of a disk. Delete things inside it instead."
        }
        guard friendly.hasPrefix(home + "/") else { return nil }
        let inHome = Array(components.dropFirst((home as NSString).pathComponents.count))
        if inHome.count == 1, homeFolders.contains(inHome[0]) {
            return "macOS keeps it in your home folder. Delete things inside it instead."
        }
        guard inHome.count >= 2, inHome[0] == "Library" else { return nil }
        if inHome[1] == "Mobile Documents", inHome.count <= 3 {
            return "It holds everything in iCloud Drive, or an app's documents in iCloud: removing it would take them off all your devices. Delete things inside it instead."
        }
        // An account's folder, and Google Drive's "My Drive" and "Shared drives" in it.
        if inHome[1] == "CloudStorage",
           inHome.count <= 3 || (inHome.count == 4 && inHome[2].hasPrefix("GoogleDrive-")) {
            return "It holds everything in a cloud storage account: removing it would remove all of it there too. Delete things inside it instead."
        }
        return nil
    }

    /// Why macOS won't let `path` go, if it won't: a "deny delete" rule on it (macOS puts one on
    /// ~/Library/Caches and other folders it makes), a lock, or a folder that can't be changed (the
    /// one it's in, or itself: a folder moving keeps a link to where it is). Reads the disk, so not
    /// on the main thread.
    nonisolated static func refusalOnDisk(_ path: String) -> String? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }     // gone already: moving it says so
        let locks = UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND | SF_RESTRICTED)
        if UInt32(st.st_flags) & locks != 0 || deleteIsDenied(path) {
            return "macOS protects it from being deleted. Delete things inside it instead."
        }
        let folder = (path as NSString).deletingLastPathComponent
        let isFolder = (st.st_mode & S_IFMT) == S_IFDIR
        if access(folder, W_OK | X_OK) != 0 || (isFolder && access(path, W_OK) != 0) {
            return "You don't have permission to change it or the folder it's in. Finder can do it after asking for an administrator's password."
        }
        return nil
    }

    /// Whether the item's access rules deny deleting it.
    nonisolated private static func deleteIsDenied(_ path: String) -> Bool {
        guard let acl = acl_get_link_np(path, ACL_TYPE_EXTENDED) else { return false }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        var which = ACL_FIRST_ENTRY.rawValue
        while acl_get_entry(acl, which, &entry) == 0, let current = entry {
            which = ACL_NEXT_ENTRY.rawValue
            var tag = ACL_UNDEFINED_TAG
            var permissions: acl_permset_t?
            guard acl_get_tag_type(current, &tag) == 0, tag == ACL_EXTENDED_DENY,
                  acl_get_permset(current, &permissions) == 0, let permissions else { continue }
            if acl_get_perm_np(permissions, ACL_DELETE) == 1 { return true }
        }
        return false
    }

    /// The cloud service keeping `path` ("iCloud Drive", "Google Drive"), if one does: removing it
    /// removes it there too, on every device. Reads the disk (for iCloud's Desktop and Documents
    /// folders), so not on the main thread.
    nonisolated static func cloudService(of path: String) -> String? {
        let friendly = PathDisplay.friendly(path)
        let library = NSHomeDirectory() + "/Library/"
        if friendly.hasPrefix(library + "Mobile Documents/") { return "iCloud Drive" }
        let storage = library + "CloudStorage/"
        if friendly.hasPrefix(storage) {
            let account = friendly.dropFirst(storage.count).prefix { $0 != "/" }
            switch account.prefix(while: { $0 != "-" }) {
            case "GoogleDrive": return "Google Drive"
            case "": return "cloud storage"
            case let provider: return String(provider)
            }
        }
        let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isUbiquitousItemKey])
        return values?.isUbiquitousItem == true ? "iCloud Drive" : nil
    }

    /// The name of the drive in /Volumes holding `path` ("Backup" for /Volumes/Backup/Old), if one
    /// does. Its Trash is a folder on that drive: what goes there takes the drive's space until
    /// the Trash is emptied.
    nonisolated static func externalDrive(of path: String) -> String? {
        let components = (PathDisplay.friendly(path) as NSString).pathComponents
        guard components.count > 3, components[1] == "Volumes" else { return nil }
        return components[2]
    }

    /// What the disk says about something to move to the Trash or delete.
    struct TrashCheck: Sendable {
        /// Why it can't go, if it can't.
        let refusal: String?
        /// The cloud service keeping it, if one does (see `cloudService`).
        let cloud: String?
        /// For a file with other hard links, which file it is.
        let link: FileKey?
    }

    /// Looks `path` up before it goes. `findLink`: a file whose hard links matter. Reads the disk,
    /// so not on the main thread.
    nonisolated static func check(_ path: String, findLink: Bool) -> TrashCheck {
        if let reason = refusal(for: path) ?? refusalOnDisk(path) {
            return TrashCheck(refusal: reason, cloud: nil, link: nil)
        }
        var st = stat()
        let link = findLink && lstat(path, &st) == 0 && st.st_nlink > 1 ? FileFacts(st).key : nil
        return TrashCheck(refusal: nil, cloud: cloudService(of: path), link: link)
    }

    /// What to ask before moving things to the Trash, or deleting them.
    struct RemovalQuestion: Sendable {
        /// Delete them at once, rather than move them to the Trash.
        var deleting = false
        let names: [String]
        /// Set when the items are everything in one folder: how to name it ("“Caches”", "the Trash
        /// on “Backup”").
        var container: String?
        let sizeText: String
        /// Hard links whose file is still in another place: removing them frees nothing.
        var freesNothing = false
        /// How many of the items asked for can't go, and stay.
        var left = 0
        /// The cloud services keeping some of them.
        var cloud: [String] = []
        /// The drive in /Volumes holding them all, if one does (see `externalDrive(of:)`).
        var drive: String?
        var advice: String?
    }

    /// The words of a question: its title, what it says, and its button.
    struct Wording: Equatable, Sendable {
        let title: String
        let message: String
        let button: String
        /// A third button, "Delete Immediately…", for things on a drive whose Trash keeps them there.
        let offersDelete: Bool
    }

    /// What `ask` says, decided apart from showing it so it can be tested.
    nonisolated static func wording(for question: RemovalQuestion) -> Wording {
        let single = question.names.count == 1                  // "it", not "they"
        let one = single && question.container == nil          // the title names it
        let deleting = question.deleting
        var lines: [String] = []
        if question.freesNothing {
            lines.append(single
                ? "It's a hard link: the same file is also in another place, so this frees no space."
                : "They're hard links: the same files are also in other places, so this frees no space.")
        } else if question.container != nil {
            lines.append("That's \(SizeFormat.count(question.names.count, "item")), \(question.sizeText) in all.")
        } else {
            lines.append(single ? "It takes \(question.sizeText)." : "They take \(question.sizeText).")
        }
        if let advice = question.advice { lines.append(advice) }
        if let service = question.cloud.first {
            let all = question.cloud.count == question.names.count
            let doing = deleting ? "deleting" : "moving"
            let away = deleting ? "" : " to the Trash"
            lines.append(single ? "It's in \(service): \(doing) it\(away) removes it from \(service) on all your devices too."
                         : all ? "They're in \(service): \(doing) them\(away) removes them from \(service) on all your devices too."
                         : "Some are in \(service): \(doing) them\(away) removes them from \(service) on all your devices too.")
        }
        if question.left > 0 {
            let done = deleting ? "deleted" : "moved"
            lines.append("\(SizeFormat.count(question.left, "item")) that can't be \(done) stay\(question.left == 1 ? "s" : "") where \(question.left == 1 ? "it is" : "they are").")
        }
        let offersDelete = !deleting && question.drive != nil && !question.freesNothing
        if deleting {
            // Everything in a folder: what's in a Trash, emptied. Saying it skips the Trash would be odd there.
            lines.append(question.container != nil ? "It's all deleted at once. You can't undo this."
                         : single ? "It's deleted at once, without going to the Trash. You can't undo this."
                         : "They're deleted at once, without going to the Trash. You can't undo this.")
        } else {
            if let drive = question.drive, offersDelete {
                lines.append("The Trash keeps \(single ? "it" : "them") on “\(drive)” until you empty it, so the space doesn't come back until then. Delete Immediately frees it at once.")
            }
            lines.append(single ? "You can put it back with Edit ▸ Undo (⌘Z), or from the Trash until you empty it."
                         : "You can put them back with Edit ▸ Undo (⌘Z), or from the Trash until you empty it.")
        }

        let title: String
        if let container = question.container {
            title = deleting ? "Delete everything in \(container) immediately?" : "Move everything in \(container) to the Trash?"
        } else if one {
            title = deleting ? "Delete “\(question.names[0])” immediately?" : "Move “\(question.names[0])” to the Trash?"
        } else {
            let count = SizeFormat.count(question.names.count, "item")
            title = deleting ? "Delete \(count) immediately?" : "Move \(count) to the Trash?"
        }
        return Wording(title: title, message: lines.joined(separator: " "),
                       button: deleting ? "Delete" : "Move to Trash", offersDelete: offersDelete)
    }

    /// The answer to `ask`.
    enum RemovalAnswer {
        case go
        /// "Delete Immediately…" instead of the Trash (asked about again before anything goes).
        case deleteInstead
        case cancel
    }

    /// Asks before moving things to the Trash, or deleting them. Return never deletes: the Delete
    /// button has to be clicked.
    static func ask(_ question: RemovalQuestion) -> RemovalAnswer {
        let wording = wording(for: question)
        let alert = NSAlert()
        alert.messageText = wording.title
        alert.informativeText = wording.message
        alert.alertStyle = .warning
        let go = alert.addButton(withTitle: wording.button)
        alert.addButton(withTitle: "Cancel")
        if question.deleting {
            go.hasDestructiveAction = true
            go.keyEquivalent = ""
        } else if wording.offersDelete {
            alert.addButton(withTitle: "Delete Immediately…").hasDestructiveAction = true
        }
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .go
        case .alertThirdButtonReturn: return .deleteInstead
        default: return .cancel
        }
    }

    /// Says why nothing was moved or deleted: every item asked for is one that can't go.
    static func explainRefusal(_ refused: [(name: String, reason: String)], deleting: Bool) {
        guard let first = refused.first else { return }
        let alert = NSAlert()
        if refused.count == 1 {
            alert.messageText = deleting ? "DiskLens won't delete “\(first.name)”."
                                         : "DiskLens won't move “\(first.name)” to the Trash."
            alert.informativeText = first.reason
        } else {
            alert.messageText = deleting ? "DiskLens won't delete these \(refused.count) items."
                                         : "DiskLens won't move these \(refused.count) items to the Trash."
            alert.informativeText = "“\(first.name)”: \(first.reason)"
        }
        alert.alertStyle = .informational
        alert.runModal()
    }

    /// Says what couldn't be moved to the Trash, deleted, or put back after all, and why (the
    /// first reason, of several).
    static func explainFailures(_ failed: [(name: String, error: any Error)], doing: String) {
        guard let first = failed.first else { return }
        if failed.count == 1 {
            NSAlert(error: first.error).runModal()
            return
        }
        let alert = NSAlert()
        alert.messageText = "\(failed.count) items couldn't be \(doing)."
        alert.informativeText = "“\(first.name)”: \(first.error.localizedDescription)"
        alert.alertStyle = .warning
        alert.runModal()
    }

    /// A reason something couldn't be done, in words to show.
    struct Failure: LocalizedError, Sendable {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    /// A Trash name may be used again after an item is removed. Check the link itself, including
    /// its creation time in case the file system also reuses the inode.
    fileprivate struct TrashIdentity: Equatable, Sendable {
        let key: FileKey
        let kind: mode_t
        let createdSeconds: Int
        let createdNanoseconds: Int

        init(_ st: stat) {
            key = FileFacts(st).key
            kind = st.st_mode & S_IFMT
            createdSeconds = st.st_birthtimespec.tv_sec
            createdNanoseconds = st.st_birthtimespec.tv_nsec
        }
    }

    struct TrashedItem: Sendable {
        let original: String
        let trashed: String
        fileprivate let identity: TrashIdentity?
        var isFolder: Bool { identity?.kind == S_IFDIR }

        /// Capture the identity at the destination, since a move can change a file's ID on exFAT.
        /// Keep the path for the scan even if we can't verify the item for Undo.
        init(original: String, trashed: String) {
            self.original = original
            self.trashed = trashed
            var st = stat()
            identity = lstat(trashed, &st) == 0 ? TrashIdentity(st) : nil
        }
    }

    /// Moves an item to the Trash and records it for Undo if macOS returns its new path.
    /// Reads the disk, so not on the main thread.
    nonisolated static func moveToTrash(_ path: String) -> Result<TrashedItem?, any Error> {
        do {
            var trashed: NSURL?
            try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: &trashed)
            return .success((trashed?.path).map { TrashedItem(original: path, trashed: $0) })
        } catch {
            Log.files.error("Couldn't move to Trash: \(path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return .failure(error)
        }
    }

    /// Deletes an item at once, without the Trash; why not, if it can't. A folder that can't be
    /// deleted may be partly gone: what it held that could go, went. Reads the disk, so not on the
    /// main thread.
    nonisolated static func deleteImmediately(_ path: String) -> (any Error)? {
        do {
            try FileManager.default.removeItem(atPath: path)
            return nil
        } catch {
            Log.files.error("Couldn't delete: \(path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return error
        }
    }

    /// Moves an item back from the Trash to where it was (Undo); why not, if it can't. Reads the
    /// disk, so not on the main thread.
    nonisolated static func putBack(_ item: TrashedItem) -> (any Error)? {
        let original = item.original
        let name = (original as NSString).lastPathComponent
        var st = stat()
        if lstat(original, &st) == 0 {
            return Failure("“\(name)” can't be put back: there's already an item with that name where it was.")
        }
        guard let expected = item.identity else {
            return Failure("DiskLens couldn't verify the identity of “\(name)”. Check the Trash in Finder.")
        }
        guard lstat(item.trashed, &st) == 0 else {
            return Failure("“\(name)” isn't in the Trash any more.")
        }
        guard TrashIdentity(st) == expected else {
            return Failure("A different item now uses the Trash name for “\(name)”. DiskLens left it in the Trash.")
        }
        do {
            try FileManager.default.moveItem(atPath: item.trashed, toPath: original)
            return nil
        } catch {
            Log.files.error("Couldn't put back: \(original, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return error
        }
    }
}

// MARK: - Full Disk Access

enum FullDiskAccess {
    /// macOS only lets apps with Full Disk Access read the privacy database.
    static var isGranted: Bool {
        let paths = [
            "/Library/Application Support/com.apple.TCC/TCC.db",
            NSHomeDirectory() + "/Library/Application Support/com.apple.TCC/TCC.db",
        ]
        for path in paths {
            let fd = Darwin.open(path, O_RDONLY)
            if fd >= 0 {
                close(fd)
                return true
            }
            if errno == EPERM || errno == EACCES { return false }
        }
        return true   // could not tell; don't nag
    }

    static func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - Scan history

struct HistoryEntry: Codable, Identifiable, Hashable {
    let path: String
    let date: Date
    let size: Int64
    let allocated: Int64
    let files: Int
    var id: Date { date }
}

enum HistoryStore {
    private static let limit = 5000

    /// Posted (on the main thread) after a window adds a scan to the history; the object is that
    /// window's `AppModel`. Other windows refresh their recent scans and History.
    static let didChange = Notification.Name("DiskLens.HistoryStore.didChange")

    /// Where DiskLens keeps its scan history (and the folder snapshots, see `SnapshotStore`).
    static var folderURL: URL {
        if let testFolder { return testFolder }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("DiskLens", isDirectory: true)
    }

    private static var fileURL: URL { folderURL.appendingPathComponent("history.json") }

    /// Where the tests keep a history of their own, instead of the real one.
    nonisolated(unsafe) static var testFolder: URL? {
        didSet {
            lock.lock()
            cached = nil
            lock.unlock()
        }
    }

    private static let lock = NSLock()
    /// The history, read from its file once and kept: every window reads it when any scan finishes,
    /// on the main thread, which must not wait for a busy disk each time.
    nonisolated(unsafe) private static var cached: [HistoryEntry]?
    /// Changes made here and not yet in the file.
    nonisolated(unsafe) private static var unwritten = 0
    /// Writes the file in the background, in order.
    private static let writer = DispatchQueue(label: "local.disklens.history", qos: .utility)
    /// Told to every copy of DiskLens running (`open -n` starts another) when one changes the file.
    private static let changedElsewhere = Notification.Name("local.disklens.history.changed")

    static func load() -> [HistoryEntry] {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        let all = readFile()
        cached = all
        return all
    }

    /// Makes `change` to the history: at once to what this copy of DiskLens shows, and in the
    /// background to the file. There it is made to the file as it is then, under a lock, so another
    /// copy of DiskLens running at the same time and changing it too doesn't lose its changes, or
    /// this one's.
    private static func change(_ change: @escaping @Sendable (inout [HistoryEntry]) -> Void) {
        _ = load()
        lock.lock()
        if var all = cached {
            change(&all)
            cached = all
        }
        unwritten += 1
        lock.unlock()
        let folder = folderURL
        let lockFile = folderURL.appendingPathComponent("history.lock")
        writer.async {
            var merged: [HistoryEntry]?
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try FileLock.withLock(lockFile) {
                    var all = readFile()
                    change(&all)
                    try JSONEncoder().encode(all).write(to: fileURL, options: .atomic)
                    merged = all
                }
            } catch {
                Log.app.error("Couldn't save scan history: \(error.localizedDescription, privacy: .public)")
            }
            lock.lock()
            unwritten -= 1
            // The file now also holds what other copies of DiskLens added. With more changes of this
            // copy still on their way, the history kept here stays as it is until the last is written.
            if let merged, unwritten == 0 { cached = merged }
            lock.unlock()
            DistributedNotificationCenter.default().postNotificationName(
                changedElsewhere, object: String(getpid()), userInfo: nil, deliverImmediately: true)
        }
    }

    /// Follows changes other copies of DiskLens make to the history: reads the file again (in the
    /// background) and tells this copy's windows (`didChange`, with no object). Call once at launch.
    static func followOtherCopies() {
        let me = String(getpid())
        DistributedNotificationCenter.default().addObserver(forName: changedElsewhere, object: nil, queue: nil) { note in
            guard (note.object as? String) != me else { return }
            writer.async {
                let all = readFile()
                lock.lock()
                if unwritten == 0 { cached = all }
                lock.unlock()
                DispatchQueue.main.async { NotificationCenter.default.post(name: didChange, object: nil) }
            }
        }
    }

    /// Waits until the history is written: before DiskLens quits, and for the tests.
    static func waitForWrites() {
        writer.sync {}
    }

    private static func readFile() -> [HistoryEntry] {
        let url = fileURL
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode([HistoryEntry].self, from: data)
        } catch {
            // Keep the damaged file for inspection and start a fresh history.
            Log.app.error("Scan history unreadable, starting over: \(error.localizedDescription, privacy: .public)")
            let backup = folderURL.appendingPathComponent("history-damaged.json")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.moveItem(at: url, to: backup)
            return []
        }
    }

    static func entries(for path: String) -> [HistoryEntry] {
        load().filter { $0.path == path }.sorted { $0.date < $1.date }
    }

    /// Replaces the entry of the same scan (same folder and time), e.g. once cloud folders were read.
    static func update(_ entry: HistoryEntry) {
        change { all in
            if let index = all.lastIndex(where: { $0.path == entry.path && $0.date == entry.date }) {
                all[index] = entry
            } else {
                add(entry, to: &all)
            }
        }
    }

    /// The latest scan of each folder, newest first.
    static func recent(limit: Int = 8) -> [HistoryEntry] {
        var latest: [String: HistoryEntry] = [:]
        for entry in load() where latest[entry.path].map({ entry.date > $0.date }) ?? true {
            latest[entry.path] = entry
        }
        return Array(latest.values.sorted { $0.date > $1.date }.prefix(limit))
    }

    static func append(_ entry: HistoryEntry) {
        change { add(entry, to: &$0) }
    }

    private static func add(_ entry: HistoryEntry, to all: inout [HistoryEntry]) {
        all.append(entry)
        if all.count > limit { all.removeFirst(all.count - limit) }
    }
}

/// A lock on a file, shared by every copy of DiskLens running (`flock`): what one copy reads,
/// changes and writes back, no other changes in between.
enum FileLock {
    static func withLock<T>(_ url: URL, _ body: () throws -> T) throws -> T {
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }       // also lets go of the lock
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        return try body()
    }
}

/// How many files DiskLens may have open at once. macOS starts an app at 256: every window's scan
/// keeps a few folders open on each of its threads, Details and Search more, and past the limit
/// folders fail to open and come out as unreadable, so the totals come out short, with nothing
/// actually wrong with them. Raised at launch, as far as macOS allows.
enum OpenFileLimit {
    static let wanted: rlim_t = 10_240

    static func raise() {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0, limit.rlim_cur < wanted else { return }
        let target = min(wanted, limit.rlim_max, rlim_t(OPEN_MAX))
        guard target > limit.rlim_cur else { return }
        limit.rlim_cur = target
        if setrlimit(RLIMIT_NOFILE, &limit) != 0 {
            Log.app.error("Couldn't raise the open file limit: \(String(cString: strerror(errno)), privacy: .public)")
        }
    }

    static var current: rlim_t {
        var limit = rlimit()
        return getrlimit(RLIMIT_NOFILE, &limit) == 0 ? limit.rlim_cur : 0
    }
}
