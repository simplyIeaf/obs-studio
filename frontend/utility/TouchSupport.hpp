#pragma once

#include <QEvent>
#include <QObject>
#include <QPointF>
#include <QPointer>
#include <QTimer>
#include <QWidget>

class OBSBasicPreview;
class QPointingDevice;
class QTouchEvent;

class TouchSupport : public QObject {
public:
	explicit TouchSupport(QObject *parent = nullptr);

protected:
	bool eventFilter(QObject *object, QEvent *event) override;

private:
	void prepareWidget(QWidget *widget);
	void handlePreviewTouch(OBSBasicPreview *preview, QTouchEvent *event);
	void sendPreviewMouse(OBSBasicPreview *preview, QEvent::Type type, const QPointF &position,
			      const QPointF &globalPosition, const QPointingDevice *device);
	void openContextMenu();

	QTimer longPressTimer;
	QPointer<QWidget> pressedWidget;
	QPointF pressPosition;
	QPointF pressGlobalPosition;
	const QPointingDevice *pressDevice = nullptr;
	bool longPressed = false;

	bool previewPressed = false;
	bool previewGesture = false;
	QPointF previewPosition;
	QPointF previewGlobalPosition;
	QPointF gestureCenter;
	qreal gestureDistance = 0.0;
};
