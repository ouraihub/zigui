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
} ZigVtView;

typedef int ZigVtPushLine(int cols, const void *cells, void *user);
typedef int ZigVtPopLine(int cols, void *cells, void *user);
typedef int ZigVtClearHistory(void *user);

typedef struct {
  ZigVtPushLine *push;
  ZigVtPopLine *pop;
  ZigVtClearHistory *clear;
  void *user;
} ZigVtHistoryCallbacks;

VTerm *zig_vt_new(int rows, int cols);
void zig_vt_setup(VTermScreen *screen, ZigVtHistoryCallbacks *callbacks);
void zig_vt_view(const VTerm *vt, ZigVtView *view);
void zig_vt_get_cell(const VTermScreen *screen, VTermPos pos, ZigVtCell *out);

void *zig_vt_alloc_history(size_t cells);
void zig_vt_store_line(const VTerm *vt, void *history, size_t offset, int cols, const void *cells);
void zig_vt_restore_line(const VTerm *vt, const void *history, size_t offset, int stored_cols, int cols, void *cells);
void zig_vt_history_cell(const VTerm *vt, const VTermScreen *screen, const void *history, size_t offset, ZigVtCell *out);

#endif
