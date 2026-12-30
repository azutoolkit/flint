"""The app the end-to-end tests deploy. `mode` is baked into the image and says how this release behaves."""
import base64, hashlib, os, signal, sqlite3, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MODE = open("/app/mode").read().strip()
sockets = set()


class App(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        if self.path == "/ws":
            return self.websocket()
        if self.path == "/health" and MODE == "sick":
            return self.answer(503, "sick")
        if self.path == "/container":
            return self.answer(200, os.uname().nodename)
        if self.path == "/slow":
            time.sleep(2)
        self.answer(200, os.environ["FLINT_RELEASE"])

    def answer(self, code, text):
        self.send_response(code)
        self.send_header("Content-Length", str(len(text)))
        self.end_headers()
        self.wfile.write(text.encode())

    def websocket(self):
        key = self.headers["Sec-WebSocket-Key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        self.send_response(101)
        self.send_header("Upgrade", "websocket")
        self.send_header("Connection", "Upgrade")
        self.send_header("Sec-WebSocket-Accept", base64.b64encode(hashlib.sha1(key.encode()).digest()).decode())
        self.end_headers()
        sockets.add(self.connection)
        self.connection.recv(1024)
        self.close_connection = True

    def log_message(self, *_):
        pass


def migrate():
    print("migrating with", os.environ["DATABASE_URL"], flush=True)
    if os.path.isdir("/data"):
        with sqlite3.connect("/data/shop.db") as db:
            db.execute("create table if not exists migrations(release text)")
            db.execute("insert into migrations values (?)", [os.environ["FLINT_RELEASE"]])
    time.sleep(6 if MODE == "slow-migration" else 0)
    sys.exit(3 if MODE == "bad-migration" else 0)


def stop(*_):
    # As Azu does it: a close frame to every WebSocket (1012 here, to tell it from Caddy's 1001), then the requests in flight, then the end.
    for socket in sockets:
        socket.sendall(b"\x88\x02\x03\xf4")
    threading.Thread(target=server.shutdown).start()


if __name__ == "__main__":
    if "migrate" in sys.argv:
        migrate()
    if "worker" in sys.argv:
        if MODE == "bad-worker":
            time.sleep(7)  # as one that waits for a queue it cannot reach
            sys.exit("the worker cannot start")
        signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
        while True:
            time.sleep(1)
    print("serving as", os.environ["FLINT_RELEASE"], flush=True)
    server = ThreadingHTTPServer(("", int(os.environ["PORT"])), App)
    server.daemon_threads = False
    signal.signal(signal.SIGTERM, stop)
    server.serve_forever()
    server.server_close()
