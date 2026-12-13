"""Read-only local audit dashboard; no patch execution endpoint."""
import json
from pathlib import Path
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
ROOT = Path(__file__).resolve().parents[1]
class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == '/api/runs':
            runs=[]
            for p in sorted((ROOT/'runs').glob('*/report.json'), key=lambda p:p.stat().st_mtime, reverse=True):
                try: runs.append({'id':p.parent.name, **json.loads(p.read_text(encoding='utf-8-sig'))})
                except (OSError, ValueError): continue
            body=json.dumps(runs).encode(); kind='application/json'
        elif self.path == '/':
            body=(ROOT/'web/index.html').read_bytes(); kind='text/html; charset=utf-8'
        else:
            self.send_error(404); return
        self.send_response(200); self.send_header('Content-Type',kind); self.send_header('Cache-Control','no-store'); self.send_header('X-Content-Type-Options','nosniff'); self.end_headers(); self.wfile.write(body)
if __name__=='__main__':
    print('SQLGuard dashboard: http://127.0.0.1:8765'); ThreadingHTTPServer(('127.0.0.1',8765),Handler).serve_forever()
