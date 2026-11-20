//! A chat in a git worktree of its own: its own checkout of the workspace's
//! repository, on its own branch, in the server's data folder. Its tools work
//! there; the user merges the branch into the main checkout, or discards it.
//!
//! Plain `git` commands, run by the worker (the user's own git, its config
//! and hooks). Each returns what happened, for the chat's bar or the reason
//! it did not.

const std = @import("std");
const protocol = @import("protocol");
const types = protocol.types;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Out = struct { ok: bool, text: []const u8 };

/// The repository's own settings for worktrees: `.agents/worktree.json` at
/// its top, e.g. {"copy": ["config/local.yaml"], "setup": "npm ci"}. `copy`:
/// untracked files to copy in (besides `.env*`); `setup`: a command run in a
/// new worktree (a background task of the chat).
pub const Settings = struct {
    copy: []const []const u8 = &.{},
    setup: []const u8 = "",
};

pub const settings_file = ".agents/worktree.json";

/// The GitHub CLI (a test names one that is not there: nothing leaves).
pub var gh_program: []const u8 = "gh";

pub fn readSettings(a: Allocator, io: Io, top: []const u8) Settings {
    const path = std.fs.path.join(a, &.{ top, settings_file }) catch return .{};
    const data = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 * 1024)) catch return .{};
    return std.json.parseFromSliceLeaky(Settings, a, data, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch .{};
}

/// `git <args>` in `cwd`: its exit code 0, and what it wrote (stdout, then
/// stderr), trimmed.
pub fn git(a: Allocator, io: Io, env: ?*const std.process.Environ.Map, cwd: []const u8, args: []const []const u8) Out {
    var argv: std.ArrayList([]const u8) = .empty;
    argv.append(a, "git") catch return .{ .ok = false, .text = "out of memory" };
    argv.appendSlice(a, args) catch return .{ .ok = false, .text = "out of memory" };
    const r = std.process.run(a, io, .{
        .argv = argv.items,
        .cwd = .{ .path = cwd },
        .environ_map = env,
        .stdout_limit = .limited(32 << 20),
        .stderr_limit = .limited(1 << 20),
    }) catch |err| return .{ .ok = false, .text = switch (err) {
        error.FileNotFound => "git is not installed on the server's machine (or not on its PATH)",
        else => std.fmt.allocPrint(a, "git did not run: {t}", .{err}) catch "git did not run",
    } };
    const code: u32 = switch (r.term) {
        .exited => |c| c,
        else => 255,
    };
    const out = std.mem.trim(u8, r.stdout, " \t\r\n");
    const err = std.mem.trim(u8, r.stderr, " \t\r\n");
    const text = if (out.len > 0 and err.len > 0) std.fmt.allocPrint(a, "{s}\n{s}", .{ out, err }) catch out else if (out.len > 0) out else err;
    return .{ .ok = code == 0, .text = text };
}

/// A branch name from a chat: "agent/chat-12-fix-the-login".
pub fn branchName(a: Allocator, chat: u32, title: []const u8) []const u8 {
    var slug: std.ArrayList(u8) = .empty;
    var dash = false;
    for (title) |ch| {
        if (slug.items.len >= 30) break;
        if (std.ascii.isAlphanumeric(ch)) {
            if (dash and slug.items.len > 0) slug.append(a, '-') catch {};
            slug.append(a, std.ascii.toLower(ch)) catch {};
            dash = false;
        } else dash = true;
    }
    if (slug.items.len == 0 or std.mem.eql(u8, slug.items, "new-chat")) return std.fmt.allocPrint(a, "agent/chat-{d}", .{chat}) catch "agent/chat";
    return std.fmt.allocPrint(a, "agent/chat-{d}-{s}", .{ chat, slug.items }) catch "agent/chat";
}

