import SwiftUI
import AppKit

enum DetailTab: String, CaseIterable, Identifiable {
    case details = "Details"
    case treemap = "Treemap"
    case chart = "Chart"
    case types = "File Types"
    case top = "Top Files"
    case ages = "Ages"
    case history = "History"
    case suggestions = "Suggestions"
    var id: String { rawValue }

    /// ⌘1 … ⌘8 in the View menu.
    var key: Character {
        switch self {
        case .details: return "1"
        case .treemap: return "2"
        case .chart: return "3"
        case .types: return "4"
        case .top: return "5"
        case .ages: return "6"
        case .history: return "7"
        case .suggestions: return "8"
        }
    }

    var symbol: String {
        switch self {
        case .details: return "list.bullet.rectangle"
        case .treemap: return "square.grid.3x3.square"
        case .chart: return "chart.pie"
        case .types: return "doc.on.doc"
        case .top: return "list.number"
        case .ages: return "clock"
        case .history: return "chart.line.uptrend.xyaxis"
        case .suggestions: return "lightbulb"
        }
    }
}

/// The main window: the command bar on top, the folder tree on the left, the views on the right.
///
/// The window deliberately has no SwiftUI toolbar and no NavigationSplitView (which always adds
/// one): version 1.0 crashed in a toolbar layout loop. The two panes sit in a plain AppKit split
/// view instead (`MainSplitView`), which has no toolbar to loop.
struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    private var prefs = DisplayPrefs()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                WorkspaceSwitcher(model: model, library: model.library)
                    .frame(width: 235)
                Divider().frame(height: 22)
                if model.workspace == .library {
                    LibraryToolbar(model: model.library, scanner: model)
                } else {
                    CommandBar(model: model, library: model.library)
                }
            }
            .frame(height: 52)
            .background(.bar)
            Divider()
            if model.workspace == .library {
                LibraryView(model: model.library, scanner: model)
            } else {
                scanner(prefs.settings)
            }
        }
        .navigationTitle(model.workspace == .scanner ? model.result?.displayName ?? "DiskLens" : "DiskLens")
        .onAppear { model.library.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: LibraryModel.didChange)) { note in
            if let other = note.object as? LibraryModel, other !== model.library,
               other.store.url == model.library.store.url { model.library.refresh() }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in
            model.library.refresh()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in
            model.library.refresh()
        }
        .modifier(ScanDropTarget(model: model))
        .alert(model.errorTitle, isPresented: $model.showingError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.errorText)
        }
        .sheet(isPresented: $model.showingUnreadable) {
            if let result = model.result {
                UnreadableFoldersSheet(result: result) { model.showingUnreadable = false }
            }
        }
        .background(WindowReader { model.attach(to: $0) })
    }

    private func scanner(_ settings: DisplaySettings) -> some View {
        MainSplitView(
            sidebar: sidebar(settings)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .modifier(ScanDropTarget(model: model))
                .environmentObject(model),
            detail: detail(settings)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .modifier(ScanDropTarget(model: model))
                .environmentObject(model)
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Sidebar

    /// The scan to show: the finished one, or the one being read once its tree has arrived.
    private var shownScan: ScanResult? {
        model.isScanning && !model.isShowingLiveScan ? nil : model.result
    }

    @ViewBuilder
    private func sidebar(_ settings: DisplaySettings) -> some View {
        let scanned = shownScan
        VStack(spacing: 0) {
            if !model.fullDiskAccess || scanned != nil {
                VStack(spacing: 10) {
                    if !model.fullDiskAccess { FullDiskAccessBanner(model: model) }
                    if let scanned {
                        SummaryCard(result: scanned, settings: settings, volume: model.volume,
                                    changes: model.changes,
                                    scanStatus: model.isShowingLiveScan ? model.status : nil,
                                    cloud: model.isReadingCloud ? model.cloud : nil,
                                    stopScan: { model.cancel() },
                                    readCloud: { model.readCloudFolders() },
                                    stopCloud: { model.stopReadingCloud() }) {
                            model.showingUnreadable = true
                        } showChanges: {
                            model.tab = .history
                        }
                    }
                }
                .padding(10)
            }
            if scanned != nil {
                SizeModeBar()
                Divider()
                TreeOutline(model: model, settings: settings)
            } else {
                RecentScansList(model: model, settings: settings)
            }
        }
    }

    // MARK: Detail

    @ViewBuilder
    private func detail(_ settings: DisplaySettings) -> some View {
        if let result = shownScan {
            let node = model.selection ?? result.root
            VStack(spacing: 0) {
                PathBar(node: node, settings: settings) { model.navigate(to: $0) }
                HStack {
                    TabBar(tab: $model.tab)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 6)
                Divider()
                Group {
                    switch model.tab {
                    case .details:
                        DetailsView(model: model, node: node, settings: settings)
                    case .treemap:
                        TreemapView(model: model, node: node, settings: settings)
                    case .chart:
                        ChartsView(model: model, node: node, settings: settings)
                    case .types:
                        FileTypesView(result: result, version: model.version, settings: settings)
                    case .top:
                        TopFilesView(model: model, result: result, settings: settings)
                    case .ages:
                        AgesView(result: result, version: model.version, settings: settings)
                    case .history:
                        HistoryView(model: model, settings: settings)
                    case .suggestions:
                        SuggestionsView(model: model, result: result, settings: settings) { folder in
                            model.navigate(to: folder)
                            model.tab = .details
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if model.isScanning {
            ScanProgressPanel(status: model.status, name: model.scanningName) { model.cancel() }
        } else {
            WelcomePanel(model: model)
        }
    }
}

// MARK: - Split view

/// Tells its owner which window it is in, once it is in one (the model of each window needs to know).
struct WindowReader: NSViewRepresentable {
    let found: @MainActor (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView { WindowReaderView(found: found) }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class WindowReaderView: NSView {
        let found: @MainActor (NSWindow) -> Void

        init(found: @escaping @MainActor (NSWindow) -> Void) {
            self.found = found
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) {
            fatalError("WindowReaderView is created in code")
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { found(window) }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// Dropping a folder anywhere on the window scans it.
struct ScanDropTarget: ViewModifier {
    @ObservedObject var model: AppModel

    func body(content: Content) -> some View {
        content.dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first, !model.isScanning else { return false }
            model.scan(path: url.path)
            return true
        }
    }
}

/// The sidebar and the views beside it, in an AppKit split view. On first launch the sidebar
/// takes about a quarter of the window; after that the divider stays where the user leaves it
/// (macOS saves it), and resizing the window widens or narrows the right side only.
///
/// The panes are hosted without size constraints from their SwiftUI content, so the split view
/// alone decides their sizes and nothing can feed a measured size back into layout.
struct MainSplitView<Sidebar: View, Detail: View>: NSViewControllerRepresentable {
    let sidebar: Sidebar
    let detail: Detail

    func makeNSViewController(context: Context) -> MainSplitController<Sidebar, Detail> {
        MainSplitController(sidebar: sidebar, detail: detail)
    }

    func updateNSViewController(_ controller: MainSplitController<Sidebar, Detail>, context: Context) {
        controller.show(sidebar: sidebar, detail: detail)
    }
}

final class MainSplitController<Sidebar: View, Detail: View>: NSSplitViewController {
    /// The share of the window the sidebar gets until the user moves the divider, and the
    /// narrowest it starts at (so its controls fit on small windows).
    static var defaultSidebarShare: CGFloat { 0.26 }
    static var defaultSidebarMinimum: CGFloat { 310 }
    static var sidebarMinimum: CGFloat { 270 }
    static var sidebarMaximum: CGFloat { 760 }
    static var detailMinimum: CGFloat { 560 }
    private static var autosaveName: String { "DiskLens.MainSplit" }

    private let sidebarHost: NSHostingController<Sidebar>
    private let detailHost: NSHostingController<Detail>
    private var placedDivider = false

    init(sidebar: Sidebar, detail: Detail) {
        sidebarHost = NSHostingController(rootView: sidebar)
        detailHost = NSHostingController(rootView: detail)
        sidebarHost.sizingOptions = []
        detailHost.sizingOptions = []
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("MainSplitController is created in code")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        splitView.isVertical = true
        splitView.dividerStyle = .thin

        let sidebarItem = NSSplitViewItem(viewController: sidebarHost)
        sidebarItem.minimumThickness = Self.sidebarMinimum
        sidebarItem.maximumThickness = Self.sidebarMaximum
        sidebarItem.canCollapse = false
        // The higher priority keeps the sidebar's width when the window is resized.
        sidebarItem.holdingPriority = NSLayoutConstraint.Priority(260)

        let detailItem = NSSplitViewItem(viewController: detailHost)
        detailItem.minimumThickness = Self.detailMinimum
        detailItem.holdingPriority = NSLayoutConstraint.Priority(250)

        addSplitViewItem(sidebarItem)
        addSplitViewItem(detailItem)
        splitView.autosaveName = Self.autosaveName
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        guard !placedDivider else { return }
        placedDivider = true
        // Only the first time: after that macOS restores where the user left the divider.
        let saved = UserDefaults.standard.object(forKey: "NSSplitView Subview Frames \(Self.autosaveName)") != nil
        guard !saved else { return }
        let width = splitView.bounds.width
        guard width > 0 else { return }
        let sidebarWidth = min(max((width * Self.defaultSidebarShare).rounded(), Self.defaultSidebarMinimum),
                               max(Self.sidebarMinimum, width - Self.detailMinimum))
        splitView.setPosition(sidebarWidth, ofDividerAt: 0)
    }

    func show(sidebar: Sidebar, detail: Detail) {
        sidebarHost.rootView = sidebar
        detailHost.rootView = detail
    }
}

// MARK: - Tabs

/// The row of views on the right: an icon and a name for each. When the pane is too narrow, only
/// the selected view keeps its name, and when even that doesn't fit, all show icons only.
struct TabBar: View {
    @Binding var tab: DetailTab

    private enum Titles { case all, selected, none }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(.all)
            row(.selected)
            row(.none)
        }
    }

    private func row(_ titles: Titles) -> some View {
        HStack(spacing: 2) {
            ForEach(DetailTab.allCases) { option in
                let showTitle = titles == .all || (titles == .selected && option == tab)
                TabButton(option: option, selected: tab == option, showTitle: showTitle) { tab = option }
            }
        }
        .fixedSize()
    }
}

private struct TabButton: View {
    let option: DetailTab
    let selected: Bool
    let showTitle: Bool
    let action: @MainActor () -> Void
    @StateObject private var hover = HoverState()

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: option.symbol)
                if showTitle { Text(option.rawValue) }
            }
            .font(.callout.weight(selected ? .semibold : .regular))
            .foregroundStyle(selected ? Color.accentColor : Color.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                Capsule().fill(selected ? Color.accentColor.opacity(0.14)
                                        : Color.primary.opacity(hover.isHovering ? 0.06 : 0))
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover.isHovering = $0 }
        .help(option.rawValue + " (⌘" + String(option.key) + ")")
        .accessibilityLabel(option.rawValue)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Sidebar pieces

/// The scan at a glance: its total, how much of the disk it is, and anything worth knowing.
struct SummaryCard: View {
    let result: ScanResult
    let settings: DisplaySettings
    let volume: AppModel.VolumeInfo?
    /// What changed since an earlier scan of the same folder, if there was one.
    let changes: FolderComparison?
    /// Set while this scan is still being read.
    let scanStatus: ScanStatus?
    /// Set while folders only in the cloud are being read after the scan.
    let cloud: CloudReadStatus?
    let stopScan: @MainActor () -> Void
    let readCloud: @MainActor () -> Void
    let stopCloud: @MainActor () -> Void
    let showUnreadable: @MainActor () -> Void
    let showChanges: @MainActor () -> Void

    var body: some View {
        let root = result.root
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                IconBadge(systemImage: isVolume ? "internaldrive.fill" : "folder.fill", size: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(result.displayName)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    subtitle
                        .font(.caption)
                        .lineLimit(1)
                }
            }

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(settings.bytes(root.allocated))
                    .font(.system(size: 26, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                Text("on disk")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if let changes {
                Button(action: showChanges) {
                    HStack(spacing: 6) {
                        ChangeLabel(change: changes.totalChange, settings: settings)
                        Text("since \(Theme.shortDate(changes.base.date))")
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").imageScale(.small).foregroundStyle(.tertiary)
                    }
                    .font(.callout)
                    .lineLimit(1)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Show which folders grew or shrank since the scan of \(changes.base.date.formatted(date: .abbreviated, time: .shortened))")
            }

            if let scanStatus {
                LiveScanStrip(status: scanStatus, rootPath: result.rootPath, stop: stopScan)
            } else if let cloud {
                CloudStrip(cloud: cloud, rootPath: result.rootPath, stop: stopCloud)
            }

            if let volume, volume.total > 0 {
                capacity(volume, scanned: root.allocated)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { chips(root) }
                VStack(alignment: .leading, spacing: 6) { chips(root) }
            }

            if hasNotes {
                Divider()
                notes
            }
        }
        .card()
    }

    @ViewBuilder
    private var subtitle: some View {
        if scanStatus != nil {
            Text("Scanning…").foregroundStyle(.secondary)
        } else if !result.isComplete {
            Text("Stopped early: totals are incomplete").foregroundStyle(.orange)
        } else {
            Text("Scanned in \(SizeFormat.decimal(result.duration, decimals: 1)) s").foregroundStyle(.secondary)
        }
    }

    private var hasNotes: Bool {
        result.unreadableFolders > 0 || result.otherVolumeFolders > 0 || result.hardLinkDuplicates > 0
            || (scanStatus == nil && cloud == nil && result.cloudOnlyFolders > 0)
    }

    @ViewBuilder
    private func chips(_ root: Node) -> some View {
        Chip(text: SizeFormat.count(root.fileCount, "file"), systemImage: "doc")
        Chip(text: SizeFormat.count(root.folderCount, "folder"), systemImage: "folder")
    }

    private func capacity(_ volume: AppModel.VolumeInfo, scanned: Int64) -> some View {
        let total = Double(volume.total)
        let used = Double(max(0, volume.total - volume.available))
        let scan = min(Double(scanned), used)
        // Space macOS frees up on its own when it runs low (local snapshots, iCloud files, caches):
        // in use, but counted as free, as Finder does.
        let purgeable = min(Double(volume.purgeable), total - used)
        let purgeableColor = Color.secondary.opacity(0.18)
        let purgeableHelp = "Purgeable: space macOS frees up on its own when it runs low (local Time Machine snapshots, iCloud files it can download again, caches). Finder counts it as free."
        var help = "This scan: \(settings.bytes(scanned)) · Rest of the disk in use: \(settings.bytes(Int64(used - scan)))"
        if volume.purgeable > 0 { help += " · Purgeable: \(settings.bytes(volume.purgeable))" }
        help += " · Free: \(settings.bytes(volume.free))"
        return VStack(alignment: .leading, spacing: 5) {
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                RangeBar(from: used / total, to: (used + purgeable) / total).fill(purgeableColor)
                RangeBar(from: 0, to: used / total).fill(Color.secondary.opacity(0.35))
                RangeBar(from: 0, to: scan / total).fill(Color.accentColor)
            }
            .clipShape(Capsule())
            .frame(height: 8)
            .help(help)
            HStack(spacing: 10) {
                LegendDot(color: .accentColor, text: "This scan")
                LegendDot(color: Color.secondary.opacity(0.5), text: "Other")
                Spacer(minLength: 4)
                Text("\(settings.bytes(volume.available)) free of \(settings.bytes(volume.total))")
                    .monospacedDigit()
                    .lineLimit(1)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            // On a line of its own: the sidebar is narrow.
            if volume.purgeable > 0 {
                LegendDot(color: purgeableColor, text: "Purgeable \(settings.bytes(volume.purgeable)), counted as free")
                    .monospacedDigit()
                    .lineLimit(1)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help(purgeableHelp)
            }
        }
    }

    private var notes: some View {
        VStack(alignment: .leading, spacing: 5) {
            if result.unreadableFolders > 0 {
                Button(action: showUnreadable) {
                    HStack(spacing: 6) {
                        Image(systemName: "lock.fill").foregroundStyle(.orange)
                        Text("\(SizeFormat.count(result.unreadableFolders, "folder")) couldn't be read")
                        Image(systemName: "chevron.right").imageScale(.small).foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Show which folders couldn't be read, and why")
            }
            if result.otherVolumeFolders > 0 {
                note(result.otherVolumeFolders == 1
                     ? "1 other disk inside was skipped"
                     : "\(SizeFormat.count(result.otherVolumeFolders)) other disks inside were skipped",
                     systemImage: "externaldrive")
            }
            if result.hardLinkDuplicates > 0 {
                note("\(SizeFormat.count(result.hardLinkDuplicates, "extra hard link")) counted once", systemImage: "link")
            }
            if scanStatus == nil && cloud == nil && result.cloudOnlyFolders > 0 {
                HStack(spacing: 6) {
                    Image(systemName: "icloud").foregroundStyle(.secondary)
                    Text("\(SizeFormat.count(result.cloudOnlyFolders, "folder")) in the cloud not read")
                        .foregroundStyle(.secondary)
                    if result.isComplete {
                        Button("Read Now", action: readCloud)
                            .buttonStyle(.link)
                            .help("Fetch these folders from the cloud and add them. They take no space on this Mac until downloaded.")
                    }
                }
            }
        }
        .font(.caption)
        .lineLimit(1)
    }

    private func note(_ text: String, systemImage: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage).foregroundStyle(.secondary)
            Text(text).foregroundStyle(.secondary)
        }
    }

    private var isVolume: Bool {
        let path = result.rootPath
        if path == "/" || path == "/System/Volumes/Data" { return true }
        let components = (path as NSString).pathComponents
        return components.count == 3 && components[1] == "Volumes"
    }
}

/// A path inside a scan, shown relative to the scanned folder ("Library › Caches").
func pathInsideScan(_ path: String, root: String) -> String {
    let prefix = root.hasSuffix("/") ? root : root + "/"
    guard path.hasPrefix(prefix) else { return PathDisplay.friendly(path) }
    return path.dropFirst(prefix.count).split(separator: "/").joined(separator: " › ")
}

/// In the summary card while a scan is still being read: how far it got, which folders it is
/// on (the slow ones stay at the top), and Stop. Redraws on its own, four times a second.
/// What a scan that isn't getting anywhere is waiting for, or nil while it is reading.
enum ScanWaitText {
    static func text(_ snapshot: ScanProgress.Snapshot, stalled: Bool) -> String? {
        if snapshot.waitingForOtherScan { return "Waiting for another window's scan of this disk…" }
        if stalled { return "Waiting for the disk to respond…" }
        return nil
    }
}

struct LiveScanStrip: View {
    @ObservedObject var status: ScanStatus
    let rootPath: String
    let stop: @MainActor () -> Void

    var body: some View {
        let snapshot = status.snapshot
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if snapshot.phase == .reading, let fraction = status.fraction {
                    ProgressView(value: fraction)
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
                Button(action: stop) {
                    Label("Stop", systemImage: "stop.fill").labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .help("Stop the scan (⌘.). What was read so far stays.")
            }
            HStack(spacing: 4) {
                Text(phaseText(snapshot))
                Spacer(minLength: 4)
                Text(elapsedText).monospacedDigit()
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            ForEach(Array(snapshot.reading.prefix(2).enumerated()), id: \.offset) { _, path in
                Label {
                    Text(pathInsideScan(path, root: rootPath))
                        .lineLimit(1)
                        .truncationMode(.middle)
                } icon: {
                    Image(systemName: "arrow.triangle.2.circlepath")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .help(PathDisplay.friendly(path))
            }
        }
    }

    private func phaseText(_ snapshot: ScanProgress.Snapshot) -> String {
        if let waiting = ScanWaitText.text(snapshot, stalled: status.stalled) { return waiting }
        switch snapshot.phase {
        case .listing: return "Listing folders…"
        case .reading:
            let files = SizeFormat.count(snapshot.files, "file")
            if let fraction = status.fraction { return "About \(Int(fraction * 100)) % · \(files)" }
            return "\(files) read"
        case .finishing: return "Saving inventory to Library…"
        }
    }

    private var elapsedText: String {
        let seconds = max(0, Int(status.elapsed))
        return String(format: "%ld:%02ld", seconds / 60, seconds % 60)
    }
}

/// In the summary card while folders only in the cloud are being read after a scan.
struct CloudStrip: View {
    @ObservedObject var cloud: CloudReadStatus
    let rootPath: String
    let stop: @MainActor () -> Void

    var body: some View {
        let status = cloud.progress
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "icloud.and.arrow.down").foregroundStyle(.tint)
                Text("Reading folders from the cloud")
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button("Stop", action: stop)
                    .buttonStyle(.link)
                    .font(.caption)
                    .help("Stop reading cloud folders. What arrived so far stays.")
            }
            ProgressView(value: Double(status.done), total: Double(max(1, status.total)))
            Text("\(SizeFormat.count(status.done)) of \(SizeFormat.count(status.total, "folder")) · they fill in as they arrive")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if let current = status.reading.first {
                Text(pathInsideScan(current, root: rootPath))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(PathDisplay.friendly(current))
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.accentColor.opacity(0.08)))
    }
}

/// The sidebar before the first scan (and while scanning): folders scanned before.
struct RecentScansList: View {
    @ObservedObject var model: AppModel
    let settings: DisplaySettings

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionTitle(title: "Recent Scans", systemImage: "clock.arrow.circlepath")
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 8)
            if model.recentScans.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tray")
                        .font(.system(size: 26))
                        .foregroundStyle(.tertiary)
                    Text("Folders you scan show up here.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 40)
                Spacer()
            } else {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(model.recentScans, id: \.path) { entry in
                            RecentScanRow(entry: entry, settings: settings) { model.scan(path: entry.path) }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .disabled(model.isScanning)
    }
}

private struct RecentScanRow: View {
    let entry: HistoryEntry
    let settings: DisplaySettings
    let action: @MainActor () -> Void
    @StateObject private var hover = HoverState()
    @ObservedObject private var names = DisplayNames.shared

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                IconBadge(systemImage: isVolume ? "internaldrive.fill" : "folder.fill", size: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack(spacing: 4) {
                        Text(settings.bytes(entry.allocated)).monospacedDigit()
                        Text("·")
                        Text(entry.date, format: .relative(presentation: .named))
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "arrow.clockwise")
                    .foregroundStyle(.secondary)
                    .opacity(hover.isHovering ? 1 : 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(hover.isHovering ? 0.06 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover.isHovering = $0 }
        .help("Scan \(PathDisplay.friendly(entry.path)) again")
    }

    private var isVolume: Bool { entry.path == "/" || entry.path == "/System/Volumes/Data" }

    private var name: String { names.name(of: entry.path) }
}

/// Shown at the top of the sidebar while DiskLens can't read protected folders.
struct FullDiskAccessBanner: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "lock.shield.fill")
                .font(.title3)
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 3) {
                Text("Full Disk Access is off")
                    .font(.callout.weight(.semibold))
                Text("Protected folders are skipped, so totals may come out low.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Button("Turn On…") { FullDiskAccess.openSettings() }
                        .controlSize(.small)
                    Button("Check Again") { model.checkFullDiskAccess() }
                        .buttonStyle(.link)
                        .font(.caption)
                }
                .padding(.top, 3)
            }
        }
        .card(padding: 10, tint: .orange)
        .help("Turn on Full Disk Access for DiskLens in System Settings ▸ Privacy & Security, then quit and reopen DiskLens.")
    }
}

// MARK: - Scanning

struct ScanProgressPanel: View {
    @ObservedObject var status: ScanStatus
    let name: String
    let stop: @MainActor () -> Void

    var body: some View {
        let snapshot = status.snapshot
        VStack(spacing: 20) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 30, weight: .medium))
                .foregroundStyle(.tint)
                .symbolEffect(.pulse)
                .frame(width: 72, height: 72)
                .background(Circle().fill(Color.accentColor.opacity(0.12)))

            VStack(spacing: 4) {
                Text("Scanning \(name)")
                    .font(.title2.weight(.semibold))
                    .lineLimit(1)
                Text(elapsedText)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            Group {
                if let fraction = status.fraction {
                    ProgressView(value: fraction)
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
            }
            .frame(maxWidth: 380)

            HStack(spacing: 12) {
                StatTile(value: SizeFormat.count(snapshot.files), label: "Files", systemImage: "doc")
                StatTile(value: SizeFormat.count(snapshot.folders), label: "Folders", systemImage: "folder")
                StatTile(value: SizeFormat.bytes(snapshot.bytes), label: "On disk", systemImage: "internaldrive")
            }
            .frame(maxWidth: 480)

            Label {
                Text(snapshot.currentPath.isEmpty ? " " : PathDisplay.friendly(snapshot.currentPath))
                    .lineLimit(1)
                    .truncationMode(.middle)
            } icon: {
                Image(systemName: "folder")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: 520)

            if let waiting = ScanWaitText.text(snapshot, stalled: status.stalled) {
                Label(waiting, systemImage: "hourglass")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Button(action: stop) {
                Label("Stop", systemImage: "stop.fill")
            }
            .controlSize(.large)
            .keyboardShortcut(.cancelAction)
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var elapsedText: String {
        let seconds = max(0, Int(status.elapsed))
        return String(format: "%ld:%02ld elapsed", seconds / 60, seconds % 60)
    }
}

/// A big number with a label, for the scan progress.
struct StatTile: View {
    let value: String
    let label: String
    let systemImage: String

    var body: some View {
        VStack(spacing: 4) {
            Text(value)
                .font(.system(.title3, design: .rounded).weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Label(label, systemImage: systemImage)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .card(padding: 12)
    }
}

// MARK: - Welcome

struct WelcomePanel: View {
    @ObservedObject var model: AppModel

    private let columns = [GridItem(.flexible(minimum: 150, maximum: 240), spacing: 12),
                           GridItem(.flexible(minimum: 150, maximum: 240), spacing: 12)]

    var body: some View {
        VStack(spacing: 26) {
            VStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 92, height: 92)
                Text("See what's using your disk")
                    .font(.title.weight(.semibold))
                Text("Choose a place to scan, or drop any folder onto this window.")
                    .foregroundStyle(.secondary)
            }

            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(Array(AppModel.quickTargets.enumerated()), id: \.element.id) { index, target in
                    TargetCard(title: target.title, subtitle: subtitle(for: target),
                               systemImage: target.systemImage + ".fill",
                               tint: Theme.color([0, 4, 5][index % 3])) {
                        model.scan(path: target.path)
                    }
                }
                TargetCard(title: "Choose Folder…", subtitle: "Any folder or disk",
                           systemImage: "folder.badge.plus", tint: Theme.color(1)) {
                    model.chooseFolder()
                }
            }
            .frame(maxWidth: 500)
            Text("Each scan updates your searchable inventory in Library automatically.")
                .font(.callout).foregroundStyle(.secondary)
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func subtitle(for target: AppModel.Target) -> String {
        if target.path == "/", let volume = model.startupVolume {
            return "\(SizeFormat.bytes(volume.available)) free of \(SizeFormat.bytes(volume.total))"
        }
        return (target.path as NSString).abbreviatingWithTildeInPath
    }
}

struct TargetCard: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let tint: Color
    let action: @MainActor () -> Void
    @StateObject private var hover = HoverState()

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                IconBadge(systemImage: systemImage, tint: tint, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.headline)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(hover.isHovering ? tint.opacity(0.7) : Color.primary.opacity(0.08), lineWidth: hover.isHovering ? 1.5 : 1))
            .shadow(color: .black.opacity(hover.isHovering ? 0.08 : 0.03), radius: hover.isHovering ? 6 : 2, y: 1)
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hover.isHovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hover.isHovering)
    }
}

// MARK: - Unreadable folders

/// Lists the folders macOS kept DiskLens out of, and why.
struct UnreadableFoldersSheet: View {
    let result: ScanResult
    let close: @MainActor () -> Void

    var body: some View {
        let samples = result.unreadableSamples.map { PathDisplay.friendly($0) }
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                IconBadge(systemImage: "lock.fill", tint: .orange, size: 32)
                Text("Folders DiskLens couldn't read")
                    .font(.title3.weight(.semibold))
            }
            Text("macOS kept DiskLens out of \(SizeFormat.count(result.unreadableFolders, "folder")), so what's inside them isn't counted. Most are app data that macOS protects (Mail, Messages, Safari, other users' folders). With Full Disk Access turned on, DiskLens can read nearly all of them; a few system folders stay closed to every app.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            List(Array(samples.enumerated()), id: \.offset) { item in
                Label {
                    Text(item.element)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                } icon: {
                    Image(systemName: "folder").foregroundStyle(.secondary)
                }
            }
            if result.unreadableFolders > samples.count {
                Text("Showing the first \(SizeFormat.count(samples.count)).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("Open Privacy Settings") { FullDiskAccess.openSettings() }
                Button("Copy List") { FileActions.copyText(samples.joined(separator: "\n")) }
                Spacer()
                Button("Done") { close() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 640, height: 480)
    }
}
