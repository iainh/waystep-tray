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
  under Xwayland.

The tray is a Wayland program built with wstk. It takes its tiles
through `waystep-dock-v1` (`protocol/waystep-dock-v1.xml` in WayStep's
tree): it asks for as many tiles as its icons need, and WayStep grants
them in the Dock and gives their size. It draws the tiles with the
IconBack texture from your WindowMaker domain, so they match the tiles
around them.

## Status

This is a scaffold. The tray draws its tiles and empty wells and resizes
for the number of icons, but does not host StatusNotifierItems yet, so it
shows no icons. WayStep does not implement `waystep-dock-v1` yet either;
until it does, the tray opens as a small window instead.

## Building

```sh
zig build
zig build test
```

It needs Zig 0.17.1, wstk (fetched by `build.zig.zon`; build against a
checkout with `zig build --fork=../wstk`) and WayStep's tree at
`../waystep` for the protocol. `scripts/capture.sh` runs it in a headless
WayStep and captures the screen to `.amp/in/artifacts/`.

## Starting with the session

`zig build install` installs a systemd user unit that WayStep's session
target starts:

```sh
systemctl --user enable waystep-tray.service
```
