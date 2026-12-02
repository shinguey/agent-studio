//! Transparent Office (.docx, .xlsx, .pptx) and PDF text extraction plus
//! local BM25 search over workspace `documents/` folders (Phase 9).
//!
//! Zero external dependencies for Office XML (pure-Zig ZIP + std.compress.flate)
//! and basic PDF text streams, with optional `pdftotext` fallback on disk.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Kind = enum { docx, xlsx, pptx, pdf };

/// Maximum uncompressed size of a single ZIP member or PDF stream we will inflate.
const max_member_bytes: usize = 8 * 1024 * 1024;
/// Maximum extracted text returned for one document.
const max_extracted_bytes: usize = 512 * 1024;

pub fn kindOf(path: []const u8, data: []const u8) ?Kind {
    if (hasExt(path, ".pdf") or std.mem.startsWith(u8, data, "%PDF-")) return .pdf;
    const is_zip = data.len >= 4 and data[0] == 'P' and data[1] == 'K' and (data[2] == 3 or data[2] == 5);
    if (!is_zip) return null;
    if (hasExt(path, ".docx")) return .docx;
    if (hasExt(path, ".xlsx")) return .xlsx;
    if (hasExt(path, ".pptx")) return .pptx;
    return null;
}

pub fn isDocumentPath(path: []const u8) bool {
    return hasExt(path, ".docx") or hasExt(path, ".xlsx") or hasExt(path, ".pptx") or hasExt(path, ".pdf");
}

fn hasExt(path: []const u8, ext: []const u8) bool {
    if (path.len < ext.len) return false;
    return std.ascii.eqlIgnoreCase(path[path.len - ext.len ..], ext);
}

/// Extracts readable text / Markdown from `.docx`, `.xlsx`, `.pptx`, or `.pdf`.
/// Returns `null` if `path`/`data` is not a supported document format.
pub fn extract(a: Allocator, io: ?Io, disk_path: ?[]const u8, path: []const u8, data: []const u8) !?[]const u8 {
    const kind = kindOf(path, data) orelse return null;
    return switch (kind) {
        .docx => try extractDocx(a, data),
        .xlsx => try extractXlsx(a, data),
        .pptx => try extractPptx(a, data),
        .pdf => blk: {
            const pure = try extractPdfPure(a, data);
            if (pure.len >= 24 or io == null or disk_path == null) break :blk pure;
            if (try extractPdfExternal(a, io.?, disk_path.?)) |ext_txt| {
                if (ext_txt.len > pure.len) break :blk ext_txt;
            }
            break :blk pure;
        },
    };
}

// ---------------------------------------------------------------------------
//  Pure-Zig in-memory ZIP reader (stored + raw deflate)
// ---------------------------------------------------------------------------

const ZipEntry = struct {
    name: []const u8,
    method: u16,
    comp_size: usize,
    uncomp_size: usize,
    data_offset: usize,
};

fn readU16Le(buf: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, buf[off..][0..2], .little);
}

fn readU32Le(buf: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, buf[off..][0..4], .little);
}

fn listZipEntries(a: Allocator, data: []const u8) ![]ZipEntry {
    var list: std.ArrayList(ZipEntry) = .empty;
    // Locate End of Central Directory (0x06054b50) scanning backward up to 64 KB + 22
    var eocd: ?usize = null;
    if (data.len >= 22) {
        const min_pos = if (data.len > 65557) data.len - 65557 else 0;
        var pos = data.len - 22;
        while (true) {
            if (readU32Le(data, pos) == 0x06054b50) {
                eocd = pos;
                break;
            }
            if (pos == min_pos) break;
            pos -= 1;
        }
    }

    if (eocd) |ep| {
        const cd_size: usize = readU32Le(data, ep + 12);
        const cd_off: usize = readU32Le(data, ep + 16);
        if (cd_off <= data.len and cd_off + cd_size <= data.len) {
            var p = cd_off;
            const end = cd_off + cd_size;
            while (p + 46 <= end) {
                if (readU32Le(data, p) != 0x02014b50) break;
                const method = readU16Le(data, p + 10);
                const comp_size: usize = readU32Le(data, p + 20);
                const uncomp_size: usize = readU32Le(data, p + 24);
                const name_len: usize = readU16Le(data, p + 28);
                const extra_len: usize = readU16Le(data, p + 30);
                const comment_len: usize = readU16Le(data, p + 32);
                const local_off: usize = readU32Le(data, p + 42);
                if (p + 46 + name_len > end) break;
                const name = data[p + 46 .. p + 46 + name_len];
                p += 46 + name_len + extra_len + comment_len;

                if (local_off + 30 <= data.len and readU32Le(data, local_off) == 0x04034b50) {
                    const l_name: usize = readU16Le(data, local_off + 26);
                    const l_extra: usize = readU16Le(data, local_off + 28);
                    const data_off = local_off + 30 + l_name + l_extra;
                    if (data_off <= data.len and data_off + comp_size <= data.len) {
                        try list.append(a, .{
                            .name = name,
                            .method = method,
                            .comp_size = comp_size,
                            .uncomp_size = uncomp_size,
                            .data_offset = data_off,
                        });
                    }
                }
            }
            if (list.items.len > 0) return list.items;
        }
    }

    // Fallback: sequential local file headers
    var p: usize = 0;
    while (p + 30 <= data.len) {
        if (readU32Le(data, p) != 0x04034b50) break;
        const method = readU16Le(data, p + 8);
        const comp_size: usize = readU32Le(data, p + 18);
        const uncomp_size: usize = readU32Le(data, p + 22);
        const name_len: usize = readU16Le(data, p + 26);
        const extra_len: usize = readU16Le(data, p + 28);
        if (p + 30 + name_len + extra_len > data.len) break;
        const name = data[p + 30 .. p + 30 + name_len];
        const data_off = p + 30 + name_len + extra_len;
        if (data_off + comp_size > data.len) break;
        try list.append(a, .{
            .name = name,
            .method = method,
            .comp_size = comp_size,
            .uncomp_size = uncomp_size,
            .data_offset = data_off,
        });
        p = data_off + comp_size;
    }
    return list.items;
}

