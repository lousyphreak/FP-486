/* The setup UI's screen, keyboard, mouse and dialogs, and the output layer
 * that lets the UI run the commands.
 *
 * Drawing goes to a back buffer; ui_flush copies the cells that changed to
 * the text screen at B8000h with the mouse cursor hidden. Keys come from
 * the BIOS (INT 16h), the mouse from its driver (INT 33h) when one is
 * loaded. The Linux build (FP486_HOST) keeps the screen in memory and takes
 * its keys from FP486_KEYS, printing the screen on "snap".
 */
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifndef FP486_HOST
#include <bios.h>
#include <i86.h>
#endif

#include "fp486.h"
#include "ui.h"

int mouse_x, mouse_y;

static u16 back[UI_H][UI_W], shown[UI_H][UI_W];
static int active;

/* ---- Output -------------------------------------------------------------- */

static int capturing;
static char captured[4096], current_line[160], status_line[160];
static size_t captured_length, current_length;
static int status_failed;
static const char *work_title;

static void draw_work(void);

static void take(const char *text)
{
    for (; *text; text++) {
        if (*text == '\n') {
            current_line[current_length] = 0;
            if (current_length) {
                size_t n = current_length;
                if (captured_length + n + 2 < sizeof(captured)) {
                    memcpy(captured + captured_length, current_line, n);
                    captured_length += n;
                    captured[captured_length++] = '\n';
                    captured[captured_length] = 0;
                }
                snprintf(status_line, sizeof(status_line), "%s", current_line);
            }
            current_length = 0;
        } else if (*text == '\r') {
            current_length = 0;
        } else if (current_length + 1 < sizeof(current_line)) {
            current_line[current_length++] = *text;
        }
    }
    current_line[current_length] = 0;
    if (capturing)
        draw_work();
}

int out(const char *format, ...)
{
    va_list args;
    int n;
    va_start(args, format);
    if (!active) {
        n = vprintf(format, args);
    } else {
        char text[512];
        n = vsnprintf(text, sizeof(text), format, args);
        take(text);
    }
    va_end(args);
    return n;
}

int outs(const char *text)
{
    if (!active)
        return puts(text);
    take(text);
    take("\n");
    return 1;
}

int outc(int c)
{
    char text[2];
    if (!active)
        return putchar(c);
    text[0] = (char)c;
    text[1] = 0;
    take(text);
    return c;
}

int copy_stopped(void)
{
    return 0;
}

const char *ui_status(int *failed)
{
    if (failed)
        *failed = status_failed;
    return status_line;
}

void ui_set_status(const char *text)
{
    snprintf(status_line, sizeof(status_line), "%s", text);
    status_failed = 0;
}

/* ---- Platform: screen, keys, mouse ------------------------------------------ */

#ifdef FP486_HOST

static u16 vram[UI_H * UI_W];
static const char *keys_left;
static int keys_exhausted;

/* CP437 as ASCII for the dump. */
static char plain(u8 c)
{
    switch (c) {
    case 0xc4: case 0xcd: return '-';
    case 0xb3: case 0xba: return '|';
    case 0xda: case 0xbf: case 0xc0: case 0xd9: case 0xc9: case 0xbb: case 0xc8: case 0xbc:
    case 0xc3: case 0xb4: case 0xc2: case 0xc1: return '+';
    case 0x18: case 0x1e: return '^';
    case 0x19: case 0x1f: return 'v';
    case 0x1a: case 0x10: return '>';
    case 0x1b: case 0x11: return '<';
    case 0xdb: case 0xb2: return '#';
    case 0xb0: case 0xb1: return '.';
    case 0xfe: case 0x07: case 0xf9: return '*';
    case 0xaf: return '~';
    }
    return c >= 0x20 && c < 0x7f ? (char)c : '?';
}

/* The screen as text; a '>' in the margin marks rows with selected cells
   (A_SEL). */
static void dump(void)
{
    int x, y;
    printf("+--------------------------------------------------------------------------------+\n");
    for (y = 0; y < UI_H; y++) {
        char line[UI_W + 1];
        int selected = 0;
        for (x = 0; x < UI_W; x++) {
            u16 cell = vram[y * UI_W + x];
            line[x] = plain((u8)cell);
            selected |= (cell >> 8) == A_SEL;
        }
        line[UI_W] = 0;
        printf("%c%s|\n", selected ? '>' : '|', line);
    }
    printf("+--------------------------------------------------------------------------------+\n");
}

