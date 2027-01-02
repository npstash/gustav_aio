# Releases

## 0.3.3 — 2027-01-02 — 1fd4586808ea

### Functional changes
- LiteLLM 1.116.0: LiteLLM can hold the token of a Claude subscription as a credential of a model.

## 0.3.2 — 2027-01-02 — 84b1a9f9fca3

### Functional changes
- Voice Code 0.8.2: a guard phrase is one word at the start of a command. A stored guard phrase that is not one word, e.g. a regular expression, does not apply any more: the user has the default `agent`.

## 0.3.1 — 2027-01-02 — 7d4054814a13

### Functional changes
- Voice Code 0.8.1: the Discord command channel and the Discord log channel are removed. Remove `discord.log_channel_id` and `discord.command_channel_id` from `discord.yaml` with this update. A rollback to 0.3.0 needs both keys again.
- Voice Code 0.8.1: it has no log levels. Remove `logging` from `process.yaml`.
- Voice Code 0.8.1: each user can log in at the console and change the own settings. Administrators can read the log there.
- Voice Code 0.8.1: the default guard phrase is the word `agent` at the start of a command. A guard phrase can be plain words; a regular expression is still possible.

## 0.3.0 — 2026-12-31 — 93a6111dc772

### Functional changes
- Voice Code 0.8.0: each component reads its own configuration file: `process.yaml`, `voice_client.yaml`, `web.yaml`, `console.yaml`, `discord.yaml` and `livekit.yaml`. Voice Code does not read `local.yaml`. Split the local values into these files before the update. It needs the app 0.9.0.
- After the update, Voice Code ignores the old `local.yaml` in its configuration folder on the host. Delete it when a rollback to 0.2.0 is not necessary.
- Voice Code 0.8.0: the guard on or off comes from the front ends, and the guard phrase from the settings of each user. The configuration of Voice Code has no guard keys.
- Voice Code 0.8.0: it restarts `livekit` at a login after a change of the public address of the host.
- The stack grants Voice Code the control of `livekit`, and the Agent Broker the list of the containers and the watch and the control of `gustav_claude_server` and `opencode`. A host needs no `hostops-grants.override.yaml` for them.

## 0.2.0 — 2026-12-28 — 7b7544c972e1

### Functional changes
- Voice Code 0.6.0: user accounts, the console under `/admin`, settings of each user and voice pairs. It needs the app 0.7.0.
- The Agent Broker 0.2.0 and the Claude server 0.2.0: the workspaces belong to a user ID, and a user can be deleted.
- The Agent Broker and Voice Code keep their data in PostgreSQL. The service `postgres_databases` makes their roles and databases at each start of the stack.
- `config/secrets.env` needs two more variables: `BROKER_DB_PASSWORD` and `VOICE_CODE_DB_PASSWORD`. The credential store of the two services needs the secret `database_password`, and the one of Voice Code also `admin_password`.

## 0.1.6 — 2026-12-28 — b1cd56de104a

### Functional changes
- Voice Code 0.5.4: the instructions of an agent session hold the rules for a reply to a spoken command.

## 0.1.5 — 2026-12-28 — f1662a12d336

### Functional changes
- The security scanner is not in the stack. It is the independent project maya_cve_scanner.
- The services use the socket folder `/run/maya`. The host needs maya-hostops 0.0.4 and maya-creds-vaultkeeper-daemon 0.0.5.
- The bundle holds the attestation of each image that calls a daemon of the host. The daemons accept only a signed image.
- The Agent Broker 0.1.5, the Claude server 0.1.7, Voice Code 0.5.3 and the audio service 0.0.7.
- The image of opencode has the labels `org.opencontainers.image.base.name` and `org.opencontainers.image.base.digest`.

## 0.1.4 — 2026-12-27 — 23e3a255e32b

### Functional changes
- Voice Code 0.5.1: it has no command-line mode. Only its front ends connect to the Agent Broker.

### Bug fixes
- Voice Code 0.5.1: its Discord bot opens the conversation only after the models are in memory.
- Voice Code 0.5.1: the app gets the times of the spoken words in the order of the sentences.

## 0.1.3 — 2026-12-25 — 89edb59fbf4e

### Functional changes
- Voice Code 0.4.3: its speech filters remove Markdown markup and symbols, e.g. asterisks, from the spoken replies.

## 0.1.2 — 2026-12-23 — daf24d171fd7

### Functional changes
- opencode uses only LiteLLM: its env file has its virtual key of LiteLLM, `LITELLM_API_KEY`, in place of the API keys
  of LM Studio and Cloudflare.
- The new service `litellm_keys` makes or updates the virtual key of opencode at each start, for the models of the
  access group `opencode`.
- A host can give its own configuration of LiteLLM in `config/litellm/config.yaml` of its host folder, and more
  variables of `litellm.env` from the vault with `LITELLM_EXTRA_VARIABLES`.
- The Agent Broker, the Claude server, Voice Code and the scanner mount the socket folder `/run/gustav` of the stack;
  the host no longer adds it.
- LiteLLM has a healthcheck.

## 0.1.1 — 2026-12-23 — 0e64f2c74428

### Bug fixes
- LiteLLM reaches PostgreSQL. Before, its database host also held the port, and LiteLLM added the port again: it
  could not resolve the host and restarted again and again.

## 0.1.0 — 2026-12-22 — 5b5e6eba47fa

### Functional changes
- One Docker Compose stack runs the Agent Broker, the Claude server, the audio service, Voice Code, the security
  scanner, LiveKit, opencode, the tunnel, WebDAV, LiteLLM and PostgreSQL.
- The agents are in the network `agents`. They cannot reach the audio service, Voice Code, LiveKit or PostgreSQL.
- The release builds the image of opencode.
- `prepare.sh` writes the secrets of PostgreSQL, LiteLLM and opencode from the vault at each deploy, into env files
  of the deploy folder. Without the vault configuration, it lists each missing secrets file and stops the deploy.
- LiteLLM runs with a read-only root file system and has a salt key apart from its master key.
