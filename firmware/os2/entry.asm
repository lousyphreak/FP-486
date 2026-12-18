; Warp 3 calls the executable with a return address followed by the four
; loader arguments. Open Watcom v2's __OS2Main expects the module handle
; at the top of the stack and exits with DosExit.
.386p
.model flat
extrn __OS2Main:near
.code
public pm_start
pm_start:
    add esp,4
    jmp __OS2Main
end
