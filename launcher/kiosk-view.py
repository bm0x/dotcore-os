#!/usr/bin/env python3
"""
DotCore OS Native Wayland Fullscreen Kiosk Shell (WebKitGTK 4.1 + GTK3).
Tuned specifically for Raspberry Pi 3B+ (VideoCore IV GLES 2.0):
- Disables WebKit 2.48 DMABUF renderer to prevent VideoCore IV black surfaces
- Shows an immediate OLED splash screen and auto-retries localhost:8080 until ready
"""

from __future__ import annotations

import os
import sys
import urllib.request

# Must be set BEFORE importing WebKit2 so VideoCore IV (vc4) never hits DMABUF black screen
os.environ["GDK_BACKEND"] = "wayland"
os.environ["WEBKIT_DISABLE_DMABUF_RENDERER"] = "1"
os.environ["WEBKIT_DISABLE_COMPOSITING_MODE"] = "1"

import gi  # type: ignore

# Pin EVERY namespace before any import: GTK4 is also installed (epiphany dependency),
# so an unpinned Gdk/GLib import would load Gdk 4.0 and clash with Gtk 3.0 / WebKit2 4.1.
gi.require_version("Gdk", "3.0")
gi.require_version("Gtk", "3.0")
gi.require_version("WebKit2", "4.1")
from gi.repository import GLib, Gdk, Gtk, WebKit2  # type: ignore

SPLASH_HTML = """<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<style>
  html, body {
    margin: 0; height: 100%; background: #000000; color: #E8E8E8;
    font-family: "Space Mono", monospace; display: grid; place-items: center;
  }
  .box { border: 1px solid #333333; border-radius: 16px; padding: 32px 40px; background: #111111; }
  .dot { display: inline-block; width: 8px; height: 8px; border-radius: 50%; background: #D71921; margin-right: 10px; }
  .title { font-size: 18px; letter-spacing: 0.08em; color: #FFFFFF; margin-bottom: 12px; }
  .sub { font-size: 11px; letter-spacing: 0.08em; color: #999999; }
</style>
</head>
<body>
  <div class="box">
    <div class="title"><span class="dot"></span>DCORE-PI3B+ // DOTCORE OS</div>
    <div class="sub">[STARTING LOCAL TELEMETRY ENGINE ON 127.0.0.1:8080...]</div>
  </div>
</body>
</html>"""


def backend_ready(url: str) -> bool:
    if not url.startswith("http://127.0.0.1"):
        return True
    try:
        with urllib.request.urlopen(url.rstrip("/") + "/api/health", timeout=0.8) as resp:
            return resp.status == 200
    except Exception:
        return False


def main() -> None:
    target_url = sys.argv[1] if len(sys.argv) > 1 else "http://127.0.0.1:8080"
    fullscreen = "--windowed" not in sys.argv

    win = Gtk.Window(title="DCORE-PI3B+ // DOTCORE OS")
    win.connect("destroy", Gtk.main_quit)
    win.set_decorated(not fullscreen)

    css = Gtk.CssProvider()
    css.load_from_data(b"window { background-color: #000000; }")
    win.get_style_context().add_provider(css, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)

    settings = WebKit2.Settings()
    settings.set_enable_javascript(True)
    settings.set_hardware_acceleration_policy(WebKit2.HardwareAccelerationPolicy.NEVER)
    settings.set_enable_smooth_scrolling(True)

    webview = WebKit2.WebView.new_with_settings(settings)
    rgba = Gdk.RGBA()
    rgba.parse("#000000")
    webview.set_background_color(rgba)

    win.add(webview)
    win.set_default_size(1280, 720)
    if fullscreen:
        win.fullscreen()
    win.show_all()

    if backend_ready(target_url):
        webview.load_uri(target_url)
    else:
        webview.load_html(SPLASH_HTML, "http://127.0.0.1:8080/")

        def poll_until_ready() -> bool:
            if backend_ready(target_url):
                webview.load_uri(target_url)
                return False  # stop timer
            return True  # keep polling every 600ms

        GLib.timeout_add(600, poll_until_ready)

    Gtk.main()


if __name__ == "__main__":
    main()
