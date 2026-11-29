#include <obs-module.h>
#include <util/darray.h>
#include <util/threading.h>
#include <util/platform.h>

#import <CoreGraphics/CGWindow.h>
#import <Cocoa/Cocoa.h>

#include "window-utils.h"
#include "window-corner-fix.h"
#include "window-resolution.h"

struct window_capture {
    obs_source_t *source;

    struct cocoa_window window;

    //CGRect              bounds;
    //CGWindowListOption  window_option;
    CGWindowImageOption image_option;

    pthread_mutex_t settings_lock;
    struct window_corner_settings corner;

    DARRAY(uint8_t) buffer;

    pthread_t capture_thread;
    os_event_t *capture_event;
    os_event_t *stop_event;
};

static CGImageRef get_image(struct window_capture *wc, CGWindowImageOption option, CGSize *points)
{
    pthread_mutex_lock(&wc->window.name_lock);
    CGWindowID window_id = wc->window.window_id;
    pthread_mutex_unlock(&wc->window.name_lock);
    NSArray *windows = [(NSArray *) CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, window_id)
        autorelease];
    if (!windows.count) {
        obs_data_t *settings = obs_source_get_settings(wc->source);
        bool found = find_window(&wc->window, settings, false);
        obs_data_release(settings);
        if (!found)
            return NULL;
        pthread_mutex_lock(&wc->window.name_lock);
        window_id = wc->window.window_id;
        pthread_mutex_unlock(&wc->window.name_lock);
        windows = [(NSArray *) CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, window_id) autorelease];
    }

    CGRect bounds;
    NSDictionary *dict = windows.firstObject[(NSString *) kCGWindowBounds];
    if (dict && CGRectMakeWithDictionaryRepresentation((CFDictionaryRef) dict, &bounds))
        *points = bounds.size;

    return CGWindowListCreateImage(CGRectNull, kCGWindowListOptionIncludingWindow, window_id, option);
}

static inline void capture_frame(struct window_capture *wc)
{
    uint64_t ts = os_gettime_ns();
    pthread_mutex_lock(&wc->settings_lock);
    struct window_corner_settings corner = wc->corner;
    CGWindowImageOption option = wc->image_option;
    pthread_mutex_unlock(&wc->settings_lock);
    CGSize points = CGSizeZero;
    if (corner.titlebar_mode != WINDOW_TITLEBAR_CROP_NONE)
        option |= kCGWindowImageBoundsIgnoreFraming;
    CGImageRef img = get_image(wc, option, &points);
    if (!img)
        return;

    size_t width = CGImageGetWidth(img);
    size_t height = CGImageGetHeight(img);

    if (!width || !height || CGImageGetBitsPerPixel(img) != 32 || CGImageGetBitsPerComponent(img) != 8) {
        CGImageRelease(img);
        return;
    }

    CGDataProviderRef provider = CGImageGetDataProvider(img);
    CFDataRef data = provider ? CGDataProviderCopyData(provider) : NULL;
    size_t stride = CGImageGetBytesPerRow(img);
    if (!data || width > UINT32_MAX || height > UINT32_MAX || stride > UINT32_MAX ||
        !stride || height > (size_t) CFDataGetLength(data) / stride) {
        if (data)
            CFRelease(data);
        CGImageRelease(img);
        return;
    }

    uint32_t top_crop = 0;
    uint32_t output_height = window_effective_output_height(&corner, (uint32_t) width, (uint32_t) height,
                                                            points, &top_crop);
    uint8_t *pixels = (uint8_t *) CFDataGetBytePtr(data);
    if (corner.mode == WINDOW_CORNER_BOTTOM || corner.mode == WINDOW_CORNER_ALL ||
        corner.mode == WINDOW_CORNER_SOLID) {
        da_resize(wc->buffer, stride * height);
        memcpy(wc->buffer.array, pixels, stride * height);
        pixels = wc->buffer.array;
        window_corner_fill_bgra(&corner, pixels, (uint32_t) width, (uint32_t) height, (uint32_t) stride,
                                top_crop > 0);
    }

    struct obs_source_frame frame = {
        .format = VIDEO_FORMAT_BGRA,
        .width = (uint32_t) width,
        .height = output_height,
        .data[0] = pixels + (size_t) top_crop * stride,
        .linesize[0] = (uint32_t) stride,
        .timestamp = ts,
    };

    obs_source_output_video(wc->source, &frame);

    CGImageRelease(img);
    CFRelease(data);
}

