#!/usr/bin/env bash
# Prepare the deployment of the stack gustav_aio.
#   prepare.sh [--dry-run] [--override FILE]
#
# Run it as the user that deploys, not as root. The user must be in the group docker and must run commands as the
# service users with sudo -n. The release bundle holds this script; deploy-release.sh of the deployment project runs it
# with --override: the compose.override.yaml of the host. The folder of that file is the host folder: it holds
#   config/service.env    SERVICE_USER (the gustav services and their companions), OPENCODE_SERVICE_USER
#   config/secrets.env    optional: the vault home and the system and key of each secret (see "Secrets")
#   grants/<service>/     the grants files of the host: <daemon>-grants.override.yaml
#
# The script checks the values of the host first. Then it makes the host folders of each service, copies compose.yaml
# and the files of the bundle into the deploy folder ${HOME}/containers/gustav_aio/, writes .env, the grants files of
# each service and the secrets files. It changes no host folder or file that exists, except the files of the deploy
# folder.
#
# Exit codes: 0 done; 1 a value of the host is wrong, nothing is changed; 3 a secrets file is missing: the deploy must
# stop, the output lists each missing file and its variables.
set -euo pipefail

STACK="gustav_aio"
DAEMONS="hostops maya-creds-vaultkeeper-daemon"
# The services that have grants folders: the services that call hostops or the credential daemon.
GRANT_SERVICES="gustav_agent_broker gustav_claude_server gustav_audio_service gustav_voice_code gustav_security_scanner"
RENDER_GROUP="render"
DEVICES="/dev/dri /dev/accel/accel0"
HOSTOPS_SOCKET="/run/gustav/hostops.sock"
# The secrets files in the deploy folder and their variables: "<file>:<variable> ...". Each file is required.
SECRET_SPECS="postgres.env:POSTGRES_PASSWORD postgres.env:LITELLM_DB_PASSWORD
litellm.env:DATABASE_PASSWORD litellm.env:LITELLM_MASTER_KEY litellm.env:LITELLM_SALT_KEY
opencode.env:LM_API_TOKEN opencode.env:OPENCODE_PASSWORD opencode.env:CLOUDFLARE_ACCOUNT_ID
opencode.env:CLOUDFLARE_API_TOKEN"
SECRET_FILES="postgres.env litellm.env opencode.env"
PROJECT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

fail() { echo "prepare: $*" >&2; exit 1; }

