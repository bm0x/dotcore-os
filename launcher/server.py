#!/usr/bin/env python3
"""
DotCore OS Industrial Bento Launcher Backend for Alpine Linux (Raspberry Pi 3B+).
Zero third-party dependencies — uses Python 3 standard library only (< 15 MB RAM).

Features:
- Real Linux/Alpine telemetry (/proc, /sys, rc-service, docker, wpctl, playerctl)
  with realistic Raspberry Pi 3B+ preview simulation on Windows/macOS.
- Real-Time Multi-Display Mirror Sync over Server-Sent Events (/api/events):
  Every navigation, theme change, app filter, service toggle, or command on your
  phone/PC mirrors instantaneously on the Raspberry Pi HDMI display (and vice versa).
- Offline TTS Engine (/api/tts/speak & /api/tts/status):
  Uses Piper neural TTS (when installed) -> espeak-ng fallback on Alpine Linux,
  plus command interpreter so spoken/typed commands can control the entire OS.
"""

from __future__ import annotations

import argparse
import base64
import collections
import hashlib
import hmac
import json
import math
import os
import platform
import queue
import re
import secrets
import shlex
import shutil
import socket
import subprocess
import tempfile
import threading
import time
from http import HTTPStatus
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any
from urllib.parse import parse_qs, urlparse

BASE_DIR = Path(__file__).resolve().parent
WEB_DIR = BASE_DIR / "web"
CONFIG_PATH = BASE_DIR / "config.json"

IS_LINUX = platform.system().lower() == "linux"
IS_ALPINE = IS_LINUX and Path("/etc/alpine-release").exists()


def load_config() -> dict[str, Any]:
    with CONFIG_PATH.open("r", encoding="utf-8") as fh:
        return json.load(fh)


class EventBroker:
    """Thread-safe SSE broadcaster. Never drops a client: on overflow it coalesces + asks for resync."""

    RESYNC = "event: resync\ndata: {}\n\n"

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._clients: set[queue.Queue[str]] = set()
        self._hooks: list[Any] = []

    def add_hook(self, fn: Any) -> None:
        """Register fn(event, data) called (outside the lock) after every publish."""
        self._hooks.append(fn)

    def subscribe(self) -> queue.Queue[str]:
        q: queue.Queue[str] = queue.Queue(maxsize=64)
        with self._lock:
            self._clients.add(q)
        return q

    def unsubscribe(self, q: queue.Queue[str]) -> None:
        with self._lock:
            self._clients.discard(q)

    def client_count(self) -> int:
        with self._lock:
            return len(self._clients)

    @staticmethod
    def _format(event: str, data: dict[str, Any]) -> str:
        return f"event: {event}\ndata: {json.dumps(data)}\n\n"

    def send(self, q: queue.Queue[str], event: str, data: dict[str, Any]) -> None:
        """Deliver to ONE client only (used for its initial snapshot)."""
        self._offer(q, self._format(event, data))

    def _offer(self, q: queue.Queue[str], payload: str) -> None:
        try:
            q.put_nowait(payload)
        except queue.Full:
            # Slow consumer: drop the backlog and tell it to refetch full state.
            try:
                while True:
                    q.get_nowait()
            except queue.Empty:
                pass
            try:
                q.put_nowait(self.RESYNC)
            except queue.Full:
                pass

    def publish(self, event: str, data: dict[str, Any]) -> None:
        payload = self._format(event, data)
        with self._lock:
            targets = list(self._clients)
        for q in targets:
            self._offer(q, payload)
        for fn in list(self._hooks):
            try:
                fn(event, data)
            except Exception:  # noqa: BLE001 - a hook must never break publishing
                pass


