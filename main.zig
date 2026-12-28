const std = @import("std");
const c = @import("bindings.zig");
const media = @import("torrent.zig");
const A = std.mem.Allocator;
const eql = std.mem.eql;
const Content = struct { path: []const u8 = "", platform: []const u8 = "", role: []const u8 = "" };
const Pack = struct {
    hash: []const u8,
    platform: []const u8 = "",
    name: []const u8 = "",
    pending: bool = false,
    role: []const u8 = "games",
    configured: bool = false,
    path: []const u8 = "",
    contents: []const Content = &.{},
};
const Destination = struct { id: []const u8, label: []const u8, root: []const u8, display: []const u8 = "", flat: bool = false, hidden: bool = false };
const Torrent = struct { hash: []const u8, save_path: []const u8, state: []const u8, name: []const u8 = "", tags: []const u8 = "", dlspeed: u64 = 0, eta: u64 = 0, num_seeds: u32 = 0, num_leechs: u32 = 0 };
const Game = struct { index: u32, name: []const u8, progress: f64, priority: u8, size: u64, platform: []const u8 = "", action: []const u8 = "", kind: []const u8 = "", imported: bool = false };
const Selection = struct { file: u32, platform: []const u8 = "" };
const Batch = struct { pack: []const u8, destination: []const u8 = "batocera", extract: bool = false, items: []const Selection };
const JobSpec = struct { hash: []const u8, game: Game, platform: []const u8, destination: []const u8, extract: bool = false };
const Job = struct { hash: []const u8, idx: u32, name: []const u8, state: []const u8, progress: f64, detail: []const u8, platform: []const u8, destination: []const u8, extract: bool = false };
const ActiveJob = struct { index: u32, state: []const u8 };
const Config = struct {
    packs: []const Pack,
    url: []const u8,
    key: []const u8,
    remote: []const u8,
    downloads: []const u8,
    destinations: []Destination,
    link_hosts: []const u8,
    db: [:0]const u8,
    names: [:0]const u8,
    link: bool,
    saves: []const u8,
    saves_display: []const u8,
    workers: usize,
    max_extract: u64,
};
var cfg: Config = undefined;
var add_lock: c.pthread_mutex_t = undefined;
var qbit_lock: c.pthread_mutex_t = undefined;
var names_lock: c.pthread_mutex_t = undefined;
var pack_names: std.StringHashMap([]const u8) = undefined;
var derived_names: std.StringHashMap([]const u8) = undefined;

fn env(name: [*:0]const u8, default: []const u8) []const u8 {
    const p = c.getenv(name);
    return if (p == null) default else std.mem.span(p);
}

fn jsonParse(comptime T: type, a: A, input: []const u8) !T {
    return (try std.json.parseFromSlice(T, a, input, .{ .ignore_unknown_fields = true, .allocate = .alloc_always })).value;
}

const Body = struct { alloc: A, data: std.ArrayList(u8) = .empty };
fn bodyWrite(ptr: ?*anyopaque, size: usize, count: usize, ctx: ?*anyopaque) callconv(.c) usize {
    const out: *Body = @ptrCast(@alignCast(ctx orelse return 0));
    const bytes = size * count;
    if (bytes > 32 * 1024 * 1024 - out.data.items.len) return 0;
    const src: [*]const u8 = @ptrCast(ptr orelse return 0);
    out.data.appendSlice(out.alloc, src[0..bytes]) catch return 0;
    return bytes;
}

fn qbit(a: A, endpoint: []const u8, form: ?[]const u8) ![]const u8 {
    return qbitRequest(a, endpoint, form, null);
}

fn qbitRequest(a: A, endpoint: []const u8, form: ?[]const u8, upload: ?[]const u8) ![]const u8 {
    const h = c.curl_easy_init() orelse return error.QbitUnavailable;
    defer c.curl_easy_cleanup(h);
    const url = try std.fmt.allocPrintSentinel(a, "{s}/api/v2/torrents/{s}", .{ cfg.url, endpoint }, 0);
    const auth = try std.fmt.allocPrintSentinel(a, "Authorization: Bearer {s}", .{cfg.key}, 0);
    const headers = c.curl_slist_append(null, auth.ptr) orelse return error.OutOfMemory;
    defer c.curl_slist_free_all(headers);
    var body: Body = .{ .alloc = a };
    _ = c.curl_easy_setopt(h, c.CURLOPT_URL, url.ptr);
    _ = c.curl_easy_setopt(h, c.CURLOPT_HTTPHEADER, headers);
    _ = c.curl_easy_setopt(h, c.CURLOPT_TIMEOUT, @as(c_long, 20));
    _ = c.curl_easy_setopt(h, c.CURLOPT_WRITEFUNCTION, &bodyWrite);
    _ = c.curl_easy_setopt(h, c.CURLOPT_WRITEDATA, &body);
    const mime = if (upload != null) c.curl_mime_init(h) else null;
    defer if (mime != null) c.curl_mime_free(mime);
    if (upload) |file| {
        if (mime == null) return error.OutOfMemory;
        const part = c.curl_mime_addpart(mime) orelse return error.OutOfMemory;
        if (c.curl_mime_name(part, "torrents") != c.CURLE_OK or
            c.curl_mime_filename(part, "upload.torrent") != c.CURLE_OK or
            c.curl_mime_data(part, file.ptr, file.len) != c.CURLE_OK) return error.QbitUnavailable;
        var fields = std.mem.splitScalar(u8, form orelse "", '&');
        while (fields.next()) |field| {
            const eq = std.mem.indexOfScalar(u8, field, '=') orelse continue;
            const value = try a.dupeSentinel(u8, field[eq + 1 ..], 0);
            const name = try a.dupeSentinel(u8, field[0..eq], 0);
            const field_part = c.curl_mime_addpart(mime) orelse return error.OutOfMemory;
            if (c.curl_mime_name(field_part, name.ptr) != c.CURLE_OK or
                c.curl_mime_data(field_part, value.ptr, value.len) != c.CURLE_OK) return error.QbitUnavailable;
        }
        _ = c.curl_easy_setopt(h, c.CURLOPT_MIMEPOST, mime);
    } else if (form) |fields| {
        _ = c.curl_easy_setopt(h, c.CURLOPT_POSTFIELDS, (try a.dupeSentinel(u8, fields, 0)).ptr);
    }
    var status: c_long = 0;
    if (c.curl_easy_perform(h) != c.CURLE_OK or
        c.curl_easy_getinfo(h, c.CURLINFO_RESPONSE_CODE, &status) != c.CURLE_OK or
        status < 200 or status >= 300) return error.QbitUnavailable;
    return body.data.items;
}

fn files(a: A, hash: []const u8) ![]Game {
    const endpoint = try std.fmt.allocPrint(a, "files?hash={s}", .{hash});
    return jsonParse([]Game, a, try qbit(a, endpoint, null));
}

fn qbitProbe(a: A, endpoint: []const u8) ![]const u8 {
    const h = c.curl_easy_init() orelse return error.QbitUnavailable;
    defer c.curl_easy_cleanup(h);
    const url = try std.fmt.allocPrintSentinel(a, "{s}/api/v2/app/{s}", .{ cfg.url, endpoint }, 0);
    const auth = try std.fmt.allocPrintSentinel(a, "Authorization: Bearer {s}", .{cfg.key}, 0);
    const headers = c.curl_slist_append(null, auth.ptr) orelse return error.OutOfMemory;
    defer c.curl_slist_free_all(headers);
    var body: Body = .{ .alloc = a };
    _ = c.curl_easy_setopt(h, c.CURLOPT_URL, url.ptr);
    _ = c.curl_easy_setopt(h, c.CURLOPT_HTTPHEADER, headers);
    _ = c.curl_easy_setopt(h, c.CURLOPT_TIMEOUT, @as(c_long, 5));
    _ = c.curl_easy_setopt(h, c.CURLOPT_WRITEFUNCTION, &bodyWrite);
    _ = c.curl_easy_setopt(h, c.CURLOPT_WRITEDATA, &body);
    var status: c_long = 0;
    if (c.curl_easy_perform(h) != c.CURLE_OK or
        c.curl_easy_getinfo(h, c.CURLINFO_RESPONSE_CODE, &status) != c.CURLE_OK) return error.QbitUnavailable;
    if (status == 401 or status == 403) return error.QbitUnauthorized;
    if (status < 200 or status >= 300) return error.QbitResponse;
    return std.mem.trim(u8, body.data.items, " \r\n\t");
}

fn packsAt(a: A) ![]Pack {
    const db = try openDb();
    defer _ = c.sqlite3_close(db);
    const s = try statement(db, "SELECT hash,platform,name,pending,role,path FROM packs ORDER BY rowid");
    defer _ = c.sqlite3_finalize(s);
    var out: std.ArrayList(Pack) = .empty;
    for (cfg.packs) |pack| {
        var configured_pack = pack;
        configured_pack.configured = true;
        configured_pack.contents = try a.dupe(Content, &.{.{ .path = pack.path, .platform = pack.platform }});
        configured_pack.path = pack.path;
        configured_pack.platform = pack.platform;
        try out.append(a, configured_pack);
    }
    var contents = std.StringHashMap(std.ArrayList(Content)).init(a);
    {
        const cs = try statement(db, "SELECT hash,path,platform,role FROM pack_contents ORDER BY rowid");
        defer _ = c.sqlite3_finalize(cs);
        while (true) {
            const result = c.sqlite3_step(cs);
            if (result == c.SQLITE_DONE) break;
            if (result != c.SQLITE_ROW) return error.Database;
            const list = try contents.getOrPut(try col(a, cs, 0));
            if (!list.found_existing) list.value_ptr.* = .empty;
            try list.value_ptr.append(a, .{ .path = try col(a, cs, 1), .platform = try col(a, cs, 2), .role = try col(a, cs, 3) });
        }
    }
    while (true) {
        const result = c.sqlite3_step(s);
        if (result == c.SQLITE_DONE) break;
        if (result != c.SQLITE_ROW) return error.Database;
        const hash = try col(a, s, 0);
        var exists = false;
        for (cfg.packs) |p| if (eql(u8, p.hash, hash)) {
            exists = true;
            break;
        };
        if (exists) continue;
        var pack = Pack{ .hash = hash, .platform = try col(a, s, 1), .name = try col(a, s, 2), .pending = c.sqlite3_column_int(s, 3) != 0, .role = try col(a, s, 4), .path = try col(a, s, 5) };
        if (contents.get(hash)) |list| {
            if (list.items.len > 0) {
                pack.contents = list.items;
                pack.path = list.items[0].path;
                pack.platform = list.items[0].platform;
            }
        }
        if (pack.contents.len == 0) pack.contents = try a.dupe(Content, &.{.{ .path = pack.path, .platform = pack.platform }});
        try out.append(a, pack);
    }
    return out.items;
}

fn packFor(a: A, hash: []const u8) !?Pack {
    for (try packsAt(a)) |pack| if (eql(u8, pack.hash, hash)) return pack;
    return null;
}

fn removePack(hash: []const u8) !void {
    const db = try openDb();
    defer _ = c.sqlite3_close(db);
    {
        const s = try statement(db, "DELETE FROM packs WHERE hash=?");
        defer _ = c.sqlite3_finalize(s);
        bind(s, 1, hash);
        if (c.sqlite3_step(s) != c.SQLITE_DONE) return error.Database;
    }
    const contents = try statement(db, "DELETE FROM pack_contents WHERE hash=?");
    defer _ = c.sqlite3_finalize(contents);
    bind(contents, 1, hash);
    if (c.sqlite3_step(contents) != c.SQLITE_DONE) return error.Database;
}

fn removeTree(a: A, path: [:0]const u8) !void {
    const dir = c.opendir(path.ptr) orelse return error.DeleteFailed;
    var closed = false;
    defer {
        if (!closed) _ = c.closedir(dir);
    }
    while (c.readdir(dir)) |entry| {
        const name = std.mem.sliceTo(&entry.*.d_name, 0);
        if (eql(u8, name, ".") or eql(u8, name, "..")) continue;
        const child = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ path, name }, 0);
        var info: c.struct_stat = undefined;
        if (c.lstat(child.ptr, &info) != 0) return error.DeleteFailed;
        if ((info.st_mode & c.S_IFMT) == c.S_IFDIR) {
            try removeTree(a, child);
        } else if (c.unlink(child.ptr) != 0) return error.DeleteFailed;
    }
    _ = c.closedir(dir);
    closed = true;
    if (c.rmdir(path.ptr) != 0) return error.DeleteFailed;
}

fn removePublished(a: A, hash: []const u8) !void {
    const db = try openDb();
    defer _ = c.sqlite3_close(db);
    const s = try statement(db, "SELECT name,platform,destination,detail FROM jobs WHERE hash=? AND state='ready'");
    defer _ = c.sqlite3_finalize(s);
    bind(s, 1, hash);
    while (true) {
        const result = c.sqlite3_step(s);
        if (result == c.SQLITE_DONE) break;
        if (result != c.SQLITE_ROW) return error.Database;
        const name = try col(a, s, 0);
        const platform = try col(a, s, 1);
        const destination = try col(a, s, 2);
        const detail = try col(a, s, 3);
        try removeOutput(a, name, platform, destination, detail);
    }
}

fn removeOutput(a: A, name: []const u8, platform: []const u8, destination: []const u8, detail: []const u8) !void {
    const target = destinationFor(destination) orelse return;
    if (!safeRelative(platform)) return;
    if (detail.len > 0) {
        try removePublishedPath(a, detail);
        const base = std.fs.path.basename(detail);
        if (eql(u8, platform, "psvita") and isTitleId(base)) try removeVitaMarker(a, base);
    }
    var info: c.struct_stat = undefined;
    if (target.flat) {
        const base = std.fs.path.basename(name);
        if (!safeRelative(base)) return;
        const path = try std.fmt.allocPrintSentinel(a, "{s}/{s}/{s}", .{ target.root, platform, base }, 0);
        if (nested(target.root, path) and c.lstat(path.ptr, &info) == 0) {
            if ((info.st_mode & c.S_IFMT) == c.S_IFDIR) {
                try removeTree(a, path);
            } else if (c.unlink(path.ptr) != 0) return error.DeleteFailed;
        }
        const stem = std.fs.path.stem(base);
        if (safeRelative(stem) and !std.mem.eql(u8, stem, base)) {
            const dir = try std.fmt.allocPrintSentinel(a, "{s}/{s}/{s}", .{ target.root, platform, stem }, 0);
            if (nested(target.root, dir) and c.lstat(dir.ptr, &info) == 0 and (info.st_mode & c.S_IFMT) == c.S_IFDIR)
                try removeTree(a, dir);
        }
        return;
    }
    const stem = std.fs.path.stem(std.fs.path.basename(name));
    if (!safeRelative(stem)) return;
    const path = try std.fmt.allocPrintSentinel(a, "{s}/{s}/{s}", .{ target.root, platform, stem }, 0);
    if (!nested(target.root, path)) return;
    if (c.lstat(path.ptr, &info) != 0) return;
    if ((info.st_mode & c.S_IFMT) != c.S_IFDIR) return;
    if (!eql(u8, try real(a, path), path)) return;
    try removeTree(a, path);
}

fn isDirectory(path: [:0]const u8) bool {
    var info: c.struct_stat = undefined;
    if (c.lstat(path.ptr, &info) != 0) return false;
    return (info.st_mode & c.S_IFMT) == c.S_IFDIR;
}

fn ensureDir(path: [:0]const u8) !void {
    if (c.mkdir(path.ptr, 0o755) == 0) return;
    if (!isDirectory(path)) return error.WriteFailed;
}

fn vitaAppInstalled(a: A, title: []const u8) bool {
    const path = std.fmt.allocPrintSentinel(a, "{s}/psvita/ux0/app/{s}", .{ cfg.saves, title }, 0) catch return false;
    return isDirectory(path);
}

fn ensureNested(a: A, root: []const u8, rel: []const u8) ![:0]const u8 {
    const base = try std.fmt.allocPrintSentinel(a, "{s}", .{root}, 0);
    try mkdirDir(a, base, rel);
    const path = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ root, rel }, 0);
    try ensureDir(path);
    return path;
}

fn dirNames(a: A, path: [:0]const u8) !std.ArrayList([]const u8) {
    var out: std.ArrayList([]const u8) = .empty;
    const dir = c.opendir(path.ptr) orelse return out;
    defer _ = c.closedir(dir);
    while (c.readdir(dir)) |entry| {
        const name = std.mem.sliceTo(&entry.*.d_name, 0);
        if (eql(u8, name, ".") or eql(u8, name, "..")) continue;
        try out.append(a, try a.dupe(u8, name));
    }
    return out;
}

fn removePath(a: A, path: [:0]const u8) !void {
    if (isDirectory(path)) {
        try removeTree(a, path);
        return;
    }
    _ = c.unlink(path.ptr);
}

fn replacePath(a: A, src: [:0]const u8, dest: [:0]const u8) !void {
    try removePath(a, dest);
    if (c.rename(src.ptr, dest.ptr) != 0) return error.PublicationFailed;
}

// NFSv3 has no RENAME_NOREPLACE and returns EINVAL. Fall back to a plain
// rename after checking the destination, keeping existing games untouched.
fn renameNoReplace(src: [:0]const u8, dest: [:0]const u8) !void {
    if (c.renameat2(c.AT_FDCWD, src.ptr, c.AT_FDCWD, dest.ptr, c.RENAME_NOREPLACE) == 0) return;
    switch (std.c.errno(-1)) {
        .INVAL, .NOSYS, .OPNOTSUPP => {},
        else => return error.PublicationFailed,
    }
    var st: c.struct_stat = undefined;
    if (c.lstat(dest.ptr, &st) == 0) return error.PublicationFailed;
    if (c.rename(src.ptr, dest.ptr) != 0) return error.PublicationFailed;
}

fn moveFileNoReplace(src: [:0]const u8, dest: [:0]const u8) !void {
    if (c.renameat2(c.AT_FDCWD, src.ptr, c.AT_FDCWD, dest.ptr, c.RENAME_NOREPLACE) == 0) return;
    switch (std.c.errno(-1)) {
        .INVAL, .NOSYS, .OPNOTSUPP => {},
        else => return error.PublicationFailed,
    }
    // link+unlink keeps file publication atomic and refuses an existing
    // destination on mounts without RENAME_NOREPLACE.
    if (c.link(src.ptr, dest.ptr) == 0) {
        _ = c.unlink(src.ptr);
        return;
    }
    if (std.c.errno(-1) == .EXIST) return error.PublicationFailed;
    var st: c.struct_stat = undefined;
    if (c.lstat(dest.ptr, &st) == 0) return error.PublicationFailed;
    if (c.rename(src.ptr, dest.ptr) != 0) return error.PublicationFailed;
}

fn moveChildren(a: A, src: [:0]const u8, dest: [:0]const u8) !void {
    try ensureDir(dest);
    const names = try dirNames(a, src);
    for (names.items) |name| {
        if (!safeRelative(name)) return error.UnsafePath;
        const from = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ src, name }, 0);
        const to = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dest, name }, 0);
        try replacePath(a, from, to);
    }
}

fn isTitleId(name: []const u8) bool {
    if (name.len != 9) return false;
    for (name[0..4]) |ch| if (ch < 'A' or ch > 'Z') return false;
    for (name[4..9]) |ch| if (ch < '0' or ch > '9') return false;
    return true;
}

fn bracketTitleId(name: []const u8) []const u8 {
    var i: usize = 0;
    while (i + 11 <= name.len) : (i += 1) {
        if (name[i] != '[') continue;
        if (isTitleId(name[i + 1 .. i + 10]) and name[i + 10] == ']') return name[i + 1 .. i + 10];
    }
    return "";
}

fn isHexId(name: []const u8) bool {
    if (name.len != 8) return false;
    for (name) |ch| if (!((ch >= '0' and ch <= '9') or (ch >= 'A' and ch <= 'F'))) return false;
    return true;
}

fn le16(buffer: []const u8, offset: usize) u16 {
    return @as(u16, buffer[offset]) | (@as(u16, buffer[offset + 1]) << 8);
}

