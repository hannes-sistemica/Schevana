#!/usr/bin/env python3
"""Serves web/out on every interface with the headers a page needs to run
threads (cross-origin isolation):

    python3 serve.py [PORT] [--tls CERT KEY]
    python3 serve.py --add-user NAME [--admin]

Users log in, each to a home of their own that the page loads and keeps
(accounts.py), in SCHEVANA_WEB_DATA (~/.local/share/schevana-web); the
LLM relay and the homes need a login, and /clients an admin's.

Port 0 takes a free one, which it prints. /clients shows every page that
reports to it: its state, GPU, frame rate, GPU times, errors and log. With LLM_BASE_URL (and
LLM_API_KEY) set, /llm/... relays to that endpoint (an OpenAI-compatible
one), the key added here; SCHEVANA_LLM_MODEL is the model a page gets
when it asks for "default".
A browser gives WebGPU and threads only to a secure context: localhost, or
HTTPS. From another machine, serve with --tls (a self-signed certificate
will do, once the browser has been told to accept it)."""

import getpass
import http.cookies
import http.server
import json
import os
import ssl
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

from accounts import Accounts

# The pages that have reported, by session: their last telemetry, when it
# came, totals, and their log's last lines (/clients).
sessions = {}
sessions_lock = threading.Lock()


accounts = None


