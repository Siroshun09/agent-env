"""Discord の Webhook の代わり（検査用）。POST された本文（JSON）を 1 行ずつファイルに追記する。
URL のクエリ（スレッドの指定など）は "_query" として本文に足す。応答は、本物の ?wait=true と同じく、送ったメッセージ
（フォーラムの投稿を作ったときは、そのスレッドの ID を channel_id に持つ）を返す。

使い方: python3 fake-discord.py <ポート> <出力先>
"""

import http.server
import json
import sys
import urllib.parse


class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
        body["_query"] = dict(urllib.parse.parse_qsl(urllib.parse.urlsplit(self.path).query))
        with open(sys.argv[2], "a") as f:
            f.write(json.dumps(body, ensure_ascii=False) + "\n")
        res = json.dumps({"id": "1", "channel_id": "thread-1" if "thread_name" in body else "channel-1"}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(res)))
        self.end_headers()
        self.wfile.write(res)

    def log_message(self, format, *args):
        pass


http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
