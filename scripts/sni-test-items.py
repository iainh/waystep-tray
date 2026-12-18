#!/usr/bin/env python3
"""StatusNotifierItems for testing the tray, published on the session bus.

Usage: sni-test-items.py --log FILE [--icon-dir DIR] [--later SECONDS] NAME...

Each NAME is one of the items below. The first item registers by a bus
name, as KDE's programs do; the rest register by object path on the same
connection, as libappindicator does. Every method call an item gets is
appended to the log, one line each, such as "Activate network" or
"Event network 12 clicked". After --later seconds the "quiet" item turns
Active, the "chat" item's tooltip changes and the "network" item's icon
changes. The items register again whenever a watcher appears.
"""

import argparse
import os
import shutil
import sys

from gi.repository import Gio, GLib

SNI_XML = """
<node>
 <interface name='org.kde.StatusNotifierItem'>
  <property name='Category' type='s' access='read'/>
  <property name='Id' type='s' access='read'/>
  <property name='Title' type='s' access='read'/>
  <property name='Status' type='s' access='read'/>
  <property name='WindowId' type='i' access='read'/>
  <property name='IconThemePath' type='s' access='read'/>
  <property name='Menu' type='o' access='read'/>
  <property name='ItemIsMenu' type='b' access='read'/>
  <property name='IconName' type='s' access='read'/>
  <property name='IconPixmap' type='a(iiay)' access='read'/>
  <property name='OverlayIconName' type='s' access='read'/>
  <property name='OverlayIconPixmap' type='a(iiay)' access='read'/>
  <property name='AttentionIconName' type='s' access='read'/>
  <property name='AttentionIconPixmap' type='a(iiay)' access='read'/>
  <property name='AttentionMovieName' type='s' access='read'/>
  <property name='ToolTip' type='(sa(iiay)ss)' access='read'/>
  <method name='ContextMenu'><arg type='i' direction='in'/><arg type='i' direction='in'/></method>
  <method name='Activate'><arg type='i' direction='in'/><arg type='i' direction='in'/></method>
  <method name='SecondaryActivate'><arg type='i' direction='in'/><arg type='i' direction='in'/></method>
  <method name='Scroll'><arg type='i' direction='in'/><arg type='s' direction='in'/></method>
  <signal name='NewTitle'/>
  <signal name='NewIcon'/>
  <signal name='NewAttentionIcon'/>
  <signal name='NewOverlayIcon'/>
  <signal name='NewToolTip'/>
  <signal name='NewStatus'><arg type='s'/></signal>
 </interface>
</node>
"""

MENU_XML = """
<node>
 <interface name='com.canonical.dbusmenu'>
  <method name='GetLayout'>
   <arg type='i' direction='in'/><arg type='i' direction='in'/><arg type='as' direction='in'/>
   <arg type='u' direction='out'/><arg type='(ia{sv}av)' direction='out'/>
  </method>
  <method name='GetGroupProperties'>
   <arg type='ai' direction='in'/><arg type='as' direction='in'/><arg type='a(ia{sv})' direction='out'/>
  </method>
  <method name='GetProperty'>
   <arg type='i' direction='in'/><arg type='s' direction='in'/><arg type='v' direction='out'/>
  </method>
  <method name='Event'>
   <arg type='i' direction='in'/><arg type='s' direction='in'/><arg type='v' direction='in'/><arg type='u' direction='in'/>
  </method>
  <method name='AboutToShow'><arg type='i' direction='in'/><arg type='b' direction='out'/></method>
  <property name='Version' type='u' access='read'/>
  <property name='TextDirection' type='s' access='read'/>
  <property name='Status' type='s' access='read'/>
  <property name='IconThemePath' type='as' access='read'/>
  <signal name='LayoutUpdated'><arg type='u'/><arg type='i'/></signal>
  <signal name='ItemsPropertiesUpdated'><arg type='a(ia{sv})'/><arg type='a(ias)'/></signal>
 </interface>
</node>
"""

WATCHER = "org.kde.StatusNotifierWatcher"


def battery_pixmap(size):
    """A green battery, ARGB32 in network byte order."""
    data = bytearray()
    for y in range(size):
        for x in range(size):
            top, bottom = size * 3 // 10, size * 7 // 10
            left, right = 1, size - 4
            body = left <= x <= right and top <= y <= bottom
            edge = body and (x in (left, right) or y in (top, bottom))
            tip = right < x <= right + 2 and size * 4 // 10 <= y <= size * 6 // 10
            fill = body and not edge and x <= right - size // 5
            if edge or tip:
                data += bytes((255, 30, 30, 30))
            elif fill:
                data += bytes((255, 40, 190, 40))
            else:
                data += bytes((0, 0, 0, 0))
    return (size, size, bytes(data))


