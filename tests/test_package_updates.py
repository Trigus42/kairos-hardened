import gzip
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "scripts/package_updates.py"
spec = importlib.util.spec_from_file_location("package_updates", SCRIPT)
parser = importlib.util.module_from_spec(spec)
spec.loader.exec_module(parser)


def tar_bytes(entries):
    data = io.BytesIO()
    with tarfile.open(fileobj=data, mode="w") as archive:
        for name, content in entries:
            member = tarfile.TarInfo(name)
            member.size = len(content)
            archive.addfile(member, io.BytesIO(content))
    return data.getvalue()


def package(name="app", version="1-r0", checksum="Q1old", metadata="T:original"):
    return f"C:{checksum}\nP:{name}\nV:{version}\n{metadata}\n\n".encode()


class PackageUpdatesTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.path = Path(self.directory.name) / "packages.tar"

    def archive(self, installed=None, selected=None, indexes=None):
        if installed is None:
            installed = package()
        if selected is None:
            selected = [{"name": "app", "version": "1-r0"}]
        if indexes is None:
            indexes = [package()]
        entries = [("lib/apk/db/installed", installed),
                   ("selected.json", json.dumps(selected).encode())]
        for number, records in enumerate(indexes):
            # Real signed indexes concatenate separate signature and data tars.
            signed = tar_bytes([(".SIGN.RSA.test", b"signature")])
            signed += tar_bytes([("DESCRIPTION", b"repository metadata"),
                                 ("APKINDEX", records)])
            entries.append((f"var/cache/apk/APKINDEX.{number}.tar.gz",
                            gzip.compress(signed, mtime=0)))
        self.path.write_bytes(tar_bytes(entries))
        return self.path

    def test_unchanged_and_metadata_reordering(self):
        installed = package() + package("dependency")
        selected = [{"name": "dependency", "version": "1-r0"},
                    {"name": "app", "version": "1-r0"}]
        index = package("dependency", metadata="T:new description\nt:123")
        index += b"V:1-r0\nC:Q1old\nP:app\nT:changed\n\n"
        self.assertFalse(parser.changed(self.archive(installed, selected, [index])))

    def test_relevant_and_dependency_versions_change(self):
        for name in ("app", "dependency"):
            with self.subTest(package=name):
                installed = package() + package("dependency")
                selected = [{"name": item, "version": "2-r0" if item == name else "1-r0"}
                            for item in ("app", "dependency")]
                index = b"".join(package(item, version="2-r0", checksum="Q1new")
                                 if item == name else package(item)
                                 for item in ("app", "dependency"))
                self.assertTrue(parser.changed(self.archive(installed, selected, [index])))

    def test_dependency_added_or_removed(self):
        selected = [{"name": "app", "version": "1-r0"},
                    {"name": "dependency", "version": "1-r0"}]
        index = package() + package("dependency")
        self.assertTrue(parser.changed(self.archive(selected=selected, indexes=[index])))
        self.assertTrue(parser.changed(self.archive(installed=index)))

    def test_unrelated_package_changes_are_ignored(self):
        for version, checksum in (("1-r0", "Q1old"), ("2-r0", "Q1new")):
            with self.subTest(version=version):
                index = package() + package("unrelated", version, checksum)
                self.assertFalse(parser.changed(self.archive(indexes=[index])))

    def test_same_version_changed_checksum(self):
        self.assertTrue(parser.changed(self.archive(indexes=[package(checksum="Q1new")])))

    def test_duplicate_identical_repository_records_are_allowed(self):
        self.assertFalse(parser.changed(self.archive(indexes=[package(), package()])))

    def test_ambiguous_selected_repository_checksums_fail(self):
        with self.assertRaisesRegex(ValueError, "ambiguous repository checksum"):
            parser.changed(self.archive(indexes=[package(), package(checksum="Q1other")]))

    def test_unrelated_checksum_ambiguity_is_ignored(self):
        indexes = [package() + package("unrelated"),
                   package("unrelated", checksum="Q1other")]
        self.assertFalse(parser.changed(self.archive(indexes=indexes)))

    def test_missing_selected_checksum_fails_without_installed_fallback(self):
        with self.assertRaisesRegex(ValueError, "missing selected repository checksum"):
            parser.changed(self.archive(indexes=[package(version="2-r0")]))
        with self.assertRaisesRegex(ValueError, "incomplete APK package identity"):
            parser.changed(self.archive(indexes=[b"P:app\nV:1-r0\n\n"]))

    def test_empty_or_malformed_installed_database_fails(self):
        for installed in (b"", b"P:app\nV:1-r0\n\n",
                          b"P:app\nP:other\nV:1-r0\nC:Q1old\n\n"):
            with self.subTest(installed=installed), self.assertRaises(ValueError):
                parser.changed(self.archive(installed=installed))

    def test_invalid_query_fails(self):
        for selected in ({}, [], [None], [{"name": "app"}],
                         [{"name": "app", "version": 1}],
                         [{"name": "app", "version": "1-r0"}] * 2):
            with self.subTest(selected=selected), self.assertRaises(ValueError):
                parser.changed(self.archive(selected=selected))

    def test_malformed_archives_fail(self):
        contents = [b"not a tar archive", tar_bytes([]),
                    tar_bytes([("lib/apk/db/installed", package()),
                               ("selected.json", b"[not json]")])]
        for content in contents:
            with self.subTest(content=content[:20]):
                self.path.write_bytes(content)
                with self.assertRaises((ValueError, tarfile.TarError)):
                    parser.changed(self.path)
        with self.assertRaisesRegex(ValueError, "no APK repository indexes"):
            parser.changed(self.archive(indexes=[]))

    def test_malformed_nested_index_fails(self):
        self.archive()
        with tarfile.open(self.path, "a") as archive:
            content = b"invalid gzip"
            member = tarfile.TarInfo("var/cache/apk/APKINDEX.bad.tar.gz")
            member.size = len(content)
            archive.addfile(member, io.BytesIO(content))
        with self.assertRaises(tarfile.TarError):
            parser.changed(self.path)

    def test_duplicate_archive_or_installed_records_fail(self):
        with self.assertRaisesRegex(ValueError, "duplicate installed package"):
            parser.changed(self.archive(installed=package() * 2))
        self.archive()
        with tarfile.open(self.path, "a") as archive:
            member = tarfile.TarInfo("selected.json")
            member.size = 2
            archive.addfile(member, io.BytesIO(b"[]"))
        with self.assertRaisesRegex(ValueError, "duplicate archive member"):
            parser.changed(self.path)

    def test_cli_outputs_boolean_or_diagnostic_without_traceback(self):
        for checksum, expected in (("Q1old", "false\n"), ("Q1new", "true\n")):
            result = subprocess.run([sys.executable, str(SCRIPT),
                                     str(self.archive(indexes=[package(checksum=checksum)]))],
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 0)
            self.assertEqual(result.stdout, expected)
            self.assertEqual(result.stderr, "")
        self.path.write_bytes(b"bad archive")
        result = subprocess.run([sys.executable, str(SCRIPT), str(self.path)],
                                capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertIn("Package comparison failed:", result.stderr)
        self.assertNotIn("Traceback", result.stderr)


if __name__ == "__main__":
    unittest.main()
