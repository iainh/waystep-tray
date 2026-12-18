#!/bin/sh
# Runs the tray in a headless WayStep and captures the screen.
#
# Usage: [OUTPUTS=1024x768] scripts/capture.sh [NAME]
#
# Needs a built WayStep beside this tree (../waystep/zig-out) and a built
# tray (zig build). Runs WayStep with a fresh HOME. The capture goes to
# .amp/in/artifacts/NAME.png (default tray.png).
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WS=$(cd "$ROOT/../waystep" && pwd)
ART=$ROOT/.amp/in/artifacts
CTL=$WS/zig-out/bin/waystepctl
TRAY=$ROOT/zig-out/bin/waystep-tray

if [ "${1:-}" != --inner ]; then
	for f in "$WS/zig-out/bin/waystep" "$CTL" "$TRAY"; do
		[ -x "$f" ] || { echo "missing $f; run zig build" >&2; exit 2; }
	done
	mkdir -p "$ART"
	TMP=$(mktemp -d "$ROOT/.amp/in/capture.XXXXXX")
	trap 'rm -rf "${TMP:?}"' EXIT
	mkdir "$TMP/home"
	unset XDG_CONFIG_HOME XDG_STATE_HOME XDG_CACHE_HOME XDG_DATA_HOME
	export XDG_CONFIG_DIRS=/nonexistent
	export WAYSTEP_PKGDATADIR="$WS/zig-out/share/waystep" WAYSTEP_PKGCONFDIR="$WS/zig-out/etc/waystep"
	env -u DISPLAY HOME="$TMP/home" TRAY_TMP="$TMP" TRAY_NAME="${1:-tray}" timeout 60 "$WS/zig-out/bin/waystep" \
		--headless "${OUTPUTS:-1024x768}" --system-fontconfig --no-xwayland \
		-s "exec sh '$0' --inner" >"$TMP/waystep.log" 2>&1 || true
	if [ ! -f "$TMP/result" ]; then
		tail -n 30 "$TMP/waystep.log" >&2
		echo "waystep stopped before the capture finished" >&2
		exit 2
	fi
	cat "$TMP/result"
	grep -q '^FAIL' "$TMP/result" && exit 1
	exit 0
fi

# ---- inside waystep ----
TMP=${TRAY_TMP:?}
OUT=$TMP/out
: >"$OUT"
trap '"$CTL" quit >/dev/null 2>&1 || true; mv "$OUT" "$TMP/result"' EXIT

sleep 0.5
"$TRAY" >"$TMP/tray.log" 2>&1 &
PID=$!
sleep 2
"$CTL" capture "$ART/$TRAY_NAME.png" >/dev/null
if kill -0 "$PID" 2>/dev/null; then
	echo "ok   tray runs" >>"$OUT"
else
	echo "FAIL tray exited early" >>"$OUT"
fi
cat "$TMP/tray.log" >>"$OUT"
kill "$PID" 2>/dev/null || true
wait "$PID" 2>/dev/null || true
