# DiskLens

**See what's using your disk.** DiskLens is a free, open-source disk space analyzer for macOS, in the spirit
of TreeSize and WinDirStat: a folder tree with size bars, a treemap, charts, file types, your largest files,
and how old your data is.

![DiskLens showing a treemap of the apps that come with macOS](docs/treemap.jpg)

- **Free and open source** under the MIT license. No account, no ads, no telemetry.
- **Local-first disk analyzer and offline drive catalogue.** Explore live space usage immediately and
  search saved drives offline. Cloud metadata listing is strictly opt-in for accounts you connect.
  DiskLens has no hosted service.
- **Native on Mac.** The folder tree fills in live. The same scan saves individual file records
  to a local, searchable inventory.
- **Easy to build**: one command with Apple's free Command Line Tools. No Xcode, no Apple developer account,
  no Gatekeeper warnings.

Requires macOS 14 (Sonoma) or later, on Apple silicon or Intel.

For Windows and Linux, see the [desktop preview and build instructions](Portable/README.md).

## Find files across drives

On a fresh install, DiskLens opens straight into **Scanner** so you can drop a folder and explore
it immediately. Once you have saved sources, it opens on **Library → Overview** (change **On launch**
in Settings to pick **Library**, **Scanner**, or **Automatic**). Search your saved files at the top
or select **Inventory** in the sidebar. You can browse a saved drive even when it’s disconnected.

Choose **Scan Drive or Folder**, use a **Quick scan** target or drop a folder on the window.
DiskLens automatically saves its inventory when the scan finishes. **View Inventory** opens
the exact files from that location. **Rescan** updates the same source. Scanning a folder
inside a saved drive only updates that folder. Switch between **Library** and **Scanner**
at the top left while you work.

1. After scanning, use **Edit source** to give the drive a recognizable name, its physical location
   and a physical disk ID such as `ARCHIVE-01`. Use that ID for every partition on the same device.
2. Open **Footprint** and switch between projects and sources. Compare allocated space with
   logical sizes. Expand a group to assign a shared project name across folders.
3. Choose **Add Cloud** to connect **Google Drive**, **OneDrive**, **Dropbox** (with your own free
   OAuth client — zero embedded rclone), or any **S3-compatible** bucket (**AWS S3**, **Cloudflare
   R2**, **Backblaze B2**, **Wasabi**, **MinIO**) using read-only keys (see the
   [OAuth & S3 setup guide](docs/oauth-setup.md)). Synced folders and optional external `rclone` CLI
   remotes remain supported under *Synced folders and existing connections*.
4. Open **Inventory** to search offline with filters (**Min size**, **Age**, **Extension** including
   `*.raw`, and **Verified** sort order), click a filename for exact bytes, or **Export CSV** to save
   every matching row (overwriting cleanly when confirmed).
5. Open **Compare** to check **2 or more drives** side by side by relative path—even offline. Toggle
   drive chips, inspect per-drive missing/unique counts, filter by **Only on 1 drive**, **Missing from
   some**, **Different**, or **Matching all**, and export a matrix **Diff CSV**.
6. Run **Verify** on connected sources (choose **Possible duplicates with matching sizes** for fast
   head/middle/tail sampling before full SHA-256 on large files, **All unchecked files**, or **Recheck
   every file**). **Duplicates** shows matching contents, and **Protection** highlights files without
   a confirmed second disk.
7. Open **Peers** to sync across multiple computers:
   - **Watch Folder Auto-Sync:** pick a folder synced by Syncthing, iCloud Drive, Tailscale Drive, or SMB
     to auto-export local `.disklens` snapshots and auto-import newer snapshots from other machines.
   - **Tailnet & Paired Computers:** auto-discovers Tailscale peers via `tailscale status --json` (or
     pair manually over LAN/WireGuard) using a single-use code that pins mutual TLS 1.3 fingerprints.
     Pull `.disklens` snapshots straight into Library or click **Scan Live** to stream a read-only
     remote scan into the native Scanner UI (Treemap, Chart, Details, File Types, Top Files, Ages).
   - **Share This Mac (Read-Only):** off by default; only explicitly added folders are exposed, and
     remote peers can never delete or modify files.