class UIStateStore:
    """Canonical, revisioned UI state. Own tiny lock: NEVER held during I/O or subprocesses."""

    ALLOWED = {"view", "theme", "motion", "app_category", "mirror_sync", "tts_enabled", "active_focus"}
    PERSIST = ("theme", "motion", "mirror_sync", "tts_enabled")
    VIEWS = {"overview", "apps", "services", "system"}

    def __init__(self, path: Path | None = None) -> None:
        self._lock = threading.Lock()
        self._path = path
        self._state: dict[str, Any] = {
            "view": "overview",
            "theme": "dark",
            "motion": "fluid",
            "app_category": "ALL",
            "mirror_sync": True,
            "tts_enabled": True,
            "active_focus": None,
            "revision": 1,
            "origin": "server",
            "seq": 0,
        }
        self._load()

    @classmethod
    def _valid(cls, key: str, value: Any) -> bool:
        if key == "view":
            return value in cls.VIEWS
        if key == "theme":
            return value in ("dark", "light")
        if key == "motion":
            return value in ("fluid", "reduced")
        if key == "app_category":
            return isinstance(value, str) and 0 < len(value) <= 24
        if key in ("mirror_sync", "tts_enabled"):
            return isinstance(value, bool)
        if key == "active_focus":
            return value is None or (isinstance(value, str) and len(value) <= 64)
        return False

    def _load(self) -> None:
        if not self._path or not self._path.exists():
            return
        try:
            saved = json.loads(self._path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return
        for key in self.PERSIST:
            if key in saved and self._valid(key, saved[key]):
                self._state[key] = saved[key]

    def _persist(self, snap: dict[str, Any]) -> None:
        if not self._path:
            return
        try:
            self._path.parent.mkdir(parents=True, exist_ok=True)
            tmp = self._path.with_suffix(".tmp")
            tmp.write_text(json.dumps({k: snap[k] for k in self.PERSIST}), encoding="utf-8")
            os.replace(tmp, self._path)
        except OSError:
            pass

    def get(self) -> dict[str, Any]:
        with self._lock:
            return dict(self._state)

    def apply(self, patch: dict[str, Any], origin: str = "web", seq: int = 0) -> tuple[dict[str, Any], bool]:
        changed_keys: list[str] = []
        with self._lock:
            for key, value in patch.items():
                if key in self.ALLOWED and self._valid(key, value) and self._state.get(key) != value:
                    self._state[key] = value
                    changed_keys.append(key)
            if changed_keys:
                self._state["revision"] += 1
                self._state["origin"] = origin
                self._state["seq"] = seq
            snap = dict(self._state)
        if any(k in self.PERSIST for k in changed_keys):
            self._persist(snap)
        return snap, bool(changed_keys)


class TTSEngine:
    """Lightweight offline TTS dispatcher: Piper neural -> espeak-ng -> browser fallback."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self.enabled = True
        self.voice_model = os.environ.get(
            "DOTCORE_PIPER_MODEL", "/usr/share/piper/es_ES-davefx-medium.onnx"
        )
        self.last_spoken = ""

    def backend_name(self) -> str:
        if IS_LINUX and shutil.which("piper") and Path(self.voice_model).exists():
            return "PIPER NEURAL"
        if IS_LINUX and shutil.which("espeak-ng"):
            return "ESPEAK-NG"
        return "BROWSER SPEECH"

    def speak(self, text: str, force: bool = False) -> dict[str, Any]:
        clean = " ".join(text.strip().split())
        if not clean:
            return {"ok": False, "error": "EMPTY TEXT"}

        with self._lock:
            self.last_spoken = clean
            if not self.enabled and not force:
                return {"ok": True, "spoken": False, "text": clean, "engine": self.backend_name()}

            engine = self.backend_name()
            if engine == "PIPER NEURAL":
                threading.Thread(
                    target=self._run_piper, args=(clean,), daemon=True
                ).start()
            elif engine == "ESPEAK-NG":
                threading.Thread(
                    target=self._run_espeak, args=(clean,), daemon=True
                ).start()

            return {"ok": True, "spoken": True, "text": clean, "engine": engine}

    def _run_piper(self, text: str) -> None:
        player = shutil.which("pw-play") or shutil.which("aplay")
        if not player:
            return
        try:
            p1 = subprocess.Popen(
                ["piper", "--model", self.voice_model, "--output_raw"],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
            )
            play_cmd = (
                [player, "--rate", "22050", "--format", "s16", "--channels", "1", "-"]
                if player.endswith("pw-play")
                else [player, "-r", "22050", "-f", "S16_LE", "-t", "raw", "-"]
            )
            p2 = subprocess.Popen(
                play_cmd,
                stdin=p1.stdout,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            if p1.stdin:
                p1.stdin.write(text.encode("utf-8"))
                p1.stdin.close()
            if p1.stdout:
                p1.stdout.close()
            p2.wait(timeout=20)
        except (OSError, subprocess.SubprocessError):
            pass

    def _run_espeak(self, text: str) -> None:
        try:
            subprocess.run(
                ["espeak-ng", "-v", "es", "-s", "160", text],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=15,
                check=False,
            )
        except (OSError, subprocess.SubprocessError):
            pass


BROKER = EventBroker()
TTS = TTSEngine()
UI = UIStateStore(Path("/var/lib/dotcore/ui-state.json") if IS_ALPINE else None)
TTS.enabled = bool(UI.get()["tts_enabled"])


class OTAManager:
    """Atomic GitHub OTA Updater (public/private repos) + Instant Snapshot Rollback."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._ota_bin = shutil.which("dotcore-ota") or "/usr/local/bin/dotcore-ota"
        self._cfg_file = (
            Path("/etc/dotcore-ota.json")
            if IS_ALPINE
            else (BASE_DIR.parent / "ota" / "ota-config.json")
        )
        self._secret_file = Path("/etc/dotcore-ota.env")
        self._sim_state: dict[str, Any] = {
            "ok": True,
            "current": "v1.0.0-init",
            "previous": "",
            "repo": "",
            "branch": "main",
            "auto_reboot": True,
            "has_token": False,
            "remote": "",
            "remote_message": "",
            "update_available": False,
            "checked_at": "",
            "snapshots": [{"id": "v1.0.0-init", "active": True}],
        }
        self._load_local_cfg()

    def _load_local_cfg(self) -> None:
        if self._cfg_file.exists():
            try:
                cfg = json.loads(self._cfg_file.read_text(encoding="utf-8"))
                self._sim_state["repo"] = cfg.get("repo", "")
                self._sim_state["branch"] = cfg.get("branch", "main")
                self._sim_state["auto_reboot"] = bool(cfg.get("auto_reboot", True))
            except (OSError, ValueError):
                pass

    def _run_cli(self, *args: str) -> dict[str, Any]:
        try:
            proc = subprocess.run(
                [self._ota_bin, *args],
                capture_output=True,
                text=True,
                timeout=90,
                check=False,
            )
            out = proc.stdout.strip()
            if out:
                return json.loads(out.splitlines()[-1])
            return {"ok": False, "error": proc.stderr.strip() or "OTA CLI FAILED"}
        except (OSError, ValueError, subprocess.SubprocessError) as exc:
            return {"ok": False, "error": str(exc)}

    def status(self) -> dict[str, Any]:
        if IS_ALPINE and Path(self._ota_bin).exists():
            return self._run_cli("status")
        with self._lock:
            return dict(self._sim_state)

    def save_config(self, body: dict[str, Any]) -> dict[str, Any]:
        repo = str(body.get("repo", "")).strip().removesuffix(".git")
        if repo.startswith("https://github.com/"):
            repo = repo.removeprefix("https://github.com/").strip("/")
        branch = str(body.get("branch", "main")).strip() or "main"
        auto_reboot = bool(body.get("auto_reboot", True))
        token = str(body.get("token", "")).strip()

        cfg_payload = {
            "repo": repo,
            "branch": branch,
            "is_private": bool(token) or bool(self._sim_state.get("has_token")),
            "auto_reboot": auto_reboot,
            "keep_snapshots": 3,
            "check_interval_min": 60,
        }
        try:
            self._cfg_file.parent.mkdir(parents=True, exist_ok=True)
            self._cfg_file.write_text(json.dumps(cfg_payload, indent=2), encoding="utf-8")
            if token and IS_ALPINE:
                self._secret_file.write_text(f'GITHUB_TOKEN="{token}"\n', encoding="utf-8")
                os.chmod(self._secret_file, 0o600)
        except OSError as exc:
            return {"ok": False, "error": str(exc)}

        with self._lock:
            self._sim_state["repo"] = repo
            self._sim_state["branch"] = branch
            self._sim_state["auto_reboot"] = auto_reboot
            if token:
                self._sim_state["has_token"] = True

        BROKER.publish("state_dirty", {"reason": "ota_config", "status": "OTA CONFIG SAVED"})
        return {"ok": True, "message": "OTA CONFIG SAVED", "ota": self.status()}

    def check(self) -> dict[str, Any]:
        if IS_ALPINE and Path(self._ota_bin).exists():
            res = self._run_cli("check")
            BROKER.publish("state_dirty", {"reason": "ota_check", "status": "OTA CHECKED"})
            return res

        with self._lock:
            if not self._sim_state["repo"]:
                return {"ok": False, "error": "SET GITHUB REPO FIRST"}
            sim_sha = "a9f4c21e8b03"
            avail = sim_sha != self._sim_state["current"]
            self._sim_state["remote"] = sim_sha
            self._sim_state["remote_message"] = "feat: ota fast-reboot + ui polish"
            self._sim_state["update_available"] = avail
            self._sim_state["checked_at"] = time.strftime("%H:%M:%S")
            res = dict(self._sim_state)

        tts_msg = "Actualización disponible en GitHub" if res["update_available"] else "Sistema actualizado"
        tts_res = TTS.speak(tts_msg)
        BROKER.publish("state_dirty", {"reason": "ota_check", "status": "OTA CHECKED", "tts": tts_res})
        return {**res, "tts": tts_res}

    def update(self) -> dict[str, Any]:
        if IS_ALPINE and Path(self._ota_bin).exists():
            tts_res = TTS.speak("Descargando actualización y preparando reinicio rápido")
            BROKER.publish("tts_speak", tts_res)
            res = self._run_cli("update")
            BROKER.publish("state_dirty", {"reason": "ota_update", "status": "UPDATING + REBOOT"})
            return {**res, "tts": tts_res}

        with self._lock:
            if not self._sim_state["repo"]:
                return {"ok": False, "error": "SET GITHUB REPO FIRST"}
            target = self._sim_state["remote"] or "a9f4c21e8b03"
            prev = self._sim_state["current"]
            if target != prev:
                self._sim_state["previous"] = prev
                self._sim_state["current"] = target
                existing = [s["id"] for s in self._sim_state["snapshots"]]
                if target not in existing:
                    self._sim_state["snapshots"].insert(0, {"id": target, "active": True})
                for s in self._sim_state["snapshots"]:
                    s["active"] = s["id"] == target
                self._sim_state["snapshots"] = self._sim_state["snapshots"][:3]
            self._sim_state["update_available"] = False

        tts_res = TTS.speak("Actualización aplicada. Reinicio rápido completado.")
        BROKER.publish(
            "state_dirty", {"reason": "ota_update", "status": f"UPDATED TO {target}", "tts": tts_res}
        )
        return {"ok": True, "updated_to": target, "previous": prev, "tts": tts_res}

    def rollback(self, target_id: str | None = None) -> dict[str, Any]:
        if IS_ALPINE and Path(self._ota_bin).exists():
            tts_res = TTS.speak("Recuperando versión anterior del sistema")
            BROKER.publish("tts_speak", tts_res)
            args = ("rollback", target_id) if target_id else ("rollback",)
            res = self._run_cli(*args)
            BROKER.publish("state_dirty", {"reason": "ota_rollback", "status": "ROLLBACK COMPLETE"})
            return {**res, "tts": tts_res}

        with self._lock:
            cur = self._sim_state["current"]
            target = target_id or self._sim_state["previous"]
            if not target or target == cur:
                other = next((s["id"] for s in self._sim_state["snapshots"] if s["id"] != cur), "")
                target = other
            if not target:
                return {"ok": False, "error": "NO PREVIOUS SNAPSHOT AVAILABLE"}
            self._sim_state["previous"] = cur
            self._sim_state["current"] = target
            for s in self._sim_state["snapshots"]:
                s["active"] = s["id"] == target
            self._sim_state["update_available"] = (
                bool(self._sim_state["remote"]) and self._sim_state["remote"] != target
            )

        tts_res = TTS.speak(f"Sistema recuperado a la versión {target}")
        BROKER.publish(
            "state_dirty", {"reason": "ota_rollback", "status": f"RECOVERED // {target}", "tts": tts_res}
        )
        return {"ok": True, "rolled_back_to": target, "previous": cur, "tts": tts_res}


OTA = OTAManager()


class AuthManager:
    """Password gate for sensitive system actions (auto-boots UI freely, locks admin access)."""

    SESSION_TTL = 900  # 15 minutes

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._hash_file = Path("/etc/dotcore-auth.sha256")
        self._tokens: dict[str, float] = {}

    def _expected_hash(self) -> str:
        if IS_ALPINE and self._hash_file.exists():
            try:
                val = self._hash_file.read_text(encoding="utf-8").strip()
                if len(val) == 64:
                    return val
            except OSError:
                pass
        default_pw = os.environ.get("DOTCORE_ADMIN_PASS", "alpine")
        return hashlib.sha256(default_pw.encode("utf-8")).hexdigest()

    def verify_and_issue(self, password: str) -> dict[str, Any]:
        candidate = hashlib.sha256(password.encode("utf-8")).hexdigest()
        if not hmac.compare_digest(candidate, self._expected_hash()):
            return {"ok": False, "error": "INVALID PASSWORD"}
        token = secrets.token_hex(24)
        with self._lock:
            now = time.time()
            self._tokens = {k: exp for k, exp in self._tokens.items() if exp > now}
            self._tokens[token] = now + self.SESSION_TTL
        return {"ok": True, "token": token, "ttl": self.SESSION_TTL}

    def is_valid(self, token: str | None) -> bool:
        if not token:
            return False
        with self._lock:
            exp = self._tokens.get(token, 0.0)
            if exp > time.time():
                self._tokens[token] = time.time() + self.SESSION_TTL
                return True
            self._tokens.pop(token, None)
            return False

    def lock_all(self) -> dict[str, Any]:
        with self._lock:
            self._tokens.clear()
        return {"ok": True, "locked": True}


AUTH = AuthManager()


class WifiManager:
    """Manages client Wi-Fi (STA on wlan0) + concurrent AP+STA / Dual-Radio Hotspot."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._wpa_conf = Path("/etc/wpa_supplicant/wpa_supplicant.conf")
        self._hotspot_env = Path("/etc/dotcore-hotspot.env")
        self._hotspot_bin = "/usr/local/bin/dotcore-hotspot"
        self._sim_sta: dict[str, Any] = {
            "connected": True,
            "ssid": "STUDIO-5G",
            "ip": "192.168.1.42",
            "channel": 36,
            "band": "5GHz",
            "signal_dbm": -52,
            "iface": "wlan0",
        }
        self._sim_hotspot: dict[str, Any] = {
            "active": True,
            "mode": "AP+STA",
            "iface": "uap0",
            "ssid": "DotCore-OS",
            "ip": "10.42.0.1",
            "channel": 36,
            "band": "5GHz",
            "nat": True,
            "concurrent": True,
            "has_usb_wifi": False,
        }

    def _read_env_file(self) -> dict[str, str]:
        data: dict[str, str] = {}
        if not self._hotspot_env.exists():
            return data
        try:
            for line in self._hotspot_env.read_text(encoding="utf-8", errors="ignore").splitlines():
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                k, v = line.split("=", 1)
                data[k.strip()] = v.strip().strip('"').strip("'")
        except OSError:
            pass
        return data

    def _read_saved_ssid(self) -> str:
        if not self._wpa_conf.exists():
            return ""
        try:
            text = self._wpa_conf.read_text(encoding="utf-8", errors="ignore")
            m = re.search(r'ssid="([^"]+)"', text)
            return m.group(1) if m else ""
        except OSError:
            return ""

    def _read_iface_ip(self, iface: str) -> str:
        if not IS_LINUX:
            return ""
        try:
            out = subprocess.check_output(
                ["ip", "-4", "-o", "addr", "show", "dev", iface],
                stderr=subprocess.DEVNULL,
                text=True,
                timeout=1.5,
            )
            m = re.search(r"inet\s+(\d+\.\d+\.\d+\.\d+)", out)
            return m.group(1) if m else ""
        except (OSError, subprocess.SubprocessError):
            return ""

    def status(self) -> dict[str, Any]:
        if not IS_ALPINE:
            with self._lock:
                return {
                    "ok": True,
                    "sta": dict(self._sim_sta),
                    "hotspot": dict(self._sim_hotspot),
                    "saved_ssid": self._sim_sta.get("ssid", ""),
                }

        sta: dict[str, Any] = {
            "connected": False,
            "ssid": "",
            "ip": self._read_iface_ip("wlan0"),
            "channel": 0,
            "band": "",
            "signal_dbm": 0,
            "iface": "wlan0",
        }
        try:
            link_out = subprocess.check_output(
                ["iw", "dev", "wlan0", "link"],
                stderr=subprocess.DEVNULL,
                text=True,
                timeout=2.0,
            )
            if "Connected to" in link_out:
                sta["connected"] = True
                m_ssid = re.search(r"SSID:\s*(.+)", link_out)
                if m_ssid:
                    sta["ssid"] = m_ssid.group(1).strip()
                m_sig = re.search(r"signal:\s*(-?\d+)", link_out)
                if m_sig:
                    sta["signal_dbm"] = int(m_sig.group(1))
        except (OSError, subprocess.SubprocessError):
            pass

        try:
            info_out = subprocess.check_output(
                ["iw", "dev", "wlan0", "info"],
                stderr=subprocess.DEVNULL,
                text=True,
                timeout=1.5,
            )
            m_ch = re.search(r"channel\s+(\d+)", info_out)
            if m_ch:
                ch = int(m_ch.group(1))
                sta["channel"] = ch
                sta["band"] = "5GHz" if ch > 14 else "2.4GHz"
        except (OSError, subprocess.SubprocessError):
            pass

        env = self._read_env_file()
        hs: dict[str, Any] = {
            "active": False,
            "mode": "OFF",
            "iface": "wlan0",
            "ssid": env.get("HOTSPOT_SSID", "DotCore-OS"),
            "ip": env.get("HOTSPOT_IP", "10.42.0.1"),
            "channel": 6,
            "band": "2.4GHz",
            "nat": env.get("HOTSPOT_NAT", "1") == "1",
            "concurrent": env.get("HOTSPOT_CONCURRENT", "1") == "1",
            "has_usb_wifi": Path("/sys/class/net/wlan1").exists(),
        }
        if Path(self._hotspot_bin).exists():
            try:
                out = subprocess.check_output(
                    [self._hotspot_bin, "info"],
                    stderr=subprocess.DEVNULL,
                    text=True,
                    timeout=2.0,
                )
                kv: dict[str, str] = {}
                for line in out.splitlines():
                    if "=" in line:
                        k, v = line.split("=", 1)
                        kv[k.strip()] = v.strip()
                hs["active"] = kv.get("ACTIVE") == "1"
                hs["mode"] = kv.get("MODE", "OFF")
                hs["iface"] = kv.get("AP_IFACE", hs["iface"])
                hs["ssid"] = kv.get("SSID", hs["ssid"])
                hs["ip"] = kv.get("AP_IP", hs["ip"])
                if kv.get("CHANNEL", "").isdigit():
                    hs["channel"] = int(kv["CHANNEL"])
                if kv.get("BAND"):
                    hs["band"] = kv["BAND"]
                if "NAT" in kv:
                    hs["nat"] = kv["NAT"] == "1"
            except (OSError, subprocess.SubprocessError):
                pass

        return {
            "ok": True,
            "sta": sta,
            "hotspot": hs,
            "saved_ssid": self._read_saved_ssid(),
        }

    def scan(self) -> dict[str, Any]:
        if not IS_ALPINE:
            return {
                "ok": True,
                "networks": [
                    {"ssid": "STUDIO-5G", "signal": 88, "signal_dbm": -52, "band": "5GHz", "channel": 36, "secured": True},
                    {"ssid": "HOME-2.4G", "signal": 74, "signal_dbm": -63, "band": "2.4GHz", "channel": 6, "secured": True},
                    {"ssid": "GUEST-OPEN", "signal": 45, "signal_dbm": -78, "band": "2.4GHz", "channel": 11, "secured": False},
                ],
            }

        raw = ""
        for cmd in (["iw", "dev", "wlan0", "scan"], ["iw", "dev", "wlan0", "scan", "ap-force"]):
            try:
                proc = subprocess.run(cmd, capture_output=True, text=True, timeout=10, check=False)
                if proc.returncode == 0 and proc.stdout.strip():
                    raw = proc.stdout
                    break
            except (OSError, subprocess.SubprocessError):
                continue

        if not raw:
            return {"ok": False, "error": "WIFI SCAN UNAVAILABLE", "networks": []}

        by_ssid: dict[str, dict[str, Any]] = {}
        cur: dict[str, Any] = {}

        def commit(entry: dict[str, Any]) -> None:
            ssid = entry.get("ssid", "").strip()
            if not ssid or ssid.startswith("\\x00"):
                return
            dbm = int(entry.get("signal_dbm", -90))
            pct = max(0, min(100, int((dbm + 95) * 2)))
            prev = by_ssid.get(ssid)
            if not prev or dbm > prev["signal_dbm"]:
                by_ssid[ssid] = {
                    "ssid": ssid,
                    "signal": pct,
                    "signal_dbm": dbm,
                    "band": entry.get("band", "2.4GHz"),
                    "channel": entry.get("channel", 0),
                    "secured": bool(entry.get("secured", False)),
                }

        for line in raw.splitlines():
            s = line.strip()
            if s.startswith("BSS "):
                if cur:
                    commit(cur)
                cur = {"secured": False, "signal_dbm": -90, "band": "2.4GHz", "channel": 0}
            elif s.startswith("SSID:"):
                cur["ssid"] = s[5:].strip()
            elif s.startswith("signal:"):
                m = re.search(r"(-?\d+)", s)
                if m:
                    cur["signal_dbm"] = int(m.group(1))
            elif s.startswith("freq:"):
                m = re.search(r"(\d+)", s)
                if m:
                    freq = int(m.group(1))
                    cur["band"] = "5GHz" if freq >= 5000 else "2.4GHz"
            elif s.startswith("* primary channel:") or s.startswith("DS Parameter set: channel"):
                m = re.search(r"(\d+)$", s)
                if m:
                    cur["channel"] = int(m.group(1))
            elif s.startswith("RSN:") or s.startswith("WPA:"):
                cur["secured"] = True
        if cur:
            commit(cur)

        nets = sorted(by_ssid.values(), key=lambda x: x["signal_dbm"], reverse=True)[:16]
        return {"ok": True, "networks": nets}

    def connect(self, ssid: str, password: str = "", keep_hotspot: bool = True) -> dict[str, Any]:
        ssid = ssid.strip()
        if not ssid or len(ssid) > 32 or any(c in ssid for c in ("\n", "\r", '"')):
            return {"ok": False, "error": "INVALID SSID"}
        if password and (len(password) < 8 or len(password) > 63 or any(c in password for c in ("\n", "\r"))):
            return {"ok": False, "error": "PASSWORD MUST BE 8-63 CHARS"}

        if not IS_ALPINE:
            with self._lock:
                self._sim_sta.update(
                    {"connected": True, "ssid": ssid, "ip": "192.168.1.48", "channel": 6, "band": "2.4GHz", "signal_dbm": -54}
                )
                if keep_hotspot:
                    self._sim_hotspot.update({"active": True, "mode": "AP+STA", "iface": "uap0", "channel": 6, "band": "2.4GHz", "nat": True})
            BROKER.publish("state_dirty", {"reason": "wifi_connect", "status": f"WIFI // {ssid}"})
            return {"ok": True, "message": f"CONNECTED TO {ssid}", "wifi": self.status()}

        with self._lock:
            # Build clean wpa_supplicant.conf
            if password:
                safe_pw = password.replace("\\", "\\\\").replace('"', '\\"')
                net_block = f'network={{\n    ssid="{ssid}"\n    psk="{safe_pw}"\n    key_mgmt=WPA-PSK\n}}\n'
                if shutil.which("wpa_passphrase"):
                    try:
                        p = subprocess.run(
                            ["wpa_passphrase", ssid, password],
                            capture_output=True,
                            text=True,
                            timeout=3,
                            check=False,
                        )
                        if p.returncode == 0 and "psk=" in p.stdout:
                            lines = [ln for ln in p.stdout.splitlines() if "#psk=" not in ln]
                            net_block = "\n".join(lines) + "\n"
                    except (OSError, subprocess.SubprocessError):
                        pass
            else:
                net_block = f'network={{\n    ssid="{ssid}"\n    key_mgmt=NONE\n}}\n'

            conf_text = (
                "ctrl_interface=/var/run/wpa_supplicant\n"
                "update_config=1\n"
                "country=US\n\n"
                + net_block
            )
            try:
                self._wpa_conf.parent.mkdir(parents=True, exist_ok=True)
                self._wpa_conf.write_text(conf_text, encoding="utf-8")
                os.chmod(self._wpa_conf, 0o600)
            except OSError as exc:
                return {"ok": False, "error": f"WRITE FAILED: {exc}"}

            # Stop standalone AP briefly so wlan0 can associate cleanly as STA
            if Path(self._hotspot_bin).exists():
                subprocess.run([self._hotspot_bin, "stop"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10, check=False)

            subprocess.run(["ip", "link", "set", "wlan0", "up"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=3, check=False)
            subprocess.run(["rc-service", "wpa_supplicant", "restart"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10, check=False)
            subprocess.run(["rc-service", "dhcpcd", "restart"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10, check=False)

            # Wait up to 8s for STA association before spinning up concurrent uap0
            associated = False
            for _ in range(16):
                time.sleep(0.5)
                try:
                    out = subprocess.check_output(["iw", "dev", "wlan0", "link"], stderr=subprocess.DEVNULL, text=True, timeout=1.5)
                    if "Connected to" in out:
                        associated = True
                        break
                except (OSError, subprocess.SubprocessError):
                    pass

            if keep_hotspot and Path(self._hotspot_bin).exists():
                subprocess.run([self._hotspot_bin, "start"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=12, check=False)
            elif not associated and Path(self._hotspot_bin).exists():
                # Safety net: never leave the user locked out if client Wi-Fi failed
                subprocess.run([self._hotspot_bin, "start"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=12, check=False)

        msg = f"WIFI CONNECTED // {ssid}" if associated else f"SAVED {ssid} (ASSOCIATING...)"
        BROKER.publish("state_dirty", {"reason": "wifi_connect", "status": msg})
        return {"ok": associated, "message": msg, "wifi": self.status()}

    def disconnect(self) -> dict[str, Any]:
        if not IS_ALPINE:
            with self._lock:
                self._sim_sta.update({"connected": False, "ssid": "", "ip": "", "channel": 0, "band": "", "signal_dbm": 0})
                self._sim_hotspot.update({"mode": "STANDALONE", "iface": "wlan0", "channel": 6, "band": "2.4GHz", "nat": False})
            BROKER.publish("state_dirty", {"reason": "wifi_disconnect", "status": "WIFI DISCONNECTED"})
            return {"ok": True, "message": "WIFI DISCONNECTED", "wifi": self.status()}

        with self._lock:
            subprocess.run(["rc-service", "wpa_supplicant", "stop"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=8, check=False)
            if self._wpa_conf.exists():
                try:
                    self._wpa_conf.unlink()
                except OSError:
                    pass
            if Path(self._hotspot_bin).exists():
                subprocess.run([self._hotspot_bin, "restart"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=12, check=False)

        BROKER.publish("state_dirty", {"reason": "wifi_disconnect", "status": "WIFI DISCONNECTED"})
        return {"ok": True, "message": "WIFI DISCONNECTED", "wifi": self.status()}

    def save_hotspot_config(self, body: dict[str, Any]) -> dict[str, Any]:
        env = self._read_env_file()
        ssid = str(body.get("ssid", env.get("HOTSPOT_SSID", "DotCore-OS"))).strip()
        password = str(body.get("password", "")).strip()
        concurrent = bool(body.get("concurrent", env.get("HOTSPOT_CONCURRENT", "1") == "1"))
        nat = bool(body.get("nat", env.get("HOTSPOT_NAT", "1") == "1"))

        if not ssid or len(ssid) > 32 or any(c in ssid for c in ("\n", "\r", '"', "'", "$", "`")):
            return {"ok": False, "error": "INVALID HOTSPOT SSID"}
        if password and (len(password) < 8 or len(password) > 63 or any(c in password for c in ("\n", "\r", '"', "'", "$", "`"))):
            return {"ok": False, "error": "HOTSPOT PASS MUST BE 8-63 CHARS"}

        final_pass = password or env.get("HOTSPOT_PASS", "dotcore123")

        if not IS_ALPINE:
            with self._lock:
                self._sim_hotspot["ssid"] = ssid
                self._sim_hotspot["concurrent"] = concurrent
                self._sim_hotspot["nat"] = nat
            BROKER.publish("state_dirty", {"reason": "hotspot_config", "status": f"HOTSPOT // {ssid}"})
            return {"ok": True, "message": "HOTSPOT CONFIG SAVED", "wifi": self.status()}

        lines = [
            f'HOTSPOT_SSID="{ssid}"',
            f'HOTSPOT_PASS="{final_pass}"',
            f'HOTSPOT_CONCURRENT={"1" if concurrent else "0"}',
            f'HOTSPOT_NAT={"1" if nat else "0"}',
        ]
        try:
            self._hotspot_env.write_text("\n".join(lines) + "\n", encoding="utf-8")
            os.chmod(self._hotspot_env, 0o600)
        except OSError as exc:
            return {"ok": False, "error": str(exc)}

        if Path(self._hotspot_bin).exists() and body.get("apply", True):
            subprocess.run([self._hotspot_bin, "restart"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=12, check=False)

        BROKER.publish("state_dirty", {"reason": "hotspot_config", "status": f"HOTSPOT // {ssid}"})
        return {"ok": True, "message": "HOTSPOT UPDATED", "wifi": self.status()}


WIFI = WifiManager()


def detect_wayland_session() -> dict[str, str]:
    """Locate the active labwc Wayland display socket and owning user (even when server runs as root)."""
    user = os.environ.get("DOTCORE_USER", "pi")
    runtime_dir = os.environ.get("XDG_RUNTIME_DIR", "")
    display = os.environ.get("WAYLAND_DISPLAY", "")

    if IS_LINUX and (not runtime_dir or not display):
        candidates = list(Path("/run/user").glob("*/wayland-*")) + list(Path("/tmp").glob("xdg-runtime-*/wayland-*"))
        for sock in sorted(candidates):
            if sock.name.endswith(".lock"):
                continue
            runtime_dir = str(sock.parent)
            display = sock.name
            try:
                import pwd

                user = pwd.getpwuid(sock.stat().st_uid).pw_name
            except Exception:  # noqa: BLE001
                pass
            break

    return {
        "user": user,
        "runtime_dir": runtime_dir or "/run/user/1000",
        "display": display or "wayland-0",
    }


def spawn_in_wayland(cmd: list[str], capture: bool = False, timeout: float = 8.0) -> subprocess.CompletedProcess[bytes] | subprocess.Popen[bytes]:
    """Run a Wayland app or probe inside the active labwc user session."""
    sess = detect_wayland_session()
    env = os.environ.copy()
    env.update(
        {
            "XDG_RUNTIME_DIR": sess["runtime_dir"],
            "WAYLAND_DISPLAY": sess["display"],
            "GDK_BACKEND": "wayland",
            "WEBKIT_DISABLE_DMABUF_RENDERER": "1",
            "WEBKIT_DISABLE_COMPOSITING_MODE": "1",
        }
    )

    is_root = hasattr(os, "geteuid") and os.geteuid() == 0
    if IS_LINUX and is_root and sess["user"] and sess["user"] != "root" and shutil.which("su"):
        quoted = " ".join(shlex.quote(c) for c in cmd)
        inner = (
            f"export XDG_RUNTIME_DIR={shlex.quote(sess['runtime_dir'])} "
            f"WAYLAND_DISPLAY={shlex.quote(sess['display'])} "
            "GDK_BACKEND=wayland WEBKIT_DISABLE_DMABUF_RENDERER=1 WEBKIT_DISABLE_COMPOSITING_MODE=1; "
            f"exec {quoted}"
        )
        full_cmd = ["su", "-s", "/bin/sh", sess["user"], "-c", inner]
    else:
        full_cmd = cmd

    if capture:
        return subprocess.run(full_cmd, capture_output=True, timeout=timeout, env=env, check=False)
    return subprocess.Popen(
        full_cmd,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
        env=env,
    )


class FileExplorerManager:
    """Safe, zero-bloat Web File Explorer rooted at /home/pi (or project dir in Preview)."""

    MAX_UPLOAD_BYTES = 10 * 1024 * 1024  # 10 MB

    def __init__(self) -> None:
        self._root = Path("/home/pi") if IS_ALPINE and Path("/home/pi").exists() else BASE_DIR.parent

    def _resolve(self, rel_path: str) -> Path:
        clean = (rel_path or "").strip().lstrip("/\\")
        target = (self._root / clean).resolve()
        root_res = self._root.resolve()
        if target != root_res and root_res not in target.parents:
            raise ValueError("PATH OUTSIDE HOME ROOT")
        return target

    def _rel(self, p: Path) -> str:
        rel = p.resolve().relative_to(self._root.resolve())
        s = rel.as_posix()
        return "" if s == "." else s

    def list_dir(self, rel_path: str = "") -> dict[str, Any]:
        try:
            target = self._resolve(rel_path)
            if not target.exists() or not target.is_dir():
                return {"ok": False, "error": "DIRECTORY NOT FOUND"}
            entries: list[dict[str, Any]] = []
            for item in sorted(target.iterdir(), key=lambda x: (not x.is_dir(), x.name.lower())):
                try:
                    st = item.stat()
                    entries.append(
                        {
                            "name": item.name,
                            "path": self._rel(item),
                            "is_dir": item.is_dir(),
                            "size": 0 if item.is_dir() else st.st_size,
                            "mtime": time.strftime("%Y-%m-%d %H:%M", time.localtime(st.st_mtime)),
                        }
                    )
                except OSError:
                    continue
            cur_rel = self._rel(target)
            parent = self._rel(target.parent) if cur_rel else ""
            return {
                "ok": True,
                "root": str(self._root),
                "path": cur_rel,
                "parent": parent,
                "entries": entries[:200],
            }
        except (ValueError, OSError) as exc:
            return {"ok": False, "error": str(exc)}

    def read_file(self, rel_path: str) -> tuple[bool, bytes | str, str]:
        try:
            target = self._resolve(rel_path)
            if not target.exists() or not target.is_file():
                return False, "FILE NOT FOUND", ""
            if target.stat().st_size > self.MAX_UPLOAD_BYTES:
                return False, "FILE TOO LARGE (>10MB)", ""
            return True, target.read_bytes(), target.name
        except (ValueError, OSError) as exc:
            return False, str(exc), ""

    def upload_file(self, rel_dir: str, filename: str, content_b64: str) -> dict[str, Any]:
        safe_name = Path(filename or "").name.strip()
        if not safe_name or safe_name in (".", ".."):
            return {"ok": False, "error": "INVALID FILENAME"}
        try:
            raw = base64.b64decode(content_b64.encode("ascii"), validate=True)
            if len(raw) > self.MAX_UPLOAD_BYTES:
                return {"ok": False, "error": "FILE EXCEEDS 10MB LIMIT"}
            dest_dir = self._resolve(rel_dir)
            if not dest_dir.is_dir():
                return {"ok": False, "error": "TARGET DIR NOT FOUND"}
            dest = self._resolve(f"{self._rel(dest_dir)}/{safe_name}")
            dest.write_bytes(raw)
            return {"ok": True, "message": f"UPLOADED {safe_name}", "path": self._rel(dest)}
        except Exception as exc:  # noqa: BLE001
            return {"ok": False, "error": str(exc)}

    def mkdir(self, rel_dir: str, name: str) -> dict[str, Any]:
        safe_name = Path(name or "").name.strip()
        if not safe_name or safe_name in (".", ".."):
            return {"ok": False, "error": "INVALID FOLDER NAME"}
        try:
            dest = self._resolve(f"{rel_dir}/{safe_name}" if rel_dir else safe_name)
            dest.mkdir(parents=False, exist_ok=False)
            return {"ok": True, "message": f"CREATED {safe_name}", "path": self._rel(dest)}
        except (ValueError, OSError) as exc:
            return {"ok": False, "error": str(exc)}

    def delete(self, rel_path: str) -> dict[str, Any]:
        try:
            target = self._resolve(rel_path)
            if target == self._root.resolve():
                return {"ok": False, "error": "CANNOT DELETE ROOT"}
            if target.is_dir():
                target.rmdir()
            elif target.exists():
                target.unlink()
            else:
                return {"ok": False, "error": "NOT FOUND"}
            return {"ok": True, "message": f"DELETED {target.name}"}
        except (ValueError, OSError) as exc:
            return {"ok": False, "error": str(exc)}


class WebTerminalManager:
    """Interactive Web Shell with persistent working directory + optional ttyd full-PTY detection."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._cwd = Path("/home/pi") if IS_ALPINE and Path("/home/pi").exists() else BASE_DIR.parent

    def _port_open(self, port: int) -> bool:
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.25):
                return True
        except OSError:
            return False

    def status(self) -> dict[str, Any]:
        return {
            "ok": True,
            "cwd": str(self._cwd),
            "ttyd_active": IS_ALPINE and self._port_open(7681),
            "ttyd_port": 7681,
            "shell": "/bin/sh" if IS_LINUX else "preview",
        }

    def execute(self, command: str) -> dict[str, Any]:
        cmd = (command or "").strip()
        if not cmd:
            return {"ok": True, "cwd": str(self._cwd), "output": "", "code": 0}

        with self._lock:
            # Handle built-in `cd` so the web shell keeps directory state across commands
            if cmd == "cd" or cmd.startswith("cd "):
                arg = cmd[2:].strip() or ("/home/pi" if IS_ALPINE else str(BASE_DIR.parent))
                target = Path(arg).expanduser()
                if not target.is_absolute():
                    target = (self._cwd / target).resolve()
                else:
                    target = target.resolve()
                if target.exists() and target.is_dir():
                    self._cwd = target
                    return {"ok": True, "cwd": str(self._cwd), "output": "", "code": 0}
                return {"ok": False, "cwd": str(self._cwd), "output": f"cd: {arg}: No such directory\n", "code": 1}

            if not IS_LINUX:
                # Safe Windows Preview simulation
                if cmd in ("ls", "ls -la"):
                    names = sorted(p.name for p in self._cwd.iterdir())[:40]
                    return {"ok": True, "cwd": str(self._cwd), "output": "  ".join(names) + "\n", "code": 0}
                if cmd == "pwd":
                    return {"ok": True, "cwd": str(self._cwd), "output": f"{self._cwd}\n", "code": 0}
                if cmd in ("uname -a", "whoami"):
                    return {"ok": True, "cwd": str(self._cwd), "output": "dotcore-pi3 aarch64 Alpine Linux (PREVIEW)\n", "code": 0}
                return {
                    "ok": True,
                    "cwd": str(self._cwd),
                    "output": f"[PREVIEW SHELL] Executed: {cmd}\n",
                    "code": 0,
                }

            try:
                proc = subprocess.run(
                    ["/bin/sh", "-c", cmd],
                    cwd=str(self._cwd),
                    capture_output=True,
                    text=True,
                    timeout=15,
                    check=False,
                )
                out = (proc.stdout or "") + (proc.stderr or "")
                if len(out) > 24000:
                    out = out[:24000] + "\n... [OUTPUT TRUNCATED]\n"
                return {"ok": proc.returncode == 0, "cwd": str(self._cwd), "output": out, "code": proc.returncode}
            except subprocess.TimeoutExpired:
                return {"ok": False, "cwd": str(self._cwd), "output": "[TIMEOUT AFTER 15S]\n", "code": 124}
            except OSError as exc:
                return {"ok": False, "cwd": str(self._cwd), "output": f"{exc}\n", "code": 1}


