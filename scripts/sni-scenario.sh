# The tray hosting StatusNotifierItems, for scripts/capture.sh:
#
#   scripts/capture.sh sni scripts/sni-scenario.sh
#
# Publishes the test items (sni-test-items.py), clicks them, opens a menu,
# lets one item turn Active, starts a second tray that shares the first's
# watcher and takes it over when the first quits, then stops the items.
# Captures each state to $ART/NAME-*.png and checks the calls the items
# got. The clicks assume the tray is the Dock's second tile on a
# 1024-pixel-wide output, under WayStep's own tile.
set -eu
LOG=$TMP/items.log
: >"$LOG"
python3 -I "$ROOT/scripts/sni-test-items.py" --log "$LOG" --icon-dir "$TMP/icons" --later 6 \
	network volume battery chat weather quiet >"$TMP/items.out" 2>&1 &
ITEMS=$!
sleep 2
"$CTL" capture "$ART/$TRAY_NAME-items.png" >/dev/null

# The wells' centres: two columns, two rows on each 64-pixel tile.
x0=978 x1=1006 y0=82 y1=110
click() { "$CTL" motion "$1" "$2" >/dev/null; "$CTL" button "$3" click >/dev/null; sleep 0.5; }
click $x1 $y0 1    # volume: Activate
click $x0 $y1 2    # battery: SecondaryActivate
click $x1 $y0 3    # volume has no menu: ContextMenu
click $x0 $y0 3    # network: its dbusmenu
"$CTL" capture "$ART/$TRAY_NAME-menu.png" >/dev/null
# A click elsewhere closes it. (WayStep gives the Dock's items no
# keyboard, so Escape does not reach the menu there yet.)
click 600 600 1
sleep 2.5
"$CTL" capture "$ART/$TRAY_NAME-later.png" >/dev/null

"$TRAY" >"$TMP/tray2.log" 2>&1 &
PID2=$!
sleep 2
kill "$PID"
wait "$PID" 2>/dev/null || true
sleep 2
"$CTL" capture "$ART/$TRAY_NAME-takeover.png" >/dev/null
kill "$ITEMS"
sleep 1.5
"$CTL" capture "$ART/$TRAY_NAME-gone.png" >/dev/null

check() {
	if grep -qx "$2" "$3"; then echo "ok   $1" >>"$OUT"; else echo "FAIL $1" >>"$OUT"; fi
}
check "left click activates" "Activate volume" "$LOG"
check "middle click is the secondary action" "SecondaryActivate battery" "$LOG"
check "right click without a menu asks for the program's" "ContextMenu volume" "$LOG"
check "right click opens the dbusmenu" "Event network 0 opened" "$LOG"
check "a click elsewhere closes it" "Event network 0 closed" "$LOG"
check "the second tray uses the running watcher" "info(watcher): using the StatusNotifierWatcher already running" "$TMP/tray2.log"
check "and takes it over" "info(watcher): running the StatusNotifierWatcher" "$TMP/tray2.log"
if [ "$(grep -cx registered "$LOG")" = 2 ]; then
	echo "ok   the items register again with the new watcher" >>"$OUT"
else
	echo "FAIL the items register again with the new watcher" >>"$OUT"
fi
PID=$PID2
