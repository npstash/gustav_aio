# Releases

## 0.1.0 — 2026-12-22 — 5b5e6eba47fa

### Functional changes
- One Docker Compose stack runs the Agent Broker, the Claude server, the audio service, Voice Code, the security
  scanner, LiveKit, opencode, the tunnel, WebDAV, LiteLLM and PostgreSQL.
- The agents are in the network `agents`. They cannot reach the audio service, Voice Code, LiveKit or PostgreSQL.
- The release builds the image of opencode.
- `prepare.sh` writes the secrets of PostgreSQL, LiteLLM and opencode from the vault at each deploy, into env files
  of the deploy folder. Without the vault configuration, it lists each missing secrets file and stops the deploy.
- LiteLLM runs with a read-only root file system and has a salt key apart from its master key.
