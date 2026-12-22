#!/bin/zsh
# Launch any installed Simulator app with AgentBridge injected — no source changes needed.
# Usage: scripts/inject.sh <bundle-id> [udid]      (env: AGENT_BRIDGE_PORT, default 8765;
#        AGENT_BRIDGE_IN_APP_WEB_AUTH=1 shows ASWebAuthenticationSession pages in an in-app web view)
set -e
ROOT=${0:A:h:h}
BUNDLE=${1:?usage: inject.sh <bundle-id> [udid]}
UDID=${2:-${SIM_UDID:-booted}}
PORT=${AGENT_BRIDGE_PORT:-8765}
DYLIB=$ROOT/build/AgentBridge.dylib
if [[ ! -f $DYLIB || -n $(find $ROOT/Packages/AgentBridge -newer $DYLIB -name '*.swift' -o -newer $DYLIB -name '*.c') ]]; then
  $ROOT/scripts/build-dylib.sh >/dev/null
fi
xcrun simctl terminate $UDID $BUNDLE 2>/dev/null || true
SIMCTL_CHILD_DYLD_INSERT_LIBRARIES=$DYLIB SIMCTL_CHILD_AGENT_BRIDGE_PORT=$PORT \
  SIMCTL_CHILD_AGENT_BRIDGE_IN_APP_WEB_AUTH=${AGENT_BRIDGE_IN_APP_WEB_AUTH:-0} \
  xcrun simctl launch $UDID $BUNDLE
for i in {1..20}; do curl -sf --max-time 1 http://127.0.0.1:$PORT/health >/dev/null && { echo "bridge up on :$PORT"; exit 0; }; /bin/sleep 0.5; done
echo "bridge did not come up (is the app built for the Simulator? check Console for [AgentBridge])"; exit 1
