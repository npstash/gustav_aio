# gustav_aio

One Docker Compose stack for the gustav services and their companion containers.

## Containers

| Service | Image | Networks | Port on the host |
| --- | --- | --- | --- |
| `gustav_agent_broker` | `ghcr.io/npstash/gustav_agent_broker` | `gustav`, `agents` | — |
| `gustav_claude_server` | `ghcr.io/npstash/gustav_claude_server` | `agents` | — |
| `gustav_audio_service` | `ghcr.io/npstash/gustav_audio_service` | `gustav` | — |
| `gustav_voice_code` | `ghcr.io/npstash/gustav_voice_code` | `gustav`, `edge` | — |
| `livekit` | `livekit/livekit-server` | `gustav`, `edge` | `7882/udp` on each interface: the media |
| `opencode` | `ghcr.io/npstash/gustav_opencode`, built by the release of this stack | `agents` | — |
| `gustav_tunnel` | `haproxy` | `gustav`, `agents` | `127.0.0.1:4096`, `127.0.0.1:38443`, `127.0.0.1:38445` |
| `webdav` | `drakkan/sftpgo`, only WebDAV on (port 10080 in the networks) | `gustav`, `agents` | — |
| `litellm` | `ghcr.io/berriai/litellm` (port 4000 in the networks) | `edge`, `agents`, `gustav` | — |
| `litellm_keys` | `ghcr.io/berriai/litellm`: runs once at each start, makes the virtual key of opencode | `gustav` | — |
| `postgres` | `postgres` | `gustav` | — |
| `postgres_databases` | `postgres`: runs once at each start, makes the databases of the Agent Broker and of Voice Code | `gustav` | — |

`compose.yaml` pins each image version. The networks:

- `gustav`: the gustav services and the services that they use.
- `agents`: the agents `gustav_claude_server` and `opencode`, and the services that they may use. The agents cannot
  reach the audio service, Voice Code, LiveKit or PostgreSQL. The Agent Broker is in both networks: its login
  protects its API from the agents.
- `edge`: the network of the reverse proxy of the host. The host makes it before the stack starts. The reverse proxy
  publishes the login endpoint and the console of Voice Code (port 38447), the signalling of LiveKit (port 7880) and the UI of
  LiteLLM (port 4000).

The containers run as the service user of the gustav services. `opencode` runs as its own service user.

## Deploy

The deployment project of the host runs `deploy-release.sh` with the release bundle `gustav_aio-deploy-X.Y.Z.tar.gz`.
It checks the bundle with `SHA256SUMS`, unpacks it and runs `prepare.sh --override <host folder>/compose.override.yaml`.
The deploy script of the host then runs `docker compose up -d` in the deploy folder `${HOME}/containers/gustav_aio/`.

`prepare.sh` runs as the user that deploys. This user must be in the group `docker` and must run commands as each
service user with `sudo -n`. The host needs `python3`. `prepare.sh --dry-run` shows the steps and changes nothing.

`prepare.sh` checks the values of the host, the grants files and the secrets, and reads each secret, before it changes
anything: a failed check changes nothing (exit code 1). An error of the file system after the first change can leave a
partial change. Its exit code 3 means that a secrets file or a variable in it is missing or empty: the output lists each
missing file and variable by name, and the deploy must stop. The secrets wait for their move in a private folder beside
the deploy folder, never in the temporary folder of the system.

### Host folder

The folder of `compose.override.yaml` holds the values of the host:

| File | Content |
| --- | --- |
| `compose.override.yaml` | The additions of the host, e.g. a network or a disk |
| `config/service.env` | `SERVICE_USER`: the service user of the stack. `OPENCODE_SERVICE_USER`: the service user of opencode |
| `config/secrets.env` | Optional. `VAULT_HOME` and the system and key of each secret, see "Secrets" |
| `config/litellm/config.yaml` | Optional. The configuration of LiteLLM, see "LiteLLM" |
| `grants/<service>/<daemon>-grants.override.yaml` | Optional. The grants of the host for each service at `hostops` and at the credential daemon, e.g. its vault. They add to the grants of the bundle |

