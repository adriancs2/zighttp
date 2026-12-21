//! IMF-fixdate formatting for `Date`, `Last-Modified` and `Expires` headers (RFC 9110 section 5.6.7).

const std = @import("std");

const weekdays = [7][]const u8{ "Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed" };
const months = [12][]const u8{
    "Jan", "Feb", "Mar", "Apr", "May", "Jun",
    "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
};

/// Formats a Unix timestamp (seconds since 1970-01-01T00:00:00Z) as `Sun, 06 Nov 1994 08:49:37 GMT`
/// into a caller-provided 29-byte stack buffer.
pub fn formatHttpDate(epoch_secs: i64, buf: *[29]u8) []const u8 {
    const secs: u64 = if (epoch_secs < 0) 0 else @intCast(epoch_secs);
    const days: i64 = @intCast(secs / 86_400);
    const rem: u64 = secs % 86_400;
    const civil = civilFromDays(days);
    const wd_idx: usize = @intCast(@mod(days, 7));
    const hour: u64 = rem / 3600;
    const minute: u64 = (rem % 3600) / 60;
    const second: u64 = rem % 60;

    return std.fmt.bufPrint(buf, "{s}, {d:0>2} {s} {d:0>4} {d:0>2}:{d:0>2}:{d:0>2} GMT", .{
        weekdays[wd_idx],
        civil.day,
        months[civil.month - 1],
        @as(u64, @intCast(civil.year)),
        hour,
        minute,
        second,
    }) catch unreachable;
}

pub fn formatHttpDateAlloc(allocator: std.mem.Allocator, epoch_secs: i64) ![]u8 {
    var buf: [29]u8 = undefined;
    return allocator.dupe(u8, formatHttpDate(epoch_secs, &buf));
}

const CivilDate = struct {
    year: i64,
    month: u32,
    day: u32,
};

/// Days since 1970-01-01 -> (year, month, day). Howard Hinnant's algorithm.
fn civilFromDays(z_in: i64) CivilDate {
    const z = z_in + 719_468;
    const era: i64 = @divTrunc(if (z >= 0) z else z - 146_096, 146_097);
    const doe: u64 = @intCast(z - era * 146_097);
    const yoe: u64 = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    const y: i64 = @as(i64, @intCast(yoe)) + era * 400;
    const doy: u64 = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp: u64 = (5 * doy + 2) / 153;
    const d: u32 = @intCast(doy - (153 * mp + 2) / 5 + 1);
    const m: u32 = @intCast(if (mp < 10) mp + 3 else mp - 9);
    return .{
        .year = if (m <= 2) y + 1 else y,
        .month = m,
        .day = d,
    };
}
