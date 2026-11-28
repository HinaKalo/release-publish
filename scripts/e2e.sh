#!/usr/bin/env bash
# End-to-end test of the real binary: temp data dir, random loopback port, curl
# as the client. Touches nothing outside its temp directory and never uses a
# port other than the one the kernel hands out.
#
#   scripts/e2e.sh
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
server_pid=""
cleanup() {
  [ -n "$server_pid" ] && kill "$server_pid" 2>/dev/null && wait "$server_pid" 2>/dev/null || true
  rm -rf "$tmp"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; [ -f "$tmp/server.log" ] && tail -n 20 "$tmp/server.log" >&2; exit 1; }
ok() { echo "ok   $*"; }
need() { command -v "$1" >/dev/null || fail "$1 is required"; }
need curl; need jq; need cmp; need sha256sum

relhub="${RELHUB_BIN:-}"
if [ -z "$relhub" ]; then
  (cd "$root" && zig build -Doptimize=ReleaseSafe) || fail "zig build"
  relhub="$root/zig-out/bin/relhub"
  [ -x "$relhub.exe" ] && relhub="$relhub.exe"
fi
export RELHUB_DATA="$tmp/data"

start_server() {
  : > "$tmp/server.log"
  "$relhub" serve -addr 127.0.0.1:0 -prefix /release -keep 5 >"$tmp/server.log" 2>&1 &
  server_pid=$!
  for _ in $(seq 1 100); do
    port="$(sed -n 's/.*msg=listening addr=127.0.0.1:\([0-9]*\).*/\1/p' "$tmp/server.log" | head -n1)"
    [ -n "$port" ] && break
    kill -0 "$server_pid" 2>/dev/null || fail "server exited during start-up"
    sleep 0.1
  done
  [ -n "${port:-}" ] || fail "server did not report its port"
  export RELHUB_URL="http://127.0.0.1:$port/release"
  base="$RELHUB_URL"
}

stop_server() {
  kill "$server_pid" && wait "$server_pid" 2>/dev/null || true
  server_pid=""
}

start_server
[ "$(curl -s -o /dev/null -w '%{http_code}' "$base/healthz")" = 200 ] || fail "healthz"
ok "server up on $base"

# The whole service answers behind the prefix, and nothing leaks outside it.
curl -fsS "$base/v1/info" | jq -e '.apiVersion == 1 and (.keys | length) == 1' >/dev/null || fail "info"
pub="$(curl -fsS "$base/v1/info" | jq -r '.keys[0].publicKey')"
ok "info lists one signing key"

# --- publish with the CLI ---
mkdir -p "$tmp/build"
head -c 300000 /dev/urandom > "$tmp/build/app-1.apk"
head -c 310000 /dev/urandom > "$tmp/build/app-2.apk"
head -c 200000 /dev/urandom > "$tmp/build/app-win.zip"
"$relhub" app create -id demo -name "Demo App" -desc "end-to-end test" >/dev/null
"$relhub" publish -app demo -platform android -file "$tmp/build/app-1.apk" -version 1.0.0 -code 1 -notes "first" >/dev/null
"$relhub" publish -app demo -platform win-x64 -file "$tmp/build/app-win.zip" -version 1.6.1 >/dev/null
ok "published android 1.0.0 and win-x64 1.6.1 (code derived: 10601)"

# --- check, as an app would ---
res="$(curl -fsS "$base/v1/apps/demo/check?platform=android&versionCode=0")"
echo "$res" | jq -e '.updateAvailable == true and .mandatory == false and .manifest.versionCode == 1' >/dev/null || fail "check from 0: $res"
res="$(curl -fsS "$base/v1/apps/demo/check?platform=android&versionCode=1")"
echo "$res" | jq -e '.updateAvailable == false' >/dev/null || fail "check from 1: $res"
[ "$(curl -s -o /dev/null -w '%{http_code}' "$base/v1/apps/demo/check?platform=ios&versionCode=1")" = 404 ] || fail "unknown platform should be 404"
[ "$(curl -s -o /dev/null -w '%{http_code}' "$base/v1/apps/demo/check?platform=android")" = 400 ] || fail "missing versionCode should be 400"
ok "check: update, up to date, 404, 400"

