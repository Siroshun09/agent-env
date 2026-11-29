package main

import (
	"fmt"
	"io"
	"mime"
	"net"
	"net/http"
	"net/netip"
	"strings"
	"syscall"
	"time"
	"unicode/utf8"

	"golang.org/x/net/html/charset"
)

const (
	maxBody   = 4 << 20 // 受け取る本文の上限（4 MiB）
	maxChars  = 20000   // 1 回で返す文字数（ローカル LLM の文脈を使い切らないように）
	userAgent = "agent-env-webfetch/1"
)

// newClient は、allow が true を返す IP アドレスにだけ接続する HTTP クライアントを返す。
// 名前解決の後、接続する直前に確かめるので、リダイレクト先や DNS リバインディングでも PC の中には接続しない
func newClient(allow func(netip.Addr) bool) *http.Client {
	dialer := &net.Dialer{
		Control: func(_, address string, _ syscall.RawConn) error {
			ap, err := netip.ParseAddrPort(address)
			if err != nil {
				return err
			}
			if !allow(ap.Addr()) {
				return fmt.Errorf("refusing to connect to %s: not a public address", ap.Addr())
			}
			return nil
		},
	}
	return &http.Client{
		// 環境変数のプロキシは使わない（Proxy を設定しない）。プロキシを通すと、本当の宛先を確かめられないため
		Transport: &http.Transport{DialContext: dialer.DialContext},
		// llama-server がツールの応答を待つ時間（30 秒）より短くする
		Timeout: 20 * time.Second,
	}
}

// cgnat は、ISP の共有アドレス（100.64.0.0/10）。Tailscale が tailnet の機器に割り当てる
var cgnat = netip.MustParsePrefix("100.64.0.0/10")

// isPublic は、インターネット上のアドレス（loopback、プライベート、tailnet、リンクローカル、マルチキャストなどでない）なら true を返す
func isPublic(a netip.Addr) bool {
	a = a.Unmap() // ::ffff:127.0.0.1 なども IPv4 として調べる
	return a.IsGlobalUnicast() && !a.IsPrivate() && !cgnat.Contains(a)
}

// fetch は、url のページを取得し、offset 文字目からの本文をテキストで返す
func fetch(c *http.Client, url string, offset int) (string, error) {
	req, err := http.NewRequest(http.MethodGet, url, nil)
	if err != nil {
		return "", err
	}
	// Markdown を返せるサイト（Cloudflare の Markdown for Agents など）からは Markdown を受け取る
	req.Header.Set("Accept", "text/markdown, text/html;q=0.9, text/plain;q=0.8")
	req.Header.Set("User-Agent", userAgent)
	res, err := c.Do(req)
	if err != nil {
		return "", err
	}
	defer res.Body.Close()
	// 上限を超えたかを知るため、1 バイト多く読む
	body, err := io.ReadAll(io.LimitReader(res.Body, maxBody+1))
	if err != nil {
		return "", err
	}
	truncated := len(body) > maxBody
	body = body[:min(len(body), maxBody)]

	contentType := res.Header.Get("Content-Type")
	mediaType, _, _ := mime.ParseMediaType(contentType)
	text, err := decode(body, contentType, truncated)
	if err != nil {
		return "", err
	}
	switch {
	case mediaType == "text/html":
		if text, err = htmlToText(text, res.Request.URL); err != nil {
			return "", err
		}
	case strings.HasPrefix(mediaType, "text/"), mediaType == "application/json", strings.HasSuffix(mediaType, "+json"),
		strings.HasSuffix(mediaType, "xml"):
	default:
		return "", fmt.Errorf("unsupported content type %q (only text is supported)", mediaType)
	}
	return page(res, strings.ToValidUTF8(text, "�"), offset, truncated), nil
}

// decode は、本文を UTF-8 の文字列にする。Shift_JIS などのページも読めるように、
// Content-Type か BOM で指定された文字コードを使う。指定がなければ、UTF-8 として正しければ UTF-8 とし、
// そうでなければ HTML の meta の指定（それも無ければ windows-1252）を使う。
// truncated は、本文を上限で切ったこと（末尾の文字が途中で切れていてもよい）
func decode(body []byte, contentType string, truncated bool) (string, error) {
	enc, _, certain := charset.DetermineEncoding(body, contentType)
	whole := body
	if truncated {
		whole = trimPartialRune(body)
	}
	if !certain && utf8.Valid(whole) {
		return string(body), nil
	}
	decoded, err := enc.NewDecoder().Bytes(body)
	if err != nil {
		return "", err
	}
	return strings.TrimPrefix(string(decoded), "\ufeff"), nil
}

// trimPartialRune は、末尾に残る、途中までの UTF-8 の文字を除く
func trimPartialRune(b []byte) []byte {
	for i := len(b) - 1; i >= 0 && i >= len(b)-utf8.UTFMax; i-- {
		if utf8.RuneStart(b[i]) {
			if !utf8.FullRune(b[i:]) {
				return b[:i]
			}
			break
		}
	}
	return b
}

// page は、取得した結果の見出し（URL など）と、offset 文字目から最大 maxChars 文字の本文を返す。
// truncated は、本文が maxBody を超えて、途中までしか読んでいないこと
func page(res *http.Response, text string, offset int, truncated bool) string {
	runes := []rune(text)
	start := min(max(offset, 0), len(runes))
	end := min(start+maxChars, len(runes))
	header := fmt.Sprintf("URL: %s\nStatus: %s\n", res.Request.URL, res.Status)
	if truncated {
		header += fmt.Sprintf("The page is larger than %d bytes; only the beginning was read.\n", maxBody)
	}
	if end < len(runes) {
		header += fmt.Sprintf("Showing characters %d-%d of %d. Call again with offset=%d to read more.\n", start, end, len(runes), end)
	}
	return header + "\n" + string(runes[start:end])
}
