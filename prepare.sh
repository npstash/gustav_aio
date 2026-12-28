#!/usr/bin/env bash
# Prepare the deployment of the stack gustav_aio.
#   prepare.sh [--dry-run] [--override FILE]
#
# Run it as the user that deploys, not as root. The user must be in the group docker and must run commands as the
# service users with sudo -n. The release bundle holds this script; deploy-release.sh of the deployment project runs it
# with --override: the compose.override.yaml of the host. The folder of that file is the host folder: it holds
#   config/service.env    SERVICE_USER (the gustav services and their companions), OPENCODE_SERVICE_USER
#   config/secrets.env    optional: the vault home and the system and key of each secret (see "Secrets")
#   config/litellm/config.yaml   optional: the configuration of LiteLLM, in place of the default of the bundle
#   grants/<service>/     the grants files of the host: <daemon>-grants.override.yaml
#
# The script checks the values of the host, the grants files and the secrets first, and reads each secret of the vault
# into a private folder (mode 700) beside the deploy folder, never into the temporary folder of the system. Then it makes the host folders of each service, copies compose.yaml and the files of
# the bundle into the deploy folder ${HOME}/containers/gustav_aio/, writes .env and the grants files of each service, and
# moves the secrets files into place last. It changes no host folder or file that exists, except the files of the
# deploy folder.
#
# Exit codes: 0 done; 1 a check failed, and a failed check changes nothing (an error of the file system after the first
# change can leave a partial change); 3 a secrets file or a variable in it is missing or empty: the deploy must stop,
# the output lists each missing file and variable by name.
set -euo pipefail

STACK="gustav_aio"
DAEMONS="hostops maya-creds-vaultkeeper-daemon"
# The services that have grants folders: the services that call hostops or the credential daemon.
GRANT_SERVICES="gustav_agent_broker gustav_claude_server gustav_audio_service gustav_voice_code"
RENDER_GROUP="render"
DEVICES="/dev/dri /dev/accel/accel0"
SOCKET_DIR="/run/maya"
HOSTOPS_SOCKET="$SOCKET_DIR/hostops.sock"
DAEMON_SOCKET="$SOCKET_DIR/maya-creds-vaultkeeper-daemon.sock"
# The secrets files in the deploy folder and their variables: "<file>:<variable> ...". Each file is required.
# LITELLM_OPENCODE_KEY (LiteLLM) and LITELLM_API_KEY (opencode) are the same virtual key of LiteLLM.
SECRET_SPECS="postgres.env:POSTGRES_PASSWORD postgres.env:LITELLM_DB_PASSWORD postgres.env:BROKER_DB_PASSWORD
postgres.env:VOICE_CODE_DB_PASSWORD
litellm.env:DATABASE_PASSWORD litellm.env:LITELLM_MASTER_KEY litellm.env:LITELLM_SALT_KEY
litellm.env:LITELLM_OPENCODE_KEY opencode.env:OPENCODE_PASSWORD opencode.env:LITELLM_API_KEY"
# Names that config/secrets.env cannot give to LITELLM_EXTRA_VARIABLES: the names of the stack and of compose.yaml.
RESERVED_VARIABLES="VAULT_HOME LITELLM_EXTRA_VARIABLES HOME PATH DATABASE_HOST DATABASE_PORT DATABASE_USERNAME
DATABASE_NAME STORE_MODEL_IN_DB LITELLM_URL"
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

# The socket folder of hostops and of the credential daemon: compose.yaml mounts it into the gustav services that call
# them. Without it, these services do not start.
# A missing socket gives a warning: Docker then cannot make the containers that mount the folder, and
# docker compose up fails.
for socket in "$HOSTOPS_SOCKET" "$DAEMON_SOCKET"; do
    if [[ ! -S "$socket" ]]; then
        echo "prepare: warning: the socket $socket does not exist: install maya-hostops and" \
            "maya-creds-vaultkeeper-daemon, else docker compose up fails or the gustav services fail" >&2
    elif ! read_user "$GUSTAV_USER" test -w "$socket"; then
        fail "the service user ${GUSTAV_USER:-$(id -un)} cannot write to $socket"
    fi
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

