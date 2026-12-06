#!/usr/bin/env python3
"""A StatusNotifierWatcher on the session bus, for scripts/test-tray-host.sh.

    fake-sni-watcher.py --host        a watcher with a registered host
    fake-sni-watcher.py --no-host     a watcher with no host (GNOME without an extension's host)
    fake-sni-watcher.py --no-property a watcher that lacks IsStatusNotifierHostRegistered

Prints READY once it owns org.kde.StatusNotifierWatcher. Commands on stdin,
one per line: `register` (a host registers: the property turns true and
StatusNotifierHostRegistered is emitted), `unregister` (the reverse), `quit`
(the process exits, so the bus name vanishes).

Needs PyGObject (python3-gi) and a session bus (run it under dbus-run-session).
"""
import os
import sys

import gi

gi.require_version("Gio", "2.0")
gi.require_version("GLib", "2.0")
from gi.repository import Gio, GLib  # noqa: E402

NAME = "org.kde.StatusNotifierWatcher"
PATH = "/StatusNotifierWatcher"


def interface_xml(with_property):
    prop = '<property name="IsStatusNotifierHostRegistered" type="b" access="read"/>' if with_property else ""
    return f"""<node><interface name="{NAME}">
  <method name="RegisterStatusNotifierItem"><arg type="s" direction="in"/></method>
  <method name="RegisterStatusNotifierHost"><arg type="s" direction="in"/></method>
  <property name="RegisteredStatusNotifierItems" type="as" access="read"/>
  {prop}
  <property name="ProtocolVersion" type="i" access="read"/>
  <signal name="StatusNotifierItemRegistered"><arg type="s"/></signal>
  <signal name="StatusNotifierItemUnregistered"><arg type="s"/></signal>
  <signal name="StatusNotifierHostRegistered"/>
  <signal name="StatusNotifierHostUnregistered"/>
</interface></node>"""


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else "--no-host"
    if mode not in ("--host", "--no-host", "--no-property"):
        sys.exit(__doc__)
    state = {"host": mode == "--host", "conn": None}
    loop = GLib.MainLoop()

    def method_call(conn, sender, path, iface, method, params, invocation):
        invocation.return_value(None)

    def get_property(conn, sender, path, iface, prop):
        if prop == "IsStatusNotifierHostRegistered":
            return GLib.Variant("b", state["host"])
        if prop == "RegisteredStatusNotifierItems":
            return GLib.Variant("as", [])
        if prop == "ProtocolVersion":
            return GLib.Variant("i", 0)
        return None

    def on_bus(conn, name):
        state["conn"] = conn
        info = Gio.DBusNodeInfo.new_for_xml(interface_xml(mode != "--no-property")).interfaces[0]
        conn.register_object(PATH, info, method_call, get_property, None)

    def on_name(conn, name):
        print("READY", flush=True)

    def on_lost(conn, name):
        print("lost the bus name", file=sys.stderr, flush=True)
        loop.quit()

    def set_host(value):
        state["host"] = value
        member = "StatusNotifierHostRegistered" if value else "StatusNotifierHostUnregistered"
        state["conn"].emit_signal(None, PATH, NAME, member, None)

    pending = {"buf": b""}

    def on_stdin(fd, condition):
        data = os.read(fd, 4096)
        if not data:
            loop.quit()
            return False
        pending["buf"] += data
        *lines, pending["buf"] = pending["buf"].split(b"\n")
        for raw in lines:
            line = raw.decode().strip()
            if line == "register":
                set_host(True)
            elif line == "unregister":
                set_host(False)
            elif line == "quit":
                loop.quit()
                return False
        return True

    Gio.bus_own_name(Gio.BusType.SESSION, NAME, Gio.BusNameOwnerFlags.NONE, on_bus, on_name, on_lost)
    GLib.io_add_watch(sys.stdin.fileno(), GLib.PRIORITY_DEFAULT, GLib.IO_IN | GLib.IO_HUP, on_stdin)
    loop.run()


if __name__ == "__main__":
    main()
