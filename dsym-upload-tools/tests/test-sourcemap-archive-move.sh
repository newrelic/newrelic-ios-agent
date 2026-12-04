#!/bin/sh

# 2026 New Relic
# End-to-end test for upload-react-native-sourcemap in an archive build (NR-656706).
#
# The test lays out an archive's build products, with the .app in BUILT_PRODUCTS_DIR symlinked to the
# installed .app, and runs the real scripts against a local capture server:
#
#   fallback upload-react-native-sourcemap.swift with the .app in place and NEWRELIC_SOURCEMAP_APP_VERSION
#            empty, as the wrapper exports it when it can't read Info.plist.
#   archive  the wrapper, run as the build phase runs it. As soon as it returns, the test moves the
#            installed .app into an .xcarchive, as `xcodebuild archive` does.
#
# Each case asserts the source map is uploaded with the version from Info.plist.
#
# Usage: tests/test-sourcemap-archive-move.sh [path/to/upload-react-native-sourcemap]

set -eu

TESTS_DIR=$( cd "$( dirname "$0" )" && pwd )
WRAPPER=${1:-"$TESTS_DIR/../upload-react-native-sourcemap"}
SWIFT_SCRIPT="$( cd "$( dirname "$WRAPPER" )" && pwd )/upload-react-native-sourcemap.swift"
WORK=$( mktemp -d -t sourcemap-archive-test )
SERVER_PID=""
CASE=""

cleanup() {
    if [ -n "$SERVER_PID" ]; then
        kill "$SERVER_PID" 2>/dev/null || true
        wait "$SERVER_PID" 2>/dev/null || true
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

fail() {
    echo "FAIL ($CASE): $1"
    echo "---- upload_sourcemap_results.log ----"
    cat "$WORK/upload_sourcemap_results.log" 2>/dev/null || true
    exit 1
}

# 1. Archive-shaped build products.
INTERMEDIATES="$WORK/ArchiveIntermediates/App"
INSTALLED_APP="$INTERMEDIATES/InstallationBuildProductsLocation/Applications/App.app"
BUILT_PRODUCTS_DIR="$INTERMEDIATES/BuildProductsPath/Release-iphoneos"
DERIVED_FILE_DIR="$INTERMEDIATES/IntermediateBuildFilesPath/App.build/Release-iphoneos/App.build/DerivedSources"
mkdir -p "$INSTALLED_APP" "$BUILT_PRODUCTS_DIR" "$DERIVED_FILE_DIR" "$WORK/App.xcarchive/Products/Applications" "$WORK/uploads"
ln -s ../../InstallationBuildProductsLocation/Applications/App.app "$BUILT_PRODUCTS_DIR/App.app"
cat > "$INSTALLED_APP/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleShortVersionString</key>
    <string>4.5.6</string>
    <key>CFBundleVersion</key>
    <string>78</string>
</dict>
</plist>
EOF
printf '%s' '{"version":3,"sources":["index.js"],"names":[],"mappings":"AAAA"}' > "$DERIVED_FILE_DIR/main.jsbundle.map"

# 2. Capture server: saves each multipart field of the POST as uploads/<field name>, replies 201.
cat > "$WORK/server.py" <<'EOF'
import email.parser, email.policy, http.server, os, sys

uploads = sys.argv[1]

class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        header = f"Content-Type: {self.headers['Content-Type']}\r\n\r\n".encode()
        message = email.parser.BytesParser(policy=email.policy.HTTP).parsebytes(header + body)
        for part in message.iter_parts():
            name = part.get_param("name", header="content-disposition")
            with open(os.path.join(uploads, name), "wb") as f:
                f.write(part.get_payload(decode=True))
        self.send_response(201)
        self.end_headers()

    def log_message(self, *args):
        pass

server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
with open(os.path.join(uploads, "..", "port"), "w") as f:
    f.write(str(server.server_port))
server.serve_forever()
EOF
/usr/bin/python3 -I "$WORK/server.py" "$WORK/uploads" &
SERVER_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$WORK/port" ] && break; sleep 0.5; done
[ -s "$WORK/port" ] || fail "capture server did not start"

export CONFIGURATION="Release"
export EFFECTIVE_PLATFORM_NAME="-iphoneos"
export BUILT_PRODUCTS_DIR
export INFOPLIST_PATH="App.app/Info.plist"
export DERIVED_FILE_DIR
export SOURCEMAP_UPLOAD_URL="http://127.0.0.1:$( cat "$WORK/port" )"

assert_uploaded() {
    [ -f "$WORK/uploads/sourcemap" ] || fail "no source map was uploaded"
    [ "$( cat "$WORK/uploads/appVersion" )" = "4.5.6" ] || fail "appVersion is '$( cat "$WORK/uploads/appVersion" )', expected '4.5.6'"
    [ "$( cat "$WORK/uploads/jsBundleId" )" = "4.5.6" ] || fail "jsBundleId is '$( cat "$WORK/uploads/jsBundleId" )', expected '4.5.6'"
    cmp -s "$WORK/uploads/sourcemap" "$DERIVED_FILE_DIR/main.jsbundle.map" || fail "uploaded source map does not match main.jsbundle.map"
    echo "PASS ($CASE)"
    rm -f "$WORK/uploads/"*
}

# 3. fallback
CASE=fallback
( cd "$WORK" && NEWRELIC_SOURCEMAP_APP_VERSION="" /usr/bin/xcrun --sdk macosx swift "$SWIFT_SCRIPT" "TESTAPIKEY" "TESTAPPTOKEN" \
      > "$WORK/upload_sourcemap_results.log" 2>&1 ) || fail "script exited with an error"
assert_uploaded

# 4. archive
CASE=archive
echo "Running $WRAPPER"
( cd "$WORK" && /bin/sh "$WRAPPER" "TESTAPIKEY" "TESTAPPTOKEN" > "$WORK/wrapper.log" 2>&1 ) \
    || fail "wrapper exited with an error"
mv "$INSTALLED_APP" "$WORK/App.xcarchive/Products/Applications/App.app"

for _ in $( seq 1 120 ); do
    pgrep -f "$SWIFT_SCRIPT" > /dev/null || break
    sleep 0.5
done
pgrep -f "$SWIFT_SCRIPT" > /dev/null && fail "upload script still running after 60s"
assert_uploaded