# The checksum of the bundled configuration of a container: SHA-256 over the sorted relative paths and the contents of
# its files below config/<folder>. compose.yaml gives it as a label: a changed file changes the configuration of the
# container, and docker compose up -d makes the container again. A change of an env file needs no checksum: Compose
# puts the content of each env_file into the configuration of the container and makes it again on a change.
# The host can give its own configuration of LiteLLM: config/litellm/config.yaml of the host folder replaces the file of
# the bundle, and its checksum is part of the checksum of LiteLLM.
HOST_LITELLM_CONFIG=""
if [[ -n "$override_dir" && -f "$override_dir/config/litellm/config.yaml" ]]; then
    HOST_LITELLM_CONFIG="$override_dir/config/litellm/config.yaml"
    [[ -r "$HOST_LITELLM_CONFIG" ]] || fail "the user $(id -un) cannot read $HOST_LITELLM_CONFIG"
fi
# config_source FILE: the source of FILE, a path below config/ of the bundle, e.g. ./litellm/config.yaml.
config_source() {
    if [[ "$1" == "./litellm/config.yaml" && -n "$HOST_LITELLM_CONFIG" ]]; then
        printf '%s' "$HOST_LITELLM_CONFIG"
    else
        printf '%s' "$PROJECT/config/$1"
    fi
}
config_hash() {  # config_hash FOLDER
    local file digest
    (cd "$PROJECT/config/$1" && find . -type f -print0 | LC_ALL=C sort -z) | while IFS= read -r -d '' file; do
        digest="$(sha256sum < "$(config_source "./$1/${file#./}")")" || exit 1
        printf '%s  %s\n' "${digest%% *}" "$file"
    done | sha256sum | cut -c1-16
}
GUSTAV_TUNNEL_CONFIG_HASH="$(config_hash gustav_tunnel)"
LITELLM_CONFIG_HASH="$(config_hash litellm)"
LITELLM_KEYS_CONFIG_HASH="$(config_hash litellm_keys)"
POSTGRES_CONFIG_HASH="$(config_hash postgres)"
POSTGRES_DATABASES_CONFIG_HASH="$(config_hash postgres_databases)"

VARS="GUSTAV_UID GUSTAV_GID GUSTAV_CONFIG_HOME GUSTAV_DATA_HOME GUSTAV_STATE_HOME GUSTAV_CACHE_HOME
OPENCODE_UID OPENCODE_GID OPENCODE_CONFIG_HOME OPENCODE_DATA_HOME OPENCODE_STATE_HOME OPENCODE_CACHE_HOME
OPENCODE_WORKSPACE RENDER_GID GUSTAV_CLAUDE_SERVER_WORKSPACES
GUSTAV_TUNNEL_CONFIG_HASH LITELLM_CONFIG_HASH LITELLM_KEYS_CONFIG_HASH POSTGRES_CONFIG_HASH
POSTGRES_DATABASES_CONFIG_HASH"
VARS="$(echo $VARS)"

# --- Grants: the check before each change -----------------------------------------------------------------------
# grants_source SERVICE NAME: the source of a grants file, or nothing. The override files come from the host folder.
grants_source() {
    if [[ "$2" == *.override.yaml ]]; then
        printf '%s' "${override_dir:+$override_dir/grants/$1/$2}"
    else
        printf '%s' "$PROJECT/grants/$1/$2"
    fi
}
# grants_names FILE: the names of the ${NAME} variables of FILE.
grants_names() { { grep -o '\${[A-Za-z_][A-Za-z0-9_]*}' "$1" || true; } | sed 's/^\${//; s/}$//' | sort -u; }
missing_grants=""
for service in $GRANT_SERVICES; do
    for daemon in $DAEMONS; do
        for name in "$daemon-grants.yaml" "$daemon-grants.override.yaml"; do
            source="$(grants_source "$service" "$name")"
            [[ -n "$source" && -f "$source" ]] || continue
            for variable in $(grants_names "$source"); do
                [[ " $VARS " == *" $variable "* && -n "${!variable}" ]] \
                    || missing_grants+="  $source: \${$variable} has no value in .env"$'\n'
            done
        done
    done
done
[[ -z "$missing_grants" ]] || fail "these grants files use unknown variables:"$'\n'"${missing_grants%$'\n'}"