fn le32(buffer: []const u8, offset: usize) u32 {
    return @as(u32, buffer[offset]) | (@as(u32, buffer[offset + 1]) << 8) | (@as(u32, buffer[offset + 2]) << 16) | (@as(u32, buffer[offset + 3]) << 24);
}

fn sfoTitleId(a: A, dir: [:0]const u8) !?[]const u8 {
    const path = try std.fmt.allocPrintSentinel(a, "{s}/sce_sys/param.sfo", .{dir}, 0);
    const fd = c.open(path.ptr, c.O_RDONLY | c.O_NOFOLLOW);
    if (fd < 0) return null;
    defer _ = c.close(fd);
    var buffer: [8192]u8 = undefined;
    const read = c.read(fd, &buffer, buffer.len);
    if (read < 20) return null;
    const data = buffer[0..@intCast(read)];
    if (le32(data, 0) != 0x46535000) return null;
    const key_start = @as(usize, le32(data, 8));
    const data_start = @as(usize, le32(data, 12));
    const count = @as(usize, le16(data, 16));
    var i: usize = 0;
    while (i < count and 20 + i * 16 + 16 <= data.len) : (i += 1) {
        const entry = data[20 + i * 16 ..][0..16];
        const key_off = @as(usize, le16(entry, 0));
        const length = @as(usize, le32(entry, 4));
        const value_off = @as(usize, le32(entry, 12));
        const key_pos = key_start + key_off;
        if (key_pos >= data.len) continue;
        const key_end = std.mem.indexOfScalarPos(u8, data, key_pos, 0) orelse continue;
        if (!eql(u8, data[key_pos..key_end], "TITLE_ID")) continue;
        const start = data_start + value_off;
        if (length != 9 or start + length > data.len) return null;
        const value = data[start .. start + length];
        if (!isTitleId(value)) return null;
        return try a.dupe(u8, value);
    }
    return null;
}

fn realFromDisplay(a: A, text: []const u8) !?[]const u8 {
    for (cfg.destinations) |target| {
        if (target.display.len == 0) continue;
        if (eql(u8, target.display, text) or nested(target.display, text))
            return try std.fmt.allocPrint(a, "{s}{s}", .{ target.root, text[target.display.len..] });
    }
    if (cfg.saves.len > 0 and cfg.saves_display.len > 0 and (eql(u8, cfg.saves_display, text) or nested(cfg.saves_display, text)))
        return try std.fmt.allocPrint(a, "{s}{s}", .{ cfg.saves, text[cfg.saves_display.len..] });
    return null;
}

fn removePublishedPath(a: A, text: []const u8) !void {
    const path = try realFromDisplay(a, text) orelse return;
    const target_path = try a.dupeSentinel(u8, path, 0);
    for (cfg.destinations) |target| {
        if (eql(u8, target.root, target_path) or !nested(target.root, target_path)) continue;
        try removePath(a, target_path);
        return;
    }
    if (cfg.saves.len > 0 and !eql(u8, cfg.saves, target_path) and nested(cfg.saves, target_path)) try removePath(a, target_path);
}

fn removeVitaMarker(a: A, title: []const u8) !void {
    const roms = (destinationFor("batocera") orelse return).root;
    const dir_path = try std.fmt.allocPrintSentinel(a, "{s}/psvita", .{roms}, 0);
    const names = try dirNames(a, dir_path);
    const needle = try std.fmt.allocPrint(a, "[{s}]", .{title});
    for (names.items) |name| {
        if (!eqExt(name, ".psvita") or std.mem.indexOf(u8, name, needle) == null) continue;
        const path = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir_path, name }, 0);
        _ = c.unlink(path.ptr);
    }
}

fn removeGame(a: A, hash: []const u8, idx: u32, force: bool) !void {
    const db = try openDb();
    defer _ = c.sqlite3_close(db);
    const s = try statement(db, "SELECT name,platform,destination,state,detail FROM jobs WHERE hash=? AND idx=?");
    bind(s, 1, hash);
    _ = c.sqlite3_bind_int64(s, 2, idx);
    var active = false;
    var found = false;
    while (true) {
        const result = c.sqlite3_step(s);
        if (result == c.SQLITE_DONE) break;
        if (result != c.SQLITE_ROW) {
            _ = c.sqlite3_finalize(s);
            return error.Database;
        }
        found = true;
        const state = try col(a, s, 3);
        if (!eql(u8, state, "ready")) {
            if (eql(u8, state, "queued") or eql(u8, state, "downloading") or eql(u8, state, "preparing")) {
                if (force) {
                    const form = try std.fmt.allocPrint(a, "hash={s}&id={d}&priority=0", .{ hash, idx });
                    _ = qbit(a, "filePrio", form) catch {};
                } else {
                    active = true;
                }
            }
            continue;
        }
        const name = try col(a, s, 0);
        const platform = try col(a, s, 1);
        const destination = try col(a, s, 2);
        const detail = try col(a, s, 4);
        try removeOutput(a, name, platform, destination, detail);
    }
    _ = c.sqlite3_finalize(s);
    if (active and !force) return error.ActiveJob;
    if (!found) return error.NotImported;
    const d = try statement(db, "DELETE FROM jobs WHERE hash=? AND idx=?");
    defer _ = c.sqlite3_finalize(d);
    bind(d, 1, hash);
    _ = c.sqlite3_bind_int64(d, 2, idx);
    if (c.sqlite3_step(d) != c.SQLITE_DONE) return error.Database;
}

const Reprocess = struct { name: []const u8, platform: []const u8, destination: []const u8, state: []const u8, detail: []const u8 };

fn collectJobs(a: A, db: *c.sqlite3, hash: []const u8, idx: ?u32) !std.ArrayList(Reprocess) {
    var out: std.ArrayList(Reprocess) = .empty;
    const s = if (idx) |_|
        try statement(db, "SELECT name,platform,destination,state,detail FROM jobs WHERE hash=? AND idx=?")
    else
        try statement(db, "SELECT name,platform,destination,state,detail FROM jobs WHERE hash=?");
    defer _ = c.sqlite3_finalize(s);
    bind(s, 1, hash);
    if (idx) |id| _ = c.sqlite3_bind_int64(s, 2, id);
    while (true) {
        const result = c.sqlite3_step(s);
        if (result == c.SQLITE_DONE) break;
        if (result != c.SQLITE_ROW) return error.Database;
        try out.append(a, .{ .name = try col(a, s, 0), .platform = try col(a, s, 1), .destination = try col(a, s, 2), .state = try col(a, s, 3), .detail = try col(a, s, 4) });
    }
    return out;
}

fn reprocessJobs(a: A, hash: []const u8, idx: ?u32, strict: bool, unzip: ?bool) !usize {
    const db = try openDb();
    defer _ = c.sqlite3_close(db);
    const entries = try collectJobs(a, db, hash, idx);
    for (entries.items) |job| {
        if (eql(u8, job.state, "queued") or eql(u8, job.state, "downloading") or eql(u8, job.state, "preparing")) {
            if (strict) return error.ActiveJob;
        }
    }
    var count: usize = 0;
    for (entries.items) |job| {
        if (eql(u8, job.state, "queued") or eql(u8, job.state, "downloading") or eql(u8, job.state, "preparing")) continue;
        if (eql(u8, job.state, "ready")) try removeOutput(a, job.name, job.platform, job.destination, job.detail);
        count += 1;
    }
    if (idx) |id| {
        const stmt = if (unzip != null)
            try statement(db, "UPDATE jobs SET state='queued',progress=0,detail='',extract=? WHERE hash=? AND idx=? AND destination=?")
        else
            try statement(db, "UPDATE jobs SET state='queued',progress=0,detail='' WHERE hash=? AND idx=? AND destination=?");
        defer _ = c.sqlite3_finalize(stmt);
        for (entries.items) |job| {
            if (eql(u8, job.state, "queued") or eql(u8, job.state, "downloading") or eql(u8, job.state, "preparing")) continue;
            if (unzip) |flag| _ = c.sqlite3_bind_int(stmt, 1, @intFromBool(flag));
            if (unzip != null) {
                bind(stmt, 2, hash);
                _ = c.sqlite3_bind_int64(stmt, 3, id);
                bind(stmt, 4, job.destination);
            } else {
                bind(stmt, 1, hash);
                _ = c.sqlite3_bind_int64(stmt, 2, id);
                bind(stmt, 3, job.destination);
            }
            if (c.sqlite3_step(stmt) != c.SQLITE_DONE or c.sqlite3_reset(stmt) != c.SQLITE_OK) return error.Database;
        }
    } else {
        const stmt = if (unzip != null)
            try statement(db, "UPDATE jobs SET state='queued',progress=0,detail='',extract=? WHERE hash=? AND name=? AND destination=?")
        else
            try statement(db, "UPDATE jobs SET state='queued',progress=0,detail='' WHERE hash=? AND name=? AND destination=?");
        defer _ = c.sqlite3_finalize(stmt);
        for (entries.items) |job| {
            if (eql(u8, job.state, "queued") or eql(u8, job.state, "downloading") or eql(u8, job.state, "preparing")) continue;
            if (unzip) |flag| _ = c.sqlite3_bind_int(stmt, 1, @intFromBool(flag));
            if (unzip != null) {
                bind(stmt, 2, hash);
                bind(stmt, 3, job.name);
                bind(stmt, 4, job.destination);
            } else {
                bind(stmt, 1, hash);
                bind(stmt, 2, job.name);
                bind(stmt, 3, job.destination);
            }
            if (c.sqlite3_step(stmt) != c.SQLITE_DONE or c.sqlite3_reset(stmt) != c.SQLITE_OK) return error.Database;
        }
    }
    if (count == 0 and strict) return error.NotImported;
    return count;
}

fn removeJobs(hash: []const u8) !void {
    const db = try openDb();
    defer _ = c.sqlite3_close(db);
    const s = try statement(db, "DELETE FROM jobs WHERE hash=?");
    defer _ = c.sqlite3_finalize(s);
    bind(s, 1, hash);
    if (c.sqlite3_step(s) != c.SQLITE_DONE) return error.Database;
}

fn saveContents(db: *c.sqlite3, hash: []const u8, contents: []const Content) !void {
    if (c.sqlite3_exec(db, "BEGIN IMMEDIATE", null, null, null) != c.SQLITE_OK) return error.Database;
    const clear = try statement(db, "DELETE FROM pack_contents WHERE hash=?");
    bind(clear, 1, hash);
    const cleared = c.sqlite3_step(clear);
    _ = c.sqlite3_finalize(clear);
    if (cleared != c.SQLITE_DONE) {
        _ = c.sqlite3_exec(db, "ROLLBACK", null, null, null);
        return error.Database;
    }
    const insert = try statement(db, "INSERT OR REPLACE INTO pack_contents(hash,path,platform,role) VALUES(?,?,?,?)");
    for (contents) |content| {
        bind(insert, 1, hash);
        bind(insert, 2, content.path);
        bind(insert, 3, content.platform);
        bind(insert, 4, content.role);
        const inserted = c.sqlite3_step(insert);
        _ = c.sqlite3_reset(insert);
        if (inserted != c.SQLITE_DONE) {
            _ = c.sqlite3_finalize(insert);
            _ = c.sqlite3_exec(db, "ROLLBACK", null, null, null);
            return error.Database;
        }
    }
    _ = c.sqlite3_finalize(insert);
    if (c.sqlite3_exec(db, "COMMIT", null, null, null) != c.SQLITE_OK) return error.Database;
}

fn validateContent(path: []const u8, platform: []const u8, role: []const u8, entries: []const Game) !void {
    if (path.len > 1024 or (path.len > 0 and !safeRelative(path))) return error.InvalidContent;
    if (platform.len > 0 and media.platform(platform) == null) return error.InvalidPlatform;
    if (role.len > 0 and !eql(u8, role, "games") and !eql(u8, role, "companions")) return error.InvalidContent;
    if (path.len == 0) return;
    for (entries) |game| if (directChild(path, game.name)) return;
    return error.PathNotFound;
}

fn normalizeContents(a: A, entries: []const Game, items: []const Content) ![]const Content {
    if (items.len > 50) return error.TooManyContents;
    var out: std.ArrayList(Content) = .empty;
    for (items) |item| {
        try validateContent(item.path, item.platform, item.role, entries);
        for (out.items) |prior| if (eql(u8, prior.path, item.path)) return error.InvalidContent;
        try out.append(a, .{ .path = item.path, .platform = item.platform, .role = item.role });
    }
    if (out.items.len == 0) try out.append(a, .{});
    return out.items;
}

fn savePack(pack: Pack) !void {
    const db = try openDb();
    defer _ = c.sqlite3_close(db);
    const s = try statement(db, "INSERT INTO packs(hash,platform,name,pending,role,path) VALUES(?,?,?,?,?,?) ON CONFLICT(hash) DO UPDATE SET platform=excluded.platform,name=excluded.name,pending=excluded.pending,role=excluded.role,path=excluded.path");
    defer _ = c.sqlite3_finalize(s);
    bind(s, 1, pack.hash);
    bind(s, 2, pack.platform);
    bind(s, 3, pack.name);
    _ = c.sqlite3_bind_int(s, 4, @intFromBool(pack.pending));
    bind(s, 5, pack.role);
    bind(s, 6, pack.path);
    if (c.sqlite3_step(s) != c.SQLITE_DONE) return error.Database;
    if (pack.contents.len > 0 and !pack.configured) try saveContents(db, pack.hash, pack.contents);
}

fn destinationFor(id: []const u8) ?Destination {
    for (cfg.destinations) |d| if (eql(u8, d.id, id)) return d;
    return null;
}

// The deployment sets where a destination writes; the label is the only part
// the interface can rename, stored in SQLite like the pack names.
fn storedDestinationLabel(db: *c.sqlite3, a: A, id: []const u8) []const u8 {
    const s = statement(db, "SELECT label FROM destination_labels WHERE id=?") catch return "";
    defer _ = c.sqlite3_finalize(s);
    bind(s, 1, id);
    if (c.sqlite3_step(s) != c.SQLITE_ROW) return "";
    return col(a, s, 0) catch "";
}

fn saveDestinationLabel(id: []const u8, label: []const u8) !void {
    const db = try openDb();
    defer _ = c.sqlite3_close(db);
    if (label.len == 0) {
        const del = try statement(db, "DELETE FROM destination_labels WHERE id=?");
        defer _ = c.sqlite3_finalize(del);
        bind(del, 1, id);
        if (c.sqlite3_step(del) != c.SQLITE_DONE) return error.Database;
        return;
    }
    const s = try statement(db, "INSERT INTO destination_labels(id,label) VALUES(?,?) ON CONFLICT(id) DO UPDATE SET label=excluded.label");
    defer _ = c.sqlite3_finalize(s);
    bind(s, 1, id);
    bind(s, 2, label);
    if (c.sqlite3_step(s) != c.SQLITE_DONE) return error.Database;
}

fn destinationsWithLabels(a: A) ![]const Destination {
    const targets = try a.dupe(Destination, cfg.destinations);
    const db = openDb() catch return targets;
    defer _ = c.sqlite3_close(db);
    for (targets) |*target| {
        const label = storedDestinationLabel(db, a, target.id);
        if (label.len > 0) target.label = label;
    }
    return targets;
}

fn cleanName(name: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, name, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > 80) return null;
    for (trimmed) |ch| if (ch < 32 or ch == 127) return null;
    return trimmed;
}

fn placeholderName(name: []const u8) bool {
    return name.len == 0 or eql(u8, name, "Novo torrent");
}

fn packLabel(hash: []const u8, fallback: []const u8) []const u8 {
    if (c.pthread_mutex_lock(&names_lock) != 0) return fallback;
    defer _ = c.pthread_mutex_unlock(&names_lock);
    if (pack_names.get(hash)) |name| return name;
    return derived_names.get(hash) orelse fallback;
}

fn rememberName(hash: []const u8, name: []const u8) void {
    if (name.len == 0) return;
    if (c.pthread_mutex_lock(&names_lock) != 0) return;
    defer _ = c.pthread_mutex_unlock(&names_lock);
    if (derived_names.contains(hash)) return;
    const a = std.heap.page_allocator;
    const key = a.dupe(u8, hash) catch return;
    const value = a.dupe(u8, name) catch return;
    derived_names.put(key, value) catch {};
}

// Derive a display label for every pack from the torrent file tree. Names are
// never hardcoded: the console folder is the source of truth.
fn refreshNames() bool {
    var outer = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer outer.deinit();
    const packs = packsAt(outer.allocator()) catch return false;
    var complete = true;
    for (packs) |pack| {
        if (packLabel(pack.hash, "").len > 0) continue;
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const entries = files(arena.allocator(), pack.hash) catch {
            complete = false;
            continue;
        };
        const identified = identifyPack(arena.allocator(), pack, entries) catch {
            complete = false;
            continue;
        };
        if (placeholderName(identified.name)) {
            complete = false;
            continue;
        }
        rememberName(pack.hash, identified.name);
        if (!eql(u8, identified.name, pack.name) or !contentsEqual(identified.contents, pack.contents)) savePack(identified) catch {};
    }
    return complete;
}

fn loadNames() void {
    const a = std.heap.page_allocator;
    const fd = c.open(cfg.names.ptr, c.O_RDONLY | c.O_NOFOLLOW);
    if (fd < 0) return;
    defer _ = c.close(fd);
    var data: std.ArrayList(u8) = .empty;
    var chunk: [8192]u8 = undefined;
    while (true) {
        const n = c.read(fd, &chunk, chunk.len);
        if (n < 0) return;
        if (n == 0) break;
        if (data.items.len + @as(usize, @intCast(n)) > 1 << 20) return;
        data.appendSlice(a, chunk[0..@intCast(n)]) catch return;
    }
    const parsed = jsonParse(std.json.Value, a, data.items) catch return;
    if (parsed != .object) return;
    var entries = parsed.object.iterator();
    while (entries.next()) |entry| {
        if (!media.validHash(entry.key_ptr.*)) continue;
        const value = entry.value_ptr.*;
        if (value != .string) continue;
        const name = cleanName(value.string) orelse continue;
        const key = a.dupe(u8, entry.key_ptr.*) catch continue;
        const stored = a.dupe(u8, name) catch continue;
        pack_names.put(key, stored) catch {};
    }
}

fn writeNames(a: A) !void {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '{');
    var first = true;
    var entries = pack_names.iterator();
    while (entries.next()) |entry| {
        if (!first) try out.append(a, ',');
        first = false;
        try out.appendSlice(a, try std.json.Stringify.valueAlloc(a, entry.key_ptr.*, .{}));
        try out.append(a, ':');
        try out.appendSlice(a, try std.json.Stringify.valueAlloc(a, entry.value_ptr.*, .{}));
    }
    try out.append(a, '}');
    const tmp = try std.fmt.allocPrintSentinel(a, "{s}.tmp", .{cfg.names}, 0);
    const fd = c.open(tmp.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC | c.O_NOFOLLOW, @as(c.mode_t, 0o600));
    if (fd < 0) return error.Database;
    try writeAll(fd, out.items);
    if (c.fsync(fd) != 0) {
        _ = c.close(fd);
        return error.Database;
    }
    _ = c.close(fd);
    if (c.rename(tmp.ptr, cfg.names.ptr) != 0) return error.Database;
}

fn setPackName(hash: []const u8, name: []const u8) !void {
    if (c.pthread_mutex_lock(&names_lock) != 0) return error.Database;
    defer _ = c.pthread_mutex_unlock(&names_lock);
    const a = std.heap.page_allocator;
    if (name.len == 0) {
        _ = pack_names.remove(hash);
        _ = derived_names.remove(hash);
    } else {
        const key = try a.dupe(u8, hash);
        const value = try a.dupe(u8, name);
        try pack_names.put(key, value);
    }
    try writeNames(a);
}

