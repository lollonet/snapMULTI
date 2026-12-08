"""scripts/ci/check-changelog.sh against throwaway git repositories (offline)."""

import os
import shutil
import subprocess
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "ci" / "check-changelog.sh"
# No inherited base or head ref, and no GIT_DIR & co. from a running git hook.
DROPPED_ENV = (
    "GATE_BASE_REF",
    "CHANGELOG_BASE_REF",
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_INDEX_FILE",
    "CHANGELOG_HEAD_REF",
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


def guard(repo, *args, env=None):
    return subprocess.run(
        [shutil.which("bash"), str(SCRIPT), *args],
        cwd=repo,
        env={**GIT_ENV, **(env or {})},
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


def test_renaming_code_into_docs_is_not_documentation(repo):
    """Rename detection would report only docs/app.sh and pass as docs-only."""
    (repo / "docs").mkdir()
    git(repo, "mv", "scripts/app.sh", "docs/app.sh")
    git(repo, "commit", "-q", "-m", "move app into docs")
    for args in ((), ("--head", "HEAD")):
        result = guard(repo, *args)
        assert result.returncode == 1, args
        assert "scripts/app.sh" in result.stderr


def test_grep_error_is_an_error_not_a_missing_trailer(repo, tmp_path):
    """grep exit 1 means no trailer; exit 2 or more is a real failure."""
    commit_code(repo, "change app")
    stub = tmp_path / "stub"
    stub.mkdir()
    (stub / "grep").write_text("#!/bin/sh\nexit 2\n")
    (stub / "grep").chmod(0o755)
    result = guard(repo, env={"PATH": f"{stub}{os.pathsep}{os.environ['PATH']}"})
    assert result.returncode == 1
    assert "grep failed (exit 2)" in result.stderr
    assert "code changed against" not in result.stderr


def test_deleting_changelog_does_not_count(repo):
    commit_code(repo, "change app")
    git(repo, "rm", "-q", "CHANGELOG.md")
    result = guard(repo)
    assert result.returncode == 1
    assert "scripts/app.sh" in result.stderr
    git(repo, "commit", "-q", "-m", "drop changelog")
    for args in ((), ("--head", "HEAD")):
        result = guard(repo, *args)
        assert result.returncode == 1, args
        assert "CHANGELOG.md updated" not in result.stdout


def test_only_removing_changelog_lines_does_not_count(repo):
    commit(repo, "more history", {"CHANGELOG.md": "# Changelog\n- old\n- older\n"})
    git(repo, "branch", "-f", "main", "HEAD")
    commit_code(repo, "change app", {"CHANGELOG.md": "# Changelog\n- old\n\n"})
    for args in ((), ("--head", "HEAD")):
        result = guard(repo, *args)
        assert result.returncode == 1, args
        assert "CHANGELOG.md updated" not in result.stdout


def test_head_ref_ignores_an_uncommitted_changelog_edit(repo):
    """The pushed commit is judged, not the working tree.

    The pre-push hook checks the commit being pushed; an edit that is not
    committed does not travel with it.
    """
    commit_code(repo, "change app")
    (repo / "CHANGELOG.md").write_text("# Changelog\n- uncommitted entry\n")
    assert guard(repo).returncode == 0  # work tree mode sees the edit
    for args, env in (
        (("--head", "HEAD"), None),
        ((), {"CHANGELOG_HEAD_REF": "HEAD"}),
    ):
        result = guard(repo, *args, env=env)
        assert result.returncode == 1, (args, env)
        assert "scripts/app.sh" in result.stderr


def test_head_ref_reads_the_committed_changelog(repo):
    commit_code(repo, "change app")
    first = subprocess.run(
        ["git", "rev-parse", "HEAD"],
        cwd=repo,
        env=GIT_ENV,
        capture_output=True,
        check=True,
        text=True,
    ).stdout.strip()
    commit(repo, "changelog", {"CHANGELOG.md": "# Changelog\n- entry\n"})
    assert guard(repo, "--head", "HEAD").returncode == 0
    assert guard(repo, "--head", first).returncode == 1


def test_head_ref_uses_only_the_commits_up_to_it(repo):
    """A 'Changelog: none' line in a later commit does not justify an earlier one."""
    commit_code(repo, "change app")
    first = subprocess.run(
        ["git", "rev-parse", "HEAD"],
        cwd=repo,
        env=GIT_ENV,
        capture_output=True,
        check=True,
        text=True,
    ).stdout.strip()
    commit(repo, "later\n\nChangelog: none (later commit)", {"README.md": "r\n"})
    assert guard(repo, "--head", "HEAD").returncode == 0
    assert guard(repo, "--head", first).returncode == 1


def test_large_changelog_diff_does_not_sigpipe(repo):
    """A diff larger than the pipe buffer must not kill git with SIGPIPE.

    awk has to read the whole diff; exiting at the first added line leaves
    git writing into a closed pipe and fails the pipeline under pipefail.
    """
    entries = "".join(f"- entry {i} {'x' * 60}\n" for i in range(5000))
    assert len(entries) > 256 * 1024
    commit_code(repo, "change app", {"CHANGELOG.md": "# Changelog\n" + entries})
    for args in ((), ("--head", "HEAD")):
        result = guard(repo, *args)
        assert result.returncode == 0, (args, result.stderr)


def test_missing_head_ref_fails(repo):
    result = guard(repo, "--head", "no-such-ref")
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
