import AppKit
import Combine
import SwiftUI

private func bytes(_ n: Int64) -> String { SizeFormat.bytes(n) }
private func dateText(_ ms: Int64) -> String {
    ms == 0
        ? "Not indexed" : Date(timeIntervalSince1970: Double(ms) / 1000).formatted(date: .abbreviated, time: .shortened)
}

extension LibrarySource {
    var symbol: String {
        if isRemote { return "cloud" }
        if isImported { return "shippingbox" }
        return base.isEmpty ? "externaldrive" : "folder"
    }
    var status: String { isRemote ? "Cloud" : isImported ? "Snapshot" : online ? "Connected" : "Offline" }
    var tint: Color { isRemote ? .blue : online ? .green : .secondary }
    var canIndex: Bool { online || isRemote }
    func fullPath(_ relative: String) -> String {
        let root = onlinePath ?? path
        return root + (root.hasSuffix("/") || root.hasSuffix(":") ? "" : "/") + relative
    }
}

struct LibraryToolbar: View {
    @ObservedObject var model: LibraryModel
    @ObservedObject var scanner: AppModel
    @FocusState private var searching: Bool

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(
                    model.query.page == .overview
                        ? "Search all saved files and folders"
                        : model.query.page == .compare
                            ? "Filter compared paths" : "Search indexed names and paths",
                    text: Binding(
                        get: { model.query.text },
                        set: { value in
                            guard value != model.query.text else { return }
                            var q = model.query
                            if q.page == .overview || q.page == .footprint || q.page == .history { q.page = .files }
                            q.text = value
                            q.offset = 0
                            model.query = q
                        })
                ).textFieldStyle(.plain).focused($searching)
                if !searching && model.query.text.isEmpty {
                    Text("⌘F").font(.caption).foregroundStyle(.secondary)
                } else if !model.query.text.isEmpty {
                    Button {
                        var q = model.query
                        q.text = ""
                        q.offset = 0
                        model.query = q
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain).help("Clear search")
                }
            }.padding(.horizontal, 10).frame(height: 30)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.055)))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(searching ? Color.accentColor : .clear))
                .frame(maxWidth: 430)
            Spacer(minLength: 0)
            Menu {
                Button("Set up labelled sources…") { model.choose() }
                Button("Import saved inventory…") { model.importInventory() }
                Divider()
                Button("Catalogue maintenance…") { model.checkHealth() }
            } label: {
                Label("More", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
            }.fixedSize().help("Set up multiple sources, import an inventory, or check catalogue health")
                .disabled(model.busy)
            Button {
                model.cloud()
            } label: {
                Label("Add Cloud", systemImage: "cloud.badge.plus")
            }
            .disabled(model.busy)
            Button {
                scanner.chooseFolder()
            } label: {
                Label("Scan Drive or Folder", systemImage: "viewfinder")
            }
            .buttonStyle(.borderedProminent).disabled(scanner.isScanning)
            .help("Scan a location and save its inventory on this Mac (⌘O)")
        }.padding(.horizontal, 18)
        .onChange(of: model.searchRequested) { _, _ in searching = true }
    }
}