fn migrate(db: *c.sqlite3) !void {
    _ = c.sqlite3_exec(db, "PRAGMA journal_mode=WAL", null, null, null);
    _ = c.sqlite3_exec(db, "PRAGMA synchronous=NORMAL", null, null, null);
    const old = "CREATE TABLE IF NOT EXISTS jobs(hash TEXT NOT NULL,idx INTEGER NOT NULL,name TEXT NOT NULL,state TEXT NOT NULL,progress REAL NOT NULL,detail TEXT NOT NULL,UNIQUE(hash,idx))";
    const new = "CREATE TABLE jobs_v2(hash TEXT NOT NULL,idx INTEGER NOT NULL,name TEXT NOT NULL,state TEXT NOT NULL,progress REAL NOT NULL,detail TEXT NOT NULL,platform TEXT NOT NULL,destination TEXT NOT NULL,UNIQUE(hash,idx,destination))";
    if (c.sqlite3_exec(db, old, null, null, null) != c.SQLITE_OK or
        c.sqlite3_exec(db, "CREATE TABLE IF NOT EXISTS packs(hash TEXT PRIMARY KEY,platform TEXT NOT NULL,name TEXT NOT NULL,pending INTEGER NOT NULL,role TEXT NOT NULL DEFAULT 'games',path TEXT NOT NULL DEFAULT '')", null, null, null) != c.SQLITE_OK) return error.Database;
    const pack_role = try statement(db, "SELECT 1 FROM pragma_table_info('packs') WHERE name='role'");
    const role_result = c.sqlite3_step(pack_role);
    _ = c.sqlite3_finalize(pack_role);
    if (role_result == c.SQLITE_DONE and c.sqlite3_exec(db, "ALTER TABLE packs ADD COLUMN role TEXT NOT NULL DEFAULT 'games'", null, null, null) != c.SQLITE_OK) return error.Database;
    if (role_result != c.SQLITE_ROW and role_result != c.SQLITE_DONE) return error.Database;
    const pack_path = try statement(db, "SELECT 1 FROM pragma_table_info('packs') WHERE name='path'");
    const path_result = c.sqlite3_step(pack_path);
    _ = c.sqlite3_finalize(pack_path);
    if (path_result == c.SQLITE_DONE and c.sqlite3_exec(db, "ALTER TABLE packs ADD COLUMN path TEXT NOT NULL DEFAULT ''", null, null, null) != c.SQLITE_OK) return error.Database;
    if (path_result != c.SQLITE_ROW and path_result != c.SQLITE_DONE) return error.Database;
    if (c.sqlite3_exec(db, "CREATE TABLE IF NOT EXISTS pack_contents(hash TEXT NOT NULL,path TEXT NOT NULL DEFAULT '',platform TEXT NOT NULL DEFAULT '',role TEXT NOT NULL DEFAULT '',PRIMARY KEY(hash,path));" ++
        "INSERT OR IGNORE INTO pack_contents(hash,path,platform) SELECT hash,path,platform FROM packs WHERE (path<>'' OR platform<>'') AND hash NOT IN (SELECT hash FROM pack_contents);" ++
        "UPDATE packs SET path='', platform='';" ++
        "CREATE TABLE IF NOT EXISTS destination_labels(id TEXT PRIMARY KEY,label TEXT NOT NULL);", null, null, null) != c.SQLITE_OK) return error.Database;
    const content_role = try statement(db, "SELECT 1 FROM pragma_table_info('pack_contents') WHERE name='role'");
    const content_role_result = c.sqlite3_step(content_role);
    _ = c.sqlite3_finalize(content_role);
    if (content_role_result == c.SQLITE_DONE and c.sqlite3_exec(db, "ALTER TABLE pack_contents ADD COLUMN role TEXT NOT NULL DEFAULT ''", null, null, null) != c.SQLITE_OK) return error.Database;
    if (content_role_result != c.SQLITE_ROW and content_role_result != c.SQLITE_DONE) return error.Database;
    const s = try statement(db, "SELECT 1 FROM pragma_table_info('jobs') WHERE name='destination'");
    const result = c.sqlite3_step(s);
    _ = c.sqlite3_finalize(s);
    if (result == c.SQLITE_DONE) {
        if (c.sqlite3_exec(db, "BEGIN IMMEDIATE;" ++ new ++ ";INSERT INTO jobs_v2 SELECT *, '', 'batocera' FROM jobs;DROP TABLE jobs;ALTER TABLE jobs_v2 RENAME TO jobs;COMMIT;", null, null, null) != c.SQLITE_OK) return error.Database;
    } else if (result != c.SQLITE_ROW) return error.Database;
    const job_extract = try statement(db, "SELECT 1 FROM pragma_table_info('jobs') WHERE name='extract'");
    const extract_result = c.sqlite3_step(job_extract);
    _ = c.sqlite3_finalize(job_extract);
    if (extract_result == c.SQLITE_DONE and c.sqlite3_exec(db, "ALTER TABLE jobs ADD COLUMN extract INTEGER NOT NULL DEFAULT 0", null, null, null) != c.SQLITE_OK) return error.Database;
    if (extract_result != c.SQLITE_ROW and extract_result != c.SQLITE_DONE) return error.Database;
}

fn fetchTorrent(a: A, url: []const u8) ![]const u8 {
    const parsed = std.Uri.parse(url) catch return error.InvalidTorrentLink;
    if (!eql(u8, parsed.scheme, "https") or parsed.user != null or parsed.password != null or parsed.port != null) return error.InvalidTorrentLink;
    const host = (parsed.host orelse return error.InvalidTorrentLink).percent_encoded;
    var list = std.mem.splitScalar(u8, cfg.link_hosts, ',');
    while (list.next()) |allowed| {
        if (std.ascii.eqlIgnoreCase(host, std.mem.trim(u8, allowed, " "))) break;
    } else return error.InvalidTorrentLink;
    const h = c.curl_easy_init() orelse return error.InvalidTorrentLink;
    defer c.curl_easy_cleanup(h);
    const full = try a.dupeSentinel(u8, url, 0);
    var body: Body = .{ .alloc = a };
    _ = c.curl_easy_setopt(h, c.CURLOPT_URL, full.ptr);
    _ = c.curl_easy_setopt(h, c.CURLOPT_PROTOCOLS_STR, @as([*:0]const u8, "https"));
    _ = c.curl_easy_setopt(h, c.CURLOPT_TIMEOUT, @as(c_long, 30));
    _ = c.curl_easy_setopt(h, c.CURLOPT_WRITEFUNCTION, &bodyWrite);
    _ = c.curl_easy_setopt(h, c.CURLOPT_WRITEDATA, &body);
    var status: c_long = 0;
    if (c.curl_easy_perform(h) != c.CURLE_OK or c.curl_easy_getinfo(h, c.CURLINFO_RESPONSE_CODE, &status) != c.CURLE_OK or status != 200)
        return error.InvalidTorrentLink;
    return body.data.items;
}

fn encoded(a: A, input: []const u8) ![]const u8 {
    const h = c.curl_easy_init() orelse return error.QbitUnavailable;
    defer c.curl_easy_cleanup(h);
    const e = c.curl_easy_escape(h, input.ptr, @intCast(input.len));
    if (e == null) return error.QbitUnavailable;
    defer c.curl_free(e);
    return a.dupe(u8, std.mem.span(e));
}

fn owned(a: A, torrent: Torrent) !bool {
    const tag = try std.fmt.allocPrint(a, "retrorelay-{s}", .{torrent.hash});
    var tags = std.mem.splitScalar(u8, torrent.tags, ',');
    while (tags.next()) |item| if (eql(u8, std.mem.trim(u8, item, " "), tag)) return true;
    return false;
}

fn addTorrent(a: A, raw: []const u8, upload: bool) !Pack {
    if (c.pthread_mutex_lock(&add_lock) != 0) return error.Database;
    defer _ = c.pthread_mutex_unlock(&add_lock);
    const link = if (upload) "" else std.mem.trim(u8, raw, " \r\n\t");
    if (link.len > 16384 or std.mem.indexOfAny(u8, link, "\r\n\x00") != null) return error.InvalidTorrentLink;
    const magnet = std.mem.startsWith(u8, link, "magnet:");
    const bytes = if (upload) raw else if (magnet) null else try fetchTorrent(a, link);
    const hash = if (bytes) |data| try media.torrentHash(a, data) else try media.magnetHash(a, link);
    if (try packFor(a, hash)) |pack| return refine(a, pack);
    const torrents = try jsonParse([]Torrent, a, try qbit(a, "info", null));
    for (torrents) |t| {
        if (!eql(u8, t.hash, hash)) continue;
        if (!eql(u8, t.save_path, cfg.remote) and !nested(cfg.remote, t.save_path)) return error.InvalidSavePath;
        const entry: Pack = .{ .hash = hash, .platform = "", .name = t.name, .pending = try owned(a, t), .contents = &.{.{}} };
        try savePack(entry);
        return refine(a, entry);
    }
    const save = try std.fmt.allocPrint(a, "{s}/retrorelay/{s}", .{ cfg.remote, hash[0..12] });
    const form = if (magnet)
        try std.fmt.allocPrint(a, "urls={s}&stopped=false&stopCondition=MetadataReceived&autoTMM=false&tags=retrorelay-{s}&savepath={s}", .{ try encoded(a, link), hash, try encoded(a, save) })
    else
        try std.fmt.allocPrint(a, "stopped=true&autoTMM=false&tags=retrorelay-{s}&savepath={s}", .{ hash, save });
    const result = try qbitRequest(a, "add", form, bytes);
    if (std.ascii.startsWithIgnoreCase(result, "fails")) return error.InvalidTorrent;
    const entry: Pack = .{ .hash = hash, .name = "Novo torrent", .platform = "", .pending = true, .contents = &.{.{}} };
    try savePack(entry);
    return refine(a, entry);
}

fn stopped(t: Torrent) bool {
    return std.mem.startsWith(u8, t.state, "stopped") or std.mem.startsWith(u8, t.state, "paused");
}

fn commonFolder(entries: []const Game) ?[]const u8 {
    if (entries.len == 0) return null;
    var folder = std.fs.path.dirname(entries[0].name) orelse return null;
    for (entries[1..]) |game| {
        const other = std.fs.path.dirname(game.name) orelse return null;
        const end = @min(folder.len, other.len);
        var at: usize = 0;
        while (at < end and folder[at] == other[at]) at += 1;
        if (!(at == folder.len or folder[at] == '/') or !(at == other.len or other[at] == '/')) {
            while (at > 0 and folder[at - 1] != '/') at -= 1;
        }
        folder = folder[0..at];
    }
    const trimmed = std.mem.trimEnd(u8, folder, "/");
    return if (trimmed.len == 0) null else trimmed;
}

// A file belongs to a chosen folder only when it sits directly in it. Files
// in subfolders are left out unless that subfolder is chosen as well. The
// empty path is the torrent root and keeps every file.
fn directChild(root: []const u8, path: []const u8) bool {
    return nested(root, path) and std.mem.indexOfScalar(u8, path[root.len + 1 ..], '/') == null;
}

fn scopedFiles(a: A, entries: []const Game, prefix: []const u8) ![]const Game {
    if (prefix.len == 0) return entries;
    var out: std.ArrayList(Game) = .empty;
    for (entries) |game| if (directChild(prefix, game.name)) try out.append(a, game);
    return out.items;
}

// A pack can point at several folders of the same torrent, each with its own
// console. Files are unioned by index so overlapping prefixes are listed once.
fn packFiles(a: A, pack: Pack, entries: []const Game) ![]const Game {
    if (pack.contents.len <= 1) return scopedFiles(a, entries, if (pack.contents.len == 1) pack.contents[0].path else "");
    var seen = std.AutoHashMap(u32, void).init(a);
    var out: std.ArrayList(Game) = .empty;
    for (pack.contents) |content| {
        for (entries) |game| {
            if (content.path.len > 0 and !directChild(content.path, game.name)) continue;
            if (seen.contains(game.index)) continue;
            try seen.put(game.index, {});
            try out.append(a, game);
        }
    }
    return out.items;
}

fn contentFor(pack: Pack, name: []const u8) Content {
    var best: Content = .{};
    var best_len: usize = 0;
    for (pack.contents) |content| {
        if (content.path.len == 0) continue;
        if (directChild(content.path, name) and content.path.len > best_len) {
            best = content;
            best_len = content.path.len;
        }
    }
    if (best_len > 0) return best;
    for (pack.contents) |content| if (content.path.len == 0) return content;
    return .{};
}

fn contentRole(pack: Pack, content: Content) []const u8 {
    return if (content.role.len > 0) content.role else pack.role;
}

fn pathRole(pack: Pack, name: []const u8) []const u8 {
    return contentRole(pack, contentFor(pack, name));
}

fn derivedRole(pack: Pack, contents: []const Content) []const u8 {
    var explicit = false;
    for (contents) |content| {
        if (content.role.len == 0) continue;
        explicit = true;
        if (!eql(u8, content.role, "companions")) return "games";
    }
    return if (explicit) "companions" else pack.role;
}

fn companionFiles(a: A, pack: Pack, entries: []const Game) ![]const Game {
    if (!eql(u8, pack.role, "companions")) {
        var seen = std.AutoHashMap(u32, void).init(a);
        var out: std.ArrayList(Game) = .empty;
        for (pack.contents) |content| {
            if (!eql(u8, contentRole(pack, content), "companions")) continue;
            for (entries) |game| {
                if (content.path.len > 0 and !directChild(content.path, game.name)) continue;
                if (seen.contains(game.index)) continue;
                try seen.put(game.index, {});
                try out.append(a, game);
            }
        }
        return out.items;
    }
    return packFiles(a, pack, entries);
}

fn packPlatform(a: A, pack: Pack, name: []const u8) ![]const u8 {
    const content = contentFor(pack, name);
    if (content.platform.len > 0) return content.platform;
    return media.detect(a, name, pack.name);
}

fn contentsEqual(left: []const Content, right: []const Content) bool {
    if (left.len != right.len) return false;
    for (left, right) |x, y| {
        if (!eql(u8, x.path, y.path) or !eql(u8, x.platform, y.platform)) return false;
    }
    return true;
}

fn detectScope(a: A, scoped: []const Game) ![]const u8 {
    var found: []const u8 = "";
    for (scoped) |game| {
        const detected = try media.detect(a, game.name, "");
        if (detected.len == 0) continue;
        if (found.len == 0) found = detected else if (!eql(u8, found, detected)) return "";
    }
    return found;
}

fn identifyPack(a: A, pack: Pack, entries: []const Game) !Pack {
    // Myrient torrents are named after the site, so the console only appears in
    // the file tree. Use the deepest folder shared by every file as the label.
    // With several contents the shared folder is not a console, so the torrent
    // name stays as the label until renamed.
    if (pack.contents.len == 0) return pack;
    var identified = pack;
    const copied = try a.dupe(Content, pack.contents);
    identified.contents = copied;
    if (copied.len == 1) {
        const scoped = try packFiles(a, pack, entries);
        if (commonFolder(scoped)) |folder| {
            const name = std.fs.path.basename(folder);
            if (name.len > 0) identified.name = name;
        }
    }
    for (copied) |*content| {
        if (content.platform.len > 0) continue;
        content.platform = try detectScope(a, try scopedFiles(a, entries, content.path));
    }
    identified.platform = copied[0].platform;
    return identified;
}

fn refine(a: A, pack: Pack) !Pack {
    const entries = files(a, pack.hash) catch return pack;
    const identified = identifyPack(a, pack, entries) catch return pack;
    if (!placeholderName(identified.name)) rememberName(pack.hash, identified.name);
    if (!eql(u8, identified.name, pack.name) or !contentsEqual(identified.contents, pack.contents)) try savePack(identified);
    return identified;
}

fn namesWorker(_: ?*anyopaque) callconv(.c) ?*anyopaque {
    var tries: usize = 0;
    while (tries < 40) {
        if (refreshNames()) break;
        tries += 1;
        _ = c.sleep(15);
    }
    return null;
}

fn stagePack(a: A, pack: Pack, t: Torrent) !void {
    if (!stopped(t) or !try owned(a, t)) return;
    const entries = try files(a, t.hash);
    if (entries.len == 0) return;
    var ids: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    for (entries) |game| {
        if (game.priority == 0) continue;
        if (ids.items.len != 0) try ids.append(a, '|');
        try ids.appendSlice(a, try std.fmt.allocPrint(a, "{d}", .{game.index}));
        count += 1;
        if (count % 1000 == 0) {
            _ = try qbit(a, "filePrio", try std.fmt.allocPrint(a, "hash={s}&id={s}&priority=0", .{ t.hash, ids.items }));
            ids.clearRetainingCapacity();
        }
    }
    if (ids.items.len != 0) _ = try qbit(a, "filePrio", try std.fmt.allocPrint(a, "hash={s}&id={s}&priority=0", .{ t.hash, ids.items }));
    var ready = pack;
    ready.pending = false;
    if (placeholderName(ready.name)) ready.name = t.name;
    if (ready.platform.len == 0) ready.platform = try media.detect(a, "", t.name);
    const identified = try identifyPack(a, ready, entries);
    if (!placeholderName(identified.name)) rememberName(identified.hash, identified.name);
    try savePack(identified);
}

fn collectRegions(a: A, entries: []const Game) ![]const []const u8 {
    var found = std.StringHashMap(void).init(a);
    for (entries) |game| {
        const regions = try media.regionsOf(a, game.name);
        for (regions) |region| try found.put(region, {});
    }
    var out: std.ArrayList([]const u8) = .empty;
    for (media.regions) |region| if (found.contains(region)) try out.append(a, region);
    return out.items;
}

fn safeRelative(path: []const u8) bool {
    var each = std.mem.splitScalar(u8, path, '/');
    while (each.next()) |p| {
        if (p.len == 0 or eql(u8, p, ".") or eql(u8, p, "..")) return false;
        for (p) |ch| if (ch < 32 or ch == '\\' or ch == ':') return false;
    }
    return true;
}

fn eqExt(name: []const u8, extension: []const u8) bool {
    return std.ascii.eqlIgnoreCase(std.fs.path.extension(name), extension);
}

fn direct(name: []const u8, id: []const u8) bool {
    const p = media.platform(id) orelse return false;
    if (p.zip and eqExt(name, ".zip")) return true;
    for (p.formats) |extension| if (eqExt(name, extension)) return true;
    return false;
}

fn supported(game: Game, platform: []const u8) bool {
    if (!safeRelative(game.name)) return false;
    if (eqExt(game.name, ".zip")) return true;
    if (platform.len > 0) return direct(game.name, platform);
    for (media.platforms) |p| if (direct(game.name, p.id)) return true;
    return false;
}

fn displayGame(a: A, game: Game, pack: Pack) !Game {
    var view = game;
    view.name = std.fs.path.basename(game.name);
    view.platform = try packPlatform(a, pack, game.name);
    view.action = if (view.platform.len == 0) "" else if (direct(game.name, view.platform)) "copy" else "extract";
    view.kind = media.fileKind(a, game.name) catch "";
    return view;
}

fn openDb() !*c.sqlite3 {
    var db: ?*c.sqlite3 = null;
    if (c.sqlite3_open(cfg.db.ptr, &db) != c.SQLITE_OK) {
        _ = c.sqlite3_close(db);
        return error.Database;
    }
    _ = c.sqlite3_busy_timeout(db, 5000);
    return db.?;
}

fn statement(db: *c.sqlite3, sql: [*:0]const u8) !*c.sqlite3_stmt {
    var s: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &s, null) != c.SQLITE_OK) return error.Database;
    return s.?;
}
fn bind(s: *c.sqlite3_stmt, n: c_int, val: []const u8) void {
    _ = c.sqlite3_bind_text(s, n, val.ptr, @intCast(val.len), null);
}
fn col(a: A, s: *c.sqlite3_stmt, i: c_int) ![]const u8 {
    const ptr = c.sqlite3_column_text(s, i);
    return if (ptr == null) "" else a.dupe(u8, ptr[0..@intCast(c.sqlite3_column_bytes(s, i))]);
}
fn readJobs(a: A, s: *c.sqlite3_stmt) ![]Job {
    var out: std.ArrayList(Job) = .empty;
    while (true) {
        const result = c.sqlite3_step(s);
        if (result == c.SQLITE_DONE) break;
        if (result != c.SQLITE_ROW) return error.Database;
        try out.append(a, .{
            .hash = try col(a, s, 0),
            .idx = @intCast(c.sqlite3_column_int64(s, 1)),
            .name = try col(a, s, 2),
            .state = try col(a, s, 3),
            .progress = c.sqlite3_column_double(s, 4),
            .detail = try col(a, s, 5),
            .platform = try col(a, s, 6),
            .destination = try col(a, s, 7),
            .extract = c.sqlite3_column_int(s, 8) != 0,
        });
    }
    return out.items;
}

