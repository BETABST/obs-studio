#include "WindowCaptureToolbar.hpp"
#include "ui_device-select-toolbar.h"
#include "moc_WindowCaptureToolbar.cpp"

#ifdef _WIN32
#define get_os_module(win, mac, linux) obs_get_module(win)
#define get_os_text(mod, win, mac, linux) obs_module_get_locale_text(mod, win)
#elif __APPLE__
#define get_os_module(win, mac, linux) obs_get_module(mac)
#define get_os_text(mod, win, mac, linux) obs_module_get_locale_text(mod, mac)
#else
#define get_os_module(win, mac, linux) obs_get_module(linux)
#define get_os_text(mod, win, mac, linux) obs_module_get_locale_text(mod, linux)
#endif

WindowCaptureToolbar::WindowCaptureToolbar(QWidget *parent, OBSSource source) : ComboSelectToolbar(parent, source) {}

void WindowCaptureToolbar::Init()
{
	delete ui->activateButton;
	ui->activateButton = nullptr;

	obs_module_t *mod = get_os_module("win-capture", "mac-capture", "linux-capture");
	if (!mod) {
		return;
	}

#ifdef __APPLE__
	OBSSource source = GetSource();
	if (source && strcmp(obs_source_get_id(source), "screen_capture") == 0) {
		auto update = [](void *data, calldata_t *) {
			auto *toolbar = static_cast<WindowCaptureToolbar *>(data);
			QMetaObject::invokeMethod(toolbar, &WindowCaptureToolbar::RefreshScreenCaptureTarget,
						  Qt::QueuedConnection);
		};
		signal_handler_t *sourceSignals = obs_source_get_signal_handler(source);
		sourceUpdate = OBSSignal(sourceSignals, "update", update, this);
		propertiesUpdate = OBSSignal(sourceSignals, "update_properties", update, this);
		RefreshScreenCaptureTarget();
		return;
	}
#endif

	const char *device_str = get_os_text(mod, "WindowCapture.Window", "WindowUtils.Window", "Window");
	ui->deviceLabel->setText(device_str);

#if !defined(_WIN32) && !defined(__APPLE__) //linux
	prop_name = "capture_window";
#else
	prop_name = "window";
#endif

#ifdef __APPLE__
	is_int = true;
#endif

	ComboSelectToolbar::Init();
}


#ifdef __APPLE__
void WindowCaptureToolbar::RefreshScreenCaptureTarget()
{
	OBSSource source = GetSource();
	if (!source)
		return;

	OBSDataAutoRelease settings = obs_source_get_settings(source);
	switch (obs_data_get_int(settings, "type")) {
	case 1:
		prop_name = "window";
		is_int = true;
		break;
	case 2:
		prop_name = "application";
		is_int = false;
		break;
	default:
		prop_name = "display_uuid";
		is_int = false;
		break;
	}
	props = obs_source_properties(source);
	obs_property_t *property = obs_properties_get(props, prop_name);
	if (!property)
		return;
	ui->deviceLabel->setText(obs_property_description(property));
	bool blocked = ui->device->blockSignals(true);
	ui->device->clear();
	ui->device->blockSignals(blocked);
	ComboSelectToolbar::Init();
}
#endif
