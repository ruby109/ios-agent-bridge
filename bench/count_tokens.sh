#!/bin/zsh
# Real token cost of each captured payload: run `claude -p` with and without it, take the difference.
# (No API key here, so the count_tokens endpoint isn't available; this measures the same thing via usage.)
HERE=${0:A:h}; cd $(mktemp -d)
total(){ claude -p "$1" --model sonnet --tools "" --strict-mcp-config --no-session-persistence --output-format json < /dev/null \
  | python3 -c "import json,sys; u=json.load(sys.stdin)['usage']; print(u['input_tokens']+u['cache_creation_input_tokens']+u['cache_read_input_tokens'])"; }
BASE=$(total "Reply with OK. Payload:
")
echo "file,bytes,tokens"
for f in $HERE/static/*${PATTERN:-.(txt|json)}; do
  T=$(total "Reply with OK. Payload:
$(cat $f)")
  echo "${f:t},$(wc -c < $f | tr -d ' '),$((T - BASE))"
done
