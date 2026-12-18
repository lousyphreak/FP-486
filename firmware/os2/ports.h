#ifndef FP486_PM_PORTS_H
#define FP486_PM_PORTS_H
/* Match the WORD jump table in ports.asm. The export returns DX:AX. */
unsigned long __far16 __pascal BoardIO(u16 op, u16 port, unsigned long data, u16 count, u16 selector);
u16 data_selector(void);
#pragma aux data_selector = "mov ax,ds" value [ax] modify exact [ax];
#define inp(p)           ((u8)BoardIO(0,p,0,0,0))
#define inpw(p)          ((u16)BoardIO(2,p,0,0,0))
#define in32(p)          ((u32)BoardIO(4,p,0,0,0))
#define outp(p,v)        ((void)BoardIO(6,p,v,0,0))
#define outpw(p,v)       ((void)BoardIO(8,p,v,0,0))
#define out32(p,v)       ((void)BoardIO(10,p,v,0,0))
#define in_block(p,b,n)  ((void)BoardIO(12,p,(u32)(b),n,data_selector()))
#define out_block(p,b,n) ((void)BoardIO(14,p,(u32)(b),n,data_selector()))
u32 pm_ticks(void);
void pm_pause(void);
#define BIOS_TICKS pm_ticks()
#define poll_pause() pm_pause()
#endif
