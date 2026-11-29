package main

import (
	"bufio"
	"encoding/json"
	"io"
	"net/http"
)

// MCP（https://modelcontextprotocol.io/specification）のうち、ツールの一覧と呼び出しだけを実装する。
// メッセージは JSON-RPC 2.0 で、1 行に 1 つ

type request struct {
	ID     json.RawMessage `json:"id"` // 無ければ通知（応答しない）
	Method string          `json:"method"`
	Params json.RawMessage `json:"params"`
}

type response struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id"`
	Result  any             `json:"result,omitempty"`
	Error   *rpcError       `json:"error,omitempty"`
}

type rpcError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

var fetchTool = map[string]any{
	"name": "fetch",
	"description": "Fetch a web page and return its content as text, with links as [text](url). " +
		"JavaScript is not executed. Long pages are cut; call again with offset to read the rest. " +
		"To search the web, fetch https://html.duckduckgo.com/html/?q=<URL-encoded query>.",
	"inputSchema": map[string]any{
		"type": "object",
		"properties": map[string]any{
			"url":    map[string]any{"type": "string", "description": "http or https URL"},
			"offset": map[string]any{"type": "integer", "description": "character offset to start reading from"},
		},
		"required": []string{"url"},
	},
}

// serve は、in からリクエストを 1 行ずつ読み、応答を out に 1 行ずつ書く
func serve(in io.Reader, out io.Writer, c *http.Client) error {
	sc := bufio.NewScanner(in)
	sc.Buffer(nil, 1<<20)
	enc := json.NewEncoder(out) // 1 つ書くごとに改行が付く
	for sc.Scan() {
		var req request
		if err := json.Unmarshal(sc.Bytes(), &req); err != nil {
			return err
		}
		if req.ID == nil {
			continue
		}
		res := response{JSONRPC: "2.0", ID: req.ID}
		res.Result, res.Error = handle(req, c)
		if err := enc.Encode(res); err != nil {
			return err
		}
	}
	return sc.Err()
}

func handle(req request, c *http.Client) (any, *rpcError) {
	switch req.Method {
	case "initialize":
		var p struct {
			ProtocolVersion string `json:"protocolVersion"`
		}
		if err := json.Unmarshal(req.Params, &p); err != nil {
			return nil, &rpcError{Code: -32602, Message: err.Error()}
		}
		// 使う機能はどの版にもあるので、相手の版をそのまま返す
		return map[string]any{
			"protocolVersion": p.ProtocolVersion,
			"capabilities":    map[string]any{"tools": map[string]any{}},
			"serverInfo":      map[string]any{"name": "agent-env-webfetch", "version": "1"},
		}, nil
	case "ping":
		return map[string]any{}, nil
	case "tools/list":
		return map[string]any{"tools": []any{fetchTool}}, nil
	case "tools/call":
		var p struct {
			Name      string `json:"name"`
			Arguments struct {
				URL    string `json:"url"`
				Offset int    `json:"offset"`
			} `json:"arguments"`
		}
		if err := json.Unmarshal(req.Params, &p); err != nil || p.Name != "fetch" {
			return nil, &rpcError{Code: -32602, Message: "invalid tool call"}
		}
		text, err := fetch(c, p.Arguments.URL, p.Arguments.Offset)
		if err != nil {
			// 失敗はモデルに見せて、やり方を変えさせる
			text = err.Error()
		}
		return map[string]any{
			"content": []any{map[string]any{"type": "text", "text": text}},
			"isError": err != nil,
		}, nil
	default:
		return nil, &rpcError{Code: -32601, Message: "method not found: " + req.Method}
	}
}
