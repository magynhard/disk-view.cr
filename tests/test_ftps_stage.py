import ftplib
import functools
import hashlib
import http.client
import http.server
import importlib.util
import io
import tempfile
import threading
import unittest
from pathlib import Path, PurePosixPath
from unittest.mock import patch

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("ftps_stage", ROOT / "scripts/stage-flatpak-ftps.py")
staging = importlib.util.module_from_spec(spec)
spec.loader.exec_module(staging)
APP_ROOT = PurePosixPath("/disk-view")


class FakeFtp:
    def __init__(self):
        self.cwd_path = PurePosixPath("/")
        self.directories = {PurePosixPath("/")}
        self.files = {}

    def cwd(self, path):
        target = PurePosixPath("/") if path == "/" else self.cwd_path / path
        if target not in self.directories:
            raise ftplib.error_perm("550 missing")
        self.cwd_path = target

    def mlsd(self):
        result = [(p.name, {"type": "dir"}) for p in self.directories if p.parent == self.cwd_path and p != self.cwd_path]
        result += [(p.name, {"type": "file"}) for p in self.files if p.parent == self.cwd_path]
        return iter(result)

    def mkd(self, name):
        target = self.cwd_path / name
        if target in self.directories or target in self.files:
            raise ftplib.error_perm("550 exists")
        self.directories.add(target)

    def rmd(self, name):
        self.directories.remove(self.cwd_path / name)

    def storbinary(self, command, stream):
        self.files[self.cwd_path / command.removeprefix("STOR ")] = stream.read()

    def retrbinary(self, command, callback):
        callback(self.files[self.cwd_path / command.removeprefix("RETR ")])

    def rename(self, source, target):
        self.files[self.cwd_path / target] = self.files.pop(self.cwd_path / source)

    def delete(self, name):
        del self.files[self.cwd_path / name]


