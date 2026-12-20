/* FP-486 RAMBENCH. Run in plain DOS with XMS. The PIT measures CPU-visible
 * time, the FPGA reports bus activity over the same kernel invocation. */
#include <conio.h>
#include <i86.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef unsigned long u32;
typedef void * __cdecl kernel(void *, void *, unsigned, unsigned);
extern kernel popread, fetch, pipelined, line, back, chase, dual, scatter, store, stringstore,
              copy, stringcopy, update, shortloop, longloop;

static const struct pattern {
    const char *name;
    kernel *run;
    unsigned stride;
} patterns[] = {
    {"read", fetch, 4}, {"pop", popread, 4}, {"stream", pipelined, 4},
    {"line", line, 16}, {"back", back, 16},
    {"chase", chase, 16}, {"dual", dual, 16}, {"scatter", scatter, 16},
    {"write", store, 4}, {"stos", stringstore, 4}, {"copy", copy, 4},
    {"movs", stringcopy, 4}, {"rmw", update, 4}
};
static const unsigned sizes[] = {1,2,4,6,8,10,12,14,16,20,24,32,48,64,96,128,
                                 192,224,256,288,320,384,512,768,1024,2048,4096};
#define COUNT(a) (sizeof(a)/sizeof((a)[0]))
#define PIT_HZ 1193182.0
#define PORT 0x580
#define MIB (1024UL*1024)

/* Dword offsets in rtl/debug/ram_counters.sv. */
enum { ELAPSED=3, OTHER=5, READS=6, WRITES=7, READ_CLOCKS=8, WRITE_CLOCKS=9,
       BURSTS=10, FIRST=12, FILL=22, DDR_READ=25, NCOUNTERS=32 };
static double wb_mhz;
static unsigned divider;

static unsigned pit(void)
{
    unsigned lo;
    outp(0x43, 0x80);
    lo = inp(0x42);
    return lo | (inp(0x42) << 8);
}

static unsigned time_loop(kernel *run)
{
    unsigned a, b;
    run(NULL, NULL, 64, 1);
    _disable();
    a = pit();
    run(NULL, NULL, 16384, 1);
    b = pit();
    _enable();
    return (a - b) & 65535;
}

/* Insert each new line after a uniformly chosen earlier line. Every
 * line is visited once per lap, with the same permutation on each build. */
struct node { struct node *next; u32 pad[3]; };
static void ring(struct node *p, unsigned lines, u32 seed)
{
    unsigned i;
    p->next = p;
    for (i = 1; i < lines; i++) {
        struct node *prev;
        seed ^= seed << 13;
        seed ^= seed >> 17;
        seed ^= seed << 5;
        prev = p + seed % i;
        p[i].next = prev->next;
        prev->next = p+i;
    }
}

static void measure(const struct pattern *p, unsigned kb, char *base, char *dest, int raw)
{
    unsigned bytes = kb * 1024, offset = 0, ticks = 0, i, reps;
    const unsigned window = 128*1024;
    unsigned long c[NCOUNTERS] = {0};
    kernel *run = p->run;
    int linked = run == chase || run == dual || run == scatter;
    void *cursor = base, *second = base + bytes/2;
    double ops, seconds;
    if (run == dual) {
        ring(cursor, bytes/32, 0x486);
        ring(second, bytes/32, 0x586);
    } else if (linked)
        ring(cursor, bytes/16, 0x486);

    /* Warm a whole lap, including the actual instruction stream. Use
     * contiguous slices for large sets so PIT2 never wraps twice. */
    if (run == popread) {
        for (i = 0; i < bytes; i += window) {
            _disable();
            run(base+i, dest, bytes-i < window ? bytes-i : window, 1);
            _enable();
        }
    } else
        run(base, run == dual ? &second : (void *)dest, bytes, 1);
    reps = (window+bytes-1)/bytes;
    do {
        unsigned n = bytes-offset, start, end;
        void *src = cursor, *dst = dest+offset;
        if (n > window)
            n = window;
        if (!linked)
            src = base + (run == back ? bytes-offset-n : offset);
        if (run == dual)
            dst = &second;
        _disable();
        start = pit();
        cursor = run(src, dst, n, reps);
        end = pit();
        _enable();
        ticks += (start-end) & 65535;
        for (i = ELAPSED; i < NCOUNTERS; i++)
            c[i] += inpd(PORT + i*4);
        offset += n;
    } while (offset < bytes);
    seconds = ticks/PIT_HZ;
    ops = (double)bytes*reps/p->stride;
    printf("%-7s %4u %5.1f %5.1f %5.1f %5.1f %5.2f %6lu %6lu %6lu %5lu\n",
           p->name, kb, 4e-6*ops/seconds, 1e9*seconds/ops,
           4.0*(c[READS]+c[WRITES])*wb_mhz/c[ELAPSED],
           100.0*divider*(c[READ_CLOCKS]+c[WRITE_CLOCKS])/c[ELAPSED],
           c[BURSTS] ? (double)c[FIRST]/c[BURSTS] : 0.,
           c[BURSTS], c[FILL], c[DDR_READ], c[OTHER]);
    if (raw) {
        printf("@ %u",ticks);
        for (i = ELAPSED; i < NCOUNTERS; i++)
            printf("%s%lu", (i-ELAPSED)%8 ? " " : "\n+ ",c[i]);
        printf("\n");
    }
    fflush(stdout);
}

int main(int argc, char **argv)
{
    unsigned i, j, port, fast, slow;
    int raw = argc > 1 && !strcmp(argv[1], "-r");
    const char *name = argc > 1+raw ? argv[1+raw] : "all";
    unsigned size = argc > 2+raw ? atoi(argv[2+raw]) : 0;
    char *data = malloc(8*MIB+8192), *base;
    if (!data)
        return 1;
    base = (char *)(((u32)data + 8191) & ~4095UL);
    memset(base, 0, 8*MIB);
    port = inp(0x61) & 3;
    outp(0x61, 1);
    outp(0x43, 0xb4);
    outp(0x42, 0);
    outp(0x42, 0);
    fast = time_loop(shortloop);
    slow = time_loop(longloop);
    wb_mhz = inpd(PORT+4)/1e6;
    divider = inpd(PORT+8);
    printf("RAMBENCH  core %.1f MHz  fabric %.1f MHz  bus %.2f MHz\n",
           (64.0*16384*PIT_HZ/1e6)/(slow-fast), wb_mhz, wb_mhz/divider);
    puts("pattern  KiB  MB/s ns/op   bus busy% first bursts  fills  DDRrd other");
    for (i=0; i<COUNT(patterns); i++) {
        if (strcmp(name, "all") && strcmp(name, patterns[i].name))
            continue;
        for (j=0; j<COUNT(sizes); j++)
            if (!size || sizes[j] == size)
                measure(&patterns[i], sizes[j], base, base+4*MIB, raw);
    }
    outp(0x61, port);
    puts("RAMBENCH complete\n");
    free(data);
    return 0;
}
