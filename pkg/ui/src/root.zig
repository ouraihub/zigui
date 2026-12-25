//! zigui's immediate-mode native UI. A view is a function of the app's state, run again on
//! every event; widget state is kept by box id between frames. See wiki/active/zigui/architecture.md
//! §3 for the frame loop.
const context = @import("frame/context.zig");
const instances = @import("render/instance.zig");
const testing = @import("testing/tester.zig");
const chrome = @import("widgets/chrome.zig");
const selection = @import("widgets/select.zig");
const svg_icon = @import("widgets/svg_icon.zig");
const buffer = @import("text/edit_buffer.zig");
const field = @import("editor/text_field.zig");
const completion = @import("editor/completion_popup.zig");
const containers = @import("widgets/containers.zig");
const popups = @import("widgets/popups.zig");
const widgets = @import("widgets/primitives.zig");
const canvas_mod = @import("frame/canvas.zig");
const controls = @import("widgets/controls.zig");
const media = @import("widgets/media.zig");

// Frame contracts and host-facing types.
pub const types = @import("core/types.zig");
pub const Id = types.Id;
pub const Color = types.Color;
pub const Point = types.Point;
pub const Size = types.Size;
pub const Rect = types.Rect;
pub const Edges = types.Edges;
pub const Style = types.Style;
pub const Shadow = types.Shadow;

pub const Theme = @import("core/theme.zig").Theme;
/// The text system interface (fonts, wrapping, glyphs); `text` below is the widget.
pub const text_system = @import("text/system.zig");
pub const FakeText = @import("testing/fake_text.zig").FakeText;
pub const input = @import("core/input.zig");
pub const Context = context.Context;
pub const View = context.View;
pub const Instance = instances.Instance;
/// The clip of an instance nothing clips.
pub const raster_no_clip = instances.no_clip;
pub const raster = @import("render/raster.zig");
pub const png = @import("render/png.zig");
pub const Pixmap = png.Pixmap;
pub const Tester = testing.Tester;
pub const TesterOptions = testing.Options;
/// What this OS provides: on Windows, `DirectWriteText`.
pub const platform = @import("platform/root.zig");
pub const intent = @import("core/intent.zig");
pub const Cursor = intent.Cursor;
pub const Clipboard = intent.Clipboard;
pub const MemoryClipboard = intent.MemoryClipboard;
pub const titleBar = chrome.titleBar;
pub const titleBarSized = chrome.titleBarSized;
pub const beginTitleBar = chrome.beginTitleBar;
pub const beginTitleBarWithLayout = chrome.beginTitleBarWithLayout;
pub const TitleBarButtonLayout = chrome.ButtonLayout;
pub const beginMenuBar = chrome.beginMenuBar;

test {
    _ = intent;
    _ = platform;
}

// Widgets and controlled inputs.
pub const Div = widgets.Div;
pub const div = widgets.div;
pub const text = widgets.text;
pub const TextOptions = widgets.TextOptions;
pub const textf = widgets.textf;
pub const spacer = widgets.spacer;
pub const button = widgets.button;
pub const checkbox = widgets.checkbox;
pub const Response = widgets.Response;
pub const toggle = controls.toggle;
pub const toggleStyled = controls.toggleStyled;
pub const slider = controls.slider;
pub const discreteSlider = controls.discreteSlider;
pub const DiscreteSliderOptions = controls.DiscreteSliderOptions;
pub const progress = controls.progress;
pub const segmented = controls.segmented;
pub const divider = controls.divider;
pub const select = selection.select;
pub const SelectOptions = selection.SelectOptions;
pub const SelectResponse = selection.SelectResponse;
pub const badge = selection.badge;
pub const BadgeTone = selection.BadgeTone;
pub const SvgCache = svg_icon.SvgCache;
pub const svgIcon = svg_icon.svgIcon;
pub const SvgIconOptions = svg_icon.SvgIconOptions;
pub const icon = media.icon;
pub const iconColor = media.iconColor;
pub const Icon = media.Icon;
pub const image = media.image;
pub const Image = @import("render/image.zig").Image;
pub const workbench_controls = @import("widgets/workbench_controls.zig");
pub const iconButton = workbench_controls.iconButton;
pub const IconButtonOptions = workbench_controls.IconButtonOptions;
pub const IconButtonResponse = workbench_controls.IconButtonResponse;
pub const tabButton = workbench_controls.tabButton;
pub const splitter = workbench_controls.splitter;
pub const SplitterOptions = workbench_controls.SplitterOptions;
pub const SplitterAxis = workbench_controls.Axis;
pub const Semantic = @import("core/semantics.zig").Semantic;

// Editable text and completion.
pub const EditBuffer = buffer.EditBuffer;
pub const textField = field.textField;
pub const TextFieldOptions = field.Options;
pub const TextFieldResponse = field.Response;
pub const TextFieldViewState = field.ViewState;
pub const TextFieldSubmit = field.Submit;
pub const EditRange = buffer.Range;
pub const replaceCompletion = field.replaceCompletion;
pub const selectTextField = field.selectTextField;
pub const contrast = @import("core/contrast.zig");
pub const completionPopup = completion.draw;
pub const completionPopupAt = completion.drawAt;
pub const CompletionItem = completion.Item;
pub const CompletionState = completion.State;

// Containers and overlays.
pub const scrollArea = containers.scrollArea;
pub const virtualList = containers.virtualList;
pub const virtualListReveal = containers.virtualListReveal;
pub const ListReveal = containers.ListReveal;
pub const virtualListScroll = containers.virtualListScroll;
pub const scrollOffset = containers.scrollOffset;
pub const menu = popups.menu;
pub const menuAboveEnd = popups.menuAboveEnd;
pub const menuBelow = popups.menuBelow;
pub const contextMenu = popups.contextMenu;
pub const dialog = popups.dialog;
pub const fixedDialog = popups.fixedDialog;
pub const commandDialog = popups.commandDialog;
pub const tooltip = popups.tooltip;
/// Opens a window-relative overlay; close the returned layout with `end`.
pub const windowOverlay = popups.windowBox;
pub const Toast = popups.Toast;
pub const Canvas = canvas_mod.Canvas;
pub const Stroke = canvas_mod.Stroke;
pub const canvas = canvas_mod.canvas;

test {
    _ = types;
    _ = text_system;
    _ = @import("testing/fake_text.zig");
    _ = @import("frame/state.zig");
    _ = png;
    _ = input;
    _ = canvas_mod;
    _ = raster;
    _ = buffer;
    _ = @import("text/grapheme.zig");
    _ = @import("editor/edits/indent.zig");
    _ = containers;
}
