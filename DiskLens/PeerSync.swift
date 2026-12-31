import Foundation
import Security

// MARK: - Phase 1: Watch Folder Auto-Sync (.disklens snapshots)

extension Prefs {
    static let syncEnabled = "peerSyncEnabled"
    static let syncFolder = "peerSyncFolder"
    static let syncAutoExport = "peerSyncAutoExport"
    static let syncListenPort = "peerSyncListenPort"
    static let peerServerEnabled = "peerServerEnabled"

    static var syncEnabledValue: Bool { UserDefaults.standard.bool(forKey: syncEnabled) }
    static var syncFolderValue: String { UserDefaults.standard.string(forKey: syncFolder) ?? "" }
    static var syncAutoExportValue: Bool {
        if UserDefaults.standard.object(forKey: syncAutoExport) == nil { return true }
        return UserDefaults.standard.bool(forKey: syncAutoExport)
    }
}

struct WatchSyncReport: Sendable {
    var exported = 0
    var imported = 0
    var skipped = 0
    var encryptedSkipped = 0
    var warnings: [String] = []
    var summary: String {
        var parts: [String] = []
        if exported > 0 { parts.append("exported \(exported)") }
        if imported > 0 { parts.append("imported \(imported)") }
        if encryptedSkipped > 0 { parts.append("\(encryptedSkipped) encrypted skipped") }
        if parts.isEmpty { return "Watch folder is up to date." }
        return "Synced: " + parts.joined(separator: " · ")
    }
}

enum LibraryWatchSync {
    private static let encryptedPrefix = Data("DISKLENS-ENC-1\n".utf8)

    private struct PeekHeader: Decodable {
        let format: Int
        let id: String
        let scanned: Int64
    }

    private static func peekHeader(of url: URL) -> (header: PeekHeader?, encrypted: Bool) {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return (nil, false) }
        defer { try? fh.close() }
        guard let chunk = try? fh.read(upToCount: 65_536), !chunk.isEmpty else { return (nil, false) }
        if chunk.starts(with: encryptedPrefix) { return (nil, true) }
        guard let newline = chunk.firstIndex(of: 10) else { return (nil, false) }
        let line = Data(chunk[..<newline])
        return (try? JSONDecoder().decode(PeekHeader.self, from: line), false)
    }

    static func sync(
        store: LibraryStore,
        folder: URL,
        exportLocal: Bool,
        passphrase: String? = nil,
        progress: ScanProgress = ScanProgress()
    ) throws -> WatchSyncReport {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else {
            throw LibraryError("Sync folder does not exist: \(folder.path)")
        }
        var report = WatchSyncReport()
        let snapshot = try store.snapshot()
        let localIDs = Set(snapshot.sources.filter { $0.origin.isEmpty }.map(\.id))

        if exportLocal {
            for source in snapshot.sources where source.origin.isEmpty && source.scanned > 0 {
                if progress.isCancelled { throw CancellationError() }
                let dest = folder.appendingPathComponent("\(source.id).disklens")
                let existing = peekHeader(of: dest)
                if let hdr = existing.header, hdr.id == source.id, hdr.scanned >= source.scanned {
                    report.skipped += 1
                    continue
                }
                try store.export(source, to: dest, passphrase: passphrase, progress: progress)
                report.exported += 1
            }
        }

        let files = (try? fm.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles])) ?? []
        for file in files where file.pathExtension.lowercased() == "disklens" {
            if progress.isCancelled { throw CancellationError() }
            if file.lastPathComponent.hasPrefix(".") { continue }
            let peek = peekHeader(of: file)
            if peek.encrypted && (passphrase == nil || passphrase?.isEmpty == true) {
                report.encryptedSkipped += 1
                continue
            }
            if let hdr = peek.header {
                if localIDs.contains(hdr.id) {
                    report.skipped += 1
                    continue
                }
                if let existing = snapshot.sources.first(where: { $0.id == hdr.id }), existing.scanned >= hdr.scanned {
                    report.skipped += 1
                    continue
                }
            }
            do {
                try store.importIndex(file, passphrase: passphrase, progress: progress)
                report.imported += 1
            } catch let err as LibraryError where err.needsPassphrase {
                report.encryptedSkipped += 1
            } catch {
                // Already current / local source errors are benign during watch-folder sync.
                let msg = error.localizedDescription
                if msg.contains("already current") || msg.contains("This source is local") {
                    report.skipped += 1
                } else {
                    report.warnings.append("\(file.lastPathComponent): \(msg)")
                }
            }
        }

        // Cross-OS physical-disk collision hint (same name across distinct volumes with blank device ID).
        let updated = try store.snapshot().sources
        let grouped = Dictionary(grouping: updated.filter { $0.device.isEmpty && !$0.isRemote }) {
            $0.name.lowercased()
        }
        for (name, items) in grouped where Set(items.map(\.volume)).count > 1 {
            report.warnings.append(
                "“\(items.first?.name ?? name)” appears on multiple unlabelled volumes. Set a shared Physical disk ID if it’s the same drive across OSes."
            )
        }
        return report
    }
}

