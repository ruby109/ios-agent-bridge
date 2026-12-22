# iOS Simulator Agent Bridge

A `#if DEBUG` bridge inside the app that exposes **snapshot / query / act / events** over `127.0.0.1:8765`, plus a stdio MCP server that turns them into tools for an AI agent. Add it as a Swift package (approach A), or inject it into any Simulator app with no source changes (approach B).

```
Agent ──MCP stdio──▶ tools/ios-bridge-mcp ──HTTP──▶ 127.0.0.1:8765 ──▶ AgentBridge (inside the Debug app, @MainActor)
```

| Path | What |
|---|---|
| `Packages/AgentBridge/` | Swift package. `BridgeServer` (NWListener HTTP/1.1), `ViewTreeInspector`, `ActionExecutor`, `Permissions`, `Events`, `Annotations`, `WebContent` (WKWebView), `InAppAuthSession`, `AgentExposable`, `AgentTools`, `AutoStart`, `AgentBridge` (entry + routing) |
| `Packages/AgentBridge/Injection/` | C constructor linked only into the injectable dylib |
| `tools/ios-bridge-mcp/` | MCP server (`ios_snapshot`, `ios_query`, `ios_act`, `ios_events`, `ios_app_tools`, plus one `app_*` tool per app tool). Tests: `test/smoke.mjs`, `test/features.mjs`, `test/tools.mjs`, `test/web.mjs` |
| `DemoApp/` | Test app (xcodegen). UIKit login, then a SwiftUI List home with an alert, swipe actions and annotations, then a UIKit settings table with a segmented control, picker, gesture view and swipe-to-delete. `DemoAppPlain` is the same app without the package. |
| `bench/` | Token/capability benchmark against sim-use and screenshots |
| `scripts/` | `run-demo.sh` (build and launch DemoApp), `build-dylib.sh`, `inject.sh <bundle-id>` |

## Use

### A: Swift package
```swift
// App target, e.g. application(_:didFinishLaunchingWithOptions:)
#if DEBUG
import AgentBridge
AgentBridge.shared.start(port: 8765)
AgentBridge.shared.expose("cart", cartStore)   // optional white-box state (AgentExposable)
#endif
```

```bash
scripts/run-demo.sh                                   # build + launch the demo app
curl localhost:8765/snapshot
curl -X POST localhost:8765/query -d '{"labelContains":"登录"}'
curl -X POST localhost:8765/act   -d '{"targetId":"login_btn","action":"tap"}'
curl 'localhost:8765/snapshot?debug=1'         # adds class + frame per node

cd tools/ios-bridge-mcp && npm install && npm run build
claude mcp add ios-bridge -- node "$PWD/dist/index.js"
node test/smoke.mjs                            # MCP stdio end-to-end test (app on the Login screen)
node test/features.mjs                         # P1/P2 feature suite: 45 checks, uses sim-use for real "person" taps
SIM_UDID=<udid> node test/tools.mjs            # app tools: 41 checks; backgrounds and relaunches the app, run it last
node test/web.mjs                              # WKWebView test (app freshly launched with -web)
```

### B: Injection, with no source changes
```bash
scripts/inject.sh com.example.MyApp            # builds build/AgentBridge.dylib if needed, launches the app with it
AGENT_BRIDGE_PORT=9000 scripts/inject.sh com.example.MyApp
```
`scripts/build-dylib.sh` builds a universal (arm64 + x86_64) Simulator dylib from the same sources, plus `Injection/constructor.c`. `inject.sh` launches the app with `SIMCTL_CHILD_DYLD_INSERT_LIBRARIES`. The constructor waits for `didFinishLaunching` before starting the bridge. Environment variables: `AGENT_BRIDGE_PORT`, `AGENT_BRIDGE_DISABLE=1` to load without starting, and `AGENT_BRIDGE_IN_APP_WEB_AUTH=1` (see ASWebAuthenticationSession below). Injection works for any Simulator build, Release included.

