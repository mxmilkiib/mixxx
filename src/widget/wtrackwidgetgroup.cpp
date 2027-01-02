#include "widget/wtrackwidgetgroup.h"

#include <QChildEvent>
#include <QContextMenuEvent>
#include <QMouseEvent>
#include <QPointer>
#include <QStylePainter>
#include <QTimer>

#include "control/controlobject.h"
#include "moc_wtrackwidgetgroup.cpp"
#include "skin/legacy/skincontext.h"
#include "track/track.h"
#include "util/dnd.h"
#include "widget/wcoverart.h"
#include "widget/wcoverartlabel.h"
#include "widget/weffectpushbutton.h"
#include "widget/whotcuebutton.h"
#include "widget/wpushbutton.h"
#include "widget/wtrackmenu.h"
#include "widget/wtrackproperty.h"
#include "widget/wwidget.h"

namespace {

constexpr int kDefaultTrackColorAlpha = 255;

bool hasOwnRightClickMenu(QObject* object) {
    return qobject_cast<WHotcueButton*>(object) ||
            qobject_cast<WEffectPushButton*>(object) ||
            qobject_cast<WCoverArt*>(object) ||
            qobject_cast<WCoverArtLabel*>(object) ||
            qobject_cast<WTrackProperty*>(object);
}

// Whether right-click is a live input method on this widget, as on beatjump
// buttons and their kin, rather than a menu request.
bool usesRightClickInput(QObject* object) {
    if (auto* button = qobject_cast<WPushButton*>(object)) {
        return button->expectsRightClickInput();
    }
    if (auto* widget = qobject_cast<WWidget*>(object)) {
        return widget->hasRightConnections();
    }
    return false;
}

} // anonymous namespace

WTrackWidgetGroup::WTrackWidgetGroup(QWidget* pParent,
        UserSettingsPointer pConfig,
        Library* pLibrary,
        const QString& group,
        bool isMainDeck)
        : WWidgetGroup(pParent),
          m_group(group),
          m_pConfig(pConfig),
          m_pLibrary(pLibrary),
          m_trackColorAlpha(kDefaultTrackColorAlpha),
          m_isMainDeck(isMainDeck),
          m_showTrackMenuOnRightClick(false) {
    setAcceptDrops(true);
}

WTrackWidgetGroup::~WTrackWidgetGroup() = default;

void WTrackWidgetGroup::setup(const QDomNode& node, const SkinContext& context) {
    WWidgetGroup::setup(node, context);

    bool ok = false;
    int trackColorAlpha = context.selectInt(
            node,
            QStringLiteral("TrackColorAlpha"),
            &ok);
    if (ok && trackColorAlpha >= 0 && trackColorAlpha <= 255) {
        m_trackColorAlpha = trackColorAlpha;
    }

    m_showTrackMenuOnRightClick = context.selectBool(
            node,
            QStringLiteral("ShowTrackMenuOnRightClick"),
            false);
    if (m_showTrackMenuOnRightClick) {
        installEventFilter(this);
    }
}

void WTrackWidgetGroup::slotTrackLoaded(TrackPointer pTrack) {
    if (!pTrack) {
        return;
    }
    m_pCurrentTrack = pTrack;
    connect(pTrack.get(),
            &Track::changed,
            this,
            &WTrackWidgetGroup::slotTrackChanged);
    updateColor();
}

void WTrackWidgetGroup::slotLoadingTrack(TrackPointer, TrackPointer) {
    if (m_pCurrentTrack) {
        disconnect(m_pCurrentTrack.get(), nullptr, this, nullptr);
    }
    m_pCurrentTrack.reset();
    updateColor();
}

void WTrackWidgetGroup::slotTrackChanged(TrackId) {
    updateColor();
}

void WTrackWidgetGroup::updateColor() {
    if (m_pCurrentTrack) {
        m_trackColor = mixxx::RgbColor::toQColor(m_pCurrentTrack->getColor());
        if (m_trackColor.isValid()) {
            m_trackColor.setAlpha(m_trackColorAlpha);
        }
    } else {
        m_trackColor = QColor();
    }
    update();
}

void WTrackWidgetGroup::paintEvent(QPaintEvent* pe) {
    WWidgetGroup::paintEvent(pe);

    if (m_trackColor.isValid()) {
        QStylePainter p(this);

        p.fillRect(rect(), QBrush(m_trackColor));
    }
}

void WTrackWidgetGroup::mousePressEvent(QMouseEvent* pEvent) {
    DragAndDropHelper::mousePressed(pEvent);
}

void WTrackWidgetGroup::mouseMoveEvent(QMouseEvent* pEvent) {
    if (m_pCurrentTrack && DragAndDropHelper::mouseMoveInitiatesDrag(pEvent)) {
        DragAndDropHelper::dragTrack(m_pCurrentTrack, this, m_group);
    }
}

