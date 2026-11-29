#include "ApplicationAudioCaptureToolbar.hpp"
#include "ui_device-select-toolbar.h"
#include "moc_ApplicationAudioCaptureToolbar.cpp"

ApplicationAudioCaptureToolbar::ApplicationAudioCaptureToolbar(QWidget *parent, OBSSource source)
	: ComboSelectToolbar(parent, source)
{
}

void ApplicationAudioCaptureToolbar::Init()
{
	delete ui->activateButton;
	ui->activateButton = nullptr;

#ifdef __APPLE__
	obs_module_t *mod = obs_get_module("mac-capture");
	const char *locale_key = "Application";
	prop_name = "application";
#else
	obs_module_t *mod = obs_get_module("win-wasapi");
	const char *locale_key = "Window";
	prop_name = "window";
#endif
	if (!mod) {
		return;
	}

	const char *device_str = obs_module_get_locale_text(mod, locale_key);
	ui->deviceLabel->setText(device_str);

	ComboSelectToolbar::Init();
}

#ifdef __APPLE__
void ApplicationAudioCaptureToolbar::on_device_currentIndexChanged(int idx)
{
	OBSSource source = GetSource();
	if (!source || idx == -1)
		return;

	OBSDataAutoRelease current = obs_source_get_settings(source);
	QString application = ui->device->itemData(idx).toString();
	if (obs_data_get_int(current, "type") != 0 || application.isEmpty()) {
		ComboSelectToolbar::on_device_currentIndexChanged(idx);
		return;
	}

	SaveOldProperties(source);
	OBSDataAutoRelease settings = obs_data_create();
	obs_data_set_int(settings, "type", 1);
	obs_data_set_string(settings, "application", application.toUtf8().constData());
	obs_source_update(source, settings);
	SetUndoProperties(source);
}
#endif
