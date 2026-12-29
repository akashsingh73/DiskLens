-- Recompute hard-link ownership and summaries for all roots on this volume.
-- Removing or refreshing a root can transfer ownership of a hard link to another root.
UPDATE entries SET owner=1
 WHERE source IN (SELECT id FROM sources WHERE volume=(SELECT volume FROM target))
   AND multi=0 AND owner<>1;
WITH ranked AS (
  SELECT e.rowid AS eid,
         CASE WHEN row_number() OVER (PARTITION BY e.original ORDER BY e.fresh DESC, e.rowid ASC)=1
              THEN 1 ELSE 0 END AS is_owner
  FROM entries e JOIN sources s ON s.id=e.source
  WHERE s.volume=(SELECT volume FROM target) AND e.multi=1
)
UPDATE entries AS e SET owner=r.is_owner
 FROM ranked r
 WHERE e.rowid=r.eid AND e.owner<>r.is_owner;
DELETE FROM sections WHERE source IN (SELECT id FROM sources WHERE volume=(SELECT volume FROM target));
INSERT INTO sections(source,section,files,disk,logical,placeholders)
 SELECT source,section,sum(kind IN(0,2)),sum(disk),sum(CASE WHEN kind IN(0,2) THEN size ELSE 0 END),sum(kind IN(2,3))
 FROM owners WHERE source IN (SELECT id FROM sources WHERE volume=(SELECT volume FROM target))
 GROUP BY source,section;
INSERT INTO history(source,scanned,files,disk,gaps)
 SELECT t.id,t.scanned,coalesce(sum(a.files),0),coalesce(sum(a.disk),0),s.gaps
 FROM target t JOIN sources s ON s.id=t.id LEFT JOIN sections a ON a.source=t.id
 GROUP BY t.id;
