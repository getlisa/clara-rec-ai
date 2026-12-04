#!/usr/bin/env bash
# Streams what the app is doing on a connected iPhone into ios/logs/, so it can be read on the Mac:
# capture-button events, glasses sessions, captures, S3 uploads and estimate attachments.
#
#   ./stream-logs.sh          # Clara Mock (simulated glasses)
#   ./stream-logs.sh real     # the real app
#
# Relaunches the app with its console attached and keeps streaming until Ctrl-C. Works over USB
# or Wi-Fi. Only Debug builds write these lines (see Diag.swift); Release builds stay silent.
#
#   ios/logs/latest.log       the app's own event lines
#   ios/logs/latest-raw.log   everything the app printed, SDK chatter included
#
# Set DEVICE_ID to pick a device when more than one is connected (`xcrun devicectl list devices`).
set -euo pipefail
cd "$(dirname "$0")"

case "${1:-mock}" in
  mock) bundle=ai.justclara.ClaraAssistant.mock ;;
  real) bundle=ai.justclara.ClaraAssistant ;;
  *) echo "usage: $0 [mock|real]" >&2; exit 64 ;;
esac

# Device names can contain spaces, so pick the identifier out by its shape rather than by column.
uuid='[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}'
# Usable devices show as "connected" or "available (paired)"; skip only "unavailable" ones.
device="${DEVICE_ID:-$(xcrun devicectl list devices 2>/dev/null \
  | grep -v unavailable | grep -oE "$uuid" | head -1 || true)}"
if [[ -z "$device" ]]; then
  echo "No iPhone available. Connect and unlock it, then check: xcrun devicectl list devices" >&2
  exit 1
fi

mkdir -p logs
stamp="$(date +%Y%m%d-%H%M%S)"
events="logs/$stamp.log"
raw="logs/$stamp-raw.log"
: > "$events"
: > "$raw"
ln -sf "$stamp.log" logs/latest.log
ln -sf "$stamp-raw.log" logs/latest-raw.log

echo "Streaming $bundle from $device"
echo "  events: ios/$events  (also ios/logs/latest.log)"
echo "  raw:    ios/$raw"
echo "Ctrl-C to stop."

xcrun devicectl device process launch --console --terminate-existing --device "$device" "$bundle" 2>&1 \
  | tee "$raw" \
  | grep --line-buffered -a 'CLARA»' \
  | sed -l 's/^.*CLARA» //' \
  | tee "$events"
