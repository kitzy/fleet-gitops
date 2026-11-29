#!/bin/bash
set -euo pipefail

# Wall kiosk: turns a Raspberry Pi into a full-screen Home Assistant dashboard.
#
# Target: Raspberry Pi 3 B+ on Raspberry Pi OS Lite (64-bit, Trixie or later,
# for cage 0.2's output management), driving a 27-inch display mounted in
# portrait. Chromium runs full-screen under cage, a single-app Wayland
# compositor, as an unprivileged "kiosk" user, at 1920x1080 rotated to
# portrait: the Pi 3's GPU can't render surfaces taller than 2048 px, so the
# display's native 1440x2560 isn't an option.
#
# Run by the "Wall kiosk is configured" policy whenever it fails, and on demand
# from Fleet. Safe to run any number of times. Installing Chromium on a Pi 3
# can outlast Fleet's script timeout, so this script only writes the apply
# script and starts it as a transient systemd unit; follow it with
#   journalctl -u wall-kiosk-apply
#
# Changing the kiosk: edit the settings below, bump KIOSK_VERSION, and bump the
# matching version in platforms/linux/policies/wall-kiosk.policies.yml. The
# policy then fails on the kiosk and Fleet reruns this script.

KIOSK_VERSION=3
DASHBOARD_URL="http://10.62.1.82/dashboard-wall" # Home Assistant on the LAN
OUTPUT="HDMI-A-1"
MODE="1920x1080"
TRANSFORM="270" # 90 or 270, depending on which way the display is mounted

APPLY=/usr/local/sbin/wall-kiosk-apply

if [[ $EUID -ne 0 ]]; then
    echo "[ERROR] Must run as root" >&2
    exit 1
fi

if systemctl is-active --quiet wall-kiosk-apply.service; then
    echo "[INFO] wall-kiosk-apply is already running; nothing to do."
    exit 0
fi

install -d -m 0755 /usr/local/sbin
cat > "$APPLY" <<APPLY_EOF
#!/bin/bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

KIOSK_VERSION=$KIOSK_VERSION
DASHBOARD_URL="$DASHBOARD_URL"
OUTPUT="$OUTPUT"
MODE="$MODE"
TRANSFORM="$TRANSFORM"
APPLY_EOF
cat >> "$APPLY" <<'APPLY_EOF'

log() { echo "[wall-kiosk] $*"; }
changed=0

# write_file PATH MODE: write stdin to PATH if its content differs.
write_file() {
    local path=$1 mode=$2 tmp
    tmp=$(mktemp)
    cat > "$tmp"
    if ! cmp -s "$tmp" "$path" 2>/dev/null; then
        install -D -m "$mode" "$tmp" "$path"
        log "updated $path"
        changed=1
    fi
    rm -f "$tmp"
}

. /etc/os-release
log "OS: ${PRETTY_NAME:-unknown}"

# 1. Packages. fonts-noto-color-emoji renders the dashboard's bin banners;
# python3-websocket runs the sidebar helper (step 4).
packages=(cage chromium wlr-randr fonts-noto-color-emoji unattended-upgrades python3-websocket)
missing=()
for p in "${packages[@]}"; do
    dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'install ok installed' || missing+=("$p")
