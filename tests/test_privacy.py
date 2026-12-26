"""Privacy contract tests for UTP v3.0.0."""

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class PrivacyTests(unittest.TestCase):
    def test_readme_privacy_is_short_true_and_linked(self):
        text = (ROOT / "README.md").read_text(encoding="utf-8")
        m = re.search(r"## Privacy\n\n(.*?)\n\n## ", text, re.DOTALL)
        self.assertIsNotNone(m)
        section = m.group(1)
        lines = [l for l in section.splitlines() if l.strip()]
        self.assertGreaterEqual(len(lines), 3)
        self.assertLessEqual(len(lines), 6)
        self.assertIn("PRIVACY.md", section)
        self.assertIn("UTP_NO_UPDATE_CHECK=1", section)
        self.assertIn("utp update --auto off", section)

    def test_privacy_doc_documents_network_and_write_bounds(self):
        text = (ROOT / "PRIVACY.md").read_text(encoding="utf-8")
        self.assertIn("api.github.com/repos/michael-berardi/ultraterm-protocol/releases/latest", text)
        self.assertIn("256 KB", text)
        self.assertIn("0600", text)
        self.assertIn("utp update --auto off", text)

    def test_update_contract_marker_present(self):
        text = (ROOT / "docs/updates.md").read_text(encoding="utf-8")
        self.assertIn("<!-- update-contract: v1 -->", text)

    def test_no_telemetry_endpoints_in_clack_source(self):
        forbidden = ("mixpanel", "amplitude", "segment.io", "posthog", "sentry.io", "google-analytics")
        for path in (ROOT / "src").rglob("*.cl"):
            content = path.read_text(encoding="utf-8").lower()
            for term in forbidden:
                self.assertNotIn(term, content, f"{term} found in {path}")


if __name__ == "__main__":
    unittest.main()
