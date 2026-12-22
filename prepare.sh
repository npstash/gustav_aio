#!/usr/bin/env bash
# Prepare the deployment of the stack gustav_aio.
#   prepare.sh [--dry-run] [--override FILE]
#
# Run it as the user that deploys, not as root. The user must be in the group docker and must run commands as the
# service users with sudo -n. The release bundle holds this script; deploy-release.sh of the deployment project runs it
# with --override: the compose.override.yaml of the host. The folder of that file is the host folder: it holds
#   config/service.env    SERVICE_USER (the gustav services and their companions), OPENCODE_SERVICE_USER
#   config/secrets.env    the vault home and the systems of the secrets that this script writes (see "Secrets")
#   grants/<service>/     the grants files of the host: <daemon>-grants.override.yaml
#
# The script makes the host folders of each service, copies compose.yaml and the files of the bundle into the deploy
# folder ${HOME}/containers/gustav_aio/, writes .env, writes the grants files of each service and writes the secrets
# files of the containers that cannot read the credential daemon. It changes no folder or file that exists, except
# the copies in the deploy folder, the grants files and the secrets files.
set -euo pipefail

STACK="gustav_aio"
DAEMONS="hostops maya-creds-vaultkeeper-daemon"
# The services that have grants folders: the services that call hostops or the credential daemon.
GRANT_SERVICES="gustav_agent_broker gustav_claude_server gustav_audio_service gustav_voice_code gustav_security_scanner"
RENDER_GROUP="render"
DEVICES="/dev/dri /dev/accel/accel0"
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
    "$GUSTAV_CONFIG_HOME/gustav_tunnel" \
    "$GUSTAV_DATA_HOME/webdav/files" \
    "$GUSTAV_DATA_HOME/webdav/state" \
    "$GUSTAV_CONFIG_HOME/litellm" \
    "$GUSTAV_CONFIG_HOME/postgres" \
    "$GUSTAV_DATA_HOME/postgres"
as_user "$OPENCODE_USER" mkdir -p \
    "$OPENCODE_CONFIG_HOME/opencode" \
    "$OPENCODE_DATA_HOME/opencode" \
    "$OPENCODE_STATE_HOME/opencode" \
    "$OPENCODE_CACHE_HOME/opencode" \
    "$OPENCODE_WORKSPACE"
# Files that a container mounts and that must exist. The secrets of opencode stay out of git: the host fills the file.
if ! read_user "$GUSTAV_USER" test -e "$GUSTAV_DATA_HOME/gustav_claude_server/claude.json"; then
    as_user "$GUSTAV_USER" sh -c 'printf "{}\n" > "$1"' sh "$GUSTAV_DATA_HOME/gustav_claude_server/claude.json"
fi
if ! read_user "$OPENCODE_USER" test -e "$OPENCODE_CONFIG_HOME/opencode/opencode.env"; then
    as_user "$OPENCODE_USER" install -m 640 /dev/null "$OPENCODE_CONFIG_HOME/opencode/opencode.env"
fi
# The default configurations of the bundle, for a folder that has none.
install_default() {
    local source="$1" target="$2"
    read_user "$GUSTAV_USER" test -e "$target" && return 0
    as_user "$GUSTAV_USER" install -m 644 "$source" "$target"
}
install_default "$PROJECT/config/gustav_tunnel/haproxy.cfg" "$GUSTAV_CONFIG_HOME/gustav_tunnel/haproxy.cfg"
install_default "$PROJECT/config/litellm/config.yaml" "$GUSTAV_CONFIG_HOME/litellm/config.yaml"
read_user "$GUSTAV_USER" test -s "$GUSTAV_CONFIG_HOME/livekit/keys.yaml" \
    || echo "prepare: warning: $GUSTAV_CONFIG_HOME/livekit/keys.yaml is missing or empty: livekit does not start" >&2

