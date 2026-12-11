#!/usr/bin/env python3
# @zunder.name   Spotify
# @zunder.prefix sp
# @zunder.help sp — now playing: play/pause, next, previous
# @zunder.help sp search <q> — songs, albums, playlists, artists
# @zunder.help sp playlist [name] — your playlists
# @zunder.help sp like — like the current song
# @zunder.help sp unlike — unlike the current song
# @zunder.help sp device — choose a Spotify Connect device
# @zunder.help sp setup — set up or fix the Client ID (shown automatically when none is saved)
import base64, hashlib, http.client, http.server, json, os, re, secrets, shlex, shutil, socket, subprocess, sys, time
import urllib.error, urllib.parse, urllib.request
from pathlib import Path

API, ACCOUNTS, PORT = "https://api.spotify.com/v1", "https://accounts.spotify.com", 47823
REDIRECT = f"http://127.0.0.1:{PORT}/callback"
DASH_URL = "https://developer.spotify.com/dashboard/create"
SCOPES = ("user-read-playback-state user-modify-playback-state user-read-currently-playing "
          "playlist-read-private playlist-read-collaborative user-library-read user-library-modify")
def xdg(var, default): return Path(os.environ.get(var) or Path.home() / default)
CLIENT_FILE = xdg("XDG_CONFIG_HOME", ".config") / "zunder/spotify-client-id"
STATE, CACHE = xdg("XDG_STATE_HOME", ".local/state") / "zunder-sp", xdg("XDG_CACHE_HOME", ".cache") / "zunder-sp"
TOKEN, CACHE_TTL, MAX_ITEMS, MAX_ROWS = STATE / "token.json", 300, 500, 100
URI_RE = re.compile(r"spotify:(track|album|playlist|artist):[A-Za-z0-9]{22}")
TRACK_RE = re.compile(r"spotify:track:[A-Za-z0-9]{22}")
ID_RE, DEV_RE, CID_RE = re.compile(r"[A-Za-z0-9]{22}"), re.compile(r"[A-Za-z0-9]{1,64}"), re.compile(r"[0-9a-f]{32}")
G, G_DEV = "", ""
ZUNDER = shutil.which("zunder") or os.path.expanduser("~/.cache/zunder-trial/zunder-0.3.6/zunder")
SELF = shlex.quote(os.path.realpath(sys.argv[0]))
CMDS = [("search", "Search Spotify", ""), ("playlist", "Your Playlist", ""), ("like", "Like This Song", ""),
        ("unlike", "Unlike This Song", ""), ("device", "Choose Device", G_DEV)]

class Err(Exception): pass
class NotLoggedIn(Exception): pass
class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k): return None
OPEN = urllib.request.build_opener(NoRedirect).open

def R(title, sub="", action=None, hint="", glyph=G, actions=()):
    return {"title": title, "subtitle": sub, "glyph": glyph, "hint": hint, "action": action or {"fill": "sp "}, "actions": list(actions)}
def join(*parts): return " · ".join(p for p in parts if p)
def me(verb, *args): return " ".join([SELF, verb] + [shlex.quote(a) for a in args])
def reopen(text): return f"; {shlex.quote(ZUNDER)} show {shlex.quote(text)}"
def notify(msg):
    try: subprocess.run(["notify-send", "-a", "Spotify", "--", msg])
    except OSError: print(msg, file=sys.stderr)

def pkce_challenge(verifier): return base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
def auth_url(cid, challenge, state):
    return ACCOUNTS + "/authorize?" + urllib.parse.urlencode({
        "client_id": cid, "response_type": "code", "redirect_uri": REDIRECT, "scope": SCOPES,
        "state": state, "code_challenge_method": "S256", "code_challenge": challenge})

def parse(raw, strict=True):
    try: return json.loads(raw) if raw else {}
    except ValueError:
        if strict: raise Err("unreadable answer from Spotify")
        return {}
