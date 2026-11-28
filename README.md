# relhub (release-publish)

One small server that hosts the release packages of all your apps (Android APKs, Windows zips, Linux tarballs, anything) and answers the question every app asks: *is there a newer version, and where do I get it?* A single static binary written in Zig on [Moon Web](https://github.com/HinaKalo/moon-web) (http.zig), with plain files as storage.

- **HTTP REST and JSON-RPC 2.0** with the same operations: check for updates, wait for a new release (long poll), download with resume, publish, channels (`stable`, `beta`, …), forced-update floor, withdraw a release, delist an app, download statistics.
- **Signed manifests** (Ed25519): apps pin the public key and verify what they are offered; the package checksum is checked on top.
- **A download site** at `/`: every app with a one-click download for the visitor's operating system, release notes, checksums, version history, the developer docs at `/docs` and an admin panel at `/admin`.
- **Mainland China mirror**: the packages channels currently offer are copied to an S3-compatible bucket inside the mainland, and mainland visitors are redirected there with short-lived presigned URLs. Only current packages are kept, within a byte budget.
- **SDKs**: Go ([`pkg/relclient`](pkg/relclient)), C# ([`sdk/csharp`](sdk/csharp)), and an Android market app ([`android/`](android)), all tested against the real server.
- **CLI** (`relhub`): serve, publish from CI or by hand, manage channels, tokens and listings, and `check`/`download`/`verify` for scripts.

The wire protocol, the signature bytes and the data directory layout are those of the earlier Go server, so existing data directories, keys and clients keep working unchanged.

## Documentation

| | |
|---|---|
| `/docs` on a running server (source: [`wiki/`](wiki)) | Developer docs (中文): quick start, REST/JSON-RPC, Go and C# SDKs, Android market, CI publishing, error codes, admin panel. |
| [docs/OPERATIONS.md](docs/OPERATIONS.md) | **Operations** (中文): the moon deployment, publishing, channels and rollback, the mainland mirror, keys, backups, troubleshooting. |
| [docs/API.md](docs/API.md) | Protocol reference: REST, JSON-RPC, the exact bytes that are signed. |
| [docs/SDK.md](docs/SDK.md) · [docs/CSHARP.md](docs/CSHARP.md) · [docs/ANDROID.md](docs/ANDROID.md) | Go SDK, C# SDK and Android market guides (中文). |
| `examples/selfupdate` | Runnable reference for an app's update flow (`go run ./examples/selfupdate -h`). |

## Quick start

Zig **0.17.1**:

```sh
zig build -Doptimize=ReleaseSafe          # zig-out/bin/relhub

relhub serve                              # 127.0.0.1:18790, data in ~/.local/share/release-publish
# first start creates keys/signing.ed25519 and admin.token (both 0600)

relhub keys                               # the public key your apps pin
relhub app create -id nightdesk -name NightDesk
relhub publish -app nightdesk -platform android -file app-release.apk -version 1.3.1 -code 10 -notes "mouse fix"
relhub publish -app nightdesk -platform win-x64 -file build.zip -version 1.6.1     # code 10601 derived
relhub check   -app nightdesk -platform android -code 8; echo $?                    # 10 update, 20 mandatory, 0 current
```

On the server host the CLI finds `admin.token` by itself. From elsewhere: `RELHUB_URL=https://host RELHUB_TOKEN=…`. For CI, give each app its own token (`relhub token create -name ci -app nightdesk`) and publish with plain curl:

```sh
curl -fsS -X POST "$BASE/v1/apps/nightdesk/android/releases" -H "Authorization: Bearer $TOKEN" \
  -F versionCode=11 -F versionName=1.4.0 -F notes='…' -F file=@app-release.apk
```

## In an app

```go
c, _ := relclient.New("https://host", relclient.WithTrustedKeys(pinnedKeys...))
u, err := c.Check(ctx, relclient.Target{App: "nightdesk", Platform: "android"}, installedVersionCode)
if err == nil && u.UpdateAvailable {
    err = c.Download(ctx, *u.Manifest, apkPath, nil) // resumes, verifies, then renames into place
}
```

```csharp
using var client = new RelhubClient("https://host", new RelhubClientOptions().TrustKey(pinnedPublicKey));
var update = await client.CheckAsync(new Target("nightdesk", "win-x64"), installedVersionCode);
if (update.UpdateAvailable) await client.DownloadAsync(update.Manifest!, "update.zip");
```

## Commands

| command | |
|---|---|
| `serve` | `-addr` (loopback only unless `RELHUB_LISTEN_ANY=1`), `-data`, `-prefix /release`, `-public-url`, `-max-size 2G`, `-keep 5` |
| `keys` / `keys rotate` | show the trusted public keys / replace the signing key (server stopped) |
| `app create\|list\|show\|delist\|relist` | register, inspect, hide and show apps |
| `token create\|list\|revoke` | `-admin`, or `-app a,b` for a CI token |
| `publish` | upload a release; `-channel beta`, `-no-channel`, `-min N`, `-force`, `-notes-file` |
| `channel promote\|min` | move a channel to another release (also back), set the forced-update floor |
| `yank` / `unyank` | withdraw / restore a release |
| `list`, `stats` | releases and which channel offers them; downloads and which versions are installed |
| `check`, `download` | what an app does, for scripts; `-keys` pins the public key |
| `verify` | offline integrity check of the data directory (signatures, sizes, SHA-256) |
| `admin hash-password` | make the `RELHUB_ADMIN_PASSWORD_HASH` for the web admin panel |
| `healthcheck` | exit 0 when the local server answers (container health checks) |

## Data

```
<data>/keys/signing.ed25519          active signing key (0600); keys/retired/ holds rotated-out public keys
<data>/admin.token                   built-in admin token (0600)
<data>/tokens.json                   SHA-256 of issued tokens, never the tokens
<data>/stats.json
<data>/apps/<app>/app.json
<data>/apps/<app>/<platform>/releases/<versionCode>/{release.json, <package>}
<data>/apps/<app>/<platform>/channels/<channel>.json     signed manifest + history
```

Plain files, written atomically (temp file + fsync + rename); uploads are staged and only appear when complete. **Back up `keys/`**: apps that pin the public key cannot verify releases signed by a new key until they ship with it.

## Development

```sh
zig build test                                     # unit tests (incl. a signature vector made by the Go implementation)
zig build -Doptimize=ReleaseSafe
RELHUB_BIN=$PWD/zig-out/bin/relhub go test ./...   # Go SDK against the real server
RELHUB_BIN=$PWD/zig-out/bin/relhub scripts/e2e.sh  # end to end with curl and the CLI
RELHUB_BIN=$PWD/zig-out/bin/relhub dotnet test sdk/csharp/tests/Relhub.Client.Tests
```

CI runs all of the above plus a security scan; a push to `main` that passes deploys to moon (see [docs/OPERATIONS.md](docs/OPERATIONS.md)).

## License

MIT, see [LICENSE](LICENSE).
