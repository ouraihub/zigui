//! zigui's immediate-mode native UI. A view is a function of the app's state, run again on
//! every event; widget state is kept by box id between frames. See wiki/active/zigui/architecture.md
//! §3 for the frame loop.
const widgets = @import("widgets.zig");
const canvas_mod = @import("canvas.zig");
const controls = @import("controls.zig");
const media = @import("media.zig");

pub const types = @import("types.zig");
pub const Id = types.Id;
pub const Color = types.Color;
pub const Point = types.Point;
pub const Size = types.Size;
pub const Rect = types.Rect;
pub const Edges = types.Edges;
pub const Style = types.Style;
pub const Shadow = types.Shadow;

pub const Theme = @import("theme.zig").Theme;
/// The text system interface (fonts, wrapping, glyphs); `text` below is the widget.
pub const text_system = @import("text.zig");
pub const FakeText = @import("fake_text.zig").FakeText;
pub const input = @import("input.zig");
pub const Context = @import("context.zig").Context;
pub const View = @import("context.zig").View;
pub const Instance = @import("instance.zig").Instance;
/// The clip of an instance nothing clips.
pub const raster_no_clip = @import("instance.zig").no_clip;
pub const raster = @import("raster.zig");
pub const png = @import("png.zig");
pub const Pixmap = png.Pixmap;
pub const Tester = @import("tester.zig").Tester;
pub const TesterOptions = @import("tester.zig").Options;
/// What this OS provides: on Windows, `DirectWriteText`.
pub const platform = @import("platform/root.zig");
pub const intent = @import("intent.zig");
pub const Cursor = intent.Cursor;
pub const Clipboard = intent.Clipboard;
pub const MemoryClipboard = intent.MemoryClipboard;
pub const titleBar = @import("chrome.zig").titleBar;
pub const titleBarSized = @import("chrome.zig").titleBarSized;
pub const beginTitleBar = @import("chrome.zig").beginTitleBar;
pub const beginTitleBarWithLayout = @import("chrome.zig").beginTitleBarWithLayout;
pub const TitleBarButtonLayout = @import("chrome.zig").ButtonLayout;
pub const beginMenuBar = @import("chrome.zig").beginMenuBar;

test {
    _ = intent;
    _ = platform;
}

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
pub const select = @import("select.zig").select;
pub const SelectOptions = @import("select.zig").SelectOptions;
pub const SelectResponse = @import("select.zig").SelectResponse;
pub const badge = @import("select.zig").badge;
pub const BadgeTone = @import("select.zig").BadgeTone;
pub const SvgCache = @import("svg_icon.zig").SvgCache;
pub const svgIcon = @import("svg_icon.zig").svgIcon;
pub const SvgIconOptions = @import("svg_icon.zig").SvgIconOptions;
pub const icon = media.icon;
pub const iconColor = media.iconColor;
pub const Icon = media.Icon;
pub const image = media.image;
pub const Image = @import("image.zig").Image;
pub const workbench_controls = @import("workbench_controls.zig");
pub const iconButton = workbench_controls.iconButton;
pub const IconButtonOptions = workbench_controls.IconButtonOptions;
pub const IconButtonResponse = workbench_controls.IconButtonResponse;
pub const tabButton = workbench_controls.tabButton;
pub const splitter = workbench_controls.splitter;
pub const SplitterOptions = workbench_controls.SplitterOptions;
pub const SplitterAxis = workbench_controls.Axis;
pub const Semantic = @import("semantics.zig").Semantic;
pub const EditBuffer = @import("edit_buffer.zig").EditBuffer;
pub const textField = @import("text_field.zig").textField;
pub const TextFieldOptions = @import("text_field.zig").Options;
pub const TextFieldResponse = @import("text_field.zig").Response;
pub const TextFieldViewState = @import("text_field.zig").ViewState;
pub const TextFieldSubmit = @import("text_field.zig").Submit;
pub const EditRange = @import("edit_buffer.zig").Range;
pub const replaceCompletion = @import("text_field.zig").replaceCompletion;
pub const selectTextField = @import("text_field.zig").selectTextField;
pub const contrast = @import("contrast.zig");
pub const completionPopup = @import("completion_popup.zig").draw;
pub const completionPopupAt = @import("completion_popup.zig").drawAt;
pub const CompletionItem = @import("completion_popup.zig").Item;
pub const CompletionState = @import("completion_popup.zig").State;
pub const scrollArea = @import("containers.zig").scrollArea;
pub const virtualList = @import("containers.zig").virtualList;
pub const virtualListReveal = @import("containers.zig").virtualListReveal;
pub const ListReveal = @import("containers.zig").ListReveal;
pub const virtualListScroll = @import("containers.zig").virtualListScroll;
pub const scrollOffset = @import("containers.zig").scrollOffset;
pub const menu = @import("popups.zig").menu;
pub const menuAboveEnd = @import("popups.zig").menuAboveEnd;
pub const menuBelow = @import("popups.zig").menuBelow;
pub const contextMenu = @import("popups.zig").contextMenu;
pub const dialog = @import("popups.zig").dialog;
pub const fixedDialog = @import("popups.zig").fixedDialog;
pub const commandDialog = @import("popups.zig").commandDialog;
pub const tooltip = @import("popups.zig").tooltip;
/// Opens a window-relative overlay; close the returned layout with `end`.
pub const windowOverlay = @import("popups.zig").windowBox;
pub const Toast = @import("popups.zig").Toast;
pub const Canvas = canvas_mod.Canvas;
pub const Stroke = canvas_mod.Stroke;
pub const canvas = canvas_mod.canvas;

test {
    _ = @import("types.zig");
    _ = @import("text.zig");
    _ = @import("fake_text.zig");
    _ = @import("state.zig");
    _ = @import("png.zig");
    _ = @import("input.zig");
    _ = @import("canvas.zig");
    _ = @import("raster.zig");
    _ = @import("edit_buffer.zig");
    _ = @import("editor_grapheme.zig");
    _ = @import("text_field_indent.zig");
    _ = @import("containers.zig");
}
