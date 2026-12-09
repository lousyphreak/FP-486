/* The secondary channel of the PIIX3's SFF-8038i bus master:
 * src/disk/hdc_ide_sff8038i.c of 86Box v6.0 (commit
 * 4fef696a4eead1d55a28d6ac0e5bd2864e5454da), by Sarah Walker, Miran Grca and
 * the other 86Box authors, in legacy IRQ mode.
 *
 * The host's accesses arrive a byte at a time (sff_bus_master_read/write).
 * The data moves through the hardware's DMA engine between host memory and
 * the data buffer; the PRD table is read through its line port.
 *
 * Differences: 86Box reduces the PRD table pointer modulo the memory size
 * (ptr %= mem_size * 1024); the drive does not know the memory size. 86Box
 * reads the first PRD when the host starts the bus master; the drive reads
 * it at the first transfer. A PRD read is a DMA line, which waits for the
 * PC's CPU to let go of its bus (to snoop its cache), and the CPU does not
 * while it waits for the drive: it would wait here inside a host write, with
 * the CPU's next access to the drive held behind it. The host cannot tell
 * the difference unless it changes the PRD table while the bus master runs.
 * While the DMA engine works, host_wait answers the host (see main.c).
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */
#include "fw.h"

sff8038i_t sff;

/* A dword of host memory through the DMA engine's line port (the PRD
   pointer is always dword aligned). */
static uint32_t
dma_bm_read32(uint32_t addr)
{
    WR(R_DMA_MEM, addr);
    WR(R_DMA_OP, 2);
    while (RD(R_DMA_OP) & 1)
        host_wait();
    return RD(R_DMA_LINE + (addr & 0xc));
}

static void
sff_bus_master_next_addr(void)
{
    sff.addr  = dma_bm_read32(sff.ptr_cur);
    sff.count = dma_bm_read32(sff.ptr_cur + 4);
    sff.eot   = sff.count >> 31;
    sff.count &= 0xfffe;
    if (!sff.count)
        sff.count = 65536;
    sff.addr &= 0xfffffffe;
    sff.ptr_cur += 8;
}

void
sff_bus_master_write(uint16_t port, uint8_t val)
{
    switch (port & 7) {
        case 0:
            if ((val & 1) && !(sff.command & 1)) { /*Start*/
                sff.ptr_cur = sff.ptr;
                sff.fetch   = 1;
                sff.status |= 1;
            }
            if (!(val & 1) && (sff.command & 1)) /*Stop*/
                sff.status &= ~1;

            sff.command = val;
            break;
        case 1:
            sff.dma_mode = val & 0x03;
            break;
        case 2:
            sff.status &= 0x07;
            sff.status |= (val & 0x60);
            if (val & 0x04)
                sff.status &= ~0x04;
            if (val & 0x02)
                sff.status &= ~0x02;
            break;
        case 4:
            sff.ptr  = (sff.ptr & 0xffffff00) | (val & 0xfc);
            sff.ptr0 = val;
            break;
        case 5:
            sff.ptr = (sff.ptr & 0xffff00fc) | (val << 8);
            break;
        case 6:
            sff.ptr = (sff.ptr & 0xff00fffc) | (val << 16);
            break;
        case 7:
            sff.ptr = (sff.ptr & 0x00fffffc) | ((uint32_t) val << 24);
            break;
        default:
            break;
    }
}

uint8_t
sff_bus_master_read(uint16_t port)
{
    uint8_t ret = 0xff;

    switch (port & 7) {
        case 0:
            ret = sff.command;
            break;
        case 1:
            ret = sff.dma_mode & 0x03;
            break;
        case 2:
            ret = sff.status & 0x67;
            break;
        case 4:
            ret = sff.ptr0;
            break;
        case 5:
            ret = sff.ptr >> 8;
            break;
        case 6:
            ret = sff.ptr >> 16;
            break;
        case 7:
            ret = sff.ptr >> 24;
            break;
        default:
            break;
    }

    return ret;
}

/* dma_bm_read/dma_bm_write: count bytes between host memory at addr and
   the data buffer at vpos (mod 64 KiB). */
static void
dma_move(uint32_t addr, uint32_t vpos, uint32_t count, int out)
{
    if (!count)
        return;
    WR(R_DMA_MEM, addr);
    WR(R_DMA_BUF, vpos & 0xffff);
    WR(R_DMA_LEN, count);
    WR(R_DMA_OP, out ? 1 : 0);
    while (RD(R_DMA_OP) & 1)
        host_wait();
    if (out)
        vb_dirty(vpos, count);
}

int
sff_bus_master_dma(uint32_t vpos, int transfer_length, int total_length, int out)
{
    int force_end  = 0;
    int buffer_pos = 0;

    if (!(sff.status & 1))
        return 2; /*DMA disabled*/

    if (sff.fetch) {
        sff.fetch = 0;
        sff_bus_master_next_addr();
    }

    while (1) {
        if ((int) sff.count <= transfer_length) {
            dma_move(sff.addr, vpos + buffer_pos, sff.count, out);
            transfer_length -= sff.count;
            buffer_pos += sff.count;
        } else {
            dma_move(sff.addr, vpos + buffer_pos, transfer_length, out);
            /* Increase addr and decrease count so that resumed transfers do
               not mess up. */
            sff.addr += transfer_length;
            sff.count -= transfer_length;
            transfer_length = 0;
            force_end       = 1;
        }

        if (force_end) {
            sff.status &= ~2;
            return 1;
        } else {
            if (!transfer_length && !sff.eot) {
                if (total_length) {
                    sff_bus_master_next_addr();
                    return 1;
                } else {
                    sff.status &= ~2;
                    return 1;
                }
            } else if (transfer_length && sff.eot) {
                sff.status |= 2;
                return 0;
            } else if (sff.eot) {
                sff.status &= ~3;
                return 3;
            } else
                sff_bus_master_next_addr();
        }
    }

    return 1;
}

void
sff_bus_master_set_irq(uint8_t status)
{
    if (!(sff.status & 0x04) || (status & 0x04))
        sff.status = (sff.status & ~0x04) | status;
    /* The IRQ line itself is ide_irq_line(), sent to R_IRQ after every
       event. */
}

void
sff_init(void)
{
    memset(&sff, 0, sizeof(sff));
}
