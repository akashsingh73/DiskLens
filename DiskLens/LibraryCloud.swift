import Foundation

extension Prefs {
    static func cloudSharedDrives(for sourceID: String) -> Bool {
        UserDefaults.standard.bool(forKey: "cloudSharedDrives.\(sourceID)")
    }
    static func setCloudSharedDrives(_ enabled: Bool, for sourceID: String) {
        UserDefaults.standard.set(enabled, forKey: "cloudSharedDrives.\(sourceID)")
    }
}

extension LibrarySource {
    var managedProvider: String? {
        for p in ["drive", "onedrive", "dropbox", "s3"] {
            if origin == "remote:login:\(p)" { return p }
        }
        return nil
    }
}

struct LibraryCloud {
    static var connector: URL? {
        guard let url = Bundle.main.url(forAuxiliaryExecutable: "disklens-cloud"),
            FileManager.default.isExecutableFile(atPath: url.path)
        else { return nil }
        return url
    }

    struct ClientStatusEntry: Decodable, Sendable {
        let configured: Bool
        let hint: String?
        let tenant: String?
    }

    struct S3Credentials: Encodable, Sendable {
        let endpoint: String
        let region: String
        let bucket: String
        let prefix: String
        let access_key: String
        let secret_key: String
        let session_token: String
        let path_style: Bool
    }

    struct Account: Decodable, Sendable {
        let id, name, provider: String

        func source() throws -> LibrarySource {
            guard ["drive", "onedrive", "dropbox", "s3"].contains(provider), id.count == 64,
                id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                !name.isEmpty, !name.contains("\0")
            else { throw LibraryError("Unexpected account identity.") }
            let display: String
            switch provider {
            case "drive": display = "Google Drive"
            case "onedrive": display = "OneDrive"
            case "dropbox": display = "Dropbox"
            default: display = "S3"
            }
            let label = display + " · " + name
            return LibrarySource(
                name: label, volume: "account:" + provider + ":" + id, identity: id,
                path: label + ":", origin: "remote:login:" + provider)
        }
    }

    static func clientStatus(helper: URL? = connector) -> [String: ClientStatusEntry] {
        guard let helper else { return [:] }
        var data = Data()
        do {
            try run(helper, ["client-status"], environment: nil, progress: ScanProgress(), managed: true) {
                data.append($0)
            }
            return (try? JSONDecoder().decode([String: ClientStatusEntry].self, from: data)) ?? [:]
        } catch {
            return [:]
        }
    }

    static func setClient(
        _ provider: String, clientID: String, clientSecret: String, tenant: String = "",
        progress: ScanProgress = ScanProgress(), helper: URL? = connector
    ) throws {
        guard let helper else { throw LibraryError("This build is missing the DiskLens cloud connector.") }
        struct Payload: Encodable {
            let client_id: String
            let client_secret: String
            let tenant: String
        }
        let payload = try JSONEncoder().encode(
            Payload(client_id: clientID, client_secret: clientSecret, tenant: tenant))
        try run(
            helper, ["client-set", provider], environment: nil, progress: progress,
            managed: true, stdin: payload
        ) { _ in }
    }

    static func clearClient(
        _ provider: String, progress: ScanProgress = ScanProgress(), helper: URL? = connector
    ) throws {
        guard let helper else { throw LibraryError("This build is missing the DiskLens cloud connector.") }
        try run(helper, ["client-clear", provider], environment: nil, progress: progress, managed: true) { _ in }
    }

    static func loginS3(
        _ creds: S3Credentials, progress: ScanProgress, helper: URL? = connector
    ) throws -> Account {
        guard let helper else { throw LibraryError("This build is missing the DiskLens cloud connector.") }
        let payload = try JSONEncoder().encode(creds)
        var data = Data()
        try run(
            helper, ["login-s3"], environment: nil, progress: progress,
            managed: true, stdin: payload
        ) { data.append($0) }
        let account: Account
        do {
            account = try JSONDecoder().decode(Account.self, from: data)
        } catch {
            throw LibraryError("The cloud connector returned an unexpected bucket response.")
        }
        guard account.provider == "s3" else { throw LibraryError("Unexpected account provider.") }
        return account
    }

