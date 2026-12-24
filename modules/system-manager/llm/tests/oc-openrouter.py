"""Usage: oc-openrouter.py <start script> <Caddyfile> <inner> <unit Type>

Drives the real proxy (and inner's bridge to it) against a fake upstream with a fake key.
Needs the Nix build sandbox (own loopback): inner binds its real localhost ports.
"""
import http.client
import http.server
import os
import queue
import re
import shutil
import signal
import socket
import subprocess
import sys
import threading

START, CADDYFILE, INNER, UNIT_TYPE = sys.argv[1:]
KEY = "sk-or-FAKE-0123456789"
CHAT = "/api/v1/chat/completions"
WAIT = 60
TMP = os.getcwd()
SOCK = f"{TMP}/api.sock"
NOTIFY = f"{TMP}/notify.sock"
BODY = '{"model":"m","provider":{"data_collection":"deny","zdr":true},"messages":[{"content":"BODY-MARK ä  "}]}'.encode()
failed = []


def check(ok, name):
    print(("ok   " if ok else "FAIL ") + name)
    if not ok:
        failed.append(name)


class Upstream(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    seen = queue.Queue()
    release = threading.Event()
    client_gone = threading.Event()

    def log_message(self, *args):
        pass

    def chunk(self, data):
        self.wfile.write(b"%x\r\n%s\r\n" % (len(data), data))
        self.wfile.flush()

    def do_any(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        self.seen.put((self.command, self.path, self.headers, body))
        mode = self.headers.get("X-Test", "")
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream" if mode else "application/json")
        if not mode:
            self.send_header("Content-Length", "2")
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(b"{}")
            return
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        self.chunk(b"data: one\n\n")
        if mode == "hang":
            # Readable without a new request means the proxy closed the connection.
            self.connection.settimeout(WAIT)
            try:
                if self.connection.recv(1) == b"":
                    self.client_gone.set()
            except ConnectionError:
                self.client_gone.set()
            except TimeoutError:
                pass
            self.close_connection = True
            return
        if self.release.wait(WAIT):
            self.chunk(b"data: two\n\n")
        self.chunk(b"")

    do_GET = do_POST = do_PUT = do_DELETE = do_HEAD = do_OPTIONS = do_PATCH = do_any


class UnixConnection(http.client.HTTPConnection):
    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX)
        self.sock.settimeout(WAIT)
        self.sock.connect(SOCK)


def request(method, path, body=None, headers=None):
    conn = UnixConnection("localhost")
    conn.request(method, path, body, {"Authorization": "Bearer placeholder", **(headers or {})})
    return conn, conn.getresponse()


def status(method, path, body=None, headers=None):
    conn, response = request(method, path, body, headers)
    response.read()
    conn.close()
    return response.status


def start(credential, caddyfile, log, listener=None):
    creds = f"{TMP}/creds"
    shutil.rmtree(creds, ignore_errors=True)
    os.mkdir(creds)
    with open(f"{creds}/key", "w") as f:
        f.write(credential)
    env = {"PATH": os.environ["PATH"], "HOME": TMP, "XDG_DATA_HOME": TMP, "XDG_CONFIG_HOME": TMP, "CREDENTIALS_DIRECTORY": creds, "NOTIFY_SOCKET": NOTIFY}
    # systemd hands the socket over as fd 3.
    return subprocess.Popen(
        ["bash", START, caddyfile], env=env, stdout=log, stderr=log, close_fds=listener is None,
        preexec_fn=(lambda: os.dup2(listener.fileno(), 3)) if listener else None)


def ready(timeout):
    notify.settimeout(timeout)
    try:
        while b"READY=1" not in notify.recv(4096).split(b"\n"):
            pass
        return True
    except (TimeoutError, BlockingIOError):
        return False


def refused(credential, name, message):
    log = open(f"{TMP}/refused.log", "w+")
    code = start(credential, CADDYFILE, log).wait(WAIT)
    log.seek(0)
    text = log.read()
    check(code == 78 and message in text, f"{name}: exit 78 and a clear message (got {code}: {text.strip()!r})")
    check("sk-or" not in text, f"{name}: message without the key")
    check(not ready(0), f"{name}: never reported ready")


notify = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
notify.bind(NOTIFY)
# With any other type, systemctl restart succeeds before the key is checked.
check(UNIT_TYPE == "notify", f"the unit has Type=notify (got {UNIT_TYPE})")
refused("missing", "no key file", "is missing")
refused("", "empty key file", "one line")
refused(f"{KEY}\nsecond\n", "two lines", "one line")
refused(f"{KEY}\n\n", "blank second line", "one line")
refused(f"{KEY} x\n", "space in the key", "one line")

upstream = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Upstream)
upstream.daemon_threads = True
threading.Thread(target=upstream.serve_forever, daemon=True).start()

with open(CADDYFILE) as f:
    config = f.read()
check(config.count("https://openrouter.ai") == 1, "the only upstream is https://openrouter.ai")
with open(f"{TMP}/Caddyfile", "w") as f:
    f.write(config.replace("https://openrouter.ai", f"http://127.0.0.1:{upstream.server_port}"))

listener = socket.socket(socket.AF_UNIX)
listener.bind(SOCK)
listener.listen(16)
log = open(f"{TMP}/proxy.log", "w+")
proxy = start(KEY + "\n", f"{TMP}/Caddyfile", log, listener)

