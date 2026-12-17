import importlib.util
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("release", Path(__file__).resolve().parents[1] / "scripts/release.py")
release = importlib.util.module_from_spec(spec)
spec.loader.exec_module(release)


class Parsing(unittest.TestCase):
    def test_headers(self):
        self.assertEqual(release.parse_commit("feat(cloud): sync (#12)", ""), ("feat", "cloud", "sync (#12)", False))
        self.assertEqual(release.parse_commit("fix!: drop old format", ""), ("fix", None, "drop old format", True))
        self.assertEqual(release.parse_commit("chore: x", "BREAKING CHANGE: y"), ("chore", None, "x", True))
        self.assertIsNone(release.parse_commit("Merge pull request #7 from x", ""))
        self.assertIsNone(release.parse_commit("Fix things", ""))

    def test_bump(self):
        c = lambda t, b=False: (t, None, "s", b)
        self.assertIsNone(release.bump((4, 4, 0), [c("docs"), c("ci"), c("chore")]))
        self.assertEqual(release.bump((4, 4, 0), [c("fix"), c("docs")]), (4, 4, 1))
        self.assertEqual(release.bump((4, 4, 0), [c("fix"), c("feat")]), (4, 5, 0))
        self.assertEqual(release.bump((4, 4, 0), [c("feat"), c("docs", True)]), (5, 0, 0))

    def test_notes(self):
        text = release.notes([("feat", "ui", "a", False), ("fix", None, "b", False), ("docs", None, "c", False), ("feat", None, "d", True)], "T")
        self.assertIn("### Breaking Changes\n\n- d", text)
        self.assertIn("### Features\n\n- **ui:** a", text)
        self.assertIn("### Bug Fixes\n\n- b", text)
        self.assertNotIn("- c", text)
        self.assertIn("### Other Changes\n\n- e", release.notes([("other", None, "e", False)], "T"))


