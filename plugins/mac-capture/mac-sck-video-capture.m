#include "mac-sck-common.h"
#include "mac-sck-frame-pacing.h"
#include "window-utils.h"

#include <mach/mach_time.h>

#include <graphics/vec2.h>
#include <graphics/vec3.h>
#include <util/dstr.h>

#include <util/platform.h>

API_AVAILABLE(macos(12.5)) static void destroy_screen_stream(struct screen_capture *sc)
{
    screen_capture_stop_target_keepalive(sc);
    bool main_audio = sc->capture_audio && !sc->audio_disp;
    screen_capture_stop_stream(sc, sc->audio_disp, false, true);
    screen_capture_stop_stream(sc, sc->disp, true, main_audio);
    os_atomic_set_long(&sc->window_width, 0);
    os_atomic_set_long(&sc->window_output_height, 0);
    sc->window_top_crop = 0;
    @synchronized (sc->capture_delegate) {
        [sc->audio_disp release];
        sc->audio_disp = nil;
        [sc->disp release];
        sc->disp = nil;
        ++sc->stream_generation;
        sc->window_update_pending = false;
        sc->window_update_time = 0;
    }

    if (sc->stream_properties) {
        [sc->stream_properties release];
        sc->stream_properties = NULL;
    }

    if (sc->prev) {
        /* Finish the last displayed frame after any older retirement. */
        if (!mac_iosurface_copy_ready(&sc->snapshot))
            mac_iosurface_copy_destroy(&sc->snapshot);
        mac_iosurface_copy_retire(&sc->snapshot, sc->prev);
        sc->prev = NULL;
    }
    mac_iosurface_copy_destroy(&sc->snapshot);
    if (sc->frame_pacing == ScreenCaptureLegacyZeroCopy)
        gs_texture_destroy(sc->tex);
    sc->tex = NULL;

    mac_iosurface_release(sc->current);
    sc->current = NULL;
}

API_AVAILABLE(macos(12.5)) static void sck_video_capture_destroy(void *data)
{
    struct screen_capture *sc = data;

    if (!sc)
        return;

    obs_enter_graphics();

    destroy_screen_stream(sc);
    gs_effect_destroy(sc->corner_effect);

    obs_leave_graphics();

    @synchronized (sc->capture_delegate) {
        sc->capture_delegate.sc = NULL;
    }

    os_sem_wait(sc->shareable_content_available);
    [sc->shareable_content release];
    os_sem_destroy(sc->shareable_content_available);
    [sc->capture_delegate release];
    dispatch_release(sc->capture_queue);
    [sc->application_id release];
    [sc->window_bundle_id release];
    [sc->window_owner_name release];
    [sc->window_title release];

    pthread_mutex_destroy(&sc->mutex);
    bfree(sc);
}

API_AVAILABLE(macos(13.0)) static bool start_window_desktop_audio(struct screen_capture *sc)
{
    os_sem_wait(sc->shareable_content_available);
    SCDisplay *display = sc->shareable_content.displays.firstObject;
    for (SCDisplay *candidate in sc->shareable_content.displays) {
        if (candidate.displayID == CGMainDisplayID()) {
            display = candidate;
            break;
        }
    }
    SCContentFilter *filter =
        display ? [[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]] : nil;
    os_sem_post(sc->shareable_content_available);
    if (!filter)
        return false;

    SCStreamConfiguration *configuration = [[SCStreamConfiguration alloc] init];
    configuration.capturesAudio = YES;
    configuration.excludesCurrentProcessAudio = YES;
    configuration.channelCount = 2;
    configuration.width = 2;
    configuration.height = 2;
    configuration.minimumFrameInterval = CMTimeMake(1, 1);
    sc->audio_disp = [[SCStream alloc] initWithFilter:filter configuration:configuration delegate:sc->capture_delegate];
    [filter release];
    [configuration release];

    if (screen_capture_start_stream(sc, sc->audio_disp, false, true))
        return true;
    screen_capture_stop_stream(sc, sc->audio_disp, false, true);
    @synchronized (sc->capture_delegate) {
        [sc->audio_disp release];
        sc->audio_disp = nil;
    }
    return false;
}

static ScreenCaptureFramePacing screen_frame_pacing(obs_data_t *settings)
{
    int64_t mode = obs_data_get_int(settings, "frame_pacing_mode");
    return mode >= ScreenCaptureHighRefresh && mode <= ScreenCaptureLegacyZeroCopy ? (ScreenCaptureFramePacing) mode
                                                                                   : ScreenCaptureHighRefresh;
}

static int32_t display_mode_refresh_rate(CGDirectDisplayID display)
{
    if (!display)
        return 0;
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(display);
    if (!mode)
        return 0;
    double hz = CGDisplayModeGetRefreshRate(mode);
    CGDisplayModeRelease(mode);
    return (isfinite(hz) && hz > 0.0 && hz <= (double) INT32_MAX) ? (int32_t) lround(hz) : 0;
}

static int32_t screen_refresh_rate(CGDirectDisplayID target)
{
    int32_t rate = display_mode_refresh_rate(target);
    if (rate > 0)
        return rate;
    CGDirectDisplayID display = target ?: CGMainDisplayID();
    CGDisplayModeRef current = CGDisplayCopyDisplayMode(display);
    CFArrayRef modes = CGDisplayCopyAllDisplayModes(display, NULL);
    if (current && modes) {
        size_t width = CGDisplayModeGetPixelWidth(current);
        size_t height = CGDisplayModeGetPixelHeight(current);
        for (CFIndex i = 0, count = CFArrayGetCount(modes); i < count; ++i) {
            CGDisplayModeRef mode = (CGDisplayModeRef) CFArrayGetValueAtIndex(modes, i);
            if (CGDisplayModeGetPixelWidth(mode) != width || CGDisplayModeGetPixelHeight(mode) != height)
                continue;
            double hz = CGDisplayModeGetRefreshRate(mode);
            if (isfinite(hz) && hz > rate && hz <= (double) INT32_MAX)
                rate = (int32_t) lround(hz);
        }
    }
    if (modes)
        CFRelease(modes);
    if (current)
        CGDisplayModeRelease(current);
    return rate > 0 ? rate : 60;
}

static CMTime frame_interval(ScreenCaptureFramePacing pacing, CGDirectDisplayID target)
{
    struct obs_video_info video = {0};
    bool has_video = obs_get_video_info(&video) && video.fps_num && video.fps_den && video.fps_num <= INT32_MAX;
    CMTime interval = has_video ? CMTimeMake(video.fps_den, (int32_t) video.fps_num) : CMTimeMake(1, 60);
    if (pacing == ScreenCaptureHighRefresh && has_video)
        return screen_capture_high_refresh_interval(video.fps_num, video.fps_den, screen_refresh_rate(target));
    if (pacing == ScreenCaptureLegacyZeroCopy)
        return CMTimeMultiplyByFloat64(interval, 0.9);
    return interval;
}

