#!/bin/zsh
# Usage: bench/run.sh <bridge|simuse|screenshot|baseline> <run-label>
# Runs the same task headless through `claude -p` and stores the stream-json transcript.
set -e
MODE=$1; LABEL=${2:-1}
HERE=${0:A:h}
UDID=${SIM_UDID:-EFE940B6-418F-47F8-8F82-3A2C5F338E7F}
OUT=$HERE/results; mkdir -p $OUT
SKILL=/opt/homebrew/Cellar/sim-use/0.16.1/libexec/SimUse_SimUse.bundle/Contents/Resources/skills/sim-use/SKILL.md

TASK='The iOS Simulator has a demo app open on its Login screen. Do the following in the app:
1) log in with email t@e.com and password secret;
2) on the Home screen, turn OFF the Notifications toggle;
3) type 2 into the search field;
4) tap "Item 12" and read the "Selected: ..." text that appears;
5) go back to the Login screen, open Settings, tap "Option 3", then scroll down and tap "Option 30".
When finished, reply with exactly one line: the Selected text, then the list of Settings options that show "enabled".'

# fresh app state for every run
xcrun simctl terminate $UDID dev.agentbridge.demo 2>/dev/null || true
xcrun simctl launch $UDID dev.agentbridge.demo >/dev/null
for i in {1..20}; do curl -sf --max-time 1 http://127.0.0.1:8765/health >/dev/null && break; /bin/sleep 0.5; done
/bin/sleep 1
sim-use app-state --reset >/dev/null 2>&1 || true   # don't let sim-use report our relaunch as a crash

# MCP configs point at this checkout (generated so no absolute paths are committed)
MCPDIR=${HERE:h}/tools/ios-bridge-mcp
echo "{\"mcpServers\":{\"ios-bridge\":{\"command\":\"node\",\"args\":[\"$MCPDIR/dist/index.js\"]}}}" > $HERE/mcp.json
echo "{\"mcpServers\":{\"ios-bridge\":{\"command\":\"node\",\"args\":[\"$MCPDIR/bench-v1.js\"]}}}" > $HERE/mcp-v1.json

cd $(mktemp -d)
COMMON=(--model sonnet --output-format stream-json --verbose --no-session-persistence --strict-mcp-config)
case $MODE in
  bridge)
    claude -p "$TASK Use the ios_* tools." $COMMON --mcp-config $HERE/mcp.json --tools "" --allowedTools "mcp__ios-bridge__ios_snapshot,mcp__ios-bridge__ios_query,mcp__ios-bridge__ios_act" < /dev/null > $OUT/$MODE-$LABEL.jsonl ;;
  bridgev1)  # first MCP version: raw JSON, full snapshot after every act, one action per call
    claude -p "$TASK Use the ios_* tools." $COMMON --mcp-config $HERE/mcp-v1.json --tools "" --allowedTools "mcp__ios-bridge__ios_snapshot,mcp__ios-bridge__ios_query,mcp__ios-bridge__ios_act" < /dev/null > $OUT/$MODE-$LABEL.jsonl ;;
  simuse)
    claude -p "$TASK Use the sim-use CLI (via Bash) to inspect and drive the Simulator." $COMMON --tools "Bash" --allowedTools "Bash(sim-use:*)" --append-system-prompt "$(cat $SKILL)" < /dev/null > $OUT/$MODE-$LABEL.jsonl ;;
  screenshot)
    claude -p "$TASK Work visually: take screenshots with \`sim-use screenshot --output /tmp/s.png\` and view them with Read; act with \`sim-use tap -x X -y Y\` (points), \`sim-use type\`, \`sim-use swipe\`. Do NOT use sim-use describe-ui or any accessibility/label-based targeting." $COMMON --tools "Bash,Read" --allowedTools "Bash(sim-use:*)" "Read" < /dev/null > $OUT/$MODE-$LABEL.jsonl ;;
  baseline)
    claude -p "Reply with OK." $COMMON --tools "" < /dev/null > $OUT/$MODE-$LABEL.jsonl ;;
esac

# ground truth from the app itself (independent of what the agent claims)
curl -s http://127.0.0.1:8765/snapshot > $OUT/$MODE-$LABEL.final.json
