# ADL — gustav_aio

- 20261222-01 Nestor 5b5e6eba47fa One Docker Compose stack runs the gustav services and their companion containers; the stack pins each image version
- 20261222-02 Nestor 5b5e6eba47fa The stack is the repository gustav_aio; its release holds the compose file, prepare.sh, the default configurations and a deploy bundle with SHA256SUMS; the deployment project of a host keeps only the values of the host
- 20261222-03 Nestor 5b5e6eba47fa The stack holds the external containers LiveKit, opencode, the tunnel, WebDAV, LiteLLM and PostgreSQL
- 20261222-04 Nestor 5b5e6eba47fa The gustav projects keep only their images; their compose files and prepare scripts are removed after the stack runs
- 20261222-05 Nestor 5b5e6eba47fa The stack has its own version X.Y.Z, starting at 0.1.0
- 20261222-06 Nestor 5b5e6eba47fa Each container runs as the service user of the gustav services, except opencode, which runs as its own service user
- 20261222-07 Nestor 5b5e6eba47fa The release of the stack builds the image of opencode
- 20261222-08 Nestor 5b5e6eba47fa WebDAV is SFTPGo with only WebDAV on
- 20261222-09 Nestor 5b5e6eba47fa LiteLLM is the model gateway of the agents and is part of the stack
- 20261222-10 Nestor 5b5e6eba47fa LiteLLM is in the networks edge, agents and gustav; the reverse proxy of the host publishes its UI
- 20261222-11 Nestor 5b5e6eba47fa One PostgreSQL server in the network gustav serves the services of the stack; LiteLLM has its own database and user in it
- 20261222-12 Nestor 5b5e6eba47fa The vault of the stack holds only the secrets of the containers that cannot read the credential daemon; each gustav service keeps its own vault
- 20261222-13 Nestor 5b5e6eba47fa prepare.sh writes the secrets of PostgreSQL and LiteLLM from the vault of the stack at each deploy; the gustav services keep the credential daemon
- 20261222-14 Nestor 5b5e6eba47fa The Agent Broker is in the networks gustav and agents and listens on each of its addresses; its login protects its API from the agents
- 20261222-15 Nestor 5b5e6eba47fa The agents have no access to the audio service
- 20261222-16 Nestor 5b5e6eba47fa The network gustav holds the Agent Broker, the audio service, Voice Code, the security scanner, LiveKit, the tunnel, WebDAV, LiteLLM and PostgreSQL; the network agents holds the Agent Broker, the Claude server, opencode, the tunnel, WebDAV and LiteLLM; Voice Code, LiveKit and LiteLLM also join the network edge of the host
- 20261222-17 Opus-5.5 5b5e6eba47fa The grants of each service are in its own grants folder grants/<service> of the deploy folder
