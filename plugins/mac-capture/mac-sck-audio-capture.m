#include "mac-sck-common.h"
#include "mac-ca-tap.h"

#include <libproc.h>
#include <unistd.h>

typedef enum {
    AudioEngineTap = 0,
    AudioEngineScreenCaptureKit = 1,
} AudioEngine;

struct audio_capture {
    struct screen_capture screen;
    AudioEngine engine;
    NSArray<NSString *> *targets;
    NSSet<NSNumber *> *processes;
    dispatch_queue_t refresh_queue;
    dispatch_source_t refresh_timer;
    void *tap_input;
    AudioDeviceID last_default_output_device;
    Float64 last_output_sample_rate;
    bool mute;
};

static const char *sck_audio_capture_getname(void *unused __unused)
{
    return obs_module_text("SCK.Audio.Name");
}

static const char *macos_app_audio_capture_getname(void *unused __unused)
{
    return obs_module_text("ApplicationAudioCapture");
}

static AudioEngine get_audio_engine(obs_data_t *settings)
{
    return mac_ca_tap_supported() && obs_data_get_int(settings, "engine") == AudioEngineTap
        ? AudioEngineTap : AudioEngineScreenCaptureKit;
}

static NSArray<NSString *> *read_targets(obs_data_t *settings)
{
    NSString *primary = [NSString stringWithUTF8String:obs_data_get_string(settings, "application")];
    NSString *extra = [NSString stringWithUTF8String:obs_data_get_string(settings, "extra_applications")];
    NSMutableArray<NSString *> *targets = [NSMutableArray array];

    for (NSString *value in [@[primary ?: @""] arrayByAddingObjectsFromArray:[extra componentsSeparatedByString:@","] ?: @[]]) {
        NSString *target = [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (target.length && ![targets containsObject:target])
            [targets addObject:target];
    }
    return targets;
}

static bool matches_application(NSArray<NSString *> *targets, NSString *bundle, NSString *name)
{
    for (NSString *target in targets) {
        if (bundle.length && ([bundle caseInsensitiveCompare:target] == NSOrderedSame ||
                              [[bundle lowercaseString] hasPrefix:[target.lowercaseString stringByAppendingString:@"."]]))
            return true;
        if (name.length && [name caseInsensitiveCompare:target] == NSOrderedSame)
            return true;
    }
    return false;
}

static bool matches_process(NSArray<NSString *> *targets, NSString *bundle, pid_t pid)
{
    if (matches_application(targets, bundle, nil))
        return true;

    char path[PROC_PIDPATHINFO_MAXSIZE];
    NSString *process_path = proc_pidpath(pid, path, sizeof(path)) > 0 ? [NSString stringWithUTF8String:path] : nil;
    for (NSRunningApplication *app in NSWorkspace.sharedWorkspace.runningApplications) {
        if (!matches_application(targets, app.bundleIdentifier, app.localizedName))
            continue;
        NSString *app_path = app.bundleURL.path;
        if (app.processIdentifier == pid ||
            (app_path.length && [process_path hasPrefix:[app_path stringByAppendingString:@"/"]]))
            return true;
    }

    /* Some helpers have no bundle and are launched from outside the app directory. */
    for (unsigned depth = 0; depth < 16 && pid > 1; depth++) {
        struct proc_bsdinfo info = {0};
        if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info) ||
            info.pbi_ppid == (uint32_t) pid)
            break;
        pid = (pid_t) info.pbi_ppid;
        NSRunningApplication *parent = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        if (matches_application(targets, parent.bundleIdentifier, parent.localizedName))
            return true;
    }
    return false;
}

