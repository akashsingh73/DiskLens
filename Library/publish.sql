-- Private staging, one publication transaction for all roots of the scan.
-- Only paths below the scanned folder are eligible for removal or staling.
DELETE FROM entries WHERE source=(SELECT id FROM current_target) AND (SELECT gaps FROM current_target)=0
 AND (SELECT supplement FROM scope)=0
 AND ((SELECT folder FROM scope)='' OR path>=(SELECT folder||'/' FROM scope) AND path<(SELECT folder||'0' FROM scope))
 AND NOT EXISTS(SELECT 1 FROM incoming i WHERE i.path=
    CASE WHEN (SELECT branch FROM scope)='' THEN entries.path
         ELSE (SELECT branch FROM scope)||CASE WHEN entries.path='' THEN '' ELSE '/'||entries.path END END);
UPDATE entries SET fresh=0,hash=NULL,checked=NULL
 WHERE source=(SELECT id FROM current_target) AND (SELECT gaps FROM current_target)>0
 AND (SELECT supplement FROM scope)=0
 AND ((SELECT folder FROM scope)='' OR path>=(SELECT folder||'/' FROM scope) AND path<(SELECT folder||'0' FROM scope))
 AND NOT EXISTS(SELECT 1 FROM incoming i WHERE i.path=
    CASE WHEN (SELECT branch FROM scope)='' THEN entries.path
         ELSE (SELECT branch FROM scope)||CASE WHEN entries.path='' THEN '' ELSE '/'||entries.path END END);
INSERT INTO entries(source,path,section,original,kind,size,disk,modified,stamp,multi,hash,checked)
 SELECT t.id,i.relative,
 CASE WHEN (SELECT branch FROM scope)='' THEN i.section
      WHEN instr(i.relative,'/')>0 THEN substr(i.relative,1,instr(i.relative,'/')-1)
      WHEN i.kind IN (1,3) THEN i.relative ELSE '' END,
 i.original,i.kind,i.size,i.disk,i.modified,i.stamp,i.multi,i.hash,i.checked
 FROM listing i CROSS JOIN current_target t WHERE true
 ON CONFLICT(source,path) DO UPDATE SET
 section=excluded.section, original=excluded.original, kind=excluded.kind,
 size=excluded.size,disk=excluded.disk,modified=excluded.modified,stamp=excluded.stamp,
 multi=excluded.multi,fresh=1,hash=excluded.hash,checked=excluded.checked
 WHERE entries.stamp<>excluded.stamp OR entries.size<>excluded.size
 OR entries.modified<>excluded.modified OR entries.disk<>excluded.disk
 OR entries.original<>excluded.original OR entries.multi<>excluded.multi
 OR entries.kind<>excluded.kind OR entries.fresh=0 OR excluded.hash IS NOT NULL;
UPDATE sources SET scanned=(SELECT scanned FROM current_target),
 gaps=max(CASE WHEN (SELECT folder FROM scope)='' AND (SELECT supplement FROM scope)=0 THEN 0
               WHEN scanned=0 THEN 1 ELSE gaps END,(SELECT gaps FROM current_target))
 WHERE id=(SELECT id FROM current_target);
-- Leave the folder visible to its parent. Its allocation belongs to its own source.
DELETE FROM incoming WHERE (SELECT branch FROM scope)<>'' AND
 path>=(SELECT branch||'/' FROM scope) AND path<(SELECT branch||'0' FROM scope);
UPDATE incoming SET disk=0 WHERE (SELECT branch FROM scope)<>'' AND path=(SELECT branch FROM scope);
