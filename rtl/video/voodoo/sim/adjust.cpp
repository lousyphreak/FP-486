// Sets fbzColorPath bit 26 in all of a trace, as Glide always does: start
// values are those at the vertex. Without it they are those at the centre of
// the vertex' pixel, which the translator does not follow.
//   adjust from to
#include "reference/trace.h"
int main(int, char **argv) {
    Trace trace = load(argv[1]);
    for (Record &r : trace) if (r.op == WRITE32 && (r.address & 0xc003fc) == 0x104) r.data |= 1 << 26;
    store(argv[2], trace);
}
