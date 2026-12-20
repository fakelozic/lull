//! The bus thread: MPRIS (Plasma's media widget, lock screen and media keys), the tray icon with
//! its menu (StatusNotifierItem and dbusmenu), `local.lull.Control1` for second launches, and the
//! one-time notice. It owns its connection; main only leaves snapshots and nudges.
//!
//! The Rust lull had zbus and ksni do this. Here every message is written out, and everything that
//! comes in is bounded: arguments are checked, at most 16 calls are handled per wake, and asks
//! reach main through a mailbox that drops floods.
//!
//! On zui: the connection and wire are `zui.dbus`, and the tray item with its menu is
//! `zui.dbus.tray`, which was taken from this file. What stays is lull's: MPRIS, the second
//! launch, the notices, and what the tray shows and does.

const std = @import("std");
const sys = @import("zui").os.sys;
const log = @import("zui").os.log;
const link = @import("../link.zig");
const timecode = @import("../timecode.zig");
const config = @import("../config.zig");
const zdbus = @import("zui").dbus;
const wire = zdbus.wire;
const Conn = zdbus.Conn;
const Buffers = zdbus.conn.Buffers;
const tray_mod = zdbus.tray;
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
const mpris_root = "org.mpris.MediaPlayer2";
const mpris_player = "org.mpris.MediaPlayer2.Player";
const control = "local.lull.Control1";
const properties = "org.freedesktop.DBus.Properties";
const no_track = "/org/mpris/MediaPlayer2/TrackList/NoTrack";
/// Calls handled before main's nudges get a look in.
const calls_per_wake = 16;
const volume_step: i16 = 5;

const err_unknown_method = "org.freedesktop.DBus.Error.UnknownMethod";
const err_unknown_object = "org.freedesktop.DBus.Error.UnknownObject";
const err_unknown_interface = "org.freedesktop.DBus.Error.UnknownInterface";
const err_unknown_property = "org.freedesktop.DBus.Error.UnknownProperty";
const err_read_only = "org.freedesktop.DBus.Error.PropertyReadOnly";
const err_invalid_args = "org.freedesktop.DBus.Error.InvalidArgs";
const err_access_denied = "org.freedesktop.DBus.Error.AccessDenied";
const err_failed = "org.freedesktop.DBus.Error.Failed";

const Pending = enum { mpris_name, notify, popup };

const Icons = struct {
    var playing: icon.Pixmaps = undefined;
    var paused: icon.Pixmaps = undefined;
    var playing_set: [icon.sizes.len]tray_mod.Pixmap = undefined;
    var paused_set: [icon.sizes.len]tray_mod.Pixmap = undefined;

    fn draw() void {
        icon.draw(&playing, true);
        icon.draw(&paused, false);
        for (icon.sizes, 0..) |size, i| {
            playing_set[i] = .{ .width = @intCast(size), .height = @intCast(size), .argb = playing.of(i) };
            paused_set[i] = .{ .width = @intCast(size), .height = @intCast(size), .argb = paused.of(i) };
        }
    }
};

/// What the tray shows, with room for its text. Two take turns: zui compares the look it shows
/// with the next one, so the old one's text must stay put until it has.
const Look = struct {
    menu: [6]tray_mod.MenuItem = undefined,
    menu_len: usize = 0,
    title: [256]u8 = undefined,
    title_len: usize = 0,
    tip: [128]u8 = undefined,
    tip_len: usize = 0,

    fn of(self: *Look, now: *const Held) tray_mod.Look {
        self.menu_len = menuItems(now, &self.menu).len;
        const title: []const u8 = if (now.title_len == 0) "lull" else now.titleText();
        self.title_len = title.len;
        @memcpy(self.title[0..title.len], title);
        self.tip_len = tipText(&self.tip, now, playbackText(now)).len;
        return .{
            .id = "lull",
            .title = "lull",
            .icon = if (Bus.playing(now)) &Icons.playing_set else &Icons.paused_set,
            .tooltip_title = self.title[0..self.title_len],
            .tooltip_text = self.tip[0..self.tip_len],
            .menu = self.menu[0..self.menu_len],
        };
    }
};

