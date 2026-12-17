import tempfile
from pathlib import Path
import unittest
import subprocess


def migrate(root, apply=False, rollback=False):
    command = ". ./ops/lib/Issue225Migration.ps1; Invoke-CPAStreamingMigration -Root '" + str(root).replace("'", "''") + "'"
    if apply:
        command += " -Apply"
    if rollback:
        command += " -Rollback"
    return subprocess.check_output(["powershell.exe", "-NoProfile", "-Command", "$ErrorActionPreference='Stop';" + command],
                                   cwd=Path(__file__).resolve().parents[2], text=True).strip()


class TestMigration(unittest.TestCase):
    def test_preserve_and_restore(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            live = root / "runtime/CPA-Core/config.yaml"
            before = root / ".runtime/issue224/rollback/config.yaml"
            live.parent.mkdir(parents=True)
            before.parent.mkdir(parents=True)
            original = b"plugins:\n  configs:\n    cpa-credential-opencode:\n      enabled: true\n    cpa-credential-qwen:\n      enabled: true\n"
            snapshot = original.replace(b'opencode:\n', b'opencode:\n      aggregate-chat-models: ["grok-4.7", "kimi-k3.1-pro", "minimax-m4"]\n')
            snapshot = snapshot.replace(b'qwen:\n', b'qwen:\n      aggregate-chat-models: ["glm-5.4", "deepseek-v4.1-flash", "qwen4-max"]\n')
            live.write_bytes(snapshot)
            self.assertEqual(migrate(root, True), "preserved-unverified")
            before.write_bytes(original)
            for variant in (snapshot.replace(b"glm-5.4", b"manual"),
                            snapshot.replace(b'["grok-4.7", "kimi-k3.1-pro", "minimax-m4"]', b"[]"),
                            snapshot + b"# edited\n"):
                live.write_bytes(variant)
                self.assertEqual(migrate(root, True), "preserved-manual")
                self.assertEqual(live.read_bytes(), variant)
            live.write_bytes(snapshot)
            self.assertEqual(migrate(root), "eligible")
            self.assertEqual(live.read_bytes(), snapshot)
            self.assertEqual(migrate(root, True), "migrated")
            self.assertEqual(migrate(root, True), "unchanged")
            self.assertEqual(live.read_bytes(), original)
            self.assertEqual(migrate(root, True, True), "restored")
            self.assertEqual(live.read_bytes(), snapshot)


if __name__ == "__main__":
    unittest.main()
