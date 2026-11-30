#!/usr/bin/env python3
"""Exercise the standalone helper against scratch workflows repositories."""

import os
from pathlib import Path
import stat
import subprocess
import tempfile
import unittest


HELPER = Path(__file__).resolve().parents[2] / "bin/workspace-standard"
DAG = b"catchup_window: \"\"\nsteps:\n  - name: hello\n    command: echo hi\n"
HEADER = b"# Copied from workflows main. Local edits are overwritten.\n"


class WorkspaceStandardTests(unittest.TestCase):
    def setUp(self):
        self.scratch = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.remote = self.scratch / "remote.git"
        self.seed = self.scratch / "seed"
        self.repo = self.scratch / "workspace.git"
        self.dags = self.scratch / "local" / "dags"
        self.installed = self.dags / "_standard"
        self.marker = self.installed / ".commit"
        self.dags.mkdir(parents=True)
        self.git("init", "-q", "--bare", "-b", "main", self.remote)
        self.git("init", "-q", "-b", "main", self.seed)
        self.git("-C", self.seed, "remote", "add", "origin", self.remote)
        (self.seed / "bin").mkdir()
        (self.seed / "bin/workspace-standard").write_bytes(HELPER.read_bytes())
        self.first = self.publish()
        self.git("clone", "-q", "--bare", self.remote, self.repo)
        self.script = self.scratch / "workspace-standard"
        self.script.write_bytes(self.git("-C", self.repo, "show", f"{self.first}:bin/workspace-standard"))
        self.script.chmod(0o755)
        self.env = {
            **os.environ,
            "WORKSPACE_STANDARD_REPO": str(self.repo),
            "WORKSPACE_STANDARD_DAGS": str(self.dags),
            "TMPDIR": str(self.scratch),
        }

    def git(self, *args, check=True):
        return subprocess.run(
            ["git", "-c", "user.name=test", "-c", "user.email=test@example.com", *args],
            check=check,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        ).stdout

    def publish(self):
        self.git("-C", self.seed, "add", "-A")
        self.git("-C", self.seed, "commit", "-qm", "scratch workflows")
        self.git("-C", self.seed, "push", "-q", "origin", "main")
        return self.git("-C", self.seed, "rev-parse", "HEAD").decode().strip()

    def standard(self, name, content=DAG):
        path = self.seed / "standard" / f"{name}.yml"
        path.parent.mkdir(exist_ok=True)
        path.write_bytes(content)
        return path

    def fetch(self):
        self.git("-C", self.repo, "fetch", "-q", "origin", "main")

    def run_helper(self, code, *args):
        result = subprocess.run(
            [self.script, *args], cwd=self.scratch, env=self.env, capture_output=True, text=True
        )
        self.assertEqual(result.returncode, code, result.stdout + result.stderr)
        return result

    def list_dags(self):
        config = self.scratch / "dagu.yml"
        config.write_text(
            f"paths:\n  dags_dir: {self.dags}\n"
            "auth:\n  mode: none\n"
            "dag_discovery:\n  recursive: true\n"
        )
        return subprocess.run(
            ["dagu", "ls", "--dagu-home", self.scratch / "dagu", "--config", config],
            cwd=self.scratch, env=self.env, capture_output=True, text=True, check=True,
        )

    def fingerprint(self, folder):
        return {
            str(path.relative_to(folder)): (
                path.stat().st_mtime_ns, path.stat().st_ino, path.read_bytes(),
            )
            for path in folder.rglob("*")
            if path.is_file()
        }

    def test_copies_changes_removes_and_preserves_strays_from_temporary_script(self):
        first = self.standard("standard-one")
        self.standard("standard-two")
        before = self.publish()
        self.fetch()
        self.script.write_bytes(self.git("-C", self.repo, "show", f"{before}:bin/workspace-standard"))
        workspace_file = self.dags / "workspace.yml"
        workspace_file.write_bytes(DAG)
        untouched = self.fingerprint(self.dags)

        self.run_helper(0, "sync", before)
        self.assertEqual((self.installed / first.name).read_bytes(), HEADER + DAG)
        self.assertEqual((self.installed / "standard-two.yml").read_bytes(), HEADER + DAG)
        self.assertEqual(self.marker.read_text(), f"{before}\n")

        stray = self.installed / "notes.yml"
        stray.write_text("# local note\n")
        stray_before = stray.stat()
        changed = DAG.replace(b"echo hi", b"echo goodbye")
        first.write_bytes(changed)
        (first.parent / "standard-two.yml").unlink()
        self.standard("standard-three")
        after = self.publish()
        self.fetch()

        self.run_helper(0, "sync", before)
        self.assertEqual((self.installed / first.name).read_bytes(), HEADER + DAG)
        self.assertEqual(self.marker.read_text(), f"{before}\n")

        output = self.run_helper(0, "sync", after)
        self.assertIn(f"leaving unexpected entry {stray}", output.stderr)
        self.assertEqual((self.installed / first.name).read_bytes(), HEADER + changed)
        self.assertFalse((self.installed / "standard-two.yml").exists())
        self.assertEqual((self.installed / "standard-three.yml").read_bytes(), HEADER + DAG)
        self.assertEqual(self.marker.read_text(), f"{after}\n")
        self.assertEqual(stray.read_text(), "# local note\n")
        self.assertEqual(stray_before.st_mtime_ns, stray.stat().st_mtime_ns)
        self.assertEqual(untouched["workspace.yml"], self.fingerprint(self.dags)["workspace.yml"])

        same = self.fingerprint(self.installed)
        self.run_helper(0, "sync", after)
        self.assertEqual(self.fingerprint(self.installed), same)

        for path in first.parent.iterdir():
            path.unlink()
        empty = self.publish()
        self.fetch()
        self.run_helper(0, "sync", empty)
        self.assertEqual(sorted(p.name for p in self.installed.iterdir()), [".commit", stray.name])
        self.assertEqual(self.marker.read_text(), f"{empty}\n")

    def test_clashes_by_stem_declared_name_or_yaml_with_and_without_copies(self):
        local = self.dags / "nested"
        local.mkdir()
        for name in ("stem", "declared", "yaml", "declared-yaml", "kept", "renamed", "broken"):
            self.standard(f"standard-{name}")
        head = self.publish()
        self.fetch()
        cases = {
            "standard-stem.yml": ("standard-stem", DAG),
            "other.yml": ("standard-declared", b'name: " standard-declared "\n' + DAG),
            "standard-yaml.yaml": ("standard-yaml", DAG),
            "other-yaml.yaml": ("standard-declared-yaml", b"name: standard-declared-yaml\n" + DAG),
            "standard-renamed.yml": ("standard-renamed", b"name: workspace-renamed\n" + DAG),
            "standard-broken.yml": ("standard-broken", b"steps: [\n"),
        }
        for already_installed in (False, True):
            with self.subTest(already_installed=already_installed):
                for filename in cases:
                    (local / filename).unlink(missing_ok=True)
                if already_installed:
                    self.run_helper(0, "sync", head)
                    for name, _ in cases.values():
                        self.assertTrue((self.installed / f"{name}.yml").is_file())
                else:
                    self.assertFalse(self.installed.exists())
                for filename, (_, data) in cases.items():
                    (local / filename).write_bytes(data)

                if already_installed:
                    listing = self.list_dags()
                    for name in ("standard-renamed", "standard-broken"):
                        self.assertIn(f'duplicate DAG file name "{name}"', listing.stderr)
                    self.assertNotIn("workspace-renamed", listing.stdout.splitlines())

                local_before = self.fingerprint(local)
                for _ in range(2):
                    result = self.run_helper(1, "sync", head)
                    for filename, (name, _) in cases.items():
                        self.assertIn(f"{name} skipped for a clash with {local / filename}", result.stderr)
                        self.assertFalse((self.installed / f"{name}.yml").exists())
                    self.assertEqual((self.installed / "standard-kept.yml").read_bytes(), HEADER + DAG)
                    self.assertEqual(self.marker.read_text(), f"{head}\n")
                    self.assertEqual(self.fingerprint(local), local_before)

                status = self.run_helper(1, "status")
                for name, _ in cases.values():
                    self.assertIn(f"{name}: skipped for a clash", status.stdout)
                self.assertIn("standard-kept: copied", status.stdout)
                listing = self.list_dags()
                self.assertNotIn("duplicate DAG file name", listing.stderr)
                self.assertIn("workspace-renamed", listing.stdout.splitlines())
                self.assertIn("standard-broken", listing.stdout.splitlines())
                self.assertIn("standard-declared-yaml", listing.stdout.splitlines())

    def test_status_rejects_stale_marker_when_copies_match(self):
        self.standard("standard-one")
        applied = self.publish()
        self.fetch()
        self.run_helper(0, "sync", applied)

        (self.seed / "README.md").write_text("Changed documentation only.\n")
        head = self.publish()
        self.fetch()
        before = self.fingerprint(self.dags)
        status = self.run_helper(1, "status")
        self.assertIn(f"GitHub main: {head}\n", status.stdout)
        self.assertIn(f"Installed commit: {applied}\n", status.stdout)
        self.assertIn("standard-one: copied\n", status.stdout)
        self.assertEqual(self.fingerprint(self.dags), before)

    def test_sync_cleans_interrupted_writes_in_the_managed_directory(self):
        self.installed.mkdir()
        stale = self.installed / ".workspace-standard-abandoned"
        stale.write_bytes(b"unfinished copy")
        outside = self.dags / stale.name
        outside.write_bytes(b"workspace file")
        link = self.installed / ".workspace-standard-link"
        link.symlink_to(outside)

        self.run_helper(0, "sync", self.first)
        self.assertFalse(stale.exists())
        self.assertTrue(link.is_symlink())
        self.assertEqual(outside.read_bytes(), b"workspace file")

    def test_cli_distinguishes_bad_usage_from_unknown_remote(self):
        for args in [(), ("sync",), ("status", "extra")]:
            with self.subTest(args=args):
                result = self.run_helper(1, *args)
                self.assertIn("usage:", result.stderr)

    def test_status_reports_remote_head_missing_copies_and_unreachable_remote(self):
        first = self.standard("standard-one")
        installed_commit = self.publish()
        self.fetch()
        self.run_helper(0, "sync", installed_commit)
        current = self.run_helper(0, "status")
        self.assertIn(f"GitHub main: {installed_commit}", current.stdout)
        self.assertIn(f"Installed commit: {installed_commit}", current.stdout)
        self.assertIn("standard-one: copied\n", current.stdout)

        (self.installed / first.name).write_bytes(b"# local edit\n")
        self.assertIn("content differs", self.run_helper(1, "status").stdout)
        self.run_helper(0, "sync", installed_commit)

        self.standard("standard-two")
        remote_head = self.publish()
        self.assertNotEqual(installed_commit, remote_head)
        repo_before = self.fingerprint(self.repo)
        dags_before = self.fingerprint(self.dags)
        older = self.run_helper(1, "status")
        self.assertIn(f"GitHub main: {remote_head}", older.stdout)
        self.assertIn(f"Installed commit: {installed_commit}", older.stdout)
        self.assertIn("standard-one: copied\n", older.stdout)
        self.assertIn("standard-two: missing\n", older.stdout)
        self.assertEqual(self.fingerprint(self.repo), repo_before)
        self.assertEqual(self.fingerprint(self.dags), dags_before)

        self.fetch()
        self.run_helper(0, "sync", remote_head)
        changed = self.installed / "standard-two.yml"
        changed.unlink()
        self.assertIn("standard-two: missing\n", self.run_helper(1, "status").stdout)
        self.run_helper(0, "sync", remote_head)

        self.remote.rename(self.scratch / "offline.git")
        repo_before = self.fingerprint(self.repo)
        dags_before = self.fingerprint(self.dags)
        offline = self.run_helper(2, "status")
        self.assertIn("GitHub main: unknown", offline.stdout)
        self.assertIn(f"Installed commit: {remote_head}", offline.stdout)
        self.assertEqual(self.fingerprint(self.repo), repo_before)
        self.assertEqual(self.fingerprint(self.dags), dags_before)

    def test_sync_rejects_invalid_commit_and_keeps_the_owned_directory_boundary(self):
        self.standard("standard-one")
        head = self.publish()
        self.fetch()
        self.run_helper(0, "sync", head)
        before = self.fingerprint(self.installed)
        self.run_helper(1, "sync", "unknown-commit")
        self.assertEqual(self.fingerprint(self.installed), before)

        outside = self.scratch / "outside"
        self.installed.rename(outside)
        self.installed.symlink_to(outside, target_is_directory=True)
        self.run_helper(1, "sync", head)
        self.assertEqual(self.fingerprint(outside), before)

        self.installed.unlink()
        outside.rename(self.installed)
        path = self.installed / "standard-one.yml"
        path.rename(outside)
        path.symlink_to(outside)
        self.run_helper(1, "sync", head)
        self.assertTrue(stat.S_ISLNK(path.lstat().st_mode))
        self.assertEqual(outside.read_bytes(), HEADER + DAG)
        self.assertEqual(self.marker.read_text(), f"{head}\n")


if __name__ == "__main__":
    unittest.main(verbosity=2)
