// Test cases for rules.yml: `semgrep --test lint/semgrep/`.
// A `ruleid:` comment says the next line must be reported, `ok:` that it must not.

package p

import (
	"context"
	"encoding/json"
	"io"
	"io/ioutil"
	"net/http"
	"net/url"
	"time"

	"golang.org/x/oauth2"
	"golang.org/x/oauth2/clientcredentials"
)

type counter interface{ Inc() }

func clients(ctx context.Context, src oauth2.TokenSource, resp *http.Response, cfg *oauth2.Config, cc clientcredentials.Config, tok *oauth2.Token) {
	// ruleid: http-client-without-timeout
	_ = &http.Client{Transport: nil}
	// ruleid: http-client-without-timeout
	_ = http.Client{}
	// ok: http-client-without-timeout
	_ = &http.Client{Timeout: time.Second}
	// ok: http-client-without-timeout
	_ = &http.Client{Transport: nil, Timeout: time.Second}
	// ruleid: http-client-without-timeout
	_ = &http.Client{Timeout: 0}
	// ruleid: http-client-without-timeout
	_ = &http.Client{Timeout: -1}
	// ruleid: http-client-without-timeout
	_ = http.Client{Timeout: -time.Second}
	// ruleid: http-client-without-timeout
	_ = new(http.Client)
	// ruleid: http-client-without-timeout
	var zero http.Client
	_ = zero

	// ruleid: oauth2-newclient
	_ = oauth2.NewClient(ctx, src)
	// ruleid: oauth2-newclient
	_ = cfg.Client(ctx, tok)
	// ruleid: oauth2-newclient
	_ = cc.Client(ctx)
	// ok: oauth2-newclient
	_ = &http.Client{Timeout: time.Second, Transport: &oauth2.Transport{Source: src}}

	// ruleid: default-transport-or-client
	_ = http.DefaultClient
	// ruleid: default-transport-or-client
	_ = http.DefaultTransport.(*http.Transport).Clone()
	// ruleid: default-transport-or-client
	_, _ = http.Get("https://example.test")
	// ruleid: default-transport-or-client
	_, _ = http.PostForm("https://example.test", url.Values{})

	// ruleid: readall-unbounded
	_, _ = io.ReadAll(resp.Body)
	// ok: readall-unbounded
	_, _ = io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	// ruleid: readall-unbounded
	_, _ = ioutil.ReadAll(resp.Body)
	// ok: readall-unbounded
	_, _ = ioutil.ReadAll(io.LimitReader(resp.Body, 1<<20))
}

func verdict(items []int) bool {
	// ruleid: verdict-default-true
	ok := true
	if len(items) == 0 {
		ok = false
	}
	return ok
}

func decode(items [][]byte, skipped counter) {
	for _, raw := range items {
		var v map[string]any
		// ruleid: skip-after-decode-error-uncounted
		if err := json.Unmarshal(raw, &v); err != nil {
			continue
		}
	}
	for _, raw := range items {
		var v map[string]any
		// ok: skip-after-decode-error-uncounted
		if err := json.Unmarshal(raw, &v); err != nil {
			skipped.Inc()
			continue
		}
	}
	for _, raw := range items {
		var v map[string]any
		// ok: skip-after-decode-error-uncounted
		if err := json.Unmarshal(raw, &v); err != nil {
			skip(raw, "decode", err)
			continue
		}
	}
}

func skip(raw []byte, reason string, err error) {}