struct LibraryView: View {
    @ObservedObject var model: LibraryModel
    @ObservedObject var scanner: AppModel
    private var filter: String { model.filter }
    private let clock = Timer.publish(every: 0.3, on: .main, in: .common).autoconnect()

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 235)
                .background(.bar)
            Divider()
            VStack(spacing: 0) {
                if model.loading {
                    ProgressView("Opening Library…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if model.query.page == .overview {
                    LibraryOverview(model: model, scanner: scanner)
                } else if model.query.page == .peers {
                    LibraryPeers(model: model, scanner: scanner)
                } else if model.snapshot.sources.isEmpty {
                    welcome
                } else {
                    content
                }
                footer
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onReceive(clock) { _ in model.tick() }
        .sheet(item: $model.sheet) { item in LibraryForm(model: model, scanner: scanner, item: item) }
        .alert("Library", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") { model.error = nil }
        } message: {
            Text(model.error ?? "")
        }
        .alert(
            "Remove “\(model.removing?.name ?? "")” from Library?",
            isPresented: Binding(
                get: { model.removing != nil }, set: { if !$0 { model.removing = nil } })
        ) {
            Button("Cancel", role: .cancel) {}
            Button(model.removing?.managedProvider != nil ? "Sign out and remove index" : "Remove from Library",
                   role: .destructive) {
                if let source = model.removing { model.forget(source) }
            }
        } message: {
            Text(
                model.removing?.managedProvider != nil
                    ? "This signs out of this account on this Mac and removes its local index. Your cloud files stay where they are. Manage the app grant separately in your provider’s settings."
                    : "This removes the saved paths, checks and history from this catalogue. All original files stay where they are."
            )
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(LibraryPage.allCases) { page in
                let selected = model.query.page == page && model.query.source.isEmpty
                Button {
                    model.show(page)
                } label: {
                    HStack {
                        Image(systemName: page.symbol).foregroundStyle(Color.accentColor).frame(width: 20)
                            .accessibilityHidden(true)
                        Text(page.rawValue)
                        Spacer()
                    }
                    .padding(.horizontal, 9).frame(height: 32)
                    .background(
                        RoundedRectangle(cornerRadius: 7).fill(Color.accentColor.opacity(selected ? 0.15 : 0))
                    )
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityLabel(page.rawValue)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityRemoveTraits(selected ? [] : .isSelected)
            }
            Divider().padding(.vertical, 8)
            HStack {
                Text("Sources").font(.headline)
                Text(String(model.snapshot.sources.count)).foregroundStyle(.secondary)
                Spacer()
                Button {
                    model.refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }.buttonStyle(.plain).help("Refresh connections and saved data (⌘R)")
            }.padding(.horizontal, 9)
            if model.snapshot.sources.isEmpty && !model.loading {
                Text("Scanned drives and cloud accounts will appear here.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).padding(9)
            }
            if model.snapshot.sources.count > 6 {
                TextField("Filter sources", text: $model.filter).textFieldStyle(.roundedBorder).padding(.vertical, 4)
            }
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(
                        model.snapshot.sources.filter {
                            filter.isEmpty || model.snapshot.sources.count <= 6
                                || [$0.name, $0.place, $0.device, $0.path].joined(separator: " ")
                                    .localizedCaseInsensitiveContains(filter)
                        }
                    ) { s in
                        Button {
                            model.show(model.query.page == .footprint ? .footprint : .files, source: s.id)
                            if s.isRemote { model.logical = true }
                        } label: {
                            HStack(spacing: 9) {
                                Image(systemName: s.symbol).frame(width: 18).foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(s.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                                    Text(
                                        s.scanned == 0
                                            ? "Not indexed" : s.status + (s.place.isEmpty ? "" : " · " + s.place)
                                    )
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer(minLength: 2)
                                if s.gaps != 0 {
                                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                                } else {
                                    Circle().fill(s.tint).frame(width: 7, height: 7)
                                }
                            }
                            .padding(.horizontal, 9).padding(.vertical, 7)
                            .background(
                                RoundedRectangle(cornerRadius: 7).fill(
                                    Color.accentColor.opacity(model.query.source == s.id ? 0.15 : 0))
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).help(s.location + " · " + dateText(s.scanned))
                        .accessibilityAddTraits(model.query.source == s.id ? .isSelected : [])
                        .contextMenu { sourceMenu(s) }
                    }
                }
            }
            if !model.snapshot.sources.isEmpty {
                Divider()
                Text(
                    "\(model.snapshot.sources.filter(\.online).count) connected · \(model.snapshot.sources.filter(\.isRemote).count) cloud"
                )
                .font(.caption).foregroundStyle(.secondary).padding(7)
            }
        }.padding(10)
    }

    private var welcome: some View {
        VStack(spacing: 20) {
            HStack(alignment: .center, spacing: 14) {
                ForEach(["externaldrive.fill", "folder.fill", "cloud.fill"], id: \.self) { icon in
                    IconBadge(systemImage: icon, tint: icon == "folder.fill" ? .teal : .blue, size: 58)
                }
            }
            Text("Find your files across drives").font(.title.weight(.semibold))
            Text("Scan a drive or folder once. Its files appear here automatically and stay searchable offline.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 404)
            HStack(spacing: 12) {
                Button("Scan Drive or Folder…") { scanner.chooseFolder() }
                    .buttonStyle(.borderedProminent).disabled(scanner.isScanning)
                Button("Add Cloud…") { model.cloud() }
            }.controlSize(.large).disabled(model.busy)
            Label("Your catalogue stays on this Mac. Verification is optional.", systemImage: "lock")
                .font(.callout).foregroundStyle(.secondary)
            Button("Import an inventory from another computer…") { model.importInventory() }
                .buttonStyle(.link).disabled(model.busy)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.selection?.name ?? model.query.page.rawValue)
                        .font(.title2.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    if let s = model.selection {
                        Text(s.status + " · " + dateText(s.scanned) + " · " + s.location)
                            .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(s.path)
                    } else {
                        Text(
                            "\(model.snapshot.sources.filter { $0.scanned > 0 }.count) of \(model.snapshot.sources.count) sources indexed · \(bytes(model.snapshot.capacity)) registered volume capacity"
                        )
                        .foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                if let s = model.selection {
                    if let root = s.onlinePath {
                        let path = model.query.folder.map { s.fullPath($0) } ?? root
                        Button(model.query.folder == nil ? "Scan Now" : "Scan Folder") { scanner.scan(path: path) }
                            .disabled(scanner.isScanning).help("Analyze disk usage and update the inventory for " + path)
                    }
                    if s.isRemote {
                        Button("Refresh Cloud") { model.index([s]) }.disabled(model.busy)
                    }
                    Menu {
                        sourceMenu(s)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }.fixedSize()
                } else {
                    Button {
                        model.index(model.eligible)
                    } label: {
                        Label("Rescan connected", systemImage: "arrow.clockwise")
                    }
                    .disabled(model.busy || model.eligible.isEmpty)
                }
                Button {
                    model.sheet = .verify(model.eligible)
                } label: {
                    Label("Verify", systemImage: "checkmark.seal")
                }
                .disabled(model.busy || model.eligible.isEmpty)
            }
            if let s = model.selection, model.query.page != .compare && model.query.page != .peers {
                Picker("Report", selection: Binding(get: { model.query.page }, set: { model.show($0, source: s.id) })) {
                    ForEach(LibraryPage.allCases.filter { $0 != .overview && $0 != .compare && $0 != .peers }) {
                        Text($0.rawValue).tag($0)
                    }
                }.pickerStyle(.segmented).labelsHidden()
            }
            if model.snapshot.sources.contains(where: {
                $0.gaps > 0 && model.includes($0.id)
            }) {
                Label(
                    "Partial coverage. Some folders were unavailable. Previous entries may be out of date.",
                    systemImage: "exclamationmark.triangle"
                )
                .foregroundStyle(.orange).font(.callout)
            }
            switch model.query.page {
            case .footprint: LibraryFootprint(model: model)
            case .compare: LibraryCompare(model: model)
            case .history: LibraryTimeline(model: model)
            default: LibraryFiles(model: model)
            }
        }
        .padding(.horizontal, 20).padding(.top, 15)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder func sourceMenu(_ s: LibrarySource) -> some View {
        Button("Edit source…") { model.sheet = .source(s, false) }.disabled(model.busy)
        Button("View inventory") { model.show(.files, source: s.id) }
        if let path = s.onlinePath {
            Button("Scan Now") { scanner.scan(path: path) }.disabled(scanner.isScanning)
        }
        if s.canIndex {
            Button(s.isRemote ? "Refresh cloud index" : "Update Inventory Only") { model.index([s]) }.disabled(model.busy)
        }
        if let provider = s.managedProvider {
            Button("Sign in again…") { model.login(provider) }.disabled(model.busy)
        }
        Button("Copy location") { model.copy(s.onlinePath ?? s.path) }
        Button("Export inventory…") { model.sheet = .export(s) }.disabled(model.busy || s.scanned == 0)
        Divider()
        Button(s.managedProvider != nil ? "Sign out and remove index…" : "Remove from Library…", role: .destructive) {
            model.removing = s
        }.disabled(model.busy)
    }

    private var footer: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                if model.busy {
                    ProgressView().controlSize(.small)
                    Text(model.activity).fontWeight(.medium).lineLimit(1)
                    Text(model.detail).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    Spacer()
                    Button("Stop") { model.stop() }.controlSize(.small)
                } else {
                    Image(systemName: "internaldrive")
                    Text(model.message.isEmpty ? "Scans save automatically on this Mac · Totals include copies" : model.message)
                    Spacer()
                }
            }.font(.callout).padding(.horizontal, 16).frame(height: 36)
        }
    }
}

/// The launch page uses the saved summaries. No files are walked just to open a window.
private struct LibraryOverview: View {
    @ObservedObject var model: LibraryModel
    @ObservedObject var scanner: AppModel
    private var sources: [LibrarySource] { model.snapshot.sources }
    private var totals: LibrarySnapshot.Usage { model.snapshot.totals }
    private var hasIndex: Bool { sources.contains { $0.scanned > 0 } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 23) {
                HStack {
                    Text("Storage overview").font(.title.weight(.semibold))
                    Spacer()
                    if !sources.isEmpty {
                        Button { model.show(.files) } label: {
                            Label("View Inventory", systemImage: "doc.text.magnifyingglass")
                        }
                    }
                }
                if hasIndex {
                    HStack(spacing: 18) {
                        metric("Logical size", bytes(totals.logical), "doc.on.doc", .blue)
                        Divider()
                        metric("On disk", bytes(totals.disk), "externaldrive", .teal)
                        Divider()
                        metric("Indexed files", totals.files.formatted(), "doc", .purple)
                        Divider()
                        metric("Sources", sources.count.formatted(), "square.stack.3d.up", .orange)
                    }.fixedSize(horizontal: false, vertical: true).card(padding: 18)
                } else if let volume = scanner.startupVolume, volume.total > 0 {
                    startupDisk(volume)
                }
                quickScan
                if sources.isEmpty { gettingStarted } else { locations }
            }
            .padding(26).frame(maxWidth: 1220)
            .frame(maxWidth: .infinity)
        }
    }

    private func metric(_ title: String, _ value: String, _ symbol: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: symbol).foregroundStyle(color)
                Text(title).foregroundStyle(.secondary)
            }.font(.callout)
            Text(value).font(.system(size: 23, weight: .semibold, design: .rounded)).monospacedDigit()
                .minimumScaleFactor(0.7)
        }.frame(maxWidth: .infinity, alignment: .leading).lineLimit(1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityValue(value)
    }

    private func startupDisk(_ volume: AppModel.VolumeInfo) -> some View {
        let used = max(0, volume.total - volume.available)
        return HStack(spacing: 16) {
            IconBadge(systemImage: "internaldrive.fill", size: 46)
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(DisplayNames.startupDisk).font(.headline)
                    Spacer()
                    Text("\(bytes(volume.available)) available of \(bytes(volume.total))")
                        .monospacedDigit().foregroundStyle(.secondary)
                }.lineLimit(1)
                GeometryReader { bounds in
                    Capsule().fill(Color.accentColor)
                        .frame(width: bounds.size.width * min(1, CGFloat(used) / CGFloat(volume.total)))
                }.frame(height: 9).background(Capsule().fill(Color.secondary.opacity(0.15)))
                    .help("\(bytes(used)) used")
            }
        }.card(padding: 18)
    }

    private var quickScan: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text("Quick scan").font(.title3.weight(.semibold))
                Spacer()
                if scanner.isScanning || scanner.result != nil {
                    Button {
                        scanner.workspace = .scanner
                    } label: {
                        Label(scanner.isScanning ? "Scanning \(scanner.scanningName)…" : "Return to scan",
                              systemImage: "arrow.right.circle")
                    }.buttonStyle(.link).lineLimit(1)
                }
                if !scanner.recentScans.isEmpty {
                    Menu("Recent Scans") {
                        ForEach(scanner.recentScans, id: \.path) { entry in
                            Button(PathDisplay.friendly(entry.path)) { scanner.scan(path: entry.path) }
                        }
                    }.fixedSize().disabled(scanner.isScanning)
                }
            }
            HStack(spacing: 10) {
                ForEach(Array(AppModel.quickTargets.enumerated()), id: \.element.id) { i, target in
                    TargetCard(title: target.title,
                               subtitle: target.path == "/" ? "Startup disk" : (target.path as NSString).abbreviatingWithTildeInPath,
                               systemImage: target.systemImage + ".fill", tint: Theme.color([0, 4, 5][i % 3])) {
                        scanner.scan(path: target.path)
                    }
                }
                TargetCard(title: "Choose Folder…", subtitle: "Any folder or disk",
                           systemImage: "folder.badge.plus", tint: Theme.color(1)) { scanner.chooseFolder() }
            }.disabled(scanner.isScanning)
        }
    }

    private var gettingStarted: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Search your drives offline").font(.title3.weight(.semibold))
            Text("Every scan saves file names, paths, dates and sizes on this Mac. Rescan to update them.")
                .foregroundStyle(.secondary)
            HStack(spacing: 12) {
                addSource("Scan a drive or folder", "Local disks, external drives and synced folders",
                          "externaldrive", .teal) { scanner.chooseFolder() }.disabled(scanner.isScanning)
                addSource("Connect cloud storage", "Google Drive and OneDrive accounts",
                          "cloud.fill", .blue) { model.cloud() }
            }.disabled(model.busy)
            Button("Import a saved inventory…") { model.importInventory() }
                .buttonStyle(.link).disabled(model.busy)
        }
    }

    private func addSource(_ title: String, _ detail: String, _ icon: String, _ tint: Color,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                IconBadge(systemImage: icon, tint: tint, size: 36)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).fontWeight(.semibold)
                    Text(detail).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            }.card(padding: 16).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private var locations: some View {
        let usage = model.snapshot.usage
        let sorted = sources.sorted { (usage[$0.id]?.logical ?? 0) > (usage[$1.id]?.logical ?? 0) }
        return LazyVStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Saved sources").font(.title3.weight(.semibold))
                Spacer()
                Button("Compare sizes") {
                    model.logical = true
                    model.byDrive = true
                    model.show(.footprint)
                }.buttonStyle(.link)
            }.padding(.bottom, 10)
            if !model.snapshot.contained.isEmpty {
                Text("Drive sizes include their saved folders. Overview totals count each file once.")
                    .font(.caption).foregroundStyle(.secondary).padding(.bottom, 8)
            }
            ForEach(sorted) { source in
                Divider()
                location(source, usage[source.id] ?? LibrarySnapshot.Usage())
            }
        }
    }

    private func location(_ source: LibrarySource, _ usage: LibrarySnapshot.Usage) -> some View {
        HStack(spacing: 14) {
            IconBadge(systemImage: source.symbol, tint: source.tint, size: 32)
            VStack(alignment: .leading, spacing: 3) {
                Text(source.name).fontWeight(.medium)
                Text(source.location).font(.caption).foregroundStyle(.secondary)
            }.lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                Text(source.gaps > 0 ? "Partial · " + source.status : source.status)
                    .foregroundStyle(source.gaps > 0 ? .orange : source.tint)
                Text(dateText(source.scanned)).font(.caption).foregroundStyle(.secondary)
                    .help("Latest inventory update, including scans of individual folders")
            }.frame(width: 153, alignment: .leading)
            VStack(alignment: .trailing, spacing: 3) {
                Text(source.scanned == 0 ? "—" : bytes(usage.logical)).fontWeight(.medium)
                Text(SizeFormat.count(Int(usage.files), "file")).font(.caption).foregroundStyle(.secondary)
            }.frame(width: 105, alignment: .trailing).monospacedDigit().help("Logical size at last index")
            Group {
                if let path = source.onlinePath {
                    Button("Scan Now") { scanner.scan(path: path) }.disabled(scanner.isScanning)
                } else if source.isRemote {
                    Button("Refresh") { model.index([source]) }.disabled(model.busy)
                } else {
                    Color.clear.frame(height: 1)
                }
            }.frame(width: 88, alignment: .trailing)
            Button("Inventory") {
                if source.isRemote { model.logical = true }
                model.show(.files, source: source.id)
            }.help("Browse " + source.name)
        }.padding(.vertical, 12)
    }
}