class Isolated(http.server.SimpleHTTPRequestHandler):
    # ------------------------------------------------------------ logins

    def token(self):
        cookie = http.cookies.SimpleCookie(self.headers.get("Cookie", ""))
        return cookie["schevana"].value if "schevana" in cookie else None

    # The user of a live session, or None, having answered 401 with why:
    # "login" (no session) or "replaced" (another session took over).
    def user(self):
        name, why = accounts.session(self.token())
        if name is None:
            self.send_json(401, {"reason": why})
        return name

    def body(self, most=1 << 20):
        n = int(self.headers.get("Content-Length", 0))
        return self.rfile.read(min(n, most)) if n else b""

    def send_json(self, status, value, cookie=None):
        data = json.dumps(value).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        if cookie is not None:
            self.send_header("Set-Cookie", cookie)
        self.end_headers()
        self.wfile.write(data)

    def cookie(self, token, age):
        secure = "; Secure" if self.server.tls else ""
        return (f"schevana={token}; Path=/; HttpOnly; SameSite=Strict; "
                f"Max-Age={age}{secure}")

    # A login is refused (409) while another session of the user's still
    # reports, until the request says to go on ("force"): the page warns
    # that going on disconnects that session.
    def log_in(self):
        try:
            asked = json.loads(self.body())
            name, password = str(asked["user"]), str(asked["password"])
        except (ValueError, KeyError, TypeError):
            self.send_json(400, {"reason": "bad request"})
            return
        if not accounts.check(name, password):
            time.sleep(1)
            self.send_json(403, {"reason": "wrong user or password"})
            return
        other = accounts.active_session(name)
        if other and not asked.get("force"):
            self.send_json(409, {"reason": "active", "address": other["address"],
                                 "agent": other["agent"],
                                 "seconds": round(time.time() - other["since"])})
            return
        token = accounts.log_in(name, self.client_address[0],
                                self.headers.get("User-Agent", ""))
        self.send_json(200, {"user": name}, self.cookie(token, 30 * 86400))

    # The home's files: GET /home/files lists them; /home/file?path=P gets,
    # puts or deletes one.
    def home(self):
        name = self.user()
        if name is None:
            return
        url = urllib.parse.urlparse(self.path)
        if url.path == "/home/files" and self.command == "GET":
            self.send_json(200, accounts.files(name))
            return
        relative = urllib.parse.parse_qs(url.query).get("path", [""])[0]
        if url.path != "/home/file" or accounts.path(name, relative) is None:
            self.send_json(400, {"reason": "bad path"})
        elif self.command == "GET":
            try:
                with open(accounts.path(name, relative), "rb") as f:
                    data = f.read()
            except OSError:
                self.send_json(404, {"reason": "no such file"})
                return
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        elif self.command == "PUT":
            ok = accounts.put(name, relative, self.body(64 * 1024 * 1024))
            self.send_json(200 if ok else 413, {"ok": ok})
        elif self.command == "DELETE":
            self.send_json(200, {"ok": accounts.delete(name, relative)})
        else:
            self.send_json(405, {"reason": "method"})

    def do_PUT(self):
        self.home() if self.path.startswith("/home/") else self.send_error(404)

    def do_DELETE(self):
        self.home() if self.path.startswith("/home/") else self.send_error(404)

    # The page's boot log, which it posts to log: kept in client-log.txt,
    # each line with the address it came from.
    def do_POST(self):
        if self.path == "/login":
            self.log_in()
            return
        if self.path == "/logout":
            accounts.log_out(self.token())
            self.send_json(200, {}, self.cookie("", 0))
            return
        if self.path.startswith("/llm/"):
            if self.user():
                self.relay()
            return
        if self.path == "/telemetry":
            self.telemetry()
            return
        if self.path.split("?")[0] != "/log":
            self.send_error(404)
            return
        n = int(self.headers.get("Content-Length", 0))
        text = self.rfile.read(min(n, 1 << 20)).decode("utf-8", "replace")
        who = self.client_address[0]
        try:
            sent = json.loads(text)
            sid, lines = str(sent["session"]), [str(l) for l in sent["lines"]]
        except (ValueError, KeyError, TypeError):
            sid, lines = "-", text.splitlines()
        with sessions_lock:
            entry = self.session(sid, who)
            entry["log"] = (entry["log"] + lines)[-400:]
        with open("client-log.txt", "a", encoding="utf-8") as log:
            for line in lines:
                log.write(f"{who}  {sid}  {line}\n")
        self.send_response(204)
        self.end_headers()

    def session(self, sid, who):
        entry = sessions.get(sid)
        if entry is None:
            entry = sessions[sid] = {"session": sid, "address": who,
                                     "first": time.time(), "last": time.time(),
                                     "log": [], "totals": {}}
        return entry

    def telemetry(self):
        n = int(self.headers.get("Content-Length", 0))
        try:
            t = json.loads(self.rfile.read(min(n, 1 << 16)))
            sid = str(t["session"])
        except (ValueError, KeyError, TypeError):
            self.send_error(400)
            return
        name, _ = accounts.session(self.token())
        with sessions_lock:
            entry = self.session(sid, self.client_address[0])
            entry["last"] = time.time()
            entry["now"] = t
            entry["user"] = name or ""
            totals = entry["totals"]
            for k in ("frames", "runs", "fences", "slow"):
                totals[k] = totals.get(k, 0) + int(t.get(k, 0))
        self.send_response(204)
        self.end_headers()

    def clients(self):
        now = time.time()
        rows = []
        with sessions_lock:
            for e in sorted(sessions.values(), key=lambda e: -e["last"]):
                t = e.get("now", {})
                runs, fences = t.get("runs", 0), t.get("fences", 0)
                rows.append({
                    "session": e["session"], "address": e["address"],
                    "user": e.get("user", ""),
                    "seen": round(now - e["last"], 1),
                    "state": t.get("state", "?"), "gpu": t.get("gpu", ""),
                    "agent": t.get("agent", ""), "ratio": t.get("ratio"),
                    "size": t.get("size"), "hidden": t.get("hidden"),
                    "uptime": round(t.get("uptime", 0) / 1000),
                    "fps": round(t.get("frames", 0) / 2, 1),
                    "run_ms": round(t["runMs"] / runs, 1) if runs else None,
                    "run_max": round(t.get("runMax", 0)),
                    "fence_ms": round(t["fenceMs"] / fences) if fences else None,
                    "fence_max": round(t.get("fenceMax", 0)),
                    "slow": e["totals"].get("slow", 0),
                    "errors": t.get("errors", 0),
                    "memory_mb": round(t.get("memory", 0) / 1048576),
                    "gpu_mb": round(t.get("gpuMemory", 0) / 1048576),
                    "gpu_held": t.get("gpuHeld", ""),
                    "last_line": e["log"][-1] if e["log"] else "",
                })
        return rows

    # Whether a live session is an admin's; answers 401 or 403 if not.
    def admin(self):
        name = self.user()
        if name and not accounts.admin(name):
            self.send_json(403, {"reason": "admins only"})
            return False
        return bool(name)

    def send_text(self, status, kind, text):
        data = text.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path == "/session":
            name = self.user()
            if name:
                self.send_json(200, {"user": name})
        elif self.path.startswith("/home/"):
            self.home()
        elif self.path.startswith("/llm/"):
            if self.user():
                self.relay()
        elif self.path.startswith("/clients") and not self.admin():
            return
        elif self.path == "/clients.json":
            self.send_text(200, "application/json", json.dumps(self.clients()))
        elif self.path == "/clients":
            self.send_text(200, "text/html; charset=utf-8", CLIENTS_PAGE)
        elif self.path.startswith("/clients/"):
            with sessions_lock:
                e = sessions.get(self.path[len("/clients/"):])
                lines = list(e["log"]) if e else None
            if lines is None:
                self.send_error(404)
            else:
                self.send_text(200, "text/plain; charset=utf-8",
                               "\n".join(lines) + "\n")
        else:
            super().do_GET()

    # Requests for the clients' view and the telemetry would drown the log.
    def log_request(self, code="-", size="-"):
        if not (self.path.startswith(("/clients", "/home/")) or self.path in
                ("/telemetry", "/log", "/session")):
            super().log_request(code, size)

    # The page's LLM, at LLM_BASE_URL: /llm/chat/completions goes to
    # $LLM_BASE_URL/chat/completions, with LLM_API_KEY added here, so that
    # the key never reaches the page. The answer streams back as it comes.
    def relay(self):
        base = os.environ.get("LLM_BASE_URL")
        if not base:
            self.send_error(503, "LLM_BASE_URL is not set where serve.py runs")
            return
        n = int(self.headers.get("Content-Length", 0))
        body = self.rfile.read(n) if n else None
        body = self.with_model(body)
        request = urllib.request.Request(base.rstrip("/") + self.path[4:],
                                         data=body, method=self.command)
        request.add_header("Content-Type",
                           self.headers.get("Content-Type", "application/json"))
        key = os.environ.get("LLM_API_KEY")
        if key:
            request.add_header("Authorization", "Bearer " + key)
        try:
            upstream = urllib.request.urlopen(request, timeout=600)
        except urllib.error.HTTPError as e:
            upstream = e
        except OSError as e:
            self.send_error(502, str(e))
            return
        self.send_response(upstream.status)
        self.send_header("Content-Type",
                         upstream.headers.get("Content-Type", "text/plain"))
        self.end_headers()
        while True:
            chunk = upstream.read1(65536) if hasattr(upstream, "read1") \
                else upstream.read(65536)
            if not chunk:
                break
            self.wfile.write(chunk)
            self.wfile.flush()

    # A page that asks for the model "default" gets SCHEVANA_LLM_MODEL's,
    # where it is set: which model answers is the server's to know.
    @staticmethod
    def with_model(body):
        model = os.environ.get("SCHEVANA_LLM_MODEL")
        if not (body and model):
            return body
        try:
            request = json.loads(body)
        except ValueError:
            return body
        if isinstance(request, dict) and request.get("model") == "default":
            request["model"] = model
            return json.dumps(request).encode("utf-8")
        return body

    def end_headers(self):
        self.send_header("Cross-Origin-Opener-Policy", "same-origin")
        self.send_header("Cross-Origin-Embedder-Policy", "require-corp")
        self.send_header("Cache-Control", "no-cache")
        super().end_headers()


