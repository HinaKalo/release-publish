// Command selfupdate is a complete, runnable reference for the update flow of
// an app: ask the release server, honour a mandatory update, download with
// resume and verification, and report the verified package. What an app does
// with the package afterwards (start the installer, swap its own files) is the
// part that differs per platform and is left to the caller.
//
//	selfupdate -url https://host/release -keys <base64 public key> \
//	           -app nightdesk -platform win-x64 -code 10601 -out update.zip
//
// With -watch it waits for the next release instead of answering at once.
// The flags can also come from RELHUB_URL and RELHUB_KEYS.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"strings"

	"relhub/pkg/relclient"
	"relhub/pkg/relproto"
)

func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, "selfupdate:", err)
		os.Exit(1)
	}
}

func run() error {
	base := flag.String("url", os.Getenv("RELHUB_URL"), "server URL including any path prefix (env RELHUB_URL)")
	keys := flag.String("keys", os.Getenv("RELHUB_KEYS"), "comma-separated base64 public keys to pin (env RELHUB_KEYS)")
	app := flag.String("app", "", "app id")
	platform := flag.String("platform", "", "platform: android, win-x64, ...")
	channel := flag.String("channel", relproto.DefaultChannel, "channel")
	code := flag.Int64("code", 0, "versionCode of the installed build")
	out := flag.String("out", "", "where to write the verified package")
	watch := flag.Bool("watch", false, "wait for the next release instead of answering at once")
	flag.Parse()
	if *base == "" || *app == "" || *platform == "" || *out == "" {
		flag.Usage()
		return errors.New("-url, -app, -platform and -out are required")
	}

	var opts []relclient.Option
	if *keys == "" {
		fmt.Fprintln(os.Stderr, "selfupdate: warning: no -keys, so only the checksum is verified, not who signed the manifest")
	} else {
		pinned, err := relclient.ParseTrustedKeys(strings.Split(*keys, ",")...)
		if err != nil {
			return fmt.Errorf("-keys: %w", err)
		}
		opts = append(opts, relclient.WithTrustedKeys(pinned...))
	}
	c, err := relclient.New(*base, append(opts, relclient.WithUserAgent("selfupdate/1"))...)
	if err != nil {
		return err
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt)
	defer stop()
	t := relclient.Target{App: *app, Platform: *platform, Channel: *channel}

	var u *relproto.CheckResult
	if *watch {
		u, err = nextRelease(ctx, c, t, *code)
	} else {
		u, err = c.Check(ctx, t, *code)
	}
	if err != nil {
		return err
	}
	if !u.UpdateAvailable {
		fmt.Printf("versionCode %d is current\n", *code)
		return nil
	}

	m := u.Manifest
	kind := "optional"
	if u.Mandatory {
		kind = "mandatory"
	}
	fmt.Printf("%s update: %s (versionCode %d, %d bytes)\n", kind, m.VersionName, m.VersionCode, m.Size)
	if m.Notes != "" {
		fmt.Printf("%s\n", m.Notes)
	}

	last := int64(-1)
	err = c.Download(ctx, *m, *out, &relclient.DownloadOptions{
		Progress: func(done, total int64) {
			if pct := done * 100 / total; pct != last {
				last = pct
				fmt.Fprintf(os.Stderr, "\rdownloading %3d%%", pct)
			}
		},
	})
	fmt.Fprintln(os.Stderr)
	switch {
	case errors.Is(err, relclient.ErrChecksum):
		return fmt.Errorf("the package does not match its manifest and was discarded: %w", err)
	case err != nil:
		return fmt.Errorf("%w (the partial download is kept; run again to resume)", err)
	}
	fmt.Printf("verified %s: %d bytes, sha256 %s\n", *out, m.Size, m.SHA256)
	return nil
}

var errFound = errors.New("found")

// nextRelease blocks until a release newer than have is offered.
func nextRelease(ctx context.Context, c *relclient.Client, t relclient.Target, have int64) (*relproto.CheckResult, error) {
	var found *relproto.CheckResult
	err := c.WatchLoop(ctx, t, have, func(u *relproto.CheckResult) error {
		found = u
		return errFound
	})
	if errors.Is(err, errFound) {
		return found, nil
	}
	return nil, err
}
