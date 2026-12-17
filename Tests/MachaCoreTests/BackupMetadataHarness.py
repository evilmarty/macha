import io
import json
import os
import runpy
import sys
import tarfile
import tempfile


inspect = runpy.run_path(sys.argv[1])["inspect"]
metadata = {
    "version": 2,
    "type": "partial",
    "slug": "abcd1234",
    "name": "fixture",
    "date": "2026-01-02T03:04:05+00:00",
    "compressed": True,
    "protected": True,
    "homeassistant": {"version": "2026.12.2", "exclude_database": False},
    "folders": ["ssl"],
    "extra": {"fixture": True},
}


def build(path, entries):
    with tarfile.open(path, "w") as archive:
        for name, data in entries:
            member = tarfile.TarInfo(name)
            member.size = len(data)
            archive.addfile(member, io.BytesIO(data))


def rejects(path):
    try:
        with open(path, "rb") as file:
            inspect(file)
    except (ValueError, tarfile.TarError, json.JSONDecodeError):
        return
    raise AssertionError("Invalid archive was accepted")


with tempfile.TemporaryDirectory() as root:
    path = os.path.join(root, "archive.tar")
    valid = [
        ("./backup.json", json.dumps(metadata).encode()),
        ("./homeassistant.tar.gz", b"encrypted inner archive"),
        ("./ssl.tar.gz", b"encrypted ssl archive"),
    ]
    build(path, valid)
    with open(path, "rb") as file:
        assert inspect(file) == metadata
    for entries in [
        valid + [valid[0]],
        valid + [("../evil", b"content")],
        valid[:-1],
        [("backup.json", b'{"version":2,"version":2}')] + valid[1:],
    ]:
        build(path, entries)
        rejects(path)
    build(path, valid)
    with open(path, "r+b") as file:
        file.truncate(2048)
    rejects(path)
    build(path, valid)
    with open(path, "ab") as file:
        file.write(b"unexpected")
    rejects(path)
