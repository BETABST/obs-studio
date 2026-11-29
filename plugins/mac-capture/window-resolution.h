#pragma once

#include <CoreGraphics/CoreGraphics.h>
#include <obs-module.h>

typedef enum {
    WindowResolutionRetina = 0,
    WindowResolutionSimulator3x = 1,
    WindowResolutionUltra4x = 2,
    WindowResolutionDisplayScale = 3,
    WindowResolutionNominal1x = 4,
} WindowResolutionMode;

WindowResolutionMode window_resolution_mode(obs_data_t *settings);
CGSize window_resolution_target(WindowResolutionMode mode, CGSize points, double native_scale);
CGWindowImageOption window_capture_image_options(bool show_shadow);