# --- Secrets: the check before each change ---------------------------------------------------------------------
# config/secrets.env of the host folder is optional. With it, this script reads each secret with the vault tool creds
# of maya-creds and writes the secrets files. It gives
#   VAULT_HOME=<the vault home on this host>
#   <VARIABLE>=<system>|<key>    for each variable of SECRET_SPECS
#   LITELLM_EXTRA_VARIABLES=<NAME> ...   optional: more variables of litellm.env, e.g. the API keys of the providers
#                                that the configuration of LiteLLM names as os.environ/<NAME>; each needs a
#                                <NAME>=<system>|<key> line too
# DATABASE_PASSWORD (LiteLLM) and LITELLM_DB_PASSWORD (PostgreSQL) must give the same system and key, and so must
# LITELLM_OPENCODE_KEY (LiteLLM) and LITELLM_API_KEY (opencode).
# Without it, the host puts the secrets files into the deploy folder by hand; the script lists each missing file and
# each missing variable.
SECRETS_ENV="${override_dir:+$override_dir/config/secrets.env}"
use_vault=0
# system_keys SYSTEM: the names of the keys of SYSTEM, one in each line. get-system shows no value. The message of the
# first failure of the vault tool goes into the file $vault_errors.
system_keys() {
    local output
    if ! output="$(creds --vault-home "$VAULT_HOME" get-system "$1" 2>"$vault_errors.last")"; then
        [[ -s "$vault_errors" ]] || head -n 3 "$vault_errors.last" > "$vault_errors"
        return 0
    fi
    # Only the first field line "secrets:"; the keys are separated by commas.
    awk 'sub(/^[[:space:]]*secrets:[[:space:]]*/, "") { n = split($0, keys, ","); for (i = 1; i <= n; i++) {
             key = keys[i]; gsub(/^[[:space:]]+|[[:space:]]+$/, "", key); if (key != "") print key }; exit }' <<< "$output"
}
if [[ -n "$SECRETS_ENV" && -f "$SECRETS_ENV" ]]; then
    use_vault=1
    VAULT_HOME="$(config_value VAULT_HOME "$SECRETS_ENV")"
    [[ -n "$VAULT_HOME" ]] || fail "VAULT_HOME is not set in $SECRETS_ENV"
    extra_variables="$(config_value LITELLM_EXTRA_VARIABLES "$SECRETS_ENV")"
    for variable in $extra_variables; do
        [[ "$variable" =~ ^[A-Z][A-Z0-9_]*$ ]] \
            || fail "$SECRETS_ENV: LITELLM_EXTRA_VARIABLES: '$variable' is not a name"
        # The names of the stack, and each name that the list gave before.
        [[ " $(echo $RESERVED_VARIABLES) " != *" $variable "* && " $(echo $SECRET_SPECS) " != *":$variable "* ]] \
            || fail "$SECRETS_ENV: LITELLM_EXTRA_VARIABLES: the stack uses $variable, or the list names it twice"
        SECRET_SPECS+=" litellm.env:$variable"
    done
    missing_config=""
    for spec in $SECRET_SPECS; do
        variable="${spec#*:}"
        reference="$(config_value "$variable" "$SECRETS_ENV")"
        [[ "$reference" == *"|"* && -n "${reference%|*}" && -n "${reference##*|}" ]] \
            || missing_config+="  $variable=<system>|<key>"$'\n'
    done
    [[ -z "$missing_config" ]] || fail "$SECRETS_ENV lacks these lines:"$'\n'"${missing_config%$'\n'}"
    [[ "$(config_value DATABASE_PASSWORD "$SECRETS_ENV")" == "$(config_value LITELLM_DB_PASSWORD "$SECRETS_ENV")" ]] \
        || fail "$SECRETS_ENV: DATABASE_PASSWORD and LITELLM_DB_PASSWORD must give the same system and key"
    [[ "$(config_value LITELLM_OPENCODE_KEY "$SECRETS_ENV")" == "$(config_value LITELLM_API_KEY "$SECRETS_ENV")" ]] \
        || fail "$SECRETS_ENV: LITELLM_OPENCODE_KEY and LITELLM_API_KEY must give the same system and key"
    if [[ $dry -eq 1 ]]; then
        echo "prepare: would check each system and key of $SECRETS_ENV in the vault home $VAULT_HOME"
    else
        command -v creds >/dev/null || fail "the vault tool creds of maya-creds is not installed"
        [[ -d "$VAULT_HOME" ]] || fail "the vault home $VAULT_HOME does not exist"
        vault_errors="$(mktemp)"
        missing_vault=""
        for spec in $SECRET_SPECS; do
            variable="${spec#*:}"
            reference="$(config_value "$variable" "$SECRETS_ENV")"
            system="${reference%|*}" key="${reference##*|}"
            system_keys "$system" | grep -qxF -- "$key" \
                || missing_vault+="  $variable: the system '$system' has no key '$key'"$'\n'
        done
        first_failure="$(cat "$vault_errors")"
        rm -f "$vault_errors" "$vault_errors.last"
        if [[ -n "$missing_vault" ]]; then
            [[ -z "$first_failure" ]] || echo "prepare: the vault tool said:"$'\n'"$first_failure" >&2
            fail "the vault $VAULT_HOME lacks these secrets:"$'\n'"${missing_vault%$'\n'}"
        fi
    fi
