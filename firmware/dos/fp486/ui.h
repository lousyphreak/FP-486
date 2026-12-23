/* FP486.EXE's full-screen setup: screen, keyboard, mouse and dialogs. */
#ifndef FP486_UI_H
#define FP486_UI_H

#include "hw.h"

enum { UI_W = 80, UI_H = 25 };

/* Colours, all on dark backgrounds (no blink bit). */
enum {
    A_PAGE = 0x17,      /* the page: light grey on blue */
    A_VALUE = 0x1f,     /* a value on the page */
    A_DIM = 0x13,       /* notes on the page */
    A_HEAD = 0x1e,      /* a heading on the page */
    A_SEL = 0x4f,       /* the selected row: white on red */
    A_BAR = 0x30,       /* the top and bottom bars */
    A_BAR_KEY = 0x3f,   /* a key name on a bar */
    A_BOX = 0x70,       /* a dialog */
    A_BOX_SEL = 0x4f,   /* the selected button or row in a dialog */
    A_ERROR = 0x4e,     /* an error dialog: yellow on red */
    A_INPUT = 0x0f      /* a text field */
};

/* Keys: the character, or the scan code << 8 for keys without one. */
enum {
    K_BS = 8, K_TAB = 9, K_ENTER = 13, K_ESC = 27, K_STAB = 0x0f00,
    K_F1 = 0x3b00, K_F2 = 0x3c00, K_F3 = 0x3d00, K_F4 = 0x3e00, K_F5 = 0x3f00, K_F6 = 0x4000,
    K_F7 = 0x4100, K_F8 = 0x4200, K_F9 = 0x4300, K_F10 = 0x4400,
    K_HOME = 0x4700, K_UP = 0x4800, K_PGUP = 0x4900, K_LEFT = 0x4b00, K_RIGHT = 0x4d00,
    K_END = 0x4f00, K_DOWN = 0x5000, K_PGDN = 0x5100, K_INS = 0x5200, K_DEL = 0x5300,
    K_CLICK = 0x10000,  /* left button pressed at mouse_x, mouse_y */
    K_WHEEL_UP = 0x10001, K_WHEEL_DOWN = 0x10002
};
extern int mouse_x, mouse_y;

/* Takes over the screen (80x25 text), keeping what was there. 0 or -1. */
int ui_open(void);
/* Gives the screen back as it was. */
void ui_close(void);
int ui_active(void);

void ui_fill(int x, int y, int w, int h, u8 attr, int ch);
/* Text at x, y, cut at the right edge; ui_field pads or cuts it to w. */
void ui_text(int x, int y, u8 attr, const char *s);
void ui_field(int x, int y, int w, u8 attr, const char *s);
void ui_box(int x, int y, int w, int h, u8 attr, const char *title);
/* Puts the drawing on the screen. */
void ui_flush(void);

/* The next key or click; 0 after ticks (18.2 a second) without one, or
   never with ticks 0. */
int ui_key(u32 ticks);

/* Dialogs over the current screen, which they put back. */
void ui_message(const char *title, const char *text, int error);
int ui_confirm(const char *title, const char *text);
/* The same, but no if there is no key for this many ticks. */
int ui_confirm_within(const char *title, const char *text, u32 ticks);
/* Edits text (size bytes with the NUL); masked shows asterisks. 1 or 0
   (cancelled). */
int ui_input(const char *title, const char *prompt, char *text, int size, int masked);
/* A list to choose from: the index chosen, or -1. A key in keys (0-ended)
   also ends it, given back in *key with the row it was on; Enter gives
   K_ENTER. */
int ui_list(const char *title, const char *header, const char *const *items, int count, int current,
            const int *keys, int *key);

/* Runs a command with its output captured: a box shows its progress, the
   last line becomes the status line, and a failure shows all of it. The
   command's result. */
int ui_run(const char *title, int (*command)(int argc, char **argv), int argc, char **argv);
/* The status line's text and whether it reports a failure. */
const char *ui_status(int *failed);
void ui_set_status(const char *text);

/* The setup itself (setup.c). */
int ui_setup(void);

#endif
