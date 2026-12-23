# Image of opencode on Ubuntu, in place of the Alpine image of upstream.
# The shell tool of the opencode agent uses the programs of the container. Ubuntu gives bash, git, curl, Python and
# the usual C library, so that the agent can clone agent kits and run their tools, e.g. the browser tool.
# The release workflow builds the image ghcr.io/npstash/gustav_opencode:<version of the stack> from this file.
# The base image floats: each build gets the newest image of the tag and, through BUILD_TIME, the newest packages.
ARG BASE_IMAGE=ubuntu:26.04
FROM ${BASE_IMAGE}
ARG BASE_IMAGE
LABEL gustav.base.image=${BASE_IMAGE}
# The release workflow sets BUILD_TIME at each build: each later step runs again, and apt upgrades the packages.
ARG BUILD_TIME=unknown
LABEL gustav.build.time=${BUILD_TIME}

ENV DEBIAN_FRONTEND=noninteractive

# The tools of the agent, as in the image of the Claude server. The graphics libraries, Xvfb and the fonts are
# also for the browser tool: it downloads only the libraries that the image does not have.
# The archive server can fail to deliver a file: apt retries each download.
RUN printf 'Acquire::Retries "10";\nAcquire::http::Timeout "120";\nAcquire::https::Timeout "120";\n' > /etc/apt/apt.conf.d/80-retries \
    && apt-get update -q --error-on=any \
    && apt-get upgrade -y -q \
    && apt-get install -y -q --no-install-recommends ca-certificates bash git curl ripgrep jq \
        python3 python3-venv \
        unzip zip rsync procps less file \
        libpango-1.0-0 libcairo2 xvfb x11-xkb-utils \
        fonts-liberation fonts-dejavu-core fonts-noto-color-emoji \
    && rm -rf /var/lib/apt/lists/*

# opencode of the release OPENCODE_VERSION, the build for the usual C library, checked with its SHA-256.
ARG OPENCODE_VERSION=2.4.2
ARG OPENCODE_SHA256=452912288f934d1771bd5bd0d8611ba3a6adc3db3ac3333c37facf373770ba66
RUN curl -fsSL --retry 5 -o /tmp/opencode.tar.gz \
        "https://github.com/anomalyco/opencode/releases/download/v${OPENCODE_VERSION}/opencode-linux-x64.tar.gz" \
    && echo "${OPENCODE_SHA256}  /tmp/opencode.tar.gz" | sha256sum -c - \
    && tar -xzf /tmp/opencode.tar.gz -C /usr/local/bin opencode \
    && rm /tmp/opencode.tar.gz \
    && ln -s opencode /usr/local/bin/opencode2 \
    && opencode --version

ENV BUN_RUNTIME_TRANSPILER_CACHE_PATH=0
# Declared after the last RUN: each RUN after an ARG depends on its value, and a new commit would rebuild each layer.
ARG COMMIT=unknown
ENV GUSTAV_OPENCODE_COMMIT=${COMMIT}
ENTRYPOINT ["opencode"]
