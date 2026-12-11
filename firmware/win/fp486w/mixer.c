/* The sound card's line input in Windows' mixer: the Roland synth's level. */
#include <windows.h>
#include <mmsystem.h>
#include <string.h>

#include "fp486w.h"

/* The line's control of a type; 0 if it has none. */
static int find(HMIXER mixer, MIXERLINE *l, DWORD type, MIXERCONTROL *control)
{
    MIXERLINECONTROLS c;
    memset(&c, 0, sizeof(c));
    memset(control, 0, sizeof(*control));
    c.cbStruct = sizeof(c);
    c.dwLineID = l->dwLineID;
    c.dwControlType = type;
    c.cControls = 1;
    c.cbmxctrl = sizeof(*control);
    c.pamxctrl = control;
    return !mixerGetLineControls((HMIXEROBJ)mixer, &c, MIXER_GETLINECONTROLSF_ONEBYTYPE);
}

static int line(HMIXER mixer, MIXERLINE *l)
{
    memset(l, 0, sizeof(*l));
    l->cbStruct = sizeof(*l);
    l->dwComponentType = MIXERLINE_COMPONENTTYPE_SRC_LINE;
    return !mixerGetLineInfo((HMIXEROBJ)mixer, l, MIXER_GETLINEINFOF_COMPONENTTYPE);
}

/* Reads (get) or writes a control's one value for all channels. */
static int value(HMIXER mixer, MIXERCONTROL *control, DWORD *v, int get)
{
    MIXERCONTROLDETAILS d;
    MIXERCONTROLDETAILS_UNSIGNED u;
    MMRESULT r;
    memset(&d, 0, sizeof(d));
    d.cbStruct = sizeof(d);
    d.dwControlID = control->dwControlID;
    d.cChannels = 1;
    d.cbDetails = sizeof(u);
    d.paDetails = &u;
    u.dwValue = *v;
    r = get ? mixerGetControlDetails((HMIXEROBJ)mixer, &d, MIXER_GETCONTROLDETAILSF_VALUE)
            : mixerSetControlDetails((HMIXEROBJ)mixer, &d, MIXER_SETCONTROLDETAILSF_VALUE);
    *v = u.dwValue;
    return !r;
}

int mixer_line(void)
{
    HMIXER mixer;
    MIXERLINE l;
    MIXERCONTROL c;
    DWORD v = 0;
    int result = -1;
    if (mixerOpen(&mixer, 0, 0, 0, MIXER_OBJECTF_MIXER))
        return -1;
    if (line(mixer, &l) && find(mixer, &l, MIXERCONTROL_CONTROLTYPE_VOLUME, &c) && c.Bounds.dwMaximum &&
        value(mixer, &c, &v, 1))
        result = (int)((v * 100 + c.Bounds.dwMaximum / 2) / c.Bounds.dwMaximum);
    mixerClose(mixer);
    return result;
}

void mixer_set_line(int volume)
{
    HMIXER mixer;
    MIXERLINE l;
    MIXERCONTROL c;
    DWORD v, off = 0;
    if (mixerOpen(&mixer, 0, 0, 0, MIXER_OBJECTF_MIXER))
        return;
    if (line(mixer, &l)) {
        if (find(mixer, &l, MIXERCONTROL_CONTROLTYPE_VOLUME, &c)) {
            v = (c.Bounds.dwMaximum * (DWORD)volume + 50) / 100;
            value(mixer, &c, &v, 0);
        }
        if (volume && find(mixer, &l, MIXERCONTROL_CONTROLTYPE_MUTE, &c))
            value(mixer, &c, &off, 0);
    }
    mixerClose(mixer);
}
