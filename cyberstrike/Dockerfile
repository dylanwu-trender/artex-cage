# CyberStrike (https://github.com/CyberStrikeus/CyberStrike) for the cage.
#
# CyberStrike is a self-contained AI pentest agent that runs its workers as
# plain processes in this container, so it needs no Docker socket: the container
# is the sandbox. One `cyberstrike web` server backs both the browser GUI and
# the `cyberstrike attach` TUI, so both share one set of sessions.
#
# Source is chosen by the installer through build args:
#   CYBERSTRIKE_SOURCE=npm   -> install @cyberstrike-io/cyberstrike from npm
#                               at CYBERSTRIKE_VERSION ("latest" or e.g. 2.0.0)
#   CYBERSTRIKE_SOURCE=repo  -> clone CYBERSTRIKE_REPO (optionally "<url>#ref")
#                               and install the package from that checkout
FROM node:22-trixie-slim

ARG CYBERSTRIKE_SOURCE=npm
ARG CYBERSTRIKE_VERSION=latest
ARG CYBERSTRIKE_REPO=

# Tools the agent commonly shells out to during an assessment, plus the ones the
# entrypoint and healthcheck need.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl git jq nmap netcat-openbsd dnsutils iputils-ping \
 && rm -rf /var/lib/apt/lists/*

# Install CyberStrike globally. The npm package resolves a prebuilt platform
# binary through its optionalDependencies; the repo path installs the package
# that lives at packages/cyberstrike in the checkout.
RUN set -eu; \
    if [ "$CYBERSTRIKE_SOURCE" = "repo" ]; then \
      [ -n "$CYBERSTRIKE_REPO" ] || { echo "CYBERSTRIKE_REPO is required when CYBERSTRIKE_SOURCE=repo" >&2; exit 1; }; \
      url="${CYBERSTRIKE_REPO%%#*}"; \
      ref=""; case "$CYBERSTRIKE_REPO" in *#*) ref="${CYBERSTRIKE_REPO#*#}";; esac; \
      git clone --depth 1 ${ref:+--branch "$ref"} -- "$url" /opt/cyberstrike-src; \
      pkg=/opt/cyberstrike-src; \
      [ -f /opt/cyberstrike-src/packages/cyberstrike/package.json ] && pkg=/opt/cyberstrike-src/packages/cyberstrike; \
      npm install -g "$pkg"; \
    else \
      npm install -g "@cyberstrike-io/cyberstrike@${CYBERSTRIKE_VERSION}"; \
    fi; \
    npm cache clean --force; \
    command -v cyberstrike >/dev/null 2>&1 || { echo "cyberstrike CLI not on PATH after install" >&2; exit 1; }

# The TUI copies through a Go clipboard library that shells out to `xclip`. No X
# server is reachable from the cage, so this shim emits an OSC 52 escape instead,
# letting the user's own terminal capture the copy. Shared with Strix.
COPY xclip-osc52.sh /usr/local/bin/xclip
RUN sed -i 's/\r$//' /usr/local/bin/xclip && chmod 0755 /usr/local/bin/xclip

COPY entrypoint.sh /usr/local/bin/cyberstrike-entrypoint
RUN sed -i 's/\r$//' /usr/local/bin/cyberstrike-entrypoint \
 && chmod 0755 /usr/local/bin/cyberstrike-entrypoint \
 && mkdir -p /data && chown node:node /data

USER node
ENV HOME=/home/node \
    XDG_CONFIG_HOME=/home/node/.config
WORKDIR /data
ENTRYPOINT ["/usr/local/bin/cyberstrike-entrypoint"]
