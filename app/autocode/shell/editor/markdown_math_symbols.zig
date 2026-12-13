const std = @import("std");

pub fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn oneOf(name: []const u8, words: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, words, ' ');
    while (it.next()) |word| if (eq(name, word)) return true;
    return false;
}

pub const Kind = enum { ordinary, binary, relation, function, large, integral, limit, open, close, punct };

pub fn kind(s: []const u8) Kind {
    if (s.len == 1 and std.ascii.isAlphanumeric(s[0])) return .ordinary;
    if (oneOf(s, "= < > ≠ ≤ ≥ ≈ ≃ ≅ ≡ ∼ ∝ ∈ ∉ ∋ ⊂ ⊃ ⊆ ⊇ ⊊ ⊋ ≪ ≫ ⊥ ∥ ⊢ ⊨ → ← ↔ ⇒ ⇐ ⇔ ↦ ↑ ↓ ↗ ↘ ⟶ ⟵ ⟷ ⟹ ⟺ ∣ ≔")) return .relation;
    if (oneOf(s, "+ − ± ∓ × ÷ · ∗ ⋆ ∘ ∙ ∩ ∪ ∧ ∨ ⊕ ⊗ ⊙ ⊖ ⊘ ∖ ⊎ △ ▽")) return .binary;
    if (oneOf(s, "∑ ∏ ∐ ⋃ ⋂ ⨁ ⨂ ⋁ ⋀")) return .large;
    if (oneOf(s, "∫ ∬ ∭ ∮")) return .integral;
    if (oneOf(s, "( [ { ⟨ ⌈ ⌊")) return .open;
    if (oneOf(s, ") ] } ⟩ ⌉ ⌋")) return .close;
    if (oneOf(s, ", ; :")) return .punct;
    return .ordinary;
}

pub fn function(s: []const u8) ?Kind {
    if (oneOf(s, "lim max min sup inf det gcd Pr")) return .limit;
    if (oneOf(s, "sin cos tan cot sec csc arcsin arccos arctan sinh cosh tanh coth" ++
        " exp log ln lg arg deg dim hom ker rank tr mod sgn")) return .function;
    return null;
}

pub fn space(s: []const u8) ?f32 {
    if (eq(s, "!")) return -1.0 / 6.0;
    if (oneOf(s, ", thinspace")) return 1.0 / 6.0;
    if (oneOf(s, ": >")) return 2.0 / 9.0;
    if (eq(s, ";")) return 5.0 / 18.0;
    if (eq(s, " ")) return 0.333;
    if (eq(s, "enspace")) return 0.5;
    if (eq(s, "quad")) return 1;
    if (eq(s, "qquad")) return 2;
    return null;
}

