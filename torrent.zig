const std = @import("std");
const eql = std.mem.eql;
pub const Platform = struct { id: []const u8, name: []const u8, aliases: []const []const u8, formats: []const []const u8, zip: bool = false };
pub const platforms = [_]Platform{
    .{ .id = "ps2", .name = "PlayStation 2", .aliases = &.{ "playstation 2", "ps2" }, .formats = &.{ ".chd", ".iso", ".cso", ".zso", ".bin" } },
    .{ .id = "psvita", .name = "PlayStation Vita", .aliases = &.{ "playstation vita", "ps vita", "psvita" }, .formats = &.{".psvita"}, .zip = true },
    .{ .id = "psp", .name = "PlayStation Portable", .aliases = &.{ "playstation portable", "psp" }, .formats = &.{ ".iso", ".cso", ".pbp" } },
    .{ .id = "psx", .name = "PlayStation", .aliases = &.{ "playstation", "psx", "ps1" }, .formats = &.{ ".chd", ".iso", ".pbp" } },
    .{ .id = "gba", .name = "Game Boy Advance", .aliases = &.{ "game boy advance", "gba" }, .formats = &.{".gba"}, .zip = true },
    .{ .id = "gbc", .name = "Game Boy Color", .aliases = &.{ "game boy color", "gbc" }, .formats = &.{ ".gbc", ".gb" }, .zip = true },
    .{ .id = "gb", .name = "Game Boy", .aliases = &.{ "game boy", "gb" }, .formats = &.{ ".gb", ".gbc" }, .zip = true },
    .{ .id = "snes", .name = "Super Nintendo", .aliases = &.{ "super nintendo", "super famicom", "snes" }, .formats = &.{ ".sfc", ".smc" }, .zip = true },
    .{ .id = "nes", .name = "Nintendo Entertainment System", .aliases = &.{ "nintendo entertainment system", "nes" }, .formats = &.{".nes"}, .zip = true },
    .{ .id = "mastersystem", .name = "Master System", .aliases = &.{ "master system", "mastersystem", "mark iii" }, .formats = &.{ ".sms", ".bin" }, .zip = true },
    .{ .id = "gamegear", .name = "Game Gear", .aliases = &.{ "game gear", "gamegear" }, .formats = &.{ ".gg", ".bin" }, .zip = true },
    .{ .id = "sega32x", .name = "32X", .aliases = &.{ "32x", "sega 32x", "mega drive 32x" }, .formats = &.{ ".32x", ".md", ".smd", ".bin" }, .zip = true },
    .{ .id = "megadrive", .name = "Mega Drive / Genesis", .aliases = &.{ "mega drive", "megadrive", "genesis" }, .formats = &.{ ".md", ".bin", ".gen", ".smd" }, .zip = true },
    .{ .id = "gamecube", .name = "GameCube", .aliases = &.{ "gamecube", "game cube" }, .formats = &.{ ".rvz", ".iso", ".gcm" } },
    .{ .id = "switch", .name = "Nintendo Switch", .aliases = &.{ "nintendo switch", "switch" }, .formats = &.{ ".nsp", ".xci" } },
    .{ .id = "xbox360", .name = "Xbox 360", .aliases = &.{ "xbox 360", "xbox360" }, .formats = &.{ ".iso", ".xex", ".xbox360" } },
    .{ .id = "xbox", .name = "Xbox", .aliases = &.{"xbox"}, .formats = &.{ ".iso", ".squashfs" } },
};

