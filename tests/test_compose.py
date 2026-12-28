"""Checks of compose.yaml: networks, published ports, images, container names and users of each service."""

import re
from dataclasses import dataclass
from pathlib import Path

import pytest
import yaml

ROOT = Path(__file__).resolve().parent.parent
GUSTAV_USER = "${GUSTAV_UID:?run prepare.sh}:${GUSTAV_GID:?run prepare.sh}"
OPENCODE_USER = "${OPENCODE_UID:?run prepare.sh}:${OPENCODE_GID:?run prepare.sh}"
# The release replaces <version> with the version of the stack. Only the image that the stack builds has it.
OWN_IMAGE = "ghcr.io/npstash/gustav_opencode:<version>"


@dataclass(frozen=True)
class Expected:
    container: str
    networks: frozenset[str]
    user: str
    ports: tuple[str, ...] = ()


EXPECTED: dict[str, Expected] = {
    "gustav_agent_broker": Expected(container="gustav_agent_broker", networks=frozenset({"gustav", "agents"}),
                                    user=GUSTAV_USER),
    "gustav_claude_server": Expected(container="gustav_claude_server", networks=frozenset({"agents"}),
                                     user=GUSTAV_USER),
    "gustav_audio_service": Expected(container="gustav_audio_service", networks=frozenset({"gustav"}),
                                     user=GUSTAV_USER),
    "gustav_voice_code": Expected(container="gustav_voice_code", networks=frozenset({"gustav", "edge"}),
                                  user=GUSTAV_USER),
    "livekit": Expected(container="livekit", networks=frozenset({"gustav", "edge"}), user=GUSTAV_USER,
                        ports=("7882:7882/udp",)),
    "opencode": Expected(container="opencode", networks=frozenset({"agents"}), user=OPENCODE_USER),
    "gustav_tunnel": Expected(container="gustav_tunnel", networks=frozenset({"gustav", "agents"}), user=GUSTAV_USER,
                              ports=("127.0.0.1:4096:4096", "127.0.0.1:38443:38443", "127.0.0.1:38445:38445")),
    "webdav": Expected(container="webdav", networks=frozenset({"gustav", "agents"}), user=GUSTAV_USER),
    "litellm": Expected(container="litellm", networks=frozenset({"edge", "agents", "gustav"}), user=GUSTAV_USER),
    "litellm_keys": Expected(container="litellm_keys", networks=frozenset({"gustav"}), user=GUSTAV_USER),
    "postgres_databases": Expected(container="postgres_databases", networks=frozenset({"gustav"}), user=GUSTAV_USER),
    "postgres": Expected(container="postgres", networks=frozenset({"gustav"}), user=GUSTAV_USER),
}


@dataclass(frozen=True)
class Service:
    container: str
    image: str
    networks: frozenset[str]
    user: str
    ports: tuple[str, ...]
    profiles: tuple[str, ...]


def _texts(value: object, where: str) -> tuple[str, ...]:
    if value is None:
        return ()
    if not isinstance(value, list) or not all(isinstance(item, str) for item in value):
        raise TypeError(f"{where} is not a list of texts")
    return tuple(str(item) for item in value)


def _text(value: object, where: str) -> str:
    if not isinstance(value, str):
        raise TypeError(f"{where} is not a text")
    return value


def _load() -> tuple[dict[str, Service], dict[str, dict[str, object]]]:
    raw: object = yaml.safe_load((ROOT / "compose.yaml").read_text(encoding="utf-8"))
    if not isinstance(raw, dict):
        raise TypeError("compose.yaml is not a mapping")
    services: dict[str, Service] = {}
    raw_services = raw.get("services")
    if not isinstance(raw_services, dict):
        raise TypeError("compose.yaml has no services")
    for name, body in raw_services.items():
        if not isinstance(body, dict):
            raise TypeError(f"the service {name} is not a mapping")
        ports = [str(port).split("#")[0].strip() for port in _texts(value=body.get("ports"), where=f"{name}.ports")]
        services[str(name)] = Service(
            container=_text(value=body.get("container_name"), where=f"{name}.container_name"),
            image=_text(value=body.get("image"), where=f"{name}.image"),
            networks=frozenset(_texts(value=body.get("networks"), where=f"{name}.networks")),
            user=_text(value=body.get("user"), where=f"{name}.user"),
            ports=tuple(ports),
            profiles=_texts(value=body.get("profiles"), where=f"{name}.profiles"),
        )
    raw_networks = raw.get("networks")
    if not isinstance(raw_networks, dict):
        raise TypeError("compose.yaml has no networks")
    networks: dict[str, dict[str, object]] = {}
    for key, body in raw_networks.items():
        if not isinstance(body, dict):
            raise TypeError(f"the network {key} is not a mapping")
        networks[str(key)] = {str(k): v for k, v in body.items()}
    return services, networks


SERVICES, NETWORKS = _load()


def test_the_stack_has_exactly_the_expected_services() -> None:
    assert set(SERVICES) == set(EXPECTED)


@pytest.mark.parametrize("name", sorted(EXPECTED))
def test_each_service_has_its_container_name_networks_user_and_ports(name: str) -> None:
    service, expected = SERVICES[name], EXPECTED[name]
    assert service.container == expected.container
    assert service.networks == expected.networks
    assert service.user == expected.user
    assert service.ports == expected.ports


@pytest.mark.parametrize("name", sorted(EXPECTED))
def test_each_image_is_pinned(name: str) -> None:
    image = SERVICES[name].image
    if image == OWN_IMAGE:
        return
    assert "<version>" not in image
    tag = image.rsplit(":", 1)[-1]
    assert "/" not in tag and re.search(pattern=r"\d", string=tag), f"{image} has no pinned version tag"
    assert tag not in {"latest", "main", "edge", "stable"}