API_AVAILABLE(macos(12.5))
static void configure_frame_pacing(struct screen_capture *sc, CGDirectDisplayID target)
{
    sc->stream_properties.queueDepth = sc->frame_pacing == ScreenCaptureLegacyZeroCopy ? 8 : 6;
    CMTime interval = frame_interval(sc->frame_pacing, target);
    sc->stream_properties.minimumFrameInterval = interval;
    MACCAP_LOG(LOG_INFO, "Frame pacing mode %d, queue depth %ld, capture interval %.3f ms",
               (int) sc->frame_pacing, (long) sc->stream_properties.queueDepth, CMTimeGetSeconds(interval) * 1000.0);
}

static void save_window_size(obs_source_t *source, const struct screen_capture_window_geometry *geometry)
{
    if (geometry->proxy || !screen_capture_has_window_size(geometry->parent.size))
        return;
    obs_data_t *settings = obs_source_get_settings(source);
    obs_data_set_double(settings, "window_width_pt", geometry->parent.size.width);
    obs_data_set_double(settings, "window_height_pt", geometry->parent.size.height);
    obs_data_release(settings);
}

static void keep_proxy_window_size(struct screen_capture_window_geometry *geometry, CGSize known_size)
{
    if (geometry->proxy && screen_capture_has_window_size(known_size)) {
        geometry->parent.size = known_size;
        geometry->capture = geometry->parent;
        geometry->child_bounds = CGRectZero;
    }
}

API_AVAILABLE(macos(12.5))
static void configure_window_resolution(struct screen_capture *sc, SCContentFilter *filter,
                                        struct screen_capture_window_geometry geometry)
{
    sc->window_geometry = geometry;
    sc->window_points = geometry.parent.size;
    sc->window_native_scale = geometry.backing_scale >= 1.0 ? geometry.backing_scale : 1.0;
    if (@available(macOS 14.0, *)) {
        float scale = filter.pointPixelScale;
        if (isfinite(scale) && scale >= 1.0f)
            sc->window_native_scale = scale;
        sc->stream_properties.captureResolution = sc->resolution_mode == WindowResolutionNominal1x
            ? SCCaptureResolutionNominal : SCCaptureResolutionBest;
        sc->stream_properties.ignoreGlobalClipSingleWindow = CGRectIsEmpty(geometry.source_rect);
    }

    CGSize pixels = window_resolution_target(sc->resolution_mode, geometry.capture.size, sc->window_native_scale);
    sc->stream_properties.width = (size_t) pixels.width;
    sc->stream_properties.height = (size_t) pixels.height;
    sc->stream_properties.sourceRect = geometry.source_rect;
    MACCAP_LOG(LOG_INFO, "Window capture on display %u (%s): %.0fx%.0f pt at %.2fx, requesting %.0fx%.0f px",
               geometry.display, CGRectIsEmpty(geometry.source_rect) ? "independent" : "display",
               geometry.capture.size.width, geometry.capture.size.height, sc->window_native_scale,
               pixels.width, pixels.height);
}

API_AVAILABLE(macos(12.5)) static void read_window_identity(struct screen_capture *sc, obs_data_t *settings)
{
    [sc->window_bundle_id release];
    [sc->window_owner_name release];
    [sc->window_title release];
    sc->window_bundle_id = [[NSString alloc] initWithUTF8String:obs_data_get_string(settings, "window_bundle_id")];
    const char *owner = obs_data_get_string(settings, "window_owner_name");
    const char *title = obs_data_get_string(settings, "window_title");
    sc->window_owner_name = [[NSString alloc] initWithUTF8String:obs_data_has_user_value(settings, "window_owner_name") ? owner
                                                      : obs_data_get_string(settings, "owner_name")];
    sc->window_title = [[NSString alloc] initWithUTF8String:obs_data_has_user_value(settings, "window_title") ? title
                                                 : obs_data_get_string(settings, "window_name")];
    double saved_w = obs_data_get_double(settings, "window_width_pt");
    double saved_h = obs_data_get_double(settings, "window_height_pt");
    CGSize saved_size = CGSizeMake(saved_w, saved_h);
    if (screen_capture_has_window_size(saved_size) && !screen_capture_has_window_size(sc->window_points)) {
        sc->window_points = saved_size;
    }
}

API_AVAILABLE(macos(12.5)) static void save_window_identity(struct screen_capture *sc, SCWindow *window)
{
    obs_data_t *settings = obs_source_get_settings(sc->source);
    obs_data_set_int(settings, "window", window.windowID);
    obs_data_set_string(settings, "window_bundle_id", (window.owningApplication.bundleIdentifier ?: @"").UTF8String);
    obs_data_set_string(settings, "window_owner_name", (window.owningApplication.applicationName ?: @"").UTF8String);
    obs_data_set_string(settings, "window_title", (window.title ?: @"").UTF8String);
    read_window_identity(sc, settings);
    obs_data_release(settings);
}

