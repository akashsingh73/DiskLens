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


def check_live(program, root):
    with subprocess.Popen([program, "--serve", "--live", "--", str(root)], stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as process:
        # Stop is the only command allowed before ready. The helper must still
        # answer outline requests for the unfinished scan.
        out, err = process.communicate(b'stop\n{"op":"outline","token":15}\n{"op":"quit"}\n', timeout=20)
        assert not process.returncode, err
    lines = [json.loads(line) for line in out.splitlines()]
    assert any(msg.get("summary", {}).get("incomplete") for msg in lines)
    assert any(r["pending"] for msg in lines for r in msg.get("branches", []))
    assert lines[-1] == {"event": "complete", "token": 15}

    with subprocess.Popen([program, "--serve", "--live", "--cloud", "--", str(root)],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as process:
        first = None
        for line in process.stdout:
            event = json.loads(line)
            if event["event"] == "ready":
                assert event["summary"]["includedCloud"] and not event["summary"]["incomplete"]
                break
            rows = event["progress"].get("branches")
            if rows and first is None:
                first = rows
        out, err = process.communicate(b'{"op":"outline"}\n{"op":"quit"}\n', timeout=20)
        assert not process.returncode and first and first[0]["parent"] == -1, err
        final = [row for line in out.splitlines() for row in json.loads(line).get("branches", [])]
        assert len(final) == 1083 and not any(row["pending"] for row in final)
        for row in first:
            assert final[row["id"]]["key"] == row["key"]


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
    requests = [{"op": "find", "query": "ＳＵＭＥ re", "token": 9},
                {"op": "matches", "offset": index, "query": "bin ＡＲＣＨＩＶＥ",
                 "logical": True, "hidden": False, "token": 10}]
    a, b = [query(exe, requests) for exe in (swift, qt)]
    compare(a, b)
    assert a[-2]["rows"][0]["name"] == "Résumé"
    assert a[-1]["count"] == 525 and a[-1]["files"][0]["size"] == 525
    requests = [{"op": "files", "id": 0}, {"op": "matches", "query": ".dat", "offset": index}]
    a, b = [query(exe, requests) for exe in (swift, qt)]
    compare(a, b)
    root_files = [row for msg in a if msg["event"] == "files" for row in msg["files"]]
    links = [row for row in root_files if row["path"].endswith(".dat")]
    assert len(links) == 2 and sum(row["counted"] for row in links) == 1
    assert sum(row["allocated"] for row in root_files) == a[0]["summary"]["root"]["directAllocated"]
    for exe in (swift, qt):
        check_live(exe, root)
    print("Verified live updates, stopping, partial results and multiword file and folder search.")
    print(f"Matched four file limits, {len(outline)} folders, paged files, Unicode search, "
          "hard links, ages, sizes and error handling.")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit("Usage: compare.py SWIFT_SCANNER QT_SCANNER")
    with tempfile.TemporaryDirectory(prefix="DiskLens comparison ") as temporary:
        check(sys.argv[1], sys.argv[2], Path(temporary))