static int platform_open(void)
{
    keys_left = getenv("FP486_KEYS");
    if (!keys_left)
        keys_left = "";
    return 0;
}

static void platform_close(void)
{
}

static void put_cell(int x, int y, u16 cell)
{
    vram[y * UI_W + x] = cell;
}

static int next_token(char *token, size_t size)
{
    size_t n = 0;
    while (*keys_left == ' ')
        keys_left++;
    if (!*keys_left)
        return 0;
    while (*keys_left && *keys_left != ' ' && n + 1 < size)
        token[n++] = *keys_left++;
    token[n] = 0;
    return 1;
}

/* Tokens: up down left right home end pgup pgdn enter esc tab stab bs del
   ins space f1..f10, t:text (typed, _ for a space), c:x,y (a click),
   wu wd (the wheel), snap (print the screen). Past the end: Esc, and after
   a thousand of them the test has hung. */
int ui_key(u32 ticks)
{
    static const struct { const char *name; int key; } names[] = {
        { "up", K_UP }, { "down", K_DOWN }, { "left", K_LEFT }, { "right", K_RIGHT }, { "home", K_HOME },
        { "end", K_END }, { "pgup", K_PGUP }, { "pgdn", K_PGDN }, { "enter", K_ENTER }, { "esc", K_ESC },
        { "tab", K_TAB }, { "stab", K_STAB }, { "bs", K_BS }, { "del", K_DEL }, { "ins", K_INS },
        { "space", ' ' }, { "f1", K_F1 }, { "f2", K_F2 }, { "f3", K_F3 }, { "f4", K_F4 }, { "f5", K_F5 },
        { "f6", K_F6 }, { "f7", K_F7 }, { "f8", K_F8 }, { "f9", K_F9 }, { "f10", K_F10 },
        { "wu", K_WHEEL_UP }, { "wd", K_WHEEL_DOWN },
    };
    static char token[128];
    static const char *typing;
    char *end;
    size_t i;
    (void)ticks;
    ui_flush();
    for (;;) {
        if (typing && *typing) {
            char c = *typing++;
            return c == '_' ? ' ' : (u8)c;
        }
        typing = NULL;
        if (!next_token(token, sizeof(token))) {
            if (++keys_exhausted > 1000) {
                fprintf(stderr, "host: the UI did not exit\n");
                exit(97);
            }
            return K_ESC;
        }
        if (!strcmp(token, "snap")) {
            dump();
            continue;
        }
        if (!strncmp(token, "t:", 2)) {
            typing = token + 2;
            continue;
        }
        if (!strncmp(token, "c:", 2)) {
            mouse_x = (int)strtol(token + 2, &end, 10);
            mouse_y = *end == ',' ? (int)strtol(end + 1, NULL, 10) : 0;
            return K_CLICK;
        }
        for (i = 0; i < sizeof(names) / sizeof(names[0]); i++)
            if (!strcmp(token, names[i].name))
                return names[i].key;
        fprintf(stderr, "host: unknown key %s\n", token);
        exit(96);
    }
}

#else

static u16 *const vram = (u16 *)0xb8000;
static u16 saved[UI_H * UI_W];
static int saved_cursor, saved_shape, mouse, wheel, buttons;

static void bios(int number, union REGS *r)
{
    int386(number, r, r);
}

static int mouse_call(int ax, union REGS *r)
{
    memset(r, 0, sizeof(*r));
    r->w.ax = (unsigned short)ax;
    bios(0x33, r);
    return r->w.ax;
}

static void mouse_show(int show)
{
    union REGS r;
    if (mouse)
        mouse_call(show ? 1 : 2, &r);
}

static int platform_open(void)
{
    union REGS r;
    u8 mode = *(volatile u8 *)0x449;
    if (mode != 2 && mode != 3) {
        memset(&r, 0, sizeof(r));
        r.w.ax = 0x0003;
        bios(0x10, &r);
    }
    memcpy(saved, vram, sizeof(saved));
    memset(&r, 0, sizeof(r));
    r.h.ah = 0x03;
    bios(0x10, &r);
    saved_cursor = r.w.dx;
    saved_shape = r.w.cx;
    memset(&r, 0, sizeof(r));
    r.h.ah = 0x01;
    r.w.cx = 0x2000;
    bios(0x10, &r);
    mouse = mouse_call(0, &r) == 0xffff;
    /* CuteMouse's wheel API reports the wheel in BH of function 3. */
    wheel = mouse && mouse_call(0x11, &r) == 0x574d;
    buttons = 0;
    mouse_show(1);
    return 0;
}

