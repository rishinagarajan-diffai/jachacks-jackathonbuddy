#!/usr/bin/env bash
# vibegraph: three processes, one command.
#   8000  the shared-state API (graph + walkers + agents)
#   8080  the studio UI (zero-dep static HTML)
#   8001  the assembled app, booted by the Assemble walker
set -euo pipefail
cd "$(dirname "$0")"

[ -f .env ] && set -a && . ./.env && set +a
if [ -z "${OPENAI_API_BASE:-}${ANTHROPIC_API_KEY:-}" ]; then
  echo "! No model configured: everything works except the codegen agents."
  echo "  Put an OpenAI-compatible endpoint in .env, e.g."
  echo "    OPENAI_API_BASE=https://your-host/v1"
  echo "    OPENAI_API_KEY=unused"
  echo "  and set VIBEGRAPH_MODEL if the model is not called 'llm'."
else
  echo "model: ${VIBEGRAPH_MODEL:-openai/llm} via ${OPENAI_API_BASE:-anthropic}"
fi

cleanup() {
  jobs -p | xargs -r kill 2>/dev/null || true
  [ -f preview/.preview.pid ] && kill "$(cat preview/.preview.pid)" 2>/dev/null || true
}
trap cleanup EXIT

jac start main.sv.jac --no-client --port 8000 < /dev/null &
python3 -m http.server 8080 --directory ui > /dev/null 2>&1 &

sleep 2
echo
echo "  studio  ->  http://localhost:8080"
echo "  api     ->  http://localhost:8000/docs"
echo "  preview ->  http://localhost:8001  (after 'assemble & run')"
echo
wait