8. Use **More → Catalogue maintenance…** to inspect database and WAL sizes, check SQLite and FTS5
   search-index integrity, and compact with **VACUUM**.

See the [Library guide](Library/README.md) for account setup, coverage limits, encrypted `.disklens`
inventory exchange between computers, and the meaning of each total, or [docs/TODO.md](docs/TODO.md)
for pending Windows, Linux, and Go verification items.

![Library Overview showing saved drives, cloud accounts, and combined totals](docs/library-overview.jpg)

![Multi-drive Compare showing 3 drives side by side with missing and differing files](docs/library-compare.jpg)

![Peers and Sync showing Watch Folder Auto-Sync, Tailscale discovery, and live remote shares](docs/library-peers.jpg)

## Install

Packaged builds include the cloud connector. For a new build from source, either install
[Go 1.26 or newer](https://go.dev/dl/) or pass a checksum-verified prebuilt helper via
`DISKLENS_CLOUD_HELPER`. Without Go or a prebuilt connector, local scanning, offline inventory,
and existing remotes still work. See [building the cloud connector](Cloud/README.md).

1. Install Apple's free Command Line Tools, if you haven't already:

   ```bash
   xcode-select --install
   ```

2. Download DiskLens, build it and put it in Applications:

   ```bash
   git clone https://github.com/akashsingh73/DiskLens.git
   cd DiskLens
   bash build.sh --install --open
   ```

That builds `DiskLens.app`, copies it to `/Applications` and opens it. Without `--install` the app stays in `build/`.
To update later, run `git pull` and then `bash build.sh --install --open` again.

Prefer Xcode? Open `DiskLens.xcodeproj` and press ⌘R. It's set to "Sign to Run Locally" with App Sandbox off,
so no team or account is needed.

### Give it Full Disk Access

macOS hides Mail, Messages, Safari and other protected folders from every app until you allow it, so without
this, totals come out low. Open System Settings ▸ Privacy & Security ▸ Full Disk Access, add DiskLens, then quit
and reopen it. DiskLens shows a notice while access is off, and lists any folders it couldn't read.

### Optional: keep Full Disk Access when you rebuild

macOS remembers Full Disk Access by the app's signature. By default `build.sh` uses an ad-hoc signature, which
is different for every build, so after rebuilding you have to remove DiskLens from the Full Disk Access list
(minus button) and add it again (plus button).

To avoid that, create a free code-signing certificate once. It stays on your Mac and needs no Apple account:

1. Open Keychain Access (search for it with Spotlight), then choose Keychain Access ▸ Certificate Assistant ▸ Create a Certificate…
2. Name: `DiskLens Local`. Identity Type: Self Signed Root. Certificate Type: Code Signing. Click Create, then Done.
3. Run `bash build.sh --install --open`. The first time, macOS asks whether `codesign` may use the key: enter your password and click Always Allow.
4. Give DiskLens Full Disk Access one last time.

From then on `build.sh` signs every build with that certificate (it says which signature it used), and access
carries over. To use a certificate with another name, set `DISKLENS_SIGN_IDENTITY`. Builds from Xcode keep the
ad-hoc signature, so use `build.sh` for the copy you keep in Applications.

## Features

- **Live results**: the folder tree, treemap and charts appear as soon as the scanned folder itself is listed, even
  when it holds thousands of folders or is on a slow exFAT drive, and fill in as each folder is read. The summary
  card shows how far the scan has got (as a percentage when there is an earlier scan of the same folder, or for a
  whole disk) and which folders it is still reading, with Stop.
- **Cloud folders** (iCloud Drive, Google Drive, Dropbox, OneDrive): folders you haven't opened yet are only in the
  cloud, and listing them means fetching from the internet, which can take minutes. DiskLens never waits for
  them during the scan: it reads everything on your Mac first, then fetches those folders in the background with
  their own progress bar, filling them in as they arrive. Settings ▸ Scanning can skip them instead ("Read Now"
  in the summary card fetches them later).
- **Summary card**: the scan's total, how much of the disk it takes (and how much of the free space is purgeable,
  space macOS frees up on its own), and file and folder counts.
