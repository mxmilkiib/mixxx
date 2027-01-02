#include "widget/knobeventhandler.h"

#include <gtest/gtest.h>

#include <QList>
#include <QMouseEvent>
#include <QWheelEvent>
#include <QWidget>

#include "test/mixxxtest.h"

namespace {

class TestKnobWidget : public QWidget {
  public:
    double getControlParameter() const {
        return m_controlParameter;
    }

    void setControlParameter(double value) {
        m_controlParameter = value;
    }

    void setControlParameterDown(double value) {
        m_downValues.append(value);
    }

    void setControlParameterUp(double value) {
        m_upValues.append(value);
    }

    void resetControlParameter() {
        ++resetCount;
    }

    void inputActivity() {
        ++inputActivityCount;
    }

    void relativeInput(int ticks) {
        relativeInputs.append(ticks);
    }

    double m_controlParameter = 0.5;
    int resetCount = 0;
    int inputActivityCount = 0;
    QList<double> m_downValues;
    QList<double> m_upValues;
    QList<int> relativeInputs;
};

void mousePress(KnobEventHandler<TestKnobWidget>* handler,
        TestKnobWidget* widget,
        const QPoint& globalPos,
        Qt::MouseButton button = Qt::LeftButton) {
    QMouseEvent event(QEvent::MouseButtonPress,
            QPointF(globalPos),
            QPointF(globalPos),
            button,
            button,
            Qt::NoModifier);
    handler->mousePressEvent(widget, &event);
}

void mouseMove(KnobEventHandler<TestKnobWidget>* handler,
        TestKnobWidget* widget,
        const QPoint& globalPos) {
    QMouseEvent event(QEvent::MouseMove,
            QPointF(globalPos),
            QPointF(globalPos),
            Qt::NoButton,
            Qt::LeftButton,
            Qt::NoModifier);
    handler->mouseMoveEvent(widget, &event);
}

void mouseDoubleClick(KnobEventHandler<TestKnobWidget>* handler,
        TestKnobWidget* widget,
        const QPoint& globalPos) {
    QMouseEvent event(QEvent::MouseButtonDblClick,
            QPointF(globalPos),
            QPointF(globalPos),
            Qt::LeftButton,
            Qt::LeftButton,
            Qt::NoModifier);
    handler->mouseDoubleClickEvent(widget, &event);
}

void wheel(KnobEventHandler<TestKnobWidget>* handler,
        TestKnobWidget* widget,
        int angleDelta) {
    QWheelEvent event(QPointF(),
            QPointF(),
            QPoint(),
            QPoint(0, angleDelta),
            Qt::NoButton,
            Qt::NoModifier,
            Qt::NoScrollPhase,
            false);
    handler->wheelEvent(widget, &event);
}

class KnobEventHandlerTest : public MixxxTest {
};

TEST_F(KnobEventHandlerTest, RelativeDragAccumulatesFractionalTicks) {
    TestKnobWidget widget;
    KnobEventHandler<TestKnobWidget> handler;
    handler.setRelative(true);

    mousePress(&handler, &widget, QPoint(100, 100));
    mouseMove(&handler, &widget, QPoint(100, 96));
    EXPECT_TRUE(widget.relativeInputs.isEmpty());

    mouseMove(&handler, &widget, QPoint(100, 92));
    ASSERT_EQ(1, widget.relativeInputs.size());
    EXPECT_EQ(1, widget.relativeInputs.at(0));

    mouseMove(&handler, &widget, QPoint(100, 84));
    ASSERT_EQ(2, widget.relativeInputs.size());
    EXPECT_EQ(1, widget.relativeInputs.at(1));

    mouseMove(&handler, &widget, QPoint(100, 100));
    ASSERT_EQ(3, widget.relativeInputs.size());
    EXPECT_EQ(-2, widget.relativeInputs.at(2));

    mouseMove(&handler, &widget, QPoint(100, 92));
    ASSERT_EQ(4, widget.relativeInputs.size());
    EXPECT_EQ(1, widget.relativeInputs.at(3));
}

TEST_F(KnobEventHandlerTest, RelativeDragUsesVerticalDirectionOnDiagonalMovement) {
    TestKnobWidget widget;
    KnobEventHandler<TestKnobWidget> handler;
    handler.setRelative(true);

    mousePress(&handler, &widget, QPoint(100, 100));
    mouseMove(&handler, &widget, QPoint(150, 92));
    ASSERT_EQ(1, widget.relativeInputs.size());
    EXPECT_EQ(1, widget.relativeInputs.at(0));

    mouseMove(&handler, &widget, QPoint(200, 108));
    ASSERT_EQ(2, widget.relativeInputs.size());
    EXPECT_EQ(-2, widget.relativeInputs.at(1));

    mouseMove(&handler, &widget, QPoint(208, 108));
    EXPECT_EQ(2, widget.relativeInputs.size());
}

TEST_F(KnobEventHandlerTest, RelativeDragCancelsSmallReverseMovements) {
    TestKnobWidget widget;
    KnobEventHandler<TestKnobWidget> handler;
    handler.setRelative(true);

    mousePress(&handler, &widget, QPoint(100, 100));
    mouseMove(&handler, &widget, QPoint(100, 96));
    mouseMove(&handler, &widget, QPoint(100, 100));

    EXPECT_TRUE(widget.relativeInputs.isEmpty());
}

TEST_F(KnobEventHandlerTest, RelativeWheelAccumulatesFractionalSteps) {
    TestKnobWidget widget;
    KnobEventHandler<TestKnobWidget> handler;
    handler.setRelative(true);

    wheel(&handler, &widget, 60);
    EXPECT_TRUE(widget.relativeInputs.isEmpty());
    wheel(&handler, &widget, 60);
    ASSERT_EQ(1, widget.relativeInputs.size());
    EXPECT_EQ(1, widget.relativeInputs.at(0));

    wheel(&handler, &widget, -60);
    EXPECT_EQ(1, widget.relativeInputs.size());
    wheel(&handler, &widget, -60);
    ASSERT_EQ(2, widget.relativeInputs.size());
    EXPECT_EQ(-1, widget.relativeInputs.at(1));
}

TEST_F(KnobEventHandlerTest, RelativeModeDisablesResetActions) {
    TestKnobWidget widget;
    KnobEventHandler<TestKnobWidget> handler;
    handler.setRelative(true);

    mouseDoubleClick(&handler, &widget, QPoint(100, 100));
    mousePress(&handler, &widget, QPoint(100, 100), Qt::RightButton);

    EXPECT_EQ(0, widget.resetCount);
}

TEST_F(KnobEventHandlerTest, AbsoluteDragStillSetsControlParameter) {
    TestKnobWidget widget;
    KnobEventHandler<TestKnobWidget> handler;

    mousePress(&handler, &widget, QPoint(100, 100));
    mouseMove(&handler, &widget, QPoint(100, 37));

    ASSERT_EQ(1, widget.m_downValues.size());
    EXPECT_NEAR(0.996063, widget.m_downValues.at(0), 0.000001);
    EXPECT_EQ(1, widget.inputActivityCount);
}

} // namespace
