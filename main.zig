const std = @import("std");
const c = @import("bindings.zig");
const A = std.mem.Allocator;
const eql = std.mem.eql;
const Pack = struct { hash: []const u8, platform: []const u8, name: []const u8 };
const Torrent = struct { hash: []const u8, save_path: []const u8, state: []const u8 };
const Game = struct { index: u32, name: []const u8, progress: f64, priority: u8, size: u64 };
const Job = struct { hash: []const u8, idx: u32, name: []const u8, state: []const u8, progress: f64, detail: []const u8 };
const Config = struct {
    packs: []const Pack,
    url: []const u8,
    key: []const u8,
    remote: []const u8,
    downloads: []const u8,
    roms: []const u8,
    db: [:0]const u8,
};
var cfg: Config = undefined;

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
    if (form) |fields| {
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

fn packFor(hash: []const u8) ?Pack {
    for (cfg.packs) |pack| if (eql(u8, pack.hash, hash)) return pack;
    return null;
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

fn direct(name: []const u8, platform: []const u8) bool {
    return eqExt(name, ".chd") or eqExt(name, ".iso") or
        (if (eql(u8, platform, "psx")) eqExt(name, ".pbp") else eqExt(name, ".cso") or eqExt(name, ".zso"));
}

fn supported(game: Game, pack: Pack) bool {
    return safeRelative(game.name) and (eqExt(game.name, ".zip") or direct(game.name, pack.platform));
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
fn jobs(a: A, active: bool) ![]Job {
    const db = try openDb();
    defer _ = c.sqlite3_close(db);
    const s = try statement(db, if (active)
        "SELECT * FROM jobs WHERE state IN ('queued','downloading','preparing') ORDER BY rowid"
    else
        "SELECT * FROM jobs ORDER BY rowid DESC LIMIT 250");
    defer _ = c.sqlite3_finalize(s);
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
        });
    }
    return out.items;
}
fn putJob(hash: []const u8, game: Game) !void {
    const db = try openDb();
    defer _ = c.sqlite3_close(db);
    const s = try statement(db, "INSERT INTO jobs VALUES(?,?,?,'queued',0,'') ON CONFLICT(hash,idx) DO UPDATE SET state='queued',detail='' WHERE jobs.state='error' AND jobs.name=excluded.name");
    defer _ = c.sqlite3_finalize(s);
    bind(s, 1, hash);
    _ = c.sqlite3_bind_int64(s, 2, game.index);
    bind(s, 3, game.name);
    if (c.sqlite3_step(s) != c.SQLITE_DONE) return error.Database;
}
fn update(job: Job, state: []const u8, progress: f64, detail: []const u8) void {
    const db = openDb() catch return;
    defer _ = c.sqlite3_close(db);
    const s = statement(db, "UPDATE jobs SET state=?,progress=?,detail=? WHERE hash=? AND idx=?") catch return;
    defer _ = c.sqlite3_finalize(s);
    bind(s, 1, state);
    _ = c.sqlite3_bind_double(s, 2, progress);
    bind(s, 3, detail);
    bind(s, 4, job.hash);
    _ = c.sqlite3_bind_int64(s, 5, job.idx);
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

fn extract(a: A, src: [:0]const u8, stage: [:0]const u8, platform: []const u8) !void {
    const archive = c.archive_read_new() orelse return error.InvalidZip;
    defer _ = c.archive_read_free(archive);
    if (c.archive_read_support_format_zip(archive) != c.ARCHIVE_OK or
        c.archive_read_open_filename(archive, src.ptr, 128 * 1024) != c.ARCHIVE_OK) return error.InvalidZip;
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
        const psx = eql(u8, platform, "psx");
        const cue = psx and eqExt(name, ".cue");
        const image = direct(name, platform) or (!psx and eqExt(name, ".bin"));
        if (!image and !cue and !(psx and eqExt(name, ".bin"))) continue;
        for (names.items) |prior| if (std.ascii.eqlIgnoreCase(prior, name)) return error.DuplicateEntry;
        try names.append(a, try a.dupe(u8, name));
        if (names.items.len > 256) return error.ArchiveLimit;
        launchable = launchable or image or cue;
        const dest = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ stage, name }, 0);
        const out = try outputFile(dest);
        defer _ = c.close(out);
        var buffer: [128 * 1024]u8 = undefined;
        while (true) {
            const amount = c.archive_read_data(archive, &buffer, buffer.len);
            if (amount < 0) return error.InvalidZip;
            if (amount == 0) break;
            total += @intCast(amount);
            if (total > 24 * 1024 * 1024 * 1024) return error.ArchiveLimit;
            try writeAll(out, buffer[0..@intCast(amount)]);
        }
    }
    if (!launchable) return error.NoDiscImage;
    for (names.items) |name| if (eqExt(name, ".cue")) try checkCue(a, stage, name);
}