fn inflateBytes(a: Allocator, compressed: []const u8, container: std.compress.flate.Container) ![]const u8 {
    var in_reader = std.Io.Reader.fixed(compressed);
    const win_buf = try a.alloc(u8, std.compress.flate.max_window_len);
    var dec = std.compress.flate.Decompress.init(&in_reader, container, win_buf);
    return dec.reader.allocRemaining(a, .limited(max_member_bytes)) catch |err| switch (err) {
        error.StreamTooLong => return error.StreamTooLong,
        else => return error.InvalidCompressedData,
    };
}

fn readZipEntry(a: Allocator, data: []const u8, e: ZipEntry) ![]const u8 {
    if (e.uncomp_size > max_member_bytes) return error.StreamTooLong;
    const raw = data[e.data_offset .. e.data_offset + e.comp_size];
    return switch (e.method) {
        0 => raw,
        8 => try inflateBytes(a, raw, .raw),
        else => error.UnsupportedCompressionMethod,
    };
}

fn findZipEntry(entries: []const ZipEntry, name: []const u8) ?ZipEntry {
    for (entries) |e| {
        if (std.ascii.eqlIgnoreCase(e.name, name)) return e;
    }
    return null;
}

// ---------------------------------------------------------------------------
//  XML entity decoder + Office extractors (.docx, .xlsx, .pptx)
// ---------------------------------------------------------------------------

fn appendXmlText(a: Allocator, out: *std.ArrayList(u8), raw: []const u8) !void {
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '&') {
            if (std.mem.indexOfScalarPos(u8, raw, i + 1, ';')) |semi| {
                const ent = raw[i + 1 .. semi];
                if (std.mem.eql(u8, ent, "amp")) {
                    try out.append(a, '&');
                    i = semi + 1;
                    continue;
                } else if (std.mem.eql(u8, ent, "lt")) {
                    try out.append(a, '<');
                    i = semi + 1;
                    continue;
                } else if (std.mem.eql(u8, ent, "gt")) {
                    try out.append(a, '>');
                    i = semi + 1;
                    continue;
                } else if (std.mem.eql(u8, ent, "quot")) {
                    try out.append(a, '"');
                    i = semi + 1;
                    continue;
                } else if (std.mem.eql(u8, ent, "apos")) {
                    try out.append(a, '\'');
                    i = semi + 1;
                    continue;
                } else if (ent.len >= 2 and ent[0] == '#') {
                    const cp_opt: ?u21 = if (ent.len >= 3 and (ent[1] == 'x' or ent[1] == 'X'))
                        std.fmt.parseInt(u21, ent[2..], 16) catch null
                    else
                        std.fmt.parseInt(u21, ent[1..], 10) catch null;
                    if (cp_opt) |cp| {
                        var ubuf: [4]u8 = undefined;
                        if (std.unicode.utf8Encode(cp, &ubuf)) |n| {
                            try out.appendSlice(a, ubuf[0..n]);
                            i = semi + 1;
                            continue;
                        } else |_| {}
                    }
                }
            }
        }
        try out.append(a, raw[i]);
        i += 1;
    }
}

fn xmlAttr(tag: []const u8, attr_name: []const u8) []const u8 {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, tag, pos, attr_name)) |idx| {
        const after = idx + attr_name.len;
        if (idx > 0 and (tag[idx - 1] == ' ' or tag[idx - 1] == '\t' or tag[idx - 1] == '\n') and after < tag.len and tag[after] == '=') {
            if (after + 1 < tag.len and (tag[after + 1] == '"' or tag[after + 1] == '\'')) {
                const q = tag[after + 1];
                if (std.mem.indexOfScalarPos(u8, tag, after + 2, q)) |end| {
                    return tag[after + 2 .. end];
                }
            }
        }
        pos = after;
    }
    return "";
}