- **Folder tree** with a size bar on every row (scaled to the whole scan, or to the parent folder), bold for big
  folders, a `[Files]` entry for each folder's loose files, and an option to hide small items.
- **Size modes**: a switch right above the tree shows On Disk (space really used), Size, file count, or % of
  parent, with a unit menu beside it (auto, B, KB, MB, GB, TB); decimal (like Finder) or binary units in Settings.
  Numbers are written your region's way (1,234.5 in the US, 1.234,5 in Germany).
- **Layout**: the folder tree takes about a quarter of the window and the views the rest. Drag the divider to
  change it; DiskLens remembers where you leave it, and resizing the window widens the views, not the tree.
- **Details**: a sortable list with columns you can hide (right-click the header): On Disk, % of Parent, Size,
  Files, Folders, Modified, Kind.
- **Treemap**: each top-level folder has its own colour and a labelled title strip; deeper folders get lighter
  shades. Adjustable level of detail.
- **Chart**: a donut (or bars) of a folder's subfolders, with the total in the middle.
- **File Types** by group and extension, **Top Files** (the 100 largest by default, each with the app or folder it
  lives in), **Ages** (by modification date, including how much hasn't changed in a year) and **History** (a point
  per scan, so you can watch a folder grow).
- **What changed since the last scan**: scan a folder again and History lists the folders that grew, shrank,
  appeared, disappeared or were renamed, biggest change first. Details gets a Change column, and the summary card
  shows how much the whole folder changed. DiskLens compares the largest folders in the top four levels; a folder
  scanned before as part of a bigger scan is compared with that.
- **Suggestions**: well-known places in the scan that often hold space you can get back, largest first: Xcode's
  DerivedData, Archives, Device Support (for iPhones, Apple Watches and other devices) and simulators, Simulator's
  caches, your Caches (and Homebrew's), what npm, Gradle, Maven and Cargo downloaded, other command-line tools'
  caches (`~/.cache`), every project's `node_modules` (grouped, with a count), iPhone and iPad backups, Docker's
  data, macOS installers in Applications, and the Trash: yours, or, for a scan of a drive in `/Volumes`, the drive's
  own (`.Trashes`), where what was moved to the Trash from that drive stays, taking its space, until it's emptied.
  Each says why it's usually safe to remove, with buttons to reveal it in Finder, show it in DiskLens, or move it to
  the Trash. Groups of places (every `node_modules`, Device Support, installers) also have **Move All to Trash…**,
  one question for all of them; a Trash has **Empty Trash…**, which deletes what's in it at once. For Caches, what's
  inside goes to the Trash (macOS keeps the folder itself). `node_modules` folders inside apps, editor extensions,
  `Library` folders and other tools' folders are left out.
- **Search** (⌘F): find folders and files by name anywhere in the scan, largest first, with where each one is.
  Folders and Top Files show up as you type; other files turn up as DiskLens reads the scanned folders again in the
  background (a scan keeps only folder totals, not every file). Choose a result to go there.
- **Recent Scans** on Overview and in the Scanner sidebar before a scan.
- **Clean up safely**: right-click anything to reveal it in Finder, open it, Quick Look it, copy its path, move it
  to the Trash (⌘⌫), or delete it immediately, without the Trash (⌥⌘⌫), in the folder tree, Details, the treemap and
  Top Files. Select several in the folder tree, Details or Top Files (⌘-click or ⇧-click) to do it to all of them at
  once. DiskLens always asks first and says how much space that frees; Return never deletes (the Delete button has
  to be clicked). **Edit ▸ Undo (⌘Z)** puts what went to the Trash back where it was. If DiskLens can't verify
  that the item in the Trash is the one it moved, it leaves the item there and tells you why.
  A drive in `/Volumes` keeps its own Trash on the drive, so what goes there still takes the drive's space until
  the Trash is emptied: for something on a drive, the question says so and offers Delete Immediately instead.
  When the scan holds the Trash (a whole drive, or your home folder), what goes there moves into it in the scan,
  as on the disk: totals stay the same, and the Trash in Suggestions grows, ready to empty.
  DiskLens refuses system folders, your home folder and the folders macOS keeps in it (Documents, Library and the
  rest), the folders holding all of iCloud Drive or a cloud storage account, and anything macOS won't let go (locked,
  or with a "deny delete" rule like `~/Library/Caches`), saying why before it asks. For something in iCloud Drive,
  Google Drive, Dropbox or OneDrive, it warns that removing it takes it off your other devices too. Every view
  updates without a rescan; a folder that could only partly be deleted (something in it is locked) is read again,
  so the scan shows what's left.