    static func login(_ provider: String, client: URL?, progress: ScanProgress, helper: URL? = connector) throws
        -> Account
    {
        guard let helper else { throw LibraryError("This build is missing the DiskLens cloud connector.") }
        var data = Data()
        try run(
            helper, ["login", provider] + (client.map { [$0.path] } ?? []), environment: nil,
            progress: progress, managed: true
        ) { data.append($0) }
        let account: Account
        do {
            account = try JSONDecoder().decode(Account.self, from: data)
        } catch {
            throw LibraryError("The cloud connector returned an unexpected account response. Try signing in again.")
        }
        guard account.provider == provider else { throw LibraryError("Unexpected account provider.") }
        return account
    }

    static func disconnect(_ s: LibrarySource, progress: ScanProgress, helper: URL? = connector) throws {
        guard s.managedProvider != nil else { return }
        guard let helper else { throw LibraryError("Open a DiskLens build with the cloud connector to sign out.") }
        try run(helper, ["forget", s.identity], environment: nil, progress: progress, managed: true) { _ in }
    }

    static func resetDelta(_ s: LibrarySource, progress: ScanProgress = ScanProgress(), helper: URL? = connector) throws {
        guard s.managedProvider != nil else { return }
        guard let helper else { throw LibraryError("This build is missing the DiskLens cloud connector.") }
        try run(helper, ["reset-delta", s.identity], environment: nil, progress: progress, managed: true) { _ in }
    }

    struct Remote: Decodable, Identifiable, Sendable {
        let name: String, type: String
        var id: String { name }
        var provider: String {
            switch type {
            case "drive": return "Google Drive"
            case "onedrive": return "OneDrive"
            case "dropbox": return "Dropbox"
            case "icloud": return "iCloud Drive"
            default: return type
            }
        }
        func source(folder: String) throws -> LibrarySource {
            let path = folder.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !name.isEmpty, !name.hasPrefix("-"), !name.contains(":"), !name.contains(","),
                !path.contains("\0"), !path.split(separator: "/").contains(where: { $0 == ".." || $0 == "." })
            else {
                throw LibraryError("Choose a configured remote and a relative folder.")
            }
            let target = name + ":" + path
            return LibrarySource(
                name: provider + " · " + (path.isEmpty ? name : (path as NSString).lastPathComponent),
                volume: "rclone:\(type):\(name)", base: path, identity: target, path: target,
                origin: "remote:" + provider)
        }
    }

    struct Accounts: Sendable {
        var folders: [URL] = []
        var remotes: [Remote] = []
        var note = ""
    }

    static var executable: URL? {
        for path in ["/opt/homebrew/bin/rclone", "/usr/local/bin/rclone", "/opt/local/bin/rclone", "/usr/bin/rclone"] {
            if FileManager.default.isExecutableFile(atPath: path) { return URL(fileURLWithPath: path) }
        }
        return nil
    }