The app doesn't need to know about the bridge. It can still opt into SwiftUI annotations through the raw convention `.accessibilityCustomContent(Text(verbatim: "agent.confirm"), Text(verbatim: "…"))`, using the keys `agent.confirm`, `agent.hidden`, `agent.secret` and `agent.source` (see `DemoApp/DemoApp/AgentShim.swift`). Verified with `DemoAppPlain`, which has no bridge symbols: `INJECTED=1 node test/features.mjs` runs 42 checks (on iOS 26.3 the 2 SwiftUI swipe-action checks fail, linked or injected); 3 checks need the package (2 `AgentActionable`, 1 `agentAction` value). Don't inject into an app that already links the package: both copies would compete for the port.

### HTTP contract
- `GET /snapshot[?sources=1][&debug=1]` → `{screen, nodes:[…], exposed?}`.
  - Each node: `{id, type, label, value?, isEnabled?, actions?, confirm?, items?, totalItems?, min?, max?}`. `sources=1` adds `handler?` and `source?`.
  - Nodes come in reading order and null fields are omitted. Past 100 nodes the list is cut and ends with `{id:"more", …}`.
- `POST /query {id?, labelContains?, type?, within?, offPage?}` → `{nodes, container?, more?}`.
- `POST /act {targetId, action, value}` → `{ok, error, snapshot}`, returned after the UI settles: 150 ms plus however long a push/present transition is still running, up to 1.2 s. Calls are serialized.
- `GET /events?since=<seq>&wait=<s>&seen=<seq>` → `{events, last}`. Waits up to 60 s for a change after `seen` (default: `since`), then until the screen is still. `/snapshot` and `/act` return the current `eventSeq` to pass as `seen`.
- `GET /tools` → `{instanceId, bundleId, tools:[{name, description, inputSchema, readOnly}]}`.
- `POST /tools/call {name, arguments, instanceId}` → `{ok, result | error, code?, instanceId}`. See "App tools".
- `GET /health` → `{ok, instanceId, bundleId, foreground}`. `/snapshot` also carries `instanceId`.
- Errors carry a `code`: `bad_request`, `bad_arguments`, `unknown_tool`, `stale_instance` (409), `locked` (409), `background` (409), `failed`, `forbidden` (403).

Actions:
- Built-in: `tap`, `setText`, `clear`, `toggle`, `setValue` (slider), `select` (segmented or picker; value is an index or a title), `increment`/`decrement` (adjustable), `scrollDown`/`scrollUp`, `scrollTo` (lists; value is an item index or a label), `submit` (any field of a web form).
- Custom, discovered automatically: accessibility custom actions, which covers SwiftUI `.swipeActions`, `.accessibilityAction(named:)` and `.agentAction`; UIKit table swipe actions; and `AgentActionable` views.

Node types: `button textField textView switch slider segmented picker select radio cell text header image link scroll control webview`. `select` and `radio` come from web pages.

## P1: safety and stable refs
- **Confirmations**:
  - A node with `confirm` needs a person. The default `AgentBridge.shared.allow = AgentBridge.askPerson` runs ordinary steps. For confirm steps it shows **Allow / Deny** in the Simulator, in a separate `AgentConfirmWindow` that the agent can't see or act on, and `/act` waits for the answer (up to 5 min by default, `allowTimeout`).
  - A denial returns `"The person said no to …"`. With `allow = nil`, confirm steps fail with "Needs a person". Use `denyConfirmations` for headless runs, or write your own `(AgentStep) async -> Bool`.
  - What needs confirmation:
    - `view.agentConfirm = "…"` (UIKit; inherited by subviews);
    - `.agentConfirm("…")` (SwiftUI);
    - by default, `UIButton.role == .destructive` and destructive `UIAlertAction`s.
- **Hidden and secret**:
  - `agentHidden` (UIKit) and `.agentHidden()` (SwiftUI) remove a node, or a whole UIKit subtree.
  - `agentSecret` and `.agentSecret()` redact values. Redaction is on by default for secure entry and for `textContentType` password, new password, one-time code and card fields.