fi
# Compose reads the secrets files as the user that deploys: each file that exists must be readable for it.
for file in $SECRET_FILES; do
    [[ ! -e "$SECRETS_DIR/$file" || -r "$SECRETS_DIR/$file" ]] \
        || fail "the user $(id -un) cannot read $SECRETS_DIR/$file"
done

# checked_value: copy the standard input to the standard output without its last line end. Stop for an empty value,
# for a value with a line end or a single quote, and for a value that ends with a backslash: the env file gives each
# value in single quotes, and Compose reads a backslash before the closing quote as an escaped quote.
checked_value() {
    python3 -c '
import sys
value = sys.stdin.read()
value = value[:-1] if value.endswith("\n") else value
if not value or "\n" in value or "\r" in value or "\x27" in value or value.endswith("\\"):
    sys.exit("the value is empty, has a line end or a single quote, or ends with a backslash")
sys.stdout.write(value)
'
}
# write_value VARIABLE: write VARIABLE='<value>' of the vault.
write_value() {
    local variable="$1" reference system key
    reference="$(config_value "$variable" "$SECRETS_ENV")"
    system="${reference%|*}" key="${reference##*|}"
    printf "%s='" "$variable"
    # The message of the vault tool holds no value: only its first three lines are shown.
    creds --vault-home "$VAULT_HOME" get-secret "$system" "$key" 2> >(head -n 3 >&2) | checked_value \
        || { echo "prepare: the secret of $variable (system '$system', key '$key') cannot be used" >&2; return 1; }
    printf "'\n"
}

# Read each secret now, before the first change, into a private folder beside the deploy folder: on the same file
# system, so that the move into place is atomic, and never in the temporary folder of the system. A value never passes
# through a variable of this script, an argument or the output.
stage_dir=""
remove_stage() { [[ -z "$stage_dir" ]] || rm -rf -- "$stage_dir"; }
trap remove_stage EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
if [[ $use_vault -eq 1 && $dry -eq 0 ]]; then
    mkdir -p "$(dirname "$DEPLOY_DIR")"
    stage_dir="$(dirname "$DEPLOY_DIR")/.$STACK.secrets.staging.$$"
    rm -rf -- "$stage_dir"
    (umask 077 && mkdir -- "$stage_dir")
    for file in $SECRET_FILES; do
        (
            umask 077
            {
                echo "# Written by prepare.sh from the vault. Do not edit: run prepare.sh again."
                for spec in $SECRET_SPECS; do
                    [[ "${spec%%:*}" == "$file" ]] || continue
                    # set -e does not apply in this subshell, because it is part of an || list: exit explicitly.
                    write_value "${spec#*:}" || exit 1
                done
            } > "$stage_dir/$file"
        ) || fail "no secrets file is changed"
    done
fi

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
# The default configurations of the tunnel and of LiteLLM, the key script of LiteLLM and the scripts of PostgreSQL
# are files of the bundle: the containers mount them from the deploy folder. They hold no host value. The configuration
# of LiteLLM of the host folder replaces the default.
act mkdir -p "$DEPLOY_DIR/postgres"
act cp "$PROJECT/compose.yaml" "$DEPLOY_DIR/compose.yaml"
if [[ -n "$override" ]]; then
    act cp "$override" "$DEPLOY_DIR/compose.override.yaml"
