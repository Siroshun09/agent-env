import http.server, json
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        b = json.dumps({"object": "list", "data": [{"id": "qwen3.6-35b-a3b", "object": "model"}]}).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if self.path == "/v1/chat/completions":
            text = json.loads(body)["messages"][0]["content"][0]["text"]
            b = json.dumps({"choices": [{"message": {"role": "assistant", "content": "FAKE-ANSWER " + text.replace("\n", " ")}}]}).encode()
            self.send_response(200); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
            return
        self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
        for t, d in [("response.created", {"response": {"id": "r"}}),
                     ("response.output_item.done", {"item": {"type": "message", "role": "assistant", "id": "m", "content": [{"type": "output_text", "text": "FAKE-ANSWER"}]}}),
                     ("response.completed", {"response": {"id": "r", "usage": {"input_tokens": 1, "output_tokens": 1, "total_tokens": 2}}})]:
            d["type"] = t; self.wfile.write(f"event: {t}\ndata: {json.dumps(d)}\n\n".encode())
http.server.ThreadingHTTPServer(("127.0.0.1", 8080), H).serve_forever()
