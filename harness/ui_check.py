#!/usr/bin/env python3
"""Mobiler UI-Check für Lightweight Charts (Playwright/Chromium).

Prüft eine laufende Instanz (BASE_URL, Default http://127.0.0.1:8798/lightweight-charts)
bei 320 / 360 / 375 / 390 / 414 / 430 px:
  - kein horizontales Scrollen (scrollWidth ≤ innerWidth, scrollX bleibt 0)
  - html overflow-x: clip, overscroll-behavior-x: none (lokales Mobile-Overlay)
  - sichtbare Eingabefelder ≥ 16px Schrift (kein iOS-Safari-Auto-Zoom)
  - keine sichtbaren Überläufer außerhalb gekapselter Scroller
  - Chart-Rendering: Canvas auf der Startseite, Chart-iframes auf Example/Tutorial
  - keine Console-/Page-Errors, keine 404/5xx auf same-origin-Ressourcen
  - Root-Redirect / → /lightweight-charts/ (HTTP 30x)
  - Screenshots (optional) in $SHOTS_DIR

Usage:
  BASE_URL=http://10.120.1.50:8798/lightweight-charts SHOTS_DIR=/tmp/lwc-shots \
    python3 harness/ui_check.py
"""

from __future__ import annotations

import os
import sys
import urllib.request
from pathlib import Path
from urllib.parse import urlsplit, urlunsplit

from playwright.sync_api import sync_playwright

BASE = os.environ.get("BASE_URL", "http://127.0.0.1:8798/lightweight-charts").rstrip("/")
SHOTS = os.environ.get("SHOTS_DIR", "")
WIDTHS = [320, 360, 375, 390, 414, 430]
HEIGHT = 844

PAGES = [
    ("home", "/", {"canvas": True}),
    ("docs", "/docs", {}),
    ("examples", "/examples", {"iframe_canvas": True}),
    ("example-candlestick", "/examples/series-types/candlestick", {"iframe_canvas": True}),
    ("tutorial-moving-average", "/tutorials/demos/moving-average", {"iframe_canvas": True}),
    ("plugins", "/plugins", {}),
    ("api-reference", "/docs/api", {}),
]

CHECK_JS = r"""
() => {
  const iw = window.innerWidth;
  const de = document.documentElement;
  const body = document.body;
  const out = {
    iw,
    scrollWidth: de.scrollWidth,
    bodyScrollWidth: body ? body.scrollWidth : 0,
    scrollX: 0,
    htmlOverflowX: getComputedStyle(de).overflowX,
    htmlOverscrollX: getComputedStyle(de).overscrollBehaviorX,
    smallInputs: [],
    overflowing: [],
    canvases: document.querySelectorAll("canvas").length,
    iframes: document.querySelectorAll("iframe").length,
  };
  window.scrollTo(200, 0);
  out.scrollX = window.scrollX;

  const visible = (el) => {
    const r = el.getBoundingClientRect();
    if (r.width === 0 || r.height === 0) return false;
    const cs = getComputedStyle(el);
    return cs.visibility !== "hidden" && cs.display !== "none" && parseFloat(cs.opacity) > 0;
  };

  for (const el of document.querySelectorAll("input, select, textarea")) {
    if (!visible(el)) continue;
    const t = (el.type || "").toLowerCase();
    if (["checkbox", "radio", "hidden", "range", "file"].includes(t)) continue;
    const fs = parseFloat(getComputedStyle(el).fontSize);
    if (fs < 16) {
      out.smallInputs.push({
        tag: el.tagName,
        type: t,
        cls: String(el.className || "").slice(0, 50),
        fontSize: fs,
      });
    }
  }

  const inScroller = (el) => {
    let p = el.parentElement;
    while (p && p !== body) {
      const cs = getComputedStyle(p);
      if (["auto", "scroll"].includes(cs.overflowX) && p.scrollWidth > p.clientWidth + 1) return true;
      p = p.parentElement;
    }
    return false;
  };

  // Geschlossene Off-Canvas-Navbar + Skip-Link sind absichtlich außerhalb des Viewports.
  const ignored = (el) =>
    !!el.closest('.navbar-sidebar, [class*="skipToContent"], [class*="navbar-sidebar"]');

  for (const el of document.querySelectorAll("body *")) {
    if (!visible(el) || ignored(el)) continue;
    const r = el.getBoundingClientRect();
    if (r.right > iw + 0.5 || r.left < -0.5) {
      if (!inScroller(el)) {
        out.overflowing.push({
          tag: el.tagName,
          cls: String(el.className || "").slice(0, 60),
          left: Math.round(r.left),
          right: Math.round(r.right),
        });
      }
    }
  }
  return out;
}
"""