API_AVAILABLE(macos(14.2)) static void refresh_tap(struct audio_capture *capture)
{
    struct screen_capture *sc = &capture->screen;
    BOOL exclude = sc->audio_capture_type != ScreenCaptureAudioApplicationStream;
    NSMutableSet<NSNumber *> *processes = [NSMutableSet set];
    AudioObjectID own_id = mac_ca_tap_process_id(getpid());

    if (exclude && own_id != kAudioObjectUnknown)
        [processes addObject:@(own_id)];

    if (sc->audio_capture_type != ScreenCaptureAudioDesktopStream && capture->targets.count) {
        NSArray<NSNumber *> *objects = mac_ca_tap_processes();
        if (!objects)
            return;

        for (NSNumber *object in objects) {
            AudioObjectID audio_id = object.unsignedIntValue;
            pid_t pid = mac_ca_tap_pid(audio_id);
            if (pid > 0 && pid != getpid() && matches_process(capture->targets, mac_ca_tap_bundle_id(audio_id), pid))
                [processes addObject:object];
        }
    }

    AudioDeviceID output = kAudioObjectUnknown;
    Float64 sample_rate = 0;
    bool have_output = mac_ca_get_default_output_format(&output, &sample_rate);
    bool route_changed = have_output &&
        (output != capture->last_default_output_device || sample_rate != capture->last_output_sample_rate);
    if ([processes isEqualToSet:capture->processes] && !route_changed)
        return;

    if (route_changed) {
        if (capture->tap_input)
            MACCAP_LOG(LOG_INFO, "Rebuilding audio tap for default output %u at %.0f Hz", output, sample_rate);
        capture->last_default_output_device = output;
        capture->last_output_sample_rate = sample_rate;
    }

    coreaudio_tap_input_destroy(capture->tap_input);
    capture->tap_input = NULL;
    [capture->processes release];
    capture->processes = nil;

    // An empty include list must never become an all-process tap.
    if (!exclude && !processes.count) {
        capture->processes = [processes copy];
        return;
    }

    struct mac_ca_tap tap = {0};
    if (mac_ca_tap_create_application(&tap, processes.allObjects, exclude, capture->mute))
        capture->tap_input = coreaudio_tap_input_create(sc->source, &tap);
    if (capture->tap_input)
        capture->processes = [processes copy];
}

static void stop_audio_refresh(struct audio_capture *capture)
{
    if (capture->refresh_timer) {
        dispatch_source_cancel(capture->refresh_timer);
        dispatch_sync(capture->refresh_queue, ^{});
        dispatch_release(capture->refresh_timer);
        capture->refresh_timer = NULL;
    }
    coreaudio_tap_input_destroy(capture->tap_input);
    capture->tap_input = NULL;
    [capture->processes release];
    capture->processes = nil;
    capture->last_default_output_device = kAudioObjectUnknown;
    capture->last_output_sample_rate = 0;
}

API_AVAILABLE(macos(13.0)) static void destroy_audio_screen_stream(struct screen_capture *sc)
{
    screen_capture_stop_stream(sc, sc->disp, false, true);
    @synchronized (sc->capture_delegate) {
        [sc->disp release];
        sc->disp = nil;
    }
    [sc->stream_properties release];
    sc->stream_properties = nil;
}

