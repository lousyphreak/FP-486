; 32-bit OS/2 applications call a 16-bit DLL entry at ring 3. Only a
; 16-bit caller can enter an IOPL segment through its OS/2 call gate.
; Pascal arguments: operation, port, value or flat offset, count, selector.
.386p
public BoardIO, PortIO
_TEXT segment word public use16 'CODE'
BoardIO proc far
    push bp
    mov bp,sp
    push dword ptr [bp+14]
    push dword ptr [bp+10]
    push dword ptr [bp+6]
    call PortIO
    pop bp
    retf 12
BoardIO endp
_TEXT ends

PORTS segment word public use16 'CODE'
PortIO proc far
    push bp
    mov bp,sp
    push bx
    mov bx,[bp+16]
    mov dx,[bp+14]
    mov eax,[bp+10]
    cmp bx,14
    ja done
    test bl,1
    jnz done
    jmp word ptr cs:ops[bx]
ops dw offset get8, offset get16, offset get32, offset put8, offset put16, offset put32, offset readbuf, offset writebuf
get8:
    in al,dx
    jmp done
get16:
    in ax,dx
    jmp done
get32:
    in eax,dx
    mov edx,eax
    shr edx,16
    jmp done
put8:
    out dx,al
    jmp done
put16:
    out dx,ax
    jmp done
put32:
    out dx,eax
    jmp done
; Use the caller's flat data selector and 32-bit addressing. A buffer
; may span two 64 KiB tiles, even for one sector.
readbuf:
    push es
    push edi
    mov es,[bp+6]
    mov edi,eax
    movzx ecx,word ptr [bp+8]
    rep ins dword ptr es:[edi],dx
    pop edi
    pop es
    jmp done
writebuf:
    push ds
    push esi
    mov ds,[bp+6]
    mov esi,eax
    movzx ecx,word ptr [bp+8]
    rep outs dx,dword ptr ds:[esi]
    pop esi
    pop ds
done:
    pop bx
    pop bp
    retf 12
PortIO endp
PORTS ends
end