private struct LibraryGroup: Identifiable {
    let id: String, title: String, parts: [LibraryPart]
    let bytes: Int64, count: Int64
    let source: LibrarySource?
    var locations: Int { Set(parts.map(\.source)).count }
}

private struct LibraryFootprint: View {
    @ObservedObject var model: LibraryModel
    private var byDrive: Bool { model.byDrive && model.selection == nil }

    private func groups(_ parts: [LibraryPart]) -> [LibraryGroup] {
        var buckets = Dictionary(grouping: parts) { byDrive ? $0.source : $0.project }
        let map = Dictionary(uniqueKeysWithValues: model.snapshot.sources.map { ($0.id, $0) })
        if byDrive {
            for s in model.snapshot.sources where buckets[s.id] == nil { buckets[s.id] = [] }
        }
        return buckets.map { id, list in
            let source = byDrive ? map[id] : nil
            return LibraryGroup(
                id: id, title: source?.name ?? id, parts: list,
                bytes: list.reduce(0) { $0 + (model.logical ? $1.logical : $1.disk) },
                count: list.reduce(0) { $0 + $1.files }, source: source)
        }.sorted { $0.bytes == $1.bytes ? $0.title < $1.title : $0.bytes > $1.bytes }
    }

    var body: some View {
        let parts = model.parts
        let groups = groups(parts)
        let total = groups.reduce(Int64(0)) { $0 + $1.bytes }
        let count = groups.reduce(Int64(0)) { $0 + $1.count }
        let cloud = parts.reduce(Int64(0)) { $0 + $1.placeholders }
        VStack(alignment: .leading, spacing: 13) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(bytes(total)).font(.system(size: 29, weight: .semibold, design: .rounded)).monospacedDigit()
                Text(model.logical ? "logical size" : "on disk").foregroundStyle(.secondary)
                Spacer()
                Picker("Measurement", selection: $model.logical) {
                    Text("On disk").tag(false)
                    Text("Logical size").tag(true)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 174)
            }
            GeometryReader { bounds in
                HStack(spacing: 0) {
                    ForEach(Array(groups.prefix(12).enumerated()), id: \.element.id) { i, group in
                        Rectangle().fill(Theme.color(i))
                            .frame(width: bounds.size.width * CGFloat(group.bytes) / CGFloat(max(1, total)))
                            .help(group.title + " · " + bytes(group.bytes))
                    }
                }
            }.frame(height: 17).background(Color.secondary.opacity(0.13)).clipShape(RoundedRectangle(cornerRadius: 5))
            Text(
                SizeFormat.count(Int(count), "file") + " · \(SizeFormat.count(Int(cloud))) cloud entries · "
                    + (model.logical ? "Includes cloud sizes and copies" : "Cloud-only contents use no local space")
            )
            .font(.callout).foregroundStyle(.secondary)
        }.card(padding: 17)
        HStack {
            if model.selection == nil {
                Picker("Group by", selection: $model.byDrive) {
                    Text("By project").tag(false)
                    Text("By source").tag(true)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 192)
            } else {
                Text("Projects").font(.headline)
            }
            Spacer()
            Text("Files").frame(width: 88, alignment: .trailing)
            Text(model.logical ? "Logical size" : "On disk").frame(width: 100, alignment: .trailing)
            Text("Share").frame(width: 64, alignment: .trailing)
        }.foregroundStyle(.secondary).padding(.horizontal, 12)
        if groups.isEmpty {
            Spacer()
            Text(model.selection?.scanned == 0 ? "This source hasn’t been indexed yet." : "No indexed folders to show.")
                .foregroundStyle(.secondary).frame(maxWidth: .infinity)
            Spacer()
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(groups.enumerated()), id: \.element.id) { i, group in
                        groupRow(group, i, total)
                    }
                }
            }
        }
    }

    private func groupRow(_ group: LibraryGroup, _ i: Int, _ total: Int64) -> some View {
        let key = (byDrive ? "s" : "p") + group.id
        let open = model.expanded.contains(key)
        return VStack(spacing: 0) {
            Divider()
            Button {
                if open { model.expanded.remove(key) } else { model.expanded.insert(key) }
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption).frame(width: 10)
                        .foregroundStyle(.secondary)
                    RoundedRectangle(cornerRadius: 3).fill(i < 12 ? Theme.color(i) : Color.secondary).frame(
                        width: 10, height: 10)
                    Text(group.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    Text(group.source?.status ?? SizeFormat.count(group.locations, "source")).font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if group.source?.scanned == 0 {
                        Text("Not indexed").foregroundStyle(.secondary)
                    } else {
                        Text(SizeFormat.count(Int(group.count))).frame(width: 88, alignment: .trailing)
                        Text(bytes(group.bytes)).fontWeight(.medium).frame(width: 100, alignment: .trailing)
                        Text(
                            total == 0
                                ? "—"
                                : (Double(group.bytes) / Double(total)).formatted(
                                    .percent.precision(.fractionLength(1)))
                        )
                        .foregroundStyle(.secondary).frame(width: 64, alignment: .trailing)
                    }
                }
                .monospacedDigit().padding(.horizontal, 12).frame(height: 40)
                .background(Color.accentColor.opacity(open ? 0.085 : 0)).contentShape(Rectangle())
            }.buttonStyle(.plain)
            if open {
                if group.parts.isEmpty, let s = group.source {
                    Button("View source") { model.show(.footprint, source: s.id) }.padding(12)
                }
                ForEach(group.parts) { part in
                    if let source = model.snapshot.sources.first(where: { $0.id == part.source }) {
                        HStack(spacing: 12) {
                            Image(systemName: source.symbol).foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(
                                    byDrive
                                        ? part.project
                                        : source.name + (source.place.isEmpty ? "" : " · " + source.place)
                                )
                                .fontWeight(.medium).lineLimit(1)
                                Text(part.section.isEmpty ? "Files at root" : part.section).font(.caption)
                                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                            Spacer()
                            VStack(alignment: .leading, spacing: 1) {
                                Label(source.status, systemImage: source.online ? "circle.fill" : "circle")
                                    .foregroundStyle(source.tint)
                                Text(dateText(source.scanned)).foregroundStyle(.secondary)
                            }.font(.caption)
                            Text(bytes(model.logical ? part.logical : part.disk)).monospacedDigit().frame(
                                width: 94, alignment: .trailing)
                            Button {
                                model.query = LibraryQuery(page: .files, source: part.source, section: part.section)
                            } label: {
                                Image(systemName: "list.bullet")
                            }.help("Browse these files")
                            Button {
                                model.sheet = .project(part)
                            } label: {
                                Image(systemName: "tag")
                            }.help("Set project")
                        }.padding(.leading, 34).padding(.trailing, 12).padding(.vertical, 7)
                    }
                }
            }
        }
    }
}

private struct LibraryFiles: View {
    @ObservedObject var model: LibraryModel
    private var evidence: Bool { model.query.page != .files }
    private var protection: Bool { model.query.page == .protection }

