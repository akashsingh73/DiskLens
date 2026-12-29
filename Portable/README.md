# DiskLens for Linux and Windows

Windows and Linux share one Qt desktop interface. The layout, controls, eight views, colors and app
icon follow the existing macOS app. The Mac app continues to use its own Xcode project and `build.sh`.
The Linux package uses a Swift scanner with the Mac folder model in `DiskLens/Node.swift`. The standalone
Windows ZIP includes a Qt scanner so you can run it without installing Swift. Both scanners use the same
native directory readers and speak the same local protocol. The Windows development kit can build
the Swift scanner as well.

**Preview status.** Both Ubuntu builds have been tested with a virtual display. The Windows x64 desktop,
Qt scanner and Windows file reader have run on Windows Server 2025 Evaluation under x64 emulation.
The new Windows Library has been cross-compiled. The Windows Library runtime, Windows Swift build,
Windows 10/11 and live sync providers still need testing.
Test with disposable files before using cleanup.

## Run the Windows build

Extract **DiskLens-windows-x64.zip** to a local folder and open **DiskLens.exe** inside it.
Keep `disklens-scan.exe`, the DLLs and plug-in folders together with the app. This is an unsigned
x64 desktop preview. No installer, Swift toolchain or separate Qt installation is needed.

Start by scanning a small local folder. Try the treemap, file search, Stop and Rescan before
scanning a whole drive. Windows may restrict access to system files.

## Run the Linux build

Choose the archive matching `uname -m` (`x86_64` or `aarch64`). These builds target Ubuntu 24.04.
Install the Qt 6 runtime, then run the following in the folder containing your archive.

```sh
sudo apt install libqt6widgets6t64 libqt6pdf6 libqt6sql6-sqlite qt6-qpa-plugins
tar -xzf "DiskLens-linux-$(uname -m).tar.gz"
cd "DiskLens-linux-$(uname -m)"
./DiskLens
```

Keep `DiskLens`, `disklens-scan` and `disklens-cloud` together. Both work without a Swift installation.
The desktop app requires a graphical session. The command-line scanner also works on a server.

## Library

On a fresh install, DiskLens starts on **Scanner**. Once a source is saved, it starts on
**Library → Overview** (configurable in Settings). Use **Scan Drive or Folder** or a **Quick scan** target.
A completed scan saves its inventory automatically. **View Inventory** opens the saved listing.
A rescan refreshes the same source. Scanning a subfolder only updates that subtree.
Switch between **Library**
(Ctrl+Shift+L) and **Scanner** (Ctrl+Shift+S) in the top left. You can browse the saved catalogue while
a scan runs. Ctrl+F searches the active view. Double-click a saved source on Overview to open its
inventory, then choose **Scan Now** to inspect the connected drive. **Update Index** refreshes its listing.

Choose **Scan Drive or Folder** for a local folder, an entire drive or a synced Google Drive
or OneDrive folder. For direct login, choose **Add Cloud**, sign in with OneDrive (no extra setup)
or Google Drive (custom desktop client recommended) in your browser and repeat for each account.
The bundled connector adds the default drive automatically. Use a desktop with an unlocked keyring
or Windows Credential Manager. If Google blocks the retiring shared client (or returns a client/grant
error), use **Use Google desktop client** to import a desktop OAuth JSON once. Existing rclone
connections are optional.

Use **Footprint** to compare folders and **Inventory** to search across drives. Double-click a
folder to browse or a file for exact sizes and a copyable path. **Export CSV** saves every matching
row, including subsequent pages. Select an individual source to rescan or verify.
**Verify** offers the same three modes as macOS (**Possible duplicates with matching sizes**,
**All unchecked files**, and **Recheck every file**), filtering out hard links to the same inode when
checking duplicate candidates. Use the same physical disk ID for volumes on one device.
**Protection** shows unverified/unlabelled counts and treats unlabelled copies as unconfirmed.
Keep essential backups even when **Duplicates** shows matches.

**More** exports (atomically overwriting when confirmed) and imports private `.disklens` snapshots
containing paths, sizes, timestamps and any checksums. Encrypted `DISKLENS-ENC-1` snapshots exported
from macOS are detected cleanly with a message to decrypt or re-export unencrypted. See the
[Library guide](../Library/README.md) for limitations and [docs/TODO.md](../docs/TODO.md) for
pending Windows/Linux build checks and parity items (FTS5 search, multi-drive Compare, filters, and
maintenance).
In an extracted build, open the included `Library.md` file.
The SQLite database lives under the user's Qt application data directory in
`Library/catalogue.sqlite` (automatically upgraded from schema `v1` to `v2` with materialized
hard-link ownership and shared `reports.sql`). Use **Remove from Library** to forget a source. Clearing scan history
leaves Library intact. A scan writes a private staging file under Library while the scanner
reads directories. A background task publishes its metadata without walking the disk again.
Wait for **View Inventory** before disconnecting the drive. The temporary directory is removed
when the task finishes. The standalone CLI leaves the catalogue alone.
Windows packages need `Qt6Sql.dll` and `sqldrivers/qsqlite.dll`.