fn jobs(a: A, active: bool) ![]Job {
    const db = try openDb();
    defer _ = c.sqlite3_close(db);
    const s = try statement(db, if (active)
        "SELECT * FROM jobs WHERE state IN ('queued','downloading','preparing') ORDER BY rowid"
    else
        "SELECT * FROM jobs ORDER BY rowid DESC LIMIT 250");
    defer _ = c.sqlite3_finalize(s);
    return readJobs(a, s);
}

fn jobsPage(a: A, filter: []const u8, offset: usize, limit: usize) ![]Job {
    const db = try openDb();
    defer _ = c.sqlite3_close(db);
    var s: *c.sqlite3_stmt = undefined;
    if (filter.len == 0 or eql(u8, filter, "all")) {
        s = try statement(db, "SELECT * FROM jobs ORDER BY rowid DESC LIMIT ? OFFSET ?");
        _ = c.sqlite3_bind_int64(s, 1, @intCast(limit));
        _ = c.sqlite3_bind_int64(s, 2, @intCast(offset));
    } else if (eql(u8, filter, "active")) {
        s = try statement(db, "SELECT * FROM jobs WHERE state IN ('queued','downloading','preparing') ORDER BY rowid DESC LIMIT ? OFFSET ?");
        _ = c.sqlite3_bind_int64(s, 1, @intCast(limit));
        _ = c.sqlite3_bind_int64(s, 2, @intCast(offset));
    } else if (eql(u8, filter, "queued") or eql(u8, filter, "downloading") or eql(u8, filter, "preparing") or eql(u8, filter, "ready") or eql(u8, filter, "error")) {
        s = try statement(db, "SELECT * FROM jobs WHERE state=? ORDER BY rowid DESC LIMIT ? OFFSET ?");
        bind(s, 1, filter);
        _ = c.sqlite3_bind_int64(s, 2, @intCast(limit));
        _ = c.sqlite3_bind_int64(s, 3, @intCast(offset));
    } else {
        s = try statement(db, "SELECT * FROM jobs ORDER BY rowid DESC LIMIT ? OFFSET ?");
        _ = c.sqlite3_bind_int64(s, 1, @intCast(limit));
        _ = c.sqlite3_bind_int64(s, 2, @intCast(offset));
    }
    defer _ = c.sqlite3_finalize(s);
    return readJobs(a, s);
}

const PackActive = struct { hash: []const u8, active: usize };
const JobSummary = struct { active: usize, queued: usize, downloading: usize, preparing: usize, ready: usize, errors: usize, total: usize, packs: []const PackActive };

fn jobSummary(a: A) !JobSummary {
    const db = try openDb();
    defer _ = c.sqlite3_close(db);
    var summary = JobSummary{ .active = 0, .queued = 0, .downloading = 0, .preparing = 0, .ready = 0, .errors = 0, .total = 0, .packs = &.{} };
    {
        const s = try statement(db, "SELECT state, COUNT(*) FROM jobs GROUP BY state");
        defer _ = c.sqlite3_finalize(s);
        while (c.sqlite3_step(s) == c.SQLITE_ROW) {
            const state = try col(a, s, 0);
            const count: usize = @intCast(c.sqlite3_column_int64(s, 1));
            if (eql(u8, state, "queued")) summary.queued = count else if (eql(u8, state, "downloading")) summary.downloading = count else if (eql(u8, state, "preparing")) summary.preparing = count else if (eql(u8, state, "ready")) summary.ready = count else if (eql(u8, state, "error")) summary.errors = count;
            summary.total += count;
        }
    }
    summary.active = summary.queued + summary.downloading + summary.preparing;
    var packs: std.ArrayList(PackActive) = .empty;
    {
        const s = try statement(db, "SELECT hash, COUNT(*) FROM jobs WHERE state IN ('queued','downloading','preparing') GROUP BY hash");
        defer _ = c.sqlite3_finalize(s);
        while (c.sqlite3_step(s) == c.SQLITE_ROW) try packs.append(a, .{ .hash = try col(a, s, 0), .active = @intCast(c.sqlite3_column_int64(s, 1)) });
    }
    summary.packs = packs.items;
    return summary;
}
fn putJobs(specs: []const JobSpec) !void {
    const db = try openDb();
    defer _ = c.sqlite3_close(db);
    if (c.sqlite3_exec(db, "BEGIN IMMEDIATE", null, null, null) != c.SQLITE_OK) return error.Database;
    errdefer _ = c.sqlite3_exec(db, "ROLLBACK", null, null, null);
    const s = try statement(db, "INSERT INTO jobs(hash,idx,name,state,progress,detail,platform,destination,extract) VALUES(?,?,?,'queued',0,'',?,?,?) ON CONFLICT(hash,idx,destination) DO UPDATE SET state='queued',detail='',platform=excluded.platform,extract=excluded.extract WHERE jobs.state='error' AND jobs.name=excluded.name");
    defer _ = c.sqlite3_finalize(s);
    for (specs) |spec| {
        bind(s, 1, spec.hash);
        _ = c.sqlite3_bind_int64(s, 2, spec.game.index);
        bind(s, 3, spec.game.name);
        bind(s, 4, spec.platform);
        bind(s, 5, spec.destination);
        _ = c.sqlite3_bind_int(s, 6, @intFromBool(spec.extract));
        if (c.sqlite3_step(s) != c.SQLITE_DONE or c.sqlite3_reset(s) != c.SQLITE_OK) return error.Database;
    }
    if (c.sqlite3_exec(db, "COMMIT", null, null, null) != c.SQLITE_OK) return error.Database;
}
fn update(job: Job, state: []const u8, progress: f64, detail: []const u8) void {
    const db = openDb() catch return;
    defer _ = c.sqlite3_close(db);
    const s = statement(db, "UPDATE jobs SET state=?,progress=?,detail=? WHERE hash=? AND idx=? AND destination=?") catch return;
    defer _ = c.sqlite3_finalize(s);
    bind(s, 1, state);
    _ = c.sqlite3_bind_double(s, 2, progress);
    bind(s, 3, detail);
    bind(s, 4, job.hash);
    _ = c.sqlite3_bind_int64(s, 5, job.idx);
    bind(s, 6, job.destination);
    _ = c.sqlite3_step(s);
}

fn real(a: A, path: [:0]const u8) ![]const u8 {
    const p = c.realpath(path.ptr, null);
    if (p == null) return error.PathUnavailable;
    defer c.free(p);
    return a.dupe(u8, std.mem.span(p));
}

fn nested(root: []const u8, path: []const u8) bool {
    return path.len > root.len and path[root.len] == '/' and std.mem.startsWith(u8, path, root);
}

fn writeAll(file: c_int, data: []const u8) !void {
    var rest = data;
    while (rest.len > 0) {
        const n = c.write(file, rest.ptr, rest.len);
        if (n <= 0) return error.WriteFailed;
        rest = rest[@intCast(n)..];
    }
}

fn outputFile(path: [:0]const u8) !c_int {
    const fd = c.open(path.ptr, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_NOFOLLOW, @as(c.mode_t, 0o644));
    return if (fd < 0) error.WriteFailed else fd;
}

fn copyImage(src: [:0]const u8, dest: [:0]const u8) !void {
    const input = c.open(src.ptr, c.O_RDONLY | c.O_NOFOLLOW);
    if (input < 0) return error.PathUnavailable;
    defer _ = c.close(input);
    const out = try outputFile(dest);
    defer _ = c.close(out);
    var buffer: [128 * 1024]u8 = undefined;
    while (true) {
        const count = c.read(input, &buffer, buffer.len);
        if (count < 0) return error.ReadFailed;
        if (count == 0) break;
        try writeAll(out, buffer[0..@intCast(count)]);
    }
}

fn clearStage(a: A, stage: [:0]const u8) void {
    const dir = c.opendir(stage.ptr) orelse return;
    defer _ = c.closedir(dir);
    while (c.readdir(dir)) |entry| {
        const name = std.mem.sliceTo(&entry.*.d_name, 0);
        if (eql(u8, name, ".") or eql(u8, name, "..")) continue;
        const path = std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ stage, name }, 0) catch continue;
        _ = c.unlink(path.ptr);
    }
    _ = c.rmdir(stage.ptr);
}

fn checkCue(a: A, stage: [:0]const u8, cue: []const u8) !void {
    const path = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ stage, cue }, 0);
    const fd = c.open(path.ptr, c.O_RDONLY | c.O_NOFOLLOW);
    if (fd < 0) return error.InvalidCue;
    defer _ = c.close(fd);
    var info: c.struct_stat = undefined;
    if (c.fstat(fd, &info) != 0 or info.st_size <= 0 or info.st_size > 1024 * 1024) return error.InvalidCue;
    const buf = try a.alloc(u8, @intCast(info.st_size));
    var count: usize = 0;
    while (count < buf.len) {
        const n = c.read(fd, buf[count..].ptr, buf.len - count);
        if (n <= 0) return error.InvalidCue;
        count += @intCast(n);
    }
    var lines = std.mem.splitScalar(u8, buf, '\n');
    var tracks: usize = 0;
    while (lines.next()) |line| {
        const text = std.mem.trim(u8, line, " \t\r");
        if (text.len < 6 or !std.ascii.eqlIgnoreCase(text[0..4], "file") or !std.ascii.isWhitespace(text[4])) continue;
        const rest = std.mem.trimStart(u8, text[4..], " \t");
        if (rest.len < 2) return error.InvalidCue;
        const ref = if (rest[0] == '"')
            rest[1..(std.mem.indexOfScalarPos(u8, rest, 1, '"') orelse return error.InvalidCue)]
        else
            rest[0..(std.mem.indexOfAny(u8, rest, " \t") orelse return error.InvalidCue)];
        if (!safeRelative(ref) or !eql(u8, std.fs.path.basename(ref), ref)) return error.InvalidCue;
        const track = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ stage, ref }, 0);
        if (c.access(track.ptr, c.R_OK) != 0) return error.MissingTrack;
        tracks += 1;
    }
    if (tracks == 0) return error.InvalidCue;
}

fn humanSize(a: A, bytes: u64) []const u8 {
    const gb = @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0 * 1024.0);
    if (gb >= 1.0) return std.fmt.allocPrint(a, "{d:.1} GiB", .{gb}) catch "";
    const mb = @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0);
    return std.fmt.allocPrint(a, "{d:.1} MiB", .{mb}) catch "";
}

fn reportExtraction(a: A, job: Job, expected: u64, written: u64, started: i64, last: *i64) void {
    const now: i64 = @intCast(c.time(null));
    if (now - last.* < 2 and written < expected) return;
    last.* = now;
    const elapsed: i64 = @max(1, now - started);
    const pct: f64 = if (expected == 0) 0 else @min(1.0, @as(f64, @floatFromInt(written)) / @as(f64, @floatFromInt(expected)));
    var detail: []const u8 = "";
    if (expected > 0) {
        const rate = @as(f64, @floatFromInt(written)) / @as(f64, @floatFromInt(elapsed));
        const pending = if (written >= expected) 0 else expected - written;
        const remaining: u64 = if (rate > 0) @intFromFloat(@as(f64, @floatFromInt(pending)) / rate) else 0;
        const eta = if (remaining >= 120) std.fmt.allocPrint(a, "{d} min", .{remaining / 60}) catch "" else std.fmt.allocPrint(a, "{d}s", .{remaining}) catch "";
        detail = std.fmt.allocPrint(a, "{s} de {s} · ETA {s}", .{ humanSize(a, written), humanSize(a, expected), eta }) catch "";
    } else {
        detail = std.fmt.allocPrint(a, "{s} extraídos", .{humanSize(a, written)}) catch "";
    }
    update(job, "preparing", pct, detail);
}

fn archiveExpectedSize(src: [:0]const u8, platform: []const u8, all_entries: bool) !u64 {
    const archive = c.archive_read_new() orelse return error.InvalidZip;
    defer _ = c.archive_read_free(archive);
    if (c.archive_read_support_format_zip(archive) != c.ARCHIVE_OK or
        c.archive_read_open_filename(archive, src.ptr, 128 * 1024) != c.ARCHIVE_OK) return error.InvalidZip;
    var entry: ?*c.struct_archive_entry = null;
    var total: u64 = 0;
    while (true) {
        const result = c.archive_read_next_header(archive, &entry);
        if (result == c.ARCHIVE_EOF) break;
        if (result != c.ARCHIVE_OK) return error.InvalidZip;
        const raw = c.archive_entry_pathname(entry);
        if (raw == null) return error.InvalidZip;
        const path = std.mem.trimEnd(u8, std.mem.span(raw), "/");
        const kind = c.archive_entry_filetype(entry);
        var include = all_entries;
        if (!all_entries) {
            const name = std.fs.path.basename(path);
            include = direct(name, platform) or eqExt(name, ".cue") or eqExt(name, ".gdi") or eqExt(name, ".ccd") or
                eqExt(name, ".bin") or eqExt(name, ".img") or eqExt(name, ".raw");
        }
        if (kind == 0o100000 and include) {
            const size = c.archive_entry_size(entry);
            if (size > 0) total += @intCast(size);
        }
        if (c.archive_read_data_skip(archive) != c.ARCHIVE_OK) return error.InvalidZip;
    }
    return total;
}

fn extract(a: A, src: [:0]const u8, stage: [:0]const u8, platform: []const u8, job: Job) !void {
    const archive = c.archive_read_new() orelse return error.InvalidZip;
    defer _ = c.archive_read_free(archive);
    if (c.archive_read_support_format_zip(archive) != c.ARCHIVE_OK or
        c.archive_read_open_filename(archive, src.ptr, 128 * 1024) != c.ARCHIVE_OK) return error.InvalidZip;
    const expected = archiveExpectedSize(src, platform, false) catch 0;
    const started: i64 = @intCast(c.time(null));
    var last = started - 2;
    var names: std.ArrayList([]const u8) = .empty;
    var total: u64 = 0;
    var launchable = false;
    var entry: ?*c.struct_archive_entry = null;
    while (true) {
        const result = c.archive_read_next_header(archive, &entry);
        if (result == c.ARCHIVE_EOF) break;
        if (result != c.ARCHIVE_OK) return error.InvalidZip;
        const raw = c.archive_entry_pathname(entry);
        if (raw == null) return error.InvalidZip;
        const path = std.mem.trimEnd(u8, std.mem.span(raw), "/");
        if (!safeRelative(path)) return error.UnsafePath;
        const kind = c.archive_entry_filetype(entry);
        if (kind == 0o040000) continue;
        if (kind != 0o100000 or c.archive_entry_hardlink(entry) != null) return error.UnsafePath;
        const name = std.fs.path.basename(path);
        const cue = eqExt(name, ".cue");
        const gdi = eqExt(name, ".gdi");
        const ccd = eqExt(name, ".ccd");
        const track = eqExt(name, ".bin") or eqExt(name, ".img") or eqExt(name, ".raw");
        if (!direct(name, platform) and !cue and !gdi and !ccd and !track) continue;
        for (names.items) |prior| if (std.ascii.eqlIgnoreCase(prior, name)) return error.DuplicateEntry;
        try names.append(a, try a.dupe(u8, name));
        if (names.items.len > 256) return error.ArchiveLimit;
        launchable = launchable or direct(name, platform) or cue or gdi;
        const dest = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ stage, name }, 0);
        const out = try outputFile(dest);
        defer _ = c.close(out);
        var buffer: [128 * 1024]u8 = undefined;
        while (true) {
            const amount = c.archive_read_data(archive, &buffer, buffer.len);
            if (amount < 0) return error.InvalidZip;
            if (amount == 0) break;
            total += @intCast(amount);
            if (total > cfg.max_extract) return error.ArchiveLimit;
            try writeAll(out, buffer[0..@intCast(amount)]);
            reportExtraction(a, job, expected, total, started, &last);
        }
    }
    if (!launchable) return error.NoDiscImage;
    for (names.items) |name| if (eqExt(name, ".cue")) try checkCue(a, stage, name);
}

fn localPath(a: A, t: Torrent, game: Game) ![:0]const u8 {
    if (!eql(u8, t.save_path, cfg.remote) and !nested(cfg.remote, t.save_path)) return error.UnsafePath;
    const suffix = if (t.save_path.len == cfg.remote.len) "" else t.save_path[cfg.remote.len + 1 ..];
    if ((suffix.len > 0 and !safeRelative(suffix)) or !safeRelative(game.name)) return error.UnsafePath;
    const local = if (suffix.len == 0)
        try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ cfg.downloads, game.name }, 0)
    else
        try std.fmt.allocPrintSentinel(a, "{s}/{s}/{s}", .{ cfg.downloads, suffix, game.name }, 0);
    if (!nested(cfg.downloads, try real(a, local))) return error.UnsafePath;
    var st: c.struct_stat = undefined;
    if (c.stat(local.ptr, &st) != 0 or (st.st_mode & c.S_IFMT) != c.S_IFREG or
        st.st_size < 0 or @as(u64, @intCast(st.st_size)) != game.size) return error.PathUnavailable;
    return local;
}

fn publishFlat(a: A, job: Job, t: Torrent, game: Game, target: Destination, platform: []const u8) !void {
    if (!safeRelative(platform)) return error.UnsafePath;
    const file_name = std.fs.path.basename(game.name);
    if (!safeRelative(file_name)) return error.UnsafePath;
    if (cfg.saves.len > 0 and eqExt(file_name, ".zip")) {
        if (eql(u8, platform, "psvita")) {
            // Vita patch ZIPs are either ux0 layouts (patch/, addcont/ or a
            // title folder) or a retail .pkg. The .pkg cannot be installed
            // without keys, so when the layout is unknown the ZIP is staged
            // like any other package for the emulator to install.
            const done = blk: {
                publishVitaCompanion(a, job, t, game) catch |err| switch (err) {
                    error.UnsupportedLayout => break :blk false,
                    else => return err,
                };
                break :blk true;
            };
            if (done) return;
        }
        if (eql(u8, platform, "xbox360")) {
            const done = blk: {
                publishXboxCompanion(a, job, t, game) catch |err| switch (err) {
                    error.UnsupportedLayout => break :blk false,
                    else => return err,
                };
                break :blk true;
            };
            if (done) return;
        }
    }
    const parent = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ target.root, platform }, 0);
    _ = c.mkdir(parent.ptr, 0o755);
    if (!eql(u8, try real(a, parent), parent)) return error.UnsafePath;
    const dest = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ parent, file_name }, 0);
    const location = try std.fmt.allocPrint(a, "{s}/{s}/{s}", .{ target.display, platform, file_name });
    var st: c.struct_stat = undefined;
    if (c.lstat(dest.ptr, &st) == 0) {
        update(job, "ready", 1, location);
        return;
    }
    const local = try localPath(a, t, game);
    if ((eql(u8, platform, "xbox360") or eql(u8, platform, "psvita")) and eqExt(file_name, ".zip")) {
        const stem = std.fs.path.stem(file_name);
        if (!safeRelative(stem)) return error.UnsafePath;
        const out_dir = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ parent, stem }, 0);
        const out_location = try std.fmt.allocPrint(a, "{s}/{s}/{s}", .{ target.display, platform, stem });
        if (c.lstat(out_dir.ptr, &st) == 0) {
            if ((st.st_mode & c.S_IFMT) != c.S_IFDIR) return error.DestinationExists;
            update(job, "ready", 1, out_location);
            return;
        }
        const stage = try std.fmt.allocPrintSentinel(a, "{s}/.retrorelay-{s}-{d}", .{ parent, job.hash, job.idx }, 0);
        if (c.lstat(stage.ptr, &st) == 0) {
            if ((st.st_mode & c.S_IFMT) != c.S_IFDIR) return error.UnsafePath;
            try removeTree(a, stage);
        }
        if (c.mkdir(stage.ptr, 0o755) != 0) return error.WriteFailed;
        defer removeTree(a, stage) catch {};
        try extractTree(a, local, stage, job);
        if (renameNoReplace(stage, out_dir)) |_| {} else |_| {
            if (c.lstat(out_dir.ptr, &st) == 0) {
                update(job, "ready", 1, out_location);
                return;
            }
            return error.PublicationFailed;
        }
        update(job, "ready", 1, out_location);
        return;
    }
    const temp = try std.fmt.allocPrintSentinel(a, "{s}/.retrorelay-{s}-{d}.tmp", .{ parent, job.hash, job.idx }, 0);
    if (!cfg.link or c.link(local.ptr, temp.ptr) != 0) try copyImage(local, temp);
    if (moveFileNoReplace(temp, dest)) |_| {} else |_| {
        _ = c.unlink(temp.ptr);
        if (c.lstat(dest.ptr, &st) == 0) {
            update(job, "ready", 1, location);
            return;
        }
        return error.PublicationFailed;
    }
    update(job, "ready", 1, location);
}

