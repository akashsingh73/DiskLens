import DiskLensCore
import Foundation
#if os(Windows)
import ucrt
#endif

private let usage = """
Usage: disklens-scan [--json | --serve] [--cloud] [--top 0...2000] [--] FOLDER
Scans a folder without changing files. --json prints a machine-readable report.
--serve keeps the scan in memory for local queries on standard input.
"""

private func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

private struct Request: Decodable {
    let op: String
    let id, offset, limit, token: Int?
    let query: String?
    let logical, hidden: Bool?
}

private struct Message: Encodable {
    let event: String
    var progress: ProgressUpdate?
    var summary: Summary?
    var folder: Folder?
    var rows: [Folder]?
    var branches: [Branch]?
    var files: [LargeFile]?
    var next, count: Int?
    var error: String?
    var token: Int?
}

private func send<T: Encodable>(_ value: T) throws {
    var data = try JSONEncoder().encode(value)
    data.append(10)
    try FileHandle.standardOutput.write(contentsOf: data)
}

private func reply(_ request: Request, from scan: DiskScan) throws -> Message {
    let limit = min(1000, max(1, request.limit ?? 250))
    switch request.op {
    case "outline":
        for start in stride(from: 0, to: scan.folderCount, by: 1024) {
            let batch = scan.outline(start..<(start + 1024))
            try send(Message(event: "outline", branches: batch, token: request.token))
        }
        return Message(event: "complete")
    case "files":
        guard let id = request.id, scan.folder(id) != nil else { break }
        var batch: [LargeFile] = []
        let complete = try scan.visitFiles(in: id) { file in
            batch.append(file)
            if batch.count == 512 {
                try send(Message(event: "files", files: batch, token: request.token))
                batch.removeAll(keepingCapacity: true)
            }
        }
        return Message(event: "files", files: batch, next: -1,
                       error: complete ? nil : "Could not read all files. Rescan to update this folder.")
    case "matches":
        guard let text = request.query, !text.isEmpty else { break }
        let result = scan.fileMatches(text, startingAt: request.offset ?? 0,
                                      logical: request.logical ?? false, hidden: request.hidden ?? true)
        return Message(event: "matches", files: result.files, next: result.next, count: result.count)
    case "list":
        let id = request.id ?? 0
        let offset = request.offset ?? 0
        guard let folder = scan.folder(id), offset >= 0 else { break }
        return Message(event: "list", folder: folder, rows: scan.children(of: id, offset: offset, limit: limit))
    case "find":
        guard let term = request.query, !term.isEmpty else { break }
        return Message(event: "find", rows: scan.searchFolders(term, limit: limit))
    default: break
    }
    return Message(event: "error", error: "Invalid operation, folder ID or query.")
}

private func run() throws {
    var args = CommandLine.arguments.dropFirst()
    var path: String?
    var mode = "", top = 100
    var options = true, live = false, cloud = false
    while let arg = args.popFirst() {
        if options && arg == "--" { options = false; continue }
        if options && arg.hasPrefix("-") {
            switch arg {
            case "-h", "--help": print(usage); return
            case "--serve", "--json":
                guard mode.isEmpty else { fail(usage, code: 2) }
                mode = arg
            case "--live": live = true
            case "--cloud": cloud = true
            case "--top":
                guard let n = args.popFirst().flatMap(Int.init), (0...2000).contains(n) else { fail(usage, code: 2) }
                top = n
            default: fail(usage, code: 2)
            }
        } else {
            guard path == nil else { fail(usage, code: 2) }
            path = arg
        }
    }
    guard let path else { fail(usage, code: 2) }
    var last = Date.distantPast
    let scan = try DiskScan.scan(path, top: top, live: live && mode == "--serve", readCloud: cloud) { update in
        if mode == "--serve" && (update.branches != nil || Date().timeIntervalSince(last) >= 0.15) {
            last = Date()
            do { try send(Message(event: "progress", progress: update)) } catch { return false }
        }
        return true
    }
    let report = scan.summary
    switch mode {
    case "--json":
        try send(report)
    case "--serve":
        try send(Message(event: "ready", summary: report))
        while let line = readLine() {
            if line == "stop" { continue }
            guard let request = try? JSONDecoder().decode(Request.self, from: Data(line.utf8)) else {
                try send(Message(event: "error", error: "Invalid request."))
                continue
            }
            if request.op == "quit" { return }
            var response = try reply(request, from: scan)
            response.token = request.token
            try send(response)
        }
    default:
        let root = report.root
        print(root.path)
        print("\(root.allocated) bytes on disk, \(root.size) logical bytes, \(root.files) files, \(root.folders) folders")
        print("\(report.duplicateLinks) duplicate links, \(report.skipped) skipped, \(root.unreadable) unreadable folders, \(report.metadataErrors) metadata errors")
        for file in report.topFiles { print("\(file.allocated)\t\(file.path)") }
    }
}

do { try run() } catch { fail("DiskLens: \(error)") }
