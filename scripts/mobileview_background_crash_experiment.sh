#!/bin/zsh
# NR-638111: what currentView / previousView a request made in the background, and a crash that
# happens in the background, are decorated with. Runs NRTestApp end to end against a fake collector
# and prints, per scenario:
#
#   A. background request -- the MobileRequestError recorded for a GET the app makes from the
#      background (BackgroundReporting on; without it the agent records nothing in the background)
#   B. background crash   -- the crash-decoration file in the foreground and after backgrounding, then
#      the currentView / previousView of the MobileCrash uploaded on next launch, after a SIGSEGV
#      delivered while the app is backgrounded
#   C. foreground crash   -- the same for a SIGSEGV in the foreground, and the MobileView events in
#      that crash's analyticsEvents, * marking the one whose viewInstanceId is currentViewInstanceId
#
# Scenarios (driven headlessly by NRTestApp's -MobileViewBackgroundScenario, see AppDelegate+UITest.swift):
#   pageSheet  a pushed screen with a .pageSheet presented over it: two screens open at once
#   manual     setCurrentView("Cart"), then setCurrentView("Checkout")
#
# Correct output: every A, B and C line names the screen the user left the app on as currentView
# (the sheet / Checkout) and the screen before it as previousView. In C the crashed visit has its
# MobileView (pageSheet: the presenter's too), and no viewInstanceId appears twice.
#
# No Pepper anywhere: its signal handler replaces PLCrashReporter's, and the crash never reaches the
# collector. NRAPI-Info.plist is pointed at localhost:8080 for the run and restored on exit.
#
# usage: scripts/mobileview_background_crash_experiment.sh <ios-sim-udid> [out-dir] [scenario...]
set -u
U=${1:?usage: $0 <ios-sim-udid> [out-dir] [pageSheet manual]}
OUT=${2:-/tmp/mobileview-background-crash}
shift $(( $# >= 2 ? 2 : 1 ))
SCENARIOS=("$@"); (( ${#SCENARIOS} )) || SCENARIOS=(pageSheet manual)

REPO=${0:A:h:h}
PLIST="$REPO/Test Harness/NRTestApp/NRAPI-Info.plist"
B=com.newrelic.NRApp.bitcode
DD=$OUT/DerivedData

rm -rf $OUT/events.json $OUT/crash-*.json(N); mkdir -p $OUT
cp "$PLIST" $OUT/NRAPI-Info.plist.backup
COLLECTOR_PID=""
cleanup() { cp $OUT/NRAPI-Info.plist.backup "$PLIST"; [[ -n $COLLECTOR_PID ]] && kill $COLLECTOR_PID 2>/dev/null; }
trap cleanup EXIT INT TERM
/usr/libexec/PlistBuddy -c "Set :collectorAddress localhost:8080" -c "Set :crashCollectorAddress localhost:8080" "$PLIST"

print "== building NRTestApp (log: $OUT/build.log)"
xcodebuild build -workspace "$REPO/Agent.xcworkspace" -scheme NRTestApp \
    -destination "platform=iOS Simulator,id=$U" -derivedDataPath $DD > $OUT/build.log 2>&1 \
    || { print "build failed, see $OUT/build.log"; exit 1; }
xcrun simctl boot $U 2>/dev/null
xcrun simctl install $U $DD/Build/Products/Debug-iphonesimulator/NRTestApp.app

python3 -I "$REPO/scripts/mobileview_background_crash_collector.py" $OUT > $OUT/collector.log 2>&1 &
COLLECTOR_PID=$!
sleep 2

F="$(xcrun simctl get_app_container $U $B data)/Documents/NRMALastKnownView.plist"
say()  { print -- "== $SCEN: $*"; }
dump() { say "$1"; [[ -f $F ]] && plutil -convert json -r -o - "$F" || print "(no file)"; print; }
bg()   { xcrun simctl launch $U com.apple.Preferences >/dev/null; }
start(){ xcrun simctl terminate $U $B 2>/dev/null; sleep 1
         xcrun simctl launch $U $B -MobileViewBackgroundScenario $SCEN "$@" >/dev/null; sleep 8; }
relaunch(){ for t in {1..10}; do
              xcrun simctl launch $U $B >/dev/null 2>&1 && pgrep -f "NRTestApp.app/NRTestApp" >/dev/null && return
              sleep 2; done; }
ncrash(){ find $OUT -maxdepth 1 -name "crash-*.json" | wc -l; }
# SIGSEGV to the running app, then relaunch until the next launch has uploaded the crash.
crash_and_relaunch(){
  local P=$(pgrep -f "NRTestApp.app/NRTestApp" | head -1) before=$(ncrash)
  say "$1. SIGSEGV to $P"; kill -SEGV $P
  # Relaunching before the crashed process is gone can land on the dying instance.
  for i in {1..30}; do kill -0 $P 2>/dev/null || break; sleep 1; done; sleep 2
  # The report is processed and uploaded at launch; a second launch retries a missed one.
  for attempt in 1 2; do
    relaunch
    for i in {1..90}; do (( $(ncrash) > before )) && return 0; sleep 1; done
    xcrun simctl terminate $U $B 2>/dev/null; sleep 2
  done
  say "$1. no MobileCrash uploaded"; return 1
}
report(){
  C=$(ls -t $OUT/crash-*.json | head -1)
  say "$1. MobileCrash uploaded on next launch ($C)"
  python3 -I -c '
import json,sys
c=json.load(open(sys.argv[1])); sa=c["sessionAttributes"]; cur=sa.get("currentViewInstanceId")
for k in ("currentView","currentViewInstanceId","previousView","previousViewInstanceId","lastInteraction"):
    print(f"   {k:24} = {sa.get(k,"<absent>")}")
mv=[e for e in c.get("analyticsEvents") or [] if e.get("eventType")=="MobileView"]
for e in mv:
    name, vid, tv = e.get("viewName"), e.get("viewInstanceId"), e.get("timeVisibleMs")
    mark = "*" if vid == cur else " "
    print(f"   {mark} MobileView {name} id={vid} timeVisibleMs={tv}")
ids=[e.get("viewInstanceId") for e in mv]
print(f"   crashed visit has its MobileView: {cur in ids}; repeated viewInstanceIds: {len(ids)-len(set(ids))}")' "$C"
}
show() { python3 -I -c '
import json,sys
o=json.loads(sys.argv[1])
for k in ("currentView","currentViewInstanceId","previousView","previousViewInstanceId"):
    print(f"   {k:24} = {o.get(k,"<absent>")}")' "$1"; }
probes(){ python3 -I -c '
import json,sys
try: ev=json.load(open(sys.argv[1]))
except Exception: ev=[]
ev=[e for e in ev if "bg-probe" in str(e.get("requestUrl",""))]
print(len(ev) if sys.argv[2]=="n" else (json.dumps(ev[-1]) if ev else ""))' $OUT/events.json $1; }

for SCEN in $SCENARIOS; do
  # ---- A. request made in the background ----
  n0=$(probes n)
  start -MobileViewBackgroundReporting
  bg; sleep 6
  relaunch
  REQ=""
  for i in {1..90}; do (( $(probes n) > n0 )) && { REQ=$(probes last); break; }; sleep 2; done
  say "A. request made in the background"
  [[ -n $REQ ]] && show "$REQ" || print "   (not harvested)"

  # ---- B. crash in the background ----
  start
  dump "B1. foreground: crash-decoration file"
  bg; sleep 4
  dump "B2. backgrounded: crash-decoration file"
  crash_and_relaunch "B3" && report "B4"

  # ---- C. crash in the foreground ----
  start
  crash_and_relaunch "C1" && report "C2"
done
xcrun simctl terminate $U $B 2>/dev/null
