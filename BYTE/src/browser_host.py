"""The engine's browser: one real Chrome that the person and the agents share.

Reads one JSON command per line on stdin, writes one JSON event per line on stdout.
A command with an "id" always gets one {"type":"browser_reply","id":...} back.
"""
import asyncio, base64, json, os, re, shutil, subprocess, sys, urllib.parse
from playwright.async_api import async_playwright

PROFILE = sys.argv[1]
# Chrome or Edge is used when the PC has one. If it has neither, Playwright's own Chromium
# is fetched once into the engine's data folder, so the Browser tab still works.
os.environ.setdefault("PLAYWRIGHT_BROWSERS_PATH", os.path.join(os.path.dirname(os.path.abspath(PROFILE)), "browsers"))
KEYS = {" ": "Space"}


def say(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=True) + "\n")
    sys.stdout.flush()


def as_url(text):
    text = text.strip()
    if re.match(r"^(https?|about|data|file):", text, re.I):
        return text
    if re.match(r"^(localhost|\d+\.\d+\.\d+\.\d+)(:\d+)?(/|$)", text):
        return "http://" + text
    if " " not in text and re.match(r"^[^\s/]+\.[a-z]{2,}(:\d+)?(/|\?|#|$)", text, re.I):
        return "https://" + text
    return "https://duckduckgo.com/?q=" + urllib.parse.quote_plus(text)