/// Makes the worktree of chat `chat` (`title`: its branch's name) for the
/// workspace folder `root`, at `dest`. The files listed in `copy_prefixes`
/// at the top of the repository that git does not track (".env": a .env,
/// .env.local...) are copied in.
pub fn create(a: Allocator, io: Io, env: ?*const std.process.Environ.Map, root: []const u8, dest: []const u8, chat: u32, title: []const u8) union(enum) { ok: types.Worktree, fail: []const u8 } {
    const top_r = git(a, io, env, root, &.{ "rev-parse", "--show-toplevel" });
    if (!top_r.ok) return .{ .fail = "The workspace's folder is not in a git repository: a worktree needs one." };
    const top = normSep(a, top_r.text);
    const head = git(a, io, env, top, &.{ "rev-parse", "HEAD" });
    if (!head.ok) return .{ .fail = "The repository has no commit yet: a worktree starts from one." };
    const branch_r = git(a, io, env, top, &.{ "symbolic-ref", "--short", "HEAD" });
    // (a detached HEAD: the worktree starts from that commit)
    const base = if (branch_r.ok) branch_r.text else head.text[0..@min(head.text.len, 12)];
    // the folder of the workspace inside the repository (often "")
    const sub = relativeTo(a, top, normSep(a, root));
    const branch = branchName(a, chat, title);
    if (std.fs.path.dirname(dest)) |parent| Io.Dir.cwd().createDirPath(io, parent) catch {};
    const add = git(a, io, env, top, &.{ "worktree", "add", "-b", branch, dest, "HEAD" });
    if (!add.ok) return .{ .fail = std.fmt.allocPrint(a, "git worktree add failed: {s}", .{add.text}) catch "git worktree add failed" };
    const folder = if (sub.len > 0) std.fs.path.join(a, &.{ dest, sub }) catch dest else dest;
    const settings = readSettings(a, io, top);
    // the main checkout's changes not committed (they are not in it)
    var main_dirty: u32 = 0;
    const st = git(a, io, env, top, &.{ "status", "--porcelain", "--untracked-files=no" });
    if (st.ok) {
        var lines = std.mem.splitScalar(u8, st.text, '\n');
        while (lines.next()) |l| {
            if (std.mem.trim(u8, l, " \r").len > 0) main_dirty += 1;
        }
    }
    // the untracked files a build or a run needs (secrets): copied
    var copied: std.ArrayList([]const u8) = .empty;
    if (Io.Dir.cwd().openDir(io, top, .{ .iterate = true })) |dir_v| {
        var dir = dir_v;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |e| {
            if (e.kind != .file or !std.mem.startsWith(u8, e.name, ".env")) continue;
            // tracked: already in the worktree
            if (git(a, io, env, top, &.{ "ls-files", "--error-unmatch", e.name }).ok) continue;
            const from = std.fs.path.join(a, &.{ top, e.name }) catch continue;
            const to = std.fs.path.join(a, &.{ dest, e.name }) catch continue;
            Io.Dir.copyFileAbsolute(from, to, io, .{}) catch continue;
            copied.append(a, a.dupe(u8, e.name) catch continue) catch {};
        }
    } else |_| {}
    // and the repository's own list (relative to its top; no "..")
    for (settings.copy) |rel| {
        if (rel.len == 0 or std.fs.path.isAbsolute(rel) or std.mem.indexOf(u8, rel, "..") != null) continue;
        const from = std.fs.path.join(a, &.{ top, rel }) catch continue;
        const to = std.fs.path.join(a, &.{ dest, rel }) catch continue;
        if (std.fs.path.dirname(to)) |d| Io.Dir.cwd().createDirPath(io, d) catch {};
        Io.Dir.copyFileAbsolute(from, to, io, .{}) catch continue;
        copied.append(a, a.dupe(u8, rel) catch continue) catch {};
    }
    return .{ .ok = .{
        .path = dest,
        .folder = folder,
        .repo = top,
        .branch = branch,
        .base = base,
        .base_commit = head.text,
        .copied = copied.items,
        .main_dirty = main_dirty,
        .setup = std.mem.trim(u8, settings.setup, " \t\r\n"),
    } };
}

