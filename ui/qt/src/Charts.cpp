// SPDX-License-Identifier: GPL-3.0-or-later
#include "Charts.h"

#include <QPainter>
#include <QPainterPath>
#include <QPalette>
#include <algorithm>

namespace {
// Breeze Positive Green — balanced contrast on both Breeze Light and Dark.
const QColor kBypassGreen(0x27, 0xae, 0x60);
} // namespace

ThroughputChartWidget::ThroughputChartWidget(QWidget* parent) : QWidget(parent) {
    setMinimumHeight(110);
    m_down.fill(0.0, 30);
    m_up.fill(0.0, 30);
}

void ThroughputChartWidget::pushSample(double downKBps, double upKBps) {
    if (m_down.size() >= 30) m_down.removeFirst();
    if (m_up.size() >= 30) m_up.removeFirst();
    m_down.append(std::max(0.0, downKBps));
    m_up.append(std::max(0.0, upKBps));
    update();
}

void ThroughputChartWidget::paintEvent(QPaintEvent*) {
    QPainter painter(this);
    painter.setRenderHint(QPainter::Antialiasing, true);

    const QPalette pal = palette();
    const QRectF r = rect().adjusted(4, 8, -4, -8);

    QColor gridCol = pal.color(QPalette::Mid);
    gridCol.setAlpha(90);
    painter.setPen(QPen(gridCol, 1.0));
    for (int i = 0; i <= 3; ++i) {
        const qreal y = r.top() + (r.height() / 3.0) * i;
        painter.drawLine(QPointF(r.left(), y), QPointF(r.right(), y));
    }

    double maxVal = 64.0;
    for (double v : m_down) maxVal = std::max(maxVal, v);
    for (double v : m_up) maxVal = std::max(maxVal, v);
    maxVal *= 1.15;

    const QColor accent = pal.color(QPalette::Highlight);
    auto drawSeries = [&](const QVector<double>& vals, const QColor& col, int alpha) {
        if (vals.size() < 2) return;
        QPainterPath line;
        for (int i = 0; i < vals.size(); ++i) {
            const qreal x = r.left() + (static_cast<qreal>(i) / (vals.size() - 1)) * r.width();
            const qreal y = r.bottom() - (vals[i] / maxVal) * r.height();
            if (i == 0) line.moveTo(x, y);
            else line.lineTo(x, y);
        }
        QPainterPath fill = line;
        fill.lineTo(r.right(), r.bottom());
        fill.lineTo(r.left(), r.bottom());
        fill.closeSubpath();

        QColor fillCol = col;
        fillCol.setAlpha(alpha);
        painter.fillPath(fill, fillCol);
        painter.setPen(QPen(col, 1.8));
        painter.drawPath(line);
    };

    drawSeries(m_down, accent, 36);
    drawSeries(m_up, kBypassGreen, 26);
}

TrafficRatioWidget::TrafficRatioWidget(QWidget* parent) : QWidget(parent) {
    setMinimumHeight(18);
    setMaximumHeight(18);
}

void TrafficRatioWidget::setBytes(quint64 bypassBytes, quint64 proxyBytes) {
    m_bypassBytes = bypassBytes;
    m_proxyBytes = proxyBytes;
    update();
}

void TrafficRatioWidget::paintEvent(QPaintEvent*) {
    QPainter painter(this);
    painter.setRenderHint(QPainter::Antialiasing, true);

    const QPalette pal = palette();
    const QRectF bar = rect().adjusted(0, 4, 0, -4);

    QColor track = pal.color(QPalette::Mid);
    track.setAlpha(70);
    painter.setPen(Qt::NoPen);
    painter.setBrush(track);
    painter.drawRoundedRect(bar, 5, 5);

    const quint64 total = m_bypassBytes + m_proxyBytes;
    if (total == 0) return;

    const qreal bypassFrac = static_cast<qreal>(m_bypassBytes) / static_cast<qreal>(total);
    const qreal bypassW = bar.width() * bypassFrac;
    if (bypassW > 1.0) {
        painter.setBrush(kBypassGreen);
        painter.drawRoundedRect(QRectF(bar.left(), bar.top(), bypassW, bar.height()), 5, 5);
    }
    const qreal proxyW = bar.width() - bypassW;
    if (proxyW > 1.0) {
        painter.setBrush(pal.color(QPalette::Highlight));
        painter.drawRoundedRect(QRectF(bar.left() + bypassW, bar.top(), proxyW, bar.height()), 5, 5);
    }
}
