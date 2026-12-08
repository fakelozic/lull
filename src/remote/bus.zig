//! The bus thread: MPRIS (Plasma's media widget, lock screen and media keys), the tray icon with
//! its menu (StatusNotifierItem and dbusmenu), `local.lull.Control1` for second launches, and the
//! one-time notice. It owns its connection; main only leaves snapshots and nudges.
//!
//! The Rust lull had zbus and ksni do this. Here every message is written out, and everything that
//! comes in is bounded: arguments are checked, at most 16 calls are handled per wake, and asks
//! reach main through a mailbox that drops floods.

const std = @import("std");
const sys = @import("../sys.zig");
const log = @import("../log.zig");
const link = @import("../link.zig");
const timecode = @import("../timecode.zig");
const wire = @import("../dbus/wire.zig");
const Conn = @import("../dbus/conn.zig").Conn;
const icon = @import("icon.zig");
const mod = @import("mod.zig");
const plan = @import("../timer/plan.zig");
const Remote = mod.Remote;
const Held = mod.Held;
const Ask = mod.Ask;
const linux = std.os.linux;

const rate = timecode.rate;
const dbus_name = "org.freedesktop.DBus";
const dbus_path = "/org/freedesktop/DBus";
const watcher_name = "org.kde.StatusNotifierWatcher";
const item_path = "/StatusNotifierItem";
const menu_path = "/MenuBar";
const mpris_root = "org.mpris.MediaPlayer2";
const mpris_player = "org.mpris.MediaPlayer2.Player";
const control = "local.lull.Control1";
const sni = "org.kde.StatusNotifierItem";
const dbusmenu = "com.canonical.dbusmenu";
const properties = "org.freedesktop.DBus.Properties";
const no_track = "/org/mpris/MediaPlayer2/TrackList/NoTrack";
/// Calls handled before main's nudges get a look in.
const calls_per_wake = 16;
/// One wheel notch.
const notch: i32 = 120;
const volume_step: i16 = 5;
/// Activation tokens kept: a click uses one, so only the last few can ever matter.
const most_tokens = 4;

const err_unknown_method = "org.freedesktop.DBus.Error.UnknownMethod";
const err_unknown_object = "org.freedesktop.DBus.Error.UnknownObject";
const err_unknown_interface = "org.freedesktop.DBus.Error.UnknownInterface";
const err_unknown_property = "org.freedesktop.DBus.Error.UnknownProperty";
const err_read_only = "org.freedesktop.DBus.Error.PropertyReadOnly";
const err_invalid_args = "org.freedesktop.DBus.Error.InvalidArgs";
const err_access_denied = "org.freedesktop.DBus.Error.AccessDenied";
const err_failed = "org.freedesktop.DBus.Error.Failed";

const Pending = enum { mpris_name, tray_name, register, notify, popup };

const Icons = struct {
    var playing: icon.Pixmaps = undefined;
    var paused: icon.Pixmaps = undefined;
};

const Bus = struct {
    remote: *Remote,
    conn: Conn = .{},
    /// What MPRIS listeners were last told.
    shown: Held = .{},
    /// What the tray last showed.
    tray: Held = .{},
    tray_name: [64]u8 = undefined,
    tray_name_len: usize = 0,
    menu_revision: u32 = 1,
    tokens: [most_tokens]mod.Token = undefined,
    token_count: usize = 0,
    scrolled: i32 = 0,
    pending: [16]struct { serial: u32, what: Pending, watcher: u32 } = undefined,
    pending_count: usize = 0,
    /// lull's name was given up, as it shuts down.
    released: bool = false,
    /// Goes up each time the tray's watcher comes or goes. An answer from an earlier one says
    /// nothing about the watcher there is now.
    watcher: u32 = 0,

    fn expect(self: *Bus, serial: ?u32, what: Pending) void {
        const s = serial orelse return;
        if (self.pending_count == self.pending.len) return;
        self.pending[self.pending_count] = .{ .serial = s, .what = what, .watcher = self.watcher };
        self.pending_count += 1;
    }

    fn trayName(self: *const Bus) []const u8 {
        return self.tray_name[0..self.tray_name_len];
    }

    fn ask(self: *Bus, a: Ask) void {
        _ = self.remote.ask(a);
    }

    fn playing(h: *const Held) bool {
        return h.playback == .playing or h.playback == .waiting;
    }
};

/// The thread's body. Returns when the bus goes away; lull carries on without it.
pub fn serve(remote: *Remote) void {
    const S = struct {
        var bus: Bus = undefined;
    };
    S.bus = .{ .remote = remote };
    const bus = &S.bus;
    bus.conn.connect() catch |err| {
        remote.tray_online.store(false, .monotonic);
        log.warnf("remote.unavailable", "no media keys, tray or second launch: {s}", .{@errorName(err)});
        return;
    };
    icon.draw(&Icons.playing, true);
    icon.draw(&Icons.paused, false);
    const c = &bus.conn;
    _ = c.call(dbus_name, dbus_path, dbus_name, "Hello", "", .{});
    // 0: queue. The lock already keeps a second lull out, but a relaunch during the last one's fade
    // gets the lock just before that one lets go of the name; queued, it gets the name then.
    bus.expect(c.call(dbus_name, dbus_path, dbus_name, "RequestName", "su", .{ mod.name, @as(u32, 0) }), .mpris_name);
    bus.tray_name_len = (std.fmt.bufPrint(&bus.tray_name, "org.kde.StatusNotifierItem-{d}-1", .{linux.getpid()}) catch unreachable).len;
    bus.expect(c.call(dbus_name, dbus_path, dbus_name, "RequestName", "su", .{ bus.trayName(), @as(u32, 4) }), .tray_name);
    _ = c.call(dbus_name, dbus_path, dbus_name, "AddMatch", "s", .{"type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='org.kde.StatusNotifierWatcher'"});
    // Assumed online until the watcher says otherwise, as ksni did.
    remote.tray_online.store(true, .monotonic);
    register(bus);
    bus.shown = remote.now();
    bus.tray = bus.shown;
    log.notef("remote.ready", "name={s}", .{mod.name});
    loop(bus) catch |err| log.warnf("remote.lost", "the session bus went away: {s}", .{@errorName(err)});
    remote.tray_online.store(false, .monotonic);
    c.close();
}

fn loop(bus: *Bus) !void {
    const c = &bus.conn;
    var more = false;
    while (true) {
        var fds = [_]linux.pollfd{
            .{ .fd = c.fd, .events = linux.POLL.IN | if (c.wantsWrite()) @as(i16, linux.POLL.OUT) else 0, .revents = 0 },
            .{ .fd = bus.remote.nudge_fd, .events = linux.POLL.IN, .revents = 0 },
        };
        // Whole messages already read wait in the buffer: come straight back for them.
        try sys.poll(&fds, if (more) 0 else 60 * std.time.ns_per_s);
        if (fds[0].revents & (linux.POLL.HUP | linux.POLL.ERR) != 0 and fds[0].revents & linux.POLL.IN == 0) return error.Closed;
        if (fds[0].revents & linux.POLL.OUT != 0) try c.flush();
        if (fds[0].revents & linux.POLL.IN != 0) _ = try c.fill();
        if (fds[0].revents & linux.POLL.IN != 0 or more) {
            var handled: usize = 0;
            more = while (handled < calls_per_wake) : (handled += 1) {
                const m = (try c.next()) orelse break false;
                handle(bus, &m);
            } else true;
        }
        if (fds[1].revents != 0) sys.drain(bus.remote.nudge_fd);
        answerLaunches(bus);
        if (!bus.released and bus.remote.stopping_now.load(.monotonic)) {
            bus.released = true;
            _ = c.call(dbus_name, dbus_path, dbus_name, "ReleaseName", "s", .{mod.name});
        }
        follow(bus);
        try c.flush();
    }
}

// ---- following main ----

/// Tells listeners what changed since they were last told.
fn follow(bus: *Bus) void {
    const now = bus.remote.now();
    const jumped = bus.remote.jumped.swap(false, .monotonic);
    announce(bus, &bus.shown, &now, jumped);
    showTray(bus, &now);
    bus.shown = now;
    if (bus.remote.hint.swap(false, .monotonic)) sayStillHere(bus, now.playback == .playing);
    if (bus.remote.takePopup()) |popup| sayTimer(bus, &popup);
}

fn announce(bus: *Bus, old: *const Held, new: *const Held, jumped: bool) void {
    const c = &bus.conn;
    var changed: [8][]const u8 = undefined;
    var n: usize = 0;
    if (old.playback != new.playback) {
        changed[n] = "PlaybackStatus";
        n += 1;
    }
    if (old.track != new.track or old.total != new.total or !std.mem.eql(u8, old.titleText(), new.titleText()) or !std.mem.eql(u8, old.detailText(), new.detailText())) {
        changed[n] = "Metadata";
        n += 1;
    }
    if (old.volume != new.volume) {
        changed[n] = "Volume";
        n += 1;
    }
    if ((old.total > 0) != (new.total > 0)) {
        for ([_][]const u8{ "CanPlay", "CanPause", "CanSeek" }) |name| {
            changed[n] = name;
            n += 1;
        }
    }
    if (n > 0) {
        var w = c.signal(mod.object, properties, "PropertiesChanged", "sa{sv}as");
        w.string(mpris_player);
        const a = w.beginArray(8);
        for (changed[0..n]) |name| {
            w.beginStruct();
            w.string(name);
            _ = playerProperty(&w, new, name);
        }
        w.endArray(a);
        const none = w.beginArray(4);
        w.endArray(none);
        if (!c.send(&w)) log.warn("remote.signal_failed", "PropertiesChanged didn't fit");
    }
    if (jumped) {
        var w = c.signal(mod.object, mpris_player, "Seeked", "x");
        w.int64(micros(new.position));
        _ = c.send(&w);
    }
}

