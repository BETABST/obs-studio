#pragma once

#include <CoreMedia/CMTime.h>
#include <stdint.h>

static inline CMTime screen_capture_harmonic_interval(uint32_t fps_num, uint32_t fps_den, int32_t display_hz)
{
    if (!fps_num || !fps_den || fps_num > INT32_MAX)
        return CMTimeMake(1, 60);
    if (display_hz <= 0)
        return CMTimeMake(fps_den, (int32_t) fps_num);

    uint64_t multiple = (uint64_t) display_hz * fps_den / fps_num;
    // A slower display has no positive harmonic at or below its refresh rate.
    if (!multiple)
        return CMTimeMake(1, display_hz);
    if (multiple > (uint64_t) INT32_MAX / fps_num)
        multiple = (uint64_t) INT32_MAX / fps_num;
    return CMTimeMake(fps_den, (int32_t) (fps_num * multiple));
}