fn extractDocx(a: Allocator, data: []const u8) ![]const u8 {
    const entries = try listZipEntries(a, data);
    const doc_entry = findZipEntry(entries, "word/document.xml") orelse return "[docx: word/document.xml not found]";
    const xml = try readZipEntry(a, data, doc_entry);

    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var in_t = false;
    var para_start = true;
    var in_cell = false;

    while (i < xml.len and out.items.len < max_extracted_bytes) {
        if (xml[i] == '<') {
            const gt = std.mem.indexOfScalarPos(u8, xml, i + 1, '>') orelse break;
            const tag = xml[i + 1 .. gt];
            i = gt + 1;

            if (std.mem.startsWith(u8, tag, "w:t") and (tag.len == 3 or tag[3] == ' ' or tag[3] == '>')) {
                if (tag[tag.len - 1] != '/') in_t = true;
            } else if (std.mem.eql(u8, tag, "/w:t")) {
                in_t = false;
            } else if (std.mem.startsWith(u8, tag, "w:pStyle")) {
                const val = xmlAttr(tag, "w:val");
                if (para_start and std.ascii.startsWithIgnoreCase(val, "Heading")) {
                    const lvl: usize = if (val.len > 7 and val[7] >= '1' and val[7] <= '6') val[7] - '0' else 2;
                    for (0..lvl) |_| try out.append(a, '#');
                    try out.append(a, ' ');
                    para_start = false;
                }
            } else if (std.mem.startsWith(u8, tag, "w:tab")) {
                try out.append(a, '\t');
            } else if (std.mem.startsWith(u8, tag, "w:br") or std.mem.startsWith(u8, tag, "w:cr")) {
                try out.append(a, '\n');
            } else if (std.mem.eql(u8, tag, "/w:p")) {
                if (!in_cell) {
                    if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(a, '\n');
                } else {
                    if (out.items.len > 0 and out.items[out.items.len - 1] != ' ' and out.items[out.items.len - 1] != '|') try out.append(a, ' ');
                }
                para_start = true;
            } else if (std.mem.startsWith(u8, tag, "w:tc") and (tag.len == 4 or tag[4] == ' ')) {
                in_cell = true;
                try out.appendSlice(a, "| ");
            } else if (std.mem.eql(u8, tag, "/w:tc")) {
                in_cell = false;
                try out.append(a, ' ');
            } else if (std.mem.eql(u8, tag, "/w:tr")) {
                try out.appendSlice(a, "|\n");
                para_start = true;
            }
        } else {
            const lt = std.mem.indexOfScalarPos(u8, xml, i, '<') orelse xml.len;
            if (in_t) {
                try appendXmlText(a, &out, xml[i..lt]);
                para_start = false;
            }
            i = lt;
        }
    }
    return std.mem.trim(u8, out.items, " \t\r\n");
}

fn parseSharedStrings(a: Allocator, xml: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    var in_si = false;
    var in_t = false;
    var i: usize = 0;
    while (i < xml.len) {
        if (xml[i] == '<') {
            const gt = std.mem.indexOfScalarPos(u8, xml, i + 1, '>') orelse break;
            const tag = xml[i + 1 .. gt];
            i = gt + 1;
            if (std.mem.startsWith(u8, tag, "si") and (tag.len == 2 or tag[2] == ' ')) {
                in_si = true;
                cur.clearRetainingCapacity();
            } else if (std.mem.eql(u8, tag, "/si")) {
                try list.append(a, try a.dupe(u8, cur.items));
                in_si = false;
                in_t = false;
            } else if (in_si and std.mem.startsWith(u8, tag, "t") and (tag.len == 1 or tag[1] == ' ')) {
                if (tag[tag.len - 1] != '/') in_t = true;
            } else if (std.mem.eql(u8, tag, "/t")) {
                in_t = false;
            }
        } else {
            const lt = std.mem.indexOfScalarPos(u8, xml, i, '<') orelse xml.len;
            if (in_si and in_t) try appendXmlText(a, &cur, xml[i..lt]);
            i = lt;
        }
    }
    return list.items;
}

fn parseWorkbookSheetNames(a: Allocator, xml: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < xml.len) {
        if (xml[i] == '<') {
            const gt = std.mem.indexOfScalarPos(u8, xml, i + 1, '>') orelse break;
            const tag = xml[i + 1 .. gt];
            i = gt + 1;
            if (std.mem.startsWith(u8, tag, "sheet ")) {
                const nm = xmlAttr(tag, "name");
                if (nm.len > 0) {
                    var dec: std.ArrayList(u8) = .empty;
                    try appendXmlText(a, &dec, nm);
                    try list.append(a, dec.items);
                }
            }
        } else {
            i = std.mem.indexOfScalarPos(u8, xml, i, '<') orelse xml.len;
        }
    }
    return list.items;
}

fn trailingNumber(name: []const u8) u32 {
    var end = name.len;
    while (end > 0 and !std.ascii.isDigit(name[end - 1])) end -= 1;
    var start = end;
    while (start > 0 and std.ascii.isDigit(name[start - 1])) start -= 1;
    if (start == end) return 0;
    return std.fmt.parseInt(u32, name[start..end], 10) catch 0;
}