class Host:
    def __init__(self):
        self.page = None        # the tab on screen
        self.agent_page = None  # the tab agents drive, so they never yank the person's tab around
        self.cdp = None
        self.watching = False
        self.size = (1280, 800)
        self.lock = asyncio.Lock()
        self.cast_lock = asyncio.Lock()
        self.casting = False
        self.closing = False

    async def start(self, pw):
        last = None
        for channel in ("chrome", "msedge", None, "system", "fetched"):
            exe = None
            if channel == "system":
                # Linux often has Chromium or Chrome under a name Playwright doesn't look for.
                exe = next(filter(None, map(shutil.which, ("chromium", "chromium-browser", "google-chrome",
                                                            "google-chrome-stable", "microsoft-edge", "brave-browser"))), None)
                if exe is None:
                    continue
                channel = None
            if channel == "fetched":
                say({"type": "browser_status", "text": "No Chrome or Edge on this PC, so the engine is getting its own browser. This happens once."})
                got = await asyncio.to_thread(subprocess.run, [sys.executable, "-m", "playwright", "install", "chromium"],
                                              stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
                if got.returncode:
                    raise RuntimeError("No Chrome or Edge, and the engine couldn't download its own browser: " + (got.stderr or "")[-300:]) from last
                channel = None
            try:
                self.ctx = await pw.chromium.launch_persistent_context(
                    PROFILE, channel=channel, executable_path=exe, headless=os.environ.get("SPARKBYTE_BROWSER_HEADLESS", "1") != "0",
                    viewport={"width": 1280, "height": 800}, accept_downloads=True)
                break
            except Exception as e:
                last = e
        else:
            raise last
        self.ctx.on("page", lambda p: asyncio.ensure_future(self.adopt(p)))
        for p in self.ctx.pages:
            self.hook(p)
        self.page = self.ctx.pages[0] if self.ctx.pages else await self.ctx.new_page()
        await self.show(self.page)

    def hook(self, p):
        if getattr(p, "_jl", False):
            return
        p._jl = True
        p.on("load", lambda *_: asyncio.ensure_future(self.state()))
        p.on("framenavigated", lambda f: asyncio.ensure_future(self.state()) if f == p.main_frame else None)
        p.on("close", lambda *_: asyncio.ensure_future(self.closed(p)))

    async def adopt(self, p):
        self.hook(p)
        try:
            opener = await p.opener()
        except Exception:
            opener = None
        if opener is not None and opener == self.page:
            await self.show(p)      # a link that opened a new tab
        else:
            await self.state()

    async def closed(self, p):
        if self.closing:
            return
        if p == self.agent_page:
            self.agent_page = None
        if p == self.page:
            left = [x for x in self.ctx.pages if x != p]
            await self.show(left[-1] if left else await self.ctx.new_page())
        else:
            await self.state()

    async def show(self, p):
        async with self.lock:
            if self.cdp:
                try:
                    await self.cdp.detach()
                except Exception:
                    pass
            self.page = p
            self.hook(p)
            await p.set_viewport_size({"width": self.size[0], "height": self.size[1]})
            await p.bring_to_front()
            self.cdp = await self.ctx.new_cdp_session(p)
            cdp = self.cdp
            self.casting = False
            cdp.on("Page.screencastFrame", lambda e: asyncio.ensure_future(self.frame(cdp, e)))
            if self.watching:
                await self.cast(True)
        await self.state()

    async def frame(self, cdp, e):
        say({"type": "browser_frame", "image": e["data"]})
        await asyncio.sleep(0.03)
        try:
            await cdp.send("Page.screencastFrameAck", {"sessionId": e["sessionId"]})
        except Exception:
            pass

    async def cast(self, on):
        async with self.cast_lock:     # resize, tab switch and watch can all land at once
            if self.casting:
                await self.cdp.send("Page.stopScreencast")
                self.casting = False
            if on:
                self.casting = True
                await self.cdp.send("Page.startScreencast", {"format": "jpeg", "quality": 72,
                                    "maxWidth": self.size[0], "maxHeight": self.size[1], "everyNthFrame": 1})
                # a still page sends no frames of its own, so hand over one now
                shot = await self.page.screenshot(type="jpeg", quality=72)
                say({"type": "browser_frame", "image": base64.b64encode(shot).decode()})

    async def state(self, loading=False):
        tabs = []
        for p in list(self.ctx.pages):
            try:
                title = await asyncio.wait_for(p.title(), 2)
            except Exception:
                title = ""
            tabs.append({"title": title or p.url, "url": p.url, "active": p == self.page, "agent": p == self.agent_page})
        say({"type": "browser_state", "url": self.page.url if self.page else "", "tabs": tabs, "loading": loading})

    async def go(self, page, text, timeout=30000):
        if page == self.page:
            await self.state(loading=True)
        try:
            await page.goto(as_url(text), wait_until="domcontentloaded", timeout=timeout)
        finally:
            await self.state()

    async def act(self, page, a):
        """One step from an agent's list. Same names the engine has always used."""
        kind, sel, val = a.get("type", ""), a.get("selector") or "", a.get("value")
        val = "" if val is None else str(val)
        ms = int(a.get("timeout_ms") or 5000)
        done = {"type": kind, "ok": True}
        if kind == "goto":
            await self.go(page, val, max(ms, 20000)); done["url"] = page.url
        elif kind == "click":
            await page.click(sel, timeout=ms)
        elif kind == "fill":
            await page.fill(sel, val, timeout=ms)
        elif kind == "type":
            await page.type(sel, val, delay=25, timeout=ms)
        elif kind == "press":
            await (page.press(sel, val, timeout=ms) if sel else page.keyboard.press(val))
        elif kind == "wait":
            await page.wait_for_timeout(min(float(val or 1000), 30000))
        elif kind == "wait_for":
            await page.wait_for_selector(sel, timeout=ms)
        elif kind == "select":
            await page.select_option(sel, val, timeout=ms)
        elif kind == "read":
            text = await (page.inner_text(sel, timeout=ms) if sel else page.evaluate("() => document.body ? document.body.innerText : ''"))
            done["content"] = text[:6000]
        elif kind == "links":
            done["links"] = await page.evaluate("() => [...document.querySelectorAll('a[href]')].filter(a=>a.innerText.trim()).slice(0,60).map(a=>({text:a.innerText.trim().slice(0,90),url:a.href}))")
        elif kind == "evaluate":
            done["result"] = json.dumps(await page.evaluate(val), default=str)[:3000]
        elif kind == "screenshot":
            path = a.get("path") or os.path.join(os.path.dirname(PROFILE), "browser_screenshot.png")
            await page.screenshot(path=path); done["path"] = path
        else:
            done = {"type": kind, "ok": False, "error": "Unknown action type"}
        return done

    async def interact(self, c):
        if c.get("use_current_tab"):
            page = self.page
        else:
            if self.agent_page is None:
                self.agent_page = await self.ctx.new_page()
                self.hook(self.agent_page)
            page = self.agent_page
            if self.page != page:
                await self.show(page)
        out = []
        if c.get("url"):
            await self.go(page, c["url"])
        for a in c.get("actions") or []:
            try:
                out.append(await self.act(page, a))
            except Exception as e:
                out.append({"type": a.get("type"), "ok": False, "error": str(e).split("Call log")[0].strip()[:300]})
        return {"url": page.url, "title": await page.title(), "results": out, "action_count": len(out)}

    async def handle(self, c):
        cmd, p = c.get("cmd"), self.page
        if cmd == "goto":
            await self.go(p, c["url"])
        elif cmd in ("back", "forward", "reload"):
            await {"back": p.go_back, "forward": p.go_forward, "reload": p.reload}[cmd](wait_until="domcontentloaded", timeout=30000)
        elif cmd == "mouse":
            x, y, kind = c.get("x", 0), c.get("y", 0), c.get("kind")
            if kind == "move":
                await p.mouse.move(x, y)
            elif kind in ("down", "up"):
                await p.mouse.move(x, y)
                await getattr(p.mouse, kind)(button=c.get("button", "left"), click_count=c.get("count", 1))
            elif kind == "wheel":
                await p.mouse.move(x, y)
                await p.mouse.wheel(c.get("dx", 0), c.get("dy", 0))
        elif cmd == "text":
            await p.keyboard.insert_text(c["text"])
        elif cmd == "key":
            await p.keyboard.press("+".join(KEYS.get(k, k) for k in c["keys"]))
        elif cmd == "copy":
            say({"type": "browser_copy", "text": await p.evaluate("() => { const a = document.activeElement; return a && a.selectionStart !== undefined && a.selectionEnd > a.selectionStart ? a.value.slice(a.selectionStart, a.selectionEnd) : String(getSelection()) }")})
        elif cmd == "resize":
            self.size = (max(320, min(2560, int(c["w"]))), max(240, min(1600, int(c["h"]))))
            await p.set_viewport_size({"width": self.size[0], "height": self.size[1]})
            if self.watching:
                await self.cast(True)
        elif cmd == "watch":
            self.watching = bool(c.get("on"))
            await self.cast(self.watching)
            await self.state()
        elif cmd == "tab_new":
            await self.show(await self.ctx.new_page())
        elif cmd == "tab_show":
            await self.show(self.ctx.pages[c["index"]])
        elif cmd == "tab_close":
            await self.ctx.pages[c["index"]].close()
        elif cmd == "interact":
            return await self.interact(c)
        else:
            raise ValueError(f"unknown command {cmd}")
        return {}


async def main():
    async with async_playwright() as pw:
        host = Host()
        await host.start(pw)
        say({"type": "browser_ready"})
        loop = asyncio.get_running_loop()
        ordered = asyncio.Lock()    # input events must land in the order they were made

        async def run(c):
            try:
                if c.get("cmd") in ("mouse", "text", "key"):
                    async with ordered:
                        value = await host.handle(c)
                else:
                    value = await host.handle(c)
                if "id" in c:
                    say({"type": "browser_reply", "id": c["id"], "result": value})
            except Exception as e:
                msg = str(e).split("Call log")[0].strip()[:300]
                if "id" in c:
                    say({"type": "browser_reply", "id": c["id"], "result": {"error": msg}})
                else:
                    say({"type": "browser_error", "text": msg})

        while True:
            line = await loop.run_in_executor(None, sys.stdin.readline)
            if not line:
                break
            try:
                asyncio.ensure_future(run(json.loads(line)))
            except ValueError:
                if line.strip():    # say so, but never what it was: it can hold a password
                    say({"type": "browser_error", "text": "The browser was sent something it couldn't read, so it skipped it."})
                continue
        host.closing = True
        await host.ctx.close()


if __name__ == "__main__":
    sys.stdin.reconfigure(encoding="utf-8")
    asyncio.run(main())
