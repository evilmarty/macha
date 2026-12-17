import datetime
import json
import os
import re
import stat
import sys
import tarfile


WORKSPACE = "/run/macha-backup-work"
MAX_METADATA_SIZE = 256 * 1024


def object_without_duplicates(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("Duplicate metadata field")
        result[key] = value
    return result


def inspect(file):
    size = os.fstat(file.fileno()).st_size
    if not stat.S_ISREG(os.fstat(file.fileno()).st_mode) or size <= 0:
        raise ValueError("Invalid archive")
    with tarfile.open(fileobj=file, mode="r:") as archive:
        members = {}
        end = 0
        for member in archive:
            name = member.name
            while name.startswith("./"):
                name = name[2:]
            if (name not in ("backup.json", "homeassistant.tar", "homeassistant.tar.gz",
                             "ssl.tar", "ssl.tar.gz")
                    or not member.isfile() or member.size <= 0
                    or name in members or len(members) >= 3):
                raise ValueError("Unsupported backup content")
            end = member.offset_data + ((member.size + 511) // 512) * 512
            if member.size < 0 or end > size:
                raise ValueError("Incomplete backup")
            members[name] = member
        document = members.get("backup.json")
        if document is None or document.size > MAX_METADATA_SIZE:
            raise ValueError("Invalid backup metadata")
        metadata_file = archive.extractfile(document)
        if metadata_file is None:
            raise ValueError("Invalid backup metadata")
        metadata = json.load(metadata_file, object_pairs_hook=object_without_duplicates)

    if size < end + 1024:
        raise ValueError("Incomplete backup")
    file.seek(end)
    while chunk := file.read(1024 * 1024):
        if any(chunk):
            raise ValueError("Unexpected trailing archive content")
    if (not isinstance(metadata, dict)
            or metadata.get("version") != 2
            or metadata.get("type") not in ("full", "partial")
            or not isinstance(metadata.get("slug"), str)
            or not re.fullmatch(r"[0-9a-f]{8}", metadata["slug"])
            or not isinstance(metadata.get("name"), str) or not metadata["name"]
            or not isinstance(metadata.get("date"), str)
            or type(metadata.get("compressed")) is not bool
            or type(metadata.get("protected")) is not bool
            or not isinstance(metadata.get("homeassistant"), dict)
            or not isinstance(metadata["homeassistant"].get("version"), str)):
        raise ValueError("Unsupported backup metadata")
    datetime.datetime.fromisoformat(metadata["date"])
    database = metadata["homeassistant"].get("exclude_database")
    if database is not None and type(database) is not bool:
        raise ValueError("Invalid database selection")
    folders = metadata.get("folders", [])
    if folders not in ([], ["ssl"]):
        raise ValueError("Unsupported backup folders")
    metadata["folders"] = folders
    suffix = ".tar.gz" if metadata["compressed"] else ".tar"
    expected = {"backup.json", "homeassistant" + suffix}
    if folders:
        expected.add("ssl" + suffix)
    if set(members) != expected or metadata.get("addons", []) or metadata.get("repositories", []):
        raise ValueError("Unsupported backup content")
    extra = metadata.get("extra")
    if extra is not None and not isinstance(extra, dict):
        raise ValueError("Invalid backup extra metadata")
    return metadata


def main():
    if sys.stdin.buffer.read(1):
        raise ValueError("Unexpected inspection request")
    directory = os.open(WORKSPACE, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fd = os.open("archive.tar", os.O_RDONLY | os.O_NOFOLLOW, dir_fd=directory)
    finally:
        os.close(directory)
    with os.fdopen(fd, "rb") as file:
        metadata = inspect(file)
    print(json.dumps(metadata, separators=(",", ":"), ensure_ascii=False), flush=True)


if __name__ == "__main__":
    main()
