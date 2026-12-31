# DiskLens Library

On a fresh install, DiskLens starts on **Scanner** so you can drop a folder right away. Once you
have at least one saved source, it starts on **Library → Overview** (configurable under
**Settings → Scanning → On launch**). The top-left switch keeps **Library** and **Scanner**
in the same window. Switch while work is running and return to the same scan or filtered inventory.
Every window has its own scan and search. They share the saved catalogue.

![DiskLens Library Overview with saved drives and a connected cloud account](../docs/library-overview.jpg)

**Scan once to save a drive.** Choose **Scan Drive or Folder** and select the root of the drive.
DiskLens captures names, paths, dates and sizes as it scans. When **View Inventory** appears,
the listing is saved on this computer. Click it to browse files or disconnect the drive and search
later. File contents are not copied. A rescan updates the existing source and retains its labels.

| What you need | Where to go |
| --- | --- |
| Find a file across drives | Type in the search field on Overview or choose **Inventory**. Your last saved listings remain available offline. |
| Compare drives for missing files | Choose **Compare** and toggle 2 or more drives (works offline) to see unique, partial, changed, and matching paths. |
| Sync computers or scan remotely | Open **Peers** for Watch Folder Auto-Sync or paired Tailscale/LAN mTLS snapshot sync and live read-only **Scan Live**. |
| Inspect disk space now | Choose a **Quick scan** target, drop a folder on DiskLens or choose **Scan Now** on a connected source. |
| Return to saved files | Choose **View Inventory** in Scanner. If the scan is inside a saved source, this opens the matching folder. |
| Inspect a subfolder | Browse to the folder in a connected source’s inventory and choose **Scan Folder**. |
| Refresh a listing | Use **Rescan** in Scanner or **Scan Now** in Library. Choose **Refresh Cloud** for an online account. |

On macOS, use ⇧⌘L for Library, ⇧⌘S for Scanner and ⌘F to search the active view. On Windows and
Linux, use Ctrl+Shift+L, Ctrl+Shift+S and Ctrl+F. The refresh button checks connections and reloads
saved data. An offline or imported inventory can be searched without connecting the disk.

Scanning a folder inside a saved drive refreshes just that folder. Other folders retain their last
known records. The update time reflects the latest change to the inventory. If you scan a folder
first and its parent later, both remain available as sources. The parent inventory includes its
saved subfolders. Each drive row includes its saved folders, and the combined total counts each
file once. Project labels and snapshot exports follow the most specific source. Export every source for a
complete set of snapshots. **Export CSV** on the parent includes matching files from all of them.

## Map your first two drives

1. Scan a drive, then select the saved source in Library and use **Edit source**.
2. Give it a recognizable name, such as *Microscopy archive*, and a physical location, such as
   *Black case, shelf B*. Mark the actual disk with an ID such as `ARCHIVE-01`, and enter the same ID
   for every folder and partition on that disk. Give a separate physical backup disk a different ID.
   Leave the field blank if the hardware is uncertain.
3. Repeat with the backup. **More** also offers manual source setup if you want to label a disk
   before indexing. On macOS the setup picker can register several locations at once.
4. Open **Footprint**. Start with the largest folders.
   A source's Project field groups its folders under one name. If blank, each top-level folder is a
   project. On macOS expand a group to assign individual folders across drives to one project.

![Footprint grouped by project across local drives and cloud storage](../docs/library-footprint.jpg)
5. Search **Inventory** by name or path. Spaces separate search terms. Use **Browse**
   on macOS or double-click a folder on Windows and Linux to limit the results to its subtree.
   Copying a path works offline. Select the source to see when its inventory was last refreshed.
6. Run **Verify** on both disks and check **Duplicates** and **Protection**. Start with irreplaceable
   material. You can verify one disk, unplug it, then verify the other. Full reads of many terabytes
   may take days. Stop between sessions and resume unchecked files.
7. On macOS, open **Compare** to toggle 2, 3, or more drives at once and inspect a matrix of
   **Only on 1 drive**, **Missing from some**, **Different**, and **Matching all** paths (with
   per-drive missing/unique counts and **Export Diff CSV**). Comparison prefers verified SHA-256
   checksums when available and falls back to size + modified time.

![Multi-drive Compare matrix highlighting missing files and checksum differences](../docs/library-compare.jpg)

## Connect multiple Google Drive and OneDrive accounts

1. Select **Add Cloud**, then **Google Drive** or **OneDrive**. Finish sign-in in the browser
   and review the requested permissions. The consent page can identify the built-in connector
   as rclone. You need no terminal commands or separate rclone installation for these two providers.
2. DiskLens adds the account to **Sources**, starts the first inventory and shows it on completion.
   Repeat **Add Cloud** and choose another account. Reauthorizing an existing account keeps its
   label and inventory history. Use **Edit source** to distinguish similar account names.