fn mkdirDir(a: A, base: [:0]const u8, rel_dir: []const u8) !void {
    if (rel_dir.len == 0) return;
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(a, base);
    var parts = std.mem.splitScalar(u8, rel_dir, '/');
    while (parts.next()) |part| {
        if (part.len == 0) continue;
        try buf.append(a, '/');
        try buf.appendSlice(a, part);
        const path = try std.fmt.allocPrintSentinel(a, "{s}", .{buf.items}, 0);
        _ = c.mkdir(path.ptr, 0o755);
    }
}

fn extractTree(a: A, src: [:0]const u8, dest: [:0]const u8, job: Job) !void {
    const archive = c.archive_read_new() orelse return error.InvalidZip;
    defer _ = c.archive_read_free(archive);
    if (c.archive_read_support_format_zip(archive) != c.ARCHIVE_OK or
        c.archive_read_open_filename(archive, src.ptr, 128 * 1024) != c.ARCHIVE_OK) return error.InvalidZip;
    const expected = archiveExpectedSize(src, "", true) catch 0;
    const started: i64 = @intCast(c.time(null));
    var last = started - 2;
    var entry: ?*c.struct_archive_entry = null;
    var total: u64 = 0;
    var count: usize = 0;
    while (true) {
        const result = c.archive_read_next_header(archive, &entry);
        if (result == c.ARCHIVE_EOF) break;
        if (result != c.ARCHIVE_OK) return error.InvalidZip;
        const raw = c.archive_entry_pathname(entry);
        if (raw == null) return error.InvalidZip;
        const path = std.mem.trimEnd(u8, std.mem.span(raw), "/");
        if (path.len == 0) continue;
        if (!safeRelative(path)) return error.UnsafePath;
        const kind = c.archive_entry_filetype(entry);
        if (kind == 0o040000) {
            try mkdirDir(a, dest, path);
            continue;
        }
        if (kind != 0o100000 or c.archive_entry_hardlink(entry) != null) return error.UnsafePath;
        if (std.fs.path.dirname(path)) |dir| try mkdirDir(a, dest, dir);
        const target = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dest, path }, 0);
        const out = try outputFile(target);
        defer _ = c.close(out);
        var buffer: [128 * 1024]u8 = undefined;
        while (true) {
            const amount = c.archive_read_data(archive, &buffer, buffer.len);
            if (amount < 0) return error.InvalidZip;
            if (amount == 0) break;
            total += @intCast(amount);
            if (total > cfg.max_extract) return error.ArchiveLimit;
            try writeAll(out, buffer[0..@intCast(amount)]);
            reportExtraction(a, job, expected, total, started, &last);
        }
        count += 1;
        if (count > 20000) return error.ArchiveLimit;
    }
}

fn stageDir(a: A, root: []const u8, sub: []const u8, job: Job) ![:0]const u8 {
    const base = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ root, sub }, 0);
    try ensureDir(base);
    const stage = try std.fmt.allocPrintSentinel(a, "{s}/.retrorelay-{s}-{d}.tmp", .{ base, job.hash, job.idx }, 0);
    try removePath(a, stage);
    try ensureDir(stage);
    return stage;
}

// A PSN content dump is a retail .pkg with its work.bin. The content id in
// the package header is plain text (UP9000-PCSA00017_00-...), so the title id
// is known without the key: the launcher can exist and the package is left in
// ux0/pkg for the one-time install in Vita3K.
fn pkgTitleId(a: A, dir: [:0]const u8) !?[]const u8 {
    const names = try dirNames(a, dir);
    for (names.items) |name| {
        const path = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir, name }, 0);
        if (isDirectory(path)) {
            if (try pkgTitleId(a, path)) |inside| return inside;
            continue;
        }
        if (!eqExt(name, ".pkg")) continue;
        const fd = c.open(path.ptr, c.O_RDONLY | c.O_NOFOLLOW);
        if (fd < 0) continue;
        var header: [128]u8 = undefined;
        const read = c.read(fd, &header, header.len);
        _ = c.close(fd);
        if (read < 0x40) continue;
        if (header[0] != 0x7f or header[1] != 'P' or header[2] != 'K' or header[3] != 'G') continue;
        if (header[0x36] != '-') continue;
        const title = header[0x37..0x40];
        if (!isTitleId(title)) continue;
        return try a.dupe(u8, title);
    }
    return null;
}

fn writeVitaMarker(a: A, target: Destination, game: Game, title: []const u8) !void {
    const roms = try ensureNested(a, target.root, "psvita");
    const marker_name = try std.fmt.allocPrintSentinel(a, "{s} [{s}].psvita", .{ std.fs.path.stem(std.fs.path.basename(game.name)), title }, 0);
    const marker = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ roms, marker_name }, 0);
    _ = c.unlink(marker.ptr);
    const out = try outputFile(marker);
    defer _ = c.close(out);
    try writeAll(out, title);
}

fn publishVitaGame(a: A, job: Job, t: Torrent, game: Game, target: Destination) !void {
    const local = try localPath(a, t, game);
    const stage = try stageDir(a, cfg.saves, "psvita", job);
    defer removePath(a, stage) catch {};
    update(job, "preparing", 0, "Preparando…");
    try extractTree(a, local, stage, job);
    const names = try dirNames(a, stage);
    var title: []const u8 = "";
    var root_title = false;
    if (names.items.len == 1 and isTitleId(names.items[0])) {
        const candidate = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ stage, names.items[0] }, 0);
        if (isDirectory(candidate)) {
            title = names.items[0];
            root_title = true;
        }
    }
    if (title.len == 0) title = try sfoTitleId(a, stage) orelse "";
    if (title.len == 0) {
        const package_title = (try pkgTitleId(a, stage)) orelse return error.UnsupportedLayout;
        const parent = try ensureNested(a, cfg.saves, "psvita/ux0/pkg");
        const dest = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ parent, package_title }, 0);
        try removePath(a, dest);
        try ensureDir(dest);
        try moveChildren(a, stage, dest);
        try writeVitaMarker(a, target, game, package_title);
        const location = try std.fmt.allocPrint(a, "{s}/psvita/ux0/pkg/{s}", .{ cfg.saves_display, package_title });
        update(job, "ready", 1, location);
        return;
    }
    const app = try ensureNested(a, cfg.saves, "psvita/ux0/app");
    const dest = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ app, title }, 0);
    if (root_title) {
        const src = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ stage, title }, 0);
        try replacePath(a, src, dest);
    } else {
        try removePath(a, dest);
        try ensureDir(dest);
        try moveChildren(a, stage, dest);
    }
    try writeVitaMarker(a, target, game, title);
    const location = try std.fmt.allocPrint(a, "{s}/psvita/ux0/app/{s}", .{ cfg.saves_display, title });
    update(job, "ready", 1, location);
}

fn publishVitaCompanion(a: A, job: Job, t: Torrent, game: Game) !void {
    const local = try localPath(a, t, game);
    const stage = try stageDir(a, cfg.saves, "psvita", job);
    defer removePath(a, stage) catch {};
    update(job, "preparing", 0, "Preparando…");
    try extractTree(a, local, stage, job);
    const kind = media.fileKind(a, job.name) catch "update";
    var location: []const u8 = "";
    const patch_dir = try std.fmt.allocPrintSentinel(a, "{s}/patch", .{stage}, 0);
    if (isDirectory(patch_dir)) {
        const titles = try dirNames(a, patch_dir);
        for (titles.items) |title| {
            if (!isTitleId(title)) return error.UnsupportedLayout;
            if (!vitaAppInstalled(a, title)) return error.TitleNotInstalled;
            const parent = try ensureNested(a, cfg.saves, "psvita/ux0/patch");
            const src = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ patch_dir, title }, 0);
            const dest = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ parent, title }, 0);
            try replacePath(a, src, dest);
            if (location.len == 0) location = try std.fmt.allocPrint(a, "{s}/psvita/ux0/patch/{s}", .{ cfg.saves_display, title });
        }
    }
    const addcont_dir = try std.fmt.allocPrintSentinel(a, "{s}/addcont", .{stage}, 0);
    if (isDirectory(addcont_dir)) {
        const titles = try dirNames(a, addcont_dir);
        for (titles.items) |title| {
            if (!isTitleId(title)) return error.UnsupportedLayout;
            if (!vitaAppInstalled(a, title)) return error.TitleNotInstalled;
            const parent = try ensureNested(a, cfg.saves, "psvita/ux0/addcont");
            const src = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ addcont_dir, title }, 0);
            const dest = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ parent, title }, 0);
            try moveChildren(a, src, dest);
            if (location.len == 0) location = try std.fmt.allocPrint(a, "{s}/psvita/ux0/addcont/{s}", .{ cfg.saves_display, title });
        }
    }
    if (location.len == 0) {
        const names = try dirNames(a, stage);
        if (names.items.len != 1 or !isTitleId(names.items[0])) return error.UnsupportedLayout;
        const title = names.items[0];
        if (!vitaAppInstalled(a, title)) return error.TitleNotInstalled;
        const src = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ stage, title }, 0);
        if (!isDirectory(src)) return error.UnsupportedLayout;
        if (eql(u8, kind, "dlc")) {
            const parent = try ensureNested(a, cfg.saves, "psvita/ux0/addcont");
            const dest = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ parent, title }, 0);
            try moveChildren(a, src, dest);
            location = try std.fmt.allocPrint(a, "{s}/psvita/ux0/addcont/{s}", .{ cfg.saves_display, title });
        } else {
            const parent = try ensureNested(a, cfg.saves, "psvita/ux0/patch");
            const dest = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ parent, title }, 0);
            try replacePath(a, src, dest);
            location = try std.fmt.allocPrint(a, "{s}/psvita/ux0/patch/{s}", .{ cfg.saves_display, title });
        }
    }
    update(job, "ready", 1, location);
}

fn publishXboxCompanion(a: A, job: Job, t: Torrent, game: Game) !void {
    const local = try localPath(a, t, game);
    const stage = try stageDir(a, cfg.saves, "xbox360", job);
    defer removePath(a, stage) catch {};
    update(job, "preparing", 0, "Preparando…");
    try extractTree(a, local, stage, job);
    const names = try dirNames(a, stage);
    if (names.items.len != 1 or !isHexId(names.items[0])) return error.UnsupportedLayout;
    const title = names.items[0];
    const src_dir = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ stage, title }, 0);
    if (!isDirectory(src_dir)) return error.UnsupportedLayout;
    const entries = try dirNames(a, src_dir);
    if (entries.items.len == 0) return error.UnsupportedLayout;
    const kind = media.fileKind(a, job.name) catch "update";
    const content_type = if (eql(u8, kind, "dlc")) "00000002" else "000B0000";
    const dest_rel = try std.fmt.allocPrint(a, "xbox360/0000000000000000/{s}/{s}", .{ title, content_type });
    const dest = try ensureNested(a, cfg.saves, dest_rel);
    const old = try dirNames(a, dest);
    for (old.items) |name| {
        if (!safeRelative(name)) return error.UnsafePath;
        const path = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dest, name }, 0);
        try removePath(a, path);
    }
    for (entries.items) |name| {
        if (!safeRelative(name)) return error.UnsafePath;
        const from = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ src_dir, name }, 0);
        const to = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dest, name }, 0);
        try replacePath(a, from, to);
    }
    const location = try std.fmt.allocPrint(a, "{s}/xbox360/0000000000000000/{s}/{s}", .{ cfg.saves_display, title, content_type });
    update(job, "ready", 1, location);
}

fn publish(a: A, job: Job, t: Torrent, game: Game, platform: []const u8) !void {
    const target = destinationFor(job.destination) orelse return error.InvalidDestination;
    if (target.flat) return publishFlat(a, job, t, game, target, platform);
    if (cfg.saves.len > 0 and eql(u8, platform, "psvita") and eqExt(game.name, ".zip"))
        return publishVitaGame(a, job, t, game, target);
    const parent = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ target.root, platform }, 0);
    _ = c.mkdir(parent.ptr, 0o755);
    if (!eql(u8, try real(a, parent), parent)) return error.UnsafePath;
    const stem = std.fs.path.stem(std.fs.path.basename(job.name));
    if (!safeRelative(stem)) return error.UnsafePath;
    const dest = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ parent, stem }, 0);
    const marker = try std.fmt.allocPrint(a, "{s}:{d}", .{ job.hash, job.idx });
    const proof = try std.fmt.allocPrintSentinel(a, "{s}/.retrorelay", .{dest}, 0);
    const location = try std.fmt.allocPrint(a, "{s}/{s}/{s}", .{ target.display, platform, stem });
    var st: c.struct_stat = undefined;
    if (c.lstat(dest.ptr, &st) == 0) {
        if (!eql(u8, try real(a, dest), dest)) return error.DestinationExists;
        const fd = c.open(proof.ptr, c.O_RDONLY | c.O_NOFOLLOW | c.O_NONBLOCK);
        if (fd < 0) return error.DestinationExists;
        defer _ = c.close(fd);
        var buf: [100]u8 = undefined;
        const n = c.read(fd, &buf, buf.len);
        if (n < 0 or !eql(u8, marker, buf[0..@intCast(n)])) return error.DestinationExists;
        update(job, "ready", 1, location);
        return;
    }

    const local = try localPath(a, t, game);
    const stage = try std.fmt.allocPrintSentinel(a, "{s}/.retrorelay-{s}-{d}", .{ parent, job.hash, job.idx }, 0);
    if (c.lstat(stage.ptr, &st) == 0) {
        if ((st.st_mode & c.S_IFMT) != c.S_IFDIR) return error.UnsafePath;
        clearStage(a, stage);
    }
    if (c.mkdir(stage.ptr, 0o755) != 0) return error.WriteFailed;
    defer clearStage(a, stage);
    update(job, "preparing", 0, "Preparando…");
    if (eqExt(game.name, ".zip") and (job.extract or !direct(game.name, platform))) {
        try extract(a, local, stage, platform, job);
    } else {
        const copy = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ stage, std.fs.path.basename(game.name) }, 0);
        // Keeping the original name and inode avoids duplicating large archives.
        if (!cfg.link or c.link(local.ptr, copy.ptr) != 0) try copyImage(local, copy);
    }
    const stage_proof = try std.fmt.allocPrintSentinel(a, "{s}/.retrorelay", .{stage}, 0);
    {
        const out = try outputFile(stage_proof);
        defer _ = c.close(out);
        try writeAll(out, marker);
    }
    try renameNoReplace(stage, dest);
    update(job, "ready", 1, location);
}

fn syncJob(a: A, job: Job, torrent: Torrent, all: []const Game, platform: []const u8) !?Game {
    for (all) |game| {
        if (game.index != job.idx) continue;
        if (!eql(u8, job.name, game.name) or !supported(game, platform)) return error.FileChanged;
        if (game.progress >= 1) return game;
        if (eql(u8, job.state, "queued")) {
            if (c.pthread_mutex_lock(&qbit_lock) != 0) return error.WorkerStart;
            defer _ = c.pthread_mutex_unlock(&qbit_lock);
            var current = torrent;
            const fresh = jsonParse([]Torrent, a, try qbit(a, "info", null)) catch return error.QbitUnavailable;
            for (fresh) |item| if (eql(u8, job.hash, item.hash)) {
                current = item;
                break;
            };
            const was_stopped = stopped(current);
            if (game.priority == 0) {
                const form = try std.fmt.allocPrint(a, "hash={s}&id={d}&priority=1", .{ job.hash, job.idx });
                _ = try qbit(a, "filePrio", form);
            }
            if (was_stopped) {
                const form = try std.fmt.allocPrint(a, "hashes={s}", .{job.hash});
                _ = try qbit(a, "start", form);
            }
        }
        var detail: []const u8 = "";
        if (game.priority == 0 and !eql(u8, job.state, "queued")) {
            detail = "Arquivo desmarcado no qBittorrent.";
        } else if (torrent.dlspeed > 0 or (torrent.eta > 0 and torrent.eta < 8640000)) {
            const speed = if (torrent.dlspeed > 0) try std.fmt.allocPrint(a, "{d} KB/s", .{torrent.dlspeed / 1024}) else "";
            const eta = if (torrent.eta > 0 and torrent.eta < 8640000) try std.fmt.allocPrint(a, "ETA {d} min", .{torrent.eta / 60}) else "";
            detail = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ speed, if (speed.len > 0 and eta.len > 0) " · " else "", eta });
        } else {
            detail = "Aguardando dados do qBittorrent.";
        }
        update(job, "downloading", game.progress, detail);
        return null;
    }
    return error.FileChanged;
}

fn explain(err: anyerror) []const u8 {
    return switch (err) {
        error.QbitUnavailable => "Sem conexão com o qBittorrent.",
        error.OtherIncompleteFiles => "O pack está pausado e tem outros arquivos incompletos marcados. Revise a seleção no qBittorrent antes de retomá-lo.",
        error.PathUnavailable => "O arquivo ainda não está disponível no caminho final do HDD.",
        error.DestinationExists, error.PublicationFailed => "Já existe um destino ou o HDD recusou a publicação. O jogo existente foi preservado.",
        error.InvalidZip, error.InvalidCue, error.MissingTrack, error.NoDiscImage => "O arquivo não contém uma imagem válida ou está faltando uma faixa do disco.",
        error.UnsafePath, error.DuplicateEntry => "O ZIP ou seu caminho contém entradas incompatíveis com a importação.",
        error.ArchiveLimit => "O arquivo excede o limite de tamanho ou tem entradas demais.",
        error.FileChanged => "O arquivo foi removido ou mudou no qBittorrent.",
        error.UnsupportedLayout => "O pacote não tem o formato esperado para o console.",
        error.WriteFailed => "Não consegui gravar na pasta final do console.",
        error.DeleteFailed => "Não consegui limpar a pasta final do console.",
        error.InvalidConfiguration => "A pasta de dados do console não está configurada.",
        error.TitleNotInstalled => "O jogo base deste título não está instalado; baixe o jogo e reprocesse o update.",
        else => "Falha ao preparar o jogo. Confira o acesso ao HDD e tente novamente.",
    };
}

fn baseRegionMatches(a: A, base: []const u8, langs: []const []const u8) bool {
    const base_regions = media.regionsOf(a, base) catch return true;
    if (base_regions.len == 0) return true;
    for (langs) |lang| {
        const region = media.languageRegion(lang) orelse continue;
        for (base_regions) |base_region| if (eql(u8, base_region, region)) return true;
    }
    return false;
}

fn languageAllowed(a: A, base: []const u8, candidate: []const u8) bool {
    const langs = media.languageTagsOf(a, candidate) catch return true;
    if (langs.len == 0) return true;
    return baseRegionMatches(a, base, langs);
}

fn languageSpecific(a: A, base: []const u8, candidate: []const u8) bool {
    const langs = media.languageTagsOf(a, candidate) catch return false;
    if (langs.len == 0) return false;
    return baseRegionMatches(a, base, langs);
}

fn regionExact(a: A, base: []const u8, candidate: []const u8) bool {
    const base_regions = media.regionsOf(a, base) catch return false;
    const candidate_regions = media.regionsOf(a, candidate) catch return false;
    if (base_regions.len == 0 or base_regions.len != candidate_regions.len) return false;
    for (base_regions) |base_region| {
        var found = false;
        for (candidate_regions) |candidate_region| if (eql(u8, base_region, candidate_region)) {
            found = true;
            break;
        };
        if (!found) return false;
    }
    return true;
}

