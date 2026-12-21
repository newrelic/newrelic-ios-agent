# ExpensesTracker

A native iOS port of the Android [ExpensesTracker](../../../android-test-apps-publicGH/ExpensesTracker) test
app, built to exercise the New Relic iOS agent from the same app the Android agent is exercised from.

It links the agent **built from this working tree** (`Agent.xcodeproj` → `Agent_iOS`), not a published
XCFramework, which is what makes the MobileViews API available.

## Running it

```sh
cd "Test Harness/ExpensesTracker"
ruby generate_project.rb          # re-run after adding source files
open ExpensesTracker.xcodeproj
```

Any email signs in; passwords need six characters.

## Two UI toolkits, deliberately

The Android app is half Activities/Fragments and half Jetpack Compose, reached from a toolbar item. The port
keeps that split, because it is the reason the app is useful here — one app, both instrumentation paths:

| | Android | iOS |
|---|---|---|
| Launch | `SpalashScreen` | `SplashViewController` |
| Auth | `MainActivity`, `registration`, `forgotpassword` | `LoginViewController`, `RegistrationViewController`, `ForgotPasswordViewController` |
| Shell | `HomeActivity` — Toolbar, DrawerLayout, BottomNavigationView | `HomeViewController` — navigation bar, `SideMenuViewController`, child `UITabBarController` |
| Tabs | `dashboardFragment`, `incomeFragment`, `expenseFragment` | `DashboardViewController`, `IncomeViewController`, `ExpenseViewController` |
| Dialogs | `custom_layout_for_adding_data`, `update_item` | `RecordEditorViewController` |
| Second toolkit | `ComposeActivity` + 5 Compose files | `SwiftUISectionHost` + `Screens/SwiftUI` |

`ViewName` is the single source of truth for every view name the app reports; nothing passes a literal. The
complete inventory is `ViewName.allCases`, so NRQL expectations can be written off that list.

## Modes

Set `NR_MODE` in the scheme's environment (Product ▸ Scheme ▸ Edit Scheme ▸ Run ▸ Arguments):

- **`live`** (default when a token is available) — reports to the staging collector, matching the Android
  app's `usingCollectorAddress("staging-mobile-collector.newrelic.com")`. Set the token with `NR_APP_TOKEN`
  or `NRAPIKey` in `ExpensesTracker/NRAPI-Info.plist` (the environment wins), the user id with `NR_USER_ID`.
  The plist's `collectorAddress` / `crashCollectorAddress` override the staging collectors when non-empty.
- **`capture`** — reports to `NRCollectorStub` on `localhost:8080`, which prints every harvested event to the
  console. No account needed.

Capture mode needs port 8080 exclusively (the agent only drops to plain HTTP for the literal string
`localhost:8080`), so **only one** of ExpensesTracker, HomeSearch and NRTestApp can be in capture mode at a
time.

## LambdaTest

`.github/workflows/uploadApp-expensestracker.yml` builds the app from `mobile-views-2` daily (and on manual
dispatch) and uploads it to LambdaTest, as `uploadApp-mobile-views-2.yml` does for NRTestApp. It writes
`NRAPIKey` into `NRAPI-Info.plist` from the `EXPENSESTRACKER_APP_TOKEN` repository secret before building;
`EXPENSESTRACKER_MAIN_COLLECTOR_ADDRESS` and `EXPENSESTRACKER_CRASH_COLLECTOR_ADDRESS` are optional. The plist
is committed empty — keep a local token out of commits.

Once uploaded, the same workflow runs `LambdaTest/tests-expensestracker/` through `wdio-expensestracker.yml`. The suite
walks every screen and every function: each auth validation message and success path, every tab and side-menu
route, add/edit/delete with every editor validation, all thirteen test-menu options (the crashes and hangs each in
a session of their own, followed by a relaunch so the crash report uploads), the Expense tab's reporter, and the
whole SwiftUI section, every Network Requests scenario, and one visit to every screen for its per-screen traffic.
Each spec ends by backgrounding the app so the agent harvests before the session closes.

After the suite, `LambdaTest/verify-expensestracker-nrdb.js` queries NerdGraph. It fails the run if any
screen's requests never reached NRDB, and reports the `currentView` each screen's requests were credited to
(`--strict` also fails on screens never credited to themselves). It runs only when the
`EXPENSESTRACKER_NR_USER_API_KEY` and `EXPENSESTRACKER_NR_ACCOUNT_ID` secrets are set; the key is a user key
for the staging account the app token reports to.

`uploadApp-expensestracker-realdevice.yml` (manual dispatch) archives a signed IPA and runs the same suite on a
real LambdaTest device, where the crash specs also confirm from the device syslog that each crash report uploaded.
Signing and the bundle-id fallback are described in `LambdaTest/REAL_DEVICE_TESTING.md`.