/// The main checkout's changes not committed, applied in the worktree (they
/// stay in the main checkout too). Files git does not track are not in them.
pub fn bring(a: Allocator, io: Io, env: ?*const std.process.Environ.Map, wt: types.Worktree) Out {
    const snap = git(a, io, env, wt.repo, &.{ "stash", "create" });
    if (!snap.ok) return .{ .ok = false, .text = std.fmt.allocPrint(a, "git stash create failed: {s}", .{snap.text}) catch "git stash create failed" };
    if (snap.text.len == 0) return .{ .ok = true, .text = "The main checkout has no changes to bring (files git does not track are not brought)." };
    const r = git(a, io, env, wt.path, &.{ "stash", "apply", snap.text });
    if (!r.ok) return .{ .ok = false, .text = std.fmt.allocPrint(a, "They could not be applied in the worktree: {s}", .{r.text}) catch "They could not be applied." };
    return .{ .ok = true, .text = "Brought the main checkout's changes in (they are not committed here; the main checkout keeps them too)." };
}

/// Pushes the branch to the repository's first remote, then opens a pull
/// request with the GitHub CLI (when it is there): its address.
pub fn pr(a: Allocator, io: Io, env: ?*const std.process.Environ.Map, wt: types.Worktree) struct { ok: bool, text: []const u8, url: []const u8 = "" } {
    if (uncommitted(a, io, env, wt) > 0) return .{ .ok = false, .text = "The worktree has changes not committed: ask the agent to commit them first." };
    const remotes = git(a, io, env, wt.path, &.{"remote"});
    var it = std.mem.tokenizeAny(u8, remotes.text, " \r\n");
    const remote = it.next() orelse return .{ .ok = false, .text = "The repository has no remote to push to." };
    // (origin when there is one)
    var name = remote;
    while (it.next()) |r| if (std.mem.eql(u8, r, "origin")) {
        name = r;
    };
    const push = git(a, io, env, wt.path, &.{ "push", "-u", name, wt.branch });
    if (!push.ok) return .{ .ok = false, .text = std.fmt.allocPrint(a, "git push failed: {s}", .{push.text}) catch "git push failed" };
    var argv = [_][]const u8{ gh_program, "pr", "create", "--fill", "--head", wt.branch, "--base", wt.base };
    const r = std.process.run(a, io, .{ .argv = &argv, .cwd = .{ .path = wt.path }, .environ_map = env, .stdout_limit = .limited(1 << 20), .stderr_limit = .limited(1 << 20) }) catch |err| return .{
        .ok = true,
        .text = switch (err) {
            error.FileNotFound => std.fmt.allocPrint(a, "Pushed to {s}/{s}. The GitHub CLI (gh) is not on the server's machine: open the pull request on the site.", .{ name, wt.branch }) catch "Pushed.",
            else => std.fmt.allocPrint(a, "Pushed to {s}/{s}; gh did not run ({t}): open the pull request on the site.", .{ name, wt.branch, err }) catch "Pushed.",
        },
    };
    const out = std.mem.trim(u8, r.stdout, " \t\r\n");
    const ok = switch (r.term) {
        .exited => |c| c == 0,
        else => false,
    };
    if (!ok) return .{ .ok = false, .text = std.fmt.allocPrint(a, "Pushed to {s}/{s}, but gh pr create failed: {s}", .{ name, wt.branch, std.mem.trim(u8, r.stderr, " \t\r\n") }) catch "gh pr create failed" };
    // its last line is the address
    var last: []const u8 = out;
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |l| {
        if (std.mem.startsWith(u8, std.mem.trim(u8, l, " \r"), "http")) last = std.mem.trim(u8, l, " \r");
    }
    return .{ .ok = true, .text = std.fmt.allocPrint(a, "Opened the pull request: {s}", .{last}) catch "Opened the pull request.", .url = last };
}

