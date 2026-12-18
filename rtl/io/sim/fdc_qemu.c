// QEMU's floppy controller (hw/block/fdc.c, compiled as fetched) set up as
// QEMU's isa-fdc at 3F0h with IRQ 6 and DMA channel 2, for fdc_tb.cpp.
//
// Drive 0 starts empty and fref_insert() puts a disk in it, as the board
// mounts FDD.IMG after reset; drive 1 is not connected. DMA transfers run
// when the testbench calls fref_dma_run() with the channel's byte count
// and a memory buffer that stands for the channel's address range.
//
// A controller reset drops DREQ, as the board's
// controller does. QEMU keeps it held and ignores the DMA controller's calls
// until the next transfer. fdctrl_reset() is fdc.c's only caller of
// timer_del(), which drops it here. Model the board's drive-select wiring
// and removable media below, outside QEMU's controller implementation.
#include "qemu/osdep.h"
#include "fdc.c"
#include "fdc_ref.h"

struct BlockBackend {
    uint8_t *image;
    uint32_t sectors;
    bool inserted, read_only;
};
struct IRQState { int level; };
struct QEMUTimer {
    void (*cb)(void *);
    void *opaque;
    bool pending;
};
struct IsaDma { int unused; };

static FDCtrl controller;
static DeviceState device;
static struct BlockBackend disk;
static struct IRQState irq_line;
static struct IsaDma dma;
static bool dreq;
static uint8_t *dma_memory;

// ---- QEMU services -----------------------------------------------------------
AioContext *qemu_get_aio_context(void) { return NULL; }
BlockBackend *blk_new(AioContext *ctx, uint64_t perm, uint64_t shared_perm) {
    BlockBackend *blk = calloc(1, sizeof(*blk));
    return blk;
}
bool blk_is_inserted(BlockBackend *blk) { return blk->inserted; }
bool blk_is_writable(BlockBackend *blk) { return blk->inserted && !blk->read_only; }
void blk_get_geometry(BlockBackend *blk, uint64_t *nb_sectors) { *nb_sectors = blk->inserted ? blk->sectors : 0; }
int blk_pread(BlockBackend *blk, int64_t offset, int64_t bytes, void *buf, int flags) {
    if (!blk->inserted) return -1;
    if (offset < 0 || offset + bytes > (int64_t)blk->sectors * 512) return -1;
    memcpy(buf, blk->image + offset, bytes);
    return 0;
}
int blk_pwrite(BlockBackend *blk, int64_t offset, int64_t bytes, const void *buf, int flags) {
    if (!blk->inserted || blk->read_only) return -1;
    if (offset < 0 || offset + bytes > (int64_t)blk->sectors * 512) return -1;
    memcpy(blk->image + offset, buf, bytes);
    return 0;
}

static void hold_dreq(IsaDma *d, int channel) { dreq = true; }
static void release_dreq(IsaDma *d, int channel) { dreq = false; }
static void schedule(IsaDma *d) {}
static int read_memory(IsaDma *d, int channel, void *buf, int pos, int len) {
    memcpy(buf, dma_memory + pos, len);
    return len;
}
static int write_memory(IsaDma *d, int channel, void *buf, int pos, int len) {
    memcpy(dma_memory + pos, buf, len);
    return len;
}
static IsaDmaClass dma_class = {hold_dreq, release_dreq, schedule, read_memory, write_memory};
IsaDmaClass *ISADMA_GET_CLASS(IsaDma *d) { return &dma_class; }

void qemu_set_irq(qemu_irq irq, int level) { irq->level = level; }
int64_t qemu_clock_get_ns(int clock) { return 0; }
QEMUTimer *timer_new_ns(int clock, void (*cb)(void *), void *opaque) {
    QEMUTimer *timer = calloc(1, sizeof(*timer));
    timer->cb = cb;
    timer->opaque = opaque;
    return timer;
}
void timer_mod(QEMUTimer *timer, int64_t expire) { timer->pending = true; }
void timer_del(QEMUTimer *timer) {
    timer->pending = false;
    dreq = false;
}
bool timer_pending(QEMUTimer *timer) { return timer->pending; }
void *qemu_memalign(size_t alignment, size_t size) { return aligned_alloc(alignment, size); }