To run it against a local simulator instead (see the header of `LambdaTest/wdio-config-expensestracker.js`):

```sh
# Appium 4 needs Node 22.22.2+ or 24.15+. Keep APPIUM_HOME outside the repo: with the default
# (the repo itself) `driver install` rewrites package.json and package-lock.json.
export APPIUM_HOME=~/.appium
npx appium driver install xcuitest   # once
npx appium &
ET_LOCAL_APP="/path/to/Release-iphonesimulator/ExpensesTracker.app" npm run test:wdio-expensestracker
```

## No Firebase

The Android app uses Firebase Auth and Realtime Database. Rather than pull `firebase-ios-sdk` into this repo:

- `AuthService` simulates auth, including the one Firebase behaviour the Android UI surfaced
  (`fetchSignInMethodsForEmail` → "Email already exists!").
- `LedgerStubServer` is a local Swifter server on **port 8081** backed by a JSON file, and every read and
  write goes through it over real HTTP — so the agent records genuine `MobileRequest` events attributable to
  the screen that issued them. Reading the file directly would produce no network events at all.

It also hosts the failure routes the test menu drives (`/simulate/slow/:ms`, `/simulate/status/:code`),
replacing the Android app's calls to `postman-echo.com` and to deliberately non-existent public domains.

## The New Relic test menu

`NewRelicTestMenu` is the port of `incomeFragment.testNewRelicReporting()` — all thirteen options, same
order. Reachable from the ladybug button on the **Income** tab. The **Expense** tab's button fires a handled
exception and a custom event in one tap, as `fab_test_exception` did.

Three options needed translating rather than transcribing:

- **ANR → main-thread hang.** iOS has no ANR watchdog. Android blocked with `while (true) {}` and never
  recovered, destroying the session that was supposed to report the stall; these block for a bounded ten
  seconds.
- **Crashes** are real Swift traps — an out-of-bounds subscript and a failed forced cast, matching Android's
  `ArrayIndexOutOfBoundsException` and `ClassCastException` — rather than `NewRelic.crashNow()`.
- **Slow network** issues an actual slow request. The Android version only posted a delayed `Runnable`, so
  the agent never saw a slow transaction at all.

## Per-screen traffic

Every screen sends its own fixed HTTP traffic each time it appears (`Network/ScreenTraffic.swift`), for
checking how the agent attributes `MobileRequest` / `MobileRequestError` events to views (`currentView`,
`currentViewInstanceId`) — what the HTTP Requests "By view" UI is built on (NR-663461, NR-600323). Each
screen's plan mixes methods, statuses (2xx, redirects, 4xx, 5xx), response times, request and response sizes,
URLSession styles (completion, async/await, delegate, upload, download, Combine), and parallel and sequential
calls. Between them the screens also cover a timeout, a refused connection and a cancelled task.

The requests go to real public APIs — jsonplaceholder.typicode.com, dummyjson.com, httpbin.org and
postman-echo.com — plus the local ledger, so domain breakdowns have several rows. Each carries an
`X-ExpensesTracker-Screen` header naming the screen that sent it, which the agent records as an attribute.
Comparing it with `currentView` shows where attribution went wrong:

```sql
SELECT count(*) FROM MobileRequest, MobileRequestError WHERE `X-ExpensesTracker-Screen` IS NOT NULL
  FACET `X-ExpensesTracker-Screen`, currentView SINCE 1 hour ago
```

Two cases are built in to disagree:

- **App Launch:** two requests sent from `didFinishLaunching` before any view exists. The local one usually
  finishes with no `currentView`, the remote one on the Splash.
- **Splash:** a request with a 3 s server delay that finishes after the Splash has moved on to Login. The
  agent stamps `currentView` when a request completes, so it is credited to `LoginViewController`.

UIKit screens appear in `currentView` under their view controller class (`DashboardViewController`), since
automatic view tracking names them. Home's own requests land on whichever tab is showing, and the test menu's
on the Income tab under it. In capture mode the collector stub prints `screen=` and `currentView=` on each
request event.

## Network Requests

**Side menu ▸ Network Requests** runs a catalog of HTTP request variations (`Network/NetworkScenario.swift`),
each of which should surface as a `MobileRequest` or `MobileRequestError` event. This screen has no Android
counterpart. Tap a row to run one scenario, a section's **Run** to run a category, or **Run ▸ Run Local
Scenarios / Run All Scenarios** for everything, one at a time. Each row shows its expected and observed results.