static void platform_close(void)
{
    union REGS r;
    mouse_show(0);
    memcpy(vram, saved, sizeof(saved));
    memset(&r, 0, sizeof(r));
    r.h.ah = 0x01;
    r.w.cx = (unsigned short)saved_shape;
    bios(0x10, &r);
    memset(&r, 0, sizeof(r));
    r.h.ah = 0x02;
    r.w.dx = (unsigned short)saved_cursor;
    bios(0x10, &r);
}

static void put_cell(int x, int y, u16 cell)
{
    vram[y * UI_W + x] = cell;
}

int ui_key(u32 ticks)
{
    u32 start = BIOS_TICKS;
    ui_flush();
    for (;;) {
        union REGS r;
        /* INT 16h AH=11h answers in ZF, which REGS does not carry (its
           cflag is the carry alone): the C library reads it. */
        if (_bios_keybrd(_NKEYBRD_READY)) {
            unsigned code = _bios_keybrd(_NKEYBRD_READ);
            u8 ascii = (u8)code;
            return ascii && ascii != 0xe0 ? ascii : (int)(code & 0xff00);
        }
        if (mouse) {
            int now = mouse_call(3, &r), pressed;
            int motion = wheel ? (signed char)r.h.bh : 0;
            now = r.w.bx & 3;
            pressed = now & ~buttons;
            buttons = now;
            mouse_x = r.w.cx / 8;
            mouse_y = r.w.dx / 8;
            if (pressed & 1)
                return K_CLICK;
            if (pressed & 2)
                return K_ESC;
            if (motion)
                return motion < 0 ? K_WHEEL_UP : K_WHEEL_DOWN;
        }
        if (ticks && BIOS_TICKS - start >= ticks)
            return 0;
        /* Give the time to DOS (and any TSR) while idle. */
        memset(&r, 0, sizeof(r));
        r.w.ax = 0x1680;
        bios(0x2f, &r);
    }
}

#endif

/* ---- Drawing ---------------------------------------------------------------- */

int ui_active(void)
{
    return active;
}

int ui_open(void)
{
    if (platform_open())
        return -1;
    memset(shown, 0xff, sizeof(shown));
    ui_fill(0, 0, UI_W, UI_H, A_PAGE, ' ');
    active = 1;
    return 0;
}

void ui_close(void)
{
    if (!active)
        return;
    active = 0;
    platform_close();
}

void ui_fill(int x, int y, int w, int h, u8 attr, int ch)
{
    int i, j;
    for (j = y; j < y + h; j++)
        for (i = x; i < x + w; i++)
            if (i >= 0 && i < UI_W && j >= 0 && j < UI_H)
                back[j][i] = (u16)(attr << 8 | (u8)ch);
}

void ui_text(int x, int y, u8 attr, const char *s)
{
    if (y < 0 || y >= UI_H)
        return;
    for (; *s && x < UI_W; s++, x++)
        if (x >= 0)
            back[y][x] = (u16)(attr << 8 | (u8)*s);
}

void ui_field(int x, int y, int w, u8 attr, const char *s)
{
    int i;
    size_t n = strlen(s);
    if (y < 0 || y >= UI_H)
        return;
    for (i = 0; i < w && x + i < UI_W; i++) {
        u8 c = i < (int)n ? (u8)s[i] : ' ';
        /* A cut text ends in an ellipsis. */
        if ((int)n > w && i == w - 1)
            c = 0xaf;
        if (x + i >= 0)
            back[y][x + i] = (u16)(attr << 8 | c);
    }
}

void ui_box(int x, int y, int w, int h, u8 attr, const char *title)
{
    int i;
    ui_fill(x, y, w, h, attr, ' ');
    for (i = x + 1; i < x + w - 1; i++) {
        ui_fill(i, y, 1, 1, attr, 0xc4);
        ui_fill(i, y + h - 1, 1, 1, attr, 0xc4);
    }
    for (i = y + 1; i < y + h - 1; i++) {
        ui_fill(x, i, 1, 1, attr, 0xb3);
        ui_fill(x + w - 1, i, 1, 1, attr, 0xb3);
    }
    ui_fill(x, y, 1, 1, attr, 0xda);
    ui_fill(x + w - 1, y, 1, 1, attr, 0xbf);
    ui_fill(x, y + h - 1, 1, 1, attr, 0xc0);
    ui_fill(x + w - 1, y + h - 1, 1, 1, attr, 0xd9);
    if (title && *title) {
        char t[80];
        snprintf(t, sizeof(t), " %s ", title);
        ui_text(x + (w - (int)strlen(t)) / 2, y, attr, t);
    }
}

