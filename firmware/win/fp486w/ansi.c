/* FatFs's view of 8-bit characters: Windows' code page instead of DOS's, so
 * names on the card read the same here as in Windows. (ffunicode.c's two
 * functions of these names are built under others.) */
#include <windows.h>
#include "ff.h"

WCHAR ff_uni2oem(DWORD uni, WORD cp)
{
    WCHAR w = (WCHAR)uni;
    unsigned char c[2];
    BOOL lost = FALSE;
    (void)cp;
    if (uni < 0x80)
        return (WCHAR)uni;
    if (uni > 0xffff || WideCharToMultiByte(CP_ACP, 0, &w, 1, (char *)c, 2, NULL, &lost) != 1 || lost)
        return 0;
    return c[0];
}

WCHAR ff_oem2uni(WCHAR oem, WORD cp)
{
    char c = (char)oem;
    WCHAR w;
    (void)cp;
    if (oem < 0x80)
        return oem;
    return oem < 0x100 && MultiByteToWideChar(CP_ACP, 0, &c, 1, &w, 1) == 1 ? w : 0;
}
