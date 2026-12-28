# DiskLens for Linux and Windows

Windows and Linux share one Qt desktop interface. The layout, controls, eight views, colors and app
icon follow the existing macOS app. The Mac app continues to use its own Xcode project and `build.sh`.
The Linux package uses a Swift scanner with the Mac folder model in `DiskLens/Node.swift`. The standalone
Windows ZIP includes a Qt scanner so you can run it without installing Swift. Both scanners use the same
native directory readers and speak the same local protocol. The Windows development kit can build
the Swift scanner as well.

**Preview status.** Both Ubuntu builds have been tested with a virtual display. The Windows x64 desktop,
Qt scanner and Windows file reader were cross-compiled and tested together under Wine. A native
Windows run, including NTFS junctions, permissions, cloud placeholders, the Swift build and Recycle
Bin behavior, is still pending. Test with disposable files before using cleanup.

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
sudo apt install libqt6widgets6t64 qt6-qpa-plugins
tar -xzf "DiskLens-linux-$(uname -m).tar.gz"
cd "DiskLens-linux-$(uname -m)"
./DiskLens
```

Keep `DiskLens` and `disklens-scan` together. Both work without a Swift installation.
The desktop app requires a graphical session. The command-line scanner also works on a server.

## Build from source

Run the commands below from the repository root or the extracted kit, where `Package.swift` lives.
The scripts run a desktop test using temporary files. Swift builds also run the Swift tests.
Linux tests cleanup with a private temporary home and Trash.

### Linux

Install [Swift for Linux](https://www.swift.org/install/linux/) (tested with Swift 6.2.4).
On Ubuntu 24.04, install the remaining build dependencies and run the script.

```sh
sudo apt install clang binutils cmake ninja-build qt6-base-dev qt6-qpa-plugins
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

For the first native run, scan a small local folder, then check a directory containing a hard link,
a junction and a cloud-only placeholder. The hard link should count once. The junction and placeholder
should be skipped. Check Stop and Rescan before trying a whole drive.

### Compare scanners

After a Linux Swift build, you can run both implementations on the same disposable dataset.
The comparison checks summary totals, hard links, age groups, extension totals, the complete
folder outline, file paging, search, file identities and error responses. The test uses Python 3.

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
the expandable tree. Drag the divider to resize it. Select a folder, click a path segment or use
`Alt+Left`, `Alt+Right` and `Alt+Up` to navigate. Use `Ctrl+Shift+Up` to return to the scan root.

| Shortcut | View | What to try |
| --- | --- | --- |
| Ctrl+1 | Details | Sort files and folders or right-click a column heading to hide it |
| Ctrl+2 | Treemap | Double-click a nested tile to open it |
| Ctrl+3 | Chart | Switch between Pie and Bar |
| Ctrl+4 | File Types | Click a ring segment or group to filter extensions |
| Ctrl+5 | Top Files | Double-click to locate a file in Details |
| Ctrl+6 | Ages | Check the space occupied by files last changed over a year ago |
| Ctrl+7 | History | Compare a rescan with the previous folder snapshot |
| Ctrl+8 | Suggestions | Review caches, builds and downloads before taking action |

`Ctrl+F` searches the scan for folder and file names and keeps up to 500 large matches.
Use the arrow keys and Enter to open a result. Press Escape
to leave search. Use `Ctrl+,` to change appearance, units, tree and treemap options or Top Files limits.
`Ctrl+Shift+.` toggles hidden entries without changing the scan totals.

### File actions

Right-click a file or folder to reveal it, open it or copy its path. Space shows a preview for supported
images and text, or basic details for other items. Select multiple rows with Ctrl or Shift.

- **Delete** asks before moving the selection to the system Trash or Recycle Bin. The scan refreshes
  after the operation. Use the Undo button or `Ctrl+Z` to restore verified moves, most recent first.
  If the OS does not report a usable trash location or a stable identity, restore through the system
  Trash or Recycle Bin. There is no automatic fallback to permanent deletion.
- **Shift+Delete** asks for explicit confirmation before permanent removal. This cannot be undone.
  Protected locations, links, changed items and unsafe selections are refused. Large or deeply nested
  selections can exceed the preview's removal limits. Synced changes can propagate to other devices.

The UI starts the adjacent `disklens-scan` process and uses local standard input and output for queries.
There is no service to install. Recent paths, preferences, scan totals and limited snapshots are stored
in the local user's settings. Use Settings → General → Clear Scan History to remove them. DiskLens keeps
up to 16 scan roots, 60 totals per root and a comparison snapshot of up to 512 folders in the first
four levels. History compares rescans of the same root.

The preview shows the largest top-level branches while the scan runs. Full navigation is available
when it finishes. Cloud-only entries are skipped. Background cloud fetching, OS-specific cleanup
suggestions and every native macOS preview format are outside this preview.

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
  Hidden files count too. Direct files and directory storage appear separately from child folders.
- Linux counts symbolic links themselves without walking their targets. The scanner stays on the
  selected device and also checks mount IDs when the kernel supplies them.
- Windows uses wide paths and file IDs. It skips reparse points, offline files and entries flagged
  for recall. Use a local folder to avoid network filesystem access.
- The summary reports skipped entries, unreadable folders and metadata failures, including
  filenames that cannot be represented as UTF-8. A partial result can understate disk usage.

The desktop uses the original DiskLens icon and bundles unmodified Inter fonts. The accompanying
`Inter-NOTICE.txt` contains the font license. Qt is dynamically linked. The Windows archives
use Qt 6.8.3 MinGW x64 and include the library notices and dependency information in `notices`.
The corresponding [Qt Base source](https://download.qt.io/archive/qt/6.8/6.8.3/submodules/qtbase-everywhere-src-6.8.3.tar.xz)
and a [full source build](#windows-x64) are available.
