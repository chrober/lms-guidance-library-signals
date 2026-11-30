import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / 'scripts' / 'native_release_pin.py'


class NativeReleasePinTests(unittest.TestCase):
    def run_pin(self, text, override=''):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / 'SOURCE.md'
            source.write_text(text, encoding='utf-8')
            return subprocess.run([sys.executable, str(SCRIPT), str(source), override],
                                  capture_output=True, text=True)

    def test_reads_declared_release_and_commit(self):
        commit = 'a' * 40
        result = self.run_pin(f'- Native release: `v0.3.5`\n- Native commit: `{commit}`\n')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), f'v0.3.5 {commit}')

    def test_rejects_override_that_disagrees_with_pin(self):
        result = self.run_pin(f'- Native release: `v0.3.5`\n- Native commit: `{"a" * 40}`\n', 'v0.3.4')
        self.assertNotEqual(result.returncode, 0)

    def test_rejects_missing_or_ambiguous_pins(self):
        self.assertNotEqual(self.run_pin('- Native release: `v0.3.5`\n').returncode, 0)
        result = self.run_pin(f'- Native release: `v0.3.5`\n- Native release: `v0.3.4`\n- Native commit: `{"a" * 40}`\n')
        self.assertNotEqual(result.returncode, 0)

    def test_release_workflow_uses_pin_and_checks_tag_commit(self):
        workflow = (ROOT / '.github/workflows/release.yml').read_text(encoding='utf-8')
        self.assertIn('scripts/native_release_pin.py', workflow)
        self.assertIn('"$commit" = "$NATIVE_COMMIT"', workflow)
        self.assertNotIn('native_release="${NATIVE_RELEASE_INPUT:-v0.3.4}"', workflow)


if __name__ == '__main__':
    unittest.main()
