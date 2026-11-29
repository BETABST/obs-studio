#pragma once

#include <obs-module.h>

enum window_corner_mode {
    WINDOW_CORNER_BOTTOM = 0,
    WINDOW_CORNER_ALL = 1,
    WINDOW_CORNER_CROP = 2,
    WINDOW_CORNER_SOLID = 3,
    WINDOW_CORNER_ORIGINAL = 4,
};

struct window_corner_settings {
    enum window_corner_mode mode;
    uint32_t radius;
    uint32_t color;
};

void window_corner_defaults(obs_data_t *settings);
struct window_corner_settings window_corner_read(obs_data_t *settings);
void window_corner_add_properties(obs_properties_t *props, bool visible);
void window_corner_set_visibility(obs_properties_t *props, bool visible, enum window_corner_mode mode);
uint32_t window_corner_output_height(const struct window_corner_settings *corner, uint32_t height);
void window_corner_fill_bgra(const struct window_corner_settings *corner, uint8_t *pixels, uint32_t width,
                             uint32_t height, uint32_t stride);