void WTrackWidgetGroup::dragEnterEvent(QDragEnterEvent* pEvent) {
    DragAndDropHelper::handleTrackDragEnterEvent(pEvent, m_group, m_pConfig);
}

void WTrackWidgetGroup::dropEvent(QDropEvent* pEvent) {
    DragAndDropHelper::handleTrackDropEvent(pEvent, *this, m_group, m_pConfig);
}

void WTrackWidgetGroup::contextMenuEvent(QContextMenuEvent* pEvent) {
    pEvent->accept();
    showTrackMenu(pEvent->globalPos());
}

bool WTrackWidgetGroup::eventFilter(QObject* watched, QEvent* event) {
    if (!m_showTrackMenuOnRightClick) {
        return WWidgetGroup::eventFilter(watched, event);
    }

    if (event->type() == QEvent::ChildAdded) {
        auto* childEvent = static_cast<QChildEvent*>(event);
        if (auto* childWidget = qobject_cast<QWidget*>(childEvent->child())) {
            QPointer<QWidget> childWidgetGuard(childWidget);
            QTimer::singleShot(0, this, [this, childWidgetGuard]() {
                if (!childWidgetGuard || childWidgetGuard->isWindow() ||
                        !isAncestorOf(childWidgetGuard)) {
                    return;
                }
                childWidgetGuard->installEventFilter(this);
                installTrackMenuEventFilterRecursive(childWidgetGuard);
            });
        }
        return WWidgetGroup::eventFilter(watched, event);
    }

    if (event->type() == QEvent::ChildRemoved) {
        auto* childEvent = static_cast<QChildEvent*>(event);
        if (auto* childWidget = qobject_cast<QWidget*>(childEvent->child())) {
            removeTrackMenuEventFilterRecursive(childWidget);
        }
        return WWidgetGroup::eventFilter(watched, event);
    }

    if (watched == this) {
        return WWidgetGroup::eventFilter(watched, event);
    }

    if (hasOwnRightClickMenu(watched)) {
        return WWidgetGroup::eventFilter(watched, event);
    }

    const bool inputUser = usesRightClickInput(watched);

    switch (event->type()) {
    case QEvent::MouseButtonPress:
    case QEvent::MouseButtonRelease:
    case QEvent::MouseButtonDblClick: {
        auto* mouseEvent = static_cast<QMouseEvent*>(event);
        if (mouseEvent->button() == Qt::RightButton) {
            if (inputUser) {
                // Right-click is a live input method here, so the widget
                // must receive it normally.
                return WWidgetGroup::eventFilter(watched, event);
            }
            event->ignore();
            return true;
        }
        break;
    }
    case QEvent::ContextMenu:
        if (inputUser) {
            // Accept silently: the right-click was input, not a menu
            // request, so the event must not propagate up to the group.
            event->accept();
            return true;
        }
        event->ignore();
        return true;
    default:
        break;
    }

    return WWidgetGroup::eventFilter(watched, event);
}

void WTrackWidgetGroup::showTrackMenu(const QPoint& globalPos) {
    if (!m_pCurrentTrack) {
        return;
    }
    ensureTrackMenuIsCreated();
    m_pTrackMenu->loadTrack(m_pCurrentTrack, m_group);
    m_pTrackMenu->updateMenus();
    // Create the right-click menu
    m_pTrackMenu->popup(globalPos);
}

void WTrackWidgetGroup::installTrackMenuEventFilter() {
    if (!m_showTrackMenuOnRightClick) {
        return;
    }
    installTrackMenuEventFilterRecursive(this);
}

void WTrackWidgetGroup::installTrackMenuEventFilterRecursive(QWidget* widget) {
    const QList<QWidget*> childWidgets = widget->findChildren<QWidget*>();
    for (QWidget* childWidget : childWidgets) {
        if (!childWidget->isWindow()) {
            childWidget->installEventFilter(this);
        }
    }
}

void WTrackWidgetGroup::removeTrackMenuEventFilterRecursive(QWidget* widget) {
    widget->removeEventFilter(this);
    const QList<QWidget*> childWidgets = widget->findChildren<QWidget*>();
    for (QWidget* childWidget : childWidgets) {
        childWidget->removeEventFilter(this);
    }
}

void WTrackWidgetGroup::ensureTrackMenuIsCreated() {
    if (m_pTrackMenu.get() != nullptr) {
        return;
    }
    m_pTrackMenu = make_parented<WTrackMenu>(
            this, m_pConfig, m_pLibrary, WTrackMenu::kDeckTrackMenuFeatures);

    // The show control exists onlyfor main decks.
    // See WTrackProperty for info
    if (!m_isMainDeck) {
        return;
    }
    connect(m_pTrackMenu,
            &WTrackMenu::trackMenuVisible,
            this,
            [this](bool visible) {
                ControlObject::set(ConfigKey(m_group, kShowTrackMenuKey),
                        visible ? 1.0 : 0.0);
            });
}
