// What QEMU's hw/block/fdc.c needs from the rest of QEMU, reduced to the
// parts the floppy controller uses: types, the VMState and property tables
// (kept only so the file compiles), the block backend, the ISA DMA channel,
// the IRQ line and the result timer. fdc_qemu.c implements the functions.
// Every QEMU header fdc.c includes is an empty file that this one replaces.
#ifndef FDC_QEMU_STUB_H
#define FDC_QEMU_STUB_H

#include <assert.h>
#include <inttypes.h>
#include <limits.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define g_assert assert
#define ARRAY_SIZE(a) (sizeof(a) / sizeof((a)[0]))
#define BDRV_SECTOR_BITS 9
#define BDRV_SECTOR_SIZE 512
#define NANOSECONDS_PER_SECOND 1000000000LL
#define LOG_UNIMP 0
#define qemu_log_mask(mask, ...) ((void)0)
#define trace_fdc_ioport_read(reg, value) ((void)0)
#define trace_fdc_ioport_write(reg, value) ((void)0)
#define type_init(f)
#define BLK_PERM_ALL 0x1f
#define TYPE_BUS "bus"
#define TYPE_DEVICE "device"
#define DEVICE_CATEGORY_STORAGE 0
#define set_bit(bit, map) ((void)0)

typedef uint64_t hwaddr;
typedef struct Error Error;
typedef struct BusState { int unused; } BusState;
typedef struct DeviceState { BusState *parent_bus; } DeviceState;
typedef struct ObjectClass { int unused; } ObjectClass;
typedef struct DeviceClass {
    void (*realize)(DeviceState *, Error **);
    unsigned long categories[1];
    const char *bus_type, *desc;
} DeviceClass;
#define DEVICE_CLASS(k) ((DeviceClass *)(k))
#define device_class_set_props(k, p) ((void)(p))
typedef struct TypeInfo {
    const char *name, *parent;
    size_t instance_size;
    void (*class_init)(ObjectClass *, void *);
} TypeInfo;
#define type_register_static(t) ((void)(t))
#define OBJECT_DECLARE_SIMPLE_TYPE(Instance, MACRO) \
    typedef struct Instance Instance;              \
    static inline Instance *MACRO(void *object) { return (Instance *)object; }
#define qbus_init(bus, size, type, dev, name) ((void)0)
typedef struct DriveInfo DriveInfo;
typedef struct ISADevice ISADevice;

typedef enum FloppyDriveType {
    FLOPPY_DRIVE_TYPE_144,
    FLOPPY_DRIVE_TYPE_288,
    FLOPPY_DRIVE_TYPE_120,
    FLOPPY_DRIVE_TYPE_NONE,
    FLOPPY_DRIVE_TYPE_AUTO,
} FloppyDriveType;
#define FloppyDriveType_str(t) "type"

// VMState and properties: syntax only.
typedef struct VMStateField { int unused; } VMStateField;
typedef struct VMStateDescription {
    const char *name;
    int version_id, minimum_version_id;
    bool (*needed)(void *);
    int (*pre_save)(void *);
    int (*pre_load)(void *);
    int (*post_load)(void *, int);
    const VMStateField *fields;
    const struct VMStateDescription *const *subsections;
} VMStateDescription;
#define VMSTATE_UINT8(f, s) {0}
#define VMSTATE_UINT32(f, s) {0}
#define VMSTATE_INT32(f, s) {0}
#define VMSTATE_TIMER_PTR(f, s) {0}
#define VMSTATE_UINT8_EQUAL(f, s, e) {0}
#define VMSTATE_VARRAY_INT32(f, s, n, v, i, t) {0}
#define VMSTATE_STRUCT_ARRAY(f, s, n, v, d, t) {0}
#define VMSTATE_END_OF_LIST() {0}
typedef struct Property { int unused; } Property;
#define DEFINE_PROP_UINT32(...) {0}
#define DEFINE_PROP_SIGNED(...) {0}
#define DEFINE_BLOCK_PROPERTIES(...) {0}
#define DEFINE_PROP_END_OF_LIST() {0}

// Block backend: a sparse floppy image in fdc_qemu.c.
typedef struct BlockBackend BlockBackend;
typedef struct BlockConf { BlockBackend *blk; int logical_block_size, physical_block_size, rerror, werror; } BlockConf;
typedef struct BlockDevOps { void (*change_media_cb)(void *, bool, Error **); } BlockDevOps;
typedef struct AioContext AioContext;
AioContext *qemu_get_aio_context(void);
BlockBackend *blk_new(AioContext *ctx, uint64_t perm, uint64_t shared_perm);
bool blk_is_inserted(BlockBackend *blk);
bool blk_is_writable(BlockBackend *blk);
void blk_get_geometry(BlockBackend *blk, uint64_t *nb_sectors);
int blk_pread(BlockBackend *blk, int64_t offset, int64_t bytes, void *buf, int flags);
int blk_pwrite(BlockBackend *blk, int64_t offset, int64_t bytes, const void *buf, int flags);
#define blk_set_perm(blk, perm, shared, errp) ((void)0)
#define blk_supports_write_perm(blk) true
#define blkconf_apply_backend_options(conf, ro, resizable, errp) true
#define error_abort NULL
#define error_setg(errp, ...) ((void)0)
#define error_fatal NULL
enum { BLOCKDEV_ON_ERROR_AUTO, BLOCKDEV_ON_ERROR_ENOSPC, BLOCKDEV_ON_ERROR_REPORT };
#define blk_attach_dev(blk, dev) 0
#define blk_bs(blk) ((void *)(blk))
#define blkconf_blocksizes(conf, errp) true
#define blk_get_on_error(blk, read) ((read) ? BLOCKDEV_ON_ERROR_REPORT : BLOCKDEV_ON_ERROR_ENOSPC)
#define blk_set_dev_ops(blk, ops, opaque) ((void)0)
#define blk_by_legacy_dinfo(d) NULL
#define qdev_new(name) ((DeviceState *)NULL)
#define qdev_prop_set_uint32(dev, name, value) ((void)0)
#define qdev_prop_set_enum(dev, name, value) ((void)0)
#define qdev_prop_set_drive_err(dev, name, value, errp) ((void)0)
#define qdev_realize_and_unref(dev, bus, errp) ((void)0)

// ISA DMA: fdc_qemu.c runs the transfer handler when DREQ is held.
typedef struct IsaDma IsaDma;
typedef int (*IsaDmaTransferHandler)(void *opaque, int nchan, int pos, int size);
typedef struct IsaDmaClass {
    void (*hold_DREQ)(IsaDma *, int);
    void (*release_DREQ)(IsaDma *, int);
    void (*schedule)(IsaDma *);
    int (*read_memory)(IsaDma *, int, void *, int, int);
    int (*write_memory)(IsaDma *, int, void *, int, int);
} IsaDmaClass;
IsaDmaClass *ISADMA_GET_CLASS(IsaDma *dma);

// IRQ and the result timer.
typedef struct IRQState *qemu_irq;
void qemu_set_irq(qemu_irq irq, int level);
typedef struct QEMUTimer QEMUTimer;
#define QEMU_CLOCK_VIRTUAL 0
int64_t qemu_clock_get_ns(int clock);
QEMUTimer *timer_new_ns(int clock, void (*cb)(void *), void *opaque);
void timer_mod(QEMUTimer *timer, int64_t expire);
void timer_del(QEMUTimer *timer);
bool timer_pending(QEMUTimer *timer);
void *qemu_memalign(size_t alignment, size_t size);

#endif
