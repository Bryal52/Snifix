# Snifix — project map for Claude

HTTP/HTTPS debugging proxy (Proxyman-like), phone-first. macOS app (Swift 6.4 toolchain, Swift 5 mode, SwiftUI +
SwiftNIO, Command Line Tools only — no Xcode) and a Windows app (`windows/`, .NET 10 + Avalonia + Titanium.Web.Proxy +
Jint). Same `rules.json` format on both. Public repo: github.com/Bryal52/Snifix. UI text in English, docs/README in Russian.

## Commands
- `swift build` — debug build of everything (`.build/debug/Snifix`, `snifix-selftest`).
- `swift build --product snifix-selftest && .build/debug/snifix-selftest` — end-to-end test over real requests
  (needs internet: httpbin.org, example.com, badssl). Must print «Всё прошло».
- `./build.sh` — release build, sign, **quits the running Snifix** (Mac proxy settings get restored), installs to
  /Applications, makes `dist/Snifix-<ver>.dmg`. Afterwards run `open -a /Applications/Snifix.app`.
- Windows (runs on this Mac too): `cd windows/Snifix.Windows && dotnet build -c Release` then
  `dotnet run -c Release --no-build -- --selftest` (prints «All passed»); release check:
  `dotnet build -c Release -r win-x64 -p:RestoreLockedMode=true` (0 errors / 0 warnings).
- Version lives in 3 places: `build.sh` (VERSION), `README.md` (badges/links), `windows/Snifix.Windows/Snifix.Windows.csproj`.
- Release: commit, `git push origin main`, `gh release delete <old> --yes --cleanup-tag` (user wants ONLY the newest
  release), `gh release create vX.Y.Z --target main --notes-file … dist/Snifix-X.Y.Z.dmg Snifix-Guide-RU.pdf`
  (PDF = `docs/Snifix — инструкция.pdf`). `.github/workflows/windows.yml` builds Setup.exe + zip on release and
  attaches them (takes ~5 min; watch with `gh run watch`).
- Commits: local only unless the user asks to push. Author is repo-local Bryal52; end with the Co-Authored-By line.

## Layout (Mac)
`Sources/SnifixCore` — the proxy, no AppKit:
- `Engine.swift` — `ProxySettings` (Codable, every field `decodeIfPresent`), `ProxyEngine` (start/stop, access control
  `allows()`, `captures()` = record/decrypt this client?, `shouldDecrypt`, trust/pinning bypass, `makeRecorder`,
  **`process()` = the rules pipeline**: block → Map Local → request breakpoint → scripts → Map Remote → Rewrite → fetch →
  `finish()`: response rewrite/scripts/breakpoint/throttle, `uncached()` for Snifix-made responses), `FlowRecorder`,
  `ProxyErrors` (`page()` = status **999** "Server Unavailable"), `UpstreamError`, `ProxyLimits` (all limits, transfer
  budget 1 GB / 256 MB per device), DEBUG-only `ProxyLimitsForTest`.
- `Pipeline.swift` — NIO channel setup (`ProxyPipeline`), `ExchangeHandler` (one HTTP/1 connection or H2 stream:
  access check at head, body budget + stall timeout, CONNECT, write with send timeout), `TunnelSniffer` (TLS → MITM or
  raw tunnel), `RelayHandler` + `Backpressure`, `HandshakeObserver` (pinning detection).
- `Upstream.swift` — `UpstreamPool` (h1 keep-alive + h2 per host, loopback block by real address), `ResponseCollector`.
- `WebSocket.swift` — upgrade bridge, `FrameRelay` (frame parsing for display), `WebSocketStore` (256 MB payload store).
- `Rules.swift` models; `Actions.swift` Map Local (folder containment) / Map Remote / Rewriter; `ScriptRunner.swift`
  (scripts run in a helper copy `--script-worker`, killed after 2 s); `CertificateAuthority.swift` (CA + leaf certs,
  LRU); `KeyProtector.swift` (Keychain key for the sealed CA key, `PasswordSeal` for sessions); `BodyCodec.swift`
  (gzip/deflate/br, 64 MB cap, `ContentCategory`); `Export.swift` (cURL, HAR + redaction, `replay`);
  `ClientResolver.swift` (Mac process by port via libproc, adb → "USB", UA → app/device); `LocalEndpoints.swift`
  (snifix.cert page, PAC); `BugReport.swift` (GitHub issue URL + crash summary); `AppleTrust.swift`.