/// How far the branch is from its base, and its uncommitted files.
pub fn refresh(a: Allocator, io: Io, env: ?*const std.process.Environ.Map, wt0: types.Worktree) types.Worktree {
    var wt = wt0;
    const counts = git(a, io, env, wt.path, &.{ "rev-list", "--left-right", "--count", std.fmt.allocPrint(a, "{s}...HEAD", .{wt.base}) catch return wt });
    if (counts.ok) {
        var it = std.mem.tokenizeAny(u8, counts.text, " \t");
        wt.behind = std.fmt.parseInt(u32, it.next() orelse "0", 10) catch 0;
        wt.ahead = std.fmt.parseInt(u32, it.next() orelse "0", 10) catch 0;
    }
    wt.dirty = uncommitted(a, io, env, wt);
    return wt;
}

/// The worktree's files not committed (what was copied in left out).
fn uncommitted(a: Allocator, io: Io, env: ?*const std.process.Environ.Map, wt: types.Worktree) u32 {
    const st = git(a, io, env, wt.path, &.{ "status", "--porcelain", "--untracked-files=all" });
    if (!st.ok) return 0;
    var n: u32 = 0;
    var lines = std.mem.splitScalar(u8, st.text, '\n');
    while (lines.next()) |l0| {
        const l = std.mem.trim(u8, l0, " \r");
        if (l.len == 0) continue;
        const name = std.mem.trim(u8, l[@min(l.len, 2)..], " \"");
        for (wt.copied) |f| {
            if (std.mem.eql(u8, name, f)) break;
        } else n += 1;
    }
    return n;
}

/// What the branch changed against its base (committed or not), as a patch,
/// with the files git does not track yet listed after it.
pub fn diff(a: Allocator, io: Io, env: ?*const std.process.Environ.Map, wt: types.Worktree) Out {
    const mb = git(a, io, env, wt.path, &.{ "merge-base", wt.base, "HEAD" });
    const from = if (mb.ok) mb.text else wt.base_commit;
    const stat = git(a, io, env, wt.path, &.{ "diff", "--stat", from });
    const patch = git(a, io, env, wt.path, &.{ "diff", from });
    if (!patch.ok) return patch;
    const untracked = git(a, io, env, wt.path, &.{ "ls-files", "--others", "--exclude-standard" });
    var out: std.ArrayList(u8) = .empty;
    out.print(a, "Branch {s} against {s} (from {s}), committed and not:\n\n{s}\n", .{ wt.branch, wt.base, from[0..@min(from.len, 12)], if (stat.text.len > 0) stat.text else "(no changes to tracked files)" }) catch {};
    if (untracked.ok and untracked.text.len > 0) out.print(a, "\nNew files git does not track yet (not in the patch):\n{s}\n", .{untracked.text}) catch {};
    out.print(a, "\n{s}\n", .{patch.text}) catch {};
    return .{ .ok = true, .text = out.items };
}

/// Merges the base into the branch, in the worktree. Conflicts stay there
/// (`conflicts`: their files), for the chat's agent to resolve.
pub fn update(a: Allocator, io: Io, env: ?*const std.process.Environ.Map, wt: types.Worktree) struct { ok: bool, text: []const u8, conflicts: []const u8 = "" } {
    const r = git(a, io, env, wt.path, &.{ "merge", "--no-edit", wt.base });
    if (r.ok) return .{ .ok = true, .text = if (std.mem.indexOf(u8, r.text, "Already up to date") != null) "Already up to date with the base." else std.fmt.allocPrint(a, "Merged {s} into the branch.", .{wt.base}) catch "Merged." };
    const u = git(a, io, env, wt.path, &.{ "diff", "--name-only", "--diff-filter=U" });
    if (u.ok and u.text.len > 0) return .{ .ok = false, .text = std.fmt.allocPrint(a, "Conflicts merging {s} into the branch.", .{wt.base}) catch "Conflicts.", .conflicts = u.text };
    return .{ .ok = false, .text = std.fmt.allocPrint(a, "git merge failed: {s}", .{r.text}) catch "git merge failed" };
}

