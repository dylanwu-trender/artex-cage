#!/bin/sh
# Configure Pi for an OpenAI-compatible model server, write the dispatcher
# config, then run the Cairn server and dispatcher.
set -eu

: "${CAIRN_LLM_BASE_URL:?Set CAIRN_LLM_BASE_URL in .env (e.g. http://192.168.1.10:1234/v1)}"
: "${CAIRN_LLM_MODEL:?Set CAIRN_LLM_MODEL in .env}"

PI_DIR="$HOME/.pi/agent"
mkdir -p "$PI_DIR" /data/workspaces

# Pi declares the model's contextWindow to the server on every request (LM Studio
# loads/JIT-reloads the model at that size) and withholds maxTokens from it. Its
# context compaction only starts above contextWindow - compaction.reserveTokens,
# so a window that leaves no room past maxTokens + reserve would spin forever.
jq -n \
  --arg url "$CAIRN_LLM_BASE_URL" \
  --arg key "${CAIRN_LLM_API_KEY:-lm-studio}" \
  --arg model "$CAIRN_LLM_MODEL" \
  --argjson ctx "${CAIRN_LLM_CONTEXT_WINDOW:-262144}" \
  --argjson max "${CAIRN_LLM_MAX_TOKENS:-65536}" \
  '{providers: {cage: {baseUrl: $url, api: "openai-completions", apiKey: $key,
    models: [{id: $model, name: $model, contextWindow: $ctx, maxTokens: $max}]}}}' >"$PI_DIR/models.json"
jq -n --arg model "$CAIRN_LLM_MODEL" \
  --argjson reserve "${CAIRN_COMPACTION_RESERVE_TOKENS:-16384}" \
  '{defaultProvider: "cage", defaultModel: $model, compaction: {reserveTokens: $reserve}}' >"$PI_DIR/settings.json"
chmod 600 "$PI_DIR/models.json"

workers="${CAIRN_MAX_WORKERS:-2}"
cat >/data/dispatch.yaml <<EOF
server: "http://127.0.0.1:8000"
runtime:
  execution: local
  worker_healthcheck: disabled
  max_workers: $workers
  max_running_projects: 1
  max_project_workers: $workers
  interval: 3
  healthcheck_timeout: 15
  prompt_group: "default"
tasks:
  bootstrap:
    timeout: 600
    conclude_timeout: 120
  reason:
    timeout: 300
  explore:
    timeout: 900
    conclude_timeout: 180
local:
  workspace_root: /data/workspaces
  completed_action: keep
workers:
  - name: "local-pi"
    type: "pi"
    task_types: [bootstrap, reason, explore]
    max_running: $workers
    priority: 0
EOF

cairn serve --host 0.0.0.0 --port 8000 --db-path /data/cairn.db &

for _ in $(seq 1 30); do
  curl -fsS -m 2 http://127.0.0.1:8000/ >/dev/null 2>&1 && break
  sleep 1
done

exec cairn dispatch --config /data/dispatch.yaml
