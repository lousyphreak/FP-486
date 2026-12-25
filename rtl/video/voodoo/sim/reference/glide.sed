# In sst.h: every access to the card goes through a function.
s|^#define GET(s) s.*|void voodoo_set(volatile void *, const void *, int); void voodoo_get(const volatile void *, void *, int);\
#define GET(s) ({ __typeof__(s) v_; voodoo_get(\&(s), (void *) \&v_, sizeof v_); v_; })|
s|^#define GET16(s) s.*|#define GET16(s) GET(s)|
s|^#define SET(d,s) d = s.*|#define SET(d,s) ({ __typeof__(d) v_ = (s); voodoo_set(\&(d), (const void *) \&v_, sizeof v_); })|
s|^#define SET16(d,s) d = s.*|#define SET16(d,s) SET(d,s)|
s|^#define SETF(d,s) .*|#define SETF(d,s) ({ float v_ = (s); voodoo_set(\&(d), \&v_, 4); })|
# In glfb.c and gbanner.c: copies by plain pointers.
s|\*dstData++ = \*srcData++;|{ SET(*dstData, GET(*srcData)); dstData++; srcData++; }|
s|(\*(FxU16\*)dstData) = (\*(FxU16\*)srcData);|SET16(*(FxU16*)dstData, GET16(*(FxU16*)srcData));|
# In info.c: the search for the size of the texture memory.
s/texAddr\[0\] = \(SENSE[012]\);/ISET(texAddr[0], \1);/
# In util.c: the two functions of the start-up code are in glide_card.cpp.
/^FX_EXPORT .* sst1Init\(Write\|Read\)32(/,/^}/d
