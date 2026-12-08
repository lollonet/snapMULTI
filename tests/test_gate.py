"""scripts/ci/gate.sh fails at once, naming the tool, when a tool is missing.

Offline: the gate runs with a PATH made only of stubs, and stops at the
preflight tool check before any real tool would run.
"""

import re
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
GATE = ROOT / "scripts" / "ci" / "gate.sh"
TOOLS = ["git", "docker", "shellcheck", "hadolint", "ruff", "pytest", "python3"]


def run_gate_without(tmp_path, missing):
    stubs = tmp_path / "bin"
    stubs.mkdir()
    for tool in TOOLS:
        if tool != missing:
            stub = stubs / tool
            stub.write_text("#!/bin/sh\nexit 0\n")
            stub.chmod(0o755)
    return subprocess.run(
        [shutil.which("bash"), str(GATE)],
        cwd=ROOT,
        env={"PATH": str(stubs)},
        capture_output=True,
        check=False,
        text=True,
        timeout=60,
    )


def test_shellcheck_off_pin_stops_the_gate(tmp_path):
    """A ShellCheck other than the validate.yml pin stops the gate first."""
    stubs = tmp_path / "bin"
    stubs.mkdir()
    for tool in TOOLS:
        stub = stubs / tool
        if tool == "shellcheck":
            body = (
                "#!/bin/sh\n"
                "printf 'ShellCheck - shell script analysis tool\\n"
                "version: 0.12.0\\n'\n"
            )
        else:
            body = "#!/bin/sh\nexit 0\n"
        stub.write_text(body)
        stub.chmod(0o755)
    result = subprocess.run(
        [shutil.which("bash"), str(GATE)],
        cwd=ROOT,
        env={"PATH": f"{stubs}:/usr/bin:/bin"},
        capture_output=True,
        check=False,
        text=True,
        timeout=60,
    )
    assert result.returncode == 1
    assert "shellcheck 0.12.0 found, CI pins 0.11.0" in result.stderr
    assert "==>" not in result.stdout, "no check may run off the pin"


@pytest.mark.parametrize("tool", TOOLS)
def test_missing_tool_fails_and_is_named(tmp_path, tool):
    result = run_gate_without(tmp_path, tool)
    assert result.returncode != 0
    assert f"required tool '{tool}' not found in PATH" in result.stderr
    assert "==>" not in result.stdout, "no check may run before the tool check"


def code_lines(path):
    text = (ROOT / path).read_text()
    return [
        line
        for line in text.splitlines()
        if line.strip() and not line.lstrip().startswith("#")
    ]


@pytest.mark.parametrize(
    "path",
    [
        "scripts/ci/gate.sh",
        "scripts/ci/check-changelog.sh",
        "scripts/ci/check-docs.sh",
        "scripts/git-hooks/pre-push",
    ],
)
def test_gate_path_names_no_env_file(path):
    """Static guard: no env file is read, sourced or passed to Compose."""
    offenders = [line for line in code_lines(path) if re.search(r"\.env\b", line)]
    assert offenders == []


def test_compose_is_validated_with_an_empty_env_file():
    assert any(
        "docker compose --env-file /dev/null config --quiet" in line
        for line in code_lines("scripts/ci/gate.sh")
    )