fn extractXlsx(a: Allocator, data: []const u8) ![]const u8 {
    const entries = try listZipEntries(a, data);
    var shared: []const []const u8 = &.{};
    if (findZipEntry(entries, "xl/sharedStrings.xml")) |sse| {
        if (readZipEntry(a, data, sse)) |sxml| {
            shared = parseSharedStrings(a, sxml) catch &.{};
        } else |_| {}
    }
    var sheet_names: []const []const u8 = &.{};
    if (findZipEntry(entries, "xl/workbook.xml")) |wbe| {
        if (readZipEntry(a, data, wbe)) |wxml| {
            sheet_names = parseWorkbookSheetNames(a, wxml) catch &.{};
        } else |_| {}
    }

    var sheets: std.ArrayList(ZipEntry) = .empty;
    for (entries) |e| {
        if (std.ascii.startsWithIgnoreCase(e.name, "xl/worksheets/sheet") and hasExt(e.name, ".xml")) {
            try sheets.append(a, e);
        }
    }
    std.mem.sort(ZipEntry, sheets.items, {}, struct {
        fn less(_: void, x: ZipEntry, y: ZipEntry) bool {
            return trailingNumber(x.name) < trailingNumber(y.name);
        }
    }.less);

    var out: std.ArrayList(u8) = .empty;
    for (sheets.items, 0..) |se, sidx| {
        if (out.items.len >= max_extracted_bytes) break;
        const sname = if (sidx < sheet_names.len) sheet_names[sidx] else se.name;
        if (out.items.len > 0) try out.append(a, '\n');
        try out.print(a, "## Sheet: {s}\n", .{sname});
        const xml = readZipEntry(a, data, se) catch continue;

        var rows: std.ArrayList([]const []const u8) = .empty;
        var cur_row: std.ArrayList([]const u8) = .empty;
        var cell_val: std.ArrayList(u8) = .empty;
        var cell_type: []const u8 = "";
        var in_c = false;
        var in_v = false;
        var in_t = false;
        var i: usize = 0;
        while (i < xml.len) {
            if (xml[i] == '<') {
                const gt = std.mem.indexOfScalarPos(u8, xml, i + 1, '>') orelse break;
                const tag = xml[i + 1 .. gt];
                i = gt + 1;
                if (std.mem.startsWith(u8, tag, "row") and (tag.len == 3 or tag[3] == ' ')) {
                    cur_row = .empty;
                } else if (std.mem.eql(u8, tag, "/row")) {
                    if (cur_row.items.len > 0) try rows.append(a, cur_row.items);
                } else if (std.mem.startsWith(u8, tag, "c") and (tag.len == 1 or tag[1] == ' ')) {
                    in_c = tag[tag.len - 1] != '/';
                    cell_type = xmlAttr(tag, "t");
                    cell_val.clearRetainingCapacity();
                    if (!in_c) try cur_row.append(a, "");
                } else if (std.mem.eql(u8, tag, "/c")) {
                    if (in_c) {
                        var text: []const u8 = cell_val.items;
                        if (std.mem.eql(u8, cell_type, "s")) {
                            const idx = std.fmt.parseInt(usize, std.mem.trim(u8, text, " \t\r\n"), 10) catch shared.len;
                            text = if (idx < shared.len) shared[idx] else "";
                        }
                        // Escape pipe characters for Markdown table cleanliness
                        var clean: std.ArrayList(u8) = .empty;
                        for (text) |ch| {
                            if (ch == '\r' or ch == '\n') try clean.append(a, ' ') else if (ch == '|') try clean.appendSlice(a, "\\|") else try clean.append(a, ch);
                        }
                        try cur_row.append(a, clean.items);
                    }
                    in_c = false;
                    in_v = false;
                    in_t = false;
                } else if (in_c and (std.mem.eql(u8, tag, "v") or std.mem.startsWith(u8, tag, "v "))) {
                    in_v = tag[tag.len - 1] != '/';
                } else if (std.mem.eql(u8, tag, "/v")) {
                    in_v = false;
                } else if (in_c and (std.mem.eql(u8, tag, "t") or std.mem.startsWith(u8, tag, "t "))) {
                    in_t = tag[tag.len - 1] != '/';
                } else if (std.mem.eql(u8, tag, "/t")) {
                    in_t = false;
                }
            } else {
                const lt = std.mem.indexOfScalarPos(u8, xml, i, '<') orelse xml.len;
                if (in_c and (in_v or in_t)) try appendXmlText(a, &cell_val, xml[i..lt]);
                i = lt;
            }
        }

        var max_cols: usize = 0;
        for (rows.items) |r| max_cols = @max(max_cols, r.len);
        for (rows.items, 0..) |r, ridx| {
            if (out.items.len >= max_extracted_bytes) break;
            try out.append(a, '|');
            for (0..max_cols) |ci| {
                const v = if (ci < r.len) r[ci] else "";
                try out.print(a, " {s} |", .{v});
            }
            try out.append(a, '\n');
            if (ridx == 0 and max_cols > 0) {
                try out.append(a, '|');
                for (0..max_cols) |_| try out.appendSlice(a, " --- |");
                try out.append(a, '\n');
            }
        }
    }
    return std.mem.trim(u8, out.items, " \t\r\n");
}

