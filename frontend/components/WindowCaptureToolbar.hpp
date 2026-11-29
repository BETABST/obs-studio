#pragma once

#include "ComboSelectToolbar.hpp"

class WindowCaptureToolbar : public ComboSelectToolbar {
	Q_OBJECT

#ifdef __APPLE__
	void RefreshScreenCaptureTarget();
	OBSSignal sourceUpdate;
	OBSSignal propertiesUpdate;
#endif

public:
	WindowCaptureToolbar(QWidget *parent, OBSSource source);
	void Init() override;
};