def http_call(method, url, data=None, headers=None, strict=None):
    strict = method == "GET" if strict is None else strict
    req = urllib.request.Request(url, data=data, method=method, headers=headers or {})
    try:
        with OPEN(req, timeout=10) as r: return r.status, parse(r.read(), strict)
    except urllib.error.HTTPError as e:
        if e.code == 429: raise Err(f"rate limited, retry in {e.headers.get('Retry-After', '?')} s")
        try: body = parse(e.read(), False)
        except (OSError, http.client.HTTPException): body = {}
        return e.code, body
    except (OSError, http.client.HTTPException) as e: raise Err(f"Spotify is unreachable ({type(e).__name__})")
def ok(st, js, what):
    if 200 <= st < 300: return js
    e = js.get("error") if isinstance(js, dict) else None
    raise Err(f"{what}: {(e.get('message') if isinstance(e, dict) else e) or st}")

def client_id():
    try: cid = CLIENT_FILE.read_text().strip()
    except (OSError, ValueError): return None
    return cid if CID_RE.fullmatch(cid) else None
def read_token():
    try: return json.loads(TOKEN.read_text())
    except (OSError, ValueError): return None
def atomic_write(path, text):
    tmp = path.with_name(f"{path.name}.{os.getpid()}.tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    try:
        with os.fdopen(fd, "w") as f:
            f.write(text)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)
    except BaseException:
        tmp.unlink(missing_ok=True)
        raise
def write_token(tok):
    STATE.mkdir(parents=True, exist_ok=True)
    os.chmod(STATE, 0o700)
    atomic_write(TOKEN, json.dumps(tok))
def token_request(**form):
    return http_call("POST", ACCOUNTS + "/api/token", urllib.parse.urlencode(form).encode(),
                     {"Content-Type": "application/x-www-form-urlencoded"}, True)
def access_token(force=False):
    tok = read_token()
    if not tok or "refresh_token" not in tok: raise NotLoggedIn
    if not force and tok.get("expires_at", 0) - 30 > time.time(): return tok["access_token"]
    st, js = token_request(grant_type="refresh_token", refresh_token=tok["refresh_token"], client_id=client_id() or "")
    if st != 200:
        if js.get("error") == "invalid_grant":
            cur = read_token()
            if cur and cur.get("refresh_token") != tok["refresh_token"]: return cur["access_token"]
            TOKEN.unlink(missing_ok=True)
            raise NotLoggedIn
        raise Err(f"token refresh failed ({js.get('error', st)})")
    new = {"access_token": js["access_token"], "refresh_token": js.get("refresh_token", tok["refresh_token"]),
           "expires_at": time.time() + js.get("expires_in", 3600)}
    write_token(new)
    return new["access_token"]

def api(method, path, params=None, body=None):
    url = API + path + ("?" + urllib.parse.urlencode(params) if params else "")
    data = json.dumps(body).encode() if body is not None else (b"" if method != "GET" else None)
    for force in (False, True):
        headers = {"Authorization": "Bearer " + access_token(force)}
        if body is not None: headers["Content-Type"] = "application/json"
        st, js = http_call(method, url, data, headers)
        if st != 401: break
    return st, js

def player():
    st, js = api("GET", "/me/player", {"additional_types": "episode"})
    return None if st == 204 else ok(st, js, "player") or None
def current():
    p = player()
    return p, (p or {}).get("item")
def is_liked(uri):
    r = ok(*api("GET", "/me/library/contains", {"uris": uri}), "liked check")
    return isinstance(r, list) and bool(r) and bool(r[0])
def devices():
    st, js = api("GET", "/me/player/devices")
    return [d for d in (ok(st, js, "devices").get("devices") or []) if d and DEV_RE.fullmatch(d.get("id") or "")]
