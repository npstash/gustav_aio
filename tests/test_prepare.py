"""Runs of prepare.sh in a sandbox: a temporary HOME and PATH shims for id, getent and the vault tool creds.

No service user is configured, so the script runs each step as the user of the test. The shim of creds gives fixed
test values that hold a marker: no output of the script may hold the marker.
"""

import os
import stat
import subprocess
from dataclasses import dataclass
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
MARKER = "TESTSECRET"
SERVICES_WITH_GRANTS = ("gustav_agent_broker", "gustav_claude_server", "gustav_audio_service", "gustav_voice_code",
                        "gustav_security_scanner")
SECRET_VARIABLES: dict[str, tuple[str, ...]] = {
    "postgres.env": ("POSTGRES_PASSWORD", "LITELLM_DB_PASSWORD"),
    "litellm.env": ("DATABASE_PASSWORD", "LITELLM_MASTER_KEY", "LITELLM_SALT_KEY"),
    "opencode.env": ("LM_API_TOKEN", "OPENCODE_PASSWORD", "CLOUDFLARE_ACCOUNT_ID", "CLOUDFLARE_API_TOKEN"),
}

ID_SHIM = """#!/bin/sh
case "$1" in
  -u) echo 1000 ;; -g) echo 1000 ;; -un) echo tester ;; -nG) echo "tester docker" ;; *) echo "uid=1000(tester)" ;;
esac
"""
GETENT_SHIM = """#!/bin/sh
[ "$1" = group ] && [ "$2" = render ] && { echo "render:x:110:"; exit 0; }
exit 2
"""
# get-system: the keys of a system; the system "Absent system" does not exist. get-secret: a test value, or the
# value with a single quote for the key "quoted".
CREDS_SHIM = f"""#!/bin/sh
[ "$1" = --vault-home ] || exit 9
shift 2
case "$1" in
  get-system)
    [ "$2" = "Absent system" ] && exit 1
    printf '%s\\n  url:            -\\n  secrets:        password, master_key, salt_key, token, quoted\\n' "$2" ;;
  get-secret)
    [ "$3" = quoted ] && {{ printf "it's\\n"; exit 0; }}
    printf '%s-%s-{MARKER}\\n' "$2" "$3" ;;
  *) exit 9 ;;
esac
"""


@dataclass(frozen=True)
class Sandbox:
    home: Path
    host: Path
    env: dict[str, str]

    @property
    def deploy(self) -> Path:
        return self.home / "containers" / "gustav_aio"


@dataclass(frozen=True)
class Run:
    code: int
    output: str


def _shim(folder: Path, name: str, text: str) -> None:
    path = folder / name
    path.write_text(data=text, encoding="utf-8")
    path.chmod(mode=0o755)


def _secrets_env(sandbox: Sandbox, overrides: dict[str, str]) -> None:
    vault = sandbox.home / "vault"
    vault.mkdir(exist_ok=True)
    keys = {"POSTGRES_PASSWORD": "Postgres admin|password", "LITELLM_DB_PASSWORD": "LiteLLM database|password",
            "DATABASE_PASSWORD": "LiteLLM database|password", "LITELLM_MASTER_KEY": "LiteLLM keys|master_key",
            "LITELLM_SALT_KEY": "LiteLLM keys|salt_key", "LM_API_TOKEN": "LM Studio|token",
            "OPENCODE_PASSWORD": "OpenCode|password", "CLOUDFLARE_ACCOUNT_ID": "Cloudflare|token",
            "CLOUDFLARE_API_TOKEN": "Cloudflare|token"} | overrides
    lines = [f"VAULT_HOME={vault}"] + [f"{name}={value}" for name, value in keys.items()]
    (sandbox.host / "config" / "secrets.env").write_text(data="\n".join(lines) + "\n", encoding="utf-8")


@pytest.fixture
def sandbox(tmp_path: Path) -> Sandbox:
    home, shims, host = tmp_path / "home", tmp_path / "shims", tmp_path / "host"
    for folder in (home, shims, host / "config"):
        folder.mkdir(parents=True)
    _shim(folder=shims, name="id", text=ID_SHIM)
    _shim(folder=shims, name="getent", text=GETENT_SHIM)
    _shim(folder=shims, name="creds", text=CREDS_SHIM)
    (host / "compose.override.yaml").write_text(data="services: {}\n", encoding="utf-8")
    env = {"HOME": str(home), "PATH": f"{shims}:{os.environ['PATH']}", "LANG": "C"}
    return Sandbox(home=home, host=host, env=env)


