"""scripts/ci/check-changelog.sh against throwaway git repositories (offline)."""

import os
import shutil
import subprocess
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "ci" / "check-changelog.sh"
# No inherited base ref, and no GIT_DIR & co. from a running git hook.
DROPPED_ENV = (
    "GATE_BASE_REF",
    "CHANGELOG_BASE_REF",
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_INDEX_FILE",
)
GIT_ENV = {
    **{k: v for k, v in os.environ.items() if k not in DROPPED_ENV},
    "GIT_CONFIG_GLOBAL": os.devnull,
    "GIT_CONFIG_NOSYSTEM": "1",
}


def git(repo, *args):
    subprocess.run(
        ["git", *args], cwd=repo, env=GIT_ENV, check=True, capture_output=True
    )


def commit(repo, message, files):
    for name, content in files.items():
        path = repo / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content)
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", message)


@pytest.fixture
def repo(tmp_path):
    git(tmp_path, "init", "-q")
    git(tmp_path, "symbolic-ref", "HEAD", "refs/heads/main")
    git(tmp_path, "config", "user.name", "Test")
    git(tmp_path, "config", "user.email", "test@example.invalid")
    git(tmp_path, "config", "commit.gpgsign", "false")
    commit(
        tmp_path,
        "base",
        {
            "CHANGELOG.md": "# Changelog\n",
            "README.md": "readme\n",
            "scripts/app.sh": "echo 1\n",
        },
    )
    git(tmp_path, "checkout", "-q", "-b", "feature/x")
    return tmp_path


def guard(repo, *args):
    return subprocess.run(
        [shutil.which("bash"), str(SCRIPT), *args],
        cwd=repo,
        env=GIT_ENV,
        capture_output=True,
        check=False,
        text=True,
        timeout=60,
    )


def commit_code(repo, message, extra=None):
    commit(repo, message, {"scripts/app.sh": "echo 2\n", **(extra or {})})


def test_code_with_changelog_passes(repo):
    commit_code(repo, "change app", {"CHANGELOG.md": "# Changelog\n- entry\n"})
    assert guard(repo).returncode == 0


def test_code_without_changelog_fails(repo):
    commit_code(repo, "change app")
    result = guard(repo)
    assert result.returncode == 1
    assert "scripts/app.sh" in result.stderr
    assert "Changelog: none" in result.stderr


def test_code_with_changelog_none_reason_passes(repo):
    commit_code(repo, "change app\n\nChangelog: none (internal refactor)")
    assert guard(repo).returncode == 0


def test_code_with_empty_reason_fails(repo):
    commit_code(repo, "change app\n\nChangelog: none ()")
    assert guard(repo).returncode == 1


def test_docs_only_without_changelog_passes(repo):
    commit(repo, "docs", {"README.md": "readme 2\n", "docs/GUIDE.md": "guide\n"})
    assert guard(repo).returncode == 0


def test_missing_base_ref_fails(repo):
    result = guard(repo, "--base", "no-such-ref")
    assert result.returncode == 1
    assert "no-such-ref" in result.stderr


def test_guard_uses_no_here_document_or_here_string():
    """A here-doc or here-string is written to a temp file on bash 3.2.

    When that write fails the input is empty, and the guard used to pass on
    empty input. The guard reads its input through pipelines only.
    """
    offenders = [
        (number, line)
        for number, line in enumerate(SCRIPT.read_text().splitlines(), 1)
        if not line.lstrip().startswith("#") and "<<" in line
    ]
    assert offenders == []
