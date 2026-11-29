#include "mac-sck-common.h"
#include <util/platform.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <signal.h>
#include <spawn.h>

extern char **environ;

void screen_capture_stop_target_keepalive(struct screen_capture *sc)
{
    if (!sc || sc->keepalive_pid <= 0)
        return;

    pid_t pid = sc->keepalive_pid;
    sc->keepalive_pid = 0;
    sc->keepalive_target_pid = 0;

    kill(pid, SIGTERM);
    int status = 0;
    if (waitpid(pid, &status, WNOHANG) == 0) {
        usleep(5000);
        if (waitpid(pid, &status, WNOHANG) == 0) {
            kill(pid, SIGKILL);
            waitpid(pid, &status, 0);
        }
    }
}

void screen_capture_start_target_keepalive(struct screen_capture *sc, pid_t target_pid)
{
    if (!sc)
        return;
    if (target_pid <= 1 || target_pid == getpid()) {
        screen_capture_stop_target_keepalive(sc);
        return;
    }
    if (sc->keepalive_pid > 0 && sc->keepalive_target_pid == target_pid) {
        if (kill(sc->keepalive_pid, 0) == 0)
            return;
    }
    screen_capture_stop_target_keepalive(sc);

    char pid_buf[32];
    snprintf(pid_buf, sizeof(pid_buf), "%d", (int) target_pid);
    char *argv[] = {"/usr/bin/caffeinate", "-i", "-m", "-w", pid_buf, NULL};

    pid_t child = 0;
    if (posix_spawn(&child, "/usr/bin/caffeinate", NULL, NULL, argv, environ) == 0 && child > 0) {
        sc->keepalive_pid = child;
        sc->keepalive_target_pid = target_pid;
        MACCAP_LOG(LOG_INFO, "Started Stage Manager background keepalive (caffeinate pid=%d) for target pid=%d",
                   (int) child, (int) target_pid);
    }
}

static bool is_window_manager_app(SCRunningApplication *app)
{
    if (!app)
        return false;
    NSString *bundle = app.bundleIdentifier ?: @"";
    NSString *name = app.applicationName ?: @"";
    return [bundle isEqualToString:@"com.apple.WindowManager"] || [name isEqualToString:@"WindowManager"];
}

bool screen_capture_is_stage_manager_proxy_window(SCWindow *window, NSArray<SCWindow *> *all_windows)
{
    if (!window)
        return true;
    SCRunningApplication *app = window.owningApplication;
    if (is_window_manager_app(app))
        return true;

    CGRect frame = window.frame;
    if (frame.size.width <= 0 || frame.size.height <= 0)
        return true;

    // Stage Manager left/right strip thumbnail proxy shells have small bounds (<= 260x260)
    // that exactly overlap a com.apple.WindowManager strip card window.
    if (frame.size.width <= 260.0 && frame.size.height <= 260.0 && all_windows) {
        for (SCWindow *other in all_windows) {
            if (other == window || !is_window_manager_app(other.owningApplication))
                continue;
            CGRect wm = other.frame;
            if (fabs(frame.origin.x - wm.origin.x) <= 4.0 &&
                fabs(frame.origin.y - wm.origin.y) <= 4.0 &&
                fabs(frame.size.width - wm.size.width) <= 4.0 &&
                fabs(frame.size.height - wm.size.height) <= 4.0) {
                return true;
            }
        }
    }
    return false;
}

bool is_screen_capture_available(void)
{
    if (@available(macOS 12.5, *)) {
        return true;
    } else {
        return false;
    }
}

OSType sck_get_preferred_pixel_format(void)
{
    struct obs_video_info ovi = {0};
    bool is_hdr = obs_get_video_info(&ovi) &&
                  (ovi.colorspace == VIDEO_CS_2100_PQ || ovi.colorspace == VIDEO_CS_2100_HLG);
    if (is_hdr) {
        int64_t isAarch64 = 0;
        size_t size = sizeof(isAarch64);
        sysctlbyname("hw.optional.arm64", &isAarch64, &size, NULL, 0);
        if (@available(macOS 15.0, *)) {
            if (isAarch64 == 1)
                return kCVPixelFormatType_64RGBAHalf;
        }
    }
    // For standard SDR (Rec.709 / sRGB), request native 32BGRA so WindowServer avoids per-frame
    // 32BGRA -> 64RGBAHalf float shader conversion and halves GPU memory bandwidth at 120Hz.
    return kCVPixelFormatType_32BGRA;
}