fn extractPptx(a: Allocator, data: []const u8) ![]const u8 {
    const entries = try listZipEntries(a, data);
    var slides: std.ArrayList(ZipEntry) = .empty;
    for (entries) |e| {
        if (std.ascii.startsWithIgnoreCase(e.name, "ppt/slides/slide") and hasExt(e.name, ".xml")) {
            try slides.append(a, e);
        }
    }
    std.mem.sort(ZipEntry, slides.items, {}, struct {
        fn less(_: void, x: ZipEntry, y: ZipEntry) bool {
            return trailingNumber(x.name) < trailingNumber(y.name);
        }
    }.less);

    var out: std.ArrayList(u8) = .empty;
    for (slides.items, 0..) |se, idx| {
        if (out.items.len >= max_extracted_bytes) break;
        const xml = readZipEntry(a, data, se) catch continue;
        if (out.items.len > 0) try out.append(a, '\n');
        try out.print(a, "## Slide {d}\n", .{idx + 1});

        var in_t = false;
        var i: usize = 0;
        while (i < xml.len and out.items.len < max_extracted_bytes) {
            if (xml[i] == '<') {
                const gt = std.mem.indexOfScalarPos(u8, xml, i + 1, '>') orelse break;
                const tag = xml[i + 1 .. gt];
                i = gt + 1;
                if (std.mem.startsWith(u8, tag, "a:t") and (tag.len == 3 or tag[3] == ' ')) {
                    if (tag[tag.len - 1] != '/') in_t = true;
                } else if (std.mem.eql(u8, tag, "/a:t")) {
                    in_t = false;
                } else if (std.mem.eql(u8, tag, "/a:p") or std.mem.startsWith(u8, tag, "a:br")) {
                    if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(a, '\n');
                }
            } else {
                const lt = std.mem.indexOfScalarPos(u8, xml, i, '<') orelse xml.len;
                if (in_t) try appendXmlText(a, &out, xml[i..lt]);
                i = lt;
            }
        }
    }
    return std.mem.trim(u8, out.items, " \t\r\n");
}

// ---------------------------------------------------------------------------
//  Pure-Zig PDF text extractor + optional pdftotext fallback
// ---------------------------------------------------------------------------

fn parsePdfLiteral(a: Allocator, out: *std.ArrayList(u8), s: []const u8, start_pos: usize) !usize {
    // start_pos points at '('
    var i = start_pos + 1;
    var depth: usize = 1;
    while (i < s.len and depth > 0) {
        const ch = s[i];
        if (ch == '\\' and i + 1 < s.len) {
            i += 1;
            switch (s[i]) {
                'n' => try out.append(a, '\n'),
                'r' => try out.append(a, '\r'),
                't' => try out.append(a, '\t'),
                'b', 'f' => try out.append(a, ' '),
                '(', ')', '\\' => try out.append(a, s[i]),
                '\r', '\n' => {
                    if (s[i] == '\r' and i + 1 < s.len and s[i + 1] == '\n') i += 1;
                },
                '0'...'7' => {
                    var val: u8 = s[i] - '0';
                    if (i + 1 < s.len and s[i + 1] >= '0' and s[i + 1] <= '7') {
                        i += 1;
                        val = val *% 8 +% (s[i] - '0');
                        if (i + 1 < s.len and s[i + 1] >= '0' and s[i + 1] <= '7') {
                            i += 1;
                            val = val *% 8 +% (s[i] - '0');
                        }
                    }
                    if (val >= 32 and val < 127) try out.append(a, val);
                },
                else => try out.append(a, s[i]),
            }
            i += 1;
            continue;
        }
        if (ch == '(') {
            depth += 1;
            try out.append(a, ch);
        } else if (ch == ')') {
            depth -= 1;
            if (depth > 0) try out.append(a, ch);
        } else if (ch >= 32 or ch == '\t' or ch == '\n') {
            try out.append(a, ch);
        }
        i += 1;
    }
    return i;
}

fn parsePdfContentStream(a: Allocator, out: *std.ArrayList(u8), content: []const u8) !void {
    var i: usize = 0;
    var in_bt = false;
    var pending: std.ArrayList(u8) = .empty;
    while (i < content.len and out.items.len < max_extracted_bytes) {
        const ch = content[i];
        if (ch == '(' and in_bt) {
            i = try parsePdfLiteral(a, &pending, content, i);
            continue;
        }
        if (ch == '[' and in_bt) {
            i += 1;
            while (i < content.len and content[i] != ']') {
                if (content[i] == '(') {
                    i = try parsePdfLiteral(a, &pending, content, i);
                } else {
                    // Negative kerning <= -180 usually denotes a word space in TJ arrays
                    if (content[i] == '-' and i + 3 < content.len and std.ascii.isDigit(content[i + 1]) and std.ascii.isDigit(content[i + 2]) and std.ascii.isDigit(content[i + 3])) {
                        if (pending.items.len > 0 and pending.items[pending.items.len - 1] != ' ') try pending.append(a, ' ');
                    }
                    i += 1;
                }
            }
            if (i < content.len and content[i] == ']') i += 1;
            continue;
        }
        if (std.ascii.isAlphabetic(ch) or ch == '\'' or ch == '"' or ch == '*') {
            const start = i;
            while (i < content.len and (std.ascii.isAlphabetic(content[i]) or content[i] == '*' or content[i] == '\'' or content[i] == '"')) i += 1;
            const op = content[start..i];
            if (std.mem.eql(u8, op, "BT")) {
                in_bt = true;
                pending.clearRetainingCapacity();
            } else if (std.mem.eql(u8, op, "ET")) {
                in_bt = false;
                pending.clearRetainingCapacity();
                if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(a, '\n');
            } else if (in_bt and (std.mem.eql(u8, op, "Tj") or std.mem.eql(u8, op, "TJ") or std.mem.eql(u8, op, "'") or std.mem.eql(u8, op, "\""))) {
                if (pending.items.len > 0) {
                    try out.appendSlice(a, pending.items);
                    if (std.mem.eql(u8, op, "'") or std.mem.eql(u8, op, "\"")) try out.append(a, '\n');
                    pending.clearRetainingCapacity();
                }
            } else if (in_bt and (std.mem.eql(u8, op, "T*") or std.mem.eql(u8, op, "Td") or std.mem.eql(u8, op, "TD"))) {
                if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(a, '\n');
            }
            continue;
        }
        i += 1;
    }
}