- **Release builds**: the annotation API exists in every configuration and compiles to no-ops in Release. The bridge itself is still DEBUG-only. Verified: a Release build of DemoApp has 0 bridge symbols.
- **Stable refs**:
  - A node keeps its ref across snapshots: `accessibilityIdentifier` when set, otherwise the type, label and occurrence index, with the 500 most recent remembered.
  - Cells use their first text as the label and the rest as the value, so toggling a row doesn't change its ref.
  - A node whose label changes in place (SwiftUI `Text("Rating: \(n)")`) keeps its ref when type, position and the label without numbers match. This is skipped when more than 4 nodes are new at once (scrolling), so a different row landing in the same spot never inherits a ref. The change shows up as `~ txt_2 text "Rating: 4"` in the MCP diff and as a `label` change event.
  - Content under the navigation bar, tab bar, toolbar or status bar is left out: the person can't tap it, and it would otherwise sort above the bar.
  - Nodes that leave the screen are remembered (50). Acting on one says `"… is no longer on screen (last seen on Home)"`, and `query {offPage:true}` lists them.
- **Long lists**:
  - Snapshots are cut at 100 nodes.
  - `query {within: <list id or label>}` returns only the nodes inside that list, plus its `totalItems` from the data source.
  - `scrollTo` jumps to an index, or pages from the top until a row with that label appears (exact match first, then substring), so it works on SwiftUI lists whose off-screen rows don't exist yet. Segmented controls and pickers report `items`.

## App tools: debug settings as typed tools
The UI path (`/act`) is for the flow under test. Test *conditions* — a location override, an API mock, a feature flag — are what a tester sets in the debug menu, and walking that menu through the UI is slow and brittle. The app registers those settings as tools instead. Keep them to debug settings; business actions stay on the UI, where they run the way a person would.

```swift
#if DEBUG
AgentBridge.shared.registerTool(
    "set_debug_location",
    description: "Override the device location. enabled=false clears it.",
    parameters: [
        .boolean("enabled", "true to override, false to clear", required: true),
        .number("latitude", "required when enabled", min: -90, max: 90),
        .number("longitude", "required when enabled", min: -180, max: 180),
    ]
) { args in
    if args.bool("enabled") == true {
        DebugSettings.shared.applyLocation(.init(latitude: try args.require("latitude"), longitude: try args.require("longitude")))
    } else {
        DebugSettings.shared.clearLocation()
    }
    return DebugSettings.shared.state["location"]!   // return what is now in effect
}
AgentBridge.shared.registerTool("get_debug_state", description: "…", readOnly: true) { _ in DebugSettings.shared.state }
#endif
```

Call the same methods the debug menu calls, so there is one implementation. The demo's version is in `DemoApp/DemoApp/DebugMenu.swift`.

- **Schema**: parameters are `.string`, `.number`/`.integer` (with `min`/`max`), `.boolean` and `.oneOf([...])`. One definition gives the JSON Schema the agent sees (`additionalProperties: false`) and the checks the bridge runs before the handler: unknown keys, missing required arguments, types (a number is not a boolean), ranges and enums. All problems are reported at once. Cross-field rules (latitude only when enabled) go in the handler: throw `AgentToolError("…")` or use `args.require`.
- **Instance id**: `AgentBridge.shared.instanceId` changes on every launch. Write tools must send the id the caller last saw. If the app has restarted since, the call is refused with `stale_instance` and the new id, and nothing is applied. `/act` checks it too when it is sent. It identifies a run; it is not a credential. Read-only tools don't need it.
- **Locks**: `lockTools(reason, tools:)` returns a lock. While it's alive, those write tools are refused with `locked`. The demo's debug menu holds one while it is open, so the agent can't change settings under the person. Read-only tools still work.
- **Foreground only**: the bridge closes its port when the app enters the background and reopens it on return. iOS suspends a backgrounded app, so without this requests would hang; now they fail at once. Write calls and `/act` also check the app state when they run. A handler that awaits before writing can call `ensureWritable(name)` to re-check the lock and the app state.
- **Serialized** with `/act`, and logged as `agent` `tool` events in `/events`.
- **MCP**: each app tool becomes `app_<name>` with the app's schema and a `readOnlyHint`. The server pins the instance it last saw, from `/tools` or a snapshot. After a restart, the first write call comes back as "Not applied: the app restarted…"; the server then re-pins and re-registers the tools (`tools/list_changed`). On a timeout, the call says the result is unknown and to read the state before retrying. If the app was launched after the MCP server, `ios_app_tools` lists the tools, registers them, and can run one by name.

