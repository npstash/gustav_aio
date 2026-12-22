#!/bin/sh
# Make the user and the database of LiteLLM. The entrypoint of the PostgreSQL image runs this script only at the
# first start, with an empty data folder. The password comes from the file of LITELLM_PASSWORD_FILE.
set -eu
password="$(cat "${LITELLM_PASSWORD_FILE:?}")"
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname postgres -v password="$password" <<'SQL'
CREATE ROLE litellm LOGIN PASSWORD :'password';
CREATE DATABASE litellm OWNER litellm;
SQL
