#!/usr/bin/env bash
# Builds and tests the C# SDK against the real server. Works offline: the only NuGet packages needed are
# the test framework's (already in ~/.nuget/packages) and nothing is installed.
#
#   sdk/csharp/test.sh
#
# 1. builds the library for net8.0 and net10.0 (warnings are errors)
# 2. runs the unit tests and the interop tests (a throwaway relhub on a random loopback port)
# 3. runs samples/SelfUpdate against another throwaway server: current, update, wrong key, watch
# 4. packs the library and consumes the .nupkg from a local folder feed
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
tmp="$(mktemp -d)"
server_pid=""
cleanup() {
  [ -n "$server_pid" ] && kill "$server_pid" 2>/dev/null && wait "$server_pid" 2>/dev/null || true
  rm -rf "$tmp"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; [ -f "$tmp/server.log" ] && tail -n 20 "$tmp/server.log" >&2; exit 1; }
ok() { echo "ok   $*"; }

if command -v dotnet >/dev/null; then dotnet=dotnet; elif [ -x "$HOME/.dotnet/dotnet" ]; then dotnet="$HOME/.dotnet/dotnet"; else fail "dotnet SDK not found (PATH or ~/.dotnet)"; fi
export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1

if [ -z "${RELHUB_BIN:-}" ]; then
  (cd "$root" && zig build -Doptimize=ReleaseSafe) || fail "zig build"
  export RELHUB_BIN="$root/zig-out/bin/relhub"
fi

# --- 1. library, both frameworks ---
"$dotnet" build "$here/src/Relhub.Client" -c Release -v q --nologo 2>&1 | tail -n 3
[ -f "$here/src/Relhub.Client/bin/Release/net8.0/Relhub.Client.dll" ] || fail "net8.0 build is missing"
[ -f "$here/src/Relhub.Client/bin/Release/net10.0/Relhub.Client.dll" ] || fail "net10.0 build is missing"
ok "library builds for net8.0 and net10.0 without warnings"

# --- 2. unit + interop tests ---
if ! tests="$("$dotnet" test "$here/tests/Relhub.Client.Tests" -v q --nologo 2>&1)"; then
  echo "$tests" | tail -n 40 >&2
  fail "C# tests failed"
fi
echo "$tests" | grep -E 'Passed!' || fail "no test summary in the output"
ok "unit and interop tests"

# --- 3. the sample app against a real server ---
export RELHUB_DATA="$tmp/data"
"$tmp/relhub" serve -addr 127.0.0.1:0 -prefix /release >"$tmp/server.log" 2>&1 &
server_pid=$!
port=""
for _ in $(seq 1 100); do
  port="$(sed -n 's/.*msg=listening addr=127.0.0.1:\([0-9]*\).*/\1/p' "$tmp/server.log" | head -n1)"
  [ -n "$port" ] && break
  kill -0 "$server_pid" 2>/dev/null || fail "server exited during start-up"
  sleep 0.1
done
[ -n "$port" ] || fail "server did not report its port"
export RELHUB_URL="http://127.0.0.1:$port/release"
pub="$("$tmp/relhub" keys 2>/dev/null | awk 'NR==2{print $3}')"
head -c 400000 /dev/urandom >"$tmp/a.zip"
head -c 500000 /dev/urandom >"$tmp/b.zip"
"$tmp/relhub" app create -id demo -name Demo >/dev/null
"$tmp/relhub" publish -app demo -platform win-x64 -file "$tmp/a.zip" -version 1.0.1 -notes "first" >/dev/null

"$dotnet" build "$here/samples/SelfUpdate" -c Release -v q --nologo 2>&1 | tail -n 1
sample=("$dotnet" "$here/samples/SelfUpdate/bin/Release/net10.0/SelfUpdate.dll")
"${sample[@]}" --keys "$pub" --app demo --platform win-x64 --code 10001 --out "$tmp/current.zip" | grep -q 'is current' || fail "sample should report current"
[ ! -e "$tmp/current.zip" ] || fail "sample downloaded although current"
"${sample[@]}" --keys "$pub" --app demo --platform win-x64 --code 0 --out "$tmp/u.zip" 2>/dev/null | grep -q 'optional update: 1.0.1' || fail "sample should offer 1.0.1"
cmp "$tmp/u.zip" "$tmp/a.zip" || fail "sample download differs"
wrong="$(printf '%s' "$pub" | tr 'A-Za-z' 'B-ZAb-za')"
if bad="$("${sample[@]}" --keys "$wrong" --app demo --platform win-x64 --code 0 --out "$tmp/bad.zip" 2>&1)"; then fail "sample accepted a manifest it cannot verify"; fi
echo "$bad" | grep -q 'not from a trusted release key' || fail "wrong key refused for another reason: $bad"
[ ! -e "$tmp/bad.zip" ] || fail "sample left a package behind after a failed verification"
( sleep 2; "$tmp/relhub" publish -app demo -platform win-x64 -file "$tmp/b.zip" -version 1.1.0 -force -notes "big one" >/dev/null ) &
publisher=$!
"${sample[@]}" --watch --keys "$pub" --app demo --platform win-x64 --code 10001 --out "$tmp/w.zip" 2>/dev/null | grep -q 'mandatory update: 1.1.0' || fail "sample --watch should receive the forced 1.1.0"
cmp "$tmp/w.zip" "$tmp/b.zip" || fail "sample --watch download differs"
wait "$publisher"
ok "samples/SelfUpdate: current, update, wrong key refused, watch wakes on a forced release"

# --- 4. the package, consumed from a local feed ---
"$dotnet" pack "$here/src/Relhub.Client" -c Release -o "$tmp/feed" -v q --nologo 2>&1 | tail -n 1
ls "$tmp/feed"/Relhub.Client.*.nupkg >/dev/null || fail "no .nupkg was produced"
mkdir "$tmp/consumer"
cat >"$tmp/consumer/consumer.csproj" <<'EOF'
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup><OutputType>Exe</OutputType><TargetFramework>net10.0</TargetFramework><Nullable>enable</Nullable></PropertyGroup>
  <ItemGroup><PackageReference Include="Relhub.Client" Version="1.0.0" /></ItemGroup>
</Project>
EOF
cat >"$tmp/consumer/Program.cs" <<'EOF'
using Relhub;
using var client = new RelhubClient("https://releases.example/release/");
System.Console.WriteLine(client.BaseUrl + " " + Identifiers.VersionCodeFromName("1.6.1"));
EOF
"$dotnet" restore "$tmp/consumer" --source "$tmp/feed" -v q --nologo >/dev/null
[ "$("$dotnet" run --project "$tmp/consumer" --no-restore)" = "https://releases.example/release 10601" ] || fail "the packed library does not work from a consumer"
ok "the .nupkg restores from a local feed and works"

echo "all C# SDK checks passed"