def host_device(ds): return next((d for d in ds if d.get("name") == socket.gethostname()), None)
def start_app():
    try:
        if subprocess.run(["pgrep", "-x", "spotify"], capture_output=True).returncode == 0: return True
    except OSError: pass
    try: subprocess.Popen(["spotify"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    except OSError: return False
    return True
def wake_device():
    d = host_device(devices())
    if d: return d["id"]
    if start_app():
        for _ in range(15):
            time.sleep(1)
            d = host_device(devices())
            if d: return d["id"]
    other = next(iter(devices()), None)
    if other: return other["id"]
    raise Err("no Spotify device: open Spotify or pick one with `sp device`")

def play(target, offset=None):
    body = {"uris": [target]} if TRACK_RE.fullmatch(target) else {"context_uri": target}
    if offset: body["offset"] = {"uri": offset}
    st, js = api("PUT", "/me/player/play", body=body)
    if st == 404:
        dev = wake_device()
        for _ in range(3):
            st, js = api("PUT", "/me/player/play", {"device_id": dev}, body)
            if st != 404: break
            time.sleep(2)
    ok(st, js, "play")
def toggle():
    p = player()
    if not p: raise Err("nothing is playing (pick a device with `sp device`)")
    ok(*api("PUT", "/me/player/pause" if p.get("is_playing") else "/me/player/play"), "play/pause")
def queue(uri): ok(*api("POST", "/me/player/queue", {"uri": uri}), "queue")
def like(uri, on): ok(*api("PUT" if on else "DELETE", "/me/library", {"uris": uri}), "like" if on else "unlike")
def transfer(dev): ok(*api("PUT", "/me/player", body={"device_ids": [dev], "play": True}), "device")

def login():
    cid = client_id()
    if not cid: raise Err(f"Client ID missing or invalid in {CLIENT_FILE}")
    verifier, state, got = secrets.token_urlsafe(64), secrets.token_urlsafe(16), {}
    class Handler(http.server.BaseHTTPRequestHandler):
        timeout = 5
        def do_GET(self):
            u = urllib.parse.urlparse(self.path)
            q = urllib.parse.parse_qs(u.query)
            if u.path != "/callback" or q.get("state") != [state]: return self.send_error(404)
            got["code"], got["error"] = q.get("code", [""])[0], q.get("error", [""])[0]
            body = (b"zunder: authorization received, you can close this tab." if got["code"] else b"zunder: login denied, you can close this tab.")
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        def log_message(self, *a): pass
    try: srv = http.server.HTTPServer(("127.0.0.1", PORT), Handler)
    except OSError: raise Err(f"login port {PORT} is busy")
    srv.timeout = 5
    try:
        subprocess.Popen(["xdg-open", auth_url(cid, pkce_challenge(verifier), state)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except OSError:
        srv.server_close()
        raise Err("xdg-open not found")
    notify("Spotify login: finish in the browser (2 min)")
    deadline = time.time() + 120
    while "code" not in got and time.time() < deadline: srv.handle_request()
    srv.server_close()
    if not got.get("code"): raise Err(f"login failed ({got['error']})" if got.get("error") else "login cancelled or timed out")
    st, js = token_request(grant_type="authorization_code", code=got["code"], redirect_uri=REDIRECT,
                           client_id=cid, code_verifier=verifier)
    if st != 200: raise Err(f"login failed ({js.get('error_description') or js.get('error') or st})")
    write_token({"access_token": js["access_token"], "refresh_token": js["refresh_token"],
                 "expires_at": time.time() + js.get("expires_in", 3600)})
    refresh()
    notify("Spotify linked")

def save_client_id(cid):
    CLIENT_FILE.parent.mkdir(parents=True, exist_ok=True)
    atomic_write(CLIENT_FILE, cid)
    notify("Spotify: Client ID saved")
    login()

def cached(name, fetch):
    f = CACHE / name
    try:
        if time.time() - f.stat().st_mtime < CACHE_TTL: return json.loads(f.read_text())
    except (OSError, ValueError): pass
    data = fetch()
    try:
        CACHE.mkdir(parents=True, exist_ok=True)
        os.chmod(CACHE, 0o700)
        atomic_write(f, json.dumps(data))
    except OSError: pass
    return data
def refresh():
    for f in CACHE.glob("*.json"): f.unlink(missing_ok=True)

def artists(o): return ", ".join(a.get("name") or "" for a in o.get("artists") or [] if a) or ((o.get("show") or {}).get("name") or "")
def norm(t):
    al = t.get("album") or {}
    return {"uri": t.get("uri") or "", "name": t.get("name") or "?", "artist": artists(t), "album": al.get("name") or "", "album_uri": al.get("uri") or ""}
def track_row(n, play_args=None, again=""):
    if not TRACK_RE.fullmatch(n["uri"]): return None
    qrun = me("--queue", n["uri"]) + (reopen(again) if again else "")
    album = (n.get("album_uri", ""), n["uri"]) if URI_RE.fullmatch(n.get("album_uri", "")) else (n["uri"],)
    return R(n["name"], join(n["artist"], n["album"]), {"run": me("--play", *(play_args or album))}, "track", G,
             [{"title": "Add to queue", "run": qrun}, {"title": "Like", "run": me("--like", n["uri"])}])
def ctx_row(o, kind, sub):
    if not URI_RE.fullmatch(o.get("uri") or ""): return None
    return R(o.get("name") or "?", sub, {"run": me("--play", o["uri"])}, kind)

def search_rows(js, again):
    def items(key): return [o for o in (js.get(key) or {}).get("items") or [] if o]
    rows = [track_row(norm(t), again=again) for t in items("tracks")]
    rows += [ctx_row(a, "album", artists(a)) for a in items("albums")]
    rows += [ctx_row(p, "playlist", "by " + name if (name := (p.get("owner") or {}).get("display_name")) else "") for p in items("playlists")]
    rows += [ctx_row(a, "artist", "") for a in items("artists")]
    return [r for r in rows if r] or [R("No results", "try other words", {"fill": "sp search "})]
def view_search(rest):
    text = rest[:-1].strip()[:200] if rest.endswith("!") else rest
    if not text: return [R("Search Spotify", "type a song, album, playlist or artist", {"fill": "sp search "})]
    if not rest.endswith("!"): return [R(f"Search Spotify: {text}", "Enter shows the results", {"fill": f"sp search {text}!"})]
    st, js = api("GET", "/search", {"q": text, "type": "track,album,playlist,artist", "limit": 5})
    return search_rows(ok(st, js, "search"), f"sp search {text}!")

def fetch_playlists():
    mid = ok(*api("GET", "/me"), "profile").get("id")
    out, offset = [], 0
    while offset < MAX_ITEMS:
        js = ok(*api("GET", "/me/playlists", {"limit": 50, "offset": offset}), "playlists")
        raw = js.get("items") or []
        for p in raw:
            if not p or not ID_RE.fullmatch(p.get("id") or ""): continue
            owner = p.get("owner") or {}
            out.append({"id": p["id"], "name": p.get("name") or "?", "owner": owner.get("display_name") or owner.get("id") or "",
                        "listable": (bool(mid) and owner.get("id") == mid) or bool(p.get("collaborative")),
                        "total": (p.get("items") or p.get("tracks") or {}).get("total")})
        if not js.get("next") or not raw: break
        offset += len(raw)
    return out
def view_playlists(rest):
    rows = []
    for p in cached("playlists.json", fetch_playlists):
        if rest.lower() not in p["name"].lower(): continue
        sub = join(p["owner"], f"{p['total']} songs" if p["total"] is not None else "", "" if p["listable"] else "followed, songs not listable")
        acts = [{"title": "Show songs", "fill": f"sp tracks {p['id']} "}] if p["listable"] else []
        rows.append(R(p["name"], sub, {"run": me("--play", f"spotify:playlist:{p['id']}")}, "playlist", G, acts))
    if not rows: return [R(f'No playlist matches "{rest}"' if rest else "No playlists", "sp playlist lists them all", {"fill": "sp playlist "})]
    if not rest: rows.append(R("Refresh playlists", "reload from Spotify", {"run": me("--refresh") + reopen("sp playlist ")}))
    return rows

def fetch_tracks(pid):
    out, offset = [], 0
    while offset < MAX_ITEMS:
        st, js = api("GET", f"/playlists/{pid}/items", {"limit": 50, "offset": offset})
        try: raw = ok(st, js, "playlist songs").get("items") or []
        except Err as e:
            if st == 403: raise Err(f"{e} (songs are listed only for your own or collaborative playlists)")
            raise
        for it in raw:
            t = it and (it.get("item") or it.get("track"))
            if t and t.get("type", "track") == "track" and TRACK_RE.fullmatch(t.get("uri") or ""): out.append(norm(t))
        if not js.get("next") or not raw: break
        offset += len(raw)
    return out
def view_tracks(rest):
    pid, _, flt = rest.partition(" ")
    if not ID_RE.fullmatch(pid): return [R("Pick a playlist first", "sp playlist", {"fill": "sp playlist "})]
    ctx, flt = f"spotify:playlist:{pid}", flt.strip().lower()
    hits = [n for n in cached(f"tracks-{pid}.json", lambda: fetch_tracks(pid)) if not flt or flt in f"{n['name']} {n['artist']} {n['album']}".lower()]
    rows = [R("Play playlist", "from the first song", {"run": me("--play", ctx)}, "playlist")]
    rows += [track_row(n, (ctx, n["uri"]), f"sp tracks {pid} {flt}".rstrip()) for n in hits[:MAX_ROWS]]
    if len(hits) > MAX_ROWS: rows.append(R(f"{len(hits) - MAX_ROWS} more songs", "type words to filter", {"fill": f"sp tracks {pid} "}))
    if not hits: rows.append(R(f'No song matches "{flt}"' if flt else "This playlist is empty", "", {"fill": f"sp tracks {pid} "}))
    return rows

def view_devices(rest):
    ds = devices()
    rows = [R(d.get("name") or "?", join(d.get("type") or "", "active" if d.get("is_active") else "available"),
              {"run": me("--device", d["id"])}, "device", G_DEV)
            for d in sorted(ds, key=lambda d: not d.get("is_active")) if rest.lower() in (d.get("name") or "").lower()]
    if not rows: rows = [R(f'No device matches "{rest}"' if rest else "No device found", "sp device lists them all", {"fill": "sp device "})]
    if not rest and not host_device(ds): rows.append(R("Start Spotify on this computer", "then pick it here", {"run": "spotify"}, "app", G_DEV))
    return rows
def view_like(kw):
    _, t = current()
    if not t: return [R("Nothing playing", "start a song first", {"fill": "sp "})]
    if not TRACK_RE.fullmatch(t.get("uri") or ""): return [R("Not a song", "only songs can be liked", {"fill": "sp "})]
    n, on = norm(t), kw == "like"
    try: liked = is_liked(n["uri"])
    except Err: liked = None
    note = "already liked" if liked and on else ("not liked" if liked is False and not on else "")
    return [R(f"{'Like' if on else 'Unlike'} {n['name']}", join(n["artist"], note), {"run": me("--like" if on else "--unlike", n["uri"])},
              "like" if on else "unlike")]
def view_now():
    p, t = current()
    if not p: return [R("Nothing playing", "pick a device with sp device", {"fill": "sp device "})]
    n = norm(t) if t else None
    heart = ""
    if n and TRACK_RE.fullmatch(n["uri"]):
        try: heart = "♥" if is_liked(n["uri"]) else ""
        except Err: pass
    title = n["name"] if n else f"Playing: {p.get('currently_playing_type') or 'unknown'}"
    sub = join(n["artist"] if n else "", (p.get("device") or {}).get("name") or "", heart)
    return [R(title, sub, {"run": me("--toggle")}, "pause" if p.get("is_playing") else "play"),
            R("Next", "", {"run": me("--next")}, "next", ""), R("Previous", "", {"run": me("--prev")}, "previous", "")]

def commands(prefix):
    return [R(title, "", {"fill": f"sp {kw} "}, kw, glyph) for kw, title, glyph in CMDS if kw.startswith(prefix)]
def setup_rows(rest):
    if not rest:
        return [R("Create a Spotify App", "opens the dashboard; add a Redirect URI before saving", {"run": "xdg-open " + shlex.quote(DASH_URL)}, "step 1"),
                R("Copy Redirect URI", "paste this into the app's Redirect URIs field", {"copy": REDIRECT}, "step 2"),
                R("Paste Client ID", "fills `sp setup `: paste the 32-character Client ID after it and press Enter", {"fill": "sp setup "}, "step 3")]
    if not CID_RE.fullmatch(rest):
        return [R("Paste your Spotify Client ID here", "32 hex characters, from the app's Settings page", {"fill": "sp setup "}, "step 3")]
    return [R("Save This Client ID", "saves it, then opens Spotify to log in", {"run": me("--setup", rest)}, "step 3")]
def views(q):
    q = q.strip()
    kw, _, rest = q.partition(" ")
    kw, rest = kw.lower(), rest.strip()
    if kw == "setup": return setup_rows(rest)
    if not client_id():
        return [R("Spotify: no Client ID set up yet", f"saved to {CLIENT_FILE}", {"fill": "sp setup "})]
    if not read_token(): return [R("Log in to Spotify", "opens the browser once", {"run": me("--login")})]
    if kw == "search": return view_search(rest)
    if kw == "playlist": return view_playlists(rest)
    if kw == "tracks": return view_tracks(rest)
    if kw in ("like", "unlike"): return view_like(kw)
    if kw == "device": return view_devices(rest)
    if not q:
        try: now = view_now()
        except Err as e: now = [R(f"Spotify: {e}", "", {"fill": "sp "})]
        return now + commands("")
    return commands(kw) if " " not in q and commands(kw) else [R(f"Search Spotify: {q}", "Enter shows the results", {"fill": f"sp search {q}!"})]
def show(q):
    try: rows = views(q)
    except NotLoggedIn: rows = [R("Log in to Spotify", "the session expired", {"run": me("--login")})]
    except Err as e: rows = [R(f"Spotify: {e}", "Enter goes back", {"fill": "sp "})]
    except Exception as e: rows = [R(f"Spotify: {type(e).__name__}: {e}", "unexpected, Enter goes back", {"fill": "sp "})]
    for r in rows: print(json.dumps(r))

def check(verb, args):
    if verb in ("--login", "--toggle", "--next", "--prev", "--refresh"): return not args
    if verb == "--play": return 1 <= len(args) <= 2 and bool(URI_RE.fullmatch(args[0])) and (len(args) == 1 or bool(TRACK_RE.fullmatch(args[1])))
    if verb in ("--queue", "--like", "--unlike"): return len(args) == 1 and bool(TRACK_RE.fullmatch(args[0]))
    if verb == "--device": return len(args) == 1 and bool(DEV_RE.fullmatch(args[0]))
    if verb == "--setup": return len(args) == 1 and bool(CID_RE.fullmatch(args[0]))
    return False
DONE = {"--queue": "added to the queue", "--like": "liked", "--unlike": "removed from Liked Songs"}
def act(argv):
    verb, args = argv[0], argv[1:]
    if not check(verb, args): return notify("Spotify: bad action")
    try:
        if verb == "--login": login()
        elif verb == "--play": play(*args)
        elif verb == "--toggle": toggle()
        elif verb == "--next": ok(*api("POST", "/me/player/next"), "next")
        elif verb == "--prev": ok(*api("POST", "/me/player/previous"), "previous")
        elif verb == "--queue": queue(args[0])
        elif verb == "--like": like(args[0], True)
        elif verb == "--unlike": like(args[0], False)
        elif verb == "--device": transfer(args[0])
        elif verb == "--setup": save_client_id(args[0])
        elif verb == "--refresh": refresh()
        if verb in DONE: notify(f"Spotify: {DONE[verb]}")
    except NotLoggedIn: notify("Spotify: not logged in, open sp")
    except Err as e: notify(f"Spotify: {e}")
    except Exception as e: notify(f"Spotify: {type(e).__name__}: {e}")

def selftest():
    assert pkce_challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
    u = auth_url("0" * 32, "chal", "st")
    assert "code_challenge_method=S256" in u and "state=st" in u and "redirect_uri=http%3A%2F%2F127.0.0.1%3A47823%2Fcallback" in u
    good, ctx, alb = "spotify:track:" + "a" * 22, "spotify:playlist:" + "b" * 22, "spotify:album:" + "e" * 22
    assert check("--play", [good]) and check("--play", [ctx, good]) and check("--device", ["d" * 40]) and check("--login", [])
    for bad in (("--play", [good + "; reboot"]), ("--play", ["spotify:local:a:b:c"]), ("--play", [good, ctx]), ("--queue", [ctx]),
                ("--device", ["a b"]), ("--like", []), ("--rm", [])):
        assert not check(*bad), bad
    assert parse(b"fWIQiXWMXn9y", False) == {} and parse(b"", True) == {} and parse(b'{"a": 1}') == {"a": 1}
    try: parse(b"fWIQiXWMXn9y")
    except Err: pass
    else: raise AssertionError("strict parse accepted a non-JSON body")
    track = {"uri": good, "name": "T", "artists": [{"name": "A"}, None], "album": {"name": "L", "uri": alb}}
    js = {"tracks": {"items": [None, track, {"uri": good + "x", "name": "bad"}]},
          "albums": {"items": [{"uri": alb, "name": "Al", "artists": [{"name": "A"}]}]},
          "playlists": {"items": [None, {"uri": ctx, "name": "P", "owner": {"display_name": "O"}}]}, "artists": {"items": []}}
    rows = search_rows(js, "sp search x!")
    assert [r["hint"] for r in rows] == ["track", "album", "playlist"], rows
    assert rows[0]["action"]["run"].endswith(f"--play {alb} {good}"), rows[0]["action"]
    assert rows[0]["actions"][0]["run"].count("; ") == 1
    assert track_row({"uri": good, "name": "T", "artist": "", "album": ""})["action"]["run"].endswith(f"--play {good}")
    assert [r["hint"] for r in commands("")] == [c[0] for c in CMDS] and [r["hint"] for r in commands("pl")] == ["playlist"] and commands("x") == []
    assert [c[1] for c in CMDS] == ["Search Spotify", "Your Playlist", "Like This Song", "Unlike This Song", "Choose Device"]
    assert [r["glyph"] for r in commands("")] == ["", "", "", "", G_DEV], "every command has its own glyph, the device one shared with the device rows"
    assert [(r["title"], r["subtitle"], r["hint"], r["action"]) for r in commands("")] == [(c[1], "", c[0], {"fill": f"sp {c[0]} "}) for c in CMDS], "command rows: label + command only"

    globals().update(client_id=lambda: None)
    assert views("")[0] == R("Spotify: no Client ID set up yet", f"saved to {CLIENT_FILE}", {"fill": "sp setup "})
    assert views("foo")[0]["title"] == "Spotify: no Client ID set up yet", "any query before setup shows the same entry row"
    s0 = setup_rows("")
    assert [r["hint"] for r in s0] == ["step 1", "step 2", "step 3"]
    assert s0[0]["action"] == {"run": "xdg-open " + shlex.quote(DASH_URL)}
    assert s0[1]["action"] == {"copy": REDIRECT}
    assert s0[2]["action"] == {"fill": "sp setup "}
    assert views("setup")[0]["action"] == s0[0]["action"], "bare 'setup' shows the same 3 guidance rows"
    cid32 = "a" * 32
    bad = setup_rows("not hex!")
    assert bad[0]["title"] == "Paste your Spotify Client ID here" and bad[0]["action"] == {"fill": "sp setup "}
    globals().update(client_id=lambda: "b" * 32)
    assert views("setup " + cid32)[0]["title"] == "Save This Client ID", "setup is reachable even once a (wrong) Client ID is already saved"
    globals().update(client_id=lambda: None)
    assert views("setup " + "a" * 31)[0]["title"] == "Paste your Spotify Client ID here", "31 chars (too short) still shows the prompt"
    saverow = setup_rows(cid32)
    assert saverow[0]["title"] == "Save This Client ID" and saverow[0]["action"] == {"run": me("--setup", cid32)}
    assert views("setup " + cid32)[0]["action"] == {"run": me("--setup", cid32)}
    assert check("--setup", [cid32]) and not check("--setup", []) and not check("--setup", [cid32, cid32]) and not check("--setup", ["X" * 32])
    import tempfile
    calls = []
    globals().update(notify=lambda m: calls.append(m), login=lambda: calls.append("login()"))
    with tempfile.TemporaryDirectory() as d:
        globals().update(CLIENT_FILE=Path(d) / "sub" / "spotify-client-id")
        save_client_id(cid32)
        assert CLIENT_FILE.read_text() == cid32
    assert calls == ["Spotify: Client ID saved", "login()"]

    pid = "p" * 22
    lists = [{"id": pid, "name": "Night", "owner": "me", "listable": True, "total": 3},
             {"id": "q" * 22, "name": "Other", "owner": "o", "listable": False, "total": None}]
    songs = [norm(track), norm({**track, "uri": "spotify:track:" + "z" * 22, "name": "Zed"})]
    seen = []
    def fake_api(method, path, params=None, body=None):
        seen.append((method, path, params))
        if path == "/me/player": return 200, {"is_playing": True, "item": track, "device": {"name": "x1"}}
        if path == "/me/library/contains": return 200, [True]
        if path == "/me/player/devices": return 200, {"devices": [{"id": "d" * 40, "name": "x1", "type": "Computer", "is_active": True}]}
        if path == "/search": return 200, js
        raise AssertionError(path)
    globals().update(api=fake_api, client_id=lambda: "0" * 32, read_token=lambda: {"refresh_token": "r"},
                     cached=lambda name, fetch: lists if name.startswith("playlists") else songs)
    assert [r["hint"] for r in views("li")] == ["like"] and [r["hint"] for r in views("unl")] == ["unlike"]
    assert views("like")[0]["title"] == "Like T" and "already liked" in views("like")[0]["subtitle"]
    assert views("unlike")[0]["title"] == "Unlike T" and views("unlike")[0]["subtitle"] == "A"
    assert views("search foo")[0]["action"] == {"fill": "sp search foo!"}
    assert views("hello world")[0]["action"] == {"fill": "sp search hello world!"} and views("hello")[0]["hint"] == ""
    now = views("")
    assert [r["hint"] for r in now[:3]] == ["pause", "next", "previous"] and "♥" in now[0]["subtitle"], "the song, next and previous come first"
    assert [r["hint"] for r in now[3:]] == [c[0] for c in CMDS], "then the commands"
    assert [r["glyph"] for r in now[:3]] == [G, "", ""], "the song keeps the Spotify glyph; next and previous have theirs"
    views("search a!")
    assert seen[-1][1] == "/search" and seen[-1][2]["q"] == "a"
    pl = views("playlist")
    assert [r["title"] for r in pl] == ["Night", "Other", "Refresh playlists"] and len(pl[0]["actions"]) == 1 and pl[1]["actions"] == []
    assert views("playlist zzz")[0]["title"].startswith("No playlist matches")
    tr = views("tracks " + pid)
    assert [r["hint"] for r in tr] == ["playlist", "track", "track"] and tr[1]["action"]["run"].endswith(f"--play spotify:playlist:{pid} {good}")
    assert views("tracks " + pid + " zed")[1]["title"] == "Zed" and len(views("tracks " + pid + " zed")) == 2
    assert views("tracks " + pid + " zzz")[-1]["title"].startswith("No song matches")
    assert views("tracks nope")[0]["title"] == "Pick a playlist first"
    assert views("device zzz")[0]["title"].startswith("No device matches") and "active" in views("device")[0]["subtitle"]
    for r in now + pl + tr + rows + views("device") + views("search a!") + s0 + bad + saverow:
        assert r["title"] and len(r["action"]) == 1 and set(r["action"]) <= {"run", "fill", "copy"}, r
        for a in r["actions"]: assert a["title"] and len({"run", "fill"} & set(a)) == 1, a
    print("selftest ok")

if __name__ == "__main__":
    a = sys.argv[1:]
    if a[:1] == ["--selftest"]: selftest()
    elif a[:1] and a[0].startswith("--"): act(a)
    else: show(a[0] if a else "")
