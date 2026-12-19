#!/bin/sh
# Runs the tray in a headless WayStep on a private session bus and
# captures the screen.
#
# Usage: [OUTPUTS=1024x768] scripts/capture.sh [NAME [SCENARIO]]
#
# Needs a built WayStep beside this tree (../waystep/zig-out, or the tree
# $WAYSTEP names) and a built tray (zig build). Runs WayStep with a
# fresh HOME under dbus-run-session. The capture goes to
# .amp/in/artifacts/NAME.png (default tray.png).
#
# SCENARIO is a shell file sourced inside the session once the tray has
# started, instead of the single capture. It may use $CTL (waystepctl),
# $ART (the artifacts folder), $ROOT, $TMP (a scratch folder deleted
# afterwards) and $OUT, where it appends "ok   ..." or "FAIL ..." lines.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WS=$(cd "${WAYSTEP:-$ROOT/../waystep}" && pwd)
ART=$ROOT/.amp/in/artifacts
CTL=$WS/zig-out/bin/waystepctl
TRAY=$ROOT/zig-out/bin/waystep-tray

if [ "${1:-}" != --inner ]; then
	for f in "$WS/zig-out/bin/waystep" "$CTL" "$TRAY"; do
		[ -x "$f" ] || { echo "missing $f; run zig build" >&2; exit 2; }
	done
	SCENARIO=
	if [ -n "${2:-}" ]; then
		SCENARIO=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")
		[ -f "$SCENARIO" ] || { echo "missing $2" >&2; exit 2; }
	fi
	mkdir -p "$ART"
	TMP=$(mktemp -d "$ROOT/.amp/in/capture.XXXXXX")
	trap 'rm -rf "${TMP:?}"' EXIT
	mkdir "$TMP/home"
	unset XDG_CONFIG_HOME XDG_STATE_HOME XDG_CACHE_HOME XDG_DATA_HOME DBUS_SESSION_BUS_ADDRESS
	export XDG_CONFIG_DIRS=/nonexistent
	export WAYSTEP_PKGDATADIR="$WS/zig-out/share/waystep" WAYSTEP_PKGCONFDIR="$WS/zig-out/etc/waystep"
	env -u DISPLAY HOME="$TMP/home" TRAY_TMP="$TMP" TRAY_NAME="${1:-tray}" TRAY_SCENARIO="$SCENARIO" \
		timeout 90 dbus-run-session -- "$WS/zig-out/bin/waystep" \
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
if [ -n "${TRAY_SCENARIO:-}" ]; then
	. "$TRAY_SCENARIO"
else
	"$CTL" capture "$ART/$TRAY_NAME.png" >/dev/null
fi
if kill -0 "$PID" 2>/dev/null; then
	echo "ok   tray runs" >>"$OUT"
else
	echo "FAIL tray exited early" >>"$OUT"
fi
cat "$TMP/tray.log" >>"$OUT"
kill "$PID" 2>/dev/null || true
wait "$PID" 2>/dev/null || true
