CREATE TEMP TABLE target(id TEXT,volume TEXT,scanned INTEGER,gaps INTEGER);
CREATE TEMP TABLE incoming(
 path TEXT NOT NULL PRIMARY KEY,section TEXT NOT NULL,original TEXT NOT NULL,
 kind INTEGER NOT NULL,size INTEGER NOT NULL,disk INTEGER NOT NULL,modified INTEGER NOT NULL,
 stamp TEXT NOT NULL,multi INTEGER NOT NULL,hash TEXT,checked INTEGER
) WITHOUT ROWID;
-- A scan within a source has a nonempty folder. A wider scan can feed
-- several previously registered roots, deepest branch first.
CREATE TEMP TABLE scope(folder TEXT,branch TEXT,supplement INTEGER);
INSERT INTO scope VALUES('','',0);
CREATE TEMP VIEW current_target AS SELECT * FROM target ORDER BY rowid DESC LIMIT 1;
-- A branch lookup uses the staging primary key, even on a drive with many saved folders.
CREATE TEMP VIEW listing AS
 SELECT path AS relative,i.* FROM scope CROSS JOIN incoming i WHERE branch=''
 UNION ALL
 SELECT '' AS relative,i.* FROM scope CROSS JOIN incoming i WHERE branch<>'' AND i.path=branch
 UNION ALL
 SELECT substr(i.path,length(branch)+2) AS relative,i.* FROM scope CROSS JOIN incoming i
 WHERE branch<>'' AND i.path>=branch||'/' AND i.path<branch||'0';