fn extractPdfPure(a: Allocator, data: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, data, pos, "stream")) |s_idx| {
        if (out.items.len >= max_extracted_bytes) break;
        // Skip "endstream" false match
        if (s_idx >= 3 and std.mem.eql(u8, data[s_idx - 3 .. s_idx], "end")) {
            pos = s_idx + 6;
            continue;
        }
        var body_start = s_idx + 6;
        if (body_start < data.len and data[body_start] == '\r') body_start += 1;
        if (body_start < data.len and data[body_start] == '\n') body_start += 1 else {
            pos = s_idx + 6;
            continue;
        }
        const e_idx = std.mem.indexOfPos(u8, data, body_start, "endstream") orelse break;
        var body_end = e_idx;
        if (body_end > body_start and data[body_end - 1] == '\n') body_end -= 1;
        if (body_end > body_start and data[body_end - 1] == '\r') body_end -= 1;
        const dict_start = if (s_idx > 512) s_idx - 512 else 0;
        const dict = data[dict_start..s_idx];
        const raw = data[body_start..body_end];
        pos = e_idx + 9;

        const is_flate = std.mem.indexOf(u8, dict, "/FlateDecode") != null;
        if (is_flate) {
            if (inflateBytes(a, raw, .zlib)) |dec| {
                try parsePdfContentStream(a, &out, dec);
            } else |_| {
                if (inflateBytes(a, raw, .raw)) |dec2| {
                    try parsePdfContentStream(a, &out, dec2);
                } else |_| {}
            }
        } else if (std.mem.indexOf(u8, dict, "/DCTDecode") == null and std.mem.indexOf(u8, dict, "/JPXDecode") == null) {
            try parsePdfContentStream(a, &out, raw);
        }
    }
    return std.mem.trim(u8, out.items, " \t\r\n");
}

fn extractPdfExternal(a: Allocator, io: Io, disk_path: []const u8) !?[]const u8 {
    const res = std.process.run(a, io, .{
        .argv = &.{ "pdftotext", "-layout", disk_path, "-" },
        .stdout_limit = .limited(max_extracted_bytes),
        .stderr_limit = .limited(4096),
    }) catch return null;
    if (res.term == .exited and res.term.exited == 0) {
        const trimmed = std.mem.trim(u8, res.stdout, " \t\r\n");
        if (trimmed.len > 0) return trimmed;
    }
    return null;
}

// ---------------------------------------------------------------------------
//  Local BM25 Search across Topic `documents/` folders
// ---------------------------------------------------------------------------

pub const DocHit = struct {
    workspace_id: u32,
    workspace_name: []const u8,
    rel_path: []const u8,
    snippet: []const u8,
    score: i32,
};

pub const WorkspaceRoot = struct {
    id: u32,
    name: []const u8,
    root: []const u8,
};

const DocEntry = struct {
    ws_id: u32,
    ws_name: []const u8,
    rel_path: []const u8,
    text: []const u8,
    tokens: []const []const u8,
};

fn tokenize(a: Allocator, text: []const u8) ![]const []const u8 {
    var toks: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < text.len and toks.items.len < 4096) {
        while (i < text.len and !std.ascii.isAlphanumeric(text[i])) i += 1;
        const start = i;
        while (i < text.len and std.ascii.isAlphanumeric(text[i])) i += 1;
        if (i - start >= 2) {
            const w = try a.alloc(u8, i - start);
            for (text[start..i], 0..) |ch, k| w[k] = std.ascii.toLower(ch);
            try toks.append(a, w);
        }
    }
    return toks.items;
}

fn makeSnippet(a: Allocator, text: []const u8, q_terms: []const []const u8) []const u8 {
    if (text.len == 0) return "";
    var best_pos: usize = 0;
    for (q_terms) |qt| {
        if (qt.len == 0) continue;
        // Case-insensitive search
        if (text.len >= qt.len) {
            var p: usize = 0;
            while (p + qt.len <= text.len) : (p += 1) {
                if (std.ascii.eqlIgnoreCase(text[p .. p + qt.len], qt)) {
                    best_pos = if (p > 40) p - 40 else 0;
                    break;
                }
            }
        }
        if (best_pos > 0) break;
    }
    const end = @min(best_pos + 180, text.len);
    var out: std.ArrayList(u8) = .empty;
    for (text[best_pos..end]) |ch| {
        if (ch == '\r' or ch == '\n' or ch == '\t') {
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') out.append(a, ' ') catch {};
        } else {
            out.append(a, ch) catch {};
        }
    }
    return out.items;
}

