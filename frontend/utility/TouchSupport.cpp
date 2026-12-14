#include "TouchSupport.hpp"

#include <widgets/OBSBasicPreview.hpp>

#include <QAbstractItemView>
#include <QApplication>
#include <QContextMenuEvent>
#include <QLineF>
#include <QMouseEvent>
#include <QPlainTextEdit>
#include <QPointingDevice>
#include <QScrollArea>
#include <QScroller>
#include <QStyleHints>
#include <QTextEdit>
#include <QTouchEvent>

namespace {
constexpr qreal PINCH_STEP = 1.15;

bool isTouchEvent(const QMouseEvent *event)
{
	return event->pointingDevice() && event->pointingDevice()->type() == QInputDevice::DeviceType::TouchScreen;
}
}

TouchSupport::TouchSupport(QObject *parent) : QObject(parent)
{
	longPressTimer.setSingleShot(true);
	longPressTimer.setInterval(QGuiApplication::styleHints()->mousePressAndHoldInterval());

	connect(&longPressTimer, &QTimer::timeout, this, &TouchSupport::openContextMenu);
}

void TouchSupport::prepareWidget(QWidget *widget)
{
	if (qobject_cast<OBSBasicPreview *>(widget)) {
		widget->setAttribute(Qt::WA_AcceptTouchEvents);
		return;
	}

	QAbstractScrollArea *area = qobject_cast<QAbstractScrollArea *>(widget);
	if (!area)
		return;

	QAbstractItemView *view = qobject_cast<QAbstractItemView *>(widget);
	bool scrollable = qobject_cast<QScrollArea *>(widget) || qobject_cast<QPlainTextEdit *>(widget) ||
			  qobject_cast<QTextEdit *>(widget) ||
			  (view && view->dragDropMode() == QAbstractItemView::NoDragDrop);

	if (scrollable)
		QScroller::grabGesture(area->viewport(), QScroller::TouchGesture);
}

void TouchSupport::sendPreviewMouse(OBSBasicPreview *preview, QEvent::Type type, const QPointF &position,
				    const QPointF &globalPosition, const QPointingDevice *device)
{
	Qt::MouseButton button = type == QEvent::MouseMove ? Qt::NoButton : Qt::LeftButton;
	Qt::MouseButtons buttons = type == QEvent::MouseButtonRelease ? Qt::NoButton : Qt::LeftButton;

	QMouseEvent event(type, position, preview->mapTo(preview->window(), position), globalPosition, button, buttons,
			  QGuiApplication::keyboardModifiers(), device);

	QApplication::sendEvent(preview, &event);
}

void TouchSupport::handlePreviewTouch(OBSBasicPreview *preview, QTouchEvent *event)
{
	const QList<QEventPoint> &points = event->points();
	bool finished = event->type() == QEvent::TouchEnd || event->type() == QEvent::TouchCancel;

	if (event->type() == QEvent::TouchBegin) {
		previewPressed = false;
		previewGesture = false;
		gestureDistance = 0.0;
	}

	if (points.size() >= 2 && !finished) {
		if (previewPressed) {
			longPressTimer.stop();
			sendPreviewMouse(preview, QEvent::MouseButtonRelease, previewPosition, previewGlobalPosition,
					 event->pointingDevice());
			previewPressed = false;
		}

		QPointF center = (points[0].position() + points[1].position()) / 2.0;
		qreal distance = QLineF(points[0].position(), points[1].position()).length();

		if (!previewGesture || gestureDistance <= 0.0) {
			previewGesture = true;
			gestureCenter = center;
			gestureDistance = distance;
			return;
		}

		if (distance > gestureDistance * PINCH_STEP) {
			preview->increaseScalingLevel();
			gestureDistance = distance;
		} else if (distance < gestureDistance / PINCH_STEP) {
			preview->decreaseScalingLevel();
			gestureDistance = distance;
		}

		if (preview->IsFixedScaling()) {
			QPointF delta = (center - gestureCenter) * preview->devicePixelRatioF();
			preview->SetScrollingOffset(preview->GetScrollX() + delta.x(),
						    preview->GetScrollY() + delta.y());
			emit preview->DisplayResized();
		}

		gestureCenter = center;
		return;
	}

	if (previewGesture || points.isEmpty())
		return;

	previewPosition = points[0].position();
	previewGlobalPosition = points[0].globalPosition();

	if (event->type() == QEvent::TouchBegin) {
		previewPressed = true;
		sendPreviewMouse(preview, QEvent::MouseButtonPress, previewPosition, previewGlobalPosition,
				 event->pointingDevice());
	} else if (previewPressed) {
		sendPreviewMouse(preview, finished ? QEvent::MouseButtonRelease : QEvent::MouseMove, previewPosition,
				 previewGlobalPosition, event->pointingDevice());
		previewPressed = !finished;
	}
}

void TouchSupport::openContextMenu()
{
	QPointer<QWidget> widget = pressedWidget;
	if (!widget)
		return;

	QMouseEvent release(QEvent::MouseButtonRelease, pressPosition,
			    widget->mapTo(widget->window(), pressPosition), pressGlobalPosition, Qt::LeftButton,
			    Qt::NoButton, Qt::NoModifier, pressDevice);
	QApplication::sendEvent(widget, &release);

	longPressed = true;
	previewPressed = false;

	if (!widget)
		return;

	QContextMenuEvent menu(QContextMenuEvent::Mouse, pressPosition.toPoint(), pressGlobalPosition.toPoint());
	QApplication::sendEvent(widget, &menu);
}

bool TouchSupport::eventFilter(QObject *object, QEvent *event)
{
	if (!object->isWidgetType())
		return false;

	QWidget *widget = static_cast<QWidget *>(object);

	switch (event->type()) {
	case QEvent::Polish:
		prepareWidget(widget);
		return false;
	case QEvent::TouchBegin:
	case QEvent::TouchUpdate:
	case QEvent::TouchEnd:
	case QEvent::TouchCancel:
		if (OBSBasicPreview *preview = qobject_cast<OBSBasicPreview *>(widget)) {
			handlePreviewTouch(preview, static_cast<QTouchEvent *>(event));
			event->accept();
			return true;
		}
		return false;
	case QEvent::MouseButtonPress:
	case QEvent::MouseMove:
	case QEvent::MouseButtonRelease:
		break;
	default:
		return false;
	}

	QMouseEvent *mouse = static_cast<QMouseEvent *>(event);
	if (!isTouchEvent(mouse))
		return false;

	if (event->type() == QEvent::MouseButtonPress) {
		if (mouse->button() == Qt::LeftButton && !longPressTimer.isActive()) {
			longPressed = false;
			pressedWidget = widget;
			pressPosition = mouse->position();
			pressGlobalPosition = mouse->globalPosition();
			pressDevice = mouse->pointingDevice();
			longPressTimer.start();
		}
		return false;
	}

	if (longPressed)
		return true;

	qreal moved = (mouse->globalPosition() - pressGlobalPosition).manhattanLength();
	if (event->type() == QEvent::MouseButtonRelease || moved > QApplication::startDragDistance())
		longPressTimer.stop();

	return false;
}
