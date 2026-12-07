"""Documentation checks behind scripts/ci/check-docs.sh (Python 3 stdlib only).

Documents checked: README.md, README.it.md, CLAUDE.md, client/CLAUDE.md and
docs/**/*.md. Three checks:

1. A relative Markdown link outside fenced code points at an existing file.
2. A repo path cited in inline code or in a fenced block exists. Cited means
   it starts with scripts/, tests/, .github/, docker/, client/, docs/,
   contrib/ or is CONTROL.yaml, CHANGELOG.md or docker-compose.yml.
   Env files (.env, .env.example, ...) are never touched, not even to see
   whether they exist: a cited or linked .env* path is skipped. Placeholders (<...>, *, $, {...}, ...) and absolute paths on
   the Pi (/etc/, /opt/, /boot/, ...) are not repo paths and are skipped.
   docs/adr/ and docs/decisions/ are history: they name files that were
   deleted later or that live upstream, so only their links are checked.
3. Bilingual parity, as CLAUDE.md states it ("*.it.md mirror the English
   docs"): README.md, CONTRIBUTING.md and every docs/*.md have a *.it.md
   twin, and every such *.it.md has its English original. CLAUDE.md,
   CHANGELOG*.md, SECURITY.md, docs/adr/ and docs/decisions/ are English
   only. Only the presence of the twin is checked, not that the text is in
   sync.

Documents that are never opened: a document whose path has a sensitive
name (.env*, auth.json, credentials*, *secret*, *.pem, *.key; checked on the
file and on every directory above it) or that is a symlink, or sits under
one, is skipped before it is read and reported in the summary. A link could
otherwise make the check read a file outside the repository.

Documents generated from code: none exist today. scripts/dev/
regenerate-smoke-tones.sh generates audio fixtures (WAV), not Markdown. If a
generated document is added, regenerate it in scripts/ci/gate.sh and verify
it with `git diff --exit-code`.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path
from urllib.parse import unquote

ROOT_DOCS = ("README.md", "README.it.md", "CLAUDE.md", "client/CLAUDE.md")
TRANSLATED_ROOT_DOCS = ("README.md", "CONTRIBUTING.md")

PATH_PREFIXES = (
    "scripts/",
    "tests/",
    ".github/",
    "docker/",
    "client/",
    "docs/",
    "contrib/",
)
PATH_FILES = ("CONTROL.yaml", "CHANGELOG.md", "docker-compose.yml")
HISTORICAL_DIRS = ("docs/adr/", "docs/decisions/")
# Cited in the docs but not files of the repository: client/VERSION is written
# on the device when the SD card is prepared, client/Docker is an install mode.
NOT_PATHS = ("client/VERSION", "client/Docker")

FENCE_OPEN = re.compile(r"^\s*(`{3,}|~{3,})")
INLINE_CODE = re.compile(r"`([^`\n]+)`")
LINK = re.compile(r"\]\(\s*<?([^)\s>]+)>?(?:\s+\"[^\"]*\")?\s*\)")
LINK_DEFINITION = re.compile(r"^\s{0,3}\[[^\]]+\]:\s*<?(\S+?)>?\s*$")
SCHEME = re.compile(r"^[A-Za-z][A-Za-z0-9+.-]*:")
TREE_DRAWING = re.compile("[│├└─]")
SHELL_COMMENT = re.compile(r"(^|\s)#.*$")
FILE_EXTENSION = re.compile(r"\.[A-Za-z0-9]+$")
PLACEHOLDER_CHARS = frozenset("<>*$%|\\{}")
LINK_PLACEHOLDER_CHARS = frozenset("<>*${}")


def classify_lines(text):
    """Yield (line number, line, inside a fenced block); fence lines are dropped."""
    fence_char = ""
    for number, line in enumerate(text.splitlines(), start=1):
        stripped = line.strip()
        if fence_char:
            if len(stripped) >= 3 and set(stripped) == {fence_char}:
                fence_char = ""
            else:
                yield number, line, True
            continue
        opening = FENCE_OPEN.match(line)
        if opening:
            fence_char = opening.group(1)[0]
            continue
        yield number, line, False


def link_targets(line):
    scrubbed = INLINE_CODE.sub("", line)
    targets = LINK.findall(scrubbed)
    definition = LINK_DEFINITION.match(scrubbed)
    if definition:
        targets.append(definition.group(1))
    return targets


def is_sensitive_name(name):
    """Names that may hold secrets: never opened, whatever their content."""
    # Every document ends in .md: test the name without it too, so that
    # "server.key.md" and "auth.json.md" match *.key and auth.json.
    lowered = name.lower().removesuffix(".md")
    return (
        lowered.startswith((".env", "credentials"))
        or lowered == "auth.json"
        or "secret" in lowered
        or lowered.endswith((".pem", ".key"))
    )


def skip_reason(root, path):
    """Why a discovered document must not be opened, or None if it may be."""
    rel = path.relative_to(root)
    if any(is_sensitive_name(part) for part in rel.parts):
        return "sensitive name"
    current = root
    for part in rel.parts:
        current = current / part
        if current.is_symlink():
            return "symlink"
    return None


def is_env_file(path):
    """Env files are never read or probed by any check, so they are skipped."""
    return path.rstrip("/").rsplit("/", 1)[-1].startswith(".env")


def link_is_broken(root, doc, target):
    if SCHEME.match(target) or target.startswith("#"):
        return False
    if LINK_PLACEHOLDER_CHARS & set(target):
        return False
    path = unquote(re.split(r"[#?]", target, maxsplit=1)[0])
    if not path or is_env_file(path):
        return False
    base = root if path.startswith("/") else doc.parent
    return not (base / path.lstrip("/")).exists()


def cited_tokens(line, in_fence):
    if in_fence:
        if TREE_DRAWING.search(line):
            return []
        sources = [SHELL_COMMENT.sub("", line)]
    else:
        sources = INLINE_CODE.findall(line)
    return [token for source in sources for token in source.split()]


def repo_path(raw, in_fence):
    """The repo-relative path a token cites, or None if it is not one."""
    token = raw.strip("\"'`()[],;")
    if not token or "..." in token or PLACEHOLDER_CHARS & set(token):
        return None
    token = re.split(r"[:#]", token, maxsplit=1)[0].rstrip(".,")
    token = token.removeprefix("./")
    if token in NOT_PATHS or is_env_file(token):
        return None
    if token not in PATH_FILES and not token.startswith(PATH_PREFIXES):
        return None
    if in_fence:
        # Diagrams and comments in fenced blocks contain words with slashes
        # (client/server/both): in a block only file names and directories
        # written with a trailing slash count.
        last = token.rstrip("/").rsplit("/", 1)[-1]
        if not (token.endswith("/") or FILE_EXTENSION.search(last)):
            return None
    return token


def check_document(root, doc):
    rel = doc.relative_to(root).as_posix()
    historical = rel.startswith(HISTORICAL_DIRS)
    text = doc.read_text(encoding="utf-8", errors="replace")
    errors = []
    for number, line, in_fence in classify_lines(text):
        if not in_fence:
            for target in link_targets(line):
                if link_is_broken(root, doc, target):
                    errors.append(f"{rel}:{number}: broken link '{target}'")
        if historical:
            continue
        for raw in cited_tokens(line, in_fence):
            token = repo_path(raw, in_fence)
            if token and not (root / token).exists():
                errors.append(f"{rel}:{number}: cited path '{token}' does not exist")
    return errors


def parity_errors(root):
    errors = []
    english = [root / name for name in TRANSLATED_ROOT_DOCS if (root / name).is_file()]
    english += sorted(
        path
        for path in (root / "docs").glob("*.md")
        if not path.name.endswith(".it.md") and skip_reason(root, path) is None
    )
    for path in english:
        twin = path.with_name(path.name[: -len(".md")] + ".it.md")
        if not twin.is_file():
            errors.append(
                f"{path.relative_to(root).as_posix()}: "
                f"missing Italian translation {twin.relative_to(root).as_posix()}"
            )
    italian = sorted(root.glob("*.it.md")) + sorted((root / "docs").glob("*.it.md"))
    for path in italian:
        if skip_reason(root, path) is not None:
            continue
        original = path.with_name(path.name[: -len(".it.md")] + ".md")
        if not original.is_file():
            errors.append(
                f"{path.relative_to(root).as_posix()}: "
                f"missing English original {original.relative_to(root).as_posix()}"
            )
    return errors


def main(argv):
    if len(argv) != 2:
        print("usage: check_docs.py <repo root>", file=sys.stderr)
        return 2
    root = Path(argv[1]).resolve()
    if not root.is_dir():
        print(f"ERROR: {root} is not a directory", file=sys.stderr)
        return 2
    discovered = [root / name for name in ROOT_DOCS if (root / name).is_file()]
    discovered += sorted((root / "docs").glob("**/*.md"))
    docs = []
    skipped = []
    for path in discovered:
        reason = skip_reason(root, path)
        if reason is None:
            docs.append(path)
        else:
            skipped.append(f"{path.relative_to(root).as_posix()} ({reason})")
    for entry in skipped:
        print(f"check-docs: skipped {entry}", file=sys.stderr)
    if not docs:
        print(f"ERROR: no documents to check under {root}", file=sys.stderr)
        return 1
    errors = []
    for doc in docs:
        errors += check_document(root, doc)
    errors += parity_errors(root)
    if errors:
        for error in errors:
            print(f"ERROR: {error}", file=sys.stderr)
        print(f"check-docs: {len(errors)} problem(s) found", file=sys.stderr)
        return 1
    note = f", {len(skipped)} skipped" if skipped else ""
    print(f"check-docs: {len(docs)} documents OK{note}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
