#include "window-corner-fix.h"

#define CORNER_MODE "corner_fix_mode"
#define CORNER_RADIUS "corner_fix_radius"
#define CORNER_COLOR "corner_fill_color"
#define MIN_RADIUS 8
#define MAX_RADIUS 80
#define DEFAULT_RADIUS 36
#define EDGE_INSET 3

void window_corner_defaults(obs_data_t *settings)
{
    obs_data_set_default_int(settings, CORNER_MODE, WINDOW_CORNER_BOTTOM);
    obs_data_set_default_int(settings, CORNER_RADIUS, DEFAULT_RADIUS);
    obs_data_set_default_int(settings, CORNER_COLOR, 0);
}

struct window_corner_settings window_corner_read(obs_data_t *settings)
{
    int64_t mode = obs_data_get_int(settings, CORNER_MODE);
    int64_t radius = obs_data_get_int(settings, CORNER_RADIUS);

    return (struct window_corner_settings) {
        .mode = mode >= WINDOW_CORNER_BOTTOM && mode <= WINDOW_CORNER_ORIGINAL ? (enum window_corner_mode) mode
                                                                             : WINDOW_CORNER_BOTTOM,
        .radius = (uint32_t) (radius < MIN_RADIUS ? MIN_RADIUS : (radius > MAX_RADIUS ? MAX_RADIUS : radius)),
        .color = (uint32_t) obs_data_get_int(settings, CORNER_COLOR),
    };
}

void window_corner_set_visibility(obs_properties_t *props, bool visible, enum window_corner_mode mode)
{
    obs_property_set_visible(obs_properties_get(props, CORNER_MODE), visible);
    obs_property_set_visible(obs_properties_get(props, CORNER_RADIUS), visible && mode <= WINDOW_CORNER_CROP);
    obs_property_set_visible(obs_properties_get(props, CORNER_COLOR), visible && mode == WINDOW_CORNER_SOLID);
}

static bool corner_mode_changed(obs_properties_t *props, obs_property_t *property, obs_data_t *settings)
{
    window_corner_set_visibility(props, obs_property_visible(property), window_corner_read(settings).mode);
    return true;
}

void window_corner_add_properties(obs_properties_t *props, bool visible)
{
    obs_property_t *mode = obs_properties_add_list(props, CORNER_MODE, obs_module_text("WindowCorner.Mode"),
                                                   OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_INT);
    obs_property_list_add_int(mode, obs_module_text("WindowCorner.Bottom"), WINDOW_CORNER_BOTTOM);
    obs_property_list_add_int(mode, obs_module_text("WindowCorner.All"), WINDOW_CORNER_ALL);
    obs_property_list_add_int(mode, obs_module_text("WindowCorner.Crop"), WINDOW_CORNER_CROP);
    obs_property_list_add_int(mode, obs_module_text("WindowCorner.Solid"), WINDOW_CORNER_SOLID);
    obs_property_list_add_int(mode, obs_module_text("WindowCorner.Original"), WINDOW_CORNER_ORIGINAL);
    obs_property_set_modified_callback(mode, corner_mode_changed);

    obs_properties_add_int_slider(props, CORNER_RADIUS, obs_module_text("WindowCorner.Radius"), MIN_RADIUS, MAX_RADIUS, 1);
    obs_properties_add_color(props, CORNER_COLOR, obs_module_text("WindowCorner.Color"));
    window_corner_set_visibility(props, visible, WINDOW_CORNER_BOTTOM);
}

uint32_t window_corner_output_height(const struct window_corner_settings *corner, uint32_t height)
{
    if (corner->mode == WINDOW_CORNER_CROP && height > corner->radius)
        return height - corner->radius;
    return height;
}

static void fill_corner(const struct window_corner_settings *corner, uint8_t *pixels, uint32_t width, uint32_t height,
                        uint32_t stride, uint32_t radius, bool right, bool bottom)
{
    uint32_t inner_x = radius + EDGE_INSET;
    if (inner_x > (width - 1) / 2)
        inner_x = (width - 1) / 2;
    uint32_t inner_y = radius + EDGE_INSET;
    if (inner_y > (height - 1) / 2)
        inner_y = (height - 1) / 2;

    uint32_t sample_x = right ? width - 1 - inner_x : inner_x;
    uint32_t fallback_y = bottom ? height - 1 - inner_y : inner_y;
    const uint8_t *fallback = pixels + (size_t) fallback_y * stride + (size_t) sample_x * 4;
    float edge = (float) radius - EDGE_INSET;
    if (edge < 0.0f)
        edge = 0.0f;

    for (uint32_t row = 0; row < radius; row++) {
        uint32_t y = bottom ? height - 1 - row : row;
        uint32_t safe_row = row < EDGE_INSET ? EDGE_INSET : row;
        uint32_t sample_y = bottom ? height - 1 - safe_row : safe_row;
        const uint8_t *sample = pixels + (size_t) sample_y * stride + (size_t) sample_x * 4;
        if (sample[3] < 230)
            sample = fallback;
        float dy = (float) (radius - row) - 0.5f;
        for (uint32_t column = 0; column < radius; column++) {
            uint32_t x = right ? width - 1 - column : column;
            uint8_t *pixel = pixels + (size_t) y * stride + (size_t) x * 4;
            if (corner->mode == WINDOW_CORNER_SOLID) {
                if (pixel[3] == 255)
                    continue;
                uint32_t uncovered = 255 - pixel[3];
                for (unsigned channel = 0; channel < 3; channel++) {
                    uint32_t fill = (corner->color >> ((2 - channel) * 8)) & 0xff;
                    uint32_t mixed = pixel[channel] + (fill * uncovered + 127) / 255;
                    pixel[channel] = (uint8_t) (mixed > 255 ? 255 : mixed);
                }
            } else {
                float dx = (float) (radius - column) - 0.5f;
                if (pixel[3] >= 254 && dx * dx + dy * dy < edge * edge)
                    continue;
                for (unsigned channel = 0; channel < 3; channel++) {
                    uint32_t original = sample[channel];
                    uint32_t straight = sample[3] ? (original * 255 + sample[3] / 2) / sample[3] : 0;
                    pixel[channel] = (uint8_t) (straight > 255 ? 255 : straight);
                }
            }
            pixel[3] = 255;
        }
    }
}

void window_corner_fill_bgra(const struct window_corner_settings *corner, uint8_t *pixels, uint32_t width,
                             uint32_t height, uint32_t stride)
{
    bool top = corner->mode == WINDOW_CORNER_ALL || corner->mode == WINDOW_CORNER_SOLID;
    if ((!top && corner->mode != WINDOW_CORNER_BOTTOM) || width < 8 || height < 8)
        return;

    uint32_t smaller = width < height ? width : height;
    uint32_t radius = (uint32_t) ((uint64_t) smaller * 45 / 100);
    if (radius > corner->radius)
        radius = corner->radius;

    fill_corner(corner, pixels, width, height, stride, radius, false, true);
    fill_corner(corner, pixels, width, height, stride, radius, true, true);
    if (top) {
        fill_corner(corner, pixels, width, height, stride, radius, false, false);
        fill_corner(corner, pixels, width, height, stride, radius, true, false);
    }
}