fn updateScore(a: A, base: []const u8, candidate: []const u8) i32 {
    var score: i32 = 0;
    if (regionExact(a, base, candidate)) score += 2;
    if (languageSpecific(a, base, candidate)) score += 1;
    return score;
}

fn updateBetter(a: A, base: []const u8, candidate: Game, current: Game) bool {
    const candidate_score = updateScore(a, base, candidate.name);
    const current_score = updateScore(a, base, current.name);
    if (candidate_score != current_score) return candidate_score > current_score;
    const candidate_version = media.updateVersion(candidate.name) orelse 0;
    const current_version = media.updateVersion(current.name) orelse 0;
    return candidate_version > current_version;
}

fn importDownloaded(a: A, pack: Pack) !usize {
    if (!eql(u8, pack.role, "games") or pack.pending) return 0;
    const all = try files(a, pack.hash);
    const scoped = try packFiles(a, pack, all);
    var existing = std.StringHashMap(void).init(a);
    {
        const db = try openDb();
        defer _ = c.sqlite3_close(db);
        const q = try statement(db, "SELECT idx FROM jobs WHERE hash=?");
        defer _ = c.sqlite3_finalize(q);
        bind(q, 1, pack.hash);
        while (c.sqlite3_step(q) == c.SQLITE_ROW) {
            const key = try std.fmt.allocPrint(a, "{d}", .{c.sqlite3_column_int64(q, 0)});
            try existing.put(key, {});
        }
    }
    var specs: std.ArrayList(JobSpec) = .empty;
    var seen = std.StringHashMap(void).init(a);
    for (scoped) |game| {
        if (game.progress < 1) continue;
        const kind = media.fileKind(a, game.name) catch continue;
        if (!eql(u8, kind, "base")) continue;
        if (!eql(u8, pathRole(pack, game.name), "games")) continue;
        const platform = packPlatform(a, pack, game.name) catch "";
        if (media.platform(platform) == null or !supported(game, platform)) continue;
        const key = try std.fmt.allocPrint(a, "{d}", .{game.index});
        if (existing.contains(key)) continue;
        _ = try addSpec(a, &specs, &seen, pack.hash, game, platform, "batocera", false);
    }
    try putJobs(specs.items);
    return specs.items.len;
}

const CompanionPick = struct { hash: []const u8, game: Game, platform: []const u8 };
const CompanionInfo = struct { name: []const u8, kind: []const u8 };
const BaseReport = struct { name: []const u8, idx: u32, companions: []const CompanionInfo };

fn collectCompanions(
    a: A,
    base_pack: Pack,
    base: Game,
    base_platform: []const u8,
    scoped: []const Game,
    catalog: *std.StringHashMap([]const Game),
    packs: []const Pack,
    installed_title: []const u8,
    existing: *const std.StringHashMap(void),
) !std.ArrayList(CompanionPick) {
    const base_hash = base_pack.hash;
    var picks: std.ArrayList(CompanionPick) = .empty;
    var best_update: ?CompanionPick = null;
    for (scoped) |candidate| {
        if (eql(u8, candidate.name, base.name)) continue;
        if (installed_title.len > 0) {
            const candidate_title = bracketTitleId(candidate.name);
            if (candidate_title.len > 0 and !eql(u8, candidate_title, installed_title)) continue;
        }
        const kind = media.fileKind(a, candidate.name) catch continue;
        if (eql(u8, kind, "base")) continue;
        if (!(media.companionOf(a, base.name, candidate.name) catch false)) continue;
        if (!supported(candidate, base_platform)) continue;
        if (!eql(u8, pathRole(base_pack, candidate.name), "companions")) continue;
        const candidate_platform = packPlatform(a, base_pack, candidate.name) catch "";
        if (candidate_platform.len > 0 and !eql(u8, candidate_platform, base_platform)) continue;
        if (eql(u8, kind, "update")) {
            if (!languageAllowed(a, base.name, candidate.name)) continue;
            const pick = CompanionPick{ .hash = base_hash, .game = candidate, .platform = base_platform };
            if (best_update == null or updateBetter(a, base.name, candidate, best_update.?.game)) best_update = pick;
            continue;
        }
        const key = try std.fmt.allocPrint(a, "{s}:{d}", .{ base_hash, candidate.index });
        if (existing.contains(key)) continue;
        try picks.append(a, .{ .hash = base_hash, .game = candidate, .platform = base_platform });
    }
    for (packs) |other| {
        if (other.pending or eql(u8, other.hash, base_hash)) continue;
        const entries = catalog.get(other.hash) orelse blk: {
            const list = files(a, other.hash) catch continue;
            const list_scoped = companionFiles(a, other, list) catch list;
            try catalog.put(other.hash, list_scoped);
            break :blk list_scoped;
        };
        if (entries.len == 0) continue;
        for (entries) |candidate| {
            if (installed_title.len > 0) {
                const candidate_title = bracketTitleId(candidate.name);
                if (candidate_title.len > 0 and !eql(u8, candidate_title, installed_title)) continue;
            }
            const kind = media.fileKind(a, candidate.name) catch continue;
            if (eql(u8, kind, "base")) continue;
            if (!(media.companionOf(a, base.name, candidate.name) catch false)) continue;
            if (!supported(candidate, base_platform)) continue;
            const candidate_platform = packPlatform(a, other, candidate.name) catch "";
            if (candidate_platform.len > 0 and !eql(u8, candidate_platform, base_platform)) continue;
            if (eql(u8, kind, "update")) {
                if (!languageAllowed(a, base.name, candidate.name)) continue;
                const pick = CompanionPick{ .hash = other.hash, .game = candidate, .platform = base_platform };
                if (best_update == null or updateBetter(a, base.name, candidate, best_update.?.game)) best_update = pick;
                continue;
            }
            const key = try std.fmt.allocPrint(a, "{s}:{d}", .{ other.hash, candidate.index });
            if (existing.contains(key)) continue;
            try picks.append(a, .{ .hash = other.hash, .game = candidate, .platform = base_platform });
        }
    }
    if (best_update) |best| {
        const key = try std.fmt.allocPrint(a, "{s}:{d}", .{ best.hash, best.game.index });
        if (!existing.contains(key)) try picks.append(a, best);
    }
    return picks;
}

const ScanResult = struct { checked: usize, added: usize };

fn scanUpdates(a: A, pack: Pack) !ScanResult {
    const all = try files(a, pack.hash);
    const scoped = try packFiles(a, pack, all);
    var existing = std.StringHashMap(void).init(a);
    var installed = std.StringHashMap([]const u8).init(a);
    {
        const db = try openDb();
        defer _ = c.sqlite3_close(db);
        const q = try statement(db, "SELECT hash,idx FROM jobs WHERE destination='updates' AND state IN ('queued','downloading','preparing','ready')");
        defer _ = c.sqlite3_finalize(q);
        while (c.sqlite3_step(q) == c.SQLITE_ROW) {
            const key = try std.fmt.allocPrint(a, "{s}:{d}", .{ try col(a, q, 0), c.sqlite3_column_int64(q, 1) });
            try existing.put(key, {});
        }
        const t = try statement(db, "SELECT hash,idx,detail FROM jobs WHERE state='ready' AND platform='psvita'");
        defer _ = c.sqlite3_finalize(t);
        while (c.sqlite3_step(t) == c.SQLITE_ROW) {
            const detail = try col(a, t, 2);
            const title = std.fs.path.basename(detail);
            if (!isTitleId(title)) continue;
            const key = try std.fmt.allocPrint(a, "{s}:{d}", .{ try col(a, t, 0), c.sqlite3_column_int64(t, 1) });
            try installed.put(key, title);
        }
    }
    var catalog = std.StringHashMap([]const Game).init(a);
    const packs = try packsAt(a);
    var specs: std.ArrayList(JobSpec) = .empty;
    var seen = std.StringHashMap(void).init(a);
    var checked: usize = 0;
    for (scoped) |base| {
        const base_kind = media.fileKind(a, base.name) catch continue;
        if (!eql(u8, base_kind, "base") or base.progress < 1) continue;
        if (!eql(u8, pathRole(pack, base.name), "games")) continue;
        const base_platform = packPlatform(a, pack, base.name) catch "";
        if (media.platform(base_platform) == null) continue;
        checked += 1;
        var installed_title: []const u8 = "";
        if (eql(u8, base_platform, "psvita")) {
            const base_key = try std.fmt.allocPrint(a, "{s}:{d}", .{ pack.hash, base.index });
            installed_title = installed.get(base_key) orelse "";
            if (installed_title.len == 0) continue;
        }
        const picks = collectCompanions(a, pack, base, base_platform, scoped, &catalog, packs, installed_title, &existing) catch continue;
        for (picks.items) |pick| {
            const key = try std.fmt.allocPrint(a, "{s}:{d}", .{ pick.hash, pick.game.index });
            if (seen.contains(key)) continue;
            _ = try addSpec(a, &specs, &seen, pick.hash, pick.game, base_platform, "updates", false);
        }
    }
    try putJobs(specs.items);
    return .{ .checked = checked, .added = specs.items.len };
}

fn partitionOf(hash: []const u8, idx: u32, total: usize) usize {
    if (total <= 1) return 0;
    var value: u64 = 1469598103934665603;
    for (hash) |ch| {
        value ^= ch;
        value *%= 1099511628211;
    }
    value ^= idx;
    value *%= 1099511628211;
    return @intCast(value % @as(u64, total));
}

fn workOnce(a: A, worker_id: usize, workers: usize) !void {
    const pending = try jobs(a, true);
    const packs = try packsAt(a);
    var has_pending = false;
    for (packs) |pack| if (pack.pending) {
        has_pending = true;
        break;
    };
    if (pending.len == 0 and !has_pending) return;
    const torrents = try jsonParse([]Torrent, a, try qbit(a, "info", null));
    for (packs) |pack| if (pack.pending) {
        if (partitionOf(pack.hash, 0, workers) != worker_id) continue;
        for (torrents) |t| if (eql(u8, t.hash, pack.hash)) {
            stagePack(a, pack, t) catch {};
            break;
        };
    };
    var catalog = std.StringHashMap([]const Game).init(a);
    const PublishJob = struct { job: Job, torrent: Torrent, game: Game, platform: []const u8 };
    var publishes: std.ArrayList(PublishJob) = .empty;
    for (pending) |job| {
        if (partitionOf(job.hash, job.idx, workers) != worker_id) continue;
        const pack = (try packFor(a, job.hash)) orelse {
            update(job, "error", job.progress, "Pack removido da configuração.");
            continue;
        };
        var found: ?Torrent = null;
        for (torrents) |t| if (eql(u8, job.hash, t.hash)) {
            found = t;
            break;
        };
        const torrent = found orelse {
            update(job, "error", job.progress, "Pack removido do qBittorrent.");
            continue;
        };
        const entries = catalog.get(job.hash) orelse blk: {
            const list = files(a, job.hash) catch continue;
            try catalog.put(job.hash, list);
            break :blk list;
        };
        const platform = if (job.platform.len > 0) job.platform else (packPlatform(a, pack, job.name) catch "");
        const ready = syncJob(a, job, torrent, entries, platform) catch |err| switch (err) {
            error.QbitUnavailable => continue,
            else => {
                update(job, "error", job.progress, explain(err));
                continue;
            },
        };
        if (ready) |game| try publishes.append(a, .{ .job = job, .torrent = torrent, .game = game, .platform = platform });
    }
    for (publishes.items) |item| {
        publish(a, item.job, item.torrent, item.game, item.platform) catch |err| switch (err) {
            error.PathUnavailable => update(item.job, "downloading", item.job.progress, explain(err)),
            error.TitleNotInstalled => update(item.job, "queued", item.job.progress, "Aguardando o jogo base ser publicado."),
            else => update(item.job, "error", item.job.progress, explain(err)),
        };
    }
}

const WorkerCtx = struct { id: usize, total: usize };

fn worker(ctx: ?*anyopaque) callconv(.c) ?*anyopaque {
    const context: *const WorkerCtx = @ptrCast(@alignCast(ctx orelse return null));
    while (true) {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        workOnce(arena.allocator(), context.id, context.total) catch {};
        arena.deinit();
        _ = c.sleep(3);
    }
}

fn respond(conn: *c.struct_MHD_Connection, status: c_uint, kind: [*:0]const u8, data: []const u8) c.enum_MHD_Result {
    const res = c.MHD_create_response_from_buffer(data.len, @constCast(data.ptr), c.MHD_RESPMEM_MUST_COPY) orelse return c.MHD_NO;
    defer c.MHD_destroy_response(res);
    _ = c.MHD_add_response_header(res, "Content-Type", kind);
    _ = c.MHD_add_response_header(res, "Cache-Control", "no-store");
    _ = c.MHD_add_response_header(res, "X-Content-Type-Options", "nosniff");
    _ = c.MHD_add_response_header(res, "Content-Security-Policy", "default-src 'self'; frame-ancestors 'none'; base-uri 'none'");
    return c.MHD_queue_response(conn, status, res);
}

fn sendJson(a: A, conn: *c.struct_MHD_Connection, status: c_uint, value: anytype) c.enum_MHD_Result {
    const body = std.json.Stringify.valueAlloc(a, value, .{}) catch return c.MHD_NO;
    return respond(conn, status, "application/json; charset=utf-8", body);
}
fn fail(a: A, conn: *c.struct_MHD_Connection, status: c_uint, msg: []const u8) c.enum_MHD_Result {
    return sendJson(a, conn, status, .{ .message = msg });
}
fn parameter(conn: *c.struct_MHD_Connection, key: [*:0]const u8) []const u8 {
    const value = c.MHD_lookup_connection_value(conn, c.MHD_GET_ARGUMENT_KIND, key);
    return if (value == null) "" else std.mem.span(value);
}

const Upload = struct { bytes: std.ArrayList(u8) = .empty, rejected: bool = false };
fn completed(_: ?*anyopaque, _: ?*c.struct_MHD_Connection, ctx: [*c]?*anyopaque, _: c.enum_MHD_RequestTerminationCode) callconv(.c) void {
    if (ctx.*) |value| {
        const body: *Upload = @ptrCast(@alignCast(value));
        body.bytes.deinit(std.heap.page_allocator);
        std.heap.page_allocator.destroy(body);
        ctx.* = null;
    }
}
fn sameOrigin(conn: *c.struct_MHD_Connection) bool {
    const guard = c.MHD_lookup_connection_value(conn, c.MHD_HEADER_KIND, "X-RetroRelay");
    return guard != null and eql(u8, std.mem.span(guard), "1");
}

fn addSpec(a: A, specs: *std.ArrayList(JobSpec), seen: *std.StringHashMap(void), hash: []const u8, game: Game, platform: []const u8, destination: []const u8, unzip: bool) !bool {
    const key = try std.fmt.allocPrint(a, "{s}:{d}", .{ hash, game.index });
    if (seen.contains(key)) return false;
    try seen.put(key, {});
    try specs.append(a, .{ .hash = hash, .game = game, .platform = platform, .destination = destination, .extract = unzip });
    return true;
}

fn hasNewerUpdate(a: A, base: []const u8, candidate: Game, entries: []const Game) bool {
    const candidate_kind = media.fileKind(a, candidate.name) catch return false;
    if (!eql(u8, candidate_kind, "update")) return false;
    const version = media.updateVersion(candidate.name) orelse return false;
    for (entries) |other| {
        if (other.index == candidate.index) continue;
        if (!(media.companionOf(a, base, other.name) catch false)) continue;
        if (!eql(u8, media.fileKind(a, other.name) catch "", "update")) continue;
        if ((media.updateVersion(other.name) orelse 0) > version) return true;
    }
    return false;
}