#pragma mark - ScreenCaptureDelegate

@implementation ScreenCaptureDelegate

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer ofType:(SCStreamOutputType)type
{
    @synchronized (self) {
        struct screen_capture *sc = self.sc;
        if (!sc || (stream != sc->disp && stream != sc->audio_disp))
            return;
        if (type == SCStreamOutputTypeScreen && !sc->audio_only && stream == sc->disp) {
            screen_stream_video_update(sc, sampleBuffer);
        } else if (@available(macOS 13.0, *)) {
            if (type == SCStreamOutputTypeAudio && (sc->audio_only || sc->capture_audio))
                screen_stream_audio_update(sc, sampleBuffer);
        }
    }
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error
{
    NSString *errorMessage;
    switch (error.code) {
        case SCStreamErrorUserStopped:
            errorMessage = @"User stopped stream.";
            break;
        case SCStreamErrorNoCaptureSource:
            errorMessage = @"Stream stopped as no capture source was not found.";
            break;
        default:
            errorMessage = [NSString stringWithFormat:@"Stream stopped with error %ld (\"%s\")", error.code,
                                                      error.localizedDescription.UTF8String];
            break;
    }

    MACCAP_LOG(LOG_WARNING, "%s", errorMessage.UTF8String);

    @synchronized (self) {
        struct screen_capture *sc = self.sc;
        if (!sc || (stream != sc->disp && stream != sc->audio_disp))
            return;
        os_atomic_set_bool(&sc->capture_failed, true);
        obs_source_update_properties(sc->source);
    }
}

@end

bool screen_capture_start_stream(struct screen_capture *sc, SCStream *stream, bool video, bool audio)
{
    if (!stream)
        return false;
    NSError *error = nil;
    // The compatibility engine attaches a video output; its delegate discards the frames.
    if ((video || audio) &&
        ![stream addStreamOutput:sc->capture_delegate type:SCStreamOutputTypeScreen
              sampleHandlerQueue:sc->capture_queue error:&error]) {
        MACCAP_ERR("Failed to attach screen output: %s", error.localizedDescription.UTF8String);
        return false;
    }
    if (@available(macOS 13.0, *)) {
        if (audio && ![stream addStreamOutput:sc->capture_delegate type:SCStreamOutputTypeAudio
                           sampleHandlerQueue:sc->capture_queue error:&error]) {
            MACCAP_ERR("Failed to attach audio output: %s", error.localizedDescription.UTF8String);
            return false;
        }
    }

    dispatch_semaphore_t ready = dispatch_semaphore_create(0);
    __block bool started = false;
    [stream startCaptureWithCompletionHandler:^(NSError *start_error) {
        started = start_error == nil;
        if (start_error)
            MACCAP_ERR("Failed to start stream: %s", start_error.localizedDescription.UTF8String);
        dispatch_semaphore_signal(ready);
    }];
    dispatch_semaphore_wait(ready, DISPATCH_TIME_FOREVER);
    dispatch_release(ready);
    return started;
}

void screen_capture_stop_stream(struct screen_capture *sc, SCStream *stream, bool video, bool audio)
{
    if (!stream)
        return;
    if (video || audio)
        [stream removeStreamOutput:sc->capture_delegate type:SCStreamOutputTypeScreen error:NULL];
    if (@available(macOS 13.0, *)) {
        if (audio)
            [stream removeStreamOutput:sc->capture_delegate type:SCStreamOutputTypeAudio error:NULL];
    }

    dispatch_semaphore_t stopped = dispatch_semaphore_create(0);
    [stream stopCaptureWithCompletionHandler:^(NSError *error) {
        if (error && error.code != SCStreamErrorAttemptToStopStreamState)
            MACCAP_LOG(LOG_WARNING, "Failed to stop stream: %s", error.localizedDescription.UTF8String);
        dispatch_semaphore_signal(stopped);
    }];
    dispatch_semaphore_wait(stopped, DISPATCH_TIME_FOREVER);
    dispatch_release(stopped);
    dispatch_sync(sc->capture_queue, ^{});
}

#pragma mark - obs_properties

void screen_capture_build_content_list(struct screen_capture *sc, bool display_capture)
{
    typedef void (^shareable_content_callback)(SCShareableContent *, NSError *);
    shareable_content_callback new_content_received = ^void(SCShareableContent *shareable_content, NSError *error) {
        if (error == nil && sc->shareable_content_available != NULL) {
            sc->shareable_content = [shareable_content retain];
        } else {
#ifdef DEBUG
            MACCAP_ERR("screen_capture_properties: Failed to get shareable content with error %s\n",
                       [[error localizedFailureReason] cStringUsingEncoding:NSUTF8StringEncoding]);
#endif
            MACCAP_LOG(LOG_WARNING, "Unable to get list of available applications or windows. "
                                    "Please check if OBS has necessary screen capture permissions.");
        }
        os_sem_post(sc->shareable_content_available);
    };

    os_sem_wait(sc->shareable_content_available);
    [sc->shareable_content release];
    sc->shareable_content = nil;
    // Always query with onScreenWindowsOnly:NO so windows moved to the macOS Stage Manager
    // strip (which WindowServer marks kCGWindowIsOnscreen=0) remain discoverable and capturable.
    (void) display_capture;
    [SCShareableContent getShareableContentExcludingDesktopWindows:YES onScreenWindowsOnly:NO
                                                 completionHandler:new_content_received];
}

static bool is_offscreen_placeholder_window(SCWindow *window)
{
    if (!window || window.isOnScreen)
        return false;
    CGRect frame = window.frame;
    if (window.windowLayer != 0 || frame.size.width < 160.0 || frame.size.height < 120.0)
        return true;
    NSString *title = window.title ?: @"";
    if (title.length == 0 && fabs(frame.origin.x) < 1.0 &&
        fabs(frame.size.width - 500.0) < 1.0 && fabs(frame.size.height - 500.0) < 1.0)
        return true;
    return false;
}

SCWindow *screen_capture_match_window(NSArray<SCWindow *> *windows, CGWindowID window_id, NSString *bundle_id,
                                      NSString *owner_name, NSString *title)
{
    SCWindow *exact = nil;
    SCWindow *partial = nil;
    SCWindow *main_window = nil;
    SCWindow *proxy_fallback = nil;
    CGFloat largest_area = 0;
    for (SCWindow *window in windows) {
        SCRunningApplication *app = window.owningApplication;
        bool same_app = bundle_id.length
            ? [app.bundleIdentifier isEqualToString:bundle_id]
            : owner_name.length && [app.applicationName isEqualToString:owner_name];
        bool is_proxy = screen_capture_is_stage_manager_proxy_window(window, windows);
        if (window_id != kCGNullWindowID && window.windowID == window_id &&
            (same_app || (!bundle_id.length && !owner_name.length))) {
            if (!is_proxy)
                return window;
            proxy_fallback = window;
            if (!bundle_id.length && !owner_name.length) {
                bundle_id = app.bundleIdentifier ?: @"";
                owner_name = app.applicationName ?: @"";
                same_app = true;
            }
        }
        if (!same_app || is_proxy || is_offscreen_placeholder_window(window))
            continue;

        NSString *candidate_title = window.title ?: @"";
        if (title.length && [candidate_title isEqualToString:title] && !exact)
            exact = window;
        else if (title.length && candidate_title.length && !partial &&
                 ([candidate_title containsString:title] || [title hasPrefix:candidate_title]))
            partial = window;

        CGFloat area = window.frame.size.width * window.frame.size.height;
        if (window.windowLayer == 0 && area >= 160 * 120 && area > largest_area) {
            main_window = window;
            largest_area = area;
        }
    }
    return exact ?: partial ?: main_window ?: proxy_fallback;
}

bool build_display_list(struct screen_capture *sc, obs_properties_t *props)
{
    os_sem_wait(sc->shareable_content_available);

    obs_property_t *display_list = obs_properties_get(props, "display_uuid");
    obs_property_list_clear(display_list);

    // Add null entry to the top of the content list, to avoid inadvertent capture of the first enumerated display
    // when opening the source's properties window
    obs_property_list_add_string(display_list, " ", "");

    for (SCDisplay *display in sc->shareable_content.displays) {
        NSScreen *display_screen = nil;
        for (NSScreen *screen in NSScreen.screens) {
            NSNumber *screen_num = screen.deviceDescription[@"NSScreenNumber"];
            CGDirectDisplayID screen_display_id = (CGDirectDisplayID) screen_num.intValue;
            if (screen_display_id == display.displayID) {
                display_screen = screen;
                break;
            }
        }
        if (!display_screen) {
            continue;
        }

        char dimension_buffer[4][12] = {};
        char name_buffer[256] = {};
        snprintf(dimension_buffer[0], sizeof(dimension_buffer[0]), "%u", (uint32_t) display_screen.frame.size.width);
        snprintf(dimension_buffer[1], sizeof(dimension_buffer[0]), "%u", (uint32_t) display_screen.frame.size.height);
        snprintf(dimension_buffer[2], sizeof(dimension_buffer[0]), "%d", (int32_t) display_screen.frame.origin.x);
        snprintf(dimension_buffer[3], sizeof(dimension_buffer[0]), "%d", (int32_t) display_screen.frame.origin.y);

        snprintf(name_buffer, sizeof(name_buffer), "%.200s: %.12sx%.12s @ %.12s,%.12s",
                 display_screen.localizedName.UTF8String, dimension_buffer[0], dimension_buffer[1], dimension_buffer[2],
                 dimension_buffer[3]);

        CFUUIDRef display_uuid = CGDisplayCreateUUIDFromDisplayID(display.displayID);
        if (!display_uuid)
            continue;
        CFStringRef uuid_string = CFUUIDCreateString(kCFAllocatorDefault, display_uuid);
        CFRelease(display_uuid);
        if (!uuid_string)
            continue;
        char uuid[37];
        if (CFStringGetCString(uuid_string, uuid, sizeof(uuid), kCFStringEncodingUTF8))
            obs_property_list_add_string(display_list, name_buffer, uuid);
        CFRelease(uuid_string);
    }

    os_sem_post(sc->shareable_content_available);
    return true;
}

bool build_window_list(struct screen_capture *sc, obs_properties_t *props)
{
    os_sem_wait(sc->shareable_content_available);

    obs_property_t *window_list = obs_properties_get(props, "window");
    obs_property_list_clear(window_list);

    // Add null entry to the top of the content list, to avoid inadvertent capture of the first enumerated window
    // when opening the source's properties window
    obs_property_list_add_int(window_list, " ", kCGNullWindowID);

    NSArray<SCWindow *> *allWindows = sc->shareable_content.windows;
    NSPredicate *filteredWindowPredicate =
        [NSPredicate predicateWithBlock:^BOOL(SCWindow *window, NSDictionary *bindings __unused) {
            if (window.windowID == sc->window && sc->window != kCGNullWindowID)
                return YES;
            if (screen_capture_is_stage_manager_proxy_window(window, allWindows))
                return NO;
            if (!sc->show_hidden_windows && is_offscreen_placeholder_window(window))
                return NO;
            if (!sc->show_hidden_windows && !window.isOnScreen &&
                (window.windowLayer != 0 || window.frame.size.width < 160.0 || window.frame.size.height < 120.0))
                return NO;

            NSString *app_name = window.owningApplication.applicationName;
            NSString *title = window.title;
            if (!sc->show_empty_names) {
                bool is_primary_app_window = (app_name.length > 0) && (window.windowLayer == 0) &&
                                             (window.frame.size.width >= 200.0) && (window.frame.size.height >= 160.0);
                return ((app_name.length > 0) && (title.length > 0)) || is_primary_app_window;
            } else {
                return YES;
            }
        }];
    NSArray<SCWindow *> *filteredWindows;
    filteredWindows = [allWindows filteredArrayUsingPredicate:filteredWindowPredicate];

    NSArray<SCWindow *> *sortedWindows;
    sortedWindows = [filteredWindows sortedArrayUsingComparator:^NSComparisonResult(SCWindow *window, SCWindow *other) {
        NSComparisonResult appNameCmp = [window.owningApplication.applicationName
            compare:other.owningApplication.applicationName
            options:NSCaseInsensitiveSearch];
        if (appNameCmp == NSOrderedAscending) {
            return NSOrderedAscending;
        } else if (appNameCmp == NSOrderedSame) {
            return [window.title compare:other.title options:NSCaseInsensitiveSearch];
        } else {
            return NSOrderedDescending;
        }
    }];

    for (SCWindow *window in sortedWindows) {
        NSString *app_name = window.owningApplication.applicationName;
        NSString *title = window.title;

        const char *list_text = [[NSString stringWithFormat:@"[%@] %@", app_name, title] UTF8String];
        obs_property_list_add_int(window_list, list_text, window.windowID);
    }

    os_sem_post(sc->shareable_content_available);
    return true;
}

bool build_application_list(struct screen_capture *sc, obs_properties_t *props)
{
    os_sem_wait(sc->shareable_content_available);

    obs_property_t *application_list = obs_properties_get(props, "application");
    obs_property_list_clear(application_list);

    // Add null entry to the top of the content list, to avoid inadvertent capture of the first enumerated application
    // when opening the source's properties window
    obs_property_list_add_string(application_list, " ", "");

    NSArray<SCRunningApplication *> *filteredApplications;
    filteredApplications = [sc->shareable_content.applications
        filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(SCRunningApplication *app,
                                                                          NSDictionary *bindings __unused) {
            return app.applicationName.length > 0;
        }]];

    NSArray<SCRunningApplication *> *sortedApplications;
    sortedApplications = [filteredApplications
        sortedArrayUsingComparator:^NSComparisonResult(SCRunningApplication *app, SCRunningApplication *other) {
            return [app.applicationName compare:other.applicationName options:NSCaseInsensitiveSearch];
        }];

    for (SCRunningApplication *application in sortedApplications) {
        const char *name = [application.applicationName UTF8String];
        const char *bundle_id = [application.bundleIdentifier UTF8String];
        obs_property_list_add_string(application_list, name, bundle_id);
    }

    os_sem_post(sc->shareable_content_available);
    return true;
}