class Planning(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.cwd = os.getcwd()
        os.chdir(self.tmp.name)
        for args in (["init", "-q", "-b", "main"], ["config", "user.email", "t@t"], ["config", "user.name", "t"], ["config", "commit.gpgsign", "false"], ["config", "tag.gpgsign", "false"]):
            subprocess.run(["git", *args], check=True)
        self.commit("feat: first")
        subprocess.run(["git", "tag", "v4.4.0"], check=True)

    def tearDown(self):
        os.chdir(self.cwd)
        self.tmp.cleanup()

    def commit(self, message):
        subprocess.run(["git", "commit", "-q", "--allow-empty", "-m", message], check=True)

    def test_rc_sequence(self):
        self.assertEqual(release.plan_rc("HEAD")["release"], "false")
        self.commit("docs: only docs")
        self.assertEqual(release.plan_rc("HEAD")["release"], "false")
        self.commit("fix: bug")
        plan = release.plan_rc("HEAD")
        self.assertEqual((plan["tag"], plan["version"]), ("v4.4.1-rc.1", "4.4.1"))
        subprocess.run(["git", "tag", plan["tag"]], check=True)
        self.assertEqual(release.plan_rc("HEAD")["release"], "false")
        self.commit("feat: thing")
        plan = release.plan_rc("HEAD")
        self.assertEqual(plan["tag"], "v4.5.0-rc.1")
        self.assertIn("thing", plan["notes_body"])
        self.assertNotIn("bug", plan["notes_body"])
        subprocess.run(["git", "tag", plan["tag"]], check=True)
        self.commit("fix: another")
        self.assertEqual(release.plan_rc("HEAD")["tag"], "v4.5.0-rc.2")

    def test_rc_force_releases_non_conventional_commits(self):
        self.commit("feat: thing")
        subprocess.run(["git", "tag", "v4.5.0-rc.1"], check=True)
        self.assertEqual(release.plan_rc("HEAD", force=True)["release"], "false")
        self.commit("Own focus ring (#168)")
        self.commit("chore: tidy")
        self.assertEqual(release.plan_rc("HEAD")["release"], "false")
        plan = release.plan_rc("HEAD", force=True)
        self.assertEqual((plan["tag"], plan["version"]), ("v4.5.0-rc.2", "4.5.0"))
        self.assertIn("### Other Changes\n\n- Own focus ring (#168)", plan["notes_body"])
        self.assertNotIn("tidy", plan["notes_body"])
        subprocess.run(["git", "tag", "v4.5.0"], check=True)
        self.commit("Polish")
        self.assertEqual(release.plan_rc("HEAD", force=True)["tag"], "v4.5.1-rc.1")

    def test_staging_version_follows_nearest_tag(self):
        plan = release.plan_staging("HEAD")
        self.assertEqual((plan["release"], plan["tag"], plan["version"]), ("true", "staging", "4.4.0"))
        self.commit("feat: next")
        subprocess.run(["git", "tag", "v4.5.0-rc.3"], check=True)
        self.commit("fix: more")
        self.assertEqual(release.plan_staging("HEAD")["version"], "4.5.0")

    def test_hotfix_patches_latest_stable_from_branch(self):
        subprocess.run(["git", "tag", "v4.5.0"], check=True)
        for message in ("feat: unfinished", "feat: another", "fix: bug"):
            self.commit(message)
        fix = self.head()
        subprocess.run(["git", "switch", "-q", "-c", "release/4.5", "v4.5.0"], check=True)
        self.assertEqual(release.plan_hotfix("HEAD", "main")["release"], "false")
        subprocess.run(["git", "cherry-pick", "-x", "--allow-empty", "--keep-redundant-commits", fix], check=True, capture_output=True)
        plan = release.plan_hotfix("HEAD", "main")
        self.assertEqual((plan["release"], plan["tag"], plan["version"], plan["build"]), ("true", "v4.5.1", "4.5.1", "2"))
        self.assertIn("bug", plan["notes_body"])
        self.assertNotIn("unfinished", plan["notes_body"])
        subprocess.run(["git", "tag", plan["tag"]], check=True)
        self.assertEqual(release.plan_hotfix("HEAD", "main")["release"], "false")
        # The next RC from main continues from the hotfix version.
        subprocess.run(["git", "switch", "-q", "main"], check=True)
        self.assertEqual(release.plan_rc("HEAD")["tag"], "v4.6.0-rc.1")

    def test_hotfix_rejects_older_line_and_breaking(self):
        subprocess.run(["git", "switch", "-q", "-c", "release/4.4"], check=True)
        subprocess.run(["git", "switch", "-q", "main"], check=True)
        self.commit("feat: next")
        subprocess.run(["git", "tag", "v4.5.0"], check=True)
        self.commit("feat: more")
        subprocess.run(["git", "switch", "-q", "release/4.4"], check=True)
        self.commit("fix: old line")
        self.assertIn("latest stable", release.plan_hotfix("HEAD", "main")["reason"])
        subprocess.run(["git", "switch", "-q", "main"], check=True)
        self.commit("fix!: breaking")
        breaking = self.head()
        subprocess.run(["git", "switch", "-q", "-c", "release/4.5", "v4.5.0"], check=True)
        self.pick(breaking)
        self.assertIn("breaking", release.plan_hotfix("HEAD", "main")["reason"])

    def test_hotfix_requires_branch_from_tag_and_picks_from_main(self):
        subprocess.run(["git", "tag", "v4.5.0"], check=True)
        self.commit("feat: unfinished")
        subprocess.run(["git", "tag", "v4.6.0-rc.1"], check=True)
        for _ in range(5):
            self.commit("fix: later")
        fix = self.head()
        subprocess.run(["git", "switch", "-q", "-c", "release/wrong", "v4.6.0-rc.1"], check=True)
        self.pick(fix)
        self.assertIn("cut it from v4.5.0", release.plan_hotfix("HEAD", "main")["reason"])
        subprocess.run(["git", "switch", "-q", "-c", "release/4.5", "v4.5.0"], check=True)
        self.commit("fix: only here")
        self.assertIn("not cherry-picked", release.plan_hotfix("HEAD", "main")["reason"])

    def test_promote_skips_rc_without_hotfix(self):
        subprocess.run(["git", "tag", "v4.5.0"], check=True)
        self.commit("feat: next")
        subprocess.run(["git", "tag", "v4.6.0-rc.1"], check=True)
        self.commit("fix: bug")
        fix = self.head()
        subprocess.run(["git", "tag", "v4.6.0-rc.2"], check=True)
        subprocess.run(["git", "switch", "-q", "-c", "release/4.5", "v4.5.0"], check=True)
        self.pick(fix)
        subprocess.run(["git", "tag", "v4.5.1"], check=True)
        self.assertEqual(release.missing_hotfixes("v4.5.1", "v4.6.0-rc.1"), [fix])
        self.assertEqual(release.missing_hotfixes("v4.5.1", "v4.6.0-rc.2"), [])
        self.assertEqual(release.missing_hotfixes("v4.5.0", "v4.6.0-rc.1"), [])

    def test_rc_replanned_when_hotfix_takes_its_version(self):
        subprocess.run(["git", "tag", "v4.5.0"], check=True)
        self.commit("fix: shipped")
        fix = self.head()
        self.commit("fix: stranded")
        subprocess.run(["git", "tag", "v4.5.1-rc.1"], check=True)
        for _ in range(3):
            self.commit("docs: noise")
        subprocess.run(["git", "tag", "-d", "v4.5.1-rc.1"], check=True, capture_output=True)
        subprocess.run(["git", "tag", "v4.5.1-rc.1"], check=True)
        subprocess.run(["git", "switch", "-q", "-c", "release/4.5", "v4.5.0"], check=True)
        self.pick(fix)
        subprocess.run(["git", "tag", "v4.5.1"], check=True)
        subprocess.run(["git", "switch", "-q", "main"], check=True)
        plan = release.plan_rc("HEAD")
        self.assertEqual(plan["tag"], "v4.5.2-rc.1")
        self.assertIn("stranded", plan["notes_body"])

    def head(self):
        return subprocess.run(["git", "rev-parse", "HEAD"], check=True, capture_output=True, text=True).stdout.strip()

    def pick(self, commit):
        subprocess.run(["git", "cherry-pick", "-x", "--allow-empty", "--keep-redundant-commits", commit], check=True, capture_output=True)

    def test_hotfix_build_must_stay_below_main(self):
        subprocess.run(["git", "tag", "v4.5.0"], check=True)
        self.commit("fix: bug")
        fix = self.head()
        subprocess.run(["git", "switch", "-q", "-c", "release/4.5", "v4.5.0"], check=True)
        self.pick(fix)
        self.assertIn("not below", release.plan_hotfix("HEAD", "main")["reason"])

    def test_only_notarized_tags_can_be_promoted(self):
        self.assertFalse(release.notarized("v4.4.0"))
        os.mkdir("scripts")
        Path("scripts/package-dmg.sh").write_text("")
        subprocess.run(["git", "add", "scripts"], check=True)
        self.commit("feat: notarize")
        subprocess.run(["git", "tag", "v4.5.0-rc.1"], check=True)
        self.assertTrue(release.notarized("v4.5.0-rc.1"))


unittest.main()
