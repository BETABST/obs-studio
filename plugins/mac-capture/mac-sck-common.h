#include <AvailabilityMacros.h>
#include <Cocoa/Cocoa.h>

#include <stdlib.h>
#include <obs-module.h>
#include <util/threading.h>

#include <IOSurface/IOSurface.h>
#include <ScreenCaptureKit/ScreenCaptureKit.h>
#include <CoreMedia/CMSampleBuffer.h>
#include <CoreVideo/CVPixelBuffer.h>

#include "mac-iosurface-copy.h"
#include "window-corner-fix.h"
#include "window-resolution.h"

#define MACCAP_LOG(level, msg, ...) blog(level, "[ mac-screencapture ]: " msg, ##__VA_ARGS__)
#define MACCAP_ERR(msg, ...)        MACCAP_LOG(LOG_ERROR, msg, ##__VA_ARGS__)

typedef enum {
    ScreenCaptureDisplayStream = 0,
    ScreenCaptureWindowStream = 1,
    ScreenCaptureApplicationStream = 2,
} ScreenCaptureStreamType;

typedef enum {
    ScreenCaptureHighRefresh = 0,
    ScreenCaptureMatchOBS = 1,
    ScreenCaptureLegacyZeroCopy = 2,
} ScreenCaptureFramePacing;

typedef enum {
    ScreenCaptureAudioDesktopStream = 0,
    ScreenCaptureAudioApplicationStream = 1,
    ScreenCaptureAudioExclusionStream = 2,
} ScreenCaptureAudioStreamType;

API_AVAILABLE(macos(12.5)) typedef SCDisplay *SCDisplayRef;

API_AVAILABLE(macos(12.5))
@interface ScreenCaptureDelegate : NSObject <SCStreamOutput, SCStreamDelegate>

@property struct screen_capture *sc;

@end

struct screen_capture_window_geometry {
    CGRect parent;
    CGRect capture;
    CGRect child_bounds;
    CGRect source_rect;
    CGDirectDisplayID display;
    double backing_scale;
    bool proxy;
};

struct API_AVAILABLE(macos(12.5)) screen_capture {
    obs_source_t *source;

    gs_effect_t *effect;
    gs_effect_t *corner_effect;
    struct window_corner_settings corner;
    volatile long window_width;
    volatile long window_output_height;
    uint32_t window_top_crop;
    gs_texture_t *tex;
    struct mac_iosurface_copy snapshot;
    ScreenCaptureFramePacing frame_pacing;
    WindowResolutionMode resolution_mode;
    CGSize window_points;
    struct screen_capture_window_geometry window_geometry;
    struct screen_capture_window_geometry pending_window_geometry;
    struct screen_capture_window_geometry current_window_geometry;
    struct screen_capture_window_geometry rendered_window_geometry;
    uint64_t stream_generation;
    bool window_update_pending;
    uint64_t window_update_time;
    double window_native_scale;

    NSRect frame;
    bool hide_cursor;
    bool hide_obs;
    bool show_hidden_windows;
    bool show_empty_names;
    bool audio_only;
    bool capture_audio;
    bool window_audio_app_only;

    SCStream *disp;
    SCStream *audio_disp;
    dispatch_queue_t capture_queue;
    SCStreamConfiguration *stream_properties;
    SCShareableContent *shareable_content;
    ScreenCaptureDelegate *capture_delegate;

    os_sem_t *shareable_content_available;
    IOSurfaceRef current, prev;
    volatile bool capture_failed;
    volatile bool reconnect_pending;
    uint64_t last_reconnect_attempt_ns;

    pthread_mutex_t mutex;

    ScreenCaptureStreamType capture_type;
    ScreenCaptureAudioStreamType audio_capture_type;
    CGDirectDisplayID display;
    CGWindowID window;
    NSString *application_id;
    pid_t target_application_pid;
    pid_t keepalive_pid;
    pid_t keepalive_target_pid;
    NSString *window_bundle_id;
    NSString *window_owner_name;
    NSString *window_title;
};

bool is_screen_capture_available(void);

OSType sck_get_preferred_pixel_format(void);

void screen_capture_start_target_keepalive(struct screen_capture *sc, pid_t target_pid);
void screen_capture_stop_target_keepalive(struct screen_capture *sc);

API_AVAILABLE(macos(12.5))
bool screen_capture_is_stage_manager_proxy_window(SCWindow *window, NSArray<SCWindow *> *all_windows);

static inline bool screen_capture_has_window_size(CGSize size)
{
    return isfinite(size.width) && isfinite(size.height) && size.width > 0 && size.height > 0;
}

bool screen_capture_read_window_geometry(CGWindowID window, pid_t pid, struct screen_capture_window_geometry *geometry);

API_AVAILABLE(macos(12.5))
bool screen_capture_start_stream(struct screen_capture *sc, SCStream *stream, bool video, bool audio);

API_AVAILABLE(macos(12.5))
void screen_capture_stop_stream(struct screen_capture *sc, SCStream *stream, bool video, bool audio);

API_AVAILABLE(macos(12.5)) void screen_capture_build_content_list(struct screen_capture *sc, bool display_capture);

API_AVAILABLE(macos(12.5))
SCWindow *screen_capture_match_window(NSArray<SCWindow *> *windows, CGWindowID window_id, NSString *bundle_id,
                                      NSString *owner_name, NSString *title);

API_AVAILABLE(macos(12.5)) bool build_display_list(struct screen_capture *sc, obs_properties_t *props);

API_AVAILABLE(macos(12.5)) bool build_window_list(struct screen_capture *sc, obs_properties_t *props);

API_AVAILABLE(macos(12.5)) bool build_application_list(struct screen_capture *sc, obs_properties_t *props);

static const char *screen_capture_getname(void *unused __unused);

API_AVAILABLE(macos(12.5)) void screen_stream_video_update(struct screen_capture *sc, CMSampleBufferRef sample_buffer);

API_AVAILABLE(macos(12.5)) void screen_stream_audio_update(struct screen_capture *sc, CMSampleBufferRef sample_buffer);