fn showTray(bus: *Bus, now: *const Held) void {
    const c = &bus.conn;
    const old = &bus.tray;
    if (Bus.playing(old) != Bus.playing(now)) {
        var w = c.signal(item_path, sni, "NewIcon", "");
        _ = c.send(&w);
    }
    if (old.playback != now.playback or old.problem != now.problem or old.volume != now.volume or !old.timer.eql(now.timer) or !std.mem.eql(u8, old.titleText(), now.titleText())) {
        var w = c.signal(item_path, sni, "NewToolTip", "");
        _ = c.send(&w);
    }
    if (Bus.playing(old) != Bus.playing(now) or (old.total > 0) != (now.total > 0) or old.timer.state != now.timer.state or old.timer.paused != now.timer.paused) {
        bus.menu_revision +%= 1;
        var w = c.signal(menu_path, dbusmenu, "LayoutUpdated", "ui");
        w.uint32(bus.menu_revision);
        w.int32(0);
        _ = c.send(&w);
    }
    bus.tray = now.*;
}

/// The one-time notice after the first close.
fn sayStillHere(bus: *Bus, playing: bool) void {
    const c = &bus.conn;
    const summary = if (playing) "lull is still playing" else "lull is in the tray";
    const body = "Click the ring in the tray to bring it back. Right-click it to quit.";
    var w = c.writer();
    const serial = c.nextSerial();
    const notifications = "org.freedesktop.Notifications";
    wire.begin(&w, .call, 0, serial, .{ .destination = notifications, .path = "/org/freedesktop/Notifications", .interface = notifications, .member = "Notify", .signature = "susssasa{sv}i" });
    w.string("lull");
    w.uint32(0);
    w.string("");
    w.string(summary);
    w.string(body);
    const actions = w.beginArray(4);
    w.endArray(actions);
    const hints = w.beginArray(8);
    w.entry("desktop-entry", "s", "lull");
    w.endArray(hints);
    w.int32(8000);
    if (c.send(&w)) bus.expect(serial, .notify) else log.warn("tray.notice_failed", "it didn't fit");
}

/// A phase of the timer ended: a popup that is gone after 2 seconds and stays out of the history.
fn sayTimer(bus: *Bus, popup: *const mod.Popup) void {
    const c = &bus.conn;
    var w = c.writer();
    const serial = c.nextSerial();
    const notifications = "org.freedesktop.Notifications";
    wire.begin(&w, .call, 0, serial, .{ .destination = notifications, .path = "/org/freedesktop/Notifications", .interface = notifications, .member = "Notify", .signature = "susssasa{sv}i" });
    w.string("lull");
    w.uint32(0);
    w.string("");
    w.string(popup.titleText());
    w.string(popup.bodyText());
    const actions = w.beginArray(4);
    w.endArray(actions);
    const hints = w.beginArray(8);
    w.entry("desktop-entry", "s", "lull");
    w.entry("transient", "b", true);
    w.endArray(hints);
    w.int32(2000);
    // Never logged, even on failure: the line's time would say when a phase ended.
    if (c.send(&w)) bus.expect(serial, .popup);
}

fn register(bus: *Bus) void {
    bus.expect(bus.conn.call(watcher_name, "/StatusNotifierWatcher", watcher_name, "RegisterStatusNotifierItem", "s", .{bus.trayName()}), .register);
}

// ---- what comes in ----

fn handle(bus: *Bus, m: *const wire.Message) void {
    switch (m.kind) {
        .reply, .failure => answered(bus, m),
        // Only the bus itself says who owns a name: anyone can send a signal that looks like it.
        .signal => if (m.is(dbus_name, "NameOwnerChanged") and std.mem.eql(u8, m.sender, dbus_name)) ownerChanged(bus, m),
        .call => call(bus, m) catch |err| switch (err) {
            error.BadMessage, error.TooBig => bus.conn.fail(m, err_invalid_args, "arguments of the wrong type"),
        },
        else => {},
    }
}

fn answered(bus: *Bus, m: *const wire.Message) void {
    const index = for (bus.pending[0..bus.pending_count], 0..) |p, i| {
        if (p.serial == m.reply_serial) break i;
    } else return;
    const what = bus.pending[index].what;
    const watcher = bus.pending[index].watcher;
    // Only the bus answers for itself. Calls to others may be answered by them, or failed by the bus.
    if ((what == .mpris_name or what == .tray_name) and !std.mem.eql(u8, m.sender, dbus_name)) return;
    bus.pending[index] = bus.pending[bus.pending_count - 1];
    bus.pending_count -= 1;
    const failed = m.kind == .failure;
    if (what == .register and watcher != bus.watcher) return;
    switch (what) {
        .mpris_name, .tray_name => {
            var r = m.body();
            const result = if (failed) 0 else r.uint32() catch 0;
            // 1 owner, 2 queued (it comes when the last lull lets go), 4 already ours.
            if (result != 1 and result != 2 and result != 4) log.warnf("remote.name_taken", "{s}: {s}", .{ if (what == .mpris_name) mod.name else bus.trayName(), if (failed) m.error_name else "owned by another" });
        },
        .register => if (failed) {
            bus.remote.tray_online.store(false, .monotonic);
            log.warnf("tray.offline", "no tray to register with: {s}", .{m.error_name});
        } else {
            log.note("tray.started", "online=true");
        },
        .notify => if (failed) log.warnf("tray.notice_failed", "{s}", .{m.error_name}),
        .popup => {},
    }
}

fn ownerChanged(bus: *Bus, m: *const wire.Message) void {
    var r = m.body();
    const name = r.string() catch return;
    const old = r.string() catch return;
    const new = r.string() catch return;
    if (!std.mem.eql(u8, name, watcher_name)) return;
    bus.watcher +%= 1;
    if (new.len == 0) {
        bus.remote.tray_online.store(false, .monotonic);
        log.warn("tray.offline", "the tray went away. Waiting for it");
        return;
    }
    if (old.len == 0) {
        bus.remote.tray_online.store(true, .monotonic);
        log.note("tray.online", "");
    }
    register(bus);
}

fn call(bus: *Bus, m: *const wire.Message) wire.Error!void {
    const c = &bus.conn;
    if (std.mem.eql(u8, m.interface, "org.freedesktop.DBus.Peer")) {
        if (std.mem.eql(u8, m.member, "Ping")) return c.replyEmpty(m);
        if (std.mem.eql(u8, m.member, "GetMachineId")) {
            var buf: [64]u8 = undefined;
            const id = @import("../private_file.zig").read("/etc/machine-id", &buf) catch "";
            var w = c.reply(m, "s");
            w.string(std.mem.trim(u8, id, " \n"));
            _ = c.send(&w);
            return;
        }
    }
    if (std.mem.eql(u8, m.interface, "org.freedesktop.DBus.Introspectable") and std.mem.eql(u8, m.member, "Introspect")) {
        const xml = introspection(m.path) orelse return c.fail(m, err_unknown_object, "no such object");
        var w = c.reply(m, "s");
        w.string(xml);
        _ = c.send(&w);
        return;
    }
    const at_mpris = std.mem.eql(u8, m.path, mod.object);
    const at_item = std.mem.eql(u8, m.path, item_path);
    const at_menu = std.mem.eql(u8, m.path, menu_path);
    if (!at_mpris and !at_item and !at_menu) return c.fail(m, err_unknown_object, "no such object");
    if (std.mem.eql(u8, m.interface, properties)) return propertiesCall(bus, m);
    if (at_mpris and std.mem.eql(u8, m.interface, mpris_root)) return rootCall(bus, m);
    if (at_mpris and std.mem.eql(u8, m.interface, mpris_player)) return playerCall(bus, m);
    if (at_mpris and std.mem.eql(u8, m.interface, control)) return controlCall(bus, m);
    if (at_item and std.mem.eql(u8, m.interface, sni)) return itemCall(bus, m);
    if (at_menu and std.mem.eql(u8, m.interface, dbusmenu)) return menuCall(bus, m);
    // No interface named: find the method by name, as the spec allows.
    if (m.interface.len == 0) {
        if (at_mpris) return playerCall(bus, m);
        if (at_item) return itemCall(bus, m);
        if (at_menu) return menuCall(bus, m);
    }
    c.fail(m, err_unknown_method, "no such method");
}

