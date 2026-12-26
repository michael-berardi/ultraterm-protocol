"""UTP is a neutral tool. Its shipped protocol, Clack source, scripts, examples and docs
carry no built-in model id, provider route or fallback choice and no person's, client's or
project's name: those belong in the operator's own configuration.
"""

import os
import re
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

MODEL_CHOICE = re.compile(
    r"gpt-[56][a-z0-9.-]*|deepseek[a-z0-9.-]*|opencode-go/|openrouter/|:exacto|"
    r"mimo-v[0-9][a-z0-9.-]*|glm-[0-9][a-z0-9.-]*|"
    r"claude-[a-z0-9.-]*-5-5|(haiku|sonnet|opus)[ -]?5[.-]5",
    re.IGNORECASE,
)

PERSONAL = re.compile(
    r"Mike|Berardi|Felix|Mouseia|Liberty Design|"
    r"libertydesign|/Users/",
    re.IGNORECASE,
)

OWN_URL = re.compile(
    r"(?:github\.com|raw\.githubusercontent\.com)/michael-berardi/ultraterm-protocol(?![\w-])|"
    r"api\.github\.com/repos/michael-berardi/ultraterm-protocol(?![\w-])|"
    r"github\.com/michael-berardi/clack(?![\w-])|"
    r"img\.shields\.io/github/[a-z/-]+/michael-berardi/ultraterm-protocol(?![\w-])"
)

PLACEHOLDER_OWNER = re.compile(
    r"https?://[^\s)\"'>]*(example-user|your-org|your-github-username|Alex/|OWNER|<owner>)"
)

ADAPTERS: tuple = ()
SHIPPED_DIRS = ("protocols", "src", "scripts", "examples", "docs")
SHIPPED_DOCS = ("README.md", "SECURITY.md", "PRIVACY.md", "CHANGELOG.md", "clack.toml")
SKIP_SUFFIXES = {".pyc", ".pyo", ".so", ".dylib"}


def shipped_files():
    for name in SHIPPED_DIRS:
        base = ROOT / name
        if not base.is_dir():
            continue
        for path in base.rglob("*"):
            if not path.is_file():
                continue
            rel = path.relative_to(ROOT)
            if any(part.startswith("__") or part.startswith(".") for part in rel.parts):
                continue
            if path.suffix in SKIP_SUFFIXES:
                continue
            yield path
    for name in SHIPPED_DOCS:
        doc = ROOT / name
        if doc.is_file():
            yield doc


def load_private_terms(path=None):
    path = Path(path) if path is not None else Path(
        os.environ.get("OSS_PRIVATE_TERMS", "~/.config/oss-audit/names.txt")
    ).expanduser()
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except FileNotFoundError:
        return None
    terms = [line.strip() for line in lines if line.strip() and not line.lstrip().startswith("#")]
    alternatives = []
    for term in terms:
        alternatives.append((r"(?<!\w)" if re.match(r"\w", term[0]) else "")
                            + re.escape(term)
                            + (r"(?!\w)" if re.match(r"\w", term[-1]) else ""))
    return re.compile("|".join(alternatives), re.IGNORECASE) if alternatives else None


def personal_files():
    yield from shipped_files()
    seen = set()
    for name in ("tests", "test", "Tests", "docs"):
        base = ROOT / name
        if not base.is_dir() or (base.stat().st_dev, base.stat().st_ino) in seen:
            continue
        seen.add((base.stat().st_dev, base.stat().st_ino))
        for path in base.rglob("*"):
            if (path.is_file() and not path.samefile(__file__)
                    and path.suffix not in SKIP_SUFFIXES):
                yield path


def scan_personal(pattern):
    hits = []
    if pattern is None:
        return hits
    for path in personal_files():
        rel = str(path.relative_to(ROOT))
        if rel in ADAPTERS or any(rel.endswith(a) for a in ADAPTERS):
            continue
        try:
            text = path.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            continue
        for number, line in enumerate(text.splitlines(), 1):
            if pattern.search(OWN_URL.sub("", line)):
                hits.append(f"{rel}:{number}")
    return hits


def scan(pattern):
    hits = []
    for path in shipped_files():
        rel = str(path.relative_to(ROOT))
        if rel in ADAPTERS or any(rel.endswith(a) for a in ADAPTERS):
            continue
        try:
            text = path.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            continue
        for number, line in enumerate(text.splitlines(), 1):
            if pattern.search(line):
                hits.append(f"{rel}:{number}: {line.strip()[:120]}")
    return hits


class NeutralityTests(unittest.TestCase):
    def test_shipped_files_ship_no_model_or_provider_choice(self):
        hits = scan(MODEL_CHOICE)
        self.assertEqual(hits, [], "Built-in model or provider choice in shipped files")

    def test_shipped_files_name_no_person_or_project(self):
        hits = scan_personal(PERSONAL) + scan_personal(load_private_terms())
        self.assertEqual(hits, [], "Personal or project name in shipped files")

    def test_readme_has_no_placeholder_owner_in_urls(self):
        text = (ROOT / "README.md").read_text(encoding="utf-8")
        self.assertEqual(PLACEHOLDER_OWNER.findall(text), [])

    def test_own_url_allowed_but_other_uses_fail(self):
        own = "https://github.com/michael-berardi/ultraterm-protocol/releases"
        api = "https://api.github.com/repos/michael-berardi/ultraterm-protocol/releases/latest"
        self.assertIsNone(PERSONAL.search(OWN_URL.sub("", own)))
        self.assertIsNone(PERSONAL.search(OWN_URL.sub("", api)))
        self.assertIsNotNone(PERSONAL.search(OWN_URL.sub("", "by michael-berardi")))
        self.assertIsNotNone(PERSONAL.search(OWN_URL.sub("", "github.com/michael-berardi/other")))

    def test_scan_actually_reads_the_shipped_files(self):
        files = list(shipped_files())
        names = {str(p.relative_to(ROOT)) for p in files}
        for expected in (
            "README.md",
            "PRIVACY.md",
            "protocols/v2.md",
            "src/main.cl",
            "src/update.cl",
            "scripts/install.sh",
            "examples/manager-delegate.sh",
        ):
            self.assertIn(expected, names)
        self.assertTrue(MODEL_CHOICE.search("gpt-5.5 and openrouter/auto"))
        self.assertTrue(PERSONAL.search("/Users/alex/thing"))


if __name__ == "__main__":
    unittest.main()
