/* FP-486 HDMI for S3 ViRGE/DX+GX 2.00.01. Run at Warp's Alt+F1, C prompt. */
os2 = filespec('D',value('OS2_SHELL',,'OS2ENVIRONMENT'))||'\OS2\'
driver = os2||'DLL\IBMS332.DLL'
pmi = os2||'SVGADATA.PMI'
monitor = os2||'PRIVATE.DIF'
dll = readfile(driver)
modes = readfile(pmi)
profiles = readfile(monitor)
if length(dll) <> 363845 | pos('S3, Inc. 2.00.01',modes) = 0 | ,
   pos('S3VIRGEDX+GX',modes) = 0 then signal unsupported

/* The LX iterated pages store the 1280-wide layouts and PM resolutions
   as literals. Move the offscreen bitmap origins up with the desktop. */
do i = 1 to 3
  p = x2d(word('5227e 523fc 5257a',i)) + 1
  q = x2d(word('54e16 54e7c 54ee2',i)) + 1
  if substr(dll,p,8) <> '0005000000040000'x | substr(dll,q,8) <> '0005000000040000'x then signal unsupported
  dll = overlay('d002'x,dll,q+4)
  do j = 1 to 8
    y = p + word('4 26 28 34 38 42 46 50',j)
    row = c2d(reverse(substr(dll,y,2)))
    dll = overlay(reverse(d2c(row-304,2)),dll,y)
  end
end

/* Primary stream MM81F4 for indexed, RGB555 and RGB565. */
do i = 1 to 3
  p = x2d(word('295ef 296f1 297d8',i)) + 1
  dll = overlay('d002ff04'x,dll,p)
end
/* Packed RGB888 stopped at 1024. Share its identical CR33/65 tail with
   800, using the freed bytes for the 1280 pitch and window. */
if substr(dll,x2d('29822')+1,2) <> 'eb7f'x then signal unsupported
dll = overlay('eb69'x,dll,x2d('29822')+1)
code = 'ebcb'x /* 1024 -> common tail */
code = code || 'c787c8810000000f0000'x /* MM81C8 = 3840 */
code = code || 'c787f4810000d002ff04'x /* MM81F4 = (1279 << 16) | 720 */
dll = overlay(code || 'ebb5'x,dll,x2d('2988b')+1)

/* Keep all existing PMI mode numbers. Insert just before the text modes. */
nl = '0d0a'x
at = lastpos('[comment]',modes,pos('Text Mode:',modes))
if at = 0 then signal unsupported
extra = ''
do i = 1 to 3
  bits = i * 8
  size = 1280 * 720 * i
  extra = extra || '[comment]'nl'Graphics Mode: 1280 x 720 x 'bits' bpp.'nl || ,
    '[ModeInfo]'nl'ModeAttributes = 0x18'nl'BytesPerScanLine = ' || (1280*i) || nl || ,
    'XResolution = 1280'nl'YResolution = 720'nl'TextRows = 45'nl'BitsPerPixel = 'bits || nl || ,
    'NumberOfPlanes = 1'nl'PageLength = 'size || nl'SaveSize = 'size || nl || ,
    'TotalMemory = 4194304'nl'InterlaceMode = 1'nl'BufferAddress = 0x000a0000'nl || ,
    'ApertureSize = 0x00010000'nl'Int10ModeSet = ' || word('0x107 0x11a 0x118',i) || nl || ,
    'Colors = ' || (2**bits) || nl'[MonitorModeInfo]'nl'VerticalRefresh = 60'nl || ,
    '[SetBank]'nl'SetBankLinear;'nl'[GetBank]'nl'GetBankLinear;'nl || ,
    '[SetMode]'nl'call pfnPMISetMode;'nl'outw(0x3d4, 0x4838);'nl'outw(0x3d4, 0xa539);'nl
  /* VDE = 719, non-interlaced. 24 bpp starts from VBE 1024x768
     and also needs HDE = 159 and pitch = 480 units of eight bytes. */
  extra = extra || 'rmwbi(0x3d4, 0x3d5, 0x11, 0x7f, 0x00);'nl || ,
    'outw(0x3d4, 0xcf12);'nl'rmwbi(0x3d4, 0x3d5, 0x07, 0xfd, 0x40);'nl || ,
    'rmwbi(0x3d4, 0x3d5, 0x5e, 0xfd, 0x00);'nl'rmwbi(0x3d4, 0x3d5, 0x42, 0xdf, 0x00);'nl
  if bits = 24 then extra = extra || 'outw(0x3d4, 0x9f01);'nl'outw(0x3d4, 0xe013);'nl || ,
    'rmwbi(0x3d4, 0x3d5, 0x51, 0xcf, 0x10);'nl
  extra = extra || 'rmwbi(0x3d4, 0x3d5, 0x11, 0xff, 0x80);'nl || ,
    'inb(r0, 0x3da);'nl'outb(0x3c0, 0x20);'nl || nl
end
modes = insert(extra,modes,at-1)

/* The Screen notebook intersects the PM table with the selected monitor. */
parse var profiles . 'OEMString = "DEFAULT"' standard '[Monitor]' .
parse var standard high 'Graphics Mode: 1280 x 1024' middle '[comment]' low
if low = '' then signal unsupported
profiles = profiles || nl'[Monitor]'nl'OEMString = "FP-486 HDMI"' || high || ,
  'Graphics Mode: 1280 x 720 at 60Hz vertical refresh.'nl || ,
  '[ModeInfo]'nl'XResolution = 1280'nl'YResolution = 720'nl || ,
  'VerticalRefresh = 60'nl'HorizontalRefresh = 45'nl || ,
  'VPolarityPositive = 1'nl'HPolarityPositive = 1'nl || nl'[comment]'low

do i = 1 to 3
  f = word(driver pmi monitor,i)
  call writefile left(f,length(f)-3)'720',readfile(f)
end
call writefile driver,dll
call writefile pmi,modes
call writefile monitor,profiles
call lineout 'CON','Installed. Restart and select FP-486 HDMI on Screen page 2.'
exit 0

unsupported:
call lineout 'CON','Expected the original S3 ViRGE DX+GX 2.00.01 driver and DEFAULT monitor.'
exit 1

error:
call lineout 'CON','Could not update' f'. Run from the Alt-F1 command prompt.'
exit 1

readfile: procedure
parse arg f
data = charin(f,1,chars(f))
call stream f,'c','close'
return data

writefile: procedure
parse arg f,data
if charout(f,data,1) <> 0 then signal error
call stream f,'c','close'
return
