#!/bin/sh
# ==============================================================================
# dotcore-ota — Atomic GitHub OTA Updater & Instant Rollback for Alpine Linux
# Supports public & private GitHub repositories, pre-swap validation, fast
# reboot, and automatic boot watchdog recovery if a new release fails to start.
#
# Usage:
#   dotcore-ota status
#   dotcore-ota check
#   dotcore-ota update [--no-reboot]
#   dotcore-ota rollback [release_id]
#   dotcore-ota verify
# ==============================================================================
set -eu

RELEASES_DIR="/opt/dotcore-releases"
CURRENT_LINK="/opt/dotcore-current"
CONFIG_FILE="/etc/dotcore-ota.json"
SECRET_FILE="/etc/dotcore-ota.env"
PENDING_FLAG="/var/lib/dotcore-ota/pending_verify"
PREV_FILE="/var/lib/dotcore-ota/previous_release"
STATE_FILE="/var/lib/dotcore-ota/status.json"

mkdir -p "$RELEASES_DIR" /var/lib/dotcore-ota /tmp/dotcore-ota-stage

# Load optional private GitHub token safely (chmod 600, never printed)
GITHUB_TOKEN=""
if [ -f "$SECRET_FILE" ]; then
  # shellcheck disable=SC1090
  . "$SECRET_FILE"
fi

# Read config values via python3 stdlib (already present on system)
cfg_get() {
  python3 - "$CONFIG_FILE" "$1" "$2" <<'PY'
import json, sys, pathlib
p = pathlib.Path(sys.argv[1])
key, default = sys.argv[2], sys.argv[3]
if not p.exists():
    print(default); sys.exit(0)
try:
    data = json.loads(p.read_text(encoding="utf-8"))
    val = data.get(key, default)
    print("true" if val is True else ("false" if val is False else val))
except Exception:
    print(default)
PY
}

current_release_id() {
  if [ -L "$CURRENT_LINK" ]; then
    basename "$(readlink -f "$CURRENT_LINK")"
  else
    echo "initial"
  fi
}

github_curl() {
  URL="$1"
  if [ -n "${GITHUB_TOKEN:-}" ]; then
    curl -fsSL \
      -H "Accept: application/vnd.github+json" \
      -H "Authorization: Bearer ${GITHUB_TOKEN}" \
      -H "X-GitHub-Api-Version: 2022-11-28" \
      "$URL"
  else
    curl -fsSL \
      -H "Accept: application/vnd.github+json" \
      -H "X-GitHub-Api-Version: 2022-11-28" \
      "$URL"
  fi
}

cmd_check() {
  REPO=$(cfg_get repo "")
  BRANCH=$(cfg_get branch "main")
  CUR=$(current_release_id)

  if [ -z "$REPO" ]; then
    echo '{"ok":false,"error":"NO GITHUB REPO CONFIGURED"}'
    exit 1
  fi

  API_URL="https://api.github.com/repos/${REPO}/commits/${BRANCH}"
  RAW=$(github_curl "$API_URL")

  REMOTE_SHA=$(printf '%s' "$RAW" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("sha","")[:12])')
  REMOTE_MSG=$(printf '%s' "$RAW" | python3 -c 'import json,sys; d=json.load(sys.stdin); print((d.get("commit",{}).get("message","").splitlines() or [""])[0][:80])')
  REMOTE_DATE=$(printf '%s' "$RAW" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("commit",{}).get("committer",{}).get("date",""))')

  UPDATE_AVAIL="false"
  if [ -n "$REMOTE_SHA" ] && [ "$REMOTE_SHA" != "$CUR" ]; then
    UPDATE_AVAIL="true"
  fi

  python3 - "$STATE_FILE" "$CUR" "$REMOTE_SHA" "$REMOTE_MSG" "$REMOTE_DATE" "$UPDATE_AVAIL" <<'PY'
import json, sys, time, pathlib
out = {
  "ok": True,
  "current": sys.argv[2],
  "remote": sys.argv[3],
  "remote_message": sys.argv[4],
  "remote_date": sys.argv[5],
  "update_available": sys.argv[6] == "true",
  "checked_at": time.strftime("%H:%M:%S")
}
pathlib.Path(sys.argv[1]).write_text(json.dumps(out), encoding="utf-8")
print(json.dumps(out))
PY
}

