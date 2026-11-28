package relclient_test

import (
	"context"
	"errors"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"relhub/pkg/relclient"
	"relhub/pkg/relproto"
)

// twin starts a second server that signs with the same key as r and publishes
// the same releases: what a mirror looks like to a client.
func twin(t *testing.T, r *rig, wrap func(http.Handler) http.Handler, codes ...int) *rig {
	t.Helper()
	dir := t.TempDir()
	if err := os.MkdirAll(filepath.Join(dir, "keys"), 0o700); err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(filepath.Join(r.dir, "keys", "signing.ed25519"))
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "keys", "signing.ed25519"), raw, 0o600); err != nil {
		t.Fatal(err)
	}
	b := newRigAt(t, dir, rigConfig{}, rigOptions{}, wrap)
	b.seed("demo", "android", codes...)
	return b
}

func TestFallbackWhenPrimaryIsDown(t *testing.T) {
	a := newRig(t, rigConfig{}, rigOptions{}, nil)
	a.seed("demo", "android", 1, 2)
	b := twin(t, a, nil, 1, 2)
	c := a.client(relclient.WithFallbackURLs(b.url()))
	a.srv.Close() // the primary host goes away

	res, err := c.Check(context.Background(), tgt, 1)
	if err != nil {
		t.Fatal(err)
	}
	if !res.UpdateAvailable || res.Manifest.VersionCode != 2 {
		t.Fatalf("got %+v", res)
	}
	if c.ActiveURL() != b.url() {
		t.Errorf("ActiveURL = %s, want the fallback %s", c.ActiveURL(), b.url())
	}
	if c.BaseURL() != a.url() {
		t.Errorf("BaseURL changed to %s", c.BaseURL())
	}

	// the package comes from the fallback too, verified against the pinned key and SHA-256
	dest := filepath.Join(t.TempDir(), "update.bin")
	if err := c.Download(context.Background(), *res.Manifest, dest, nil); err != nil {
		t.Fatal(err)
	}
	got, _ := os.ReadFile(dest)
	if sha(got) != res.Manifest.SHA256 {
		t.Error("downloaded package does not match the manifest")
	}
}

func TestFallbackOn5xxAndStickyUntilFailback(t *testing.T) {
	var broken atomic.Bool
	broken.Store(true)
	var primaryHits, mirrorHits atomic.Int32
	a := newRig(t, rigConfig{}, rigOptions{}, func(h http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			primaryHits.Add(1)
			if broken.Load() {
				http.Error(w, "bad gateway", http.StatusBadGateway) // what tailscale serve answers while the backend is down
				return
			}
			h.ServeHTTP(w, r)
		})
	})
	a.seed("demo", "android", 1, 2)
	b := twin(t, a, func(h http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { mirrorHits.Add(1); h.ServeHTTP(w, r) })
	}, 1, 2)
	c := a.client(relclient.WithFallbackURLs(b.url()), relclient.WithFailbackAfter(150*time.Millisecond))
	ctx := context.Background()

	if _, err := c.Latest(ctx, tgt); err != nil {
		t.Fatal(err)
	}
	if c.ActiveURL() != b.url() {
		t.Fatalf("not on the fallback after a 502")
	}
	// sticky: the next call goes straight to the fallback and does not touch the primary again
	p0 := primaryHits.Load()
	if _, err := c.Latest(ctx, tgt); err != nil {
		t.Fatal(err)
	}
	if primaryHits.Load() != p0 {
		t.Error("a second call still asked the broken primary first")
	}

	// the primary recovers; after the failback time the client returns to it
	broken.Store(false)
	time.Sleep(200 * time.Millisecond)
	if _, err := c.Latest(ctx, tgt); err != nil {
		t.Fatal(err)
	}
	if c.ActiveURL() != a.url() {
		t.Errorf("ActiveURL = %s, want the primary again", c.ActiveURL())
	}
}

