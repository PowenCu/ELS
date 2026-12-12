//! ELS — Elba Language Server.
//!
//! A stdio JSON-RPC (LSP) server that reuses the Elba compiler frontend
//! (lexer/parser/typechecker) from the `elba` package. It provides
//! diagnostics, hover, completion, go-to-definition, and document symbols
//! for `.elba` files in VS Code and other LSP clients.
//!
//! Transport: Content-Length framed JSON-RPC 2.0 over stdin/stdout.
//! All logging goes to stderr so stdout stays clean for the protocol.

const std = @import("std");
const frontend = @import("elba_frontend");

const Lexer = frontend.Lexer;
const Parser = frontend.Parser;
const ErrorReporter = frontend.ErrorReporter;
const typechecker = frontend.typechecker;
const Type = frontend.Type;
const Expr = frontend.Expr;
const Stmt = frontend.Stmt;

// ---------------------------------------------------------------------------
// Small utilities
// ---------------------------------------------------------------------------

fn log(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("[els] " ++ fmt ++ "\n", args);
}

const Position = struct { line: u32, character: u32 };
const Range = struct { start: Position, end: Position };

/// Convert a byte offset in `source` to an LSP position (0-based line,
/// UTF-16 code-unit column). Elba sources are treated as bytes; columns
/// count UTF-16 units so non-ASCII text stays aligned with the client.
fn offsetToPosition(source: []const u8, offset: usize) Position {
    var line: u32 = 0;
    var col: u32 = 0;
    var i: usize = 0;
    const limit = @min(offset, source.len);
    while (i < limit) {
        const c = source[i];
        if (c == '\n') {
            line += 1;
            col = 0;
            i += 1;
        } else if (c < 0x80) {
            col += 1;
            i += 1;
        } else {
            // Count one UTF-16 unit per leading byte of a multi-byte
            // sequence (surrogate pairs count as two units).
            const seq_len = utf8SeqLen(c);
            if (seq_len == 4) col += 2 else col += 1;
            i += @min(seq_len, limit - i);
        }
    }
    return .{ .line = line, .character = col };
}

fn utf8SeqLen(b: u8) usize {
    if (b < 0x80) return 1;
    if (b < 0xC0) return 1;
    if (b < 0xE0) return 2;
    if (b < 0xF0) return 3;
    return 4;
}

/// Convert an LSP position back to a byte offset in `source`.
fn positionToOffset(source: []const u8, pos: Position) usize {
    var line: u32 = 0;
    var col: u32 = 0;
    var i: usize = 0;
    while (i < source.len) {
        if (line == pos.line and col >= pos.character) break;
        const c = source[i];
        if (c == '\n') {
            if (line == pos.line) break;
            line += 1;
            col = 0;
            i += 1;
        } else if (c < 0x80) {
            col += 1;
            i += 1;
        } else {
            const seq_len = utf8SeqLen(c);
            col += if (seq_len == 4) 2 else 1;
            i += @min(seq_len, source.len - i);
        }
    }
    return i;
}

fn rangeFromLoc(source: []const u8, loc: frontend.Token.Loc) Range {
    return .{
        .start = offsetToPosition(source, loc.start),
        .end = offsetToPosition(source, loc.end),
    };
}

fn typeToStringAlloc(allocator: std.mem.Allocator, typ: Type) ![]u8 {
    var buf: [1024]u8 = undefined;
    const s = typeToString(typ, &buf);
    return allocator.dupe(u8, s);
}

fn typeToString(typ: Type, buf: []u8) []const u8 {
    switch (typ) {
        .int => return "int",
        .float => return "float",
        .string => return "str",
        .bool => return "bool",
        .unit => return "unit",
        .unknown => return "unknown",
        .user_type => |name| return std.fmt.bufPrint(buf, "{s}", .{name}) catch name,
        .generic_param => |name| return std.fmt.bufPrint(buf, "{s}", .{name}) catch name,
        .generic_instance => |inst| {
            var offset: usize = 0;
            const base = std.fmt.bufPrint(buf[offset..], "{s}<", .{inst.base_type}) catch return inst.base_type;
            offset += base.len;
            for (inst.type_args, 0..) |arg, idx| {
                if (idx > 0) {
                    const comma = std.fmt.bufPrint(buf[offset..], ", ", .{}) catch return inst.base_type;
                    offset += comma.len;
                }
                var tmp: [256]u8 = undefined;
                const arg_str = typeToString(arg, &tmp);
                const copied = std.fmt.bufPrint(buf[offset..], "{s}", .{arg_str}) catch return inst.base_type;
                offset += copied.len;
            }
            const close = std.fmt.bufPrint(buf[offset..], ">", .{}) catch return inst.base_type;
            offset += close.len;
            return buf[0..offset];
        },
        .array => |elem| {
            var tmp: [256]u8 = undefined;
            const elem_str = typeToString(elem.*, &tmp);
            return std.fmt.bufPrint(buf, "[]{s}", .{elem_str}) catch "[]?";
        },
        .optional => |inner| {
            var tmp: [256]u8 = undefined;
            const inner_str = typeToString(inner.*, &tmp);
            return std.fmt.bufPrint(buf, "{s}?", .{inner_str}) catch "?";
        },
        .union_type => |types| {
            var offset: usize = 0;
            for (types, 0..) |t, idx| {
                if (idx > 0) {
                    const pipe = std.fmt.bufPrint(buf[offset..], " | ", .{}) catch return "union";
                    offset += pipe.len;
                }
                var tmp: [256]u8 = undefined;
                const t_str = typeToString(t, &tmp);
                const copied = std.fmt.bufPrint(buf[offset..], "{s}", .{t_str}) catch return "union";
                offset += copied.len;
            }
            return buf[0..offset];
        },
        .function => |ft| {
            var offset: usize = 0;
            const start = std.fmt.bufPrint(buf[offset..], "fn(", .{}) catch return "fn(...)";
            offset += start.len;
            for (ft.parameter_types, 0..) |pt, idx| {
                if (idx > 0) {
                    const comma = std.fmt.bufPrint(buf[offset..], ", ", .{}) catch return "fn(...)";
                    offset += comma.len;
                }
                var tmp: [256]u8 = undefined;
                const pt_str = typeToString(pt, &tmp);
                const copied = std.fmt.bufPrint(buf[offset..], "{s}", .{pt_str}) catch return "fn(...)";
                offset += copied.len;
            }
            var tmp: [256]u8 = undefined;
            const ret_str = typeToString(ft.return_type.*, &tmp);
            const end = std.fmt.bufPrint(buf[offset..], ") -> {s}", .{ret_str}) catch return "fn(...)";
            offset += end.len;
            return buf[0..offset];
        },
        .result => |rt| {
            var offset: usize = 0;
            const start = std.fmt.bufPrint(buf[offset..], "Result<", .{}) catch return "Result<...>";
            offset += start.len;
            var tmp: [256]u8 = undefined;
            const ok_str = typeToString(rt.ok_type.*, &tmp);
            const ok_part = std.fmt.bufPrint(buf[offset..], "{s}", .{ok_str}) catch return "Result<...>";
            offset += ok_part.len;
            const sep = std.fmt.bufPrint(buf[offset..], ", ", .{}) catch return "Result<...>";
            offset += sep.len;
            var tmp2: [256]u8 = undefined;
            const err_str = typeToString(rt.err_type.*, &tmp2);
            const err_part = std.fmt.bufPrint(buf[offset..], "{s}", .{err_str}) catch return "Result<...>";
            offset += err_part.len;
            const end = std.fmt.bufPrint(buf[offset..], ">", .{}) catch return "Result<...>";
            offset += end.len;
            return buf[0..offset];
        },
        .future => |inner| {
            var tmp: [256]u8 = undefined;
            const inner_str = typeToString(inner.*, &tmp);
            return std.fmt.bufPrint(buf, "Future<{s}>", .{inner_str}) catch "Future<...>";
        },
    }
}

// ---------------------------------------------------------------------------
// Collecting error reporter (replaces the printing ErrorReporter)
// ---------------------------------------------------------------------------

const CollectedError = struct {
    message: []u8,
    loc: frontend.Token.Loc,
};

const CollectingReporter = struct {
    source: []const u8,
    allocator: std.mem.Allocator,
    errors: std.ArrayList(CollectedError),

    fn init(allocator: std.mem.Allocator, source: []const u8) CollectingReporter {
        return .{
            .source = source,
            .allocator = allocator,
            .errors = std.ArrayList(CollectedError).initCapacity(allocator, 0) catch unreachable,
        };
    }

    fn deinit(self: *CollectingReporter) void {
        for (self.errors.items) |e| self.allocator.free(e.message);
        self.errors.deinit(self.allocator);
    }

    fn add(self: *CollectingReporter, message: []const u8, loc: frontend.Token.Loc) void {
        const duped = self.allocator.dupe(u8, message) catch return;
        self.errors.append(self.allocator, .{ .message = duped, .loc = loc }) catch {
            self.allocator.free(duped);
        };
    }
};

// The parser expects a *const ErrorReporter. We cannot easily swap its
// implementation, so diagnostics collection uses a shim: we run the parser
// with a real ErrorReporter whose output is captured by redirecting stderr
// is fragile. Instead, ELS drives the lexer/parser directly and records
// errors from the returned error values plus a token scan. For precise
// parse-error ranges we re-lex and locate the offending token.

// ---------------------------------------------------------------------------
// Document store
// ---------------------------------------------------------------------------

const Document = struct {
    uri: []u8,
    text: []u8,
    version: i64,
};

const Server = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    documents: std.StringHashMap(*Document),
    shutdown_requested: bool = false,
    initialized: bool = false,

    fn init(allocator: std.mem.Allocator, io: std.Io) Server {
        return .{
            .allocator = allocator,
            .io = io,
            .documents = std.StringHashMap(*Document).init(allocator),
        };
    }

    fn deinit(self: *Server) void {
        var it = self.documents.valueIterator();
        while (it.next()) |doc_ptr| {
            self.allocator.free(doc_ptr.*.uri);
            self.allocator.free(doc_ptr.*.text);
            self.allocator.destroy(doc_ptr.*);
        }
        self.documents.deinit();
    }

    fn getDocument(self: *Server, uri: []const u8) ?*Document {
        return self.documents.get(uri);
    }

    fn upsertDocument(self: *Server, uri: []const u8, text: []const u8, version: i64) !*Document {
        if (self.documents.get(uri)) |existing| {
            const new_text = try self.allocator.dupe(u8, text);
            self.allocator.free(existing.text);
            existing.text = new_text;
            existing.version = version;
            return existing;
        }
        const doc = try self.allocator.create(Document);
        errdefer self.allocator.destroy(doc);
        doc.* = .{
            .uri = try self.allocator.dupe(u8, uri),
            .text = try self.allocator.dupe(u8, text),
            .version = version,
        };
        try self.documents.put(doc.uri, doc);
        return doc;
    }

    fn removeDocument(self: *Server, uri: []const u8) void {
        if (self.documents.fetchRemove(uri)) |kv| {
            self.allocator.free(kv.value.uri);
            self.allocator.free(kv.value.text);
            self.allocator.destroy(kv.value);
        }
    }
};

// ---------------------------------------------------------------------------
// Analysis: parse + typecheck a document, collecting diagnostics and symbols
// ---------------------------------------------------------------------------

const SymbolKind = enum { variable, function, struct_, field, method, type_alias, parameter };

const DeclSymbol = struct {
    name: []const u8,
    kind: SymbolKind,
    loc: frontend.Token.Loc,
    detail: []u8,
    uri: []const u8,
    doc: []u8 = "",
    /// Owning struct name for fields/methods (for member completion).
    parent: ?[]const u8 = null,
    /// Parameter names/types for functions/methods (signature help).
    params: []const ParamInfo = &.{},
    return_type: ?[]const u8 = null,

    const ParamInfo = struct {
        name: []const u8,
        typ: []u8,
    };
};

const Analysis = struct {
    allocator: std.mem.Allocator,
    source: []const u8,
    uri: []const u8,
    statements: []Stmt,
    diagnostics: []Diagnostic,
    symbols: []DeclSymbol,
    type_env: *typechecker.TypeEnvironment,
    parse_ok: bool,

    const Diagnostic = struct {
        range: Range,
        severity: u32, // 1=error, 2=warning, 3=information, 4=hint
        message: []u8,
        source: []const u8 = "els",
        code: ?[]const u8 = null,
    };

    fn deinit(self: *Analysis) void {
        self.allocator.free(self.statements);
        for (self.diagnostics) |d| self.allocator.free(d.message);
        self.allocator.free(self.diagnostics);
        for (self.symbols) |s| {
            self.allocator.free(s.detail);
            if (s.doc.len > 0) self.allocator.free(s.doc);
            for (s.params) |p| self.allocator.free(p.typ);
            if (s.params.len > 0) self.allocator.free(s.params);
            if (s.return_type) |r| self.allocator.free(r);
        }
        self.allocator.free(self.symbols);
        self.type_env.deinit();
        self.allocator.destroy(self.type_env);
    }
};