# --- download, resume, range ---
curl -fsS -o "$tmp/dl.apk" "$base/v1/apps/demo/android/releases/1/download"
cmp "$tmp/dl.apk" "$tmp/build/app-1.apk" || fail "downloaded package differs"
want="$(sha256sum "$tmp/build/app-1.apk" | cut -d' ' -f1)"
[ "$(echo "$res" | jq -r '.manifest.sha256')" = "$want" ] || fail "manifest sha256 differs from the file"
head -c 100000 "$tmp/build/app-1.apk" > "$tmp/resume.apk"
curl -fsS -C - -o "$tmp/resume.apk" "$base/v1/apps/demo/android/releases/1/download"
cmp "$tmp/resume.apk" "$tmp/build/app-1.apk" || fail "resumed download differs"
curl -fsS -o "$tmp/latest.apk" "$base/v1/apps/demo/android/latest/download"
cmp "$tmp/latest.apk" "$tmp/build/app-1.apk" || fail "latest/download differs"
etag="$(curl -fsSI "$base/v1/apps/demo/android/releases/1/download" | tr -d '\r' | awk -F': ' 'tolower($1)=="etag"{print $2}')"
[ "$etag" = "\"$want\"" ] || fail "ETag is $etag"
ok "download, curl -C resume, latest/download, ETag = sha256"

# --- relhub as the client: check exit codes and a verified download ---
set +e
"$relhub" check -app demo -platform android -code 0 -keys "$pub" >/dev/null; c0=$?
"$relhub" check -app demo -platform android -code 1 -keys "$pub" >/dev/null; c1=$?
set -e
[ "$c0" = 10 ] && [ "$c1" = 0 ] || fail "check exit codes: $c0 / $c1"
"$relhub" download -app demo -platform android -keys "$pub" -out "$tmp/cli.apk" >/dev/null
cmp "$tmp/cli.apk" "$tmp/build/app-1.apk" || fail "relhub download differs"
ok "relhub check exit codes (10 update, 0 current) and download with a pinned key"

# --- examples/selfupdate (the reference app flow documented in docs/SDK.md) ---
selfupdate="$tmp/selfupdate"
(cd "$root" && go build -o "$selfupdate" ./examples/selfupdate)
"$selfupdate" -keys "$pub" -app demo -platform android -code 0 -out "$tmp/su.apk" >/dev/null 2>&1 || fail "selfupdate did not download"
cmp "$tmp/su.apk" "$tmp/build/app-1.apk" || fail "selfupdate download differs"
"$selfupdate" -keys "$pub" -app demo -platform android -code 1 -out "$tmp/su-none.apk" 2>&1 | grep -q 'is current' || fail "selfupdate should report current"
[ ! -e "$tmp/su-none.apk" ] || fail "selfupdate downloaded although current"
wrong="$(printf '%s' "$pub" | tr 'A-Za-z' 'B-ZAb-za')"
if bad="$("$selfupdate" -keys "$wrong" -app demo -platform android -code 0 -out "$tmp/su-bad.apk" 2>&1)"; then
  fail "selfupdate accepted a manifest it cannot verify"
fi
echo "$bad" | grep -q 'not from a trusted release key' || fail "wrong key was refused for another reason: $bad"
[ ! -e "$tmp/su-bad.apk" ] || fail "selfupdate left a package behind after a failed verification"
ok "examples/selfupdate: verified download, up to date, wrong pinned key refused"

# --- watch: wakes up when a newer release is published ---
(curl -fsS "$base/v1/apps/demo/watch?platform=android&versionCode=1&wait=30" > "$tmp/watch.json"; date +%s.%N > "$tmp/watch.done") &
watcher=$!
sleep 1
published="$(date +%s.%N)"
"$relhub" publish -app demo -platform android -file "$tmp/build/app-2.apk" -version 1.1.0 -code 2 -notes "second" -force >/dev/null
for _ in $(seq 1 100); do [ -f "$tmp/watch.done" ] && break; sleep 0.1; done
wait "$watcher" || fail "watch request failed"
jq -e '.updateAvailable == true and .mandatory == true and .manifest.versionCode == 2' "$tmp/watch.json" >/dev/null || fail "watch answer: $(cat "$tmp/watch.json")"
took="$(awk -v a="$(cat "$tmp/watch.done")" -v b="$published" 'BEGIN{printf "%.3f", a-b}')"
awk -v t="$took" 'BEGIN{exit !(t < 5)}' || fail "watch took ${took}s to wake"
code="$(curl -s -o /dev/null -w '%{http_code}' "$base/v1/apps/demo/watch?platform=android&versionCode=2&wait=0.5")"
[ "$code" = 204 ] || fail "watch timeout should be 204, got $code"
ok "watch woke ${took}s after the publish; 204 on timeout"

