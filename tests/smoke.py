"""Smoke-test the compiled server with an in-process qBittorrent API fixture."""
from hashlib import sha1
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import socket
import sqlite3
import subprocess
import tempfile
import threading
import time
from urllib.error import HTTPError, URLError
from urllib.parse import parse_qs, urlencode, urlsplit
from urllib.request import Request, urlopen
import zipfile


def available_port():
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        return listener.getsockname()[1]


def main():
    ps1 = "1" * 40
    info = b"d4:name12:Nintendo GBA6:pieces20:00000000000000000000e"
    uploaded = b"d4:info" + info + b"e"
    gba = sha1(info).hexdigest()
    ps2 = "2" * 40
    metadata = "3" * 40
    vita = "4" * 40
    psp = "5" * 40
    xbox360 = "6" * 40
    saturn = "7" * 40
    slow = "8" * 40
    mixed = "9" * 40
    companion = "c" * 40
    vita_upd = "d" * 40
    xbox_upd = "e" * 40
    vita_game = "No-Intro/Sony - PlayStation Vita (PSN) (Content)/Example (Europe).zip"
    files = {
        ps1: [dict(index=1, name="pack/Example (USA).zip", progress=0, priority=0, size=0),
              dict(index=2, name="pack/Existing.chd", progress=1, priority=1, size=10),
              dict(index=3, name="pack/Unmarked.chd", progress=1, priority=0, size=10)],
        ps2: [dict(index=4, name="Example II.iso", progress=1, priority=1, size=11),
              dict(index=5, name="Unsafe.zip", progress=1, priority=1, size=0),
              dict(index=50, name="Example III.iso", progress=1, priority=0, size=0)],
        gba: [dict(index=0, name="Example GBA.zip", progress=0, priority=1, size=0),
              dict(index=14, name="Extract Me (USA).zip", progress=1, priority=1, size=0)],
        metadata: [],
        vita: [dict(index=8,name=vita_game,progress=1,priority=1,size=0),
               dict(index=13,name="No-Intro/Sony - PlayStation Vita (PSN) (Content)/Example Pkg (USA).zip",progress=1,priority=1,size=0)],
        psp: [dict(index=6, name="Minerva_Myrient/Redump/Sony - PlayStation Portable/Example (Europe).zip", progress=0, priority=0, size=12),
              dict(index=7, name="Minerva_Myrient/Redump/Sony - PlayStation Portable/Example II (USA).zip", progress=0, priority=0, size=13)],
        xbox360: [dict(index=10, name="Minerva_Myrient/Redump/Microsoft - Xbox 360/Example (USA).zip", progress=1, priority=0, size=14)],
        saturn: [dict(index=11, name="Redump/Sega - Saturn/Example (USA).zip", progress=0, priority=0, size=0)],
        slow: [dict(index=12, name="Slow/Example.zip", progress=0.5, priority=1, size=100)],
        mixed: [dict(index=60, name="Minerva_Myrient/Sony - PlayStation/Game A (USA).zip", progress=1, priority=0, size=0),
                dict(index=61, name="Minerva_Myrient/Nintendo - Super Nintendo/Game B (USA).zip", progress=1, priority=0, size=0),
                dict(index=62, name="Minerva_Myrient/Updates/Game A (USA) [UPD].zip", progress=0, priority=0, size=0),
                dict(index=63, name="Minerva_Myrient/Nintendo - Wii U/Game C (USA).wua", progress=1, priority=0, size=0),
                dict(index=64, name="Minerva_Myrient/Sony - PlayStation/Subfolder/Game D (USA).zip", progress=1, priority=0, size=0)],
        companion: [dict(index=20, name="pack/Example (USA) [UPD].zip", progress=0, priority=0, size=0),
                    dict(index=21, name="pack/Example (USA) [DLC].zip", progress=0, priority=0, size=0),
                    dict(index=22, name="pack/Other (USA) [UPD].zip", progress=0, priority=0, size=0)],
        vita_upd: [dict(index=30, name="Vita/Example (Europe) [PATCH] [v1.01] [NoNpDRM].zip", progress=1, priority=1, size=0),
                   dict(index=31, name="Vita/Example (Europe) [DLC-DLC00001].zip", progress=1, priority=1, size=0)],
        xbox_upd: [dict(index=40, name="Xbox/Example (USA) [Title Update] [v5].zip", progress=1, priority=1, size=0),
                   dict(index=41, name="Xbox/Example (World) (De) [Title Update] [v5].zip", progress=1, priority=1, size=0),
                   dict(index=42, name="Xbox/Example (World) [Title Update] [v4].zip", progress=1, priority=1, size=0)],
    }
    torrents = {
        ps1: dict(hash=ps1, name="Sony PlayStation", state="stoppedDL", save_path="/downloads/torrents/ps1"),
        ps2: dict(hash=ps2, name="Sony PlayStation 2", state="uploading", save_path="/downloads/torrents/ps2"),
    }
    torrents[vita] = dict(hash=vita, name="Minerva_Myrient", state="uploading", save_path="/downloads/torrents/vita")
    torrents[psp] = dict(hash=psp, name="Minerva_Myrient", state="stoppedDL", save_path="/downloads/torrents/psp")
    torrents[xbox360] = dict(hash=xbox360, name="Minerva_Myrient", state="stoppedDL", save_path="/downloads/torrents/xbox360")
    torrents[saturn] = dict(hash=saturn, name="Minerva_Myrient", state="stoppedDL", save_path="/downloads/torrents/saturn")
    torrents[slow] = dict(hash=slow, name="Slow", state="uploading", save_path="/downloads/torrents/slow")
    torrents[mixed] = dict(hash=mixed, name="Minerva_Myrient", state="stoppedDL", save_path="/downloads/torrents/mixed")
    torrents[companion] = dict(hash=companion, name="Minerva_Myrient", state="stoppedDL", save_path="/downloads/torrents/companion")
    torrents[vita_upd] = dict(hash=vita_upd, name="Vita Updates", state="uploading", save_path="/downloads/torrents/vita-upd")
    torrents[xbox_upd] = dict(hash=xbox_upd, name="Xbox Updates", state="uploading", save_path="/downloads/torrents/xbox-upd")
    mutations = []

    class Qbit(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_GET(self):
            assert self.headers["Authorization"] == "Bearer fixture"
            url = urlsplit(self.path)
            if url.path == "/api/v2/app/version":
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b"v5.0.2")
                return
            if url.path == "/api/v2/app/webapiVersion":
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b"2.11.2")
                return
            result = list(torrents.values()) if url.path.endswith("/info") else files[parse_qs(url.query)["hash"][0]]
            self.send_response(200)
            self.end_headers()
            self.wfile.write(json.dumps(result).encode())

        def do_POST(self):
            assert self.headers["Authorization"] == "Bearer fixture"
            body = self.rfile.read(int(self.headers["Content-Length"]))
            endpoint = self.path.rsplit("/", 1)[-1]
            action = parse_qs(body.decode(errors="ignore"))
            if endpoint == "add":
                if self.headers["Content-Type"].startswith("multipart/form-data"):
                    assert uploaded in body and b"retrorelay-" + gba.encode() in body
                    assert b'name="stopped"\r\n\r\ntrue' in body
                    torrents[gba] = dict(hash=gba, name="Nintendo GBA", state="stoppedDL",
                        tags="retrorelay-" + gba, save_path="/downloads/torrents/retrorelay/" + gba[:12])
                else:
                    assert action["stopCondition"] == ["MetadataReceived"]
                    assert action["urls"] == ["magnet:?xt=urn:btih:" + metadata]
                    torrents[metadata] = dict(hash=metadata, name="Unknown", state="metaDL",
                        tags="retrorelay-" + metadata, save_path="/downloads/torrents/retrorelay/" + metadata[:12])
            elif endpoint == "filePrio":
                for index in action["id"][0].split("|"):
                    row = next(x for x in files[action["hash"][0]] if x["index"] == int(index))
                    row["priority"] = int(action["priority"][0])
            elif endpoint == "delete":
                assert action["deleteFiles"] in (["false"], ["true"])
                torrents.pop(action["hashes"][0], None)
            elif endpoint == "start":
                assert action["hashes"] in ([ps1], [gba], [psp], [saturn], [companion], [mixed])
                for row in files[action["hashes"][0]]:
                    if row["priority"]:
                        row["progress"] = 1
            else:
                raise AssertionError(endpoint)
            mutations.append((endpoint, action))
            self.send_response(200)
            self.end_headers()

    client = ThreadingHTTPServer(("127.0.0.1", 0), Qbit)
    threading.Thread(target=client.serve_forever, daemon=True).start()
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp)
        gba_path = root / "downloads/retrorelay" / gba[:12]
        vita_path = root / "downloads/vita" / vita_game
        vita_path.parent.mkdir(parents=True)
        with zipfile.ZipFile(vita_path, "w") as z:
            z.writestr("PCSE00005/eboot.bin", b"vita-fixture")
            z.writestr("PCSE00005/sce_sys/param.sfo", b"sfo")
        files[vita][0]["size"] = vita_path.stat().st_size
        pkg_zip = root / "downloads/vita/No-Intro/Sony - PlayStation Vita (PSN) (Content)/Example Pkg (USA).zip"
        pkg_zip.parent.mkdir(parents=True, exist_ok=True)
        header = bytearray(0x100)
        header[0:4] = b"\x7fPKG"
        header[0x30:0x30 + 36] = b"UP9000-PCSE00077_00-EXAMPLEPKG0000000000000000"
        with zipfile.ZipFile(pkg_zip, "w") as z:
            z.writestr("AbCdEf.pkg", bytes(header))
            z.writestr("work.bin", b"license")
        files[vita][1]["size"] = pkg_zip.stat().st_size
        vita_upd_dir = root / "downloads/vita-upd/Vita"
        vita_upd_dir.mkdir(parents=True)
        patch_zip = vita_upd_dir / "Example (Europe) [PATCH] [v1.01] [NoNpDRM].zip"
        with zipfile.ZipFile(patch_zip, "w") as z:
            z.writestr("patch/PCSE00005/sce_sys/param.sfo", b"patch")
        files[vita_upd][0]["size"] = patch_zip.stat().st_size
        dlc_zip = vita_upd_dir / "Example (Europe) [DLC-DLC00001].zip"
        with zipfile.ZipFile(dlc_zip, "w") as z:
            z.writestr("addcont/PCSE00005/DLC00001/data.bin", b"dlc")
        files[vita_upd][1]["size"] = dlc_zip.stat().st_size
        pkg_zip = vita_upd_dir / "LittleBigPlanet (USA) (v1.22) (Update).zip"
        with zipfile.ZipFile(pkg_zip, "w") as z:
            z.writestr("UP9000-PCSA00017_00-TEST-A0122-V0100.pkg", b"retail-patch")
        files[vita_upd].append(dict(index=32, name="Vita/LittleBigPlanet (USA) (v1.22) (Update).zip", progress=1, priority=1, size=pkg_zip.stat().st_size))
        xbox_upd_dir = root / "downloads/xbox-upd/Xbox"
        xbox_upd_dir.mkdir(parents=True)
        xbox_zip = xbox_upd_dir / "Example (USA) [Title Update] [v5].zip"
        with zipfile.ZipFile(xbox_zip, "w") as z:
            z.writestr("4D530910/TU_00000005", b"title-update")
        files[xbox_upd][0]["size"] = xbox_zip.stat().st_size
        for i, (name, title) in enumerate([("Example (World) (De) [Title Update] [v5]", "4D530911"), ("Example (World) [Title Update] [v4]", "4D530912")], start=1):
            path = xbox_upd_dir / (name + ".zip")
            with zipfile.ZipFile(path, "w") as z:
                z.writestr(title + "/TU_00000005", b"other")
            files[xbox_upd][i]["size"] = path.stat().st_size
        for p in [root / "downloads/ps1/pack", root / "downloads/ps2", root / "roms/psx", root / "roms/ps2", root / "generic", gba_path, root / "saves"]:
            p.mkdir(parents=True)
        archive = root / "downloads/ps1/pack/Example (USA).zip"
        with zipfile.ZipFile(archive, "w") as z:
            z.writestr("Disc/game.cue", 'FILE "track.bin" BINARY\n TRACK 01 MODE2/2352\n')
            z.writestr("Disc/track.bin", b"disc-fixture")
        files[ps1][0]["size"] = archive.stat().st_size
        (root / "downloads/ps2/Example II.iso").write_bytes(b"fixture-iso")
        (root / "downloads/ps2/Example III.iso").write_bytes(b"fixture-iso-3")
        files[ps2][2]["size"] = (root / "downloads/ps2/Example III.iso").stat().st_size
        unsafe = root / "downloads/ps2/Unsafe.zip"
        with zipfile.ZipFile(unsafe, "w") as z:
            z.writestr("../is-not-safe.iso", "no")
        files[ps2][1]["size"] = unsafe.stat().st_size
        with zipfile.ZipFile(gba_path / "Example GBA.zip", "w") as z:
            z.writestr("game.gba", b"fixture")
        files[gba][0]["size"] = (gba_path / "Example GBA.zip").stat().st_size
        with zipfile.ZipFile(gba_path / "Extract Me (USA).zip", "w") as z:
            z.writestr("Extract Me (USA).gba", b"extract-fixture")
        files[gba][1]["size"] = (gba_path / "Extract Me (USA).zip").stat().st_size
        psp_zip = root / "downloads/psp/Minerva_Myrient/Redump/Sony - PlayStation Portable/Example (Europe).zip"
        psp_zip.parent.mkdir(parents=True)
        with zipfile.ZipFile(psp_zip, "w") as z:
            z.writestr("Example (Europe).iso", b"psp-fixture")
        files[psp][0]["size"] = psp_zip.stat().st_size
        saturn_zip = root / "downloads/saturn/Redump/Sega - Saturn/Example (USA).zip"
        saturn_zip.parent.mkdir(parents=True)
        with zipfile.ZipFile(saturn_zip, "w") as z:
            z.writestr("Disc.cue", 'FILE "Disc.bin" BINARY\n TRACK 01 MODE1/2352\n')
            z.writestr("Disc.bin", b"saturn-fixture")
        files[saturn][0]["size"] = saturn_zip.stat().st_size
        mixed_psx = root / "downloads/mixed/Minerva_Myrient/Sony - PlayStation/Game A (USA).zip"
        mixed_psx.parent.mkdir(parents=True)
        with zipfile.ZipFile(mixed_psx, "w") as z:
            z.writestr("Disc/game.cue", 'FILE "track.bin" BINARY\n TRACK 01 MODE2/2352\n')
            z.writestr("Disc/track.bin", b"mixed-psx")
        files[mixed][0]["size"] = mixed_psx.stat().st_size
        mixed_snes = root / "downloads/mixed/Minerva_Myrient/Nintendo - Super Nintendo/Game B (USA).zip"
        mixed_snes.parent.mkdir(parents=True)
        with zipfile.ZipFile(mixed_snes, "w") as z:
            z.writestr("Game B (USA).sfc", b"mixed-snes")
        files[mixed][1]["size"] = mixed_snes.stat().st_size
        mixed_upd = root / "downloads/mixed/Minerva_Myrient/Updates/Game A (USA) [UPD].zip"
        mixed_upd.parent.mkdir(parents=True)
        with zipfile.ZipFile(mixed_upd, "w") as z:
            z.writestr("update.bin", b"mixed-update")
        files[mixed][2]["size"] = mixed_upd.stat().st_size
        mixed_wiiu = root / "downloads/mixed/Minerva_Myrient/Nintendo - Wii U/Game C (USA).wua"
        mixed_wiiu.parent.mkdir(parents=True)
        mixed_wiiu.write_bytes(b"mixed-wiiu")
        files[mixed][3]["size"] = mixed_wiiu.stat().st_size
        comp_path = root / "downloads/companion/pack"
        comp_path.mkdir(parents=True)
        for row, data in [(files[companion][0], b"update"), (files[companion][1], b"dlc"), (files[companion][2], b"other")]:
            target = comp_path / row["name"].split("/")[-1]
            target.write_bytes(data)
            row["size"] = target.stat().st_size
        db = root / "relay.db"
        with sqlite3.connect(db) as conn:
            conn.execute("CREATE TABLE jobs(hash TEXT NOT NULL,idx INTEGER NOT NULL,name TEXT NOT NULL,state TEXT NOT NULL,progress REAL NOT NULL,detail TEXT NOT NULL,UNIQUE(hash,idx))")
            conn.execute("INSERT INTO jobs VALUES(?,9,'Previous','ready',1,'ps2/Previous')", (ps2,))
            conn.execute("CREATE TABLE packs(hash TEXT PRIMARY KEY,platform TEXT NOT NULL,name TEXT NOT NULL,pending INTEGER NOT NULL,role TEXT NOT NULL DEFAULT 'games')")
            conn.execute("INSERT INTO packs(hash,platform,name,pending) VALUES(?,?,'Minerva_Myrient',0)", (psp, ""))
            conn.execute("INSERT INTO packs(hash,platform,name,pending) VALUES(?,?,'',0)", (xbox360, ""))
            conn.execute("INSERT INTO packs(hash,platform,name,pending) VALUES(?,?,'',0)", (saturn, ""))
            conn.execute("INSERT INTO packs(hash,platform,name,pending) VALUES(?,?,'Slow',0)", (slow, "snes"))
            conn.execute("INSERT INTO packs(hash,platform,name,pending,role) VALUES(?,?,'PS1 Updates',0,'companions')", (companion, "psx"))
            conn.execute("INSERT INTO packs(hash,platform,name,pending,role) VALUES(?,?,'Vita Updates',0,'companions')", (vita_upd, "psvita"))
            conn.execute("INSERT INTO packs(hash,platform,name,pending,role) VALUES(?,?,'Xbox Updates',0,'companions')", (xbox_upd, "xbox360"))
        port = available_port()
        env = dict(os.environ, QBIT_URL=f"http://127.0.0.1:{client.server_port}", QBIT_API_KEY="fixture",
            RELAY_DB=str(db), PORT=str(port), DOWNLOADS_DIR=str(root / "downloads"), BATOCERA_ROMS_DIR=str(root / "roms"),
            BATOCERA_SAVES_DIR=str(root / "saves"),
            RELAY_PACKS=json.dumps([dict(hash=ps1, platform="psx"), dict(hash=ps2, platform="ps2")]),
            RELAY_DESTINATIONS=json.dumps([dict(id="folder", label="Generic", root=str(root / "generic"))]),
            UPDATES_DIR=str(root / "updates"), RELAY_WORKERS="2")
        proc = subprocess.Popen(["./retrorelay"], env=env)

        def req(path, data=None, content="text/plain", guard=True):
            headers = {"Content-Type": content}
            if guard:
                headers["X-RetroRelay"] = "1"
            with urlopen(Request(f"http://127.0.0.1:{port}" + path, data=data, headers=headers), timeout=10) as response:
                return json.load(response)

        def enqueue(pack, index, destination="batocera"):
            return req("/api/jobs?" + urlencode(dict(pack=pack,file=index,destination=destination)), b"")

        def wait_for(predicate):
            for _ in range(80):
                try:
                    if predicate():
                        return
                except URLError:
                    pass
                time.sleep(.25)
            raise AssertionError("wait timed out")

        try:
            wait_for(lambda: req("/health")["ok"])
            qbit = req("/api/qbit")
            assert qbit["ok"] and qbit["version"] == "v5.0.2" and qbit["api_version"] == "2.11.2"
            assert "fixture" not in json.dumps(qbit)
            names = [p["name"] for p in req("/api/packs")]
            assert names == sorted(names, key=str.casefold)
            wait_for(lambda: next(p for p in req("/api/packs") if p["hash"] == psp)["name"] == "Sony - PlayStation Portable")
            psp_results = req("/api/files?" + urlencode(dict(pack=psp)))
            assert psp_results["pack_name"] == "Sony - PlayStation Portable"
            assert psp_results["items"][0]["platform"] == "psp"
            assert psp_results["items"][0]["action"] == "extract"
            rename = lambda name: req("/api/packs/rename", json.dumps(dict(hash=psp, name=name)).encode(), "application/json")
            assert rename("Meu PSP")["name"] == "Meu PSP"
            assert next(p for p in req("/api/packs") if p["hash"] == psp)["name"] == "Meu PSP"
            assert req("/api/files?" + urlencode(dict(pack=psp)))["pack_name"] == "Meu PSP"
            assert json.loads((root / "pack-names.json").read_text())[psp] == "Meu PSP"
            assert rename("")["name"] == "Sony - PlayStation Portable"
            assert psp not in json.loads((root / "pack-names.json").read_text())
            try:
                rename("x" * 81)
            except HTTPError as exc:
                assert exc.code == 400
            else:
                raise AssertionError("accepted an oversized pack name")
            try:
                req("/api/packs/rename", json.dumps(dict(hash="9" * 40, name="x")).encode(), "application/json")
            except HTTPError as exc:
                assert exc.code == 404
            else:
                raise AssertionError("renamed an unknown pack")
            wait_for(lambda: next(p for p in req("/api/packs") if p["hash"] == xbox360)["platform"] == "xbox360")
            xbox = req("/api/files?" + urlencode(dict(pack=xbox360)))
            assert xbox["pack_name"] == "Microsoft - Xbox 360"
            assert xbox["items"][0]["platform"] == "xbox360"
            assert xbox["items"][0]["action"] == "extract"
            try:
                req("/api/packs", b"https://127.0.0.1/example.torrent")
            except HTTPError as exc:
                assert exc.code == 400
            else:
                raise AssertionError("accepted untrusted URL")
            try:
                req("/api/jobs", b"", guard=False)
            except HTTPError as exc:
                assert exc.code == 403
            else:
                raise AssertionError("accepted unauthenticated browser mutation")
            assert req("/api/jobs")[0]["destination"] == "batocera"
            destinations = {d["id"]: d for d in req("/api/options")["destinations"]}
            assert destinations["folder"]["label"] == "Generic"
            renamed = req("/api/destinations/rename", json.dumps(dict(id="folder", label="PC pessoal")).encode(), "application/json")
            assert renamed["ok"] and renamed["label"] == "PC pessoal"
            assert {d["id"]: d for d in req("/api/options")["destinations"]}["folder"]["label"] == "PC pessoal"
            try:
                req("/api/destinations/rename", json.dumps(dict(id="missing", label="x")).encode(), "application/json")
            except HTTPError as exc:
                assert exc.code == 404
            else:
                raise AssertionError("renamed a destination that is not configured")
            try:
                req("/api/destinations/rename", json.dumps(dict(id="folder", label="x" * 41)).encode(), "application/json")
            except HTTPError as exc:
                assert exc.code == 400
            else:
                raise AssertionError("accepted a destination label that is too long")
            reset = req("/api/destinations/rename", json.dumps(dict(id="folder", label="")).encode(), "application/json")
            assert reset["label"] == "Generic"
            assert {d["id"]: d for d in req("/api/options")["destinations"]}["folder"]["label"] == "Generic"
            assert req("/api/packs", b"magnet:?xt=urn:btih:" + ps1.encode())["hash"] == ps1
            assert req("/api/packs", b"magnet:?xt=urn:btih:" + metadata.encode())["pending"]
            pending = req("/api/files?" + urlencode(dict(pack=metadata)))
            assert pending["pending"] and pending["progress"]["total"] == 0
            assert req("/api/packs", uploaded, "application/x-bittorrent")["hash"] == gba
            wait_for(lambda: not next(p for p in req("/api/packs") if p["hash"] == gba)["pending"])
            assert next(p for p in req("/api/packs") if p["hash"] == gba)["name"] == "Nintendo GBA"
            assert files[gba][0]["priority"] == 0
            results = req("/api/files?" + urlencode(dict(pack=gba)))
            assert results["items"][0]["platform"] == "gba"
            assert results["items"][0]["action"] == "copy"
            usa = req("/api/files?" + urlencode(dict(pack=ps1,region="USA")))
            assert [g["index"] for g in usa["items"]] == [1]
            assert usa["regions"] == ["USA"]
            japan = req("/api/files?" + urlencode(dict(pack=ps1,region="Japan")))
            assert japan["total"] == 0
            psp_regions = req("/api/files?" + urlencode(dict(pack=psp)))["regions"]
            assert psp_regions == ["USA", "Europe"]
            filtered = req("/api/files?" + urlencode(dict(pack=ps1,status="downloaded",sync=1)))
            assert filtered["downloaded_count"] == filtered["total"] == 1
            assert {g["index"] for g in filtered["items"]} == {2}
            assert {g["index"] for g in filtered["downloaded"]} == {2}
            assert [j["idx"] for j in req("/api/jobs")] == [9]
            result = enqueue(ps1, 1)
            assert result["ok"] and result["companions"] == 2
            report = next(item for item in result["details"] if item["idx"] == 1)
            assert len(report["companions"]) == 2
            assert {entry["kind"] for entry in report["companions"]} == {"update", "dlc"}
            batch = dict(pack=ps2, destination="batocera", items=[dict(file=4), dict(file=5)])
            assert req("/api/jobs",json.dumps(batch).encode(),"application/json")["count"] == 2
            assert enqueue(gba, 0, "folder")["ok"]
            assert req("/api/jobs", json.dumps(dict(pack=gba, destination="folder", extract=True, items=[dict(file=14)])).encode(), "application/json")["count"] == 1
            assert req("/api/packs", b"magnet:?xt=urn:btih:" + vita.encode())["hash"] == vita
            result = req("/api/files?" + urlencode(dict(pack=vita)))
            assert "PlayStation Vita" in result["pack_name"]
            assert result["items"][0]["platform"] == "psvita" and result["items"][0]["action"] == "copy"
            assert enqueue(vita, 8)["ok"]
            assert enqueue(vita, 13)["ok"]
            assert enqueue(psp, 6)["ok"]
            assert enqueue(saturn, 11)["ok"]

            def completed():
                rows = {j["idx"]:j["state"] for j in req("/api/jobs")}
                return rows == {9:"ready",1:"ready",4:"ready",5:"error",0:"ready",14:"ready",8:"ready",13:"ready",6:"ready",11:"ready",20:"ready",21:"ready",30:"ready",31:"ready"}

            wait_for(completed)
            assert (root / "roms/psx/Example (USA)/track.bin").read_bytes() == b"disc-fixture"
            first_page = req("/api/jobs?offset=0&limit=2")
            second_page = req("/api/jobs?offset=2&limit=2")
            assert len(first_page) == 2 and len(second_page) == 2
            assert {(j["hash"], j["idx"]) for j in first_page} != {(j["hash"], j["idx"]) for j in second_page}
            summary = req("/api/jobs/summary")
            assert summary["total"] >= 5 and isinstance(summary["packs"], list)
            assert all(j["state"] == "error" for j in req("/api/jobs?state=error"))
            failures_before = len(req("/api/jobs"))
            retried = req("/api/jobs/retry", json.dumps(dict(hash=ps2, idx=5, destination="batocera")).encode(), "application/json")
            assert retried["ok"]
            wait_for(lambda: next(j for j in req("/api/jobs") if j["hash"] == ps2 and j["idx"] == 5)["detail"] != "")
            assert len(req("/api/jobs")) == failures_before
            try:
                req("/api/jobs/retry", json.dumps(dict(hash=ps2, idx=4, destination="batocera")).encode(), "application/json")
            except HTTPError as exc:
                assert exc.code == 409
            else:
                raise AssertionError("retried a job that is not in error")
            assert all(j["state"] == "ready" for j in req("/api/jobs?state=ready"))
            assert all(j["state"] in ("queued","downloading","preparing") for j in req("/api/jobs?state=active"))
            assert (root / "roms/ps2/Example II/Example II.iso").read_bytes() == b"fixture-iso"
            imported = req("/api/packs/import", json.dumps(dict(hash=ps2)).encode(), "application/json")
            assert imported["ok"] and imported["count"] == 1
            wait_for(lambda: any(j["hash"] == ps2 and j["idx"] == 50 and j["state"] == "ready" for j in req("/api/jobs")))
            assert (root / "roms/ps2/Example III/Example III.iso").read_bytes() == b"fixture-iso-3"
            gba_out = root / "generic/gba/Example GBA/Example GBA.zip"
            assert gba_out.is_file()
            assert os.stat(gba_out).st_ino == os.stat(gba_path / "Example GBA.zip").st_ino
            assert (root / "generic/gba/Extract Me (USA)/Extract Me (USA).gba").read_bytes() == b"extract-fixture"
            assert not (root / "generic/gba/Extract Me (USA)/Extract Me (USA).zip").exists()
            assert (root / "saves/psvita/ux0/app/PCSE00005/eboot.bin").read_bytes() == b"vita-fixture"
            assert (root / "roms/psvita/Example (Europe) [PCSE00005].psvita").read_bytes() == b"PCSE00005"
            assert not (root / "roms/psvita/Example (Europe)").exists()
            assert (root / "saves/psvita/ux0/pkg/PCSE00077/AbCdEf.pkg").read_bytes()[:4] == b"\x7fPKG"
            assert (root / "saves/psvita/ux0/pkg/PCSE00077/work.bin").read_bytes() == b"license"
            assert (root / "roms/psvita/Example Pkg (USA) [PCSE00077].psvita").read_bytes() == b"PCSE00077"
            assert (root / "roms/psp/Example (Europe)/Example (Europe).iso").read_bytes() == b"psp-fixture"
            assert (root / "updates/psx/Example (USA) [UPD].zip").read_bytes() == b"update"
            assert (root / "updates/psx/Example (USA) [DLC].zip").read_bytes() == b"dlc"
            assert not (root / "updates/psx/Other (USA) [UPD].zip").exists()
            assert req("/api/games/reprocess", json.dumps(dict(hash=gba, idx=0)).encode(), "application/json")["count"] == 1
            wait_for(lambda: any(j["hash"] == gba and j["idx"] == 0 and j["state"] == "ready" for j in req("/api/jobs")))
            assert (root / "generic/gba/Example GBA/Example GBA.zip").exists()
            assert req("/api/games/reprocess", json.dumps(dict(hash=gba, idx=14, extract=False)).encode(), "application/json")["count"] == 1
            wait_for(lambda: (root / "generic/gba/Extract Me (USA)/Extract Me (USA).zip").is_file())
            assert not (root / "generic/gba/Extract Me (USA)/Extract Me (USA).gba").exists()
            pack_reprocess = req("/api/packs/reprocess", json.dumps(dict(hash=ps1)).encode(), "application/json")
            assert pack_reprocess["ok"] and pack_reprocess["count"] >= 1
            assert req("/api/games/remove", json.dumps(dict(hash=ps2, idx=4)).encode(), "application/json")["ok"]
            assert not (root / "roms/ps2/Example II").exists()
            assert not any(j["hash"] == ps2 and j["idx"] == 4 for j in req("/api/jobs"))
            assert req("/api/games/remove", json.dumps(dict(hash=companion, idx=21)).encode(), "application/json")["ok"]
            assert not (root / "updates/psx/Example (USA) [DLC].zip").exists()
            assert req("/api/games/remove", json.dumps(dict(hash=vita, idx=8)).encode(), "application/json")["ok"]
            assert not (root / "saves/psvita/ux0/app/PCSE00005").exists()
            assert not (root / "roms/psvita/Example (Europe) [PCSE00005].psvita").exists()
            assert req("/api/games/remove", json.dumps(dict(hash=vita, idx=13)).encode(), "application/json")["ok"]
            assert not (root / "saves/psvita/ux0/pkg/PCSE00077").exists()
            assert not (root / "roms/psvita/Example Pkg (USA) [PCSE00077].psvita").exists()
            vit = req("/api/packs/updates", json.dumps(dict(hash=vita)).encode(), "application/json")
            assert vit["ok"] and vit["added"] == 0
            assert (root / "saves/psvita/ux0/patch/PCSE00005/sce_sys/param.sfo").read_bytes() == b"patch"
            assert (root / "saves/psvita/ux0/addcont/PCSE00005/DLC00001/data.bin").read_bytes() == b"dlc"
            assert not (root / "updates/psvita").exists()
            assert enqueue(vita_upd, 32)["ok"]
            wait_for(lambda: any(j["hash"] == vita_upd and j["idx"] == 32 and j["state"] == "ready" for j in req("/api/jobs")))
            assert (root / "updates/psvita/LittleBigPlanet (USA) (v1.22) (Update)/UP9000-PCSA00017_00-TEST-A0122-V0100.pkg").read_bytes() == b"retail-patch"
            xb = req("/api/packs/updates", json.dumps(dict(hash=xbox360)).encode(), "application/json")
            assert xb["ok"] and xb["added"] == 1
            assert not any(j["hash"] == xbox_upd and j["idx"] in (41, 42) for j in req("/api/jobs"))
            wait_for(lambda: any(j["hash"] == xbox_upd and j["idx"] == 40 and j["state"] == "ready" for j in req("/api/jobs")))
            assert (root / "saves/xbox360/0000000000000000/4D530910/000B0000/TU_00000005").read_bytes() == b"title-update"
            assert not (root / "updates/xbox360").exists()
            missing = req("/api/packs/updates", json.dumps(dict(hash=ps1)).encode(), "application/json")
            assert missing["ok"] and missing["added"] == 1
            all_updates = req("/api/packs/updates", json.dumps(dict(hash="")).encode(), "application/json")
            assert all_updates["ok"] and all_updates["added"] == 0 and all_updates["checked"] >= 1
            wait_for(lambda: any(j["hash"] == companion and j["idx"] == 21 and j["state"] == "ready" for j in req("/api/jobs")))
            assert (root / "roms/saturn/Example (USA)/Disc.cue").is_file()
            assert (root / "roms/saturn/Example (USA)/Disc.bin").read_bytes() == b"saturn-fixture"
            assert req("/api/packs", b"magnet:?xt=urn:btih:" + mixed.encode())["name"] == "Minerva_Myrient"
            try:
                req("/api/packs/contents", json.dumps(dict(hash=ps1, contents=[dict(path="")])).encode(), "application/json")
            except HTTPError as exc:
                assert exc.code == 409
            else:
                raise AssertionError("changed the contents of a configured pack")
            try:
                req("/api/packs/contents", json.dumps(dict(hash=mixed, contents=[dict(path="does/not/exist")])).encode(), "application/json")
            except HTTPError as exc:
                assert exc.code == 400
            else:
                raise AssertionError("accepted a folder outside the torrent")
            try:
                req("/api/packs/contents", json.dumps(dict(hash=mixed, contents=[dict(path="Minerva_Myrient"), dict(path="Minerva_Myrient")])).encode(), "application/json")
            except HTTPError as exc:
                assert exc.code == 400
            else:
                raise AssertionError("accepted a duplicated content path")
            try:
                req("/api/packs/contents", json.dumps(dict(hash=mixed, contents=[dict(path="Minerva_Myrient")])).encode(), "application/json")
            except HTTPError as exc:
                assert exc.code == 400
            else:
                raise AssertionError("accepted a folder with no direct files")
            mixed_folders = req("/api/packs/folders?pack=" + mixed)
            assert "Minerva_Myrient/Sony - PlayStation" in mixed_folders["folders"]
            assert "Minerva_Myrient/Sony - PlayStation/Subfolder" in mixed_folders["folders"]
            assert "Minerva_Myrient/Updates" in mixed_folders["folders"]
            assert "Minerva_Myrient" not in mixed_folders["folders"]
            chosen = req("/api/packs/contents", json.dumps(dict(hash=mixed, contents=[
                dict(path="Minerva_Myrient/Sony - PlayStation", platform="psx", role="games"),
                dict(path="Minerva_Myrient/Nintendo - Super Nintendo", platform="snes", role="games"),
                dict(path="Minerva_Myrient/Updates", platform="psx", role="companions"),
                dict(path="Minerva_Myrient/Nintendo - Wii U", platform="wiiu", role="games"),
            ])).encode(), "application/json")
            assert chosen["ok"] and chosen["role"] == "games" and len(chosen["contents"]) == 4
            assert next(p for p in req("/api/packs") if p["hash"] == mixed)["contents"] == chosen["contents"]
            mixed_files = req("/api/files?" + urlencode(dict(pack=mixed)))
            assert mixed_files["total"] == 3
            assert {g["index"]: g["platform"] for g in mixed_files["items"]} == {60: "psx", 61: "snes", 63: "wiiu"}
            try:
                enqueue(mixed, 64)
            except HTTPError as exc:
                assert exc.code == 404
            else:
                raise AssertionError("queued a file from a subfolder of the chosen folder")
            mixed_batch = dict(pack=mixed, destination="batocera", items=[dict(file=60), dict(file=61), dict(file=63)])
            mixed_result = req("/api/jobs", json.dumps(mixed_batch).encode(), "application/json")
            assert mixed_result["count"] == 3 and mixed_result["companions"] == 1
            assert [c["kind"] for c in next(d for d in mixed_result["details"] if d["idx"] == 60)["companions"]] == ["update"]
            wait_for(lambda: {(j["idx"], j["state"]) for j in req("/api/jobs") if j["hash"] == mixed} == {(60, "ready"), (61, "ready"), (62, "ready"), (63, "ready")})
            assert (root / "roms/psx/Game A (USA)/track.bin").read_bytes() == b"mixed-psx"
            assert (root / "roms/snes/Game B (USA)/Game B (USA).zip").is_file()
            assert (root / "roms/wiiu/Game C (USA)/Game C (USA).wua").read_bytes() == b"mixed-wiiu"
            with zipfile.ZipFile(root / "updates/psx/Game A (USA) [UPD].zip") as z:
                assert z.read("update.bin") == b"mixed-update"
            subfolder = req("/api/packs/contents", json.dumps(dict(hash=mixed, contents=[
                dict(path="Minerva_Myrient/Sony - PlayStation/Subfolder", platform="psx", role="games"),
            ])).encode(), "application/json")
            assert subfolder["ok"]
            subfolder_files = req("/api/files?" + urlencode(dict(pack=mixed)))
            assert subfolder_files["total"] == 1
            assert [g["index"] for g in subfolder_files["items"]] == [64]
            assert enqueue(slow, 12)["ok"]
            wait_for(lambda: any(j["idx"] == 12 and j["state"] == "downloading" for j in req("/api/jobs")))
            active = req("/api/files?" + urlencode(dict(pack=slow,status="active")))
            assert active["active_count"] == 1
            assert [g["index"] for g in active["items"]] == [12]
            assert {j["index"] for j in active["active"]} == {12}
            try:
                req("/api/games/remove", json.dumps(dict(hash=slow, idx=12)).encode(), "application/json")
            except HTTPError as exc:
                assert exc.code == 409
            else:
                raise AssertionError("removed a game with an active import")
            try:
                req("/api/packs/platform", json.dumps(dict(hash=ps1, platform="ps3")).encode(), "application/json")
            except HTTPError as exc:
                assert exc.code == 409
            else:
                raise AssertionError("changed the console of a configured pack")
            try:
                req("/api/packs/platform", json.dumps(dict(hash=slow, platform="nope")).encode(), "application/json")
            except HTTPError as exc:
                assert exc.code == 400
            else:
                raise AssertionError("accepted an unknown console")
            assert req("/api/packs/platform", json.dumps(dict(hash=slow, platform="ps3")).encode(), "application/json")["platform"] == "ps3"
            assert next(p for p in req("/api/packs") if p["hash"] == slow)["platform"] == "ps3"
            assert req("/api/packs/platform", json.dumps(dict(hash=slow, platform="snes")).encode(), "application/json")["ok"]
            assert next(p for p in req("/api/packs") if p["hash"] == slow)["platform"] == "snes"
            assert next(p for p in req("/api/packs") if p["hash"] == ps1)["configured"] is True
            folders = req("/api/packs/folders?pack=" + xbox360)
            assert "Minerva_Myrient/Redump/Microsoft - Xbox 360" in folders["folders"]
            assert req("/api/packs/path", json.dumps(dict(hash=xbox360, path="Minerva_Myrient/Redump/Microsoft - Xbox 360")).encode(), "application/json")["ok"]
            assert req("/api/files?pack=" + xbox360)["total"] == 1
            try:
                req("/api/packs/path", json.dumps(dict(hash=xbox360, path="does/not/exist")).encode(), "application/json")
            except HTTPError as exc:
                assert exc.code == 400
            else:
                raise AssertionError("accepted a folder outside the torrent")
            assert req("/api/packs/path", json.dumps(dict(hash=xbox360, path="")).encode(), "application/json")["ok"]
            try:
                req("/api/packs/remove", json.dumps(dict(hash=slow)).encode(), "application/json")
            except HTTPError as exc:
                assert exc.code == 409
            else:
                raise AssertionError("removed a pack with an active import")
            try:
                req("/api/packs/remove", json.dumps(dict(hash=ps1)).encode(), "application/json")
            except HTTPError as exc:
                assert exc.code == 409
            else:
                raise AssertionError("removed a configured pack")
            assert req("/api/packs/remove", json.dumps(dict(hash=xbox360)).encode(), "application/json")["ok"]
            assert not any(p["hash"] == xbox360 for p in req("/api/packs"))
            assert xbox360 in torrents
            assert req("/api/packs/remove", json.dumps(dict(hash=psp, mode="torrent", delete_published=True)).encode(), "application/json")["ok"]
            assert psp not in torrents and not any(p["hash"] == psp for p in req("/api/packs"))
            assert not (root / "roms/psp/Example (Europe)").exists()
            assert req("/api/packs/remove", json.dumps(dict(hash=saturn, mode="files", delete_published=True)).encode(), "application/json")["ok"]
            assert saturn not in torrents and not any(p["hash"] == saturn for p in req("/api/packs"))
            assert not (root / "roms/saturn/Example (USA)").exists()
            assert (root / "generic/gba/Example GBA/Example GBA.zip").exists()
            assert not (root / "roms/ps2/Unsafe").exists()
            assert files[ps1][1]["priority"] == 1 and archive.exists()
            assert [event[0] for event in mutations].count("add") == 2
            all_reprocess = req("/api/packs/reprocess", json.dumps(dict(hash="")).encode(), "application/json")
            assert all_reprocess["ok"] and all_reprocess["count"] >= 1
            print("PASS: migration, magnet metadata-only, torrent upload, pack name, per-file selection, PS1 extraction, PS2 ISO, PSP extraction, ZIP passthrough, multi-content pack with per-folder roles, generic destination and write validation.")
        finally:
            proc.terminate()
            proc.wait(timeout=5)


if __name__ == "__main__":
    main()