    static func discover() -> Accounts {
        let fm = FileManager.default
        let base = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library")
        var accounts = Accounts()
        accounts.folders =
            (try? fm.contentsOfDirectory(
                at: base.appendingPathComponent("CloudStorage"),
                includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles))?.filter {
                (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            }.sorted { $0.lastPathComponent < $1.lastPathComponent } ?? []
        let iCloud = base.appendingPathComponent("Mobile Documents/com~apple~CloudDocs")
        if fm.fileExists(atPath: iCloud.path) { accounts.folders.append(iCloud) }
        guard let executable else { return accounts }
        do {
            accounts.remotes = try list(executable)
        } catch { accounts.note = error.localizedDescription }
        return accounts
    }

    static func list(_ executable: URL, environment: [String: String]? = nil) throws -> [Remote] {
        var data = Data()
        try run(executable, ["listremotes", "--json"], environment: environment, progress: ScanProgress()) { bytes in
            data.append(bytes)
        }
        return try JSONDecoder().decode([Remote].self, from: data)
    }

    // rclone owns authentication. No shell commands, config dumps or tokens are
    // stored. Only the chosen remote is listed. Cancellation also stops a stalled pipe.
    private static func run(
        _ executable: URL, _ args: [String], environment: [String: String]?,
        progress: ScanProgress, managed: Bool = false, stdin: Data? = nil,
        consumer: (Data) throws -> Void
    ) throws {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = executable
        if progress.isCancelled { throw CancellationError() }
        process.arguments = managed ? args : args + ["--ask-password=false", "--retries", "1", "--timeout", "45s"]
        if let environment { process.environment = environment }
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        var inPipe: Pipe?
        if stdin != nil {
            let p = Pipe()
            inPipe = p
            process.standardInput = p
        } else {
            process.standardInput = FileHandle.nullDevice
        }
        try process.run()
        if let stdin, let inPipe {
            try? inPipe.fileHandleForWriting.write(contentsOf: stdin)
            try? inPipe.fileHandleForWriting.close()
        }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 0.2, repeating: 0.2)
        timer.setEventHandler { if progress.isCancelled && process.isRunning { process.terminate() } }
        timer.resume()
        defer {
            timer.cancel()
            try? pipe.fileHandleForReading.close()
            if process.isRunning { process.terminate() }
        }
        while true {
            let data = pipe.fileHandleForReading.availableData
            if progress.isCancelled { throw CancellationError() }
            if data.isEmpty { break }
            try consumer(data)
        }
        process.waitUntilExit()
        if progress.isCancelled { throw CancellationError() }
        if managed && process.terminationStatus != 0 {
            switch process.terminationStatus {
            case 2:
                let hint: String
                if args.contains("drive") {
                    hint = " Check your Google OAuth client and test users in Add Cloud."
                } else if args.contains("dropbox") {
                    hint = " Check your Dropbox app key and redirect URI (http://127.0.0.1:53682/)."
                } else {
                    hint = " A work account may require administrator approval."
                }
                throw LibraryError("Sign-in was cancelled or could not finish. Try Add Cloud again." + hint)
            case 3:
                throw LibraryError(
                    "Unlock your login keychain and try again. DiskLens couldn’t access the saved connection.")
            case 4:
                throw LibraryError(
                    "Access to this drive is unavailable. Sign in again with Add Cloud. Your last inventory is intact.")
            case 6:
                if args.contains("login-s3") {
                    throw LibraryError("Check your S3 endpoint (HTTPS), bucket name, access key, and secret key.")
                } else if args.contains("drive") {
                    throw LibraryError("Configure a Google Desktop OAuth client ID & secret (or import its JSON) first.")
                } else if args.contains("onedrive") {
                    throw LibraryError("Configure your Microsoft Entra client ID first in Add Cloud.")
                } else if args.contains("dropbox") {
                    throw LibraryError("Configure your Dropbox app key first in Add Cloud.")
                } else {
                    throw LibraryError("Invalid or missing cloud client configuration.")
                }
            case 8:
                let hint: String
                if args.contains("drive") {
                    hint = "Google rejected the client or access grant. Check your OAuth client and test users, then try again."
                } else if args.contains("dropbox") {
                    hint = "Dropbox rejected the client or access grant. Verify http://127.0.0.1:53682/ is registered as a redirect URI."
                } else {
                    hint = "Sign-in was denied by Microsoft or your organization. Check account permissions or try again."
                }
                throw LibraryError(hint)
            default:
                throw LibraryError(
                    "The account listing could not finish. Check your connection and refresh. Any earlier inventory is intact."
                )
            }
        }
        guard process.terminationStatus == 0 else {
            throw LibraryError(
                "rclone couldn’t finish the listing. Check the account, folder and connection. Any previous index is intact."
            )
        }
    }

    private struct Object: Decodable {
        let Path: String, IsDir: Bool, Size: Int64
        let ModTime: String?, ID: String?
    }

    enum DeltaOutcome: Sendable {
        case full
        case delta(items: [LibraryRecord], deletedIDs: [String])
    }

    private struct DeltaResponse: Decodable {
        let mode: String
        let items: [Object]?
        let deleted: [String]?
    }

    private struct StreamDeltaEvent: Decodable {
        let type: String
        let mode: String?
        let item: Object?
        let id: String?
        let count: Int?
    }