const Bus = struct {
    remote: *Remote,
    conn: Conn,
    /// What MPRIS listeners were last told.
    shown: Held = .{},
    /// The tray icon and its menu, served at their own paths.
    tray: tray_mod.Tray = undefined,
    objects: [2]*const zdbus.Object = undefined,
    server: zdbus.Server = undefined,
    looks: [2]Look = .{ .{}, .{} },
    look: u1 = 0,
    notches: tray_mod.Notches = .{},
    pending: [16]struct { serial: u32, what: Pending } = undefined,
    pending_count: usize = 0,
    /// lull's name was given up, as it shuts down.
    released: bool = false,

    fn expect(self: *Bus, serial: ?u32, what: Pending) void {
        const s = serial orelse return;
        if (self.pending_count == self.pending.len) return;
        self.pending[self.pending_count] = .{ .serial = s, .what = what };
        self.pending_count += 1;
    }

    /// The tray as `now` says, in the look not on show.
    fn nextLook(self: *Bus, now: *const Held) tray_mod.Look {
        self.look +%= 1;
        return self.looks[self.look].of(now);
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
    // The connection's memory comes and goes with it: lull without a bus keeps none.
    const buffers = Buffers.alloc(std.heap.c_allocator, .{}) catch {
        remote.tray_online.store(false, .monotonic);
        log.warn("remote.unavailable", "no media keys, tray or second launch: out of memory");
        return;
    };
    defer buffers.free(std.heap.c_allocator);
    S.bus = .{ .remote = remote, .conn = .init(buffers) };
    const bus = &S.bus;
    const c = &bus.conn;
    // zui signs in and says Hello without blocking; this thread has nothing else to do until then.
    connectSession(c) catch |err| {
        remote.tray_online.store(false, .monotonic);
        log.warnf("remote.unavailable", "no media keys, tray or second launch: {s}", .{@errorName(err)});
        return;
    };
    Icons.draw();
    // 0: queue. The lock already keeps a second lull out, but a relaunch during the last one's fade
    // gets the lock just before that one lets go of the name; queued, it gets the name then.
    bus.expect(c.call(dbus_name, dbus_path, dbus_name, "RequestName", "su", .{ mod.name, @as(u32, 0) }), .mpris_name);
    bus.shown = remote.now();
    startTray(bus);
    log.notef("remote.ready", "name={s}", .{mod.name});
    loop(bus) catch |err| log.warnf("remote.lost", "the session bus went away: {s}", .{@errorName(err)});
    remote.tray_online.store(false, .monotonic);
    c.close();
}

/// The session bus from lull's environment, signed in, within two seconds.
fn connectSession(c: *Conn) zdbus.conn.Error!void {
    errdefer c.close();
    try c.connectSession(config.env);
    try c.waitReady(2 * std.time.ns_per_s);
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
    // zui tells the tray only what changed: the icon, the tooltip, the menu.
    bus.tray.update(&bus.conn, bus.nextLook(now));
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

/// The tray item: its name, the watcher, and registering. Assumed online until the watcher says
/// otherwise, as ksni did.
fn startTray(bus: *Bus) void {
    bus.tray.init(bus.nextLook(&bus.shown), 1);
    bus.objects = bus.tray.objects();
    bus.server = .{ .objects = &bus.objects };
    if (!bus.tray.start(&bus.conn)) log.warn("tray.offline", "the tray's calls didn't fit");
    bus.remote.tray_online.store(true, .monotonic);
}

/// What the tray says: clicks, scrolls and menu choices, and the watcher coming and going.
fn trayEvents(bus: *Bus) void {
    while (bus.tray.nextEvent()) |e| switch (e) {
        .activate => |click| bus.ask(.{ .show_or_hide = click.token }),
        .secondary_activate => bus.ask(.toggle),
        // Touchpads send many small deltas, wheels send whole notches.
        .scroll => |s| if (s.orientation == .vertical) {
            const notches = bus.notches.add(s.delta);
            if (notches != 0) bus.ask(.{ .volume_by = @as(i16, @intCast(notches)) * volume_step });
        },
        .menu => |item| menuClicked(bus, &bus.shown, item.id, item.token),
        .registered => |shown| {
            bus.remote.tray_online.store(shown, .monotonic);
            if (shown) log.note("tray.started", "online=true") else log.warn("tray.offline", "no tray to register with");
        },
        .watcher => |here| {
            bus.remote.tray_online.store(here, .monotonic);
            if (here) log.note("tray.online", "") else log.warn("tray.offline", "the tray went away. Waiting for it");
        },
    };
}

// ---- what comes in ----

fn handle(bus: *Bus, m: *const wire.Message) void {
    defer trayEvents(bus);
    // The tray calling the item or its menu, and the tray's own answers and watcher.
    if (m.kind == .call and (std.mem.eql(u8, m.path, tray_mod.item_path) or std.mem.eql(u8, m.path, tray_mod.menu_path))) {
        _ = bus.server.handle(&bus.conn, m);
        return;
    }
    if (bus.tray.handle(&bus.conn, m)) return;
    switch (m.kind) {
        .reply, .failure => answered(bus, m),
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
    // Only the bus answers for itself. Calls to others may be answered by them, or failed by the bus.
    if (what == .mpris_name and !std.mem.eql(u8, m.sender, dbus_name)) return;
    bus.pending[index] = bus.pending[bus.pending_count - 1];
    bus.pending_count -= 1;
    const failed = m.kind == .failure;
    switch (what) {
        .mpris_name => {
            var r = m.body();
            const result = if (failed) 0 else r.uint32() catch 0;
            // 1 owner, 2 queued (it comes when the last lull lets go), 4 already ours.
            if (result != 1 and result != 2 and result != 4) log.warnf("remote.name_taken", "{s}: {s}", .{ mod.name, if (failed) m.error_name else "owned by another" });
        },
        .notify => if (failed) log.warnf("tray.notice_failed", "{s}", .{m.error_name}),
        .popup => {},
    }
}

fn call(bus: *Bus, m: *const wire.Message) wire.Error!void {
    const c = &bus.conn;
    if (std.mem.eql(u8, m.interface, "org.freedesktop.DBus.Peer")) {
        if (std.mem.eql(u8, m.member, "Ping")) return c.replyEmpty(m);
        if (std.mem.eql(u8, m.member, "GetMachineId")) {
            var buf: [64]u8 = undefined;
            const id = @import("zui").os.private_file.read("/etc/machine-id", &buf) catch "";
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
    if (!std.mem.eql(u8, m.path, mod.object)) return c.fail(m, err_unknown_object, "no such object");
    if (std.mem.eql(u8, m.interface, properties)) return propertiesCall(bus, m);
    if (std.mem.eql(u8, m.interface, mpris_root)) return rootCall(bus, m);
    if (std.mem.eql(u8, m.interface, mpris_player)) return playerCall(bus, m);
    if (std.mem.eql(u8, m.interface, control)) return controlCall(bus, m);
    // No interface named: find the method by name, as the spec allows.
    if (m.interface.len == 0) return playerCall(bus, m);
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
        const path = fileOf(uri, &path_buf) orelse return c.fail(m, err_access_denied, "only sounds inside ~/Music/lull");
        if (!mod.insideMusic(path, bus.remote.music.slice(), &file)) return c.fail(m, err_access_denied, "only sounds inside ~/Music/lull");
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
        if (!mod.insideMusic(file, bus.remote.music.slice(), &path)) return c.fail(m, err_access_denied, "only sounds inside ~/Music/lull");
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
    const buffers = Buffers.alloc(std.heap.c_allocator, .{}) catch return .not_ready;
    defer buffers.free(std.heap.c_allocator);
    var conn: Conn = .init(buffers);
    const c = &conn;
    connectSession(c) catch return .not_ready;
    defer c.close();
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

/// What the tooltip says the sound is doing.
fn playbackText(now: *const Held) []const u8 {
    return switch (now.playback) {
        .waiting => if (now.problem == .no_device) "Waiting for a sound device" else "Waiting for the speakers",
        .playing => "Playing",
        .paused => "Paused",
        .empty => "No sound",
    };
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

// ---- the tray's menu ----

/// The menu's items as they are now, into `out`. The timer's two show only while it runs; Play
/// is greyed out with nothing to play.
fn menuItems(now: *const Held, out: *[6]tray_mod.MenuItem) []const tray_mod.MenuItem {
    var n: usize = 0;
    const add = struct {
        fn add(list: *[6]tray_mod.MenuItem, len: *usize, item: tray_mod.MenuItem) void {
            list[len.*] = item;
            len.* += 1;
        }
    }.add;
    add(out, &n, .{ .id = 1, .label = if (Bus.playing(now)) "Pause" else "Play", .enabled = now.total > 0 });
    if (now.timer.state != .off) {
        add(out, &n, .{ .id = 5, .label = if (now.timer.paused) "Resume timer" else "Pause timer" });
        add(out, &n, .{ .id = 6, .label = "Stop timer" });
    }
    add(out, &n, .{ .id = 2, .label = "Open lull" });
    add(out, &n, .{ .id = 3, .kind = .separator });
    add(out, &n, .{ .id = 4, .label = "Quit" });
    return out[0..n];
}

fn menuClicked(bus: *Bus, now: *const Held, id: i32, token: mod.Token) void {
    switch (id) {
        1 => if (now.total > 0) bus.ask(.toggle),
        2 => bus.ask(.{ .show = token }),
        4 => bus.ask(.quit),
        5 => switch (now.timer.state) {
            .off => {},
            else => bus.ask(if (now.timer.paused) .timer_resume else .timer_pause),
        },
        6 => if (now.timer.state != .off) bus.ask(.timer_stop),
        else => {},
    }
}

// ---- properties ----

const Interface = enum { root, player, control };

fn interfaceOf(path: []const u8, name: []const u8) ?Interface {
    if (std.mem.eql(u8, path, mod.object)) {
        if (std.mem.eql(u8, name, mpris_root)) return .root;
        if (std.mem.eql(u8, name, mpris_player)) return .player;
        if (std.mem.eql(u8, name, control)) return .control;
    }
    return null;
}

fn property(w: *wire.Writer, which: Interface, now: *const Held, name: []const u8) bool {
    return switch (which) {
        .root => rootProperty(w, name),
        .player => playerProperty(w, now, name),
        .control => false,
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

test "the tray's look fits what zui serves" {
    Icons.draw();
    var look: Look = .{};
    const now: Held = .{ .playback = .playing, .total = 1000, .volume = 45 };
    const shown = look.of(&now);
    try testing.expectEqual(icon.sizes.len, shown.icon.len);
    for (shown.icon) |p| try testing.expectEqual(@as(usize, p.width) * p.height * 4, p.argb.len);
    try testing.expectEqualStrings("lull", shown.tooltip_title);
    try testing.expectEqualStrings("Playing, volume 45%", shown.tooltip_text);
}

// ---- fuzzing: anything any program on the session bus can send ----

const fuzz = @import("zui").os.fuzz;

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
    const buffers = try Buffers.alloc(std.heap.c_allocator, .{});
    defer buffers.free(std.heap.c_allocator);
    S.bus = .{ .remote = &remote, .conn = .init(buffers) };
    const bus = &S.bus;
    // Signed in already: the fuzz is about what comes after.
    bus.conn.fd = pair[0];
    bus.conn.state = .ready;
    defer bus.conn.close();
    Icons.draw();
    bus.shown = remote.now();
    startTray(bus);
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
            var list: [6]tray_mod.MenuItem = undefined;
            const items = menuItems(h, &list);
            for (items, 0..) |item, i| out[i] = if (item.kind == .separator) "-" else item.label;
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