#pragma mark - audio/video

static CGSize window_geometry_in_points(CGWindowID window)
{
    if (window == kCGNullWindowID)
        return CGSizeZero;

    CFArrayRef windows = CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, window);
    if (!windows)
        return CGSizeZero;

    CGRect bounds = CGRectZero;
    if (CFArrayGetCount(windows)) {
        CFDictionaryRef info = CFArrayGetValueAtIndex(windows, 0);
        CFDictionaryRef rect = CFDictionaryGetValue(info, kCGWindowBounds);
        if (rect)
            CGRectMakeWithDictionaryRepresentation(rect, &bounds);
    }
    CFRelease(windows);
    return bounds.size;
}

static bool read_video_sample_geometry(CMSampleBufferRef sample, CGSize *content_size, double *scale)
{
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, false);
    if (!attachments || !CFArrayGetCount(attachments))
        return true;
    CFDictionaryRef frame = CFArrayGetValueAtIndex(attachments, 0);

    CFNumberRef status = CFDictionaryGetValue(frame, SCStreamFrameInfoStatus);
    int64_t frame_status;
    if (status && CFGetTypeID(status) == CFNumberGetTypeID() &&
        CFNumberGetValue(status, kCFNumberSInt64Type, &frame_status) && frame_status != SCFrameStatusComplete)
        return false;

    CFDictionaryRef rect = CFDictionaryGetValue(frame, SCStreamFrameInfoContentRect);
    CGRect content = CGRectZero;
    if (rect && CFGetTypeID(rect) == CFDictionaryGetTypeID() &&
        CGRectMakeWithDictionaryRepresentation(rect, &content) &&
        isfinite(content.size.width) && isfinite(content.size.height) &&
        content.size.width > 0 && content.size.height > 0)
        *content_size = content.size;

    CFNumberRef factor = CFDictionaryGetValue(frame, SCStreamFrameInfoScaleFactor);
    double value;
    if (factor && CFGetTypeID(factor) == CFNumberGetTypeID() &&
        CFNumberGetValue(factor, kCFNumberDoubleType, &value) && isfinite(value) && value >= 1.0 && value <= 4.0)
        *scale = value;
    return true;
}

