// LD_PRELOAD probe for the unmodified reference renderer.
//
// Nuked-MT32's la32_t constructor leaves ram2 uninitialized, and the LA32
// reads it before writing it, so a render depends on whatever the heap held
// where the la32_t was allocated (in practice the last ifstream buffer of the
// reverb ROM). This library interposes malloc without changing the heap: it
// forwards to glibc's allocator and, for the first allocation of
// sizeof(la32_t) bytes, writes the initial ram2 bytes to $CPU_RAM2_DUMP. It
// makes no allocations of its own.
#include <cstddef>
#include <cstdlib>
#include <fcntl.h>
#include <unistd.h>

#define private public
#include "la32.h"
#undef private

extern "C" void *__libc_malloc(size_t size);

static bool dumped;

extern "C" void *malloc(size_t size)
{
    void *p = __libc_malloc(size);
    if (!dumped && p && size == sizeof(la32_t)) {
        dumped = true;
        if (const char *path = getenv("CPU_RAM2_DUMP")) {
            int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
            if (fd >= 0) {
                ssize_t n = write(fd, static_cast<char *>(p) + offsetof(la32_t, ram2), sizeof(la32_t::ram2));
                (void)n;
                close(fd);
            }
        }
    }
    return p;
}
