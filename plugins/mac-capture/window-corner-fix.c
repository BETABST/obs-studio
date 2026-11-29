#include "window-corner-fix.h"

#include <math.h>

#define CORNER_MODE "corner_fix_mode"
#define CORNER_RADIUS "corner_fix_radius"
#define CORNER_COLOR "corner_fill_color"
#define TITLEBAR_MODE "titlebar_crop_mode"
#define TITLEBAR_HEIGHT "titlebar_crop_height_pt"
#define MIN_RADIUS 8
#define MAX_RADIUS 80
#define DEFAULT_RADIUS 36
#define EDGE_INSET 3

void window_corner_defaults(obs_data_t *settings)
{
    obs_data_set_default_int(settings, CORNER_MODE, WINDOW_CORNER_BOTTOM);
    obs_data_set_default_int(settings, CORNER_RADIUS, DEFAULT_RADIUS);
    obs_data_set_default_int(settings, CORNER_COLOR, 0);
    obs_data_set_default_int(settings, TITLEBAR_MODE, WINDOW_TITLEBAR_CROP_AUTO);
    obs_data_set_default_int(settings, TITLEBAR_HEIGHT, 32);
}

struct window_corner_settings window_corner_read(obs_data_t *settings)
{
    int64_t mode = obs_data_get_int(settings, CORNER_MODE);
    int64_t radius = obs_data_get_int(settings, CORNER_RADIUS);
    int64_t titlebar_mode = obs_data_get_int(settings, TITLEBAR_MODE);
    int64_t titlebar_height = obs_data_get_int(settings, TITLEBAR_HEIGHT);

    return (struct window_corner_settings) {
        .mode = mode >= WINDOW_CORNER_BOTTOM && mode <= WINDOW_CORNER_ORIGINAL ? (enum window_corner_mode) mode
                                                                             : WINDOW_CORNER_BOTTOM,
        .radius = (uint32_t) (radius < MIN_RADIUS ? MIN_RADIUS : (radius > MAX_RADIUS ? MAX_RADIUS : radius)),
        .color = (uint32_t) obs_data_get_int(settings, CORNER_COLOR),
        .titlebar_mode = titlebar_mode >= WINDOW_TITLEBAR_CROP_AUTO && titlebar_mode <= WINDOW_TITLEBAR_CROP_NONE
                            ? (enum window_titlebar_crop_mode) titlebar_mode : WINDOW_TITLEBAR_CROP_AUTO,
        .titlebar_custom_pt = (uint32_t) (titlebar_height < 1 ? 1 : (titlebar_height > 120 ? 120 : titlebar_height)),
    };
}

void window_corner_set_visibility(obs_properties_t *props, bool visible, struct window_corner_settings corner)
{
    obs_property_set_visible(obs_properties_get(props, CORNER_MODE), visible);
    obs_property_set_visible(obs_properties_get(props, CORNER_RADIUS), visible && corner.mode <= WINDOW_CORNER_CROP);
    obs_property_set_visible(obs_properties_get(props, CORNER_COLOR), visible && corner.mode == WINDOW_CORNER_SOLID);
    obs_property_set_visible(obs_properties_get(props, TITLEBAR_MODE), visible);
    obs_property_set_visible(obs_properties_get(props, TITLEBAR_HEIGHT),
                             visible && corner.titlebar_mode == WINDOW_TITLEBAR_CROP_CUSTOM);
}

static bool corner_mode_changed(obs_properties_t *props, obs_property_t *property, obs_data_t *settings)
{
    window_corner_set_visibility(props, obs_property_visible(property), window_corner_read(settings));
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
    obs_property_t *titlebar = obs_properties_add_list(props, TITLEBAR_MODE, obs_module_text("WindowTitlebar.Mode"),
                                                       OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_INT);
    obs_property_list_add_int(titlebar, obs_module_text("WindowTitlebar.Auto"), WINDOW_TITLEBAR_CROP_AUTO);
    obs_property_list_add_int(titlebar, obs_module_text("WindowTitlebar.Standard"), WINDOW_TITLEBAR_CROP_STANDARD_28PT);
    obs_property_list_add_int(titlebar, obs_module_text("WindowTitlebar.Expanded"), WINDOW_TITLEBAR_CROP_EXPANDED_32PT);
    obs_property_list_add_int(titlebar, obs_module_text("WindowTitlebar.Toolbar"), WINDOW_TITLEBAR_CROP_TOOLBAR_52PT);
    obs_property_list_add_int(titlebar, obs_module_text("WindowTitlebar.Custom"), WINDOW_TITLEBAR_CROP_CUSTOM);
    obs_property_list_add_int(titlebar, obs_module_text("WindowTitlebar.None"), WINDOW_TITLEBAR_CROP_NONE);
    obs_property_set_modified_callback(titlebar, corner_mode_changed);
    obs_properties_add_int_slider(props, TITLEBAR_HEIGHT, obs_module_text("WindowTitlebar.Height"), 1, 120, 1);
    window_corner_set_visibility(props, visible, (struct window_corner_settings) {0});
}