fn handle(_: ?*anyopaque, connection: ?*c.struct_MHD_Connection, url: [*c]const u8, method: [*c]const u8, _: [*c]const u8, data: [*c]const u8, upload_size: [*c]usize, context: [*c]?*anyopaque) callconv(.c) c.enum_MHD_Result {
    const conn = connection orelse return c.MHD_NO;
    const path = std.mem.span(url);
    const verb = std.mem.span(method);
    const post = eql(u8, verb, "POST");
    if (context.* == null) {
        const body = std.heap.page_allocator.create(Upload) catch return c.MHD_NO;
        body.* = .{};
        context.* = body;
        return c.MHD_YES;
    }
    const upload: *Upload = @ptrCast(@alignCast(context.*.?));
    if (upload_size.* != 0) {
        const limit: usize = if (eql(u8, path, "/api/packs")) 32 * 1024 * 1024 else if (eql(u8, path, "/api/jobs") or eql(u8, path, "/api/packs/rename") or eql(u8, path, "/api/packs/remove") or eql(u8, path, "/api/packs/role") or eql(u8, path, "/api/packs/platform") or eql(u8, path, "/api/packs/path") or eql(u8, path, "/api/packs/contents") or eql(u8, path, "/api/games/remove") or eql(u8, path, "/api/packs/updates") or eql(u8, path, "/api/games/reprocess") or eql(u8, path, "/api/packs/reprocess") or eql(u8, path, "/api/packs/import") or eql(u8, path, "/api/destinations/rename") or eql(u8, path, "/api/jobs/retry")) 128 * 1024 else 0;
        if (!post or !sameOrigin(conn) or upload_size.* > limit or upload.bytes.items.len > limit - upload_size.*) {
            upload.rejected = true;
        } else if (!upload.rejected) {
            upload.bytes.appendSlice(std.heap.page_allocator, data[0..upload_size.*]) catch return c.MHD_NO;
        }
        upload_size.* = 0;
        return c.MHD_YES;
    }
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (post and !sameOrigin(conn)) return fail(a, conn, 403, "Origem da ação recusada.");
    if (upload.rejected) return fail(a, conn, 413, "Arquivo muito grande ou envio inválido.");

    if (eql(u8, verb, "GET")) {
        if (eql(u8, path, "/")) return respond(conn, 200, "text/html; charset=utf-8", @embedFile("static/index.html"));
        if (eql(u8, path, "/style.css")) return respond(conn, 200, "text/css; charset=utf-8", @embedFile("static/style.css"));
        if (eql(u8, path, "/app.js")) return respond(conn, 200, "text/javascript; charset=utf-8", @embedFile("static/app.js"));
        if (eql(u8, path, "/health")) return sendJson(a, conn, 200, .{ .ok = true });
        if (eql(u8, path, "/api/packs")) {
            const packs = packsAt(a) catch return fail(a, conn, 500, "Banco de packs indisponível.");
            for (packs) |*pack| pack.name = packLabel(pack.hash, pack.name);
            std.mem.sort(Pack, packs, {}, struct {
                fn lessThan(_: void, left: Pack, right: Pack) bool {
                    return std.ascii.lessThanIgnoreCase(left.name, right.name);
                }
            }.lessThan);
            return sendJson(a, conn, 200, packs);
        }
        if (eql(u8, path, "/api/options")) {
            return sendJson(a, conn, 200, .{ .platforms = media.platforms, .destinations = destinationsWithLabels(a) catch cfg.destinations });
        }
        if (eql(u8, path, "/api/qbit")) {
            const version = qbitProbe(a, "version") catch |err| {
                const message = switch (err) {
                    error.QbitUnauthorized => "A chave da API foi recusada pelo qBittorrent.",
                    error.QbitResponse => "O qBittorrent respondeu com um erro HTTP.",
                    else => "Não consegui falar com o qBittorrent.",
                };
                return sendJson(a, conn, 200, .{ .ok = false, .url = cfg.url, .downloads_root = cfg.remote, .@"error" = message });
            };
            const api = qbitProbe(a, "webapiVersion") catch "";
            return sendJson(a, conn, 200, .{ .ok = true, .url = cfg.url, .downloads_root = cfg.remote, .version = version, .api_version = api });
        }
        if (eql(u8, path, "/api/packs/folders")) {
            const hash = parameter(conn, "pack");
            const pack = (packFor(a, hash) catch return fail(a, conn, 500, "Banco de packs indisponível.")) orelse return fail(a, conn, 404, "Pack não configurado.");
            const entries = files(a, hash) catch return fail(a, conn, 502, "Não consegui listar o pack no qBittorrent.");
            var set = std.StringHashMap(void).init(a);
            for (entries) |game| {
                // Only folders holding files directly can be chosen; a folder
                // with nothing but subfolders would list no files.
                const dir = std.fs.path.dirname(game.name) orelse continue;
                set.put(dir, {}) catch return c.MHD_NO;
            }
            var list: std.ArrayList([]const u8) = .empty;
            var it = set.keyIterator();
            while (it.next()) |key| list.append(a, key.*) catch return c.MHD_NO;
            std.mem.sort([]const u8, list.items, {}, struct {
                fn lessThan(_: void, left: []const u8, right: []const u8) bool {
                    return std.mem.lessThan(u8, left, right);
                }
            }.lessThan);
            return sendJson(a, conn, 200, .{ .pack_name = packLabel(hash, pack.name), .path = pack.path, .contents = pack.contents, .folders = list.items });
        }
        if (eql(u8, path, "/api/jobs/summary")) {
            return sendJson(a, conn, 200, jobSummary(a) catch return fail(a, conn, 500, "Banco de tarefas indisponível."));
        }
        if (eql(u8, path, "/api/jobs")) {
            var offset: usize = 0;
            var limit: usize = 250;
            const offset_text = parameter(conn, "offset");
            const limit_text = parameter(conn, "limit");
            if (offset_text.len > 0) offset = std.fmt.parseInt(usize, offset_text, 10) catch 0;
            if (limit_text.len > 0) limit = std.fmt.parseInt(usize, limit_text, 10) catch 250;
            if (limit == 0 or limit > 500) limit = 250;
            if (offset > 1_000_000) offset = 0;
            const state = parameter(conn, "state");
            return sendJson(a, conn, 200, jobsPage(a, state, offset, limit) catch return fail(a, conn, 500, "Banco de tarefas indisponível."));
        }
    }
    if (post and eql(u8, path, "/api/packs/rename")) {
        const Rename = struct { hash: []const u8 = "", name: []const u8 = "" };
        const body = jsonParse(Rename, a, upload.bytes.items) catch return fail(a, conn, 400, "Pedido de renomeação inválido.");
        if (!media.validHash(body.hash)) return fail(a, conn, 400, "Pack inválido.");
        const pack = (packFor(a, body.hash) catch return fail(a, conn, 500, "Banco de packs indisponível.")) orelse return fail(a, conn, 404, "Pack não configurado.");
        const trimmed = std.mem.trim(u8, body.name, " \t\r\n");
        if (trimmed.len > 80) return fail(a, conn, 400, "Use até 80 caracteres.");
        if (trimmed.len > 0 and cleanName(trimmed) == null) return fail(a, conn, 400, "Nome inválido.");
        setPackName(body.hash, trimmed) catch return fail(a, conn, 500, "Não consegui salvar o nome.");
        return sendJson(a, conn, 200, .{ .ok = true, .name = packLabel(body.hash, pack.name) });
    }
    if (post and eql(u8, path, "/api/destinations/rename")) {
        const Rename = struct { id: []const u8 = "", label: []const u8 = "" };
        const body = jsonParse(Rename, a, upload.bytes.items) catch return fail(a, conn, 400, "Pedido de renomeação inválido.");
        const target = destinationFor(body.id) orelse return fail(a, conn, 404, "Destino não configurado.");
        const trimmed = std.mem.trim(u8, body.label, " \t\r\n");
        if (trimmed.len > 40) return fail(a, conn, 400, "Use até 40 caracteres.");
        if (trimmed.len > 0 and cleanName(trimmed) == null) return fail(a, conn, 400, "Nome inválido.");
        saveDestinationLabel(target.id, trimmed) catch return fail(a, conn, 500, "Não consegui salvar o nome do destino.");
        return sendJson(a, conn, 200, .{ .ok = true, .id = target.id, .label = if (trimmed.len > 0) trimmed else target.label });
    }
    if (post and eql(u8, path, "/api/packs/contents")) {
        const Request = struct { hash: []const u8 = "", contents: []const Content = &.{} };
        const body = jsonParse(Request, a, upload.bytes.items) catch return fail(a, conn, 400, "Pedido de conteúdo inválido.");
        if (!media.validHash(body.hash)) return fail(a, conn, 400, "Pack inválido.");
        for (cfg.packs) |configured_pack| if (eql(u8, configured_pack.hash, body.hash)) return fail(a, conn, 409, "Pack definido em RELAY_PACKS; o conteúdo vem da configuração.");
        var pack = (packFor(a, body.hash) catch return fail(a, conn, 500, "Banco de packs indisponível.")) orelse return fail(a, conn, 404, "Pack não configurado.");
        const entries = files(a, body.hash) catch return fail(a, conn, 502, "Não consegui listar o pack no qBittorrent.");
        const contents = normalizeContents(a, entries, body.contents) catch |err| switch (err) {
            error.InvalidContent => return fail(a, conn, 400, "Pasta ou console inválido, ou pasta repetida."),
            error.InvalidPlatform => return fail(a, conn, 400, "Console inválido."),
            error.PathNotFound => return fail(a, conn, 400, "Pasta não encontrada no torrent."),
            error.TooManyContents => return fail(a, conn, 400, "Use no máximo 50 pastas por pack."),
            else => return fail(a, conn, 500, "Não consegui validar as pastas do pack."),
        };
        pack.contents = contents;
        pack.path = contents[0].path;
        pack.platform = contents[0].platform;
        pack.role = derivedRole(pack, contents);
        savePack(pack) catch return fail(a, conn, 500, "Não consegui salvar o conteúdo do pack.");
        pack = refine(a, pack) catch pack;
        return sendJson(a, conn, 200, .{ .ok = true, .name = packLabel(body.hash, pack.name), .role = pack.role, .contents = pack.contents });
    }
    if (post and eql(u8, path, "/api/packs/path")) {
        const Request = struct { hash: []const u8 = "", path: []const u8 = "" };
        const body = jsonParse(Request, a, upload.bytes.items) catch return fail(a, conn, 400, "Pedido de conteúdo inválido.");
        if (!media.validHash(body.hash)) return fail(a, conn, 400, "Pack inválido.");
        for (cfg.packs) |configured_pack| if (eql(u8, configured_pack.hash, body.hash)) return fail(a, conn, 409, "Pack definido em RELAY_PACKS; o conteúdo vem da configuração.");
        var pack = (packFor(a, body.hash) catch return fail(a, conn, 500, "Banco de packs indisponível.")) orelse return fail(a, conn, 404, "Pack não configurado.");
        const entries = files(a, body.hash) catch return fail(a, conn, 502, "Não consegui listar o pack no qBittorrent.");
        const platform = if (pack.contents.len > 0) pack.contents[0].platform else "";
        const role = if (pack.contents.len > 0) pack.contents[0].role else "";
        const contents = normalizeContents(a, entries, &.{.{ .path = body.path, .platform = platform, .role = role }}) catch |err| switch (err) {
            error.PathNotFound => return fail(a, conn, 400, "Pasta não encontrada no torrent."),
            error.InvalidPlatform => return fail(a, conn, 400, "Console inválido."),
            else => return fail(a, conn, 400, "Pasta inválida."),
        };
        pack.contents = contents;
        pack.path = contents[0].path;
        pack.platform = contents[0].platform;
        pack.role = derivedRole(pack, contents);
        savePack(pack) catch return fail(a, conn, 500, "Não consegui salvar o conteúdo do pack.");
        pack = refine(a, pack) catch pack;
        return sendJson(a, conn, 200, .{ .ok = true, .path = body.path, .role = pack.role, .contents = pack.contents });
    }
    if (post and eql(u8, path, "/api/packs/platform")) {
        const Request = struct { hash: []const u8 = "", platform: []const u8 = "" };
        const body = jsonParse(Request, a, upload.bytes.items) catch return fail(a, conn, 400, "Pedido de console inválido.");
        if (!media.validHash(body.hash)) return fail(a, conn, 400, "Pack inválido.");
        if (body.platform.len > 0 and media.platform(body.platform) == null) return fail(a, conn, 400, "Console inválido.");
        for (cfg.packs) |configured_pack| if (eql(u8, configured_pack.hash, body.hash)) return fail(a, conn, 409, "Pack definido em RELAY_PACKS; o console vem da configuração.");
        var pack = (packFor(a, body.hash) catch return fail(a, conn, 500, "Banco de packs indisponível.")) orelse return fail(a, conn, 404, "Pack não configurado.");
        if (pack.contents.len == 0) {
            pack.contents = a.dupe(Content, &.{.{}}) catch return c.MHD_NO;
        } else {
            const updated = a.dupe(Content, pack.contents) catch return c.MHD_NO;
            updated[0].platform = body.platform;
            pack.contents = updated;
        }
        pack.platform = body.platform;
        savePack(pack) catch return fail(a, conn, 500, "Não consegui salvar o console do pack.");
        return sendJson(a, conn, 200, .{ .ok = true, .platform = body.platform, .contents = pack.contents });
    }
    if (post and eql(u8, path, "/api/packs/role")) {
        const Request = struct { hash: []const u8 = "", role: []const u8 = "" };
        const body = jsonParse(Request, a, upload.bytes.items) catch return fail(a, conn, 400, "Pedido de papel inválido.");
        if (!media.validHash(body.hash)) return fail(a, conn, 400, "Pack inválido.");
        if (!eql(u8, body.role, "games") and !eql(u8, body.role, "companions")) return fail(a, conn, 400, "Papel inválido.");
        for (cfg.packs) |configured_pack| if (eql(u8, configured_pack.hash, body.hash)) return fail(a, conn, 409, "Pack definido em RELAY_PACKS; o papel vem da configuração.");
        var pack = (packFor(a, body.hash) catch return fail(a, conn, 500, "Banco de packs indisponível.")) orelse return fail(a, conn, 404, "Pack não configurado.");
        const contents = a.dupe(Content, pack.contents) catch return c.MHD_NO;
        for (contents) |*content| content.role = body.role;
        pack.contents = contents;
        pack.role = body.role;
        savePack(pack) catch return fail(a, conn, 500, "Não consegui salvar o papel do pack.");
        return sendJson(a, conn, 200, .{ .ok = true, .role = body.role, .contents = pack.contents });
    }
    if (post and eql(u8, path, "/api/packs/import")) {
        const Request = struct { hash: []const u8 = "" };
        const body = jsonParse(Request, a, upload.bytes.items) catch return fail(a, conn, 400, "Pedido de importação inválido.");
        if (body.hash.len == 0) {
            const packs = packsAt(a) catch return fail(a, conn, 500, "Banco de packs indisponível.");
            var count: usize = 0;
            for (packs) |pack| count += importDownloaded(a, pack) catch continue;
            return sendJson(a, conn, 200, .{ .ok = true, .count = count });
        }
        if (!media.validHash(body.hash)) return fail(a, conn, 400, "Pack inválido.");
        const pack = (packFor(a, body.hash) catch return fail(a, conn, 500, "Banco de packs indisponível.")) orelse return fail(a, conn, 404, "Pack não configurado.");
        if (eql(u8, pack.role, "companions")) return fail(a, conn, 400, "Use um pack de jogos para importar baixados.");
        const count = importDownloaded(a, pack) catch return fail(a, conn, 502, "Não consegui listar o pack no qBittorrent.");
        return sendJson(a, conn, 200, .{ .ok = true, .count = count });
    }
    if (post and eql(u8, path, "/api/packs/updates")) {
        const Request = struct { hash: []const u8 = "" };
        const body = jsonParse(Request, a, upload.bytes.items) catch return fail(a, conn, 400, "Pedido de updates inválido.");
        if (destinationFor("updates") == null and cfg.saves.len == 0) return fail(a, conn, 400, "Configure UPDATES_DIR ou BATOCERA_SAVES_DIR para baixar updates/DLC.");
        if (body.hash.len == 0) {
            const packs = packsAt(a) catch return fail(a, conn, 500, "Banco de packs indisponível.");
            var checked: usize = 0;
            var added: usize = 0;
            for (packs) |pack| {
                if (!eql(u8, pack.role, "games") or pack.pending) continue;
                const result = scanUpdates(a, pack) catch continue;
                checked += result.checked;
                added += result.added;
            }
            return sendJson(a, conn, 200, .{ .ok = true, .checked = checked, .added = added });
        }
        if (!media.validHash(body.hash)) return fail(a, conn, 400, "Pack inválido.");
        const pack = (packFor(a, body.hash) catch return fail(a, conn, 500, "Banco de packs indisponível.")) orelse return fail(a, conn, 404, "Pack não configurado.");
        if (eql(u8, pack.role, "companions")) return fail(a, conn, 400, "Use um pack de jogos para procurar updates/DLC.");
        const result = scanUpdates(a, pack) catch return fail(a, conn, 502, "Não consegui ler os packs no qBittorrent.");
        return sendJson(a, conn, 200, .{ .ok = true, .checked = result.checked, .added = result.added });
    }
    if (post and eql(u8, path, "/api/games/remove")) {
        const Request = struct { hash: []const u8 = "", idx: u32 = 0, force: bool = false };
        const body = jsonParse(Request, a, upload.bytes.items) catch return fail(a, conn, 400, "Pedido de remoção inválido.");
        if (!media.validHash(body.hash)) return fail(a, conn, 400, "Pack inválido.");
        removeGame(a, body.hash, body.idx, body.force) catch |err| switch (err) {
            error.ActiveJob => return fail(a, conn, 409, "O jogo ainda está na fila de importação."),
            error.NotImported => return fail(a, conn, 404, "Jogo não importado."),
            else => return fail(a, conn, 500, "Não consegui remover o jogo."),
        };
        return sendJson(a, conn, 200, .{ .ok = true });
    }
    if (post and eql(u8, path, "/api/games/reprocess")) {
        const Request = struct { hash: []const u8 = "", idx: u32 = 0, extract: ?bool = null };
        const body = jsonParse(Request, a, upload.bytes.items) catch return fail(a, conn, 400, "Pedido de reprocessamento inválido.");
        if (!media.validHash(body.hash)) return fail(a, conn, 400, "Pack inválido.");
        const count = reprocessJobs(a, body.hash, body.idx, true, body.extract) catch |err| switch (err) {
            error.ActiveJob => return fail(a, conn, 409, "O jogo ainda está na fila de importação."),
            error.NotImported => return fail(a, conn, 404, "Jogo não importado."),
            else => return fail(a, conn, 500, "Não consegui reprocessar o jogo."),
        };
        return sendJson(a, conn, 200, .{ .ok = true, .count = count });
    }
    if (post and eql(u8, path, "/api/packs/reprocess")) {
        const Request = struct { hash: []const u8 = "", extract: ?bool = null };
        const body = jsonParse(Request, a, upload.bytes.items) catch return fail(a, conn, 400, "Pedido de reprocessamento inválido.");
        if (body.hash.len == 0) {
            const packs = packsAt(a) catch return fail(a, conn, 500, "Banco de packs indisponível.");
            var count: usize = 0;
            for (packs) |pack| {
                count += reprocessJobs(a, pack.hash, null, false, body.extract) catch |err| switch (err) {
                    error.Database => return fail(a, conn, 500, "Não consegui reprocessar os packs."),
                    else => 0,
                };
            }
            return sendJson(a, conn, 200, .{ .ok = true, .count = count });
        }
        if (!media.validHash(body.hash)) return fail(a, conn, 400, "Pack inválido.");
        _ = (packFor(a, body.hash) catch return fail(a, conn, 500, "Banco de packs indisponível.")) orelse return fail(a, conn, 404, "Pack não configurado.");
        const count = reprocessJobs(a, body.hash, null, false, body.extract) catch |err| switch (err) {
            error.ActiveJob => return fail(a, conn, 409, "Há importações ativas para este pack."),
            error.NotImported => return fail(a, conn, 404, "Nenhum jogo publicado neste pack."),
            else => return fail(a, conn, 500, "Não consegui reprocessar o pack."),
        };
        return sendJson(a, conn, 200, .{ .ok = true, .count = count });
    }
    if (post and eql(u8, path, "/api/packs/remove")) {
        const Request = struct { hash: []const u8 = "", mode: []const u8 = "list", delete_published: bool = false };
        const body = jsonParse(Request, a, upload.bytes.items) catch return fail(a, conn, 400, "Pedido de remoção inválido.");
        if (!media.validHash(body.hash)) return fail(a, conn, 400, "Pack inválido.");
        const delete_files = eql(u8, body.mode, "files");
        const torrent = delete_files or eql(u8, body.mode, "torrent");
        if (!torrent and !eql(u8, body.mode, "list")) return fail(a, conn, 400, "Modo de remoção inválido.");
        for (cfg.packs) |configured_pack| if (eql(u8, configured_pack.hash, body.hash)) return fail(a, conn, 409, "Pack definido em RELAY_PACKS; remova da configuração.");
        _ = (packFor(a, body.hash) catch return fail(a, conn, 500, "Banco de packs indisponível.")) orelse return fail(a, conn, 404, "Pack não configurado.");
        const active = jobs(a, true) catch return fail(a, conn, 500, "Banco de tarefas indisponível.");
        for (active) |job| if (eql(u8, job.hash, body.hash)) return fail(a, conn, 409, "Há importações ativas para este pack.");
        if (body.delete_published) removePublished(a, body.hash) catch return fail(a, conn, 500, "Não consegui apagar os jogos publicados no Batocera.");
        if (torrent) {
            const form = std.fmt.allocPrint(a, "hashes={s}&deleteFiles={s}", .{ body.hash, if (delete_files) "true" else "false" }) catch return fail(a, conn, 500, "Não consegui preparar a remoção.");
            _ = qbit(a, "delete", form) catch return fail(a, conn, 502, "Não consegui remover o torrent do qBittorrent.");
        }
        removePack(body.hash) catch return fail(a, conn, 500, "Não consegui remover o pack.");
        removeJobs(body.hash) catch {};
        setPackName(body.hash, "") catch {};
        return sendJson(a, conn, 200, .{ .ok = true });
    }
    if (post and eql(u8, path, "/api/packs")) {
        const kind = c.MHD_lookup_connection_value(conn, c.MHD_HEADER_KIND, "Content-Type");
        const binary = kind != null and eql(u8, std.mem.span(kind), "application/x-bittorrent");
        const pack = addTorrent(a, upload.bytes.items, binary) catch |err| return switch (err) {
            error.InvalidTorrentLink => fail(a, conn, 400, "Cole um magnet ou um link HTTPS direto de um domínio permitido. Para outras fontes, envie o arquivo .torrent."),
            error.InvalidTorrent => fail(a, conn, 400, "Arquivo .torrent inválido ou magnet sem hash BitTorrent v1."),
            error.InvalidSavePath => fail(a, conn, 409, "O pack existente usa uma pasta fora do volume montado."),
            else => fail(a, conn, 502, "Não consegui registrar o torrent no qBittorrent."),
        };
        return sendJson(a, conn, 202, pack);
    }
    if (eql(u8, verb, "GET") and eql(u8, path, "/api/files")) {
        const hash = parameter(conn, "pack");
        const pack = (packFor(a, hash) catch return fail(a, conn, 500, "Banco de packs indisponível.")) orelse return fail(a, conn, 404, "Pack não configurado.");
        if (pack.pending) {
            var name = pack.name;
            var total: usize = 0;
            var cleared: usize = 0;
            var state: []const u8 = "";
            const live = jsonParse([]Torrent, a, qbit(a, "info", null) catch "") catch &.{};
            for (live) |t| if (eql(u8, t.hash, hash)) {
                if (t.name.len > 0) name = t.name;
                state = t.state;
                if (files(a, hash)) |entries| {
                    const scoped = packFiles(a, pack, entries) catch entries;
                    total = scoped.len;
                    for (scoped) |game| if (game.priority == 0) {
                        cleared += 1;
                    };
                } else |_| {}
                break;
            };
            if (name.len > 0 and !eql(u8, name, pack.name)) {
                var updated = pack;
                updated.name = name;
                savePack(updated) catch {};
            }
            return sendJson(a, conn, 200, .{ .items = [_]Game{}, .total = @as(usize, 0), .next = @as(?usize, null), .pending = true, .pack_name = packLabel(hash, name), .progress = .{ .total = total, .cleared = cleared, .state = state }, .regions = [_][]const u8{} });
        }
        const term = parameter(conn, "q");
        const region = parameter(conn, "region");
        const offset = std.fmt.parseInt(usize, parameter(conn, "offset"), 10) catch 0;
        if (term.len > 200 or region.len > 32 or offset > 100_000) return fail(a, conn, 400, "Busca inválida.");
        const all = files(a, hash) catch return fail(a, conn, 502, "Não consegui listar o pack no qBittorrent.");
        const scoped = packFiles(a, pack, all) catch return c.MHD_NO;
        const identified = identifyPack(a, pack, all) catch return c.MHD_NO;
        rememberName(hash, identified.name);
        if (!eql(u8, identified.name, pack.name) or !contentsEqual(identified.contents, pack.contents)) savePack(identified) catch {};
        const needle = std.ascii.allocLowerString(a, term) catch return c.MHD_NO;
        const regions = collectRegions(a, scoped) catch return c.MHD_NO;
        const only_downloaded = eql(u8, parameter(conn, "status"), "downloaded");
        const only_active = eql(u8, parameter(conn, "status"), "active");
        const sync = eql(u8, parameter(conn, "sync"), "1");
        const active_jobs = jobs(a, true) catch return fail(a, conn, 500, "Banco de tarefas indisponível.");
        var active_map = std.AutoHashMap(u32, []const u8).init(a);
        var active_list: std.ArrayList(ActiveJob) = .empty;
        for (active_jobs) |job| if (eql(u8, job.hash, hash)) {
            active_map.put(job.idx, job.state) catch return c.MHD_NO;
            active_list.append(a, .{ .index = job.idx, .state = job.state }) catch return c.MHD_NO;
        };
        var imported = std.AutoHashMap(u32, void).init(a);
        {
            const db = openDb() catch return c.MHD_NO;
            defer _ = c.sqlite3_close(db);
            const q = statement(db, "SELECT idx FROM jobs WHERE hash=? AND state='ready'") catch return c.MHD_NO;
            defer _ = c.sqlite3_finalize(q);
            bind(q, 1, hash);
            while (c.sqlite3_step(q) == c.SQLITE_ROW) imported.put(@intCast(c.sqlite3_column_int64(q, 0)), {}) catch return c.MHD_NO;
        }
        var out: std.ArrayList(Game) = .empty;
        var downloaded: std.ArrayList(Game) = .empty;
        var downloaded_count: usize = 0;
        var total: usize = 0;
        for (scoped) |game| {
            var view = displayGame(a, game, identified) catch return c.MHD_NO;
            if (view.platform.len == 0) {
                if (!supported(game, "")) continue;
            } else if (!supported(game, view.platform)) continue;
            if (eql(u8, pack.role, "games") and !eql(u8, pathRole(identified, game.name), "games")) continue;
            if (eql(u8, pack.role, "games") and !eql(u8, media.fileKind(a, game.name) catch "", "base")) continue;
            const complete = game.priority > 0 and game.progress >= 1;
            if (complete) {
                downloaded_count += 1;
                if (sync) downloaded.append(a, view) catch return c.MHD_NO;
            }
            if (only_downloaded and !complete) continue;
            if (only_active and !active_map.contains(game.index)) continue;
            const leaf = std.fs.path.basename(game.name);
            const lower = std.ascii.allocLowerString(a, leaf) catch return c.MHD_NO;
            if (std.mem.indexOf(u8, lower, needle) == null) continue;
            if (!media.hasRegion(leaf, region)) continue;
            if (total >= offset and out.items.len < 35) {
                view.imported = imported.contains(game.index);
                out.append(a, view) catch return c.MHD_NO;
            }
            total += 1;
        }
        const live = jsonParse([]Torrent, a, qbit(a, "info", null) catch "") catch &.{};
        var save_path: []const u8 = "";
        for (live) |t| if (eql(u8, t.hash, hash)) {
            save_path = t.save_path;
            break;
        };
        return sendJson(a, conn, 200, .{ .items = out.items, .total = total, .next = if (offset + out.items.len < total) offset + out.items.len else null, .save_path = save_path, .pack_name = packLabel(hash, identified.name), .downloaded_count = downloaded_count, .downloaded = if (sync) downloaded.items else null, .active = active_list.items, .active_count = active_map.count(), .regions = regions, .pending = false });
    }
    if (post and eql(u8, path, "/api/jobs")) {
        const batch: Batch = if (upload.bytes.items.len > 0)
            jsonParse(Batch, a, upload.bytes.items) catch return fail(a, conn, 400, "Seleção inválida.")
        else
            .{ .pack = parameter(conn, "pack"), .destination = parameter(conn, "destination"), .extract = eql(u8, parameter(conn, "extract"), "1") or eql(u8, parameter(conn, "extract"), "true"), .items = &.{.{ .file = std.fmt.parseInt(u32, parameter(conn, "file"), 10) catch return fail(a, conn, 400, "Arquivo inválido."), .platform = parameter(conn, "platform") }} };
        if (batch.items.len == 0 or batch.items.len > 2000) return fail(a, conn, 400, "Selecione de 1 a 2.000 jogos por vez.");
        const pack = (packFor(a, batch.pack) catch return fail(a, conn, 500, "Banco de packs indisponível.")) orelse return fail(a, conn, 404, "Pack não configurado.");
        if (pack.pending) return fail(a, conn, 409, "Aguarde o qBittorrent preparar o pack.");
        const destination = destinationFor(if (batch.destination.len == 0) "batocera" else batch.destination) orelse return fail(a, conn, 400, "Destino inválido.");
        const all = files(a, batch.pack) catch return fail(a, conn, 502, "qBittorrent indisponível.");
        const scoped = packFiles(a, pack, all) catch return c.MHD_NO;
        var index = std.AutoHashMap(u32, Game).init(a);
        for (scoped) |game| index.put(game.index, game) catch return c.MHD_NO;
        const companion_pack = eql(u8, pack.role, "companions");
        const updates_target = destinationFor("updates");
        var specs: std.ArrayList(JobSpec) = .empty;
        var bases: std.ArrayList(JobSpec) = .empty;
        var seen = std.StringHashMap(void).init(a);
        for (batch.items) |item| {
            const game = index.get(item.file) orelse return fail(a, conn, 404, "Arquivo não encontrado no pack.");
            const detected = packPlatform(a, pack, game.name) catch return c.MHD_NO;
            const selected_platform = if (item.platform.len > 0) item.platform else detected;
            if (media.platform(selected_platform) == null) return fail(a, conn, 400, "Escolha o console para cada jogo.");
            if (!supported(game, selected_platform)) return fail(a, conn, 400, "Formato incompatível com o console.");
            const file_kind = media.fileKind(a, game.name) catch return c.MHD_NO;
            const is_companion = companion_pack or !eql(u8, file_kind, "base") or !eql(u8, pathRole(pack, game.name), "games");
            if (is_companion and updates_target == null and cfg.saves.len == 0) return fail(a, conn, 400, "Configure UPDATES_DIR ou BATOCERA_SAVES_DIR para importar updates/DLC.");
            const spec = JobSpec{ .hash = batch.pack, .game = game, .platform = selected_platform, .destination = if (is_companion) "updates" else destination.id, .extract = if (is_companion) false else batch.extract };
            _ = addSpec(a, &specs, &seen, spec.hash, spec.game, spec.platform, spec.destination, spec.extract) catch return c.MHD_NO;
            if (!is_companion) bases.append(a, spec) catch return c.MHD_NO;
        }
        var companions: usize = 0;
        var reports: std.ArrayList(BaseReport) = .empty;
        if (!companion_pack and (updates_target != null or cfg.saves.len > 0) and bases.items.len > 0) {
            var catalog = std.StringHashMap([]const Game).init(a);
            var existing = std.StringHashMap(void).init(a);
            {
                const db = openDb() catch return fail(a, conn, 500, "Banco de tarefas indisponível.");
                defer _ = c.sqlite3_close(db);
                const q = statement(db, "SELECT hash,idx FROM jobs WHERE state IN ('queued','downloading','preparing','ready')") catch return c.MHD_NO;
                defer _ = c.sqlite3_finalize(q);
                while (c.sqlite3_step(q) == c.SQLITE_ROW) {
                    const hash_text = c.sqlite3_column_text(q, 0)[0..@intCast(c.sqlite3_column_bytes(q, 0))];
                    const key = std.fmt.allocPrint(a, "{s}:{d}", .{ hash_text, c.sqlite3_column_int64(q, 1) }) catch return c.MHD_NO;
                    existing.put(key, {}) catch return c.MHD_NO;
                }
            }
            const packs = packsAt(a) catch return c.MHD_NO;
            for (bases.items) |base| {
                const picks = collectCompanions(a, pack, base.game, base.platform, scoped, &catalog, packs, "", &existing) catch continue;
                var infos: std.ArrayList(CompanionInfo) = .empty;
                for (picks.items) |pick| {
                    const key = std.fmt.allocPrint(a, "{s}:{d}", .{ pick.hash, pick.game.index }) catch return c.MHD_NO;
                    if (seen.contains(key)) continue;
                    const kind = media.fileKind(a, pick.game.name) catch "update";
                    if (addSpec(a, &specs, &seen, pick.hash, pick.game, pick.platform, "updates", false) catch false) {
                        companions += 1;
                        infos.append(a, .{ .name = pick.game.name, .kind = kind }) catch return c.MHD_NO;
                        existing.put(key, {}) catch return c.MHD_NO;
                    }
                }
                reports.append(a, .{ .name = base.game.name, .idx = base.game.index, .companions = infos.items }) catch return c.MHD_NO;
            }
        }
        putJobs(specs.items) catch return fail(a, conn, 500, "Não consegui registrar as tarefas.");
        return sendJson(a, conn, 202, .{ .ok = true, .count = batch.items.len, .companions = companions, .details = reports.items });
    }
    if (post and eql(u8, path, "/api/jobs/retry")) {
        const Retry = struct { hash: []const u8 = "", idx: i64 = -1, destination: []const u8 = "" };
        const body = jsonParse(Retry, a, upload.bytes.items) catch return fail(a, conn, 400, "Pedido de nova tentativa inválido.");
        if (!media.validHash(body.hash) or body.idx < 0) return fail(a, conn, 400, "Tarefa inválida.");
        const target = if (body.destination.len == 0) "batocera" else body.destination;
        const db = openDb() catch return fail(a, conn, 500, "Banco de tarefas indisponível.");
        defer _ = c.sqlite3_close(db);
        const s = statement(db, "UPDATE jobs SET state='queued',detail='' WHERE hash=? AND idx=? AND destination=? AND state='error'") catch return fail(a, conn, 500, "Banco de tarefas indisponível.");
        bind(s, 1, body.hash);
        _ = c.sqlite3_bind_int64(s, 2, body.idx);
        bind(s, 3, target);
        const stepped = c.sqlite3_step(s);
        _ = c.sqlite3_finalize(s);
        if (stepped != c.SQLITE_DONE) return fail(a, conn, 500, "Não consegui reagendar a tarefa.");
        if (c.sqlite3_changes(db) == 0) return fail(a, conn, 409, "A tarefa não está em erro.");
        return sendJson(a, conn, 202, .{ .ok = true });
    }
    return fail(a, conn, 404, "Página não encontrada.");
}