dry=0 override=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) dry=1; shift ;;
        --override) [[ $# -ge 2 ]] || fail "--override needs a file"; override="$2"; shift 2 ;;
        *) echo "usage: prepare.sh [--dry-run] [--override FILE]" >&2; exit 2 ;;
    esac
done
act() { if [[ $dry -eq 1 ]]; then echo "prepare: would run: $*"; else "$@"; fi; }
config_value() { [[ -f "$2" ]] || return 0; sed -n "s/^$1=//p" "$2" | tail -n 1; }

[[ "$(id -u)" != "0" ]] || fail "do not run this script as root"
id -nG | tr ' ' '\n' | grep -qx docker || fail "the user $(id -un) is not in the group docker"
[[ -z "$override" || -f "$override" ]] || fail "the file $override does not exist"
override_dir=""
[[ -z "$override" ]] || override_dir="$(cd "$(dirname "$override")" && pwd)"

HOST_HOME="${HOME:?HOME is not set}"
DEPLOY_DIR="$HOST_HOME/containers/$STACK"
SECRETS_DIR="$DEPLOY_DIR/secrets"

# --- Service users ---------------------------------------------------------------------------------------------
# user_values PREFIX USER: set PREFIX_UID, PREFIX_GID and the XDG folders PREFIX_*_HOME of USER. Without USER: the
# values of the user that runs this script.
user_values() {
    local prefix="$1" user="$2" uid gid home entry
    if [[ -n "$user" ]]; then
        [[ "$user" =~ ^[a-z_][a-z0-9_-]*$ ]] || fail "the service user name is not valid: $user"
        entry="$(getent passwd "$user")" || fail "the service user $user does not exist"
        IFS=: read -r _ _ uid gid _ home _ <<< "$entry"
        [[ "$uid" != "0" && "$gid" != "0" ]] || fail "the service user $user has the UID 0 or the GID 0"
        sudo -n -u "$user" true 2>/dev/null || fail "the user $(id -un) cannot run commands as $user with sudo -n"
        printf -v "${prefix}_CONFIG_HOME" '%s' "$home/.config"
        printf -v "${prefix}_DATA_HOME" '%s' "$home/.local/share"
        printf -v "${prefix}_STATE_HOME" '%s' "$home/.local/state"
        printf -v "${prefix}_CACHE_HOME" '%s' "$home/.cache"
        printf -v "${prefix}_HOME_DIR" '%s' "$home"
        echo "prepare: service user $user ($uid:$gid)"
    else
        uid="$(id -u)" gid="$(id -g)"
        printf -v "${prefix}_CONFIG_HOME" '%s' "${XDG_CONFIG_HOME:-$HOST_HOME/.config}"
        printf -v "${prefix}_DATA_HOME" '%s' "${XDG_DATA_HOME:-$HOST_HOME/.local/share}"
        printf -v "${prefix}_STATE_HOME" '%s' "${XDG_STATE_HOME:-$HOST_HOME/.local/state}"
        printf -v "${prefix}_CACHE_HOME" '%s' "${XDG_CACHE_HOME:-$HOST_HOME/.cache}"
        printf -v "${prefix}_HOME_DIR" '%s' "$HOST_HOME"
    fi
    printf -v "${prefix}_UID" '%s' "$uid"
    printf -v "${prefix}_GID" '%s' "$gid"
    printf -v "${prefix}_USER" '%s' "$user"
}

SERVICE_ENV="${override_dir:+$override_dir/config/service.env}"
user_values GUSTAV "$(config_value SERVICE_USER "$SERVICE_ENV")"
user_values OPENCODE "$(config_value OPENCODE_SERVICE_USER "$SERVICE_ENV")"

# as_user USER COMMAND...: run COMMAND as USER, or as the user of this script when USER is empty.
as_user() { local user="$1"; shift; if [[ -n "$user" ]]; then act sudo -n -u "$user" "$@"; else act "$@"; fi; }
read_user() { local user="$1"; shift; if [[ -n "$user" ]]; then sudo -n -u "$user" "$@"; else "$@"; fi; }

# --- Values of the host -----------------------------------------------------------------------------------------
RENDER_GID="$(getent group "$RENDER_GROUP" | cut -d: -f3)" || true
[[ -n "$RENDER_GID" ]] || fail "the group $RENDER_GROUP does not exist"
[[ "$RENDER_GID" != "0" ]] || fail "the group $RENDER_GROUP has the GID 0"
for device in $DEVICES; do
    [[ -e "$device" ]] || echo "prepare: warning: the device $device does not exist: gustav_audio_service does not start" >&2
done

# The host operation service: the security scanner calls it when the override mounts its socket folder.
if [[ -n "$override" ]] && grep -q '/run/gustav' "$override"; then
    [[ -S "$HOSTOPS_SOCKET" ]] || fail "the socket $HOSTOPS_SOCKET of hostops does not exist: install gustav-hostops"
    read_user "$GUSTAV_USER" test -w "$HOSTOPS_SOCKET" \
        || fail "the service user ${GUSTAV_USER:-$(id -un)} cannot write to $HOSTOPS_SOCKET"
fi

# The workspaces of gustav_claude_server: GUSTAV_CLAUDE_SERVER_WORKSPACES of its config.env, else its data folder.
CLAUDE_CONFIG_ENV="$GUSTAV_CONFIG_HOME/gustav_claude_server/config.env"
if [[ -z "${GUSTAV_CLAUDE_SERVER_WORKSPACES:-}" ]] && read_user "$GUSTAV_USER" test -f "$CLAUDE_CONFIG_ENV"; then
    GUSTAV_CLAUDE_SERVER_WORKSPACES="$(read_user "$GUSTAV_USER" cat "$CLAUDE_CONFIG_ENV" \
        | sed -n 's/^GUSTAV_CLAUDE_SERVER_WORKSPACES=//p' | tail -n 1)"
fi
GUSTAV_CLAUDE_SERVER_WORKSPACES="${GUSTAV_CLAUDE_SERVER_WORKSPACES:-$GUSTAV_DATA_HOME/gustav_claude_server/workspaces}"
[[ "$GUSTAV_CLAUDE_SERVER_WORKSPACES" == /* ]] || fail "GUSTAV_CLAUDE_SERVER_WORKSPACES must be an absolute path"
OPENCODE_WORKSPACE="$OPENCODE_HOME_DIR/workspace"

VARS="GUSTAV_UID GUSTAV_GID GUSTAV_CONFIG_HOME GUSTAV_DATA_HOME GUSTAV_STATE_HOME GUSTAV_CACHE_HOME
OPENCODE_UID OPENCODE_GID OPENCODE_CONFIG_HOME OPENCODE_DATA_HOME OPENCODE_STATE_HOME OPENCODE_CACHE_HOME
OPENCODE_WORKSPACE RENDER_GID GUSTAV_CLAUDE_SERVER_WORKSPACES"
VARS="$(echo $VARS)"

# --- Secrets: the check before each change ---------------------------------------------------------------------
# config/secrets.env of the host folder is optional. With it, this script reads each secret with the vault tool creds
# of maya-creds and writes the secrets files. It gives
#   VAULT_HOME=<the vault home on this host>
#   <VARIABLE>=<system>|<key>    for each variable of SECRET_SPECS
# Without it, the host puts the secrets files into the deploy folder by hand; the script lists each missing file.
SECRETS_ENV="${override_dir:+$override_dir/config/secrets.env}"
use_vault=0
if [[ -n "$SECRETS_ENV" && -f "$SECRETS_ENV" ]]; then
    use_vault=1
    VAULT_HOME="$(config_value VAULT_HOME "$SECRETS_ENV")"
    [[ -n "$VAULT_HOME" ]] || fail "VAULT_HOME is not set in $SECRETS_ENV"
    missing_config=""
    for spec in $SECRET_SPECS; do
        variable="${spec#*:}"
        reference="$(config_value "$variable" "$SECRETS_ENV")"
        [[ "$reference" == *"|"* && -n "${reference%|*}" && -n "${reference##*|}" ]] \
            || missing_config+="  $variable=<system>|<key>"$'\n'
    done
    [[ -z "$missing_config" ]] || fail "$SECRETS_ENV lacks these lines:"$'\n'"${missing_config%$'\n'}"
    if [[ $dry -eq 1 ]]; then
        echo "prepare: would check each system and key of $SECRETS_ENV in the vault home $VAULT_HOME"
    else
        command -v creds >/dev/null || fail "the vault tool creds of maya-creds is not installed"
        [[ -d "$VAULT_HOME" ]] || fail "the vault home $VAULT_HOME does not exist"
        # get-system shows the names of the keys of a system, no value.
        missing_vault=""
        for spec in $SECRET_SPECS; do
            variable="${spec#*:}"
            reference="$(config_value "$variable" "$SECRETS_ENV")"
            system="${reference%|*}" key="${reference##*|}"
            keys="$(creds --vault-home "$VAULT_HOME" get-system "$system" 2>/dev/null \
                | sed -n 's/^[[:space:]]*secrets:[[:space:]]*//p' | tr ',' '\n' | tr -d ' ')" || keys=""
            grep -qx -- "$key" <<< "$keys" || missing_vault+="  $variable: the system '$system' has no key '$key'"$'\n'
        done
        [[ -z "$missing_vault" ]] \
            || fail "the vault $VAULT_HOME lacks these secrets:"$'\n'"${missing_vault%$'\n'}"
    fi
fi
# Compose reads the secrets files as the user that deploys: each file that exists must be readable for it.
for file in $SECRET_FILES; do
    [[ ! -e "$SECRETS_DIR/$file" || -r "$SECRETS_DIR/$file" ]] \
        || fail "the user $(id -un) cannot read $SECRETS_DIR/$file"
done

# --- Host folders -----------------------------------------------------------------------------------------------
# mkdir -p changes no folder that exists.
as_user "$GUSTAV_USER" mkdir -p \
    "$GUSTAV_CONFIG_HOME/gustav_agent_broker" \
    "$GUSTAV_CONFIG_HOME/gustav_claude_server" \
    "$GUSTAV_DATA_HOME/gustav_claude_server/claude" \
    "$GUSTAV_STATE_HOME/gustav_claude_server" \
    "$GUSTAV_CLAUDE_SERVER_WORKSPACES" \
    "$GUSTAV_CONFIG_HOME/gustav_audio_service" \
    "$GUSTAV_CACHE_HOME/gustav_audio_service" \
    "$GUSTAV_CONFIG_HOME/gustav_voice_code" \
    "$GUSTAV_STATE_HOME/gustav_voice_code" \
    "$GUSTAV_CACHE_HOME/gustav_voice_code" \
    "$GUSTAV_CONFIG_HOME/gustav_security_scanner" \
    "$GUSTAV_DATA_HOME/gustav_security_scanner" \
    "$GUSTAV_STATE_HOME/gustav_security_scanner" \
    "$GUSTAV_CACHE_HOME/gustav_security_scanner-trivy" \
    "$GUSTAV_CONFIG_HOME/livekit" \
    "$GUSTAV_DATA_HOME/webdav/files" \
    "$GUSTAV_DATA_HOME/webdav/state" \
    "$GUSTAV_DATA_HOME/postgres"
as_user "$OPENCODE_USER" mkdir -p \
    "$OPENCODE_CONFIG_HOME/opencode" \
    "$OPENCODE_DATA_HOME/opencode" \
    "$OPENCODE_STATE_HOME/opencode" \
    "$OPENCODE_CACHE_HOME/opencode" \
    "$OPENCODE_WORKSPACE"
# Files that a container mounts and that must exist.
if ! read_user "$GUSTAV_USER" test -e "$GUSTAV_DATA_HOME/gustav_claude_server/claude.json"; then
    as_user "$GUSTAV_USER" sh -c 'printf "{}\n" > "$1"' sh "$GUSTAV_DATA_HOME/gustav_claude_server/claude.json"
fi
read_user "$GUSTAV_USER" test -s "$GUSTAV_CONFIG_HOME/livekit/keys.yaml" \
    || echo "prepare: warning: $GUSTAV_CONFIG_HOME/livekit/keys.yaml is missing or empty: livekit does not start" >&2

# --- Deploy folder ----------------------------------------------------------------------------------------------
# The default configurations of the tunnel and of LiteLLM, and the init script of PostgreSQL, are files of the bundle:
# the containers mount them from the deploy folder. They hold no host value.
act mkdir -p "$DEPLOY_DIR/postgres"
act cp "$PROJECT/compose.yaml" "$DEPLOY_DIR/compose.yaml"
if [[ -n "$override" ]]; then
    act cp "$override" "$DEPLOY_DIR/compose.override.yaml"
else
    act rm -f "$DEPLOY_DIR/compose.override.yaml"
fi
act rm -rf "$DEPLOY_DIR/config"
act cp -R "$PROJECT/config" "$DEPLOY_DIR/config"
act chmod -R a+rX "$DEPLOY_DIR/config"
# initdb needs a passwd entry of the process user.
if [[ $dry -eq 1 ]]; then
    echo "prepare: would write $DEPLOY_DIR/postgres/passwd"
else
    printf 'postgres:x:%s:%s:PostgreSQL:/var/lib/postgresql:/sbin/nologin\n' "$GUSTAV_UID" "$GUSTAV_GID" \
        > "$DEPLOY_DIR/postgres/passwd"
    chmod 644 "$DEPLOY_DIR/postgres/passwd"
fi

if [[ $dry -eq 1 ]]; then
    echo "prepare: would write $DEPLOY_DIR/.env:"
else
    {
        echo "# Written by prepare.sh. Do not edit: run prepare.sh again."
        for var in $VARS; do printf '%s=%s\n' "$var" "${!var}"; done
    } > "$DEPLOY_DIR/.env"
    echo "prepare: wrote $DEPLOY_DIR/.env:"
fi
for var in $VARS; do printf '  %s=%s\n' "$var" "${!var}"; done

# --- Grants -----------------------------------------------------------------------------------------------------
# The daemons find the grants of a caller in ${HOME}/containers/gustav_aio/grants/<compose service>/: the grants
# folder pattern of their host configuration is {deploy_folder}/grants/{service}.
write_grants() {
    local source="$1" target="$2" text name pattern value
    text="$(cat "$source")"
    for name in $({ grep -o '\${[A-Za-z_][A-Za-z0-9_]*}' "$source" || true; } | sed 's/^\${//; s/}$//' | sort -u); do
        [[ " $VARS " == *" $name "* && -n "${!name}" ]] || fail "$source: \${$name} has no value in .env"
        pattern="\${$name}"
        value="${!name}"
        text="${text//"$pattern"/"$value"}"
    done
    if [[ $dry -eq 1 ]]; then
        echo "prepare: would write $target from $source, mode 644"
        return 0
    fi
    printf '%s\n' "$text" > "$target.prepare.tmp"
    chmod 644 "$target.prepare.tmp"
    mv -f "$target.prepare.tmp" "$target"
    echo "prepare: wrote $target from $source"
}
for service in $GRANT_SERVICES; do
    act mkdir -p "$DEPLOY_DIR/grants/$service"
    for daemon in $DAEMONS; do
        for name in "$daemon-grants.yaml" "$daemon-grants.override.yaml"; do
            if [[ "$name" == *.override.yaml ]]; then
                source="${override_dir:+$override_dir/grants/$service/$name}"
            else
                source="$PROJECT/grants/$service/$name"
            fi
            if [[ -n "$source" && -f "$source" ]]; then
                write_grants "$source" "$DEPLOY_DIR/grants/$service/$name"
            elif [[ -e "$DEPLOY_DIR/grants/$service/$name" ]]; then
                act rm -f "$DEPLOY_DIR/grants/$service/$name"
            fi
        done
    done
done

# --- Secrets ----------------------------------------------------------------------------------------------------
# The gustav services read their secrets from the credential daemon. PostgreSQL, LiteLLM and opencode get theirs from
# the env files in the folder secrets/ of the deploy folder: owner the user that deploys, mode 600, folder mode 700.
# Compose reads them as that user and gives each value to its container as an environment variable.
# A value never passes through a variable of this script, an argument or the output.
act mkdir -p "$SECRETS_DIR"
act chmod 700 "$SECRETS_DIR"

staged=""
remove_staged() { [[ -z "$staged" ]] || rm -f $staged; }
trap remove_staged EXIT

# checked_value: copy the standard input to the standard output without its last line end. Stop for an empty value
# and for a value with a line end or a single quote: the env file gives each value in single quotes.
checked_value() {
    python3 -c '
import sys
value = sys.stdin.read()
value = value[:-1] if value.endswith("\n") else value
if not value or "\n" in value or "\r" in value or "\x27" in value:
    sys.exit("the value is empty, or it has a line end or a single quote")
sys.stdout.write(value)
'
}
# write_value VARIABLE: write VARIABLE='<value>' of the vault.
write_value() {
    local variable="$1" reference system key
    reference="$(config_value "$variable" "$SECRETS_ENV")"
    system="${reference%|*}" key="${reference##*|}"
    printf "%s='" "$variable"
    creds --vault-home "$VAULT_HOME" get-secret "$system" "$key" | checked_value \
        || { echo "prepare: the secret of $variable (system '$system', key '$key') cannot be used" >&2; return 1; }
    printf "'\n"
}

if [[ $use_vault -eq 1 ]]; then
    if [[ $dry -eq 1 ]]; then
        echo "prepare: would write $SECRET_FILES into $SECRETS_DIR from the vault home $VAULT_HOME"
    else
        for file in $SECRET_FILES; do
            target="$SECRETS_DIR/$file"
            staged+=" $target.prepare.tmp"
            (
                umask 077
                {
                    echo "# Written by prepare.sh from the vault. Do not edit: run prepare.sh again."
                    for spec in $SECRET_SPECS; do
                        [[ "${spec%%:*}" == "$file" ]] || continue
                        write_value "${spec#*:}"
                    done
                } > "$target.prepare.tmp"
            )
        done
        # Each read succeeded: replace the files.
        for file in $SECRET_FILES; do
            chmod 600 "$SECRETS_DIR/$file.prepare.tmp"
            mv -f "$SECRETS_DIR/$file.prepare.tmp" "$SECRETS_DIR/$file"
        done
        staged=""
        echo "prepare: wrote $SECRET_FILES into $SECRETS_DIR from the vault"
    fi
fi

# Each secrets file is required: without one, docker compose up fails. List each missing file with its variables.
missing_files=""
for file in $SECRET_FILES; do
    [[ -e "$SECRETS_DIR/$file" ]] && continue
    [[ $dry -eq 1 && $use_vault -eq 1 ]] && continue
    variables=""
    for spec in $SECRET_SPECS; do [[ "${spec%%:*}" == "$file" ]] && variables+=" ${spec#*:}"; done
    missing_files+="  $SECRETS_DIR/$file:$variables"$'\n'
done
if [[ -n "$missing_files" ]]; then
    echo "prepare: these secrets files are missing (owner $(id -un), mode 600, one VARIABLE='value' line each):" >&2
    printf '%s' "$missing_files" >&2
    echo "prepare: add config/secrets.env to the host folder, or write the files, then deploy again" >&2
    [[ $dry -eq 1 ]] || exit 3
fi