fn signatureIs(m: *const wire.Message, sig: []const u8) wire.Error!void {
    if (!std.mem.eql(u8, m.signature, sig)) return error.BadMessage;
}

// ---- MPRIS ----

fn rootCall(bus: *Bus, m: *const wire.Message) wire.Error!void {
    if (std.mem.eql(u8, m.member, "Raise")) {
        bus.ask(.{ .show = .{} });
    } else if (std.mem.eql(u8, m.member, "Quit")) {
        bus.ask(.quit);
    } else return bus.conn.fail(m, err_unknown_method, "no such method");
    bus.conn.replyEmpty(m);
}

fn playerCall(bus: *Bus, m: *const wire.Message) wire.Error!void {
    const c = &bus.conn;
    const member = m.member;
    if (std.mem.eql(u8, member, "Play")) {
        bus.ask(.play);
    } else if (std.mem.eql(u8, member, "Pause") or std.mem.eql(u8, member, "Stop")) {
        // Stop pauses. The spec's Stop loses the place, which for an 8 hour sound would only ever hurt.
        bus.ask(.pause);
    } else if (std.mem.eql(u8, member, "PlayPause")) {
        bus.ask(.toggle);
    } else if (std.mem.eql(u8, member, "Next") or std.mem.eql(u8, member, "Previous")) {
        // Nothing: there is no next or previous sound (CanGoNext and CanGoPrevious are false).
    } else if (std.mem.eql(u8, member, "Seek")) {
        try signatureIs(m, "x");
        var r = m.body();
        bus.ask(.{ .seek_by = frames(try r.int64()) });
    } else if (std.mem.eql(u8, member, "SetPosition")) {
        try signatureIs(m, "ox");
        var r = m.body();
        const track = try r.string();
        const position = frames(try r.int64());
        const now = bus.remote.now();
        var buf: [64]u8 = undefined;
        // The spec says to ignore a stale track or a position outside it.
        if (position >= 0 and std.mem.eql(u8, track, trackPath(&now, &buf)) and @as(u64, @intCast(position)) <= now.total) {
            bus.ask(.{ .seek_to = .{ .track = now.track, .frame = @intCast(position) } });
        }
    } else if (std.mem.eql(u8, member, "OpenUri")) {
        try signatureIs(m, "s");
        var r = m.body();
        const uri = try r.string();
        var path_buf: [4096]u8 = undefined;
        var file: sys.Path = .{};
        const path = fileOf(uri, &path_buf) orelse return c.fail(m, err_access_denied, "only sounds inside ~/Music");
        if (!mod.insideMusic(path, bus.remote.music.slice(), &file)) return c.fail(m, err_access_denied, "only sounds inside ~/Music");
        bus.ask(.{ .open = file });
    } else return c.fail(m, err_unknown_method, "no such method");
    c.replyEmpty(m);
}

fn status(playback: link.Playback) []const u8 {
    return switch (playback) {
        // Waiting still means "press pause to stop it", so it reads as playing.
        .playing, .waiting => "Playing",
        .paused => "Paused",
        .empty => "Stopped",
    };
}

fn trackPath(now: *const Held, buf: *[64]u8) []const u8 {
    if (now.total == 0) return no_track;
    return std.fmt.bufPrint(buf, "/local/lull/track/{d}", .{now.track}) catch unreachable;
}

const root_names = [_][]const u8{ "CanQuit", "CanRaise", "HasTrackList", "Identity", "DesktopEntry", "SupportedUriSchemes", "SupportedMimeTypes" };
const player_names = [_][]const u8{ "PlaybackStatus", "Metadata", "Volume", "Position", "Rate", "MinimumRate", "MaximumRate", "CanGoNext", "CanGoPrevious", "CanPlay", "CanPause", "CanSeek", "CanControl" };

fn rootProperty(w: *wire.Writer, name: []const u8) bool {
    const eq = std.mem.eql;
    if (eq(u8, name, "CanQuit") or eq(u8, name, "CanRaise")) {
        w.variant("b");
        w.boolean(true);
    } else if (eq(u8, name, "HasTrackList")) {
        w.variant("b");
        w.boolean(false);
    } else if (eq(u8, name, "Identity") or eq(u8, name, "DesktopEntry")) {
        // lull's name is lowercase everywhere it is shown.
        w.variant("s");
        w.string("lull");
    } else if (eq(u8, name, "SupportedUriSchemes")) {
        w.variant("as");
        w.value("as", &[_][]const u8{"file"});
    } else if (eq(u8, name, "SupportedMimeTypes")) {
        w.variant("as");
        w.value("as", &[_][]const u8{ "audio/ogg", "audio/opus" });
    } else return false;
    return true;
}

fn playerProperty(w: *wire.Writer, now: *const Held, name: []const u8) bool {
    const eq = std.mem.eql;
    if (eq(u8, name, "PlaybackStatus")) {
        w.variant("s");
        w.string(status(now.playback));
    } else if (eq(u8, name, "Metadata")) {
        w.variant("a{sv}");
        const a = w.beginArray(8);
        var buf: [64]u8 = undefined;
        w.beginStruct();
        w.string("mpris:trackid");
        w.variant("o");
        w.path(trackPath(now, &buf));
        if (now.total > 0) {
            w.entry("mpris:length", "x", micros(now.total));
            w.entry("xesam:title", "s", now.titleText());
            // Plasma prints the artist as the second line, where the window has "with thunder".
            if (now.detail_len > 0) w.entry("xesam:artist", "as", &[_][]const u8{now.detailText()});
        }
        w.endArray(a);
    } else if (eq(u8, name, "Volume")) {
        w.variant("d");
        w.double(@as(f64, @floatFromInt(now.volume)) / 100.0);
    } else if (eq(u8, name, "Position")) {
        w.variant("x");
        w.int64(micros(now.position));
    } else if (eq(u8, name, "Rate") or eq(u8, name, "MinimumRate") or eq(u8, name, "MaximumRate")) {
        w.variant("d");
        w.double(1.0);
    } else if (eq(u8, name, "CanGoNext") or eq(u8, name, "CanGoPrevious")) {
        w.variant("b");
        w.boolean(false);
    } else if (eq(u8, name, "CanPlay") or eq(u8, name, "CanPause") or eq(u8, name, "CanSeek")) {
        w.variant("b");
        w.boolean(now.total > 0);
    } else if (eq(u8, name, "CanControl")) {
        w.variant("b");
        w.boolean(true);
    } else return false;
    return true;
}

fn micros(f: u64) i64 {
    return @intCast(@divTrunc(@as(i128, f) * std.time.us_per_s, rate));
}

fn frames(us: i64) i64 {
    // Can't overflow: the result is smaller than the input.
    return @intCast(@divTrunc(@as(i128, us) * rate, std.time.us_per_s));
}

/// The path in a `file://` URI.
fn fileOf(uri: []const u8, buf: *[4096]u8) ?[]const u8 {
    if (uri.len > 3 * 4096 or !std.mem.startsWith(u8, uri, "file://")) return null;
    var rest = uri["file://".len..];
    if (std.mem.startsWith(u8, rest, "localhost")) rest = rest["localhost".len..];
    if (rest.len == 0 or rest[0] != '/') return null;
    var len: usize = 0;
    var i: usize = 0;
    while (i < rest.len) : (len += 1) {
        if (len == buf.len) return null;
        if (rest[i] == '%') {
            if (i + 3 > rest.len) return null;
            buf[len] = std.fmt.parseInt(u8, rest[i + 1 .. i + 3], 16) catch return null;
            if (buf[len] == 0) return null;
            i += 3;
        } else {
            buf[len] = rest[i];
            i += 1;
        }
    }
    return buf[0..len];
}

// ---- second launches ----

fn controlCall(bus: *Bus, m: *const wire.Message) wire.Error!void {
    const c = &bus.conn;
    // ShowTimer is Show with `--timer` and `--focus` added. Show stays as it was for older callers.
    const with_timer = std.mem.eql(u8, m.member, "ShowTimer");
    if (!with_timer and !std.mem.eql(u8, m.member, "Show")) return c.fail(m, err_unknown_method, "no such method");
    try signatureIs(m, if (with_timer) "sbxsbs" else "sbxs");
    if (bus.remote.stopping_now.load(.monotonic)) return c.fail(m, err_failed, "shutting down");
    var r = m.body();
    const token = try r.string();
    const play = try r.boolean();
    const at = try r.int64();
    const file = try r.string();
    var launch: mod.Launch = .{ .token = .from(token), .play = play, .at = if (at >= 0) @intCast(at) else null };
    if (with_timer) {
        launch.timer = try r.boolean();
        const focus = try r.string();
        if (focus.len > 0) launch.focus = plan.Slot.parse(focus) orelse return c.fail(m, err_invalid_args, "a slot is like 30/5, 1 to 999 minutes each");
    }
    if (file.len > 0) {
        var path: sys.Path = .{};
        if (!mod.insideMusic(file, bus.remote.music.slice(), &path)) return c.fail(m, err_access_denied, "only sounds inside ~/Music");
        launch.file = path;
    }
    // The answer is main's, once it has really taken the launch (see `answerLaunches`). Told no,
    // or hearing nothing, the second lull waits for this one to go and starts afresh.
    if (m.wantsReply()) launch.caller = .from(m.sender, m.serial);
    if (!bus.remote.ask(.{ .launch = launch })) return c.fail(m, err_failed, "busy, try again");
}