fn uriToPath(allocator: std.mem.Allocator, uri: []const u8) ![]u8 {
    // file:///C:/path/to/file.elba -> C:/path/to/file.elba
    // file:///home/user/file.elba  -> /home/user/file.elba
    const prefix = "file://";
    if (!std.mem.startsWith(u8, uri, prefix)) return allocator.dupe(u8, uri);
    var rest = uri[prefix.len..];
    // Strip authority (usually empty) up to the next '/'.
    if (rest.len > 0 and rest[0] != '/') {
        if (std.mem.indexOfScalar(u8, rest, '/')) |slash| rest = rest[slash..];
    }
    // Percent-decode minimal (%20 etc.)
    var out = try std.ArrayList(u8).initCapacity(allocator, rest.len);
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < rest.len) {
        if (rest[i] == '%' and i + 2 < rest.len) {
            const hex = rest[i + 1 .. i + 3];
            if (std.fmt.parseInt(u8, hex, 16)) |byte| {
                try out.append(allocator, byte);
                i += 3;
                continue;
            } else |_| {}
        }
        try out.append(allocator, rest[i]);
        i += 1;
    }
    var result = try out.toOwnedSlice(allocator);
    // Windows: /C:/... -> C:/...
    if (@import("builtin").os.tag == .windows and result.len > 2 and result[0] == '/' and result[2] == ':') {
        const trimmed = try allocator.dupe(u8, result[1..]);
        allocator.free(result);
        result = trimmed;
    }
    return result;
}

fn pathToUri(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    var out = try std.ArrayList(u8).initCapacity(allocator, path.len + 16);
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "file://");
    if (@import("builtin").os.tag == .windows) {
        // file:///C:/...
        try out.append(allocator, '/');
    }
    for (path) |c| {
        switch (c) {
            ' ', '%', '#', '?', '\\' => {
                const hex = "0123456789ABCDEF";
                try out.append(allocator, '%');
                try out.append(allocator, hex[c >> 4]);
                try out.append(allocator, hex[c & 0xF]);
            },
            else => try out.append(allocator, c),
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Find the byte offset of the first occurrence of `name` as a whole word
/// at or after `from`. Used to locate declaration names (the AST does not
/// carry spans, so we recover them from the source text).
fn findNameLoc(source: []const u8, name: []const u8, from: usize) ?frontend.Token.Loc {
    var i = from;
    while (i + name.len <= source.len) {
        if (std.mem.eql(u8, source[i .. i + name.len], name)) {
            const before_ok = i == 0 or !isIdentByte(source[i - 1]);
            const after_idx = i + name.len;
            const after_ok = after_idx >= source.len or !isIdentByte(source[after_idx]);
            if (before_ok and after_ok) {
                return .{ .start = i, .end = after_idx };
            }
        }
        i += 1;
    }
    return null;
}

fn isIdentByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// Collects typechecker diagnostic messages via the frontend sink.
/// The sink callback receives a stack-buffer message; we dupe it.
const DiagCollector = struct {
    allocator: std.mem.Allocator,
    messages: std.ArrayList([]u8),
    spans: std.ArrayList(frontend.ast.Span),

    fn init(allocator: std.mem.Allocator) DiagCollector {
        return .{
            .allocator = allocator,
            .messages = std.ArrayList([]u8).initCapacity(allocator, 0) catch unreachable,
            .spans = std.ArrayList(frontend.ast.Span).initCapacity(allocator, 0) catch unreachable,
        };
    }

    fn deinit(self: *DiagCollector) void {
        for (self.messages.items) |m| self.allocator.free(m);
        self.messages.deinit(self.allocator);
        self.spans.deinit(self.allocator);
    }

    fn sink(message: []const u8, span: frontend.ast.Span) void {
        const self: *DiagCollector = @ptrCast(@alignCast(current_collector.?));
        const trimmed = std.mem.trimEnd(u8, message, "\n");
        const duped = self.allocator.dupe(u8, trimmed) catch return;
        self.messages.append(self.allocator, duped) catch {
            self.allocator.free(duped);
            return;
        };
        self.spans.append(self.allocator, span) catch {};
    }
};

var current_collector: ?*DiagCollector = null;

/// Diagnostic range: prefer the typechecker's span when present,
/// otherwise fall back to the statement-name heuristic.
fn diagRangeFor(source: []const u8, stmt: *const Stmt, span: frontend.ast.Span) Range {
    if (span.end > span.start and span.end <= source.len) {
        return rangeFromLoc(source, .{ .start = span.start, .end = span.end });
    }
    return rangeFromLoc(source, findTypeErrorLoc(source, stmt));
}

fn cleanDiagMessage(msg: []const u8) []const u8 {
    // Strip the "Type error: " prefix for a cleaner editor message.
    const prefix = "Type error: ";
    if (std.mem.startsWith(u8, msg, prefix)) return msg[prefix.len..];
    return msg;
}

fn diagCodeForMessage(msg: []const u8) []const u8 {
    if (std.mem.indexOf(u8, msg, "Undefined variable") != null) return "undefined-variable";
    if (std.mem.indexOf(u8, msg, "Cannot mutate const") != null) return "const-mutation";
    if (std.mem.indexOf(u8, msg, "declared as") != null and std.mem.indexOf(u8, msg, "initialized with") != null) return "type-mismatch";
    if (std.mem.indexOf(u8, msg, "declared to return") != null) return "return-type-mismatch";
    if (std.mem.indexOf(u8, msg, "not exhaustive") != null) return "non-exhaustive-match";
    if (std.mem.indexOf(u8, msg, "unreachable") != null) return "unreachable-arm";
    if (std.mem.indexOf(u8, msg, "must be bool") != null) return "condition-type";
    if (std.mem.indexOf(u8, msg, "Cannot compare") != null) return "comparison-type";
    if (std.mem.indexOf(u8, msg, "Cannot perform arithmetic") != null) return "arithmetic-type";
    if (std.mem.indexOf(u8, msg, "only valid inside") != null) return "invalid-context";
    if (std.mem.indexOf(u8, msg, "only top-level") != null) return "function-value";
    return "type-error";
}

fn analyzeDocument(allocator: std.mem.Allocator, io: std.Io, uri: []const u8, source: []const u8) !Analysis {
    var diagnostics = try std.ArrayList(Analysis.Diagnostic).initCapacity(allocator, 0);
    errdefer {
        for (diagnostics.items) |d| allocator.free(d.message);
        diagnostics.deinit(allocator);
    }

    // --- Lexical scan for invalid characters / unterminated strings ---
    {
        var lexer = Lexer.init(source);
        while (true) {
            const tok = lexer.next();
            if (tok.tag == .eof) break;
            if (tok.tag == .invalid) {
                const text = source[tok.loc.start..tok.loc.end];
                const msg = try std.fmt.allocPrint(allocator, "Unexpected character: '{s}'", .{text});
                try diagnostics.append(allocator, .{
                    .range = rangeFromLoc(source, tok.loc),
                    .severity = 1,
                    .message = msg,
                });
            } else if (tok.tag == .unterminated_string) {
                const msg = try allocator.dupe(u8, "Unterminated string literal");
                try diagnostics.append(allocator, .{
                    .range = rangeFromLoc(source, tok.loc),
                    .severity = 1,
                    .message = msg,
                });
            }
        }
    }

    // --- Parse ---
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const ast_alloc = arena.allocator();

    const reporter = ErrorReporter.init(source, uri);
    var lexer = Lexer.init(source);
    var parser = Parser.init(ast_alloc, &lexer, source, &reporter) catch {
        // Parser init only fails on OOM; report a generic diagnostic.
        const msg = try allocator.dupe(u8, "Internal error: failed to initialize parser");
        try diagnostics.append(allocator, .{
            .range = .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 0, .character = 1 } },
            .severity = 1,
            .message = msg,
        });
        return .{
            .allocator = allocator,
            .source = source,
            .uri = uri,
            .statements = &.{},
            .diagnostics = try diagnostics.toOwnedSlice(allocator),
            .symbols = &.{},
            .type_env = try makeTypeEnv(allocator),
            .parse_ok = false,
        };
    };

    var statements = try std.ArrayList(Stmt).initCapacity(ast_alloc, 0);
    var parse_ok = true;
    while (true) {
        const stmt = parser.parseStmt() catch |err| {
            parse_ok = false;
            // Best-effort location: the parser's current token.
            const loc = parser.current.loc;
            const msg_text: []const u8 = switch (err) {
                error.UnexpectedToken => "Unexpected token",
                error.InvalidCharacter => "Invalid character",
                error.Overflow => "Integer literal overflow",
                error.OutOfMemory => "Out of memory",
            };
            const msg = try allocator.dupe(u8, msg_text);
            try diagnostics.append(allocator, .{
                .range = rangeFromLoc(source, loc),
                .severity = 1,
                .message = msg,
            });
            break;
        };
        if (stmt) |s| {
            try statements.append(ast_alloc, s);
        } else break;
    }

    const owned_statements = try statements.toOwnedSlice(ast_alloc);
    // Copy statements out of the arena into allocator-owned storage so the
    // Analysis outlives the arena. We keep the arena alive by leaking it
    // into the allocator (documents are short-lived in the server; the
    // arena is freed when the Analysis is dropped via a finalizer below).
    // Simpler approach: keep statements in arena memory and store the arena
    // pointer in the Analysis via a wrapper. For now, duplicate the slice
    // header array (AST nodes themselves stay in arena memory owned by a
    // leaked arena that is reclaimed on server shutdown).
    const statements_copy = try allocator.dupe(Stmt, owned_statements);

    // --- Type check (only when parse succeeded) ---
    // Collect ALL errors: continue past failures so the editor shows every
    // problem at once. Precise messages come from the typechecker sink.
    const type_env = try makeTypeEnv(allocator);
    if (parse_ok) {
        var collector = DiagCollector.init(allocator);
        defer collector.deinit();
        current_collector = &collector;
        frontend.typechecker.diagnostic_sink = DiagCollector.sink;
        defer {
            frontend.typechecker.diagnostic_sink = null;
            current_collector = null;
        }

        // Expand imports best-effort so imported names resolve.
        const expanded = expandImports(allocator, io, uri, statements_copy) catch statements_copy;
        for (expanded) |*stmt| {
            const before = collector.messages.items.len;
            const result = typechecker.checkStmt(stmt, type_env);
            if (result) |_| {
                // Success: surface any messages emitted along the way.
                var idx = before;
                while (idx < collector.messages.items.len) : (idx += 1) {
                    const raw = collector.messages.items[idx];
                    const msg = try allocator.dupe(u8, cleanDiagMessage(raw));
                    try diagnostics.append(allocator, .{
                        .range = diagRangeFor(source, stmt, collector.spans.items[idx]),
                        .severity = 1,
                        .message = msg,
                        .code = diagCodeForMessage(raw),
                    });
                }
            } else |err| {
                if (err == error.OutOfMemory) {
                    const msg = try allocator.dupe(u8, "Out of memory during type checking");
                    try diagnostics.append(allocator, .{
                        .range = rangeFromLoc(source, findTypeErrorLoc(source, stmt)),
                        .severity = 1,
                        .message = msg,
                        .code = "out-of-memory",
                    });
                    break;
                }
                // Failure: emit every message collected for this statement.
                if (collector.messages.items.len == before) {
                    const fallback: []const u8 = switch (err) {
                        error.UndefinedVariable => "Undefined variable",
                        else => "Type error",
                    };
                    const msg = try allocator.dupe(u8, fallback);
                    try diagnostics.append(allocator, .{
                        .range = rangeFromLoc(source, findTypeErrorLoc(source, stmt)),
                        .severity = 1,
                        .message = msg,
                        .code = if (err == error.UndefinedVariable) "undefined-variable" else "type-error",
                    });
                } else {
                    var idx = before;
                    while (idx < collector.messages.items.len) : (idx += 1) {
                        const raw = collector.messages.items[idx];
                        const msg = try allocator.dupe(u8, cleanDiagMessage(raw));
                        try diagnostics.append(allocator, .{
                            .range = diagRangeFor(source, stmt, collector.spans.items[idx]),
                            .severity = 1,
                            .message = msg,
                            .code = diagCodeForMessage(raw),
                        });
                    }
                }
                // Continue to the next statement to collect more errors.
            }
        }
    }

    // --- Symbols ---
    var symbols = try std.ArrayList(DeclSymbol).initCapacity(allocator, 0);
    errdefer {
        for (symbols.items) |s| allocator.free(s.detail);
        symbols.deinit(allocator);
    }
    try collectSymbols(allocator, source, uri, statements_copy, &symbols);

    return .{
        .allocator = allocator,
        .source = source,
        .uri = uri,
        .statements = statements_copy,
        .diagnostics = try diagnostics.toOwnedSlice(allocator),
        .symbols = try symbols.toOwnedSlice(allocator),
        .type_env = type_env,
        .parse_ok = parse_ok,
    };
}

