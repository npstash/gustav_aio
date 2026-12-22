"""Checks of the shell scripts and of the files that the release bundle holds."""

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
SCRIPTS = sorted([ROOT / "prepare.sh", ROOT / "run.sh", *(ROOT / "config").rglob("*.sh")])


@pytest.mark.parametrize("script", SCRIPTS, ids=lambda path: str(path.relative_to(ROOT)))
def test_each_script_has_valid_syntax(script: Path) -> None:
    result = subprocess.run(args=["bash", "-n", str(script)], capture_output=True, text=True)
    assert result.returncode == 0, result.stderr


def test_the_tunnel_forwards_exactly_its_three_ports() -> None:
    config = (ROOT / "config" / "gustav_tunnel" / "haproxy.cfg").read_text(encoding="utf-8")
    servers = sorted(line.split()[2] for line in config.splitlines() if line.strip().startswith("server "))
    assert servers == ["gustav_agent_broker:38443", "gustav_audio_service:38445", "opencode:4096"]


def test_prepare_writes_the_grants_into_a_folder_for_each_service() -> None:
    text = (ROOT / "prepare.sh").read_text(encoding="utf-8")
    assert '"$DEPLOY_DIR/grants/$service/$name"' in text
    for path in (ROOT / "grants").rglob("*"):
        if path.is_file():
            assert path.parent.parent == ROOT / "grants", f"{path} is not in grants/<service>/"
