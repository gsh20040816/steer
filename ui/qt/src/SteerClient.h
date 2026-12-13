// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <QJsonObject>
#include <QObject>
#include <QString>
#include <functional>

// SteerClient is a thin async Unix Domain Socket JSON client for steerd.
// It contains zero routing, compilation, or privilege logic.
class SteerClient : public QObject {
    Q_OBJECT
public:
    explicit SteerClient(QString socketPath, QObject* parent = nullptr);

    using Callback = std::function<void(const QJsonObject& response, const QString& error)>;

    void request(const QJsonObject& payload, Callback cb);
    void fetchState(Callback cb);
    void fetchTelemetry(Callback cb);
    void fetchLogs(int lines, Callback cb);
    void closeConnection(const QString& connectionId, Callback cb);
    void selectProxy(const QString& group, const QString& target, Callback cb);
    void testGroupDelay(const QString& group, Callback cb);
    void testProxyDelay(const QString& target, Callback cb);
    void fetchDiff(const QString& document, Callback cb);
    void validateDocument(const QString& document, Callback cb);
    void setEnabled(bool enabled, Callback cb);
    void applyDocument(const QString& document, const QString& expectedRevision, Callback cb);
    void runProbe(const QString& kind, Callback cb);
    void fetchSubscriptionNodes(Callback cb);
    void updateSubscription(const QString& id, Callback cb);

private:
    QString m_socketPath;
};