class WaylandScreenManager:
    """Bridges live Wayland (labwc) HDMI screen to Web via wayvnc (:5900) + grim frame capture."""

    def _port_open(self, port: int) -> bool:
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.25):
                return True
        except OSError:
            return False

    def status(self) -> dict[str, Any]:
        sess = detect_wayland_session()
        return {
            "ok": True,
            "wayland_display": sess["display"],
            "wayvnc_active": IS_LINUX and self._port_open(5900),
            "wayvnc_port": 5900,
            "grim_available": IS_LINUX and bool(shutil.which("grim")),
            "input_available": IS_LINUX and bool(shutil.which("wtype") or shutil.which("ydotool")),
        }

    def capture_frame(self) -> tuple[bool, bytes, str]:
        """Return (ok, image_bytes, content_type) of the live HDMI Wayland screen."""
        if IS_LINUX and shutil.which("grim"):
            tmp_path = Path(tempfile.gettempdir()) / f"dotcore-screen-{os.getpid()}.jpg"
            try:
                proc = spawn_in_wayland(["grim", "-t", "jpeg", "-q", "65", str(tmp_path)], capture=True, timeout=4.0)
                if isinstance(proc, subprocess.CompletedProcess) and proc.returncode == 0 and tmp_path.exists():
                    data = tmp_path.read_bytes()
                    tmp_path.unlink(missing_ok=True)
                    return True, data, "image/jpeg"
            except Exception:  # noqa: BLE001
                pass
            finally:
                tmp_path.unlink(missing_ok=True)

        # Clean industrial SVG frame when grim is not installed or running in Preview
        ts = time.strftime("%H:%M:%S")
        note = "WAYLAND LIVE CAPTURE READY (INSTALL GRIM / WAYVNC)" if IS_LINUX else "PREVIEW MODE // HDMI WAYLAND MIRROR"
        svg = (
            '<svg xmlns="http://www.w3.org/2000/svg" width="960" height="540" viewBox="0 0 960 540">'
            '<rect width="960" height="540" fill="#000000"/>'
            '<rect x="24" y="24" width="912" height="492" fill="#0D0D0D" stroke="#333333" stroke-width="1"/>'
            '<text x="480" y="240" fill="#FFFFFF" font-family="monospace" font-size="24" text-anchor="middle">DOTCORE OS // HDMI WAYLAND STREAM</text>'
            f'<text x="480" y="280" fill="#999999" font-family="monospace" font-size="14" text-anchor="middle">{note}</text>'
            f'<text x="480" y="315" fill="#4A9E5C" font-family="monospace" font-size="13" text-anchor="middle">SYNC FRAME @ {ts} // VNC PORT 5900</text>'
            "</svg>"
        ).encode("utf-8")
        return True, svg, "image/svg+xml"

    def send_input(self, action: str, text: str = "") -> dict[str, Any]:
        """Send keyboard text or labwc window shortcut to the live Wayland session."""
        if not IS_LINUX:
            return {"ok": True, "message": f"PREVIEW INPUT // {action}"}
        if action == "type" and text:
            if shutil.which("wtype"):
                spawn_in_wayland(["wtype", text[:200]])
                return {"ok": True, "message": "SENT TEXT TO WAYLAND"}
            return {"ok": False, "error": "WTYPE NOT INSTALLED"}
        if action == "key" and text:
            key_map = {
                "Return": ["-k", "Return"],
                "Escape": ["-k", "Escape"],
                "BackSpace": ["-k", "BackSpace"],
                "Tab": ["-k", "Tab"],
                "Alt+F4": ["-M", "alt", "-k", "F4", "-m", "alt"],
                "Super+Home": ["-M", "logo", "-k", "Home", "-m", "logo"],
                "Super+Return": ["-M", "logo", "-k", "Return", "-m", "logo"],
            }
            args = key_map.get(text)
            if args and shutil.which("wtype"):
                spawn_in_wayland(["wtype", *args])
                return {"ok": True, "message": f"KEY // {text}"}
            return {"ok": False, "error": "KEY UNSUPPORTED OR WTYPE MISSING"}
        return {"ok": False, "error": "INVALID INPUT ACTION"}