![The Chart view: a donut of a folder's largest items with a legend](docs/chart.jpg)

## Getting around

| To | Do this |
| --- | --- |
| Switch views | ⇧⌘L for Library, ⇧⌘S for Scanner. ⌘F searches the active view. |
| Refresh Library | ⌘R checks connections and reloads saved data. Use **Scan Now** or **Refresh Cloud** to list a source again. |
| Scan | ⌘O to choose a folder (or drop one onto the window), ⇧⌘H for your home folder, ⌘R to rescan, ⌘. to stop |
| Scan several things at once | ⌘N (or right-click DiskLens in the Dock ▸ New Window) for a new window: each window has its own scan, view and Back / Forward, and a slow or stopped scan in one never holds up another |
| Another DiskLens | ⌥⌘N, File ▸ New Instance, or the Dock menu ▸ New Instance: a separate copy of the app, like a second VS Code, with windows and memory of its own |
| Hidden files | ⇧⌘. or View ▸ Show Hidden Files (as in Finder). Shown, they're dimmed; hidden, they're left out of the tree, Details and treemap, but always counted in folder sizes |
| Open a folder | Double-click it (or select it and press Return) in Details or the Treemap, or click it in the tree or the chart legend |
| Go back up | Click any folder in the path bar above the views, or press ⌘↑ |
| Back / Forward | The arrow buttons at the top left, ⌘[ and ⌘], or the side buttons on your mouse |
| Jump to the top of the scan | ⇧⌘↑ |
| Find a folder or file by name | ⌘F (or click Search at the top right), type part of the name, then ↑↓ and Return to go there |
| Switch views | ⌘1 Details, ⌘2 Treemap, ⌘3 Chart, ⌘4 File Types, ⌘5 Top Files, ⌘6 Ages, ⌘7 History, ⌘8 Suggestions |
| Preview a file | Select it in Details and press Space |
| Select several items | ⌘-click or ⇧-click in the folder tree, Details or Top Files |
| Move to the Trash | Right-click ▸ Move to Trash… (in the tree, Details, the treemap or Top Files), or select it in the tree, Details or Top Files and press ⌘⌫; DiskLens asks first |
| Delete without the Trash | Right-click ▸ Delete Immediately…, or ⌥⌘⌫; DiskLens asks first, and it can't be undone |
| Put back what went to the Trash | Edit ▸ Undo (⌘Z): the last move to the Trash first, then the ones before it |
| Show sizes, file counts or % of parent | The On Disk / Size / Files / % switch above the folder tree, with the unit menu beside it |
| Make the tree wider or narrower | Drag the divider between the tree and the views |
| Change bar colours, unit system, treemap detail | DiskLens ▸ Settings (⌘,) |

## How sizes are counted

- Files that are only in the cloud take no space on your Mac, so they count as 0 On Disk; Size mode shows their full
  size.
- **On Disk** uses the blocks a file really occupies, so iCloud files that aren't downloaded, sparse files (such as
  Docker's disk image) and compressed files count honestly. It matches `du`.
- Hard-linked files are counted once, through the first link the scan comes to. In Details, the other links show
  0 on disk and the kind "Hard link (counted elsewhere)", so a folder's rows always add up to its total.
  Moving a link to the Trash frees no space while another link to the file stays in the scan, so the totals stay
  the same and that other link is counted from then on.
- On exFAT and FAT drives (the formats often used to share a drive with Windows), every folder also takes space of
  its own, up to 128 KB each on a big drive. That space is part of the folder's total, so totals still match `du`,
  but it isn't a row in Details.
- A scan never leaves the disk it started on and never follows symbolic links.
- Scanning the startup disk scans its data volume (`/System/Volumes/Data`), which holds everything you can change.
  The read-only macOS system volume is not included.
- Free space is counted as Finder counts it, including purgeable space: what macOS frees up on its own when space
  runs low (local Time Machine snapshots, iCloud files it can download again, caches). The bar in the summary card
  shows that part apart.
- Totals can still differ from System Settings, which also counts local Time Machine snapshots and purgeable
  space, and from files shared between APFS clones.

## Privacy

- Local scans and Library search require no DiskLens account or network service. Cloud folder
  enumeration may contact a sync provider. Direct sign-in opens your browser using pure-Go OAuth 2.0
  + PKCE (`golang.org/x/oauth2`, zero embedded rclone) with your own OAuth client, so consent screens
  show your own app name. S3-compatible buckets use read-only SigV4 keys. Direct credentials and
  custom OAuth clients are encrypted under `~/Library/Application Support/DiskLens/Connections`
  using keys stored in Keychain. Sign out before removing the app. Optional external `rclone` CLI
  remotes use their own configuration.
- Indexing records metadata. **Verify** explicitly reads accessible local files for SHA-256 checks.
  Previewing or opening a file can also read it.
- It keeps a small scan history in `~/Library/Application Support/DiskLens`: one total per scan in `history.json`,
  and, for the last two scans of the ten folders you scanned most recently, the names and sizes of their largest
  subfolders in `snapshots.json` (at most 3 MB), so it can show what changed. Its settings are in the macOS defaults
  domain `local.disklens.app`.
- Library automatically stores the metadata of scanned files, including paths, timestamps, source labels, size history and
  optional checksums in `~/Library/Application Support/DiskLens/Library`. Use **Remove from Library**
  to forget one source. Plain `.disklens` snapshots are readable metadata; on macOS you can optionally
  encrypt exported `.disklens` snapshots with a passphrase (**AES-256-GCM**). Keep exports private.

## Uninstall

Quit DiskLens and delete `/Applications/DiskLens.app`. The commands below also remove its local
Library, history and settings. Export any inventories you want to keep first.

```bash
rm -rf ~/Library/Application\ Support/DiskLens
```

```bash
defaults delete local.disklens.app
```

You can also remove it from System Settings ▸ Privacy & Security ▸ Full Disk Access.

## Troubleshooting

- **"The Swift compiler isn't installed yet"**: run `xcode-select --install`, then build again.
- **The build stopped**: the full list of errors is in `build/compile.log`.
- **Totals look low**: turn on Full Disk Access (see above). The summary lists the folders DiskLens couldn't read.
- **Diagnostics**: DiskLens writes to the system log. Open Console, click Start streaming, and search for
  `local.disklens.app`. Crash reports are in Console ▸ Crash Reports.

## Contributing

Issues and pull requests are welcome. Before sending a change, run the tests:

```bash
bash test.sh
```

The script compiles both the app and the tests in Swift 6 language mode with warnings treated as errors.
It scans a temporary folder tree with hard links, symbolic links, a sparse file, unreadable folders and an old file,
then compares the results with `du`. It checks deletion safeguards, confirmation messages and scan totals after
Trash, Undo and partial deletion. It also tests Undo when another item takes the same name in the Trash, and
uses local folders to check deferred cloud reads after moves and deletions. For Library, it covers schema
`v1 → v2` migration, materialized hard-link ownership, partial-hash Verify pre-filtering, multi-drive Compare
and matrix CSV export, Inventory filters, AES-256-GCM encrypted `.disklens` round-trips, atomic overwrites,
and SQLite/FTS5 integrity checks.

The drive tests use small exFAT disk images to check scanning, the drive's own Trash, Undo and immediate deletion.
They skip if `hdiutil` can't create or mount the images. To compare other folders with `du`, run
`bash test.sh /Applications` or supply your own paths. Only the Command Line Tools are needed.

A few rules keep DiskLens stable; please keep to them:

- **No SwiftUI toolbar.** An early version crashed with "too many Update Constraints in Window passes", a layout
  loop between SwiftUI's toolbar and the window. The controls sit in an ordinary bar inside the window, the folder
  tree applies its changes just after SwiftUI's update instead of during it, and no view measures itself and
  writes the size back into its own state.
- **No SwiftUI macros** (`@State`, `@Observable`): the Command Line Tools don't include the plugin they need.
  View state lives in small `ObservableObject` classes instead.
- **Threads**: the scan runs on background threads; everything on screen is updated on the main thread only.
  Once the tree is on screen it belongs to the main thread: scan workers read folders into trees of their own
  ("pieces", see `ScanEngine.stream`) and the main thread fills them in with `ScanResult.fillIn`.
- **Speed**: a scan reads the folder itself first and shows it; then a few workers share a queue of the folders in
  it, listing each of those first and queueing the folders inside them behind the rest (`listFirst`), so the tree
  appears in a moment even when the top holds thousands of folders. A busy worker hands subfolders to idle ones
  (`WorkQueue`), so lopsided folders don't leave workers idle. Folders are read in one pass (`fts`), never file by
  file: on exFAT, looking a file up by name searches the whole folder. There are at most six (`ScanEngine.readers`):
  reading folders is almost all work inside macOS's file system, where more threads only wait on each other. Scans in
  different windows take turns at the same disk's readers (`DiskReaders`); a stopped scan gives its readers back at
  once, even while its threads are still stuck on a busy disk. Sorting table rows goes through `FastSort`, not
  `sorted(using:)`. Measure before and after any change to the scanner.
- **Never wait on the disk where it can freeze things**: the main thread never reads the disk, and nothing that does
  runs on Swift's shared `async` threads or in `concurrentPerform`. Scans, Details, Search, free space, snapshots,
  app icons, disk names and the Full Disk Access check read on threads of their own (`DiskThreads`), so a drive that
  is busy, waking up or not answering slows only what reads it. Stop lets go of a scan (or of reading cloud folders)
  at once rather than waiting for its threads, and a scan that hasn't read anything for a few seconds says what it is
  waiting for. DiskLens raises its open-file limit at launch (`OpenFileLimit`), so many windows at once never run out
  and miscount folders.
- **Several copies of DiskLens at once** (`open -n`): the scan history and snapshots are changed under a file lock
  (`FileLock`), so copies saving at the same moment keep each other's scans, and each copy shows the others'.
- **Never wait on the cloud during a scan**: scan and search threads run with cloud fetching turned off
  (`CloudFiles`). The scan tracks unread folders by node and gives readers their current paths when a cloud
  read starts. Removing a branch drops its unread folders from the queue.
- **Moving several things to the Trash** (or deleting them) updates the scan in a set order (links counted
  elsewhere, then folders, then files), so a file with hard links in several of them stays counted once
  (`AppModel.remove`).
- **What goes to the Trash stays in a scan that holds the Trash**: the folder moves within the tree, with
  everything in it, into the Trash folder, and back on Undo; its files keep counting as they did, hard links
  included (`ScanResult.arrival`, `moveFolder`, `moveFile`). A Trash folder the scan doesn't have yet (a drive's
  first) is read in.
