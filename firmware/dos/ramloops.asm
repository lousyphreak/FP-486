; Flat 32-bit DOS/32A kernels. __cdecl (source, destination, bytes, passes).
; A pass of a small working set repeats in registers. No stack or table
; accesses inside the hot loop. The MOV read body is 95 bytes.
cpu 486
bits 32
segment _TEXT public align=16 class=CODE use32

%macro kernel 1
global _%1
align 16
_%1:
    push ebx
    push esi
    push edi
    push ebp
    mov ebx,[esp+32]
    mov ebp,[esp+28]
    mov esi,[esp+20]
    mov edi,[esp+24]
    ; Keep C, PIT reads, argument loads and the return off the bus counters.
    mov dx,580h
    mov eax,1
    out dx,eax
%endmacro
%macro finish 0
    mov dx,580h
    xor eax,eax
    out dx,eax
    mov eax,esi
    pop ebp
    pop edi
    pop esi
    pop ebx
    ret
%endmacro

; 32 consecutive dwords or 8 line starts. The intervening instructions
; separate the pointer increment from the next effective address.
%macro stream 3
kernel %1
    shr ebp,7
    mov edx,esi
%ifidni %1,back
    mov edx,[esp+28]
    lea edx,[esi+edx-16]
%endif
.pass:
    mov esi,edx
    mov ecx,ebp
    align 16
.loop:
%assign i 0
%rep 128 / %2
%ifidni %1,store
    mov [esi+i],eax
%elifidni %1,copy
    mov eax,[esi+i]
    mov [edi+i],eax
%elifidni %1,update
    inc dword [esi+i]
%elifidni %1,back
    mov eax,[esi-i]
%else
    mov eax,[esi+i]
%endif
%assign i i+%2
%endrep
    add esi,%3
%ifidni %1,copy
    add edi,128
%endif
    dec ecx
    jnz .loop
%ifidni %1,copy
    mov edi,[esp+24]
%endif
    dec ebx
    jnz .pass
    finish
%endmacro
stream fetch,4,128
stream line,16,128
stream back,16,-128
stream store,4,128
stream copy,4,128
stream update,4,128

; Start the next line, then read the last three words of the previous
; line while the burst finishes. Prime once per pass and drain the final
; line without touching the next buffer. Each dword is read exactly once.
kernel pipelined
    shr ebp,5
    mov edx,esi
.pass:
    lea esi,[edx+16]
    mov ecx,ebp
    mov eax,[edx]
    jmp .begin
    align 16
.loop:
    mov eax,[esi-16]
    mov eax,[esi-28]
    mov eax,[esi-24]
    mov eax,[esi-20]
.begin:
    mov eax,[esi]
    mov eax,[esi-12]
    mov eax,[esi-8]
    mov eax,[esi-4]
    add esi,32
    dec ecx
    jnz .loop
    mov eax,[esi-28]
    mov eax,[esi-24]
    mov eax,[esi-20]
    dec ebx
    jnz .pass
    finish

; One-byte POPs avoid the instruction bandwidth of base+disp MOVs.
; DOS/32A has flat SS and DS. No calls or interrupts while ESP walks RAM.
kernel popread
    shr ebp,9
    mov edx,esp
.pass:
    mov esp,esi
    mov ecx,ebp
    align 16
.loop:
    times 128 pop eax
    dec ecx
    jnz .loop
    dec ebx
    jnz .pass
    mov esp,edx
    finish

%macro strings 2
kernel %1
    shr ebp,2
    mov edx,esi
    mov eax,edi
.pass:
    mov esi,edx
    mov edi,eax
    mov ecx,ebp
    rep %2
    dec ebx
    jnz .pass
    finish
%endmacro
strings stringcopy,movsd
strings stringstore,stosd

; The circular walk continues across timer windows. For two independent
; walks return the second cursor in the caller's slot as well.
%macro walk 1
kernel %1
    imul ebp,ebx
    shr ebp,8
%ifidni %1,dual
    mov edx,[edi]
%endif
    align 16
.loop:
%ifidni %1,dual
%rep 8
    mov esi,[esi]
    mov edx,[edx]
%endrep
%else
%rep 16
    mov esi,[esi]
%ifidni %1,scatter
    mov [esi+4],eax
%endif
%endrep
%endif
    dec ebp
    jnz .loop
%ifidni %1,dual
    mov [edi],edx
%endif
    finish
%endmacro
walk chase
walk dual
walk scatter

; Compare two identical loops differing only by 64 single-cycle INCs.
%macro calibrate 2
kernel %1
    align 16
.loop:
    times %2 inc eax
    dec ebp
    jnz .loop
    finish
%endmacro
calibrate shortloop,16
calibrate longloop,80