# --- Deploy folder ----------------------------------------------------------------------------------------------
act mkdir -p "$DEPLOY_DIR/postgres"
act cp "$PROJECT/compose.yaml" "$DEPLOY_DIR/compose.yaml"
if [[ -n "$override" ]]; then
    act cp "$override" "$DEPLOY_DIR/compose.override.yaml"
else
    act rm -f "$DEPLOY_DIR/compose.override.yaml"
fi
act rm -rf "$DEPLOY_DIR/postgres/initdb"
act cp -R "$PROJECT/config/postgres/initdb" "$DEPLOY_DIR/postgres/initdb"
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
# PostgreSQL and LiteLLM cannot read the credential daemon. This script reads their secrets from the vault with the
# vault tool of maya-creds and writes them into the configuration folders, mode 640, owner the service user.
# config/secrets.env of the host folder gives:
#   VAULT_HOME                 the vault home on this host
#   POSTGRES_ADMIN_SYSTEM      the system of the superuser password of PostgreSQL, key password
#   LITELLM_DATABASE_SYSTEM    the system of the database password of LiteLLM, key password
#   LITELLM_MASTER_SYSTEM      the system of the master key of LiteLLM, key master_key
# The values never pass through a variable of this script or its output.
SECRETS_ENV="${override_dir:+$override_dir/config/secrets.env}"
VAULT_HOME="$(config_value VAULT_HOME "$SECRETS_ENV")"
POSTGRES_ADMIN_SYSTEM="$(config_value POSTGRES_ADMIN_SYSTEM "$SECRETS_ENV")"
LITELLM_DATABASE_SYSTEM="$(config_value LITELLM_DATABASE_SYSTEM "$SECRETS_ENV")"
LITELLM_MASTER_SYSTEM="$(config_value LITELLM_MASTER_SYSTEM "$SECRETS_ENV")"
for name in VAULT_HOME POSTGRES_ADMIN_SYSTEM LITELLM_DATABASE_SYSTEM LITELLM_MASTER_SYSTEM; do
    [[ -n "${!name}" ]] || fail "$name is not set in config/secrets.env of the host folder"
done

secret() { creds --vault-home "$VAULT_HOME" get-secret "$1" "$2" | tr -d '\n'; }
# stage_secret TARGET: write the standard input into TARGET.prepare.tmp as the gustav service user, mode 640.
# commit_secret TARGET: replace TARGET with it. A failed read of the vault stops the script before the commit.
stage_secret() { read_user "$GUSTAV_USER" sh -c 'umask 027; cat > "$1.prepare.tmp"' sh "$1"; }
commit_secret() { read_user "$GUSTAV_USER" mv -f "$1.prepare.tmp" "$1"; }

if [[ $dry -eq 1 ]]; then
    echo "prepare: would write the secrets files of postgres and litellm from the vault home $VAULT_HOME"
else
    command -v creds >/dev/null || fail "the vault tool creds of maya-creds is not installed"
    superuser="$GUSTAV_CONFIG_HOME/postgres/superuser_password"
    database="$GUSTAV_CONFIG_HOME/postgres/litellm_password"
    litellm_env="$GUSTAV_CONFIG_HOME/litellm/litellm.env"
    secret "$POSTGRES_ADMIN_SYSTEM" password | stage_secret "$superuser"
    secret "$LITELLM_DATABASE_SYSTEM" password | stage_secret "$database"
    {
        printf 'DATABASE_URL=postgresql://litellm:'
        secret "$LITELLM_DATABASE_SYSTEM" password
        printf '@postgres:5432/litellm\nLITELLM_MASTER_KEY='
        secret "$LITELLM_MASTER_SYSTEM" master_key
        printf '\n'
    } | stage_secret "$litellm_env"
    for target in "$superuser" "$database" "$litellm_env"; do commit_secret "$target"; done
    echo "prepare: wrote the secrets files of postgres and litellm"
fi
