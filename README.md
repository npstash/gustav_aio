# gustav_aio

One Docker Compose stack for the gustav services and their companion containers.

## Containers

| Service | Image | Networks | Port on the host |
| --- | --- | --- | --- |
| `gustav_agent_broker` | `ghcr.io/npstash/gustav_agent_broker` | `gustav`, `agents` | — |
| `gustav_claude_server` | `ghcr.io/npstash/gustav_claude_server` | `agents` | — |
| `gustav_audio_service` | `ghcr.io/npstash/gustav_audio_service` | `gustav` | — |
| `gustav_voice_code` | `ghcr.io/npstash/gustav_voice_code` | `gustav`, `edge` | — |
| `gustav_security_scanner` | `ghcr.io/npstash/gustav_security_scanner` | `gustav` | — |
| `livekit` | `livekit/livekit-server` | `gustav`, `edge` | `7882/udp` on each interface: the media |
| `opencode` | `ghcr.io/npstash/gustav_opencode`, built by the release of this stack | `agents` | — |
| `gustav_tunnel` | `haproxy` | `gustav`, `agents` | `127.0.0.1:4096`, `127.0.0.1:38443`, `127.0.0.1:38445` |
| `webdav` | `drakkan/sftpgo`, only WebDAV on (port 10080 in the networks) | `gustav`, `agents` | — |
| `litellm` | `ghcr.io/berriai/litellm` (port 4000 in the networks) | `edge`, `agents`, `gustav` | — |
| `postgres` | `postgres` | `gustav` | — |

`compose.yaml` pins each image version. The networks:

- `gustav`: the gustav services and the services that they use.
- `agents`: the agents `gustav_claude_server` and `opencode`, and the services that they may use. The agents cannot
  reach the audio service, Voice Code, LiveKit or PostgreSQL. The Agent Broker is in both networks: its login
  protects its API from the agents.
- `edge`: the network of the reverse proxy of the host. The host makes it before the stack starts. The reverse proxy
  publishes the login endpoint of Voice Code (port 38447), the signalling of LiveKit (port 7880) and the UI of
  LiteLLM (port 4000).

The containers run as the service user of the gustav services. `opencode` runs as its own service user.

## Deploy

The deployment project of the host runs `deploy-release.sh` with the release bundle `gustav_aio-deploy-X.Y.Z.tar.gz`.
It checks the bundle with `SHA256SUMS`, unpacks it and runs `prepare.sh --override <host folder>/compose.override.yaml`.
Then it runs `docker compose up -d` in the deploy folder `${HOME}/containers/gustav_aio/`.

`prepare.sh` runs as the user that deploys. This user must be in the group `docker` and must run commands as each
service user with `sudo -n`. `prepare.sh --dry-run` shows the steps and changes nothing.

### Host folder

The folder of `compose.override.yaml` holds the values of the host:

| File | Content |
| --- | --- |
| `compose.override.yaml` | The additions of the host, e.g. the socket folder `/run/gustav` for the services that use the host operation service or the credential daemon |
| `config/service.env` | `SERVICE_USER`: the service user of the stack. `OPENCODE_SERVICE_USER`: the service user of opencode |
| `config/secrets.env` | `VAULT_HOME`: the vault home on the host. `POSTGRES_ADMIN_SYSTEM`, `LITELLM_DATABASE_SYSTEM`, `LITELLM_MASTER_SYSTEM`: the systems of the secrets in that vault |
| `grants/<service>/<daemon>-grants.override.yaml` | The grants of the host for each service at `hostops` and at the credential daemon |

### Grants

`prepare.sh` writes the grants files of each service into `${HOME}/containers/gustav_aio/grants/<service>/`. The
host operation service and the credential daemon must find them there: their grants folder pattern is
`{deploy_folder}/grants/{service}`.

### Secrets

The gustav services read their secrets from the credential daemon. PostgreSQL and LiteLLM cannot: `prepare.sh` reads
their secrets with the vault tool `creds` of maya-creds at each deploy. It writes them into the configuration folders
of the service user, mode 640:

| Secret | System of `config/secrets.env`, key | File |
| --- | --- | --- |
| The superuser password of PostgreSQL | `POSTGRES_ADMIN_SYSTEM`, `password` | `postgres/superuser_password` |
| The password of the database user of LiteLLM | `LITELLM_DATABASE_SYSTEM`, `password` | `postgres/litellm_password`, and in `litellm/litellm.env` |
| The master key of LiteLLM | `LITELLM_MASTER_SYSTEM`, `master_key` | `litellm/litellm.env` |

The user that deploys must be able to open the vault: its clone must be enrolled.

PostgreSQL uses the passwords only at the first start, with an empty data folder: then it makes the database and the
user of LiteLLM. To change a password later, change it in PostgreSQL and in the vault.

### Files of the host

`prepare.sh` makes the host folders of each service in the XDG folders of its service user. It changes no file that
exists. These files are not in the bundle:

- `livekit/keys.yaml` in the configuration folder: the API key of LiveKit and its secret.
- `opencode/opencode.env` in the configuration folder of opencode: its secrets. `prepare.sh` makes it empty.
- The configuration files of each gustav service, e.g. `local.yaml`, and `livekit/livekit.yaml`.

`prepare.sh` installs a default `gustav_tunnel/haproxy.cfg` and `litellm/config.yaml` when the folder has none.

## Tunnel

`gustav_tunnel` is in the Compose profile `tunnel`: `docker compose up -d` does not start it. In the deploy folder:

- Start: `docker compose --profile tunnel up -d gustav_tunnel`
- Stop: `docker compose --profile tunnel stop gustav_tunnel`

A client on another machine uses an SSH tunnel to the three ports of `127.0.0.1` of the host.

## Tests

`run.sh test` checks `compose.yaml` and the scripts, and runs the type check.

## Release

A tag `gustav_aio-vX.Y.Z` builds the image `ghcr.io/npstash/gustav_opencode:X.Y.Z` and publishes the deploy bundle
`gustav_aio-deploy-X.Y.Z.tar.gz` with `SHA256SUMS`. The version must equal the newest entry of `RELEASES.md`.

## Source layout

- `compose.yaml`: the stack.
- `prepare.sh`: the preparation of a deploy.
- `config/`: the default configurations: the tunnel, LiteLLM, and the init script of the database of LiteLLM.
- `grants/<service>/`: the grants files of each service.
- `opencode/Dockerfile`: the image of opencode.
- `.github/workflows/`: the tests and the release.
