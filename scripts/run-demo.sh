#!/bin/zsh
# Build + (re)launch the demo app on a simulator. Usage: scripts/run-demo.sh [udid]
set -e
UDID=${1:-${SIM_UDID:-EFE940B6-418F-47F8-8F82-3A2C5F338E7F}}
cd "$(dirname "$0")/../DemoApp"
[ -d DemoApp.xcodeproj ] || xcodegen generate
xcodebuild -project DemoApp.xcodeproj -scheme DemoApp -configuration Debug -destination "id=$UDID" \
  -derivedDataPath build build -quiet
xcrun simctl boot "$UDID" 2>/dev/null || true
xcrun simctl install "$UDID" build/Build/Products/Debug-iphonesimulator/DemoApp.app
xcrun simctl terminate "$UDID" dev.agentbridge.demo 2>/dev/null || true
xcrun simctl launch "$UDID" dev.agentbridge.demo
for i in {1..20}; do curl -sf --max-time 1 http://127.0.0.1:8765/health >/dev/null && { echo "bridge up"; exit 0; }; /bin/sleep 0.5; done
echo "bridge did not come up"; exit 1