const table = blk: {
    @setEvalBranchQuota(40000);
    break :blk std.StaticStringMap([]const u8).initComptime(.{
        .{ "alpha", "α" },
        .{ "beta", "β" },
        .{ "gamma", "γ" },
        .{ "delta", "δ" },
        .{ "epsilon", "ϵ" },
        .{ "varepsilon", "ε" },
        .{ "zeta", "ζ" },
        .{ "eta", "η" },
        .{ "theta", "θ" },
        .{ "vartheta", "ϑ" },
        .{ "iota", "ι" },
        .{ "kappa", "κ" },
        .{ "lambda", "λ" },
        .{ "mu", "μ" },
        .{ "nu", "ν" },
        .{ "xi", "ξ" },
        .{ "omicron", "ο" },
        .{ "pi", "π" },
        .{ "varpi", "ϖ" },
        .{ "rho", "ρ" },
        .{ "varrho", "ϱ" },
        .{ "sigma", "σ" },
        .{ "varsigma", "ς" },
        .{ "tau", "τ" },
        .{ "upsilon", "υ" },
        .{ "phi", "ϕ" },
        .{ "varphi", "φ" },
        .{ "chi", "χ" },
        .{ "psi", "ψ" },
        .{ "omega", "ω" },
        .{ "Gamma", "Γ" },
        .{ "Delta", "Δ" },
        .{ "Theta", "Θ" },
        .{ "Lambda", "Λ" },
        .{ "Xi", "Ξ" },
        .{ "Pi", "Π" },
        .{ "Sigma", "Σ" },
        .{ "Upsilon", "Υ" },
        .{ "Phi", "Φ" },
        .{ "Psi", "Ψ" },
        .{ "Omega", "Ω" },
        .{ "infty", "∞" },
        .{ "partial", "∂" },
        .{ "nabla", "∇" },
        .{ "sum", "∑" },
        .{ "prod", "∏" },
        .{ "coprod", "∐" },
        .{ "int", "∫" },
        .{ "iint", "∬" },
        .{ "iiint", "∭" },
        .{ "oint", "∮" },
        .{ "bigcup", "⋃" },
        .{ "bigcap", "⋂" },
        .{ "bigoplus", "⨁" },
        .{ "bigotimes", "⨂" },
        .{ "bigvee", "⋁" },
        .{ "bigwedge", "⋀" },
        .{ "pm", "±" },
        .{ "mp", "∓" },
        .{ "times", "×" },
        .{ "div", "÷" },
        .{ "cdot", "·" },
        .{ "ast", "∗" },
        .{ "star", "⋆" },
        .{ "circ", "∘" },
        .{ "bullet", "∙" },
        .{ "oplus", "⊕" },
        .{ "otimes", "⊗" },
        .{ "odot", "⊙" },
        .{ "ominus", "⊖" },
        .{ "oslash", "⊘" },
        .{ "neq", "≠" },
        .{ "ne", "≠" },
        .{ "le", "≤" },
        .{ "ge", "≥" },
        .{ "leq", "≤" },
        .{ "geq", "≥" },
        .{ "lt", "<" },
        .{ "gt", ">" },
        .{ "approx", "≈" },
        .{ "simeq", "≃" },
        .{ "cong", "≅" },
        .{ "equiv", "≡" },
        .{ "sim", "∼" },
        .{ "propto", "∝" },
        .{ "ll", "≪" },
        .{ "gg", "≫" },
        .{ "perp", "⊥" },
        .{ "parallel", "∥" },
        .{ "vdash", "⊢" },
        .{ "models", "⊨" },
        .{ "forall", "∀" },
        .{ "exists", "∃" },
        .{ "nexists", "∄" },
        .{ "in", "∈" },
        .{ "notin", "∉" },
        .{ "ni", "∋" },
        .{ "emptyset", "∅" },
        .{ "varnothing", "∅" },
        .{ "subset", "⊂" },
        .{ "supset", "⊃" },
        .{ "subseteq", "⊆" },
        .{ "supseteq", "⊇" },
        .{ "subsetneq", "⊊" },
        .{ "supsetneq", "⊋" },
        .{ "setminus", "∖" },
        .{ "cup", "∪" },
        .{ "cap", "∩" },
        .{ "uplus", "⊎" },
        .{ "land", "∧" },
        .{ "lor", "∨" },
        .{ "wedge", "∧" },
        .{ "vee", "∨" },
        .{ "neg", "¬" },
        .{ "lnot", "¬" },
        .{ "top", "⊤" },
        .{ "bot", "⊥" },
        .{ "mid", "∣" },
        .{ "to", "→" },
        .{ "rightarrow", "→" },
        .{ "leftarrow", "←" },
        .{ "gets", "←" },
        .{ "leftrightarrow", "↔" },
        .{ "Rightarrow", "⇒" },
        .{ "Leftarrow", "⇐" },
        .{ "Leftrightarrow", "⇔" },
        .{ "implies", "⟹" },
        .{ "iff", "⟺" },
        .{ "mapsto", "↦" },
        .{ "uparrow", "↑" },
        .{ "downarrow", "↓" },
        .{ "longrightarrow", "⟶" },
        .{ "longleftarrow", "⟵" },
        .{ "longleftrightarrow", "⟷" },
        .{ "Longrightarrow", "⟹" },
        .{ "Longleftrightarrow", "⟺" },
        .{ "nearrow", "↗" },
        .{ "searrow", "↘" },
        .{ "ldots", "…" },
        .{ "dots", "…" },
        .{ "cdots", "⋯" },
        .{ "vdots", "⋮" },
        .{ "ddots", "⋱" },
        .{ "angle", "∠" },
        .{ "degree", "°" },
        .{ "prime", "′" },
        .{ "hbar", "ℏ" },
        .{ "ell", "ℓ" },
        .{ "Re", "ℜ" },
        .{ "Im", "ℑ" },
        .{ "aleph", "ℵ" },
        .{ "therefore", "∴" },
        .{ "because", "∵" },
        .{ "triangle", "△" },
        .{ "square", "□" },
        .{ "checkmark", "✓" },
        .{ "langle", "⟨" },
        .{ "rangle", "⟩" },
        .{ "lceil", "⌈" },
        .{ "rceil", "⌉" },
        .{ "lfloor", "⌊" },
        .{ "rfloor", "⌋" },
        .{ "lbrace", "{" },
        .{ "rbrace", "}" },
        .{ "lvert", "|" },
        .{ "rvert", "|" },
        .{ "vert", "|" },
        .{ "Vert", "‖" },
        .{ "lVert", "‖" },
        .{ "rVert", "‖" },
        .{ "|", "‖" },
        .{ "backslash", "∖" },
        .{ "{", "{" },
        .{ "}", "}" },
        .{ "_", "_" },
        .{ "%", "%" },
        .{ "#", "#" },
        .{ "&", "&" },
        .{ "$", "$" },
    });
};

pub fn symbol(name: []const u8) ?[]const u8 {
    return table.get(name);
}

// Unicode mathematical alphabets have holes for pre-existing letterlike symbols.
pub const Alphabet = enum {
    normal,
    roman,
    italic,
    blackboard,
    script,
    fraktur,

    pub fn code(self: Alphabet, ch: u8) ?u21 {
        const offset: u21 = switch (ch) {
            'A'...'Z' => ch - 'A',
            'a'...'z' => ch - 'a' + 26,
            '0'...'9' => return if (self == .blackboard) 0x1d7d8 + @as(u21, ch - '0') else null,
            else => return null,
        };
        return switch (self) {
            .blackboard => switch (ch) {
                'C' => 'ℂ',
                'H' => 'ℍ',
                'N' => 'ℕ',
                'P' => 'ℙ',
                'Q' => 'ℚ',
                'R' => 'ℝ',
                'Z' => 'ℤ',
                else => 0x1d538 + offset,
            },
            .script => switch (ch) {
                'B' => 'ℬ',
                'E' => 'ℰ',
                'F' => 'ℱ',
                'H' => 'ℋ',
                'I' => 'ℐ',
                'L' => 'ℒ',
                'M' => 'ℳ',
                'R' => 'ℛ',
                'e' => 'ℯ',
                'g' => 'ℊ',
                'o' => 'ℴ',
                else => 0x1d49c + offset,
            },
            .fraktur => switch (ch) {
                'C' => 'ℭ',
                'H' => 'ℌ',
                'I' => 'ℑ',
                'R' => 'ℜ',
                'Z' => 'ℨ',
                else => 0x1d504 + offset,
            },
            else => null,
        };
    }
};
