"""Compare the Swift and Qt scanner outputs on one disposable local fixture."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
from itertools import zip_longest


def run(program, root, *flags, queries=()):
    args = [program, *flags, "--", str(root)]
    commands = "".join(json.dumps(i) + "\n" for i in queries)
    result = subprocess.run(args, input=commands.encode(), capture_output=True, timeout=30)
    if result.returncode:
        raise RuntimeError(args, result.stderr)
    return [json.loads(line) for line in result.stdout.splitlines()]


def compare(left, right):
    for i, (a, b) in enumerate(zip_longest(left, right)):
        if a != b:
            raise AssertionError(f"Different record {i}\n{str(a)[:550]}\n{str(b)[:550]}")


def check(swift, qt, root):
    for i in range(1080):
        (root / f"group {i}").mkdir()
    folder = root / "Résumé" / "Nested"
    folder.mkdir(parents=True)
    (root / "one.dat").write_bytes(b"x" * 33000)
    os.link(root / "one.dat", root / "link.dat")
    for i in range(525):
        (folder / f"Archive {i}.BIN").write_bytes(b"0" * (i + 1))
    (root / ".env").touch()
    old = root / "old.txt"
    old.write_text("old", encoding="utf-8")
    past = time.time() - 400 * 86400
    os.utime(old, (past, past))
    if os.name != "nt":
        with (root / "sparse").open("wb") as output:
            output.truncate(8 * 1024 * 1024)
        (root / "group 0" / "loop").symlink_to(root)

    for n in [0, 1, 100, 2000]:
        args = ("--json", "--top", str(n))
        a, b = [run(exe, root, *args) for exe in (swift, qt)]
        compare(a, b)
        assert a[0]["duplicateLinks"] == 1
        assert a[0]["ages"][5]["count"] == 1

    def query(exe, requests):
        lines = run(exe, root, "--serve", queries=[*requests, {"op": "quit"}])
        return [r for r in lines if r["event"] != "progress"]

    requests = [{"op": "outline", "token": 4}, {"op": "list", "id": 0, "offset": 12, "limit": 16},
                {"op": "find", "query": "RESUME", "token": 5}]
    a, b = [query(exe, requests) for exe in (swift, qt)]
    compare(a, b)
    outline = [r for msg in a if msg["event"] == "outline" for r in msg["branches"]]
    assert len(outline) == 1083
    assert a[-1]["rows"][0]["name"] == "Résumé"
    index = next(i for i, row in enumerate(outline) if row["name"] == "Nested")
    requests = [{"op": "files", "id": index, "token": 6}, {"op": "matches", "offset": index,
                 "query": "archive", "token": 7}, {"op": "files", "id": 99999, "token": 8}]
    a, b = [query(exe, requests) for exe in (swift, qt)]
    compare(a, b)
    assert sum(len(row["files"]) for row in a if row["event"] == "files") == 525
    assert len(a[-2]["files"]) == 500 and a[-1]["event"] == "error"
    print(f"Matched four file limits, {len(outline)} folders, paged files, Unicode search, "
          "hard links, ages, sizes and error handling.")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit("Usage: compare.py SWIFT_SCANNER QT_SCANNER")
    with tempfile.TemporaryDirectory(prefix="DiskLens comparison ") as temporary:
        check(sys.argv[1], sys.argv[2], Path(temporary))