/// Passes on main's answers to second launches.
fn answerLaunches(bus: *Bus) void {
    while (bus.remote.answers.pop()) |a| {
        if (a.taken) {
            bus.conn.replyEmptyTo(a.caller.sender(), a.caller.serial);
        } else {
            bus.conn.failTo(a.caller.sender(), a.caller.serial, err_failed, "shutting down");
        }
    }
}

/// What became of handing a launch over.
pub const Handoff = enum {
    /// The running lull took it.
    done,
    /// It refused the file.
    refused,
    /// Nobody answered: still starting, shutting down, or no bus.
    not_ready,
};

/// What a second launch asks the timer for.
pub const TimerAsk = struct {
    /// Open at the Timer drawer.
    open: bool = false,
    /// Start this slot now.
    focus: ?plan.Slot = null,
};

/// Asks the running lull to take this launch over. Blocks for at most two seconds.
pub fn handOver(token: ?[]const u8, play: bool, at: ?u64, file: ?[]const u8, timer: TimerAsk) Handoff {
    const S = struct {
        var conn: Conn = .{};
    };
    const c = &S.conn;
    c.connect() catch return .not_ready;
    defer c.close();
    _ = c.call(dbus_name, dbus_path, dbus_name, "Hello", "", .{});
    var w = c.writer();
    const serial = c.nextSerial();
    const with_timer = timer.open or timer.focus != null;
    wire.begin(&w, .call, 0, serial, .{ .destination = mod.name, .path = mod.object, .interface = control, .member = if (with_timer) "ShowTimer" else "Show", .signature = if (with_timer) "sbxsbs" else "sbxs" });
    w.string(token orelse "");
    w.boolean(play);
    w.int64(if (at) |a| @intCast(@min(a, std.math.maxInt(i64))) else -1);
    w.string(file orelse "");
    if (with_timer) {
        w.boolean(timer.open);
        var slot_buf: [16]u8 = undefined;
        w.string(if (timer.focus) |slot| std.fmt.bufPrint(&slot_buf, "{f}", .{slot}) catch "" else "");
    }
    if (!c.send(&w)) return .not_ready;
    const deadline = sys.monoNs() + 2 * std.time.ns_per_s;
    while (true) {
        c.flush() catch return .not_ready;
        while (c.next() catch return .not_ready) |m| {
            if (m.reply_serial != serial) continue;
            if (m.kind == .reply) return .done;
            return if (std.mem.endsWith(u8, m.error_name, ".AccessDenied")) .refused else .not_ready;
        }
        const now = sys.monoNs();
        if (now >= deadline) return .not_ready;
        var fds = [_]linux.pollfd{.{ .fd = c.fd, .events = linux.POLL.IN | if (c.wantsWrite()) @as(i16, linux.POLL.OUT) else 0, .revents = 0 }};
        sys.poll(&fds, deadline - now) catch return .not_ready;
        if (fds[0].revents & linux.POLL.IN != 0) _ = c.fill() catch return .not_ready;
    }
}

// ---- the tray ----

fn itemCall(bus: *Bus, m: *const wire.Message) wire.Error!void {
    const c = &bus.conn;
    const member = m.member;
    if (std.mem.eql(u8, member, "Activate")) {
        try signatureIs(m, "ii");
        bus.ask(.{ .show_or_hide = takeToken(bus) });
    } else if (std.mem.eql(u8, member, "SecondaryActivate")) {
        try signatureIs(m, "ii");
        bus.ask(.toggle);
    } else if (std.mem.eql(u8, member, "Scroll")) {
        try signatureIs(m, "is");
        var r = m.body();
        const delta = try r.int32();
        const orientation = try r.string();
        if (!std.ascii.eqlIgnoreCase(orientation, "vertical")) return c.replyEmpty(m);
        // Touchpads send many small deltas, wheels send whole notches.
        bus.scrolled = std.math.clamp(bus.scrolled +| std.math.clamp(delta, -4 * notch, 4 * notch), -8 * notch, 8 * notch);
        const notches = @divTrunc(bus.scrolled, notch);
        if (notches != 0) {
            bus.scrolled -= notches * notch;
            bus.ask(.{ .volume_by = @as(i16, @intCast(notches)) * volume_step });
        }
    } else if (std.mem.eql(u8, member, "ProvideXdgActivationToken")) {
        try signatureIs(m, "s");
        var r = m.body();
        const token = mod.Token.from(try r.string());
        // Any program can call this, as often as it likes: only the last few are kept.
        if (token.len > 0) {
            if (bus.token_count == most_tokens) {
                std.mem.copyForwards(mod.Token, bus.tokens[0 .. most_tokens - 1], bus.tokens[1..]);
                bus.token_count -= 1;
            }
            bus.tokens[bus.token_count] = token;
            bus.token_count += 1;
        }
    } else if (std.mem.eql(u8, member, "ContextMenu")) {
        return c.fail(m, err_unknown_method, "use the menu");
    } else return c.fail(m, err_unknown_method, "no such method");
    c.replyEmpty(m);
}

/// The token sent for this click: the tray sends it just before it reports the click.
fn takeToken(bus: *Bus) mod.Token {
    if (bus.token_count == 0) return .{};
    bus.token_count -= 1;
    const token = bus.tokens[bus.token_count];
    bus.token_count = 0;
    return token;
}

const item_names = [_][]const u8{ "Category", "Id", "Title", "Status", "WindowId", "IconThemePath", "Menu", "ItemIsMenu", "IconName", "IconPixmap", "OverlayIconName", "OverlayIconPixmap", "AttentionIconName", "AttentionIconPixmap", "AttentionMovieName", "ToolTip" };

fn pixmaps(w: *wire.Writer, playing: ?bool) void {
    const a = w.beginArray(8);
    if (playing) |p| {
        const set = if (p) &Icons.playing else &Icons.paused;
        for (icon.sizes, 0..) |size, which| {
            w.beginStruct();
            w.int32(@intCast(size));
            w.int32(@intCast(size));
            const bytes = w.beginArray(1);
            const data = set.of(which);
            if (w.len + data.len <= w.buf.len) {
                @memcpy(w.buf[w.len..][0..data.len], data);
                w.len += data.len;
            } else w.overflow = true;
            w.endArray(bytes);
        }
    }
    w.endArray(a);
}

fn itemProperty(w: *wire.Writer, now: *const Held, name: []const u8) bool {
    const eq = std.mem.eql;
    if (eq(u8, name, "Category")) {
        w.variant("s");
        w.string("ApplicationStatus");
    } else if (eq(u8, name, "Id") or eq(u8, name, "Title")) {
        w.variant("s");
        w.string("lull");
    } else if (eq(u8, name, "Status")) {
        w.variant("s");
        w.string("Active");
    } else if (eq(u8, name, "WindowId")) {
        w.variant("i");
        w.int32(0);
    } else if (eq(u8, name, "IconThemePath") or eq(u8, name, "IconName") or eq(u8, name, "OverlayIconName") or eq(u8, name, "AttentionIconName") or eq(u8, name, "AttentionMovieName")) {
        w.variant("s");
        w.string("");
    } else if (eq(u8, name, "Menu")) {
        w.variant("o");
        w.path(menu_path);
    } else if (eq(u8, name, "ItemIsMenu")) {
        w.variant("b");
        w.boolean(false);
    } else if (eq(u8, name, "IconPixmap")) {
        w.variant("a(iiay)");
        pixmaps(w, Bus.playing(now));
    } else if (eq(u8, name, "OverlayIconPixmap") or eq(u8, name, "AttentionIconPixmap")) {
        w.variant("a(iiay)");
        pixmaps(w, null);
    } else if (eq(u8, name, "ToolTip")) {
        w.variant("(sa(iiay)ss)");
        w.beginStruct();
        w.string("");
        pixmaps(w, null);
        // Plasma reads tooltips as markup, and file names are not markup.
        var title_buf: [256 * 5]u8 = undefined;
        w.string(escaped(if (now.title_len == 0) "lull" else now.titleText(), &title_buf));
        const state = switch (now.playback) {
            .waiting => if (now.problem == .no_device) "Waiting for a sound device" else "Waiting for the speakers",
            .playing => "Playing",
            .paused => "Paused",
            .empty => "No sound",
        };
        var description: [128]u8 = undefined;
        w.string(tipText(&description, now, state));
    } else return false;
    return true;
}

/// The tooltip's second line: the sound, then the timer if one runs. Its seconds are left out, so
/// the tooltip changes only at a start, a pause, a phase or a stop.
fn tipText(buf: []u8, now: *const Held, state: []const u8) []const u8 {
    const t = now.timer;
    const timer: []const u8 = switch (t.state) {
        .off => "",
        .focus => if (t.paused) ". Focus timer paused" else ". Focus timer",
        .rest => if (t.paused) ". Break timer paused" else ". Break timer",
    };
    if (t.state == .off) return std.fmt.bufPrint(buf, "{s}, volume {d}%", .{ state, now.volume }) catch "";
    return std.fmt.bufPrint(buf, "{s}, volume {d}%{s}, {d} min", .{ state, now.volume, timer, t.minutes }) catch "";
}

