#!/usr/bin/env bash
# Tests of the Android market: the JVM unit tests, then the same client against a
# throwaway `relhub serve` (temp data dir, kernel-chosen loopback port, one real
# published APK). Touches nothing outside its temp directory.
#
#   android/test.sh              both parts
#   android/test.sh --no-live    unit tests only
#
# The APK under test is a random blob: the market never looks inside the package
# on this path, it checks size and SHA-256 (the signature of an APK is checked on
# a device, see ApkVerifier).
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
tmp="$(mktemp -d)"
server_pid=""
cleanup() {
  [ -n "$server_pid" ] && kill "$server_pid" 2>/dev/null && wait "$server_pid" 2>/dev/null || true
  rm -rf "$tmp"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; [ -f "$tmp/server.log" ] && tail -n 20 "$tmp/server.log" >&2; exit 1; }
ok() { echo "ok   $*"; }
live=1
[ "${1:-}" = "--no-live" ] && live=0

cd "$here"
./gradlew testDebugUnitTest --console=plain -q || fail "the JVM unit tests failed"
ok "JVM unit tests"

[ "$live" = 1 ] || exit 0

need() { command -v "$1" >/dev/null || fail "$1 is required"; }
need curl; need jq

if [ -n "${RELHUB_BIN:-}" ]; then cp "$RELHUB_BIN" "$tmp/relhub"; else (cd "$root" && zig build -Doptimize=ReleaseSafe && cp zig-out/bin/relhub "$tmp/relhub") || fail "cannot build relhub"; fi
export RELHUB_DATA="$tmp/data"
"$tmp/relhub" serve -addr 127.0.0.1:0 -prefix /release >"$tmp/server.log" 2>&1 &
server_pid=$!
port=""
for _ in $(seq 1 100); do
  port="$(sed -n 's/.*msg=listening addr=127.0.0.1:\([0-9]*\).*/\1/p' "$tmp/server.log" | head -n1)"
  [ -n "$port" ] && break
  kill -0 "$server_pid" 2>/dev/null || fail "the server exited during start-up"
  sleep 0.1
done
[ -n "$port" ] || fail "the server did not report its port"
base="http://127.0.0.1:$port/release"
export RELHUB_URL="$base"

# an app, a package and one release — the same calls a CI job makes
"$tmp/relhub" app create -id market-live -name "Market Live" >/dev/null || fail "app create"
head -c 200000 /dev/urandom >"$tmp/market.apk"
sha_before="$(sha256sum "$tmp/market.apk" | cut -d' ' -f1)"
"$tmp/relhub" publish -app market-live -platform android -file "$tmp/market.apk" -version 1.0.0 -code 10000 \
  -notes "live test release" >/dev/null || fail "publish"
ok "published market-live 1.0.0 (10000)"

key="$(curl -fsS "$base/v1/info" | jq -r '.keys[] | select(.active) | .publicKey')"
[ -n "$key" ] || fail "no active key in /v1/info"
sha_after="$(curl -fsS "$base/v1/apps/market-live/android/releases/10000/download" | sha256sum | cut -d' ' -f1)"
[ "$sha_before" = "$sha_after" ] || fail "the server serves different bytes than were published"
ok "the download matches the published bytes"

RELHUB_TEST_URL="$base" RELHUB_TEST_KEY="$key" RELHUB_TEST_APP=market-live RELHUB_TEST_CODE=10000 \
  ./gradlew testDebugUnitTest --console=plain -q --tests 'dev.relhub.market.core.LiveRelhubTest' \
  || fail "the live tests failed"
ok "live tests against relhub $(curl -fsS "$base/v1/info" | jq -r .name)"

echo "all Android tests passed"
