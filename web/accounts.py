"""Users, their sessions and their homes, for serve.py.

A user has a name, a password (kept as a PBKDF2 hash) and a home: a folder
of their own that the page loads into Schevana's home before it boots and
writes back as it changes, so that each user's system (their apps, looks
and start file, ~/.schevana.d and the rest) is theirs in any browser.

A user has one session at a time. Logging in where another session of
theirs still reports (within ACTIVE_SECONDS) is refused until the person
says to go on; the other session is then replaced, and every request it
makes after that is answered 401 with the reason "replaced", so that it
stops writing the home.

Everything lives in a data folder: users.json, sessions.json, and
homes/<user>/."""

import hashlib
import hmac
import json
import os
import secrets
import threading
import time

ACTIVE_SECONDS = 15
MOST_FILE_BYTES = 32 * 1024 * 1024


class Accounts:
    def __init__(self, folder):
        self.folder = folder
        self.lock = threading.Lock()
        os.makedirs(os.path.join(folder, "homes"), exist_ok=True)
        self.users = self.read("users.json", {})
        self.sessions = self.read("sessions.json", {})

    def read(self, name, otherwise):
        try:
            with open(os.path.join(self.folder, name), encoding="utf-8") as f:
                return json.load(f)
        except (OSError, ValueError):
            return otherwise

    def write(self, name, value):
        path = os.path.join(self.folder, name)
        with open(path + ".new", "w", encoding="utf-8") as f:
            json.dump(value, f, indent=1)
        os.chmod(path + ".new", 0o600)
        os.replace(path + ".new", path)

    # ------------------------------------------------------------ users

    @staticmethod
    def hash(password, salt):
        return hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"),
                                   bytes.fromhex(salt), 200000).hex()

    def set_user(self, name, password, admin=False):
        if not name or "/" in name or name.startswith("."):
            raise ValueError("a user's name can't be empty, hold /, or start with .")
        salt = secrets.token_hex(16)
        with self.lock:
            self.users[name] = {"salt": salt, "hash": self.hash(password, salt),
                                "admin": admin}
            self.write("users.json", self.users)
        os.makedirs(self.home(name), exist_ok=True)

    # Users added from the command line (serve.py --add-user) while the
    # server runs: users.json is read again when it has changed.
    def fresh_users(self):
        try:
            mtime = os.stat(os.path.join(self.folder, "users.json")).st_mtime
        except OSError:
            return
        if mtime != getattr(self, "users_mtime", None):
            self.users_mtime = mtime
            self.users = self.read("users.json", {})

    def check(self, name, password):
        self.fresh_users()
        user = self.users.get(name)
        if not user:
            return False
        return hmac.compare_digest(self.hash(password, user["salt"]), user["hash"])

    def admin(self, name):
        self.fresh_users()
        return bool(self.users.get(name, {}).get("admin"))

    # ------------------------------------------------------------ sessions

    def active_session(self, name):
        """The user's session that reported within ACTIVE_SECONDS, if any."""
        now = time.time()
        for token, s in self.sessions.items():
            if (s["user"] == name and not s.get("replaced")
                    and now - s.get("seen", 0) < ACTIVE_SECONDS):
                return s
        return None

    def log_in(self, name, address, agent):
        """A new session for name; the user's other sessions are replaced."""
        token = secrets.token_urlsafe(32)
        now = time.time()
        with self.lock:
            for s in self.sessions.values():
                if s["user"] == name and not s.get("replaced"):
                    s["replaced"] = now
            self.sessions[token] = {"user": name, "address": address,
                                    "agent": agent, "since": now, "seen": now}
            self.sessions = {t: s for t, s in self.sessions.items()
                             if now - s.get("seen", 0) < 30 * 86400}
            self.write("sessions.json", self.sessions)
        return token

    def log_out(self, token):
        with self.lock:
            if self.sessions.pop(token, None):
                self.write("sessions.json", self.sessions)

    def session(self, token):
        """(user, None) for a live session, (None, why) otherwise: why is
        "replaced" or "login"."""
        s = self.sessions.get(token) if token else None
        if s is None:
            return None, "login"
        if s.get("replaced"):
            return None, "replaced"
        s["seen"] = time.time()
        return s["user"], None

    # ------------------------------------------------------------ homes

    def home(self, name):
        return os.path.join(self.folder, "homes", name)

    def path(self, name, relative):
        """The file relative names in name's home, or None where it would
        leave the home."""
        if not relative or relative.startswith("/") or "\0" in relative:
            return None
        home = os.path.realpath(self.home(name))
        full = os.path.realpath(os.path.join(home, relative))
        return full if full.startswith(home + os.sep) else None

    def files(self, name):
        home = self.home(name)
        found = []
        for folder, _, names in os.walk(home):
            for n in names:
                full = os.path.join(folder, n)
                st = os.stat(full)
                found.append({"path": os.path.relpath(full, home),
                              "size": st.st_size, "mtime": st.st_mtime})
        return found

    def put(self, name, relative, data):
        full = self.path(name, relative)
        if full is None or len(data) > MOST_FILE_BYTES:
            return False
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full + ".new", "wb") as f:
            f.write(data)
        os.replace(full + ".new", full)
        return True

    def delete(self, name, relative):
        full = self.path(name, relative)
        if full is None:
            return False
        try:
            os.remove(full)
        except FileNotFoundError:
            pass
        return True
