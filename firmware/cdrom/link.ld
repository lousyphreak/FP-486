/* The CD-ROM drive's firmware RAM (see rtl/storage/cdrom_drive.sv). */
MEMORY { ram (rwx) : ORIGIN = 0, LENGTH = 64K }
ENTRY(_start)
SECTIONS {
    .text : { KEEP(*(.text.start)) *(.text .text.*) } > ram
    .rodata : { *(.rodata .rodata.* .srodata .srodata.*) } > ram
    .data : { *(.data .data.* .sdata .sdata.*) } > ram
    .bss (NOLOAD) : { __bss_start = .; *(.bss .bss.* .sbss .sbss.* COMMON) . = ALIGN(4); __bss_end = .; } > ram
    __stack_top = ORIGIN(ram) + LENGTH(ram);
}