    static func scanDeltaStream(
        _ s: LibrarySource,
        sink: LibrarySink,
        includeShared: Bool,
        progress: ScanProgress,
        helper: URL? = connector,
        onDeltaItem: (LibraryRecord) throws -> Void,
        onDeltaDeleted: (String) throws -> Void
    ) throws -> String {
        guard s.managedProvider != nil else { throw LibraryError("Delta sync is only available for signed-in cloud accounts.") }
        guard let helper else { throw LibraryError("This build is missing the DiskLens cloud connector.") }
        var args = ["delta", s.identity, "--stream"]
        if s.managedProvider == "drive" && includeShared {
            args.append("--include-shared")
        }
        let decoder = JSONDecoder()
        let iso = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var pending = Data()
        var mode = ""
        var batch: [LibraryRecord] = []
        var received = 0
        var ended = false

        func toRecord(_ item: Object) -> LibraryRecord? {
            guard !item.Path.isEmpty, !item.Path.contains("\0") else { return nil }
            let date = item.ModTime.flatMap { fractional.date(from: $0) ?? iso.date(from: $0) }
            return LibraryRecord(
                path: item.Path, original: item.ID ?? "", kind: item.IsDir ? 3 : 2,
                size: item.IsDir ? 0 : max(0, item.Size), disk: 0,
                modified: Int64(date?.timeIntervalSince1970 ?? 0),
                stamp: item.ModTime ?? "", multi: 0)
        }

        func consumeLine(_ raw: Data) throws {
            let trimmed = Data(raw.drop { $0 == 32 || $0 == 9 || $0 == 13 })
            guard !trimmed.isEmpty else { return }
            guard !ended else { throw LibraryError("Invalid cloud delta stream.") }
            let ev = try decoder.decode(StreamDeltaEvent.self, from: trimmed)
            switch ev.type {
            case "meta":
                mode = ev.mode ?? "full"
            case "item":
                guard let obj = ev.item else { return }
                received += 1
                guard let rec = toRecord(obj) else { return }
                progress.add(files: rec.kind == 3 ? 0 : 1, folders: rec.kind == 3 ? 1 : 0, bytes: rec.size, currentPath: rec.path)
                if mode == "delta" {
                    try onDeltaItem(rec)
                } else {
                    batch.append(rec)
                    if batch.count >= 512 {
                        sink.flush(&batch, progress: progress)
                        if let error = sink.failure { throw error }
                    }
                }
            case "deleted":
                received += 1
                if let delID = ev.id, !delID.isEmpty, mode == "delta" {
                    try onDeltaDeleted(delID)
                }
            case "end":
                if let expected = ev.count, expected != received {
                    throw LibraryError("Incomplete cloud delta stream. The previous index is unchanged.")
                }
                ended = true
            default:
                throw LibraryError("Unexpected event in cloud delta stream.")
            }
        }

        try run(helper, args, environment: nil, progress: progress, managed: true) { chunk in
            pending.append(chunk)
            while let nl = pending.firstIndex(of: 10) {
                try consumeLine(Data(pending[..<nl]))
                pending.removeSubrange(...nl)
            }
            if pending.count > 8_388_608 { throw LibraryError("Unexpectedly large cloud record.") }
        }
        if !pending.isEmpty { try consumeLine(pending) }
        guard ended, !mode.isEmpty else {
            throw LibraryError("Incomplete cloud listing. The previous index is unchanged.")
        }
        if mode != "delta" {
            sink.flush(&batch, progress: progress)
            if let error = sink.failure { throw error }
        }
        return mode
    }

    static func scanDelta(
        _ s: LibrarySource,
        sink: LibrarySink,
        includeShared: Bool,
        progress: ScanProgress,
        helper: URL? = connector
    ) throws -> DeltaOutcome {
        guard s.managedProvider != nil else { throw LibraryError("Delta sync is only available for signed-in cloud accounts.") }
        guard let helper else { throw LibraryError("This build is missing the DiskLens cloud connector.") }
        var args = ["delta", s.identity]
        if s.managedProvider == "drive" && includeShared {
            args.append("--include-shared")
        }
        var data = Data()
        try run(helper, args, environment: nil, progress: progress, managed: true) { chunk in
            data.append(chunk)
        }
        let resp = try JSONDecoder().decode(DeltaResponse.self, from: data)
        let iso = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let records: [LibraryRecord] = (resp.items ?? []).compactMap { item in
            guard !item.Path.isEmpty, !item.Path.contains("\0") else { return nil }
            let date = item.ModTime.flatMap { fractional.date(from: $0) ?? iso.date(from: $0) }
            return LibraryRecord(
                path: item.Path, original: item.ID ?? "", kind: item.IsDir ? 3 : 2,
                size: item.IsDir ? 0 : max(0, item.Size), disk: 0,
                modified: Int64(date?.timeIntervalSince1970 ?? 0),
                stamp: item.ModTime ?? "", multi: 0)
        }
        if resp.mode == "delta" {
            return .delta(items: records, deletedIDs: resp.deleted ?? [])
        }
        var batch: [LibraryRecord] = []
        for rec in records {
            batch.append(rec)
            progress.add(files: rec.kind == 3 ? 0 : 1, folders: rec.kind == 3 ? 1 : 0, bytes: rec.size, currentPath: rec.path)
            if batch.count >= 512 {
                sink.flush(&batch, progress: progress)
                if let error = sink.failure { throw error }
            }
        }
        sink.flush(&batch, progress: progress)
        if let error = sink.failure { throw error }
        return .full
    }