## Build from source

Install Go 1.26 or later to include the sign-in connector, or pass a prebuilt helper with
`DISKLENS_CLOUD_HELPER`. The packaged builds already include this component.

Run the commands below from the repository root or the extracted kit, where `Package.swift` lives.
The scripts run a desktop test using temporary files. Swift builds also run the Swift tests.
Linux tests cleanup with a private temporary home and Trash.

### Linux

Install [Swift for Linux](https://www.swift.org/install/linux/) (tested with Swift 6.2.4).
On Ubuntu 24.04, install the remaining build dependencies and run the script.

```sh
sudo apt install clang binutils cmake ninja-build qt6-base-dev qt6-pdf-dev libqt6sql6-sqlite qt6-qpa-plugins
bash Portable/build-linux.sh
".build/dist/DiskLens-linux-$(uname -m)/DiskLens"
```

The archive and extracted application directory are under `.build/dist/`.

### Windows x64

Use a local NTFS drive for the build and temporary test files. Install Visual Studio 2022 with
Desktop development with C++, MSVC v143, a Windows SDK and CMake 3.21 or newer.
Open an **x64 Developer PowerShell for VS 2022** in the folder containing `Package.swift`.

**Standalone source build.** Install [Qt 6](https://www.qt.io/download-qt-installer-oss) 6.4 or newer
with the MSVC 2022 64-bit desktop kit. Replace the example Qt directory with your own.

```powershell
.\Portable\build-windows.ps1 -QtDir 'C:\Qt\6.8.3\msvc2022_64' -UseQtScanner
.\.build\dist\DiskLens-windows-x64-qt\DiskLens.exe
```

**Swift builds.** For either of the options below, install
[Swift for Windows](https://www.swift.org/install/windows/manual/) 6.2 or newer, including its runtime.

**Windows x64 development kit.** If the extracted folder contains `Windows-x64`, it already has the
compiled UI, the Windows desktop test and Qt libraries. Build the native Swift scanner and run the
tests before launching the assembled application.

```powershell
.\Portable\build-windows.ps1 -UsePrebuiltUI
.\.build\dist\DiskLens-windows-x64-kit\DiskLens.exe
```

**Full source build with Swift.** Use the Qt MSVC desktop kit as above.

```powershell
.\Portable\build-windows.ps1 -QtDir 'C:\Qt\6.8.3\msvc2022_64'
.\.build\dist\DiskLens-windows-x64\DiskLens.exe
```

The source builds include the scanner and Qt dependencies collected by
[`windeployqt`](https://doc.qt.io/qt-6/windows-deployment.html). Keep the Visual C++ runtime installed
for MSVC builds and the Swift runtime for Swift builds. There is no installer or signing step.

For a Cloud Files regression test, run the following on a Windows system with an NTFS temporary
directory. The test creates and unregisters a temporary sync root without connecting a provider.
Pass the optional `-Smoke` path to test Read Now and file-operation safeguards as well. The test
executable needs the same scanner and Qt libraries beside it.

```powershell
.\Portable\test-windows-cloud.ps1 -Scanner .\.build\dist\DiskLens-windows-x64-qt\disklens-scan.exe
```

For a manual check, scan a small local folder, then check a directory containing a hard link,
a junction and a cloud-only folder. The hard link should count once and the junction should be
skipped. With **Settings → Scanning → Skip until Read Now**, check that a Windows Cloud Files
folder stays deferred until requested. Check Stop, Rescan and restore from the Recycle Bin on a
disposable local folder before trying a whole drive.

### Compare scanners

After a Linux Swift build, you can run both implementations on the same disposable dataset.
The comparison checks summary totals, hard links, age groups, extension totals, the complete
folder outline, live updates, cancellation, partial results, file paging, multiword search, file identities and error responses. The test uses Python 3.

```sh
cmake -S Portable/Desktop -B .build/qt-only -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build .build/qt-only --parallel 3
ctest --test-dir .build/qt-only --output-on-failure
python3 Portable/QtScanner/compare.py .build/release/disklens-scan .build/qt-only/disklens-scan
```

## Explore the results

Use **Scan** (`Ctrl+O`), drop a folder into the window or pass a directory on the command line.
Open a second window with `Ctrl+N` or a new instance with `Ctrl+Alt+N`. Scan Home with `Ctrl+Shift+H`, rescan with
`Ctrl+R` and stop with `Ctrl+.`. The left pane shows volume space, scan totals, size modes and
the expandable tree. During a scan you can follow the current path and elapsed time, expand the tree
and explore the maps. Stop keeps the partial results once the tree is visible. Partial scans are
excluded from history and removal actions are disabled. A rescan of a known folder uses the last
size to estimate progress.

Drag the divider to resize it. Select a folder, click a path segment or use
`Alt+Left`, `Alt+Right` and `Alt+Up` to navigate. Use `Ctrl+Shift+Up` to return to the scan root.

| Shortcut | View | What to try |
| --- | --- | --- |
| Ctrl+1 | Details | Sort or resize columns. Right-click a header to hide or reset columns |
| Ctrl+2 | Treemap | Double-click a nested tile to open it |
| Ctrl+3 | Chart | Switch between Pie and Bar. Click a slice or legend row to open it |
| Ctrl+4 | File Types | Click a ring segment or group to filter extensions |
| Ctrl+5 | Top Files | Double-click to locate a file in Details |
| Ctrl+6 | Ages | Check the space occupied by files last changed over a year ago |
| Ctrl+7 | History | Compare with an earlier scan of this folder or a parent folder |
| Ctrl+8 | Suggestions | Review caches, builds and downloads before taking action |

`Ctrl+F` searches the scan for folder and file names and keeps up to 500 large matches.
Enter words in any order. Matching ignores case, accents and full-width forms. Folders and Top Files
appear first while the scanner looks for other files. Use the arrow keys and Enter to open a result.
Escape closes the panel and preserves the query. Use `Ctrl+,` to change appearance, units, tree and treemap options or Top Files limits.
`Ctrl+Shift+.` toggles hidden entries without changing the scan totals.

### File actions

Right-click a file or folder to reveal it, open it or copy its path. Use Ctrl or Shift for multiple rows,
Ctrl+Shift+C to copy paths, and Ctrl+Enter to reveal an item. On Linux, reveal uses the desktop file
manager and falls back to opening the containing folder. Space previews folders, common images
and UTF-8 text. Linux packages also include paged PDF previews through Qt PDF. The Windows ZIP
can display cached Windows thumbnails. Unsupported formats still show file details.

Suggestions groups caches and developer dependencies by kind. Review individual paths or move a
group of project dependencies after confirmation. **Move Contents** preserves the cache folder.
Open the system Trash or Recycle Bin to review and empty it.

- **Delete** asks before moving the selection to the system Trash or Recycle Bin. The scan refreshes
  in the background, preserving the current view and navigation without recording another scan.
  Use the Undo button or `Ctrl+Z` to restore verified moves, most recent first.
  If the OS does not report a usable trash location or a stable identity, restore through the system
  Trash or Recycle Bin. There is no automatic fallback to permanent deletion.
- **Shift+Delete** asks for explicit confirmation before permanent removal. This cannot be undone.
  Protected locations, links, changed items and unsafe selections are refused. Large or deeply nested
  selections can exceed the preview's removal limits. Synced changes can propagate to other devices.

The UI starts the adjacent `disklens-scan` process and uses local standard input and output for queries.
There is no service to install. Recent paths, preferences, scan totals and limited snapshots are stored
in the local user's settings. Use Settings → Sizes → Clear Scan History to remove them. DiskLens keeps
up to 16 scan roots, 60 totals per root and complete sibling lists covering up to 2,000 entries in the
first four levels. History compares with the newest snapshot containing the selected folder. Changes
include renames, removed folders and the files stored directly in a folder.

### Command line

Run these from the extracted Linux directory. On Windows use `.\disklens-scan.exe` and a Windows path.

```sh
./disklens-scan --top 10 "$HOME"
./disklens-scan --json --top 25 -- ./Documents
```

To work on the scanner alone, use `swift test` and `swift run disklens-scan --json .` at the source root.
The JSON report includes root totals, largest files, types, ages and incomplete-scan counters.
`--top` accepts 0 through 2000. File paths in JSON use forward slashes on both systems.

### How to interpret the totals

- Rankings use allocated bytes. Logical size measures file lengths. Sparse files can have a much
  smaller allocation. The desktop displays decimal units. Shared blocks, compression and filesystem
  metadata can make these figures differ from free space recovered by deleting a file.
- Hard links count once per scan, in the first folder where that file is encountered.
  Details and Search mark extra links as counted elsewhere and assign them zero on-disk bytes.
  Hidden files count too. Direct files and directory storage appear separately from child folders.
- Linux counts symbolic links themselves without walking their targets. The scanner stays on the
  selected device and also checks mount IDs when the kernel supplies them.
- Windows uses wide paths and file IDs. The scanner recognizes Windows Cloud Files tags and defers
  directory listings until local results are ready. The desktop then reads them in the background by
  default. Choose **Skip until Read Now** in Scanning to defer this step. Stop retains the local
  results. The command-line scanner only includes these directories with the optional `--cloud`
  flag. Listing a cloud folder can contact its provider. The scanner requests metadata only.
- Junctions, other reparse tags and unsupported offline entries remain excluded. File actions reject
  reparse points. Linux uses the mounted filesystem's normal metadata and mount boundaries.
- The summary reports skipped entries, unreadable folders and metadata failures, including
  filenames that cannot be represented as UTF-8. A partial result can understate disk usage.

The desktop uses the original DiskLens icon and bundles unmodified Inter fonts. The accompanying
`Inter-NOTICE.txt` contains the font license. Qt is dynamically linked. The Windows archives
use Qt 6.8.3 MinGW x64 and include the library notices and dependency information in `notices`.
The corresponding [Qt Base source](https://download.qt.io/archive/qt/6.8/6.8.3/submodules/qtbase-everywhere-src-6.8.3.tar.xz)
and a [full source build](#windows-x64) are available.