## Safety of the HTTP port
- Bound to `127.0.0.1` only, and open only while the app is in the foreground.
- Requests with an `Origin` header are refused (403), so a page in a browser can't drive the app. Requests whose `Host` isn't `127.0.0.1`, `localhost` or `[::1]` are refused too (DNS rebinding). Add names to `AgentBridge.shared.allowedHosts` before `start()` if a forwarding proxy needs them.
- No authentication: any process on the Mac can connect. The bridge is DEBUG-only and Simulator-oriented for that reason.

## P2: events, custom actions, sources
- **Events**:
  - Swizzled `UIApplication.sendEvent` and `sendAction`, plus text notifications, trigger a debounced re-snapshot. The diff is logged as `person` events: value changes, screens, appeared/gone, and person-triggered handlers such as `LoginViewController.openSettings`.
  - `/act` logs its own diff as `agent` events, and confirm decisions are logged too.
  - Changes nobody touched the screen for, such as a load finishing, are `app` events. They are found by checking the screen every 0.3 s while a call is waiting, and on every snapshot and action otherwise.
  - Read events with `GET /events`, `ios_events`, or `AgentBridge.shared.subscribe { }`. Turn the hooks off with `start(hooks: false)`.
- **Custom actions**:
  - Anything VoiceOver can do as a custom action becomes an agent action. That covers SwiftUI swipe actions and `.agentAction("rate") { value in … }`, which receives the `/act` value.
  - UIKit swipe actions come from the table delegate's `UIContextualAction.handler`.
  - Gesture-only UIKit views can adopt `AgentActionable`.
  - Calling an action a node doesn't have returns the actions it does have: `"cell … has no action 'toggle'; it takes: tap, Delete."`
- **Sources** (`?sources=1`, or `ios_snapshot {sources:true}`):
  - `handler` is filled in automatically: target-action pairs (`SettingsViewController.deleteAll`) and list delegates (`SettingsViewController.tableView(_:didSelectRowAt:)`). UIKit and SwiftUI internals are filtered out.
  - `source` is `File.swift:line`, from `.agentSource()`, `.agentConfirm(…)` or `view.agentMarkSource()`.

### MCP layer
The HTTP side stays the JSON contract above. By default the MCP server makes it cheaper for agents:
- **Text format**: one line per node, `id type "label" ="value"`. Actions are listed only when they differ from the type's default. Set `AGENT_BRIDGE_FORMAT=json` to get raw JSON instead.
- **Diff after acting**: if the screen didn't change, `ios_act` returns only the `+`/`-` lines (it falls back to the full snapshot when the diff isn't shorter).
- **Batching**: `ios_act({steps:[…]})` runs several actions in one tool call and stops at the first failure.
- **Label targeting**: pass `label` instead of `targetId` to skip the snapshot that would otherwise be needed to find an id.
- **Extra node fields** render in the same line: `!confirm="…"`, `items=a|b`, `totalItems=N`, `@handler`, `<file:line>`.
- **`ios_events`** returns the change log, one line per event; it remembers where the last call stopped. It has no `wait`: `ios_act` already waits for loads, and agents given both waited twice.
- **Timeouts**: `ios_act` allows up to 330 s, because a step may be waiting for a person.

