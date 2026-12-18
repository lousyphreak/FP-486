/* Install FP-486 Board Manager from the distribution directory or floppy. */
call RxFuncAdd 'SysLoadFuncs', 'RexxUtil', 'SysLoadFuncs'
call SysLoadFuncs
parse source . . self
src = filespec('D',self)||filespec('P',self)
dst = left(value('OS2_SHELL',,'OS2ENVIRONMENT'),2)||'\FP486PM'
call SysMkDir dst
do i = 1 to 2
  file = word('FP486PM.EXE FP486IO.DLL',i)
  'copy "'src||file'" "'dst'\'file'" >nul'
  if rc <> 0 then exit rc
end
setup = 'EXENAME='dst'\FP486PM.EXE;STARTUPDIR='dst';OBJECTID=<FP486PM>;'
if SysCreateObject('WPProgram','FP-486 Board Manager','<WP_DESKTOP>',setup,'U') then
  say 'FP-486 Board Manager installed in' dst
else
  say 'Could not create the desktop object. Run FP486PM.EXE in' dst