def entry(id_, children=(), **props):
    """A dbusmenu entry: its id, properties and children."""
    vprops = {}
    for k, v in props.items():
        k = k.replace("_", "-")
        if isinstance(v, bool):
            vprops[k] = GLib.Variant("b", v)
        elif isinstance(v, int):
            vprops[k] = GLib.Variant("i", v)
        elif isinstance(v, list):
            vprops[k] = GLib.Variant("aas", v)
        else:
            vprops[k] = GLib.Variant("s", v)
    return (id_, vprops, list(children))


def to_variant(node):
    id_, props, children = node
    # PyGObject boxes each child in the av's variant itself.
    return GLib.Variant("(ia{sv}av)", (id_, props, [to_variant(c) for c in children]))


NETWORK_MENU = entry(0, [
    entry(1, label="_Wi-Fi", toggle_type="checkmark", toggle_state=1),
    entry(2, label="Airplane Mode", toggle_type="checkmark", toggle_state=0, enabled=False),
    entry(3, type="separator"),
    entry(4, [
        entry(5, label="Office", toggle_type="radio", toggle_state=1),
        entry(6, label="Home", toggle_type="radio", toggle_state=0),
    ], label="VPN", children_display="submenu"),
    # Filled only as it opens, as Qt's submenus are.
    entry(7, label="Recent Networks", children_display="submenu"),
    entry(8, label="Hidden", visible=False),
    entry(9, type="separator"),
    entry(10, label="Network Settings...", shortcut=[["Control", "n"]]),
], children_display="submenu")

RECENT = [entry(20, label="CoffeeShop"), entry(21, label="Airport")]


class Item:
    def __init__(self, app, name, props, menu=None):
        self.app = app
        self.name = name
        self.props = props
        self.menu = menu
        self.path = None

    def get(self, prop):
        p = self.props
        values = {
            "Category": GLib.Variant("s", p.get("category", "ApplicationStatus")),
            "Id": GLib.Variant("s", "test-" + self.name),
            "Title": GLib.Variant("s", p.get("title", self.name)),
            "Status": GLib.Variant("s", p.get("status", "Active")),
            "WindowId": GLib.Variant("i", 0),
            "IconThemePath": GLib.Variant("s", p.get("theme_path", "")),
            "Menu": GLib.Variant("o", self.path + "/Menu" if self.menu else "/NO_DBUSMENU"),
            "ItemIsMenu": GLib.Variant("b", p.get("item_is_menu", False)),
            "IconName": GLib.Variant("s", p.get("icon", "")),
            "IconPixmap": GLib.Variant("a(iiay)", p.get("pixmaps", [])),
            "OverlayIconName": GLib.Variant("s", p.get("overlay", "")),
            "OverlayIconPixmap": GLib.Variant("a(iiay)", []),
            "AttentionIconName": GLib.Variant("s", p.get("attention", "")),
            "AttentionIconPixmap": GLib.Variant("a(iiay)", []),
            "AttentionMovieName": GLib.Variant("s", ""),
            "ToolTip": GLib.Variant("(sa(iiay)ss)", ("", [], p.get("tip_title", ""), p.get("tip_text", ""))),
        }
        return values.get(prop)

    def set(self, signal, **changes):
        self.props.update(changes)
        args = GLib.Variant("(s)", (self.props["status"],)) if signal == "NewStatus" else None
        self.app.conn.emit_signal(None, self.path, "org.kde.StatusNotifierItem", signal, args)

    def call(self, method, params, inv):
        if method == "Scroll":
            delta, orientation = params.unpack()
            self.app.log(f"Scroll {self.name} {delta} {orientation}")
        else:
            self.app.log(f"{method} {self.name}")
        inv.return_value(None)

    def menu_call(self, method, params, inv):
        if method == "GetLayout":
            parent, _depth, _props = params.unpack()
            if parent == 7:
                node = entry(7, RECENT if self.app.recent_shown else [])
            else:
                node = self.menu
            inv.return_value(GLib.Variant.new_tuple(GLib.Variant("u", 1), to_variant(node)))
        elif method == "AboutToShow":
            (id_,) = params.unpack()
            if id_ == 7:
                self.app.recent_shown = True
            self.app.log(f"AboutToShow {self.name} {id_}")
            inv.return_value(GLib.Variant("(b)", (False,)))
        elif method == "Event":
            id_, what, _data, _time = params.unpack()
            self.app.log(f"Event {self.name} {id_} {what}")
            inv.return_value(None)
        elif method == "GetGroupProperties":
            inv.return_value(GLib.Variant("(a(ia{sv}))", ([],)))
        else:
            inv.return_dbus_error("org.freedesktop.DBus.Error.UnknownMethod", method)