    var body: some View {
        let r = model.report
        if evidence {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 26) {
                    if protection {
                        stat("One labelled disk", bytes(r.exposed))
                        stat("Multiple disks", bytes(r.protected))
                        stat("Unverified or unlabelled", SizeFormat.count(Int(r.uncertain), "file"))
                    } else {
                        stat("Distinct verified data", bytes(r.unique))
                        stat("Additional copies", bytes(r.extra))
                        stat("Matching groups", SizeFormat.count(Int(r.multiple)))
                    }
                    Spacer()
                }
                Text(
                    protection
                        ? "These files have no confirmed second disk. Selecting a source includes all locations on its volume or physical disk ID. Checks reflect the last verification."
                        : "Full SHA-256 matches across the catalogue. Additional copies may be backups. Hard links count once."
                )
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.card()
        }
        HStack {
            Picker(
                "Filter",
                selection: Binding(
                    get: { model.query.kind },
                    set: { k in
                        var q = model.query
                        q.kind = k
                        q.offset = 0
                        model.query = q
                    })
            ) {
                Text(evidence ? "All results" : "Files and folders").tag(0)
                if !evidence {
                    Text("Local files").tag(1)
                    Text("Cloud only").tag(2)
                    Text("Folders").tag(3)
                    Text("Previously seen").tag(4)
                }
                if protection {
                    Text("Unchecked content").tag(5)
                    Text("One labelled disk").tag(6)
                }
            }.labelsHidden().fixedSize()
            if !evidence {
                Picker(
                    "Sort",
                    selection: Binding(
                        get: { model.query.sort },
                        set: { order in
                            var query = model.query
                            query.sort = order
                            query.offset = 0
                            model.query = query
                        })
                ) {
                    Text("On disk").tag(0)
                    Text("Logical size").tag(1)
                    Text("Path").tag(2)
                    Text("Modified").tag(3)
                    Text("Verified").tag(4)
                }.fixedSize()
                Button {
                    model.exportCSV()
                } label: {
                    Label("Export CSV", systemImage: "square.and.arrow.up")
                }
                .disabled(model.busy || model.reading || r.matches == 0)
                .help("Export all matching rows across every page")
            }
            if let folder = model.query.folder {
                Button {
                    let parent = (folder as NSString).deletingLastPathComponent
                    model.query = LibraryQuery(
                        page: .files, source: model.query.source, folder: parent.isEmpty ? nil : parent)
                } label: {
                    Label(folder, systemImage: "arrow.up.circle")
                }.lineLimit(1).truncationMode(.middle).help("Up one folder")
            } else if let section = model.query.section {
                Button {
                    model.show(.files, source: model.query.source)
                } label: {
                    Label(section.isEmpty ? "Files at root" : section, systemImage: "xmark.circle")
                }.lineLimit(1)
            }
            if !model.query.hash.isEmpty {
                Button("Show all matches") { model.show(.duplicates) }
            }
            Spacer()
            if model.reading {
                ProgressView().controlSize(.small)
            } else if !r.rows.isEmpty {
                Text(
                    "\(model.query.offset+1)–\(model.query.offset+r.rows.count)"
                        + (evidence ? "" : " of \(r.matches.formatted())")
                ).foregroundStyle(.secondary).lineLimit(1)
                    .monospacedDigit()
            }
            Button {
                model.query.offset -= LibraryQuery.limit
            } label: {
                Image(systemName: "chevron.left")
            }
            .disabled(model.query.offset == 0 || model.reading).help("Previous results")
            Button {
                model.query.offset += LibraryQuery.limit
            } label: {
                Image(systemName: "chevron.right")
            }
            .disabled(!r.more || model.reading).help("Next results")
        }
        if !evidence {
            HStack(spacing: 10) {
                Picker(
                    "Min size",
                    selection: Binding(
                        get: { model.query.minSize },
                        set: { value in
                            var q = model.query
                            q.minSize = value
                            q.offset = 0
                            model.query = q
                        })
                ) {
                    Text("Any size").tag(Int64(0))
                    Text("≥ 1 MB").tag(Int64(1_000_000))
                    Text("≥ 100 MB").tag(Int64(100_000_000))
                    Text("≥ 1 GB").tag(Int64(1_000_000_000))
                    Text("≥ 10 GB").tag(Int64(10_000_000_000))
                }.fixedSize()
                Picker(
                    "Age",
                    selection: Binding(
                        get: { model.query.minAgeDays },
                        set: { value in
                            var q = model.query
                            q.minAgeDays = value
                            q.offset = 0
                            model.query = q
                        })
                ) {
                    Text("Any age").tag(0)
                    Text("Older than 30 days").tag(30)
                    Text("Older than 1 year").tag(365)
                    Text("Older than 2 years").tag(730)
                    Text("Older than 5 years").tag(1825)
                }.fixedSize()
                TextField(
                    "Extension (e.g. raw)",
                    text: Binding(
                        get: { model.query.ext },
                        set: { value in
                            var q = model.query
                            q.ext = value
                            q.offset = 0
                            model.query = q
                        })
                )
                .textFieldStyle(.roundedBorder)
                .frame(width: 148)
                if model.query.minSize > 0 || model.query.minAgeDays > 0 || !model.query.ext.isEmpty {
                    Button("Clear filters") {
                        var q = model.query
                        q.minSize = 0
                        q.minAgeDays = 0
                        q.ext = ""
                        q.offset = 0
                        model.query = q
                    }.buttonStyle(.link)
                    Button("Save View") {
                        let parts = [
                            model.query.minSize > 0 ? "≥\(SizeFormat.bytes(model.query.minSize))" : "",
                            model.query.minAgeDays > 0 ? "\(model.query.minAgeDays)d+" : "",
                            model.query.ext.isEmpty ? "" : ".\(model.query.ext.trimmingCharacters(in: CharacterSet(charactersIn: "*.")))",
                        ].filter { !$0.isEmpty }
                        model.saveCurrentSmartFilter(name: parts.joined(separator: " "))
                    }.buttonStyle(.bordered).controlSize(.small)
                }
                Spacer()
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    Text("Views").font(.caption).foregroundStyle(.secondary)
                    ForEach(SmartFilterPreset.builtIns) { preset in
                        Button(preset.name) {
                            model.applySmartFilter(preset)
                        }.buttonStyle(.bordered).controlSize(.mini)
                    }
                    ForEach(model.smartFilters) { preset in
                        HStack(spacing: 3) {
                            Button(preset.name) { model.applySmartFilter(preset) }
                                .buttonStyle(.plain).font(.caption)
                            Button {
                                model.deleteSmartFilter(preset)
                            } label: {
                                Image(systemName: "xmark.circle.fill").font(.caption2).foregroundStyle(.secondary)
                            }.buttonStyle(.plain)
                        }
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Capsule().fill(Color.accentColor.opacity(0.12)))
                    }
                }
            }
        }
        if r.rows.isEmpty && !model.reading {
            VStack(spacing: 10) {
                Image(systemName: model.query.page.symbol).font(.largeTitle).foregroundStyle(.secondary)
                Text(emptyLabel).font(.headline)
                if evidence { Text("Verify connected sources to update the report.").foregroundStyle(.secondary) }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(r.rows) { file in
                        if let source = model.snapshot.sources.first(where: { $0.id == file.source }) {
                            fileRow(file, source)
                        }
                    }
                }
            }.id(model.query.offset)
        }
    }
    private var emptyLabel: String {
        if !model.query.text.isEmpty || model.query.kind != 0 { return "No matches for this filter" }
        if protection { return "No results in the current coverage" }
        return evidence ? "No verified duplicate groups" : "No indexed files here"
    }
    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.callout).foregroundStyle(.secondary)
            Text(value).font(.title2.weight(.semibold)).monospacedDigit()
        }
    }
    private func fileRow(_ file: LibraryFile, _ source: LibrarySource) -> some View {
        let location = source.fullPath(file.path)
        return VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                Image(systemName: file.placeholder ? "cloud" : file.folder ? "folder" : file.kind == 4 ? "link" : "doc")
                    .foregroundStyle(file.folder || file.placeholder ? Color.accentColor : .secondary).frame(width: 20)
                VStack(alignment: .leading, spacing: 3) {
                    Button {
                        model.sheet = .detail(file, source)
                    } label: {
                        Text(file.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    }.buttonStyle(.link).help("Show exact file details")
                    Text(location).foregroundStyle(.secondary).font(.caption).lineLimit(1).truncationMode(.middle)
                }.frame(maxWidth: .infinity, alignment: .leading).help(location)
                VStack(alignment: .leading, spacing: 3) {
                    Text(source.name).lineLimit(1).truncationMode(.middle)
                    Text(
                        file.fresh
                            ? source.status + (source.place.isEmpty ? "" : " · " + source.place) : "Previously seen"
                    )
                    .foregroundStyle(file.fresh ? source.tint : .orange).font(.caption).lineLimit(1)
                }.frame(width: 142, alignment: .leading)
                if evidence {
                    VStack(alignment: .leading, spacing: 3) {
                        if file.hash.isEmpty {
                            Text("Unverified")
                        } else if protection {
                            Text(file.devices == 0 ? "Unknown disk" : "1 labelled disk")
                        } else {
                            Button(SizeFormat.count(Int(file.copies), "copy", "copies")) {
                                model.query = LibraryQuery(page: .duplicates, hash: file.hash)
                            }.buttonStyle(.link)
                        }
                        Text(file.checked > 0 ? dateText(file.checked * 1000) : "No checksum").font(.caption)
                            .foregroundStyle(.secondary)
                    }.frame(width: 140, alignment: .leading)
                } else {
                    Text(
                        file.modified > 0
                            ? Date(timeIntervalSince1970: Double(file.modified)).formatted(
                                date: .abbreviated, time: .omitted) : "—"
                    )
                    .font(.callout).foregroundStyle(.secondary).frame(width: 100, alignment: .trailing)
                }
                if file.folder {
                    Button("Browse") {
                        model.query = LibraryQuery(page: .files, source: source.id, folder: file.path)
                    }.buttonStyle(.link).frame(width: 86, alignment: .trailing)
                } else {
                    Text(bytes(file.size)).monospacedDigit().frame(width: 86, alignment: .trailing)
                        .help("Logical size · " + bytes(file.disk) + " allocated")
                }
                Menu {
                    Button("Item details…") { model.sheet = .detail(file, source) }
                    Button("Copy path") { model.copy(location) }
                    Button("Reveal in Finder") { model.reveal(file, in: source) }.disabled(
                        !source.online || !file.fresh)
                    if !file.hash.isEmpty { Button("Copy SHA-256 (Base64)") { model.copy(file.hash) } }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }.fixedSize()
            }.padding(.vertical, 9).padding(.horizontal, 5)
        }
    }
}

private struct LibraryCompare: View {
    @ObservedObject var model: LibraryModel

    private var sources: [LibrarySource] { model.snapshot.sources }
    private var selectedIDs: [String] { model.query.effectiveCompareSources }

    private func toggle(_ id: String) {
        var q = model.query
        var ids = q.effectiveCompareSources
        if let idx = ids.firstIndex(of: id) {
            ids.remove(at: idx)
        } else {
            ids.append(id)
        }
        q.compareSources = ids
        q.source = ""
        q.compareSource = ""
        if ids.count < 3 && q.compareFilter == 2 { q.compareFilter = 0 }
        q.offset = 0
        model.query = q
    }

    private func setSources(_ ids: [String]) {
        var q = model.query
        q.compareSources = ids
        q.source = ""
        q.compareSource = ""
        if ids.count < 3 && q.compareFilter == 2 { q.compareFilter = 0 }
        q.offset = 0
        model.query = q
    }