# --- channels ---
"$relhub" publish -app demo -platform android -file "$tmp/build/app-2.apk" -version 1.2.0-beta -code 3 -channel beta >/dev/null
[ "$(curl -fsS "$base/v1/apps/demo/check?platform=android&channel=beta&versionCode=2" | jq .manifest.versionCode)" = 3 ] || fail "beta channel"
[ "$(curl -fsS "$base/v1/apps/demo/check?platform=android&versionCode=0" | jq .manifest.versionCode)" = 2 ] || fail "stable must not move"
"$relhub" channel promote -app demo -platform android -code 3 >/dev/null
[ "$(curl -fsS "$base/v1/apps/demo/android/latest" | jq .versionCode)" = 3 ] || fail "promote"
"$relhub" yank -app demo -platform android -code 2 -reason "e2e" >/dev/null
[ "$(curl -s -o /dev/null -w '%{http_code}' "$base/v1/apps/demo/android/releases/2/download")" = 404 ] || fail "yanked release must not download"
ok "beta channel, promote, yank"

# --- auth ---
[ "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$base/v1/apps" -d '{"id":"x1"}' -H 'Content-Type: application/json')" = 401 ] || fail "anonymous write should be 401"
[ "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$base/v1/apps" -d '{"id":"x1"}' -H 'Content-Type: application/json' -H 'Authorization: Bearer rl_nope')" = 401 ] || fail "bad token should be 401"
ci="$("$relhub" token create -name e2e -app demo 2>/dev/null)"
[ "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$base/v1/apps" -d '{"id":"x1"}' -H 'Content-Type: application/json' -H "Authorization: Bearer $ci")" = 403 ] || fail "scoped token must not create apps"
"$relhub" app create -id other >/dev/null
printf 'x' > "$tmp/build/x.bin"
code="$(curl -s -o /dev/null -w '%{http_code}' -X POST "$base/v1/apps/other/android/releases" -H "Authorization: Bearer $ci" -F versionCode=1 -F versionName=1 -F file=@"$tmp/build/x.bin")"
[ "$code" = 403 ] || fail "scoped token publishing to another app should be 403, got $code"
code="$(curl -s -o /dev/null -w '%{http_code}' -X POST "$base/v1/apps/demo/android/releases" -H "Authorization: Bearer $ci" -F versionCode=4 -F versionName=1.3.0 -F file=@"$tmp/build/x.bin")"
[ "$code" = 201 ] || fail "plain curl -F publish with a scoped token should be 201, got $code"
ok "auth: 401 anonymous/bad, 403 wrong app, curl -F publish works"

# --- JSON-RPC ---
rpc() { curl -fsS -X POST "$base/v1/rpc" -H 'Content-Type: application/json' -d "$1"; }
rpc '{"jsonrpc":"2.0","id":1,"method":"update.check","params":{"app":"demo","platform":"android","versionCode":0}}' \
  | jq -e '.id == 1 and .result.updateAvailable == true' >/dev/null || fail "rpc update.check"
rpc '[{"jsonrpc":"2.0","id":1,"method":"server.info"},{"jsonrpc":"2.0","id":2,"method":"nope"}]' \
  | jq -e 'length == 2 and .[1].error.code == -32601' >/dev/null || fail "rpc batch"
rpc '{"jsonrpc":"2.0","id":3,"method":"rpc.discover"}' | jq -e '.result | length >= 15' >/dev/null || fail "rpc.discover"
ok "json-rpc: call, batch, discover"

# --- web page ---
curl -fsS "$base/" | grep -q "Demo App" || fail "index page"
ok "download page lists the app"

# --- stats, verify, restart ---
"$relhub" stats -app demo | grep -q downloads || fail "stats"
"$relhub" verify >/dev/null || fail "verify"
stop_server
"$relhub" verify >/dev/null || fail "verify after stop"
start_server
[ "$(curl -fsS "$base/v1/apps/demo/android/latest" | jq .versionCode)" = 4 ] || fail "state lost across restart"
"$relhub" stats -app demo | grep -q "version 1" || fail "download counters lost across restart"
curl -fsS "$base/v1/info" | jq -e --arg pub "$pub" '.keys[0].publicKey == $pub' >/dev/null || fail "signing key changed across restart"
ok "verify, restart keeps releases, counters and key"

# --- loopback only ---
if "$relhub" serve -addr 0.0.0.0:0 -data "$tmp/other" >/dev/null 2>&1; then fail "serve accepted a non-loopback address"; fi
ok "refuses to listen on 0.0.0.0"

echo "all end-to-end checks passed"
