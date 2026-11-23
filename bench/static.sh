#!/bin/zsh
# Capture what each approach returns for the same 4 screens into bench/static/.
set -e
HERE=${0:A:h}; OUT=$HERE/static; mkdir -p $OUT
UDID=${SIM_UDID:-EFE940B6-418F-47F8-8F82-3A2C5F338E7F}
act(){ curl -s -X POST localhost:8765/act -d "$1" >/dev/null; }
capture(){ # $1 = screen name
  /bin/sleep 0.8
  curl -s localhost:8765/snapshot > $OUT/$1.bridge.json
  node $HERE/render.mjs < $OUT/$1.bridge.json > $OUT/$1.bridge.txt
  sim-use describe-ui > $OUT/$1.simuse.txt 2>/dev/null
  sim-use describe-ui --json --no-raw > $OUT/$1.simuse-noraw.json 2>/dev/null
  sim-use describe-ui --json > $OUT/$1.simuse.json 2>/dev/null
  xcrun simctl io $UDID screenshot $OUT/$1.png >/dev/null 2>&1
}
xcrun simctl terminate $UDID dev.agentbridge.demo 2>/dev/null || true
xcrun simctl launch $UDID dev.agentbridge.demo >/dev/null
for i in {1..20}; do curl -sf --max-time 1 localhost:8765/health >/dev/null && break; /bin/sleep 0.5; done
capture login
act '{"targetId":"email_input","action":"setText","value":"t@e.com"}'; act '{"targetId":"password_input","action":"setText","value":"secret"}'; act '{"targetId":"login_btn","action":"tap"}'
capture home_swiftui
act '{"targetId":"btn_0","action":"tap"}'; capture alert
act '{"targetId":"btn_0","action":"tap"}'; act '{"targetId":"BackButton","action":"tap"}'; act '{"targetId":"btn_0","action":"tap"}'
capture settings_table
ls -l $OUT