fn escaped(text: []const u8, buf: []u8) []const u8 {
    var len: usize = 0;
    for (text) |ch| {
        const piece: []const u8 = switch (ch) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            else => &.{ch},
        };
        if (len + piece.len > buf.len) break;
        @memcpy(buf[len..][0..piece.len], piece);
        len += piece.len;
    }
    return buf[0..len];
}

// ---- the tray's menu ----

const Item = struct { id: i32, label: []const u8 = "", separator: bool = false };

/// The highest item id there is.
const last_id = 6;

/// The menu's items as they are now. The timer's two show only while it runs.
const Items = struct {
    list: [6]Item = undefined,
    len: usize = 0,

    fn add(self: *Items, item: Item) void {
        self.list[self.len] = item;
        self.len += 1;
    }

    fn slice(self: *const Items) []const Item {
        return self.list[0..self.len];
    }

    fn find(self: *const Items, id: i32) ?Item {
        for (self.slice()) |item| if (item.id == id) return item;
        return null;
    }
};

fn menuItems(now: *const Held) Items {
    var items: Items = .{};
    items.add(.{ .id = 1, .label = if (Bus.playing(now)) "Pause" else "Play" });
    if (now.timer.state != .off) {
        items.add(.{ .id = 5, .label = if (now.timer.paused) "Resume timer" else "Pause timer" });
        items.add(.{ .id = 6, .label = "Stop timer" });
    }
    items.add(.{ .id = 2, .label = "Open lull" });
    items.add(.{ .id = 3, .separator = true });
    items.add(.{ .id = 4, .label = "Quit" });
    return items;
}

