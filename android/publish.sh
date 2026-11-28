#!/usr/bin/env bash
# Builds the market as a release APK and publishes it to release-publish, so the
# app can then update itself through the same server it browses.
#
#   android/publish.sh 0.2.0 [--channel beta] [--dry-run]
#
# Needs a keystore (RELHUB_MARKET_KEYSTORE, RELHUB_MARKET_STORE_PASSWORD,
# RELHUB_MARKET_KEY_ALIAS) and a token with access to the app id
# (RELHUB_URL + RELHUB_TOKEN, or run this on the server host where the admin
# token is found automatically). The versionCode is derived the way the server
# derives it: major*10000 + minor*100 + patch.
#
# The signing key must stay the same across releases: Android refuses an update
# signed by another key, and the market pins the certificate of the installed app.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
app="${RELHUB_MARKET_APP_ID:-relhub-market}"
version="${1:-}"
shift || true
channel="stable"
dry_run=0
while [ $# -gt 0 ]; do
  case "$1" in
    --channel) channel="${2:-}"; shift 2 ;;
    --dry-run) dry_run=1; shift ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

if ! printf '%s' "$version" | grep -Eq '^[0-9]{1,3}\.[0-9]{1,2}\.[0-9]{1,2}$'; then
  echo "usage: $0 MAJOR.MINOR.PATCH [--channel C] [--dry-run]" >&2
  exit 2
fi
IFS=. read -r major minor patch <<<"$version"
code=$((major * 10000 + minor * 100 + patch))
[ "$code" -ge 1 ] || { echo "version $version gives versionCode 0" >&2; exit 2; }

if [ -z "${RELHUB_MARKET_KEYSTORE:-}" ]; then
  echo "RELHUB_MARKET_KEYSTORE is not set: a release build would be unsigned and could not update itself" >&2
  exit 2
fi

relhub="${RELHUB_BIN:-relhub}"
command -v "$relhub" >/dev/null || { echo "relhub is not on PATH (set RELHUB_BIN)" >&2; exit 2; }

notes="$(mktemp)"
trap 'rm -f "$notes"' EXIT
"$relhub" app show -id "$app" >/dev/null 2>&1 || {
  echo "creating app $app"
  "$relhub" app create -id "$app" -name "Relhub Market" -desc "Android 应用市场" >/dev/null
}

git_commit="$(git -C "$here" rev-parse --short HEAD 2>/dev/null || echo unknown)"
cat >"$notes" <<EOF
Relhub Market $version（code $code）

- 提交：$git_commit
- 安装包：relhub-market-$version.apk
EOF
cat "$notes"

echo "== building $version (code $code)"
(cd "$here" && ./gradlew assembleRelease --console=plain \
  -PrelhubVersionName="$version" -PrelhubVersionCode="$code" -q)

apk="$here/app/build/outputs/apk/release/app-release.apk"
if [ ! -f "$apk" ]; then
  echo "no signed release APK was produced (unsigned build? check the keystore variables)" >&2
  ls "$here/app/build/outputs/apk/release/" >&2 || true
  exit 1
fi

if [ "$dry_run" = 1 ]; then
  echo "dry run: would publish $apk as $app/android $version ($code) on $channel"
  exit 0
fi

"$relhub" publish -app "$app" -platform android -file "$apk" -version "$version" -code "$code" \
  -notes-file "$notes" -channel "$channel"
echo
echo "published. installed markets will see it on their next check (channel $channel)."
