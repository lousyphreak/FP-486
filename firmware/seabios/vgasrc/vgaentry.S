// Rom layout and bios assembler to C interface.
//
// Copyright (C) 2009-2013  Kevin O'Connor <kevin@koconnor.net>
//
// This file may be distributed under the terms of the GNU LGPLv3 license.


#include "asm-offsets.h" // BREGS_*
#include "config.h" // CONFIG_*
#include "entryfuncs.S" // ENTRY_*


/****************************************************************
 * Rom Header
 ****************************************************************/

        .section .rom.header
        .code16
        .global _rom_header, _rom_header_size, _rom_header_checksum
_rom_header:
        .word 0xaa55
_rom_header_size:
        .byte 0
_rom_header_entry:
        jmp _optionrom_entry
_rom_header_checksum:
        .byte 0
_rom_header_other:
        .space 17
_rom_header_pcidata:
#if CONFIG_VGA_PCI == 1
        .word rom_pci_data
#else
        .word 0
#endif
_rom_header_pnpdata:
        .word 0
_rom_header_other2:
        .word 0
_rom_header_signature:
        .asciz "IBM"

#if CONFIG_VGA_ATI
#include "ati-tables.S"
#endif

/****************************************************************
 * Entry points
 ****************************************************************/

        // This macro implements a call while avoiding instructions
        // that old versions of x86emu have problems with.
        .macro VGA_CALLL cfunc
#if CONFIG_VGA_FIXUP_ASM
        pushw %ax
        callw \cfunc
#else
        calll \cfunc
#endif
        .endm

        // This macro is the same as ENTRY_ARG except VGA_CALLL is used.
        .macro ENTRY_ARG_VGA cfunc
        cli
        cld
        PUSHBREGS
        movw %ss, %ax           // Move %ss to %ds
        movw %ax, %ds
        movl %esp, %ebx         // Backup %esp, then zero high bits
        movzwl %sp, %esp
        movl %esp, %eax         // First arg is pointer to struct bregs
        VGA_CALLL \cfunc
        movl %ebx, %esp         // Restore %esp (including high bits)
        POPBREGS
        .endm

        DECLFUNC entry_104f05
entry_104f05:
        ENTRY_ARG_VGA vbe_104f05
        lretw

        DECLFUNC _optionrom_entry
_optionrom_entry:
        ENTRY_ARG_VGA vga_post
        lretw

        DECLFUNC entry_10
entry_10:
        ENTRY_ARG_VGA handle_10
        iretw

#define VGA_CUSTOM_BDA_FLAGS 0xb9
#define BF_EXTRA_STACK 0x40

        // Entry point using extra stack
        DECLFUNC entry_10_extrastack
entry_10_extrastack:
        cli
        cld
        pushw %ds
        pushl %eax

        movw $SEG_BDA, %ax      // Check if extra stack is enabled
        movw %ax, %ds
        testb $BF_EXTRA_STACK, VGA_CUSTOM_BDA_FLAGS
        jz 1f

        movw %cs:ExtraStackSeg, %ds // Set %ds:%eax to space on ExtraStack
        movl $(CONFIG_VGA_EXTRA_STACK_SIZE-PUSHBREGS_size-16), %eax
        SAVEBREGS_POP_DSEAX     // Save registers on extra stack
        movl %esp, PUSHBREGS_size+8(%eax)
        movw %ss, PUSHBREGS_size+12(%eax)
        popl BREGS_code(%eax)
        popw BREGS_flags(%eax)

        movw %ds, %dx           // Setup %ss/%esp and call function
        movw %dx, %ss
        movl %eax, %esp
        VGA_CALLL handle_10

        movl %esp, %eax         // Restore registers and return
        movw PUSHBREGS_size+12(%eax), %ss
        movl PUSHBREGS_size+8(%eax), %esp
        popl %edx
        popw %dx
        pushw BREGS_flags(%eax)
        pushl BREGS_code(%eax)
        RESTOREBREGS_DSEAX
        iretw