API_AVAILABLE(macos(13.0)) static bool refresh_audio_screen_filter(struct audio_capture *capture)
{
    struct screen_capture *sc = &capture->screen;
    screen_capture_build_content_list(sc, true);
    os_sem_wait(sc->shareable_content_available);

    SCDisplay *display = sc->shareable_content.displays.firstObject;
    for (SCDisplay *candidate in sc->shareable_content.displays) {
        if (candidate.displayID == CGMainDisplayID()) {
            display = candidate;
            break;
        }
    }
    if (!display) {
        os_sem_post(sc->shareable_content_available);
        return false;
    }

    NSMutableArray<SCRunningApplication *> *apps = [NSMutableArray array];
    NSMutableSet<NSNumber *> *processes = [NSMutableSet set];
    if (sc->audio_capture_type != ScreenCaptureAudioDesktopStream) {
        for (SCRunningApplication *app in sc->shareable_content.applications) {
            if (matches_application(capture->targets, app.bundleIdentifier, app.applicationName)) {
                [apps addObject:app];
                [processes addObject:@(app.processID)];
            }
        }
    }

    SCContentFilter *filter = nil;
    if (sc->audio_capture_type == ScreenCaptureAudioApplicationStream) {
        if (apps.count)
            filter = [[SCContentFilter alloc] initWithDisplay:display includingApplications:apps exceptingWindows:@[]];
    } else {
        filter = [[SCContentFilter alloc] initWithDisplay:display excludingApplications:apps exceptingWindows:@[]];
    }
    os_sem_post(sc->shareable_content_available);
    if (!filter) {
        destroy_audio_screen_stream(sc);
        [capture->processes release];
        capture->processes = [processes copy];
        return true;
    }

    if (sc->disp && !os_atomic_load_bool(&sc->capture_failed)) {
        dispatch_semaphore_t finished = dispatch_semaphore_create(0);
        __block bool updated = false;
        [sc->disp updateContentFilter:filter completionHandler:^(NSError *error) {
            updated = error == nil;
            if (error)
                MACCAP_LOG(LOG_WARNING, "Failed to refresh audio application filter: %s",
                           error.localizedDescription.UTF8String);
            dispatch_semaphore_signal(finished);
        }];
        dispatch_semaphore_wait(finished, DISPATCH_TIME_FOREVER);
        dispatch_release(finished);
        [filter release];
        if (!updated)
            return false;
        [capture->processes release];
        capture->processes = [processes copy];
        MACCAP_LOG(LOG_INFO, "Updated ScreenCaptureKit audio filter (%lu target processes)",
                   (unsigned long) processes.count);
        return true;
    }

    destroy_audio_screen_stream(sc);
    sc->stream_properties = [[SCStreamConfiguration alloc] init];
    sc->stream_properties.capturesAudio = YES;
    sc->stream_properties.excludesCurrentProcessAudio = YES;
    sc->stream_properties.showsCursor = NO;
    sc->stream_properties.width = 2;
    sc->stream_properties.height = 2;
    sc->stream_properties.minimumFrameInterval = CMTimeMake(1, 1);

    struct obs_audio_info info;
    if (obs_get_audio_info(&info)) {
        sc->stream_properties.channelCount = get_audio_channels(info.speakers) > 1 ? 2 : 1;
        sc->stream_properties.sampleRate = info.samples_per_sec;
    }

    @synchronized (sc->capture_delegate) {
        sc->disp = [[SCStream alloc] initWithFilter:filter configuration:sc->stream_properties
                                          delegate:sc->capture_delegate];
    }
    [filter release];
    if (!screen_capture_start_stream(sc, sc->disp, false, true)) {
        destroy_audio_screen_stream(sc);
        return false;
    }
    [capture->processes release];
    capture->processes = [processes copy];
    return true;
}

API_AVAILABLE(macos(13.0)) static void poll_audio_screen_filter(struct audio_capture *capture)
{
    NSMutableSet<NSNumber *> *processes = [NSMutableSet set];
    for (NSRunningApplication *app in NSWorkspace.sharedWorkspace.runningApplications) {
        if (matches_application(capture->targets, app.bundleIdentifier, app.localizedName))
            [processes addObject:@(app.processIdentifier)];
    }
    struct screen_capture *sc = &capture->screen;
    if (os_atomic_load_bool(&sc->capture_failed) || ![processes isEqualToSet:capture->processes]) {
        bool refreshed = refresh_audio_screen_filter(capture);
        os_atomic_set_bool(&sc->capture_failed, !refreshed);
    }
}

API_AVAILABLE(macos(13.0)) static void start_audio_capture(struct audio_capture *capture)
{
    struct screen_capture *sc = &capture->screen;
    if (capture->engine == AudioEngineTap && !mac_ca_tap_host_has_usage_description()) {
        MACCAP_ERR("CoreAudio Tap needs NSAudioCaptureUsageDescription in the host bundle");
        os_atomic_set_bool(&sc->capture_failed, true);
        return;
    }

    if (capture->engine == AudioEngineScreenCaptureKit && sc->audio_capture_type == ScreenCaptureAudioDesktopStream) {
        os_atomic_set_bool(&sc->capture_failed, !refresh_audio_screen_filter(capture));
        return;
    }

    capture->refresh_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, capture->refresh_queue);
    dispatch_source_set_timer(capture->refresh_timer, DISPATCH_TIME_NOW, NSEC_PER_SEC, NSEC_PER_SEC / 5);
    dispatch_source_set_event_handler(capture->refresh_timer, ^{
        @autoreleasepool {
            if (capture->engine == AudioEngineTap) {
                if (@available(macOS 14.2, *))
                    refresh_tap(capture);
            } else {
                poll_audio_screen_filter(capture);
            }
        }
    });
    dispatch_resume(capture->refresh_timer);
}

