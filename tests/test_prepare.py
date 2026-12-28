"""Runs of prepare.sh in a sandbox: a temporary HOME and PATH shims for id, getent and the vault tool creds.

No service user is configured, so the script runs each step as the user of the test. The shim of creds gives fixed
test values that hold a marker: no output of the script may hold the marker.
"""

import os
import shutil
import stat
import subprocess
from dataclasses import dataclass
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
MARKER = "TESTSECRET"
SERVICES_WITH_GRANTS = ("gustav_agent_broker", "gustav_claude_server", "gustav_audio_service", "gustav_voice_code")
SECRET_VARIABLES: dict[str, tuple[str, ...]] = {
    "postgres.env": ("POSTGRES_PASSWORD", "LITELLM_DB_PASSWORD", "BROKER_DB_PASSWORD", "VOICE_CODE_DB_PASSWORD"),
    "litellm.env": ("DATABASE_PASSWORD", "LITELLM_MASTER_KEY", "LITELLM_SALT_KEY", "LITELLM_OPENCODE_KEY"),
    "opencode.env": ("OPENCODE_PASSWORD", "LITELLM_API_KEY"),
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
# get-system: the keys of a system; the system "Absent system" does not exist. get-secret: a test value; for the key
# "quoted" a value with a single quote; for "backslash" a value that ends with a backslash; for "special" a value with
# characters that the env file must keep: $, #, a space, a double quote and a backslash.
CREDS_SHIM = f"""#!/bin/sh
[ "$1" = --vault-home ] || exit 9
shift 2
case "$1" in
  get-system)
    [ "$2" = "Absent system" ] && {{ echo "error: unknown system '$2'" >&2; exit 1; }}
    printf '%s\\n  url:            -\\n  secrets:        password, master_key, salt_key, token, quoted, backslash, special, key with space\\n  authority info: secrets: not, keys\\n' "$2" ;;
  get-secret)
    [ "$3" = quoted ] && {{ printf "it's\\n"; exit 0; }}
    [ "$3" = backslash ] && {{ printf 'abc\\\\\\n'; exit 0; }}
    [ "$3" = special ] && {{ printf '%s\\n' 'pa$$ #w"d\\x{MARKER}y'; exit 0; }}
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
            "BROKER_DB_PASSWORD": "Broker database|password", "VOICE_CODE_DB_PASSWORD": "Voice Code database|password",
            "DATABASE_PASSWORD": "LiteLLM database|password", "LITELLM_MASTER_KEY": "LiteLLM keys|master_key",
            "LITELLM_SALT_KEY": "LiteLLM keys|salt_key", "LITELLM_OPENCODE_KEY": "LiteLLM opencode|token",
            "OPENCODE_PASSWORD": "OpenCode|password", "LITELLM_API_KEY": "LiteLLM opencode|token"} | overrides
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


def _write_secrets_files(sandbox: Sandbox, skip: str) -> None:
    for file, variables in SECRET_VARIABLES.items():
        path = sandbox.deploy / "secrets" / file
        path.write_text(data="".join(f"{name}='v'\n" for name in variables if name != skip), encoding="utf-8")
        path.chmod(mode=0o600)


def test_without_the_vault_existing_secrets_files_are_enough(sandbox: Sandbox) -> None:
    assert _run(sandbox).code == 3
    _write_secrets_files(sandbox=sandbox, skip="")
    run = _run(sandbox)
    assert run.code == 0, run.output


def test_without_the_vault_a_missing_variable_is_listed(sandbox: Sandbox) -> None:
    assert _run(sandbox).code == 3
    _write_secrets_files(sandbox=sandbox, skip="LITELLM_SALT_KEY")
    run = _run(sandbox)
    assert run.code == 3, run.output
    assert "litellm.env: LITELLM_SALT_KEY" in run.output


@pytest.mark.parametrize("value", ["", "''"])
def test_without_the_vault_an_empty_value_is_listed(sandbox: Sandbox, value: str) -> None:
    assert _run(sandbox).code == 3
    _write_secrets_files(sandbox=sandbox, skip="")
    path = sandbox.deploy / "secrets" / "litellm.env"
    text = path.read_text(encoding="utf-8").replace("LITELLM_SALT_KEY='v'", f"LITELLM_SALT_KEY={value}")
    path.write_text(data=text, encoding="utf-8")
    run = _run(sandbox)
    assert run.code == 3, run.output
    assert "litellm.env: LITELLM_SALT_KEY" in run.output


def test_a_dry_run_without_the_vault_lists_the_missing_files_and_changes_nothing(sandbox: Sandbox) -> None:
    run = _run(sandbox, "--dry-run")
    assert run.code == 0, run.output
    assert "opencode.env: OPENCODE_PASSWORD LITELLM_API_KEY" in run.output
    assert not (sandbox.home / "containers").exists()


def test_a_missing_line_of_secrets_env_is_listed_before_any_change(sandbox: Sandbox) -> None:
    _secrets_env(sandbox=sandbox, overrides={})
    path = sandbox.host / "config" / "secrets.env"
    lines = [line for line in path.read_text(encoding="utf-8").splitlines()
             if not line.startswith("OPENCODE_PASSWORD=")]
    path.write_text(data="\n".join(lines) + "\n", encoding="utf-8")
    run = _run(sandbox)
    assert run.code == 1, run.output
    assert "OPENCODE_PASSWORD=<system>|<key>" in run.output
    assert not (sandbox.home / "containers").exists()


def test_different_references_of_the_litellm_database_password_stop_the_run(sandbox: Sandbox) -> None:
    _secrets_env(sandbox=sandbox, overrides={"DATABASE_PASSWORD": "Other|password"})
    run = _run(sandbox)
    assert run.code == 1, run.output
    assert "DATABASE_PASSWORD and LITELLM_DB_PASSWORD" in run.output
    assert not (sandbox.home / "containers").exists()


def test_different_references_of_the_opencode_key_stop_the_run(sandbox: Sandbox) -> None:
    _secrets_env(sandbox=sandbox, overrides={"LITELLM_API_KEY": "Other|token"})
    run = _run(sandbox)
    assert run.code == 1, run.output
    assert "LITELLM_OPENCODE_KEY and LITELLM_API_KEY" in run.output
    assert not (sandbox.home / "containers").exists()


EXTRA = {"LITELLM_EXTRA_VARIABLES": "LMSTUDIO_API_KEY CLOUDFLARE_ACCOUNT_ID",
         "LMSTUDIO_API_KEY": "LM Studio|token", "CLOUDFLARE_ACCOUNT_ID": "Cloudflare|token"}


def test_the_extra_variables_of_litellm_are_written_into_its_secrets_file(sandbox: Sandbox) -> None:
    _secrets_env(sandbox=sandbox, overrides=EXTRA)
    run = _run(sandbox)
    assert run.code == 0, run.output
    assert MARKER not in run.output
    litellm = (sandbox.deploy / "secrets" / "litellm.env").read_text(encoding="utf-8")
    assert "\nLMSTUDIO_API_KEY='LM Studio-token-" in litellm
    assert "\nCLOUDFLARE_ACCOUNT_ID='Cloudflare-token-" in litellm
    assert "LMSTUDIO_API_KEY" not in (sandbox.deploy / "secrets" / "opencode.env").read_text(encoding="utf-8")


@pytest.mark.parametrize("names",
                         ["LITELLM_MASTER_KEY", "DATABASE_HOST", "lower_case", "LMSTUDIO_API_KEY LMSTUDIO_API_KEY"])
def test_an_extra_variable_with_a_used_or_invalid_name_stops_the_run(sandbox: Sandbox, names: str) -> None:
    _secrets_env(sandbox=sandbox, overrides=EXTRA | {"LITELLM_EXTRA_VARIABLES": names})
    run = _run(sandbox)
    assert run.code == 1, run.output
    assert "LITELLM_EXTRA_VARIABLES" in run.output
    assert not (sandbox.home / "containers").exists()


def test_an_extra_variable_without_its_line_is_listed_before_any_change(sandbox: Sandbox) -> None:
    _secrets_env(sandbox=sandbox, overrides={"LITELLM_EXTRA_VARIABLES": "LMSTUDIO_API_KEY"})
    run = _run(sandbox)
    assert run.code == 1, run.output
    assert "LMSTUDIO_API_KEY=<system>|<key>" in run.output
    assert not (sandbox.home / "containers").exists()


def test_the_litellm_configuration_of_the_host_replaces_the_default(sandbox: Sandbox, tmp_path: Path) -> None:
    _secrets_env(sandbox=sandbox, overrides={})
    project = _project_copy(tmp_path=tmp_path)
    assert _run_project(sandbox=sandbox, project=project).code == 0
    first = _hashes(sandbox=sandbox)
    host_config = sandbox.host / "config" / "litellm" / "config.yaml"
    host_config.parent.mkdir(parents=True)
    host_config.write_text(data="model_list: []\n# host\n", encoding="utf-8")
    run = _run_project(sandbox=sandbox, project=project)
    assert run.code == 0, run.output
    deployed = sandbox.deploy / "config" / "litellm" / "config.yaml"
    assert deployed.read_text(encoding="utf-8") == "model_list: []\n# host\n"
    second = _hashes(sandbox=sandbox)
    assert second["LITELLM_CONFIG_HASH"] != first["LITELLM_CONFIG_HASH"]
    assert second["LITELLM_KEYS_CONFIG_HASH"] == first["LITELLM_KEYS_CONFIG_HASH"]
    host_config.unlink()
    assert _run_project(sandbox=sandbox, project=project).code == 0
    assert deployed.read_text(encoding="utf-8") == (project / "config" / "litellm" / "config.yaml").read_text(
        encoding="utf-8")
    assert _hashes(sandbox=sandbox) == first


def test_an_unreadable_secrets_file_stops_the_run(sandbox: Sandbox) -> None:
    assert _run(sandbox).code == 3
    _write_secrets_files(sandbox=sandbox, skip="")
    (sandbox.deploy / "secrets" / "litellm.env").chmod(mode=0o000)
    run = _run(sandbox)
    assert run.code == 1, run.output
    assert "cannot read" in run.output


def test_each_absent_secret_of_the_vault_is_listed_before_any_change(sandbox: Sandbox) -> None:
    _secrets_env(sandbox=sandbox, overrides={"OPENCODE_PASSWORD": "Absent system|token",
                                             "LITELLM_SALT_KEY": "LiteLLM keys|no_such_key"})
    run = _run(sandbox)
    assert run.code == 1, run.output
    assert "OPENCODE_PASSWORD" in run.output and "LITELLM_SALT_KEY" in run.output
    assert "unknown system" in run.output
    assert not (sandbox.home / "containers").exists()


def test_a_key_with_a_space_and_only_the_first_secrets_line_count(sandbox: Sandbox) -> None:
    _secrets_env(sandbox=sandbox, overrides={"OPENCODE_PASSWORD": "OpenCode|key with space"})
    assert _run(sandbox).code == 0
    _secrets_env(sandbox=sandbox, overrides={"OPENCODE_PASSWORD": "OpenCode|keys"})
    run = _run(sandbox)
    assert run.code == 1, run.output
    assert "has no key 'keys'" in run.output


def test_a_value_with_a_single_quote_stops_the_run_and_leaves_no_file(sandbox: Sandbox) -> None:
    _secrets_env(sandbox=sandbox, overrides={"OPENCODE_PASSWORD": "OpenCode|quoted"})
    run = _run(sandbox)
    assert run.code == 1, run.output
    assert "OPENCODE_PASSWORD" in run.output and "it's" not in run.output
    assert not sandbox.deploy.exists()
    assert not _staging_folders(sandbox=sandbox)


def test_a_value_that_ends_with_a_backslash_stops_the_run(sandbox: Sandbox) -> None:
    _secrets_env(sandbox=sandbox, overrides={"LITELLM_MASTER_KEY": "LiteLLM keys|backslash"})
    run = _run(sandbox)
    assert run.code == 1, run.output
    assert "LITELLM_MASTER_KEY" in run.output
    assert not sandbox.deploy.exists()
    assert not _staging_folders(sandbox=sandbox)


def test_a_failed_read_keeps_the_old_secrets_files(sandbox: Sandbox) -> None:
    _secrets_env(sandbox=sandbox, overrides={})
    assert _run(sandbox).code == 0
    before = {path.name: path.read_text(encoding="utf-8") for path in (sandbox.deploy / "secrets").glob("*.env")}
    compose_before = (sandbox.deploy / "compose.yaml").stat().st_mtime_ns
    _secrets_env(sandbox=sandbox, overrides={"OPENCODE_PASSWORD": "OpenCode|quoted"})
    assert _run(sandbox).code == 1
    after = {path.name: path.read_text(encoding="utf-8") for path in (sandbox.deploy / "secrets").glob("*.env")}
    assert after == before
    assert (sandbox.deploy / "compose.yaml").stat().st_mtime_ns == compose_before


def _staging_folders(sandbox: Sandbox) -> list[Path]:
    return list((sandbox.home / "containers").glob(".gustav_aio.secrets.staging.*"))


def test_the_secrets_wait_beside_the_deploy_folder_and_never_in_the_temporary_folder(sandbox: Sandbox,
                                                                                     tmp_path: Path) -> None:
    temporary = tmp_path / "tmp"
    temporary.mkdir()
    sandbox.env["TMPDIR"] = str(temporary)
    _secrets_env(sandbox=sandbox, overrides={})
    run = _run(sandbox)
    assert run.code == 0, run.output
    assert not _staging_folders(sandbox=sandbox)
    assert not any(MARKER in path.read_text(encoding="utf-8", errors="replace")
                   for path in temporary.rglob("*") if path.is_file())
    _secrets_env(sandbox=sandbox, overrides={"OPENCODE_PASSWORD": "OpenCode|quoted"})
    assert _run(sandbox).code == 1
    assert not _staging_folders(sandbox=sandbox)
    assert not list(temporary.rglob("*.env"))


FAILING_CREDS = """#!/bin/sh
[ "$1" = --vault-home ] || exit 9
shift 2
case "$1" in
  get-system) printf '%s\\n  secrets:        password, master_key, salt_key, token\\n' "$2" ;;
  get-secret) echo "error: the vault does not open" >&2; exit 1 ;;