API_AVAILABLE(macos(12.5)) static bool init_screen_stream(struct screen_capture *sc)
{
    SCContentFilter *content_filter = nil;
    CGDirectDisplayID refresh_display = sc->capture_type == ScreenCaptureWindowStream ? 0 : sc->display;
    os_atomic_set_bool(&sc->capture_failed, false);
    sc->target_application_pid = 0;

    sc->frame = CGRectZero;
    sc->stream_properties = [[SCStreamConfiguration alloc] init];
    os_sem_wait(sc->shareable_content_available);

    SCDisplayRef (^get_target_display)(void) = ^SCDisplayRef {
        for (SCDisplay *display in sc->shareable_content.displays) {
            if (display.displayID == sc->display) {
                return display;
            }
        }
        return nil;
    };

    void (^set_display_mode)(struct screen_capture *, SCDisplay *) =
        ^void(struct screen_capture *capture_data, SCDisplay *target_display) {
            CGDisplayModeRef display_mode = CGDisplayCopyDisplayMode(target_display.displayID);
            size_t width = CGDisplayModeGetPixelWidth(display_mode);
            size_t height = CGDisplayModeGetPixelHeight(display_mode);
            CGDisplayModeRelease(display_mode);
            struct obs_video_info ovi = {0};
            if (width > 0 && height > 0 && obs_get_video_info(&ovi) && ovi.base_width > 0 && ovi.base_height > 0) {
                double max_edge = fmax(2560.0, fmax((double) ovi.base_width, (double) ovi.base_height));
                double cur_edge = fmax((double) width, (double) height);
                if (cur_edge > max_edge) {
                    double ratio = max_edge / cur_edge;
                    width = (size_t) fmax(1.0, round((double) width * ratio));
                    height = (size_t) fmax(1.0, round((double) height * ratio));
                }
            }
            capture_data->frame.size = CGSizeMake((CGFloat) width, (CGFloat) height);
            [capture_data->stream_properties setWidth:width];
            [capture_data->stream_properties setHeight:height];
        };

    switch (sc->capture_type) {
        case ScreenCaptureDisplayStream: {
            SCDisplay *target_display = get_target_display();
            if (target_display == nil) {
                MACCAP_ERR("init_screen_stream: Invalid target display ID:  %u\n", sc->display);
                os_sem_post(sc->shareable_content_available);
                sc->disp = NULL;
                return true;
            }
            if (sc->hide_obs) {
                SCRunningApplication *obsApp = nil;
                NSString *mainBundleIdentifier = [[NSBundle mainBundle] bundleIdentifier];
                for (SCRunningApplication *app in sc->shareable_content.applications) {
                    if ([app.bundleIdentifier isEqualToString:mainBundleIdentifier]) {
                        obsApp = app;
                        break;
                    }
                }
                NSArray *exclusions = [[NSArray alloc] initWithObjects:obsApp, nil];
                NSArray *empty = [[NSArray alloc] init];
                content_filter = [[SCContentFilter alloc] initWithDisplay:target_display
                                                    excludingApplications:exclusions
                                                         exceptingWindows:empty];
                [empty release];
                [exclusions release];
            } else {
                NSArray *empty = [[NSArray alloc] init];
                content_filter = [[SCContentFilter alloc] initWithDisplay:target_display excludingWindows:empty];
                [empty release];
            }

            set_display_mode(sc, target_display);
        } break;
        case ScreenCaptureWindowStream: {
            SCWindow *target_window = screen_capture_match_window(sc->shareable_content.windows, sc->window,
                                                                       sc->window_bundle_id, sc->window_owner_name,
                                                                       sc->window_title);
            if (!target_window)
                goto missing_target;

            if (target_window.windowID != sc->window) {
                MACCAP_LOG(LOG_INFO, "Reconnected window '%s' (%s): old ID %u -> new ID %u",
                           (target_window.title ?: @"").UTF8String,
                           (target_window.owningApplication.applicationName ?: @"").UTF8String, sc->window,
                           target_window.windowID);
                sc->window = target_window.windowID;
            }
            save_window_identity(sc, target_window);
            sc->target_application_pid = target_window.owningApplication.processID;

            struct screen_capture_window_geometry geometry;
            if (!screen_capture_read_window_geometry(sc->window, sc->target_application_pid, &geometry) ||
                !screen_capture_has_window_size(geometry.parent.size)) {
                geometry = (struct screen_capture_window_geometry) {
                    .parent = target_window.frame,
                    .capture = target_window.frame,
                };
            }
            geometry.proxy |= screen_capture_is_stage_manager_proxy_window(target_window, sc->shareable_content.windows);
            if (geometry.proxy)
                geometry.source_rect = CGRectZero;
            keep_proxy_window_size(&geometry, sc->window_points);
            if (!screen_capture_has_window_size(geometry.capture.size))
                goto missing_target;

            SCDisplay *window_display = nil;
            if (!CGRectIsEmpty(geometry.source_rect)) {
                for (SCDisplay *candidate in sc->shareable_content.displays) {
                    if (candidate.displayID == geometry.display) {
                        window_display = candidate;
                        break;
                    }
                }
            }
            if (window_display) {
                content_filter = [[SCContentFilter alloc] initWithDisplay:window_display
                                                        includingWindows:@[target_window]];
            } else {
                content_filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:target_window];
                geometry.source_rect = CGRectZero;
                geometry.capture = geometry.parent;
                geometry.child_bounds = CGRectZero;
            }
            refresh_display = geometry.display ?: CGMainDisplayID();
            configure_window_resolution(sc, content_filter, geometry);
            save_window_size(sc->source, &geometry);

            if (@available(macOS 14.2, *))
                [sc->stream_properties setIncludeChildWindows:YES];
        } break;
        case ScreenCaptureApplicationStream: {
            SCDisplay *target_display = get_target_display();
            if (!target_display)
                goto missing_target;
            SCRunningApplication *target_application = nil;
            for (SCRunningApplication *application in sc->shareable_content.applications) {
                if ([application.bundleIdentifier isEqualToString:sc->application_id]) {
                    target_application = application;
                    break;
                }
            }
            if (!target_application)
                goto missing_target;
            sc->target_application_pid = target_application.processID;
            content_filter = [[SCContentFilter alloc] initWithDisplay:target_display
                                                includingApplications:@[target_application]
                                                     exceptingWindows:@[]];
            if (@available(macOS 14.2, *))
                content_filter.includeMenuBar = YES;

            set_display_mode(sc, target_display);
        } break;
    }
    os_sem_post(sc->shareable_content_available);

    CGColorRef background = CGColorGetConstantColor(kCGColorClear);
    bool target_is_frontmost = true;
    if (sc->capture_type == ScreenCaptureWindowStream && sc->target_application_pid > 0) {
        NSRunningApplication *front = [NSWorkspace sharedWorkspace].frontmostApplication;
        if (front && front.processIdentifier != sc->target_application_pid)
            target_is_frontmost = false;
    }
    [sc->stream_properties setShowsCursor:(!sc->hide_cursor && target_is_frontmost)];
    [sc->stream_properties setColorSpaceName:kCGColorSpaceDisplayP3];
    [sc->stream_properties setBackgroundColor:background];
    configure_frame_pacing(sc, refresh_display);

    OSType pixelFormat = sck_get_preferred_pixel_format();
    [sc->stream_properties setPixelFormat:pixelFormat];

    bool window_desktop_audio = sc->capture_audio && sc->capture_type == ScreenCaptureWindowStream &&
                                !sc->window_audio_app_only;
    bool main_audio = sc->capture_audio && !window_desktop_audio;

    if (@available(macOS 13.0, *)) {
        [sc->stream_properties setCapturesAudio:main_audio];
        [sc->stream_properties setExcludesCurrentProcessAudio:YES];
        [sc->stream_properties setChannelCount:2];
    } else if (sc->capture_type != ScreenCaptureWindowStream) {
        [content_filter release];
        return true;
    }

    sc->disp = [[SCStream alloc] initWithFilter:content_filter configuration:sc->stream_properties
                                       delegate:sc->capture_delegate];
    [content_filter release];
    if (!screen_capture_start_stream(sc, sc->disp, true, main_audio)) {
        if (sc->capture_type == ScreenCaptureDisplayStream)
            return false;
        os_atomic_set_bool(&sc->capture_failed, true);
        return true;
    }

    if (sc->capture_type == ScreenCaptureWindowStream || sc->capture_type == ScreenCaptureApplicationStream)
        screen_capture_start_target_keepalive(sc, sc->target_application_pid);

    if (@available(macOS 13.0, *)) {
        if (window_desktop_audio && !start_window_desktop_audio(sc))
            MACCAP_LOG(LOG_WARNING, "Window video started, but desktop audio could not be started");
    }
    return true;

missing_target:
    os_sem_post(sc->shareable_content_available);
    os_atomic_set_bool(&sc->capture_failed, true);
    return true;
}

static gs_effect_t *load_window_corner_effect(bool rectangle)
{
    char *effect_path = obs_module_file("window_corner_fix.effect");
    char *color_path = obs_find_data_file("color.effect");
    char *effect_source = effect_path ? os_quick_read_utf8_file(effect_path) : NULL;
    char *color_source = color_path ? os_quick_read_utf8_file(color_path) : NULL;
    gs_effect_t *effect = NULL;
    if (effect_source && color_source) {
        struct dstr source = {0};
        dstr_copy(&source, rectangle ? "#define CORNER_IMAGE_TYPE texture_rect\n"
                                     : "#define CORNER_IMAGE_TYPE texture2d\n");
        dstr_cat(&source, color_source);
        dstr_cat(&source, "\n");
        dstr_cat(&source, effect_source);
        char *error = NULL;
        effect = gs_effect_create(source.array, NULL, &error);
        if (!effect)
            MACCAP_ERR("Window corner effect could not be compiled: %s", error ? error : "shader compilation failed");
        bfree(error);
        dstr_free(&source);
    } else {
        MACCAP_ERR("Window corner effect resources could not be loaded");
    }
    bfree(color_source);
    bfree(effect_source);
    bfree(color_path);
    bfree(effect_path);
    return effect;
}

