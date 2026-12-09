// Cue sheet parsing for the CD-ROM drive, shared by the BIOS mount code
// (qmtech_sd.c) and the test bench (rtl/storage/sim). Plain C without any
// library calls, so it builds in either.
//
// It lays out the tracks as 86Box's cdrom_image.c (v6.0, image_load_cue and
// image_process) does for a single-session sheet: the first track gets a
// two-second pre-gap that is not in the file unless INDEX 00 says so, each
// index runs to the next index in the same file (or to the end of the file,
// counted in whole sectors of the track), PREGAP inserts silence before
// index 1, and positions are absolute frames from 00:00:00 (LBA -150).
// Supported: FILE ... BINARY, TRACK nn AUDIO / MODE1/2048 / MODE1/2352 /
// MODE2/2352, INDEX 00 and 01 (later index points are ignored), PREGAP,
// FLAGS, REM, CATALOG, PERFORMER, TITLE, SONGWRITER, ISRC, CDTEXTFILE.
// Rejected: other file types and track modes, POSTGAP, PAUSE/ZERO, multiple
// sessions.
// Frames, bytes and sectors need 32 bits: a 16-bit includer defines
// CUE_U32 and CUE_S32 as long types. FP486.EXE (firmware/dos/fp486) uses it
// as a 32-bit program.
// SPDX-License-Identifier: LGPL-3.0-or-later
#ifndef __QMTECH_CUE_H
#define __QMTECH_CUE_H

#ifndef CUE_U32
#define CUE_U32 unsigned int
#define CUE_S32 int
#endif

#define CUE_MAX_FILES 99
#define CUE_MAX_TRACKS 99
#define CUE_NAME_LEN 96

enum { CUE_INDEX_NONE, CUE_INDEX_ZERO, CUE_INDEX_NORMAL };

struct cue_index {
    int type;
    int file;                   // the file it reads from
    CUE_U32 file_start;         // sectors into the file
    CUE_U32 file_length;
    CUE_U32 start;              // absolute frame
    CUE_U32 length;
};

struct cue_track {
    int number;
    unsigned int attr;          // 0x10 audio, 0x14 data, | FLAGS bits
    unsigned int mode;          // 0 audio, 1 or 2
    unsigned int sector_size;   // bytes per sector in the file
    struct cue_index idx[2];
    // From cue_layout: disc LBAs of index 0 and 1, the LBA where the
    // track's data in its file begins and that sector's byte offset there.
    CUE_S32 index0, index1, data_lba;
    CUE_U32 offset;
};

struct cue_file {
    char name[CUE_NAME_LEN];
    CUE_U32 bytes;              // set by the caller before cue_layout
    CUE_U32 sector;             // the card sector it starts at, for the caller
};

struct cue_sheet {
    int files, tracks;
    struct cue_file file[CUE_MAX_FILES];
    struct cue_track track[CUE_MAX_TRACKS];
    CUE_S32 leadout;            // disc LBA
};

static int
cue_space(char c)
{
    return c == ' ' || c == '\t';
}

// The next token of a line, unquoted; keywords upper-cased. Returns 0 on
// an unterminated quote.
static int
cue_token(const char **line, const char *end, char *out, int size, int upper)
{
    const char *s = *line;
    int quote = 0, n = 0;
    while (s < end && cue_space(*s))
        s++;
    while (s < end) {
        char c = *s;
        if (c == '"') {
            quote ^= 1;
            s++;
            continue;
        }
        if (!quote && cue_space(c))
            break;
        if (upper && c >= 'a' && c <= 'z')
            c -= 'a' - 'A';
        if (n < size - 1)
            out[n++] = c;
        s++;
    }
    out[n] = 0;
    *line = s;
    return !quote;
}

static int
cue_equal(const char *a, const char *b)
{
    while (*a && *a == *b)
        a++, b++;
    return *a == *b;
}

static int
cue_number(const char *s, CUE_U32 *value)
{
    CUE_U32 v = 0;
    if (!*s)
        return 0;
    for (; *s; s++) {
        if (*s < '0' || *s > '9')
            return 0;
        v = v * 10 + (*s - '0');
    }
    *value = v;
    return 1;
}

