import io
import runpy
import sys
import tarfile
import types
import unittest


VALIDATOR = sys.argv.pop()
sys.modules["awesomeversion"] = types.SimpleNamespace(AwesomeVersion=str)
sys.modules["homeassistant"] = types.ModuleType("homeassistant")
sys.modules["homeassistant.const"] = types.SimpleNamespace(__version__="2026.12.2")
sys.modules["securetar"] = types.SimpleNamespace(
    SecureTarArchive=None, SecureTarDecryptStream=None,
    SecureTarFile=None, SecureTarRootKeyContext=None
)
validate_inner = runpy.run_path(VALIDATOR)["validate_inner"]


def directory(name):
    entry = tarfile.TarInfo(name)
    entry.type = tarfile.DIRTYPE
    return entry, None


def file(name, contents=b"synthetic"):
    entry = tarfile.TarInfo(name)
    entry.size = len(contents)
    return entry, contents


def link(name, target):
    entry = tarfile.TarInfo(name)
    entry.type = tarfile.SYMTYPE
    entry.linkname = target
    return entry, None


def run(entries, max_entries=100, max_bytes=1024, component="homeassistant"):
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w") as archive:
        for entry, contents in entries:
            archive.addfile(entry, io.BytesIO(contents) if contents is not None else None)
    buffer.seek(0)
    with tarfile.open(fileobj=buffer, mode="r|") as archive:
        return validate_inner(archive, max_entries, max_bytes, component)


class RestoreValidatorTests(unittest.TestCase):
    def test_internal_file_link_and_limits(self):
        entries = [directory("data"), file("data/config.yaml"), link("data/link", "config.yaml")]
        self.assertEqual(run(entries), (len(b"synthetic"), False))
        with self.assertRaisesRegex(ValueError, "size limit"):
            run(entries, max_bytes=1)
        with self.assertRaisesRegex(ValueError, "too many"):
            run(entries, max_entries=2)

    def test_detects_database_presence(self):
        self.assertEqual(run([directory("data"), file("data/home-assistant_v2.db")]),
                         (len(b"synthetic"), True))
        self.assertEqual(run([directory("data"), file("data/other"),
                              link("data/home-assistant_v2.db", "other")]),
                         (len(b"synthetic"), True))

    def test_accepts_supervisor_root_and_metadata(self):
        metadata = b'{"version":"2026.12.2"}'
        self.assertEqual(run([directory("."), file("homeassistant.json", metadata),
                              directory("data"), file("data/config.yaml")]),
                         (len(metadata) + len(b"synthetic"), False))
        for entry in (directory("homeassistant.json"), link("homeassistant.json", "data/config.yaml"),
                      file("homeassistant.json", b"[]")):
            with self.subTest(entry=entry[0].type), self.assertRaises(ValueError):
                run([directory("data"), file("data/config.yaml"), entry])
        with self.assertRaises(ValueError):
            run([directory("."), directory("./"), directory("data")])

    def test_rejects_traversal_duplicates_and_reserved_paths(self):
        for name in ("../escape", "/absolute", "data/../escape", "data/.HA_RESTORE",
                     "data/.ha_restore_result", "data/.macha-ssl/key.pem"):
            with self.subTest(name=name), self.assertRaises(ValueError):
                run([directory("data"), file(name)])
        with self.assertRaisesRegex(ValueError, "duplicate"):
            run([directory("data"), file("data/a"), file("./data/a")])
        for first, second in (("data/A", "data/a"), ("data/\u00e9", "data/e\u0301")):
            with self.subTest(first=first), self.assertRaisesRegex(ValueError, "conflicting"):
                run([directory("data"), file(first), file(second)])

    def test_rejects_escaping_dangling_and_ancestor_links(self):
        for target in ("/etc/passwd", "../../outside", "missing"):
            with self.subTest(target=target), self.assertRaises(ValueError):
                run([directory("data"), link("data/link", target)])
        with self.assertRaises(ValueError):
            run([directory("data"), file("data/file"), link("data/link", "file"),
                 file("data/link/child")])

    def test_rejects_hardlinks_and_unsupported_content(self):
        entry = tarfile.TarInfo("data/hardlink")
        entry.type = tarfile.LNKTYPE
        entry.linkname = "data/file"
        with self.assertRaisesRegex(ValueError, "unsupported entry type"):
            run([directory("data"), file("data/file"), (entry, None)])
        with self.assertRaisesRegex(ValueError, "unsupported content"):
            run([directory("data"), file("unexpected/file")])

    def test_ssl_accepts_safe_files_and_rejects_escape(self):
        self.assertEqual(run([directory("."), file("certificate.pem"),
                              link("current.pem", "certificate.pem")], component="ssl"),
                         (len(b"synthetic"), False))
        for target in ("../../outside", "/absolute", "missing"):
            with self.subTest(target=target), self.assertRaises(ValueError):
                run([link("escape", target)], component="ssl")
        with self.assertRaises(ValueError):
            run([file("../outside")], component="ssl")
        self.assertEqual(run([directory("data"), file("data/home-assistant_v2.db")], component="ssl"),
                         (len(b"synthetic"), False))


if __name__ == "__main__":
    unittest.main()
