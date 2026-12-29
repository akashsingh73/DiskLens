-- Upgrade a version 1 catalogue in place by materializing hard-link ownership.
ALTER TABLE entries ADD COLUMN owner INTEGER NOT NULL DEFAULT 1;
WITH ranked AS (
  SELECT e.rowid AS eid,
         CASE WHEN row_number() OVER (PARTITION BY s.volume, e.original ORDER BY e.fresh DESC, e.rowid ASC)=1
              THEN 1 ELSE 0 END AS is_owner
  FROM entries e JOIN sources s ON s.id=e.source
  WHERE e.multi=1
)
UPDATE entries AS e SET owner=r.is_owner
 FROM ranked r
 WHERE e.rowid=r.eid AND e.owner<>r.is_owner;
CREATE INDEX IF NOT EXISTS by_owner ON entries(source) WHERE owner=1;
DROP VIEW IF EXISTS owners;
CREATE VIEW owners AS
SELECT e.rowid AS eid,e.* FROM entries e WHERE e.owner=1;
PRAGMA user_version=2;