// MARK: - Phases 2 & 3: Tailnet / LAN Peer Helper (disklens-peer)

struct PeerIdentity: Codable, Sendable {
    let fingerprint: String
    let name: String
    let data_dir: String
}

struct TailscalePeerInfo: Codable, Identifiable, Hashable, Sendable {
    let host_name: String
    let dns_name: String
    let ip: String
    let os: String
    let online: Bool
    let is_self: Bool
    var id: String { dns_name.isEmpty ? (ip.isEmpty ? host_name : ip) : dns_name }
    var dialAddress: String {
        let host = !dns_name.isEmpty ? dns_name : ip
        return host.contains(":") ? "[\(host)]:47821" : "\(host):47821"
    }
}

struct TailscaleStatusInfo: Codable, Sendable {
    let available: Bool
    let note: String?
    let peers: [TailscalePeerInfo]
}

struct PairedPeerInfo: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let address: String
    let added_at: Int64
    var shortID: String { String(id.prefix(12)).uppercased() }
}

struct PeerShareInfo: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let path: String
}

struct PeerPairCodeInfo: Codable, Sendable {
    let code: String
    let expires_at: Int64
}

struct RemoteSourceInfo: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let kind: String // "share" or "snapshot"
    let size: Int64?
    let modified: Int64?
}

struct RemoteScanNode: Decodable, Sendable {
    let name: String
    let size: Int64
    let allocated: Int64
    let files: Int
    let folders: Int
    let own_size: Int64
    let own_allocated: Int64
    let own_files: Int
    let newest: Int64
    let own_newest: Int64
    let hidden: Bool?
    let unreadable: Bool?
    let children: [RemoteScanNode]?
}

struct RemoteExtTotal: Decodable, Sendable {
    let size: Int64
    let allocated: Int64
    let count: Int
}

struct RemoteTopFile: Decodable, Sendable {
    let path: String
    let size: Int64
    let allocated: Int64
    let modified: Int64
}

struct RemoteScanReport: Decodable, Sendable {
    let share_id: String
    let share_name: String
    let root_path: String
    let started: Int64
    let duration_ms: Int64
    let root: RemoteScanNode
    let extensions: [String: RemoteExtTotal]
    let age_allocated: [Int64]
    let age_counts: [Int]
    let top_files: [RemoteTopFile]
    let unreadable: Int
    let hard_link_dupes: Int
    let symlinks_skipped: Int

    func toScanResult(peer: PairedPeerInfo) -> ScanResult {
        func convert(_ r: RemoteScanNode, parent: Node?) -> Node {
            let node = Node(name: r.name, parent: parent)
            node.size = r.size
            node.allocated = r.allocated
            node.fileCount = r.files
            node.folderCount = r.folders
            node.ownSize = r.own_size
            node.ownAllocated = r.own_allocated
            node.ownFileCount = r.own_files
            node.newest = r.newest
            node.ownNewest = r.own_newest
            node.hidden = r.hidden ?? false
            node.unreadable = r.unreadable ?? false
            node.unreadableCount = node.unreadable ? 1 : 0
            if let children = r.children {
                for child in children {
                    let c = convert(child, parent: node)
                    node.children.append(c)
                    node.unreadableCount += c.unreadableCount
                }
            }
            return node
        }
        let rootNode = convert(root, parent: nil)
        let label = "\(peer.name) · \(share_name)"
        let displayRoot = "peer://\(peer.name)/\(share_name)"
        rootNode.rootPath = displayRoot
        let res = ScanResult(
            root: rootNode,
            rootPath: displayRoot,
            displayName: label,
            started: Date(timeIntervalSince1970: TimeInterval(started)),
            rootDevice: 0,
            topCount: max(100, top_files.count))
        res.duration = Double(duration_ms) / 1000.0
        for (ext, totals) in extensions {
            res.extensions[ext] = ExtensionTotals(size: totals.size, allocated: totals.allocated, count: totals.count)
        }
        if age_allocated.count == AgeBands.count {
            res.ageAllocated = age_allocated
        }
        if age_counts.count == AgeBands.count {
            res.ageCounts = age_counts
        }
        res.topFiles = top_files.map {
            TopFile(path: displayRoot + "/" + $0.path, size: $0.size, allocated: $0.allocated, modified: $0.modified)
        }
        res.unreadableFolders = unreadable
        res.hardLinkDuplicates = hard_link_dupes
        res.isComplete = true
        res.remotePeerID = peer.id
        res.remoteShareID = share_id
        res.remotePeerName = peer.name
        return res
    }
}

