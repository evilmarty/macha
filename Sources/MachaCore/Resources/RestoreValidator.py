from contextlib import ExitStack
import gzip
import importlib.metadata
import json
import os
from pathlib import PurePosixPath
import posixpath
import re
import stat
import sys
import unicodedata

sys.path.append("/usr/src/homeassistant")
from awesomeversion import AwesomeVersion
from homeassistant.const import __version__
from securetar import SecureTarArchive, SecureTarDecryptStream, SecureTarFile, SecureTarRootKeyContext


WORKSPACE = "/run/macha-backup-work"
ARCHIVE = "archive.tar"
MAX_REQUEST_SIZE = 64 * 1024
MAX_METADATA_SIZE = 256 * 1024


def canonical_name(name):
    if not isinstance(name, str) or not name or name.startswith("/"):
        raise ValueError("Invalid archive entry path")
    while name.startswith("./"):
        name = name[2:]
    parts = PurePosixPath(name).parts
    if not parts or any(part in ("..", ".") for part in name.split("/")):
        raise ValueError("Invalid archive entry path")
    return "/".join(parts)


def validate_inner(inner, max_entries, max_bytes, component="homeassistant", with_count=False):
    entries = {}
    host_names = set()
    links = {}
    total = 0
    root_seen = False
    for member in inner:
        if len(entries) + int(root_seen) >= max_entries:
            raise ValueError("Archive has too many entries")
        if member.name in (".", "./"):
            if root_seen or not member.isdir():
                raise ValueError("Invalid archive root")
            root_seen = True
            continue
        name = canonical_name(member.name)
        if (component == "homeassistant"
                and name not in ("data", "homeassistant.json") and not name.startswith("data/")):
            raise ValueError("Archive contains unsupported content")
        if name in entries:
            raise ValueError("Archive contains duplicate entries")
        host_name = unicodedata.normalize("NFD", unicodedata.normalize("NFD", name).casefold())
        if host_name in host_names:
            raise ValueError("Archive contains conflicting filesystem paths")
        host_names.add(host_name)
        if component == "homeassistant" and host_name in ("data/.ha_restore", "data/.ha_restore_result"):
            raise ValueError("Archive contains a reserved restore file")
        if component == "homeassistant" and (
                host_name == "data/.macha-ssl" or host_name.startswith("data/.macha-ssl/")):
            raise ValueError("Archive contains a reserved SSL directory")
        if (component == "homeassistant" and name == "homeassistant.json"
                and (not member.isfile() or member.size > MAX_METADATA_SIZE)):
            raise ValueError("Invalid Home Assistant metadata")
        if member.isdir():
            kind = "directory"
        elif member.isfile():
            kind = "file"
            total += member.size
            if member.size < 0 or total > max_bytes:
                raise ValueError("Archive exceeds the restore size limit")
            file = inner.extractfile(member)
            if file is None:
                raise ValueError("Archive file is unreadable")
            remaining = member.size
            metadata = bytearray() if component == "homeassistant" and name == "homeassistant.json" else None
            while remaining:
                chunk = file.read(min(remaining, 1024 * 1024))
                if not chunk:
                    raise ValueError("Archive file is incomplete")
                if metadata is not None:
                    metadata.extend(chunk)
                remaining -= len(chunk)
            if metadata is not None and not isinstance(json.loads(metadata), dict):
                raise ValueError("Invalid Home Assistant metadata")
        elif member.issym():
            kind = "link"
            target = member.linkname
            if not target or target.startswith("/"):
                raise ValueError("Archive contains an unsafe symbolic link")
            target = posixpath.normpath(posixpath.join(posixpath.dirname(name), target))
            if (component == "homeassistant" and not target.startswith("data/")) or (
                    component == "ssl" and (target == ".." or target.startswith("../"))):
                raise ValueError("Archive contains an unsafe symbolic link")
            links[name] = target
        else:
            raise ValueError("Archive contains an unsupported entry type")
        entries[name] = kind

    if component == "homeassistant" and entries.get("data") != "directory":
        raise ValueError("Archive is missing its configuration directory")
    for name in entries:
        parent = posixpath.dirname(name)
        while parent:
            if entries.get(parent) != "directory":
                raise ValueError("Archive contains an invalid parent directory")
            parent = posixpath.dirname(parent)
    if any(entries.get(target) != "file" for target in links.values()):
        raise ValueError("Archive contains an unsafe symbolic link")
    result = total, (component == "homeassistant"
                     and entries.get("data/home-assistant_v2.db") in ("file", "link"))
    return (*result, len(entries) + int(root_seen)) if with_count else result


