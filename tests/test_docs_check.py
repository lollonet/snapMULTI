"""scripts/ci/check-docs.sh against throwaway document trees (offline)."""

import shutil
import subprocess
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "ci" / "check-docs.sh"

VALID_TREE = {
    "README.md": "# Readme\nSee [the guide](docs/GUIDE.md) and `scripts/deploy.sh`.\n",
    "README.it.md": "# Leggimi\nVedi [la guida](docs/GUIDE.it.md).\n",
    "CLAUDE.md": "# Rules\nRun `scripts/deploy.sh` and read [README](README.md#top).\n",
    "docs/GUIDE.md": "# Guide\nBack to [readme](../README.md). Site: [x](https://example.com).\n",
    "docs/GUIDE.it.md": "# Guida\nTorna al [leggimi](../README.it.md).\n",
    "scripts/deploy.sh": "#!/bin/sh\n",
}


@pytest.fixture
def tree(tmp_path):
    def build(**overrides):
        files = {**VALID_TREE, **overrides}
        for name, content in files.items():
            if content is None:
                continue
            path = tmp_path / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(content)
        return tmp_path

    return build


def check(root):
    return subprocess.run(
        [shutil.which("bash"), str(SCRIPT), "--root", str(root)],
        capture_output=True,
        check=False,
        text=True,
        timeout=60,
    )


def test_valid_tree_passes(tree):
    result = check(tree())
    assert result.returncode == 0, result.stderr


def test_broken_relative_link_fails(tree):
    result = check(tree(**{"docs/GUIDE.md": "# Guide\n[gone](missing.md)\n"}))
    assert result.returncode == 1
    assert "docs/GUIDE.md:2: broken link 'missing.md'" in result.stderr


def test_missing_script_fails(tree):
    result = check(tree(**{"CLAUDE.md": "# Rules\nRun `scripts/nope.sh`.\n"}))
    assert result.returncode == 1
    assert "cited path 'scripts/nope.sh' does not exist" in result.stderr


def test_missing_italian_twin_fails(tree):
    result = check(tree(**{"docs/EXTRA.md": "# Extra\n"}))
    assert result.returncode == 1
    assert "missing Italian translation docs/EXTRA.it.md" in result.stderr


def test_placeholders_fences_and_history_are_not_errors(tree):
    result = check(
        tree(
            **{
                "docs/GUIDE.md": (
                    "# Guide\n"
                    "`scripts/<name>.sh` `scripts/*.sh` `/opt/snapmulti/scripts/x.sh`\n"
                    "```\n[x](nowhere.md)\nclient/server/both  # menu\n```\n"
                ),
                "docs/decisions/DEC-1.md": "Deleted `scripts/old.sh`.\n",
            }
        )
    )
    assert result.returncode == 0, result.stderr


def test_env_files_are_never_probed(tree):
    # Neither file exists in the tree; citing or linking an env file is not an
    # error because the check must not touch env files at all.
    result = check(
        tree(
            **{
                "CLAUDE.md": (
                    "# Rules\n"
                    "Copy `.env.example` or `client/common/.env.example`.\n"
                    "See [template](client/common/.env.example).\n"
                )
            }
        )
    )
    assert result.returncode == 0, result.stderr


BROKEN = "# Notes\n[gone](missing.md) and `scripts/nope.sh`.\n"


@pytest.mark.parametrize(
    "name",
    [
        "docs/.env.md",
        "docs/auth.json.md",
        "docs/credentials.md",
        "docs/Credentials-notes.md",
        "docs/my-secret-plan.md",
        "docs/server.pem.md",
        "docs/server.key.md",
        "docs/secrets/plan.md",
    ],
)
def test_sensitive_named_documents_are_skipped_not_read(tree, name):
    """The filename filter runs before the file is opened.

    The document would fail the check if it were read; being skipped, it
    neither fails nor needs an Italian twin.
    """
    result = check(tree(**{name: BROKEN}))
    assert result.returncode == 0, result.stderr
    assert "missing.md" not in result.stderr
    assert f"skipped {name}" in result.stderr
    assert "1 skipped" in result.stdout


def test_sensitive_named_document_is_not_opened(tree):
    root = tree(**{"docs/credentials.md": "# Creds\n"})
    (root / "docs" / "credentials.md").chmod(0)
    try:
        result = check(root)
    finally:
        (root / "docs" / "credentials.md").chmod(0o644)
    assert result.returncode == 0, result.stderr


def test_symlinked_document_outside_the_repo_is_skipped(tree, tmp_path_factory):
    outside = tmp_path_factory.mktemp("outside") / "other.md"
    outside.write_text(BROKEN)
    root = tree()
    (root / "docs" / "LINK.md").symlink_to(outside)
    (root / "docs" / "LINK.it.md").write_text("# Link\n")
    result = check(root)
    assert result.returncode == 0, result.stderr
    assert "missing.md" not in result.stderr
    assert "skipped docs/LINK.md (symlink)" in result.stderr


def test_symlinked_root_document_is_skipped(tree, tmp_path_factory):
    outside = tmp_path_factory.mktemp("outside") / "claude.md"
    outside.write_text(BROKEN)
    root = tree(**{"CLAUDE.md": None})
    (root / "CLAUDE.md").symlink_to(outside)
    result = check(root)
    assert result.returncode == 0, result.stderr
    assert "skipped CLAUDE.md (symlink)" in result.stderr


def test_symlink_to_a_sensitive_file_is_never_read(tree, tmp_path_factory):
    secret = tmp_path_factory.mktemp("outside") / "auth.json"
    secret.write_text('{"token": "x"}\n')
    root = tree()
    (root / "docs" / "AUTH.md").symlink_to(secret)
    (root / "docs" / "AUTH.it.md").write_text("# Auth\n")
    result = check(root)
    assert result.returncode == 0, result.stderr
    assert "token" not in result.stdout + result.stderr


def test_document_under_a_symlinked_directory_is_skipped(tree, tmp_path_factory):
    outside = tmp_path_factory.mktemp("outside")
    (outside / "inner.md").write_text(BROKEN)
    root = tree()
    (root / "docs" / "linked").symlink_to(outside, target_is_directory=True)
    result = check(root)
    assert result.returncode == 0, result.stderr
    assert "missing.md" not in result.stderr


def test_no_readable_document_left_fails(tree):
    root = tree(**{name: None for name in ("README.md", "CLAUDE.md")})
    for doc in list((root / "docs").glob("*.md")) + [root / "README.it.md"]:
        doc.unlink()
    (root / "docs" / "secret.md").write_text(BROKEN)
    result = check(root)
    assert result.returncode == 1
    assert "no documents to check" in result.stderr