# The clients' view: every page that has reported, newest first, from
# /clients.json each two seconds; a session's name links to its log.
CLIENTS_PAGE = """<!DOCTYPE html>
<html><head><meta charset="utf-8"><title>Schevana clients</title>
<style>
body { font: 13px/1.4 ui-monospace, monospace; background: #1d1f21; color: #c5c8c6;
       margin: 16px; }
table { border-collapse: collapse; width: 100%; }
th, td { text-align: left; padding: 4px 8px; border-bottom: 1px solid #373b41;
         vertical-align: top; }
th { color: #81a2be; font-weight: normal; }
a { color: #8abeb7; }
.gone { color: #707880; } .bad { color: #cc6666; } .ok { color: #b5bd68; }
.small { color: #707880; font-size: 11px; max-width: 420px; overflow: hidden;
         text-overflow: ellipsis; white-space: nowrap; }
</style></head><body>
<h3>Schevana clients</h3>
<table><thead><tr><th>session</th><th>user</th><th>address</th><th>state</th><th>seen</th>
<th>GPU</th><th>ratio, size</th><th>up</th><th>fps</th><th>GPU run ms</th>
<th>fence ms</th><th>slow</th><th>errors</th><th>memory</th><th>GPU memory</th><th>last line</th>
</tr></thead><tbody id="rows"></tbody></table>
<script>
const esc = (s) => String(s ?? '').replace(/[&<>]/g, (c) => ({'&': '&amp;', '<': '&lt;', '>': '&gt;'}[c]));
async function refresh() {
  const rows = await (await fetch('clients.json')).json();
  document.getElementById('rows').innerHTML = rows.map((r) => {
    const gone = r.seen > 6;
    const state = gone ? 'silent ' + Math.round(r.seen) + ' s' : r.state;
    const cls = gone ? 'gone' : r.state === 'failed' || r.errors ? 'bad' : 'ok';
    return `<tr class="${gone ? 'gone' : ''}">
      <td><a href="clients/${esc(r.session)}">${esc(r.session)}</a></td>
      <td>${esc(r.user)}</td><td>${esc(r.address)}</td><td class="${cls}">${esc(state)}</td>
      <td>${esc(r.seen)} s</td><td>${esc(r.gpu)}<div class="small">${esc(r.agent)}</div></td>
      <td>${esc(r.ratio)}, ${esc((r.size || []).join('×'))}${r.hidden ? ' hidden' : ''}</td>
      <td>${esc(r.uptime)} s</td><td>${esc(r.fps)}</td>
      <td>${esc(r.run_ms ?? '-')} / ${esc(r.run_max)}</td>
      <td class="${(r.fence_ms || 0) > 100 ? 'bad' : ''}">${esc(r.fence_ms ?? '-')} / ${esc(r.fence_max)}</td>
      <td>${esc(r.slow)}</td><td class="${r.errors ? 'bad' : ''}">${esc(r.errors)}</td>
      <td>${esc(r.memory_mb)} MB</td>
      <td>${esc(r.gpu_mb)} MB<div class="small" title="${esc(r.gpu_held)}">${esc(r.gpu_held)}</div></td>
      <td class="small">${esc(r.last_line)}</td></tr>`;
  }).join('');
}
refresh();
setInterval(refresh, 2000);
</script></body></html>
"""

args = sys.argv[1:]
data = os.environ.get("SCHEVANA_WEB_DATA",
                      os.path.expanduser("~/.local/share/schevana-web"))
accounts = Accounts(data)
if args and args[0] == "--add-user":
    admin = "--admin" in args
    name = args[1]
    password = getpass.getpass(f"password for {name}: ")
    if password != getpass.getpass("again: "):
        sys.exit("the passwords differ")
    accounts.set_user(name, password, admin)
    print(f"{name} can log in{' (an admin)' if admin else ''}; their home is "
          f"{accounts.home(name)}")
    sys.exit(0)
tls = None
if "--tls" in args:
    at = args.index("--tls")
    tls = args[at + 1 : at + 3]
    del args[at : at + 3]
port = int(args[0]) if args else 8000

os.chdir(os.path.dirname(os.path.abspath(__file__)))
server = http.server.ThreadingHTTPServer(("0.0.0.0", port), Isolated)
server.tls = bool(tls)
if tls:
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(*tls)
    server.socket = context.wrap_socket(server.socket, server_side=True)
print(f"serving on {'https' if tls else 'http'}://0.0.0.0:{server.server_address[1]}/",
      flush=True)
server.serve_forever()
