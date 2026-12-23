#!/bin/sh
# Make the user and the database of LiteLLM. The entrypoint of the PostgreSQL image runs this script only at the
# first start, with an empty data folder. psql reads the password from the environment variable LITELLM_DB_PASSWORD,
# so it is in no argument of a process.
set -eu
: "${LITELLM_DB_PASSWORD:?}"
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname postgres <<'SQL'
\getenv litellm_password LITELLM_DB_PASSWORD
CREATE ROLE litellm LOGIN PASSWORD :'litellm_password';
CREATE DATABASE litellm OWNER litellm;
SQL
