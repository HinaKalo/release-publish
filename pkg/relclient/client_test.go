package relclient_test

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"relhub/pkg/relclient"
	"relhub/pkg/relproto"
)

func payload(seed int) []byte {
	return bytes.Repeat([]byte(fmt.Sprintf("<%03d-0123456789>", seed)), 20000) // ~340 KB, distinct per seed
}

func sha(b []byte) string { h := sha256.Sum256(b); return hex.EncodeToString(h[:]) }

func codeOf(err error) string {
	var e *relproto.Error
	if errors.As(err, &e) {
		return e.Code
	}
	return ""
}

var tgt = relclient.Target{App: "demo", Platform: "android"}

func TestNewValidatesBaseURL(t *testing.T) {
	for _, bad := range []string{"", "host:8080", "ftp://host", "http://", "/release", "://x"} {
		if _, err := relclient.New(bad); err == nil {
			t.Errorf("%q accepted", bad)
		}
	}
	c, err := relclient.New("https://host/release//")
	if err != nil || c.BaseURL() != "https://host/release" {
		t.Fatalf("%v %v", c, err)
	}
}

func TestCheckVerifiesAndDerivesTheVerdict(t *testing.T) {
	r := newRig(t, rigConfig{}, rigOptions{}, nil)
	r.seed("demo", "android", 1, 2)
	c := r.client()

	u, err := c.Check(context.Background(), tgt, 1)
	if err != nil {
		t.Fatal(err)
	}
	if !u.UpdateAvailable || u.Mandatory || u.Manifest.VersionCode != 2 || u.CurrentVersionCode != 1 || u.DownloadPath != "v1/apps/demo/android/releases/2/download" {
		t.Fatalf("%+v", u)
	}
	u, _ = c.Check(context.Background(), tgt, 2)
	if u.UpdateAvailable {
		t.Fatalf("up to date: %+v", u)
	}
	if _, err := c.Check(context.Background(), relclient.Target{App: "demo", Platform: "ios"}, 1); codeOf(err) != relproto.CodeNotFound {
		t.Fatalf("not found expected: %v", err)
	}
	if _, err := c.Check(context.Background(), relclient.Target{App: "demo", Platform: "android", Channel: "beta"}, 1); codeOf(err) != relproto.CodeNotFound {
		t.Fatalf("not found expected: %v", err)
	}

	// Forced minimum: mandatory is derived from the signed manifest.
	if _, err := r.svc.SetMin(adminP, relproto.SetMinParams{App: "demo", Platform: "android", Channel: "stable", MinVersionCode: 2}); err != nil {
		t.Fatal(err)
	}
	u, _ = c.Check(context.Background(), tgt, 1)
	if !u.Mandatory {
		t.Fatalf("%+v", u)
	}

	m, err := c.Latest(context.Background(), tgt)
	if err != nil || m.VersionCode != 2 {
		t.Fatalf("%+v %v", m, err)
	}
	info, err := c.Info(context.Background())
	if err != nil || len(info.Keys) != 1 {
		t.Fatalf("%+v %v", info, err)
	}
	apps, err := c.Apps(context.Background())
	if err != nil || len(apps) != 1 {
		t.Fatalf("%+v %v", apps, err)
	}
	if a, err := c.App(context.Background(), "demo"); err != nil || a.ID != "demo" {
		t.Fatalf("%+v %v", a, err)
	}
	list, next, err := c.Releases(context.Background(), "demo", "android", 1, 0, false)
	if err != nil || len(list) != 1 || next != 2 {
		t.Fatalf("%+v %d %v", list, next, err)
	}
}