def _run(sandbox: Sandbox, *arguments: str) -> Run:
    command = ["bash", str(ROOT / "prepare.sh"), "--override", str(sandbox.host / "compose.override.yaml"), *arguments]
    result = subprocess.run(args=command, env=sandbox.env, capture_output=True, text=True)
    return Run(code=result.returncode, output=result.stdout + result.stderr)


def test_a_dry_run_changes_nothing(sandbox: Sandbox) -> None:
    _secrets_env(sandbox=sandbox, overrides={})
    run = _run(sandbox, "--dry-run")
    assert run.code == 0, run.output
    assert not (sandbox.home / "containers").exists()
    assert not (sandbox.home / ".config").exists()


def test_a_run_with_the_vault_writes_the_secrets_files_and_shows_no_value(sandbox: Sandbox) -> None:
    _secrets_env(sandbox=sandbox, overrides={})
    run = _run(sandbox)
    assert run.code == 0, run.output
    assert MARKER not in run.output
    secrets = sandbox.deploy / "secrets"
    assert stat.S_IMODE(secrets.stat().st_mode) == 0o700
    for file, variables in SECRET_VARIABLES.items():
        path = secrets / file
        assert stat.S_IMODE(path.stat().st_mode) == 0o600
        text = path.read_text(encoding="utf-8")
        for variable in variables:
            assert f"\n{variable}='" in text
    assert "LITELLM_MASTER_KEY='LiteLLM keys-master_key-" in (secrets / "litellm.env").read_text(encoding="utf-8")
    assert not list(secrets.glob("*.prepare.tmp"))
    for service in SERVICES_WITH_GRANTS:
        assert (sandbox.deploy / "grants" / service).is_dir()
    assert (sandbox.deploy / "config" / "gustav_tunnel" / "haproxy.cfg").is_file()
    assert (sandbox.deploy / ".env").is_file()


def test_a_second_run_succeeds_and_keeps_the_files_of_the_host(sandbox: Sandbox) -> None:
    _secrets_env(sandbox=sandbox, overrides={})
    assert _run(sandbox).code == 0
    claude_json = sandbox.home / ".local" / "share" / "gustav_claude_server" / "claude.json"
    claude_json.write_text(data='{"edited": true}\n', encoding="utf-8")
    run = _run(sandbox)
    assert run.code == 0, run.output
    assert claude_json.read_text(encoding="utf-8") == '{"edited": true}\n'


def test_without_the_vault_each_missing_secrets_file_is_listed_and_the_deploy_stops(sandbox: Sandbox) -> None:
    run = _run(sandbox)
    assert run.code == 3, run.output
    for file, variables in SECRET_VARIABLES.items():
        line = next(line for line in run.output.splitlines() if line.strip().startswith(str(sandbox.deploy)) and
                    line.split(":")[0].endswith(file))
        for variable in variables:
            assert variable in line
    assert (sandbox.deploy / "compose.yaml").is_file()


def test_without_the_vault_existing_secrets_files_are_enough(sandbox: Sandbox) -> None:
    assert _run(sandbox).code == 3
    for file in SECRET_VARIABLES:
        path = sandbox.deploy / "secrets" / file
        path.write_text(data="A='b'\n", encoding="utf-8")
        path.chmod(mode=0o600)
    run = _run(sandbox)
    assert run.code == 0, run.output


def test_each_absent_secret_of_the_vault_is_listed_before_any_change(sandbox: Sandbox) -> None:
    _secrets_env(sandbox=sandbox, overrides={"LM_API_TOKEN": "Absent system|token",
                                             "LITELLM_SALT_KEY": "LiteLLM keys|no_such_key"})
    run = _run(sandbox)
    assert run.code == 1, run.output
    assert "LM_API_TOKEN" in run.output and "LITELLM_SALT_KEY" in run.output
    assert not (sandbox.home / "containers").exists()


def test_a_value_with_a_single_quote_stops_the_run_and_leaves_no_file(sandbox: Sandbox) -> None:
    _secrets_env(sandbox=sandbox, overrides={"OPENCODE_PASSWORD": "OpenCode|quoted"})
    run = _run(sandbox)
    assert run.code != 0
    assert "OPENCODE_PASSWORD" in run.output and "it's" not in run.output
    secrets = sandbox.deploy / "secrets"
    assert not list(secrets.glob("*.prepare.tmp"))
    assert not list(secrets.glob("*.env"))
