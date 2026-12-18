import importlib.metadata
import io
import json
import os
from pathlib import Path, PurePath
import re
import stat
import sys
import tarfile
import time

sys.path.append("/usr/src/homeassistant")
from homeassistant.const import __version__
from homeassistant.components.backup.const import (
    BUF_SIZE,
    EXCLUDE_DATABASE_FROM_BACKUP,
    EXCLUDE_FROM_BACKUP,
    SECURETAR_CREATE_VERSION,
)
from securetar import SecureTarArchive, atomic_contents_add


WORKSPACE = Path("/run/macha-backup-work")
SOURCE = Path("/run/macha-backup-source")
SEPARATE_SSL = Path("/run/macha-original-ssl")
ARCHIVE = "archive.tar"
MAX_REQUEST_SIZE = 64 * 1024


def main():
    if (__version__ != "2026.12.2"
            or importlib.metadata.version("securetar") != "2026.10.0"
            or importlib.metadata.version("aiohasupervisor") != "0.11.0"
            or SECURETAR_CREATE_VERSION != 3):
        raise RuntimeError("Unsupported Home Assistant archive contract")

    raw = sys.stdin.buffer.read(MAX_REQUEST_SIZE + 1)
    if len(raw) > MAX_REQUEST_SIZE:
        raise ValueError("Archive request exceeds the maximum size")
    request = json.loads(raw)
    if not isinstance(request, dict) or set(request) != {
        "name", "slug", "date", "extra", "password", "include_database", "include_ssl"
    }:
        raise ValueError("Invalid archive request fields")
    if (not isinstance(request["name"], str) or not request["name"]
            or not isinstance(request["date"], str) or not request["date"]
            or not isinstance(request["slug"], str)
            or not re.fullmatch(r"[0-9a-f]{8}", request["slug"])
            or not isinstance(request["extra"], dict)
            or (request["password"] is not None and not isinstance(request["password"], str))
            or not isinstance(request["include_database"], bool)
            or not isinstance(request["include_ssl"], bool)):
        raise ValueError("Invalid archive request values")

    excluded = EXCLUDE_FROM_BACKUP + (
        [] if request["include_database"] else EXCLUDE_DATABASE_FROM_BACKUP
    )

    def should_exclude(path):
        return (path == PurePath("data/.macha-ssl")
                or any(path.full_match("data/" + pattern) for pattern in excluded))

    def traversal_error(error):
        raise error

    def validate_source(source, exclude):
        source_stat = source.lstat()
        if not stat.S_ISDIR(source_stat.st_mode):
            raise ValueError("Archive source is not a directory")
        source_root = source.resolve(strict=True)
        for directory, directories, files in os.walk(source, followlinks=False, onerror=traversal_error):
            relative = Path(directory).relative_to(source)
            directories[:] = [name for name in directories if not exclude(relative / name)]
            for name in directories + files:
                path = Path(directory) / name
                if exclude(relative / name):
                    continue
                mode = path.lstat().st_mode
                if stat.S_ISLNK(mode):
                    if os.path.isabs(os.readlink(path)):
                        raise ValueError("Archive source contains an unsafe symbolic link")
                    try:
                        target = path.resolve(strict=True)
                    except (OSError, RuntimeError) as error:
                        raise ValueError("Archive source contains an unsafe symbolic link") from error
                    if not target.is_relative_to(source_root) or not target.is_file():
                        raise ValueError("Archive source contains an unsafe symbolic link")
                elif not (stat.S_ISDIR(mode) or stat.S_ISREG(mode)):
                    raise ValueError("Archive source contains an unsupported file type")

    validate_source(SOURCE, lambda path: should_exclude(PurePath("data") / path))
    ssl_source = SEPARATE_SSL if os.environ.get("MACHA_SEPARATE_SSL") == "1" else SOURCE / ".macha-ssl"
    if request["include_ssl"]:
        validate_source(ssl_source, lambda _: False)
    metadata = {
        "compressed": True,
        "date": request["date"],
        "extra": request["extra"],
        "folders": ["ssl"] if request["include_ssl"] else [],
        "homeassistant": {
            "exclude_database": not request["include_database"],
            "version": __version__,
        },
        "name": request["name"],
        "protected": request["password"] is not None,
        "slug": request["slug"],
        "type": "partial",
        "version": 2,
    }
    workspace_fd = os.open(WORKSPACE, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fd = os.open(ARCHIVE, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                     0o600, dir_fd=workspace_fd)
        try:
            with os.fdopen(fd, "wb") as file:
                with SecureTarArchive(mode="w", fileobj=file, bufsize=BUF_SIZE,
                                      create_version=SECURETAR_CREATE_VERSION,
                                      password=request["password"]) as outer:
                    document = json.dumps(metadata, separators=(",", ":"), ensure_ascii=False).encode()
                    entry = tarfile.TarInfo("./backup.json")
                    entry.size = len(document)
                    entry.mtime = int(time.time())
                    outer.tar.addfile(entry, io.BytesIO(document))
                    with outer.create_tar("./homeassistant.tar.gz", gzip=True) as inner:
                        atomic_contents_add(tar_file=inner, origin_path=SOURCE,
                                            file_filter=should_exclude, arcname="data")
                    if request["include_ssl"]:
                        with outer.create_tar("./ssl.tar.gz", gzip=True) as inner:
                            atomic_contents_add(tar_file=inner, origin_path=ssl_source,
                                                file_filter=lambda _: False, arcname=".")
                file.flush()
                os.fsync(file.fileno())
            os.fsync(workspace_fd)
        except BaseException:
            os.unlink(ARCHIVE, dir_fd=workspace_fd)
            raise
    finally:
        os.close(workspace_fd)


if __name__ == "__main__":
    main()