pub fn platform(id: []const u8) ?Platform {
    for (platforms) |p| if (eql(u8, p.id, id)) return p;
    return null;
}
fn hasWords(haystack: []const u8, needle: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, from, needle)) |at| {
        const end = at + needle.len;
        if ((at == 0 or !std.ascii.isAlphanumeric(haystack[at - 1])) and
            (end == haystack.len or !std.ascii.isAlphanumeric(haystack[end]))) return true;
        from = end;
    }
    return false;
}
pub fn detect(a: std.mem.Allocator, path: []const u8, pack: []const u8) ![]const u8 {
    for ([_][]const u8{ std.fs.path.dirname(path) orelse "", pack }) |input| {
        // A more specific nested directory is stronger evidence than its parent.
        var folders = std.mem.splitBackwardsScalar(u8, input, '/');
        while (folders.next()) |folder| {
            const lower = try std.ascii.allocLowerString(a, folder);
            for ([_][]const u8{ "playstation 3", "playstation 4", "playstation 5", "ps3", "ps4", "ps5" }) |other| {
                if (hasWords(lower, other)) return "";
            }
            for (platforms) |p| for (p.aliases) |alias| {
                if (hasWords(lower, alias)) return p.id;
            };
        }
    }
    const ext = std.fs.path.extension(path);
    var match: ?[]const u8 = null;
    for (platforms) |p| for (p.formats) |format| {
        if (std.ascii.eqlIgnoreCase(format, ext)) {
            if (match != null) return "";
            match = p.id;
        }
    };
    return match orelse "";
}
pub fn validHash(s: []const u8) bool {
    if (s.len != 40 and s.len != 64) return false;
    for (s) |ch| if (std.mem.indexOfScalar(u8, "0123456789abcdef", ch) == null) return false;
    return true;
}
pub fn magnetHash(a: std.mem.Allocator, magnet: []const u8) ![]const u8 {
    if (!std.mem.startsWith(u8, magnet, "magnet:?") or magnet.len > 16384) return error.InvalidTorrent;
    var params = std.mem.splitScalar(u8, magnet[8..], '&');
    while (params.next()) |p| {
        const prefix = "xt=urn:btih:";
        if (!std.ascii.startsWithIgnoreCase(p, prefix)) continue;
        const hash = try std.ascii.allocLowerString(a, p[prefix.len..]);
        if (hash.len == 40 and validHash(hash)) return hash;
        if (hash.len != 32) return error.InvalidTorrent;
        var decoded: [20]u8 = undefined;
        var bits: u16 = 0;
        var left: u4 = 0;
        var offset: usize = 0;
        for (hash) |ch| {
            const digit = std.mem.indexOfScalar(u8, "abcdefghijklmnopqrstuvwxyz234567", ch) orelse return error.InvalidTorrent;
            bits = (bits << 5) | @as(u16, @intCast(digit));
            left += 5;
            if (left >= 8) {
                left -= 8;
                decoded[offset] = @truncate(bits >> left);
                offset += 1;
            }
        }
        return a.dupe(u8, &std.fmt.bytesToHex(decoded, .lower));
    }
    return error.InvalidTorrent;
}

const Decoder = struct {
    data: []const u8,
    offset: usize = 0,
    fn next(self: *Decoder) !u8 {
        if (self.offset >= self.data.len) return error.InvalidTorrent;
        return self.data[self.offset];
    }
    fn string(self: *Decoder) ![]const u8 {
        const start = self.offset;
        while (std.ascii.isDigit(try self.next())) self.offset += 1;
        if (try self.next() != ':' or start == self.offset) return error.InvalidTorrent;
        const n = std.fmt.parseInt(usize, self.data[start..self.offset], 10) catch return error.InvalidTorrent;
        self.offset += 1;
        if (n > self.data.len - self.offset) return error.InvalidTorrent;
        defer self.offset += n;
        return self.data[self.offset..][0..n];
    }
    fn skip(self: *Decoder, depth: usize) error{InvalidTorrent}!void {
        if (depth > 64) return error.InvalidTorrent;
        switch (try self.next()) {
            '0'...'9' => _ = try self.string(),
            'i' => {
                self.offset += 1;
                if (try self.next() == '-') self.offset += 1;
                const start = self.offset;
                while (std.ascii.isDigit(try self.next())) self.offset += 1;
                if (start == self.offset or try self.next() != 'e') return error.InvalidTorrent;
                self.offset += 1;
            },
            'd', 'l' => |kind| {
                self.offset += 1;
                while (try self.next() != 'e') {
                    if (kind == 'd') _ = try self.string();
                    try self.skip(depth + 1);
                }
                self.offset += 1;
            },
            else => return error.InvalidTorrent,
        }
    }
};