void ui_flush(void)
{
    int x, y, changed = 0;
    for (y = 0; y < UI_H && !changed; y++)
        changed = memcmp(back[y], shown[y], sizeof(back[y])) != 0;
    if (!changed)
        return;
#ifndef FP486_HOST
    mouse_show(0);
#endif
    for (y = 0; y < UI_H; y++)
        for (x = 0; x < UI_W; x++)
            if (back[y][x] != shown[y][x]) {
                put_cell(x, y, back[y][x]);
                shown[y][x] = back[y][x];
            }
#ifndef FP486_HOST
    mouse_show(1);
#endif
}

/* ---- Dialogs ------------------------------------------------------------------ */

static u16 under[UI_H][UI_W];

static void save_screen(void)
{
    memcpy(under, back, sizeof(back));
}

static void restore_screen(void)
{
    memcpy(back, under, sizeof(back));
}

static int inside(int x, int y, int w, int h)
{
    return mouse_x >= x && mouse_x < x + w && mouse_y >= y && mouse_y < y + h;
}

/* Text cut into lines of at most width; the number of lines. */
static int wrap(const char *text, char lines[][76], int max_lines, int width)
{
    int n = 0;
    while (*text && n < max_lines) {
        int len = 0, cut = -1;
        while (text[len] && text[len] != '\n' && len < width) {
            if (text[len] == ' ')
                cut = len;
            len++;
        }
        if (text[len] && text[len] != '\n' && cut > 0)
            len = cut;
        memcpy(lines[n], text, (size_t)len);
        lines[n][len] = 0;
        n++;
        text += len;
        if (*text == '\n' || *text == ' ')
            text++;
    }
    return n;
}

static void buttons_draw(int x, int y, const char *const *labels, int count, int selected, u8 attr)
{
    int i;
    for (i = 0; i < count; i++) {
        char b[20];
        snprintf(b, sizeof(b), "[ %s ]", labels[i]);
        ui_text(x, y, i != selected ? attr : attr == A_ERROR ? A_BOX : A_BOX_SEL, b);
        x += (int)strlen(b) + 2;
    }
}

static int buttons_width(const char *const *labels, int count)
{
    int i, w = 0;
    for (i = 0; i < count; i++)
        w += (int)strlen(labels[i]) + 6;
    return w - 2;
}

/* A box with text and buttons: the button chosen, or -1 for Esc. */
/* Without a key for so long, a dialog is cancelled. 0: never. */
static u32 dialog_ticks;

static int dialog(const char *title, const char *text, const char *const *labels, int count, int selected,
                  u8 attr)
{
    static char lines[16][76];
    int n = wrap(text, lines, 16, 68), w = 0, h, x, y, i, bx, by;
    for (i = 0; i < n; i++)
        if ((int)strlen(lines[i]) > w)
            w = (int)strlen(lines[i]);
    if (buttons_width(labels, count) > w)
        w = buttons_width(labels, count);
    if ((int)strlen(title) + 4 > w)
        w = (int)strlen(title) + 4;
    w += 6;
    h = n + 5;
    x = (UI_W - w) / 2;
    y = (UI_H - h) / 2;
    save_screen();
    for (;;) {
        int key;
        ui_box(x, y, w, h, attr, title);
        for (i = 0; i < n; i++)
            ui_text(x + 3, y + 2 + i, attr, lines[i]);
        bx = x + (w - buttons_width(labels, count)) / 2;
        by = y + h - 2;
        buttons_draw(bx, by, labels, count, selected, attr);
        key = ui_key(dialog_ticks);
        if (key == K_ESC || key == 0) {
            restore_screen();
            return -1;
        }
        if (key == K_ENTER || key == ' ') {
            restore_screen();
            return selected;
        }
        if (key == K_LEFT || key == K_STAB)
            selected = (selected + count - 1) % count;
        else if (key == K_RIGHT || key == K_TAB)
            selected = (selected + 1) % count;
        else if (key == K_CLICK && mouse_y == by) {
            int px = bx;
            for (i = 0; i < count; i++) {
                int bw = (int)strlen(labels[i]) + 4;
                if (mouse_x >= px && mouse_x < px + bw) {
                    restore_screen();
                    return i;
                }
                px += bw + 2;
            }
        } else if (key == K_CLICK && !inside(x, y, w, h)) {
            restore_screen();
            return -1;
        } else if (key > 0 && key < 0x100) {
            /* A button's first letter. */
            for (i = 0; i < count; i++)
                if ((labels[i][0] | 0x20) == (key | 0x20)) {
                    restore_screen();
                    return i;
                }
        }
    }
}