`Sources/Snifix` — the app:
- `AppModel.swift` — `@Observable` singleton `AppModel.shared` (starts with `Watchdog`/`ScriptWorker.runIfRequested()`),
  engine callbacks (access requests → sheet queue, untrusted devices, breakpoints, script log), `drain()` every 0.15 s
  from `FlowBuffer` → `flows`/`rows`/`deviceTree`, body memory limit, system proxy, sessions, `copy()`, `FlowRow`,
  sidebar models, `SecureFile`, `Watchdog`.
- `SnifixApp.swift` — App, menus (`SnifixCommands`), DEBUG snapshot hook (`scheduleSnapshot`), password/HAR prompts.
- `UI/MainView.swift` — main window: toolbar (`RecordButton`, `MacProxyButton` only if `settings.macCapture`, Rules,
  `DevicesToolbarButton` popover), `AccessRequestSheet`, `SidebarView` (device → domains), `FilterBar`+`SearchField`,
  `FlowTable`, `StatusBar` (`AddressLabel` click-to-copy, `BugReportButton`, `DonateButton`).
- `UI/DetailView.swift` request/response panes; `UI/CodeView.swift` NSTextView editor (selection must be clamped,
  never an empty list → AppKit throws → crash); `UI/BreakpointView.swift` paused requests + `PauseTimer` + Edit & Send
  (`ComposeState`, `applyMock` = numbered mock versions); `UI/RulesView.swift` + `UI/RuleEditor.swift` rules window;
  `UI/DevicesView.swift` setup window + `SettingsView`; `UI/BugReportView.swift`; `UI/DonateView.swift`; `UI/Theme.swift`
  (gold theme, `NumberField`, `EmptyState`, `ToastView`).
- `Services/` — `SystemProxy` (networksetup + backup, owner pid), `CertificateTrust`, `Devices` (iPhone USB, adb).
  The sidebar is device → domains only; the old per-app tree and app icons were removed (Dec 2026).

`Sources/SnifixSelfTest/main.swift` — one long script: `check(name, ok, detail)`; add a check for every fix.

## Tester features (Mac)
Right-click a request (`FlowContextMenu` in MainView): Simulate (401/403/500/empty list/slow/timeout/drop →
`AppModel.simulate`, rules named "Simulate … · METHOD host/path", one per request), Mock Sequence (500 then the real
response, `MapLocalAction.next` + `afterLast`, counter in `ProxyEngine.mockResponse`, `restartSequence`), Scenario
(groups with `RuleGroup.scenario`, `activateScenario`, toolbar `ScenarioMenu`, "Mock This Response in"), Star / Note
(`FlowData.starred/note`, kept through engine updates in `drain()`), Compare (2 selected → `CompareView`/`FlowDiff`),
Hide domain (`noiseHosts`/`hideNoise` in UserDefaults, list in Settings → List), Search Inside Bodies (`searchBodies`,
`bodyTextCache`, `CodeView(highlight:)`). Filter bar: starred-only and hide-noise toggles, "Bodies" chip in search.
Copy for Jira (`JiraReport.text`, masking `Masking.mask` behind the `maskInJira` flag, Settings → List), Open in Postix
(`postix://curl?c=<base64url curl>` — Postix opens a tab, never sends; falls back to copying cURL), Check Responses
(`ResponseCheck.problem`, `checkResponses` toggle, orange mark + banner) — core in `SnifixCore/TesterTools.swift`.
Every new feature must also be reachable from the right-click menu (user rule).

## Layout (Windows, `windows/Snifix.Windows`)
`Core/ProxyEngine.cs` (settings, Titanium handlers OnTunnel/OnRequest/OnResponse/OnAfterResponse, `TransferBudget`,
Map Local, cert page), `Core/Rules.cs`, `Core/Flow.cs` (Flow model, `Body.Decoded` 64 MB cap), `Core/ScriptRunner.cs`
(Jint, 2 s), `Core/KeyVault.cs` (DPAPI), `Core/BugReport.cs`, `Core/SelfTest.cs`; `AppState.cs` (flows, sidebar,
settings, access requests), `MainWindow.axaml(.cs)`, `RulesWindow.cs` (+ `Ui` helpers), `Windows.cs` (Compose,
Devices, Donate, BugReport windows, `Snapshot`). Windows lacks: breakpoints, DNS, allow list, WebSocket view,
Mac-capture switch, access sheet/queue, devices popover, HAR/sessions, status 999 for unreachable servers,
domains instead of app names in the sidebar/table (user: Mac only for now).

## Data (`~/Library/Application Support/Snifix`, Windows `%APPDATA%\Snifix`)
`settings.json`, `rules.json`, `devices.json`, `pins.json`, `snifix-ca.pem`, `snifix-ca-key.sealed` (AES-GCM, key in
Keychain service "Snifix"), `system-proxy-backup.json`; Windows `snifix-ca.pfx`. Files written 0600 (`SecureFile`).

