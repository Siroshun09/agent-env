package main

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestServe(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html")
		fmt.Fprint(w, "<p>hello</p>")
	}))
	defer srv.Close()

	in := strings.Join([]string{
		`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{}}}`,
		`{"jsonrpc":"2.0","method":"notifications/initialized"}`,
		`{"jsonrpc":"2.0","id":2,"method":"tools/list"}`,
		`{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"fetch","arguments":{"url":"` + srv.URL + `"}}}`,
		`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"fetch","arguments":{"url":"ftp://example.com/"}}}`,
		`{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"other"}}`,
		`{"jsonrpc":"2.0","id":6,"method":"resources/list"}`,
	}, "\n")
	var out strings.Builder
	if err := serve(strings.NewReader(in), &out, localClient()); err != nil {
		t.Fatal(err)
	}
	want := []string{
		`{"jsonrpc":"2.0","id":1,"result":{"capabilities":{"tools":{}},"protocolVersion":"2025-06-18","serverInfo":{"name":"agent-env-webfetch","version":"1"}}}`,
		`{"jsonrpc":"2.0","id":2,"result":{"tools":[{"description":"Fetch a web page`,
		`{"jsonrpc":"2.0","id":3,"result":{"content":[{"text":"URL: ` + srv.URL + `\nStatus: 200 OK\n\nhello","type":"text"}],"isError":false}}`,
		`{"jsonrpc":"2.0","id":4,"result":{"content":[{"text":"Get \"ftp://example.com/\": unsupported protocol scheme \"ftp\"","type":"text"}],"isError":true}}`,
		`{"jsonrpc":"2.0","id":5,"error":{"code":-32602,"message":"invalid tool call"}}`,
		`{"jsonrpc":"2.0","id":6,"error":{"code":-32601,"message":"method not found: resources/list"}}`,
	}
	lines := strings.Split(strings.TrimSuffix(out.String(), "\n"), "\n")
	if len(lines) != len(want) { // 通知（id が無い）には応答しない
		t.Fatalf("got %d responses, want %d:\n%s", len(lines), len(want), out.String())
	}
	for i, w := range want {
		if !strings.HasPrefix(lines[i], w) {
			t.Errorf("response %d:\ngot  %s\nwant %s", i, lines[i], w)
		}
	}
}
