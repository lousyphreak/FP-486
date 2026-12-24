@echo off
rem DECELERATOR: Roland MT-32 + S3 ViRGE/DX
fp486 synth SD:MT32.PAK /NV
c:\sbpro\sbp-set /q /m:14,14 /voc:14,14 /fm:11,11 /cd:14 /line:15,15
C:
cd \decel
decel.exe %1 %2 %3 %4 %5 %6
cd \
D:
