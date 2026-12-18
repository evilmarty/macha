import contextlib
import importlib.metadata
import io
import json
import os
from pathlib import Path
import runpy
import sys
import tempfile
import types
import unittest
from unittest.mock import patch


HELPER = sys.argv.pop()


def module(name):
    result = types.ModuleType(name)
    sys.modules[name] = result
    return result


module("homeassistant")
module("homeassistant.components")
module("homeassistant.components.backup")
constants = module("homeassistant.components.backup.const")
constants.BUF_SIZE = 10240
constants.EXCLUDE_FROM_BACKUP = []
constants.EXCLUDE_DATABASE_FROM_BACKUP = []
constants.SECURETAR_CREATE_VERSION = 3
module("homeassistant.const").__version__ = "2026.12.2"
securetar = module("securetar")


class Archive:
    def __init__(self, *, fileobj, **_):
        self.file = fileobj
        self.tar = self

    def __enter__(self):
        return self

    def __exit__(self, *_):
        return False

    def addfile(self, *_):
        self.file.write(b"metadata")

    def create_tar(self, *_args, **_kwargs):
        return contextlib.nullcontext(self)


securetar.SecureTarArchive = Archive
securetar.atomic_contents_add = lambda **_: None


class ArchiveHelperTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        root = Path(self.temp.name)
        self.work = root / "work"
        self.source = root / "source"
        self.work.mkdir()
        self.source.mkdir()
        (self.source / "config.yaml").write_text("synthetic")
        self.main = runpy.run_path(HELPER)["main"]
        self.env = self.main.__globals__
        self.env["WORKSPACE"] = self.work
        self.env["SOURCE"] = self.source
        self.request = {
            "name": "synthetic",
            "slug": "12345678",
            "date": "2026-01-01T00:00:00+00:00",
            "extra": {},
            "password": None,
            "include_database": True,
            "include_ssl": False,
        }

    def run_helper(self):
        data = json.dumps(self.request).encode()
        versions = {"securetar": "2026.10.0", "aiohasupervisor": "0.11.0"}
        with patch.object(sys, "stdin", types.SimpleNamespace(buffer=io.BytesIO(data))), \
             patch.object(importlib.metadata, "version", side_effect=versions.__getitem__):
            self.main()

    def test_incompatible_version_and_unsafe_symlinks_fail_before_creating_archive(self):
        self.env["__version__"] = "0.invalid"
        with self.assertRaises(RuntimeError):
            self.run_helper()
        self.env["__version__"] = "2026.12.2"
        link = self.source / "link"
        for target in ("/etc/passwd", "../outside", "missing", "."):
            with self.subTest(target=target):
                link.symlink_to(target)
                with self.assertRaisesRegex(ValueError, "unsafe symbolic link"):
                    self.run_helper()
                self.assertFalse((self.work / "archive.tar").exists())
                link.unlink()

    def test_internal_file_symlink_is_accepted(self):
        (self.source / "link").symlink_to("config.yaml")
        self.run_helper()
        self.assertTrue((self.work / "archive.tar").is_file())

    def test_existing_archive_is_not_overwritten(self):
        archive = self.work / "archive.tar"
        archive.write_bytes(b"existing")
        with self.assertRaises(FileExistsError):
            self.run_helper()
        self.assertEqual(archive.read_bytes(), b"existing")

    def test_failed_archive_write_removes_partial_output(self):
        def fail(**_):
            raise OSError("synthetic failure")

        self.env["atomic_contents_add"] = fail
        with self.assertRaisesRegex(OSError, "synthetic failure"):
            self.run_helper()
        self.assertFalse((self.work / "archive.tar").exists())

    def test_change_during_archive_does_not_itself_fail_backup(self):
        def change_during_archive(**_):
            (self.source / "config.yaml").write_text("changed")

        self.env["atomic_contents_add"] = change_during_archive
        self.run_helper()
        self.assertEqual((self.source / "config.yaml").read_text(), "changed")
        self.assertTrue((self.work / "archive.tar").is_file())

    def test_archive_is_private_and_invalid_request_is_rejected(self):
        self.request["slug"] = "../bad"
        with self.assertRaises(ValueError):
            self.run_helper()
        self.assertFalse((self.work / "archive.tar").exists())
        self.request["slug"] = "12345678"
        self.run_helper()
        self.assertEqual((self.work / "archive.tar").stat().st_mode & 0o777, 0o600)

    def test_ssl_is_a_separate_component_not_part_of_config(self):
        ssl = self.source / ".macha-ssl"
        ssl.mkdir()
        (ssl / "certificate.pem").write_text("synthetic")
        self.request["include_ssl"] = True
        calls = []
        self.env["atomic_contents_add"] = lambda **kwargs: calls.append(kwargs)
        self.run_helper()
        self.assertEqual([call["origin_path"] for call in calls], [self.source, ssl])
        self.assertTrue(calls[0]["file_filter"](Path("data/.macha-ssl")))
        self.assertFalse(calls[1]["file_filter"](Path("certificate.pem")))

    def test_ssl_symlink_escape_is_rejected(self):
        ssl = self.source / ".macha-ssl"
        ssl.mkdir()
        (ssl / "escape").symlink_to("/etc/passwd")
        self.request["include_ssl"] = True
        with self.assertRaisesRegex(ValueError, "unsafe symbolic link"):
            self.run_helper()
        self.assertFalse((self.work / "archive.tar").exists())

    def test_separated_ssl_is_archived_without_access_to_it_in_config(self):
        ssl = self.source.parent / "ssl"
        ssl.mkdir()
        (ssl / "certificate.pem").write_text("synthetic")
        self.env["SEPARATE_SSL"] = ssl
        self.request["include_ssl"] = True
        calls = []
        self.env["atomic_contents_add"] = lambda **kwargs: calls.append(kwargs)
        with patch.dict(os.environ, {"MACHA_SEPARATE_SSL": "1"}):
            self.run_helper()
        self.assertEqual([call["origin_path"] for call in calls], [self.source, ssl])


if __name__ == "__main__":
    unittest.main()