func TestUntrustedOrTamperedManifestsAreRejected(t *testing.T) {
	// A man in the middle that flips the unsigned fields and, in other
	// scenarios, swaps or edits the signed manifest.
	var mode atomic.Value
	mode.Store("flip")
	r := newRig(t, rigConfig{}, rigOptions{}, func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
			if !strings.HasSuffix(req.URL.Path, "/check") {
				next.ServeHTTP(w, req)
				return
			}
			rec := httptest.NewRecorder()
			next.ServeHTTP(rec, req)
			var body map[string]any
			_ = json.Unmarshal(rec.Body.Bytes(), &body)
			switch mode.Load() {
			case "flip": // lie about the verdict only
				body["updateAvailable"] = false
				body["mandatory"] = false
			case "edit": // change a signed field
				body["manifest"].(map[string]any)["sha256"] = strings.Repeat("a", 64)
			case "swap": // a validly signed manifest of another app
				body["manifest"].(map[string]any)["app"] = "other"
			}
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(body)
		})
	})
	r.seed("demo", "android", 1, 2)
	if _, err := r.svc.SetMin(adminP, relproto.SetMinParams{App: "demo", Platform: "android", Channel: "stable", MinVersionCode: 2}); err != nil {
		t.Fatal(err)
	}
	c := r.client()

	u, err := c.Check(context.Background(), tgt, 1)
	if err != nil || !u.UpdateAvailable || !u.Mandatory {
		t.Fatalf("a lying verdict must be recomputed from the signed manifest: %+v %v", u, err)
	}
	mode.Store("edit")
	if _, err := c.Check(context.Background(), tgt, 1); err == nil {
		t.Fatal("edited manifest accepted")
	}
	mode.Store("swap")
	if _, err := c.Check(context.Background(), tgt, 1); err == nil {
		t.Fatal("manifest of another app accepted")
	}
	mode.Store("flip")
	// A client that pinned a different key refuses everything.
	other, _, _ := ed25519.GenerateKey(nil)
	strict, _ := relclient.New(r.url(), relclient.WithTrustedKeys(other))
	if _, err := strict.Check(context.Background(), tgt, 1); err == nil {
		t.Fatal("manifest signed by an unpinned key accepted")
	}
	// Without pinned keys the shape is still checked.
	lax, _ := relclient.New(r.url())
	if u, err := lax.Check(context.Background(), tgt, 1); err != nil || !u.UpdateAvailable {
		t.Fatalf("%+v %v", u, err)
	}
}

func TestDownloadVerifiesAndMovesIntoPlace(t *testing.T) {
	r := newRig(t, rigConfig{}, rigOptions{}, nil)
	pk := r.seed("demo", "android", 1)
	c := r.client()
	u, _ := c.Check(context.Background(), tgt, 0)

	dest := filepath.Join(t.TempDir(), "update.apk")
	var calls, last, total int64
	err := c.Download(context.Background(), *u.Manifest, dest, &relclient.DownloadOptions{Progress: func(done, tot int64) {
		if done < last {
			t.Errorf("progress went backwards: %d after %d", done, last)
		}
		last, total = done, tot
		calls++
	}})
	if err != nil {
		t.Fatal(err)
	}
	got, _ := os.ReadFile(dest)
	if !bytes.Equal(got, pk[1]) || last != int64(len(pk[1])) || total != last || calls < 2 {
		t.Fatalf("content ok=%v progress %d/%d in %d calls", bytes.Equal(got, pk[1]), last, total, calls)
	}
	if _, err := os.Stat(dest + ".part"); !os.IsNotExist(err) {
		t.Fatal("part file left behind")
	}
	// Already complete: no request is made (the server is gone).
	r.srv.Close()
	if err := c.Download(context.Background(), *u.Manifest, dest, nil); err != nil {
		t.Fatalf("a verified file at dest must satisfy Download: %v", err)
	}
}

func TestDownloadResumesAfterInterruption(t *testing.T) {
	var downloads, ranged atomic.Int32
	r := newRig(t, rigConfig{}, rigOptions{}, func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
			if !strings.HasSuffix(req.URL.Path, "/download") {
				next.ServeHTTP(w, req)
				return
			}
			n := downloads.Add(1)
			if req.Header.Get("Range") != "" {
				ranged.Add(1)
			}
			if n == 1 { // cut the first transfer after 100 KB
				next.ServeHTTP(&cutWriter{ResponseWriter: w, left: 100 << 10}, req)
				return
			}
			next.ServeHTTP(w, req)
		})
	})
	pk := r.seed("demo", "android", 1)
	c := r.client()
	u, _ := c.Check(context.Background(), tgt, 0)
	dest := filepath.Join(t.TempDir(), "u.apk")
	if err := c.Download(context.Background(), *u.Manifest, dest, &relclient.DownloadOptions{RetryWait: 10 * time.Millisecond}); err != nil {
		t.Fatal(err)
	}
	got, _ := os.ReadFile(dest)
	if !bytes.Equal(got, pk[1]) {
		t.Fatal("content differs after resume")
	}
	if downloads.Load() != 2 || ranged.Load() != 1 {
		t.Fatalf("downloads=%d ranged=%d: the second request must resume with a Range", downloads.Load(), ranged.Load())
	}
}