fn publish(a: A, job: Job, t: Torrent, game: Game, pack: Pack) !void {
    const parent = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ cfg.roms, pack.platform }, 0);
    if (!eql(u8, try real(a, parent), parent)) return error.UnsafePath;
    const stem = std.fs.path.stem(std.fs.path.basename(job.name));
    if (!safeRelative(stem)) return error.UnsafePath;
    const dest = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ parent, stem }, 0);
    const marker = try std.fmt.allocPrint(a, "{s}:{d}", .{ job.hash, job.idx });
    const proof = try std.fmt.allocPrintSentinel(a, "{s}/.retrorelay", .{dest}, 0);
    const location = try std.fmt.allocPrint(a, "{s}/{s}", .{ pack.platform, stem });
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

    if (!eql(u8, t.save_path, cfg.remote) and !nested(cfg.remote, t.save_path)) return error.UnsafePath;
    const suffix = if (t.save_path.len == cfg.remote.len) "" else t.save_path[cfg.remote.len + 1 ..];
    if ((suffix.len > 0 and !safeRelative(suffix)) or !safeRelative(game.name)) return error.UnsafePath;
    const local = if (suffix.len == 0)
        try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ cfg.downloads, game.name }, 0)
    else
        try std.fmt.allocPrintSentinel(a, "{s}/{s}/{s}", .{ cfg.downloads, suffix, game.name }, 0);
    if (!nested(cfg.downloads, try real(a, local))) return error.UnsafePath;
    if (c.stat(local.ptr, &st) != 0 or (st.st_mode & c.S_IFMT) != c.S_IFREG or
        st.st_size < 0 or @as(u64, @intCast(st.st_size)) != game.size) return error.PathUnavailable;
    const stage = try std.fmt.allocPrintSentinel(a, "{s}/.retrorelay-{s}-{d}", .{ parent, job.hash, job.idx }, 0);
    if (c.lstat(stage.ptr, &st) == 0) {
        if ((st.st_mode & c.S_IFMT) != c.S_IFDIR) return error.UnsafePath;
        clearStage(a, stage);
    }
    if (c.mkdir(stage.ptr, 0o755) != 0) return error.WriteFailed;
    defer clearStage(a, stage);
    update(job, "preparing", 1, "");
    if (eqExt(game.name, ".zip")) {
        try extract(a, local, stage, pack.platform);
    } else {
        const copy = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ stage, std.fs.path.basename(game.name) }, 0);
        try copyImage(local, copy);
    }
    const stage_proof = try std.fmt.allocPrintSentinel(a, "{s}/.retrorelay", .{stage}, 0);
    {
        const out = try outputFile(stage_proof);
        defer _ = c.close(out);
        try writeAll(out, marker);
    }
    if (c.renameat2(c.AT_FDCWD, stage.ptr, c.AT_FDCWD, dest.ptr, c.RENAME_NOREPLACE) != 0)
        return error.PublicationFailed;
    update(job, "ready", 1, location);
}

fn process(a: A, job: Job, torrent: Torrent, all: []Game, pack: Pack) !void {
    for (all) |game| {
        if (game.index != job.idx) continue;
        if (!eql(u8, job.name, game.name) or !supported(game, pack)) return error.FileChanged;
        if (game.progress >= 1) return publish(a, job, torrent, game, pack);
        if (eql(u8, job.state, "queued")) {
            const stopped = std.mem.startsWith(u8, torrent.state, "stopped") or std.mem.startsWith(u8, torrent.state, "paused");
            if (stopped) {
                for (all) |other| if (other.index != job.idx and other.priority > 0 and other.progress < 1)
                    return error.OtherIncompleteFiles;
            }
            if (game.priority == 0) {
                const form = try std.fmt.allocPrint(a, "hash={s}&id={d}&priority=1", .{ job.hash, job.idx });
                _ = try qbit(a, "filePrio", form);
            }
            if (stopped) {
                const form = try std.fmt.allocPrint(a, "hashes={s}", .{job.hash});
                _ = try qbit(a, "start", form);
            }
        }
        const detail = if (game.priority == 0 and !eql(u8, job.state, "queued"))
            "Arquivo desmarcado no qBittorrent."
        else
            "";
        update(job, "downloading", game.progress, detail);
        return;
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
        error.UnsafePath, error.DuplicateEntry, error.ArchiveLimit => "O ZIP ou seu caminho contém entradas incompatíveis com a importação.",
        error.FileChanged => "O arquivo foi removido ou mudou no qBittorrent.",
        else => "Falha ao preparar o jogo. Confira o acesso ao HDD e tente novamente.",
    };
}