## Implementation notes
- **SwiftUI**: SwiftUI only builds its accessibility tree while an assistive client is active. `start()` calls `_AXSSetAutomationEnabled(1)` from `libAccessibility` (DEBUG only; private symbol). Without it, SwiftUI List rows have no labels. The same call also gives UIKit bar buttons, including the back button, proper labels.
- **Walk**: real `UIView`s go through UIKit-specific handling (controls, text fields, cells with their labels folded in). Only synthetic AX elements (SwiftUI nodes, bar-button proxies) take the accessibility path. A view is skipped when it, or any ancestor, is hidden or has alpha < 0.01. UIKit's AX mirror elements for table cells are skipped. The UIKit view behind a SwiftUI control (for example the `UISwitch` behind a `Toggle`) is deduplicated by frame.
- **Modals**: when something is presented, only the topmost presented controller's container is walked, matching what a user can reach.
- **Ids**: see "Stable refs" above. The ref→object table holds views weakly and SwiftUI AX proxies strongly, because only the AX system retains them; the table is rebuilt on every walk. `/act` always re-walks before resolving.
- **SwiftUI annotations** are stored as accessibility custom content. SwiftUI's AX nodes implement `accessibilityCustomContent` without formally conforming to `AXCustomContentProvider`, so they're read through the selector.
- **WKWebView**: page content lives in another process, so the bridge reads the DOM with `callAsyncJavaScript` and returns it as ordinary nodes; no HTML reaches the agent. The script runs in its own content world, so the page's CSP doesn't apply. DOM ids become node ids. Open shadow roots and same-origin iframes are walked. Only what is inside the viewport is listed. The `webview` node shows host and path but never the query, which holds codes and tokens on OAuth pages. Passwords and one-time codes are redacted. Snapshots and actions wait for page loads (up to 8 s), and a submit stopped by browser validation is reported as an error.
- **ASWebAuthenticationSession**: `start(inAppWebAuth: true)` replaces the system sheet with an in-app `WKWebView` that loads the same URL and passes the redirect to the app's completion handler. It is a stand-in: no passkeys, no cookies shared with Safari, and providers that reject embedded web views won't work.
- **Credentials**: name environment variables in `AGENT_BRIDGE_SECRETS` and the agent can type `$NAME`; the MCP server substitutes the value, so the model never sees it.
- **Alerts**: `UIAlertController` buttons refuse `accessibilityActivate()`, so the bridge calls the private `_dismissWithAction:`.
- **Back button**: `UIAccessibilityBackButtonElement` refuses `accessibilityActivate()`, so the bridge pops the visible navigation controller instead.
- **Main Thread Checker**: launched with `libMainThreadChecker.dylib` injected (confirmed loaded with `lsof`). With the hooks installed, the full `test/features.mjs` suite (38 checks at the time, including real HID taps) ran with **0 warnings**.

## Benchmark: bridge vs sim-use 0.16.1 vs screenshots

Run with `bench/run.sh <mode> <n>` and summarised by `bench/report.py` (committed as `bench/summary.json`; raw transcripts stay local in `bench/results/`). The task is the same 5-step flow each time: log in, turn off a SwiftUI toggle, search, tap Item 12 and read the result, then go back, open the UIKit Settings table, tap Option 3, scroll, and tap Option 30. Each run uses `claude -p --model sonnet` with only that approach's tools, starts from a fresh app launch, and is checked against app state afterwards.

| Approach | Runs | Correct | Tool calls | Tool output chars | Input tokens (all turns) | Cost | Time |
|---|---|---|---|---|---|---|---|
| **Bridge MCP v2** (text + diff + batch) | 3 | 3/3 | 11.3 | 4.2k | **104k** | **$0.060** | **34 s** |
| Bridge MCP v1 (raw spec JSON, one action per call) | 3 | 3/3 | 14.0 | 17.8k | 161k | $0.094 | 47 s |
| sim-use CLI + its SKILL.md | 4 | 4/4 | 9.5 | 8.4k | 196k (median 158k) | $0.106 (median $0.095) | 76 s |
| Screenshots + coordinate taps | 1 | 1/1 | 27 (13 images) | — | 412k | $0.237 | 81 s |

### Rerun after P1/P2 (current demo app, `*-p12-*`)
The demo screens grew in this branch (extra rows, a Settings header with a segmented control, picker and destructive button, and swipe actions), so both tools were rerun on the same app with the same task and model:

| Approach | Runs | Correct | Tool calls | Tool output chars | Input tokens | Output tokens | Cost | Time |
|---|---|---|---|---|---|---|---|---|
| **Bridge MCP 0.3** | 3 | 3/3 | 10.3 | 5.2k | **97k** | 960 | **$0.061** | **23 s** |
| sim-use CLI + its SKILL.md | 3 | 3/3 | 10.3 | 9.8k | 204k | 1,414 | $0.111 | 71 s |

The bridge used 52% fewer input tokens, cost 45% less, and finished 3× faster with the same number of calls. About 70k of sim-use's input is its SKILL.md being re-sent every turn: 6.3k tokens, cached, over roughly 11 turns. Without that, the gap would be about 30%.