class FtpsStageTests(unittest.TestCase):
    def setUp(self):
        # Never contact the live production HTTPS host during offline FakeFtp tests.
        patcher = patch.object(staging, "open_https_connection", side_effect=OSError("offline test"))
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_https_verification_uses_the_same_application_prefix(self):
        response = io.BytesIO(b"index")
        response.status = 200
        with patch.object(staging, "open_https_connection") as factory:
            connection = factory.return_value
            connection.getresponse.return_value = response
            staging.verify_https("/repo/summary.idx", hashlib.sha256(b"index").digest(), 5)
        connection.request.assert_called_once_with(
            "GET", "/disk-view/repo/summary.idx", headers={"Cache-Control": "no-cache"}
        )

    def publication(self, root):
        repo = root / "repo"
        (repo / "objects/ab").mkdir(parents=True)
        (repo / "summaries").mkdir()
        (repo / "config").write_bytes(b"config")
        (repo / "objects/ab/object.filez").write_bytes(b"object")
        (repo / "summaries/index.idx.sig").write_bytes(b"signature")
        (repo / "summary.idx").write_bytes(b"new-index")
        (root / "de.magynhard.DiskView.flatpakref").write_bytes(b"descriptor")
        return root

    def test_stages_only_data_and_is_idempotent(self):
        with tempfile.TemporaryDirectory() as directory:
            public = self.publication(Path(directory))
            ftp = FakeFtp()
            ftp.directories.update((APP_ROOT, APP_ROOT / "repo", PurePosixPath("/repo")))
            ftp.files[APP_ROOT / "repo/summary.idx"] = b"old-index"
            ftp.files[APP_ROOT / staging.DESCRIPTOR] = b"old-descriptor"
            unrelated = PurePosixPath("/repo/summary.idx")
            ftp.files[unrelated] = b"unrelated-index"
            files = staging.publication_files(public)
            staging.stage(ftp, public, files)
            staging.stage(ftp, public, files)
            self.assertEqual(ftp.files[APP_ROOT / "repo/summary.idx"], b"old-index")
            self.assertEqual(ftp.files[APP_ROOT / staging.DESCRIPTOR], b"old-descriptor")
            self.assertEqual(ftp.files[APP_ROOT / "repo/objects/ab/object.filez"], b"object")
            self.assertEqual({p for p in ftp.files if not p.is_relative_to(APP_ROOT)}, {unrelated})
            self.assertEqual(ftp.files[unrelated], b"unrelated-index")
            self.assertNotIn(APP_ROOT / staging.LOCK, ftp.directories)

    def test_conflicting_remote_object_is_never_overwritten(self):
        with tempfile.TemporaryDirectory() as directory:
            public = self.publication(Path(directory))
            ftp = FakeFtp()
            ftp.directories.update(APP_ROOT / p for p in ("", "repo", "repo/objects", "repo/objects/ab"))
            target = APP_ROOT / "repo/objects/ab/object.filez"
            ftp.files[target] = b"different"
            with self.assertRaisesRegex(RuntimeError, "differs"):
                staging.stage(ftp, public, staging.publication_files(public))
            self.assertEqual(ftp.files[target], b"different")
            self.assertNotIn(APP_ROOT / staging.LOCK, ftp.directories)

    def test_existing_lock_blocks_staging(self):
        with tempfile.TemporaryDirectory() as directory:
            public = self.publication(Path(directory))
            ftp = FakeFtp()
            ftp.directories.update((APP_ROOT, APP_ROOT / staging.LOCK))
            with self.assertRaises(ftplib.error_perm):
                staging.stage(ftp, public, staging.publication_files(public))
            self.assertEqual(ftp.files, {})

    def test_failed_upload_verification_removes_temporary_file(self):
        class CorruptingFtp(FakeFtp):
            def storbinary(self, command, stream):
                super().storbinary(command, io.BytesIO(b"corrupted"))

        with tempfile.TemporaryDirectory() as directory:
            public = self.publication(Path(directory))
            ftp = CorruptingFtp()
            with self.assertRaisesRegex(RuntimeError, "verification"):
                staging.stage(ftp, public, staging.publication_files(public))
            self.assertFalse(any(p.name.startswith("disk-view-upload-") for p in ftp.files))
            self.assertNotIn(APP_ROOT / staging.LOCK, ftp.directories)

    def test_missing_index_fails_before_upload(self):
        with tempfile.TemporaryDirectory() as directory:
            public = self.publication(Path(directory))
            (public / "repo/summary.idx").unlink()
            with self.assertRaisesRegex(ValueError, "metadata"):
                staging.publication_files(public)

    def test_activation_checks_https_before_publishing(self):
        with tempfile.TemporaryDirectory() as directory:
            public = self.publication(Path(directory))
            ftp = FakeFtp()
            files = staging.publication_files(public)
            staging.stage(ftp, public, files)

            def verify(path, digest, size):
                content = ftp.files[APP_ROOT / path.lstrip("/")]
                self.assertEqual(len(content), size)
                self.assertEqual(hashlib.sha256(content).digest(), digest)

            with patch.object(staging, "verify_https", side_effect=verify):
                staging.activate(ftp, public, files, "none", "1.0.0")
            self.assertEqual(ftp.files[APP_ROOT / "repo/summary.idx"], b"new-index")
            self.assertEqual(ftp.files[APP_ROOT / staging.DESCRIPTOR], b"descriptor")
            self.assertTrue(all(p.is_relative_to(APP_ROOT) for p in ftp.files))
            self.assertNotIn(APP_ROOT / staging.LOCK, ftp.directories)

    def test_activation_refuses_changed_index_or_descriptor(self):
        with tempfile.TemporaryDirectory() as directory:
            public = self.publication(Path(directory))
            ftp = FakeFtp()
            files = staging.publication_files(public)
            staging.stage(ftp, public, files)
            index = APP_ROOT / "repo/summary.idx"
            ftp.files[index] = b"old-index"
            with patch.object(staging, "verify_https"):
                with self.assertRaisesRegex(RuntimeError, "expected index"):
                    staging.activate(ftp, public, files, "none", "1.0.0")
                self.assertEqual(ftp.files[index], b"old-index")
                ftp.files[APP_ROOT / staging.DESCRIPTOR] = b"another-key"
                old_hash = hashlib.sha256(b"old-index").hexdigest()
                with self.assertRaisesRegex(RuntimeError, "descriptor differs"):
                    staging.activate(ftp, public, files, old_hash, "1.0.0")
            self.assertEqual(ftp.files[index], b"old-index")
            self.assertNotIn(APP_ROOT / staging.LOCK, ftp.directories)

    def test_https_verification_failure_does_not_activate(self):
        with tempfile.TemporaryDirectory() as directory:
            public = self.publication(Path(directory))
            ftp = FakeFtp()
            files = staging.publication_files(public)
            staging.stage(ftp, public, files)
            with patch.object(staging, "verify_https", side_effect=RuntimeError("mismatch")):
                with self.assertRaisesRegex(RuntimeError, "mismatch"):
                    staging.activate(ftp, public, files, "none", "1.0.0")
            self.assertNotIn(APP_ROOT / "repo/summary.idx", ftp.files)
            self.assertNotIn(APP_ROOT / staging.DESCRIPTOR, ftp.files)
            self.assertNotIn(APP_ROOT / staging.LOCK, ftp.directories)

    def test_index_may_be_active_if_https_fails_after_rename(self):
        with tempfile.TemporaryDirectory() as directory:
            public = self.publication(Path(directory))
            ftp = FakeFtp()
            files = staging.publication_files(public)
            staging.stage(ftp, public, files)

            def verify(path, digest, size):
                if path == "/repo/summary.idx":
                    raise RuntimeError("index not yet visible")

            with patch.object(staging, "verify_https", side_effect=verify):
                with self.assertRaisesRegex(RuntimeError, "not yet visible"):
                    staging.activate(ftp, public, files, "none", "1.0.0")
            self.assertEqual(ftp.files[APP_ROOT / "repo/summary.idx"], b"new-index")
            self.assertNotIn(APP_ROOT / staging.DESCRIPTOR, ftp.files)
            self.assertNotIn(APP_ROOT / staging.LOCK, ftp.directories)

    def test_activation_rejects_older_versions_and_interrupted_updates(self):
        with tempfile.TemporaryDirectory() as directory:
            public = self.publication(Path(directory))
            ftp = FakeFtp()
            files = staging.publication_files(public)
            staging.stage(ftp, public, files)
            with patch.object(staging, "verify_https"):
                staging.activate(ftp, public, files, "none", "2.0.0")
                index_path = APP_ROOT / "repo/summary.idx"
                current = hashlib.sha256(ftp.files[index_path]).hexdigest()
                with self.assertRaisesRegex(RuntimeError, "older"):
                    staging.activate(ftp, public, files, current, "1.9.9")
                ftp.files[index_path] = b"incomplete-update"
                changed = hashlib.sha256(b"incomplete-update").hexdigest()
                with self.assertRaisesRegex(RuntimeError, "manual recovery"):
                    staging.activate(ftp, public, files, changed, "2.0.1")
            self.assertEqual(ftp.files[index_path], b"incomplete-update")

    def test_same_release_cannot_replace_index_with_different_content(self):
        with tempfile.TemporaryDirectory() as directory:
            public = self.publication(Path(directory))
            ftp = FakeFtp()
            files = staging.publication_files(public)
            staging.stage(ftp, public, files)
            with patch.object(staging, "verify_https"):
                staging.activate(ftp, public, files, "none", "1.0.0")
                index = APP_ROOT / "repo/summary.idx"
                current = hashlib.sha256(ftp.files[index]).hexdigest()
                (public / "repo/summary.idx").write_bytes(b"different-index")
                with self.assertRaisesRegex(RuntimeError, "changed version"):
                    staging.activate(ftp, public, files, current, "1.0.0")
            self.assertEqual(ftp.files[index], b"new-index")


