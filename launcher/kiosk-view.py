#!/usr/bin/env python3
"""
DotCore OS Native Wayland Fullscreen Kiosk Shell (WebKitGTK 4.1 + GTK3).
Replaces unavailable cog/wpewebkit on Alpine 3.24 aarch64 with zero browser chrome,
pure OLED black background while loading, and GPU-accelerated compositing.
"""

from __future__ import annotations

import os
import sys
import time
import urllib.request

os.environ.setdefault("GDK_BACKEND", "wayland")
os.environ.setdefault("WEBKIT_FORCE_COMPOSITING_MODE", "1")
os.environ.setdefault("WEBKIT_DISABLE_DMABUF_RENDERER", "0")

import gi  # type: ignore

gi.require_version("Gtk", "3.0")
gi.require_version("WebKit2", "4.1")
from gi.repository import Gdk, Gtk, WebKit2  # type: ignore


def wait_for_backend(url: str, timeout_s: float = 15.0) -> None:
    if not url.startswith("http://127.0.0.1"):
        return
    deadline = time.time() + timeout_s
    health_url = url.rstrip("/") + "/api/health"
    while time.time() < deadline:
        try:
            with urllib.request.urlopen(health_url, timeout=1.0) as resp:
                if resp.status == 200:
                    return
        except Exception:
            time.sleep(0.35)


def main() -> None:
    url = sys.argv[1] if len(sys.argv) > 1 else "http://127.0.0.1:8080"
    fullscreen = "--windowed" not in sys.argv

    wait_for_backend(url)

    win = Gtk.Window(title="DCORE-PI3B+ // DOTCORE OS")
    win.connect("destroy", Gtk.main_quit)

    # Pure OLED black canvas before first web paint
    css = Gtk.CssProvider()
    css.load_from_data(b"window { background-color: #000000; }")
    win.get_style_context().add_provider(css, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)

    settings = WebKit2.Settings()
    settings.set_enable_javascript(True)
    settings.set_enable_webgl(True)
    settings.set_hardware_acceleration_policy(WebKit2.HardwareAccelerationPolicy.ALWAYS)
    settings.set_enable_smooth_scrolling(True)

    webview = WebKit2.WebView.new_with_settings(settings)
    rgba = Gdk.RGBA()
    rgba.parse("#000000")
    webview.set_background_color(rgba)
    webview.load_uri(url)

    win.add(webview)
    win.set_default_size(1280, 720)
    if fullscreen:
        win.fullscreen()
    win.show_all()
    Gtk.main()


if __name__ == "__main__":
    main()
