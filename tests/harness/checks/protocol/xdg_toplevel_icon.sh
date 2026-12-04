#!/usr/bin/env bash
# A client can attach an xdg-toplevel-icon-v1 (name and/or pixel buffer) before
# its initial commit, exposing icon_name and icon_serial over IPC with on-demand
# PNG retrieval via window-icon, and later clear the icon so both fields reset.
set -euo pipefail

readonly CLIENT="${UMBRIEL_UNMAP_CLIENT:-./build-debug/tests/unmap-client}"
readonly CLIENT_LOG="$UMBRIEL_RUNTIME_DIR/xdg-icon-client.log"
readonly CONTROL_FIFO="$UMBRIEL_RUNTIME_DIR/xdg-icon-control"
readonly DECODED_PNG="$UMBRIEL_RUNTIME_DIR/xdg-icon-decoded.png"

if [[ ! -x $CLIENT ]]; then
  echo "unmap-client is not built"
  exit 1
fi

mkfifo "$CONTROL_FIFO"
exec {control_fd}<>"$CONTROL_FIFO"
env \
  APP_ID=xdg-icon-client \
  XDG_ICON_NAME=my-custom-icon \
  XDG_ICON_BUFFER=1 \
  XDG_ICON_CLEAR_AFTER_MAP=1 \
  "$CLIENT" xdg-icon-client <&"$control_fd" > "$CLIENT_LOG" 2>&1 &
CLIENT_PID=$!

for _ in $(seq 80); do
  grep -q '^mapped$' "$CLIENT_LOG" && break
  if ! kill -0 "$CLIENT_PID" 2>/dev/null; then
    wait "$CLIENT_PID" 2>/dev/null || true
    echo "xdg icon client exited before mapping: $(< "$CLIENT_LOG")"
    exit 1
  fi
  sleep 0.05
done
if ! grep -q '^mapped$' "$CLIENT_LOG"; then
  echo "xdg icon client did not map: $(< "$CLIENT_LOG")"
  exit 1
fi

windows=
for _ in $(seq 80); do
  windows=$("$UMBRIEL" windows --json)
  jq -e '
    length == 1
    and .[0].app_id == "xdg-icon-client"
    and .[0].icon_name == "my-custom-icon"
    and (.[0].icon_serial > 0)
  ' <<< "$windows" > /dev/null && break
  sleep 0.05
done
if ! jq -e '
  length == 1
  and .[0].app_id == "xdg-icon-client"
  and .[0].icon_name == "my-custom-icon"
  and (.[0].icon_serial > 0)
' <<< "$windows" > /dev/null; then
  echo "initial xdg toplevel icon was not exposed over IPC: $windows"
  exit 1
fi

window_id=$(jq -r '.[0].id' <<< "$windows")
icon_reply=$("$UMBRIEL" window-icon "$window_id" --json)
if ! jq -e '
  .icon_name == "my-custom-icon"
  and (.icon_serial > 0)
  and (.png_base64 | length > 0)
' <<< "$icon_reply" > /dev/null; then
  echo "window-icon did not return expected payload: $icon_reply"
  exit 1
fi

jq -r '.png_base64' <<< "$icon_reply" | base64 -d > "$DECODED_PNG"
if [[ $(od -An -tx1 -N4 "$DECODED_PNG" | tr -d ' \n') != "89504e47" ]]; then
  echo "window-icon payload did not decode to a valid PNG"
  exit 1
fi

printf 'u' >&"$control_fd"
for _ in $(seq 80); do
  windows=$("$UMBRIEL" windows --json)
  if grep -q '^xdg-icon-cleared$' "$CLIENT_LOG" \
      && jq -e '
        length == 1
        and .[0].icon_name == ""
        and .[0].icon_serial == 0
      ' <<< "$windows" > /dev/null; then
    break
  fi
  sleep 0.05
done
if ! grep -q '^xdg-icon-cleared$' "$CLIENT_LOG" \
    || ! jq -e '
      length == 1
      and .[0].icon_name == ""
      and .[0].icon_serial == 0
    ' <<< "$windows" > /dev/null; then
  echo "clearing xdg toplevel icon did not clear IPC fields: $windows; client log: $(< "$CLIENT_LOG")"
  exit 1
fi

icon_reply_cleared=$("$UMBRIEL" window-icon "$window_id" --json)
if ! jq -e '
  .icon_name == ""
  and .icon_serial == 0
  and .png_base64 == ""
' <<< "$icon_reply_cleared" > /dev/null; then
  echo "window-icon did not report cleared state: $icon_reply_cleared"
  exit 1
fi

echo "xdg-toplevel-icon-v1 exposed icon_name/icon_serial and served lazy PNG via window-icon"
