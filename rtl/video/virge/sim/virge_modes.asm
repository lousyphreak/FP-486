; MODES.COM for the BIOS capture (sim/virge_capture.py --scenario bios):
; sets the standard and VESA modes through the video BIOS, draws a known
; picture in each and holds it for a while, so the capture records the
; BIOS's mode sets and the pictures that follow. nasm -f bin.
;
; Text 03h, planar 12h and 256-colour 13h first, then every VESA mode of
; WANTED the BIOS lists, drawn through window A with 4F05h bank switching.
; A mode the BIOS does not list or refuses is skipped. Ends in mode 03h
; with "MODES DONE".
        bits 16
        org 0x100

HOLD    equ 40                  ; frames each picture is held

start:  cld
        ; ---- text: every character and attribute
        mov ax, 0x0003
        int 0x10
        push 0xb800
        pop es
        xor di, di
        xor ax, ax
        mov cx, 80 * 25
.text:  stosw
        inc al
        add ah, 3
        loop .text
        mov cx, HOLD
        call frames

        ; ---- 640x480x16 planar: 32-pixel squares in all 16 colours
        mov ax, 0x0012
        int 0x10
        push 0xa000
        pop es
        mov bl, 0               ; plane
.plane: mov dx, 0x3c4
        mov al, 2
        mov ah, 1
        mov cl, bl
        shl ah, cl
        out dx, ax              ; map mask
        xor di, di
        xor si, si              ; y
.prow:  xor bp, bp              ; byte in the row
.pbyte: mov ax, bp
        shr ax, 2               ; x / 32
        mov dx, si
        shr dx, 5               ; y / 32
        xor ax, dx
        mov cl, bl
        shr ax, cl
        and al, 1
        neg al                  ; 00h or FFh
        stosb
        inc bp
        cmp bp, 80
        jb .pbyte
        inc si
        cmp si, 480
        jb .prow
        inc bl
        cmp bl, 4
        jb .plane
        mov dx, 0x3c4
        mov ax, 0x0f02
        out dx, ax
        mov cx, HOLD
        call frames

        ; ---- 320x200x256: diagonal ramps
        mov ax, 0x0013
        int 0x10
        xor di, di
        xor si, si              ; y
.lrow:  xor bp, bp              ; x
.lpix:  mov ax, bp
        add ax, si
        mov ah, al
        add ah, 1
        stosw
        add bp, 2
        cmp bp, 320
        jb .lpix
        inc si
        cmp si, 200
        jb .lrow
        mov cx, HOLD
        call frames

        ; ---- VESA
        push ds
        pop es
        mov di, vbeinfo
        mov dword [di], 'VBE2'
        mov ax, 0x4f00
        int 0x10
        cmp ax, 0x004f
        jne done
        mov si, wanted
.mode:  lodsw
        cmp ax, 0xffff
        je done
        push si
        call vesa
        pop si
        jmp .mode

done:   mov ax, 0x0003
        int 0x10
        mov dx, msg
        mov ah, 9
        int 0x21
        mov ax, 0x4c00
        int 0x21

; One VESA mode (AX) if the BIOS lists it: set, draw, hold.
vesa:   mov [mode], ax
        les si, [vbeinfo + 14]  ; the mode list
.find:  mov ax, [es:si]
        add si, 2
        cmp ax, 0xffff
        je .no
        cmp ax, [mode]
        jne .find
        push ds
        pop es
        mov cx, [mode]
        mov di, modeinfo
        mov ax, 0x4f01
        int 0x10
        cmp ax, 0x004f
        jne .no
        test byte [modeinfo], 1         ; supported
        jz .no
        test byte [modeinfo + 2], 5     ; window A present and writable
        jz .no
        jpo .no
        mov bx, [mode]
        mov ax, 0x4f02
        int 0x10
        cmp ax, 0x004f
        jne .no
        ; Banks of 64 KiB through window A.
        mov ax, 64
        xor dx, dx
        div word [modeinfo + 4]         ; granularity in KiB
        mov [step], ax
        movzx eax, word [modeinfo + 16] ; bytes per line
        movzx edx, word [modeinfo + 20] ; lines
        mul edx
        mov [bytes], eax
        mov es, [modeinfo + 8]          ; window A segment
        xor ebx, ebx                    ; byte address
        mov word [bank], 0
.bank:  push ebx
        mov dx, [bank]
        xor bx, bx
        mov ax, 0x4f05
        int 0x10
        pop ebx
        xor di, di
.dword: mov eax, ebx
        mov edx, ebx
        shr edx, 10
        imul edx, edx, 0x00030507
        add eax, edx
        stosd
        add ebx, 4
        cmp ebx, [bytes]
        jae .held
        test di, di
        jnz .dword
        mov ax, [step]
        add [bank], ax
        jmp .bank
.held:  mov cx, HOLD
        call frames
.no:    ret

; Wait about CX frames at 60 Hz on the BIOS tick count (18.2 Hz), which
; leaves the card alone (polling 3DAh would fill the trace).
frames: mov ax, cx
        mov cx, 3
        xor dx, dx
        div cx
        inc ax
        mov cx, ax              ; ticks
        push ds
        push 0x40
        pop ds
.tick:  mov ax, [0x6c]
.same:  sti
        hlt
        cmp ax, [0x6c]
        je .same
        loop .tick
        pop ds
        ret

wanted: dw 0x101, 0x103, 0x105, 0x110, 0x111, 0x112, 0x114, 0x115, 0x117, 0xffff
msg:    db 'MODES DONE', 13, 10, '$'

mode:   dw 0
step:   dw 0
bank:   dw 0
bytes:  dd 0
vbeinfo:  times 512 db 0
modeinfo: times 256 db 0