- **Undo puts things back the way a scan finds them**: what the scan doesn't have in its Trash comes back as a scan
  would find it: files go back into their folder at once, counted as a scan counts them; folders come back as
  placeholders read again in the background (`ScanResult.addFolder`, `ScanEngine.readAgain`), as folders in the
  cloud are. A file whose last link in the scan goes is forgotten by the hard-link registry, so it counts again when
  it comes back. Undo stays in the Edit menu across rescans, as in Finder: what's in the Trash can still go back.
- **One version number**: the version and build number are set in the Xcode project (`MARKETING_VERSION`,
  `CURRENT_PROJECT_VERSION`; in Xcode, the DiskLens target ▸ General ▸ Identity). `build.sh` reads them from there.
- **Big folders stay responsive**: Details and the folder tree are AppKit tables, which only make the rows on
  screen, so a folder of 63,000 files lists in about a third of a second (SwiftUI's `Table` froze the window for
  over two seconds at 50,000 rows); keep them that way. Details reads a folder's files in one pass
  (`getattrlistbulk`, like Finder) rather than looking each file up by name, which on exFAT drives searched the
  whole folder for every file (3.3 s against 0.02 s for 26,800 files); the rows appear as they are read, with
  "Reading 12,000 of 63,855 files" whenever it takes more than a moment. During a scan Details redraws twice a
  second, so a redraw does only what changed: the table shows the new rows in the cells it already has
  (`reloadData` makes every cell again), the folder rows and the files are sorted apart (`DetailRows`), so new
  folder sizes never re-sort 300,000 files, new files are sorted in on another thread, and the main thread takes
  all the rows read so far at once rather than a batch per turn (with the Mac busy, each turn waits for a
  core). Choosing another sort order sorts a big folder on another thread too; the rows keep their order until
  it is done, with "Sorting 300,000 files…" if that takes more than a moment. "Expand All
  Below" stops after a few thousand folders, and search keeps only the 500 largest matches and reads folders on
  background threads, stopping as soon as the text changes.