/// Brings the branch into the main checkout: a fast-forward of the base
/// branch, which must be what the main checkout has, with the worktree's
/// work committed.
pub fn merge(a: Allocator, io: Io, env: ?*const std.process.Environ.Map, wt: types.Worktree) Out {
    const cur = git(a, io, env, wt.repo, &.{ "symbolic-ref", "--short", "HEAD" });
    if (!cur.ok or !std.mem.eql(u8, cur.text, wt.base)) return .{ .ok = false, .text = std.fmt.allocPrint(a, "The main checkout is on {s}, not on {s} (the branch this one came from): switch it back first.", .{ if (cur.ok) cur.text else "a detached HEAD", wt.base }) catch "The main checkout is on another branch." };
    if (uncommitted(a, io, env, wt) > 0) return .{ .ok = false, .text = "The worktree has changes not committed: ask the agent to commit them (or commit them there yourself), then merge." };
    const r = git(a, io, env, wt.repo, &.{ "merge", "--ff-only", wt.branch });
    if (r.ok) return .{ .ok = true, .text = std.fmt.allocPrint(a, "Merged {s} into {s} (a fast-forward).", .{ wt.branch, wt.base }) catch "Merged." };
    if (std.mem.indexOf(u8, r.text, "Not possible to fast-forward") != null or std.mem.indexOf(u8, r.text, "not possible to fast-forward") != null or std.mem.indexOf(u8, r.text, "Diverging") != null)
        return .{ .ok = false, .text = std.fmt.allocPrint(a, "{s} moved on since: Update from base first (the agent resolves any conflict in its worktree), then merge.", .{wt.base}) catch "Update from base first." };
    return .{ .ok = false, .text = std.fmt.allocPrint(a, "git merge failed in the main checkout: {s}", .{r.text}) catch "git merge failed" };
}

/// Removes the worktree when nothing would be lost (all its work committed:
/// what was copied in does not count); its branch stays.
pub fn removeIfClean(a: Allocator, io: Io, env: ?*const std.process.Environ.Map, wt: types.Worktree) Out {
    const left = uncommitted(a, io, env, wt);
    if (left > 0) return .{ .ok = false, .text = std.fmt.allocPrint(a, "{d} file(s) not committed: the worktree stays", .{left}) catch "it has work not committed" };
    return git(a, io, env, wt.repo, &.{ "worktree", "remove", "--force", wt.path });
}

/// The chat of `wt` is deleted: its work not committed is saved first (a
/// commit on its branch; if that fails, as a hook may make it, a stash
/// entry), what was copied in left out; then the worktree goes. Its branch
/// stays. The folder stays only if nothing could save the work.
pub fn saveAndRemove(a: Allocator, io: Io, env: ?*const std.process.Environ.Map, wt: types.Worktree, chat: u32) Out {
    var saved: []const u8 = "";
    if (uncommitted(a, io, env, wt) > 0) {
        // everything but the copied files (a .env never goes into git)
        var spec: std.ArrayList([]const u8) = .empty;
        spec.append(a, ".") catch {};
        for (wt.copied) |f| spec.append(a, std.fmt.allocPrint(a, ":(exclude){s}", .{f}) catch continue) catch {};
        const msg = std.fmt.allocPrint(a, "Work not committed when chat {d} was deleted (Agent Studio)", .{chat}) catch "Work not committed when its chat was deleted";
        var add_args: std.ArrayList([]const u8) = .empty;
        add_args.appendSlice(a, &.{ "add", "-A", "--" }) catch {};
        add_args.appendSlice(a, spec.items) catch {};
        const added = git(a, io, env, wt.path, add_args.items);
        const committed = added.ok and git(a, io, env, wt.path, &.{ "commit", "-q", "-m", msg }).ok;
        if (committed) {
            saved = std.fmt.allocPrint(a, "its work was committed on {s}", .{wt.branch}) catch "committed";
        } else {
            _ = git(a, io, env, wt.path, &.{ "reset", "-q" });
            var stash_args: std.ArrayList([]const u8) = .empty;
            stash_args.appendSlice(a, &.{ "stash", "push", "-u", "-m", msg, "--" }) catch {};
            stash_args.appendSlice(a, spec.items) catch {};
            const stashed = git(a, io, env, wt.path, stash_args.items);
            if (!stashed.ok) return .{ .ok = false, .text = std.fmt.allocPrint(a, "its work could not be saved (commit and stash failed: {s}): the worktree stays at {s}", .{ stashed.text, wt.path }) catch "the worktree stays" };
            saved = "its work was stashed (git stash list)";
        }
        if (uncommitted(a, io, env, wt) > 0) return .{ .ok = false, .text = std.fmt.allocPrint(a, "{s}, but files are left: the worktree stays at {s}", .{ saved, wt.path }) catch "the worktree stays" };
    }
    const rm = git(a, io, env, wt.repo, &.{ "worktree", "remove", "--force", wt.path });
    if (!rm.ok) return .{ .ok = false, .text = std.fmt.allocPrint(a, "{s}; the folder could not be removed: {s}", .{ if (saved.len > 0) saved else "nothing to save", rm.text }) catch "the folder stays" };
    return .{ .ok = true, .text = std.fmt.allocPrint(a, "removed{s}{s}", .{ if (saved.len > 0) "; " else "", saved }) catch "removed" };
}

