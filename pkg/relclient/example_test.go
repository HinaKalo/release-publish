package relclient_test

import (
	"context"
	"errors"
	"fmt"
	"log"
	"os"
	"time"

	"relhub/pkg/relclient"
	"relhub/pkg/relproto"
)

// The public key of the release server, as printed by `relhub keys`. Compile it
// into the app: fetching it from the same server at run time protects nothing.
const pinnedKey = "k4thZR+OVYSGAT/9j5F39csgGqTL0t3X6GYdNCmuRI8="

const baseURL = "https://release.moonl.cloud"

func ExampleNew() {
	keys, err := relclient.ParseTrustedKeys(pinnedKey)
	if err != nil {
		log.Fatal(err)
	}
	c, err := relclient.New(baseURL,
		relclient.WithTrustedKeys(keys...),
		relclient.WithUserAgent("nightdesk/1.3.1"),
	)
	if err != nil {
		log.Fatal(err)
	}
	fmt.Println(c.BaseURL())
	// Output: https://release.moonl.cloud
}

func ExampleClient_Check() {
	keys, _ := relclient.ParseTrustedKeys(pinnedKey)
	c, _ := relclient.New(baseURL, relclient.WithTrustedKeys(keys...))

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	const installed = 10 // the versionCode of the running build
	u, err := c.Check(ctx, relclient.Target{App: "nightdesk", Platform: "android"}, installed)
	var apiErr *relproto.Error
	switch {
	case errors.As(err, &apiErr) && apiErr.Code == relproto.CodeNotFound:
		// nothing published for this app/platform/channel yet
	case err != nil:
		log.Printf("update check failed: %v", err) // offline, server down, bad signature, ...
	case !u.UpdateAvailable:
		log.Printf("up to date")
	case u.Mandatory:
		log.Printf("version %s is required", u.Manifest.VersionName) // block the UI until updated
	default:
		log.Printf("version %s is available:\n%s", u.Manifest.VersionName, u.Manifest.Notes)
	}
}

func ExampleClient_Download() {
	keys, _ := relclient.ParseTrustedKeys(pinnedKey)
	c, _ := relclient.New(baseURL, relclient.WithTrustedKeys(keys...))
	ctx := context.Background()

	u, err := c.Check(ctx, relclient.Target{App: "nightdesk", Platform: "win-x64"}, 10601)
	if err != nil || !u.UpdateAvailable {
		return
	}
	err = c.Download(ctx, *u.Manifest, "update.zip", &relclient.DownloadOptions{
		Progress: func(done, total int64) {
			fmt.Printf("\r%3d%%", done*100/total)
		},
	})
	switch {
	case errors.Is(err, relclient.ErrChecksum):
		log.Print("the package does not match its signed manifest; it was discarded")
	case err != nil:
		log.Print(err) // the partial file stays: calling Download again resumes it
	default:
		log.Print("update.zip is complete and verified")
	}
}

func ExampleClient_WatchLoop() {
	keys, _ := relclient.ParseTrustedKeys(pinnedKey)
	c, _ := relclient.New(baseURL, relclient.WithTrustedKeys(keys...))

	ctx, stop := context.WithCancel(context.Background())
	defer stop()

	// fn runs once for every release newer than the one already seen.
	err := c.WatchLoop(ctx, relclient.Target{App: "nightdesk", Platform: "win-x64", Channel: "beta"}, 10601,
		func(u *relproto.CheckResult) error {
			log.Printf("%s was just published (mandatory: %v)", u.Manifest.VersionName, u.Mandatory)
			return nil // return an error to leave the loop
		})
	log.Print(err) // context.Canceled after stop(), or a non-retryable protocol error
}

func ExampleClient_Publish() {
	c, _ := relclient.New(baseURL, relclient.WithToken(os.Getenv("RELHUB_TOKEN")), relclient.WithUserAgent("ci"))

	res, err := c.Publish(context.Background(), relclient.PublishRequest{
		App:         "nightdesk",
		Platform:    "android",
		VersionCode: 11,
		VersionName: "1.4.0",
		Notes:       "mouse fix",
		Path:        "app-release.apk",
		Progress:    func(sent int64) { fmt.Printf("\r%d bytes sent", sent) },
	})
	var apiErr *relproto.Error
	switch {
	case err == nil:
		log.Printf("published %s, signed by %s", res.Release.File, res.Manifest.KeyID)
	case errors.As(err, &apiErr) && apiErr.Code == relproto.CodeConflict:
		log.Printf("versionCode 11 is not higher than the published one: %v", err)
	case errors.As(err, &apiErr) && (apiErr.Code == relproto.CodeUnauthorized || apiErr.Code == relproto.CodeForbidden):
		log.Printf("this token may not publish to nightdesk: %v", err)
	default:
		log.Print(err)
	}
}

func ExampleClient_Publish_beta() {
	c, _ := relclient.New(baseURL, relclient.WithToken(os.Getenv("RELHUB_TOKEN")))
	ctx := context.Background()

	// Upload a test build to the beta channel only; stable keeps offering the old one.
	if _, err := c.Publish(ctx, relclient.PublishRequest{
		App: "nightdesk", Platform: "win-x64", VersionCode: 10700, VersionName: "1.7.0-rc1",
		Channel: "beta", Path: "nightdesk-win-x64.zip",
	}); err != nil {
		log.Fatal(err)
	}

	// Once it has proven itself, point stable at it. This moves a pointer; no file is copied.
	m, err := c.Promote(ctx, relproto.PromoteParams{App: "nightdesk", Platform: "win-x64", Channel: "stable", VersionCode: 10700})
	if err != nil {
		log.Fatal(err)
	}
	fmt.Println(m.VersionName)
}

func ExampleClient_Call() {
	c, _ := relclient.New(baseURL)

	var res relproto.CheckResult
	err := c.Call(context.Background(), "update.check", relproto.CheckParams{
		App: "nightdesk", Platform: "android", VersionCode: 8,
	}, &res)
	if err != nil {
		log.Fatal(err) // a *relproto.Error, the same as over REST
	}
	// Call returns what the server said. Unlike Client.Check it does not verify the
	// manifest or recompute the verdict; prefer Check/Watch for the update flow.
	fmt.Println(res.Manifest.VersionName)
}