API_AVAILABLE(macos(12.5)) static void configure_window_effects(struct screen_capture *sc)
{
    bool rectangle = gs_get_device_type() == GS_DEVICE_OPENGL && sc->frame_pacing == ScreenCaptureLegacyZeroCopy;
    sc->effect = obs_get_base_effect(rectangle ? OBS_EFFECT_DEFAULT_RECT : OBS_EFFECT_DEFAULT);
    gs_effect_destroy(sc->corner_effect);
    sc->corner_effect = load_window_corner_effect(rectangle);
}

static void update_window_output_size(struct screen_capture *sc)
{
    const struct screen_capture_window_geometry *geometry = &sc->rendered_window_geometry;
    uint32_t width = gs_texture_get_width(sc->tex);
    uint32_t height = gs_texture_get_height(sc->tex);
    uint32_t output_height = height;
    sc->window_top_crop = 0;
    if (sc->corner_effect && screen_capture_has_window_size(geometry->capture.size)) {
        sc->window_top_crop = window_titlebar_crop_in_capture(&sc->corner, width, height,
                                                             geometry->parent, geometry->capture);
        double crop_limit = CGRectGetMinY(geometry->capture) +
            (height ? (double) sc->window_top_crop / height * CGRectGetHeight(geometry->capture) : 0);
        if (!CGRectIsEmpty(geometry->child_bounds) && CGRectGetMinY(geometry->child_bounds) < crop_limit)
            sc->window_top_crop = 0;
        output_height = window_corner_output_height(&sc->corner, height - sc->window_top_crop);
    }
    os_atomic_set_long(&sc->window_width, (long) width);
    os_atomic_set_long(&sc->window_output_height, (long) output_height);
}

static void draw_window_corners(struct screen_capture *sc)
{
    gs_effect_t *effect = sc->corner_effect;
    uint32_t width = gs_texture_get_width(sc->tex);
    uint32_t height = gs_texture_get_height(sc->tex);
    if (!width || !height)
        return;

    uint32_t output_height = (uint32_t) os_atomic_load_long(&sc->window_output_height);
    if (!output_height)
        return;
    struct vec2 size;
    struct vec2 uv_to_pixel;
    struct vec3 fill;
    vec2_set(&size, (float) width, (float) height);
    if (gs_texture_is_rect(sc->tex))
        vec2_set(&uv_to_pixel, 1.0f, 1.0f);
    else
        uv_to_pixel = size;

    uint32_t color = sc->corner.color;
    vec3_set(&fill, (float) (color & 0xff) / 255.0f, (float) ((color >> 8) & 0xff) / 255.0f,
             (float) ((color >> 16) & 0xff) / 255.0f);
    gs_effect_set_texture(gs_effect_get_param_by_name(effect, "image"), sc->tex);
    gs_effect_set_vec2(gs_effect_get_param_by_name(effect, "tex_size"), &size);
    gs_effect_set_vec2(gs_effect_get_param_by_name(effect, "uv_to_pixel"), &uv_to_pixel);
    gs_effect_set_vec3(gs_effect_get_param_by_name(effect, "fill_color"), &fill);
    gs_effect_set_float(gs_effect_get_param_by_name(effect, "visible_ratio"), (float) output_height / (float) height);
    gs_effect_set_float(gs_effect_get_param_by_name(effect, "top_crop_ratio"),
                        (float) sc->window_top_crop / (float) height);
    gs_effect_set_int(gs_effect_get_param_by_name(effect, "top_cropped"), sc->window_top_crop > 0);
    gs_effect_set_float(gs_effect_get_param_by_name(effect, "corner_radius"), (float) sc->corner.radius);
    gs_effect_set_int(gs_effect_get_param_by_name(effect, "corner_mode"), (int) sc->corner.mode);
    while (gs_effect_loop(effect, "DrawWindow"))
        gs_draw_sprite(sc->tex, 0, width, output_height);
}

API_AVAILABLE(macos(12.5)) static void *sck_video_capture_create(obs_data_t *settings, obs_source_t *source)
{
    struct screen_capture *sc = bzalloc(sizeof(struct screen_capture));

    sc->source = source;
    sc->hide_cursor = !obs_data_get_bool(settings, "show_cursor");
    sc->hide_obs = obs_data_get_bool(settings, "hide_obs");
    sc->show_empty_names = obs_data_get_bool(settings, "show_empty_names");
    sc->show_hidden_windows = obs_data_get_bool(settings, "show_hidden_windows");
    sc->window = (CGWindowID) obs_data_get_int(settings, "window");
    read_window_identity(sc, settings);
    sc->capture_type = (unsigned int) obs_data_get_int(settings, "type");
    sc->audio_only = false;
    sc->corner = window_corner_read(settings);
    sc->frame_pacing = screen_frame_pacing(settings);
    sc->resolution_mode = window_resolution_mode(settings);
    if (@available(macOS 13.0, *))
        sc->capture_audio = obs_data_get_bool(settings, "capture_audio");
    sc->window_audio_app_only = obs_data_get_bool(settings, "window_audio_app_only");
    obs_source_set_audio_active(source, sc->capture_audio);
    dispatch_queue_attr_t queue_attr =
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
    sc->capture_queue = dispatch_queue_create("org.obsproject.sck.video", queue_attr);
    pthread_mutex_init(&sc->mutex, NULL);

    os_sem_init(&sc->shareable_content_available, 1);
    screen_capture_build_content_list(sc, sc->capture_type == ScreenCaptureDisplayStream);

    sc->capture_delegate = [[ScreenCaptureDelegate alloc] init];
    sc->capture_delegate.sc = sc;

    obs_enter_graphics();
    configure_window_effects(sc);
    obs_leave_graphics();

    if (!sc->effect)
        goto fail;

    sc->display = get_display_migrate_settings(settings);

    sc->application_id = [[NSString alloc] initWithUTF8String:obs_data_get_string(settings, "application")];

    if (obs_source_showing(sc->source)) {
        if (!init_screen_stream(sc))
            goto fail;
    }

    return sc;

fail:
    sck_video_capture_destroy(sc);
    return NULL;
}

static CGRect parent_in_capture(struct screen_capture_window_geometry geometry)
{
    return CGRectOffset(geometry.parent, -geometry.capture.origin.x, -geometry.capture.origin.y);
}

