// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <QVector>
#include <QWidget>

// ThroughputChartWidget draws a native QPalette-driven 60s dual-series area
// chart for live proxy download/upload speed (in KB/s).
class ThroughputChartWidget : public QWidget {
    Q_OBJECT
public:
    explicit ThroughputChartWidget(QWidget* parent = nullptr);

    void pushSample(double downKBps, double upKBps);

protected:
    void paintEvent(QPaintEvent* event) override;

private:
    QVector<double> m_down;
    QVector<double> m_up;
};

// TrafficRatioWidget draws a QPalette-driven proportional bar comparing
// Kernel 0x2024 bypass traffic vs Proxy tunnel traffic.
class TrafficRatioWidget : public QWidget {
    Q_OBJECT
public:
    explicit TrafficRatioWidget(QWidget* parent = nullptr);

    void setBytes(quint64 bypassBytes, quint64 proxyBytes);

protected:
    void paintEvent(QPaintEvent* event) override;

private:
    quint64 m_bypassBytes = 0;
    quint64 m_proxyBytes = 0;
};
