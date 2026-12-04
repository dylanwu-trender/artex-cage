#!/bin/sh
# Write CyberStrike's config for an OpenAI-compatible model server, then run the
# web server. The GUI is the server; a TUI attaches to it with
#   docker compose exec cyberstrike cyberstrike attach http://127.0.0.1:4096
# so both share one set of sessions.
set -eu

: "${CYBERSTRIKE_LLM_BASE_URL:?Set CYBERSTRIKE_LLM_BASE_URL in .env (e.g. http://192.168.1.10:1234/v1)}"
: "${CYBERSTRIKE_LLM_MODEL:?Set CYBERSTRIKE_LLM_MODEL in .env}"
: "${CYBERSTRIKE_SERVER_PASSWORD:?Set CYBERSTRIKE_SERVER_PASSWORD in .env}"

CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/cyberstrike"
mkdir -p "$CONFIG_DIR"

# A custom OpenAI-compatible provider ("cage") pointed at the configured server.
# The model is referenced as "cage/<model id>". The API key is read from the
# CYBERSTRIKE_LLM_API_KEY env var at runtime via the {env:...} placeholder.
jq -n \
  --arg url "$CYBERSTRIKE_LLM_BASE_URL" \
  --arg model "$CYBERSTRIKE_LLM_MODEL" \
  '{
     "$schema": "https://cyberstrike.io/config.json",
     model: ("cage/" + $model),
     provider: {
       cage: {
         id: "cage",
         name: "Cage model server",
         options: {
           baseURL: $url,
           apiKey: "{env:CYBERSTRIKE_LLM_API_KEY}"
         }
       }
     }
   }' >"$CONFIG_DIR/cyberstrike.json"

# Some providers reject an empty key; default to a placeholder when none is set,
# matching how LM Studio and similar servers ignore the value.
export CYBERSTRIKE_LLM_API_KEY="${CYBERSTRIKE_LLM_API_KEY:-lm-studio}"

# Bind to all interfaces inside the container; compose only publishes the port on
# the host's loopback. The password gates non-loopback access.
exec cyberstrike web --port 4096 --hostname 0.0.0.0
