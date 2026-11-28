// Command genvectors writes the test vectors of the Android market
// (app/src/test/resources/relhub-vectors.json) with Go's crypto/ed25519 and the
// real relproto types, so the Kotlin verifier and the Kotlin DTOs are checked
// against the implementation the server actually signs with. The seeds are
// fixed: running it again gives the same file.
//
//	go run ./android/tools/genvectors > android/app/src/test/resources/relhub-vectors.json
//
// The strongest vector is the signed manifest: the Kotlin side rebuilds the
// signing payload from the parsed JSON and must arrive at the same bytes, or
// verification fails. Nothing here tells Kotlin how the payload looks.
package main

import (
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"strings"

	"relhub/pkg/relproto"
)

type valid struct {
	Name      string `json:"name"`
	PublicKey string `json:"publicKeyHex"`
	Message   string `json:"messageHex"`
	Signature string `json:"signatureHex"`
}

type fixtures struct {
	PublicKey     string `json:"publicKey"`
	PackageSize   int    `json:"packageSize"`
	Main          string `json:"main"`
	Beta          string `json:"beta"`
	OtherApp      string `json:"otherApp"`
	Unsigned      string `json:"unsigned"`
	Info          string `json:"info"`
	Apps          string `json:"apps"`
	Check         string `json:"check"`
	CheckLatest   string `json:"checkLatest"`
	CheckOtherApp string `json:"checkOtherApp"`
	Releases      string `json:"releases"`
	Latest        string `json:"latest"`
	ErrorBody     string `json:"errorBody"`
}

type output struct {
	Valid    []valid  `json:"valid"`
	Fixtures fixtures `json:"fixtures"`
}

func mustHex(s string) []byte {
	b, err := hex.DecodeString(s)
	if err != nil {
		panic(err)
	}
	return b
}

func sha256Of(s string) []byte { h := sha256.Sum256([]byte(s)); return h[:] }

// packageBytes is the deterministic package of the fixtures; the Kotlin tests
// rebuild it with the same rule (byte i = i mod 251).
func packageBytes(n int) []byte {
	p := make([]byte, n)
	for i := range p {
		p[i] = byte(i % 251)
	}
	return p
}

func main() {
	// RFC 8032 section 7.1, tests 1 to 3: seeds and messages are the RFC's,
	// signatures come from Go. The first public key is checked against the RFC's
	// published value so a typo in a seed cannot go unnoticed.
	vectors := []struct {
		name string
		seed []byte
		msg  []byte
	}{
		{"rfc8032-test1-empty-message", mustHex("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60"), nil},
		{"rfc8032-test2-one-byte", mustHex("4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb"), mustHex("72")},
		{"rfc8032-test3-two-bytes", mustHex("c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7"), mustHex("af82")},
	}
	if pub := ed25519.NewKeyFromSeed(vectors[0].seed).Public().(ed25519.PublicKey); hex.EncodeToString(pub) != "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a" {
		fmt.Fprintln(os.Stderr, "genvectors: RFC 8032 test 1 public key does not match; refusing to write")
		os.Exit(1)
	}
	derive := func(label string) []byte { s := sha256.Sum256([]byte("relhub-android-vector/" + label)); return s[:] }
	for _, label := range []string{"manifest-unicode", "zero", "b111", "b112", "b128", "long", "empty-notes"} {
		var msg []byte
		switch label {
		case "manifest-unicode":
			msg = []byte("relhub-release-v1\napp=nightdesk\nplatform=android\nchannel=stable\nversionCode=10601\nversionName=1.6.1-测试\n" +
				"file=nightdesk-1.6.1.apk\nsize=300000\nsha256=" + strings.Repeat("ab", 32) + "\nminVersionCode=10000\n" +
				"publishedAt=2026-10-27T06:00:00Z\nnotesSha256=" + strings.Repeat("cd", 32) + "\n")
		case "zero":
			msg = []byte{0}
		case "long":
			msg = []byte(strings.Repeat("0123456789abcdef", 313)[:5000])
		case "empty-notes":
			msg = []byte{}
		default: // b111, b112, b128
			msg = []byte(strings.Repeat(label[1:2], mustAtoi(label[1:])))
		}
		vectors = append(vectors, struct {
			name string
			seed []byte
			msg  []byte
		}{label, derive(label), msg})
	}

	out := output{Valid: make([]valid, 0, len(vectors))}
	for _, v := range vectors {
		priv := ed25519.NewKeyFromSeed(v.seed)
		pub := priv.Public().(ed25519.PublicKey)
		sig := ed25519.Sign(priv, v.msg)
		if !ed25519.Verify(pub, v.msg, sig) {
			panic("Go cannot verify its own signature")
		}
		out.Valid = append(out.Valid, valid{
			Name:      v.name,
			PublicKey: hex.EncodeToString(pub),
			Message:   hex.EncodeToString(v.msg),
			Signature: hex.EncodeToString(sig),
		})
	}

	writeFixtures(&out.Fixtures)

	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	if err := enc.Encode(out); err != nil {
		panic(err)
	}
}

