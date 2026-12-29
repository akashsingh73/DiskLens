-- Each path has a single owner on its volume. An existing source inside a wider
-- scan keeps its labels, checksums and history. A device label identifies hardware.
CREATE TABLE IF NOT EXISTS sources (
    id TEXT PRIMARY KEY, name TEXT NOT NULL, place TEXT NOT NULL DEFAULT '',
    project TEXT NOT NULL DEFAULT '', device TEXT NOT NULL DEFAULT '',
    volume TEXT NOT NULL, base TEXT NOT NULL, identity TEXT NOT NULL, path TEXT NOT NULL,
    capacity INTEGER NOT NULL, scanned INTEGER NOT NULL DEFAULT 0,
    gaps INTEGER NOT NULL DEFAULT 0, origin TEXT NOT NULL DEFAULT '',
    UNIQUE(volume,base)
);
-- Kinds: file, directory, cloud file, cloud directory, symbolic link.
-- Stamps are opaque native change tokens. All paths use / relative to the selected root.
CREATE TABLE IF NOT EXISTS entries (
    source TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE,
    path TEXT NOT NULL, section TEXT NOT NULL, original TEXT NOT NULL, kind INTEGER NOT NULL,
    size INTEGER NOT NULL, disk INTEGER NOT NULL, modified INTEGER NOT NULL, stamp TEXT NOT NULL,
    multi INTEGER NOT NULL, fresh INTEGER NOT NULL DEFAULT 1, owner INTEGER NOT NULL DEFAULT 1,
    hash TEXT, checked INTEGER, UNIQUE(source,path)
);
CREATE INDEX IF NOT EXISTS linked ON entries(original,source) WHERE multi=1;
CREATE INDEX IF NOT EXISTS by_owner ON entries(source) WHERE owner=1;
CREATE INDEX IF NOT EXISTS by_space ON entries(disk DESC);
CREATE INDEX IF NOT EXISTS by_source_space ON entries(source,disk DESC);
CREATE INDEX IF NOT EXISTS by_hash ON entries(hash,size) WHERE hash IS NOT NULL;
CREATE INDEX IF NOT EXISTS by_size ON entries(size) WHERE kind=0;
CREATE TABLE IF NOT EXISTS labels (
    source TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE,
    section TEXT NOT NULL, title TEXT NOT NULL, PRIMARY KEY(source,section)
);
CREATE TABLE IF NOT EXISTS history (
    source TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE,
    scanned INTEGER NOT NULL, files INTEGER NOT NULL, disk INTEGER NOT NULL,
    gaps INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS history_order ON history(source,scanned DESC);
-- Projections cached by top-level folder keep library navigation independent of file count.
CREATE TABLE IF NOT EXISTS sections (
    source TEXT NOT NULL REFERENCES sources(id) ON DELETE CASCADE,
    section TEXT NOT NULL, files INTEGER NOT NULL, disk INTEGER NOT NULL,
    logical INTEGER NOT NULL, placeholders INTEGER NOT NULL, PRIMARY KEY(source,section)
);
-- A directory entry for every name, with ownership materialized per volume on publish.
-- Compare physical file IDs only inside one volume, including across separate roots.
CREATE VIEW IF NOT EXISTS owners AS
SELECT e.rowid AS eid,e.* FROM entries e WHERE e.owner=1;
CREATE VIEW IF NOT EXISTS footprint AS
SELECT t.*,coalesce(l.title,nullif(s.project,''),nullif(t.section,''),s.name) AS project
FROM sections t JOIN sources s ON s.id=t.source
LEFT JOIN labels l ON t.source=l.source AND l.section=t.section;
CREATE VIEW IF NOT EXISTS copies AS
SELECT o.*,s.volume,s.device FROM owners o JOIN sources s ON s.id=o.source
WHERE o.kind=0 AND o.fresh=1 AND o.hash IS NOT NULL AND o.size>0;
CREATE VIEW IF NOT EXISTS contents AS
SELECT hash,size,count(*) AS copies,count(DISTINCT nullif(device,'')) AS devices,
       min(checked) AS oldest, sum(disk) AS occupied
FROM copies GROUP BY hash,size;
PRAGMA user_version=2;