| Category | Covers |
|---|---|
| URLSession APIs | data, upload (data / file / streamed) and download tasks, each with a completion handler, a delegate and async/await; `bytes(for:)`; shared, default and ephemeral sessions; Combine `dataTaskPublisher`; `NSURLConnection`; a `WKWebView` load |
| HTTP Methods | GET, HEAD, POST (JSON, form, multipart, empty), PUT, PATCH, DELETE, OPTIONS, a custom verb |
| Status Codes | 200–206, 304, 400–429, 500–504, a unique-URL 404, error statuses through async and delegate |
| Redirects | 301/302/303/307/308, POST through 303 and 307, a 4-hop chain, a redirect the delegate refuses, a loop |
| Payloads & Content Types | empty to 10 MB responses, a close-delimited body, 1 MB and 5 MB uploads, JSON/text/HTML/XML/PNG/binary |
| Headers, URLs & Tracing | tracked headers, GraphQL (Apollo headers, query, mutation, `errors`), encoded/unicode queries, fragments, credentials in the URL, a 4 KB URL, `setURLRegexRules` obfuscation, agent-injected, app-supplied and foreign `traceparent` |
| Network Failures | connection refused, DNS, timeout, cancel, connection lost mid-body, TLS, ATS, unsupported scheme |
| Manual Reporting API | every `noticeNetworkRequest` / `noticeNetworkFailure` overload, with timers, start/end times, trace context and params |
| Concurrency & Repetition | 20 parallel, a mixed parallel burst, 5 sequential, the same URL ×10, a slow response, the app's own ledger reload |
| External Hosts | real public APIs: jsonplaceholder (CRUD, a 1 MB response), dummyjson (search, server delay, 404), httpbin (redirects, upload and download tasks, 503, a timeout) and postman-echo (GET/POST/async/404/500/delay/gzip/deflate; the Android app's host). Only **Run All** includes these, since they need internet |

Everything except External Hosts is served by `LedgerStubServer` (`Data/LedgerStubServer+NetworkLab.swift`
lists the `/net` routes), so outcomes are deterministic.

Each request carries an `X-ExpensesTracker-Scenario` header, which `NewRelicConfig` adds to the agent's
tracked headers. URL-only APIs can't set a header, so they carry the scenario id in the path instead. Each
scenario also records a `NetworkScenario` custom event with its observed results, and each run records a
`NetworkScenarioRun` event. Together they let the agent's data be checked against what the app saw:

```sql
SELECT requestUrl, requestMethod, statusCode, networkErrorCode, `X-ExpensesTracker-Scenario`
  FROM MobileRequest, MobileRequestError WHERE `X-ExpensesTracker-Scenario` IS NOT NULL SINCE 1 hour ago LIMIT MAX
SELECT scenario, expected, matched, status_code, error_code FROM NetworkScenario SINCE 1 hour ago LIMIT MAX
```

`NewRelicConfig` turns on `NRFeatureFlag_SwiftAsyncURLSessionSupport`, which is off by default. Without it these
produce no network events (checked in capture mode): every async/await API (`data`, `bytes`, `upload`,
`download`), including `LedgerStore`'s own requests, and `downloadTask(with:completionHandler:)` in both its
URL and URLRequest forms. Only the delegate-based download task is recorded without the flag.

Launching with `-ETNetworkScenarios local` (or `all`, or a category slug such as `failure`) opens the screen and
starts that run without UI automation. Use it when testing locally with tools like Pepper, whose in-process
network interceptor changes what the agent sees and stalls the main thread on large responses. In capture mode
the collector stub prints each `MobileRequest*` event with its `scenario=` header:

```sh
SIMCTL_CHILD_NR_MODE=capture xcrun simctl launch --console-pty booted com.newrelic.ExpensesTracker -ETNetworkScenarios local
```

`LambdaTest/tests-expensestracker/09-network-requests.test.js` runs a category, a single row, and then Run All.
`10-screen-traffic.test.js` visits every screen once in a fixed order and waits on each for its traffic.

## Fixed rather than ported

Bugs in the original that would have become misleading data here. Each is commented at its site:

- The dashboard computed its balance by parsing the two total **labels** it had just formatted, commas and
  all (`dashboardFragment.updateBalance`). It reads the numbers.
- The add/update dialogs called `Integer.parseInt` before validating the other fields, so a non-numeric
  amount crashed instead of failing validation.
- Tapping a row stashed the record in five mutable fields on the fragment before opening the dialog, so a
  second tap could update the wrong record. The record is passed directly.
- The drawer built a **new** fragment per selection while the bottom bar reused the originals, so the two
  paths gave you different instances of the same tab. Both select the same tab.
- "Back to login" and password-reset success called `startActivity(MainActivity)`, stacking a second login
  screen rather than returning to the first.
- The expanding FAB gated its children on `isClickable` alone, leaving them tappable after the close
  animation. It is a `UIMenu`.
- The Compose "Total Expenses" card displayed a hardcoded `$343.54` that stopped being true on the sixth
  entry. It is computed.