API_AVAILABLE(macos(12.5)) void screen_stream_video_update(struct screen_capture *sc, CMSampleBufferRef sample_buffer)
{
    CVImageBufferRef image_buffer = CMSampleBufferGetImageBuffer(sample_buffer);
    IOSurfaceRef frame_surface = image_buffer ? CVPixelBufferGetIOSurface(image_buffer) : NULL;
    if (!frame_surface)
        return;

    CGSize content_size = CGSizeZero;
    double sample_scale = 0;
    if (!read_video_sample_geometry(sample_buffer, &content_size, &sample_scale))
        return;

    const bool window = sc->capture_type == ScreenCaptureWindowStream;
    CGSize points = sc->window_points;
    CGSize dimensions;
    if (window) {
        // The serial callback owns the metadata cache. The renderer reads the published points under the frame mutex.
        bool content_changed = content_size.width > 0 &&
            (fabs(content_size.width - sc->last_sample_content_size.width) > 0.5 ||
             fabs(content_size.height - sc->last_sample_content_size.height) > 0.5);
        bool scale_changed = sample_scale > 0 && fabs(sample_scale - sc->last_sample_scale) > 0.001;
        if (points.width <= 0 || points.height <= 0 || content_changed || scale_changed) {
            CGSize updated = window_geometry_in_points(sc->window);
            if (updated.width > 0 && updated.height > 0) {
                if (!screen_capture_is_stage_manager_strip_size(updated) ||
                    screen_capture_is_stage_manager_strip_size(points)) {
                    points = updated;
                }
                if (content_size.width > 0)
                    sc->last_sample_content_size = content_size;
                if (sample_scale > 0)
                    sc->last_sample_scale = sample_scale;
            }
        }
        if (sample_scale > 0)
            sc->window_native_scale = sample_scale;
        dimensions = window_resolution_target(sc->resolution_mode, points, sc->window_native_scale);
    } else {
        dimensions = CGSizeMake((CGFloat) CVPixelBufferGetWidth(image_buffer),
                                (CGFloat) CVPixelBufferGetHeight(image_buffer));
    }

    CFRetain(frame_surface);
    IOSurfaceIncrementUseCount(frame_surface);
    if (pthread_mutex_lock(&sc->mutex)) {
        mac_iosurface_release(frame_surface);
        return;
    }
    bool resize = isfinite(dimensions.width) && isfinite(dimensions.height) && dimensions.width > 0 &&
                  dimensions.height > 0 && !CGSizeEqualToSize(sc->frame.size, dimensions);
    if (resize)
        sc->frame.size = dimensions;
    if (window)
        sc->window_points = points;
    IOSurfaceRef prev_current = sc->current;
    sc->current = frame_surface;
    pthread_mutex_unlock(&sc->mutex);
    mac_iosurface_release(prev_current);

    if (resize) {
        [sc->stream_properties setWidth:(size_t) dimensions.width];
        [sc->stream_properties setHeight:(size_t) dimensions.height];
        [sc->disp updateConfiguration:sc->stream_properties completionHandler:^(NSError *error) {
            if (error)
                MACCAP_ERR("Failed to update stream dimensions: %s", error.localizedDescription.UTF8String);
        }];
    }
}

