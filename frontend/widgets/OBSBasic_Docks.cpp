/******************************************************************************
    Copyright (C) 2023 by Lain Bailey <lain@obsproject.com>
                          Zachary Lund <admin@computerquip.com>
                          Philippe Groarke <philippe.groarke@gmail.com>

    This program is free software: you can redistribute it and/or modify
    it under the terms of the GNU General Public License as published by
    the Free Software Foundation, either version 2 of the License, or
    (at your option) any later version.

    This program is distributed in the hope that it will be useful,
    but WITHOUT ANY WARRANTY; without even the implied warranty of
    MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
    GNU General Public License for more details.

    You should have received a copy of the GNU General Public License
    along with this program.  If not, see <http://www.gnu.org/licenses/>.
******************************************************************************/

#include "OBSBasic.hpp"

#include <qt-wrappers.hpp>
#include <utility/platform.hpp>

#include <QResizeEvent>
#include <QScreen>
#include <QTabWidget>
#include <QTimer>

void setupDockAction(QDockWidget *dock)
{
	QAction *action = dock->toggleViewAction();

	auto neverDisable = [action]() {
		QSignalBlocker block(action);
		action->setEnabled(true);
	};

	auto newToggleView = [dock](bool check) {
		QSignalBlocker block(dock);
		dock->setVisible(check);
	};

	// Replace the slot connected by default
	QObject::disconnect(action, &QAction::triggered, nullptr, 0);
	QObject::connect(action, &QAction::triggered, dock, newToggleView);

	// Make the action unable to be disabled
	QObject::connect(action, &QAction::enabledChanged, action, neverDisable);
}

void OBSBasic::on_resetDocks_triggered(bool force)
{
#ifdef BROWSER_AVAILABLE
	if ((extraDocks.size() || extraCustomDocks.size() || extraBrowserDocks.size()) && !force)
#else
	if ((extraDocks.size() || extraCustomDocks.size()) && !force)
#endif
	{
		QMessageBox::StandardButton button =
			OBSMessageBox::question(this, QTStr("ResetUIWarning.Title"), QTStr("ResetUIWarning.Text"));

		if (button == QMessageBox::No) {
			return;
		}
	}

#define RESET_DOCKLIST(dockList)                                                                               \
	for (int i = dockList.size() - 1; i >= 0; i--) {                                                       \
		dockList[i]->setVisible(true);                                                                 \
		dockList[i]->setFloating(true);                                                                \
		dockList[i]->move(frameGeometry().topLeft() + rect().center() - dockList[i]->rect().center()); \
		dockList[i]->setVisible(false);                                                                \
	}

	RESET_DOCKLIST(extraDocks)
	RESET_DOCKLIST(extraCustomDocks)
#ifdef BROWSER_AVAILABLE
	RESET_DOCKLIST(extraBrowserDocks)
#endif
#undef RESET_DOCKLIST

	restoreState(startingDockLayout);
	ui->sideDocks->setChecked(true);

	int cx = width();
	int bottomDocksHeight = height();

	bottomDocksHeight = bottomDocksHeight * 225 / 1000;

	ui->scenesDock->setVisible(true);
	ui->sourcesDock->setVisible(true);
	ui->mixerDock->setVisible(true);
	ui->transitionsDock->setVisible(true);
	controlsDock->setVisible(true);
	statsDock->setVisible(false);
	statsDock->setFloating(true);

	QList<QDockWidget *> bottomDocks{ui->mixerDock, ui->transitionsDock, controlsDock};

	resizeDocks(bottomDocks, {bottomDocksHeight, bottomDocksHeight, bottomDocksHeight}, Qt::Vertical);
	resizeDocks(bottomDocks, {cx * 45 / 100, cx * 14 / 100, cx * 16 / 100}, Qt::Horizontal);

	int sideDockWidth = std::min(width() * 30 / 100, 280);
	resizeDocks({ui->scenesDock, ui->sourcesDock}, {sideDockWidth, sideDockWidth}, Qt::Horizontal);

	activateWindow();

#if defined(__ANDROID__) || defined(OBS_IOS)
	if (mobileLayoutReady && !MobileUsesDesktopLayout())
		BuildMobileDockLayout(mobilePortrait);
#endif
}

void OBSBasic::on_lockDocks_toggled(bool lock)
{
	QDockWidget::DockWidgetFeatures features =
		lock ? QDockWidget::NoDockWidgetFeatures
		     : (QDockWidget::DockWidgetClosable | QDockWidget::DockWidgetMovable |
			QDockWidget::DockWidgetFloatable);

	QDockWidget::DockWidgetFeatures mainFeatures = features;
	mainFeatures &= ~QDockWidget::QDockWidget::DockWidgetClosable;

	ui->scenesDock->setFeatures(mainFeatures);
	ui->sourcesDock->setFeatures(mainFeatures);
	ui->mixerDock->setFeatures(mainFeatures);
	ui->transitionsDock->setFeatures(mainFeatures);
	controlsDock->setFeatures(mainFeatures);
	statsDock->setFeatures(features);

	for (int i = extraDocks.size() - 1; i >= 0; i--) {
		extraDocks[i]->setFeatures(features);
	}

	for (int i = extraCustomDocks.size() - 1; i >= 0; i--) {
		extraCustomDocks[i]->setFeatures(features);
	}

#ifdef BROWSER_AVAILABLE
	for (int i = extraBrowserDocks.size() - 1; i >= 0; i--) {
		extraBrowserDocks[i]->setFeatures(features);
	}
#endif
}