## UI rules the user insists on
- No blue focus rings anywhere (`.focusEffectDisabled()` on sheets/windows); check every new window.
- No animations on the sidebar list or the Record button; keep it calm. Gold/amber theme.
- `@UIState` instead of `@State` (macro plugin missing in CLT). Numbers in fields via `NumberField` (applies while typing).
- Phone-first: Mac's own traffic only with Settings → Proxy → "Capture this Mac's traffic" (default off); then local
  apps pass through unrecorded (`captures()`), "This Mac" is hidden.
- Show domains, not app names (UA app names like "Dart" are useless).

## Checking UI without clicking (DEBUG build only: `.build/debug/Snifix`)
`SNIFIX_HOME=<dir>` (test data, CA key unencrypted), `SNIFIX_SNAPSHOT=<dir>` + `SNIFIX_SNAPSHOT_DELAY` +
`SNIFIX_SNAPSHOT_QUIT=1` saves window PNGs (`Snifix.png`, `window1.png` for sheets/popovers). Extras:
`_WINDOWS=compose|rules|devices|breakpoints`, `_SELECT`, `_RULE`, `_COMPOSE_BODY`, `_COMPOSE_SEND=N`,
`_COMPOSE_MOCKS="a|b"`, `_ACCESS="ip=iPhone,…"`, `_DEVICES`, `_BUGREPORT`, `_SIDEBAR_TAP=<key>`, `_PROXY_ON`,
`_DONATE`, `_DEVICE_TAB`, `_DELETE_RULES`, `_COMPARE="1,2"`, `_WIDTH=1000` (main window width, to check narrow layouts). Use port 9393 in the test settings.json with
`"enableSystemProxyOnLaunch": false` so the real Mac proxy is never touched. Sheets/popovers keep the app from
quitting — `pkill -f build/debug/Snifix` afterwards. Windows app runs on the Mac with the same `SNIFIX_SNAPSHOT*`.
UserDefaults of the debug binary live in domain `Snifix` (e.g. `defaults delete Snifix bugReportHintSeen`).

## App log (Mac)
`SnifixCore/AppLog.swift`, `~/Library/Logs/Snifix/snifix-<day>.log.enc` (`$SNIFIX_HOME/Logs` in test copies). Every line is
AES-GCM + base64 with `CertificateAuthority.logKey` (HKDF of the CA key → no extra Keychain prompt). Kept: today, plus the
previous file if that run did not quit normally. Read it only in the app: Help → Show Log (Copy). `AppModel.log.write()`:
events, counts and rule kinds only — never URLs, hosts, addresses, headers, bodies, tokens, rule or device names.

## Gotchas learned the hard way
- Crash reports: `~/Library/Logs/DiagnosticReports/Snifix-*.ips`; system log via `/usr/bin/log show --predicate
  'process == "Snifix"'` (bare `log` is a zsh builtin). An AppKit exception inside a SwiftUI update shows up later as
  a crash in Observation/timers — look for "NSInvalidArgumentException" in the log.
- Signing: stable self-signed identity "Snifix Local Signing" in the **login** keychain (user wants one Keychain prompt
  ever; never add a per-build password — accepted risk).
- `rm` of glob in an empty dir fails in zsh and aborts the line; use `rm -f dir/*.png 2>/dev/null` or explicit names.
- HTTP/2 tests: macOS curl output has lowercase header names. Status 999 shows as `HTTP/1.1 999 Server Unavailable`.

## Security status
Accepted exceptions: approval by IP, PAC over HTTP, old CA key copies in Time Machine, no Name Constraints, global
"Verify server certificates" switch, signing key usable by user-level malware. Open small items: Copy for Jira
doesn't redact tokens inside JSON bodies, PAC/cert-page access side effect, rules skip bodies > 64 MB, Windows debug env
vars (`SNIFIX_HOME`, `SNIFIX_SNAPSHOT`) active in release builds, Windows not checked for the holes closed in Mac 1.4.2.
Keep: every upstream connect goes through `ProxyLimits.isForbidden`; anything from an app that goes into a header, an
address, cURL or Jira goes through `WireText`/quoting.

## Performance notes
- The list is updated row by row (`updateVisible`, `DeviceTotals`); `refreshVisible`/`rebuildSummaries` go over all rows, so call them only when a filter or many rows change.
- Caches filled while a view draws must be `@ObservationIgnored`, else every write redraws the whole list.
- `build.sh` strips symbol names from the app (half its size). `dist/Snifix-<version>.symbols` keeps them: `atos -o <that file> -l <load address> <address>`. The next build empties `dist/`, so the file of a released version is copied to `symbols/` (not in git).