static void sck_audio_capture_defaults(obs_data_t *settings)
{
    obs_data_set_default_string(settings, "application", "");
    obs_data_set_default_string(settings, "extra_applications", "");
    obs_data_set_default_int(settings, "type", ScreenCaptureAudioDesktopStream);
    obs_data_set_default_int(settings, "engine",
        mac_ca_tap_supported() && mac_ca_tap_host_has_usage_description() ? AudioEngineTap : AudioEngineScreenCaptureKit);
    obs_data_set_default_int(settings, "mute_behavior", 0);
}

static void macos_app_audio_capture_defaults(obs_data_t *settings)
{
    sck_audio_capture_defaults(settings);
    obs_data_set_default_int(settings, "type", ScreenCaptureAudioApplicationStream);
}

API_AVAILABLE(macos(13.0)) static void sck_audio_capture_update(void *data, obs_data_t *settings)
{
    struct audio_capture *capture = data;
    struct screen_capture *sc = &capture->screen;
    @autoreleasepool {
        AudioEngine engine = get_audio_engine(settings);
        ScreenCaptureAudioStreamType type = (ScreenCaptureAudioStreamType) obs_data_get_int(settings, "type");
        NSArray<NSString *> *targets = read_targets(settings);
        bool mute = obs_data_get_int(settings, "mute_behavior") == 1;
        if (!os_atomic_load_bool(&sc->capture_failed) && engine == capture->engine && type == sc->audio_capture_type &&
            mute == capture->mute && [targets isEqualToArray:capture->targets])
            return;

        stop_audio_refresh(capture);
        destroy_audio_screen_stream(sc);
        os_atomic_set_bool(&sc->capture_failed, false);
        capture->engine = engine;
        sc->audio_capture_type = type;
        capture->mute = mute;
        [capture->targets release];
        capture->targets = [targets copy];
        start_audio_capture(capture);
    }
}

API_AVAILABLE(macos(13.0)) static void *sck_audio_capture_create(obs_data_t *settings, obs_source_t *source)
{
    struct audio_capture *capture = bzalloc(sizeof(*capture));
    struct screen_capture *sc = &capture->screen;
    sc->source = source;
    sc->audio_only = true;
    os_sem_init(&sc->shareable_content_available, 1);
    sc->capture_queue = dispatch_queue_create("org.obsproject.sck.audio", DISPATCH_QUEUE_SERIAL);
    sc->capture_delegate = [[ScreenCaptureDelegate alloc] init];
    sc->capture_delegate.sc = sc;
    capture->refresh_queue = dispatch_queue_create("org.obsproject.coreaudio-tap", DISPATCH_QUEUE_SERIAL);
    sck_audio_capture_update(capture, settings);
    return capture;
}

API_AVAILABLE(macos(13.0)) static void sck_audio_capture_destroy(void *data)
{
    struct audio_capture *capture = data;
    struct screen_capture *sc = &capture->screen;
    stop_audio_refresh(capture);
    destroy_audio_screen_stream(sc);
    @synchronized (sc->capture_delegate) {
        sc->capture_delegate.sc = NULL;
    }
    os_sem_wait(sc->shareable_content_available);
    [sc->shareable_content release];
    os_sem_destroy(sc->shareable_content_available);
    [sc->capture_delegate release];
    [capture->targets release];
    dispatch_release(sc->capture_queue);
    dispatch_release(capture->refresh_queue);
    bfree(capture);
}