class App:
    def __init__(self, args):
        self.log_file = open(args.log, "a", buffering=1)
        self.conn = Gio.bus_get_sync(Gio.BusType.SESSION, None)
        self.recent_shown = False
        icon_dir = args.icon_dir
        if icon_dir:
            os.makedirs(icon_dir, exist_ok=True)
            shutil.copy("/usr/share/icons/HighContrast/scalable/status/weather-few-clouds.svg",
                        os.path.join(icon_dir, "tray-test-weather.svg"))
        catalogue = {
            "network": ({"icon": "network-wireless", "title": "Network",
                         "tip_title": "Wi-Fi", "tip_text": "Connected to <b>Office</b><br/>Signal 80&#39;%"}, NETWORK_MENU),
            "volume": ({"icon": "audio-volume-high", "title": "Volume"}, None),
            "battery": ({"pixmaps": [battery_pixmap(22), battery_pixmap(44)], "title": "Battery",
                         "tip_title": "Battery", "tip_text": "80% (2:10 left)"}, None),
            "chat": ({"icon": "mail-read", "attention": "mail-unread", "status": "NeedsAttention",
                      "title": "Chat", "tip_title": "Chat", "tip_text": "3 unread messages"}, None),
            "weather": ({"icon": "tray-test-weather", "theme_path": icon_dir or "", "title": "Weather"}, None),
            "quiet": ({"icon": "edit-paste", "status": "Passive", "title": "Clipboard"}, None),
            "menuonly": ({"icon": "dialog-information", "item_is_menu": True, "title": "Info"},
                         entry(0, [entry(1, label="About")])),
        }
        self.items = []
        sni = Gio.DBusNodeInfo.new_for_xml(SNI_XML).interfaces[0]
        menu = Gio.DBusNodeInfo.new_for_xml(MENU_XML).interfaces[0]
        for i, name in enumerate(args.names):
            props, m = catalogue[name]
            it = Item(self, name, dict(props), m)
            it.path = "/StatusNotifierItem" if i == 0 else "/org/ayatana/NotificationItem/" + name
            self.conn.register_object(it.path, sni, self.method(it.call), self.prop(it), None)
            if m:
                self.conn.register_object(it.path + "/Menu", menu, self.method(it.menu_call), None, None)
            self.items.append(it)
        self.bus_name = f"org.kde.StatusNotifierItem-{os.getpid()}-1"
        Gio.bus_own_name_on_connection(self.conn, self.bus_name, Gio.BusNameOwnerFlags.NONE, None, None)
        Gio.bus_watch_name_on_connection(self.conn, WATCHER, Gio.BusNameWatcherFlags.NONE, self.on_watcher, None)
        if args.later:
            GLib.timeout_add(int(args.later * 1000), self.later)

    def method(self, handler):
        return lambda _c, _s, _p, _i, method, params, inv: handler(method, params, inv)

    def prop(self, item):
        return lambda _c, _s, _p, _i, prop: item.get(prop)

    def log(self, line):
        self.log_file.write(line + "\n")

    def on_watcher(self, conn, _name, _owner):
        for i, it in enumerate(self.items):
            service = self.bus_name if i == 0 else it.path
            conn.call(WATCHER, "/StatusNotifierWatcher", WATCHER, "RegisterStatusNotifierItem",
                      GLib.Variant("(s)", (service,)), None, Gio.DBusCallFlags.NONE, -1, None, None)
        self.log("registered")

    def later(self):
        for it in self.items:
            if it.name == "quiet":
                it.set("NewStatus", status="Active")
            if it.name == "chat":
                it.set("NewToolTip", tip_text="5 unread messages")
            if it.name == "network":
                it.set("NewIcon", icon="network-offline")
        self.log("later")
        return False


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--log", required=True)
    ap.add_argument("--icon-dir")
    ap.add_argument("--later", type=float, default=0)
    ap.add_argument("names", nargs="+")
    args = ap.parse_args()
    App(args)
    GLib.MainLoop().run()


if __name__ == "__main__":
    sys.exit(main())
