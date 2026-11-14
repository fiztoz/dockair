from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

MESSAGE = Path('/app/message.txt').read_bytes()

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header('Content-Type', 'text/plain; charset=utf-8')
        self.end_headers()
        self.wfile.write(MESSAGE)

HTTPServer(('0.0.0.0', 8000), Handler).serve_forever()