// ---- Test API --------------------------------------------------------------------
void fref_init(void) {
    memset(&controller, 0, sizeof(controller));
    controller.irq = &irq_line;
    controller.dma_chann = 2;
    controller.dma = &dma;
    controller.fallback = FLOPPY_DRIVE_TYPE_288;
    fdctrl_realize_common(&device, &controller, NULL);
    // An empty drive 0, as floppy_drive_realize() makes it without a disk.
    memset(&disk, 0, sizeof(disk));
    FDrive *drive = &controller.drives[0];
    drive->blk = &disk;
    drive->fdctrl = &controller;
    fd_init(drive);
    drive->drive = FLOPPY_DRIVE_TYPE_AUTO;
    pick_drive_type(drive);
    fd_revalidate(drive);
    fdctrl_reset(&controller, 0);
    // No data rate can produce a valid READ ID on an empty drive.
    controller.drives[0].media_rate = controller.drives[1].media_rate = 0xff;
    dreq = false;
}

void fref_insert(uint8_t *image, uint32_t sectors, int read_only) {
    disk.image = image;
    disk.sectors = sectors;
    disk.inserted = true;
    disk.read_only = read_only;
    fd_change_cb(&controller.drives[0], true, NULL);
    controller.drives[0].head = 0;
    controller.drives[0].sect = 1;
}

void fref_eject(void) {
    disk.inserted = false;
    fd_change_cb(&controller.drives[0], false, NULL);
    controller.drives[0].media_rate = 0xff;
}

uint8_t fref_read(int reg) {
    reg &= 7;
    // isa-fdc maps 3F1h-3F5h and 3F7h.
    if (reg == 0 || reg == 6) return 0xff;
    if (reg == 7) {
        // Only physical drive 0 is wired. DOR selects it independently
        // of the unit in the last command sent to the FIFO.
        int unit = (controller.tdr & FD_TDR_BOOTSEL) >> 2;
        if ((controller.dor & 3) != unit || !(controller.dor & (0x10 << unit)))
            return 0;
        return controller.drives[0].media_changed ? FD_DIR_DSKCHG : 0;
    }
    return fdctrl_read(&controller, reg);
}
void fref_write(int reg, uint8_t value) {
    reg &= 7;
    if (reg == 0 || reg == 6) return;
    // QEMU recalibrates on controller reset. No step pulse reaches the
    // physical drive when writing DOR or DSR.
    bool changed = controller.drives[0].media_changed;
    fdctrl_write(&controller, reg, value);
    if (reg == 2 || reg == 4) controller.drives[0].media_changed = changed;
}
int fref_irq(void) { return irq_line.level; }
int fref_dreq(void) { return dreq; }
int fref_dma_run(uint8_t *memory, int count) {
    dma_memory = memory;
    return fdctrl_transfer_handler(&controller, 2, 0, count);
}
int fref_timer_pending(void) { return controller.result_timer->pending; }
void fref_fire_timer(void) {
    controller.result_timer->pending = false;
    controller.result_timer->cb(controller.result_timer->opaque);
}
uint8_t fref_msr(void) { return controller.msr; }
uint8_t fref_fifo(int i) { return controller.fifo[i]; }
int fref_phase(void) { return controller.phase; }
uint8_t fref_dor(void) { return controller.dor; }
int fref_data_dir(void) { return controller.data_dir; }
uint32_t fref_data_pos(void) { return controller.data_pos; }
uint32_t fref_data_len(void) { return controller.data_len; }
void fref_position(int drive, uint8_t *head, uint8_t *track, uint8_t *sect) {
    FDrive *d = &controller.drives[drive];
    *head = d->head;
    *track = d->track;
    *sect = d->sect;
}