def main():
    if (__version__ != "2026.12.2"
            or importlib.metadata.version("securetar") != "2026.10.0"
            or importlib.metadata.version("aiohasupervisor") != "0.11.0"):
        raise RuntimeError("Unsupported Home Assistant archive contract")
    raw = sys.stdin.buffer.read(MAX_REQUEST_SIZE + 1)
    if len(raw) > MAX_REQUEST_SIZE:
        raise ValueError("Restore validation request exceeds the maximum size")
    request = json.loads(raw)
    if (not isinstance(request, dict)
            or set(request) != {"password", "max_entries", "max_bytes"}
            or (request["password"] is not None and not isinstance(request["password"], str))
            or type(request["max_entries"]) is not int or request["max_entries"] < 1
            or type(request["max_bytes"]) is not int or request["max_bytes"] < 0):
        raise ValueError("Invalid restore validation request")

    workspace_fd = os.open(WORKSPACE, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fd = os.open(ARCHIVE, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=workspace_fd)
    finally:
        os.close(workspace_fd)
    with os.fdopen(fd, "rb") as file:
        if not stat.S_ISREG(os.fstat(file.fileno()).st_mode):
            raise ValueError("Restore archive is not a regular file")
        with SecureTarArchive(mode="r", fileobj=file) as outer:
            members = {}
            for member in outer.tar:
                name = canonical_name(member.name)
                if name in members or len(members) >= 3 or not member.isfile():
                    raise ValueError("Invalid outer archive")
                members[name] = member
            if "backup.json" not in members or members["backup.json"].size > MAX_METADATA_SIZE:
                raise ValueError("Invalid backup metadata")
            document = outer.tar.extractfile(members["backup.json"])
            if document is None:
                raise ValueError("Invalid backup metadata")
            metadata = json.load(document)
            if (not isinstance(metadata, dict)
                    or metadata.get("version") != 2
                    or not isinstance(metadata.get("compressed"), bool)
                    or not isinstance(metadata.get("protected"), bool)
                    or metadata["protected"] != (request["password"] is not None)
                    or not isinstance(metadata.get("slug"), str)
                    or not re.fullmatch(r"[0-9a-f]{8}", metadata["slug"])
                    or not isinstance(metadata.get("homeassistant"), dict)
                    or not isinstance(metadata["homeassistant"].get("version"), str)):
                raise ValueError("Unsupported backup metadata")
            if AwesomeVersion(metadata["homeassistant"]["version"]) > AwesomeVersion(__version__):
                raise ValueError("Backup requires a newer Home Assistant version")
            folders = metadata.get("folders", [])
            if not isinstance(folders, list) or folders not in ([], ["ssl"]):
                raise ValueError("Archive contains unsupported folders")
            inner_name = "homeassistant.tar.gz" if metadata["compressed"] else "homeassistant.tar"
            ssl_name = "ssl.tar.gz" if metadata["compressed"] else "ssl.tar"
            expected = {"backup.json", inner_name}
            if folders:
                expected.add(ssl_name)
            if set(members) != expected:
                raise ValueError("Archive contains unsupported content")
            total = 0
            count = 0
            database_present = False
            for component, member_name in [("homeassistant", inner_name)] + (
                    [("ssl", ssl_name)] if folders else []):
                if metadata["protected"]:
                    encrypted = outer.tar.extractfile(members[member_name])
                    if encrypted is None or not SecureTarFile(
                        fileobj=encrypted, gzip=metadata["compressed"],
                        password=request["password"]
                    ).validate():
                        raise ValueError("Archive encryption validation failed")
                compressed = outer.tar.extractfile(members[member_name])
                if compressed is None:
                    raise ValueError("Archive contents are unreadable")
                with ExitStack() as stack:
                    if metadata["protected"]:
                        compressed = stack.enter_context(SecureTarDecryptStream(
                            compressed, ciphertext_size=members[member_name].size,
                            root_key_context=SecureTarRootKeyContext(request["password"])
                        ))
                    if metadata["compressed"]:
                        expanded = stack.enter_context(gzip.GzipFile(fileobj=compressed, mode="rb"))
                    else:
                        expanded = compressed
                    expanded_bytes = 0
                    expanded_limit = request["max_bytes"] + request["max_entries"] * 10240 + 10485760
                    while chunk := expanded.read(1024 * 1024):
                        expanded_bytes += len(chunk)
                        if expanded_bytes > expanded_limit:
                            raise ValueError("Archive exceeds the restore size limit")
                contents = outer.tar.extractfile(members[member_name])
                if contents is None:
                    raise ValueError("Archive contents are unreadable")
                with SecureTarFile(fileobj=contents, gzip=metadata["compressed"],
                                   password=request["password"]) as inner:
                    size, has_database, entries = validate_inner(
                        inner, request["max_entries"] - count, request["max_bytes"] - total,
                        component, with_count=True
                    )
                    total += size
                    count += entries
                    database_present |= has_database
            print(json.dumps({"slug": metadata["slug"], "size": total,
                              "database_present": database_present, "ssl_present": bool(folders)}))


if __name__ == "__main__":
    main()
