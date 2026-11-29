//! Roles and values associated with accessible node names.

pub const Semantic = union(enum) {
    none,
    text,
    button: struct { disabled: bool = false, selected: ?bool = null },
    checkbox: bool,
    toggle: bool,
    slider: f32,
    progress: f32,
    group,
    list,
    list_item,
    image,
    separator,
    textbox: struct { value: ?[]const u8, multiline: bool, read_only: bool = false },
};