    static func scan(
        _ s: LibrarySource, sink: LibrarySink, progress: ScanProgress,
        program: URL? = executable, environment: [String: String]? = nil, helper: URL? = connector
    ) throws {
        let selected: URL
        let args: [String]
        if s.managedProvider != nil {
            guard let helper else { throw LibraryError("This build is missing the DiskLens cloud connector.") }
            selected = helper
            if s.managedProvider == "drive" && Prefs.cloudSharedDrives(for: s.id) {
                args = ["list", s.identity, "--include-shared"]
            } else {
                args = ["list", s.identity]
            }
        } else {
            guard let program,
                let remote = try list(program, environment: environment).first(where: {
                    $0.name + ":" + s.base == s.path
                }),
                try remote.source(folder: s.base).volume == s.volume
            else { throw LibraryError("This rclone account is unavailable. Check its configuration and retry.") }
            selected = program
            args = ["lsjson", "--recursive", "--no-mimetype", s.path]
        }
        let decoder = JSONDecoder()
        let iso = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var batch: [LibraryRecord] = []
        var pending = Data()
        var started = false
        var ended = false
        func line(_ bytes: Data) throws {
            let text = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { return }
            if text == "[" && !started {
                started = true
                return
            }
            if text == "]" && started && !ended {
                ended = true
                return
            }
            guard started && !ended else { throw LibraryError("Invalid cloud listing.") }
            let data = Data((text.hasSuffix(",") ? text.dropLast() : text[...]).utf8)
            let item = try decoder.decode(Object.self, from: data)
            guard !item.Path.isEmpty, !item.Path.contains("\0") else {
                throw LibraryError("The provider returned an invalid path.")
            }
            let date = item.ModTime.flatMap { fractional.date(from: $0) ?? iso.date(from: $0) }
            let file = LibraryRecord(
                path: item.Path, original: item.ID ?? "", kind: item.IsDir ? 3 : 2,
                size: item.IsDir ? 0 : max(0, item.Size), disk: 0, modified: Int64(date?.timeIntervalSince1970 ?? 0),
                stamp: item.ModTime ?? "", multi: 0)
            batch.append(file)
            progress.add(
                files: item.IsDir ? 0 : 1, folders: item.IsDir ? 1 : 0, bytes: file.size, currentPath: file.path)
            if batch.count >= 512 {
                sink.flush(&batch, progress: progress)
                if let error = sink.failure { throw error }
            }
        }
        try run(
            selected, args, environment: environment, progress: progress, managed: s.managedProvider != nil
        ) { chunk in
            pending.append(chunk)
            while let i = pending.firstIndex(of: 10) {
                try line(pending[..<i])
                pending.removeSubrange(...i)
            }
            if pending.count > 8_388_608 { throw LibraryError("Unexpectedly large cloud record.") }
        }
        if !pending.isEmpty { try line(pending) }
        guard ended else { throw LibraryError("Incomplete listing. The previous index is unchanged.") }
        sink.flush(&batch, progress: progress)
        if let error = sink.failure { throw error }
    }
}

extension LibraryStore {
    // Reauthorizing the same account must retain its name, projects and history.
    func mapAccount(_ account: LibraryCloud.Account) throws -> LibrarySource {
        let source = try account.source()
        let db = try connect()
        var selected = source
        try db.transaction {
            if let previous = try sources(db).first(where: { $0.volume == source.volume }) {
                guard previous.managedProvider == source.managedProvider, previous.identity == source.identity else {
                    throw LibraryError(
                        "An imported copy of this account already exists. Remove that offline copy before signing in.")
                }
                selected = previous
            } else {
                try insert(source, into: db)
            }
        }
        return selected
    }
}
