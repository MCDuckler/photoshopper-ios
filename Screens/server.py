"""A stand-in for the Photoshopper engine, just enough to look at the app: made-up photos
(coloured gradients), albums, folders, a board, a feed and a gallery. Edits are kept while it runs.

    python3 server.py 8199
"""
import colorsys, datetime, json, random, re, struct, sys, time, zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

R = random.Random(7)
ROOT = "/photos"
NAMES = ["Harbour", "Alps", "Summer Party", "Night Walk", "Concert", "Winter Light", "Road Trip", "Studio", "Old Town",
         "Lake", "Market", "Graduation", "Forest", "Skate Park", "Rehearsal", "Coast"]


def library():
    day = datetime.datetime(2026, 12, 20, 18, 0)
    photos, albums = [], []
    for shoot in range(130):
        n = R.choice([4, 9, 18, 30, 55])
        name = NAMES[shoot % len(NAMES)] + ("" if shoot < len(NAMES) else " %d" % (shoot // len(NAMES) + 1))
        ids = []
        hue = R.random()
        for i in range(n):
            at = day - datetime.timedelta(minutes=3 * i)
            wide = R.random() < 0.72
            recent = shoot < 9
            pid = "%016x" % R.getrandbits(64)
            folder = "%d/%s %s" % (at.year, at.strftime("%Y-%m-%d"), name)
            photos.append({
                "id": pid, "filename": "DSC%05d.ARW" % (90000 - len(photos)), "w": 6000 if wide else 4000, "h": 4000 if wide else 6000,
                "capture_dt": at.strftime("%Y:%m:%d %H:%M:%S"), "rating": R.choice([0, 0, 0, 0, 3, -1]) if recent else R.choice([0, 3, 3, 4, 4, 5, -1] if shoot % 7 == 0 else [3, 3, 4, 4, 5, -1]),
                "has_edit": R.random() < 0.4, "edited_at": 1.0, "camera": R.choice(["ILCE-7M3", "ILCE-7M3", "X-T5"]), "favorite": R.random() < 0.04,
                "hidden": False, "deleted_at": None, "film": R.choice([None, "kodak_portra_400", "ilford_hp5_plus"]),
                "lens": R.choice(["FE 35mm F1.8", "FE 85mm F1.8", "FE 24-70mm F2.8 GM"]), "focal_mm": 35.0, "fnumber": 1.8, "exposure": "1/250", "iso": 400,
                "caption": None, "keywords": ["people"] if shoot % 5 == 0 else [], "kind": "raw", "pair_id": None,
                "path": "%s/%s/%d.ARW" % (ROOT, folder, i), "_hue": (hue + R.uniform(-0.05, 0.05)) % 1})
            ids.append(pid)
        if shoot % 3 != 2:
            albums.append({"id": shoot + 1, "name": name, "count": n, "published": int(shoot in (1, 4)), "order_mode": "date",
                           "pinned": shoot in (1, 3, 6, 9), "cover_id": ids[n // 2], "created_at": 1.0, "_ids": ids})
        day -= datetime.timedelta(days=R.choice([1, 6, 20, 45, 70]))
    return photos, albums


PHOTOS, ALBUMS = library()
BY_ID = {p["id"]: p for p in PHOTOS}
PNG = {}
EDITS = {p["id"]: {} for p in PHOTOS if p["has_edit"]}


def feed():
    """14 posts, the second with three photos, and five photos not placed."""
    ids = [p["id"] for p in PHOTOS[40:61]]
    item = {"w": 1, "h": 1, "rot": 0, "z": 0, "parent": None, "photo_id": None, "data": {}, "updated_at": 1.0}
    posts = [{**item, "id": "post%d" % i, "kind": "frame", "x": 0, "y": i} for i in range(14)]
    into = [0, 1, 1, 1] + list(range(2, 14)) + [None] * 5
    photos = [{**item, "id": "shot%d" % i, "kind": "photo", "photo_id": pid, "x": i, "y": 0, "parent": None if into[i] is None else "post%d" % into[i]}
              for i, pid in enumerate(ids)]
    covers = [next(p["photo_id"] for p in photos if p["parent"] == f["id"]) for f in posts]
    return ({"id": 7, "name": "Night Diary", "album_id": None, "updated_at": 2.0, "kind": "feed", "photos": 16, "posts": 14, "cover_id": covers[0], "cover_ids": covers[:9]},
            {"id": 7, "name": "Night Diary", "album_id": None, "bg": "dots", "version": 1, "kind": "feed", "items": posts + photos})


FEED, FEED_DOC = feed()


def people():
    """Nine people, three of them with a name; each on some of the newer photos."""
    names = ["Anna", "Ben", "Clara", None, None, None, None, None, None]
    who, faces, n = [], {}, 100
    for i, name in enumerate(names):
        theirs = []
        for p in PHOTOS[i * 11:i * 11 + 40 - 4 * i]:
            n += 1
            faces[n] = {"photo": p["id"], "person": i + 1}
            theirs.append(n)
        who.append({"id": i + 1, "name": name, "hidden": False, "cover": theirs[0]})
    return who, faces


PEOPLE, FACES = people()
PAIRS = [{"a": 1, "b": 4, "likeness": 0.38}, {"a": 5, "b": 6, "likeness": 0.34}]


def face(n):
    """A drawn face: a round head on a colour of its own."""
    hue, s, rows = (n * 0.37) % 1, 96, []
    back, skin, hair = (bytes(int(v * 255) for v in colorsys.hsv_to_rgb(*c)) for c in ((hue, 0.35, 0.8), (0.07, 0.35, 0.95), ((hue + 0.5) % 1, 0.6, 0.35)))
    for y in range(s):
        row = b"\0"
        for x in range(s):
            head = ((x - 48) / 27) ** 2 + ((y - 52) / 34) ** 2 < 1
            eye = min((x - 38) ** 2, (x - 58) ** 2) + (y - 48) ** 2 < 12 or (abs(y - 68) < 2 and abs(x - 48) < 10)
            row += hair if head and (y < 34 or eye) else skin if head else back
        rows.append(row)
    def chunk(t, d):
        return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d))
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", s, s, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(b"".join(rows))) + chunk(b"IEND", b"")


def person_list():
    out = [{**p, "photos": len({f["photo"] for f in FACES.values() if f["person"] == p["id"]})} for p in PEOPLE]
    return sorted(out, key=lambda p: (p["name"] is None, -p["photos"]))


def public(o):
    return {k: v for k, v in o.items() if not k.startswith("_")}


def picture(p, long_edge):
    """A sky over ground, in the shoot's colour."""
    key = (p["id"], long_edge)
    if key not in PNG:
        w, h = (long_edge, long_edge * 2 // 3) if p["w"] > p["h"] else (long_edge * 2 // 3, long_edge)
        horizon = 0.45 + (int(p["id"][:2], 16) / 255) * 0.25
        rows = []
        for y in range(h):
            t = y / h
            sky = t < horizon
            c = colorsys.hsv_to_rgb(p["_hue"] if sky else (p["_hue"] + 0.45) % 1, 0.35 + 0.4 * t, (0.95 - 0.45 * t) if sky else 0.5 * (1.2 - t))
            rows.append(b"\0" + bytes(int(v * 255) for v in c) * w)
        def chunk(t, d):
            return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d))
        PNG[key] = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(b"".join(rows), 1)) + chunk(b"IEND", b"")
    return PNG[key]


def folders():
    n = {}
    for p in PHOTOS:
        f = p["path"][len(ROOT) + 1:].rsplit("/", 1)[0]
        n[f] = n.get(f, 0) + 1
    return [{"path": k, "count": v} for k, v in n.items()]


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def reply(self, body, kind="application/json", code=200):
        if not isinstance(body, bytes):
            body = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        u = urlparse(self.path)
        q = {k: v[0] for k, v in parse_qs(u.query).items()}
        path = u.path
        if m := re.fullmatch(r"/api/photos/(\w{16})/(\w+)", path):
            p = BY_ID.get(m[1])
            if not p:
                return self.reply({"detail": "no photo"}, code=404)
            if m[2] == "edit":
                return self.reply({"recipe": EDITS[p["id"]], "preset_id": None}) if p["id"] in EDITS else self.reply({"detail": "no edit"}, code=404)
            if m[2] == "faces":
                name = {p["id"]: p["name"] for p in PEOPLE}
                return self.reply({"items": [{"id": n, "box": [0.1, 0.1, 0.3, 0.3], "person": f["person"], "name": name.get(f["person"]), "sure": False} for n, f in FACES.items() if f["photo"] == p["id"]]})
            if "thumb" in m[2]:
                return self.reply(picture(p, 96), "image/png")
            if "preview" in m[2]:
                return self.reply(picture(p, 300), "image/png")
            return self.reply({"items": []})
        if m := re.fullmatch(r"/api/albums/(\d+)", path):
            a = next((a for a in ALBUMS if a["id"] == int(m[1])), None)
            return self.reply({**public(a), "members": a["_ids"]}) if a else self.reply({}, code=404)
        if path == "/api/people":
            return self.reply({"on": True, "ready": True, "fetched": 0, "working": False, "waits": None, "error": None, "total": 2000, "done": 2000, "people": person_list()})
        if path == "/api/people/members":
            return self.reply({"items": [{"id": p["id"], "ids": sorted({f["photo"] for f in FACES.values() if f["person"] == p["id"]})} for p in PEOPLE]})
        if path == "/api/people/suggestions":
            return self.reply({"items": PAIRS})
        if m := re.fullmatch(r"/api/faces/(\d+)/thumb", path):
            return self.reply(face(int(m[1])), "image/png")
        if path == "/api/auto/taste":
            return self.reply({"film": {"corrections": 9, "lean": -0.3}, "plain": {"corrections": 0, "lean": 0}})
        if path == "/api/health":
            return self.reply({"ok": True, "service": "Photoshopper3000", "version": "screens", "library": 1})
        if path == "/api/changes":
            return self.reply({"items": [], "head": 1, "more": False})
        if path == "/api/albums":
            return self.reply({"items": [public(a) for a in ALBUMS]})
        if path == "/api/folders":
            return self.reply({"items": folders()})
        if path == "/api/photos/ids":
            return self.reply({"ids": [p["id"] for p in PHOTOS[:12]], "total": 12})
        if path == "/api/photos/items":
            return self.reply({"items": [public(BY_ID[i]) for i in q["ids"].split(",") if i in BY_ID]})
        if path == "/api/photos":
            if "deleted" in q:
                return self.reply({"items": [], "next_cursor": None})
            at, n = int(q.get("cursor", 0)), int(q.get("limit", 500))
            return self.reply({"items": [public(p) for p in PHOTOS[at:at + n]], "next_cursor": str(at + n) if at + n < len(PHOTOS) else None})
        if path == "/api/boards/7":
            return self.reply(FEED_DOC)
        if path == "/api/boards" and q.get("kind") == "feed":
            return self.reply({"items": [FEED]})
        if path == "/api/boards":
            return self.reply({"items": [{"id": 1, "name": "Exhibition", "album_id": None, "updated_at": 2.0, "photos": 12, "cover_id": PHOTOS[3]["id"]},
                                         {"id": 2, "name": ALBUMS[1]["name"], "album_id": ALBUMS[1]["id"], "updated_at": 1.0, "photos": 9, "cover_id": ALBUMS[1]["_ids"][0]}]})
        if path == "/api/publish/targets":
            return self.reply({"configured": True, "items": [
                {"id": a["id"], "slug": a["name"].lower(), "title": None, "album_id": a["id"], "album_name": a["name"], "full_res": True, "auto_sync": True,
                 "last_sync_at": 1766000000.0, "album_count": a["count"], "live_count": a["count"], "url": "https://example.com/g"} for a in ALBUMS if a["published"]]})
        if path == "/api/publish/status":
            return self.reply({"configured": True, "jobs": []})
        if path == "/api/activity/galleries":
            return self.reply([{"id": 2, "changed": 3}])
        if path == "/api/activity":
            return self.reply({"publish_failed": []})
        if path == "/api/sync/set":
            return self.reply({"head": 1, "count": 0, "items": []})
        if path == "/api/events":
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(b'id: 1\nevent: hello\ndata: {"head": 1}\n\n')
            self.wfile.flush()
            try:
                while True:
                    time.sleep(10)
                    self.wfile.write(b": ping\n\n")
                    self.wfile.flush()
            except OSError:
                return
        self.reply({"detail": "not made up: " + path}, code=404)

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        if urlparse(self.path).path == "/api/ops":
            ops = json.loads(body)["ops"]
            return self.reply({"results": [{"client_op_id": o["client_op_id"], "applied": True} for o in ops], "head": 1})
        path = urlparse(self.path).path
        if path.startswith("/api/people/"):
            return self.people(path[len("/api/people/"):], json.loads(body))
        if path == "/api/boards/7/ops":
            return self.reply({"applied": [], "stale": [], "errors": []})
        if m := re.fullmatch(r"/api/photos/(\w{16})/(\w+)", path):
            p = BY_ID[m[1]]
            if m[2] == "edit" and self.command == "PUT":
                EDITS[p["id"]] = json.loads(body)
                return self.reply({"updated_at": time.time()})
            if m[2] == "edit" and self.command == "DELETE":
                EDITS.pop(p["id"], None)
            if m[2] in ("render", "preview_edit"):
                return self.reply(picture(p, 1080 if m[2] == "render" else 600), "image/png")
            if m[2] in ("auto", "auto_tone"):
                light = {"exposure": 0.45, "highlights": -0.3, "shadows": 0.25}
                return self.reply({"suggestion": light if m[2] == "auto_tone" else {**light, "wb_temp": 5200, "wb_tint": 0.05}, "film": False, "lean": 0})
            if m[2] == "film_print":
                return self.reply({"detail": "no film here"}, code=422)
        if path == "/api/auto":
            ids = json.loads(body)["photo_ids"]
            return self.reply({"id": "auto1", "state": "done", "done": len(ids), "total": len(ids), "errored": 0, "error": None,
                               "items": [{"id": i, "recipe": {"exposure": 0.3}} for i in ids]})
        self.reply({"ok": True})

    def people(self, what, b):
        global PEOPLE, PAIRS
        def new(name):
            PEOPLE.append({"id": max(p["id"] for p in PEOPLE) + 1, "name": name, "hidden": False, "cover": None})
            return PEOPLE[-1]
        if what == "merge":
            parts = []
            for i in b["from"]:
                gone = next(p for p in PEOPLE if p["id"] == i)
                theirs = [n for n, f in FACES.items() if f["person"] == i]
                parts.append({"name": gone["name"], "faces": theirs})
                for n in theirs:
                    FACES[n]["person"] = b["into"]
                PEOPLE.remove(gone)
                PAIRS = [q for q in PAIRS if i not in (q["a"], q["b"])]
            return self.reply({"id": b["into"], "parts": parts})
        if what == "split":
            p = new(b.get("name"))
            p["cover"] = b["faces"][0]
            for n in b["faces"]:
                FACES[n]["person"] = p["id"]
            return self.reply({"id": p["id"]})
        if what == "apart":
            PAIRS = [q for q in PAIRS if (q["a"], q["b"]) != (b["a"], b["b"])]
            return self.reply({"ok": True})
        i, _, rest = what.partition("/")
        p = next((p for p in PEOPLE if p["id"] == int(i)), None)
        if not p:
            return self.reply({"detail": "person not found"}, code=404)
        if rest == "not":
            gone = [n for n, f in FACES.items() if f["person"] == p["id"] and f["photo"] in b["photo_ids"]]
            for n in gone:
                FACES[n]["person"] = None
            return self.reply({"id": p["id"], "faces": gone})
        if rest == "faces":
            for n in b["faces"]:
                FACES[n]["person"] = p["id"]
            return self.reply({"id": p["id"]})
        if "name" in b:
            same = next((o for o in PEOPLE if o is not p and o["name"] and o["name"].lower() == b["name"].lower()), None)
            if same and not b.get("anyway"):
                return self.reply({"detail": "there already", "same": same["id"]}, code=409)
            p["name"] = b["name"] or None
        if "hidden" in b:
            p["hidden"] = b["hidden"]
        return self.reply({"id": p["id"]})

    do_PATCH = do_PUT = do_DELETE = do_POST


if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1]) if len(sys.argv) > 1 else 8199), Handler).serve_forever()
