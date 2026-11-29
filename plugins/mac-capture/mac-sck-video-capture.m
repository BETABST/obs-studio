#include "mac-sck-common.h"
#include "window-utils.h"

#include <graphics/vec2.h>
#include <graphics/vec3.h>
#include <util/dstr.h>

#include <util/platform.h>

API_AVAILABLE(macos(12.5)) static void destroy_screen_stream(struct screen_capture *sc)
{
    bool main_audio = sc->capture_audio && !sc->audio_disp;
    screen_capture_stop_stream(sc, sc->audio_disp, false, true);
    screen_capture_stop_stream(sc, sc->disp, true, main_audio);
    os_atomic_set_long(&sc->window_width, 0);
    os_atomic_set_long(&sc->window_height, 0);
    @synchronized (sc->capture_delegate) {
        [sc->audio_disp release];
        sc->audio_disp = nil;
        [sc->disp release];
        sc->disp = nil;
    }

    if (sc->stream_properties) {
        [sc->stream_properties release];
        sc->stream_properties = NULL;
    }

    if (sc->frame_pacing == ScreenCaptureLegacyZeroCopy)
        gs_texture_destroy(sc->tex);
    mac_iosurface_copy_destroy(&sc->snapshot);
    sc->tex = NULL;

    mac_iosurface_release(sc->current);
    sc->current = NULL;
    mac_iosurface_release(sc->prev);
    sc->prev = NULL;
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

static int32_t screen_refresh_rate(CGDirectDisplayID target)
{
    int32_t rate = 120;
    for (NSScreen *screen in NSScreen.screens) {
        CGDirectDisplayID display = [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
        if (target && display != target)
            continue;
        NSInteger maximum = screen.maximumFramesPerSecond;
        if (maximum > rate && maximum <= INT32_MAX)
            rate = (int32_t) maximum;
    }
    return rate;
}

API_AVAILABLE(macos(12.5))
static void configure_frame_pacing(struct screen_capture *sc, CGDirectDisplayID target)
{
    bool legacy = sc->frame_pacing == ScreenCaptureLegacyZeroCopy;
    sc->stream_properties.queueDepth = legacy ? 8 : 3;
    struct obs_video_info video = {0};
    bool has_video = obs_get_video_info(&video) && video.fps_num && video.fps_den && video.fps_num <= INT32_MAX;
    CMTime interval = has_video ? CMTimeMake(video.fps_den, (int32_t) video.fps_num) : CMTimeMake(1, 60);
    if (sc->frame_pacing == ScreenCaptureHighRefresh) {
        CMTime display_interval = CMTimeMake(1, screen_refresh_rate(target));
        if (CMTimeCompare(display_interval, interval) < 0)
            interval = display_interval;
    } else if (legacy) {
        interval = CMTimeMultiplyByFloat64(interval, 0.9);
    }
    sc->stream_properties.minimumFrameInterval = interval;
    MACCAP_LOG(LOG_INFO, "Frame pacing mode %d, queue depth %ld, capture interval %.3f ms",
               (int) sc->frame_pacing, (long) sc->stream_properties.queueDepth, CMTimeGetSeconds(interval) * 1000.0);
}

static double display_backing_scale(CGDirectDisplayID display)
{
    for (NSScreen *screen in NSScreen.screens) {
        if ([screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == display)
            return screen.backingScaleFactor;
    }
    return NSScreen.mainScreen ? NSScreen.mainScreen.backingScaleFactor : 1.0;
}

API_AVAILABLE(macos(12.5))
static void configure_window_resolution(struct screen_capture *sc, SCContentFilter *filter, CGRect bounds,
                                        CGDirectDisplayID display)
{
    sc->window_points = bounds.size;
    sc->window_native_scale = display_backing_scale(display);
    sc->next_window_geometry_refresh = 0;
    if (@available(macOS 14.0, *)) {
        float scale = filter.pointPixelScale;
        if (isfinite(scale) && scale >= 1.0f)
            sc->window_native_scale = scale;
        sc->stream_properties.captureResolution = sc->resolution_mode == WindowResolutionNominal1x
            ? SCCaptureResolutionNominal : SCCaptureResolutionBest;
    }

    CGSize pixels = window_resolution_target(sc->resolution_mode, sc->window_points, sc->window_native_scale);
    sc->frame.size = pixels;
    sc->stream_properties.width = (size_t) pixels.width;
    sc->stream_properties.height = (size_t) pixels.height;
    MACCAP_LOG(LOG_INFO, "Window resolution mode %d: %.0fx%.0f pt at native %.2fx, requesting %.0fx%.0f px",
               (int) sc->resolution_mode, sc->window_points.width, sc->window_points.height, sc->window_native_scale,
               pixels.width, pixels.height);
}

API_AVAILABLE(macos(12.5)) static bool init_screen_stream(struct screen_capture *sc)
{
    SCContentFilter *content_filter;
    CGDirectDisplayID refresh_display = sc->capture_type == ScreenCaptureWindowStream ? 0 : sc->display;
    if (sc->capture_failed) {
        sc->capture_failed = false;
        obs_source_update_properties(sc->source);
    }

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
            [capture_data->stream_properties setWidth:CGDisplayModeGetPixelWidth(display_mode)];
            [capture_data->stream_properties setHeight:CGDisplayModeGetPixelHeight(display_mode)];
            CGDisplayModeRelease(display_mode);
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
            SCWindow *target_window = nil;
            if (sc->window != kCGNullWindowID) {
                for (SCWindow *window in sc->shareable_content.windows) {
                    if (window.windowID == sc->window) {
                        target_window = window;
                        break;
                    }
                }
            }
            if (target_window == nil) {
                MACCAP_ERR("init_screen_stream: Invalid target window ID:  %u\n", sc->window);
                os_sem_post(sc->shareable_content_available);
                sc->disp = NULL;
                return true;
            } else {
                content_filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:target_window];

                CGRect bounds = target_window.frame;
                CGPoint center = CGPointMake(CGRectGetMidX(bounds), CGRectGetMidY(bounds));
                uint32_t matching_displays = 0;
                if (CGGetDisplaysWithPoint(center, 1, &refresh_display, &matching_displays) != kCGErrorSuccess ||
                    !matching_displays)
                    refresh_display = 0;

                configure_window_resolution(sc, content_filter, bounds, refresh_display);

                if (@available(macOS 14.2, *)) {
                    [sc->stream_properties setIncludeChildWindows:YES];
                }
            }
        } break;
        case ScreenCaptureApplicationStream: {
            SCDisplay *target_display = get_target_display();
            if (target_display == nil) {
                MACCAP_ERR("init_screen_stream: Invalid target display ID:  %u\n", sc->display);
                os_sem_post(sc->shareable_content_available);
                sc->disp = NULL;
                return true;
            }
            SCRunningApplication *target_application = nil;
            for (SCRunningApplication *application in sc->shareable_content.applications) {
                if ([application.bundleIdentifier isEqualToString:sc->application_id]) {
                    target_application = application;
                    break;
                }
            }
            NSArray *target_application_array = [[NSArray alloc] initWithObjects:target_application, nil];
            NSArray *empty_array = [[NSArray alloc] init];
            content_filter = [[SCContentFilter alloc] initWithDisplay:target_display
                                                includingApplications:target_application_array
                                                     exceptingWindows:empty_array];
            if (@available(macOS 14.2, *)) {
                content_filter.includeMenuBar = YES;
            }

            [target_application_array release];
            [empty_array release];

            set_display_mode(sc, target_display);
        } break;
    }
    os_sem_post(sc->shareable_content_available);

    CGColorRef background = CGColorGetConstantColor(kCGColorClear);
    [sc->stream_properties setShowsCursor:!sc->hide_cursor];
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
    if (!screen_capture_start_stream(sc, sc->disp, true, main_audio))
        return false;

    if (@available(macOS 13.0, *)) {
        if (window_desktop_audio && !start_window_desktop_audio(sc))
            MACCAP_LOG(LOG_WARNING, "Window video started, but desktop audio could not be started");
    }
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
    bool rectangle = sc->frame_pacing == ScreenCaptureLegacyZeroCopy && gs_get_device_type() == GS_DEVICE_OPENGL;
    sc->effect = obs_get_base_effect(rectangle ? OBS_EFFECT_DEFAULT_RECT : OBS_EFFECT_DEFAULT);
    gs_effect_destroy(sc->corner_effect);
    sc->corner_effect = load_window_corner_effect(rectangle);
}