pub fn torrentHash(a: std.mem.Allocator, data: []const u8) ![]const u8 {
    var d: Decoder = .{ .data = data };
    if (try d.next() != 'd') return error.InvalidTorrent;
    d.offset += 1;
    var info: ?[]const u8 = null;
    while (try d.next() != 'e') {
        const key = try d.string();
        const start = d.offset;
        try d.skip(0);
        if (eql(u8, key, "info")) {
            if (info != null or data[start] != 'd') return error.InvalidTorrent;
            info = data[start..d.offset];
        }
    }
    if (d.offset + 1 != data.len) return error.InvalidTorrent;
    const dict = info orelse return error.InvalidTorrent;
    var entries: Decoder = .{ .data = dict, .offset = 1 };
    var v1 = false;
    while (try entries.next() != 'e') {
        const key = try entries.string();
        if (eql(u8, key, "pieces")) v1 = true;
        try entries.skip(0);
    }
    if (!v1) return error.InvalidTorrent;
    var hash: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(dict, &hash, .{});
    return a.dupe(u8, &std.fmt.bytesToHex(hash, .lower));
}

test "Console detection prefers the most specific folder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("psvita", try detect(a, "Minerva_Myrient/No-Intro/Sony - PlayStation Vita (PSN) (Content)/Example (Europe).zip", "Minerva_Myrient"));
    try std.testing.expectEqualStrings("psvita", try detect(a, "PlayStation/PlayStation Vita/Example.zip", ""));
    try std.testing.expectEqualStrings("psp", try detect(a, "Sony - PlayStation Portable/Example.zip", "Minerva_Myrient"));
    try std.testing.expectEqualStrings("psp", try detect(a, "Minerva_Myrient/Redump/Sony - PlayStation Portable/Example.zip", ""));
    try std.testing.expectEqualStrings("psp", try detect(a, "PSP/Example.iso", ""));
    try std.testing.expectEqualStrings("gbc", try detect(a, "No-Intro/Nintendo - Game Boy Color/Example.zip", ""));
    try std.testing.expectEqualStrings("gb", try detect(a, "No-Intro/Nintendo - Game Boy/Example.zip", ""));
    try std.testing.expectEqualStrings("gba", try detect(a, "Nintendo - Game Boy Advance/Example.zip", ""));
    try std.testing.expectEqualStrings("xbox360", try detect(a, "Redump/Microsoft - Xbox 360/Example.zip", ""));
    try std.testing.expectEqualStrings("xbox", try detect(a, "Redump/Microsoft - Xbox/Example.zip", ""));
    try std.testing.expectEqualStrings("mastersystem", try detect(a, "No-Intro/Sega - Master System - Mark III/Example.zip", ""));
    try std.testing.expectEqualStrings("gamegear", try detect(a, "No-Intro/Sega - Game Gear/Example.zip", ""));
    try std.testing.expectEqualStrings("sega32x", try detect(a, "No-Intro/Sega - 32X/Example.zip", ""));
    try std.testing.expectEqualStrings("sega32x", try detect(a, "Mega Drive 32X/Example.zip", ""));
    try std.testing.expectEqualStrings("megadrive", try detect(a, "No-Intro/Sega - Mega Drive - Genesis/Example.zip", ""));
    try std.testing.expectEqualStrings("", try detect(a, "Sony - PlayStation 3/Example.zip", "Minerva_Myrient"));
    try std.testing.expectEqualStrings("psx", try detect(a, "Redump/Sony - PlayStation/Example.zip", ""));
    try std.testing.expectEqualStrings("ps2", try detect(a, "Redump/Sony - PlayStation 2/Example.zip", ""));
}
