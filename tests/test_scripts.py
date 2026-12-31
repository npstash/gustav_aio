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


def test_each_grants_file_names_the_repository_of_the_image_of_its_service() -> None:
    services = _compose()["services"]
    assert isinstance(services, dict)
    for path in (ROOT / "grants").glob("*/*-grants.yaml"):
        grants: object = yaml.safe_load(path.read_text(encoding="utf-8"))
        assert isinstance(grants, dict)
        repository, _, version = str(services[path.parent.name]["image"]).removeprefix("ghcr.io/").partition(":")
        assert grants["image.repository"] == repository and version


@pytest.mark.parametrize(("service", "controlled", "others"), [
    ("gustav_voice_code", ["livekit"], set()),
    ("gustav_agent_broker", ["gustav_claude_server", "opencode"], {"containers.list", "containers.watch"}),
])
def test_a_service_controls_only_its_containers_of_the_stack(service: str, controlled: list[str],
                                                             others: set[str]) -> None:
    services = _compose()["services"]
    assert isinstance(services, dict)
    path = ROOT / "grants" / service / "hostops-grants.yaml"
    grants: object = yaml.safe_load(path.read_text(encoding="utf-8"))
    assert isinstance(grants, dict)
    assert set(grants) == {"image.repository", "containers.control"} | others
    entries = [{"container": services[name]["container_name"]} for name in controlled]
    assert grants["containers.control"] == entries
    assert grants.get("containers.watch", entries) == entries


def test_each_variable_of_compose_is_written_by_prepare() -> None:
    lines = (ROOT / "compose.yaml").read_text(encoding="utf-8").splitlines()
    text = "\n".join(line for line in lines if not line.lstrip().startswith("#"))
    used = set(re.findall(pattern=r"\$\{([A-Z_][A-Z0-9_]*)", string=text))
    assert used <= _prepare_list(name="VARS")


def _substitution_lines() -> str:
    """The lines of the release workflow that put the version into compose.yaml and check the result."""
    workflow = (ROOT / ".github" / "workflows" / "release.yml").read_text(encoding="utf-8")
    lines = [line.strip() for line in workflow.splitlines()]
    wanted = [line for line in lines
              if line.startswith('sed "s|image: $OPENCODE_IMAGE:<version>|')
              or line.startswith('grep -q "image: $OPENCODE_IMAGE:$VERSION"')
              or line.startswith("if grep -Eq '^[[:space:]]*image:.*<version>'")]
    assert len(wanted) == 3, wanted
    return "\n".join(wanted)


def _run_substitution(compose: str, tmp_path: Path) -> subprocess.CompletedProcess[str]:
    (tmp_path / "compose.yaml").write_text(data=compose, encoding="utf-8")
    (tmp_path / "bundle").mkdir()
    script = "set -euo pipefail\nbundle=bundle\n" + _substitution_lines() + "\n"
    environment = {"OPENCODE_IMAGE": OWN_IMAGE, "VERSION": "9.9.9", "PATH": "/usr/bin:/bin"}
    return subprocess.run(args=["bash", "-c", script], cwd=tmp_path, env=environment, capture_output=True, text=True)


def test_the_release_substitution_of_the_workflow_leaves_no_image_without_a_version(tmp_path: Path) -> None:
    result = _run_substitution(compose=(ROOT / "compose.yaml").read_text(encoding="utf-8"), tmp_path=tmp_path)
    assert result.returncode == 0, result.stderr
    released = (tmp_path / "bundle" / "compose.yaml").read_text(encoding="utf-8")
    assert f"image: {OWN_IMAGE}:9.9.9" in released
    assert not [line for line in released.splitlines() if line.strip().startswith("image:") and "<version>" in line]
    workflow = (ROOT / ".github" / "workflows" / "release.yml").read_text(encoding="utf-8")
    assert workflow.index("Build the deploy bundle") < workflow.index("Push the image of opencode")


def test_the_release_substitution_of_the_workflow_stops_for_another_unversioned_image(tmp_path: Path) -> None:
    compose = (ROOT / "compose.yaml").read_text(encoding="utf-8") + "\n# x\n    image: example/other:<version>\n"
    result = _run_substitution(compose=compose, tmp_path=tmp_path)
    assert result.returncode != 0
    assert "without a version" in result.stderr