"""Stands in for Plasma's tray watcher and notification server on the sandbox's private bus.
Every call it gets is written to /out/desktop.log as one JSON line."""
import json
import sys

sys.path.insert(0, "/usr/lib64/python3/site-packages")
import gi  # noqa: E402

gi.require_version("Gio", "2.0")
from gi.repository import Gio, GLib  # noqa: E402

LOG = open("/out/desktop.log", "a", buffering=1)
XML = """<node>
<interface name="org.kde.StatusNotifierWatcher">
  <method name="RegisterStatusNotifierItem"><arg type="s" direction="in"/></method>
  <method name="RegisterStatusNotifierHost"><arg type="s" direction="in"/></method>
  <property name="IsStatusNotifierHostRegistered" type="b" access="read"/>
  <property name="ProtocolVersion" type="i" access="read"/>
</interface>
<interface name="org.freedesktop.Notifications">
  <method name="Notify"><arg type="s" direction="in"/><arg type="u" direction="in"/><arg type="s" direction="in"/>
    <arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="as" direction="in"/>
    <arg type="a{sv}" direction="in"/><arg type="i" direction="in"/><arg type="u" direction="out"/></method>
</interface>
</node>"""
info = Gio.DBusNodeInfo.new_for_xml(XML)


def call(conn, sender, path, interface, method, params, invocation):
    args = params.unpack()
    LOG.write(json.dumps({"method": method, "sender": sender, "args": [a if not isinstance(a, dict) else
                                                                       {k: str(v) for k, v in a.items()} for a in args]}) + "\n")
    invocation.return_value(GLib.Variant("(u)", (1,)) if method == "Notify" else None)


def prop(conn, sender, path, interface, name):
    return GLib.Variant("b", True) if name == "IsStatusNotifierHostRegistered" else GLib.Variant("i", 0)


bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
for iface, path in ((info.interfaces[0], "/StatusNotifierWatcher"), (info.interfaces[1], "/org/freedesktop/Notifications")):
    bus.register_object(path, iface, call, prop, None)
want = sys.argv[1:] or ["org.kde.StatusNotifierWatcher", "org.freedesktop.Notifications"]
for name in want:
    Gio.bus_own_name_on_connection(bus, name, Gio.BusNameOwnerFlags.NONE, None, None)
LOG.write(json.dumps({"ready": want}) + "\n")
GLib.MainLoop().run()