    var body: some View {
        let r = model.compareReport
        let selected = selectedIDs
        let selectedSources = selected.compactMap { id in sources.first(where: { $0.id == id }) }
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Drives:").font(.callout).foregroundStyle(.secondary)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(sources) { s in
                            let active = selected.contains(s.id)
                            Button {
                                toggle(s.id)
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: active ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(active ? Color.accentColor : Color.secondary)
                                    Text(s.name).lineLimit(1)
                                }
                                .font(.callout)
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(
                                    Capsule().fill(
                                        active ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.06)))
                            }
                            .buttonStyle(.plain)
                            .help(s.location + " · " + s.status)
                        }
                    }
                }
                if sources.count >= 2 && selected.count < sources.count {
                    Button("Select all") { setSources(sources.map(\.id)) }.buttonStyle(.link)
                }
                if selected.count == 2 {
                    Button {
                        setSources([selected[1], selected[0]])
                    } label: {
                        Image(systemName: "arrow.left.arrow.right")
                    }.help("Swap drive order")
                }
                if !selected.isEmpty {
                    Button("Clear") { setSources([]) }.buttonStyle(.link)
                }
                Spacer(minLength: 4)
                Button {
                    model.exportCompareCSV()
                } label: {
                    Label("Export Diff CSV", systemImage: "square.and.arrow.up")
                }
                .disabled(model.busy || model.reading || selected.count < 2)
            }
            if selected.count < 2 {
                VStack(spacing: 10) {
                    Image(systemName: "arrow.left.arrow.right").font(.largeTitle).foregroundStyle(.secondary)
                    Text("Select 2 or more drives to compare by relative path.").font(.headline)
                    Text("Works offline. Compares SHA-256 checksums when available, or size and modified time.")
                        .foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 22) {
                        stat("Only on 1 drive", "\(SizeFormat.count(Int(r.onlyOneCount), "file")) · \(bytes(r.onlyOneBytes))")
                        if selected.count >= 3 {
                            stat("Missing from some", "\(SizeFormat.count(Int(r.missingSomeCount), "file")) · \(bytes(r.missingSomeBytes))")
                        }
                        stat("Different", "\(SizeFormat.count(Int(r.changedCount), "file")) · \(bytes(r.changedBytes))")
                        stat("Matching all", "\(SizeFormat.count(Int(r.sameCount), "file")) · \(bytes(r.sameBytes))")
                        Spacer()
                    }
                    if !selectedSources.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 14) {
                                ForEach(selectedSources) { s in
                                    let missing = r.missingBySource[s.id] ?? 0
                                    let unique = r.uniqueBySource[s.id] ?? 0
                                    Text("\(s.name): \(missing) missing · \(unique) unique")
                                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                                }
                            }
                        }
                    }
                }.card()
                HStack {
                    Picker(
                        "Show",
                        selection: Binding(
                            get: { model.query.compareFilter },
                            set: { value in
                                var q = model.query
                                q.compareFilter = value
                                q.offset = 0
                                model.query = q
                            })
                    ) {
                        Text("All differences").tag(0)
                        Text("Only on 1 drive").tag(1)
                        if selected.count >= 3 {
                            Text("Missing from some").tag(2)
                        }
                        Text("Different").tag(3)
                        Text("Matching all").tag(4)
                    }.labelsHidden().fixedSize()
                    Spacer()
                    if model.reading {
                        ProgressView().controlSize(.small)
                    } else if !r.rows.isEmpty {
                        Text("\(model.query.offset + 1)–\(model.query.offset + r.rows.count) of \(r.totalMatches.formatted())")
                            .foregroundStyle(.secondary).monospacedDigit()
                    }
                    Button {
                        model.query.offset = max(0, model.query.offset - LibraryQuery.limit)
                    } label: {
                        Image(systemName: "chevron.left")
                    }.disabled(model.query.offset == 0 || model.reading)
                    Button {
                        model.query.offset += LibraryQuery.limit
                    } label: {
                        Image(systemName: "chevron.right")
                    }.disabled(!r.more || model.reading)
                }
                if r.rows.isEmpty && !model.reading {
                    Text("No files match this comparison filter.")
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    GeometryReader { proxy in
                        let columnsWidth = CGFloat(selectedSources.count) * 120 + 168
                        let pathWidth = max(300, proxy.size.width - columnsWidth - 40)
                        ScrollView([.vertical, .horizontal]) {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                HStack(spacing: 12) {
                                    Text("Status").frame(width: 128, alignment: .leading)
                                    Text("Path").frame(width: pathWidth, alignment: .leading)
                                    ForEach(selectedSources) { s in
                                        Text(s.name).lineLimit(1).truncationMode(.middle)
                                            .frame(width: 108, alignment: .trailing)
                                    }
                                }
                                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                .padding(.vertical, 6).padding(.horizontal, 6)
                                ForEach(r.rows) { row in
                                    let hashConflict =
                                        row.status == .changed
                                        && Set(row.cells.map(\.hash).filter { !$0.isEmpty }).count > 1
                                    Divider()
                                    HStack(spacing: 12) {
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(row.status.label)
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(color(row.status))
                                            Text("\(row.presentCount)/\(row.totalCount) drives")
                                                .font(.caption2).foregroundStyle(.secondary)
                                        }
                                        .frame(width: 128, alignment: .leading)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(row.path).lineLimit(1).truncationMode(.middle)
                                            if row.verifiedMatch {
                                                Text("Verified SHA-256 match").font(.caption).foregroundStyle(.green)
                                            } else if hashConflict {
                                                Text("SHA-256 checksums differ").font(.caption).foregroundStyle(.red)
                                            }
                                        }
                                        .frame(width: pathWidth, alignment: .leading)
                                        .help(row.path)
                                        ForEach(Array(row.cells.enumerated()), id: \.offset) { _, cell in
                                            Text(cell.size.map(bytes) ?? "Missing")
                                                .font(.callout)
                                                .foregroundStyle(cell.size == nil ? Color.orange : Color.primary)
                                                .monospacedDigit()
                                                .frame(width: 108, alignment: .trailing)
                                        }
                                    }.padding(.vertical, 8).padding(.horizontal, 6)
                                }
                            }
                            .frame(minWidth: proxy.size.width, alignment: .leading)
                        }.id(model.query.offset)
                    }
                }
            }
        }
    }

    private func color(_ status: LibraryCompareRow.Status) -> Color {
        switch status {
        case .onlyOne: .orange
        case .missingSome: Color(red: 0.68, green: 0.45, blue: 0.0)
        case .changed: .red
        case .same: .green
        }
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.callout).foregroundStyle(.secondary)
            Text(value).font(.headline).monospacedDigit()
        }
    }
}

private final class PeersUIState: ObservableObject {
    @Published var syncPassphraseDraft = ""
    @Published var editingPassphrase = false
}

private struct LibraryPeers: View {
    @ObservedObject var model: LibraryModel
    @ObservedObject var scanner: AppModel
    @StateObject private var ui = PeersUIState()
    private let warningAmber = Color(red: 0.68, green: 0.45, blue: 0.0)

    private func isAlreadyPaired(_ ts: TailscalePeerInfo) -> Bool {
        let host = ts.host_name.lowercased()
        let dns = ts.dns_name.lowercased()
        let ip = ts.ip.lowercased()
        return model.pairedPeers.contains { p in
            let addr = p.address.lowercased()
            let name = p.name.lowercased()
            return (!dns.isEmpty && addr.contains(dns))
                || (!ip.isEmpty && addr.contains(ip))
                || (!host.isEmpty && (name == host || addr.hasPrefix(host + ":")))
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Peers & Sync").font(.title.weight(.semibold))
                        Text("Sync offline catalogues via a shared folder, or connect computers over Tailscale / LAN with mTLS.")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        model.loadPeers()
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }.disabled(model.busy)
                }

