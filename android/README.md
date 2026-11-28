# Relhub Market (Android)

The release-publish server, browsable from a phone: list the apps it hosts, look at
the version history, download a build, and install it — with the market updating
itself through the same server.

- Kotlin, Jetpack Compose (Material 3), `minSdk 26`, `compileSdk 35`, JDK 17.
- Reads only: the server's read endpoints are open, so there is no token anywhere.
  Every manifest is verified with a **pinned Ed25519 key** (pure Kotlin, no
  dependency, API 26+) and every package is checked against the signed manifest
  (size + SHA-256) before the system installer is asked to run it.
- Guide (中文, protocol table, limits, troubleshooting): [`docs/ANDROID.md`](../../docs/ANDROID.md).

```
app/src/main/java/dev/relhub/market/
  core/          protocol, Ed25519 verifier, HTTP client, downloader — no Android APIs, all JVM-testable
  data/          settings (pinned keys, channel, package memory) and the repository that uses core/
  install/       APK checks before install, PackageInstaller session
  update/        — the self-update path is `Decisions.selfUpdate` + `MarketRepository.stageSelf`
  ui/            Compose: list, detail + history, settings, one view model
app/src/test/    JVM tests, including fixtures signed by the Go server's own code
tools/genvectors Go program that writes app/src/test/resources/relhub-vectors.json (deterministic)
test.sh          unit tests, then the same client against a throwaway relhub
publish.sh       build a signed release APK and publish it to the server
```

```sh
android/test.sh                 # unit tests + live tests against a temp relhub
android/test.sh --no-live       # unit tests only
./gradlew assembleDebug         # app/build/outputs/apk/debug/app-debug.apk
```

## What it shows

| | |
|---|---|
| List | every app the server hosts, its offered version on the selected channel, and whether this phone needs it |
| Detail | the signed manifest of the channel (version, size, published, forced-update floor, notes, SHA-256) and the full version history including withdrawn builds |
| Install | download with resume, verify, hand to the system installer (PackageInstaller, full-screen confirmation) |
| Self-update | the market checks `relhub-market` on the same server, and blocks itself when the channel forces it |

## Point it at your server

The server URL and the keys the app pins are build-time defaults, so a shipped APK
cannot be redirected to another host by editing a setting alone:

```sh
./gradlew assembleDebug \
  -PrelhubServerUrl=https://host/release \
  -PrelhubPublicKeys=<base64>[,<base64>...] \
  -PrelhubMarketAppId=relhub-market \
  -PrelhubVersionName=0.1.0 -PrelhubVersionCode=100
```

`relhub keys` prints the public keys; the app id is the one it publishes itself
under. Without `-PrelhubPublicKeys` the app pins the first `/v1/info` answer and says
so in its settings — fine for a home tailnet, not for anything else.

## Publishing a new version of the market

```sh
export RELHUB_MARKET_KEYSTORE=~/.config/relhub-market/release.jks
export RELHUB_MARKET_STORE_PASSWORD=...        # and RELHUB_MARKET_KEY_ALIAS if not "relhub-market"
export RELHUB_URL=https://host/release RELHUB_TOKEN=...
android/publish.sh 0.2.0 --channel beta
```

The versionCode is derived like the server does (`0.2.0` → `200`). Keep the same
signing key forever: Android refuses an update signed by another key, and the
market pins the certificate of the installed app before it installs anything.

## Testing

`android/test.sh` runs the JVM tests, then starts a real `relhub` in a temp
directory, publishes a package to it, and runs the tests that talk to it: the
manifest the server signed must verify in Kotlin, the package must download and
match its SHA-256, and a wrong pinned key must be refused. The Ed25519 vectors and
the wire fixtures are generated from the Go code (`tools/genvectors`), never
hand-written.