func mustAtoi(s string) int {
	n := 0
	for _, r := range s {
		n = n*10 + int(r-'0')
	}
	return n
}

// writeFixtures signs real relproto manifests and marshals the real response
// types, so the Kotlin tests exercise the exact bytes the server would send.
func writeFixtures(f *fixtures) {
	priv := ed25519.NewKeyFromSeed(sha256Of("relhub-android-vector/fixtures-key"))
	pub := priv.Public().(ed25519.PublicKey)
	pkg := packageBytes(300000)
	sum := sha256.Sum256(pkg)

	sign := func(m relproto.Manifest) relproto.Manifest {
		if err := m.Sign(priv); err != nil {
			panic(err)
		}
		if err := m.Verify([]ed25519.PublicKey{pub}); err != nil {
			panic(err)
		}
		return m
	}

	main := sign(relproto.Manifest{
		App: "nightdesk", Platform: "android", Channel: "stable", VersionCode: 10601, VersionName: "1.6.1-测试",
		File: "nightdesk-1.6.1.apk", Size: int64(len(pkg)), SHA256: hex.EncodeToString(sum[:]),
		MinVersionCode: 10000,
		Notes:          "修复鼠标问题\n第二行 \"quoted\" <tag> \\ backslash",
		PublishedAt:    "2026-10-27T06:00:00Z",
	})
	beta := sign(relproto.Manifest{
		App: "nightdesk", Platform: "android", Channel: "beta", VersionCode: 10700, VersionName: "1.7.0",
		File: "nightdesk-1.7.0-beta.apk", Size: int64(len(pkg)), SHA256: hex.EncodeToString(sum[:]),
		MinVersionCode: 10700, Notes: "强制更新到 1.7.0", PublishedAt: "2026-10-28T06:00:00Z",
	})
	other := sign(relproto.Manifest{
		App: "otherapp", Platform: "android", Channel: "stable", VersionCode: 200, VersionName: "0.2.0",
		File: "otherapp-0.2.0.apk", Size: int64(len(pkg)), SHA256: hex.EncodeToString(sum[:]),
		MinVersionCode: 0, PublishedAt: "2026-10-27T07:00:00Z",
	})
	unsigned := main
	unsigned.Signature = ""
	unsigned.KeyID = ""

	// The answers the server gives; marshalled from the same structs the handlers use.
	info := relproto.Info{
		Name: "release-publish", APIVersion: relproto.APIVersion,
		Keys: []relproto.KeyInfo{{KeyID: relproto.KeyID(pub), PublicKey: relproto.EncodePublicKey(pub), Active: true}},
		Time: "2026-10-27T06:00:00Z",
	}
	apps := relproto.AppList{Apps: []relproto.App{
		{
			ID: "nightdesk", Name: "NightDesk", Description: "Remote desktop", CreatedAt: "2026-10-27T05:00:00Z",
			Platforms: []relproto.PlatformInfo{{
				Platform: "android",
				Channels: map[string]relproto.ChannelInfo{
					"stable": {VersionCode: main.VersionCode, VersionName: main.VersionName, Size: main.Size, SHA256: main.SHA256, MinVersionCode: main.MinVersionCode, PublishedAt: main.PublishedAt, Notes: main.Notes},
					"beta":   {VersionCode: beta.VersionCode, VersionName: beta.VersionName, Size: beta.Size, SHA256: beta.SHA256, MinVersionCode: beta.MinVersionCode, PublishedAt: beta.PublishedAt, Notes: beta.Notes},
				},
			}},
		},
		{ID: "afvi-teach", Name: "AFVI Teach", CreatedAt: "2026-10-28T15:48:57Z", Platforms: []relproto.PlatformInfo{{
			Platform: "win-x64",
			Channels: map[string]relproto.ChannelInfo{"stable": {VersionCode: 116, VersionName: "0.1.16", Size: 18452239, SHA256: strings.Repeat("d2", 32), PublishedAt: "2026-10-28T17:24:20Z"}},
		}}},
	}}
	check := relproto.CheckResult{
		App: "nightdesk", Platform: "android", Channel: "stable", CurrentVersionCode: 9000,
		UpdateAvailable: true, Mandatory: true, Manifest: &main, DownloadPath: main.DownloadPath(),
	}
	// A validly signed manifest of another app, served for nightdesk: the client
	// must refuse it before it even looks at the verdict.
	checkOtherApp := relproto.CheckResult{
		App: "nightdesk", Platform: "android", Channel: "stable", CurrentVersionCode: 9000,
		UpdateAvailable: true, Mandatory: true, Manifest: &other, DownloadPath: other.DownloadPath(),
	}
	latest := check
	latest.CurrentVersionCode = 0
	releases := relproto.ReleaseList{
		Releases: []relproto.Release{
			{App: "nightdesk", Platform: "android", VersionCode: 10601, VersionName: "1.6.1", File: main.File, Size: main.Size, SHA256: main.SHA256, Notes: main.Notes, PublishedAt: main.PublishedAt},
			{App: "nightdesk", Platform: "android", VersionCode: 10300, VersionName: "1.3.0", File: "nightdesk-1.3.0.apk", Size: 290000, SHA256: strings.Repeat("ef", 32), PublishedAt: "2026-10-01T06:00:00Z"},
			{App: "nightdesk", Platform: "android", VersionCode: 10200, VersionName: "1.2.0", File: "nightdesk-1.2.0.apk", Size: 280000, SHA256: strings.Repeat("12", 32), PublishedAt: "2026-09-01T06:00:00Z", Yanked: true, YankReason: "broken update dialog"},
		},
		Next: 10200,
	}

	f.PublicKey = relproto.EncodePublicKey(pub)
	f.PackageSize = len(pkg)
	f.Main = mustJSON(main)
	f.Beta = mustJSON(beta)
	f.OtherApp = mustJSON(other)
	f.Unsigned = mustJSON(unsigned)
	f.Info = mustJSON(info)
	f.Apps = mustJSON(apps)
	f.Check = mustJSON(check)
	f.CheckOtherApp = mustJSON(checkOtherApp)
	f.CheckLatest = mustJSON(latest)
	f.Releases = mustJSON(releases)
	f.Latest = mustJSON(main)
	f.ErrorBody = mustJSON(relproto.ErrorBody{Error: relproto.Errorf(relproto.CodeConflict, "versionCode 10601 is not higher than the published 10700")})
}

func mustJSON(v any) string {
	raw, err := json.Marshal(v)
	if err != nil {
		panic(err)
	}
	if strings.ContainsAny(string(raw), "\x00") {
		panic("unexpected NUL in fixture")
	}
	return string(raw)
}
