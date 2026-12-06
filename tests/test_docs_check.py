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
