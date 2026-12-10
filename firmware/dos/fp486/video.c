/* The display's refresh rate (528h). The picture leaves as 60 Hz HDMI, and
 * programs see a vertical retrace in step with it, so that what they change
 * at the retrace appears whole. VGA's text and 320x200 modes run at 70 Hz on
 * a monitor of their day, though, and some games take their speed from it:
 * for those, bit 0 gives modes faster than 60 Hz their own rate. A reset of
 * the PC clears it. */
#include <string.h>

#include "fp486.h"
#include "hw.h"

int video_present(void)
{
    return in32(VIDEO_TIMING) <= 1;
}

int video_own_rate(void)
{
    return in32(VIDEO_TIMING) == 1;
}

void show_video(void)
{
    if (video_present())
        out("Display    %s\n", video_own_rate() ? "70 Hz modes emulated at 70 Hz" : "60 Hz in every mode");
}

int cmd_video(int argc, char **argv)
{
    if (argc > 1)
        return usage_error(argv[1]);
    if (!video_present()) {
        outs("This bitstream cannot change the refresh rate.");
        return 1;
    }
    if (argc) {
        if (strcmp(argv[0], "/60") && strcmp(argv[0], "/70"))
            return usage_error(argv[0]);
        out32(VIDEO_TIMING, !strcmp(argv[0], "/70"));
    }
    show_video();
    return 0;
}