else
    act rm -f "$DEPLOY_DIR/compose.override.yaml"
fi
# The files are changed in place: a running container keeps its bind mount of each file and folder. A file that the
# bundle no longer has is removed.
sync_config() {
    local file target source
    mkdir -p "$DEPLOY_DIR/config"
    while IFS= read -r -d '' file; do
        target="$DEPLOY_DIR/config/${file#./}"
        source="$(config_source "$file")"
        mkdir -p "$(dirname "$target")"
        cmp -s "$source" "$target" || cp "$source" "$target"
        # A change of the mode only is applied too.
        chmod --reference="$PROJECT/config/$file" "$target"
    done < <(cd "$PROJECT/config" && find . -type f -print0)
    while IFS= read -r -d '' file; do
        [[ -f "$PROJECT/config/$file" ]] || rm -f "$DEPLOY_DIR/config/${file#./}"
    done < <(cd "$DEPLOY_DIR/config" && find . -type f -print0)
    find "$DEPLOY_DIR/config" -mindepth 1 -type d -empty -delete
    chmod -R a+rX "$DEPLOY_DIR/config"
}
if [[ $dry -eq 1 ]]; then
    echo "prepare: would update $DEPLOY_DIR/config from the bundle${HOST_LITELLM_CONFIG:+ and $HOST_LITELLM_CONFIG}"
else
    sync_config
fi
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
    for name in $(grants_names "$source"); do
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
    # The attestation of the image. The daemons accept the container only with it. Only the release bundle holds it.
    if [[ -f "$PROJECT/grants/$service/image-signature.json" ]]; then
        act install -m 644 "$PROJECT/grants/$service/image-signature.json" "$DEPLOY_DIR/grants/$service/image-signature.json"
    else
        act rm -f "$DEPLOY_DIR/grants/$service/image-signature.json"
    fi
    for daemon in $DAEMONS; do
        for name in "$daemon-grants.yaml" "$daemon-grants.override.yaml"; do
            source="$(grants_source "$service" "$name")"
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
act mkdir -p "$SECRETS_DIR"
act chmod 700 "$SECRETS_DIR"
if [[ $use_vault -eq 1 ]]; then
    if [[ $dry -eq 1 ]]; then
        echo "prepare: would write $SECRET_FILES into $SECRETS_DIR from the vault home $VAULT_HOME"
    else
        # Each read succeeded before the first change: replace the files.
        for file in $SECRET_FILES; do
            chmod 600 "$stage_dir/$file"
            mv -f "$stage_dir/$file" "$SECRETS_DIR/$file"
        done
        echo "prepare: wrote $SECRET_FILES into $SECRETS_DIR from the vault"
    fi
fi

# Each secrets file and each of its variables is required: else docker compose up fails, or a container starts with a
# value missing. List each missing file and each missing variable, by name.
missing_secrets=""
for file in $SECRET_FILES; do
    [[ $dry -eq 1 && $use_vault -eq 1 ]] && continue
    variables=""
    for spec in $SECRET_SPECS; do
        [[ "${spec%%:*}" == "$file" ]] || continue
        variable="${spec#*:}"
        # The variable must have a value: VAR= and VAR='' count as missing.
        if [[ ! -e "$SECRETS_DIR/$file" ]] \
            || ! grep -Eq "^${variable}=('[^']+'|[^'[:space:]].*)$" "$SECRETS_DIR/$file"; then
            variables+=" $variable"
        fi
    done
    [[ -z "$variables" ]] || missing_secrets+="  $SECRETS_DIR/$file:$variables"$'\n'
done
if [[ -n "$missing_secrets" ]]; then
    echo "prepare: these secrets files or variables are missing (owner $(id -un), mode 600, one VARIABLE='value' line each):" >&2
    printf '%s' "$missing_secrets" >&2
    echo "prepare: add config/secrets.env to the host folder, or complete the files, then deploy again" >&2
    [[ $dry -eq 1 ]] || exit 3
fi
