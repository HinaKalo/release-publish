package relproto

import (
	"crypto/ed25519"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func sampleManifest() *Manifest {
	return &Manifest{
		App: "nightdesk", Platform: "android", Channel: "stable",
		VersionCode: 10, VersionName: "1.3.1", File: "nightdesk-1.3.1-android.apk",
		Size: 55076236, SHA256: strings.Repeat("ab", 32), MinVersionCode: 4,
		Notes: "line one\nline two", PublishedAt: "2026-10-27T01:02:03Z",
	}
}

func newKey(t *testing.T) (ed25519.PublicKey, ed25519.PrivateKey) {
	t.Helper()
	pub, priv, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	return pub, priv
}

func TestSignVerifyRoundTrip(t *testing.T) {
	pub, priv := newKey(t)
	m := sampleManifest()
	if err := m.Sign(priv); err != nil {
		t.Fatal(err)
	}
	if m.KeyID != KeyID(pub) || m.Signature == "" {
		t.Fatalf("key id / signature not set: %+v", m)
	}
	if err := m.Verify([]ed25519.PublicKey{pub}); err != nil {
		t.Fatal(err)
	}
	// An unrelated key first, the right one second: any trusted key is enough.
	other, _ := newKey(t)
	if err := m.Verify([]ed25519.PublicKey{other, pub}); err != nil {
		t.Fatal(err)
	}
}

func TestVerifyRejectsUnknownKeyAndNoKeys(t *testing.T) {
	_, priv := newKey(t)
	other, _ := newKey(t)
	m := sampleManifest()
	if err := m.Sign(priv); err != nil {
		t.Fatal(err)
	}
	if err := m.Verify([]ed25519.PublicKey{other}); err == nil {
		t.Fatal("signature from an untrusted key was accepted")
	}
	if err := m.Verify(nil); err == nil {
		t.Fatal("verification with no trusted keys succeeded")
	}
}

func TestEveryFieldIsCoveredBySignature(t *testing.T) {
	pub, priv := newKey(t)
	keys := []ed25519.PublicKey{pub}
	tampers := map[string]func(*Manifest){
		"app":            func(m *Manifest) { m.App = "other-app" },
		"platform":       func(m *Manifest) { m.Platform = "win-x64" },
		"channel":        func(m *Manifest) { m.Channel = "beta" },
		"versionCode":    func(m *Manifest) { m.VersionCode = 11 },
		"versionName":    func(m *Manifest) { m.VersionName = "9.9.9" },
		"file":           func(m *Manifest) { m.File = "evil.apk" },
		"size":           func(m *Manifest) { m.Size++ },
		"sha256":         func(m *Manifest) { m.SHA256 = strings.Repeat("cd", 32) },
		"minVersionCode": func(m *Manifest) { m.MinVersionCode = 0 },
		"notes":          func(m *Manifest) { m.Notes += " " },
		"publishedAt":    func(m *Manifest) { m.PublishedAt = "2026-10-27T01:02:04Z" },
	}
	for field, tamper := range tampers {
		m := sampleManifest()
		if err := m.Sign(priv); err != nil {
			t.Fatal(err)
		}
		tamper(m)
		if err := m.Verify(keys); err == nil {
			t.Errorf("tampering with %s was not detected", field)
		}
	}
}

func TestSignatureDoesNotCoverKeyID(t *testing.T) {
	pub, priv := newKey(t)
	m := sampleManifest()
	if err := m.Sign(priv); err != nil {
		t.Fatal(err)
	}
	m.KeyID = "something-else" // a hint only; the signature decides
	if err := m.Verify([]ed25519.PublicKey{pub}); err != nil {
		t.Fatal(err)
	}
}

func TestMalformedSignature(t *testing.T) {
	pub, priv := newKey(t)
	m := sampleManifest()
	if err := m.Sign(priv); err != nil {
		t.Fatal(err)
	}
	for _, sig := range []string{"", "not base64!", "AAAA"} {
		bad := *m
		bad.Signature = sig
		if err := bad.Verify([]ed25519.PublicKey{pub}); err == nil {
			t.Errorf("signature %q accepted", sig)
		}
	}
}

func TestValidateRejects(t *testing.T) {
	cases := map[string]func(*Manifest){
		"bad app":           func(m *Manifest) { m.App = "Bad_App" },
		"short app":         func(m *Manifest) { m.App = "a" },
		"bad platform":      func(m *Manifest) { m.Platform = "../x" },
		"no channel":        func(m *Manifest) { m.Channel = "" },
		"bad channel":       func(m *Manifest) { m.Channel = "Beta" },
		"zero code":         func(m *Manifest) { m.VersionCode = 0 },
		"empty name":        func(m *Manifest) { m.VersionName = "" },
		"newline in name":   func(m *Manifest) { m.VersionName = "1.0\nsha256=00" },
		"long name":         func(m *Manifest) { m.VersionName = strings.Repeat("v", 65) },
		"path file":         func(m *Manifest) { m.File = "a/b.apk" },
		"dotdot file":       func(m *Manifest) { m.File = "a..b" },
		"leading dot file":  func(m *Manifest) { m.File = ".hidden" },
		"zero size":         func(m *Manifest) { m.Size = 0 },
		"huge size":         func(m *Manifest) { m.Size = MaxPackageBytes + 1 },
		"uppercase sha":     func(m *Manifest) { m.SHA256 = strings.Repeat("AB", 32) },
		"short sha":         func(m *Manifest) { m.SHA256 = "abcd" },
		"min above code":    func(m *Manifest) { m.MinVersionCode = m.VersionCode + 1 },
		"negative min":      func(m *Manifest) { m.MinVersionCode = -1 },
		"notes too long":    func(m *Manifest) { m.Notes = strings.Repeat("n", MaxNotesBytes+1) },
		"bad publishedAt":   func(m *Manifest) { m.PublishedAt = "yesterday" },
		"empty publishedAt": func(m *Manifest) { m.PublishedAt = "" },
	}
	for name, mutate := range cases {
		m := sampleManifest()
		mutate(m)
		err := m.Validate()
		if err == nil {
			t.Errorf("%s: accepted", name)
			continue
		}
		if AsError(err).Code != CodeInvalid {
			t.Errorf("%s: code %q", name, AsError(err).Code)
		}
	}
	if err := sampleManifest().Validate(); err != nil {
		t.Fatalf("valid manifest rejected: %v", err)
	}
}

func TestReleaseValidate(t *testing.T) {
	r := Release{
		App: "nightdesk", Platform: "android", VersionCode: 1, VersionName: "1", File: "a.apk",
		Size: 1, SHA256: strings.Repeat("0", 64), PublishedAt: "2026-01-01T00:00:00Z",
	}
	if err := r.Validate(); err != nil {
		t.Fatal(err)
	}
	r.File = "../a.apk"
	if err := r.Validate(); err == nil {
		t.Fatal("path in release file name accepted")
	}
}

func TestMandatory(t *testing.T) {
	m := sampleManifest() // min 4
	if !m.Mandatory(3) || m.Mandatory(4) || m.Mandatory(10) {
		t.Fatal("Mandatory compares against minVersionCode wrongly")
	}
}

func TestVersionCodeFromName(t *testing.T) {
	good := map[string]int64{"1.6.1": 10601, "0.0.1": 1, "12.34.56": 123456, "999.99.99": 9999999}
	for name, want := range good {
		got, err := VersionCodeFromName(name)
		if err != nil || got != want {
			t.Errorf("%s: got %d, %v; want %d", name, got, err, want)
		}
	}
	for _, bad := range []string{"", "1.6", "1.6.1.2", "1.100.0", "1.0.100", "v1.0.0", "1.0.0-beta", "0.0.0", "a.b.c"} {
		if _, err := VersionCodeFromName(bad); err == nil {
			t.Errorf("%q accepted", bad)
		}
	}
}

func TestDownloadPath(t *testing.T) {
	if got := sampleManifest().DownloadPath(); got != "v1/apps/nightdesk/android/releases/10/download" {
		t.Fatal(got)
	}
}

func TestIdentifierRules(t *testing.T) {
	for _, ok := range []string{"nightdesk", "codex-harness", "ab"} {
		if !ValidAppID(ok) {
			t.Errorf("app %q rejected", ok)
		}
	}
	for _, bad := range []string{"", "a", "1app", "App", "a_b", "a/b", "..", strings.Repeat("a", 33)} {
		if ValidAppID(bad) {
			t.Errorf("app %q accepted", bad)
		}
	}
	for _, ok := range []string{"android", "win-x64", "linux_arm64", "0s"} {
		if !ValidPlatform(ok) {
			t.Errorf("platform %q rejected", ok)
		}
	}
	for _, bad := range []string{"", "-x", "A", "a.b", "a/b", strings.Repeat("a", 25)} {
		if ValidPlatform(bad) {
			t.Errorf("platform %q accepted", bad)
		}
	}
	for _, ok := range []string{"stable", "beta", "nightly-2"} {
		if !ValidChannel(ok) {
			t.Errorf("channel %q rejected", ok)
		}
	}
	for _, bad := range []string{"", "1beta", "Beta", "a b", strings.Repeat("a", 17)} {
		if ValidChannel(bad) {
			t.Errorf("channel %q accepted", bad)
		}
	}
}

func TestKeyFiles(t *testing.T) {
	path := filepath.Join(t.TempDir(), "k")
	pub, err := GenerateKeyFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if st, _ := os.Stat(path); st.Mode().Perm() != 0o600 {
		t.Fatalf("key file mode %v", st.Mode().Perm())
	}
	if _, err := GenerateKeyFile(path); err == nil {
		t.Fatal("existing key file was overwritten")
	}
	priv, err := LoadPrivateKey(path)
	if err != nil {
		t.Fatal(err)
	}
	if !priv.Public().(ed25519.PublicKey).Equal(pub) {
		t.Fatal("loaded key differs from generated key")
	}
	parsed, err := ParsePublicKey(EncodePublicKey(pub))
	if err != nil || !parsed.Equal(pub) {
		t.Fatalf("public key round trip: %v", err)
	}
	if _, err := ParsePublicKey("zzz"); err == nil {
		t.Fatal("garbage public key accepted")
	}
	bad := filepath.Join(t.TempDir(), "bad")
	_ = os.WriteFile(bad, []byte("nope"), 0o600)
	if _, err := LoadPrivateKey(bad); err == nil {
		t.Fatal("garbage private key accepted")
	}
}

func TestErrorMapping(t *testing.T) {
	for _, code := range []string{CodeInvalid, CodeNotFound, CodeUnauthorized, CodeForbidden, CodeConflict, CodeTooLarge, CodeUnavailable} {
		if got := CodeFromStatus(HTTPStatus(code)); got != code {
			t.Errorf("%s -> %d -> %s", code, HTTPStatus(code), got)
		}
	}
	if HTTPStatus(CodeInternal) != 500 || HTTPStatus("weird") != 500 {
		t.Fatal("unknown codes must be 500")
	}
	if e := AsError(nil); e != nil {
		t.Fatal("AsError(nil) must be nil")
	}
	if e := AsError(os.ErrNotExist); e.Code != CodeInternal {
		t.Fatalf("plain error became %q", e.Code)
	}
}
