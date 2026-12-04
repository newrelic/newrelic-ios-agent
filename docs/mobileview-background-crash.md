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

A crash in the foreground was decorated correctly before the change, by the unit cases and by seven
live crash-and-relaunch rounds (first screen, a sheet, manual, and a launch processing the previous
crash):

| Case | `MobileCrash` carries |
| --- | --- |
| Pushed screen, sheet up, after a sheet dismiss or a pop, manual, automatic after manual | The screen on top, and the one before it |
| Back in the foreground after a background (UIKit) | The reopened visit, under its new id |
| Back in the foreground after a background (manual) | **— / Checkout** until the next `setCurrentView:`, the manual clear above |
| The screen being pushed dies before `viewDidAppear:` | The screen before it: a view is current from its appearance |
| Within the main-queue turn of a sheet dismiss | The sheet: the presenter resurfaces on the next turn |

Three properties held for every crash:

- The crashed visit had no `MobileView` event: none can be sent at crash time, and the next launch
  only merged the file into the crash. Its `currentViewInstanceId` joined nothing, and neither did a
  presenter's still-open visit under a sheet. Its `previousViewInstanceId` did join: that visit was
  reported when it ended. The change below sends it.
- The next launch reads and clears the file on a global queue, while the tracker is already
  swizzled on the main thread. If the first screen of that launch appears first, the crash is
  decorated with that screen, or the clear deletes that screen's write and a crash on it carries no
  view. On the simulator the read came 38–41 ms after the tracker started and the first write at
  179–199 ms (five launches). An app that starts the agent closer to its first screen has less.
- A screen already visible when the agent starts is current only from the next transition.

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

### The crashed visit's `MobileView`

A visit still open at a crash is sent with the crash, on next launch, as part of the crashed
session.

- When a visit opens, its producer hands `NRMAViewContext` the event the visit would send if it ended
  then, without `timeVisibleMs`, and its appear time (`-noteOpenVisit:appearTime:eventAttributes:`):
  the UIKit and automatic SwiftUI producer on appear and on foreground reopen, the `.NRMobileView`
  modifier the same, the manual producer in `setCurrentView:`. The event comes from the same
  `MobileViewRecord` a closing visit sends, through `NRMAMobileViewFields.eventAttributes()`.
- The crash-decoration file holds every open visit under `openVisits`, beside the referrer keys:
  each top-level visit on the visible stack, so a sheet and its presenter, and the open manual visit.
  It is rewritten whenever a visit opens or closes, so a visit that sent its event, at disappearance,
  at background or at the next `setCurrentView:`, is not in it. Values a plist cannot hold are
  dropped from the event, not the file.
- On next launch `NRMACrashDataWriter`, once the crash's `sessionId` has matched the session
  attributes, decorates the crash with the referrer and appends one `MobileView` per open visit to
  the crash's `analyticsEvents` (`+crashedVisitEventsEndingAt:sessionStartMs:excludingEventsIn:`).
  Each ends at the crash: `timestamp` is the crash time, `timeVisibleMs` runs from its appear time,
  and `timeSinceLoad` is from the session start. A visit already among those events is skipped, and
  nothing is sent with both Mobile Views flags off.

Limits:

- The crash time is whole seconds, rounded up, so `timeVisibleMs` runs up to 1 s long.
- Composition and custom attributes are those at appear: a web view added later in the visit, or a
  change to `nrMobileViewAttributes`, is not reflected.
- An embedded child's visit is never on the visible stack, so it is not sent.
- A visit open at a kill (jetsam, force quit) is still not sent: there is no crash to carry it and no
  end time.

#### With the event persistence change (#959)

#959 resolves the crashed session's attributes from its persisted manifest and claims its persisted
events, both in `NRMACrashDataWriter`, keyed by the crash's `sessionId`. Both Mobile Views crash hooks
live there for that reason. Merged together, they go after the claim:

- the referrer decoration onto the manifest's attributes, next to `hasReplay`, because #959 replaces
  the attributes the manager passes in;
- the crashed visits appended to the claimed events, deduplicated against them.

The crashed session's events then reach NRDB however #959 delivers the crash's events. With #959's
per-session manifest a kill could be covered too: the next launch could end the visits left in the
file at the session's `lastUpdateMs` and deliver them through its reattribution. That needs an end
time the IDD agrees to.

## IDD changes

- §5.3.6, after "the app backgrounds": *Backgrounding ends the visit but not the view: until the next
  transition, events and a crash carry the view the user left the app on, under the instance id of the
  visit that closed.*
- §8: *A crash in the background is decorated with the view the user left the app on. Agents must not
  clear or shift the persisted view on background.*
- §5.3.6, replacing "A visit still open at a crash or kill isn't sent": *A visit still open at a crash
  is sent on next launch with the crash, in the crashed session: it ends at the crash time, which
  sets its `timestamp` and `timeVisibleMs`. A visit open at a kill isn't sent.*
- §8, appended: *The visits open at the crash are persisted with the referrer, so the crash's
  `currentViewInstanceId` joins a `MobileView`.*
- Capability 9 says a pending manual load start is cleared on background and on session start.
  Neither is implemented on iOS: only the next `setCurrentView:` consumes it, and the 10-minute cap is
  the only bound. Either implement it or drop it from the IDD.

## Experiment

Both halves exercise the entry points the agent uses: the background and foreground handlers, the
crash-decoration file the next launch reads, and `mergeReferrerAttributesInto:`, which every
decorated event goes through.

### Unit: `NRMAViewContextBackgroundCrashTests`

Real `UIViewController`s in a window through the tracker's swizzles, the manual API, and the
SwiftUI close order both ways, the foreground crash cases, and the crashed visit's event. Before the
background change, 9 of the 22 cases that compile there failed with the values in the tables above;
with both changes, all 35 pass.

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
5. Relaunches the scenario and crashes it in the foreground. It prints the same attributes, and every
   `MobileView` in that crash's `analyticsEvents`, marking the one whose `viewInstanceId` is the
   crash's `currentViewInstanceId`.

Every printed `currentView` should be the sheet or `Checkout`. In step 5 the crashed visit has its
`MobileView`, and so does every other visit still open: for pageSheet the presenter, and the home
screen beneath the manual views. No `viewInstanceId` should appear twice. A crash in the background
carries no `MobileView`, since the background harvest already sent those visits.

Nothing in the run may use Pepper: its signal handler replaces PLCrashReporter's, and the crash
never reaches the collector.