API_AVAILABLE(macos(12.5))
static void update_window_configuration(struct screen_capture *sc, struct screen_capture_window_geometry geometry,
                                        CMTime interval, CGSize pixel_size)
{
    if (sc->window_update_pending || !screen_capture_has_window_size(geometry.capture.size))
        return;

    bool show_cursor = !sc->hide_cursor;
    NSRunningApplication *front = NSWorkspace.sharedWorkspace.frontmostApplication;
    if (front && sc->target_application_pid > 0 && front.processIdentifier != sc->target_application_pid)
        show_cursor = false;
    SCStreamConfiguration *configuration = sc->stream_properties;
    const struct screen_capture_window_geometry previous = sc->window_geometry;
    if (CGRectEqualToRect(configuration.sourceRect, geometry.source_rect) &&
        configuration.showsCursor == show_cursor && configuration.width == (size_t) pixel_size.width &&
        configuration.height == (size_t) pixel_size.height &&
        CMTimeCompare(configuration.minimumFrameInterval, interval) == 0 &&
        CGRectEqualToRect(parent_in_capture(previous), parent_in_capture(geometry)) &&
        CGRectEqualToRect(previous.child_bounds, geometry.child_bounds))
        return;

    obs_source_t *source = obs_source_get_ref(sc->source);
    if (!source)
        return;
    uint64_t generation = sc->stream_generation;
    sc->window_update_pending = true;
    sc->pending_window_geometry = geometry;
    sc->window_update_time = mach_absolute_time();
    configuration.sourceRect = geometry.source_rect;
    configuration.showsCursor = show_cursor;
    configuration.width = (size_t) pixel_size.width;
    configuration.height = (size_t) pixel_size.height;
    configuration.minimumFrameInterval = interval;
    [sc->disp updateConfiguration:configuration completionHandler:^(NSError *error) {
        @synchronized (sc->capture_delegate) {
            if (sc->stream_generation == generation) {
                sc->window_update_pending = false;
                if (error) {
                    os_atomic_set_bool(&sc->capture_failed, true);
                    MACCAP_ERR("Failed to update window stream: %s", error.localizedDescription.UTF8String);
                } else {
                    sc->window_geometry = geometry;
                    if (!CGSizeEqualToSize(sc->window_points, geometry.parent.size))
                        save_window_size(sc->source, &geometry);
                    sc->window_points = geometry.parent.size;
                }
            }
        }
        obs_source_release(source);
    }];
}

API_AVAILABLE(macos(12.5)) static void schedule_capture_reconnect(struct screen_capture *sc)
{
    uint64_t now = os_gettime_ns();
    uint64_t interval = sc->capture_type == ScreenCaptureWindowStream && !os_atomic_load_bool(&sc->capture_failed)
        ? 500 * NSEC_PER_MSEC : 1500 * NSEC_PER_MSEC;
    if (now - sc->last_reconnect_attempt_ns < interval ||
        os_atomic_load_bool(&sc->reconnect_pending) || !obs_source_showing(sc->source))
        return;
    sc->last_reconnect_attempt_ns = now;

    obs_enter_graphics();
    uint64_t generation = sc->stream_generation;
    ScreenCaptureStreamType type = sc->capture_type;
    ScreenCaptureFramePacing pacing = sc->frame_pacing;
    CGWindowID window_id = sc->window;
    pid_t application_pid = sc->target_application_pid;
    bool failed = os_atomic_load_bool(&sc->capture_failed) || !sc->disp;
    NSString *application = [[sc->application_id copy] autorelease];
    bool configured = type == ScreenCaptureWindowStream
        ? (window_id != kCGNullWindowID || sc->window_bundle_id.length || sc->window_owner_name.length)
        : (type == ScreenCaptureApplicationStream && application.length);
    obs_leave_graphics();
    if (!configured)
        return;

    obs_source_t *source = obs_source_get_ref(sc->source);
    if (!source)
        return;

    os_atomic_set_bool(&sc->reconnect_pending, true);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            bool target_lost = false;
            bool route_changed = false;
            if (!failed && type == ScreenCaptureWindowStream) {
                struct screen_capture_window_geometry geometry;
                target_lost = !screen_capture_read_window_geometry(window_id, application_pid, &geometry);
                if (!target_lost) {
                    CMTime capture_interval = frame_interval(pacing, geometry.display);
                    @synchronized (sc->capture_delegate) {
                        if (sc->stream_generation == generation && sc->disp && sc->window == window_id) {
                            keep_proxy_window_size(&geometry, sc->window_points);
                            const struct screen_capture_window_geometry previous = sc->window_geometry;
                            CGSize pixels = window_resolution_target(sc->resolution_mode, geometry.capture.size,
                                                                     sc->window_native_scale);
                            bool same_size = sc->stream_properties.width == (size_t) pixels.width &&
                                             sc->stream_properties.height == (size_t) pixels.height;
                            bool crop_changed = !CGRectEqualToRect(parent_in_capture(previous),
                                                                   parent_in_capture(geometry));
                            /* Equal-sized samples cannot identify a changed mapping. Restart that
                             * transition so callbacks from the former filter cannot publish. */
                            route_changed = geometry.display != previous.display ||
                                geometry.backing_scale != previous.backing_scale ||
                                CGRectIsEmpty(geometry.source_rect) != CGRectIsEmpty(previous.source_rect) ||
                                (!sc->window_update_pending && same_size && crop_changed);
                            if (!route_changed)
                                update_window_configuration(sc, geometry, capture_interval, pixels);
                        }
                    }
                }
            } else if (!failed) {
                NSRunningApplication *running = [NSRunningApplication runningApplicationWithProcessIdentifier:
                                                                     application_pid];
                target_lost = ![running.bundleIdentifier isEqualToString:application];
            }

            if (!failed && !target_lost && !route_changed) {
                os_atomic_set_bool(&sc->reconnect_pending, false);
                obs_source_release(source);
                return;
            }

            [SCShareableContent getShareableContentExcludingDesktopWindows:YES onScreenWindowsOnly:NO
                completionHandler:^(SCShareableContent *content, NSError *error) {
                    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                        @autoreleasepool {
                            bool reconfigured = false;
                            obs_enter_graphics();
                            bool same_target = sc->stream_generation == generation && sc->capture_type == type &&
                                (type == ScreenCaptureWindowStream ? sc->window == window_id
                                                                  : [sc->application_id isEqualToString:application]);
                            if (same_target && (os_atomic_load_bool(&sc->capture_failed) || !sc->disp ||
                                                route_changed ||
                                                (target_lost && sc->target_application_pid == application_pid))) {
                                if (!error && content) {
                                    destroy_screen_stream(sc);
                                    os_sem_wait(sc->shareable_content_available);
                                    [sc->shareable_content release];
                                    sc->shareable_content = [content retain];
                                    os_sem_post(sc->shareable_content_available);
                                    if (!init_screen_stream(sc))
                                        os_atomic_set_bool(&sc->capture_failed, true);
                                } else {
                                    os_atomic_set_bool(&sc->capture_failed, true);
                                }
                                reconfigured = !os_atomic_load_bool(&sc->capture_failed);
                            }
                            obs_leave_graphics();
                            if (reconfigured)
                                obs_source_update_properties(source);
                            os_atomic_set_bool(&sc->reconnect_pending, false);
                            obs_source_release(source);
                        }
                    });
                }];
        }
    });
}

