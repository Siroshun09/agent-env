// agent-env-webfetch は、ローカル LLM（llama-server）のチャットから Web のページを読むための MCP サーバー。
//
// llama-server が --mcp-servers-config で子プロセスとして起動し、stdin と stdout で JSON-RPC をやり取りする。
// ツールは fetch の 1 つだけ（llama-server では web_fetch として見える）。検索は、検索サイトの URL を fetch させる。
// PC の中（127.0.0.1 の各サービス）には接続しない。LAN と tailnet への接続は egress.nft が止める。
package main

import (
	"log"
	"os"
)

func main() {
	if err := serve(os.Stdin, os.Stdout, newClient(isPublic)); err != nil {
		log.Fatal(err)
	}
}