### Socket folder

The Agent Broker, the Claude server and Voice Code mount `/run/maya` read-only: the sockets of
the host operation service `hostops` (package `maya-hostops`) and of the credential daemon
`maya-creds-vaultkeeper-daemon`. Install both before the first deploy: without the folder, Docker cannot make these
containers and `docker compose up` fails. `prepare.sh` warns about each missing socket.

### Grants

`prepare.sh` writes the grants files of each service into `${HOME}/containers/gustav_aio/grants/<service>/`. The
host operation service and the credential daemon must find each service there, not in the shared deploy folder.
Set the grants folder pattern in their host configuration:

- `hostops`: `grants_folder: "{deploy_folder}/grants/{service}"`
- `maya-creds-vaultkeeper-daemon`: `grants: {folder: "{deploy_folder}/grants/{service}"}`

The daemons accept a container only with a signed image. The key `image.repository` of each grants file names the
repository that signs the image. The release workflow puts the attestation of each image into the bundle, as
`grants/<service>/image-signature.json`. It downloads the file from the release of the version in `compose.yaml`.

### Secrets

The gustav services read their secrets from the credential daemon. PostgreSQL, LiteLLM and opencode cannot: they
get their secrets as environment variables from env files in `${HOME}/containers/gustav_aio/secrets/`. The owner of
the folder and the files is the user that deploys; the folder has mode 700, each file mode 600. Docker Compose reads
the files as that user.

| File | Variables |
| --- | --- |
| `postgres.env` | `POSTGRES_PASSWORD`: the superuser password. `LITELLM_DB_PASSWORD`: the password of the database user of LiteLLM. `BROKER_DB_PASSWORD` and `VOICE_CODE_DB_PASSWORD`: the passwords of the database roles of the Agent Broker and of Voice Code |
| `litellm.env` | `DATABASE_PASSWORD`: the same password as `LITELLM_DB_PASSWORD`. `LITELLM_MASTER_KEY`. `LITELLM_SALT_KEY`. `LITELLM_OPENCODE_KEY`: the virtual key of opencode. The variables of `LITELLM_EXTRA_VARIABLES` |
| `opencode.env` | `OPENCODE_PASSWORD`. `LITELLM_API_KEY`: the same key as `LITELLM_OPENCODE_KEY` |

With `config/secrets.env`, `prepare.sh` reads each secret with the vault tool `creds` of maya-creds at each deploy
and writes the files. Its lines:

- `VAULT_HOME=<the vault home on the host>`
- `<VARIABLE>=<system>|<key>` for each variable of the table, e.g. `LITELLM_MASTER_KEY=<system>|master_key`
- Optional: `LITELLM_EXTRA_VARIABLES=<NAME> ...`, the names of more variables of `litellm.env`, e.g. the API keys of the
  providers. Give a `<NAME>=<system>|<key>` line for each name. A name of the stack is refused

The user that deploys must be able to open the vault: its clone must be enrolled. Before it changes anything,
`prepare.sh` lists each variable whose system or key is not in the vault.

Without `config/secrets.env`, write the files by hand: one `VARIABLE='value'` line each.

A value must not be empty, must not hold a line end or a single quote, and must not end with a backslash. Generated
values are URL-safe tokens, with no space. `DATABASE_PASSWORD` and `LITELLM_DB_PASSWORD` must name the same system and
key, and so must `LITELLM_OPENCODE_KEY` and `LITELLM_API_KEY`. The master key and the virtual key of LiteLLM must start
with `sk-`. The salt key of LiteLLM encrypts the model credentials in its database: never change it once it is set.
PostgreSQL uses `POSTGRES_PASSWORD` and `LITELLM_DB_PASSWORD` only at the first start, with an empty data folder: then it
makes the database and the user of LiteLLM. To change one of them later, change it in PostgreSQL and in the secrets.

### Databases