FILES = FileExplorerManager()
TERM = WebTerminalManager()
SCREEN = WaylandScreenManager()


class TelemetryCollector:
    """Reads real Linux/RPi3B+ metrics + maintains synchronized UI state across displays."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._prev_cpu: tuple[int, int] | None = None
        # Real Linux boots with clean zeroed history (no mock points); Windows preview seeds curve
        initial_history = (
            [0] * 24
            if IS_LINUX
            else [18, 22, 19, 25, 21, 17, 24, 28, 23, 20, 19, 22, 26, 21, 18, 20, 23, 19, 21, 20]
        )
        self._cpu_history: collections.deque[int] = collections.deque(initial_history, maxlen=24)
        self._start_time = time.time()
        self._sim_services: dict[str, bool] = {
            "hotspot": False,
            "docker": True,
            "sshd": True,
            "samba": False,
            "shairport-sync": True,
            "pihole-FTL": True,
            "homeassistant": False,
        }
        self._sim_volume = 64
        self._sim_muted = False
        self._sim_media = {
            "state": "PLAYING",
            "source": "AIRPLAY // SHAIRPORT",
            "title": "MIDNIGHT TELEMETRY",
            "artist": "SYNTHETIC ARCHIVE",
            "position_pct": 42,
        }
        self._last_action = {"status": "READY", "timestamp": time.strftime("%H:%M:%S")}

        # Locks are deliberately split so slow subprocess work can never block UI sync:
        #   _lock         -> micro critical sections only (cpu history, sim state)
        #   _action_lock  -> serializes service/volume/media actions (may run subprocesses)
        #   _cache_lock   -> guards the slow/fast telemetry caches
        self._action_lock = threading.Lock()
        self._cache_lock = threading.Lock()
        self._fast_cache: tuple[float, dict[str, Any]] | None = None
        self._slow_cache: tuple[float, dict[str, Any]] | None = None
        self._ota_cache: tuple[float, dict[str, Any]] | None = None
        self._wake = threading.Event()
        self._sampler_running = False
        self._ota_dirty = False

    # ------------------------------------------------------------------ UI state
    def get_ui_state(self) -> dict[str, Any]:
        return {
            **UI.get(),
            "synced_displays": max(BROKER.client_count(), 1),
            "tts_engine": TTS.backend_name(),
            "last_spoken": TTS.last_spoken,
        }

    def update_ui_state(self, patch: dict[str, Any], source: str = "web", seq: int = 0) -> dict[str, Any]:
        snap, changed = UI.apply(patch, origin=source, seq=seq)
        if "tts_enabled" in patch and isinstance(patch["tts_enabled"], bool):
            TTS.enabled = snap["tts_enabled"]
        out = {
            **snap,
            "source": source,
            "synced_displays": max(BROKER.client_count(), 1),
            "tts_engine": TTS.backend_name(),
        }
        if changed:  # no-op patches never produce events (prevents echo storms / reverts)
            BROKER.publish("ui_sync", out)
        return out

    def mark_dirty(self, ota: bool = False) -> None:
        """Request a refresh. With the sampler alive the stale cache keeps serving (handlers never
        block) while the sampler refreshes + pushes immediately; without it we invalidate."""
        with self._cache_lock:
            if self._sampler_running:
                if ota:
                    self._ota_dirty = True
            else:
                self._slow_cache = None
                if ota:
                    self._ota_cache = None
        self._wake.set()

    def on_event(self, event: str, data: dict[str, Any]) -> None:
        if event == "state_dirty":
            self.mark_dirty(ota=str(data.get("reason", "")).startswith("ota"))

    def _broadcast_state_change(self, event: str, payload: dict[str, Any]) -> None:
        BROKER.publish(event, payload)

    def _read_cpu_percent_linux(self) -> float:
        try:
            with open("/proc/stat", "r", encoding="utf-8") as fh:
                parts = fh.readline().split()
            values = [int(x) for x in parts[1:]]
            idle = values[3] + (values[4] if len(values) > 4 else 0)
            total = sum(values)
            if self._prev_cpu is None:
                self._prev_cpu = (idle, total)
                return 12.0
            prev_idle, prev_total = self._prev_cpu
            self._prev_cpu = (idle, total)
            delta_total = max(total - prev_total, 1)
            delta_idle = max(idle - prev_idle, 0)
            return round((1.0 - (delta_idle / delta_total)) * 100.0, 1)
        except OSError:
            return 0.0

    def _read_temp_linux(self) -> float:
        thermal = Path("/sys/class/thermal/thermal_zone0/temp")
        if thermal.exists():
            try:
                return round(int(thermal.read_text(encoding="utf-8").strip()) / 1000.0, 1)
            except (OSError, ValueError):
                pass
        return 0.0

    def _read_memory_linux(self) -> dict[str, Any]:
        info: dict[str, int] = {}
        try:
            with open("/proc/meminfo", "r", encoding="utf-8") as fh:
                for line in fh:
                    key, rest = line.split(":", 1)
                    info[key.strip()] = int(rest.strip().split()[0])
        except OSError:
            return {"used_mb": 0, "total_mb": 924, "percent": 0, "zram_mb": 0}

        total_kb = info.get("MemTotal", 946176)
        avail_kb = info.get("MemAvailable", info.get("MemFree", 0))
        used_kb = max(total_kb - avail_kb, 0)
        swap_total = info.get("SwapTotal", 0)
        swap_free = info.get("SwapFree", 0)
        zram_used_mb = round(max(swap_total - swap_free, 0) / 1024)
        total_mb = round(total_kb / 1024)
        used_mb = round(used_kb / 1024)
        pct = round((used_kb / max(total_kb, 1)) * 100)
        return {
            "used_mb": used_mb,
            "total_mb": total_mb,
            "percent": pct,
            "zram_mb": zram_used_mb,
        }

    def _read_storage(self) -> dict[str, Any]:
        target = "/" if IS_LINUX else str(BASE_DIR)
        try:
            usage = shutil.disk_usage(target)
            used_gb = round(usage.used / (1024**3), 1)
            total_gb = round(usage.total / (1024**3), 1)
            pct = round((usage.used / max(usage.total, 1)) * 100)
            return {"used_gb": used_gb, "total_gb": total_gb, "percent": pct}
        except OSError:
            return {"used_gb": 4.2, "total_gb": 32.0, "percent": 13}

    def _read_uptime_linux(self) -> int:
        try:
            return int(float(Path("/proc/uptime").read_text(encoding="utf-8").split()[0]))
        except (OSError, ValueError):
            return int(time.time() - self._start_time)

    def _read_ip(self) -> str:
        try:
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
                s.connect(("8.8.8.8", 80))
                return s.getsockname()[0]
        except OSError:
            if IS_LINUX and Path("/run/dotcore-hotspot/hostapd.pid").exists():
                return "10.42.0.1"
            return "127.0.0.1"

    def _read_wifi_ssid_linux(self) -> str:
        if Path("/run/dotcore-hotspot/hostapd.pid").exists():
            return "HOTSPOT AP // 10.42.0.1"
        if shutil.which("iwgetid"):
            try:
                out = subprocess.check_output(["iwgetid", "-r"], text=True, timeout=1.5).strip()
                if out:
                    return out.upper()
            except (subprocess.SubprocessError, OSError):
                pass
        return "ETH0 // LAN"

    def _read_volume(self) -> tuple[int, bool]:
        if IS_LINUX and shutil.which("wpctl"):
            try:
                out = subprocess.check_output(
                    ["wpctl", "get-volume", "@DEFAULT_AUDIO_SINK@"], text=True, timeout=1.5
                )
                parts = out.strip().split()
                vol = int(round(float(parts[1]) * 100))
                muted = "[MUTED]" in out
                return vol, muted
            except (subprocess.SubprocessError, ValueError, IndexError, OSError):
                pass
        return self._sim_volume, self._sim_muted

    def set_volume(self, volume: int | None = None, muted: bool | None = None) -> dict[str, Any]:
        with self._action_lock:
            if volume is not None:
                self._sim_volume = max(0, min(100, int(volume)))
                if IS_LINUX and shutil.which("wpctl"):
                    subprocess.run(
                        ["wpctl", "set-volume", "@DEFAULT_AUDIO_SINK@", f"{self._sim_volume}%"],
                        check=False,
                    )
            if muted is not None:
                self._sim_muted = bool(muted)
                if IS_LINUX and shutil.which("wpctl"):
                    subprocess.run(
                        ["wpctl", "set-mute", "@DEFAULT_AUDIO_SINK@", "1" if self._sim_muted else "0"],
                        check=False,
                    )
            vol, is_muted = self._read_volume()
            status = "MUTED" if is_muted else f"VOL {vol}%"
            self._last_action = {"status": status, "timestamp": time.strftime("%H:%M:%S")}
        self._broadcast_state_change("state_dirty", {"reason": "audio", "status": status})
        return {"volume": vol, "muted": is_muted}

    def _read_media_linux(self) -> dict[str, Any]:
        """Reads live media metadata via playerctl (mpv / AirPlay / MPRIS) with zero mock text."""
        if shutil.which("playerctl"):
            try:
                state = (
                    subprocess.check_output(
                        ["playerctl", "status"], stderr=subprocess.DEVNULL, text=True, timeout=1.0
                    )
                    .strip()
                    .upper()
                )
                meta = subprocess.check_output(
                    ["playerctl", "metadata", "--format", "{{playerName}}||{{title}}||{{artist}}"],
                    stderr=subprocess.DEVNULL,
                    text=True,
                    timeout=1.0,
                ).strip()
                parts = meta.split("||")
                player = (parts[0] if len(parts) > 0 and parts[0] else "PIPEWIRE").upper()
                title = (parts[1] if len(parts) > 1 and parts[1] else "ACTIVE STREAM").upper()
                artist = (parts[2] if len(parts) > 2 and parts[2] else "LOCAL AUDIO").upper()
                return {
                    "state": state or "STOPPED",
                    "source": f"{player} // PIPEWIRE",
                    "title": title,
                    "artist": artist,
                    "position_pct": 0,
                }
            except (subprocess.SubprocessError, OSError):
                pass
        return {
            "state": "IDLE",
            "source": "AUDIO // PIPEWIRE",
            "title": "NO ACTIVE STREAM",
            "artist": "AIRPLAY / MPV READY",
            "position_pct": 0,
        }

    def media_action(self, action: str) -> dict[str, Any]:
        with self._action_lock:
            if IS_LINUX and shutil.which("playerctl"):
                cmd_map = {
                    "toggle": "play-pause",
                    "next": "next",
                    "prev": "previous",
                    "stop": "stop",
                }
                if action in cmd_map:
                    subprocess.run(["playerctl", cmd_map[action]], check=False)
            else:
                tracks = [
                    ("MIDNIGHT TELEMETRY", "SYNTHETIC ARCHIVE"),
                    ("DOT MATRIX PULSE", "MONO SIGNAL"),
                    ("ALPINE COLD BOOT", "KERNEL 6.6 LTS"),
                ]
                if action == "toggle":
                    self._sim_media["state"] = (
                        "PAUSED" if self._sim_media["state"] == "PLAYING" else "PLAYING"
                    )
                elif action in ("next", "prev"):
                    idx = next(
                        (i for i, t in enumerate(tracks) if t[0] == self._sim_media["title"]), 0
                    )
                    step = 1 if action == "next" else -1
                    nxt = tracks[(idx + step) % len(tracks)]
                    self._sim_media["title"], self._sim_media["artist"] = nxt
                    self._sim_media["position_pct"] = 0
                    self._sim_media["state"] = "PLAYING"
            status = f"MEDIA // {action.upper()}"
            self._last_action = {"status": status, "timestamp": time.strftime("%H:%M:%S")}
            media_copy = dict(self._sim_media)
        self._broadcast_state_change("state_dirty", {"reason": "media", "status": status})
        return media_copy

    def _service_running_linux(self, svc: dict[str, Any]) -> bool:
        unit = svc["unit"]
        svc_type = svc.get("type", "openrc")
        if svc_type == "hotspot":
            hotspot_bin = shutil.which("dotcore-hotspot") or "/usr/local/bin/dotcore-hotspot"
            if Path(hotspot_bin).exists():
                res = subprocess.run(
                    [hotspot_bin, "status"],
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    check=False,
                )
                return res.returncode == 0
            return False
        if svc_type == "openrc" and shutil.which("rc-service"):
            res = subprocess.run(
                ["rc-service", unit, "status"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=False,
            )
            return res.returncode == 0
        if svc_type == "docker_container" and shutil.which("docker"):
            try:
                out = subprocess.check_output(
                    ["docker", "inspect", "-f", "{{.State.Running}}", unit],
                    stderr=subprocess.DEVNULL,
                    text=True,
                    timeout=2,
                ).strip()
                return out == "true"
            except (subprocess.SubprocessError, OSError):
                return False
        return False

    def get_services(self, config: dict[str, Any]) -> list[dict[str, Any]]:
        result = []
        for svc in config.get("services", []):
            if IS_ALPINE:
                active = self._service_running_linux(svc)
            else:
                active = self._sim_services.get(svc["id"], False)
            result.append({**svc, "active": active})
        return result

    def toggle_service(
        self, config: dict[str, Any], svc_id: str, target_state: bool | None = None
    ) -> dict[str, Any]:
        svc = next((s for s in config.get("services", []) if s["id"] == svc_id), None)
        if not svc:
            return {"ok": False, "error": f"UNKNOWN SERVICE: {svc_id}"}

        with self._action_lock:
            if IS_ALPINE:
                currently_active = self._service_running_linux(svc)
                desired = (not currently_active) if target_state is None else target_state
                action = "start" if desired else "stop"
                unit = svc["unit"]
                if svc.get("type") == "hotspot":
                    hotspot_bin = shutil.which("dotcore-hotspot") or "/usr/local/bin/dotcore-hotspot"
                    res = subprocess.run([hotspot_bin, action], check=False)
                    ok = res.returncode == 0
                elif svc.get("type") == "openrc" and shutil.which("rc-service"):
                    res = subprocess.run(["rc-service", unit, action], check=False)
                    ok = res.returncode == 0
                elif svc.get("type") == "docker_container" and shutil.which("docker"):
                    res = subprocess.run(["docker", action, unit], check=False)
                    ok = res.returncode == 0
                else:
                    ok = False
                new_state = self._service_running_linux(svc)
            else:
                cur = self._sim_services.get(svc_id, False)
                new_state = (not cur) if target_state is None else target_state
                self._sim_services[svc_id] = new_state
                ok = True

            state_txt = "STARTED" if new_state else "STOPPED"
            status = f"{svc['label']} {state_txt}"
            self._last_action = {"status": status, "timestamp": time.strftime("%H:%M:%S")}

        spoken_text = f"{svc['label']} {'activado' if new_state else 'detenido'}"
        tts_res = TTS.speak(spoken_text)
        self._broadcast_state_change(
            "state_dirty", {"reason": "service", "status": status, "tts": tts_res}
        )
        return {"ok": ok, "id": svc_id, "active": new_state, "message": state_txt, "tts": tts_res}

    def launch_app(self, config: dict[str, Any], app_id: str, target: str = "both") -> dict[str, Any]:
        app = next((a for a in config.get("apps", []) if a["id"] == app_id), None)
        if not app:
            return {"ok": False, "error": f"UNKNOWN APP: {app_id}"}

        target = target if target in ("both", "hdmi", "web") else "both"
        launch_hdmi = target in ("both", "hdmi")

        # Trigger synchronized GPU-composited launch transition across HDMI + web displays
        if launch_hdmi:
            BROKER.publish(
                "launch_transition",
                {"id": app_id, "name": app["name"], "subtitle": app.get("subtitle", "WAYLAND SURFACE")},
            )

        cmd = app.get("command", [])
        if not launch_hdmi:
            msg = f"WEB OPEN // {app['name']}"
            ok = True
        elif IS_LINUX and cmd and shutil.which(cmd[0]):
            try:
                spawn_in_wayland(cmd)
                msg = f"LAUNCHED {app['name']} ({target.upper()})"
                ok = True
            except OSError as exc:
                msg = f"ERROR: {exc}"
                ok = False
        else:
            msg = f"PREVIEW LAUNCH // {app['name']}"
            ok = True

        with self._lock:
            self._last_action = {"status": msg, "timestamp": time.strftime("%H:%M:%S")}

        tts_res = TTS.speak(f"Abriendo {app['name']}")
        self._broadcast_state_change(
            "state_dirty", {"reason": "app", "status": msg, "tts": tts_res}
        )
        return {
            "ok": ok,
            "id": app_id,
            "target": target,
            "web_mode": app.get("web_mode", "screen"),
            "web_port": app.get("web_port"),
            "web_path": app.get("web_path", "/"),
            "url": app.get("url"),
            "message": msg,
            "tts": tts_res,
        }

    def run_script(self, config: dict[str, Any], script_id: str) -> dict[str, Any]:
        script = next((s for s in config.get("custom_scripts", []) if s["id"] == script_id), None)
        if not script:
            return {"ok": False, "error": f"UNKNOWN SCRIPT: {script_id}"}

        cmd = script.get("command", [])
        if IS_ALPINE and cmd and shutil.which(cmd[0]):
            try:
                subprocess.Popen(
                    cmd,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    start_new_session=True,
                )
                msg = f"EXEC {script['name']}"
                ok = True
            except OSError as exc:
                msg = f"ERROR: {exc}"
                ok = False
        else:
            msg = f"SIMULATED // {script['name']}"
            ok = True

        with self._lock:
            self._last_action = {"status": msg, "timestamp": time.strftime("%H:%M:%S")}

        tts_res = TTS.speak(f"Ejecutando {script['name']}")
        self._broadcast_state_change(
            "state_dirty", {"reason": "script", "status": msg, "tts": tts_res}
        )
        return {"ok": ok, "id": script_id, "message": msg, "tts": tts_res}

    def power_action(self, action: str) -> dict[str, Any]:
        if action not in ("reboot", "poweroff"):
            return {"ok": False, "error": "INVALID POWER ACTION"}
        if IS_ALPINE:
            subprocess.Popen([action], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            msg = f"SYSTEM {action.upper()}"
        else:
            msg = f"PREVIEW // {action.upper()} REQUESTED"
        with self._lock:
            self._last_action = {"status": msg, "timestamp": time.strftime("%H:%M:%S")}
        tts_res = TTS.speak("Reiniciando sistema" if action == "reboot" else "Apagando sistema")
        self._broadcast_state_change(
            "state_dirty", {"reason": "power", "status": msg, "tts": tts_res}
        )
        return {"ok": True, "message": msg, "tts": tts_res}

    def execute_voice_command(self, config: dict[str, Any], raw_text: str) -> dict[str, Any]:
        """Natural Spanish/English command router with TTS feedback & live screen mirror."""
        cmd = raw_text.strip().lower()
        if not cmd:
            return {"ok": False, "message": "EMPTY COMMAND"}

        # 1. System status readout
        if any(k in cmd for k in ("estado", "status", "resumen", "temperatura", "cpu", "ram")):
            snap = self.snapshot(config)
            active_svcs = sum(1 for s in snap["services"] if s["active"])
            report = (
                f"Sistema en línea. CPU al {int(round(snap['cpu']['percent']))} por ciento, "
                f"temperatura {snap['cpu']['temp_c']} grados, memoria al {snap['memory']['percent']} por ciento, "
                f"y {active_svcs} servicios activos."
            )
            tts_res = TTS.speak(report, force=True)
            self._broadcast_state_change("tts_speak", tts_res)
            return {"ok": True, "message": "STATUS ANNOUNCED", "tts": tts_res}

        # 1.5 OTA Updates & Instant Recovery voice commands (must run before generic view matching)
        if any(k in cmd for k in ("buscar actualizaci", "check update", "hay actualizaci")):
            return OTA.check()
        if any(k in cmd for k in ("actualizar sistema", "instalar actualizaci", "update system", "ota update")):
            return OTA.update()
        if any(k in cmd for k in ("recuperar", "rollback", "version anterior", "versión anterior")):
            return OTA.rollback()

        # 2. Theme switching (mirrors immediately on HDMI + web!)
        if any(k in cmd for k in ("modo claro", "light mode", "claro", "blanco")):
            self.update_ui_state({"theme": "light"}, source="command")
            tts_res = TTS.speak("Modo claro activado")
            self._broadcast_state_change("tts_speak", tts_res)
            return {"ok": True, "message": "THEME // LIGHT", "tts": tts_res}
        if any(k in cmd for k in ("modo oscuro", "dark mode", "oscuro", "negro")):
            self.update_ui_state({"theme": "dark"}, source="command")
            tts_res = TTS.speak("Modo oscuro activado")
            self._broadcast_state_change("tts_speak", tts_res)
            return {"ok": True, "message": "THEME // DARK", "tts": tts_res}

        # 3. View navigation (mirrors immediately on HDMI + web!)
        view_map = {
            "overview": ("inicio", "overview", "principal", "bento", "home"),
            "apps": ("apps", "aplicaciones", "programas"),
            "services": ("servicios", "services", "servidor", "daemons"),
            "system": ("sistema", "system", "ajustes", "configuracion", "configuración"),
        }
        for view_name, keywords in view_map.items():
            if any(k in cmd for k in keywords) and not any(
                verb in cmd for verb in ("abrir ", "lanza", "open ", "activar", "desactivar")
            ):
                self.update_ui_state({"view": view_name}, source="command")
                tts_res = TTS.speak(f"Vista {view_name}")
                self._broadcast_state_change("tts_speak", tts_res)
                return {"ok": True, "message": f"VIEW // {view_name.upper()}", "tts": tts_res}

        # 4. Launch apps by name/id
        for app in config.get("apps", []):
            if app["id"].lower() in cmd or app["name"].lower() in cmd:
                return self.launch_app(config, app["id"])

        # 5. Toggle services by name/id
        for svc in config.get("services", []):
            if svc["id"].lower() in cmd or svc["label"].lower() in cmd or svc["unit"].lower() in cmd:
                if any(k in cmd for k in ("apagar", "detener", "desactivar", "stop", "off")):
                    return self.toggle_service(config, svc["id"], target_state=False)
                if any(k in cmd for k in ("encender", "iniciar", "activar", "start", "on")):
                    return self.toggle_service(config, svc["id"], target_state=True)
                return self.toggle_service(config, svc["id"])

        # 6. Audio / Media
        if any(k in cmd for k in ("silencio", "mute", "mutear")):
            self.set_volume(muted=True)
            return {"ok": True, "message": "AUDIO MUTED"}
        if any(k in cmd for k in ("subir volumen", "volumen arriba")):
            vol, _ = self._read_volume()
            self.set_volume(volume=min(100, vol + 15), muted=False)
            tts_res = TTS.speak(f"Volumen al {min(100, vol + 15)} por ciento")
            self._broadcast_state_change("tts_speak", tts_res)
            return {"ok": True, "message": "VOLUME UP", "tts": tts_res}
        if any(k in cmd for k in ("bajar volumen", "volumen abajo")):
            vol, _ = self._read_volume()
            self.set_volume(volume=max(0, vol - 15), muted=False)
            tts_res = TTS.speak(f"Volumen al {max(0, vol - 15)} por ciento")
            self._broadcast_state_change("tts_speak", tts_res)
            return {"ok": True, "message": "VOLUME DOWN", "tts": tts_res}
        if any(k in cmd for k in ("pausa", "play", "reproducir")):
            self.media_action("toggle")
            return {"ok": True, "message": "MEDIA TOGGLED"}

        # 7. Fallback: speak text directly via TTS
        tts_res = TTS.speak(raw_text, force=True)
        self._broadcast_state_change("tts_speak", tts_res)
        return {"ok": True, "message": "TTS SPOKEN", "tts": tts_res}

    # ------------------------------------------------------------------ telemetry
    FAST_TTL = 0.8   # cpu/mem/temp are cheap /proc reads; share one sample between callers
    SLOW_TTL = 3.0   # subprocess-backed probes (services, audio, media, wifi) + disk
    OTA_TTL = 20.0   # `dotcore-ota status` spawns python: keep it rare

    def _collect_fast(self) -> dict[str, Any]:
        """Cheap telemetry. Never runs subprocesses."""
        now = time.time()
        with self._cache_lock:
            if self._fast_cache and now - self._fast_cache[0] < self.FAST_TTL:
                return self._fast_cache[1]

        t = now
        if IS_LINUX:
            cpu = self._read_cpu_percent_linux()
            temp_c = self._read_temp_linux() or 46.2
            mem = self._read_memory_linux()
            uptime_s = self._read_uptime_linux()
            mode = "ALPINE LIVE" if IS_ALPINE else "LINUX HOST"
        else:
            wave = math.sin(t / 4.0) * 6.5 + math.cos(t / 9.0) * 3.5
            active_svcs = sum(1 for v in self._sim_services.values() if v)
            cpu = round(max(4.0, min(96.0, 16.0 + active_svcs * 2.4 + wave)), 1)
            temp_c = round(43.5 + (cpu * 0.19), 1)
            used_mb = int(148 + active_svcs * 34 + wave * 3)
            mem = {
                "used_mb": used_mb,
                "total_mb": 924,
                "percent": round((used_mb / 924) * 100),
                "zram_mb": 42 if active_svcs >= 4 else 16,
            }
            uptime_s = int(t - self._start_time) + 14820
            mode = "PREVIEW MODE"

        with self._lock:  # micro critical section: history + simulated media only
            self._cpu_history.append(int(round(cpu)))
            history = list(self._cpu_history)
            sim_media = None
            if not IS_LINUX:
                if self._sim_media["state"] == "PLAYING":
                    self._sim_media["position_pct"] = (self._sim_media["position_pct"] + 1) % 100
                sim_media = dict(self._sim_media)

        hours, rem = divmod(uptime_s, 3600)
        mins, _ = divmod(rem, 60)
        fast = {
            "runtime_mode": mode,
            "time": {
                "hhmm": time.strftime("%H:%M"),
                "seconds": time.strftime("%S"),
                "date": time.strftime("%a %d %b %Y").upper(),
            },
            "cpu": {"percent": cpu, "temp_c": temp_c, "cores": 4, "freq_ghz": 1.4, "history": history},
            "memory": mem,
            "uptime": f"{hours:02d}H {mins:02d}M",
            "_sim_media": sim_media,
        }
        with self._cache_lock:
            self._fast_cache = (time.time(), fast)
        return fast

    def _collect_slow(self, config: dict[str, Any]) -> dict[str, Any]:
        """Subprocess-backed probes. May block for seconds on a Pi: NEVER call while holding a lock."""
        try:
            vol, muted = self._read_volume()
        except Exception:  # noqa: BLE001
            vol, muted = self._sim_volume, self._sim_muted
        try:
            ip_addr = self._read_ip()
        except Exception:  # noqa: BLE001
            ip_addr = "10.42.0.1" if IS_LINUX else "127.0.0.1"
        try:
            link = self._read_wifi_ssid_linux() if IS_LINUX else "WIFI 5GHZ // -52DBM"
        except Exception:  # noqa: BLE001
            link = "LOCAL"
        try:
            media = self._read_media_linux() if IS_LINUX else None
        except Exception:  # noqa: BLE001
            media = None
        try:
            storage = self._read_storage()
        except Exception:  # noqa: BLE001
            storage = {"used_gb": 0.0, "total_gb": 32.0, "percent": 0}
        try:
            services = self.get_services(config)
        except Exception:  # noqa: BLE001
            services = []
        try:
            wifi = WIFI.status()
        except Exception:  # noqa: BLE001
            wifi = {"ok": False, "sta": {"connected": False}, "hotspot": {"active": False, "mode": "OFF"}}
        return {
            "network": {
                "ip": ip_addr,
                "link": link,
                "connected": True,
            },
            "audio": {"volume": vol, "muted": muted},
            "media": media,
            "storage": storage,
            "services": services,
            "wifi": wifi,
        }

    def _default_slow(self, config: dict[str, Any]) -> dict[str, Any]:
        """Instant non-blocking placeholder used only during the first ~1s before sampler finishes."""
        return {
            "network": {"ip": "10.42.0.1" if IS_LINUX else "127.0.0.1", "link": "SYNCING...", "connected": True},
            "audio": {"volume": self._sim_volume, "muted": self._sim_muted},
            "media": None,
            "storage": self._read_storage(),
            "services": [
                {
                    "id": s["id"],
                    "label": s["label"],
                    "unit": s["unit"],
                    "detail": s.get("detail", ""),
                    "active": False,
                }
                for s in config.get("services", [])
            ],
            "wifi": {
                "ok": True,
                "sta": {"connected": False, "ssid": "", "ip": "", "channel": 0, "band": "", "signal_dbm": 0, "iface": "wlan0"},
                "hotspot": {"active": False, "mode": "SYNCING", "iface": "wlan0", "ssid": "DotCore-OS", "ip": "10.42.0.1", "channel": 6, "band": "2.4GHz", "nat": True, "concurrent": True, "has_usb_wifi": False},
                "saved_ssid": "",
            },
        }

    def _get_slow(self, config: dict[str, Any]) -> dict[str, Any]:
        now = time.time()
        with self._cache_lock:
            cached = self._slow_cache
            ota_cached = self._ota_cache
        # When the background sampler is running, request handlers NEVER block on subprocesses.
        if self._sampler_running:
            slow_data = cached[1] if cached is not None else self._default_slow(config)
            ota_data = ota_cached[1] if ota_cached is not None else {"ok": True, "current": "...", "snapshots": []}
            return {**slow_data, "ota": ota_data}

        # Direct in-process / unit-test mode (no sampler thread)
        if cached is None or now - cached[0] > 5.0:
            fresh = self._collect_slow(config)
            with self._cache_lock:
                self._slow_cache = (time.time(), fresh)
            cached = self._slow_cache
        if ota_cached is None:
            ota_val = OTA.status()
            with self._cache_lock:
                self._ota_cache = (time.time(), ota_val)
            ota_cached = self._ota_cache
        return {**cached[1], "ota": ota_cached[1]}

    def snapshot(self, config: dict[str, Any]) -> dict[str, Any]:
        fast = self._collect_fast()
        slow = self._get_slow(config)
        media = slow["media"] if slow["media"] is not None else (fast["_sim_media"] or dict(self._sim_media))
        return {
            "runtime_mode": fast["runtime_mode"],
            "device": config.get("device", {}),
            "ui": {
                **UI.get(),
                "synced_displays": max(BROKER.client_count(), 1),
                "tts_engine": TTS.backend_name(),
                "last_spoken": TTS.last_spoken,
            },
            "time": fast["time"],
            "cpu": fast["cpu"],
            "memory": fast["memory"],
            "storage": slow["storage"],
            "network": slow["network"],
            "audio": slow["audio"],
            "media": media,
            "uptime": fast["uptime"],
            "services": slow["services"],
            "apps": config.get("apps", []),
            "custom_scripts": config.get("custom_scripts", []),
            "ota": slow["ota"],
            "wifi": slow.get("wifi"),
            "last_action": dict(self._last_action),
        }

    def run_sampler(self) -> None:
        """Background thread: refreshes slow probes and PUSHES telemetry over SSE (no client polling)."""
        self._sampler_running = True
        self._wake.set()  # populate real telemetry immediately on startup
        while True:
            woke = self._wake.wait(timeout=1.0)
            self._wake.clear()
            try:
                config = load_config()
                now = time.time()
                with self._cache_lock:
                    slow_age = now - self._slow_cache[0] if self._slow_cache else 1e9
                    ota_age = now - self._ota_cache[0] if self._ota_cache else 1e9
                if woke or slow_age >= self.SLOW_TTL:
                    fresh = self._collect_slow(config)
                    with self._cache_lock:
                        self._slow_cache = (time.time(), fresh)
                if ota_age >= self.OTA_TTL or self._ota_dirty:
                    self._ota_dirty = False
                    try:
                        ota_val = OTA.status()
                    except Exception:  # noqa: BLE001
                        ota_val = {"ok": False, "current": "---", "snapshots": []}
                    with self._cache_lock:
                        self._ota_cache = (time.time(), ota_val)
                if BROKER.client_count() > 0:
                    BROKER.publish("telemetry", self.snapshot(config))
            except Exception as exc:  # noqa: BLE001 - sampler must survive any probe failure
                print(f"[DOTCORE-OS] sampler error: {exc}", flush=True)
                time.sleep(1.0)


COLLECTOR = TelemetryCollector()
BROKER.add_hook(COLLECTOR.on_event)


class LauncherHandler(SimpleHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def __init__(self, *args: Any, **kwargs: Any) -> None:
        super().__init__(*args, directory=str(WEB_DIR), **kwargs)

    def setup(self) -> None:
        super().setup()
        try:  # push small SSE/JSON frames immediately (no Nagle batching => lower latency)
            self.connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            self.connection.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
        except OSError:
            pass

    def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
        pass

    def end_headers(self) -> None:
        # Prevent stale browser/WebKitGTK cache mismatch between index.html and app.js after OTA
        buf = getattr(self, "_headers_buffer", ())
        has_cc = any(isinstance(h, bytes) and b"cache-control:" in h.lower() for h in buf)
        if not has_cc:
            self.send_header("Cache-Control", "no-cache, must-revalidate")
        super().end_headers()

    def _send_json(self, payload: dict[str, Any], status: int = HTTPStatus.OK) -> None:
        raw = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(raw)

    def _read_json_body(self) -> dict[str, Any]:
        length = int(self.headers.get("Content-Length", "0"))
        if length <= 0:
            return {}
        raw = self.rfile.read(length)
        try:
            return json.loads(raw.decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            return {}

    def _serve_sse(self) -> None:
        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "keep-alive")
        self.send_header("X-Accel-Buffering", "no")
        self.end_headers()
        self.close_connection = True

        q = BROKER.subscribe()
        try:
            self.wfile.write(b"retry: 1000\n\n")
            self.wfile.flush()
            # Full state goes ONLY to the connecting client (never broadcast: that used to make every
            # other display re-apply state and could roll back in-flight changes).
            BROKER.send(q, "state", COLLECTOR.snapshot(load_config()))
            BROKER.publish("presence", {"synced_displays": BROKER.client_count()})
            while True:
                try:
                    msg = q.get(timeout=15)
                    self.wfile.write(msg.encode("utf-8"))
                    self.wfile.flush()
                except queue.Empty:
                    self.wfile.write(b": keepalive\n\n")
                    self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError, OSError):
            pass
        except Exception as exc:  # noqa: BLE001
            print(f"[DOTCORE-OS] sse stream error: {exc}", flush=True)
        finally:
            BROKER.unsubscribe(q)
            BROKER.publish("presence", {"synced_displays": max(BROKER.client_count(), 1)})

    def do_GET(self) -> None:  # noqa: N802
        parsed = urlparse(self.path)
        if parsed.path == "/api/state":
            try:
                self._send_json(COLLECTOR.snapshot(load_config()))
            except Exception as exc:  # noqa: BLE001
                print(f"[DOTCORE-OS] /api/state error: {exc}", flush=True)
                self._send_json({"ok": False, "error": str(exc)}, HTTPStatus.INTERNAL_SERVER_ERROR)
            return
        if parsed.path == "/api/events":
            self._serve_sse()
            return
        if parsed.path == "/api/ota/status":
            self._send_json(OTA.status())
            return
        if parsed.path == "/api/wifi/status":
            self._send_json(WIFI.status())
            return
        if parsed.path == "/api/wifi/scan":
            self._send_json(WIFI.scan())
            return
        if parsed.path == "/api/terminal/status":
            self._send_json(TERM.status())
            return
        if parsed.path == "/api/screen/status":
            self._send_json(SCREEN.status())
            return
        if parsed.path in ("/api/files/list", "/api/files/download", "/api/screen/frame"):
            auth_token = self.headers.get("X-DotCore-Token") or ""
            if not AUTH.is_valid(auth_token):
                self._send_json(
                    {"ok": False, "auth_required": True, "error": "PASSWORD REQUIRED"},
                    HTTPStatus.UNAUTHORIZED,
                )
                return
            qs = parse_qs(parsed.query)
            if parsed.path == "/api/files/list":
                rel = qs.get("path", [""])[0]
                res = FILES.list_dir(rel)
                self._send_json(res, HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST)
                return
            if parsed.path == "/api/files/download":
                rel = qs.get("path", [""])[0]
                ok, payload, fname = FILES.read_file(rel)
                if not ok or not isinstance(payload, bytes):
                    self._send_json({"ok": False, "error": str(payload)}, HTTPStatus.BAD_REQUEST)
                    return
                self.send_response(HTTPStatus.OK)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Disposition", f'attachment; filename="{fname}"')
                self.send_header("Content-Length", str(len(payload)))
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                self.wfile.write(payload)
                return
            if parsed.path == "/api/screen/frame":
                ok, img_bytes, ctype = SCREEN.capture_frame()
                if not ok:
                    self._send_json({"ok": False, "error": "CAPTURE FAILED"}, HTTPStatus.INTERNAL_SERVER_ERROR)
                    return
                self.send_response(HTTPStatus.OK)
                self.send_header("Content-Type", ctype)
                self.send_header("Content-Length", str(len(img_bytes)))
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                self.wfile.write(img_bytes)
                return
        if parsed.path == "/api/health":
            self._send_json(
                {
                    "ok": True,
                    "alpine": IS_ALPINE,
                    "synced_displays": BROKER.client_count(),
                    "tts_engine": TTS.backend_name(),
                }
            )
            return
        super().do_GET()

    def do_POST(self) -> None:  # noqa: N802
        parsed = urlparse(self.path)
        body = self._read_json_body()
        config = load_config()
        auth_token = self.headers.get("X-DotCore-Token") or str(body.get("_token", ""))

        if parsed.path == "/api/auth/unlock":
            res = AUTH.verify_and_issue(str(body.get("password", "")))
            self._send_json(res, HTTPStatus.OK if res.get("ok") else HTTPStatus.UNAUTHORIZED)
            return

        if parsed.path == "/api/auth/lock":
            self._send_json(AUTH.lock_all())
            return

        # Require password unlock for administrative / shell / daemon / OTA / power endpoints
        protected_paths = {
            "/api/services/toggle",
            "/api/scripts/run",
            "/api/power",
            "/api/ota/config",
            "/api/ota/update",
            "/api/ota/rollback",
            "/api/wifi/connect",
            "/api/wifi/disconnect",
            "/api/wifi/hotspot",
            "/api/files/upload",
            "/api/files/mkdir",
            "/api/files/delete",
            "/api/terminal/exec",
            "/api/screen/input",
        }
        is_protected_app = parsed.path == "/api/apps/launch" and str(body.get("id")) in ("terminal", "files")
        if (parsed.path in protected_paths or is_protected_app) and not AUTH.is_valid(auth_token):
            self._send_json(
                {"ok": False, "auth_required": True, "error": "PASSWORD REQUIRED"},
                HTTPStatus.UNAUTHORIZED,
            )
            return

        if parsed.path == "/api/ui":
            try:
                seq = int(body.get("seq", 0))
            except (TypeError, ValueError):
                seq = 0
            ui = COLLECTOR.update_ui_state(
                body,
                source=str(body.get("source", "web"))[:64],
                seq=seq,
            )
            self._send_json({"ok": True, "ui": ui})
            return

        if parsed.path == "/api/tts/speak":
            res = TTS.speak(str(body.get("text", "")), force=bool(body.get("force", True)))
            if res.get("ok"):
                BROKER.publish("tts_speak", res)
            self._send_json(res, HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST)
            return

        if parsed.path == "/api/command":
            res = COLLECTOR.execute_voice_command(config, str(body.get("text", "")))
            self._send_json(res, HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST)
            return

        if parsed.path == "/api/services/toggle":
            res = COLLECTOR.toggle_service(config, str(body.get("id", "")))
            self._send_json(res, HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST)
            return

        if parsed.path == "/api/apps/launch":
            res = COLLECTOR.launch_app(
                config,
                str(body.get("id", "")),
                target=str(body.get("target", "both")).lower(),
            )
            self._send_json(res, HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST)
            return

        if parsed.path == "/api/scripts/run":
            res = COLLECTOR.run_script(config, str(body.get("id", "")))
            self._send_json(res, HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST)
            return

        if parsed.path == "/api/audio":
            res = COLLECTOR.set_volume(volume=body.get("volume"), muted=body.get("muted"))
            self._send_json(res)
            return

        if parsed.path == "/api/media":
            res = COLLECTOR.media_action(str(body.get("action", "toggle")))
            self._send_json(res)
            return

        if parsed.path == "/api/power":
            res = COLLECTOR.power_action(str(body.get("action", "")))
            self._send_json(res, HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST)
            return

        if parsed.path == "/api/ota/config":
            res = OTA.save_config(body)
            self._send_json(res, HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST)
            return

        if parsed.path == "/api/ota/check":
            res = OTA.check()
            self._send_json(res, HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST)
            return

        if parsed.path == "/api/ota/update":
            res = OTA.update()
            self._send_json(res, HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST)
            return

        if parsed.path == "/api/ota/rollback":
            res = OTA.rollback(body.get("id"))
            self._send_json(res, HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST)
            return

        if parsed.path == "/api/wifi/scan":
            res = WIFI.scan()
            self._send_json(res, HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST)
            return

        if parsed.path == "/api/wifi/connect":
            res = WIFI.connect(
                ssid=str(body.get("ssid", "")),
                password=str(body.get("password", "")),
                keep_hotspot=bool(body.get("keep_hotspot", True)),
            )
            self._send_json(res, HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST)
            return

        if parsed.path == "/api/wifi/disconnect":
            res = WIFI.disconnect()
            self._send_json(res, HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST)
            return

        if parsed.path == "/api/wifi/hotspot":
            res = WIFI.save_hotspot_config(body)
            self._send_json(res, HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST)
            return

        if parsed.path == "/api/files/upload":
            res = FILES.upload_file(
                str(body.get("path", "")),
                str(body.get("filename", "")),
                str(body.get("content_b64", "")),
            )
            self._send_json(res, HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST)
            return

        if parsed.path == "/api/files/mkdir":
            res = FILES.mkdir(str(body.get("path", "")), str(body.get("name", "")))
            self._send_json(res, HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST)
            return

        if parsed.path == "/api/files/delete":
            res = FILES.delete(str(body.get("path", "")))
            self._send_json(res, HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST)
            return

        if parsed.path == "/api/terminal/exec":
            res = TERM.execute(str(body.get("command", "")))
            self._send_json(res, HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST)
            return

        if parsed.path == "/api/screen/input":
            res = SCREEN.send_input(str(body.get("action", "")), str(body.get("text", "")))
            self._send_json(res, HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST)
            return

        self._send_json({"ok": False, "error": "NOT FOUND"}, HTTPStatus.NOT_FOUND)


class DotCoreHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True


def main() -> None:
    parser = argparse.ArgumentParser(description="DotCore OS Alpine Bento Launcher Server")
    parser.add_argument("--host", default="0.0.0.0", help="Bind address (default: 0.0.0.0)")
    parser.add_argument("--port", type=int, default=8080, help="HTTP port (default: 8080)")
    args = parser.parse_args()

    sampler = threading.Thread(
        target=COLLECTOR.run_sampler,
        name="dotcore-telemetry-sampler",
        daemon=True,
    )
    sampler.start()

    server = DotCoreHTTPServer((args.host, args.port), LauncherHandler)
    print(f"[DOTCORE-OS] Launcher listening on http://{args.host}:{args.port}")
    print(f"[DOTCORE-OS] TTS Engine: {TTS.backend_name()} | Live Mirror SSE: /api/events")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\n[DOTCORE-OS] Shutdown requested.")
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
