import contextlib
import io
import json
import os
from pathlib import Path
import runpy
import stat
import sys
import tarfile
import tempfile
import types
import unittest


HELPER = sys.argv.pop()
sys.modules["homeassistant"] = types.ModuleType("homeassistant")
sys.modules["homeassistant.backup_restore"] = types.SimpleNamespace(restore_backup=lambda _: None)
sys.modules["homeassistant.const"] = types.SimpleNamespace(__version__="2026.12.2")
sys.modules["securetar"] = types.SimpleNamespace(SecureTarArchive=None, SecureTarFile=None)
main = runpy.run_path(HELPER)["main"]
main.__globals__["importlib"].metadata.version = {
    "securetar": "2026.10.0", "aiohasupervisor": "0.11.0"
}.__getitem__


class RestoreHelperTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.archive = self.root / "archive.tar"
        self.archive.write_bytes(b"synthetic")
        self.candidate = self.root / "candidate"
        self.candidate.mkdir(mode=0o700)
        self.ssl = self.root / "ssl"
        self.ssl.mkdir(mode=0o700)
        (self.ssl / "certificate.pem").write_text("original")
        main.__globals__["ARCHIVE"] = str(self.archive)
        main.__globals__["WORKSPACE"] = str(self.candidate)
        main.__globals__["ORIGINAL_SSL"] = str(self.ssl)

    def invoke(self, restore, password="synthetic", restore_ssl=False, separate_ssl=False):
        main.__globals__["restore_backup"] = restore
        previous = sys.stdin
        sys.stdin = types.SimpleNamespace(buffer=io.BytesIO(json.dumps({
            "password": password, "restore_database": False, "restore_ssl": restore_ssl,
            "separate_ssl": separate_ssl
        }).encode()))
        try:
            with contextlib.redirect_stdout(io.StringIO()):
                main()
        finally:
            sys.stdin = previous

    def test_instruction_is_private_and_cleaned_after_success(self):
        def restore(path):
            instruction = Path(path) / ".HA_RESTORE"
            self.assertEqual(stat.S_IMODE(instruction.stat().st_mode), 0o600)
            self.assertEqual(json.loads(instruction.read_text())["password"], "synthetic")
            (Path(path) / ".HA_RESTORE_RESULT").write_text('{"success":true}')
            return True

        self.invoke(restore)
        self.assertEqual((self.candidate / ".macha-ssl/certificate.pem").read_text(), "original")

    def test_restore_failure_cleans_instruction_and_result(self):
        def restore(path):
            (Path(path) / ".HA_RESTORE_RESULT").write_text('{"success":false}')
            raise RuntimeError("restore failed")

        with self.assertRaisesRegex(RuntimeError, "restore failed"):
            self.invoke(restore)
        self.assertEqual(list(self.candidate.iterdir()), [])

    def test_preserves_ssl_in_separate_candidate_mount(self):
        target = self.root / "target-ssl"
        target.mkdir()
        main.__globals__["TARGET_SSL"] = str(target)

        def restore(path):
            (Path(path) / ".HA_RESTORE_RESULT").write_text('{"success":true}')
            return True

        self.invoke(restore, separate_ssl=True)
        self.assertEqual((target / "certificate.pem").read_text(), "original")
        self.assertFalse((self.candidate / ".macha-ssl").exists())

    def test_selected_ssl_folder_is_restored_from_archive(self):
        nested = io.BytesIO()
        with tarfile.open(fileobj=nested, mode="w:gz") as archive:
            data = b"restored certificate"
            entry = tarfile.TarInfo("./certificate.pem")
            entry.size = len(data)
            archive.addfile(entry, io.BytesIO(data))
        with tarfile.open(self.archive, "w") as archive:
            for name, data in [("./backup.json", b'{"compressed":true}'),
                               ("./ssl.tar.gz", nested.getvalue())]:
                entry = tarfile.TarInfo(name)
                entry.size = len(data)
                archive.addfile(entry, io.BytesIO(data))

        class Outer:
            def __init__(self, path, mode):
                self.tar = tarfile.open(path, mode)

            def __enter__(self):
                return self

            def __exit__(self, *_):
                self.tar.close()

        class Inner:
            def __init__(self, *, fileobj, gzip, password):
                self.tar = tarfile.open(fileobj=fileobj, mode="r:gz" if gzip else "r:")

            def __enter__(self):
                return self

            def __exit__(self, *_):
                self.tar.close()

            def extractall(self, *, path, filter):
                assert filter == "tar"
                self.tar.extractall(path=path)

        main.__globals__["SecureTarArchive"] = Outer
        main.__globals__["SecureTarFile"] = Inner

        def restore(path):
            (Path(path) / ".HA_RESTORE_RESULT").write_text('{"success":true}')
            return True

        self.invoke(restore, restore_ssl=True)
        self.assertEqual((self.candidate / ".macha-ssl/certificate.pem").read_text(),
                         "restored certificate")
        self.assertEqual((self.ssl / "certificate.pem").read_text(), "original")

    def test_reserved_files_are_never_overwritten(self):
        for name in (".HA_RESTORE", ".HA_RESTORE_RESULT"):
            path = self.candidate / name
            path.write_text("preexisting")
            with self.subTest(name=name), self.assertRaises((ValueError, FileExistsError)):
                self.invoke(lambda _: self.fail("unexpected restore"))
            self.assertEqual(path.read_text(), "preexisting")
            path.unlink()


if __name__ == "__main__":
    unittest.main()
