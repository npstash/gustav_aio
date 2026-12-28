#!/bin/sh
# Make the role and the database of the Agent Broker and of Voice Code, and set the password of each role. The service
# postgres_databases of compose.yaml runs this script once at each start of the stack: it changes nothing that agrees
# already, except that it sets the password again. psql reads each password from the environment, so it is in no
# argument of a process. The output has no password.
set -eu
: "${POSTGRES_PASSWORD:?}" "${BROKER_DB_PASSWORD:?}" "${VOICE_CODE_DB_PASSWORD:?}"
export PGPASSWORD="$POSTGRES_PASSWORD"

# ensure NAME: NAME is the name of the role and of its database. The environment variable ROLE_PASSWORD has the password.
# The server writes no statement of this session into its log: a statement can have the password.
ensure() {
    psql -X -q -v ON_ERROR_STOP=1 -v name="$1" --dbname postgres <<'SQL'
\getenv password ROLE_PASSWORD
SET log_statement = 'none';
SET log_min_error_statement = 'panic';
SET log_min_duration_statement = -1;
SELECT format('CREATE ROLE %I LOGIN', :'name')
    WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = :'name') \gexec
ALTER ROLE :"name" LOGIN PASSWORD :'password';
SELECT format('CREATE DATABASE %I OWNER %I', :'name', :'name')
    WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = :'name') \gexec
SQL
    echo "postgres_databases: the role and the database $1 are ready"
}

export ROLE_PASSWORD="$BROKER_DB_PASSWORD"
ensure gustav_agent_broker
export ROLE_PASSWORD="$VOICE_CODE_DB_PASSWORD"
ensure gustav_voice_code