pub fn main() !void {
    const a = std.heap.page_allocator;
    const url = std.mem.trimEnd(u8, env("QBIT_URL", ""), "/");
    const key = env("QBIT_API_KEY", "");
    if ((!std.mem.startsWith(u8, url, "http://") and !std.mem.startsWith(u8, url, "https://")) or
        key.len == 0 or std.mem.indexOfAny(u8, key, "\r\n") != null)
    {
        _ = c.puts("Configure QBIT_URL e QBIT_API_KEY.");
        return error.InvalidConfiguration;
    }
    const packs = try jsonParse([]Pack, a, env("RELAY_PACKS", "[]"));
    for (packs, 0..) |pack, i| {
        if (!media.validHash(pack.hash) or media.platform(pack.platform) == null) return error.InvalidPack;
        for (packs[0..i]) |prior| if (eql(u8, prior.hash, pack.hash)) return error.InvalidPack;
    }
    const downloads = try real(a, try a.dupeSentinel(u8, env("DOWNLOADS_DIR", "./downloads"), 0));
    const roms = try real(a, try a.dupeSentinel(u8, env("BATOCERA_ROMS_DIR", "./roms"), 0));
    const remote = std.mem.trimEnd(u8, env("QBIT_DOWNLOADS_ROOT", "/downloads/torrents"), "/");
    if (remote.len < 2 or remote[0] != '/' or !safeRelative(remote[1..]) or std.mem.indexOfAny(u8, remote, "&=") != null or eql(u8, downloads, "/") or eql(u8, roms, "/"))
        return error.InvalidConfiguration;
    const roms_label = env("BATOCERA_ROMS_LABEL", roms);
    var targets: std.ArrayList(Destination) = .empty;
    try targets.append(a, .{ .id = "batocera", .label = "Batocera", .root = roms, .display = roms_label });
    for (try jsonParse([]Destination, a, env("RELAY_DESTINATIONS", "[]"))) |item| {
        const root = try real(a, try a.dupeSentinel(u8, item.root, 0));
        if (item.id.len == 0 or !safeRelative(item.id) or std.mem.indexOfScalar(u8, item.id, '/') != null or eql(u8, root, "/")) return error.InvalidConfiguration;
        for (targets.items) |target| if (eql(u8, target.id, item.id) or eql(u8, target.root, root) or nested(target.root, root) or nested(root, target.root)) return error.InvalidConfiguration;
        try targets.append(a, .{ .id = item.id, .label = item.label, .root = root, .display = if (item.display.len > 0) item.display else root });
    }
    var saves: []const u8 = "";
    var saves_display: []const u8 = "";
    const saves_env = env("BATOCERA_SAVES_DIR", "");
    if (saves_env.len > 0) {
        const saves_path = try a.dupeSentinel(u8, saves_env, 0);
        _ = c.mkdir(saves_path.ptr, 0o755);
        saves = try real(a, saves_path);
        if (eql(u8, saves, "/")) return error.InvalidConfiguration;
        saves_display = env("BATOCERA_SAVES_LABEL", saves);
    } else if (std.mem.endsWith(u8, roms, "/roms")) {
        const parent = roms[0 .. roms.len - 5];
        if (parent.len > 0) {
            const saves_path = try std.fmt.allocPrintSentinel(a, "{s}/saves", .{parent}, 0);
            _ = c.mkdir(saves_path.ptr, 0o755);
            saves = real(a, saves_path) catch "";
            if (saves.len > 0 and !eql(u8, saves, "/")) {
                saves_display = if (std.mem.endsWith(u8, roms_label, "/roms"))
                    try std.fmt.allocPrint(a, "{s}/saves", .{roms_label[0 .. roms_label.len - 5]})
                else
                    saves;
            } else {
                saves = "";
            }
        }
    }
    const updates_env = env("UPDATES_DIR", "");
    if (updates_env.len > 0) {
        const updates_path = try a.dupeSentinel(u8, updates_env, 0);
        _ = c.mkdir(updates_path.ptr, 0o755);
        const updates_root = try real(a, updates_path);
        if (eql(u8, updates_root, "/")) return error.InvalidConfiguration;
        for (targets.items) |target| if (eql(u8, target.id, "updates") or eql(u8, target.root, updates_root) or nested(target.root, updates_root) or nested(updates_root, target.root)) return error.InvalidConfiguration;
        try targets.append(a, .{ .id = "updates", .label = "Updates/DLC", .root = updates_root, .display = updates_root, .flat = true, .hidden = true });
    }
    const workers = std.fmt.parseInt(usize, env("RELAY_WORKERS", "1"), 10) catch return error.InvalidConfiguration;
    if (workers < 1 or workers > 4) return error.InvalidConfiguration;
    const max_extract_gb = std.fmt.parseInt(u64, env("RELAY_MAX_EXTRACT_GB", "160"), 10) catch return error.InvalidConfiguration;
    if (max_extract_gb == 0 or max_extract_gb > 4096) return error.InvalidConfiguration;
    const link_mode = env("RELAY_LINK_MODE", "hardlink");
    if (!std.ascii.eqlIgnoreCase(link_mode, "hardlink") and !std.ascii.eqlIgnoreCase(link_mode, "copy")) return error.InvalidConfiguration;
    cfg = .{ .packs = packs, .url = url, .key = key, .remote = remote, .downloads = downloads, .destinations = targets.items, .link_hosts = env("TORRENT_LINK_HOSTS", "minerva-archive.org,www.minerva-archive.org"), .db = try a.dupeSentinel(u8, env("RELAY_DB", "retrorelay.db"), 0), .names = undefined, .link = std.ascii.eqlIgnoreCase(link_mode, "hardlink"), .saves = saves, .saves_display = saves_display, .workers = workers, .max_extract = max_extract_gb * 1024 * 1024 * 1024 };
    cfg.names = try std.fmt.allocPrintSentinel(a, "{s}/pack-names.json", .{std.fs.path.dirname(cfg.db) orelse "."}, 0);
    const lockpath = try std.fmt.allocPrintSentinel(a, "{s}.lock", .{cfg.db}, 0);
    const lock = c.open(lockpath.ptr, c.O_CREAT | c.O_RDWR | c.O_NOFOLLOW, @as(c.mode_t, 0o600));
    if (lock < 0 or c.flock(lock, c.LOCK_EX | c.LOCK_NB) != 0) return error.AnotherInstance;
    defer _ = c.close(lock);
    {
        const db = try openDb();
        defer _ = c.sqlite3_close(db);
        try migrate(db);
    }
    if (c.pthread_mutex_init(&add_lock, null) != 0) return error.WorkerStart;
    if (c.pthread_mutex_init(&qbit_lock, null) != 0) return error.WorkerStart;
    if (c.pthread_mutex_init(&names_lock, null) != 0) return error.WorkerStart;
    pack_names = .init(std.heap.page_allocator);
    derived_names = .init(std.heap.page_allocator);
    loadNames();
    if (c.curl_global_init(c.CURL_GLOBAL_DEFAULT) != c.CURLE_OK) return error.CurlInit;
    const port = try std.fmt.parseInt(u16, env("PORT", "8686"), 10);
    if (port == 0) return error.InvalidConfiguration;
    var address = std.mem.zeroes(c.struct_sockaddr_in);
    address.sin_family = c.AF_INET;
    address.sin_port = c.htons(port);
    const bind_address = try a.dupeSentinel(u8, env("BIND_ADDRESS", "127.0.0.1"), 0);
    if (c.inet_pton(c.AF_INET, bind_address.ptr, &address.sin_addr) != 1) return error.InvalidBindAddress;
    const daemon = c.MHD_start_daemon(c.MHD_USE_INTERNAL_POLLING_THREAD | c.MHD_USE_THREAD_PER_CONNECTION, port, null, null, &handle, null, c.MHD_OPTION_SOCK_ADDR, &address, c.MHD_OPTION_CONNECTION_TIMEOUT, @as(c_uint, 45), c.MHD_OPTION_CONNECTION_LIMIT, @as(c_uint, 12), c.MHD_OPTION_NOTIFY_COMPLETED, &completed, @as(?*anyopaque, null), c.MHD_OPTION_END) orelse return error.ListenFailed;
    defer c.MHD_stop_daemon(daemon);
    var names_thread: c.pthread_t = undefined;
    if (c.pthread_create(&names_thread, null, &namesWorker, null) != 0) return error.WorkerStart;
    var contexts: [4]WorkerCtx = undefined;
    var threads: [4]c.pthread_t = undefined;
    var started: usize = 0;
    while (started < cfg.workers) : (started += 1) {
        contexts[started] = .{ .id = started, .total = cfg.workers };
        if (c.pthread_create(&threads[started], null, &worker, @ptrCast(&contexts[started])) != 0) return error.WorkerStart;
    }
    for (threads[0..cfg.workers]) |thread| _ = c.pthread_join(thread, null);
}