fn wanted(names: []const []const u8, name: []const u8) bool {
    if (names.len == 0) return true;
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn itemProperties(w: *wire.Writer, now: *const Held, id: i32, names: []const []const u8) void {
    const a = w.beginArray(8);
    if (id == 0) {
        if (wanted(names, "children-display")) w.entry("children-display", "s", "submenu");
    } else for (menuItems(now).slice()) |item| if (item.id == id) {
        if (item.separator) {
            if (wanted(names, "type")) w.entry("type", "s", "separator");
        } else {
            if (wanted(names, "label")) w.entry("label", "s", item.label);
            if (wanted(names, "enabled")) w.entry("enabled", "b", item.id != 1 or now.total > 0);
        }
        if (wanted(names, "visible")) w.entry("visible", "b", true);
    };
    w.endArray(a);
}

fn layout(w: *wire.Writer, now: *const Held, id: i32, depth: i32, names: []const []const u8) void {
    w.beginStruct();
    w.int32(id);
    itemProperties(w, now, id, names);
    const children = w.beginArray(1);
    if (id == 0 and depth != 0) for (menuItems(now).slice()) |item| {
        w.variant("(ia{sv}av)");
        layout(w, now, item.id, 0, names);
    };
    w.endArray(children);
}

fn readNames(r: *wire.Reader, out: *[16][]const u8) wire.Error![]const []const u8 {
    const end = try r.arrayEnd(4);
    var n: usize = 0;
    while (r.pos < end) {
        const name = try r.string();
        if (n < out.len) {
            out[n] = name;
            n += 1;
        }
    }
    return out[0..n];
}

fn menuCall(bus: *Bus, m: *const wire.Message) wire.Error!void {
    const c = &bus.conn;
    const now = bus.remote.now();
    const member = m.member;
    var r = m.body();
    var names_buf: [16][]const u8 = undefined;
    if (std.mem.eql(u8, member, "GetLayout")) {
        try signatureIs(m, "iias");
        const parent = try r.int32();
        const depth = try r.int32();
        const names = try readNames(&r, &names_buf);
        if (parent != 0 and menuItems(&now).find(parent) == null) return c.fail(m, err_invalid_args, "parentId not found");
        var w = c.reply(m, "u(ia{sv}av)");
        w.uint32(bus.menu_revision);
        layout(&w, &now, parent, depth, names);
        _ = c.send(&w);
    } else if (std.mem.eql(u8, member, "GetGroupProperties")) {
        try signatureIs(m, "aias");
        var ids: [8]i32 = undefined;
        var count: usize = 0;
        const end = try r.arrayEnd(4);
        const asked_for_all = r.pos == end;
        while (r.pos < end) {
            const id = try r.int32();
            if (count < ids.len and id >= 0 and id <= last_id) {
                ids[count] = id;
                count += 1;
            }
        }
        const names = try readNames(&r, &names_buf);
        if (asked_for_all) {
            ids[0] = 0;
            count = 1;
            for (menuItems(&now).slice()) |item| {
                ids[count] = item.id;
                count += 1;
            }
        }
        var w = c.reply(m, "a(ia{sv})");
        const a = w.beginArray(8);
        for (ids[0..count]) |id| {
            w.beginStruct();
            w.int32(id);
            itemProperties(&w, &now, id, names);
        }
        w.endArray(a);
        _ = c.send(&w);
    } else if (std.mem.eql(u8, member, "GetProperty")) {
        try signatureIs(m, "is");
        const id = try r.int32();
        const name = try r.string();
        const item = menuItems(&now).find(id) orelse return c.fail(m, err_invalid_args, "id not found");
        var w = c.reply(m, "v");
        if (std.mem.eql(u8, name, "label") and !item.separator) {
            w.variant("s");
            w.string(item.label);
        } else if (std.mem.eql(u8, name, "enabled") and !item.separator) {
            w.variant("b");
            w.boolean(item.id != 1 or now.total > 0);
        } else if (std.mem.eql(u8, name, "type") and item.separator) {
            w.variant("s");
            w.string("separator");
        } else if (std.mem.eql(u8, name, "visible")) {
            w.variant("b");
            w.boolean(true);
        } else return c.fail(m, err_invalid_args, "property not found");
        _ = c.send(&w);
    } else if (std.mem.eql(u8, member, "Event")) {
        try signatureIs(m, "isvu");
        const id = try r.int32();
        const event = try r.string();
        if (id < 0 or id > last_id) return c.fail(m, err_invalid_args, "id not found");
        if (std.mem.eql(u8, event, "clicked")) menuClicked(bus, &now, id);
        c.replyEmpty(m);
    } else if (std.mem.eql(u8, member, "EventGroup")) {
        try signatureIs(m, "a(isvu)");
        const end = try r.arrayEnd(8);
        var w_missing: [8]i32 = undefined;
        var missing: usize = 0;
        var total: usize = 0;
        while (r.pos < end) {
            try r.alignTo(8);
            const id = try r.int32();
            const event = try r.string();
            const sig = try r.variant();
            try r.skip(sig);
            _ = try r.uint32();
            total += 1;
            if (id < 0 or id > last_id) {
                if (missing < w_missing.len) {
                    w_missing[missing] = id;
                    missing += 1;
                }
                continue;
            }
            if (std.mem.eql(u8, event, "clicked")) menuClicked(bus, &now, id);
        }
        if (total == 0 or missing == total) return c.fail(m, err_invalid_args, "none of the ids can be found");
        var w = c.reply(m, "ai");
        const a = w.beginArray(4);
        for (w_missing[0..missing]) |id| w.int32(id);
        w.endArray(a);
        _ = c.send(&w);
    } else if (std.mem.eql(u8, member, "AboutToShow")) {
        try signatureIs(m, "i");
        const id = try r.int32();
        if (id < 0 or id > last_id) return c.fail(m, err_invalid_args, "id not found");
        var w = c.reply(m, "b");
        w.boolean(false);
        _ = c.send(&w);
    } else if (std.mem.eql(u8, member, "AboutToShowGroup")) {
        var w = c.reply(m, "aiai");
        const a = w.beginArray(4);
        w.endArray(a);
        const b = w.beginArray(4);
        w.endArray(b);
        _ = c.send(&w);
    } else return c.fail(m, err_unknown_method, "no such method");
}

fn menuClicked(bus: *Bus, now: *const Held, id: i32) void {
    switch (id) {
        1 => if (now.total > 0) bus.ask(.toggle),
        2 => bus.ask(.{ .show = takeToken(bus) }),
        4 => bus.ask(.quit),
        5 => switch (now.timer.state) {
            .off => {},
            else => bus.ask(if (now.timer.paused) .timer_resume else .timer_pause),
        },
        6 => if (now.timer.state != .off) bus.ask(.timer_stop),
        else => {},
    }
}

const menu_names = [_][]const u8{ "Version", "TextDirection", "Status", "IconThemePath" };

fn menuProperty(w: *wire.Writer, name: []const u8) bool {
    const eq = std.mem.eql;
    if (eq(u8, name, "Version")) {
        w.variant("u");
        w.uint32(3);
    } else if (eq(u8, name, "TextDirection")) {
        w.variant("s");
        w.string("ltr");
    } else if (eq(u8, name, "Status")) {
        w.variant("s");
        w.string("normal");
    } else if (eq(u8, name, "IconThemePath")) {
        w.variant("as");
        w.value("as", &[_][]const u8{});
    } else return false;
    return true;
}

// ---- properties ----

const Interface = enum { root, player, control, item, menu };

fn interfaceOf(path: []const u8, name: []const u8) ?Interface {
    if (std.mem.eql(u8, path, mod.object)) {
        if (std.mem.eql(u8, name, mpris_root)) return .root;
        if (std.mem.eql(u8, name, mpris_player)) return .player;
        if (std.mem.eql(u8, name, control)) return .control;
    } else if (std.mem.eql(u8, path, item_path)) {
        if (std.mem.eql(u8, name, sni)) return .item;
    } else if (std.mem.eql(u8, path, menu_path)) {
        if (std.mem.eql(u8, name, dbusmenu)) return .menu;
    }
    return null;
}

fn property(w: *wire.Writer, which: Interface, now: *const Held, name: []const u8) bool {
    return switch (which) {
        .root => rootProperty(w, name),
        .player => playerProperty(w, now, name),
        .control => false,
        .item => itemProperty(w, now, name),
        .menu => menuProperty(w, name),
    };
}

fn propertiesCall(bus: *Bus, m: *const wire.Message) wire.Error!void {
    const c = &bus.conn;
    var r = m.body();
    const now = bus.remote.now();
    if (std.mem.eql(u8, m.member, "Get")) {
        try signatureIs(m, "ss");
        const which = interfaceOf(m.path, try r.string()) orelse return c.fail(m, err_unknown_interface, "no such interface");
        const name = try r.string();
        var w = c.reply(m, "v");
        if (!property(&w, which, &now, name)) return c.fail(m, err_unknown_property, "no such property");
        if (!c.send(&w)) log.warn("remote.reply_failed", "a property didn't fit");
    } else if (std.mem.eql(u8, m.member, "GetAll")) {
        try signatureIs(m, "s");
        const which = interfaceOf(m.path, try r.string()) orelse return c.fail(m, err_unknown_interface, "no such interface");
        const names: []const []const u8 = switch (which) {
            .root => &root_names,
            .player => &player_names,
            .control => &.{},
            .item => &item_names,
            .menu => &menu_names,
        };
        var w = c.reply(m, "a{sv}");
        const a = w.beginArray(8);
        for (names) |name| {
            w.beginStruct();
            w.string(name);
            _ = property(&w, which, &now, name);
        }
        w.endArray(a);
        if (!c.send(&w)) log.warn("remote.reply_failed", "the properties didn't fit");
    } else if (std.mem.eql(u8, m.member, "Set")) {
        try signatureIs(m, "ssv");
        const which = interfaceOf(m.path, try r.string()) orelse return c.fail(m, err_unknown_interface, "no such interface");
        const name = try r.string();
        const sig = try r.variant();
        if (which == .player and std.mem.eql(u8, sig, "d")) {
            const value = try r.double();
            if (std.mem.eql(u8, name, "Volume")) {
                if (std.math.isFinite(value)) bus.ask(.{ .volume = @intFromFloat(@round(std.math.clamp(value, 0, 1) * 100)) });
                return c.replyEmpty(m);
            }
            if (std.mem.eql(u8, name, "Rate")) {
                // Only 1.0 exists, and the spec says 0 means pause.
                if (value == 0) bus.ask(.pause);
                return c.replyEmpty(m);
            }
        }
        c.fail(m, err_read_only, "it can't be set");
    } else c.fail(m, err_unknown_method, "no such method");
}

// ---- introspection ----

fn introspection(path: []const u8) ?[]const u8 {
    const head = "<!DOCTYPE node PUBLIC \"-//freedesktop//DTD D-BUS Object Introspection 1.0//EN\" \"http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd\">\n<node>";
    const common =
        \\<interface name="org.freedesktop.DBus.Peer"><method name="Ping"/><method name="GetMachineId"><arg type="s" direction="out"/></method></interface>
        \\<interface name="org.freedesktop.DBus.Introspectable"><method name="Introspect"><arg type="s" direction="out"/></method></interface>
        \\<interface name="org.freedesktop.DBus.Properties"><method name="Get"><arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="v" direction="out"/></method><method name="GetAll"><arg type="s" direction="in"/><arg type="a{sv}" direction="out"/></method><method name="Set"><arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="v" direction="in"/></method><signal name="PropertiesChanged"><arg type="s"/><arg type="a{sv}"/><arg type="as"/></signal></interface>
    ;
    if (std.mem.eql(u8, path, "/")) return head ++ "<node name=\"org\"/><node name=\"StatusNotifierItem\"/><node name=\"MenuBar\"/></node>";
    if (std.mem.eql(u8, path, "/org")) return head ++ "<node name=\"mpris\"/></node>";
    if (std.mem.eql(u8, path, "/org/mpris")) return head ++ "<node name=\"MediaPlayer2\"/></node>";
    if (std.mem.eql(u8, path, mod.object)) return head ++ common ++
        \\<interface name="org.mpris.MediaPlayer2"><method name="Raise"/><method name="Quit"/><property name="CanQuit" type="b" access="read"/><property name="CanRaise" type="b" access="read"/><property name="HasTrackList" type="b" access="read"/><property name="Identity" type="s" access="read"/><property name="DesktopEntry" type="s" access="read"/><property name="SupportedUriSchemes" type="as" access="read"/><property name="SupportedMimeTypes" type="as" access="read"/></interface>
        \\<interface name="org.mpris.MediaPlayer2.Player"><method name="Next"/><method name="Previous"/><method name="Pause"/><method name="PlayPause"/><method name="Stop"/><method name="Play"/><method name="Seek"><arg type="x" direction="in"/></method><method name="SetPosition"><arg type="o" direction="in"/><arg type="x" direction="in"/></method><method name="OpenUri"><arg type="s" direction="in"/></method><signal name="Seeked"><arg type="x"/></signal><property name="PlaybackStatus" type="s" access="read"/><property name="Rate" type="d" access="readwrite"/><property name="Metadata" type="a{sv}" access="read"/><property name="Volume" type="d" access="readwrite"/><property name="Position" type="x" access="read"/><property name="MinimumRate" type="d" access="read"/><property name="MaximumRate" type="d" access="read"/><property name="CanGoNext" type="b" access="read"/><property name="CanGoPrevious" type="b" access="read"/><property name="CanPlay" type="b" access="read"/><property name="CanPause" type="b" access="read"/><property name="CanSeek" type="b" access="read"/><property name="CanControl" type="b" access="read"/></interface>
        \\<interface name="local.lull.Control1"><method name="Show"><arg name="token" type="s" direction="in"/><arg name="play" type="b" direction="in"/><arg name="at" type="x" direction="in"/><arg name="file" type="s" direction="in"/></method><method name="ShowTimer"><arg name="token" type="s" direction="in"/><arg name="play" type="b" direction="in"/><arg name="at" type="x" direction="in"/><arg name="file" type="s" direction="in"/><arg name="timer" type="b" direction="in"/><arg name="focus" type="s" direction="in"/></method></interface>
        \\</node>
    ;
    if (std.mem.eql(u8, path, item_path)) return head ++ common ++
        \\<interface name="org.kde.StatusNotifierItem"><method name="ContextMenu"><arg type="i" direction="in"/><arg type="i" direction="in"/></method><method name="Activate"><arg type="i" direction="in"/><arg type="i" direction="in"/></method><method name="SecondaryActivate"><arg type="i" direction="in"/><arg type="i" direction="in"/></method><method name="Scroll"><arg type="i" direction="in"/><arg type="s" direction="in"/></method><method name="ProvideXdgActivationToken"><arg type="s" direction="in"/></method><signal name="NewTitle"/><signal name="NewIcon"/><signal name="NewAttentionIcon"/><signal name="NewOverlayIcon"/><signal name="NewToolTip"/><signal name="NewStatus"><arg type="s"/></signal><property name="Category" type="s" access="read"/><property name="Id" type="s" access="read"/><property name="Title" type="s" access="read"/><property name="Status" type="s" access="read"/><property name="WindowId" type="i" access="read"/><property name="IconThemePath" type="s" access="read"/><property name="Menu" type="o" access="read"/><property name="ItemIsMenu" type="b" access="read"/><property name="IconName" type="s" access="read"/><property name="IconPixmap" type="a(iiay)" access="read"/><property name="OverlayIconName" type="s" access="read"/><property name="OverlayIconPixmap" type="a(iiay)" access="read"/><property name="AttentionIconName" type="s" access="read"/><property name="AttentionIconPixmap" type="a(iiay)" access="read"/><property name="AttentionMovieName" type="s" access="read"/><property name="ToolTip" type="(sa(iiay)ss)" access="read"/></interface>
        \\</node>
    ;
    if (std.mem.eql(u8, path, menu_path)) return head ++ common ++
        \\<interface name="com.canonical.dbusmenu"><method name="GetLayout"><arg type="i" direction="in"/><arg type="i" direction="in"/><arg type="as" direction="in"/><arg type="u" direction="out"/><arg type="(ia{sv}av)" direction="out"/></method><method name="GetGroupProperties"><arg type="ai" direction="in"/><arg type="as" direction="in"/><arg type="a(ia{sv})" direction="out"/></method><method name="GetProperty"><arg type="i" direction="in"/><arg type="s" direction="in"/><arg type="v" direction="out"/></method><method name="Event"><arg type="i" direction="in"/><arg type="s" direction="in"/><arg type="v" direction="in"/><arg type="u" direction="in"/></method><method name="EventGroup"><arg type="a(isvu)" direction="in"/><arg type="ai" direction="out"/></method><method name="AboutToShow"><arg type="i" direction="in"/><arg type="b" direction="out"/></method><method name="AboutToShowGroup"><arg type="ai" direction="in"/><arg type="ai" direction="out"/><arg type="ai" direction="out"/></method><signal name="ItemsPropertiesUpdated"><arg type="a(ia{sv})"/><arg type="a(ias)"/></signal><signal name="LayoutUpdated"><arg type="u"/><arg type="i"/></signal><signal name="ItemActivationRequested"><arg type="i"/><arg type="u"/></signal><property name="Version" type="u" access="read"/><property name="TextDirection" type="s" access="read"/><property name="Status" type="s" access="read"/><property name="IconThemePath" type="as" access="read"/></interface>
        \\</node>
    ;
    return null;
}

const testing = std.testing;

test "times convert without overflow" {
    try testing.expectEqual(@as(i64, 1_000_000), micros(48_000));
    try testing.expectEqual(@as(i64, -1_440_000), frames(-30_000_000));
    try testing.expect(frames(std.math.maxInt(i64)) > 0 and frames(std.math.minInt(i64)) < 0);
}

test "file URIs decode and others are refused" {
    var buf: [4096]u8 = undefined;
    try testing.expectEqualStrings("/m/Rain (8h).opus", fileOf("file:///m/Rain%20%288h%29.opus", &buf).?);
    try testing.expectEqualStrings("/m/a.opus", fileOf("file://localhost/m/a.opus", &buf).?);
    for ([_][]const u8{ "http://x/a.opus", "file://host/a", "file:///a%2", "file:///a%zz", "file:///a%00b", "/a" }) |bad| {
        try testing.expect(fileOf(bad, &buf) == null);
    }
}

test "the menu's layout and the tray's properties fit and parse" {
    var buf: [192 * 1024]u8 = undefined;
    icon.draw(&Icons.playing, true);
    icon.draw(&Icons.paused, false);
    const now: Held = .{ .playback = .playing, .total = 1000, .volume = 45 };
    var w: wire.Writer = .{ .buf = &buf };
    layout(&w, &now, 0, -1, &.{});
    var r: wire.Reader = .{ .data = buf[0..w.len], .pos = 0 };
    try r.skip("(ia{sv}av)");
    try testing.expectEqual(w.len, r.pos);
    w = .{ .buf = &buf };
    const a = w.beginArray(8);
    for (item_names) |name| {
        w.beginStruct();
        w.string(name);
        try testing.expect(itemProperty(&w, &now, name));
    }
    w.endArray(a);
    try testing.expect(!w.overflow);
    r = .{ .data = buf[0..w.len], .pos = 0 };
    try r.skip("a{sv}");
    try testing.expectEqual(w.len, r.pos);
}

// ---- fuzzing: anything any program on the session bus can send ----

const fuzz = @import("../fuzz.zig");

const fuzz_words = [_][]const u8{
    "",                                           "org.mpris.MediaPlayer2",  "org.mpris.MediaPlayer2.Player",   "org.kde.StatusNotifierItem",
    "com.canonical.dbusmenu",                     "local.lull.Control1",     "org.freedesktop.DBus.Properties", "Volume",
    "Rate",                                       "PlaybackStatus",          "Metadata",                        "Position",
    "Identity",                                   "LoopStatus",              "Shuffle",                         "IconPixmap",
    "ToolTip",                                    "Id",                      "Title",                           "Status",
    "label",                                      "enabled",                 "visible",                         "children-display",
    "vertical",                                   "horizontal",              "clicked",                         "hovered",
    "opened",                                     "closed",                  "file:///etc/passwd",              "file:///tmp/a.opus",
    "file:///nonexistent/Music/../../etc/passwd", "file://localhost/x.opus", "file:///%2e%2e/%00",              "http://example.invalid/a.opus",
    "/org/mpris/MediaPlayer2",                    "/local/lull/track/1",     "/local/lull/track/99",            "/StatusNotifierItem",
    "/MenuBar",                                   "/",                       "token-123",                       "\x00\xff\xfe",
    "org.kde.StatusNotifierWatcher",              ":1.42",                   "org.freedesktop.DBus",            "NameOwnerChanged",
    "25/5",                                       "999/999",                 "0/5",                             "+5/5",
};

const fuzz_members = [_][3][]const u8{
    .{ "/org/mpris/MediaPlayer2", "org.mpris.MediaPlayer2", "Raise" },
    .{ "/org/mpris/MediaPlayer2", "org.mpris.MediaPlayer2", "Quit" },
    .{ "/org/mpris/MediaPlayer2", "org.mpris.MediaPlayer2.Player", "Next" },
    .{ "/org/mpris/MediaPlayer2", "org.mpris.MediaPlayer2.Player", "Previous" },
    .{ "/org/mpris/MediaPlayer2", "org.mpris.MediaPlayer2.Player", "Pause" },
    .{ "/org/mpris/MediaPlayer2", "org.mpris.MediaPlayer2.Player", "PlayPause" },
    .{ "/org/mpris/MediaPlayer2", "org.mpris.MediaPlayer2.Player", "Stop" },
    .{ "/org/mpris/MediaPlayer2", "org.mpris.MediaPlayer2.Player", "Play" },
    .{ "/org/mpris/MediaPlayer2", "org.mpris.MediaPlayer2.Player", "Seek" },
    .{ "/org/mpris/MediaPlayer2", "org.mpris.MediaPlayer2.Player", "SetPosition" },
    .{ "/org/mpris/MediaPlayer2", "org.mpris.MediaPlayer2.Player", "OpenUri" },
    .{ "/org/mpris/MediaPlayer2", "org.freedesktop.DBus.Properties", "Get" },
    .{ "/org/mpris/MediaPlayer2", "org.freedesktop.DBus.Properties", "GetAll" },
    .{ "/org/mpris/MediaPlayer2", "org.freedesktop.DBus.Properties", "Set" },
    .{ "/org/mpris/MediaPlayer2", "org.freedesktop.DBus.Introspectable", "Introspect" },
    .{ "/org/mpris/MediaPlayer2", "org.freedesktop.DBus.Peer", "Ping" },
    .{ "/org/mpris/MediaPlayer2", "org.freedesktop.DBus.Peer", "GetMachineId" },
    .{ "/org/mpris/MediaPlayer2", "local.lull.Control1", "Show" },
    .{ "/org/mpris/MediaPlayer2", "local.lull.Control1", "ShowTimer" },
    .{ "/StatusNotifierItem", "org.kde.StatusNotifierItem", "ContextMenu" },
    .{ "/StatusNotifierItem", "org.kde.StatusNotifierItem", "Activate" },
    .{ "/StatusNotifierItem", "org.kde.StatusNotifierItem", "SecondaryActivate" },
    .{ "/StatusNotifierItem", "org.kde.StatusNotifierItem", "Scroll" },
    .{ "/StatusNotifierItem", "org.kde.StatusNotifierItem", "ProvideXdgActivationToken" },
    .{ "/StatusNotifierItem", "org.freedesktop.DBus.Properties", "Get" },
    .{ "/StatusNotifierItem", "org.freedesktop.DBus.Properties", "GetAll" },
    .{ "/StatusNotifierItem", "org.freedesktop.DBus.Introspectable", "Introspect" },
    .{ "/MenuBar", "com.canonical.dbusmenu", "GetLayout" },
    .{ "/MenuBar", "com.canonical.dbusmenu", "GetGroupProperties" },
    .{ "/MenuBar", "com.canonical.dbusmenu", "GetProperty" },
    .{ "/MenuBar", "com.canonical.dbusmenu", "Event" },
    .{ "/MenuBar", "com.canonical.dbusmenu", "EventGroup" },
    .{ "/MenuBar", "com.canonical.dbusmenu", "AboutToShow" },
    .{ "/MenuBar", "com.canonical.dbusmenu", "AboutToShowGroup" },
    .{ "/MenuBar", "org.freedesktop.DBus.Properties", "GetAll" },
    .{ "/nowhere", "org.example.Nothing", "Nothing" },
};

const fuzz_signatures = [_][]const u8{
    "",       "s",   "x",     "ss",   "ssv",     "ox",   "ii",   "is",                                "iias", "aias",  "isvu", "a(isvu)", "ai",
    "sbxs",   "d",   "u",     "b",    "as",      "v",    "i",    "o",                                 "sv",   "a{sv}", "(ii)", "aai",     "y",
    "sbxsbs", "sbx", "sbxss", "iiii", "a(iiay)", "asas", "vvvv", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaai",
};

/// Writes values for `sig` (one complete type at its start) and returns how much of `sig` it used.
fn fuzzValue(w: *wire.Writer, sig: []const u8, rng: *fuzz.Rng, depth: usize) usize {
    if (sig.len == 0) return 0;
    var buf: [300]u8 = undefined;
    switch (sig[0]) {
        'y' => w.byte(rng.random().int(u8)),
        'b' => w.boolean(rng.boolean()),
        'i' => w.int32(rng.edgy(i32)),
        'u' => w.uint32(rng.edgy(u32)),
        'x' => w.int64(rng.edgy(i64)),
        'd' => w.double(rng.pick(f64, &.{ 0, 1, -1, 0.45, 7.0, 1e300, -1e300, std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64), 1e-310 })),
        's', 'o' => w.string(rng.text(&buf, &fuzz_words)),
        'g' => w.signature(rng.pick([]const u8, &fuzz_signatures)),
        'v' => {
            const inner = if (depth > 3) "i" else rng.pick([]const u8, &.{ "s", "d", "i", "x", "b", "as", "u", "o", "v", "ai", "a()", "a{}", "()", "a{sv}", "aa()" });
            w.variant(inner);
            _ = fuzzValue(w, inner, rng, depth + 1);
        },
        'a' => {
            const element = sig[1..];
            const one = wire.singleLength(element);
            const array = w.beginArray(if (element.len > 0) wire.alignOf(element) else 1);
            const count = if (depth > 3) 0 else rng.below(if (rng.chance(3)) 200 else 5);
            for (0..count) |_| {
                if (element.len > 0 and element[0] == '{') {
                    w.beginStruct();
                    _ = fuzzValue(w, element[1..], rng, depth + 1);
                    _ = fuzzValue(w, element[1 + wire.singleLength(element[1..]) ..], rng, depth + 1);
                } else _ = fuzzValue(w, element, rng, depth + 1);
            }
            w.endArray(array);
            return 1 + one;
        },
        '(' => {
            w.beginStruct();
            var at: usize = 1;
            while (at < sig.len and sig[at] != ')') {
                const used = fuzzValue(w, sig[at..], rng, depth + 1);
                if (used == 0) break;
                at += used;
            }
            return wire.singleLength(sig);
        },
        else => return 1,
    }
    return 1;
}