void OBSBasic::on_sideDocks_toggled(bool side)
{
	config_set_bool(App()->GetUserConfig(), "BasicWindow", "SideDocks", side);

	setDockCornersVertical(side);
}

void OBSBasic::AddDockWidget(QDockWidget *dock, Qt::DockWidgetArea area, bool extraBrowser)
{
	if (dock->objectName().isEmpty()) {
		return;
	}

	bool lock = ui->lockDocks->isChecked();
	QDockWidget::DockWidgetFeatures features =
		lock ? QDockWidget::NoDockWidgetFeatures
		     : (QDockWidget::DockWidgetClosable | QDockWidget::DockWidgetMovable |
			QDockWidget::DockWidgetFloatable);

	setupDockAction(dock);
	dock->setFeatures(features);
	addDockWidget(area, dock);

#ifdef BROWSER_AVAILABLE
	if (extraBrowser && extraBrowserMenuDocksSeparator.isNull()) {
		extraBrowserMenuDocksSeparator = ui->menuDocks->addSeparator();
	}

	if (!extraBrowser && !extraBrowserMenuDocksSeparator.isNull()) {
		ui->menuDocks->insertAction(extraBrowserMenuDocksSeparator, dock->toggleViewAction());
	} else {
		ui->menuDocks->addAction(dock->toggleViewAction());
	}

	if (extraBrowser) {
		return;
	}
#else
	UNUSED_PARAMETER(extraBrowser);

	ui->menuDocks->addAction(dock->toggleViewAction());
#endif

	extraDockNames.push_back(dock->objectName());
	extraDocks.push_back(std::shared_ptr<QDockWidget>(dock));
}

void OBSBasic::RemoveDockWidget(const QString &name)
{
	if (extraDockNames.contains(name)) {
		int idx = extraDockNames.indexOf(name);
		extraDockNames.removeAt(idx);
		extraDocks[idx].reset();
		extraDocks.removeAt(idx);
	} else if (extraCustomDockNames.contains(name)) {
		int idx = extraCustomDockNames.indexOf(name);
		extraCustomDockNames.removeAt(idx);
		removeDockWidget(extraCustomDocks[idx]);
		extraCustomDocks.removeAt(idx);
	}
}

bool OBSBasic::IsDockObjectNameUsed(const QString &name)
{
	QStringList list;
	list << "scenesDock"
	     << "sourcesDock"
	     << "mixerDock"
	     << "transitionsDock"
	     << "controlsDock"
	     << "statsDock";
	list << extraDockNames;
	list << extraCustomDockNames;

	return list.contains(name);
}

void OBSBasic::AddCustomDockWidget(QDockWidget *dock)
{
	// Prevent the object name from being changed
	connect(dock, &QObject::objectNameChanged, this, &OBSBasic::RepairCustomExtraDockName);

	bool lock = ui->lockDocks->isChecked();
	QDockWidget::DockWidgetFeatures features =
		lock ? QDockWidget::NoDockWidgetFeatures
		     : (QDockWidget::DockWidgetClosable | QDockWidget::DockWidgetMovable |
			QDockWidget::DockWidgetFloatable);

	dock->setFeatures(features);
	addDockWidget(Qt::RightDockWidgetArea, dock);

	extraCustomDockNames.push_back(dock->objectName());
	extraCustomDocks.push_back(dock);
}

void OBSBasic::setDockCornersVertical(bool vertical)
{
	if (vertical) {
		setCorner(Qt::TopLeftCorner, Qt::LeftDockWidgetArea);
		setCorner(Qt::TopRightCorner, Qt::RightDockWidgetArea);
		setCorner(Qt::BottomLeftCorner, Qt::LeftDockWidgetArea);
		setCorner(Qt::BottomRightCorner, Qt::RightDockWidgetArea);
	} else {
		setCorner(Qt::TopLeftCorner, Qt::TopDockWidgetArea);
		setCorner(Qt::TopRightCorner, Qt::TopDockWidgetArea);
		setCorner(Qt::BottomLeftCorner, Qt::BottomDockWidgetArea);
		setCorner(Qt::BottomRightCorner, Qt::BottomDockWidgetArea);
	}
}