void ui_message(const char *title, const char *text, int error)
{
    static const char *const ok[] = { "OK" };
    dialog(title, text, ok, 1, 0, error ? A_ERROR : A_BOX);
}

int ui_confirm(const char *title, const char *text)
{
    static const char *const yes_no[] = { "Yes", "No" };
    return dialog(title, text, yes_no, 2, 1, A_BOX) == 0;
}

int ui_confirm_within(const char *title, const char *text, u32 ticks)
{
    int yes;
    dialog_ticks = ticks;
    yes = ui_confirm(title, text);
    dialog_ticks = 0;
    return yes;
}

int ui_input(const char *title, const char *prompt, char *text, int size, int masked)
{
    static char lines[4][76];
    char edit[128];
    int n = wrap(prompt, lines, 4, 64), w = 70, h = n + 6, x = (UI_W - w) / 2, y = (UI_H - h) / 2;
    int length, cursor, first = 0, i, field = w - 6;
    if (size > (int)sizeof(edit))
        size = (int)sizeof(edit);
    snprintf(edit, (size_t)size, "%s", text);
    length = cursor = (int)strlen(edit);
    save_screen();
    for (;;) {
        static const char *const labels[] = { "OK", "Cancel" };
        char view[80];
        int key, bx;
        ui_box(x, y, w, h, A_BOX, title);
        for (i = 0; i < n; i++)
            ui_text(x + 3, y + 2 + i, A_BOX, lines[i]);
        if (cursor < first)
            first = cursor;
        if (cursor > first + field - 1)
            first = cursor - field + 1;
        for (i = 0; i < field; i++) {
            int at = first + i;
            view[i] = at < length ? (masked ? '*' : edit[at]) : ' ';
        }
        view[field] = 0;
        ui_text(x + 3, y + 2 + n + 1, A_INPUT, view);
        ui_fill(x + 3 + cursor - first, y + 2 + n + 1, 1, 1, A_SEL, cursor < length ? (masked ? '*' : edit[cursor]) : ' ');
        bx = x + (w - buttons_width(labels, 2)) / 2;
        buttons_draw(bx, y + h - 2, labels, 2, -1, A_BOX);
        key = ui_key(0);
        if (key == K_ESC || (key == K_CLICK && mouse_y == y + h - 2 && mouse_x >= bx + 8)) {
            restore_screen();
            return 0;
        }
        if (key == K_ENTER || (key == K_CLICK && mouse_y == y + h - 2 && mouse_x >= bx && mouse_x < bx + 6)) {
            restore_screen();
            snprintf(text, (size_t)size, "%s", edit);
            memset(edit, 0, sizeof(edit));
            return 1;
        }
        if (key == K_LEFT && cursor > 0)
            cursor--;
        else if (key == K_RIGHT && cursor < length)
            cursor++;
        else if (key == K_HOME)
            cursor = 0;
        else if (key == K_END)
            cursor = length;
        else if (key == K_BS && cursor > 0) {
            memmove(edit + cursor - 1, edit + cursor, (size_t)(length - cursor + 1));
            cursor--;
            length--;
        } else if (key == K_DEL && cursor < length) {
            memmove(edit + cursor, edit + cursor + 1, (size_t)(length - cursor));
            length--;
        } else if (key >= 0x20 && key < 0x100 && key != 0x7f && length + 1 < size) {
            memmove(edit + cursor + 1, edit + cursor, (size_t)(length - cursor + 1));
            edit[cursor++] = (char)key;
            length++;
        }
    }
}

