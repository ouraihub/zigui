//! Agent icons from Rust Autocode assets/icons/agent_{pi,omp,dsh}.svg.
const ui = @import("zigui_ui");
const Backend = @import("autocode_agent_events").Backend;

pub fn draw(c: *ui.Context, cache: ?*ui.SvgCache, backend: Backend) void {
    const fallback: ui.Icon = if (backend == .dsh) .terminal else .chat;
    if (cache) |icons| {
        ui.svgIcon(c, icons, switch (backend) {
            .pi => pi,
            .omp => omp,
            .dsh => dsh,
            .embedded => return ui.icon(c, .chat, null),
        }, fallback, .{});
    } else ui.icon(c, fallback, null);
}

const pi =
    \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16" fill="currentColor"><path d="M2 3h12v2h-2v6c0 .6.3 1 1 1h1v2h-1c-2 0-3-1-3-3V5H6v4c0 2.5-.7 4-2 5l-1.5-1.5C3.5 11.7 4 10.7 4 9V5H2V3Z"/></svg>
;
const omp =
    \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16" fill="currentColor"><path fill-rule="evenodd" d="m8 0 7 4v8l-7 4-7-4V4L8 0Zm0 2.3L3 5.2v5.6l5 2.9 5-2.9V5.2L8 2.3Z"/><path d="M4 6h2l2 2 2-2h2v5h-2V8.8l-2 2-2-2V11H4V6Z"/></svg>
;
const dsh =
    \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16" fill="currentColor"><path d="m2.4 2.5 5.5 5.5-5.5 5.5L1 12.1 5.1 8 1 3.9l1.4-1.4ZM8 11h7v2H8v-2Z"/></svg>
;