void screen_stream_audio_update(struct screen_capture *sc, CMSampleBufferRef sample_buffer)
{
    CMFormatDescriptionRef format_description = CMSampleBufferGetFormatDescription(sample_buffer);
    const AudioStreamBasicDescription *audio_description =
        CMAudioFormatDescriptionGetStreamBasicDescription(format_description);

    if (!audio_description)
        return;
    if (audio_description->mChannelsPerFrame < 1 || audio_description->mChannelsPerFrame > MAX_AUDIO_CHANNELS) {
        MACCAP_ERR(
            "screen_stream_audio_update: Received sample buffer has an unsupported channel count (mChannelsPerFrame set to '%d')\n",
            audio_description->mChannelsPerFrame);
        return;
    }

    char *_Nullable bytes = NULL;
    CMBlockBufferRef data_buffer = CMSampleBufferGetDataBuffer(sample_buffer);
    if (!data_buffer)
        return;
    size_t data_buffer_length = 0;
    size_t contiguous_length = 0;
    if (CMBlockBufferGetDataPointer(data_buffer, 0, &contiguous_length, &data_buffer_length, &bytes) != noErr ||
        contiguous_length != data_buffer_length)
        return;

    CMTime presentation_time = CMSampleBufferGetOutputPresentationTimeStamp(sample_buffer);
    if (!CMTIME_IS_NUMERIC(presentation_time))
        return;

    CMItemCount frames = CMSampleBufferGetNumSamples(sample_buffer);
    uint32_t channels = audio_description->mChannelsPerFrame;
    bool planar = (audio_description->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    if (frames <= 0 || frames > UINT32_MAX || audio_description->mBitsPerChannel != 32 ||
        !(audio_description->mFormatFlags & kAudioFormatFlagIsFloat) ||
        (size_t) frames > data_buffer_length / sizeof(float) / channels)
        return;

    struct obs_source_audio audio_data = {};

    uint32_t planes = planar ? channels : 1;
    for (uint32_t channel = 0; channel < planes; ++channel)
        audio_data.data[channel] = (uint8_t *) bytes + sizeof(float) * (size_t) frames * channel;

    audio_data.frames = (uint32_t) frames;
    audio_data.speakers = (enum speaker_layout) channels;
    audio_data.samples_per_sec = (uint32_t) audio_description->mSampleRate;
    audio_data.timestamp = (uint64_t) (CMTimeGetSeconds(presentation_time) * NSEC_PER_SEC);
    audio_data.format = planar ? AUDIO_FORMAT_FLOAT_PLANAR : AUDIO_FORMAT_FLOAT;
    obs_source_output_audio(sc->source, &audio_data);
}