API_AVAILABLE(macos(12.5)) static void sck_video_capture_tick(void *data, float seconds __unused)
{
    struct screen_capture *sc = data;

    @autoreleasepool {
        schedule_capture_reconnect(sc);
    }

    obs_enter_graphics();
    if (!mac_iosurface_copy_ready(&sc->snapshot) || pthread_mutex_lock(&sc->mutex)) {
        obs_leave_graphics();
        return;
    }
    struct screen_capture_window_geometry geometry = sc->current_window_geometry;
    IOSurfaceRef surface = sc->current;
    sc->current = NULL;
    pthread_mutex_unlock(&sc->mutex);
    if (!surface || !obs_source_showing(sc->source)) {
        mac_iosurface_release(surface);
        obs_leave_graphics();
        return;
    }

    uint64_t previous_copy = sc->snapshot.sequence;
    if (sc->frame_pacing == ScreenCaptureLegacyZeroCopy) {
        if (!mac_iosurface_copy_prepare(&sc->snapshot)) {
            mac_iosurface_release(surface);
            obs_leave_graphics();
            return;
        }
        gs_texture_t *texture = gs_texture_create_from_iosurface(surface);
        if (!texture) {
            mac_iosurface_release(surface);
            obs_leave_graphics();
            return;
        }
        mac_iosurface_copy_retire(&sc->snapshot, sc->prev);
        gs_texture_destroy(sc->tex);
        sc->tex = texture;
        sc->prev = surface;
    } else {
        sc->tex = mac_iosurface_copy_take(&sc->snapshot, surface);
    }

    if (sc->tex && sc->capture_type == ScreenCaptureWindowStream &&
        (sc->frame_pacing == ScreenCaptureLegacyZeroCopy || sc->snapshot.sequence != previous_copy)) {
        sc->rendered_window_geometry = geometry;
        update_window_output_size(sc);
    }
    obs_leave_graphics();
}

API_AVAILABLE(macos(12.5)) static void sck_video_capture_render(void *data, gs_effect_t *effect __unused)
{
    struct screen_capture *sc = data;

    if (!sc->tex)
        return;

    const bool previous = gs_framebuffer_srgb_enabled();
    gs_enable_framebuffer_srgb(true);

    if (sc->capture_type == ScreenCaptureWindowStream && sc->corner_effect &&
        (sc->corner.mode != WINDOW_CORNER_ORIGINAL || sc->window_top_crop > 0)) {
        draw_window_corners(sc);
    } else {
        gs_eparam_t *param = gs_effect_get_param_by_name(sc->effect, "image");
        gs_effect_set_texture(param, sc->tex);
        while (gs_effect_loop(sc->effect, "DrawD65P3"))
            gs_draw_sprite(sc->tex, 0, 0, 0);
    }

    gs_enable_framebuffer_srgb(previous);
}

static const char *sck_video_capture_getname(void *unused __unused)
{
    if (@available(macOS 13.0, *))
        return obs_module_text("SCK.Name");
    else
        return obs_module_text("SCK.Name.Beta");
}

API_AVAILABLE(macos(12.5)) static uint32_t sck_video_capture_getwidth(void *data)
{
    struct screen_capture *sc = data;

    if (sc->capture_type == ScreenCaptureWindowStream) {
        long width = os_atomic_load_long(&sc->window_width);
        if (width > 0)
            return (uint32_t) width;
    }
    return (uint32_t) sc->frame.size.width;
}

API_AVAILABLE(macos(12.5)) static uint32_t sck_video_capture_getheight(void *data)
{
    struct screen_capture *sc = data;

    if (sc->capture_type == ScreenCaptureWindowStream)
        return (uint32_t) os_atomic_load_long(&sc->window_output_height);
    return (uint32_t) sc->frame.size.height;
}

static void sck_video_capture_defaults(obs_data_t *settings)
{
    obs_data_set_default_string(settings, "application", NULL);
    obs_data_set_default_string(settings, "display_uuid", NULL);
    obs_data_set_default_int(settings, "type", ScreenCaptureDisplayStream);
    obs_data_set_default_int(settings, "window", kCGNullWindowID);
    obs_data_set_default_bool(settings, "show_cursor", true);
    obs_data_set_default_bool(settings, "hide_obs", false);
    obs_data_set_default_bool(settings, "show_empty_names", false);
    obs_data_set_default_bool(settings, "show_hidden_windows", true);
    obs_data_set_default_bool(settings, "capture_audio", false);
    obs_data_set_default_bool(settings, "window_audio_app_only", true);
    window_corner_defaults(settings);
    obs_data_set_default_int(settings, "frame_pacing_mode", ScreenCaptureHighRefresh);
    obs_data_set_default_int(settings, "window_resolution_mode", WindowResolutionRetina);
}

API_AVAILABLE(macos(12.5)) static void sck_video_capture_update(void *data, obs_data_t *settings)
{
    struct screen_capture *sc = data;

    CGWindowID window_id = (CGWindowID) obs_data_get_int(settings, "window");

    ScreenCaptureStreamType capture_type = (ScreenCaptureStreamType) obs_data_get_int(settings, "type");

    CGDirectDisplayID display = get_display_migrate_settings(settings);

    NSString *application_id = [[NSString alloc] initWithUTF8String:obs_data_get_string(settings, "application")];
    bool show_cursor = obs_data_get_bool(settings, "show_cursor");
    bool hide_obs = obs_data_get_bool(settings, "hide_obs");
    bool show_empty_names = obs_data_get_bool(settings, "show_empty_names");
    bool show_hidden_windows = obs_data_get_bool(settings, "show_hidden_windows");

    bool capture_audio = false;
    if (@available(macOS 13.0, *))
        capture_audio = obs_data_get_bool(settings, "capture_audio");
    bool window_audio_app_only = obs_data_get_bool(settings, "window_audio_app_only");
    struct window_corner_settings corner = window_corner_read(settings);
    ScreenCaptureFramePacing frame_pacing = screen_frame_pacing(settings);
    WindowResolutionMode resolution_mode = window_resolution_mode(settings);

    obs_enter_graphics();
    sc->corner = corner;
    if (!os_atomic_load_bool(&sc->capture_failed) && capture_type == sc->capture_type && sc->display == display &&
        sc->window == window_id && [application_id isEqualToString:sc->application_id] &&
        sc->hide_cursor == !show_cursor && sc->hide_obs == hide_obs && sc->capture_audio == capture_audio &&
        sc->window_audio_app_only == window_audio_app_only && sc->frame_pacing == frame_pacing &&
        (capture_type != ScreenCaptureWindowStream || sc->resolution_mode == resolution_mode) &&
        sc->show_empty_names == show_empty_names &&
        sc->show_hidden_windows == show_hidden_windows) {
        if (sc->tex && sc->capture_type == ScreenCaptureWindowStream)
            update_window_output_size(sc);
        obs_leave_graphics();
        [application_id release];
        return;
    }

    destroy_screen_stream(sc);
    bool changed_texture_target = (sc->frame_pacing == ScreenCaptureLegacyZeroCopy) !=
                                  (frame_pacing == ScreenCaptureLegacyZeroCopy);
    sc->frame_pacing = frame_pacing;
    sc->resolution_mode = resolution_mode;
    if (changed_texture_target && gs_get_device_type() == GS_DEVICE_OPENGL)
        configure_window_effects(sc);
    sc->capture_type = capture_type;
    sc->display = display;
    if (sc->window != window_id || window_id == kCGNullWindowID) {
        obs_data_set_string(settings, "window_bundle_id", "");
        obs_data_set_string(settings, "window_owner_name", "");
        obs_data_set_string(settings, "window_title", "");
        obs_data_erase(settings, "window_width_pt");
        obs_data_erase(settings, "window_height_pt");
        sc->window_points = CGSizeZero;
    }
    sc->window = window_id;
    read_window_identity(sc, settings);
    sc->capture_audio = capture_audio;
    sc->window_audio_app_only = window_audio_app_only;
    obs_source_set_audio_active(sc->source, capture_audio);
    [sc->application_id release];
    sc->application_id = application_id;
    sc->hide_cursor = !show_cursor;
    sc->hide_obs = hide_obs;
    sc->show_empty_names = show_empty_names;
    sc->show_hidden_windows = show_hidden_windows;
    screen_capture_build_content_list(sc, capture_type == ScreenCaptureDisplayStream);
    if (obs_source_showing(sc->source)) {
        if (!init_screen_stream(sc))
            os_atomic_set_bool(&sc->capture_failed, true);
    }

    obs_leave_graphics();
}