FRAME_JS = r"""
() => {
  const iw = window.innerWidth;
  const de = document.documentElement;
  const body = document.body;
  const out = {
    iw,
    scrollWidth: de.scrollWidth,
    bodyScrollWidth: body ? body.scrollWidth : 0,
    smallInputs: [],
    canvases: document.querySelectorAll("canvas").length,
  };
  const visible = (el) => {
    const r = el.getBoundingClientRect();
    if (r.width === 0 || r.height === 0) return false;
    const cs = getComputedStyle(el);
    return cs.visibility !== "hidden" && cs.display !== "none" && parseFloat(cs.opacity) > 0;
  };
  for (const el of document.querySelectorAll("input, select, textarea")) {
    if (!visible(el)) continue;
    const t = (el.type || "").toLowerCase();
    if (["checkbox", "radio", "hidden", "range", "file"].includes(t)) continue;
    const fs = parseFloat(getComputedStyle(el).fontSize);
    if (fs < 16) out.smallInputs.push({ tag: el.tagName, type: t, fontSize: fs });
  }
  return out;
}
"""


def root_base() -> str:
    parts = urlsplit(BASE)
    return urlunsplit((parts.scheme, parts.netloc, "/", "", ""))


def check_root_redirect(errors, report):
    """GET / muss auf /lightweight-charts/ weiterleiten (30x)."""
    url = root_base()

    class NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, req, fp, code, msg, headers, newurl):
            return None

    opener = urllib.request.build_opener(NoRedirect)
    try:
        try:
            resp = opener.open(url, timeout=10)
            code = resp.status
            location = resp.headers.get("Location", "")
            resp.close()
        except urllib.error.HTTPError as e:
            code = e.code
            location = e.headers.get("Location", "")
        ok = code in (301, 302, 303, 307, 308) and location.rstrip("/").endswith("/lightweight-charts")
        line = f"[{'OK  ' if ok else 'FAIL'}] root-redirect: GET / → HTTP {code} Location={location}"
        report.append(line)
        if not ok:
            errors.append(f"root-redirect: erwartet 30x → /lightweight-charts/, bekam {code} {location}")
    except Exception as e:  # noqa: BLE001
        errors.append(f"root-redirect: {e}")
        report.append(f"[FAIL] root-redirect: {e}")


def wait_for_charts(page, expect):
    if expect.get("canvas"):
        try:
            page.wait_for_function("document.querySelectorAll('canvas').length > 0", timeout=15000)
        except Exception:  # noqa: BLE001
            pass
    if expect.get("iframe_canvas"):
        try:
            page.wait_for_selector("iframe", timeout=15000)
            page.wait_for_timeout(900)
        except Exception:  # noqa: BLE001
            pass


def check_frames(page, name, width, expect, errors, report):
    frames = [f for f in page.frames if f != page.main_frame]
    if expect.get("iframe_canvas"):
        if not frames:
            errors.append(f"{name}@{width}: kein Chart-iframe gefunden")
            report.append(f"[FAIL] {name}@{width} iframe: keiner vorhanden")
            return
    chart_ok = False
    for idx, fr in enumerate(frames):
        try:
            res = fr.evaluate(FRAME_JS)
        except Exception as e:  # noqa: BLE001
            errors.append(f"{name}@{width}: iframe {idx} nicht auswertbar: {str(e)[:80]}")
            continue
        problems = []
        if res["scrollWidth"] > res["iw"] + 1 or res["bodyScrollWidth"] > res["iw"] + 1:
            problems.append(f"overflow doc={res['scrollWidth']} body={res['bodyScrollWidth']} vw={res['iw']}")
        if res["smallInputs"]:
            problems.append(f"inputs<16px: {res['smallInputs'][:3]}")
        if problems:
            errors.append(f"{name}@{width} iframe{idx}: " + " | ".join(problems))
            report.append(f"[FAIL] {name}@{width} iframe{idx}: " + " | ".join(problems))
        if res["canvases"] > 0:
            chart_ok = True
    if expect.get("iframe_canvas"):
        if not chart_ok:
            errors.append(f"{name}@{width}: Chart-iframe ohne gerendertes Canvas")
            report.append(f"[FAIL] {name}@{width} iframe: kein Canvas gerendert")
        else:
            report.append(f"[OK  ] {name}@{width} iframe: Chart-Canvas gerendert")