                // Phase 1: Watch Folder Auto-Sync
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label("Watch Folder Auto-Sync", systemImage: "folder.badge.gearshape").font(.headline)
                        Spacer()
                        Toggle("Enabled", isOn: $model.syncEnabled).toggleStyle(.switch).labelsHidden()
                    }
                    Text("Auto-export local drives as .disklens snapshots and auto-import newer snapshots from Syncthing, iCloud Drive, Tailscale Drive, or SMB.")
                        .font(.callout).foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        Text(model.syncFolder.isEmpty ? "No folder selected" : model.syncFolder)
                            .font(.callout.monospaced())
                            .foregroundStyle(model.syncFolder.isEmpty ? .secondary : .primary)
                            .lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button("Choose Folder…") { model.chooseSyncFolder() }.disabled(model.busy)
                        Button("Sync Now") { model.syncWatchFolder() }
                            .disabled(model.busy || model.syncFolder.isEmpty)
                    }
                    Toggle("Auto-export local sources after each scan", isOn: $model.syncAutoExport)
                        .font(.callout)
                    HStack(spacing: 8) {
                        Image(systemName: model.syncHasPassphrase ? "lock.fill" : "lock.open")
                            .foregroundStyle(model.syncHasPassphrase ? Color.green : .secondary)
                        Text(model.syncHasPassphrase
                             ? "Snapshots encrypted with Keychain passphrase"
                             : "Snapshots unencrypted (optional Keychain passphrase)")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button(model.syncHasPassphrase ? "Change…" : "Set Passphrase…") {
                            ui.editingPassphrase.toggle()
                        }.buttonStyle(.link).font(.caption)
                        if model.syncHasPassphrase {
                            Button("Clear") { model.clearSyncPassphrase() }
                                .buttonStyle(.link).font(.caption)
                        }
                    }
                    if ui.editingPassphrase {
                        HStack(spacing: 8) {
                            SecureField("Passphrase stored in macOS Keychain", text: $ui.syncPassphraseDraft)
                                .textFieldStyle(.roundedBorder)
                            Button("Save") {
                                model.saveSyncPassphrase(ui.syncPassphraseDraft)
                                ui.syncPassphraseDraft = ""
                                ui.editingPassphrase = false
                            }.disabled(ui.syncPassphraseDraft.isEmpty)
                            Button("Cancel") {
                                ui.syncPassphraseDraft = ""
                                ui.editingPassphrase = false
                            }
                        }
                    }
                    if !model.syncMessage.isEmpty {
                        Text(model.syncMessage).font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(model.syncWarnings, id: \.self) { warning in
                        HStack(alignment: .center, spacing: 8) {
                            Label(warning, systemImage: "exclamationmark.triangle")
                                .font(.caption).foregroundStyle(warningAmber)
                            let matches = model.collidingSources(for: warning)
                            if let first = matches.first {
                                Spacer()
                                Button("Set Disk ID…") {
                                    model.sheet = .source(first, false)
                                }.buttonStyle(.bordered).controlSize(.mini)
                            }
                        }
                    }
                }.card(padding: 18)

                // Phases 2 & 3: Tailnet discovery & paired computers
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label("Tailnet & Paired Computers", systemImage: "network").font(.headline)
                        Spacer()
                        Button("Pair Manually…") {
                            model.sheet = .pairPeer(address: "", name: "")
                        }.disabled(model.busy || PeerHelper.executable == nil)
                    }
                    if PeerHelper.executable == nil {
                        Label("This build does not include disklens-peer. Rebuild with Go to enable peer sync and live remote scans.",
                              systemImage: "exclamationmark.triangle")
                            .font(.callout).foregroundStyle(warningAmber)
                    }
                    if !model.peerNote.isEmpty {
                        Text(model.peerNote).font(.caption).foregroundStyle(.secondary)
                    }
                    if model.tailscale.available {
                        let remotes = model.tailscale.peers.filter { !$0.is_self }
                        if !remotes.isEmpty {
                            Text("Tailscale peers").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                            ForEach(remotes) { peer in
                                HStack(spacing: 10) {
                                    Circle().fill(peer.online ? Color.green : Color.secondary)
                                        .frame(width: 8, height: 8)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(peer.host_name.isEmpty ? peer.dns_name : peer.host_name).fontWeight(.medium)
                                        Text("\(peer.dns_name.isEmpty ? peer.ip : peer.dns_name) · \(peer.os)")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if isAlreadyPaired(peer) {
                                        Label("Paired", systemImage: "checkmark.circle.fill")
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(Color.green)
                                    } else {
                                        Button("Pair…") {
                                            model.sheet = .pairPeer(address: peer.dialAddress, name: peer.host_name)
                                        }.disabled(model.busy || !peer.online || PeerHelper.executable == nil)
                                    }
                                }.padding(.vertical, 3)
                            }
                            Divider()
                        }
                    } else if let note = model.tailscale.note, !note.isEmpty {
                        Text(note).font(.caption).foregroundStyle(.secondary)
                    }

                    if model.pairedPeers.isEmpty {
                        Text("No paired computers yet. Pair over Tailscale or LAN with a one-time code to pull snapshots or run live read-only scans.")
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        ForEach(model.pairedPeers) { peer in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 10) {
                                    Image(systemName: "desktopcomputer").foregroundStyle(Color.accentColor)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(peer.name).fontWeight(.medium)
                                        Text("\(peer.address) · \(peer.shortID)")
                                            .font(.caption.monospaced()).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button("Check Shares") { model.fetchRemoteSources(for: peer) }
                                        .disabled(model.busy)
                                    Button("Pull Snapshots") { model.pullFromPeer(peer) }
                                        .disabled(model.busy)
                                    Button("Unpair", role: .destructive) { model.unpairPeer(peer) }
                                        .disabled(model.busy)
                                }
                                if let items = model.remoteSourcesByPeer[peer.id], !items.isEmpty {
                                    VStack(alignment: .leading, spacing: 4) {
                                        ForEach(items) { item in
                                            HStack(spacing: 8) {
                                                Image(systemName: item.kind == "share" ? "externaldrive.connected.to.line.below" : "shippingbox")
                                                    .foregroundStyle(.secondary)
                                                Text(item.name).lineLimit(1)
                                                if item.kind == "share" {
                                                    Text("Live share")
                                                        .font(.caption).foregroundStyle(.secondary)
                                                } else {
                                                    let meta = [
                                                        "Snapshot",
                                                        item.size.map { SizeFormat.bytes($0) },
                                                        item.modified.map {
                                                            Date(timeIntervalSince1970: Double($0)).formatted(date: .abbreviated, time: .shortened)
                                                        },
                                                    ].compactMap { $0 }.joined(separator: " · ")
                                                    Text(meta)
                                                        .font(.caption).foregroundStyle(.secondary)
                                                }
                                                Spacer()
                                                if item.kind == "share" {
                                                    Button("Scan Live") {
                                                        scanner.scanRemote(peer: peer, share: item)
                                                    }
                                                    .buttonStyle(.borderedProminent).controlSize(.small)
                                                    .disabled(scanner.isScanning)
                                                }
                                            }.padding(.leading, 26).padding(.vertical, 2)
                                        }
                                    }
                                }
                            }
                            Divider()
                        }
                    }
                }.card(padding: 18)

                // Server: Share This Mac (Read-Only, off by default)
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label("Share This Mac (Read-Only)", systemImage: "lock.shield").font(.headline)
                        Spacer()
                        Toggle(
                            "Enable sharing",
                            isOn: Binding(
                                get: { model.peerServer.running },
                                set: { model.togglePeerServer($0) })
                        )
                        .toggleStyle(.switch).labelsHidden()
                        .disabled(PeerHelper.executable == nil)
                    }
                    Text("Off by default. Only folders you explicitly add below are exposed over mutual TLS (port 47821). Remote peers can never delete or modify files.")
                        .font(.callout).foregroundStyle(.secondary)
                    if !model.peerServer.lastError.isEmpty {
                        Text(model.peerServer.lastError).font(.caption).foregroundStyle(.red)
                    }
                    if let id = model.peerIdentity {
                        HStack {
                            Text("Fingerprint: \(String(id.fingerprint.prefix(24)))…")
                                .font(.caption.monospaced()).foregroundStyle(.secondary)
                            Button("Copy Full Fingerprint") { model.copy(id.fingerprint) }
                                .buttonStyle(.link).font(.caption)
                            Spacer()
                            Button("Generate Pairing Code") { model.generatePairCode() }
                                .disabled(model.busy || PeerHelper.executable == nil)
                        }
                    }
                    if let code = model.activePairCode {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 12) {
                                Text(code.code)
                                    .font(.title2.weight(.semibold).monospaced())
                                    .padding(.horizontal, 12).padding(.vertical, 6)
                                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.12)))
                                Text("Single-use · expires \(Date(timeIntervalSince1970: Double(code.expires_at)).formatted(date: .omitted, time: .shortened))")
                                    .font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Button("Copy") { model.copy(code.code) }.controlSize(.small)
                            }
                            if !model.peerServer.running {
                                Label("Turn on “Share This Mac (Read-Only)” above so the other computer can connect.",
                                      systemImage: "exclamationmark.triangle")
                                    .font(.caption).foregroundStyle(warningAmber)
                            }
                        }
                    }
                    Divider()
                    HStack {
                        Text("Shared folders (\(model.localShares.count))").font(.subheadline.weight(.medium))
                        Spacer()
                        Button("Add Shared Folder…") { model.addLocalShare() }
                            .disabled(model.busy || PeerHelper.executable == nil)
                    }
                    if model.localShares.isEmpty {
                        Text("No folders shared yet.").font(.caption).foregroundStyle(.secondary)
                    } else {
                        ForEach(model.localShares) { share in
                            HStack {
                                Image(systemName: "folder").foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(share.name).fontWeight(.medium)
                                    Text(share.path).font(.caption.monospaced()).foregroundStyle(.secondary)
                                        .lineLimit(1).truncationMode(.middle)
                                }
                                Spacer()
                                Button("Remove", role: .destructive) { model.removeLocalShare(share) }
                                    .buttonStyle(.link).disabled(model.busy)
                            }
                        }
                    }
                }.card(padding: 18)
            }
            .padding(26).frame(maxWidth: 1120)
            .frame(maxWidth: .infinity)
        }
        .onAppear { model.loadPeers() }
    }
}

private struct LibraryTimeline: View {
    @ObservedObject var model: LibraryModel
    var body: some View {
        let rows = model.snapshot.history.filter { model.query.source.isEmpty || model.query.source == $0.source }
        let scale = max(1, rows.map(\.disk).max() ?? 0)
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(rows) { row in
                    if let source = model.snapshot.sources.first(where: { $0.id == row.source }) {
                        let earlier = rows.first { $0.source == row.source && $0.id < row.id && $0.gaps == 0 }
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(source.name).fontWeight(.medium).lineLimit(1)
                                Text(dateText(row.scanned)).foregroundStyle(.secondary).font(.caption)
                            }.frame(width: 186, alignment: .leading)
                            GeometryReader { bounds in
                                Capsule().fill(Color.accentColor).frame(
                                    width: bounds.size.width * CGFloat(row.disk) / CGFloat(scale))
                            }.frame(height: 8).background(Capsule().fill(Color.secondary.opacity(0.12)))
                            Text(bytes(row.disk)).frame(width: 85, alignment: .trailing)
                            Text(SizeFormat.count(Int(row.files), "file")).frame(width: 120, alignment: .trailing)
                            Group {
                                if row.gaps > 0 {
                                    Text("Partial").foregroundStyle(.orange)
                                } else if let earlier {
                                    Text((row.disk > earlier.disk ? "+" : "") + bytes(row.disk - earlier.disk))
                                } else {
                                    Text("First scan")
                                }
                            }.frame(width: 90, alignment: .trailing).foregroundStyle(.secondary)
                        }.monospacedDigit().padding(.vertical, 10)
                        Divider()
                    }
                }
            }
        }.overlay { if rows.isEmpty { Text("Index a source to see its history.").foregroundStyle(.secondary) } }
    }
}

private final class LibraryDraft: ObservableObject {
    @Published var source = LibrarySource()
    @Published var project = ""
    @Published var passphrase = ""
    @Published var confirm = ""
    @Published var mode = 0
    @Published var folder = ""
    @Published var remote = ""
    @Published var pairAddress = ""
    @Published var pairCode = ""
    @Published var pairName = ""
    @Published var validation = ""
    @Published var expanded = false
    @Published var includeSharedDrives = false
    @Published var oauthClientID = ""
    @Published var oauthClientSecret = ""
    @Published var oauthTenant = ""
    @Published var s3Endpoint = ""
    @Published var s3Region = "us-east-1"
    @Published var s3Bucket = ""
    @Published var s3Prefix = ""
    @Published var s3AccessKey = ""
    @Published var s3SecretKey = ""
    @Published var s3SessionToken = ""
    @Published var s3PathStyle = false
}