// cutWriter writes `left` bytes and then aborts the connection.
type cutWriter struct {
	http.ResponseWriter
	left int
}

func (c *cutWriter) Write(b []byte) (int, error) {
	if len(b) > c.left {
		n, _ := c.ResponseWriter.Write(b[:c.left])
		c.left -= n
		if f, ok := c.ResponseWriter.(http.Flusher); ok {
			f.Flush()
		}
		panic(http.ErrAbortHandler)
	}
	c.left -= len(b)
	return c.ResponseWriter.Write(b)
}

func TestDownloadResumesFromAnEarlierRun(t *testing.T) {
	r := newRig(t, rigConfig{}, rigOptions{}, nil)
	pk := r.seed("demo", "android", 1)
	c := r.client()
	u, _ := c.Check(context.Background(), tgt, 0)
	dest := filepath.Join(t.TempDir(), "u.apk")
	// A previous process left the first third behind.
	if err := os.WriteFile(dest+".part", pk[1][:len(pk[1])/3], 0o644); err != nil {
		t.Fatal(err)
	}
	var first int64 = -1
	err := c.Download(context.Background(), *u.Manifest, dest, &relclient.DownloadOptions{Progress: func(done, _ int64) {
		if first < 0 {
			first = done
		}
	}})
	if err != nil {
		t.Fatal(err)
	}
	if got, _ := os.ReadFile(dest); !bytes.Equal(got, pk[1]) {
		t.Fatal("content differs")
	}
	if first <= int64(len(pk[1])/3) {
		t.Fatalf("progress should start above the resumed offset, first report %d", first)
	}
}

func TestDownloadRestartsWhenServerIgnoresRange(t *testing.T) {
	r := newRig(t, rigConfig{}, rigOptions{}, func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
			req.Header.Del("Range") // a proxy that does not support ranges answers 200
			req.Header.Del("If-Range")
			next.ServeHTTP(w, req)
		})
	})
	pk := r.seed("demo", "android", 1)
	c := r.client()
	u, _ := c.Check(context.Background(), tgt, 0)
	dest := filepath.Join(t.TempDir(), "u.apk")
	_ = os.WriteFile(dest+".part", pk[1][:5000], 0o644)
	if err := c.Download(context.Background(), *u.Manifest, dest, nil); err != nil {
		t.Fatal(err)
	}
	if got, _ := os.ReadFile(dest); !bytes.Equal(got, pk[1]) {
		t.Fatal("a 200 in answer to a Range must replace the partial file, not append to it")
	}
}

