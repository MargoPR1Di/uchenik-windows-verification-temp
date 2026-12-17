"""Real Chromium + local synthetic webinar. Requires a local Chromium, openssl and the locked ASR archive."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import http.server
import io
import json
import os
import re
from pathlib import Path
import ssl
import subprocess
import threading
import time
import wave

from playwright.sync_api import sync_playwright
from uchenik import webinar_media
from uchenik.auth import token_for
from uchenik.server import LoopbackServer, Handler
from uchenik.voice.model import ensure_model, model_ready

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--chromium", type=Path, required=True)
parser.add_argument("--asr-archive", type=Path, required=True)
parser.add_argument("--output", type=Path, required=True, help="New directory for screenshots and an isolated profile")
args = parser.parse_args()
workspace = Path(__file__).resolve().parents[1]
root = args.output.resolve()
root.mkdir(parents=True, exist_ok=False)
visuals = root / "visuals"
visuals.mkdir()
os.environ["UCHENIK_HOME"] = str(root / "test-profile")
os.environ["UCHENIK_VAULT"] = "memory"
fixture = workspace / "core/tests/fixtures/ru-short.wav"
chromium = args.chromium.resolve()
report = {}

def run_server(server):
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    return thread

def wait(action, seconds=25):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        value = action()
        if value:
            return value
        time.sleep(.15)
    raise AssertionError("timeout")

def repeated_wav():
    with wave.open(str(fixture), "rb") as f:
        params, frames = f.getparams(), f.readframes(f.getnframes())
    result = io.BytesIO()
    with wave.open(result, "wb") as f:
        f.setparams(params)
        f.writeframes(frames * 90)
    return result.getvalue()

data = repeated_wav()

class Source(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/sound.wav":
            raw, typ = data, "audio/wav"
        elif self.path in {"/embedded", "/foreign-embedded", "/mixed-embedded"}:
            foreign = self.path == "/foreign-embedded"
            mixed = self.path == "/mixed-embedded"
            title = "Чужой домен" if foreign else "Несколько плееров" if mixed else "Встроенный плеер"
            child = f"https://localhost:{self.server.server_port}/room-player" if foreign else "/room-player"
            layout = (f'<h1>{title}</h1><p>Разрешённая проверка браузерной комнаты</p>'
                      + f'<iframe title="Плеер" width="700" height="380" src="{child}"></iframe>')
            if mixed:
                layout += '<audio controls autoplay src="/sound.wav"></audio>'
            raw = (f'<meta charset="utf-8"><title>{title}</title><body style="background:#294b40;color:white">'
                   + layout).encode()
            typ = "text/html; charset=utf-8"
        else:
            title = "Проверка изоляции вкладки" if "outside" in self.path else "Практика · доказательства и проверка"
            raw = f'''<!doctype html><html lang="ru"><meta charset="utf-8"><title>{title}</title>
            <body style="margin:0;background:#25354e;color:#fff;font:28px sans-serif">
            <header style="background:#425c8f;padding:35px">УЧЕБНЫЙ ПРИМЕР</header>
            <main style="padding:65px"><h1>{title}</h1>
            <p>01 · Зафиксировать наблюдение</p><p>02 · Проверить источник</p>
            <audio id="talk" controls autoplay src="/sound.wav"></audio></main></body></html>'''.encode()
            typ = "text/html; charset=utf-8"
        size = len(raw)
        span = re.fullmatch(r"bytes=(\d+)-(\d*)", self.headers.get("Range", ""))
        if self.path == "/sound.wav" and span:
            start = int(span[1])
            end = min(int(span[2]) if span[2] else size - 1, size - 1)
            if end < start:
                self.send_response(416)
                self.send_header("Content-Range", f"bytes */{size}")
                self.end_headers()
                return
            self.send_response(206)
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
            raw = raw[start:end + 1]
        else:
            self.send_response(200)
        if self.path == "/sound.wav":
            self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Type",typ)
        self.send_header("Content-Length",len(raw))
        self.end_headers()
        try:
            self.wfile.write(raw)
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError, ssl.SSLEOFError):
            pass

    def log_message(self, *args):
        pass

subprocess.run(["openssl","req","-x509","-newkey","rsa:2048","-nodes","-days","1","-subj","/CN=localhost",
                "-addext","subjectAltName=DNS:localhost,IP:127.0.0.1",
                "-keyout",str(root/"key.pem"),"-out",str(root/"cert.pem")], check=True, capture_output=True)
source = http.server.ThreadingHTTPServer(("127.0.0.1",0), Source)
ssl_ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ssl_ctx.load_cert_chain(root/"cert.pem",root/"key.pem")
source.socket = ssl_ctx.wrap_socket(source.socket, server_side=True)
run_server(source)
server = LoopbackServer(("127.0.0.1",0), Handler)
run_server(server)
url = f"https://127.0.0.1:{source.server_port}/lecture"
base = f"http://127.0.0.1:{server.server_port}"
ensure_model(fetch=lambda _: args.asr_archive.read_bytes())
assert model_ready()
profile = webinar_media._profile()
profile.mkdir(parents=True, exist_ok=True)
# A headless browser with certificate bypass is used only for the local fixture.
process = subprocess.Popen([str(chromium),"--headless=new","--no-sandbox","--disable-gpu",
                            "--ignore-certificate-errors","--autoplay-policy=no-user-gesture-required",
                            f"--user-data-dir={profile}","--remote-debugging-port=0",url+"?invite=private#slide"],
                           stdout=subprocess.DEVNULL, stderr=(root/"chromium.log").open("w"))
try:
    port = wait(webinar_media._browser_port)
    with sync_playwright() as playwright, ThreadPoolExecutor(max_workers=1) as pool:
        selected = playwright.chromium.connect_over_cdp(f"http://127.0.0.1:{port}")
        lecture = selected.contexts[0].pages[0]
        lecture.wait_for_function("document.querySelector('audio').currentTime > .2")
        spectator = selected.contexts[0].new_page()
        spectator.goto(url.replace("/lecture","/outside"))
        spectator.wait_for_function("document.querySelector('audio').currentTime > .2")
        scope_info = webinar_media.options()
        assert len(scope_info["tabs"]) == 2
        identity = next(x["id"] for x in scope_info["tabs"] if x["title"].startswith("Практика"))
        scope = pool.submit(webinar_media.select, "tab", identity).result()
        result = pool.submit(webinar_media.preview, scope, True).result()
        assert result["sound"] == "heard", result.keys() | {result["sound"]}
        assert "invite" not in scope.public_url and "#slide" not in scope.public_url
        tap = scope.audio()
        pool.submit(tap.__enter__).result()
        try:
            assert wait(lambda: len(pool.submit(tap.read).result()))
            lecture.evaluate("document.querySelector('audio').pause()")
            try:
                pool.submit(tap.read).result()
            except OSError:
                pass
            else:
                raise AssertionError("sound leaked from another tab")
            assert spectator.evaluate("!document.querySelector('audio').paused")
        finally:
            pool.submit(tap.__exit__).result()
        lecture.evaluate("document.querySelector('audio').play()")
        report["separate_playing_tab_cannot_supply_audio"] = True
        observation = playwright.chromium.launch(executable_path=str(chromium), args=["--no-sandbox","--disable-gpu"])
        page = observation.new_page(viewport={"width":1024,"height":640}, color_scheme="light")
        errors = []
        page.on("pageerror", lambda e: errors.append(str(e)))
        page.add_init_script("window.__UCHENIK_TOKEN__ = " + json.dumps(token_for("human")))
        page.route("**/*", lambda route: route.continue_() if route.request.url.startswith(base+"/") else route.abort())
        page.goto(base+"/?ready=1")
        page.locator('#start-together').click()
        page.locator("#live-target option").filter(has_text="Практика").wait_for(state="attached")
        page.locator("input[name=live-mode][value=open]").check()
        page.screenshot(path=visuals/"00-select-window-light.png")
        page.locator("#live-target").select_option("tab:"+identity)
        page.locator("#live-basis").fill("Собственный тестовый материал")
        if not page.locator("#live-audio").is_checked():
            page.locator("#live-audio").check()
        with page.expect_response(lambda item: item.url.endswith("/v1/live-webinar/check"), timeout=90000) as check:
            page.locator("#live-check").click()
        response = check.value
        proof = response.json()
        assert response.ok, proof
        assert proof.get("picture") and proof.get("sound") == "heard" and proof.get("asr_ready") and proof.get("ticket"), {
            key: proof.get(key) for key in ("picture", "sound", "asr_ready")
        }
        page.locator("#live-start").wait_for(state="visible")
        page.wait_for_function("!document.querySelector('#live-start').disabled")
        page.locator("#live-proof").scroll_into_view_if_needed()
        page.screenshot(path=visuals/"01-preflight-light.png")
        page.locator("#live-start").click()
        page.locator("#live-session").wait_for()
        page.wait_for_function("document.querySelector('#live-seeing').textContent === 'Вижу' && "
                               "document.querySelector('#live-hearing').textContent === 'Слышу'")
        print("active", page.locator("#live-session").inner_text(), flush=True)
        for size in [(1024,640),(819,512),(683,427),(390,640)]:
            page.set_viewport_size(dict(zip(("width","height"),size)))
            for theme in ("light","dark"):
                page.emulate_media(color_scheme=theme)
                page.evaluate("(theme) => { applyTheme(theme); }",theme)
                assert page.evaluate("document.documentElement.scrollWidth <= window.innerWidth"), (size,theme)
                assert page.locator("#live-stop").is_visible(), (size,theme)
        page.set_viewport_size({"width":683,"height":427})
        page.locator("#live-session").evaluate("(el) => { document.querySelector('main').scrollTop += el.getBoundingClientRect().top - 170; }")
        page.screenshot(path=visuals/"02-active-dark.png")
        page.locator("#live-mark").click()
        page.locator("#live-frame").click()
        # Allow one recorded ASR segment before pausing or stopping.
        page.wait_for_timeout(12500)
        panel = observation.new_page(viewport={"width":320, "height":460}, color_scheme="dark")
        panel.on("pageerror", lambda e: errors.append(str(e)))
        panel.add_init_script("window.__UCHENIK_TOKEN__ = " + json.dumps(token_for("human")))
        panel.route("**/*", lambda route: route.continue_() if route.request.url.startswith(base+"/") else route.abort())
        panel.goto(base + "/float.html?theme=dark")
        panel.wait_for_function("document.querySelector('#lesson-state').textContent === 'Идёт занятие'")
        panel.screenshot(path=visuals/"04-float-dark.png")
        panel.locator("#pause").click()
        panel.wait_for_function("document.querySelector('#pause').textContent === 'Продолжить'")
        page.wait_for_function("document.querySelector('#live-pause').textContent.includes('Продолж')")
        panel.locator("#compact").click()
        panel.set_viewport_size({"width":320,"height":160})
        assert panel.locator("#stop").bounding_box()["y"] + panel.locator("#stop").bounding_box()["height"] <= 160
        panel.locator("#pause").click()
        page.wait_for_function("document.querySelector('#live-pause').textContent.includes('Пауз')")
        panel.screenshot(path=visuals/"05-float-compact-dark.png")
        panel.close()
        report["pause_resume_from_float"] = True
        page.evaluate("document.querySelector('#live-stop').click()")
        page.locator("#live-result").wait_for(timeout=65000)
        messages = page.locator("#live-result").inner_text()
        print("result", messages, flush=True)
        session = page.evaluate("async () => await api('/v1/live-webinar')")
        assert session["state"] == "finished", session
        proof = page.evaluate("async id => await api('/v1/live-webinar/'+id+'/evidence')",session["session_id"])
        kinds = [e["kind"] for e in proof["events"]]
        assert {"capture.frame","lesson.audio.segment","lesson.moment"} <= set(kinds), kinds
        assets = [e for e in proof["events"] if e.get("media")]
        for format in ("image","audio"):
            e = next(a for a in assets if a["media"]["format"] == format)
            response = page.request.get(base+f"/v1/live-webinar/{session['session_id']}/asset/{e['id']}",
                                        headers={"Authorization":"Bearer "+token_for("human")})
            assert response.ok, response.text()
            assert hashlib.sha256(response.body()).hexdigest() == e["media"]["sha256"]
        page.set_viewport_size({"width":1024,"height":640})
        page.locator("#live-result").evaluate("(el) => { document.querySelector('main').scrollTop += el.getBoundingClientRect().top - 170; }")
        page.screenshot(path=visuals/"03-evidence-dark.png")
        frames = scope.frames()
        try:
            assert pool.submit(frames).result().startswith(b"\x89PNG")
            lecture.goto(url.replace("/lecture","/outside"))
            try:
                pool.submit(frames).result()
            except OSError:
                pass
            else:
                raise AssertionError("navigation leaked into selected capture")
        finally:
            pool.submit(frames.close).result()
        def browser_case(path, title):
            room = selected.contexts[0].new_page()
            try:
                room.goto(url.rsplit("/", 1)[0] + path)
                room.frame_locator("iframe").locator("audio").wait_for()
                child = next(frame for frame in room.frames if frame.parent_frame)
                child.wait_for_function("document.querySelector('audio').currentTime > .2")
                if path == "/mixed-embedded":
                    room.wait_for_function("document.querySelector('audio').currentTime > .2")
                tabs = webinar_media.options()["tabs"]
                room_id = next(item["id"] for item in tabs if item["title"] == title)
                bound = pool.submit(webinar_media.select, "tab", room_id).result()
                result = pool.submit(webinar_media.preview, bound, True).result()
                if path == "/embedded":
                    audio = bound.audio()
                    pool.submit(audio.__enter__).result()
                    try:
                        assert wait(lambda: len(pool.submit(audio.read).result()))
                        with room.expect_event("framenavigated", predicate=lambda frame: frame.url.endswith("?second")):
                            room.locator("iframe").evaluate("(frame) => { frame.src = '/room-player?second'; }")
                        try:
                            pool.submit(audio.read).result()
                        except OSError:
                            report["stopped_on_iframe_replacement"] = True
                        else:
                            raise AssertionError("the new iframe was allowed to supply audio")
                    finally:
                        pool.submit(audio.__exit__).result()
                return result["sound"]
            finally:
                room.close()

        report["same_origin_embedded_audio"] = browser_case("/embedded", "Встроенный плеер")
        report["cross_origin_embedded_audio"] = browser_case("/foreign-embedded", "Чужой домен")
        report["ambiguous_playback_audio"] = browser_case("/mixed-embedded", "Несколько плееров")
        assert report["same_origin_embedded_audio"] == "heard", report
        assert report["cross_origin_embedded_audio"] == "unavailable", report
        assert report["ambiguous_playback_audio"] == "unavailable", report
        assert page.request.get(base + "/v1/live-webinar", headers={
            "Authorization": "Bearer " + token_for("machine")}).status == 403
        assert not errors, errors
        report.update(machine_access_denied=True, preflight_image=True, preflight_audio=True, native_chromium=True,
                      secret_absent_from_source=True, stopped_on_navigation=True, layout_cases=8,
                      evidence_counts={k:kinds.count(k) for k in set(kinds)}, valid_asset_hashes=2,
                      page_errors=errors, ASR_extracts=[e["text"] for e in proof["events"] if e["kind"]=="lesson.audio.segment"])
        print(json.dumps(report,ensure_ascii=False,indent=2))
finally:
    server.shutdown()
    source.shutdown()
    process.terminate()
    process.wait(timeout=10)
    (root / "key.pem").unlink(missing_ok=True)
