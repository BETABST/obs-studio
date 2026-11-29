#include <CoreFoundation/CFString.h>
#include <CoreAudio/CoreAudio.h>

#include <util/apple/cfstring-utils.h>

#include "audio-device-enum.h"

#include "mac-ca-tap.h"

bool coreaudio_uid_is_loopback(const char *uid)
{
	return astrstri(uid, "soundflower") || astrstri(uid, "wavtap") ||
	       astrstri(uid, "soundsiphon") || astrstri(uid, "ishowu") ||
	       astrstri(uid, "blackhole") || astrstri(uid, "loopback") ||
	       astrstri(uid, "groundcontrol") || astrstri(uid, "vbcable");
}

bool coreaudio_device_has_streams(AudioDeviceID id, AudioObjectPropertyScope scope)
{
	AudioObjectPropertyAddress addr = {kAudioDevicePropertyStreams, scope, kAudioObjectPropertyElementMain};
	UInt32 size = 0;
	return AudioObjectGetPropertyDataSize(id, &addr, 0, NULL, &size) == noErr && size >= sizeof(AudioStreamID);
}

static inline bool enum_success(OSStatus stat, const char *msg)
{
	if (stat != noErr) {
		blog(LOG_WARNING, "[coreaudio_enum_devices] %s failed: %d", msg, (int)stat);
		return false;
	}

	return true;
}

typedef bool (*enum_device_proc_t)(void *param, CFStringRef cf_name, CFStringRef cf_uid, AudioDeviceID id);

static bool coreaudio_enum_device(enum_device_proc_t proc, void *param, AudioDeviceID id)
{
	UInt32 size = 0;
	CFStringRef cf_name = NULL;
	CFStringRef cf_uid = NULL;
	bool enum_next = true;
	OSStatus stat;

	AudioObjectPropertyAddress addr = {kAudioDevicePropertyDeviceUID, kAudioObjectPropertyScopeGlobal,
					   kAudioObjectPropertyElementMain};

	size = sizeof(CFStringRef);

	stat = AudioObjectGetPropertyData(id, &addr, 0, NULL, &size, &cf_uid);
	if (!enum_success(stat, "get audio device UID"))
		return true;

	addr.mSelector = kAudioDevicePropertyDeviceNameCFString;
	stat = AudioObjectGetPropertyData(id, &addr, 0, NULL, &size, &cf_name);
	if (!enum_success(stat, "get audio device name"))
		goto fail;

	enum_next = proc(param, cf_name, cf_uid, id);

fail:
	if (cf_name)
		CFRelease(cf_name);
	if (cf_uid)
		CFRelease(cf_uid);
	return enum_next;
}

static void enum_devices(enum_device_proc_t proc, void *param)
{
	AudioObjectPropertyAddress addr = {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal,
					   kAudioObjectPropertyElementMain};

	UInt32 size = 0;
	OSStatus stat;
	AudioDeviceID *ids;

	stat = AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, NULL, &size);
	if (!enum_success(stat, "get kAudioObjectSystemObject data size"))
		return;

	ids = bmalloc(size);

	stat = AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &size, ids);

	if (enum_success(stat, "get kAudioObjectSystemObject data"))
		for (UInt32 i = 0; i < size / sizeof(*ids); i++)
			if (!coreaudio_enum_device(proc, param, ids[i]))
				break;

	bfree(ids);
}

struct add_data {
	struct device_list *list;
	bool input;
};

static bool coreaudio_enum_add_device(void *param, CFStringRef cf_name, CFStringRef cf_uid, AudioDeviceID id)
{
	struct add_data *data = param;
	struct device_item item;

	memset(&item, 0, sizeof(item));

	if (!cfstr_copy_dstr(cf_name, kCFStringEncodingUTF8, &item.name))
		goto fail;
	if (!cfstr_copy_dstr(cf_uid, kCFStringEncodingUTF8, &item.value))
		goto fail;

	if (strncmp(item.value.array, OBS_AUDIO_TAP_DEVICE_UID_PREFIX,
		    sizeof(OBS_AUDIO_TAP_DEVICE_UID_PREFIX) - 1) == 0)
		goto fail;

	bool has_input = coreaudio_device_has_streams(id, kAudioDevicePropertyScopeInput);
	bool loopback = coreaudio_uid_is_loopback(item.value.array);
	bool has_output = !data->input && mac_ca_tap_supported() &&
			  coreaudio_device_has_streams(id, kAudioDevicePropertyScopeOutput);
	if (data->input ? (has_input && !loopback) : (has_output || (has_input && loopback)))
		device_list_add(data->list, &item);

fail:
	device_item_free(&item);

	return true;
}

void coreaudio_enum_devices(struct device_list *list, bool input)
{
	struct add_data data = {list, input};
	enum_devices(coreaudio_enum_add_device, &data);
}

bool coreaudio_get_device_id(CFStringRef uid, AudioDeviceID *id)
{
	AudioObjectPropertyAddress propertyAddress = {kAudioHardwarePropertyDeviceForUID,
						      kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};

	AudioValueTranslation translation = {&uid, sizeof(CFStringRef), id, sizeof(AudioDeviceID)};
	UInt32 size = sizeof(translation);

	OSStatus result =
		AudioObjectGetPropertyData(kAudioObjectSystemObject, &propertyAddress, 0, NULL, &size, &translation);
	return result == noErr && *id != kAudioObjectUnknown;
}