func TestDownloadRejectsWrongContent(t *testing.T) {
	r := newRig(t, rigConfig{}, rigOptions{}, nil)
	pk := r.seed("demo", "android", 1)
	c := r.client()
	u, _ := c.Check(context.Background(), tgt, 0)
	dir := t.TempDir()
	dest := filepath.Join(dir, "u.apk")

	// A corrupt leftover of the right size: caught by the final check, removed.
	corrupt := bytes.Repeat([]byte("x"), len(pk[1]))
	_ = os.WriteFile(dest+".part", corrupt, 0o644)
	err := c.Download(context.Background(), *u.Manifest, dest, nil)
	if !errors.Is(err, relclient.ErrChecksum) {
		t.Fatalf("expected ErrChecksum, got %v", err)
	}
	if _, e := os.Stat(dest); !os.IsNotExist(e) {
		t.Fatal("a corrupt package reached dest")
	}
	if _, e := os.Stat(dest + ".part"); !os.IsNotExist(e) {
		t.Fatal("the corrupt partial file was kept")
	}
	// The next attempt starts clean and works.
	if err := c.Download(context.Background(), *u.Manifest, dest, nil); err != nil {
		t.Fatal(err)
	}

	// A manifest whose hash is wrong (but validly shaped): the server's own
	// X-Content-SHA256 header gives it away before the transfer.
	bad := *u.Manifest
	bad.SHA256 = strings.Repeat("0", 64)
	lax, _ := relclient.New(r.url())
	dest2 := filepath.Join(dir, "u2.apk")
	if err := lax.Download(context.Background(), bad, dest2, nil); !errors.Is(err, relclient.ErrChecksum) {
		t.Fatalf("expected ErrChecksum, got %v", err)
	}
	if _, e := os.Stat(dest2); !os.IsNotExist(e) {
		t.Fatal("package of a wrong manifest reached dest")
	}
	// A tampered manifest never gets as far as a request when keys are pinned.
	if err := c.Download(context.Background(), bad, dest2, nil); err == nil {
		t.Fatal("tampered manifest accepted by a pinning client")
	}
}

func TestDownloadErrorsAndRetries(t *testing.T) {
	var fails atomic.Int32
	var requests atomic.Int32
	r := newRig(t, rigConfig{}, rigOptions{}, func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
			if strings.HasSuffix(req.URL.Path, "/download") {
				requests.Add(1)
				if fails.Add(-1) >= 0 {
					http.Error(w, "upstream trouble", http.StatusBadGateway)
					return
				}
			}
			next.ServeHTTP(w, req)
		})
	})
	pk := r.seed("demo", "android", 1)
	c := r.client()
	u, _ := c.Check(context.Background(), tgt, 0)
	dir := t.TempDir()
	fast := &relclient.DownloadOptions{RetryWait: time.Millisecond}

	fails.Store(2)
	requests.Store(0)
	if err := c.Download(context.Background(), *u.Manifest, filepath.Join(dir, "a"), fast); err != nil {
		t.Fatal(err)
	}
	if requests.Load() != 3 {
		t.Fatalf("2 failures then success should take 3 requests, took %d", requests.Load())
	}
	if got, _ := os.ReadFile(filepath.Join(dir, "a")); !bytes.Equal(got, pk[1]) {
		t.Fatal("content")
	}

	fails.Store(100)
	requests.Store(0)
	err := c.Download(context.Background(), *u.Manifest, filepath.Join(dir, "b"), &relclient.DownloadOptions{Retries: 2, RetryWait: time.Millisecond})
	if err == nil || requests.Load() != 3 {
		t.Fatalf("Retries=2 means 3 requests in total; got %d requests, err=%v", requests.Load(), err)
	}
	requests.Store(0)
	err = c.Download(context.Background(), *u.Manifest, filepath.Join(dir, "c"), &relclient.DownloadOptions{Retries: -1})
	if err == nil || requests.Load() != 1 {
		t.Fatalf("Retries<0 means no retry; got %d requests, err=%v", requests.Load(), err)
	}

	// A 404 is final: no retries.
	fails.Store(0)
	requests.Store(0)
	missing := *u.Manifest
	missing.VersionCode = 5 // validly shaped, but no such release; pinning is off for this client
	lax, _ := relclient.New(r.url())
	err = lax.Download(context.Background(), missing, filepath.Join(dir, "d"), fast)
	if codeOf(err) != relproto.CodeNotFound || requests.Load() != 1 {
		t.Fatalf("404: %d requests, %v", requests.Load(), err)
	}

	// Cancelling stops quickly.
	fails.Store(1 << 20)
	ctx, cancel := context.WithTimeout(context.Background(), 150*time.Millisecond)
	defer cancel()
	start := time.Now()
	err = c.Download(ctx, *u.Manifest, filepath.Join(dir, "e"), &relclient.DownloadOptions{Retries: 1000, RetryWait: 20 * time.Millisecond})
	if err == nil || time.Since(start) > 3*time.Second {
		t.Fatalf("cancel: %v after %v", err, time.Since(start))
	}
}

