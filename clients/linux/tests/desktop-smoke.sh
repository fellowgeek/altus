#!/usr/bin/env bash
# Exercise GTK activation without a tray host and Secret Service on a private bus.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ ${1:-} != --session ]]; then
    cargo build --release --locked
    fixture=$(mktemp -d)
    trap 'rm -rf "$fixture"' EXIT
    mkdir -m 700 "$fixture"/{config,data,state,runtime}
    XDG_CONFIG_HOME="$fixture/config" XDG_DATA_HOME="$fixture/data" \
    XDG_STATE_HOME="$fixture/state" XDG_RUNTIME_DIR="$fixture/runtime" \
    ALTUS_PRIVATE_KEYRING=1 GDK_BACKEND=x11 GSK_RENDERER=cairo \
    dbus-run-session -- xvfb-run -a bash tests/desktop-smoke.sh --session "${1:-target/release/altus-sync}"
    exit
fi

application=$2
printf '%s' 'disposable-keyring-password' | gnome-keyring-daemon --unlock --components=secrets >/dev/null
cargo test --locked --test linux secret_service_round_trip -- --ignored
cargo test --locked --bin altus-sync settings_paints_an_opaque_surface -- --ignored
openbox >/dev/null 2>&1 &
wm=$!
"$application" &
primary=$!
trap 'kill "$primary" "$wm" 2>/dev/null || true' EXIT

visible() { xdotool search --onlyvisible --pid "$primary" --name '^Altus Sync Settings$'; }
wait_for_window() {
    for _ in {1..100}; do
        if visible; then return 0; fi
        sleep 0.1
    done
    return 1
}
first=$(wait_for_window)
xdotool windowactivate --sync "$first" key alt+l
autostart="$XDG_CONFIG_HOME/autostart/org.altus.Sync.desktop"
for _ in {1..50}; do
    [[ -f "$autostart" ]] && break
    sleep 0.1
done
grep -Fxq 'Icon=org.altus.Sync' "$autostart"
grep -q -- '--background' "$autostart"
xdotool key alt+l
for _ in {1..50}; do
    [[ ! -f "$autostart" ]] && break
    sleep 0.1
done
[[ ! -f "$autostart" ]]
xdotool key alt+F4
for _ in {1..50}; do
    if ! visible >/dev/null; then break; fi
    sleep 0.1
done
! visible >/dev/null
kill -0 "$primary"
timeout 8 "$application"
[[ $(wait_for_window) == "$first" ]]
grep -Fq 'INFO Started Altus Sync' "$XDG_STATE_HOME/altus-sync/sync.log"
printf '%s\n' "The second launch presented the original GTK window without a tray host."
