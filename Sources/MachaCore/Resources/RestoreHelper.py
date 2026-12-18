import importlib.metadata
import json
import os
from pathlib import Path
import shutil
import stat
import sys

from securetar import SecureTarArchive, SecureTarFile

sys.path.append("/usr/src/homeassistant")
from homeassistant.backup_restore import restore_backup
from homeassistant.const import __version__


WORKSPACE = "/run/macha-backup-work"
ARCHIVE = "/run/macha-backup-source/archive.tar"
ORIGINAL_SSL = "/run/macha-original-ssl"
TARGET_SSL = "/run/macha-target-ssl"
INSTRUCTION = ".HA_RESTORE"
RESULT = ".HA_RESTORE_RESULT"
MAX_REQUEST_SIZE = 64 * 1024


def main():
    if (__version__ != "2026.12.2"
            or importlib.metadata.version("securetar") != "2026.10.0"
            or importlib.metadata.version("aiohasupervisor") != "0.11.0"):
        raise RuntimeError("Unsupported Home Assistant restore contract")
    raw = sys.stdin.buffer.read(MAX_REQUEST_SIZE + 1)
    if len(raw) > MAX_REQUEST_SIZE:
        raise ValueError("Restore request exceeds the maximum size")
    request = json.loads(raw)
    if (not isinstance(request, dict) or set(request) != {"password", "restore_database", "restore_ssl", "separate_ssl"}
            or (request["password"] is not None and not isinstance(request["password"], str))
            or not isinstance(request["restore_database"], bool)
            or not isinstance(request["restore_ssl"], bool)
            or not isinstance(request["separate_ssl"], bool)):
        raise ValueError("Invalid restore request")
    archive = os.open(ARCHIVE, os.O_RDONLY | os.O_NOFOLLOW)
    try:
        if not stat.S_ISREG(os.fstat(archive).st_mode):
            raise ValueError("Restore archive is not a regular file")
    finally:
        os.close(archive)
    workspace = os.open(WORKSPACE, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        try:
            os.stat(RESULT, dir_fd=workspace, follow_symlinks=False)
        except FileNotFoundError:
            pass
        else:
            raise ValueError("Restore candidate has a previous result")
        fd = os.open(INSTRUCTION, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                     0o600, dir_fd=workspace)
        owned_instruction = True
        started = False
        try:
            instruction = json.dumps({
                "path": ARCHIVE,
                "password": request["password"],
                "remove_after_restore": False,
                "restore_database": request["restore_database"],
                "restore_homeassistant": True,
            }, separators=(",", ":")).encode()
            try:
                written = 0
                while written < len(instruction):
                    count = os.write(fd, instruction[written:])
                    if count <= 0:
                        raise OSError("Could not write restore instructions")
                    written += count
                os.fsync(fd)
            finally:
                os.close(fd)
            os.fsync(workspace)
            started = True
            if not restore_backup(WORKSPACE):
                raise RuntimeError("Home Assistant did not restore the candidate")
            result_fd = os.open(RESULT, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=workspace)
            with os.fdopen(result_fd, "rb") as result_file:
                if (not stat.S_ISREG(os.fstat(result_file.fileno()).st_mode)
                        or os.fstat(result_file.fileno()).st_size > MAX_REQUEST_SIZE):
                    raise ValueError("Invalid Home Assistant restore result")
                result = json.load(result_file)
            if not isinstance(result, dict) or result.get("success") is not True:
                raise RuntimeError("Home Assistant could not restore the candidate")
            ssl_destination = Path(TARGET_SSL) if request["separate_ssl"] else Path(WORKSPACE) / ".macha-ssl"
            if request["separate_ssl"]:
                if not ssl_destination.is_dir() or any(ssl_destination.iterdir()):
                    raise ValueError("Invalid SSL restore destination")
            if request["restore_ssl"]:
                if not request["separate_ssl"]:
                    ssl_destination.mkdir(mode=0o700)
                with SecureTarArchive(ARCHIVE, mode="r") as outer:
                    members = {os.path.normpath(item.name): item for item in outer.tar.getmembers()}
                    metadata_file = outer.tar.extractfile(members["backup.json"])
                    if metadata_file is None:
                        raise ValueError("Invalid backup metadata")
                    metadata = json.load(metadata_file)
                    name = "ssl.tar.gz" if metadata["compressed"] else "ssl.tar"
                    contents = outer.tar.extractfile(members[name])
                    if contents is None:
                        raise ValueError("SSL archive is unreadable")
                    with SecureTarFile(fileobj=contents, gzip=metadata["compressed"],
                                       password=request["password"]) as ssl:
                        ssl.extractall(path=ssl_destination, filter="tar")
            else:
                shutil.copytree(ORIGINAL_SSL, ssl_destination, symlinks=True,
                                dirs_exist_ok=request["separate_ssl"])
        finally:
            if owned_instruction:
                try:
                    os.unlink(INSTRUCTION, dir_fd=workspace)
                except FileNotFoundError:
                    pass
            if started:
                try:
                    os.unlink(RESULT, dir_fd=workspace)
                except FileNotFoundError:
                    pass
            os.fsync(workspace)
    finally:
        os.close(workspace)
    print('{"ok":true}', flush=True)


if __name__ == "__main__":
    main()