done
if (( ${#missing[@]} )); then
    log "installing: ${missing[*]}"
    apt-get update -q
    apt-get install -y -q --no-install-recommends "${missing[@]}"
fi

# 2. Automatic updates, rebooting at 04:00 when an update needs it.
write_file /etc/apt/apt.conf.d/20auto-upgrades 0644 <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
write_file /etc/apt/apt.conf.d/51wall-kiosk-unattended-upgrades 0644 <<'EOF'
Unattended-Upgrade::Origins-Pattern {
        "origin=Debian,codename=${distro_codename},label=Debian";
        "origin=Debian,codename=${distro_codename},label=Debian-Security";
        "origin=Debian,codename=${distro_codename}-security,label=Debian-Security";
        "origin=Raspberry Pi Foundation,codename=${distro_codename}";
};
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "04:00";
EOF

# 3. The kiosk user: no password, so it can't be logged into over SSH.
if ! id kiosk >/dev/null 2>&1; then
    useradd --create-home --shell /bin/bash kiosk
    log "created user kiosk"
fi
for g in video render input; do
    getent group "$g" >/dev/null && usermod -aG "$g" kiosk
done

# 4. The session: set the display mode and rotation, start Chromium, and run
# the watchdog alongside it. The watchdog drives Chromium through its DevTools
# protocol (localhost-only port; recent Chromium only allows it with a
# non-default profile directory) to:
#   - reload the dashboard when Chromium is stuck on its error page, e.g. when
#     Home Assistant was unreachable at boot (Chromium doesn't retry by itself)
#     or the kiosk ended up on the login page;
#   - hide Home Assistant's sidebar. "Always hide the sidebar" is stored in the
#     browser's localStorage (dockedSidebar = "always_hidden"), not with the
#     user, and has no URL or config option.
# It judges the page by location.href inside the page: the DevTools target list
# keeps reporting the requested URL even while an error page is showing.
rm -f /usr/local/lib/wall-kiosk/hide-sidebar.py # replaced by the watchdog in v3
write_file /usr/local/lib/wall-kiosk/watchdog.py 0755 <<'EOF'
#!/usr/bin/env python3
"""Keep the wall kiosk on the Home Assistant dashboard, with the sidebar hidden.

Managed by Fleet: wall-kiosk-setup.sh. Runs for as long as the kiosk session.
Usage: watchdog.py DASHBOARD_URL [PORT]
"""
import json
import sys
import time
import urllib.request

import websocket

DASHBOARD_URL = sys.argv[1]
PORT = int(sys.argv[2]) if len(sys.argv) > 2 else 9222
WANT = json.dumps("always_hidden")  # localStorage holds JSON: "always_hidden"
CHECK_EVERY = 30  # seconds between checks
OFF_DASHBOARD_LIMIT = 120  # seconds on an error or login page before reloading

STATE_JS = """JSON.stringify({
  href: location.href,
  sidebar: (() => { try { return localStorage.getItem('dockedSidebar'); }
                    catch (e) { return null; } })()
})"""


def log(message):
    print(f"watchdog: {message}", flush=True)


def page_websocket_url():
    with urllib.request.urlopen(f"http://127.0.0.1:{PORT}/json/list", timeout=5) as resp:
        for target in json.load(resp):
            if target.get("type") == "page" and target.get("webSocketDebuggerUrl"):
                return target["webSocketDebuggerUrl"]
    return None


class Page:
    def __init__(self, ws_url):
        self.ws = websocket.create_connection(ws_url, timeout=30, suppress_origin=True)
        self.next_id = 0

    def call(self, method, params=None):
        self.next_id += 1
        self.ws.send(json.dumps({"id": self.next_id, "method": method, "params": params or {}}))
        while True:
            message = json.loads(self.ws.recv())
            if message.get("id") == self.next_id:
                if "error" in message:
                    raise RuntimeError(f"{method}: {message['error']}")
                return message.get("result", {})

    def state(self):
        result = self.call("Runtime.evaluate", {"expression": STATE_JS, "returnByValue": True})
        return json.loads(result["result"]["value"])

    def close(self):
        self.ws.close()


def check(off_since):
    """One pass. Returns the time the page first went off the dashboard, or None."""
    ws_url = page_websocket_url()
    if not ws_url:
        return off_since
    page = Page(ws_url)
    try:
        state = page.state()
        href = state["href"]
        if not href.startswith(DASHBOARD_URL):
            now = time.monotonic()
            off_since = off_since or now
            # Error pages get reloaded right away; anything else (the login
            # page while signing in) gets a grace period first.
            if href.startswith("chrome-error:") or now - off_since >= OFF_DASHBOARD_LIMIT:
                log(f"not on the dashboard ({href.split('?')[0]}); loading it")
                page.call("Page.navigate", {"url": DASHBOARD_URL})
                return now
            return off_since
        if state["sidebar"] != WANT:
            page.call("Runtime.evaluate", {
                "expression": f"localStorage.setItem('dockedSidebar', {json.dumps(WANT)}); true"})
            page.call("Page.reload")
            log(f"sidebar hidden (was {state['sidebar']})")
        return None
    finally:
        page.close()


def main():
    log(f"watching {DASHBOARD_URL}")
    off_since = None
    while True:
        try:
            off_since = check(off_since)
        except Exception as exc:  # Chromium starting up or restarting
            log(f"check failed: {exc}")
        time.sleep(CHECK_EVERY)


if __name__ == "__main__":
    main()
EOF
write_file /usr/local/bin/wall-kiosk-session 0755 <<EOF
#!/bin/sh
# Started by cage (wall-kiosk.service). Managed by Fleet: wall-kiosk-setup.sh.
wlr-randr --output $OUTPUT --mode $MODE --transform $TRANSFORM \\
    || echo "wlr-randr failed; showing the display's default mode" >&2
chromium \\
    --kiosk \\
    --ozone-platform=wayland \\
    --user-data-dir=/home/kiosk/.config/wall-kiosk-chromium \\
    --remote-debugging-port=9222 \\
    --noerrdialogs \\
    --disable-infobars \\
    --no-first-run \\
    --disable-session-crashed-bubble \\
    --disable-features=Translate \\
    --password-store=basic \\
    --check-for-update-interval=31536000 \\
    --overscroll-history-navigation=0 \\
    "$DASHBOARD_URL" &
chromium_pid=\$!
/usr/local/lib/wall-kiosk/watchdog.py "$DASHBOARD_URL" 9222 &
watchdog_pid=\$!
# When Chromium exits, so does the session; cage then exits and systemd
# restarts the kiosk.
wait \$chromium_pid
kill \$watchdog_pid 2>/dev/null
EOF

# 5. PAM stack and unit for cage on tty1 (the pattern from cage's docs).
write_file /etc/pam.d/wall-kiosk 0644 <<'EOF'
auth     required pam_unix.so nullok
account  required pam_unix.so
session  required pam_unix.so
session  required pam_systemd.so
EOF
write_file /etc/systemd/system/wall-kiosk.service 0644 <<'EOF'
# Managed by Fleet: wall-kiosk-setup.sh
[Unit]
Description=Wall kiosk (cage + Chromium on tty1)
After=systemd-user-sessions.service network-online.target
Wants=network-online.target
After=getty@tty1.service
Conflicts=getty@tty1.service

[Service]
Type=simple
User=kiosk
PAMName=wall-kiosk
TTYPath=/dev/tty1
TTYReset=yes
TTYVHangup=yes
TTYVTDisallocate=yes
StandardInput=tty-fail
StandardOutput=journal
StandardError=journal
UtmpIdentifier=tty1
UtmpMode=user
ExecStart=/usr/bin/cage -d -- /usr/local/bin/wall-kiosk-session
Restart=always
RestartSec=5

[Install]
WantedBy=graphical.target
EOF

systemctl daemon-reload
if [[ "$(systemctl get-default)" != graphical.target ]]; then
    systemctl set-default graphical.target
fi
systemctl enable wall-kiosk.service
if (( changed )); then
    log "configuration changed; restarting the kiosk"
    systemctl restart wall-kiosk.service
else
    systemctl start wall-kiosk.service
fi

# 6. Record the version last; the Fleet policy checks for it.
install -d -m 0755 /etc/wall-kiosk
echo "WALL_KIOSK_VERSION=$KIOSK_VERSION" > /etc/wall-kiosk/version
log "done (version $KIOSK_VERSION)"
APPLY_EOF
chmod 0755 "$APPLY"
bash -n "$APPLY"

systemctl reset-failed wall-kiosk-apply.service 2>/dev/null || true
systemd-run --unit=wall-kiosk-apply --description="Wall kiosk setup (Fleet)" \
    --property=RuntimeMaxSec=1h "$APPLY"
echo "[INFO] Started wall-kiosk-apply in the background (version $KIOSK_VERSION)."
echo "[INFO] Follow it with: journalctl -u wall-kiosk-apply -f"