/// Removes the worktree and its branch (merged or not).
pub fn discard(a: Allocator, io: Io, env: ?*const std.process.Environ.Map, wt: types.Worktree) Out {
    const rm = git(a, io, env, wt.repo, &.{ "worktree", "remove", "--force", wt.path });
    if (!rm.ok) {
        // gone already (removed by hand): only git's record of it is left
        _ = git(a, io, env, wt.repo, &.{ "worktree", "prune" });
        if (Io.Dir.cwd().access(io, wt.path, .{})) |_| {
            return .{ .ok = false, .text = std.fmt.allocPrint(a, "The worktree could not be removed (a program may have a file of it open): {s}", .{rm.text}) catch "The worktree could not be removed." };
        } else |_| {}
    }
    const br = git(a, io, env, wt.repo, &.{ "branch", "-D", wt.branch });
    return .{ .ok = true, .text = if (br.ok) std.fmt.allocPrint(a, "Removed the worktree and the branch {s}.", .{wt.branch}) catch "Removed." else "Removed the worktree (its branch was gone already)." };
}

fn normSep(a: Allocator, p: []const u8) []const u8 {
    if (@import("builtin").os.tag != .windows) return p;
    const out = a.dupe(u8, p) catch return p;
    for (out) |*ch| {
        if (ch.* == '/') ch.* = '\\';
    }
    return out;
}

/// `path` relative to `base` ("" when it is base, or not inside it).
fn relativeTo(a: Allocator, base: []const u8, path: []const u8) []const u8 {
    const b = std.mem.trimEnd(u8, base, "/\\");
    const p = std.mem.trimEnd(u8, path, "/\\");
    const windows = @import("builtin").os.tag == .windows;
    const same = if (windows) std.ascii.eqlIgnoreCase(b, p) else std.mem.eql(u8, b, p);
    if (same or p.len <= b.len + 1) return "";
    const head = p[0..b.len];
    const inside = if (windows) std.ascii.eqlIgnoreCase(head, b) else std.mem.eql(u8, head, b);
    if (!inside or (p[b.len] != '/' and p[b.len] != '\\')) return "";
    return a.dupe(u8, p[b.len + 1 ..]) catch "";
}

test "branch names" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("agent/chat-12-fix-the-login-page", branchName(a, 12, "Fix the login page!"));
    try std.testing.expectEqualStrings("agent/chat-3", branchName(a, 3, "New chat"));
    try std.testing.expectEqualStrings("agent/chat-4", branchName(a, 4, "???"));
    try std.testing.expectEqualStrings("sub/dir", relativeTo(a, "/r/repo", "/r/repo/sub/dir"));
    try std.testing.expectEqualStrings("", relativeTo(a, "/r/repo", "/r/repo"));
    try std.testing.expectEqualStrings("", relativeTo(a, "/r/repo", "/r/other"));
}