3. Select **Inventory** in the Mac sidebar, or choose **All sources** in the Windows/Linux
   **Inventory** tab, to see all local and cloud items together. Select one source to narrow
   the results. Use **Refresh Cloud** when you want a new listing.

**Google sign-in availability.** OneDrive requires no extra client setup.
[rclone is retiring the shared Google application ID](https://rclone.org/drive/#making-your-own-client-id),
so for Google Drive creating your own desktop client is recommended.
If Google refuses the shared ID (or rejects access with a client/grant error), create a Google Cloud
project with Drive API enabled, configure the OAuth consent screen and add your accounts as test users
if appropriate. Create a **Desktop app** OAuth client and download its JSON. Click **Add Cloud →
Use Google desktop client…** right under Google Drive and select that JSON on your computer. After a
successful login DiskLens reuses this client for future Google connections. Keep the JSON private.
Only the client ID and secret are imported. Sign in again if Google expires a testing grant. Company
or school administrators may restrict access.

**Coverage and freshness.** Google requests Drive metadata read access. Microsoft requests
Files.Read and offline access. The connector enumerates My Drive and the account's default
OneDrive through the [Google Drive metadata API](https://developers.google.com/workspace/drive/api/reference/rest/v3/files/list)
and [Microsoft Graph](https://learn.microsoft.com/en-us/graph/api/driveitem-list-children).
It lists names, folders, item IDs, modification times and sizes. It does not mirror files,
download file bodies, or follow shortcuts. The built-in Go helper also implements a `delta` command
(Google `changes.list` / Microsoft Graph `/delta` with encrypted change tokens) and optional Google
Shared Drives enumeration; GUI wiring is tracked in [docs/TODO.md](../docs/TODO.md). Some providers
omit a logical size, especially for native documents and shortcuts. Missing sizes display as zero. A slash inside a cloud name is represented with
a full-width slash. Same-name entries in one directory may have the item ID appended to distinguish them.
Cloud listings use zero local file bytes and never count as verified backups. Choose **Logical size**
for a cloud footprint. Listing a sync folder and the corresponding online drive counts both views.

**Sign out.** Select the account and choose **Sign out and remove index**. This clears the saved login and its local catalogue. Provider grants can be
revoked in the provider's account settings. A custom Google desktop client is shared across
connections. Its saved settings persist after an individual account is removed.
Encrypted connections are stored in the user's configuration folder under `DiskLens/Connections`,
separately from the inventory. Keys use macOS Keychain, Windows Credential Manager or Linux
Secret Service. Use an unlocked desktop keyring. The catalogue and exported inventories
contain readable metadata. Neither includes a login token.

**Other storage.** Use **Scan Drive or Folder** for synced folders or mounts. The Mac cloud
picker can discover iCloud Drive and other sync folders under **Synced folders and existing
connections**. Recognized placeholders are skipped for verification. A mount that presents remote
files as ordinary files may download them during verification. Existing rclone remotes remain
available as an advanced option. These connections use the separate rclone executable and its
configuration. Keep each remote name bound to the same account.

## See or export the exact inventory

- **Inventory** lists every saved file and folder, with each source, path and last known sizes.
  The list is paginated (and resets cleanly to page 1 if a refresh shrinks results past the current
  page). Search or browse into a folder to narrow the results. On macOS, filter by **Min size**,
  **Age** (`30 days`, `1 / 2 / 5 years`), and case-insensitive **Extension** (e.g. `raw` or `*.raw`),
  or sort by **Verified** date.
- On macOS click a name for **Item details**. On Windows and Linux double-click a file.
  Inspect exact logical and allocated bytes, modification time, item ID and available SHA-256.
  Use **Footprint** for the combined size of a folder's contents.
- **Export CSV** writes every row matching the current search, filters, folder and source across all
  pages, including exact bytes, dates, project, location, verification and freshness (replacing an
  existing target file atomically when confirmed). Clear filters and choose all sources first for a
  combined export. Timestamps in the CSV use UTC. Formula-like text is prefixed with an apostrophe
  for spreadsheet safety. Each hard-link path has its own row, so summing every CSV row can overstate
  physical space.
- **Compare** (macOS) exports a multi-drive matrix CSV (`Status`, `Present`, `Relative path`, plus
  bytes, modified UTC, and SHA-256 per selected drive, disambiguating duplicate drive names with
  `[CODE]`).
- Use the separate `.disklens` snapshot format to move an inventory to another computer.

## Understand the numbers

| Report | How to interpret it |
| --- | --- |
| On disk | Space allocated to indexed entries, including directory blocks when available. Hard-linked file names share one owner on a recognized volume. Filesystem snapshots, compression and shared clone blocks can make this differ from the drive's used space. |
| Logical size | Reported lengths of files and placeholders. Includes duplicate copies. Registered volume capacity is the capacity of underlying volumes, even for selected subfolders. |
| Duplicates | Matching nonempty files with the same length and full SHA-256. Different names are fine. A selected source identifies groups that intersect it. Copy counts include other sources. Extra bytes are logical copies, never a promise of reclaimable space. |
| Protection | Verified content on at least two distinct labelled devices has evidence of a second disk. Selecting a source includes other roots on its volume and devices sharing its ID. The review list includes unverified files. A blank disk ID cannot establish independence. |
| Compare | Compares 2 or more drives by relative path (offline too) using a single-pass `ORDER BY path` scan with bounded top-`K` paging. Uses verified SHA-256 when hashes exist (conflicts beat identical size + mtime), otherwise falls back to size + modified time. |
| History | Indexed file counts and allocated sizes over time, with incomplete scans marked. This is separate from the regular scanner's history. |

Choose **Possible duplicates with matching sizes** for quick verification, **All unchecked files**
for broader protection coverage, or **Recheck every file** to read verified content again. On macOS,
quick verification skips hard links pointing to the same inode as duplicate candidates and samples
three 64 KB windows (head, middle, tail) on large (>192 KB) same-size files before reading the full
file for SHA-256. Sample-skipped files stay unhashed so **Protection** remains honest. Index again after
changes. A verification is evidence from the last observation. An offline disk can fail or change after
that date. Keep independent backups and test restores before removing anything. Library itself has
no file deletion, migration or backup action.

## Combine inventories on one computer

Use the source menu on macOS or **More** on Windows and Linux. Export each indexed source
to a new `.disklens` file, transfer that file to your main computer, then import it. You can use the
Lenovo as the main catalogue without leaving a network service running. Imported inventories stay
offline. Assign the physical disk ID on the receiving computer, especially when the same hardware
has been connected to different operating systems. Avoid importing the same physical tree under
different platform identities. To update, rescan on the original computer and import a newer export.
Existing labels on the receiving computer are retained.

Exports contain readable names, paths, physical locations, timestamps, sizes, IDs and any checksums.
They omit file bodies, credentials, stale entries and earlier history. The default format is plaintext
with a SHA-256 trailer to detect incomplete transfers. On macOS, you can optionally set a passphrase
when exporting to wrap the snapshot in **AES-256-GCM** (`DISKLENS-ENC-1`, PBKDF2-HMAC-SHA256 with
200,000 iterations, 512 MB limit); importing prompts to unlock it. Windows and Linux currently import
plaintext snapshots and reject encrypted ones with a clear message. Only import inventories from a
trusted source.
See [Peer/README.md](../Peer/README.md) for headless Linux/NAS setup (`disklens-peer serve`), pairing
codes, and mutual TLS security details.

For a full local catalogue backup, quit every DiskLens instance and copy the entire Library
directory, including any SQLite sidecar files, to private storage. Restore it with the app closed
on the same platform. Exchange inventories between platforms instead of sharing a live database.

## Storage and failure behavior

- macOS saves `~/Library/Application Support/DiskLens/Library/catalogue.sqlite`. Windows and
  Linux use `Library/catalogue.sqlite` in Qt's per-user local application data directory.
  **Remove from Library** forgets a source and its history without touching the files. A later scan of the same location saves it again.
- The native desktops share the SQL in this directory (schema `v2` materializes hard-link `owner`
  per volume during publish/removal, with automatic in-place migration from `v1` via
  `migrate_v2.sql`, and shared `@coverage` / `@uncertain` queries in `reports.sql`). Each scan uses
  private disk-backed staging. Publication, summary changes and history commit in one SQLite
  transaction. Cancelled scans, unexpected source changes and failed cloud listings retain the
  previous published inventory. If a scan has gaps, unseen records remain searchable as previously
  seen, lose verification and may still contribute to footprint totals until a complete rescan.
  Leave free space for staging.
- On macOS, **More → Catalogue maintenance…** displays database and WAL sizes, checks both SQLite
  integrity (`PRAGMA integrity_check`) and the FTS5 trigram `paths` index, and runs `VACUUM` to
  reclaim space after removing large sources.
- Volume and folder identity checks guard against a different drive appearing at an old path.
  Mac uses the volume UUID where available. Windows uses the volume serial and native file IDs.
  Linux looks up filesystem UUIDs where available. A fallback identifier can depend on the current
  mount. Cloned identifiers, reformats or moved roots can require manual review. A drive label alone
  never establishes identity.
- Search is by saved metadata. This build does not run background agents, monitor disk health,
  read document text for search, or find visually similar images.
