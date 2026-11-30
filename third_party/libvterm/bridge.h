#ifndef ZIGUI_VTERM_BRIDGE_H
#define ZIGUI_VTERM_BRIDGE_H

#include "vterm.h"

typedef struct {
  uint32_t chars[VTERM_MAX_CHARS_PER_CELL];
  uint32_t fg, bg;
  uint8_t width;
  bool bold, underline, reverse, strike, conceal;
} ZigVtCell;

typedef struct {
  VTermPos pos;
  int shape;
  bool visible;
  bool alternate;
  bool blink;
  bool mouse_reporting;
  VTermPos mouse_pos;
  int mouse_buttons;
} ZigVtView;

typedef int ZigVtPushLine(int cols, const void *cells, void *user);
typedef int ZigVtPopLine(int cols, void *cells, void *user);
typedef int ZigVtClearHistory(void *user);
typedef void ZigVtTitle(const char *data, size_t len, bool initial, bool final, void *user);
typedef void ZigVtBell(void *user);

typedef struct {
  ZigVtPushLine *push;
  ZigVtPopLine *pop;
  ZigVtClearHistory *clear;
  ZigVtTitle *title;
  ZigVtBell *bell;
  void *user;
} ZigVtHistoryCallbacks;

VTerm *zig_vt_new(int rows, int cols);
void zig_vt_setup(VTermScreen *screen, ZigVtHistoryCallbacks *callbacks);
void zig_vt_view(const VTerm *vt, ZigVtView *view);
void zig_vt_get_cell(const VTermScreen *screen, VTermPos pos, ZigVtCell *out);

/* Save/restore libvterm's physical cells. Ownership of an allocated line belongs to the caller. */
void *zig_vt_alloc_line(int cols);
void zig_vt_store_line(const VTerm *vt, void *line, int cols, const void *cells);
void zig_vt_restore_line(const VTerm *vt, const void *line, int stored_cols, int cols, void *cells);
void zig_vt_history_cell(const VTerm *vt, const VTermScreen *screen, const void *line, size_t col, ZigVtCell *out);

/* Set button-event coordinates without synthesizing a motion event. */
void zig_vt_mouse_position(VTerm *vt, int row, int col);
void zig_vt_mouse_restore(VTerm *vt, int row, int col, int buttons);

#endif