private struct LibraryForm: View {
    @ObservedObject var model: LibraryModel
    @ObservedObject var scanner: AppModel
    let item: LibraryModel.Form
    @Environment(\.dismiss) private var dismiss
    @StateObject private var draft = LibraryDraft()

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            switch item {
            case .source(let s, let adding):
                Label(adding ? "Add to Library" : "Edit source", systemImage: s.symbol).font(.title2.weight(.semibold))
                Text(s.path).lineLimit(3).truncationMode(.middle).foregroundStyle(.secondary).textSelection(.enabled)
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 11) {
                    GridRow {
                        Text("Name")
                        TextField("Source name", text: $draft.source.name)
                    }
                    GridRow {
                        Text("Project")
                        TextField("Use top-level folder names", text: $draft.source.project)
                    }
                    GridRow {
                        Text("Location")
                        TextField("Shelf, case or computer", text: $draft.source.place)
                    }
                    if !s.isRemote {
                        GridRow {
                            Text("Physical disk ID")
                            TextField("Optional, e.g. ARCHIVE-01", text: $draft.source.device)
                        }
                    }
                }.textFieldStyle(.roundedBorder)
                if !s.isRemote {
                    Text(
                        "Give every volume on the same physical disk the same ID. Protection counts only distinct labelled disks. Editing the ID applies to all sources on this volume."
                    )
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else if !adding && s.managedProvider == "drive" {
                    Toggle("Include Google Shared Drives on refresh", isOn: $draft.includeSharedDrives)
                        .font(.callout)
                    Text("Uses incremental delta sync on Google Drive. Toggling Shared Drives triggers a full refresh once.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if !adding && ["drive", "onedrive", "dropbox"].contains(s.managedProvider ?? "") {
                    HStack {
                        Text("If changes look out of sync, reset the delta cursor to force a full listing.")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Full Resync") {
                            dismiss()
                            model.fullResyncCloud(s)
                        }.buttonStyle(.bordered).controlSize(.small)
                    }
                }
                if adding {
                    Text("Indexing saves paths, sizes and dates locally. No file contents are copied.").font(.callout)
                }
                HStack {
                    cancel
                    Spacer()
                    let emptyName = draft.source.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    if adding {
                        Button("Register only") {
                            dismiss()
                            model.add([draft.source], scan: false)
                        }.disabled(emptyName)
                    }
                    Button(adding ? "Add and Index" : "Save") {
                        dismiss()
                        if adding {
                            model.add([draft.source], scan: true)
                        } else {
                            if s.managedProvider == "drive" {
                                Prefs.setCloudSharedDrives(draft.includeSharedDrives, for: s.id)
                            }
                            model.update(draft.source)
                        }
                    }.keyboardShortcut(.defaultAction).disabled(emptyName)
                }
            case .project(let part):
                Text("Assign project").font(.title2.weight(.semibold))
                Text(part.section.isEmpty ? "Files at root" : part.section).foregroundStyle(.secondary)
                TextField("Project", text: $draft.project).textFieldStyle(.roundedBorder)
                Text("Use the same name to group folders across sources. Clear it to restore automatic grouping.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    cancel
                    Spacer()
                    Button("Save") {
                        dismiss()
                        model.tag(part, title: draft.project.trimmingCharacters(in: .whitespacesAndNewlines))
                    }.keyboardShortcut(.defaultAction)
                }
            case .detail(let file, let source):
                InventoryDetails(file: file, source: source, model: model)
            case .export(let s):
                Label("Export inventory", systemImage: "square.and.arrow.up").font(.title2.weight(.semibold))
                Text("Export “\(s.name)” as a portable .disklens snapshot. Leave the passphrase blank for a plain snapshot, or set one to encrypt it with AES-256-GCM.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                SecureField("Optional passphrase", text: $draft.passphrase).textFieldStyle(.roundedBorder)
                if !draft.passphrase.isEmpty {
                    SecureField("Confirm passphrase", text: $draft.confirm).textFieldStyle(.roundedBorder)
                }
                if !draft.passphrase.isEmpty && draft.passphrase != draft.confirm {
                    Text("Passphrases do not match.").font(.caption).foregroundStyle(.red)
                }
                HStack {
                    cancel
                    Spacer()
                    Button(draft.passphrase.isEmpty ? "Export…" : "Export Encrypted…") {
                        let pass = draft.passphrase.isEmpty ? nil : draft.passphrase
                        dismiss()
                        model.saveInventory(s, passphrase: pass)
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!draft.passphrase.isEmpty && draft.passphrase != draft.confirm)
                }
            case .unlock(let url):
                Label("Encrypted inventory", systemImage: "lock.fill").font(.title2.weight(.semibold))
                Text("Enter the passphrase for “\(url.lastPathComponent)” to decrypt and import it.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                SecureField("Passphrase", text: $draft.passphrase).textFieldStyle(.roundedBorder)
                HStack {
                    cancel
                    Spacer()
                    Button("Unlock & Import") {
                        let pass = draft.passphrase
                        dismiss()
                        model.importInventory(url: url, passphrase: pass)
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.passphrase.isEmpty)
                }
            case .maintenance:
                Label("Catalogue maintenance", systemImage: "wrench.and.screwdriver").font(.title2.weight(.semibold))
                if let h = model.health {
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                        GridRow {
                            Text("Database size").foregroundStyle(.secondary)
                            Text(bytes(h.dbBytes)).monospacedDigit()
                        }
                        GridRow {
                            Text("WAL journal").foregroundStyle(.secondary)
                            Text(bytes(h.walBytes)).monospacedDigit()
                        }
                        GridRow {
                            Text("Integrity").foregroundStyle(.secondary)
                            Text(h.details).foregroundStyle(h.ok ? Color.green : Color.red)
                        }
                    }
                } else {
                    Text("No catalogue statistics loaded.").foregroundStyle(.secondary)
                }
                Text("Compacting checkpoints the WAL and runs VACUUM to reclaim space after removing large sources.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Check Again") {
                        dismiss()
                        model.checkHealth()
                    }.disabled(model.busy)
                    Button("Compact (VACUUM)") {
                        dismiss()
                        model.compact()
                    }.disabled(model.busy)
                    Spacer()
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            case .pairPeer:
                Label("Pair with computer", systemImage: "link").font(.title2.weight(.semibold))
                Text("Enter the peer’s Tailscale / LAN address and the single-use pairing code shown on that computer.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                    GridRow {
                        Text("Address")
                        TextField("e.g. lenovo.tailnet.ts.net:47821", text: $draft.pairAddress)
                    }
                    GridRow {
                        Text("Label")
                        TextField("Optional display name", text: $draft.pairName)
                    }
                    GridRow {
                        Text("Pairing code")
                        TextField("XXXX-XXXX", text: $draft.pairCode).font(.body.monospaced())
                    }
                }.textFieldStyle(.roundedBorder)
                HStack {
                    cancel
                    Spacer()
                    Button("Pair") {
                        let addr = draft.pairAddress.trimmingCharacters(in: .whitespacesAndNewlines)
                        let code = draft.pairCode.trimmingCharacters(in: .whitespacesAndNewlines)
                        let name = draft.pairName.trimmingCharacters(in: .whitespacesAndNewlines)
                        dismiss()
                        model.pairPeer(address: addr, code: code, name: name)
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.pairAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              || draft.pairCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            case .cloud(let accounts):
                CloudPicker(accounts: accounts, model: model, scanner: scanner, draft: draft)
            case .oauthClient(let provider):
                let title: String = {
                    switch provider {
                    case "drive": return "Google Drive OAuth client"
                    case "onedrive": return "OneDrive OAuth client"
                    case "dropbox": return "Dropbox OAuth client"
                    default: return "OAuth client"
                    }
                }()
                let consoleURL: URL = {
                    switch provider {
                    case "drive": return URL(string: "https://console.cloud.google.com/apis/credentials")!
                    case "onedrive": return URL(string: "https://portal.azure.com/#view/Microsoft_AAD_RegisteredApps/ApplicationsListBlade")!
                    default: return URL(string: "https://www.dropbox.com/developers/apps")!
                    }
                }()
                Label(title, systemImage: "key.fill").font(.title2.weight(.semibold))
                Text(provider == "drive"
                     ? "Paste your Google Desktop OAuth client ID and secret (or import the downloaded JSON from Google Cloud Console). Saved encrypted in your vault."
                     : provider == "onedrive"
                        ? "Paste your Microsoft Entra Application (client) ID (Desktop/Mobile redirect: http://127.0.0.1:53682/). Saved encrypted in your vault."
                        : "Paste your Dropbox App key (with files.metadata.read & account_info.read scopes and redirect URI http://127.0.0.1:53682/). Saved encrypted in your vault.")
                    .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                    GridRow {
                        Text(provider == "dropbox" ? "App key" : "Client ID")
                        TextField(
                            provider == "drive" ? "xxxx.apps.googleusercontent.com" : "Application / App key",
                            text: $draft.oauthClientID)
                    }
                    GridRow {
                        Text(provider == "drive" ? "Client secret" : "Secret (optional)")
                        SecureField(provider == "drive" ? "Required for Google Desktop apps" : "Optional for PKCE public apps", text: $draft.oauthClientSecret)
                    }
                    if provider == "onedrive" {
                        GridRow {
                            Text("Tenant")
                            TextField("common", text: $draft.oauthTenant)
                        }
                    }
                }.textFieldStyle(.roundedBorder)
                if provider == "drive" {
                    Text("Note: In Google “Testing” mode, refresh tokens expire after 7 days. Publish the app (or use Internal on Google Workspace) to keep sign-ins persistent.")
                        .font(.caption).foregroundStyle(Color(red: 0.68, green: 0.45, blue: 0.0))
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 12) {
                    Link("Open console", destination: consoleURL).font(.caption)
                    if provider == "drive" {
                        Button("Import JSON instead…") {
                            dismiss()
                            model.chooseGoogleClient()
                        }.buttonStyle(.link).font(.caption)
                    }
                    if model.cloudClientStatus[provider]?.configured == true {
                        Button("Clear saved", role: .destructive) {
                            dismiss()
                            model.clearOAuthClient(provider)
                        }.buttonStyle(.link).font(.caption)
                    }
                }
                HStack {
                    cancel
                    Spacer()
                    let cid = draft.oauthClientID.trimmingCharacters(in: .whitespacesAndNewlines)
                    let csec = draft.oauthClientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
                    let tenant = draft.oauthTenant.trimmingCharacters(in: .whitespacesAndNewlines)
                    Button("Save Client") {
                        dismiss()
                        model.saveOAuthClient(provider, clientID: cid, clientSecret: csec, tenant: tenant)
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(cid.isEmpty || (provider == "drive" && csec.isEmpty))
                }
            case .connectS3:
                Label("Connect S3-compatible bucket", systemImage: "externaldrive.connected.to.line.below").font(.title2.weight(.semibold))
                Text("Read-only metadata inventory via SigV4 ListObjectsV2. Works with AWS S3, Cloudflare R2, Backblaze B2, Wasabi, and MinIO. No files are downloaded.")
                    .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 9) {
                    GridRow {
                        Text("Endpoint")
                        TextField("Blank for AWS S3, or https://<acct>.r2.cloudflarestorage.com", text: $draft.s3Endpoint)
                    }
                    GridRow {
                        Text("Region")
                        TextField("us-east-1 or auto", text: $draft.s3Region)
                    }
                    GridRow {
                        Text("Bucket")
                        TextField("my-archive", text: $draft.s3Bucket)
                    }
                    GridRow {
                        Text("Prefix")
                        TextField("Optional folder prefix", text: $draft.s3Prefix)
                    }
                    GridRow {
                        Text("Access key")
                        TextField("Read-only access key ID", text: $draft.s3AccessKey)
                    }
                    GridRow {
                        Text("Secret key")
                        SecureField("Stored encrypted in vault", text: $draft.s3SecretKey)
                    }
                    GridRow {
                        Text("Session token")
                        SecureField("Optional (STS)", text: $draft.s3SessionToken)
                    }
                }.textFieldStyle(.roundedBorder)
                Toggle("Use path-style URLs (recommended for MinIO / custom endpoints)", isOn: $draft.s3PathStyle)
                    .font(.caption)
                HStack {
                    cancel
                    Spacer()
                    let bucket = draft.s3Bucket.trimmingCharacters(in: .whitespacesAndNewlines)
                    let ak = draft.s3AccessKey.trimmingCharacters(in: .whitespacesAndNewlines)
                    let sk = draft.s3SecretKey.trimmingCharacters(in: .whitespacesAndNewlines)
                    Button("Connect Bucket") {
                        let creds = LibraryCloud.S3Credentials(
                            endpoint: draft.s3Endpoint.trimmingCharacters(in: .whitespacesAndNewlines),
                            region: draft.s3Region.trimmingCharacters(in: .whitespacesAndNewlines),
                            bucket: bucket,
                            prefix: draft.s3Prefix.trimmingCharacters(in: .whitespacesAndNewlines),
                            access_key: ak,
                            secret_key: sk,
                            session_token: draft.s3SessionToken.trimmingCharacters(in: .whitespacesAndNewlines),
                            path_style: draft.s3PathStyle)
                        dismiss()
                        model.connectS3(creds)
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(bucket.isEmpty || ak.isEmpty || sk.isEmpty)
                }
            case .verify(let sources):
                Label("Verify file contents", systemImage: "checkmark.seal").font(.title2.weight(.semibold))
                Text(
                    "Read local files on \(SizeFormat.count(sources.count,"connected source")) and compare full SHA-256 checksums. This can take hours on large drives. Cloud-only entries and links are skipped."
                )
                .fixedSize(horizontal: false, vertical: true)
                Picker("Scope", selection: $draft.mode) {
                    Text("Possible duplicates with matching sizes").tag(0)
                    Text("All unchecked files").tag(1)
                    Text("Recheck every file").tag(2)
                }.pickerStyle(.radioGroup).labelsHidden()
                Text("Use All unchecked files to resume. Changes since indexing require a rescan.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    cancel
                    Spacer()
                    Button("Verify") {
                        dismiss()
                        model.verify(sources, mode: draft.mode)
                    }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24).frame(width: 500)
        .onAppear {
            switch item {
            case .source(let s, _):
                draft.source = s
                draft.includeSharedDrives = Prefs.cloudSharedDrives(for: s.id)
            case .project(let p): draft.project = p.project
            case .cloud(let accounts): draft.remote = accounts.remotes.first?.name ?? ""
            case .pairPeer(let address, let name):
                draft.pairAddress = address
                draft.pairName = name
            case .verify, .detail, .export, .unlock, .maintenance, .oauthClient, .connectS3: break
            }
        }
    }

    private var cancel: some View { Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction) }
}

private struct InventoryDetails: View {
    let file: LibraryFile
    let source: LibrarySource
    @ObservedObject var model: LibraryModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let path = source.fullPath(file.path)
        Label(file.name, systemImage: file.folder ? "folder" : "doc.text").font(.title2.weight(.semibold)).lineLimit(3)
        Text(path).font(.callout.monospaced()).textSelection(.enabled).lineLimit(5).truncationMode(.middle)
        Divider()
        Grid(alignment: .topLeading, horizontalSpacing: 18, verticalSpacing: 9) {
            field("Source", source.name)
            field("Kind", file.type)
            field("Status", file.fresh ? source.status : "Previously seen")
            if !file.folder {
                field("Logical size", file.size.formatted() + " bytes")
            }
            field("On disk", file.disk.formatted() + " bytes")
            if file.modified > 0 {
                field(
                    "Modified",
                    Date(timeIntervalSince1970: Double(file.modified)).formatted(date: .long, time: .standard))
            }
            field("Indexed", dateText(source.scanned))
            if !file.original.isEmpty { field("Item ID", file.original) }
            if !file.hash.isEmpty {
                field("SHA-256 · Base64", file.hash)
                field("Verified", dateText(file.checked * 1000))
            }
        }
        if file.folder {
            Text("Folder sizes here describe the directory entry. Open Footprint for totals.").foregroundStyle(
                .secondary
            ).font(.caption)
        }
        HStack {
            Button("Copy path") { model.copy(path) }
            if file.folder {
                Button("Browse") {
                    dismiss()
                    model.query = LibraryQuery(page: .files, source: source.id, folder: file.path)
                }
            }
            Spacer()
            Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
        }
    }
    private func field(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled).lineLimit(3)
        }
    }
}