class KeepAliveHandler(http.server.SimpleHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format, *args):
        pass


class CountingFakeFtp(FakeFtp):
    def __init__(self):
        super().__init__()
        self.mlsd_calls = []
        self.stor_calls = []

    def mlsd(self):
        self.mlsd_calls.append(self.cwd_path.as_posix())
        return super().mlsd()

    def storbinary(self, command, stream):
        self.stor_calls.append(self.cwd_path / command.removeprefix("STOR "))
        return super().storbinary(command, stream)

    def voidcmd(self, cmd):
        return "200 OK"


class FtpsOptimizationTests(unittest.TestCase):
    def _build_publication(self, root: Path, files_map: dict[str, bytes]) -> Path:
        pub = root / "publication"
        repo = pub / "repo"
        (repo / "objects").mkdir(parents=True)
        (repo / "summaries").mkdir(parents=True)
        (repo / "summary.idx").write_bytes(b"index-bytes")
        (pub / staging.DESCRIPTOR).write_text("[Flatpak Ref]\nName=de.magynhard.DiskView\n")
        for rel, content in files_map.items():
            target = repo / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(content)
        return pub

    def test_https_precheck_reuses_keep_alive_skips_matching_and_rejects_mismatch(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            files_map = {"config": b"[core]\nmode=archive\n", "summaries/abc.sig": b"sig-data"}
            for i in range(18):
                files_map[f"objects/{i:02x}/obj{i}.filez"] = f"payload-{i}".encode()
            missing_rels = {"objects/fa/new1.filez", "objects/fa/new2.filez", "objects/fb/new3.filez"}
            for rel in missing_rels:
                files_map[rel] = f"new-{rel}".encode()

            pub = self._build_publication(root, files_map)
            files = staging.publication_files(pub)
            digests = {path: staging.local_digest(path) for path in files}

            web_root = root / "web"
            app_web_repo = web_root / staging.APP_ROOT.lstrip("/") / "repo"
            for rel, content in files_map.items():
                if rel in missing_rels:
                    continue
                target = app_web_repo / rel
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(content)

            handler = functools.partial(KeepAliveHandler, directory=str(web_root))
            server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            opened = []

            def fake_conn():
                conn = http.client.HTTPConnection("127.0.0.1", server.server_port, timeout=10)
                opened.append(conn)
                return conn

            try:
                with patch.object(staging, "open_https_connection", side_effect=fake_conn):
                    pending = staging.filter_files_needing_stage(pub, files, digests, max_workers=4)
                    pending_rels = {p.relative_to(pub / "repo").as_posix() for p in pending}
                    self.assertEqual(pending_rels, missing_rels)
                    self.assertLessEqual(len(opened), 1 + 4 + len(missing_rels))

                    opened.clear()
                    matching_items = [
                        ("/repo/" + p.relative_to(pub / "repo").as_posix(), digests[p], p.stat().st_size)
                        for p in files
                        if p.relative_to(pub / "repo").as_posix() not in missing_rels
                    ]
                    with staging.HTTPSVerifierPool(max_workers=4) as pool:
                        pool.verify_all(matching_items)
                    self.assertLessEqual(len(opened), 4)

                    (app_web_repo / "objects/00/obj0.filez").write_bytes(b"corrupted")
                    with self.assertRaisesRegex(RuntimeError, "differs"):
                        staging.filter_files_needing_stage(pub, files, digests, max_workers=4)

                    (app_web_repo / "config").unlink()
                    opened.clear()
                    all_pending = staging.filter_files_needing_stage(pub, files, digests, max_workers=4)
                    self.assertEqual(all_pending, files)
                    self.assertEqual(len(opened), 1)
            finally:
                server.shutdown()
                thread.join()
                server.server_close()

    def test_stage_caches_directories_and_uploads_only_missing_files(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            files_map = {
                "config": b"[core]\nmode=archive\n",
                "summaries/s1": b"summary-1",
                "objects/aa/existing1.filez": b"keep-1",
                "objects/aa/new1.filez": b"upload-1",
                "objects/aa/new2.filez": b"upload-2",
                "objects/bb/new3.filez": b"upload-3",
                "objects/bb/new4.filez": b"upload-4",
            }
            pub = self._build_publication(root, files_map)
            files = staging.publication_files(pub)

            web_root = root / "web"
            remote_repo = web_root / staging.APP_ROOT.lstrip("/") / "repo"
            ftp = CountingFakeFtp()
            ftp.directories.update(APP_ROOT / p for p in ("", "repo", "repo/summaries", "repo/objects", "repo/objects/aa"))
            for rel in ("config", "summaries/s1", "objects/aa/existing1.filez"):
                target = remote_repo / rel
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(files_map[rel])
                ftp.files[APP_ROOT / "repo" / rel] = files_map[rel]

            handler = functools.partial(KeepAliveHandler, directory=str(web_root))
            server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()

            try:
                with (
                    patch.object(
                        staging,
                        "open_https_connection",
                        side_effect=lambda: http.client.HTTPConnection("127.0.0.1", server.server_port, timeout=10),
                    ),
                    patch("sys.stdout", io.StringIO()),
                ):
                    staging.stage(ftp, pub, files)

                self.assertEqual(len(ftp.stor_calls), 4)
                self.assertEqual(ftp.mlsd_calls.count("/disk-view/repo/objects"), 1)
                self.assertEqual(ftp.mlsd_calls.count("/disk-view/repo"), 1)
                self.assertNotIn(APP_ROOT / staging.LOCK, ftp.directories)
                for rel, expected in files_map.items():
                    self.assertEqual(ftp.files[APP_ROOT / "repo" / rel], expected)
            finally:
                server.shutdown()
                thread.join()
                server.server_close()


if __name__ == "__main__":
    unittest.main()
