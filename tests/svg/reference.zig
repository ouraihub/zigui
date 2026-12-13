//! Opt-in Rust Autocode compatibility test; no default path on a developer machine.
test "renders every Rust Autocode file icon" {
    try @import("icon_corpus.zig").check(@import("reference_options").directory, 51);
}