fn workOnce(a: A) !void {
    const pending = try jobs(a, true);
    if (pending.len == 0) return;
    const torrents = try jsonParse([]Torrent, a, try qbit(a, "info", null));
    var catalog = std.StringHashMap([]Game).init(a);
    for (pending) |job| {
        const pack = packFor(job.hash) orelse {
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
        process(a, job, torrent, entries, pack) catch |err| switch (err) {
            error.QbitUnavailable => {},
            error.PathUnavailable => update(job, "downloading", job.progress, explain(err)),
            else => update(job, "error", job.progress, explain(err)),
        };
    }
}

fn worker(_: ?*anyopaque) callconv(.c) ?*anyopaque {
    while (true) {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        workOnce(arena.allocator()) catch {};
        arena.deinit();
        _ = c.sleep(5);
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

fn handle(_: ?*anyopaque, connection: ?*c.struct_MHD_Connection, url: [*c]const u8, method: [*c]const u8, _: [*c]const u8, _: [*c]const u8, upload_size: [*c]usize, context: [*c]?*anyopaque) callconv(.c) c.enum_MHD_Result {
    const conn = connection orelse return c.MHD_NO;
    // MHD calls once at header arrival, then again after any body is consumed.
    const Token = struct {
        var received: u8 = 0;
    };
    if (context.* == null) {
        context.* = &Token.received;
        return c.MHD_YES;
    }
    if (upload_size.* != 0) return c.MHD_NO;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = std.mem.span(url);
    const verb = std.mem.span(method);
    if (eql(u8, verb, "GET")) {
        if (eql(u8, path, "/")) return respond(conn, 200, "text/html; charset=utf-8", @embedFile("static/index.html"));
        if (eql(u8, path, "/style.css")) return respond(conn, 200, "text/css; charset=utf-8", @embedFile("static/style.css"));
        if (eql(u8, path, "/app.js")) return respond(conn, 200, "text/javascript; charset=utf-8", @embedFile("static/app.js"));
        if (eql(u8, path, "/health")) return sendJson(a, conn, 200, .{ .ok = true });
        if (eql(u8, path, "/api/packs")) return sendJson(a, conn, 200, cfg.packs);
        if (eql(u8, path, "/api/jobs")) {
            const rows = jobs(a, false) catch return fail(a, conn, 500, "Banco de tarefas indisponível.");
            return sendJson(a, conn, 200, rows);
        }
    }
    if (eql(u8, verb, "GET") and eql(u8, path, "/api/files")) {
        const hash = parameter(conn, "pack");
        const pack = packFor(hash) orelse return fail(a, conn, 404, "Pack não configurado.");
        const term = parameter(conn, "q");
        const offset = std.fmt.parseInt(usize, parameter(conn, "offset"), 10) catch 0;
        if (term.len > 200 or offset > 100_000) return fail(a, conn, 400, "Busca inválida.");
        const all = files(a, hash) catch return fail(a, conn, 502, "Não consegui listar o pack no qBittorrent.");
        const needle = std.ascii.allocLowerString(a, term) catch return c.MHD_NO;
        var out: std.ArrayList(Game) = .empty;
        var total: usize = 0;
        for (all) |game| {
            if (!supported(game, pack)) continue;
            const leaf = std.fs.path.basename(game.name);
            const lower = std.ascii.allocLowerString(a, leaf) catch return c.MHD_NO;
            if (std.mem.indexOf(u8, lower, needle) == null) continue;
            if (total >= offset and out.items.len < 35) {
                var displayed = game;
                displayed.name = leaf;
                out.append(a, displayed) catch return c.MHD_NO;
            }
            total += 1;
        }
        return sendJson(a, conn, 200, .{ .items = out.items, .total = total, .next = if (offset + out.items.len < total) offset + out.items.len else null });
    }
    if (eql(u8, verb, "POST") and eql(u8, path, "/api/jobs")) {
        // A different origin cannot send this header without a successful CORS preflight.
        const guard = c.MHD_lookup_connection_value(conn, c.MHD_HEADER_KIND, "X-RetroRelay");
        if (guard == null or !eql(u8, std.mem.span(guard), "1")) return fail(a, conn, 403, "Origem da ação recusada.");
        const hash = parameter(conn, "pack");
        const pack = packFor(hash) orelse return fail(a, conn, 404, "Pack não configurado.");
        const id = std.fmt.parseInt(u32, parameter(conn, "file"), 10) catch return fail(a, conn, 400, "Arquivo inválido.");
        const all = files(a, hash) catch return fail(a, conn, 502, "qBittorrent indisponível.");
        for (all) |game| if (game.index == id and supported(game, pack)) {
            putJob(hash, game) catch return fail(a, conn, 500, "Não consegui registrar a tarefa.");
            return sendJson(a, conn, 202, .{ .ok = true });
        };
        return fail(a, conn, 404, "Arquivo não encontrado no pack.");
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
        if ((pack.hash.len != 40 and pack.hash.len != 64) or
            (!eql(u8, pack.platform, "psx") and !eql(u8, pack.platform, "ps2"))) return error.InvalidPack;
        for (pack.hash) |ch| if (std.mem.indexOfScalar(u8, "0123456789abcdef", ch) == null) return error.InvalidPack;
        for (packs[0..i]) |prior| if (eql(u8, prior.hash, pack.hash)) return error.InvalidPack;
    }
    const downloads = try real(a, try a.dupeSentinel(u8, env("DOWNLOADS_DIR", "./downloads"), 0));
    const roms = try real(a, try a.dupeSentinel(u8, env("BATOCERA_ROMS_DIR", "./roms"), 0));
    const remote = std.mem.trimEnd(u8, env("QBIT_DOWNLOADS_ROOT", "/downloads/torrents"), "/");
    if (remote.len < 2 or remote[0] != '/' or !safeRelative(remote[1..]) or eql(u8, downloads, "/") or eql(u8, roms, "/"))
        return error.InvalidConfiguration;
    cfg = .{ .packs = packs, .url = url, .key = key, .remote = remote, .downloads = downloads, .roms = roms, .db = try a.dupeSentinel(u8, env("RELAY_DB", "retrorelay.db"), 0) };
    const lockpath = try std.fmt.allocPrintSentinel(a, "{s}.lock", .{cfg.db}, 0);
    const lock = c.open(lockpath.ptr, c.O_CREAT | c.O_RDWR | c.O_NOFOLLOW, @as(c.mode_t, 0o600));
    if (lock < 0 or c.flock(lock, c.LOCK_EX | c.LOCK_NB) != 0) return error.AnotherInstance;
    defer _ = c.close(lock);
    {
        const db = try openDb();
        defer _ = c.sqlite3_close(db);
        if (c.sqlite3_exec(db, "CREATE TABLE IF NOT EXISTS jobs(hash TEXT NOT NULL,idx INTEGER NOT NULL,name TEXT NOT NULL,state TEXT NOT NULL,progress REAL NOT NULL,detail TEXT NOT NULL,UNIQUE(hash,idx))", null, null, null) != c.SQLITE_OK)
            return error.Database;
    }
    if (c.curl_global_init(c.CURL_GLOBAL_DEFAULT) != c.CURLE_OK) return error.CurlInit;
    const port = try std.fmt.parseInt(u16, env("PORT", "8686"), 10);
    if (port == 0) return error.InvalidConfiguration;
    var address = std.mem.zeroes(c.struct_sockaddr_in);
    address.sin_family = c.AF_INET;
    address.sin_port = c.htons(port);
    const bind_address = try a.dupeSentinel(u8, env("BIND_ADDRESS", "127.0.0.1"), 0);
    if (c.inet_pton(c.AF_INET, bind_address.ptr, &address.sin_addr) != 1) return error.InvalidBindAddress;
    const daemon = c.MHD_start_daemon(c.MHD_USE_INTERNAL_POLLING_THREAD | c.MHD_USE_THREAD_PER_CONNECTION, port, null, null, &handle, null, c.MHD_OPTION_SOCK_ADDR, &address, c.MHD_OPTION_CONNECTION_TIMEOUT, @as(c_uint, 45), c.MHD_OPTION_CONNECTION_LIMIT, @as(c_uint, 32), c.MHD_OPTION_END) orelse return error.ListenFailed;
    defer c.MHD_stop_daemon(daemon);
    var thread: c.pthread_t = undefined;
    if (c.pthread_create(&thread, null, &worker, null) != 0) return error.WorkerStart;
    _ = c.pthread_join(thread, null);
}
