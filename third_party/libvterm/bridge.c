#include "bridge.h"
#include "src/vterm_internal.h"

#include <string.h>

/* libvterm's internal allocation sites assume allocations succeed. Do not
 * return NULL to its parser. Zig-owned allocations still report errors. */
static void *zero_alloc(size_t size, void *user)
{
  (void)user;
  void *ptr = calloc(1, size);
  if(!ptr)
    abort();
  return ptr;
}

static void zero_free(void *ptr, void *user)
{
  (void)user;
  free(ptr);
}

VTerm *zig_vt_new(int rows, int cols)
{
  static VTermAllocatorFunctions alloc = {zero_alloc, zero_free};
  return vterm_new_with_allocator(rows, cols, &alloc, NULL);
}

static int push_line(int cols, const VTermScreenCell *cells, void *user)
{
  ZigVtHistoryCallbacks *cb = user;
  return cb->push(cols, cells, cb->user);
}

static int pop_line(int cols, VTermScreenCell *cells, void *user)
{
  ZigVtHistoryCallbacks *cb = user;
  return cb->pop(cols, cells, cb->user);
}

static int clear_history(void *user)
{
  ZigVtHistoryCallbacks *cb = user;
  return cb->clear(cb->user);
}

static int set_term_prop(VTermProp prop, VTermValue *value, void *user)
{
  ZigVtHistoryCallbacks *cb = user;
  if(prop == VTERM_PROP_TITLE) {
    VTermStringFragment fragment = value->string;
    cb->title(fragment.str, fragment.len, fragment.initial, fragment.final, cb->user);
  }
  return 1;
}

static int bell(void *user)
{
  ZigVtHistoryCallbacks *cb = user;
  cb->bell(cb->user);
  return 1;
}

void zig_vt_setup(VTermScreen *screen, ZigVtHistoryCallbacks *callbacks)
{
  static const VTermScreenCallbacks screen_callbacks = {
    .sb_pushline = push_line,
    .sb_popline = pop_line,
    .sb_clear = clear_history,
    .settermprop = set_term_prop,
    .bell = bell,
  };
  /* Metadata only. No host action or OSC 52 selection callbacks. */
  vterm_screen_set_callbacks(screen, &screen_callbacks, callbacks);
  vterm_screen_enable_altscreen(screen, 1);
  vterm_screen_enable_reflow(screen, true);
  vterm_screen_reset(screen, 1);
}

void zig_vt_view(const VTerm *vt, ZigVtView *view)
{
  const VTermState *state = vt->state;
  vterm_state_get_cursorpos(state, &view->pos);
  view->shape = state->mode.cursor_shape;
  view->visible = state->mode.cursor_visible;
  view->alternate = state->mode.alt_screen;
  view->blink = state->mode.cursor_blink;
  view->mouse_reporting = state->mouse_flags != 0;
  view->mouse_pos = (VTermPos){.row = state->mouse_row, .col = state->mouse_col};
  view->mouse_buttons = state->mouse_buttons;
}

static uint32_t color(const VTermScreen *screen, VTermColor c)
{
  if(VTERM_COLOR_IS_DEFAULT_FG(&c))
    return 0x1000000;
  if(VTERM_COLOR_IS_DEFAULT_BG(&c))
    return 0x1000001;
  /* Match the terminal's xterm cube/ramp and keep the theme palette distinct
   * from exact colors (even if two colors resolve to the same RGB value). */
  uint32_t ansi = 0;
  if(VTERM_COLOR_IS_INDEXED(&c)) {
    unsigned index = c.indexed.idx;
    if(index < 16)
      ansi = 0x2000000;
    else if(index < 232) {
      static const uint32_t levels[] = {0, 95, 135, 175, 215, 255};
      index -= 16;
      return levels[index / 36] << 16 | levels[index / 6 % 6] << 8 | levels[index % 6];
    } else {
      return (8 + (index - 232) * 10) * 0x010101u;
    }
  }
  vterm_screen_convert_color_to_rgb(screen, &c);
  return ansi | (uint32_t)c.rgb.red << 16 | (uint32_t)c.rgb.green << 8 | c.rgb.blue;
}

static void export_cell(const VTermScreen *screen, const VTermScreenCell *cell,
                        bool flip, ZigVtCell *out)
{
  *out = (ZigVtCell){
    .fg = color(screen, cell->fg),
    .bg = color(screen, cell->bg),
    .width = cell->chars[0] == UINT32_MAX ? 0 : cell->width,
    .bold = cell->attrs.bold,
    .underline = cell->attrs.underline != 0,
    .reverse = cell->attrs.reverse ^ flip,
    .strike = cell->attrs.strike,
    .conceal = cell->attrs.conceal,
  };
  if(out->width)
    for(size_t i = 0; i < VTERM_MAX_CHARS_PER_CELL && cell->chars[i]; i++)
      out->chars[i] = cell->chars[i];
}

void zig_vt_get_cell(const VTermScreen *screen, VTermPos pos, ZigVtCell *out)
{
  VTermScreenCell cell = {0};
  if(vterm_screen_get_cell(screen, pos, &cell))
    export_cell(screen, &cell, false, out);
}

void *zig_vt_alloc_line(int cols)
{
  return malloc(sizeof(VTermScreenCell) * cols);
}

void zig_vt_store_line(const VTerm *vt, void *line, int cols, const void *cells)
{
  VTermScreenCell *dest = line;
  memcpy(dest, cells, cols * sizeof(*dest));
  for(int i = 0; i < cols; i++)
    dest[i].attrs.reverse ^= vt->state->mode.screen;
}

void zig_vt_restore_line(const VTerm *vt, const void *line, int stored_cols, int cols, void *cells)
{
  const VTermScreenCell *src = line;
  VTermScreenCell *dest = cells;
  int copy = stored_cols < cols ? stored_cols : cols;
  memcpy(dest, src, copy * sizeof(*dest));
  for(int col = 0; col < copy; col++)
    dest[col].attrs.reverse ^= vt->state->mode.screen;
  if(copy && dest[copy - 1].width == 2) {
    /* The wide glyph's continuation was truncated. */
    dest[copy - 1].chars[0] = 0;
    dest[copy - 1].width = 1;
  }
  for(int col = copy; col < cols; col++) {
    dest[col] = (VTermScreenCell){.width = 1};
    dest[col].attrs.reverse = vt->state->mode.screen;
    vterm_state_get_default_colors(vt->state, &dest[col].fg, &dest[col].bg);
  }
}

void zig_vt_history_cell(const VTerm *vt, const VTermScreen *screen, const void *line,
                         size_t col, ZigVtCell *out)
{
  const VTermScreenCell *cells = line;
  export_cell(screen, &cells[col], vt->state->mode.screen, out);
}

void zig_vt_mouse_position(VTerm *vt, int row, int col)
{
  vt->state->mouse_row = row;
  vt->state->mouse_col = col;
}

void zig_vt_mouse_restore(VTerm *vt, int row, int col, int buttons)
{
  zig_vt_mouse_position(vt, row, col);
  vt->state->mouse_buttons = buttons;
}