cmd_update() {
  NO_REBOOT="false"
  if [ "${1:-}" = "--no-reboot" ]; then
    NO_REBOOT="true"
  fi

  REPO=$(cfg_get repo "")
  BRANCH=$(cfg_get branch "main")
  AUTO_REBOOT=$(cfg_get auto_reboot "true")
  KEEP=$(cfg_get keep_snapshots "3")
  CUR=$(current_release_id)

  if [ -z "$REPO" ]; then
    echo '{"ok":false,"error":"NO GITHUB REPO CONFIGURED"}'
    exit 1
  fi

  CHECK_JSON=$(cmd_check)
  TARGET_SHA=$(printf '%s' "$CHECK_JSON" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("remote",""))')
  if [ -z "$TARGET_SHA" ]; then
    echo '{"ok":false,"error":"COULD NOT RESOLVE REMOTE SHA"}'
    exit 1
  fi

  STAGE_DIR="/tmp/dotcore-ota-stage/${TARGET_SHA}"
  TAR_FILE="/tmp/dotcore-ota-stage/${TARGET_SHA}.tar.gz"
  rm -rf "$STAGE_DIR" "$TAR_FILE"
  mkdir -p "$STAGE_DIR"

  echo "[OTA] Downloading ${REPO}@${TARGET_SHA}..." >&2
  TAR_URL="https://api.github.com/repos/${REPO}/tarball/${TARGET_SHA}"
  if [ -n "${GITHUB_TOKEN:-}" ]; then
    curl -fsSL -H "Authorization: Bearer ${GITHUB_TOKEN}" "$TAR_URL" -o "$TAR_FILE"
  else
    curl -fsSL "$TAR_URL" -o "$TAR_FILE"
  fi

  tar -xzf "$TAR_FILE" -C "$STAGE_DIR" --strip-components=1

  # Pre-swap integrity verification (prevents ever deploying broken code!)
  if [ ! -f "${STAGE_DIR}/launcher/server.py" ] || [ ! -f "${STAGE_DIR}/launcher/web/index.html" ]; then
    echo '{"ok":false,"error":"INVALID UPDATE ARCHIVE STRUCTURE"}'
    rm -rf "$STAGE_DIR" "$TAR_FILE"
    exit 1
  fi

  python3 -m py_compile "${STAGE_DIR}/launcher/server.py"
  python3 -c "import json; json.load(open('${STAGE_DIR}/launcher/config.json'))"

  # Preserve existing user config.json if present
  if [ -f "${CURRENT_LINK}/launcher/config.json" ]; then
    cp "${CURRENT_LINK}/launcher/config.json" "${STAGE_DIR}/launcher/config.json.prev"
  fi

  NEW_DIR="${RELEASES_DIR}/${TARGET_SHA}"
  rm -rf "$NEW_DIR"
  mv "$STAGE_DIR" "$NEW_DIR"
  rm -f "$TAR_FILE"

  # Record rollback target & arm boot health watchdog before atomic symlink flip
  echo "$CUR" > "$PREV_FILE"
  echo "$TARGET_SHA" > "$PENDING_FLAG"

  # Atomic relative symlink swap inside /opt
  ln -sfn "dotcore-releases/${TARGET_SHA}" "${CURRENT_LINK}.tmp"
  mv -Tf "${CURRENT_LINK}.tmp" "$CURRENT_LINK"
  sync

  # Prune old snapshots beyond KEEP count (never delete current or previous)
  python3 - "$RELEASES_DIR" "$CUR" "$TARGET_SHA" "$KEEP" <<'PY'
import os, pathlib, shutil, sys
rdir = pathlib.Path(sys.argv[1])
protect = {sys.argv[2], sys.argv[3]}
keep = max(int(sys.argv[4]), 2)
entries = sorted([p for p in rdir.iterdir() if p.is_dir()], key=lambda p: p.stat().st_mtime, reverse=True)
for p in entries[keep:]:
    if p.name not in protect:
        shutil.rmtree(p, ignore_errors=True)
PY

  echo "{\"ok\":true,\"updated_to\":\"${TARGET_SHA}\",\"previous\":\"${CUR}\",\"rebooting\":${AUTO_REBOOT}}"

  if [ "$NO_REBOOT" = "false" ] && [ "$AUTO_REBOOT" = "true" ]; then
    (sleep 2 && sync && reboot) >/dev/null 2>&1 &
  else
    rc-service dotcore-launcher restart >/dev/null 2>&1 || true
  fi
}

