; MBR of the capture's game disk (sim/virge_capture.py): boot the floppy in A:.
        org 0x600
        cli
        xor ax, ax
        mov ss, ax
        mov sp, 0x7c00
        mov ds, ax
        mov es, ax
        sti
        mov si, 0x7c00
        mov di, 0x600
        mov cx, 256
        rep movsw
        jmp 0:start
start:  mov bp, 5
again:  xor ax, ax
        xor dx, dx
        int 0x13
        mov ax, 0x0201
        mov bx, 0x7c00
        mov cx, 1
        xor dx, dx
        int 0x13
        jnc boot
        dec bp
        jnz again
        int 0x18
boot:   xor dx, dx
        jmp 0:0x7c00
