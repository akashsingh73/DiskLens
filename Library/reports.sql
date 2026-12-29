-- Shared report queries used by both macOS and Qt desktop apps.
-- Replace {{SCOPE}} with either empty string or " AND <predicate>".

-- @coverage
WITH selected AS MATERIALIZED (
  SELECT DISTINCT e.hash,e.size FROM copies e WHERE 1{{SCOPE}}
),
grouped AS (
  SELECT e.hash,e.size,count(*) AS copies,count(DISTINCT nullif(s.device,'')) AS devices
  FROM entries e JOIN sources s ON s.id=e.source
  JOIN selected sel ON sel.hash=e.hash AND sel.size=e.size
  WHERE e.owner=1 AND e.kind=0 AND e.fresh=1 AND e.hash IS NOT NULL AND e.size>0
  GROUP BY e.hash,e.size
)
SELECT coalesce(sum(size),0),coalesce(sum(size*(copies-1)),0),
  count(*),coalesce(sum(copies>1),0),
  coalesce(sum(CASE WHEN devices=1 THEN size ELSE 0 END),0),
  coalesce(sum(CASE WHEN devices>=2 THEN size ELSE 0 END),0)
FROM grouped;

-- @uncertain
SELECT count(*) FROM owners e JOIN sources s ON e.source=s.id
WHERE e.size>0 AND e.kind IN(0,2)
  AND (e.fresh=0 OR e.hash IS NULL OR s.device=''){{SCOPE}};