/// Scans `<ws.root>/documents/` across the given workspaces, extracts text
/// (including `.docx`, `.xlsx`, `.pptx`, `.pdf`, `.md`, `.txt`), and ranks
/// matches using BM25 (`k1 = 1.2`, `b = 0.75`).
pub fn searchTopicDocs(a: Allocator, io: Io, workspaces: []const WorkspaceRoot, query: []const u8, limit: usize) ![]const DocHit {
    const q_terms = try tokenize(a, query);
    if (q_terms.len == 0) return &.{};

    var docs: std.ArrayList(DocEntry) = .empty;
    for (workspaces) |ws| {
        if (ws.root.len == 0) continue;
        const docs_path = std.fs.path.join(a, &.{ ws.root, "documents" }) catch continue;
        var dir = Io.Dir.cwd().openDir(io, docs_path, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |ent| {
            if (ent.kind != .file) continue;
            if (docs.items.len >= 200) break;
            const is_txt = hasExt(ent.name, ".md") or hasExt(ent.name, ".txt") or hasExt(ent.name, ".csv") or hasExt(ent.name, ".json");
            const is_doc = isDocumentPath(ent.name);
            if (!is_txt and !is_doc) continue;

            const raw = dir.readFileAlloc(io, ent.name, a, .limited(4 * 1024 * 1024)) catch continue;
            const full_disk = std.fs.path.join(a, &.{ docs_path, ent.name }) catch null;
            const text: []const u8 = if (is_doc)
                ((extract(a, io, full_disk, ent.name, raw) catch null) orelse "")
            else
                raw[0..@min(raw.len, 65536)];
            const rel = try std.fmt.allocPrint(a, "documents/{s}", .{ent.name});
            const combined = try std.fmt.allocPrint(a, "{s} {s}", .{ ent.name, text[0..@min(text.len, 65536)] });
            const toks = try tokenize(a, combined);
            try docs.append(a, .{
                .ws_id = ws.id,
                .ws_name = ws.name,
                .rel_path = rel,
                .text = text,
                .tokens = toks,
            });
        }
    }
    if (docs.items.len == 0) return &.{};

    // BM25 scoring (k1 = 1.2, b = 0.75)
    const n_docs: f64 = @floatFromInt(docs.items.len);
    var total_len: usize = 0;
    for (docs.items) |d| total_len += d.tokens.len;
    const avg_dl: f64 = @max(1.0, @as(f64, @floatFromInt(total_len)) / n_docs);

    const k1: f64 = 1.2;
    const b: f64 = 0.75;
    var hits: std.ArrayList(DocHit) = .empty;
    for (docs.items) |d| {
        var score: f64 = 0;
        const dl: f64 = @floatFromInt(@max(d.tokens.len, 1));
        for (q_terms) |qt| {
            var tf: usize = 0;
            for (d.tokens) |dt| {
                if (std.mem.eql(u8, dt, qt) or (qt.len >= 3 and std.mem.startsWith(u8, dt, qt))) tf += 1;
            }
            if (tf == 0) continue;
            var df: usize = 0;
            for (docs.items) |other| {
                for (other.tokens) |ot| {
                    if (std.mem.eql(u8, ot, qt) or (qt.len >= 3 and std.mem.startsWith(u8, ot, qt))) {
                        df += 1;
                        break;
                    }
                }
            }
            const idf = @log(1.0 + (n_docs - @as(f64, @floatFromInt(df)) + 0.5) / (@as(f64, @floatFromInt(df)) + 0.5));
            const tf_f: f64 = @floatFromInt(tf);
            score += idf * ((tf_f * (k1 + 1.0)) / (tf_f + k1 * (1.0 - b + b * (dl / avg_dl))));
        }
        if (score > 0) {
            try hits.append(a, .{
                .workspace_id = d.ws_id,
                .workspace_name = d.ws_name,
                .rel_path = d.rel_path,
                .snippet = makeSnippet(a, d.text, q_terms),
                .score = @intFromFloat(@min(score * 30.0, 500.0)),
            });
        }
    }
    std.mem.sort(DocHit, hits.items, {}, struct {
        fn less(_: void, x: DocHit, y: DocHit) bool {
            return x.score > y.score;
        }
    }.less);
    const keep = @min(hits.items.len, limit);
    return hits.items[0..keep];
}

// ---------------------------------------------------------------------------
//  Unit tests (real ZIP/Office + PDF + BM25 Topic docs search)
// ---------------------------------------------------------------------------

fn buildTestZip(a: Allocator, files: []const struct { name: []const u8, body: []const u8 }) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var offsets: std.ArrayList(u32) = .empty;
    for (files) |f| {
        try offsets.append(a, @intCast(out.items.len));
        // Local file header (method 0 stored)
        try out.appendSlice(a, &.{ 0x50, 0x4b, 0x03, 0x04 });
        try out.appendSlice(a, &.{ 20, 0, 0, 0, 0, 0, 0, 0, 0, 0 }); // ver, flags, method=0, time, date
        const crc = std.hash.Crc32.hash(f.body);
        var buf4: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf4, crc, .little);
        try out.appendSlice(a, &buf4);
        std.mem.writeInt(u32, &buf4, @intCast(f.body.len), .little);
        try out.appendSlice(a, &buf4);
        try out.appendSlice(a, &buf4);
        var buf2: [2]u8 = undefined;
        std.mem.writeInt(u16, &buf2, @intCast(f.name.len), .little);
        try out.appendSlice(a, &buf2);
        try out.appendSlice(a, &.{ 0, 0 }); // extra len
        try out.appendSlice(a, f.name);
        try out.appendSlice(a, f.body);
    }
    const cd_off: u32 = @intCast(out.items.len);
    for (files, offsets.items) |f, off| {
        try out.appendSlice(a, &.{ 0x50, 0x4b, 0x01, 0x02 });
        try out.appendSlice(a, &.{ 20, 0, 20, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        const crc = std.hash.Crc32.hash(f.body);
        var buf4: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf4, crc, .little);
        try out.appendSlice(a, &buf4);
        std.mem.writeInt(u32, &buf4, @intCast(f.body.len), .little);
        try out.appendSlice(a, &buf4);
        try out.appendSlice(a, &buf4);
        var buf2: [2]u8 = undefined;
        std.mem.writeInt(u16, &buf2, @intCast(f.name.len), .little);
        try out.appendSlice(a, &buf2);
        try out.appendSlice(a, &.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 });
        std.mem.writeInt(u32, &buf4, off, .little);
        try out.appendSlice(a, &buf4);
        try out.appendSlice(a, f.name);
    }
    const cd_size: u32 = @intCast(out.items.len - cd_off);
    // EOCD
    try out.appendSlice(a, &.{ 0x50, 0x4b, 0x05, 0x06, 0, 0, 0, 0 });
    var buf2: [2]u8 = undefined;
    std.mem.writeInt(u16, &buf2, @intCast(files.len), .little);
    try out.appendSlice(a, &buf2);
    try out.appendSlice(a, &buf2);
    var buf4: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf4, cd_size, .little);
    try out.appendSlice(a, &buf4);
    std.mem.writeInt(u32, &buf4, cd_off, .little);
    try out.appendSlice(a, &buf4);
    try out.appendSlice(a, &.{ 0, 0 });
    return out.items;
}

