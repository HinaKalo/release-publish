# Relhub.Client (C#)

The .NET client of the release-publish server: check for updates, wait for a new release (long poll), download with resume and verification, publish and manage releases.

- `net8.0` and `net10.0`, no dependencies besides the base class library (the Ed25519 verifier is built in).
- Guide (中文): [`docs/CSHARP.md`](../../docs/CSHARP.md). Protocol: [`docs/API.md`](../../docs/API.md).

```
src/Relhub.Client           the library (and the NuGet package)
tests/Relhub.Client.Tests   190 tests: Ed25519 vectors made by Go, a scripted transport, and the real server
samples/SelfUpdate          a runnable reference for an app's update flow
tools/genvectors            Go program that writes the Ed25519 vectors and signed fixtures (deterministic)
test.sh                     everything: build both frameworks, tests, the sample against a real server, pack + consume
```

```sh
sdk/csharp/test.sh
```
