# waystep-tray

`waystep-tray` is WayStep's system tray. It lives on a tile in the Dock
and shows the icons programs put in the tray, four to a tile in a 2×2
grid. A fifth icon grows it to a second tile, and so on. It starts with
the session and can be moved within the Dock like any docked icon.

## How it works

The tray follows KDE Plasma's tray, so the programs that work there
work here:

- Programs publish their icons as StatusNotifierItems on the session
  bus and register them with `org.freedesktop.StatusNotifierWatcher`.
  The tray is the host that draws them, from the program's icon name or
  pixels, with its tooltip and status.
- Each item's menu comes over D-Bus too (`com.canonical.dbusmenu`), and
  the tray draws it as a WayStep menu.
- Programs that only know the old X tray (XEmbed) reach it through KDE's
  `xembedsniproxy`, which turns their icons into StatusNotifierItems
  under Xwayland. The tray does not start it; run it with the session
  if you use such programs.

When no StatusNotifierWatcher is running, the tray runs one. When one
is, such as Plasma's or another tray's, the tray uses it, and it takes
over if that one goes.

Each icon is drawn from the program's icon name in your icon theme (or
in the program's own icon folder), else from the pixels it sends.
Passive icons are hidden; an icon that needs attention shows its
attention picture and a red dot. Resting the pointer on an icon shows
its tooltip.

- A left click activates the program, or opens its menu if the icon is
  only a menu.
- A middle click runs its secondary action.
- A right click opens its menu, or asks the program to show its own when
  it has none over D-Bus.
- The wheel scrolls it, such as a volume icon's volume.

The tray is a Wayland program built with wstk. It takes its tiles
through `waystep-dock-v1` (`protocol/waystep-dock-v1.xml` in WayStep's
tree): it asks for as many tiles as its icons need, and WayStep grants
them in the Dock and gives their size. It draws the tiles with the
IconBack texture from your WindowMaker domain, so they match the tiles
around them.

## Status

The tray hosts StatusNotifierItems and draws them on its tiles. On a
WayStep without `waystep-dock-v1` it opens as a small window instead.

In the Dock, two things wait on WayStep: it does not yet move pop-ups
back on screen, so menus and tooltips at the screen's edge are cut off,
and it gives the Dock's items no keyboard, so the menus' keys (Escape,
the arrows) do not reach them there.

## Building

```sh
zig build
zig build test
```

It needs Zig 0.17.1, GIO, wstk (fetched by `build.zig.zon`; build
against a checkout with `zig build --fork=../wstk`) and WayStep's tree
at `../waystep` for the protocol. `scripts/capture.sh` runs it in a
headless WayStep on a private session bus and captures the screen to
`.amp/in/artifacts/`. With `scripts/sni-scenario.sh` it also publishes
test icons (`scripts/sni-test-items.py`, which needs PyGObject), clicks
them and checks what they were told:

```sh
scripts/capture.sh sni scripts/sni-scenario.sh
```

## Starting with the session

`zig build install` installs a systemd user unit that WayStep's session
target starts:

```sh
systemctl --user enable waystep-tray.service
```