fn makeTypeEnv(allocator: std.mem.Allocator) !*typechecker.TypeEnvironment {
    const env = try allocator.create(typechecker.TypeEnvironment);
    errdefer allocator.destroy(env);
    env.* = typechecker.TypeEnvironment.init(allocator);
    try typechecker.registerBuiltins(env);
    return env;
}

fn findTypeErrorLoc(source: []const u8, stmt: *const Stmt) frontend.Token.Loc {
    // Heuristic: find the declared name for decl statements, else the
    // first identifier in the statement text. This gives a reasonable
    // squiggle even though the typechecker does not report spans.
    const name: ?[]const u8 = switch (stmt.*) {
        .const_decl => |d| d.name,
        .let_decl => |d| d.name,
        .fn_decl => |d| d.name,
        .struct_decl => |d| d.name,
        .type_alias => |d| d.name,
        else => null,
    };
    if (name) |n| {
        if (findNameLoc(source, n, 0)) |loc| return loc;
    }
    // Fallback: first identifier token in the file.
    var lexer = Lexer.init(source);
    while (true) {
        const tok = lexer.next();
        if (tok.tag == .eof) break;
        if (tok.tag == .identifier) return tok.loc;
    }
    return .{ .start = 0, .end = @min(1, source.len) };
}

fn expandImports(allocator: std.mem.Allocator, io: std.Io, uri: []const u8, statements: []const Stmt) ![]Stmt {
    const path = try uriToPath(allocator, uri);
    defer allocator.free(path);
    const source_dir = std.fs.path.dirname(path) orelse ".";
    var out = try std.ArrayList(Stmt).initCapacity(allocator, statements.len);
    errdefer out.deinit(allocator);
    for (statements) |stmt| {
        if (stmt != .import_stmt) {
            try out.append(allocator, stmt);
            continue;
        }
        const import = stmt.import_stmt;
        const full_path = try std.fs.path.join(allocator, &.{ source_dir, import.module_path });
        defer allocator.free(full_path);
        // NOTE: module_source must NOT be freed here — the parsed AST
        // borrows slices of it (names, string literals). The server uses
        // an arena allocator, so leaking per-analysis is reclaimed at exit.
        const module_source = readFileAlloc(allocator, io, full_path) catch continue;
        const reporter = ErrorReporter.init(module_source, import.module_path);
        var lexer = Lexer.init(module_source);
        var parser = Parser.init(allocator, &lexer, module_source, &reporter) catch continue;
        while (parser.parseStmt() catch null) |module_stmt| {
            const selected = blk: {
                if (import.imports == null) break :blk true;
                const stmt_name: ?[]const u8 = switch (module_stmt) {
                    .fn_decl => |d| d.name,
                    .const_decl => |d| d.name,
                    .let_decl => |d| d.name,
                    .struct_decl => |d| d.name,
                    .type_alias => |d| d.name,
                    else => null,
                };
                if (stmt_name) |n| {
                    for (import.imports.?) |want| {
                        if (std.mem.eql(u8, n, want)) break :blk true;
                    }
                }
                break :blk false;
            };
            if (selected) try out.append(allocator, module_stmt);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn readFileAlloc(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var reader = file.reader(io, &buf);
    return reader.interface.allocRemaining(allocator, .limited(1024 * 1024));
}

/// Extract the doc comment block immediately preceding `offset`:
/// consecutive `//` lines directly above (allowing blank-line separation
/// of at most the comment block itself). Returns owned text (may be empty).
fn docCommentBefore(allocator: std.mem.Allocator, source: []const u8, offset: usize) ![]u8 {
    // Walk backwards line by line collecting `//` comment lines.
    var lines = try std.ArrayList([]const u8).initCapacity(allocator, 0);
    defer lines.deinit(allocator);
    var end = offset;
    // Skip back to start of the line containing offset.
    while (end > 0 and source[end - 1] != '\n') end -= 1;
    var cursor = end;
    while (cursor > 0) {
        // Find start of previous line.
        var line_start = cursor - 1;
        while (line_start > 0 and source[line_start - 1] != '\n') line_start -= 1;
        const line = std.mem.trim(u8, source[line_start .. cursor - 1], " \t\r");
        if (!std.mem.startsWith(u8, line, "//")) break;
        var text = line[2..];
        if (text.len > 0 and text[0] == ' ') text = text[1..];
        try lines.append(allocator, text);
        cursor = line_start;
        if (cursor == 0) break;
    }
    if (lines.items.len == 0) return allocator.dupe(u8, "");
    var out = try std.ArrayList(u8).initCapacity(allocator, 128);
    errdefer out.deinit(allocator);
    // Lines were collected bottom-up; emit top-down.
    var i: usize = lines.items.len;
    while (i > 0) {
        i -= 1;
        if (out.items.len > 0) try out.append(allocator, '\n');
        try out.appendSlice(allocator, lines.items[i]);
    }
    return out.toOwnedSlice(allocator);
}

fn makeParams(allocator: std.mem.Allocator, parameters: []const Stmt.Parameter) ![]DeclSymbol.ParamInfo {
    if (parameters.len == 0) return &.{};
    const params = try allocator.alloc(DeclSymbol.ParamInfo, parameters.len);
    errdefer allocator.free(params);
    for (parameters, 0..) |param, i| {
        params[i] = .{ .name = param.name, .typ = try typeToStringAlloc(allocator, param.typ) };
    }
    return params;
}

fn collectSymbols(
    allocator: std.mem.Allocator,
    source: []const u8,
    uri: []const u8,
    statements: []const Stmt,
    out: *std.ArrayList(DeclSymbol),
) !void {
    var search_from: usize = 0;
    for (statements) |stmt| {
        switch (stmt) {
            .const_decl => |d| {
                const loc = findNameLoc(source, d.name, search_from) orelse continue;
                search_from = loc.end;
                const detail = if (d.type_annotation) |t| try typeToStringAlloc(allocator, t) else try allocator.dupe(u8, "var");
                const doc = try docCommentBefore(allocator, source, loc.start);
                try out.append(allocator, .{ .name = d.name, .kind = .variable, .loc = loc, .detail = detail, .uri = uri, .doc = doc });
            },
            .let_decl => |d| {
                const loc = findNameLoc(source, d.name, search_from) orelse continue;
                search_from = loc.end;
                const detail = if (d.type_annotation) |t| try typeToStringAlloc(allocator, t) else try allocator.dupe(u8, "var");
                const doc = try docCommentBefore(allocator, source, loc.start);
                try out.append(allocator, .{ .name = d.name, .kind = .variable, .loc = loc, .detail = detail, .uri = uri, .doc = doc });
            },
            .fn_decl => |d| {
                const loc = findNameLoc(source, d.name, search_from) orelse continue;
                search_from = loc.end;
                const detail = try fnSignatureString(allocator, d);
                const doc = try docCommentBefore(allocator, source, loc.start);
                const params = try makeParams(allocator, d.parameters);
                const ret = try typeToStringAlloc(allocator, d.return_type);
                try out.append(allocator, .{ .name = d.name, .kind = .function, .loc = loc, .detail = detail, .uri = uri, .doc = doc, .params = params, .return_type = ret });
                // Parameters as symbols (for outline completeness)
                for (d.parameters) |param| {
                    if (findNameLoc(source, param.name, loc.end)) |ploc| {
                        const pdetail = try typeToStringAlloc(allocator, param.typ);
                        try out.append(allocator, .{ .name = param.name, .kind = .parameter, .loc = ploc, .detail = pdetail, .uri = uri });
                    }
                }
            },
            .struct_decl => |d| {
                const loc = findNameLoc(source, d.name, search_from) orelse continue;
                search_from = loc.end;
                const detail = try allocator.dupe(u8, "struct");
                const doc = try docCommentBefore(allocator, source, loc.start);
                try out.append(allocator, .{ .name = d.name, .kind = .struct_, .loc = loc, .detail = detail, .uri = uri, .doc = doc });
                for (d.fields) |field| {
                    if (findNameLoc(source, field.name, loc.end)) |floc| {
                        const fdetail = try typeToStringAlloc(allocator, field.typ);
                        const fdoc = try docCommentBefore(allocator, source, floc.start);
                        try out.append(allocator, .{ .name = field.name, .kind = .field, .loc = floc, .detail = fdetail, .uri = uri, .doc = fdoc, .parent = d.name });
                    }
                }
                for (d.methods) |method| {
                    if (findNameLoc(source, method.name, loc.end)) |mloc| {
                        const mdetail = try methodSignatureString(allocator, method);
                        const mdoc = try docCommentBefore(allocator, source, mloc.start);
                        const mparams = try makeParams(allocator, method.parameters);
                        const mret = try typeToStringAlloc(allocator, method.return_type);
                        try out.append(allocator, .{ .name = method.name, .kind = .method, .loc = mloc, .detail = mdetail, .uri = uri, .doc = mdoc, .parent = d.name, .params = mparams, .return_type = mret });
                    }
                }
            },
            .type_alias => |d| {
                const loc = findNameLoc(source, d.name, search_from) orelse continue;
                search_from = loc.end;
                const detail = try typeToStringAlloc(allocator, d.target_type);
                const doc = try docCommentBefore(allocator, source, loc.start);
                try out.append(allocator, .{ .name = d.name, .kind = .type_alias, .loc = loc, .detail = detail, .uri = uri, .doc = doc });
            },
            else => {},
        }
    }
}

fn fnSignatureString(allocator: std.mem.Allocator, decl: Stmt.FnDecl) ![]u8 {
    var out = try std.ArrayList(u8).initCapacity(allocator, 64);
    errdefer out.deinit(allocator);
    if (decl.is_async) try out.appendSlice(allocator, "async ");
    try out.appendSlice(allocator, "fn ");
    try out.appendSlice(allocator, decl.name);
    if (decl.type_params.len > 0) {
        try out.append(allocator, '<');
        for (decl.type_params, 0..) |tp, i| {
            if (i > 0) try out.appendSlice(allocator, ", ");
            try out.appendSlice(allocator, tp);
        }
        try out.append(allocator, '>');
    }
    try out.append(allocator, '(');
    for (decl.parameters, 0..) |param, i| {
        if (i > 0) try out.appendSlice(allocator, ", ");
        const t = try typeToStringAlloc(allocator, param.typ);
        defer allocator.free(t);
        try out.appendSlice(allocator, param.name);
        try out.appendSlice(allocator, ": ");
        try out.appendSlice(allocator, t);
    }
    try out.append(allocator, ')');
    const ret = try typeToStringAlloc(allocator, decl.return_type);
    defer allocator.free(ret);
    try out.appendSlice(allocator, " -> ");
    try out.appendSlice(allocator, ret);
    return out.toOwnedSlice(allocator);
}

fn methodSignatureString(allocator: std.mem.Allocator, method: Stmt.MethodDecl) ![]u8 {
    var out = try std.ArrayList(u8).initCapacity(allocator, 64);
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "fn ");
    try out.appendSlice(allocator, method.name);
    try out.append(allocator, '(');
    for (method.parameters, 0..) |param, i| {
        if (i > 0) try out.appendSlice(allocator, ", ");
        const t = try typeToStringAlloc(allocator, param.typ);
        defer allocator.free(t);
        try out.appendSlice(allocator, param.name);
        try out.appendSlice(allocator, ": ");
        try out.appendSlice(allocator, t);
    }
    try out.append(allocator, ')');
    const ret = try typeToStringAlloc(allocator, method.return_type);
    defer allocator.free(ret);
    try out.appendSlice(allocator, " -> ");
    try out.appendSlice(allocator, ret);
    return out.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// JSON-RPC transport
// ---------------------------------------------------------------------------

const RpcMessage = struct {
    body: []u8,
};

fn readMessage(allocator: std.mem.Allocator, reader: *std.Io.Reader) !?[]u8 {
    var content_length: ?usize = null;
    while (true) {
        const line = reader.takeDelimiter('\n') catch |err| {
            if (err == error.ReadFailed) return null;
            return err;
        } orelse return null;
        const trimmed = std.mem.trimEnd(u8, line, "\r");
        if (trimmed.len == 0) break;
        if (std.mem.startsWith(u8, trimmed, "Content-Length:")) {
            const num = std.mem.trim(u8, trimmed["Content-Length:".len..], " \t");
            content_length = std.fmt.parseInt(usize, num, 10) catch null;
        }
        // Ignore Content-Type and other headers.
    }
    const len = content_length orelse return error.InvalidMessage;
    const body = try allocator.alloc(u8, len);
    errdefer allocator.free(body);
    try reader.readSliceAll(body);
    return body;
}

fn writeMessage(writer: *std.Io.Writer, body: []const u8) !void {
    try writer.print("Content-Length: {d}\r\n\r\n", .{body.len});
    try writer.writeAll(body);
    try writer.flush();
}

fn jsonEscape(writer: *std.Io.Writer, s: []const u8) !void {
    try writer.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => {
                if (c < 0x20) {
                    try writer.print("\\u{x:0>4}", .{c});
                } else {
                    try writer.writeByte(c);
                }
            },
        }
    }
    try writer.writeByte('"');
}

fn writeJsonString(writer: *std.Io.Writer, s: []const u8) !void {
    try jsonEscape(writer, s);
}

// ---------------------------------------------------------------------------
// LSP handlers
// ---------------------------------------------------------------------------

fn sendResponse(server: *Server, writer: *std.Io.Writer, id_json: []const u8, result_json: []const u8) !void {
    var buf = try std.ArrayList(u8).initCapacity(server.allocator, 256);
    defer buf.deinit(server.allocator);
    try buf.appendSlice(server.allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
    try buf.appendSlice(server.allocator, id_json);
    try buf.appendSlice(server.allocator, ",\"result\":");
    try buf.appendSlice(server.allocator, result_json);
    try buf.appendSlice(server.allocator, "}");
    try writeMessage(writer, buf.items);
}

fn sendError(server: *Server, writer: *std.Io.Writer, id_json: []const u8, code: i64, message: []const u8) !void {
    var buf = try std.ArrayList(u8).initCapacity(server.allocator, 256);
    defer buf.deinit(server.allocator);
    try buf.appendSlice(server.allocator, "{\"jsonrpc\":\"2.0\",\"id\":");
    try buf.appendSlice(server.allocator, id_json);
    try buf.print(server.allocator, ",\"error\":{{\"code\":{d},\"message\":", .{code});
    {
        var msg_writer: std.Io.Writer.Allocating = .init(server.allocator);
        defer msg_writer.deinit();
        try jsonEscape(&msg_writer.writer, message);
        try msg_writer.writer.flush();
        try buf.appendSlice(server.allocator, msg_writer.writer.buffered());
    }
    try buf.appendSlice(server.allocator, "}}");
    try writeMessage(writer, buf.items);
}

fn sendNotification(server: *Server, writer: *std.Io.Writer, method: []const u8, params_json: []const u8) !void {
    var buf = try std.ArrayList(u8).initCapacity(server.allocator, 256);
    defer buf.deinit(server.allocator);
    try buf.appendSlice(server.allocator, "{\"jsonrpc\":\"2.0\",\"method\":");
    {
        var mw: std.Io.Writer.Allocating = .init(server.allocator);
        defer mw.deinit();
        try jsonEscape(&mw.writer, method);
        try mw.writer.flush();
        try buf.appendSlice(server.allocator, mw.writer.buffered());
    }
    try buf.appendSlice(server.allocator, ",\"params\":");
    try buf.appendSlice(server.allocator, params_json);
    try buf.appendSlice(server.allocator, "}");
    try writeMessage(writer, buf.items);
}

fn publishDiagnostics(server: *Server, writer: *std.Io.Writer, uri: []const u8, diagnostics: []const Analysis.Diagnostic) !void {
    var buf = try std.ArrayList(u8).initCapacity(server.allocator, 512);
    defer buf.deinit(server.allocator);
    var w: std.Io.Writer.Allocating = .init(server.allocator);
    defer w.deinit();
    try w.writer.writeAll("{\"uri\":");
    try jsonEscape(&w.writer, uri);
    try w.writer.writeAll(",\"diagnostics\":[");
    for (diagnostics, 0..) |d, i| {
        if (i > 0) try w.writer.writeAll(",");
        try w.writer.print("{{\"range\":{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}},\"severity\":{d},\"message\":", .{
            d.range.start.line, d.range.start.character, d.range.end.line, d.range.end.character, d.severity,
        });
        try jsonEscape(&w.writer, d.message);
        try w.writer.writeAll(",\"source\":\"els\"");
        if (d.code) |code| {
            try w.writer.writeAll(",\"code\":");
            try jsonEscape(&w.writer, code);
        }
        try w.writer.writeAll("}");
    }
    try w.writer.writeAll("]}");
    try w.writer.flush();
    try buf.appendSlice(server.allocator, w.writer.buffered());
    try sendNotification(server, writer, "textDocument/publishDiagnostics", buf.items);
}

fn getStringField(obj: std.json.Value, key: []const u8) ?[]const u8 {
    if (obj != .object) return null;
    const v = obj.object.get(key) orelse return null;
    if (v == .string) return v.string;
    return null;
}

fn getObjectField(obj: std.json.Value, key: []const u8) ?std.json.Value {
    if (obj != .object) return null;
    return obj.object.get(key);
}

fn getIntField(obj: std.json.Value, key: []const u8) ?i64 {
    if (obj != .object) return null;
    const v = obj.object.get(key) orelse return null;
    return switch (v) {
        .integer => |n| n,
        .float => |f| @intFromFloat(f),
        else => null,
    };
}

fn getPosition(obj: std.json.Value) ?Position {
    const pos = getObjectField(obj, "position") orelse return null;
    const line = getIntField(pos, "line") orelse return null;
    const character = getIntField(pos, "character") orelse return null;
    if (line < 0 or character < 0) return null;
    return .{ .line = @intCast(line), .character = @intCast(character) };
}

fn handleInitialize(server: *Server, writer: *std.Io.Writer, id_json: []const u8) !void {
    const result =
        \\{"capabilities":{"textDocumentSync":1,"hoverProvider":true,"completionProvider":{"triggerCharacters":[".",":","<","|"],"resolveProvider":false},"definitionProvider":true,"documentSymbolProvider":true,"signatureHelpProvider":{"triggerCharacters":["(",","]},"referencesProvider":true,"renameProvider":true,"documentFormattingProvider":true,"inlayHintProvider":true,"codeActionProvider":true},"serverInfo":{"name":"els","version":"0.3.0"}}
    ;
    try sendResponse(server, writer, id_json, result);
}

fn reanalyzeAndPublish(server: *Server, writer: *std.Io.Writer, doc: *Document) !void {
    const analysis = analyzeDocument(server.allocator, server.io, doc.uri, doc.text) catch |err| {
        log("analysis failed for {s}: {s}", .{ doc.uri, @errorName(err) });
        return;
    };
    defer {
        var a = analysis;
        a.deinit();
    }
    try publishDiagnostics(server, writer, doc.uri, analysis.diagnostics);
}

fn handleDidOpen(server: *Server, writer: *std.Io.Writer, params: std.json.Value) !void {
    const td = getObjectField(params, "textDocument") orelse return;
    const uri = getStringField(td, "uri") orelse return;
    const text = getStringField(td, "text") orelse return;
    const version = getIntField(td, "version") orelse 0;
    const doc = try server.upsertDocument(uri, text, version);
    try reanalyzeAndPublish(server, writer, doc);
}

fn handleDidChange(server: *Server, writer: *std.Io.Writer, params: std.json.Value) !void {
    const td = getObjectField(params, "textDocument") orelse return;
    const uri = getStringField(td, "uri") orelse return;
    const version = getIntField(td, "version") orelse 0;
    const changes = getObjectField(params, "contentChanges") orelse return;
    if (changes != .array or changes.array.items.len == 0) return;
    // Full sync (kind=1): last change carries the whole document.
    const last = changes.array.items[changes.array.items.len - 1];
    const text = getStringField(last, "text") orelse return;
    const doc = try server.upsertDocument(uri, text, version);
    try reanalyzeAndPublish(server, writer, doc);
}

fn handleDidClose(server: *Server, writer: *std.Io.Writer, params: std.json.Value) !void {
    const td = getObjectField(params, "textDocument") orelse return;
    const uri = getStringField(td, "uri") orelse return;
    server.removeDocument(uri);
    // Clear diagnostics for the closed document.
    try publishDiagnostics(server, writer, uri, &.{});
}

fn handleDidSave(server: *Server, writer: *std.Io.Writer, params: std.json.Value) !void {
    const td = getObjectField(params, "textDocument") orelse return;
    const uri = getStringField(td, "uri") orelse return;
    if (server.getDocument(uri)) |doc| {
        try reanalyzeAndPublish(server, writer, doc);
    }
}

fn wordAtOffset(source: []const u8, offset: usize) ?struct { text: []const u8, loc: frontend.Token.Loc } {
    if (offset > source.len) return null;
    var start = offset;
    while (start > 0 and isIdentByte(source[start - 1])) start -= 1;
    var end = offset;
    while (end < source.len and isIdentByte(source[end])) end += 1;
    if (start == end) return null;
    // Expand to include the full word when the cursor is inside it.
    return .{ .text = source[start..end], .loc = .{ .start = start, .end = end } };
}

fn handleHover(server: *Server, writer: *std.Io.Writer, id_json: []const u8, params: std.json.Value) !void {
    const td = getObjectField(params, "textDocument") orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const uri = getStringField(td, "uri") orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const pos = getPosition(params) orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const doc = server.getDocument(uri) orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const offset = positionToOffset(doc.text, pos);
    const word = wordAtOffset(doc.text, offset) orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };

    const analysis = analyzeDocument(server.allocator, server.io, doc.uri, doc.text) catch {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    defer {
        var a = analysis;
        a.deinit();
    }

    // Find a matching symbol. Prefer the declaration nearest the cursor
    // (locals shadow globals); fall back to the first match.
    var hover_text: ?[]u8 = null;
    var best_sym: ?DeclSymbol = null;
    for (analysis.symbols) |sym| {
        if (std.mem.eql(u8, sym.name, word.text)) {
            if (best_sym == null or sym.loc.start < word.loc.start) {
                // Prefer a declaration before the use site.
                if (sym.loc.start <= word.loc.start) best_sym = sym;
            }
            if (best_sym == null) best_sym = sym;
        }
    }
    if (best_sym) |sym| {
        hover_text = try formatHover(server.allocator, sym);
    }
    if (hover_text == null) {
        // Builtin?
        if (builtinInfo(word.text)) |info| {
            hover_text = try std.fmt.allocPrint(server.allocator, "```elba\n{s}\n```\n\n{s}", .{ info.sig, info.doc });
        }
    }
    if (hover_text == null) {
        // Variable type from the type environment?
        if (analysis.type_env.get(word.text)) |info| {
            const t = try typeToStringAlloc(server.allocator, info.typ);
            defer server.allocator.free(t);
            hover_text = try std.fmt.allocPrint(server.allocator, "```elba\n{s}: {s}\n```", .{ word.text, t });
        }
    }
    if (hover_text == null) {
        try sendResponse(server, writer, id_json, "null");
        return;
    }
    defer server.allocator.free(hover_text.?);

    var buf = try std.ArrayList(u8).initCapacity(server.allocator, 256);
    defer buf.deinit(server.allocator);
    var w: std.Io.Writer.Allocating = .init(server.allocator);
    defer w.deinit();
    try w.writer.writeAll("{\"contents\":{\"kind\":\"markdown\",\"value\":");
    try jsonEscape(&w.writer, hover_text.?);
    try w.writer.writeAll("},\"range\":");
    try w.writer.print("{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}}", .{
        offsetToPosition(doc.text, word.loc.start).line,
        offsetToPosition(doc.text, word.loc.start).character,
        offsetToPosition(doc.text, word.loc.end).line,
        offsetToPosition(doc.text, word.loc.end).character,
    });
    try w.writer.writeAll("}");
    try w.writer.flush();
    try buf.appendSlice(server.allocator, w.writer.buffered());
    try sendResponse(server, writer, id_json, buf.items);
}

const BuiltinInfo = struct {
    name: []const u8,
    sig: []const u8,
    doc: []const u8,
    params: []const []const u8,
};

const builtin_table = [_]BuiltinInfo{
    .{ .name = "print", .sig = "fn print(value) -> unit", .doc = "Print a value without a trailing newline.", .params = &.{"value"} },
    .{ .name = "println", .sig = "fn println(value) -> unit", .doc = "Print a value followed by a newline.", .params = &.{"value"} },
    .{ .name = "str_len", .sig = "fn str_len(str) -> int", .doc = "Length of a string in bytes.", .params = &.{"s"} },
    .{ .name = "str_concat", .sig = "fn str_concat(str, str) -> str", .doc = "Concatenate two strings.", .params = &.{ "a", "b" } },
    .{ .name = "str_substring", .sig = "fn str_substring(str, int, int) -> str", .doc = "Substring [start, end); end is exclusive. Bounds-checked.", .params = &.{ "s", "start", "end" } },
    .{ .name = "str_char_at", .sig = "fn str_char_at(str, int) -> str", .doc = "One-character string at byte index i (same as s[i]). Bounds-checked.", .params = &.{ "s", "i" } },
    .{ .name = "str_byte_at", .sig = "fn str_byte_at(str, int) -> int", .doc = "Byte value (0-255) at byte index i. Bounds-checked.", .params = &.{ "s", "i" } },
    .{ .name = "str_from_byte", .sig = "fn str_from_byte(int) -> str", .doc = "One-byte string from a value in 0-255.", .params = &.{"b"} },
    .{ .name = "str_split", .sig = "fn str_split(str, str) -> []str", .doc = "Split on a delimiter string (must be non-empty).", .params = &.{ "s", "delim" } },
    .{ .name = "str_trim", .sig = "fn str_trim(str) -> str", .doc = "Trim leading and trailing whitespace.", .params = &.{"s"} },
    .{ .name = "str_contains", .sig = "fn str_contains(str, str) -> bool", .doc = "Whether s contains needle as a substring.", .params = &.{ "s", "needle" } },
    .{ .name = "read_line", .sig = "fn read_line() -> str", .doc = "Read one line from stdin (without newline); empty at EOF.", .params = &.{} },
    .{ .name = "get_args", .sig = "fn get_args() -> []str", .doc = "Program arguments after the script path.", .params = &.{} },
    .{ .name = "read_file", .sig = "fn read_file(str) -> str", .doc = "Read an entire file (relative to the working directory). Runtime error if missing.", .params = &.{"path"} },
    .{ .name = "write_file", .sig = "fn write_file(str, str) -> unit", .doc = "Create/truncate a file and write content.", .params = &.{ "path", "content" } },
    .{ .name = "file_exists", .sig = "fn file_exists(str) -> bool", .doc = "Whether a file exists at the path.", .params = &.{"path"} },
    .{ .name = "exit", .sig = "fn exit(int) -> unit", .doc = "Terminate the program with the given status code.", .params = &.{"code"} },
    .{ .name = "assert", .sig = "fn assert(bool, str) -> unit", .doc = "Fail with message when the condition is false.", .params = &.{ "condition", "message" } },
    .{ .name = "run_command", .sig = "fn run_command(str) -> int", .doc = "Run a shell command (cmd /c or /bin/sh -c) with inherited stdio; returns exit code, -1 on spawn failure.", .params = &.{"command"} },
    .{ .name = "str_to_int", .sig = "fn str_to_int(str) -> int", .doc = "Parse an integer; the whole input must be consumed.", .params = &.{"s"} },
    .{ .name = "str_to_float", .sig = "fn str_to_float(str) -> float", .doc = "Parse a float; the whole input must be consumed.", .params = &.{"s"} },
    .{ .name = "int_to_str", .sig = "fn int_to_str(int) -> str", .doc = "Format an integer as a string.", .params = &.{"n"} },
    .{ .name = "float_to_str", .sig = "fn float_to_str(float) -> str", .doc = "Format a float as a string.", .params = &.{"n"} },
    .{ .name = "bool_to_str", .sig = "fn bool_to_str(bool) -> str", .doc = "Format a bool as \"true\"/\"false\".", .params = &.{"b"} },
    .{ .name = "int_to_float", .sig = "fn int_to_float(int) -> float", .doc = "Convert int to float.", .params = &.{"n"} },
    .{ .name = "float_to_int", .sig = "fn float_to_int(float) -> int", .doc = "Truncate a float toward zero to int.", .params = &.{"n"} },
    .{ .name = "abs", .sig = "fn abs(T) -> T", .doc = "Absolute value (int or float).", .params = &.{"x"} },
    .{ .name = "min", .sig = "fn min(T, T) -> T", .doc = "Smaller of two numeric values.", .params = &.{ "a", "b" } },
    .{ .name = "max", .sig = "fn max(T, T) -> T", .doc = "Larger of two numeric values.", .params = &.{ "a", "b" } },
    .{ .name = "sqrt", .sig = "fn sqrt(float) -> float", .doc = "Square root.", .params = &.{"x"} },
    .{ .name = "floor", .sig = "fn floor(float) -> float", .doc = "Largest integer <= x, as float.", .params = &.{"x"} },
    .{ .name = "ceil", .sig = "fn ceil(float) -> float", .doc = "Smallest integer >= x, as float.", .params = &.{"x"} },
    .{ .name = "array_len", .sig = "fn array_len([]T) -> int", .doc = "Length of an array.", .params = &.{"arr"} },
    .{ .name = "array_push", .sig = "fn array_push([]T, T) -> []T", .doc = "New array with value appended (functional).", .params = &.{ "arr", "value" } },
    .{ .name = "array_pop", .sig = "fn array_pop([]T) -> []T", .doc = "New array without the last element. Rejects empty arrays.", .params = &.{"arr"} },
    .{ .name = "array_slice", .sig = "fn array_slice([]T, int, int) -> []T", .doc = "Slice [start, end); end is exclusive.", .params = &.{ "arr", "start", "end" } },
    .{ .name = "ok", .sig = "fn ok(T) -> Result<T, E>", .doc = "Build a successful Result value.", .params = &.{"payload"} },
    .{ .name = "err", .sig = "fn err(E) -> Result<T, E>", .doc = "Build a failed Result value.", .params = &.{"payload"} },
};

fn builtinInfo(name: []const u8) ?BuiltinInfo {
    for (builtin_table) |row| {
        if (std.mem.eql(u8, row.name, name)) return row;
    }
    return null;
}

fn builtinSignature(name: []const u8) ?[]const u8 {
    const info = builtinInfo(name) orelse return null;
    return info.sig;
}

/// Format rich markdown hover for a declaration symbol.
fn formatHover(allocator: std.mem.Allocator, sym: DeclSymbol) ![]u8 {
    var out = try std.ArrayList(u8).initCapacity(allocator, 256);
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "```elba\n");
    switch (sym.kind) {
        .function, .method => {
            try out.appendSlice(allocator, sym.detail);
        },
        .variable => {
            try out.appendSlice(allocator, sym.name);
            try out.appendSlice(allocator, ": ");
            try out.appendSlice(allocator, sym.detail);
        },
        .parameter => {
            try out.appendSlice(allocator, sym.name);
            try out.appendSlice(allocator, ": ");
            try out.appendSlice(allocator, sym.detail);
        },
        .field => {
            if (sym.parent) |parent| {
                try out.appendSlice(allocator, parent);
                try out.append(allocator, '.');
            }
            try out.appendSlice(allocator, sym.name);
            try out.appendSlice(allocator, ": ");
            try out.appendSlice(allocator, sym.detail);
        },
        .struct_ => {
            try out.appendSlice(allocator, "struct ");
            try out.appendSlice(allocator, sym.name);
        },
        .type_alias => {
            try out.appendSlice(allocator, "type ");
            try out.appendSlice(allocator, sym.name);
            try out.appendSlice(allocator, " = ");
            try out.appendSlice(allocator, sym.detail);
        },
    }
    try out.appendSlice(allocator, "\n```");
    if (sym.doc.len > 0) {
        try out.appendSlice(allocator, "\n\n");
        try out.appendSlice(allocator, sym.doc);
    }
    return out.toOwnedSlice(allocator);
}

fn handleCompletion(server: *Server, writer: *std.Io.Writer, id_json: []const u8, params: std.json.Value) !void {
    const td = getObjectField(params, "textDocument") orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const uri = getStringField(td, "uri") orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const pos = getPosition(params) orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const doc = server.getDocument(uri) orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const offset = positionToOffset(doc.text, pos);

    const analysis = analyzeDocument(server.allocator, server.io, doc.uri, doc.text) catch {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    defer {
        var a = analysis;
        a.deinit();
    }

    var buf = try std.ArrayList(u8).initCapacity(server.allocator, 1024);
    defer buf.deinit(server.allocator);
    var w: std.Io.Writer.Allocating = .init(server.allocator);
    defer w.deinit();
    try w.writer.writeAll("{\"isIncomplete\":false,\"items\":[");

    var first = true;
    const addItem = struct {
        fn add(out: *std.Io.Writer, label: []const u8, kind: u32, detail: []const u8, documentation: ?[]const u8, insert_text: ?[]const u8, is_first: *bool) !void {
            if (!is_first.*) try out.writeAll(",");
            is_first.* = false;
            try out.print("{{\"label\":", .{});
            try jsonEscape(out, label);
            try out.print(",\"kind\":{d},\"detail\":", .{kind});
            try jsonEscape(out, detail);
            if (documentation) |d| {
                if (d.len > 0) {
                    try out.writeAll(",\"documentation\":{\"kind\":\"markdown\",\"value\":");
                    try jsonEscape(out, d);
                    try out.writeAll("}");
                }
            }
            if (insert_text) |it| {
                try out.writeAll(",\"insertText\":");
                try jsonEscape(out, it);
                try out.writeAll(",\"insertTextFormat\":2");
            }
            try out.writeAll("}");
        }
    }.add;

    const ctx = completionContext(doc.text, offset);

    switch (ctx) {
        .member => |receiver| {
            // Member completion: fields/methods of the receiver's type.
            const recv_type = receiverType(server.allocator, &analysis, receiver);
            defer if (recv_type) |t| server.allocator.free(t);
            var offered_any = false;
            if (recv_type) |rt| {
                const base = baseTypeName(rt);
                for (analysis.symbols) |sym| {
                    if (sym.parent) |parent| {
                        if (std.mem.eql(u8, parent, base)) {
                            const kind: u32 = if (sym.kind == .method) 2 else 5;
                            try addItem(&w.writer, sym.name, kind, sym.detail, if (sym.doc.len > 0) sym.doc else null, null, &first);
                            offered_any = true;
                        }
                    }
                }
            }
            if (!offered_any) {
                // Fallback: all fields/methods in the document.
                for (analysis.symbols) |sym| {
                    if (sym.kind == .field or sym.kind == .method) {
                        try addItem(&w.writer, sym.name, if (sym.kind == .method) @as(u32, 2) else 5, sym.detail, if (sym.doc.len > 0) sym.doc else null, null, &first);
                    }
                }
            }
        },
        .type_position => {
            const type_names = [_][]const u8{ "int", "float", "str", "bool", "unit", "Result", "Future" };
            for (type_names) |tn| {
                try addItem(&w.writer, tn, 25, "type", null, null, &first);
            }
            for (analysis.symbols) |sym| {
                if (sym.kind == .struct_ or sym.kind == .type_alias) {
                    try addItem(&w.writer, sym.name, 25, sym.detail, if (sym.doc.len > 0) sym.doc else null, null, &first);
                }
            }
        },
        .import_path => {
            // Offer .elba files relative to the current document.
            const files = listElbaFiles(server.allocator, server.io, doc.uri) catch &.{};
            defer if (files.len > 0) {
                for (files) |f| server.allocator.free(f);
                server.allocator.free(files);
            };
            for (files) |f| {
                try addItem(&w.writer, f, 17, "module", null, null, &first);
            }
            // Always offer the stdlib modules.
            const std_mods = [_][]const u8{ "std/collections.elba", "std/char.elba", "std/string.elba", "std/sort.elba", "std/path.elba", "std/io.elba", "std/os.elba", "std/random.elba", "std/math.elba" };
            for (std_mods) |m| {
                try addItem(&w.writer, m, 17, "std module", null, null, &first);
            }
        },
        .expression => {
            // Keywords
            const keywords = [_][]const u8{ "const", "let", "fn", "struct", "type", "take", "from", "if", "else", "while", "for", "in", "match", "return", "break", "continue", "async", "await", "is", "not", "as", "true", "false", "null" };
            for (keywords) |kw| {
                try addItem(&w.writer, kw, 14, "keyword", null, null, &first);
            }
            // Builtins with documentation
            for (builtin_table) |info| {
                try addItem(&w.writer, info.name, 3, info.sig, info.doc, null, &first);
            }
            // Document symbols (variables, functions, structs, aliases, params)
            for (analysis.symbols) |sym| {
                const kind: u32 = switch (sym.kind) {
                    .variable => 6,
                    .function => 3,
                    .struct_ => 23,
                    .field => 5,
                    .method => 2,
                    .type_alias => 26,
                    .parameter => 6,
                };
                const doc_text: ?[]const u8 = if (sym.doc.len > 0) sym.doc else null;
                try addItem(&w.writer, sym.name, kind, sym.detail, doc_text, null, &first);
            }
            // Snippets
            const snippets = [_]struct { label: []const u8, body: []const u8, detail: []const u8 }{
                .{ .label = "fn", .body = "fn ${1:name}(${2:params}) -> ${3:Type} {\n\t$0\n}", .detail = "Function declaration" },
                .{ .label = "struct", .body = "struct ${1:Name} {\n\t${2:field}: ${3:Type};\n}", .detail = "Struct declaration" },
                .{ .label = "if", .body = "if ${1:condition} {\n\t$0\n}", .detail = "If expression" },
                .{ .label = "while", .body = "while ${1:condition} {\n\t$0\n}", .detail = "While loop" },
                .{ .label = "for", .body = "for ${1:item} in ${2:items} {\n\t$0\n}", .detail = "For loop" },
                .{ .label = "match", .body = "match ${1:expr} {\n\t${2:pattern} => ${3:body},\n\t_ => ${4:default},\n}", .detail = "Match expression" },
                .{ .label = "println", .body = "println(${1:value});", .detail = "Print line" },
            };
            for (snippets) |sn| {
                try addItem(&w.writer, sn.label, 15, sn.detail, null, sn.body, &first);
            }
        },
    }

    try w.writer.writeAll("]}");
    try w.writer.flush();
    try buf.appendSlice(server.allocator, w.writer.buffered());
    try sendResponse(server, writer, id_json, buf.items);
}

const CompletionContext = union(enum) {
    expression,
    member: []const u8,
    type_position,
    import_path,
};

fn completionContext(source: []const u8, offset: usize) CompletionContext {
    const before = source[0..@min(offset, source.len)];
    const trimmed = std.mem.trimEnd(u8, before, " \t");

    // Import path: inside a string after `take "` or `from "`.
    if (std.mem.lastIndexOf(u8, trimmed, "\"")) |quote| {
        const line_start = std.mem.lastIndexOfScalar(u8, trimmed[0..quote], '\n') orelse 0;
        const line_prefix = trimmed[line_start..quote];
        if (std.mem.indexOf(u8, line_prefix, "take") != null or std.mem.indexOf(u8, line_prefix, "from") != null) {
            // Ensure no closing quote between the opening quote and cursor.
            const after_quote = trimmed[quote + 1 ..];
            if (std.mem.indexOfScalar(u8, after_quote, '"') == null) {
                return .import_path;
            }
        }
    }

    // Member: ends with `.` or `.<partial-ident>`.
    var i = trimmed.len;
    while (i > 0 and isIdentByte(trimmed[i - 1])) i -= 1;
    if (i > 0 and trimmed[i - 1] == '.') {
        // Receiver is the identifier (or chain) before the dot.
        var r_end = i - 1;
        var r_start = r_end;
        while (r_start > 0 and isIdentByte(trimmed[r_start - 1])) r_start -= 1;
        // Walk back over `.field` segments to the root receiver.
        while (r_start >= 2 and trimmed[r_start - 1] == '.') {
            r_end = r_start - 1;
            r_start = r_end;
            while (r_start > 0 and isIdentByte(trimmed[r_start - 1])) r_start -= 1;
        }
        if (r_start < r_end) {
            return .{ .member = trimmed[r_start..r_end] };
        }
        return .{ .member = "" };
    }

    // Type position: after `:`, `->`, `[`, `<`, `|`, `is `, `as ` on this line.
    const line_start = std.mem.lastIndexOfScalar(u8, trimmed, '\n') orelse 0;
    const line = if (line_start < trimmed.len) trimmed[line_start..] else "";
    const type_markers = [_][]const u8{ ": ", "-> ", "is ", "as ", "(", ",", "[", "<", "|" };
    for (type_markers) |marker| {
        if (std.mem.endsWith(u8, trimmed, marker)) return .type_position;
    }
    // Heuristic: `x: <cursor>` already covered; `fn f(a: <cursor>` covered by ": ".
    _ = line;
    return .expression;
}

fn baseTypeName(type_str: []const u8) []const u8 {
    var s = std.mem.trim(u8, type_str, " \t");
    // Strip array/optional wrappers.
    while (s.len > 0 and (s[0] == '[' or s[s.len - 1] == '?' or s[s.len - 1] == ']')) {
        if (s[0] == '[') {
            // []T -> T (find matching close is overkill; take after "[]")
            if (s.len >= 2 and s[1] == ']') {
                s = s[2..];
                continue;
            }
            break;
        }
        if (s[s.len - 1] == '?') {
            s = s[0 .. s.len - 1];
            continue;
        }
        break;
    }
    // Generic instance: Box<int> -> Box
    if (std.mem.indexOfScalar(u8, s, '<')) |lt| {
        return s[0..lt];
    }
    // Union: take first member.
    if (std.mem.indexOf(u8, s, " | ")) |pipe| {
        return std.mem.trim(u8, s[0..pipe], " \t");
    }
    return s;
}

fn receiverType(allocator: std.mem.Allocator, analysis: *const Analysis, receiver: []const u8) ?[]u8 {
    if (receiver.len == 0) return null;
    // Variable/parameter type from the type environment.
    if (analysis.type_env.get(receiver)) |info| {
        return typeToStringAlloc(allocator, info.typ) catch null;
    }
    // Declared variable with annotation.
    for (analysis.symbols) |sym| {
        if (std.mem.eql(u8, sym.name, receiver) and sym.kind == .variable) {
            return allocator.dupe(u8, sym.detail) catch null;
        }
        if (std.mem.eql(u8, sym.name, receiver) and sym.kind == .parameter) {
            return allocator.dupe(u8, sym.detail) catch null;
        }
    }
    // Struct name itself (e.g. `Vec<int> { ... }` construction context).
    return null;
}

fn listElbaFiles(allocator: std.mem.Allocator, io: std.Io, uri: []const u8) ![][]u8 {
    const path = try uriToPath(allocator, uri);
    defer allocator.free(path);
    const dir_path = std.fs.path.dirname(path) orelse ".";
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var out = try std.ArrayList([]u8).initCapacity(allocator, 0);
    errdefer {
        for (out.items) |f| allocator.free(f);
        out.deinit(allocator);
    }
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".elba")) continue;
        try out.append(allocator, try allocator.dupe(u8, entry.name));
    }
    return out.toOwnedSlice(allocator);
}