API_AVAILABLE(macos(12.5)) static void sck_video_capture_show(void *data)
{
    struct screen_capture *sc = data;
    if (!sc)
        return;

    obs_enter_graphics();
    if (!sc->disp) {
        screen_capture_build_content_list(sc, sc->capture_type == ScreenCaptureDisplayStream);
        if (!init_screen_stream(sc))
            os_atomic_set_bool(&sc->capture_failed, true);
    }
    obs_leave_graphics();
}

API_AVAILABLE(macos(12.5)) static void sck_video_capture_hide(void *data)
{
    struct screen_capture *sc = data;
    if (!sc)
        return;

    obs_enter_graphics();
    if (sc->disp || sc->audio_disp || sc->keepalive_pid > 0)
        destroy_screen_stream(sc);
    obs_leave_graphics();
}

#pragma mark - obs_properties

static bool audio_option_changed(obs_properties_t *props, obs_property_t *property __unused, obs_data_t *settings)
{
    obs_property_t *app_only = obs_properties_get(props, "window_audio_app_only");
    if (!app_only)
        return false;
    obs_property_set_visible(app_only, obs_data_get_bool(settings, "capture_audio") &&
                                      obs_data_get_int(settings, "type") == ScreenCaptureWindowStream);
    return true;
}

API_AVAILABLE(macos(12.5))
static bool content_settings_changed(void *data, obs_properties_t *props, obs_property_t *list __unused,
                                     obs_data_t *settings)
{
    struct screen_capture *sc = data;

    unsigned int capture_type_id = (unsigned int) obs_data_get_int(settings, "type");
    obs_property_t *display_list = obs_properties_get(props, "display_uuid");
    obs_property_t *window_list = obs_properties_get(props, "window");
    obs_property_t *app_list = obs_properties_get(props, "application");
    obs_property_t *empty = obs_properties_get(props, "show_empty_names");
    obs_property_t *hidden = obs_properties_get(props, "show_hidden_windows");
    obs_property_t *hide_obs = obs_properties_get(props, "hide_obs");

    obs_property_t *capture_type_error = obs_properties_get(props, "capture_type_info");

    audio_option_changed(props, NULL, settings);
    obs_property_set_visible(obs_properties_get(props, "window_resolution_mode"),
                             capture_type_id == ScreenCaptureWindowStream);
    window_corner_set_visibility(props, capture_type_id == ScreenCaptureWindowStream,
                                 window_corner_read(settings));

    if (sc->capture_type != capture_type_id) {
        switch (capture_type_id) {
            case 0: {
                obs_property_set_visible(display_list, true);
                obs_property_set_visible(window_list, false);
                obs_property_set_visible(app_list, false);
                obs_property_set_visible(empty, false);
                obs_property_set_visible(hidden, false);
                obs_property_set_visible(hide_obs, true);

                if (capture_type_error) {
                    obs_property_set_visible(capture_type_error, true);
                }
                break;
            }
            case 1: {
                obs_property_set_visible(display_list, false);
                obs_property_set_visible(window_list, true);
                obs_property_set_visible(app_list, false);
                obs_property_set_visible(empty, true);
                obs_property_set_visible(hidden, true);
                obs_property_set_visible(hide_obs, false);

                if (capture_type_error) {
                    obs_property_set_visible(capture_type_error, false);
                }
                break;
            }
            case 2: {
                obs_property_set_visible(display_list, true);
                obs_property_set_visible(app_list, true);
                obs_property_set_visible(window_list, false);
                obs_property_set_visible(empty, false);
                obs_property_set_visible(hidden, true);
                obs_property_set_visible(hide_obs, false);

                if (capture_type_error) {
                    obs_property_set_visible(capture_type_error, true);
                }
                break;
            }
        }
    }

    sc->show_empty_names = obs_data_get_bool(settings, "show_empty_names");
    sc->show_hidden_windows = obs_data_get_bool(settings, "show_hidden_windows");
    screen_capture_build_content_list(sc, capture_type_id == ScreenCaptureDisplayStream);
    build_display_list(sc, props);
    build_window_list(sc, props);
    build_application_list(sc, props);

    return true;
}

API_AVAILABLE(macos(12.5))
static bool reactivate_capture(obs_properties_t *props __unused, obs_property_t *property, void *data)
{
    struct screen_capture *sc = data;
    if (!os_atomic_load_bool(&sc->capture_failed)) {
        MACCAP_LOG(LOG_WARNING, "Tried to reactivate capture that hadn't failed.");
        return false;
    }

    obs_enter_graphics();
    destroy_screen_stream(sc);
    screen_capture_build_content_list(sc, sc->capture_type == ScreenCaptureDisplayStream);
    if (!init_screen_stream(sc))
        os_atomic_set_bool(&sc->capture_failed, true);
    obs_leave_graphics();
    obs_property_set_enabled(property, os_atomic_load_bool(&sc->capture_failed));
    return true;
}

