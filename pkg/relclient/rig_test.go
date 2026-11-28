package relclient_test

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ed25519"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/http/httputil"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"

	"relhub/pkg/relclient"
	"relhub/pkg/relproto"
)

// The tests run against the real server: the relhub binary from RELHUB_BIN,
// or built from this repository with `zig build`.

type rigConfig struct{ MaxUpload int64 }
type rigOptions struct{ Prefix string }

type publishMeta struct {
	App, Platform, VersionName, Notes, Channel string
	VersionCode                                int64
}

type rig struct {
	t       *testing.T
	dir     string
	svc     *facade
	admin   string
	trusted []ed25519.PublicKey
	srv     *httptest.Server
}

var (
	binOnce sync.Once
	binPath string
	binErr  error
)

func relhubBinary(t *testing.T) string {
	t.Helper()
	binOnce.Do(func() {
		if p := os.Getenv("RELHUB_BIN"); p != "" {
			binPath = p
			return
		}
		root, err := filepath.Abs(filepath.Join("..", ".."))
		if err != nil {
			binErr = err
			return
		}
		if _, err := exec.LookPath("zig"); err != nil {
			binErr = fmt.Errorf("set RELHUB_BIN or install zig: %w", err)
			return
		}
		cmd := exec.Command("zig", "build", "-Doptimize=ReleaseSafe")
		cmd.Dir = root
		if out, err := cmd.CombinedOutput(); err != nil {
			binErr = fmt.Errorf("zig build: %v\n%s", err, out)
			return
		}
		binPath = filepath.Join(root, "zig-out", "bin", "relhub")
		if runtime.GOOS == "windows" {
			binPath += ".exe"
		}
	})
	if binErr != nil {
		t.Skip(binErr)
	}
	return binPath
}

var listenRe = regexp.MustCompile(`msg=listening addr=127\.0\.0\.1:(\d+)`)

// newRig starts a real server; wrap, if set, sits in front of it.
func newRig(t *testing.T, cfg rigConfig, opt rigOptions, wrap func(http.Handler) http.Handler) *rig {
	t.Helper()
	return newRigAt(t, t.TempDir(), cfg, opt, wrap)
}

// newRigAt is newRig with a chosen data directory, so that a second server can
// be started on a copy of the first one's keys.
func newRigAt(t *testing.T, dir string, cfg rigConfig, opt rigOptions, wrap func(http.Handler) http.Handler) *rig {
	t.Helper()
	args := []string{"serve", "-addr", "127.0.0.1:0", "-data", dir, "-keep", "-1"}
	if opt.Prefix != "" {
		args = append(args, "-prefix", opt.Prefix)
	}
	if cfg.MaxUpload > 0 {
		args = append(args, "-max-size", fmt.Sprint(cfg.MaxUpload))
	}
	ctx, cancel := context.WithCancel(context.Background())
	cmd := exec.CommandContext(ctx, relhubBinary(t), args...)
	cmd.Env = append(os.Environ(), "RELHUB_PUBLIC_URL=")
	stderr, err := cmd.StderrPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { cancel(); _ = cmd.Wait() })
	portc := make(chan string, 1)
	go func() {
		sc := bufio.NewScanner(stderr)
		for sc.Scan() {
			if m := listenRe.FindStringSubmatch(sc.Text()); m != nil {
				select {
				case portc <- m[1]:
				default:
				}
			}
		}
	}()
	var port string
	select {
	case port = <-portc:
	case <-time.After(20 * time.Second):
		t.Fatal("relhub did not report its port")
	}
	target, _ := url.Parse("http://127.0.0.1:" + port)
	var h http.Handler = httputil.NewSingleHostReverseProxy(target)
	if wrap != nil {
		h = wrap(h)
	}
	srv := httptest.NewServer(h)
	t.Cleanup(srv.Close)

	raw, err := os.ReadFile(filepath.Join(dir, "admin.token"))
	if err != nil {
		t.Fatal(err)
	}
	admin := strings.TrimSpace(string(raw))
	direct := "http://127.0.0.1:" + port + opt.Prefix
	anon, err := relclient.New(direct)
	if err != nil {
		t.Fatal(err)
	}
	info, err := anon.Info(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	var trusted []ed25519.PublicKey
	for _, k := range info.Keys {
		pk, err := relproto.ParsePublicKey(k.PublicKey)
		if err != nil {
			t.Fatal(err)
		}
		trusted = append(trusted, pk)
	}
	adminClient, err := relclient.New(direct, relclient.WithToken(admin), relclient.WithTrustedKeys(trusted...))
	if err != nil {
		t.Fatal(err)
	}
	return &rig{t: t, dir: dir, svc: &facade{c: adminClient}, admin: admin, trusted: trusted, srv: srv}
}

func (r *rig) url() string { return r.srv.URL }

func (r *rig) client(opts ...relclient.Option) *relclient.Client {
	r.t.Helper()
	c, err := relclient.New(r.srv.URL, append([]relclient.Option{relclient.WithTrustedKeys(r.trusted...)}, opts...)...)
	if err != nil {
		r.t.Fatal(err)
	}
	return c
}

func (r *rig) adminClient(opts ...relclient.Option) *relclient.Client {
	return r.client(append([]relclient.Option{relclient.WithToken(r.admin)}, opts...)...)
}

// adminP stands for the admin principal the tests used with the in-process service.
var adminP = struct{}{}

// facade offers the few service calls the tests use for set-up, over the API.
type facade struct{ c *relclient.Client }

func (f *facade) GetApp(ref relproto.AppRef) (relproto.App, error) {
	return f.c.App(context.Background(), ref.App)
}

func (f *facade) CreateApp(_ struct{}, p relproto.CreateAppParams) (relproto.App, error) {
	return f.c.CreateApp(context.Background(), p)
}

func (f *facade) SetMin(_ struct{}, p relproto.SetMinParams) (relproto.Manifest, error) {
	return f.c.SetMin(context.Background(), p)
}

func (f *facade) PublishFile(_ struct{}, m publishMeta, name string, body *bytes.Reader) (*relproto.PublishResult, error) {
	dir, err := os.MkdirTemp("", "relhub-rig-")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(dir)
	path := filepath.Join(dir, name)
	data := make([]byte, body.Len())
	if _, err := body.Read(data); err != nil {
		return nil, err
	}
	if err := os.WriteFile(path, data, 0o644); err != nil {
		return nil, err
	}
	return f.c.Publish(context.Background(), relclient.PublishRequest{
		App: m.App, Platform: m.Platform, VersionCode: m.VersionCode, VersionName: m.VersionName, Notes: m.Notes,
		Channel: m.Channel, Path: path, StoredName: name,
	})
}

// seed creates the app and publishes one stable release per code.
func (r *rig) seed(app string, platform string, codes ...int) map[int][]byte {
	r.t.Helper()
	if _, err := r.svc.GetApp(relproto.AppRef{App: app}); err != nil {
		if _, err := r.svc.CreateApp(adminP, relproto.CreateAppParams{ID: app, Name: app}); err != nil {
			r.t.Fatal(err)
		}
	}
	out := map[int][]byte{}
	for _, c := range codes {
		out[c] = payload(c)
		_, err := r.svc.PublishFile(adminP, publishMeta{
			App: app, Platform: platform, VersionCode: int64(c), VersionName: fmt.Sprintf("1.0.%d", c), Notes: "n", Channel: "stable",
		}, fmt.Sprintf("%s-%d.bin", app, c), bytes.NewReader(out[c]))
		if err != nil {
			r.t.Fatal(err)
		}
	}
	return out
}