A fifth sim-use run was excluded. sim-use correctly flagged my harness's app relaunch as a crash and stopped to ask, which is a harness artifact; fixed with `sim-use app-state --reset`.

**Tokens for one screen** (measured with `bench/count_tokens.sh`, Sonnet tokenizer):

| Screen | Bridge text (MCP v2) | Bridge JSON (HTTP) | sim-use `ui` text | sim-use `--json --no-raw` | sim-use `--json` | Screenshot* |
|---|---|---|---|---|---|---|
| Login (UIKit) | **150** | 410 | 455 | 2,013 | 5,266 | ~1,500 |
| Home (SwiftUI List) | **352** | 732 | 669 | 2,874 | 7,654 | ~1,500 |
| Alert | **82** | 134 | 260 | 1,029 | 3,000 | ~1,500 |
| Settings (UITableView) | **467** | 842 | 717 | 3,141 | 8,484 | ~1,500 |

Measured on the current demo app. The Settings line costs more than before because nodes now carry `items`, `!confirm`, swipe actions and `totalItems`, information sim-use doesn't report.

\*1206×2622 px, which Claude scales to about 721×1568 ≈ 1.5k tokens (estimated from the documented formula, not measured).

**Fixed overhead**: the MCP tool schemas cost 857 tokens (3 tools, v2); with `ios_events` and the new parameters (0.3) they cost 1,293. sim-use's SKILL.md costs 6,320, and its references add 28 KB more when loaded.

### Web sign-in (WKWebView)
Launch argument `-web`: email page → password page with a checkbox and a select → redirect → native Home → tap Item 3. sim-use 0.16.0, Sonnet, 3 runs each, final screen checked with sim-use.

| Approach | Correct | Tool calls | Tool output chars | Input tokens (all turns) | Output tokens | Time |
|---|---|---|---|---|---|---|
| **Bridge MCP v2** | 3/3 | 4 | 1.4k | **31k** | 405 | **10 s** |
| sim-use CLI + its SKILL.md | 3/3 | 10.3 | 15.5k | 198k | 2.1k | 59 s |

## What the bridge can't do (sim-use can)
- **Real touches**: `sendActions` and `accessibilityActivate` skip hit-testing, so a button hidden under an overlay still "taps".
  - Swipe actions are now covered through custom actions and UIKit's swipe-action configuration, and gesture-only views through `AgentActionable`.
  - Unannotated gesture-only views, long-press, drag, pinch and pull-to-refresh are still out of reach.
- **Anything outside the app process**: system permission alerts, SpringBoard, other apps, the share sheet, and `SFSafariViewController` pages. `ASWebAuthenticationSession` pages are too, unless `inAppWebAuth` is on.
- **Some web content**: cross-origin iframes and closed shadow roots. Page events are synthetic (`isTrusted` is false), so pages that check for real input may ignore them.
- **Keyboard**: no keyboard input or IME. `setText` writes through `UITextInput`.
- **No visuals**: screenshots, video and visual regressions aren't covered, and neither are hardware buttons or crash detection.
- **Coverage**: Debug builds via the package, or any Simulator build via injection. iOS Simulator only. No Android or physical devices (with the port reachable on a device, the package would work there too).
- **The confirmation prompt is in-app**: it keeps the agent from approving itself through the bridge. A tool that sends real HID events, such as sim-use, can still tap Allow; that's out of scope.

What the bridge adds:
- Semantic ids such as `accessibilityIdentifier`, with no coordinates.
- Transition-aware settling instead of `sleep`.
- Redaction of secure text fields.
- One round trip per action, with the new state in the response.
- White-box app state through `AgentExposable`.
- Person-in-the-loop confirmation, and person/agent change events.
- `handler` and `source` locations, so a coding agent can go from the UI to the code.

## Not done yet
- Network and animation idling: settling still uses a timer plus transition checks, not `URLSession`/`CALayer` tracking.
- `UIMenu` items, which need the menu opened, or a `UIAction` handler hook.
- Synthesized touches for gesture-only views that aren't annotated.
- Steps, ambiguity errors and diffs inside the Swift `/act` itself; today they live in the MCP layer.