### Project layout

| File | What it does |
| --- | --- |
| `build.sh`, `test.sh` | Build (and install) the app, numbered as in the Xcode project; run the tests |
| `Tests/DiskLensTests.swift`, `TrashTests.swift`, `RemovalTests.swift`, `ExFATTests.swift`, `LibraryTests.swift` | The tests; Trash safeguards and Undo; Drive Trash and Delete Immediately; exFAT disk images; Library, migrations, Verify pre-filter, Compare, filters, encrypted exports and maintenance |
| `DiskLens/ScanEngine.swift`, `Scanner.swift` | The scanner: reads the folder itself, then the folders in it in parallel with `fts` |
| `DiskLens/Library*.swift`, `Library/*.sql` | Persistent drive and cloud inventories, shared SQL (schema `v2`, reports, migration), search, checksums, multi-drive Compare, encrypted snapshots and maintenance |
| `Cloud/` | Optional Go OAuth metadata connector (`login`, `list`, `delta`, `forget`) for Google Drive and OneDrive |
| `Peer/` | Standalone pure-Go mTLS 1.3 helper (`disklens-peer`) for Tailscale/LAN snapshot sync, headless NAS sharing, and live read-only remote Scanner |
| `DiskLens/PeerSync.swift` | Watch Folder Auto-Sync, `disklens-peer` client/server wrapper, and remote `ScanResult` adapter |
| `docs/TODO.md` | Pending verification and parity checklist for Windows, Linux, Go, and optional CI |
| `docs/*.jpg` | README screenshots of Treemap, Chart, Library Overview, Footprint, and multi-drive Compare |
| `DiskLens/Node.swift`, `ScanTypes.swift` | The folder tree and scan statistics |
| `DiskLens/TreeOutline.swift` | The folder tree with size bars (AppKit outline view) |
| `DiskLens/Navigation.swift` | The command bar (scan, back, forward, up, size mode, search) and the clickable path bar |
| `DiskLens/Search.swift`, `SearchView.swift` | Search (⌘F): matching and ranking names, reading folders again for files; the search field and panel |
| `DiskLens/DetailsView.swift`, `TreemapView.swift`, `ChartsView.swift`, `AnalysisViews.swift` | The views on the right |
| `DiskLens/Suggestions.swift` | The Suggestions view, and how it finds well-known reclaimable places in a scan |
| `DiskLens/Settings.swift`, `SettingsView.swift` | Preferences and the Settings window |
| `DiskLens/ContentView.swift`, `AppModel.swift`, `DiskLensApp.swift` | Window layout, tabs, summary card, start and scanning screens, navigation history, scan control, menus |
| `DiskLens/Theme.swift` | The look: colour palette, cards, chips, icons for file types |
| `DiskLens/Support.swift` | Logging, file type groups, Finder actions, moving to the Trash or deleting (what's refused, the question asked, putting back), Full Disk Access check, scan history, disk names |
| `DiskLens/FolderChanges.swift` | Folder snapshots, comparing two scans, and storing the snapshots |
| `DiskLens/AppIcon.icns`, `Tools/make-icon.swift` | The app icon, and the script that draws it (`swift Tools/make-icon.swift`) |
| `DiskLens/Info.plist` | The icon setting Xcode merges into its generated Info.plist (`build.sh` writes its own) |

## License

DiskLens is released under the [MIT License](LICENSE).