static void draw_window_corners(struct screen_capture *sc)
{
    gs_effect_t *effect = sc->corner_effect;
    uint32_t width = gs_texture_get_width(sc->tex);
    uint32_t height = gs_texture_get_height(sc->tex);
    if (!width || !height)
        return;

    uint32_t output_height = window_corner_output_height(&sc->corner, height);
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
    sc->capture_type = (unsigned int) obs_data_get_int(settings, "type");
    sc->audio_only = false;
    sc->corner = window_corner_read(settings);
    sc->frame_pacing = screen_frame_pacing(settings);
    sc->resolution_mode = window_resolution_mode(settings);
    if (@available(macOS 13.0, *))
        sc->capture_audio = obs_data_get_bool(settings, "capture_audio");
    sc->window_audio_app_only = obs_data_get_bool(settings, "window_audio_app_only");
    obs_source_set_audio_active(source, sc->capture_audio);
    sc->capture_queue = dispatch_queue_create("org.obsproject.sck.video", DISPATCH_QUEUE_SERIAL);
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

    if (!init_screen_stream(sc))
        goto fail;

    return sc;

fail:
    sck_video_capture_destroy(sc);
    return NULL;
}

API_AVAILABLE(macos(12.5)) static void sck_video_capture_tick(void *data, float seconds __unused)
{
    struct screen_capture *sc = data;

    if (pthread_mutex_lock(&sc->mutex))
        return;
    IOSurfaceRef surface = sc->current;
    sc->current = NULL;
    pthread_mutex_unlock(&sc->mutex);
    if (!surface)
        return;

    if (!obs_source_showing(sc->source)) {
        mac_iosurface_release(surface);
        return;
    }

    obs_enter_graphics();
    if (sc->frame_pacing == ScreenCaptureLegacyZeroCopy) {
        if (sc->tex && !gs_texture_rebind_iosurface(sc->tex, surface)) {
            gs_texture_destroy(sc->tex);
            sc->tex = NULL;
        }
        if (!sc->tex)
            sc->tex = gs_texture_create_from_iosurface(surface);
        mac_iosurface_release(sc->prev);
        sc->prev = sc->tex ? surface : NULL;
        if (!sc->prev)
            mac_iosurface_release(surface);
    } else {
        sc->tex = mac_iosurface_copy_take(&sc->snapshot, surface);
    }

    if (sc->tex && sc->capture_type == ScreenCaptureWindowStream) {
        os_atomic_set_long(&sc->window_width, (long) gs_texture_get_width(sc->tex));
        os_atomic_set_long(&sc->window_height, (long) gs_texture_get_height(sc->tex));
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
        sc->corner.mode != WINDOW_CORNER_ORIGINAL) {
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

    uint32_t height = (uint32_t) sc->frame.size.height;
    if (sc->capture_type == ScreenCaptureWindowStream) {
        long texture_height = os_atomic_load_long(&sc->window_height);
        if (texture_height > 0)
            height = (uint32_t) texture_height;
        if (sc->corner_effect)
            return window_corner_output_height(&sc->corner, height);
    }
    return height;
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
    obs_data_set_default_bool(settings, "show_hidden_windows", false);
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
    sc->corner = window_corner_read(settings);
    ScreenCaptureFramePacing frame_pacing = screen_frame_pacing(settings);
    WindowResolutionMode resolution_mode = window_resolution_mode(settings);

    if (!sc->capture_failed && capture_type == sc->capture_type && sc->display == display &&
        sc->window == window_id && [application_id isEqualToString:sc->application_id] &&
        sc->hide_cursor == !show_cursor && sc->hide_obs == hide_obs && sc->capture_audio == capture_audio &&
        sc->window_audio_app_only == window_audio_app_only && sc->frame_pacing == frame_pacing &&
        (capture_type != ScreenCaptureWindowStream || sc->resolution_mode == resolution_mode) &&
        sc->show_empty_names == show_empty_names &&
        sc->show_hidden_windows == show_hidden_windows) {
        [application_id release];
        return;
    }

    obs_enter_graphics();

    destroy_screen_stream(sc);
    bool changed_texture_target = (sc->frame_pacing == ScreenCaptureLegacyZeroCopy) !=
                                  (frame_pacing == ScreenCaptureLegacyZeroCopy);
    sc->frame_pacing = frame_pacing;
    sc->resolution_mode = resolution_mode;
    if (changed_texture_target && gs_get_device_type() == GS_DEVICE_OPENGL)
        configure_window_effects(sc);
    sc->capture_type = capture_type;
    sc->display = display;
    sc->window = window_id;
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
    if (!init_screen_stream(sc))
        sc->capture_failed = true;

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
                                 window_corner_read(settings).mode);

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
    if (!sc->capture_failed) {
        MACCAP_LOG(LOG_WARNING, "Tried to reactivate capture that hadn't failed.");
        return false;
    }

    obs_enter_graphics();
    destroy_screen_stream(sc);
    sc->capture_failed = !init_screen_stream(sc);
    obs_leave_graphics();
    obs_property_set_enabled(property, sc->capture_failed);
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
    obs_property_set_enabled(reactivate, sc && sc->capture_failed);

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
        window_corner_set_visibility(props, sc->capture_type == ScreenCaptureWindowStream, sc->corner.mode);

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

    .get_width = sck_video_capture_getwidth,
    .get_height = sck_video_capture_getheight,

    .get_defaults = sck_video_capture_defaults,
    .get_properties = sck_video_capture_properties,
    .update = sck_video_capture_update,
    .icon_type = OBS_ICON_TYPE_DESKTOP_CAPTURE,
    .video_get_color_space = sck_video_capture_get_color_space,
};