test "docs: pure-Zig docx, xlsx, pptx, pdf extraction and BM25 topic documents search" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    // 1. DOCX
    const docx = try buildTestZip(a, &.{.{
        .name = "word/document.xml",
        .body = "<w:document><w:body><w:p><w:pPr><w:pStyle w:val=\"Heading1\"/></w:pPr><w:r><w:t>Vendor Contract &amp; SLA</w:t></w:r></w:p><w:p><w:r><w:t>Uptime guarantee is 99.9%.</w:t></w:r></w:p></w:body></w:document>",
    }});
    const docx_txt = (try extract(a, null, null, "contract.docx", docx)).?;
    try std.testing.expect(std.mem.indexOf(u8, docx_txt, "# Vendor Contract & SLA") != null);
    try std.testing.expect(std.mem.indexOf(u8, docx_txt, "99.9%") != null);

    // 2. XLSX
    const xlsx = try buildTestZip(a, &.{
        .{ .name = "xl/workbook.xml", .body = "<workbook><sheets><sheet name=\"Budget\" sheetId=\"1\"/></sheets></workbook>" },
        .{ .name = "xl/sharedStrings.xml", .body = "<sst><si><t>Quarter</t></si><si><t>Spend</t></si><si><t>Q4</t></si></sst>" },
        .{ .name = "xl/worksheets/sheet1.xml", .body = "<worksheet><sheetData><row><c t=\"s\"><v>0</v></c><c t=\"s\"><v>1</v></c></row><row><c t=\"s\"><v>2</v></c><c><v>12500</v></c></row></sheetData></worksheet>" },
    });
    const xlsx_txt = (try extract(a, null, null, "budget.xlsx", xlsx)).?;
    try std.testing.expect(std.mem.indexOf(u8, xlsx_txt, "## Sheet: Budget") != null);
    try std.testing.expect(std.mem.indexOf(u8, xlsx_txt, "| Quarter | Spend |") != null);
    try std.testing.expect(std.mem.indexOf(u8, xlsx_txt, "| Q4 | 12500 |") != null);

    // 3. PPTX
    const pptx = try buildTestZip(a, &.{
        .{ .name = "ppt/slides/slide1.xml", .body = "<p:sld><a:p><a:r><a:t>Roadmap 2026</a:t></a:r></a:p></p:sld>" },
        .{ .name = "ppt/slides/slide2.xml", .body = "<p:sld><a:p><a:r><a:t>Key Risks</a:t></a:r></a:p></p:sld>" },
    });
    const pptx_txt = (try extract(a, null, null, "deck.pptx", pptx)).?;
    try std.testing.expect(std.mem.indexOf(u8, pptx_txt, "## Slide 1\nRoadmap 2026") != null);
    try std.testing.expect(std.mem.indexOf(u8, pptx_txt, "## Slide 2\nKey Risks") != null);

    // 4. PDF
    const pdf = "%PDF-1.4\n1 0 obj\n<< /Length 42 >>\nstream\nBT\n(Quarterly Revenue Report) Tj\nET\nendstream\nendobj\n%%EOF\n";
    const pdf_txt = (try extract(a, null, null, "report.pdf", pdf)).?;
    try std.testing.expect(std.mem.indexOf(u8, pdf_txt, "Quarterly Revenue Report") != null);

    // 5. Local BM25 search across Topic documents/
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "documents");
    try tmp.dir.writeFile(io, .{ .sub_path = "documents/contract.docx", .data = docx });
    try tmp.dir.writeFile(io, .{ .sub_path = "documents/report.pdf", .data = pdf });

    const hits = try searchTopicDocs(a, io, &.{.{ .id = 7, .name = "Legal", .root = root }}, "uptime guarantee", 5);
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    try std.testing.expectEqualStrings("documents/contract.docx", hits[0].rel_path);
    try std.testing.expect(std.mem.indexOf(u8, hits[0].snippet, "99.9%") != null);
}