API_AVAILABLE(macos(13.0))
static void populate_application_list(struct screen_capture *sc, obs_properties_t *props, AudioEngine engine)
{
    obs_property_t *list = obs_properties_get(props, "application");
    if (sc && engine == AudioEngineScreenCaptureKit) {
        screen_capture_build_content_list(sc, true);
        build_application_list(sc, props);
    } else {
        obs_property_list_clear(list);
        obs_property_list_add_string(list, " ", "");
    }

    NSMutableDictionary<NSString *, NSString *> *names = [NSMutableDictionary dictionary];
    NSMutableSet<NSString *> *playing = [NSMutableSet set];
    for (size_t i = 1; i < obs_property_list_item_count(list); i++) {
        NSString *bundle = [NSString stringWithUTF8String:obs_property_list_item_string(list, i)];
        NSString *name = [NSString stringWithUTF8String:obs_property_list_item_name(list, i)];
        if (bundle.length && name.length)
            names[bundle] = name;
    }
    for (NSRunningApplication *app in NSWorkspace.sharedWorkspace.runningApplications) {
        if (app.bundleIdentifier.length && app.localizedName.length && app.processIdentifier != getpid())
            names[app.bundleIdentifier] = app.localizedName;
    }
    if (@available(macOS 14.2, *)) {
        for (NSNumber *object in mac_ca_tap_processes()) {
            AudioObjectID audio_id = object.unsignedIntValue;
            pid_t pid = mac_ca_tap_pid(audio_id);
            if (pid <= 0 || pid == getpid())
                continue;
            NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
            NSString *bundle = mac_ca_tap_bundle_id(audio_id) ?: app.bundleIdentifier;
            if (!bundle.length)
                continue;
            names[bundle] = names[bundle] ?: app.localizedName ?: bundle;
            if (mac_ca_tap_process_is_playing(audio_id))
                [playing addObject:bundle];
        }
    }

    NSArray<NSString *> *sorted = [names.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *left, NSString *right) {
        NSComparisonResult by_name = [names[left] localizedCaseInsensitiveCompare:names[right]];
        return by_name == NSOrderedSame ? [left compare:right] : by_name;
    }];
    obs_property_list_clear(list);
    obs_property_list_add_string(list, " ", "");
    for (NSString *bundle in sorted) {
        NSString *name = names[bundle];
        if ([playing containsObject:bundle])
            name = [name stringByAppendingFormat:@" (%s)", obs_module_text("SCK.Audio.Playing")];
        obs_property_list_add_string(list, name.UTF8String, bundle.UTF8String);
    }
}

API_AVAILABLE(macos(13.0))
static bool audio_settings_changed(void *data, obs_properties_t *props, obs_property_t *property __unused,
                                   obs_data_t *settings)
{
    struct audio_capture *capture = data;
    AudioEngine engine = get_audio_engine(settings);
    bool app_mode = obs_data_get_int(settings, "type") != ScreenCaptureAudioDesktopStream;
    obs_property_set_visible(obs_properties_get(props, "application"), app_mode);
    obs_property_set_visible(obs_properties_get(props, "extra_applications"), app_mode);
    obs_property_set_visible(obs_properties_get(props, "refresh_applications"), app_mode);
    obs_property_set_visible(obs_properties_get(props, "mute_behavior"), engine == AudioEngineTap);
    populate_application_list(capture && app_mode ? &capture->screen : NULL, props, engine);
    return true;
}

API_AVAILABLE(macos(13.0)) static void restart_audio_capture(struct audio_capture *capture)
{
    os_atomic_set_bool(&capture->screen.capture_failed, true);
    obs_data_t *settings = obs_source_get_settings(capture->screen.source);
    sck_audio_capture_update(capture, settings);
    obs_data_release(settings);
}

API_AVAILABLE(macos(13.0))
static bool refresh_applications(obs_properties_t *props, obs_property_t *property __unused, void *data)
{
    struct audio_capture *capture = data;
    populate_application_list(capture ? &capture->screen : NULL, props,
                              capture ? capture->engine : AudioEngineScreenCaptureKit);
    if (capture && capture->engine == AudioEngineScreenCaptureKit && capture->targets.count)
        restart_audio_capture(capture);
    return true;
}

API_AVAILABLE(macos(13.0))
static bool reactivate_capture(obs_properties_t *props __unused, obs_property_t *property, void *data)
{
    struct audio_capture *capture = data;
    if (!capture)
        return false;
    restart_audio_capture(capture);
    obs_property_set_enabled(property, os_atomic_load_bool(&capture->screen.capture_failed));
    return true;
}