API_AVAILABLE(macos(12.5)) static obs_properties_t *sck_video_capture_properties(void *data)
{
    struct screen_capture *sc = data;

    obs_properties_t *props = obs_properties_create();

    obs_property_t *capture_type = obs_properties_add_list(props, "type", obs_module_text("SCK.Method"),
                                                           OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_INT);

    obs_property_list_add_int(capture_type, obs_module_text("DisplayCapture"), 0);
    obs_property_list_add_int(capture_type, obs_module_text("WindowCapture"), 1);
    obs_property_list_add_int(capture_type, obs_module_text("ApplicationCapture"), 2);

    obs_property_t *display_list = obs_properties_add_list(
        props, "display_uuid", obs_module_text("DisplayCapture.Display"), OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_STRING);

    obs_property_t *app_list = obs_properties_add_list(props, "application", obs_module_text("Application"),
                                                       OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_STRING);

    obs_property_t *window_list = obs_properties_add_list(props, "window", obs_module_text("WindowUtils.Window"),
                                                          OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_INT);

    obs_property_t *empty =
        obs_properties_add_bool(props, "show_empty_names", obs_module_text("WindowUtils.ShowEmptyNames"));

    obs_property_t *hidden =
        obs_properties_add_bool(props, "show_hidden_windows", obs_module_text("WindowUtils.ShowHidden"));

    obs_properties_add_bool(props, "show_cursor", obs_module_text("DisplayCapture.ShowCursor"));

    obs_property_t *hide_obs = obs_properties_add_bool(props, "hide_obs", obs_module_text("DisplayCapture.HideOBS"));
    obs_property_t *reactivate =
        obs_properties_add_button2(props, "reactivate_capture", obs_module_text("SCK.Restart"), reactivate_capture, sc);
    obs_property_set_enabled(reactivate, sc && os_atomic_load_bool(&sc->capture_failed));

    obs_property_t *pacing = obs_properties_add_list(props, "frame_pacing_mode", obs_module_text("FramePacing.Mode"),
                                                      OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_INT);
    obs_property_list_add_int(pacing, obs_module_text("FramePacing.HighRefresh"), ScreenCaptureHighRefresh);
    obs_property_list_add_int(pacing, obs_module_text("FramePacing.MatchOBS"), ScreenCaptureMatchOBS);
    obs_property_list_add_int(pacing, obs_module_text("FramePacing.Legacy"), ScreenCaptureLegacyZeroCopy);

    obs_property_t *resolution = obs_properties_add_list(props, "window_resolution_mode",
                                                          obs_module_text("WindowResolution.Quality"),
                                                          OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_INT);
    obs_property_list_add_int(resolution, obs_module_text("WindowResolution.Retina"), WindowResolutionRetina);
    obs_property_list_add_int(resolution, obs_module_text("WindowResolution.Simulator"), WindowResolutionSimulator3x);
    obs_property_list_add_int(resolution, obs_module_text("WindowResolution.Ultra"), WindowResolutionUltra4x);
    obs_property_list_add_int(resolution, obs_module_text("WindowResolution.Display"), WindowResolutionDisplayScale);
    obs_property_list_add_int(resolution, obs_module_text("WindowResolution.Nominal"), WindowResolutionNominal1x);
    obs_property_set_visible(resolution, sc && sc->capture_type == ScreenCaptureWindowStream);

    window_corner_add_properties(props, sc && sc->capture_type == ScreenCaptureWindowStream);
    if (sc)
        window_corner_set_visibility(props, sc->capture_type == ScreenCaptureWindowStream, sc->corner);

    if (sc) {
        obs_property_set_modified_callback2(capture_type, content_settings_changed, sc);

        obs_property_set_modified_callback2(hidden, content_settings_changed, sc);

        switch (sc->capture_type) {
            case 0: {
                obs_property_set_visible(display_list, true);
                obs_property_set_visible(window_list, false);
                obs_property_set_visible(app_list, false);
                obs_property_set_visible(empty, false);
                obs_property_set_visible(hidden, false);
                obs_property_set_visible(hide_obs, true);
                break;
            }
            case 1: {
                obs_property_set_visible(display_list, false);
                obs_property_set_visible(window_list, true);
                obs_property_set_visible(app_list, false);
                obs_property_set_visible(empty, true);
                obs_property_set_visible(hidden, true);
                obs_property_set_visible(hide_obs, false);
                break;
            }
            case 2: {
                obs_property_set_visible(display_list, true);
                obs_property_set_visible(app_list, true);
                obs_property_set_visible(window_list, false);
                obs_property_set_visible(empty, false);
                obs_property_set_visible(hidden, true);
                obs_property_set_visible(hide_obs, false);
                break;
            }
        }

        obs_property_set_modified_callback2(empty, content_settings_changed, sc);
    }

    if (@available(macOS 13.0, *)) {
        obs_property_t *audio = obs_properties_add_bool(props, "capture_audio", obs_module_text("SCK.CaptureAudio"));
        obs_property_t *app_only = obs_properties_add_bool(props, "window_audio_app_only",
                                                          obs_module_text("SCK.WindowAudioAppOnly"));
        obs_property_set_modified_callback(audio, audio_option_changed);
        obs_property_set_visible(app_only, sc && sc->capture_audio && sc->capture_type == ScreenCaptureWindowStream);
    } else {
        obs_property_t *audio_warning =
            obs_properties_add_text(props, "audio_info", obs_module_text("SCK.AudioUnavailable"), OBS_TEXT_INFO);
        obs_property_text_set_info_type(audio_warning, OBS_TEXT_INFO_WARNING);

        obs_property_t *capture_type_error = obs_properties_add_text(
            props, "capture_type_info", obs_module_text("SCK.CaptureTypeUnavailable"), OBS_TEXT_INFO);

        obs_property_text_set_info_type(capture_type_error, OBS_TEXT_INFO_ERROR);

        if (sc) {
            switch (sc->capture_type) {
                case ScreenCaptureDisplayStream: {
                    obs_property_set_visible(capture_type_error, true);
                    break;
                }
                case ScreenCaptureWindowStream: {
                    obs_property_set_visible(capture_type_error, false);
                    break;
                }
                case ScreenCaptureApplicationStream: {
                    obs_property_set_visible(capture_type_error, true);
                    break;
                }
            }
        } else {
            obs_property_set_visible(capture_type_error, false);
        }
    }

    return props;
}

enum gs_color_space sck_video_capture_get_color_space(void *data, size_t count,
                                                      const enum gs_color_space *preferred_spaces)
{
    UNUSED_PARAMETER(data);

    for (size_t i = 0; i < count; ++i) {
        if (preferred_spaces[i] == GS_CS_SRGB_16F)
            return GS_CS_SRGB_16F;
    }

    for (size_t i = 0; i < count; ++i) {
        if (preferred_spaces[i] == GS_CS_709_EXTENDED)
            return GS_CS_709_EXTENDED;
    }

    for (size_t i = 0; i < count; ++i) {
        if (preferred_spaces[i] == GS_CS_SRGB)
            return GS_CS_SRGB;
    }

    return GS_CS_SRGB_16F;
}

#pragma mark - obs_source_info

API_AVAILABLE(macos(12.5))
struct obs_source_info sck_video_capture_info = {
    .id = "screen_capture",
    .type = OBS_SOURCE_TYPE_INPUT,
    .get_name = sck_video_capture_getname,

    .create = sck_video_capture_create,
    .destroy = sck_video_capture_destroy,

    .output_flags = OBS_SOURCE_VIDEO | OBS_SOURCE_CUSTOM_DRAW | OBS_SOURCE_DO_NOT_DUPLICATE | OBS_SOURCE_SRGB |
                    OBS_SOURCE_AUDIO,
    .video_tick = sck_video_capture_tick,
    .video_render = sck_video_capture_render,
    .show = sck_video_capture_show,
    .hide = sck_video_capture_hide,

    .get_width = sck_video_capture_getwidth,
    .get_height = sck_video_capture_getheight,

    .get_defaults = sck_video_capture_defaults,
    .get_properties = sck_video_capture_properties,
    .update = sck_video_capture_update,
    .icon_type = OBS_ICON_TYPE_DESKTOP_CAPTURE,
    .video_get_color_space = sck_video_capture_get_color_space,
};