def test_the_networks_have_fixed_names_and_edge_is_external() -> None:
    assert NETWORKS["gustav"] == {"name": "gustav"}
    assert NETWORKS["agents"] == {"name": "agents"}
    assert NETWORKS["edge"] == {"name": "edge", "external": True}


def test_the_agents_cannot_reach_the_audio_service_voice_code_or_livekit() -> None:
    agents = {"gustav_claude_server", "opencode"}
    for agent in agents:
        for other in ("gustav_audio_service", "gustav_voice_code", "livekit", "postgres"):
            assert not SERVICES[agent].networks & SERVICES[other].networks, f"{agent} shares a network with {other}"


def test_the_tunnel_does_not_start_with_the_stack() -> None:
    assert SERVICES["gustav_tunnel"].profiles == ("tunnel",)


def _raw_services() -> dict[str, dict[str, object]]:
    raw: object = yaml.safe_load((ROOT / "compose.yaml").read_text(encoding="utf-8"))
    if not isinstance(raw, dict) or not isinstance(raw.get("services"), dict):
        raise TypeError("compose.yaml has no services")
    services: dict[str, dict[str, object]] = {}
    for name, body in raw["services"].items():
        if not isinstance(body, dict):
            raise TypeError(f"the service {name} is not a mapping")
        services[str(name)] = {str(key): value for key, value in body.items()}
    return services


RAW = _raw_services()
# opencode keeps a writable rootfs: the shell tool of the agent installs into it.
WRITABLE = {"opencode"}


@pytest.mark.parametrize("name", sorted(EXPECTED))
def test_each_service_has_no_new_privileges_and_a_read_only_rootfs(name: str) -> None:
    body = RAW[name]
    assert "no-new-privileges:true" in _texts(value=body.get("security_opt"), where=f"{name}.security_opt")
    assert bool(body.get("read_only", False)) is (name not in WRITABLE)


@pytest.mark.parametrize("name", sorted(EXPECTED))
def test_each_bind_mount_needs_an_existing_host_path(name: str) -> None:
    volumes = RAW[name].get("volumes") or []
    assert isinstance(volumes, list)
    for volume in volumes:
        assert isinstance(volume, dict), f"{name}: use the long volume syntax"
        if volume.get("type") == "bind":
            assert volume.get("bind") == {"create_host_path": False}, f"{name}: {volume.get('source')}"


@pytest.mark.parametrize("name", ["litellm", "opencode", "postgres"])
def test_the_secrets_come_from_the_secrets_folder_of_the_deploy_folder(name: str) -> None:
    env_files = RAW[name].get("env_file")
    assert env_files == [{"path": f"./secrets/{name}.env", "required": True}]


def test_the_key_service_reads_the_secrets_of_litellm_and_waits_for_a_healthy_litellm() -> None:
    body = RAW["litellm_keys"]
    assert body.get("env_file") == [{"path": "./secrets/litellm.env", "required": True}]
    assert body.get("depends_on") == {"litellm": {"condition": "service_healthy"}}
    assert body.get("restart") == "no"
    assert isinstance(RAW["litellm"].get("healthcheck"), dict)


def test_the_services_with_a_database_wait_for_the_service_that_makes_it() -> None:
    body = RAW["postgres_databases"]
    assert body.get("env_file") == [{"path": "./secrets/postgres.env", "required": True}]
    assert body.get("depends_on") == {"postgres": {"condition": "service_healthy"}}
    assert body.get("restart") == "no"
    assert body.get("image") == RAW["postgres"].get("image")
    for name in ("gustav_agent_broker", "gustav_voice_code"):
        assert RAW[name].get("depends_on") == {"postgres_databases": {"condition": "service_completed_successfully"}}


SOCKET_MOUNT = {"type": "bind", "source": "/run/maya", "target": "/run/maya", "read_only": True,
                "bind": {"create_host_path": False}}


@pytest.mark.parametrize("name", sorted(EXPECTED))
def test_only_the_callers_of_hostops_and_the_credential_daemon_mount_the_socket_folder(name: str) -> None:
    volumes = RAW[name].get("volumes") or []
    assert isinstance(volumes, list)
    callers = {"gustav_agent_broker", "gustav_claude_server", "gustav_voice_code"}
    assert (SOCKET_MOUNT in volumes) is (name in callers)


def test_the_database_host_of_litellm_has_no_port() -> None:
    environment = RAW["litellm"].get("environment")
    assert isinstance(environment, dict)
    assert environment["DATABASE_HOST"] == "postgres"
    assert environment["DATABASE_PORT"] == "5432"


def _services_with_bundled_configuration() -> list[str]:
    """The services that mount a file or folder of the bundle: a bind source that starts with ./config/."""
    names: list[str] = []
    for name, body in sorted(RAW.items()):
        volumes = body.get("volumes") or []
        if isinstance(volumes, list) and any(isinstance(volume, dict) and volume.get("type") == "bind"
                                             and str(volume.get("source", "")).startswith("./config/")
                                             for volume in volumes):
            names.append(name)
    return names


def test_the_bundled_configuration_is_mounted_by_the_expected_services() -> None:
    assert _services_with_bundled_configuration() == ["gustav_tunnel", "litellm", "litellm_keys", "postgres",
                                                       "postgres_databases"]


@pytest.mark.parametrize("name", _services_with_bundled_configuration())
def test_a_container_with_bundled_configuration_has_its_checksum_as_a_label(name: str) -> None:
    variable = f"{name.upper()}_CONFIG_HASH"
    labels = _raw_services()[name].get("labels")
    if not isinstance(labels, dict):
        raise AssertionError(f"{name} has no labels")
    assert labels.get("gustav_aio.config-hash") == f"${{{variable}:?run prepare.sh}}"