esac
"""


def test_a_get_secret_that_fails_stops_the_run_before_any_change(sandbox: Sandbox, tmp_path: Path) -> None:
    shims = tmp_path / "shims"
    _shim(folder=shims, name="creds", text=FAILING_CREDS)
    _secrets_env(sandbox=sandbox, overrides={})
    run = _run(sandbox)
    assert run.code == 1, run.output
    assert "the vault does not open" in run.output
    assert not sandbox.deploy.exists()
    assert not _staging_folders(sandbox=sandbox)


def test_a_missing_vault_tool_stops_the_run(sandbox: Sandbox, tmp_path: Path) -> None:
    if shutil.which("creds", path="/usr/bin:/bin"):
        pytest.skip("the vault tool creds is installed on this machine")
    (tmp_path / "shims" / "creds").unlink()
    _secrets_env(sandbox=sandbox, overrides={})
    sandbox.env["PATH"] = f"{tmp_path / 'shims'}:/usr/bin:/bin"
    run = _run(sandbox)
    assert run.code == 1, run.output
    assert "creds" in run.output
    assert not (sandbox.home / "containers").exists()


def test_a_missing_vault_home_stops_the_run(sandbox: Sandbox) -> None:
    _secrets_env(sandbox=sandbox, overrides={})
    (sandbox.home / "vault").rmdir()
    run = _run(sandbox)
    assert run.code == 1, run.output
    assert "does not exist" in run.output
    assert not (sandbox.home / "containers").exists()


def _compose_dotenv(text: str) -> dict[str, str]:
    """The values of an env file, read with the rules of compose-go for single-quoted values: no expansion, and a
    backslash before a single quote escapes it."""
    values: dict[str, str] = {}
    for line in text.splitlines():
        if not line or line.startswith("#"):
            continue
        name, _, rest = line.partition("=")
        if not rest.startswith("'"):
            raise ValueError(f"not single-quoted: {name}")
        chars: list[str] = []
        index = 1
        while True:
            if index >= len(rest):
                raise ValueError(f"unterminated quoted value: {name}")
            char = rest[index]
            if char == "\\" and index + 1 < len(rest) and rest[index + 1] == "'":
                chars.append("'")
                index += 2
                continue
            if char == "'":
                break
            chars.append(char)
            index += 1
        if rest[index + 1:].strip():
            raise ValueError(f"text after the closing quote: {name}")
        values[name] = "".join(chars)
    return values


def test_each_written_value_reads_back_unchanged(sandbox: Sandbox) -> None:
    _secrets_env(sandbox=sandbox, overrides={"LITELLM_MASTER_KEY": "LiteLLM keys|special"})
    run = _run(sandbox)
    assert run.code == 0, run.output
    assert MARKER not in run.output
    values = _compose_dotenv(text=(sandbox.deploy / "secrets" / "litellm.env").read_text(encoding="utf-8"))
    assert values["LITELLM_MASTER_KEY"] == 'pa$$ #w"d\\x' + MARKER + "y"
    for file in SECRET_VARIABLES:
        assert set(_compose_dotenv(text=(sandbox.deploy / "secrets" / file).read_text(encoding="utf-8"))) \
            == set(SECRET_VARIABLES[file])


def _grants_override(sandbox: Sandbox, text: str) -> Path:
    path = sandbox.host / "grants" / "gustav_agent_broker" / "hostops-grants.override.yaml"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(data=text, encoding="utf-8")
    return path


def test_grants_files_get_their_values_and_a_stale_file_is_removed(sandbox: Sandbox) -> None:
    _secrets_env(sandbox=sandbox, overrides={})
    source = _grants_override(sandbox=sandbox, text="read: ${GUSTAV_CACHE_HOME}/x\n")
    assert _run(sandbox).code == 0
    target = sandbox.deploy / "grants" / "gustav_agent_broker" / "hostops-grants.override.yaml"
    assert target.read_text(encoding="utf-8") == f"read: {sandbox.home}/.cache/x\n"
    base = sandbox.deploy / "grants" / "gustav_agent_broker" / "hostops-grants.yaml"
    assert "image.repository: npstash/gustav_agent_broker" in base.read_text(encoding="utf-8")
    source.unlink()
    assert _run(sandbox).code == 0
    assert not target.exists()


def test_the_attestation_of_an_image_is_copied_and_a_stale_one_is_removed(sandbox: Sandbox, tmp_path: Path) -> None:
    _secrets_env(sandbox=sandbox, overrides={})
    project = _project_copy(tmp_path=tmp_path)
    source = project / "grants" / "gustav_claude_server" / "image-signature.json"
    source.write_text(data="{}", encoding="utf-8")
    assert _run_project(sandbox=sandbox, project=project).code == 0
    target = sandbox.deploy / "grants" / "gustav_claude_server" / "image-signature.json"
    assert target.read_text(encoding="utf-8") == "{}" and stat.S_IMODE(target.stat().st_mode) == 0o644
    source.unlink()
    assert _run_project(sandbox=sandbox, project=project).code == 0
    assert not target.exists()


def test_an_unknown_variable_of_a_grants_file_stops_the_run_before_any_change(sandbox: Sandbox) -> None:
    _secrets_env(sandbox=sandbox, overrides={})
    _grants_override(sandbox=sandbox, text="read: ${NOT_A_VARIABLE}/x\n")
    run = _run(sandbox)
    assert run.code == 1, run.output
    assert "NOT_A_VARIABLE" in run.output
    assert not (sandbox.home / "containers").exists()


HASH_VARIABLES: dict[str, str] = {"gustav_tunnel": "GUSTAV_TUNNEL_CONFIG_HASH", "litellm": "LITELLM_CONFIG_HASH",
                                  "litellm_keys": "LITELLM_KEYS_CONFIG_HASH", "postgres": "POSTGRES_CONFIG_HASH",
                                  "postgres_databases": "POSTGRES_DATABASES_CONFIG_HASH"}


def _project_copy(tmp_path: Path) -> Path:
    """A copy of the bundle files, so that a test can change one bundled file."""
    project = tmp_path / "project"
    project.mkdir()
    for name in ("prepare.sh", "compose.yaml"):
        shutil.copy2(src=ROOT / name, dst=project / name)
    for name in ("config", "grants"):
        shutil.copytree(src=ROOT / name, dst=project / name)
    return project


def _run_project(sandbox: Sandbox, project: Path) -> Run:
    command = ["bash", str(project / "prepare.sh"), "--override", str(sandbox.host / "compose.override.yaml")]
    result = subprocess.run(args=command, env=sandbox.env, capture_output=True, text=True)
    return Run(code=result.returncode, output=result.stdout + result.stderr)


def _hashes(sandbox: Sandbox) -> dict[str, str]:
    values: dict[str, str] = {}
    for line in (sandbox.deploy / ".env").read_text(encoding="utf-8").splitlines():
        name, _, value = line.partition("=")
        if name in HASH_VARIABLES.values():
            values[name] = value
    return values


def test_the_config_hashes_are_stable_and_change_only_for_the_changed_container(sandbox: Sandbox,
                                                                                 tmp_path: Path) -> None:
    _secrets_env(sandbox=sandbox, overrides={})
    project = _project_copy(tmp_path=tmp_path)
    assert _run_project(sandbox=sandbox, project=project).code == 0
    first = _hashes(sandbox=sandbox)
    assert set(first) == set(HASH_VARIABLES.values()) and all(len(value) == 16 for value in first.values())
    assert _run_project(sandbox=sandbox, project=project).code == 0
    assert _hashes(sandbox=sandbox) == first
    config = project / "config" / "litellm" / "config.yaml"
    config.write_text(data=config.read_text(encoding="utf-8") + "# changed\n", encoding="utf-8")
    assert _run_project(sandbox=sandbox, project=project).code == 0
    second = _hashes(sandbox=sandbox)
    assert second["LITELLM_CONFIG_HASH"] != first["LITELLM_CONFIG_HASH"]
    for name in ("GUSTAV_TUNNEL_CONFIG_HASH", "LITELLM_KEYS_CONFIG_HASH", "POSTGRES_CONFIG_HASH"):
        assert second[name] == first[name]


def test_config_files_are_updated_in_place_and_stale_files_are_removed(sandbox: Sandbox, tmp_path: Path) -> None:
    _secrets_env(sandbox=sandbox, overrides={})
    project = _project_copy(tmp_path=tmp_path)
    assert _run_project(sandbox=sandbox, project=project).code == 0
    deployed = sandbox.deploy / "config" / "gustav_tunnel" / "haproxy.cfg"
    folder_inode, file_inode = deployed.parent.stat().st_ino, deployed.stat().st_ino
    stale = sandbox.deploy / "config" / "litellm" / "old.yaml"
    stale.write_text(data="old\n", encoding="utf-8")
    source = project / "config" / "gustav_tunnel" / "haproxy.cfg"
    source.write_text(data=source.read_text(encoding="utf-8") + "# changed\n", encoding="utf-8")
    run = _run_project(sandbox=sandbox, project=project)
    assert run.code == 0, run.output
    assert deployed.read_text(encoding="utf-8").endswith("# changed\n")
    assert deployed.stat().st_ino == file_inode and deployed.parent.stat().st_ino == folder_inode
    assert not stale.exists()


def test_a_change_of_the_mode_only_of_a_bundled_file_is_applied(sandbox: Sandbox, tmp_path: Path) -> None:
    _secrets_env(sandbox=sandbox, overrides={})
    project = _project_copy(tmp_path=tmp_path)
    assert _run_project(sandbox=sandbox, project=project).code == 0
    source = project / "config" / "postgres" / "initdb" / "10-litellm.sh"
    deployed = sandbox.deploy / "config" / "postgres" / "initdb" / "10-litellm.sh"
    source.chmod(mode=0o750)
    run = _run_project(sandbox=sandbox, project=project)
    assert run.code == 0, run.output
    assert stat.S_IMODE(deployed.stat().st_mode) & 0o100