enum PeerHelper {
    static var executable: URL? {
        guard let url = Bundle.main.url(forAuxiliaryExecutable: "disklens-peer"),
            FileManager.default.isExecutableFile(atPath: url.path)
        else { return nil }
        return url
    }

    private static func run(
        _ args: [String],
        dataDir: String? = nil,
        helper: URL? = executable,
        progress: ScanProgress? = nil
    ) throws -> Data {
        guard let helper else {
            throw LibraryError("This build is missing the DiskLens peer helper (disklens-peer).")
        }
        let process = Process()
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.executableURL = helper
        var fullArgs = args
        if let dataDir, !dataDir.isEmpty {
            fullArgs = ["--data-dir", dataDir] + args
        }
        process.arguments = fullArgs
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 0.2, repeating: 0.2)
        timer.setEventHandler {
            if progress?.isCancelled == true && process.isRunning { process.terminate() }
        }
        timer.resume()
        defer {
            timer.cancel()
            try? outPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForReading.close()
            if process.isRunning { process.terminate() }
        }
        var data = Data()
        while true {
            let chunk = outPipe.fileHandleForReading.availableData
            if progress?.isCancelled == true { throw CancellationError() }
            if chunk.isEmpty { break }
            data.append(chunk)
        }
        process.waitUntilExit()
        if progress?.isCancelled == true { throw CancellationError() }
        guard process.terminationStatus == 0 else {
            let errText = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw LibraryError(errText.isEmpty ? "Peer helper exited with status \(process.terminationStatus)." : errText)
        }
        return data
    }

    static func initIdentity(dataDir: String? = nil, helper: URL? = executable) throws -> PeerIdentity {
        let data = try run(["init"], dataDir: dataDir, helper: helper)
        return try JSONDecoder().decode(PeerIdentity.self, from: data)
    }

    static func tailscaleStatus(helper: URL? = executable) throws -> TailscaleStatusInfo {
        let data = try run(["tailscale"], helper: helper)
        return try JSONDecoder().decode(TailscaleStatusInfo.self, from: data)
    }

    static func listPeers(dataDir: String? = nil, helper: URL? = executable) throws -> [PairedPeerInfo] {
        let data = try run(["peers"], dataDir: dataDir, helper: helper)
        return try JSONDecoder().decode([PairedPeerInfo].self, from: data)
    }

    static func listShares(dataDir: String? = nil, helper: URL? = executable) throws -> [PeerShareInfo] {
        let data = try run(["share-list"], dataDir: dataDir, helper: helper)
        return try JSONDecoder().decode([PeerShareInfo].self, from: data)
    }

    static func addShare(name: String, path: String, dataDir: String? = nil, helper: URL? = executable) throws
        -> PeerShareInfo
    {
        let data = try run(["share-add", name, path], dataDir: dataDir, helper: helper)
        return try JSONDecoder().decode(PeerShareInfo.self, from: data)
    }

    static func removeShare(id: String, dataDir: String? = nil, helper: URL? = executable) throws {
        _ = try run(["share-remove", id], dataDir: dataDir, helper: helper)
    }

    static func createPairCode(dataDir: String? = nil, helper: URL? = executable) throws -> PeerPairCodeInfo {
        let data = try run(["pair-code"], dataDir: dataDir, helper: helper)
        return try JSONDecoder().decode(PeerPairCodeInfo.self, from: data)
    }

    static func pair(
        address: String, code: String, name: String = "", dataDir: String? = nil, helper: URL? = executable
    ) throws -> PairedPeerInfo {
        var args = ["pair", address, code]
        if !name.isEmpty { args += ["--name", name] }
        let data = try run(args, dataDir: dataDir, helper: helper)
        return try JSONDecoder().decode(PairedPeerInfo.self, from: data)
    }

    static func unpair(id: String, dataDir: String? = nil, helper: URL? = executable) throws {
        _ = try run(["unpair", id], dataDir: dataDir, helper: helper)
    }

    static func remoteSources(peer: String, dataDir: String? = nil, helper: URL? = executable) throws
        -> [RemoteSourceInfo]
    {
        let data = try run(["sources", peer], dataDir: dataDir, helper: helper)
        return try JSONDecoder().decode([RemoteSourceInfo].self, from: data)
    }

    static func pullSnapshots(
        peer: String, into folder: URL, dataDir: String? = nil, helper: URL? = executable
    ) throws -> [URL] {
        struct Response: Decodable { let files: [String] }
        let data = try run(["pull", peer, folder.path], dataDir: dataDir, helper: helper)
        let resp = try JSONDecoder().decode(Response.self, from: data)
        return resp.files.map { URL(fileURLWithPath: $0) }
    }

    private struct StreamEvent: Decodable {
        let type: String
        let files: Int?
        let folders: Int?
        let bytes: Int64?
        let path: String?
        let result: RemoteScanReport?
    }

    static func streamScan(
        peer: String,
        shareID: String,
        top: Int = 100,
        progress: ScanProgress,
        dataDir: String? = nil,
        helper: URL? = executable
    ) throws -> RemoteScanReport {
        guard let helper else {
            throw LibraryError("This build is missing the DiskLens peer helper (disklens-peer).")
        }
        let process = Process()
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.executableURL = helper
        var args = ["scan", peer, shareID, "--top", String(top)]
        if let dataDir, !dataDir.isEmpty { args = ["--data-dir", dataDir] + args }
        process.arguments = args
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 0.2, repeating: 0.2)
        timer.setEventHandler { if progress.isCancelled && process.isRunning { process.terminate() } }
        timer.resume()
        defer {
            timer.cancel()
            try? outPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForReading.close()
            if process.isRunning { process.terminate() }
        }
        let decoder = JSONDecoder()
        var pending = Data()
        var finalReport: RemoteScanReport?
        var prevFiles = 0
        var prevFolders = 0
        var prevBytes: Int64 = 0
        func consumeLine(_ raw: Data) throws {
            guard !raw.isEmpty else { return }
            let ev = try decoder.decode(StreamEvent.self, from: raw)
            if ev.type == "progress" {
                let f = ev.files ?? prevFiles
                let d = ev.folders ?? prevFolders
                let b = ev.bytes ?? prevBytes
                progress.add(
                    files: max(0, f - prevFiles),
                    folders: max(0, d - prevFolders),
                    bytes: max(0, b - prevBytes),
                    currentPath: ev.path ?? "")
                prevFiles = f
                prevFolders = d
                prevBytes = b
            } else if ev.type == "result", let result = ev.result {
                finalReport = result
            }
        }
        while true {
            let chunk = outPipe.fileHandleForReading.availableData
            if progress.isCancelled { throw CancellationError() }
            if chunk.isEmpty { break }
            pending.append(chunk)
            while let nl = pending.firstIndex(of: 10) {
                try consumeLine(Data(pending[..<nl]))
                pending.removeSubrange(...nl)
            }
        }
        if !pending.isEmpty { try consumeLine(pending) }
        process.waitUntilExit()
        if progress.isCancelled { throw CancellationError() }
        guard process.terminationStatus == 0, let finalReport else {
            let errText = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw LibraryError(errText.isEmpty ? "Remote scan did not finish." : errText)
        }
        return finalReport
    }
}

@MainActor
final class PeerServerController: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var lastError = ""
    nonisolated(unsafe) private var process: Process?

    func start(port: Int = 47821, snapshotDir: String = "", dataDir: String? = nil, helper: URL? = PeerHelper.executable) {
        guard !running else { return }
        guard let helper else {
            lastError = "This build does not include disklens-peer."
            return
        }
        let proc = Process()
        proc.executableURL = helper
        var args = ["serve", "--listen", ":\(port)"]
        if !snapshotDir.isEmpty { args += ["--snapshot-dir", snapshotDir] }
        if let dataDir, !dataDir.isEmpty { args = ["--data-dir", dataDir] + args }
        proc.arguments = args
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        proc.standardInput = FileHandle.nullDevice
        proc.terminationHandler = { [weak self] _ in
            Task { @MainActor in
                self?.running = false
                self?.process = nil
            }
        }
        do {
            try proc.run()
            process = proc
            running = true
            lastError = ""
        } catch {
            lastError = error.localizedDescription
        }
    }

    func stop() {
        process?.terminate()
        process = nil
        running = false
    }

    deinit {
        process?.terminate()
    }
}