private struct CloudPicker: View {
    let accounts: LibraryCloud.Accounts
    @ObservedObject var model: LibraryModel
    @ObservedObject var scanner: AppModel
    @ObservedObject var draft: LibraryDraft
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Label("Add a cloud account", systemImage: "cloud.fill").font(.title2.weight(.semibold))
        Text(
            "Direct metadata-only indexing with zero embedded rclone. Bring your own free OAuth client for Google Drive, OneDrive, or Dropbox — or connect any S3-compatible bucket with read-only keys."
        )
        .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
        VStack(spacing: 9) {
            oauthService(
                "Google Drive",
                detail: "My Drive & Shared Drives · incremental delta",
                symbol: "triangle", color: .green, provider: "drive")
            oauthService(
                "OneDrive",
                detail: "Personal or work · incremental delta",
                symbol: "cloud.fill", color: .blue, provider: "onedrive")
            oauthService(
                "Dropbox",
                detail: "Metadata only · cursor delta sync",
                symbol: "shippingbox.fill", color: .indigo, provider: "dropbox")
            Button {
                dismiss()
                model.sheet = .connectS3
            } label: {
                HStack(spacing: 13) {
                    Image(systemName: "externaldrive.connected.to.line.below")
                        .font(.title2.weight(.semibold)).foregroundStyle(.orange).frame(width: 32)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("S3 / R2 / B2 / MinIO").font(.headline)
                        Text("Read-only access keys · no OAuth setup needed").font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("Connect").foregroundStyle(Color.accentColor)
                    Image(systemName: "arrow.up.right").foregroundStyle(.secondary)
                }.padding(12).background(RoundedRectangle(cornerRadius: 11).fill(Color.primary.opacity(0.045)))
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(LibraryCloud.connector == nil)
        }
        if LibraryCloud.connector == nil {
            Text("This build does not include the cloud connector. Open the packaged app to sign in.").foregroundStyle(
                Color(red: 0.68, green: 0.45, blue: 0.0)
            ).fixedSize(horizontal: false, vertical: true)
        }
        Text(
            "Consent screens show your own app name (never rclone). No files are downloaded. For Google “Testing” mode, refresh tokens expire every 7 days unless published or Internal."
        ).foregroundStyle(.secondary).font(.caption).fixedSize(horizontal: false, vertical: true)
        Divider()
        DisclosureGroup("Synced folders and existing connections", isExpanded: $draft.expanded) {
            VStack(alignment: .leading, spacing: 9) {
                if !accounts.folders.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(accounts.folders, id: \.self) { url in
                                Button(
                                    url.lastPathComponent == "com~apple~CloudDocs"
                                        ? "iCloud Drive" : url.lastPathComponent
                                ) {
                                    dismiss()
                                    scanner.scan(path: url.path)
                                }.buttonStyle(.link).disabled(scanner.isScanning)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(height: min(70, CGFloat(accounts.folders.count) * 24))
                }
                Button("Choose sync folder…") {
                    dismiss()
                    scanner.chooseFolder()
                }
                if !accounts.remotes.isEmpty {
                    Picker("Existing remote", selection: $draft.remote) {
                        ForEach(accounts.remotes) { r in Text(r.provider + " · " + r.name).tag(r.name) }
                    }
                    TextField("Optional folder within account", text: $draft.folder).textFieldStyle(.roundedBorder)
                    if !draft.validation.isEmpty { Text(draft.validation).foregroundStyle(.red) }
                    if let remote = accounts.remotes.first(where: { $0.name == draft.remote }) {
                        Button("Index existing remote") {
                            do {
                                let s = try remote.source(folder: draft.folder)
                                dismiss()
                                model.add([s], scan: true)
                            } catch { draft.validation = error.localizedDescription }
                        }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
        }
        HStack {
            Spacer()
            Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
        }
    }
    private func oauthService(_ title: String, detail: String, symbol: String, color: Color, provider: String) -> some View {
        let configured = model.cloudClientStatus[provider]?.configured == true
        let hint = model.cloudClientStatus[provider]?.hint ?? ""
        return VStack(alignment: .leading, spacing: 5) {
            Button {
                dismiss()
                if configured {
                    model.login(provider)
                } else {
                    model.sheet = .oauthClient(provider)
                }
            } label: {
                HStack(spacing: 13) {
                    Image(systemName: symbol).font(.title2.weight(.semibold)).foregroundStyle(color).frame(width: 32)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(title).font(.headline)
                            if configured {
                                Label("Client saved", systemImage: "checkmark.circle.fill")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(Color.green)
                            }
                        }
                        Text(configured && !hint.isEmpty ? "\(detail) · \(hint)" : detail)
                            .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Text(configured ? "Sign in" : "Set up").foregroundStyle(Color.accentColor)
                    Image(systemName: "arrow.up.right").foregroundStyle(.secondary)
                }.padding(12).background(RoundedRectangle(cornerRadius: 11).fill(Color.primary.opacity(0.045)))
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(LibraryCloud.connector == nil)
            if configured {
                HStack(spacing: 10) {
                    Button("Configure client…") {
                        dismiss()
                        model.sheet = .oauthClient(provider)
                    }.buttonStyle(.link)
                    Button("Clear client", role: .destructive) {
                        model.clearOAuthClient(provider)
                    }.buttonStyle(.link)
                }.font(.caption).padding(.horizontal, 6)
            }
        }
    }
}