def check_page(page, route_name, path, width, expect, errors, report):
    url = BASE + path
    try:
        page.goto(url, wait_until="domcontentloaded", timeout=30000)
        wait_for_charts(page, expect)
        page.wait_for_timeout(150)
        res = page.evaluate(CHECK_JS)
    except Exception as e:  # noqa: BLE001
        errors.append(f"{route_name}@{width}: Ladefehler: {str(e)[:120]}")
        report.append(f"[FAIL] {route_name}@{width}: Ladefehler {str(e)[:100]}")
        return

    problems = []
    if res["scrollWidth"] > width + 1 or res["bodyScrollWidth"] > width + 1:
        problems.append(f"horizontal overflow: doc={res['scrollWidth']} body={res['bodyScrollWidth']} (vw={width})")
    if res["scrollX"] != 0:
        problems.append(f"scrollX={res['scrollX']}")
    if res["htmlOverflowX"] != "clip":
        problems.append(f"html overflow-x={res['htmlOverflowX']}")
    if res["htmlOverscrollX"] != "none":
        problems.append(f"overscroll-behavior-x={res['htmlOverscrollX']}")
    if res["smallInputs"]:
        problems.append(f"inputs <16px: {res['smallInputs'][:4]}")
    if res["overflowing"]:
        problems.append(f"overflowing: {res['overflowing'][:5]}")
    if expect.get("canvas") and res["canvases"] < 1:
        problems.append("kein Canvas gerendert")
    if expect.get("iframe_canvas") and res["iframes"] < 1:
        problems.append("kein iframe vorhanden")

    line = f"[{'OK  ' if not problems else 'FAIL'}] {route_name} @ {width}px"
    if problems:
        line += " :: " + " | ".join(problems)
        errors.append(f"{route_name}@{width}: " + " | ".join(problems))
    report.append(line)

    check_frames(page, route_name, width, expect, errors, report)


def screenshot(page, name, width):
    if not SHOTS:
        return
    Path(SHOTS).mkdir(parents=True, exist_ok=True)
    page.set_viewport_size({"width": width, "height": HEIGHT})
    page.wait_for_timeout(200)
    page.screenshot(path=str(Path(SHOTS) / f"{name}-{width}.png"))


def main() -> int:
    errors: list[str] = []
    report: list[str] = []
    check_root_redirect(errors, report)

    with sync_playwright() as p:
        browser = p.chromium.launch()
        for width in WIDTHS:
            ctx = browser.new_context(
                viewport={"width": width, "height": HEIGHT},
                is_mobile=True,
                has_touch=True,
                device_scale_factor=3,
            )
            origin = urlsplit(BASE)
            base_origin = f"{origin.scheme}://{origin.netloc}"

            # Externe Ressourcen (Web-Fonts, Algolia) nicht abwarten: leer beantworten.
            # Die Site muss auch ohne Internet vollständig funktionieren; verhindert
            # außerdem Hänger, wenn eine CDN-Verbindung im Testnetz langsam ist.
            def _offline_external(route, request, _origin=base_origin):
                url = request.url
                if url.startswith(_origin) or url.startswith(("data:", "blob:", "about:")):
                    route.continue_()
                else:
                    route.fulfill(status=200, content_type="text/plain", body="")

            ctx.route("**/*", _offline_external)
            page = ctx.new_page()

            console_errors: list[str] = []
            bad_responses: list[str] = []
            page.on(
                "console",
                lambda m, bucket=console_errors: bucket.append(m.text)
                if m.type == "error" and "favicon" not in m.text
                else None,
            )
            page.on("pageerror", lambda e, bucket=console_errors: bucket.append(str(e)))
            page.on(
                "response",
                lambda r, bucket=bad_responses: bucket.append(f"{r.status} {r.url}")
                if r.status >= 400 and r.url.startswith(base_origin)
                else None,
            )

            for name, path, expect in PAGES:
                before_err = len(console_errors)
                before_bad = len(bad_responses)
                check_page(page, name, path, width, expect, errors, report)
                if len(console_errors) > before_err:
                    msg = f"{name}@{width} console: {console_errors[before_err:before_err+2]}"
                    errors.append(msg)
                    report.append(f"[FAIL] {msg}")
                if len(bad_responses) > before_bad:
                    msg = f"{name}@{width} http: {bad_responses[before_bad:before_bad+2]}"
                    errors.append(msg)
                    report.append(f"[FAIL] {msg}")
                if width in (320, 390) and name in ("home", "examples", "example-candlestick", "tutorial-moving-average"):
                    screenshot(page, name, width)
            ctx.close()
        browser.close()

    for line in report:
        print(line)
    print("")
    if errors:
        print(f"ERGEBNIS: {len(errors)} PROBLEM(E) bei {len(WIDTHS)} Breiten")
        for e in errors[:20]:
            print(f"  - {e}")
        return 1
    print(f"ERGEBNIS: 0 Probleme bei {len(WIDTHS)} Breiten (320/360/375/390/414/430 px)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
