# Strix CLI for the cage. It talks to the private Docker daemon in the
# strix-dind container (DOCKER_HOST is set in docker-compose.yml) and runs in
# that container's network namespace.
FROM python:3.12-slim

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl git \
 && rm -rf /var/lib/apt/lists/* \
 && pip install --no-cache-dir strix-agent

WORKDIR /data
# Strix checks for the docker CLI before it connects to the daemon.
COPY --from=docker:28-cli /usr/local/bin/docker /usr/local/bin/docker

# The TUI copies via atotto/clipboard, which shells out to `xclip`. No X server
# is reachable from the cage, so a real xclip would fail; this shim emits OSC 52
# instead, letting the user's terminal put the text on their own clipboard.
COPY xclip-osc52.sh /usr/local/bin/xclip
RUN chmod +x /usr/local/bin/xclip
CMD ["sleep", "infinity"]