static int
cue_frames(const char *s, CUE_U32 *frames)
{
    CUE_U32 part[3] = { 0, 0, 0 };
    int p = 0, digits = 0;
    for (; *s; s++) {
        if (*s == ':') {
            if (!digits || ++p > 2)
                return 0;
            digits = 0;
        } else if (*s >= '0' && *s <= '9') {
            part[p] = part[p] * 10 + (*s - '0');
            digits++;
        } else
            return 0;
    }
    if (p != 2 || !digits)
        return 0;
    *frames = (part[0] * 60 + part[1]) * 75 + part[2];
    return 1;
}

// Parse the sheet's text into files and tracks.
static const char *
cue_parse(struct cue_sheet *cs, const char *text, unsigned int len)
{
    const char *end = text + len;
    char word[CUE_NAME_LEN];
    struct cue_track *ct = 0;
    int file = -1;

    cs->files = cs->tracks = 0;
    if (len >= 3 && (unsigned char)text[0] == 0xef && (unsigned char)text[1] == 0xbb
        && (unsigned char)text[2] == 0xbf)
        text += 3;
    while (text < end) {
        const char *eol = text;
        while (eol < end && *eol != '\n' && *eol != '\r')
            eol++;
        const char *line = text;
        text = eol;
        while (text < end && (*text == '\n' || *text == '\r'))
            text++;

        if (!cue_token(&line, eol, word, sizeof(word), 1))
            return "unterminated quote in the cue sheet";
        if (!word[0] || cue_equal(word, "REM") || cue_equal(word, "CATALOG")
            || cue_equal(word, "PERFORMER") || cue_equal(word, "TITLE")
            || cue_equal(word, "SONGWRITER") || cue_equal(word, "ISRC")
            || cue_equal(word, "CDTEXTFILE"))
            continue;
        if (cue_equal(word, "FILE")) {
            if (cs->files == CUE_MAX_FILES)
                return "too many files in the cue sheet";
            struct cue_file *f = &cs->file[cs->files];
            if (!cue_token(&line, eol, f->name, sizeof(f->name), 0) || !f->name[0])
                return "bad FILE line";
            if (!cue_token(&line, eol, word, sizeof(word), 1) || !cue_equal(word, "BINARY"))
                return "only BINARY files are supported";
            f->bytes = f->sector = 0;
            file = cs->files++;
        } else if (cue_equal(word, "TRACK")) {
            CUE_U32 number;
            if (file < 0)
                return "TRACK before FILE";
            if (cs->tracks == CUE_MAX_TRACKS)
                return "too many tracks";
            if (!cue_token(&line, eol, word, sizeof(word), 0) || !cue_number(word, &number)
                || number < 1 || number > 99)
                return "bad track number";
            ct = &cs->track[cs->tracks++];
            ct->number = (int)number;
            for (int i = 0; i < 2; i++) {
                ct->idx[i].type = CUE_INDEX_NONE;
                ct->idx[i].file = file;
                ct->idx[i].file_start = ct->idx[i].file_length = 0;
                ct->idx[i].start = ct->idx[i].length = 0;
            }
            cue_token(&line, eol, word, sizeof(word), 1);
            if (cue_equal(word, "AUDIO")) {
                ct->attr = 0x10;
                ct->mode = 0;
                ct->sector_size = 2352;
            } else if (cue_equal(word, "MODE1/2048") || cue_equal(word, "MODE1/2352")
                       || cue_equal(word, "MODE2/2352")) {
                ct->attr = 0x14;
                ct->mode = word[4] - '0';
                ct->sector_size = word[7] == '0' ? 2048 : 2352;
            } else
                return "unsupported track mode";
        } else if (cue_equal(word, "INDEX")) {
            CUE_U32 n, frames;
            if (!ct)
                return "INDEX before TRACK";
            if (!cue_token(&line, eol, word, sizeof(word), 0) || !cue_number(word, &n))
                return "bad index number";
            if (!cue_token(&line, eol, word, sizeof(word), 0) || !cue_frames(word, &frames))
                return "bad index time";
            if (n > 1)
                continue;
            ct->idx[n].type = CUE_INDEX_NORMAL;
            ct->idx[n].file = file;
            ct->idx[n].file_start = frames;
        } else if (cue_equal(word, "PREGAP")) {
            CUE_U32 frames;
            if (!ct)
                return "PREGAP before TRACK";
            if (!cue_token(&line, eol, word, sizeof(word), 0) || !cue_frames(word, &frames))
                return "bad PREGAP time";
            ct->idx[0].type = CUE_INDEX_ZERO;
            ct->idx[0].length = frames;
        } else if (cue_equal(word, "FLAGS")) {
            if (!ct)
                return "FLAGS before TRACK";
            while (cue_token(&line, eol, word, sizeof(word), 0) && word[0]) {
                // 86Box looks for the flag anywhere in the first word only.
                for (const char *w = word; *w; w++) {
                    if (w[0] == 'P' && w[1] == 'R' && w[2] == 'E')
                        ct->attr |= 0x01;
                    if (w[0] == 'D' && w[1] == 'C' && w[2] == 'P')
                        ct->attr |= 0x02;
                    if (w[0] == '4' && w[1] == 'C' && w[2] == 'H')
                        ct->attr |= 0x08;
                }
                break;
            }
        } else
            return "unsupported cue sheet command";
    }
    if (!cs->tracks)
        return "no tracks in the cue sheet";
    for (int t = 0; t < cs->tracks; t++)
        if (cs->track[t].idx[1].type != CUE_INDEX_NORMAL)
            return "track without INDEX 01";
    return 0;
}