cmd_rollback() {
  TARGET="${1:-}"
  if [ -z "$TARGET" ] && [ -f "$PREV_FILE" ]; then
    TARGET=$(cat "$PREV_FILE")
  fi

  if [ -z "$TARGET" ] || [ ! -d "${RELEASES_DIR}/${TARGET}" ]; then
    # Fallback: pick most recent release dir different from current
    CUR=$(current_release_id)
    TARGET=$(python3 - "$RELEASES_DIR" "$CUR" <<'PY'
import pathlib, sys
rdir, cur = pathlib.Path(sys.argv[1]), sys.argv[2]
dirs = sorted([p for p in rdir.iterdir() if p.is_dir() and p.name != cur], key=lambda p: p.stat().st_mtime, reverse=True)
print(dirs[0].name if dirs else "")
PY
)
  fi

  if [ -z "$TARGET" ] || [ ! -d "${RELEASES_DIR}/${TARGET}" ]; then
    echo '{"ok":false,"error":"NO SNAPSHOT AVAILABLE FOR ROLLBACK"}'
    exit 1
  fi

  CUR=$(current_release_id)
  ln -sfn "dotcore-releases/${TARGET}" "${CURRENT_LINK}.tmp"
  mv -Tf "${CURRENT_LINK}.tmp" "$CURRENT_LINK"
  rm -f "$PENDING_FLAG"
  echo "$CUR" > "$PREV_FILE"
  sync

  rc-service dotcore-launcher restart >/dev/null 2>&1 || true
  echo "{\"ok\":true,\"rolled_back_to\":\"${TARGET}\",\"previous\":\"${CUR}\"}"
}

cmd_verify() {
  # Called at boot by dotcore-healthcheck OpenRC watchdog
  [ -f "$PENDING_FLAG" ] || exit 0

  ATTEMPTS=0
  while [ "$ATTEMPTS" -lt 20 ]; do
    if curl -fsS http://127.0.0.1:8080/api/health >/dev/null 2>&1; then
      rm -f "$PENDING_FLAG"
      echo "[OTA] Update verified healthy!" >&2
      exit 0
    fi
    ATTEMPTS=$((ATTEMPTS + 1))
    sleep 1
  done

  echo "[OTA] Health check FAILED after update — executing AUTOMATIC ROLLBACK!" >&2
  cmd_rollback
}

cmd_status() {
  CUR=$(current_release_id)
  PREV=""
  if [ -f "$PREV_FILE" ]; then
    PREV=$(cat "$PREV_FILE")
  fi
  python3 - "$RELEASES_DIR" "$CONFIG_FILE" "$STATE_FILE" "$SECRET_FILE" "$CUR" "$PREV" <<'PY'
import json, pathlib, sys
rdir, cfg_p, st_p, sec_p, cur, prev = sys.argv[1:7]
cfg = json.loads(pathlib.Path(cfg_p).read_text(encoding="utf-8")) if pathlib.Path(cfg_p).exists() else {}
st = json.loads(pathlib.Path(st_p).read_text(encoding="utf-8")) if pathlib.Path(st_p).exists() else {}
snaps = []
if pathlib.Path(rdir).exists():
    for d in sorted(pathlib.Path(rdir).iterdir(), key=lambda x: x.stat().st_mtime, reverse=True):
        if d.is_dir():
            snaps.append({"id": d.name, "active": d.name == cur})
has_token = pathlib.Path(sec_p).exists() and "GITHUB_TOKEN=" in pathlib.Path(sec_p).read_text(encoding="utf-8")
print(json.dumps({
    "ok": True,
    "current": cur,
    "previous": prev,
    "repo": cfg.get("repo", ""),
    "branch": cfg.get("branch", "main"),
    "auto_reboot": cfg.get("auto_reboot", True),
    "has_token": has_token,
    "remote": st.get("remote", ""),
    "remote_message": st.get("remote_message", ""),
    "update_available": st.get("update_available", False),
    "checked_at": st.get("checked_at", ""),
    "snapshots": snaps,
}))
PY
}

case "${1:-status}" in
  status) cmd_status ;;
  check) cmd_check ;;
  update) shift; cmd_update "$@" ;;
  rollback) shift; cmd_rollback "${1:-}" ;;
  verify) cmd_verify ;;
  *)
    echo "Usage: dotcore-ota {status|check|update [--no-reboot]|rollback [id]|verify}"
    exit 1
    ;;
esac
