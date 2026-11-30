# Cairn (server + dispatcher) with the Pi worker CLI, for the cage.
# Workers run in "local mode" as plain processes in this container, so no
# Docker socket is needed. The container itself is the sandbox.
#
# Build context is this directory; the Cairn checkout is passed as the
# additional build context "src" (see docker-compose.yml).
FROM node:22-trixie-slim

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl git jq nmap netcat-openbsd dnsutils iputils-ping \
 && rm -rf /var/lib/apt/lists/*

COPY --from=ghcr.io/astral-sh/uv:latest /uv /usr/local/bin/uv
RUN npm install -g @earendil-works/pi-coding-agent && npm cache clean --force

COPY --from=src ./cairn /opt/cairn
WORKDIR /opt/cairn
ENV UV_PROJECT_ENVIRONMENT=/opt/cairn-venv UV_PYTHON_INSTALL_DIR=/opt/uv-python UV_PYTHON=3.13
RUN uv sync --frozen --no-dev --python 3.13 \
 && chmod -R a+rX /opt/cairn /opt/cairn-venv /opt/uv-python

COPY entrypoint.sh /usr/local/bin/cairn-entrypoint
RUN sed -i 's/\r$//' /usr/local/bin/cairn-entrypoint \
 && chmod 0755 /usr/local/bin/cairn-entrypoint \
 && mkdir -p /data && chown node:node /data

USER node
ENV HOME=/home/node PATH=/opt/cairn-venv/bin:$PATH
WORKDIR /data
ENTRYPOINT ["/usr/local/bin/cairn-entrypoint"]
