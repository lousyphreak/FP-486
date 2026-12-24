; draw_copies' loops: 11 registers for each triangle (17 with light), which
; the card keeps, and six for each copy, five of them moved to its place.
bits 32
section _TEXT class=CODE align=16 use32
global copies_asm
%define REG(n) edi+4*(n)                ; by dword from B500h
%macro  same 2                          ; field, register
        mov     eax, [esi+4*%1]
        mov     [REG(%2)], eax
%endmacro
align 16
copies_asm:                             ; (packets, end, copies, end of copies, B500h, light)
        push    ebp
        push    ebx
        push    esi
        push    edi
        mov     esi, [esp+20]
        mov     ebp, [esp+32]
        mov     edi, [esp+36]
align 16
.next:  same    0, 7                    ; dV/dX
        same    1, 8                    ; dU/dX
        same    3, 10                   ; dV/dY
        same    4, 11                   ; dU/dY
        same    5, 13                   ; V
        same    6, 14                   ; U
        same    7, 21                   ; dZ/dX
        same    8, 22                   ; dZ/dY
        same    10, 24                  ; the edges' slopes
        same    12, 26
        same    14, 28
        cmp     dword [esp+40], 0
        je      .go
        same    17, 15                  ; green and blue: dX, dY, start
        same    19, 17
        same    21, 19
        same    18, 16                  ; alpha and red
        same    20, 18
        same    22, 20
.go:    mov     ecx, [esp+28]
align 16
.copy:  mov     eax, [ecx]
        mov     edx, [esi+4*11]
        mov     ebx, [esi+4*13]
        add     edx, eax
        add     ebx, eax
        add     eax, [esi+4*15]
        mov     [REG(25)], edx          ; the edges' X. The bus likes writes in groups.
        mov     [REG(27)], ebx
        mov     [REG(29)], eax
        mov     edx, [ecx+4]
        mov     ebx, [ecx+8]
        add     edx, [esi+4*9]
        add     ebx, [esi+4*16]
        mov     eax, [esi+4*2]
        add     ecx, 12
        mov     [REG(23)], edx          ; Z
        mov     [REG(30)], ebx          ; Y
        mov     [REG(31)], eax          ; go
        cmp     ecx, ebp
        jb      .copy
        add     esi, 23*4
        cmp     esi, [esp+24]
        jb      .next
        pop     edi
        pop     esi
        pop     ebx
        pop     ebp
        ret

; launch_asm(base, copies, end of copies, B500h): one triangle for each copy.
; base: the three edges' X, Z, Y and the launch
global launch_asm
align 16
launch_asm:
        push    ebp
        push    ebx
        push    esi
        push    edi
        mov     esi, [esp+20]
        mov     ecx, [esp+24]
        mov     ebp, [esp+28]
        mov     edi, [esp+32]
        cmp     ecx, ebp
        jae     .done
align 16
.copy:  mov     eax, [ecx]
        mov     edx, [esi]
        mov     ebx, [esi+4]
        add     edx, eax
        add     ebx, eax
        add     eax, [esi+8]
        mov     [REG(25)], edx
        mov     [REG(27)], ebx
        mov     [REG(29)], eax
        mov     edx, [ecx+4]
        mov     ebx, [ecx+8]
        add     edx, [esi+12]
        add     ebx, [esi+16]
        mov     eax, [esi+20]
        add     ecx, 12
        mov     [REG(23)], edx
        mov     [REG(30)], ebx
        mov     [REG(31)], eax
        cmp     ecx, ebp
        jb      .copy
.done:  pop     edi
        pop     esi
        pop     ebx
        pop     ebp
        ret