func TestWatchAndWatchLoop(t *testing.T) {
	var flaky atomic.Int32
	r := newRig(t, rigConfig{}, rigOptions{}, func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
			if strings.HasSuffix(req.URL.Path, "/watch") && flaky.Add(-1) >= 0 {
				http.Error(w, "restarting", http.StatusServiceUnavailable)
				return
			}
			next.ServeHTTP(w, req)
		})
	})
	r.seed("demo", "android", 1)
	c := r.client()

	// One poll: nothing newer → nil, nil.
	res, err := c.Watch(context.Background(), tgt, 1, 200*time.Millisecond)
	if res != nil || err != nil {
		t.Fatalf("%+v %v", res, err)
	}
	// One poll woken by a publish.
	done := make(chan *relproto.CheckResult, 1)
	go func() {
		res, err := c.Watch(context.Background(), tgt, 1, 20*time.Second)
		if err != nil {
			t.Error(err)
		}
		done <- res
	}()
	time.Sleep(150 * time.Millisecond)
	r.seed("demo", "android", 2)
	select {
	case res := <-done:
		if res == nil || !res.UpdateAvailable || res.Manifest.VersionCode != 2 {
			t.Fatalf("%+v", res)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("watch not woken")
	}

	// The loop: survives two 503s, then sees releases 3 and 4 in order and
	// ends on the callback's error.
	flaky.Store(2)
	stop := errors.New("enough")
	seen := make(chan int64, 8)
	loopErr := make(chan error, 1)
	fast, _ := relclient.New(r.url(), relclient.WithTrustedKeys(r.trusted...), relclient.WithRetryPause(20*time.Millisecond, 100*time.Millisecond))
	go func() {
		loopErr <- fast.WatchLoop(context.Background(), tgt, 2, func(u *relproto.CheckResult) error {
			seen <- u.Manifest.VersionCode
			if u.Manifest.VersionCode == 4 {
				return stop
			}
			return nil
		})
	}()
	time.Sleep(500 * time.Millisecond) // the two 503s are long over; the loop is parked in a watch
	r.seed("demo", "android", 3)
	if v := <-seen; v != 3 {
		t.Fatalf("first release seen: %d", v)
	}
	r.seed("demo", "android", 4)
	select {
	case err := <-loopErr:
		if err != stop || len(seen) != 1 {
			t.Fatalf("loop ended with %v, seen backlog %d", err, len(seen))
		}
	case <-time.After(15 * time.Second):
		t.Fatal("WatchLoop did not finish")
	}

	// Protocol errors end the loop; cancellation ends it with the context error.
	bogus := relclient.Target{App: "ghost", Platform: "android"}
	if err := c.WatchLoop(context.Background(), bogus, 0, func(*relproto.CheckResult) error { return nil }); codeOf(err) != relproto.CodeNotFound {
		t.Fatalf("unknown app should end the loop: %v", err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
	defer cancel()
	if err := c.WatchLoop(ctx, tgt, 99, func(*relproto.CheckResult) error { return nil }); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("%v", err)
	}
}

func TestPublish(t *testing.T) {
	r := newRig(t, rigConfig{MaxUpload: 8 << 20}, rigOptions{}, nil)
	if _, err := r.svc.CreateApp(adminP, relproto.CreateAppParams{ID: "demo", Name: "Demo"}); err != nil {
		t.Fatal(err)
	}
	admin := r.adminClient()
	ctx := context.Background()

	dir := t.TempDir()
	pkg := filepath.Join(dir, "app-release.apk")
	content := payload(7)
	_ = os.WriteFile(pkg, content, 0o644)

	var sent int64
	res, err := admin.Publish(ctx, relclient.PublishRequest{
		App: "demo", Platform: "android", VersionCode: 7, VersionName: "1.0.7", Notes: "first\nsecond", Path: pkg,
		StoredName: "demo-1.0.7-android.apk", Progress: func(n int64) { sent = n },
	})
	if err != nil {
		t.Fatal(err)
	}
	if res.Release.File != "demo-1.0.7-android.apk" || res.Release.SHA256 != sha(content) || res.Release.Notes != "first\nsecond" ||
		res.Manifest == nil || res.Manifest.Channel != "stable" || sent != int64(len(content)) {
		t.Fatalf("%+v sent=%d", res, sent)
	}
	// What was published is what an app receives.
	u, _ := r.client().Check(ctx, tgt, 0)
	dest := filepath.Join(dir, "down.apk")
	if err := r.client().Download(ctx, *u.Manifest, dest, nil); err != nil {
		t.Fatal(err)
	}
	if got, _ := os.ReadFile(dest); !bytes.Equal(got, content) {
		t.Fatal("round trip differs")
	}

	// From a reader, on a beta channel, forced.
	res, err = admin.Publish(ctx, relclient.PublishRequest{
		App: "demo", Platform: "android", VersionCode: 8, VersionName: "1.1.0-beta", Channel: "beta", Force: true,
		File: strings.NewReader("beta package"), FileName: "beta.apk",
	})
	if err != nil || res.Manifest.Channel != "beta" || res.Manifest.MinVersionCode != 8 || res.Release.File != "beta.apk" {
		t.Fatalf("%+v %v", res, err)
	}
	// Upload only.
	res, err = admin.Publish(ctx, relclient.PublishRequest{
		App: "demo", Platform: "android", VersionCode: 9, VersionName: "1.1.1", NoChannel: true, File: strings.NewReader("draft"), FileName: "d.apk",
	})
	if err != nil || res.Manifest != nil {
		t.Fatalf("%+v %v", res, err)
	}
	if m, err := admin.Promote(ctx, relproto.PromoteParams{App: "demo", Platform: "android", Channel: "stable", VersionCode: 9}); err != nil || m.VersionCode != 9 {
		t.Fatalf("%+v %v", m, err)
	}

	// Rejections arrive as proper errors, with a large package too: the check
	// before the transfer and Expect: 100-continue keep the reason from being
	// swallowed by a reset connection.
	big := bytes.Repeat([]byte("B"), 3<<20)
	bigPath := filepath.Join(dir, "big.apk")
	_ = os.WriteFile(bigPath, big, 0o644)
	req := relclient.PublishRequest{App: "demo", Platform: "android", VersionCode: 10, VersionName: "2", Path: bigPath}

	if _, err := r.client().Publish(ctx, req); codeOf(err) != relproto.CodeUnauthorized {
		t.Fatalf("anonymous: %v", err)
	}
	wrong := r.client(relclient.WithToken("rl_nope"))
	if _, err := wrong.Publish(ctx, req); codeOf(err) != relproto.CodeUnauthorized {
		t.Fatalf("wrong token: %v", err)
	}
	skip := req
	skip.SkipPreflight = true
	if _, err := wrong.Publish(ctx, skip); codeOf(err) != relproto.CodeUnauthorized {
		t.Fatalf("wrong token without preflight: %v", err)
	}
	low := req
	low.VersionCode = 9
	if _, err := admin.Publish(ctx, low); codeOf(err) != relproto.CodeConflict {
		t.Fatalf("stale versionCode: %v", err)
	}
	low.SkipPreflight = true
	if _, err := admin.Publish(ctx, low); err == nil {
		t.Fatal("stale versionCode accepted by the server")
	}
	tooBig := req
	tooBig.File, tooBig.Path, tooBig.FileName = bytes.NewReader(bytes.Repeat([]byte("Z"), 9<<20)), "", "z.apk"
	if _, err := admin.Publish(ctx, tooBig); err == nil {
		t.Fatal("oversized package accepted")
	}
	if _, err := admin.Publish(ctx, relclient.PublishRequest{App: "ghost", Platform: "android", VersionCode: 1, VersionName: "1", File: strings.NewReader("x"), FileName: "x.apk"}); codeOf(err) != relproto.CodeNotFound {
		t.Fatalf("unknown app: %v", err)
	}
	if _, err := admin.Publish(ctx, relclient.PublishRequest{App: "demo", Platform: "android", VersionCode: 10, VersionName: "1"}); err == nil {
		t.Fatal("publish without a package accepted")
	}
	if _, err := admin.Publish(ctx, relclient.PublishRequest{App: "demo", Platform: "android", VersionCode: 10, VersionName: "1", Path: filepath.Join(dir, "missing.apk")}); err == nil {
		t.Fatal("publish of a missing file accepted")
	}
	// After all that, version 10 is still free.
	if _, err := admin.Publish(ctx, req); err != nil {
		t.Fatalf("version 10 should have been publishable: %v", err)
	}
}

func TestScopedTokenPublishesOnlyItsApp(t *testing.T) {
	r := newRig(t, rigConfig{}, rigOptions{}, nil)
	for _, id := range []string{"alpha", "beta"} {
		if _, err := r.svc.CreateApp(adminP, relproto.CreateAppParams{ID: id}); err != nil {
			t.Fatal(err)
		}
	}
	ctx := context.Background()
	tok, err := r.adminClient().CreateToken(ctx, relproto.CreateTokenParams{Name: "ci", Apps: []string{"alpha"}})
	if err != nil {
		t.Fatal(err)
	}
	ci := r.client(relclient.WithToken(tok.Token))
	mk := func(app string) relclient.PublishRequest {
		return relclient.PublishRequest{App: app, Platform: "android", VersionCode: 1, VersionName: "1", File: strings.NewReader("x"), FileName: "x.apk"}
	}
	if _, err := ci.Publish(ctx, mk("alpha")); err != nil {
		t.Fatal(err)
	}
	if _, err := ci.Publish(ctx, mk("beta")); codeOf(err) != relproto.CodeForbidden {
		t.Fatalf("%v", err)
	}
	if _, err := ci.CreateApp(ctx, relproto.CreateAppParams{ID: "gamma"}); codeOf(err) != relproto.CodeForbidden {
		t.Fatalf("%v", err)
	}
	if _, err := ci.Stats(ctx, ""); codeOf(err) != relproto.CodeForbidden {
		t.Fatalf("%v", err)
	}
	tokens, err := r.adminClient().Tokens(ctx)
	if err != nil || len(tokens) != 1 {
		t.Fatalf("%+v %v", tokens, err)
	}
	if err := r.adminClient().RevokeToken(ctx, tokens[0].ID); err != nil {
		t.Fatal(err)
	}
	if _, err := ci.Stats(ctx, "alpha"); codeOf(err) != relproto.CodeUnauthorized {
		t.Fatalf("%v", err)
	}
}

func TestManagementCalls(t *testing.T) {
	r := newRig(t, rigConfig{}, rigOptions{}, nil)
	ctx := context.Background()
	admin := r.adminClient()
	if _, err := admin.CreateApp(ctx, relproto.CreateAppParams{ID: "demo", Name: "Demo"}); err != nil {
		t.Fatal(err)
	}
	name := "Renamed"
	if a, err := admin.UpdateApp(ctx, relproto.UpdateAppParams{App: "demo", Name: &name}); err != nil || a.Name != "Renamed" {
		t.Fatalf("%+v %v", a, err)
	}
	r.seed("demo", "android", 1, 2, 3)
	if m, err := admin.SetMin(ctx, relproto.SetMinParams{App: "demo", Platform: "android", Channel: "stable", MinVersionCode: 2}); err != nil || m.MinVersionCode != 2 {
		t.Fatalf("%+v %v", m, err)
	}
	if m, err := admin.Promote(ctx, relproto.PromoteParams{App: "demo", Platform: "android", Channel: "stable", VersionCode: 2}); err != nil || m.VersionCode != 2 {
		t.Fatalf("%+v %v", m, err)
	}
	if rel, err := admin.Yank(ctx, relproto.YankParams{App: "demo", Platform: "android", VersionCode: 3, Reason: "bad"}); err != nil || !rel.Yanked {
		t.Fatalf("%+v %v", rel, err)
	}
	var restored relproto.Release
	restored, err := admin.Unyank(ctx, relproto.YankParams{App: "demo", Platform: "android", VersionCode: 3})
	if err != nil || restored.Yanked {
		t.Fatalf("%+v %v", restored, err)
	}
	r.client().Check(ctx, tgt, 0)
	st, err := admin.Stats(ctx, "demo")
	if err != nil || st.Apps["demo"]["android"].Checks["stable/0"] != 1 {
		t.Fatalf("%+v %v", st, err)
	}
}

func TestCallJSONRPC(t *testing.T) {
	r := newRig(t, rigConfig{}, rigOptions{}, nil)
	r.seed("demo", "android", 1, 2)
	c := r.client()
	ctx := context.Background()

	var res relproto.CheckResult
	if err := c.Call(ctx, "update.check", relproto.CheckParams{App: "demo", Platform: "android", VersionCode: 1}, &res); err != nil {
		t.Fatal(err)
	}
	if !res.UpdateAvailable || res.Manifest.VersionCode != 2 || res.Manifest.Verify(r.trusted) != nil {
		t.Fatalf("%+v", res)
	}
	err := c.Call(ctx, "update.check", relproto.CheckParams{App: "ghost", Platform: "android"}, &res)
	if codeOf(err) != relproto.CodeNotFound {
		t.Fatalf("%v", err)
	}
	if err := c.Call(ctx, "nope", nil, nil); codeOf(err) != relproto.CodeInvalid {
		t.Fatalf("unknown method: %v", err)
	}
	if err := c.Call(ctx, "app.create", relproto.CreateAppParams{ID: "zzz"}, nil); codeOf(err) != relproto.CodeUnauthorized {
		t.Fatalf("%v", err)
	}
	if err := r.adminClient().Call(ctx, "app.create", relproto.CreateAppParams{ID: "zzz"}, nil); err != nil {
		t.Fatal(err)
	}
	var methods []relproto.MethodInfo
	if err := c.Call(ctx, "rpc.discover", nil, &methods); err != nil || len(methods) < 15 {
		t.Fatalf("%d %v", len(methods), err)
	}
	var wait *relproto.CheckResult
	if err := c.Call(ctx, "update.wait", relproto.WaitParams{CheckParams: relproto.CheckParams{App: "demo", Platform: "android", VersionCode: 2}, WaitSeconds: 0.2}, &wait); err != nil || wait != nil {
		t.Fatalf("%+v %v", wait, err)
	}
}

func TestWorksBehindAPathPrefix(t *testing.T) {
	var mu sync.Mutex
	var seen []string
	r := newRig(t, rigConfig{}, rigOptions{Prefix: "/release"}, func(next http.Handler) http.Handler {
		// A reverse proxy that keeps its mount point in the path.
		return http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
			mu.Lock()
			seen = append(seen, req.URL.Path)
			mu.Unlock()
			if !strings.HasPrefix(req.URL.Path, "/release/") {
				http.NotFound(w, req)
				return
			}
			next.ServeHTTP(w, req)
		})
	})
	r.seed("demo", "android", 1)
	c, _ := relclient.New(r.url()+"/release", relclient.WithTrustedKeys(r.trusted...))
	u, err := c.Check(context.Background(), tgt, 0)
	if err != nil {
		t.Fatal(err)
	}
	dest := filepath.Join(t.TempDir(), "u")
	if err := c.Download(context.Background(), *u.Manifest, dest, nil); err != nil {
		t.Fatal(err)
	}
	mu.Lock()
	defer mu.Unlock()
	for _, p := range seen {
		if !strings.HasPrefix(p, "/release/v1/") {
			t.Errorf("request escaped the prefix: %s", p)
		}
	}
}

func TestErrorsWithoutJSONBody(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/v1/info":
			http.Error(w, "bad gateway from the proxy", http.StatusBadGateway)
		case "/v1/apps":
			w.WriteHeader(http.StatusNotFound)
		default:
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte("<html>not json</html>"))
		}
	}))
	defer srv.Close()
	c, _ := relclient.New(srv.URL)
	if _, err := c.Info(context.Background()); codeOf(err) != relproto.CodeUnavailable || !strings.Contains(err.Error(), "bad gateway") {
		t.Fatalf("%v", err)
	}
	if _, err := c.Apps(context.Background()); codeOf(err) != relproto.CodeNotFound {
		t.Fatalf("%v", err)
	}
	if _, err := c.App(context.Background(), "x"); err == nil {
		t.Fatal("garbage answer accepted")
	}
}