test "fuzz: nothing a bus peer sends can crash the bus thread" {
    var rng = fuzz.Rng.init(0x6c756c6c);
    const pair = try sys.socketPair();
    // pair[0] belongs to the connection, which closes it.
    defer sys.close(pair[1]);
    try sys.setNonblocking(pair[0], true);
    try sys.setNonblocking(pair[1], true);
    var remote: Remote = .{ .wake_fd = try sys.eventFd(), .nudge_fd = try sys.eventFd(), .music = try sys.Path.from("/nonexistent/Music") };
    defer sys.close(remote.wake_fd);
    defer sys.close(remote.nudge_fd);
    remote.asks.wake_fd = remote.wake_fd;
    remote.update(.{ .playback = .playing, .title = "Rain on Window", .detail = "with thunder", .track = 1, .position = 48_000 * 60, .total = 48_000 * 3600, .volume = 45 }, false);
    const S = struct {
        var bus: Bus = undefined;
    };
    S.bus = .{ .remote = &remote };
    const bus = &S.bus;
    bus.conn.out = try std.heap.c_allocator.alloc(u8, 512 * 1024);
    bus.conn.scratch = try std.heap.c_allocator.alloc(u8, 192 * 1024);
    bus.conn.fd = pair[0];
    defer bus.conn.close();
    bus.tray_name_len = (std.fmt.bufPrint(&bus.tray_name, "org.kde.StatusNotifierItem-1-1", .{}) catch unreachable).len;
    icon.draw(&Icons.playing, true);
    icon.draw(&Icons.paused, false);
    register(bus);
    bus.expect(7, .mpris_name);
    bus.expect(8, .notify);

    var message: [40 * 1024]u8 align(8) = undefined;
    var drain: [64 * 1024]u8 = undefined;
    // Out here: the signature is used for the whole round.
    var sig_buf: [16]u8 = undefined;
    for (0..fuzz.rounds * 20) |round| {
        var w: wire.Writer = .{ .buf = &message };
        const kind: wire.Kind = switch (rng.below(20)) {
            0 => .reply,
            1 => .failure,
            2 => .signal,
            3 => @fromBackingInt(@intCast(rng.random().int(u8))),
            else => .call,
        };
        const target = rng.pick([3][]const u8, &fuzz_members);
        const sig = if (rng.chance(90)) rng.pick([]const u8, &fuzz_signatures) else rng.text(&sig_buf, &.{ "s", "a{", "(", ")", "v", "aaa" });
        const flags: u8 = if (rng.chance(30)) wire.no_reply else 0;
        var name_buf: [80]u8 = undefined;
        wire.begin(&w, kind, flags, @intCast(1 + rng.below(1000)), .{
            .path = if (kind == .call or kind == .signal) (if (rng.chance(95)) target[0] else rng.text(&name_buf, &fuzz_words)) else null,
            .interface = if (rng.chance(95)) target[1] else null,
            .member = if (kind == .signal) (if (rng.chance(50)) "NameOwnerChanged" else target[2]) else target[2],
            .reply_serial = if (kind == .reply or kind == .failure) @intCast(rng.below(40)) else null,
            .error_name = if (kind == .failure) "org.freedesktop.DBus.Error.Failed" else null,
            .signature = sig,
        });
        var at: usize = 0;
        while (at < sig.len) {
            const used = fuzzValue(&w, sig[at..], &rng, 0);
            if (used == 0) break;
            at += used;
        }
        if (w.overflow) continue;
        wire.finish(&w);
        const bytes = rng.damage(&message, w.len);
        if (wire.parse(bytes)) |m| handle(bus, &m) else |_| {}
        // Main's side: take what was asked for, as main would, and move the state on.
        while (remote.take()) |_| {}
        if (round % 64 == 0) {
            remote.update(.{ .playback = rng.pick(link.Playback, &.{ .playing, .paused, .waiting, .empty }), .title = "T", .detail = "", .track = rng.below(3), .position = rng.below(1 << 30), .total = rng.below(1 << 31), .volume = @intCast(rng.below(101)), .timer = .{
                .state = rng.pick(@FieldType(mod.TrayTimer, "state"), &.{ .off, .focus, .rest }),
                .paused = rng.boolean(),
                .minutes = @intCast(rng.below(1000)),
            } }, rng.boolean());
            if (rng.chance(30)) remote.notify("Focus done", "5 min break");
            follow(bus);
        }
        c_flush: {
            bus.conn.flush() catch break :c_flush;
        }
        while (true) {
            const got = sys.read(pair[1], &drain) catch break;
            if (got == 0) break;
        }
    }
}

