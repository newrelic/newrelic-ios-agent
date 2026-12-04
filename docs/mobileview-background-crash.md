# MobileViews on background and crash (NR-638111)

What `currentView` / `currentViewInstanceId` / `previousView` / `previousViewInstanceId` say on an
event recorded while the app is in the background, and on a `MobileCrash` for a crash that happened
there.

## Rule

Backgrounding **ends the visit** and **keeps the view current**.

| | On background |
| --- | --- |
| Open visits | Closed. Each sends its one `MobileView`, and `timeVisibleMs` stops at the background. |
| `currentView`, `currentViewInstanceId` | The screen the user left the app on, and the id of the visit that just closed, which joins to its `MobileView` event. |
| `previousView`, `previousViewInstanceId` | Unchanged. |
| Crash-decoration file (`NRMALastKnownView.plist`) | Unchanged, so a crash in the background reports the same view. |
| `markViewTiming:` | Rejected: no visit is open. `recordViewTiming:` is recorded unattributed. |
| Foreground | Automatic producers open a new visit (new `viewInstanceId`, no `loadTimeMs`, same referrer). A manual view opens nothing; it stays current until the next `setCurrentView:`, which names it as `previousView` and does not report it again. |

The visit is closed whatever order the producers close their views in. On iOS each SwiftUI
`.NRMobileView` hears `didEnterBackground` on its own subscription, so the order is not the agent's.

## Findings

Measured on `mobile-views-2` before the change: the one-screen row by the unit cases, the others by
the live run, where the `MobileCrash` column is the uploaded `sessionAttributes`. The unit cases agree
with every live row.

| Scenario | Foreground (correct) | Request in background | `MobileCrash` after a crash in background |
| --- | --- | --- | --- |
| UIKit, one screen (List → Detail) | Detail / List | Detail / List | Detail / List |
| UIKit, `.pageSheet` over Modals | Sheet / Modals | **Modals / Sheet** | **Modals / Sheet**, while the same payload's `lastInteraction` is `Display …PresentedModalViewController` |
| Manual, Cart → Checkout | Checkout / Cart | **— / Checkout** | **— / Checkout** |

Cells are `currentView / previousView`; `—` is absent. Causes:

- **Sheet inversion.** The UIKit background flush closed visits with `NRMAViewDepartureUnknown`,
  which unwinds the visible stack: closing the sheet made the presenter current with the sheet as its
  referrer. A sheet or popover leaves its presenter's visit open, so this hit every presented
  non-full-screen screen. The SwiftUI bridge also closed with `Unknown`, so a SwiftUI sheet inverted
  whenever the sheet heard the notification before its presenter.
- **Manual clear.** `flushCurrentManualViewOnBackground` moved the manual view into `previousView`
  and cleared `currentView`. The next `setCurrentView:` after a round trip through the background
  then got **no** `previousView`, and neither did an automatic screen appearing next.
- **Timing marks** in the background attached to the automatic visit that had already closed,
  measuring from its appear time across the time spent in the background.

Requests made in the background are recorded only with `NRFeatureFlag_BackgroundReporting` enabled
**before** `NewRelic.start`. Without it the agent shuts down on background and the request produces
no event at all, decorated or not.

## Change

- `NRMAViewDepartureBackground`: removes the view from the visible stack and marks its visit closed;
  current and previous view are untouched and nothing resurfaces. The UIKit flush and the SwiftUI
  background bridge both pass it.
- `NRMAViewContext` tracks whether the current view's visit is open separately from which view is
  current. A closed visit is not reported again by `setCurrentView:`, an automatic transition or a
  second flush, and `snapshotForTiming` reports no current view for it.
- `flushCurrentManualViewOnBackground` reports the visit and keeps the view current.

## IDD changes

- §5.3.6, after "the app backgrounds": *Backgrounding ends the visit but not the view: until the next
  transition, events and a crash carry the view the user left the app on, under the instance id of the
  visit that closed.*
- §8: *A crash in the background is decorated with the view the user left the app on. Agents must not
  clear or shift the persisted view on background.*
- Capability 9 says a pending manual load start is cleared on background and on session start.
  Neither is implemented on iOS: only the next `setCurrentView:` consumes it, and the 10-minute cap is
  the only bound. Either implement it or drop it from the IDD.

## Experiment

Both halves exercise the entry points the agent uses: the background and foreground handlers, the
crash-decoration file the next launch reads, and `mergeReferrerAttributesInto:`, which every
decorated event goes through.

### Unit: `NRMAViewContextBackgroundCrashTests`

Real `UIViewController`s in a window through the tracker's swizzles, the manual API, and the
SwiftUI close order both ways. Before the change, 8 of its first 12 cases failed with the values in
the table above; after it, all 14 pass.

```sh
xcodebuild test -workspace Agent.xcworkspace -scheme Agent-iOS \
  -destination 'platform=iOS Simulator,id=<udid>' \
  -only-testing:Agent_Tests/NRMAViewContextBackgroundCrashTests -collect-test-diagnostics never
```

UIKit sends `viewDidAppear:` itself when a controller's view joins a visible window, so the cases
only add and remove views. The class installs the tracker's swizzles for its own run and restores
UIKit's afterwards; left installed, they open visits in later suites (`NRMAWebViewPresenceTests`
fails).

### Live: `scripts/mobileview_background_crash_experiment.sh`

```sh
scripts/mobileview_background_crash_experiment.sh <ios-sim-udid> [out-dir] [pageSheet manual]
```

It builds NRTestApp, points `NRAPI-Info.plist` at a fake collector on `localhost:8080` (restored on
exit), and for each scenario:

1. Launches with `-MobileViewBackgroundScenario <scenario> -MobileViewBackgroundReporting`. NRTestApp
   (`AppDelegate+UITest.swift`) pushes the screens itself, and from the background requests
   `https://api.nasa.gov/planetary/bg-probe`, which fails and is recorded as `MobileRequestError`.
2. Backgrounds the app by launching Settings, then foregrounds it and prints that error's view
   attributes from the next harvest.
3. Relaunches the scenario, prints the crash-decoration file, backgrounds the app and prints it again.
4. Sends `SIGSEGV` while the app is backgrounded, relaunches it, and prints the view attributes of
   the `MobileCrash` uploaded to the collector.

Every printed `currentView` should be the sheet or `Checkout`.

Nothing in the run may use Pepper: its signal handler replaces PLCrashReporter's, and the crash
never reaches the collector.