uint32_t window_corner_output_height(const struct window_corner_settings *corner, uint32_t height)
{
    if (corner->mode == WINDOW_CORNER_CROP && height > corner->radius)
        return height - corner->radius;
    return height;
}

uint32_t window_titlebar_crop_pixels(const struct window_corner_settings *corner, uint32_t width, uint32_t height,
                                     CGSize window_points)
{
    if (corner->titlebar_mode == WINDOW_TITLEBAR_CROP_NONE || width < 64 || height < 64)
        return 0;

    double scale = isfinite(window_points.width) && window_points.width > 1.0
                       ? (double) width / window_points.width : 2.0;
    double crop_pt = 28.0;
    switch (corner->titlebar_mode) {
        case WINDOW_TITLEBAR_CROP_AUTO: {
            static const unsigned ratios[][2] = {{16, 9}, {16, 10}, {4, 3}, {9, 16}, {64, 27}, {43, 18},
                                                  {21, 9}, {3, 2}, {1, 1}};
            for (size_t i = 0; i < sizeof(ratios) / sizeof(ratios[0]); ++i) {
                long long target = llround((double) width * ratios[i][1] / ratios[i][0]);
                double difference_pt = ((double) height - (double) target) / scale;
                if (target >= 16 && difference_pt >= 18.0 && difference_pt <= 64.0)
                    return height - (uint32_t) target;
            }
            break;
        }
        case WINDOW_TITLEBAR_CROP_EXPANDED_32PT: crop_pt = 32.0; break;
        case WINDOW_TITLEBAR_CROP_TOOLBAR_52PT: crop_pt = 52.0; break;
        case WINDOW_TITLEBAR_CROP_CUSTOM: crop_pt = corner->titlebar_custom_pt; break;
        case WINDOW_TITLEBAR_CROP_STANDARD_28PT:
        case WINDOW_TITLEBAR_CROP_NONE: break;
    }

    double crop = crop_pt * scale;
    uint32_t min_visible = corner->titlebar_mode == WINDOW_TITLEBAR_CROP_AUTO ? 32 : 16;
    if (crop >= height - min_visible)
        return 0;
    // Keep fixed presets on a whole pixel. Smart mode keeps the exact aspect-ratio result.
    uint32_t pixels = (uint32_t) llround(crop);
    return pixels < height - min_visible ? pixels : 0;
}

uint32_t window_titlebar_crop_in_capture(const struct window_corner_settings *corner, uint32_t width,
                                         uint32_t height, CGRect parent, CGRect capture)
{
    if (CGRectIsEmpty(parent) || CGRectIsEmpty(capture))
        return 0;
    if (CGRectEqualToRect(parent, capture))
        return window_titlebar_crop_pixels(corner, width, height, parent.size);
    /* Cropping the whole top strip here would also remove a popover above the window. */
    if (CGRectGetMinY(capture) < CGRectGetMinY(parent))
        return 0;

    double scale_x = (double) width / capture.size.width;
    double scale_y = (double) height / capture.size.height;
    uint32_t parent_width = (uint32_t) llround(parent.size.width * scale_x);
    uint32_t parent_height = (uint32_t) llround(parent.size.height * scale_y);
    uint32_t crop = window_titlebar_crop_pixels(corner, parent_width, parent_height, parent.size);
    if (!crop)
        return 0;

    double visible_crop = crop + (CGRectGetMinY(parent) - CGRectGetMinY(capture)) * scale_y;
    return visible_crop > 0 && visible_crop < height - 16.0 ? (uint32_t) llround(visible_crop) : 0;
}

uint32_t window_effective_output_height(const struct window_corner_settings *corner, uint32_t width, uint32_t height,
                                        CGSize window_points, uint32_t *top_crop)
{
    uint32_t cropped = window_titlebar_crop_pixels(corner, width, height, window_points);
    if (top_crop)
        *top_crop = cropped;
    return window_corner_output_height(corner, height - cropped);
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
                             uint32_t height, uint32_t stride, bool top_cropped)
{
    if (corner->mode == WINDOW_CORNER_CROP || corner->mode == WINDOW_CORNER_ORIGINAL || width < 8 || height < 8)
        return;

    uint32_t smaller = width < height ? width : height;
    uint32_t radius = (uint32_t) ((uint64_t) smaller * 45 / 100);
    if (radius > corner->radius)
        radius = corner->radius;

    fill_corner(corner, pixels, width, height, stride, radius, false, true);
    fill_corner(corner, pixels, width, height, stride, radius, true, true);
    if (!top_cropped && corner->mode != WINDOW_CORNER_BOTTOM) {
        fill_corner(corner, pixels, width, height, stride, radius, false, false);
        fill_corner(corner, pixels, width, height, stride, radius, true, false);
    }
}