static void *capture_thread(void *data)
{
    struct window_capture *wc = data;

    for (;;) {
        os_event_wait(wc->capture_event);
        if (os_event_try(wc->stop_event) != EAGAIN)
            break;

        @autoreleasepool {
            capture_frame(wc);
        }
    }

    return NULL;
}

static inline void *window_capture_create_internal(obs_data_t *settings, obs_source_t *source)
{
    struct window_capture *wc = bzalloc(sizeof(struct window_capture));

    wc->source = source;

    pthread_mutex_init(&wc->settings_lock, NULL);
    wc->corner = window_corner_read(settings);

    da_init(wc->buffer);

    init_window(&wc->window, settings);

    wc->image_option = window_capture_image_options(obs_data_get_bool(settings, "show_shadow"));

    os_event_init(&wc->capture_event, OS_EVENT_TYPE_AUTO);
    os_event_init(&wc->stop_event, OS_EVENT_TYPE_MANUAL);

    pthread_create(&wc->capture_thread, NULL, capture_thread, wc);

    return wc;
}

static void *window_capture_create(obs_data_t *settings, obs_source_t *source)
{
    @autoreleasepool {
        return window_capture_create_internal(settings, source);
    }
}

static void window_capture_destroy(void *data)
{
    struct window_capture *cap = data;

    os_event_signal(cap->stop_event);
    os_event_signal(cap->capture_event);

    pthread_join(cap->capture_thread, NULL);

    pthread_mutex_destroy(&cap->settings_lock);

    da_free(cap->buffer);

    os_event_destroy(cap->capture_event);
    os_event_destroy(cap->stop_event);

    destroy_window(&cap->window);

    bfree(cap);
}

static void window_capture_defaults(obs_data_t *settings)
{
    obs_data_set_default_bool(settings, "show_shadow", false);
    window_defaults(settings);
    window_corner_defaults(settings);
}

static obs_properties_t *window_capture_properties(void *data)
{
    struct window_capture *wc = data;
    obs_properties_t *props = obs_properties_create();

    add_window_properties(props);

    obs_properties_add_bool(props, "show_shadow", obs_module_text("WindowCapture.ShowShadow"));
    window_corner_add_properties(props, true);
    if (wc) {
        pthread_mutex_lock(&wc->settings_lock);
        struct window_corner_settings corner = wc->corner;
        pthread_mutex_unlock(&wc->settings_lock);
        window_corner_set_visibility(props, true, corner);
    }

    return props;
}

static inline void window_capture_update_internal(struct window_capture *wc, obs_data_t *settings)
{
    pthread_mutex_lock(&wc->settings_lock);
    wc->image_option = window_capture_image_options(obs_data_get_bool(settings, "show_shadow"));
    wc->corner = window_corner_read(settings);
    pthread_mutex_unlock(&wc->settings_lock);

    update_window(&wc->window, settings);

    if (wc->window.window_name.length) {
        blog(LOG_INFO,
             "[window-capture: '%s'] update settings:\n"
             "\twindow: %s\n"
             "\towner:  %s",
             obs_source_get_name(wc->source), [wc->window.window_name UTF8String], [wc->window.owner_name UTF8String]);
    }
}

static void window_capture_update(void *data, obs_data_t *settings)
{
    @autoreleasepool {
        return window_capture_update_internal(data, settings);
    }
}

static const char *window_capture_getname(void *unused)
{
    UNUSED_PARAMETER(unused);
    return obs_module_text("WindowCapture");
}

static inline void window_capture_tick_internal(struct window_capture *wc, float seconds)
{
    UNUSED_PARAMETER(seconds);
    os_event_signal(wc->capture_event);
}

static void window_capture_tick(void *data, float seconds)
{
    struct window_capture *wc = data;

    if (!obs_source_showing(wc->source))
        return;

    @autoreleasepool {
        return window_capture_tick_internal(data, seconds);
    }
}

struct obs_source_info window_capture_info = {
    .id = "window_capture",
    .type = OBS_SOURCE_TYPE_INPUT,
    .get_name = window_capture_getname,

    .create = window_capture_create,
    .destroy = window_capture_destroy,

    .output_flags = OBS_SOURCE_ASYNC_VIDEO,
    .video_tick = window_capture_tick,

    .get_defaults = window_capture_defaults,
    .get_properties = window_capture_properties,
    .update = window_capture_update,
    .icon_type = OBS_ICON_TYPE_WINDOW_CAPTURE,
};