int ui_list(const char *title, const char *header, const char *const *items, int count, int current,
            const int *keys, int *key_out)
{
    int w = 0, h, x, y, rows, first = 0, i;
    for (i = 0; i < count; i++)
        if ((int)strlen(items[i]) > w)
            w = (int)strlen(items[i]);
    if (header && (int)strlen(header) > w)
        w = (int)strlen(header);
    if ((int)strlen(title) + 4 > w)
        w = (int)strlen(title) + 4;
    if (w < 20)
        w = 20;
    if (w > 74)
        w = 74;
    w += 4;
    rows = count < 1 ? 1 : count > 15 ? 15 : count;
    h = rows + 2 + (header ? 2 : 0);
    x = (UI_W - w) / 2;
    y = (UI_H - h) / 2;
    if (current < 0 || current >= count)
        current = 0;
    if (key_out)
        *key_out = 0;
    save_screen();
    for (;;) {
        int key, top = y + 1 + (header ? 2 : 0), k;
        if (current < first)
            first = current;
        if (current >= first + rows)
            first = current - rows + 1;
        ui_box(x, y, w, h, A_BOX, title);
        if (header) {
            ui_field(x + 2, y + 1, w - 4, A_BOX, header);
            ui_fill(x + 1, y + 2, w - 2, 1, A_BOX, 0xc4);
        }
        if (!count)
            ui_text(x + 2, top, A_BOX, "(none)");
        for (i = 0; i < rows && first + i < count; i++)
            ui_field(x + 1, top + i, w - 2, first + i == current ? A_BOX_SEL : A_BOX, "");
        for (i = 0; i < rows && first + i < count; i++)
            ui_field(x + 2, top + i, w - 4, first + i == current ? A_BOX_SEL : A_BOX, items[first + i]);
        if (first > 0)
            ui_fill(x + w - 1, top, 1, 1, A_BOX, 0x1e);
        if (first + rows < count)
            ui_fill(x + w - 1, top + rows - 1, 1, 1, A_BOX, 0x1f);
        key = ui_key(0);
        for (k = 0; keys && keys[k]; k++)
            if (key == keys[k] && count) {
                restore_screen();
                if (key_out)
                    *key_out = key;
                return current;
            }
        switch (key) {
        case K_ESC:
            restore_screen();
            return -1;
        case K_ENTER:
            if (!count)
                break;
            restore_screen();
            if (key_out)
                *key_out = K_ENTER;
            return current;
        case K_UP: case K_WHEEL_UP:
            if (current > 0)
                current--;
            break;
        case K_DOWN: case K_WHEEL_DOWN:
            if (current + 1 < count)
                current++;
            break;
        case K_PGUP:
            current = current > rows ? current - rows : 0;
            break;
        case K_PGDN:
            current = current + rows < count ? current + rows : count - 1;
            break;
        case K_HOME:
            current = 0;
            break;
        case K_END:
            current = count - 1;
            break;
        case K_CLICK:
            if (inside(x + 1, top, w - 2, rows) && first + mouse_y - top < count) {
                int row = first + mouse_y - top;
                if (row == current) {
                    restore_screen();
                    if (key_out)
                        *key_out = K_ENTER;
                    return current;
                }
                current = row;
            } else if (!inside(x, y, w, h)) {
                restore_screen();
                return -1;
            }
            break;
        default:
            /* Jump to the next item starting with the letter. */
            if (key > 0x20 && key < 0x7f && count) {
                for (i = 1; i <= count; i++) {
                    const char *s = items[(current + i) % count];
                    while (*s == ' ')
                        s++;
                    if ((*s | 0x20) == (key | 0x20)) {
                        current = (current + i) % count;
                        break;
                    }
                }
            }
        }
    }
}

/* ---- Running a command ----------------------------------------------------------- */

static void draw_work(void)
{
    int w = 64, x = (UI_W - w) / 2, y = 10;
    ui_box(x, y, w, 5, A_BOX, work_title);
    ui_field(x + 3, y + 2, w - 6, A_BOX, current_line[0] ? current_line : "Working...");
    ui_flush();
}

int ui_run(const char *title, int (*command)(int argc, char **argv), int argc, char **argv)
{
    int rc;
    captured_length = 0;
    captured[0] = 0;
    current_length = 0;
    current_line[0] = 0;
    status_line[0] = 0;
    work_title = title;
    save_screen();
    capturing = 1;
    draw_work();
    rc = command(argc, argv);
    if (current_length)
        take("\n");
    capturing = 0;
    restore_screen();
    status_failed = rc != 0;
    if (rc)
        ui_message(title, captured[0] ? captured : "It failed.", 1);
    return rc;
}