// Lay the tracks out once each file's length is known (86Box's passes 2-4).
static const char *
cue_layout(struct cue_sheet *cs)
{
    CUE_U32 tf_len = 0, pos = 0;
    int tf = -1;

    // The first track's pre-gap.
    if (cs->track[0].idx[0].type == CUE_INDEX_NONE) {
        cs->track[0].idx[0].type = CUE_INDEX_ZERO;
        cs->track[0].idx[0].length = 150;
    }
    // Lengths in the files, from the end.
    for (int t = cs->tracks - 1; t >= 0; t--) {
        struct cue_track *ct = &cs->track[t];
        for (int j = 1; j >= 0; j--) {
            struct cue_index *ci = &ct->idx[j];
            if (ci->file != tf) {
                tf = ci->file;
                tf_len = cs->file[tf].bytes / ct->sector_size;
            }
            if (ci->type == CUE_INDEX_NORMAL) {
                if (ci->file_start > tf_len)
                    return "index beyond the end of its file";
                ci->file_length = tf_len - ci->file_start;
                tf_len -= ci->file_length;
            } else
                ci->file_start = tf_len;
        }
    }
    // Positions on the disc.
    for (int t = 0; t < cs->tracks; t++) {
        struct cue_track *ct = &cs->track[t];
        for (int j = 0; j < 2; j++) {
            struct cue_index *ci = &ct->idx[j];
            ci->start = pos;
            if (ci->type == CUE_INDEX_ZERO)
                pos += ci->length;
            else if (ci->type == CUE_INDEX_NORMAL) {
                ci->length = ci->file_length;
                pos += ci->file_length;
            }
        }
        const struct cue_index *first = ct->idx[0].type == CUE_INDEX_NORMAL ? &ct->idx[0] : &ct->idx[1];
        ct->index0 = (CUE_S32)ct->idx[0].start - 150;
        ct->index1 = (CUE_S32)ct->idx[1].start - 150;
        ct->data_lba = (CUE_S32)first->start - 150;
        ct->offset = first->file_start * ct->sector_size;
    }
    cs->leadout = (CUE_S32)pos - 150;
    return 0;
}

// The card sectors the disc's files take: the SD engine's slot 2 covers just
// these, so that the board's DOS tool can write the rest of the card. Each
// file's sector (and *sub, a .SUB file's, 0 for none) becomes relative to
// *base, which the drive reads from. A subchannel sector of 0 would read as
// none, so a .SUB file never starts at *base.
static inline void
cue_extent(struct cue_sheet *cs, CUE_U32 *sub, CUE_U32 sub_bytes, CUE_U32 *base, CUE_U32 *count)
{
    CUE_U32 lo = 0xffffffffUL, hi = 0;
    for (int i = 0; i < cs->files; i++) {
        CUE_U32 start = cs->file[i].sector, end = start + (cs->file[i].bytes + 511) / 512;
        if (start < lo)
            lo = start;
        if (end > hi)
            hi = end;
    }
    if (*sub) {
        CUE_U32 end = *sub + (sub_bytes + 511) / 512;
        if (*sub <= lo)
            lo = *sub - 1;
        if (end > hi)
            hi = end;
    }
    for (int i = 0; i < cs->files; i++)
        cs->file[i].sector -= lo;
    if (*sub)
        *sub -= lo;
    *base = lo;
    *count = hi - lo;
}

#endif
