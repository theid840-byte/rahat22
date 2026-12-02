#!/usr/bin/env python3
"""
Cross-platform STYLQO server for macOS, Linux, and Windows.
Zero external dependencies (uses Python 3 standard library).
Listens on 0.0.0.0:8080 so any Mac, iPhone, Android, or Windows device on Wi-Fi can connect.
"""
import base64
import json
import mimetypes
import os
import re
import socket
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote, urlparse

ROOT = os.path.dirname(os.path.abspath(__file__))
PORT = int(sys.argv[1]) if len(sys.argv) > 1 else int(os.environ.get("PORT", 8080))
UPLOAD_DIR = os.path.join(ROOT, "assets", "media", "uploads")
os.makedirs(UPLOAD_DIR, exist_ok=True)


def get_lan_ips():
    ips = set()
    try:
        hostname = socket.gethostname()
        for info in socket.getaddrinfo(hostname, None, socket.AF_INET):
            ip = info[4][0]
            if not ip.startswith("127.") and not ip.startswith("169.254."):
                ips.add(ip)
    except Exception:
        pass
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("8.8.8.8", 80))
        ip = s.getsockname()[0]
        if ip and not ip.startswith("127."):
            ips.add(ip)
        s.close()
    except Exception:
        pass
    return sorted(ips)


def ensure_file(rel_path, default_text):
    full = os.path.join(ROOT, rel_path)
    os.makedirs(os.path.dirname(full), exist_ok=True)
    if not os.path.exists(full):
        with open(full, "w", encoding="utf-8") as f:
            f.write(default_text)
    return full


class StylqoHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format, *args):
        pass

    def _send_bytes(self, status, content_type, data, method="GET"):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Connection", "close")
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Content-Type")
        self.send_header("Cache-Control", "no-store, no-cache, must-revalidate, max-age=0")
        self.end_headers()
        if method != "HEAD" and status != 204 and data:
            self.wfile.write(data)

    def _send_json(self, status, obj):
        text = obj if isinstance(obj, str) else json.dumps(obj, ensure_ascii=False)
        self._send_bytes(status, "application/json; charset=utf-8", text.encode("utf-8"))

    def _read_body(self):
        length = int(self.headers.get("Content-Length", 0) or 0)
        return self.rfile.read(length).decode("utf-8", errors="replace") if length > 0 else ""

    def do_OPTIONS(self):
        self._send_bytes(204, "text/plain", b"", "OPTIONS")

    def do_HEAD(self):
        self._handle_get("HEAD")

    def do_GET(self):
        self._handle_get("GET")

    def _handle_get(self, method):
        path = urlparse(self.path).path

        get_map = {
            "/api/get-catalog": (os.path.join("data", "catalog.json"), '{"sections":[],"categoryMap":{},"products":[]}'),
            "/api/get-home": (os.path.join("data", "home.json"), '{"widgets":[]}'),
            "/api/get-menus": (os.path.join("data", "menus.json"), '{"mainMenu":[],"footerMenu":[]}'),
            "/api/get-pages": (os.path.join("data", "pages.json"), "{}"),
            "/api/get-settings": (os.path.join("data", "settings.json"), "{}"),
            "/api/get-orders": (os.path.join("data", "orders.json"), "[]"),
        }
        if path in get_map:
            rel_f, fallback_txt = get_map[path]
            fp = ensure_file(rel_f, fallback_txt)
            with open(fp, "r", encoding="utf-8-sig") as f:
                return self._send_json(200, f.read() or fallback_txt)

        rel = unquote(path.lstrip("/"))
        target = os.path.abspath(os.path.join(ROOT, rel if rel else "index.html"))
        admin_path = os.path.abspath(os.path.join(ROOT, "data", "admin.json"))

        if not target.startswith(os.path.abspath(ROOT)) or target == admin_path:
            return self._send_bytes(403, "text/plain", b"Forbidden", method)

        if not os.path.isfile(target):
            target = os.path.join(ROOT, "index.html")

        ctype, _ = mimetypes.guess_type(target)
        if not ctype:
            ctype = "application/octet-stream"
        elif ctype.startswith("text/") or ctype in ("application/javascript", "application/json"):
            ctype += "; charset=utf-8"

        with open(target, "rb") as f:
            data = f.read()
        self._send_bytes(200, ctype, data, method)

    def do_POST(self):
        path = urlparse(self.path).path
        body = self._read_body()
        admin_file = ensure_file(os.path.join("data", "admin.json"), json.dumps({"adminId": "1", "password": "1"}))

        try:
            if path == "/api/admin-login":
                creds = json.loads(body or "{}")
                with open(admin_file, "r", encoding="utf-8-sig") as f:
                    stored = json.load(f)
                if str(creds.get("id", "")).strip().lower() == str(stored.get("adminId", "")).strip().lower() and str(creds.get("password", "")) == str(stored.get("password", "")):
                    return self._send_json(200, {"success": True, "adminId": stored.get("adminId")})
                return self._send_json(401, {"success": False, "error": "Invalid Admin ID or Password"})

            if path == "/api/admin-update":
                payload = json.loads(body or "{}")
                with open(admin_file, "r", encoding="utf-8-sig") as f:
                    stored = json.load(f)
                if str(payload.get("currentPassword", "")) != str(stored.get("password", "")):
                    return self._send_json(401, {"success": False, "error": "Current password is incorrect"})
                next_id = str(payload.get("newId", "")).strip() or stored.get("adminId", "1")
                next_pw = str(payload.get("newPassword", "")) or stored.get("password", "1")
                with open(admin_file, "w", encoding="utf-8") as f:
                    json.dump({"adminId": next_id, "password": next_pw}, f, indent=2)
                return self._send_json(200, {"success": True, "adminId": next_id, "message": "Admin credentials updated"})

            save_map = {
                "/api/save-home": os.path.join("data", "home.json"),
                "/api/save-catalog": os.path.join("data", "catalog.json"),
                "/api/save-menus": os.path.join("data", "menus.json"),
                "/api/save-settings": os.path.join("data", "settings.json"),
            }
            if path in save_map:
                parsed = json.loads(body)
                dest = os.path.join(ROOT, save_map[path])
                os.makedirs(os.path.dirname(dest), exist_ok=True)
                with open(dest, "w", encoding="utf-8") as f:
                    json.dump(parsed, f, indent=2, ensure_ascii=False)
                return self._send_json(200, {"success": True, "message": "Saved successfully"})

            if path == "/api/save-order":
                of = ensure_file(os.path.join("data", "orders.json"), "[]")
                new_order = json.loads(body)
                with open(of, "r", encoding="utf-8-sig") as f:
                    existing = json.load(f) or []
                updated = [new_order] + (existing if isinstance(existing, list) else [existing])
                with open(of, "w", encoding="utf-8") as f:
                    json.dump(updated, f, indent=2, ensure_ascii=False)
                return self._send_json(200, {"success": True, "order": new_order})

            if path == "/api/delete-order":
                of = ensure_file(os.path.join("data", "orders.json"), "[]")
                payload = json.loads(body or "{}")
                order_id = str(payload.get("id", ""))
                with open(of, "r", encoding="utf-8-sig") as f:
                    existing = json.load(f) or []
                updated = [o for o in existing if str(o.get("id", "")) != order_id]
                with open(of, "w", encoding="utf-8") as f:
                    json.dump(updated, f, indent=2, ensure_ascii=False)
                return self._send_json(200, {"success": True, "message": "Order deleted"})

            if path == "/api/upload-image":
                payload = json.loads(body or "{}")
                data_uri = payload.get("data", "")
                raw_name = payload.get("name") or f"img_{int(time.time() * 1000)}.jpg"
                safe_name = re.sub(r"[^a-zA-Z0-9_.-]", "_", raw_name).lower()
                if not re.search(r"\.(jpg|jpeg|png|webp|gif|svg)$", safe_name):
                    safe_name += ".jpg"
                fname = f"{int(time.time() * 1000)}_{safe_name}"
                m = re.match(r"^data:image/[^;]+;base64,(.+)$", data_uri)
                b64 = m.group(1) if m else data_uri
                img_bytes = base64.b64decode(b64)
                with open(os.path.join(UPLOAD_DIR, fname), "wb") as f:
                    f.write(img_bytes)
                return self._send_json(200, {"success": True, "url": f"/assets/media/uploads/{fname}"})

            return self._send_json(404, {"success": False, "error": "Unknown API endpoint"})
        except Exception as exc:
            return self._send_json(500, {"success": False, "error": str(exc)})


if __name__ == "__main__":
    httpd = ThreadingHTTPServer(("0.0.0.0", PORT), StylqoHandler)
    print(f"STYLQO cross-platform server running on port {PORT}")
    print(f"  Local:   http://localhost:{PORT}/")
    for ip in get_lan_ips():
        print(f"  Network: http://{ip}:{PORT}/")
    httpd.serve_forever()