void OBSBasic::RepairCustomExtraDockName()
{
	QDockWidget *dock = reinterpret_cast<QDockWidget *>(sender());
	int idx = extraCustomDocks.indexOf(dock);
	QSignalBlocker block(dock);

	if (idx == -1) {
		blog(LOG_WARNING, "A custom dock got its object name changed");
		return;
	}

	blog(LOG_WARNING, "The custom dock '%s' got its object name restored", QT_TO_UTF8(extraCustomDockNames[idx]));

	dock->setObjectName(extraCustomDockNames[idx]);
}

#if defined(__ANDROID__) || defined(OBS_IOS)
bool OBSBasic::MobileUsesDesktopLayout() const
{
	return !mobilePortrait && TouchTabletClass();
}

const char *OBSBasic::MobileDockKey() const
{
	if (!mobileLayoutReady)
		return "DockState";
	if (mobilePortrait)
		return "DockStatePortrait";
	return TouchTabletClass() ? "DockState" : "DockStateLandscape";
}

void OBSBasic::SaveMobileDockState()
{
	config_set_string(App()->GetUserConfig(), "BasicWindow", MobileDockKey(), saveState().toBase64().constData());
}

void OBSBasic::resizeEvent(QResizeEvent *event)
{
	OBSMainWindow::resizeEvent(event);

	if (mobileLayoutPending)
		return;

	mobileLayoutPending = true;
	QTimer::singleShot(0, this, [this]() {
		mobileLayoutPending = false;
		UpdateMobileLayout();
	});
}

void OBSBasic::UpdateMobileLayout(bool useScreen)
{
	bool portrait;
	if (useScreen && screen()) {
		const QSize screenSize = screen()->size();
		if (screenSize.width() <= 0 || screenSize.height() <= 0)
			return;
		portrait = screenSize.height() > screenSize.width();
	} else {
		if (width() <= 0 || height() <= 0)
			return;
		portrait = height() > width();
	}

	if (!mobileLayoutReady) {
		mobileLayoutReady = true;
		mobilePortrait = portrait;
		ApplyMobileDockLayout(true);
		return;
	}

	if (portrait == mobilePortrait)
		return;

	SaveMobileDockState();
	mobilePortrait = portrait;
	ApplyMobileDockLayout(false);
}

void OBSBasic::ApplyMobileDockLayout(bool initial)
{
	const bool desktop = MobileUsesDesktopLayout();

	if (desktop && initial)
		return;

	setTabPosition(Qt::AllDockWidgetAreas, QTabWidget::North);

	if (!desktop)
		setDockCornersVertical(!mobilePortrait);

	const char *saved = config_get_string(App()->GetUserConfig(), "BasicWindow", MobileDockKey());
	bool restored = false;
	if (saved && *saved)
		restored = restoreState(QByteArray::fromBase64(QByteArray(saved)));

	if (restored) {
		if (desktop)
			setDockCornersVertical(ui->sideDocks->isChecked());
		return;
	}

	if (desktop)
		on_resetDocks_triggered(true);
	else
		BuildMobileDockLayout(mobilePortrait);
}

void OBSBasic::BuildMobileDockLayout(bool portrait)
{
	const bool phone = !TouchTabletClass();
	const Qt::DockWidgetArea area = portrait ? Qt::BottomDockWidgetArea : Qt::RightDockWidgetArea;

	QList<QDockWidget *> all{controlsDock.data(), ui->scenesDock, ui->sourcesDock, ui->mixerDock, ui->transitionsDock};
	for (QDockWidget *dock : all) {
		dock->setFloating(false);
		removeDockWidget(dock);
	}

	QList<QDockWidget *> primary = all;
	QList<QDockWidget *> secondary;
	if (portrait && !phone) {
		primary = {ui->scenesDock, ui->sourcesDock, ui->transitionsDock};
		secondary = {controlsDock.data(), ui->mixerDock};
	}

	setTabPosition(Qt::AllDockWidgetAreas, QTabWidget::North);
	setDockCornersVertical(!portrait);

	addDockWidget(area, primary.first());
	for (int i = 1; i < primary.size(); i++)
		tabifyDockWidget(primary.first(), primary[i]);

	if (!secondary.isEmpty()) {
		splitDockWidget(primary.first(), secondary.first(), Qt::Horizontal);
		for (int i = 1; i < secondary.size(); i++)
			tabifyDockWidget(secondary.first(), secondary[i]);
	}

	for (QDockWidget *dock : all)
		dock->setVisible(true);

	controlsDock->raise();
	if (!secondary.isEmpty())
		ui->scenesDock->raise();

	if (portrait) {
		resizeDocks({primary.first()}, {height() * 45 / 100}, Qt::Vertical);
		if (!secondary.isEmpty())
			resizeDocks({primary.first(), secondary.first()}, {width() / 2, width() / 2}, Qt::Horizontal);
	} else {
		resizeDocks({primary.first()}, {width() * 40 / 100}, Qt::Horizontal);
	}
}
#endif
