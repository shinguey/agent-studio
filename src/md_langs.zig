//! Extra languages for the syntax colors of Raven (text editor and ``` blocks
//! of Markdown labels). Raven ships C, C++, C#, Java, JS/TS, Python, Rust,
//! JSON, CSS, XML, HTML and Markdown; an agent UI also shows Zig and shell.
const r = @import("raven");

pub fn register() void {
    _ = r.Rlanguage_register(&.{
        .name = "Zig",
        .extensions = "zig;zon",
        .keywords = "addrspace align allowzero and anyframe anytype asm break callconv catch comptime const continue " ++
            "defer else enum errdefer error export extern fn for if inline linksection noalias noinline nosuspend " ++
            "opaque or orelse packed pub resume return struct suspend switch test threadlocal try union unreachable " ++
            "var volatile while",
        .types = "bool void noreturn type anyerror anyopaque comptime_int comptime_float isize usize " ++
            "i8 i16 i32 i64 i128 u1 u8 u16 u32 u64 u128 f16 f32 f64 f80 f128 " ++
            "c_char c_short c_ushort c_int c_uint c_long c_ulong c_longlong c_ulonglong std",
        .constants = "true false null undefined",
        .line_comment = "//",
        .string_quotes = "\"'",
        .annotation = "@",
        .flags = r.R_LANGUAGE_CHAR_LITERALS,
    });
    _ = r.Rlanguage_register(&.{
        .name = "Bash",
        .extensions = "sh;bash;shell;console",
        .keywords = "if then else elif fi for while until do done case esac in function return local export " ++
            "break continue select time",
        .types = "cd ls cat echo grep sed awk git zig cmake make rm cp mv mkdir find curl sudo source",
        .constants = "true false",
        .line_comment = "#",
        .string_quotes = "\"'`",
    });
}