fn handleSignatureHelp(server: *Server, writer: *std.Io.Writer, id_json: []const u8, params: std.json.Value) !void {
    const td = getObjectField(params, "textDocument") orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const uri = getStringField(td, "uri") orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const pos = getPosition(params) orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const doc = server.getDocument(uri) orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const offset = positionToOffset(doc.text, pos);

    // Find the innermost unmatched '(' before the cursor and the callee name.
    const before = doc.text[0..@min(offset, doc.text.len)];
    var depth: i32 = 0;
    var open_idx: ?usize = null;
    var i: usize = before.len;
    while (i > 0) {
        i -= 1;
        const c = before[i];
        if (c == ')') {
            depth += 1;
        } else if (c == '(') {
            if (depth == 0) {
                open_idx = i;
                break;
            }
            depth -= 1;
        }
    }
    const open = open_idx orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    // Callee name: identifier (or .method) immediately before '('.
    const name_end = open;
    var name_start = name_end;
    while (name_start > 0 and isIdentByte(before[name_start - 1])) name_start -= 1;
    if (name_start == name_end) {
        try sendResponse(server, writer, id_json, "null");
        return;
    }
    const callee = before[name_start..name_end];
    // Active parameter: count top-level commas between '(' and cursor.
    var active: u32 = 0;
    var nest: i32 = 0;
    for (before[open + 1 ..]) |c| {
        switch (c) {
            '(', '[', '{' => nest += 1,
            ')', ']', '}' => nest -= 1,
            ',' => {
                if (nest == 0) active += 1;
            },
            else => {},
        }
    }

    const analysis = analyzeDocument(server.allocator, server.io, doc.uri, doc.text) catch {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    defer {
        var a = analysis;
        a.deinit();
    }

    // Resolve signature: user function/method first, then builtin.
    var sig_label: ?[]u8 = null;
    var param_labels = try std.ArrayList([]const u8).initCapacity(server.allocator, 0);
    defer param_labels.deinit(server.allocator);
    var doc_text: []const u8 = "";

    for (analysis.symbols) |sym| {
        if ((sym.kind == .function or sym.kind == .method) and std.mem.eql(u8, sym.name, callee)) {
            sig_label = try server.allocator.dupe(u8, sym.detail);
            for (sym.params) |p| {
                const lbl = try std.fmt.allocPrint(server.allocator, "{s}: {s}", .{ p.name, p.typ });
                try param_labels.append(server.allocator, lbl);
            }
            doc_text = sym.doc;
            break;
        }
    }
    if (sig_label == null) {
        if (builtinInfo(callee)) |info| {
            sig_label = try server.allocator.dupe(u8, info.sig);
            for (info.params) |p| {
                try param_labels.append(server.allocator, p);
            }
            doc_text = info.doc;
        }
    }
    const label = sig_label orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    defer server.allocator.free(label);
    // Free param labels that were allocated (user-function branch).
    defer {
        for (param_labels.items) |pl| {
            // Builtin param labels point to static strings; user ones are
            // heap-allocated. Freeing static strings would crash, so only
            // free when they contain ": " (formatted) — heuristic guard:
            // builtin labels never contain ": ".
            if (std.mem.indexOf(u8, pl, ": ") != null) server.allocator.free(pl);
        }
    }

    var buf = try std.ArrayList(u8).initCapacity(server.allocator, 512);
    defer buf.deinit(server.allocator);
    var w: std.Io.Writer.Allocating = .init(server.allocator);
    defer w.deinit();
    try w.writer.writeAll("{\"signatures\":[{\"label\":");
    try jsonEscape(&w.writer, label);
    try w.writer.writeAll(",\"parameters\":[");
    for (param_labels.items, 0..) |pl, idx| {
        if (idx > 0) try w.writer.writeAll(",");
        try w.writer.writeAll("{\"label\":");
        try jsonEscape(&w.writer, pl);
        try w.writer.writeAll("}");
    }
    try w.writer.writeAll("]");
    if (doc_text.len > 0) {
        try w.writer.writeAll(",\"documentation\":{\"kind\":\"markdown\",\"value\":");
        try jsonEscape(&w.writer, doc_text);
        try w.writer.writeAll("}");
    }
    try w.writer.writeAll("}],\"activeSignature\":0,\"activeParameter\":");
    try w.writer.print("{d}", .{active});
    try w.writer.writeAll("}");
    try w.writer.flush();
    try buf.appendSlice(server.allocator, w.writer.buffered());
    try sendResponse(server, writer, id_json, buf.items);
}

fn handleDefinition(server: *Server, writer: *std.Io.Writer, id_json: []const u8, params: std.json.Value) !void {
    const td = getObjectField(params, "textDocument") orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const uri = getStringField(td, "uri") orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const pos = getPosition(params) orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const doc = server.getDocument(uri) orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const offset = positionToOffset(doc.text, pos);
    const word = wordAtOffset(doc.text, offset) orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };

    const analysis = analyzeDocument(server.allocator, server.io, doc.uri, doc.text) catch {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    defer {
        var a = analysis;
        a.deinit();
    }

    for (analysis.symbols) |sym| {
        if (std.mem.eql(u8, sym.name, word.text)) {
            var buf = try std.ArrayList(u8).initCapacity(server.allocator, 256);
            defer buf.deinit(server.allocator);
            var w: std.Io.Writer.Allocating = .init(server.allocator);
            defer w.deinit();
            try w.writer.writeAll("{\"uri\":");
            try jsonEscape(&w.writer, sym.uri);
            const r = rangeFromLoc(doc.text, sym.loc);
            try w.writer.print(",\"range\":{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}}", .{
                r.start.line, r.start.character, r.end.line, r.end.character,
            });
            try w.writer.writeAll("}");
            try w.writer.flush();
            try buf.appendSlice(server.allocator, w.writer.buffered());
            try sendResponse(server, writer, id_json, buf.items);
            return;
        }
    }
    try sendResponse(server, writer, id_json, "null");
}

/// Find all whole-word occurrences of `name` in `source` (skipping strings
/// and comments). Returns byte ranges.
fn findAllWordOccurrences(allocator: std.mem.Allocator, source: []const u8, name: []const u8) ![]frontend.Token.Loc {
    var out = try std.ArrayList(frontend.Token.Loc).initCapacity(allocator, 0);
    errdefer out.deinit(allocator);
    var i: usize = 0;
    var in_string = false;
    var in_comment = false;
    while (i < source.len) {
        const c = source[i];
        if (in_comment) {
            if (c == '\n') in_comment = false;
            i += 1;
            continue;
        }
        if (in_string) {
            if (c == '\\') {
                i += 2;
                continue;
            }
            if (c == '"') in_string = false;
            i += 1;
            continue;
        }
        if (c == '/' and i + 1 < source.len and source[i + 1] == '/') {
            in_comment = true;
            i += 2;
            continue;
        }
        if (c == '"') {
            in_string = true;
            i += 1;
            continue;
        }
        if (i + name.len <= source.len and std.mem.eql(u8, source[i .. i + name.len], name)) {
            const before_ok = i == 0 or !isIdentByte(source[i - 1]);
            const after_idx = i + name.len;
            const after_ok = after_idx >= source.len or !isIdentByte(source[after_idx]);
            if (before_ok and after_ok) {
                try out.append(allocator, .{ .start = i, .end = after_idx });
                i = after_idx;
                continue;
            }
        }
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

fn handleReferences(server: *Server, writer: *std.Io.Writer, id_json: []const u8, params: std.json.Value) !void {
    const td = getObjectField(params, "textDocument") orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const uri = getStringField(td, "uri") orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const pos = getPosition(params) orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const doc = server.getDocument(uri) orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const offset = positionToOffset(doc.text, pos);
    const word = wordAtOffset(doc.text, offset) orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const include_decl = blk: {
        const v = getObjectField(params, "context");
        if (v) |ctx| {
            if (getObjectField(ctx, "includeDeclaration")) |b| {
                if (b == .bool) break :blk b.bool;
            }
        }
        break :blk true;
    };

    const occs = findAllWordOccurrences(server.allocator, doc.text, word.text) catch {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    defer server.allocator.free(occs);

    var buf = try std.ArrayList(u8).initCapacity(server.allocator, 512);
    defer buf.deinit(server.allocator);
    var w: std.Io.Writer.Allocating = .init(server.allocator);
    defer w.deinit();
    try w.writer.writeAll("[");
    var first = true;
    for (occs) |loc| {
        // Optionally skip the declaration occurrence (first match that is
        // a declaration site is approximated by the first occurrence).
        if (!include_decl and loc.start == occs[0].start) continue;
        if (!first) try w.writer.writeAll(",");
        first = false;
        const r = rangeFromLoc(doc.text, loc);
        try w.writer.writeAll("{\"uri\":");
        try jsonEscape(&w.writer, uri);
        try w.writer.print(",\"range\":{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}}", .{
            r.start.line, r.start.character, r.end.line, r.end.character,
        });
        try w.writer.writeAll("}");
    }
    try w.writer.writeAll("]");
    try w.writer.flush();
    try buf.appendSlice(server.allocator, w.writer.buffered());
    try sendResponse(server, writer, id_json, buf.items);
}

fn handleRename(server: *Server, writer: *std.Io.Writer, id_json: []const u8, params: std.json.Value) !void {
    const td = getObjectField(params, "textDocument") orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const uri = getStringField(td, "uri") orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const pos = getPosition(params) orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const new_name = getStringField(params, "newName") orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const doc = server.getDocument(uri) orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const offset = positionToOffset(doc.text, pos);
    const word = wordAtOffset(doc.text, offset) orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    // Validate the new name is a plain identifier.
    if (new_name.len == 0 or !std.ascii.isAlphabetic(new_name[0]) and new_name[0] != '_') {
        try sendResponse(server, writer, id_json, "null");
        return;
    }
    for (new_name) |c| {
        if (!isIdentByte(c)) {
            try sendResponse(server, writer, id_json, "null");
            return;
        }
    }

    const occs = findAllWordOccurrences(server.allocator, doc.text, word.text) catch {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    defer server.allocator.free(occs);

    var buf = try std.ArrayList(u8).initCapacity(server.allocator, 512);
    defer buf.deinit(server.allocator);
    var w: std.Io.Writer.Allocating = .init(server.allocator);
    defer w.deinit();
    try w.writer.writeAll("{\"changes\":{");
    try jsonEscape(&w.writer, uri);
    try w.writer.writeAll(":[");
    for (occs, 0..) |loc, idx| {
        if (idx > 0) try w.writer.writeAll(",");
        const r = rangeFromLoc(doc.text, loc);
        try w.writer.print("{{\"range\":{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}},\"newText\":", .{
            r.start.line, r.start.character, r.end.line, r.end.character,
        });
        try jsonEscape(&w.writer, new_name);
        try w.writer.writeAll("}");
    }
    try w.writer.writeAll("]}}");
    try w.writer.flush();
    try buf.appendSlice(server.allocator, w.writer.buffered());
    try sendResponse(server, writer, id_json, buf.items);
}

fn handleFormatting(server: *Server, writer: *std.Io.Writer, id_json: []const u8, params: std.json.Value) !void {
    const td = getObjectField(params, "textDocument") orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const uri = getStringField(td, "uri") orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const doc = server.getDocument(uri) orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const formatted = formatSource(server.allocator, doc.text) catch {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    defer server.allocator.free(formatted);
    if (std.mem.eql(u8, formatted, doc.text)) {
        try sendResponse(server, writer, id_json, "null");
        return;
    }
    const end_pos = offsetToPosition(doc.text, doc.text.len);
    var buf = try std.ArrayList(u8).initCapacity(server.allocator, 512);
    defer buf.deinit(server.allocator);
    var w: std.Io.Writer.Allocating = .init(server.allocator);
    defer w.deinit();
    try w.writer.print("[{{\"range\":{{\"start\":{{\"line\":0,\"character\":0}},\"end\":{{\"line\":{d},\"character\":{d}}}}},\"newText\":", .{ end_pos.line, end_pos.character });
    try jsonEscape(&w.writer, formatted);
    try w.writer.writeAll("}]");
    try w.writer.flush();
    try buf.appendSlice(server.allocator, w.writer.buffered());
    try sendResponse(server, writer, id_json, buf.items);
}

/// Lightweight formatter: normalize indentation (4 spaces per brace level),
/// trim trailing whitespace, ensure a single trailing newline. Preserves
/// line structure and comments; does not reflow expressions.
fn formatSource(allocator: std.mem.Allocator, source: []const u8) ![]u8 {
    var out = try std.ArrayList(u8).initCapacity(allocator, source.len + 64);
    errdefer out.deinit(allocator);
    var indent: i32 = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    var first_line = true;
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, " \t\r");
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (!first_line) try out.append(allocator, '\n');
        first_line = false;
        if (trimmed.len == 0) continue;
        // Dedent for lines starting with closing braces.
        var line_indent = indent;
        if (trimmed[0] == '}' or trimmed[0] == ']') {
            line_indent = @max(0, indent - 1);
        }
        var k: i32 = 0;
        while (k < line_indent) : (k += 1) {
            try out.appendSlice(allocator, "    ");
        }
        try out.appendSlice(allocator, trimmed);
        // Update indent by net brace balance (outside strings/comments,
        // approximated by counting all braces — good enough for formatting).
        for (trimmed) |c| {
            switch (c) {
                '{', '[' => indent += 1,
                '}', ']' => indent = @max(0, indent - 1),
                else => {},
            }
        }
    }
    try out.append(allocator, '\n');
    return out.toOwnedSlice(allocator);
}

fn handleInlayHints(server: *Server, writer: *std.Io.Writer, id_json: []const u8, params: std.json.Value) !void {
    const td = getObjectField(params, "textDocument") orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const uri = getStringField(td, "uri") orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const doc = server.getDocument(uri) orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const analysis = analyzeDocument(server.allocator, server.io, doc.uri, doc.text) catch {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    defer {
        var a = analysis;
        a.deinit();
    }

    var buf = try std.ArrayList(u8).initCapacity(server.allocator, 512);
    defer buf.deinit(server.allocator);
    var w: std.Io.Writer.Allocating = .init(server.allocator);
    defer w.deinit();
    try w.writer.writeAll("[");
    var first = true;
    // Type hints for variables/parameters with inferred (unannotated) types
    // are approximated from declaration details; parameter-name hints for
    // call arguments use known signatures.
    for (analysis.symbols) |sym| {
        if (sym.kind == .variable or sym.kind == .parameter) {
            // Only hint when the detail looks like a type (not "var").
            if (std.mem.eql(u8, sym.detail, "var")) continue;
            if (!first) try w.writer.writeAll(",");
            first = false;
            const p = offsetToPosition(doc.text, sym.loc.end);
            try w.writer.print("{{\"position\":{{\"line\":{d},\"character\":{d}}},\"label\":\": {s}\",\"kind\":1}}", .{ p.line, p.character, sym.detail });
        }
    }
    // Parameter-name hints at call sites: `foo(` followed by arguments.
    // Find `name(` occurrences and hint the first parameter name.
    var i: usize = 0;
    while (i < doc.text.len) {
        if (doc.text[i] == '(' and i > 0 and isIdentByte(doc.text[i - 1])) {
            var start = i;
            while (start > 0 and isIdentByte(doc.text[start - 1])) start -= 1;
            const callee = doc.text[start..i];
            var hint_label: ?[]const u8 = null;
            for (analysis.symbols) |sym| {
                if ((sym.kind == .function or sym.kind == .method) and std.mem.eql(u8, sym.name, callee) and sym.params.len > 0) {
                    hint_label = sym.params[0].name;
                    break;
                }
            }
            if (hint_label == null) {
                if (builtinInfo(callee)) |info| {
                    if (info.params.len > 0) hint_label = info.params[0];
                }
            }
            if (hint_label) |hl| {
                // Skip if the call is empty `()` (nothing to hint).
                var j = i + 1;
                while (j < doc.text.len and (doc.text[j] == ' ' or doc.text[j] == '\t')) j += 1;
                if (j < doc.text.len and doc.text[j] != ')') {
                    if (!first) try w.writer.writeAll(",");
                    first = false;
                    const p = offsetToPosition(doc.text, i + 1);
                    try w.writer.print("{{\"position\":{{\"line\":{d},\"character\":{d}}},\"label\":", .{ p.line, p.character });
                    try jsonEscape(&w.writer, hl);
                    try w.writer.writeAll(",\"kind\":2}");
                }
            }
        }
        i += 1;
    }
    try w.writer.writeAll("]");
    try w.writer.flush();
    try buf.appendSlice(server.allocator, w.writer.buffered());
    try sendResponse(server, writer, id_json, buf.items);
}

fn handleCodeAction(server: *Server, writer: *std.Io.Writer, id_json: []const u8, params: std.json.Value) !void {
    const td = getObjectField(params, "textDocument") orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const uri = getStringField(td, "uri") orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const doc = server.getDocument(uri) orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const range_obj = getObjectField(params, "range") orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const start_obj = getObjectField(range_obj, "start") orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const start_line = getIntField(start_obj, "line") orelse 0;
    const start_char = getIntField(start_obj, "character") orelse 0;
    if (start_line < 0 or start_char < 0) {
        try sendResponse(server, writer, id_json, "null");
        return;
    }
    const offset = positionToOffset(doc.text, .{ .line = @intCast(start_line), .character = @intCast(start_char) });
    const word = wordAtOffset(doc.text, offset) orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };

    const analysis = analyzeDocument(server.allocator, server.io, doc.uri, doc.text) catch {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    defer {
        var a = analysis;
        a.deinit();
    }

    var buf = try std.ArrayList(u8).initCapacity(server.allocator, 512);
    defer buf.deinit(server.allocator);
    var w: std.Io.Writer.Allocating = .init(server.allocator);
    defer w.deinit();
    try w.writer.writeAll("[");
    var first = true;

    // Quick fix 1: undefined variable -> declare it (insert `let` above).
    // Quick fix 2: type mismatch on a declaration -> change annotation.
    // We match against the diagnostics for this document.
    for (analysis.diagnostics) |d| {
        const r = d.range;
        // Only offer actions on the diagnostic's line.
        if (@as(i64, @intCast(r.start.line)) != start_line) continue;
        if (std.mem.indexOf(u8, d.message, "Undefined variable") != null) {
            const name = word.text;
            const insert_text = try std.fmt.allocPrint(server.allocator, "let {s}: int = 0;\n", .{name});
            defer server.allocator.free(insert_text);
            if (!first) try w.writer.writeAll(",");
            first = false;
            try w.writer.writeAll("{\"title\":");
            try jsonEscape(&w.writer, "Declare variable");
            try w.writer.writeAll(",\"kind\":\"quickfix\",\"edit\":{\"changes\":{");
            try jsonEscape(&w.writer, uri);
            try w.writer.writeAll(":[{\"range\":{\"start\":{\"line\":");
            try w.writer.print("{d}", .{start_line});
            try w.writer.writeAll(",\"character\":0},\"end\":{\"line\":");
            try w.writer.print("{d}", .{start_line});
            try w.writer.writeAll(",\"character\":0}},\"newText\":");
            try jsonEscape(&w.writer, insert_text);
            try w.writer.writeAll("}]}}}");
        }
    }
    try w.writer.writeAll("]");
    try w.writer.flush();
    try buf.appendSlice(server.allocator, w.writer.buffered());
    try sendResponse(server, writer, id_json, buf.items);
}

fn handleDocumentSymbol(server: *Server, writer: *std.Io.Writer, id_json: []const u8, params: std.json.Value) !void {
    const td = getObjectField(params, "textDocument") orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const uri = getStringField(td, "uri") orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const doc = server.getDocument(uri) orelse {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    const analysis = analyzeDocument(server.allocator, server.io, doc.uri, doc.text) catch {
        try sendResponse(server, writer, id_json, "null");
        return;
    };
    defer {
        var a = analysis;
        a.deinit();
    }

    var buf = try std.ArrayList(u8).initCapacity(server.allocator, 1024);
    defer buf.deinit(server.allocator);
    var w: std.Io.Writer.Allocating = .init(server.allocator);
    defer w.deinit();
    try w.writer.writeAll("[");
    for (analysis.symbols, 0..) |sym, i| {
        if (i > 0) try w.writer.writeAll(",");
        const kind: u32 = switch (sym.kind) {
            .variable => 13,
            .function => 12,
            .struct_ => 23,
            .field => 8,
            .method => 6,
            .type_alias => 26,
            .parameter => 13,
        };
        const r = rangeFromLoc(doc.text, sym.loc);
        try w.writer.writeAll("{\"name\":");
        try jsonEscape(&w.writer, sym.name);
        try w.writer.print(",\"kind\":{d},\"range\":{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}},\"selectionRange\":{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}}", .{
            kind, r.start.line, r.start.character, r.end.line, r.end.character, r.start.line, r.start.character, r.end.line, r.end.character,
        });
        if (sym.detail.len > 0) {
            try w.writer.writeAll(",\"detail\":");
            try jsonEscape(&w.writer, sym.detail);
        }
        try w.writer.writeAll("}");
    }
    try w.writer.writeAll("]");
    try w.writer.flush();
    try buf.appendSlice(server.allocator, w.writer.buffered());
    try sendResponse(server, writer, id_json, buf.items);
}

// ---------------------------------------------------------------------------
// Main loop
// ---------------------------------------------------------------------------

pub fn main(init: std.process.Init) !void {
    // The frontend prints diagnostics to stdout/stderr; ELS owns stdout for
    // JSON-RPC, so suppress frontend chatter and surface errors via LSP.
    frontend.typechecker.suppress_diagnostics = true;

    // Arena allocator: the server is long-lived and documents are replaced
    // wholesale on each edit, so per-message arenas avoid leak-check noise
    // and simplify lifetime management. The arena is freed at exit.
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = init.io;

    var server = Server.init(allocator, io);
    defer server.deinit();

    var stdin_buf: [8192]u8 = undefined;
    var stdout_buf: [8192]u8 = undefined;
    var stdin = std.Io.File.stdin().reader(io, &stdin_buf);
    var stdout = std.Io.File.stdout().writer(io, &stdout_buf);

    log("ELS starting (stdio transport)", .{});

    while (true) {
        const body = readMessage(allocator, &stdin.interface) catch |err| {
            if (err == error.EndOfStream) break;
            log("read error: {s}", .{@errorName(err)});
            break;
        } orelse break;
        defer allocator.free(body);

        var parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch |err| {
            log("invalid JSON: {s}", .{@errorName(err)});
            continue;
        };
        defer parsed.deinit();

        const root = parsed.value;
        const method = getStringField(root, "method") orelse continue;
        const id_value = getObjectField(root, "id");
        const params = getObjectField(root, "params") orelse .null;

        if (std.mem.eql(u8, method, "initialize")) {
            const id_json = try idToJson(allocator, id_value);
            defer allocator.free(id_json);
            try handleInitialize(&server, &stdout.interface, id_json);
        } else if (std.mem.eql(u8, method, "initialized")) {
            server.initialized = true;
        } else if (std.mem.eql(u8, method, "shutdown")) {
            server.shutdown_requested = true;
            const id_json = try idToJson(allocator, id_value);
            defer allocator.free(id_json);
            try sendResponse(&server, &stdout.interface, id_json, "null");
        } else if (std.mem.eql(u8, method, "exit")) {
            break;
        } else if (std.mem.eql(u8, method, "textDocument/didOpen")) {
            try handleDidOpen(&server, &stdout.interface, params);
        } else if (std.mem.eql(u8, method, "textDocument/didChange")) {
            try handleDidChange(&server, &stdout.interface, params);
        } else if (std.mem.eql(u8, method, "textDocument/didClose")) {
            try handleDidClose(&server, &stdout.interface, params);
        } else if (std.mem.eql(u8, method, "textDocument/didSave")) {
            try handleDidSave(&server, &stdout.interface, params);
        } else if (std.mem.eql(u8, method, "textDocument/hover")) {
            const id_json = try idToJson(allocator, id_value);
            defer allocator.free(id_json);
            try handleHover(&server, &stdout.interface, id_json, params);
        } else if (std.mem.eql(u8, method, "textDocument/completion")) {
            const id_json = try idToJson(allocator, id_value);
            defer allocator.free(id_json);
            try handleCompletion(&server, &stdout.interface, id_json, params);
        } else if (std.mem.eql(u8, method, "textDocument/signatureHelp")) {
            const id_json = try idToJson(allocator, id_value);
            defer allocator.free(id_json);
            try handleSignatureHelp(&server, &stdout.interface, id_json, params);
        } else if (std.mem.eql(u8, method, "textDocument/definition")) {
            const id_json = try idToJson(allocator, id_value);
            defer allocator.free(id_json);
            try handleDefinition(&server, &stdout.interface, id_json, params);
        } else if (std.mem.eql(u8, method, "textDocument/references")) {
            const id_json = try idToJson(allocator, id_value);
            defer allocator.free(id_json);
            try handleReferences(&server, &stdout.interface, id_json, params);
        } else if (std.mem.eql(u8, method, "textDocument/rename")) {
            const id_json = try idToJson(allocator, id_value);
            defer allocator.free(id_json);
            try handleRename(&server, &stdout.interface, id_json, params);
        } else if (std.mem.eql(u8, method, "textDocument/formatting")) {
            const id_json = try idToJson(allocator, id_value);
            defer allocator.free(id_json);
            try handleFormatting(&server, &stdout.interface, id_json, params);
        } else if (std.mem.eql(u8, method, "textDocument/inlayHint")) {
            const id_json = try idToJson(allocator, id_value);
            defer allocator.free(id_json);
            try handleInlayHints(&server, &stdout.interface, id_json, params);
        } else if (std.mem.eql(u8, method, "textDocument/codeAction")) {
            const id_json = try idToJson(allocator, id_value);
            defer allocator.free(id_json);
            try handleCodeAction(&server, &stdout.interface, id_json, params);
        } else if (std.mem.eql(u8, method, "textDocument/documentSymbol")) {
            const id_json = try idToJson(allocator, id_value);
            defer allocator.free(id_json);
            try handleDocumentSymbol(&server, &stdout.interface, id_json, params);
        } else if (id_value != null) {
            // Unknown request: reply with method-not-found.
            const id_json = try idToJson(allocator, id_value);
            defer allocator.free(id_json);
            try sendError(&server, &stdout.interface, id_json, -32601, "Method not found");
        } else {
            log("unhandled notification: {s}", .{method});
        }
    }

    log("ELS exiting (shutdown={})", .{server.shutdown_requested});
}

fn idToJson(allocator: std.mem.Allocator, id_value: ?std.json.Value) ![]u8 {
    const v = id_value orelse return allocator.dupe(u8, "null");
    return switch (v) {
        .integer => |n| std.fmt.allocPrint(allocator, "{d}", .{n}),
        .float => |f| std.fmt.allocPrint(allocator, "{d}", .{f}),
        .string => |s| blk: {
            var buf = try std.ArrayList(u8).initCapacity(allocator, s.len + 2);
            errdefer buf.deinit(allocator);
            var w: std.Io.Writer.Allocating = .init(allocator);
            defer w.deinit();
            try jsonEscape(&w.writer, s);
            try w.writer.flush();
            try buf.appendSlice(allocator, w.writer.buffered());
            break :blk buf.toOwnedSlice(allocator);
        },
        .null => allocator.dupe(u8, "null"),
        else => allocator.dupe(u8, "null"),
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "offsetToPosition basic" {
    const src = "abc\ndef\n";
    const p0 = offsetToPosition(src, 0);
    try std.testing.expectEqual(@as(u32, 0), p0.line);
    try std.testing.expectEqual(@as(u32, 0), p0.character);
    const p1 = offsetToPosition(src, 4);
    try std.testing.expectEqual(@as(u32, 1), p1.line);
    try std.testing.expectEqual(@as(u32, 0), p1.character);
    const p2 = offsetToPosition(src, 6);
    try std.testing.expectEqual(@as(u32, 1), p2.line);
    try std.testing.expectEqual(@as(u32, 2), p2.character);
}

test "positionToOffset round trip" {
    const src = "hello\nworld\n";
    const off = positionToOffset(src, .{ .line = 1, .character = 2 });
    try std.testing.expectEqual(@as(usize, 6 + 2), off);
    const back = offsetToPosition(src, off);
    try std.testing.expectEqual(@as(u32, 1), back.line);
    try std.testing.expectEqual(@as(u32, 2), back.character);
}

test "wordAtOffset" {
    const src = "const value: int = 42;";
    const w = wordAtOffset(src, 8).?;
    try std.testing.expectEqualStrings("value", w.text);
}

test "uriToPath windows" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const p = try uriToPath(allocator, "file:///C:/Users/test/file.elba");
    defer allocator.free(p);
    try std.testing.expectEqualStrings("C:/Users/test/file.elba", p);
}

test "analyze valid program has no diagnostics" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const analysis = try analyzeDocument(allocator, io, "file:///test.elba", "const x: int = 42;\nprintln(x);\n");
    defer {
        var a = analysis;
        a.deinit();
    }
    try std.testing.expectEqual(@as(usize, 0), analysis.diagnostics.len);
    try std.testing.expect(analysis.parse_ok);
}

test "analyze type error produces diagnostic" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const analysis = try analyzeDocument(allocator, io, "file:///test.elba", "const x: int = \"hello\";\n");
    defer {
        var a = analysis;
        a.deinit();
    }
    try std.testing.expect(analysis.diagnostics.len > 0);
}

test "analyze collects symbols" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const analysis = try analyzeDocument(allocator, io, "file:///test.elba", "fn add(a: int, b: int) -> int { a + b }\nconst y: int = add(1, 2);\n");
    defer {
        var a = analysis;
        a.deinit();
    }
    var found_fn = false;
    var found_var = false;
    for (analysis.symbols) |s| {
        if (std.mem.eql(u8, s.name, "add")) found_fn = true;
        if (std.mem.eql(u8, s.name, "y")) found_var = true;
    }
    try std.testing.expect(found_fn);
    try std.testing.expect(found_var);
}
