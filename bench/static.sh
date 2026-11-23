#!/bin/zsh
# Capture what each approach returns for the same 4 screens into bench/static/.
set -e
HERE=${0:A:h}; OUT=$HERE/static; mkdir -p $OUT
UDID=${SIM_UDID:-EFE940B6-418F-47F8-8F82-3A2C5F338E7F}
act(){ curl -s -X POST localhost:8765/act -d "$1" >/dev/null; }
# id of the first node whose label is exactly $1 (optionally of type $2)
idof(){ curl -s localhost:8765/snapshot | python3 -c "import json,sys; print(next(n['id'] for n in json.load(sys.stdin)['nodes'] if n['label']==sys.argv[1] and (len(sys.argv)<3 or n['type']==sys.argv[2])))" "$@"; }
tap(){ act "{\"targetId\":\"$(idof "$@")\",\"action\":\"tap\"}"; }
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
sim-use app-state --reset >/dev/null 2>&1 || true
for i in {1..20}; do curl -sf --max-time 1 localhost:8765/health >/dev/null && break; /bin/sleep 0.5; done
capture login
act '{"targetId":"email_input","action":"setText","value":"t@e.com"}'; act '{"targetId":"password_input","action":"setText","value":"secret"}'; act '{"targetId":"login_btn","action":"tap"}'
capture home_swiftui
tap "Show alert"; capture alert
tap OK button; tap Login button; tap Settings button
capture settings_table
ls -l $OUT