func TestFallbackNotTriedFor4xx(t *testing.T) {
	a := newRig(t, rigConfig{}, rigOptions{}, nil)
	a.seed("demo", "android", 1)
	var mirrorHits atomic.Int32
	b := twin(t, a, func(h http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { mirrorHits.Add(1); h.ServeHTTP(w, r) })
	}, 1)
	mirrorHits.Store(0)
	c := a.client(relclient.WithFallbackURLs(b.url()))

	_, err := c.Latest(context.Background(), relclient.Target{App: "demo", Platform: "nope"})
	if codeOf(err) != relproto.CodeNotFound {
		t.Fatalf("err = %v, want not_found", err)
	}
	if mirrorHits.Load() != 0 {
		t.Error("a 404 from the primary was retried on the fallback")
	}
	if c.ActiveURL() != a.url() {
		t.Error("a 404 moved the client to the fallback")
	}
}

func TestFallbackNeverMovesWrites(t *testing.T) {
	a := newRig(t, rigConfig{}, rigOptions{}, nil)
	b := twin(t, a, nil, 1)
	c := a.adminClient(relclient.WithFallbackURLs(b.url()))
	a.srv.Close()

	_, err := c.CreateApp(context.Background(), relproto.CreateAppParams{ID: "elsewhere", Name: "x"})
	if err == nil {
		t.Fatal("CreateApp succeeded with the primary down")
	}
	if _, aerr := b.svc.GetApp(relproto.AppRef{App: "elsewhere"}); aerr == nil {
		t.Error("the write was sent to the fallback")
	}
}

func TestFallbackAllDown(t *testing.T) {
	a := newRig(t, rigConfig{}, rigOptions{}, nil)
	a.seed("demo", "android", 1)
	b := twin(t, a, nil, 1)
	c := a.client(relclient.WithFallbackURLs(b.url()))
	a.srv.Close()
	b.srv.Close()
	if _, err := c.Latest(context.Background(), tgt); err == nil {
		t.Fatal("expected an error with every server down")
	}
}

func TestFallbackURLValidation(t *testing.T) {
	if _, err := relclient.New("http://127.0.0.1:1", relclient.WithFallbackURLs("ftp://x")); err == nil {
		t.Error("a bad fallback URL was accepted")
	}
	c, err := relclient.New("http://127.0.0.1:1/", relclient.WithFallbackURLs("http://127.0.0.1:1"))
	if err != nil {
		t.Fatal(err)
	}
	if c.ActiveURL() != "http://127.0.0.1:1" {
		t.Errorf("ActiveURL = %s", c.ActiveURL())
	}
}

// roundTripFunc lets a test decide what a request to a host gets.
type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

// A host that is switched off drops our packets: the connection attempt times
// out. That error is a "deadline exceeded" too, but the caller's context is
// alive, so the next server must be asked.
func TestFallbackOnDialTimeout(t *testing.T) {
	b := newRig(t, rigConfig{}, rigOptions{}, nil)
	b.seed("demo", "android", 1)
	dead := "http://10.255.255.1:18790/release"
	hc := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		if r.URL.Host == "10.255.255.1:18790" {
			return nil, &net.OpError{Op: "dial", Net: "tcp", Err: context.DeadlineExceeded}
		}
		return http.DefaultTransport.RoundTrip(r)
	})}
	c, err := relclient.New(dead, relclient.WithFallbackURLs(b.url()), relclient.WithHTTPClient(hc), relclient.WithTrustedKeys(b.trusted...))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := c.Latest(context.Background(), tgt); err != nil {
		t.Fatalf("a dial timeout on the primary did not fall back: %v", err)
	}
	if c.ActiveURL() != b.url() {
		t.Errorf("ActiveURL = %s", c.ActiveURL())
	}
}

// When the caller's own deadline ends the request, the other servers are not bothered.
func TestFallbackNotTriedWhenCallerGivesUp(t *testing.T) {
	var asked atomic.Int32
	hc := &http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
		asked.Add(1)
		<-r.Context().Done()
		return nil, r.Context().Err()
	})}
	c, err := relclient.New("http://primary.invalid/release", relclient.WithFallbackURLs("http://mirror.invalid/release"), relclient.WithHTTPClient(hc))
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Millisecond)
	defer cancel()
	_, err = c.Latest(ctx, tgt)
	if !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("err = %v, want the caller's deadline", err)
	}
	if asked.Load() != 1 {
		t.Errorf("%d servers were asked, want only the primary", asked.Load())
	}
}