API_AVAILABLE(macos(13.0)) static obs_properties_t *sck_audio_capture_properties(void *data)
{
    struct audio_capture *capture = data;
    obs_properties_t *props = obs_properties_create();
    obs_property_t *engine = obs_properties_add_list(props, "engine", obs_module_text("SCK.Audio.Engine"),
                                                     OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_INT);
    if (mac_ca_tap_supported())
        obs_property_list_add_int(engine, obs_module_text("SCK.Audio.Engine.Tap"), AudioEngineTap);
    obs_property_list_add_int(engine, obs_module_text("SCK.Audio.Engine.SCK"), AudioEngineScreenCaptureKit);
    obs_property_set_modified_callback2(engine, audio_settings_changed, data);

    obs_property_t *type = obs_properties_add_list(props, "type", obs_module_text("SCK.Method"),
                                                   OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_INT);
    obs_property_list_add_int(type, obs_module_text("DesktopAudioCapture"), ScreenCaptureAudioDesktopStream);
    obs_property_list_add_int(type, obs_module_text("ApplicationAudioCapture"), ScreenCaptureAudioApplicationStream);
    obs_property_list_add_int(type, obs_module_text("SCK.Audio.ExcludeApps"), ScreenCaptureAudioExclusionStream);
    obs_property_set_modified_callback2(type, audio_settings_changed, data);

    obs_properties_add_list(props, "application", obs_module_text("Application"),
                            OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_STRING);
    obs_properties_add_text(props, "extra_applications", obs_module_text("SCK.Audio.ExtraApps"), OBS_TEXT_DEFAULT);
    obs_properties_add_button2(props, "refresh_applications", obs_module_text("SCK.Audio.Refresh"), refresh_applications, data);

    obs_property_t *mute = obs_properties_add_list(props, "mute_behavior", obs_module_text("SCK.Audio.Mute"),
                                                   OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_INT);
    obs_property_list_add_int(mute, obs_module_text("SCK.Audio.Mute.Never"), 0);
    obs_property_list_add_int(mute, obs_module_text("SCK.Audio.Mute.WhileCapturing"), 1);

    obs_property_t *restart = obs_properties_add_button2(props, "reactivate_capture", obs_module_text("SCK.Restart"),
                                                        reactivate_capture, data);
    obs_property_set_enabled(restart, capture && os_atomic_load_bool(&capture->screen.capture_failed));

    if (capture) {
        obs_data_t *settings = obs_source_get_settings(capture->screen.source);
        audio_settings_changed(data, props, NULL, settings);
        obs_data_release(settings);
    } else {
        populate_application_list(NULL, props, AudioEngineScreenCaptureKit);
    }

    return props;
}

API_AVAILABLE(macos(13.0))
struct obs_source_info sck_audio_capture_info = {
    .id = "sck_audio_capture",
    .type = OBS_SOURCE_TYPE_INPUT,
    .get_name = sck_audio_capture_getname,
    .create = sck_audio_capture_create,
    .destroy = sck_audio_capture_destroy,
    .output_flags = OBS_SOURCE_DO_NOT_DUPLICATE | OBS_SOURCE_AUDIO,
    .get_defaults = sck_audio_capture_defaults,
    .get_properties = sck_audio_capture_properties,
    .update = sck_audio_capture_update,
    .icon_type = OBS_ICON_TYPE_AUDIO_OUTPUT,
};

API_AVAILABLE(macos(13.0))
struct obs_source_info macos_app_audio_capture_info = {
    .id = "macos_app_audio_capture",
    .type = OBS_SOURCE_TYPE_INPUT,
    .get_name = macos_app_audio_capture_getname,
    .create = sck_audio_capture_create,
    .destroy = sck_audio_capture_destroy,
    .output_flags = OBS_SOURCE_DO_NOT_DUPLICATE | OBS_SOURCE_AUDIO,
    .get_defaults = macos_app_audio_capture_defaults,
    .get_properties = sck_audio_capture_properties,
    .update = sck_audio_capture_update,
    .icon_type = OBS_ICON_TYPE_PROCESS_AUDIO_OUTPUT,
};
