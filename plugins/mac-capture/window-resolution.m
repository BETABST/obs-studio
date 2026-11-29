#include "window-resolution.h"

#include <math.h>

WindowResolutionMode window_resolution_mode(obs_data_t *settings)
{
    int64_t mode = obs_data_get_int(settings, "window_resolution_mode");
    if (mode >= WindowResolutionRetina && mode <= WindowResolutionNominal1x)
        return (WindowResolutionMode) mode;
    return WindowResolutionRetina;
}

CGSize window_resolution_target(WindowResolutionMode mode, CGSize points, double native_scale)
{
    if (!isfinite(points.width) || !isfinite(points.height) || points.width <= 0.0 || points.height <= 0.0)
        return CGSizeZero;

    if (!isfinite(native_scale) || native_scale < 1.0)
        native_scale = 1.0;

    double scale = native_scale;
    bool supersampling = false;
    switch (mode) {
        case WindowResolutionRetina:
            scale = fmax(native_scale, 2.0);
            break;
        case WindowResolutionSimulator3x:
            scale = fmax(native_scale * 1.5, 3.0);
            supersampling = true;
            break;
        case WindowResolutionUltra4x:
            scale = fmax(native_scale * 2.0, 4.0);
            supersampling = true;
            break;
        case WindowResolutionDisplayScale:
            break;
        case WindowResolutionNominal1x:
            scale = 1.0;
            break;
    }

    double longest_edge = fmax(points.width, points.height);
    if (supersampling) {
        scale = fmin(scale, 4096.0 / longest_edge);
    } else if (mode == WindowResolutionRetina || mode == WindowResolutionDisplayScale) {
        struct obs_video_info ovi = {0};
        double cap = 4096.0;
        if (obs_get_video_info(&ovi) && ovi.base_width > 0 && ovi.base_height > 0) {
            double canvas_longest = fmax((double) ovi.base_width, (double) ovi.base_height);
            cap = fmax(2560.0, canvas_longest);
        }
        scale = fmin(scale, fmax(1.0, cap / longest_edge));
    } else if (scale > UINT32_MAX / longest_edge) {
        return CGSizeZero;
    }

    return CGSizeMake(fmax(1.0, round(points.width * scale)), fmax(1.0, round(points.height * scale)));
}

CGWindowImageOption window_capture_image_options(bool show_shadow)
{
    return (show_shadow ? kCGWindowImageDefault : kCGWindowImageBoundsIgnoreFraming) | kCGWindowImageBestResolution;
}
