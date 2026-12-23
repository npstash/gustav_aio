"""Checks of the shell scripts, of the files of the release bundle and of the release substitution."""

import re
import subprocess
from pathlib import Path

import pytest
import yaml

ROOT = Path(__file__).resolve().parent.parent
SCRIPTS = sorted([ROOT / "prepare.sh", ROOT / "run.sh", *(ROOT / "config").rglob("*.sh")])
OWN_IMAGE = "ghcr.io/npstash/gustav_opencode"


def _prepare_list(name: str) -> set[str]:
    """The words of the variable NAME="..." of prepare.sh."""
    text = (ROOT / "prepare.sh").read_text(encoding="utf-8")
    match = re.search(pattern=rf'^{name}="([^"]*)"', string=text, flags=re.MULTILINE)
    if match is None:
        raise AssertionError(f"prepare.sh has no {name}")
    return set(match.group(1).split())


def _compose() -> dict[str, object]:
    raw: object = yaml.safe_load((ROOT / "compose.yaml").read_text(encoding="utf-8"))
    if not isinstance(raw, dict):
        raise TypeError("compose.yaml is not a mapping")
    return {str(key): value for key, value in raw.items()}


@pytest.mark.parametrize("script", SCRIPTS, ids=lambda path: str(path.relative_to(ROOT)))
def test_each_script_has_valid_syntax(script: Path) -> None:
    result = subprocess.run(args=["bash", "-n", str(script)], capture_output=True, text=True)
    assert result.returncode == 0, result.stderr


def test_the_tunnel_forwards_exactly_its_three_ports() -> None:
    config = (ROOT / "config" / "gustav_tunnel" / "haproxy.cfg").read_text(encoding="utf-8")
    servers = sorted(line.split()[2] for line in config.splitlines() if line.strip().startswith("server "))
    assert servers == ["gustav_agent_broker:38443", "gustav_audio_service:38445", "opencode:4096"]


def test_the_grants_files_are_in_a_folder_of_a_service_of_the_stack() -> None:
    services = _compose()["services"]
    assert isinstance(services, dict)
    grant_services = _prepare_list(name="GRANT_SERVICES")
    assert grant_services <= set(services)
    for path in (ROOT / "grants").rglob("*"):
        if path.is_file():
            assert path.parent.parent == ROOT / "grants", f"{path} is not in grants/<service>/"
            assert path.parent.name in grant_services


def test_each_variable_of_compose_is_written_by_prepare() -> None:
    lines = (ROOT / "compose.yaml").read_text(encoding="utf-8").splitlines()
    text = "\n".join(line for line in lines if not line.lstrip().startswith("#"))
    used = set(re.findall(pattern=r"\$\{([A-Z_][A-Z0-9_]*)", string=text))
    assert used <= _prepare_list(name="VARS")


def test_the_release_substitution_leaves_no_image_without_a_version() -> None:
    text = (ROOT / "compose.yaml").read_text(encoding="utf-8")
    released = text.replace(f"image: {OWN_IMAGE}:<version>", f"image: {OWN_IMAGE}:9.9.9")
    image_lines = [line for line in released.splitlines() if line.strip().startswith("image:")]
    assert f"image: {OWN_IMAGE}:9.9.9" in released
    assert not [line for line in image_lines if "<version>" in line]
    workflow = (ROOT / ".github" / "workflows" / "release.yml").read_text(encoding="utf-8")
    assert workflow.index("Build the deploy bundle") < workflow.index("Push the image of opencode")
