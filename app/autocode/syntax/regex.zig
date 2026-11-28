const c = @import("syntax_c");
const Budget = @import("budget.zig").Budget;

pub const Code = *c.pcre2_code_8;
pub const CompileError = error{ OutOfMemory, InvalidRegex, RegexLimit };
pub const MatchError = error{ OutOfMemory, RegexLimit, RegexMatchFailed, Timeout };

pub const Compiler = struct {
    context: ?*c.pcre2_compile_context_8 = null,

    pub fn compile(self: *Compiler, pattern: []const u8) CompileError!Code {
        const max_length = 4096;
        if (pattern.len > max_length) return error.RegexLimit;
        const ctx = self.context orelse blk: {
            const ctx = c.pcre2_compile_context_create_8(null) orelse return error.OutOfMemory;
            self.context = ctx;
            _ = c.pcre2_set_max_pattern_length_8(ctx, max_length);
            _ = c.pcre2_set_max_pattern_compiled_length_8(ctx, 64 * 1024);
            _ = c.pcre2_set_parens_nest_limit_8(ctx, 64);
            break :blk ctx;
        };
        var code: c_int = undefined;
        var offset: usize = undefined;
        const flags = c.PCRE2_UTF | c.PCRE2_UCP | c.PCRE2_NEVER_BACKSLASH_C | c.PCRE2_AUTO_CALLOUT;
        return c.pcre2_compile_8(pattern.ptr, pattern.len, flags, &code, &offset, ctx) orelse
            switch (code) {
                c.PCRE2_ERROR_HEAP_FAILED => error.OutOfMemory,
                c.PCRE2_ERROR_PARENTHESES_NEST_TOO_DEEP,
                c.PCRE2_ERROR_QUERY_BARJX_NEST_TOO_DEEP,
                c.PCRE2_ERROR_PATTERN_TOO_LARGE,
                c.PCRE2_ERROR_PATTERN_TOO_COMPLICATED,
                c.PCRE2_ERROR_PATTERN_COMPILED_SIZE_TOO_BIG,
                c.PCRE2_ERROR_PATTERN_STRING_TOO_LONG,
                => error.RegexLimit,
                else => error.InvalidRegex,
            };
    }

    pub fn deinit(self: Compiler) void {
        if (self.context) |ctx| c.pcre2_compile_context_free_8(ctx);
    }
};

pub fn free(code: Code) void {
    c.pcre2_code_free_8(code);
}

pub const Matcher = struct {
    context: *c.pcre2_match_context_8,
    data: *c.pcre2_match_data_8,

    pub fn init(budget: *Budget) error{OutOfMemory}!Matcher {
        const ctx = c.pcre2_match_context_create_8(null) orelse return error.OutOfMemory;
        errdefer c.pcre2_match_context_free_8(ctx);
        // Only the existence of a hit matters, so a single ovector slot is enough.
        const data = c.pcre2_match_data_create_8(1, null) orelse return error.OutOfMemory;
        _ = c.pcre2_set_match_limit_8(ctx, 50_000);
        _ = c.pcre2_set_depth_limit_8(ctx, 256);
        _ = c.pcre2_set_heap_limit_8(ctx, 1024); // KiB
        _ = c.pcre2_set_callout_8(ctx, callout, budget);
        return .{ .context = ctx, .data = data };
    }

    pub fn deinit(self: Matcher) void {
        c.pcre2_match_data_free_8(self.data);
        c.pcre2_match_context_free_8(self.context);
    }

    /// The caller has already validated the UTF-8 subject and both slice boundaries.
    pub fn matches(self: Matcher, code: Code, subject: []const u8) MatchError!bool {
        const rc = c.pcre2_match_8(
            code,
            subject.ptr,
            subject.len,
            0,
            c.PCRE2_NO_JIT | c.PCRE2_NO_UTF_CHECK,
            self.data,
            self.context,
        );
        if (rc >= 0) return true;
        return switch (rc) {
            c.PCRE2_ERROR_NOMATCH => false,
            c.PCRE2_ERROR_NOMEMORY => error.OutOfMemory,
            c.PCRE2_ERROR_MATCHLIMIT, c.PCRE2_ERROR_DEPTHLIMIT, c.PCRE2_ERROR_HEAPLIMIT => error.RegexLimit,
            c.PCRE2_ERROR_CALLOUT => error.Timeout,
            else => error.RegexMatchFailed,
        };
    }
};

fn callout(_: [*c]c.pcre2_callout_block_8, payload: ?*anyopaque) callconv(.c) c_int {
    const budget: *Budget = @ptrCast(@alignCast(payload.?));
    return if (budget.tick()) c.PCRE2_ERROR_CALLOUT else 0;
}
