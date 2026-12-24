; The textures, as `decel-host textures` wrote them
segment _DATA public align=16 class=DATA use32
group DGROUP _DATA
global _texture_data
_texture_data: incbin "textures.bin"