1:      // Use regular entry point if the extra stack is disabled
        popl %eax
        popw %ds
        jmp entry_10

        // Timer irq handling
        DECLFUNC entry_timer_hook
entry_timer_hook:
        ENTRY handle_timer_hook
        ljmpw *%cs:Timer_Hook_Resume

        // Timer irq handling on extra stack
        DECLFUNC entry_timer_hook_extrastack
entry_timer_hook_extrastack:
        cli
        cld
        pushw %ds               // Set %ds:%eax to space on ExtraStack
        pushl %eax
        movw %cs:ExtraStackSeg, %ds
        movl $(CONFIG_VGA_EXTRA_STACK_SIZE-PUSHBREGS_size-8), %eax
        SAVEBREGS_POP_DSEAX
        movl %esp, PUSHBREGS_size(%eax)
        movw %ss, PUSHBREGS_size+4(%eax)

        movw %ds, %dx           // Setup %ss/%esp and call function
        movw %dx, %ss
        movl %eax, %esp
        calll handle_timer_hook

        movl %esp, %eax         // Restore registers and return
        movw PUSHBREGS_size+4(%eax), %ss
        movl PUSHBREGS_size(%eax), %esp
        RESTOREBREGS_DSEAX
        ljmpw *%cs:Timer_Hook_Resume


/****************************************************************
 * VBE 2.0 protected mode interface (function 4F0Ah)
 ****************************************************************/

// A caller copies this table and runs the routines as 32-bit code from
// any base, so they only use relative offsets. Only the QMTECH 486 packed
// framebuffer modes are covered: its window A bank register, the display
// start in bytes and the standard DAC.
        DECLFUNC vbe_pm_table
        .code32
vbe_pm_table:
        .word vbe_pm_set_window - vbe_pm_table
        .word vbe_pm_set_start - vbe_pm_table
        .word vbe_pm_set_palette - vbe_pm_table
        .word vbe_pm_ports - vbe_pm_table

        // BL = window (only A), DX = position in 64 KiB granules.
vbe_pm_set_window:
        testb %bl, %bl
        jnz 1f
        pushl %eax
        pushl %edx
        movzwl %dx, %eax
        movw $0x550, %dx
        outl %eax, %dx
        popl %edx
        popl %eax
1:      ret

        // BL = 00h or 80h (then wait for the start to take effect),
        // CX:DX = display start in bytes / 4 (CX low word, DX high word).
vbe_pm_set_start:
        pushl %eax
        pushl %edx
        movzwl %cx, %eax
        shll $16, %edx
        orl %edx, %eax
        shll $2, %eax
        movw $0x54c, %dx
        outl %eax, %dx
        testb $0x80, %bl
        jz 3f
        // The FPGA takes the new start in the next blank.
        movw $0x3da, %dx
1:      inb %dx, %al
        testb $8, %al
        jnz 1b
2:      inb %dx, %al
        testb $8, %al
        jz 2b
3:      popl %edx
        popl %eax
        ret

        // BL = 00h or 80h, CX = count, DX = first index, ES:EDI = entries
        // of blue, green, red and a pad byte.
vbe_pm_set_palette:
        testb $0x7f, %bl
        jnz 2f
        pushl %eax
        pushl %ecx
        pushl %edx
        pushl %edi
        movzwl %cx, %ecx
        jecxz 1f
        movb %dl, %al
        movw $0x3c8, %dx
        outb %al, %dx
        incw %dx
3:      movb %es:2(%edi), %al
        outb %al, %dx
        movb %es:1(%edi), %al
        outb %al, %dx
        movb %es:(%edi), %al
        outb %al, %dx
        addl $4, %edi
        loop 3b
1:      popl %edi
        popl %edx
        popl %ecx
        popl %eax
2:      ret

        // The I/O ports the routines use, then an empty memory list.
vbe_pm_ports:
        .word 0x3c8, 0x3c9, 0x3da, 0x54c, 0x550, 0xffff
        .word 0xffff
        .global vbe_pm_end
vbe_pm_end:
        .code16