# The socket listens before the proxy does, so the first request just waits for it.
check(status("POST", CHAT, BODY, {"X-Mark": "HEADER-MARK"}) == 200, "chat request")
check(ready(WAIT), "the proxy reports ready with a good key")
method, path, headers, body = Upstream.seen.get(timeout=WAIT)
check((method, path) == ("POST", CHAT), "method and path reach the upstream")
check(headers.get_all("Authorization") == [f"Bearer {KEY}"], "placeholder replaced by the key")
check(headers["Host"] == "openrouter.ai", "Host is openrouter.ai")
check(not [h for h in headers if h.lower().startswith("x-forwarded")], "no X-Forwarded headers")
check(body == BODY, "body unchanged")

for sent in (CHAT + "?key=x", "/api/v1/keys/../chat/completions"):
    code = status("POST", sent, BODY)
    got = Upstream.seen.get(timeout=WAIT)[1] if code == 200 else CHAT
    check(got == CHAT, f"{sent}: nothing but the chat path reaches the upstream")

for method, path in [
    ("GET", CHAT), ("PUT", CHAT), ("DELETE", CHAT), ("HEAD", CHAT), ("OPTIONS", CHAT), ("PATCH", CHAT),
    ("GET", "/"), ("POST", "/"), ("GET", "/api/v1/key"), ("GET", "/api/v1/keys"), ("POST", "/api/v1/keys"),
    ("GET", "/api/v1/credits"), ("GET", "/api/v1/models"), ("POST", "/api/v1/completions"), ("POST", "/api/v1/responses"),
    ("POST", CHAT + "/"), ("POST", CHAT + "/x"), ("POST", CHAT + "/../../keys"), ("POST", CHAT + "/%2e%2e/%2e%2e/keys"),
]:
    for host in ("localhost", "openrouter.ai", "example.org"):
        code = status(method, path, b"{}" if method == "POST" else None, {"Host": host})
        check(code == 403, f"403 for {method} {path} Host={host} (got {code})")
check(Upstream.seen.empty(), "no refused request reached the upstream")

conn, response = request("POST", CHAT, BODY, {"X-Test": "stream"})
first = response.readline()
check(first == b"data: one\n" and not Upstream.release.is_set(), "first chunk arrives while the upstream holds the second")
Upstream.release.set()
check(response.read() == b"\ndata: two\n\n", "the rest of the stream arrives")
conn.close()

conn, response = request("POST", CHAT, BODY, {"X-Test": "hang"})
response.readline()
response.close()
conn.close()
check(Upstream.client_gone.wait(WAIT), "an aborted client ends the upstream request")
while not Upstream.seen.empty():
    Upstream.seen.get()

# inner with a stub opencode: bridge, placeholder and no key anywhere in its environment.
os.mkdir(f"{TMP}/bin")
with open(f"{TMP}/bin/opencode", "w") as f:
    f.write(f"""#!{shutil.which("bash")}
env > {TMP}/inner.env
curl -s --retry 50 --retry-connrefused --retry-delay 1 -o /dev/null -w '%{{http_code}}' \\
  -H "Authorization: Bearer $OPENROUTER_API_KEY" -d '{{}}' "$TEST_BASE_URL/chat/completions" > {TMP}/inner.code
""")
os.chmod(f"{TMP}/bin/opencode", 0o755)
with open(INNER) as f:
    inner = f.read()
port = re.search(r"TCP-LISTEN:(\d+)\S* UNIX-CONNECT:/run/oc-openrouter/api\.sock", inner)
check(port is not None, "inner bridges /run/oc-openrouter/api.sock")
if port:
    with open(f"{TMP}/inner", "w") as f:
        f.write(inner.replace("/run/oc-openrouter/api.sock", SOCK))
    env = {"PATH": f"{TMP}/bin:{os.environ['PATH']}", "TEST_BASE_URL": f"http://127.0.0.1:{port[1]}/api/v1"}
    run = subprocess.Popen(["bash", f"{TMP}/inner"], env=env, start_new_session=True)
    run.wait(WAIT)
    os.killpg(run.pid, signal.SIGTERM)
    environment = open(f"{TMP}/inner.env").read()
    check("OPENROUTER_API_KEY=placeholder\n" in environment, "inner exports the placeholder")
    check(KEY not in environment, "inner's environment lacks the key")
    check(open(f"{TMP}/inner.code").read() == "200", "request through inner's bridge")
    check(Upstream.seen.get(timeout=WAIT)[2]["Authorization"] == f"Bearer {KEY}", "the key is added behind the bridge")

# A key change restarts the proxy; running sandboxes keep their socket.
proxy.terminate()
proxy.wait(WAIT)
check(os.path.exists(SOCK), "the socket survives a stop")
proxy = start("sk-or-FAKE-second", f"{TMP}/Caddyfile", log, listener)
check(status("POST", CHAT, BODY) == 200, "chat request after a restart")
check(Upstream.seen.get(timeout=WAIT)[2]["Authorization"] == "Bearer sk-or-FAKE-second", "the new key is used")

upstream.shutdown()
upstream.server_close()
check(status("POST", CHAT, BODY, {"X-Mark": "HEADER-MARK"}) == 502, "502 when the upstream is down")
proxy.terminate()
proxy.wait(WAIT)
log.seek(0)
text = log.read()
check("connection refused" in text, "the log names the upstream error")
for mark in ("sk-or-FAKE", "placeholder", "HEADER-MARK", "BODY-MARK", "X-Mark", "Authorization"):
    check(mark not in text, f"the log lacks {mark}")

if failed:
    print("--- proxy.log\n" + text)
    sys.exit(f"oc-openrouter: {len(failed)} checks failed")
print("oc-openrouter: all checks passed")