test "the tray menu grows the timer's items only while it runs" {
    var now: Held = .{ .playback = .playing, .total = 1000 };
    const labels = struct {
        fn of(h: *const Held, out: *[6][]const u8) [][]const u8 {
            const items = menuItems(h);
            for (items.slice(), 0..) |item, i| out[i] = if (item.separator) "-" else item.label;
            return out[0..items.len];
        }
    }.of;
    var buf: [6][]const u8 = undefined;
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "Pause", "Open lull", "-", "Quit" }), labels(&now, &buf));
    now.timer = .{ .state = .focus, .minutes = 25 };
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "Pause", "Pause timer", "Stop timer", "Open lull", "-", "Quit" }), labels(&now, &buf));
    now.timer.paused = true;
    try testing.expectEqualStrings("Resume timer", labels(&now, &buf)[1]);
    var tip: [128]u8 = undefined;
    try testing.expectEqualStrings("Playing, volume 0%. Focus timer paused, 25 min", tipText(&tip, &now, "Playing"));
    now.timer = .{};
    try testing.expectEqualStrings("Playing, volume 0%", tipText(&tip, &now, "Playing"));
}

test "a late failure from the tray watcher that went away leaves the new one's tray online" {
    var remote: Remote = .{ .wake_fd = -1, .nudge_fd = -1, .music = .{} };
    remote.tray_online.store(true, .monotonic);
    var bus: Bus = .{ .remote = &remote };
    bus.expect(5, .register);
    // A new watcher came, and lull registered with it again.
    bus.watcher += 1;
    bus.expect(6, .register);
    var buf: [256]u8 align(8) = undefined;
    var w: wire.Writer = .{ .buf = &buf };
    wire.begin(&w, .failure, wire.no_reply, 1, .{ .reply_serial = 5, .error_name = "org.freedesktop.DBus.Error.NoReply", .signature = "s" });
    w.string("the old one never answered");
    wire.finish(&w);
    const m = try wire.parse(buf[0..w.len]);
    answered(&bus, &m);
    try std.testing.expect(remote.tray_online.load(.monotonic));
    // The answer for the watcher there is now still counts.
    try std.testing.expectEqual(@as(usize, 1), bus.pending_count);
    try std.testing.expectEqual(@as(u32, 6), bus.pending[0].serial);
}