The Agent Broker and Voice Code each have a role and a database of the same name: `gustav_agent_broker` and
`gustav_voice_code`. The service `postgres_databases` runs once at each start of the stack, after PostgreSQL is healthy.
It makes each role and database that does not exist, and sets the password of each role. The two services start only
after it succeeds. The secret `database_password` of each service must have the value of the variable in `postgres.env`.
Voice Code also needs the secret `admin_password`: the password of its account `admin`.

### LiteLLM

The bundle has an empty default configuration. A host that gives `config/litellm/config.yaml` in its host folder
replaces it: `prepare.sh` copies the file into the deploy folder at each deploy, and a change makes the container
again. The file can define the credentials of the providers (`credential_list`) and the models (`model_list`), and
name each secret as `os.environ/<NAME>` of `LITELLM_EXTRA_VARIABLES`. The UI can add more models: LiteLLM keeps them in
its database (`STORE_MODEL_IN_DB`).

The service `litellm_keys` runs once at each start of the stack, after LiteLLM is healthy. It makes the virtual key
`opencode` with the value of `LITELLM_OPENCODE_KEY`, or updates it: the key may use the models of the access group
`opencode`. Give each model for opencode `model_info: {access_groups: [opencode]}`. opencode reaches LiteLLM at
`http://litellm:4000/v1` with `LITELLM_API_KEY`. A key with the alias `opencode` and another value is replaced, e.g.
after a new value in the vault. `docker compose up -d` does not report the result of `litellm_keys`: check it with
`docker wait litellm_keys` (0: done) and `docker logs litellm_keys`. The key needs at least 16 characters.

### Files of the host

`prepare.sh` makes the host folders of each service in the XDG folders of its service user. It changes no file that
exists. These files are not in the bundle:

- `livekit/keys.yaml` in the configuration folder: the API key of LiveKit and its secret.
- The configuration files of each gustav service, e.g. `local.yaml` of the Agent Broker, the file of each component of
  Voice Code (`process.yaml`, `voice_client.yaml`, `web.yaml`, `discord.yaml`, `livekit.yaml`), `livekit/livekit.yaml`
  and the configuration of opencode.

The configurations of the tunnel and of LiteLLM and the init script of PostgreSQL are files of the bundle in
`${HOME}/containers/gustav_aio/config/`. They hold no host value; the host does not deploy its own copy.
Each deploy updates them in place. A checksum of the files of each container is a label of that container, so
`docker compose up -d` makes again only the containers whose files changed. A changed secrets file also makes its
container again: Compose puts the content of each env file into the configuration of the container.

## Tunnel

`gustav_tunnel` is in the Compose profile `tunnel`: `docker compose up -d` does not start it. In the deploy folder:

- Start: `docker compose --profile tunnel up -d gustav_tunnel`
- Stop: `docker compose --profile tunnel stop gustav_tunnel`

A client on another machine uses an SSH tunnel to the three ports of `127.0.0.1` of the host.

## Tests

`run.sh test` checks `compose.yaml` and the scripts, runs `prepare.sh` in a sandbox, and runs the type check.

## Release

A tag `gustav_aio-vX.Y.Z` builds the image `ghcr.io/npstash/gustav_opencode:X.Y.Z` and publishes the deploy bundle
`gustav_aio-deploy-X.Y.Z.tar.gz` with `SHA256SUMS`. The version must equal the newest entry of `RELEASES.md`.

GitHub makes the package `gustav_opencode` private at its first push, and the workflow token cannot change that. After
the first release, set the package to public once in the package settings on GitHub, else the hosts cannot pull it.

## Source layout

- `compose.yaml`: the stack.
- `prepare.sh`: the preparation of a deploy.
- `config/`: the default configurations: the tunnel, LiteLLM, the key script of LiteLLM, and the init script of the
  database of LiteLLM.
- `grants/<service>/`: the grants files of each service that calls a daemon of the host.
- `opencode/Dockerfile`: the image of opencode.
- `.github/workflows/`: the tests and the release.
