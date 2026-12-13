// SPDX-License-Identifier: GPL-3.0-or-later
#include "SteerClient.h"

#include <QJsonDocument>
#include <QLocalSocket>
#include <QTimer>
#include <memory>

namespace {
constexpr qint64 kMaxResponseBytes = 16 * 1024 * 1024;
constexpr int kRequestTimeoutMs = 120 * 1000;
} // namespace

SteerClient::SteerClient(QString socketPath, QObject* parent)
    : QObject(parent), m_socketPath(std::move(socketPath)) {}

void SteerClient::request(const QJsonObject& payload, Callback cb) {
    auto* sock = new QLocalSocket(this);
    auto* timer = new QTimer(sock);
    timer->setSingleShot(true);
    auto buffer = std::make_shared<QByteArray>();
    auto done = std::make_shared<bool>(false);

    auto finish = [sock, timer, done, cb = std::move(cb)](const QJsonObject& obj, const QString& err) {
        if (*done) return;
        *done = true;
        timer->stop();
        sock->abort();
        sock->deleteLater();
        cb(obj, err);
    };

    connect(timer, &QTimer::timeout, this, [finish]() {
        finish({}, QStringLiteral("steerd request timed out"));
    });

    connect(sock, &QLocalSocket::connected, this, [sock, payload]() {
        QJsonObject req = payload;
        req.insert("schema_version", 1);
        sock->write(QJsonDocument(req).toJson(QJsonDocument::Compact) + "\n");
        sock->flush();
    });

    connect(sock, &QLocalSocket::readyRead, this, [sock, buffer, finish]() {
        buffer->append(sock->readAll());
        if (buffer->size() > kMaxResponseBytes) {
            finish({}, QStringLiteral("steerd response exceeded 16 MiB limit"));
        }
    });

    connect(sock, &QLocalSocket::disconnected, this, [sock, buffer, finish]() {
        buffer->append(sock->readAll());
        QJsonParseError parseErr{};
        const auto doc = QJsonDocument::fromJson(*buffer, &parseErr);
        if (parseErr.error != QJsonParseError::NoError || !doc.isObject()) {
            finish({}, QStringLiteral("Invalid JSON from steerd: ") + parseErr.errorString());
            return;
        }
        finish(doc.object(), {});
    });

    connect(sock, &QLocalSocket::errorOccurred, this, [sock, finish](QLocalSocket::LocalSocketError err) {
        if (err == QLocalSocket::PeerClosedError) return; // normal EOF handled in disconnected
        finish({}, QStringLiteral("steerd socket error: ") + sock->errorString());
    });

    timer->start(kRequestTimeoutMs);
    sock->connectToServer(m_socketPath);
}

void SteerClient::fetchState(Callback cb) {
    request({{"operation", "state"}}, std::move(cb));
}

void SteerClient::fetchTelemetry(Callback cb) {
    request({{"operation", "telemetry"}}, std::move(cb));
}

void SteerClient::fetchLogs(int lines, Callback cb) {
    request({{"operation", "logs"}, {"lines", lines}}, std::move(cb));
}

void SteerClient::closeConnection(const QString& connectionId, Callback cb) {
    request({{"operation", "close-connection"}, {"connection_id", connectionId}}, std::move(cb));
}

void SteerClient::selectProxy(const QString& group, const QString& target, Callback cb) {
    request({{"operation", "select-proxy"}, {"group", group}, {"target", target}}, std::move(cb));
}

void SteerClient::testGroupDelay(const QString& group, Callback cb) {
    request({{"operation", "delay-test"}, {"group", group}}, std::move(cb));
}

void SteerClient::testProxyDelay(const QString& target, Callback cb) {
    request({{"operation", "delay-test"}, {"target", target}}, std::move(cb));
}

void SteerClient::fetchDiff(const QString& document, Callback cb) {
    QJsonObject payload{{"operation", "diff"}};
    if (!document.trimmed().isEmpty()) {
        payload.insert("document", document);
    }
    request(payload, std::move(cb));
}

void SteerClient::validateDocument(const QString& document, Callback cb) {
    request({{"operation", "validate"}, {"document", document}}, std::move(cb));
}

void SteerClient::setEnabled(bool enabled, Callback cb) {
    request({{"operation", "set-enabled"}, {"enabled", enabled}}, std::move(cb));
}

void SteerClient::applyDocument(const QString& document, const QString& expectedRevision, Callback cb) {
    request({
        {"operation", "apply"},
        {"document", document},
        {"expected_revision", expectedRevision},
    }, std::move(cb));
}

void SteerClient::runProbe(const QString& kind, Callback cb) {
    request({{"operation", "probe"}, {"kind", kind}}, std::move(cb));
}

void SteerClient::fetchSubscriptionNodes(Callback cb) {
    request({{"operation", "subscription-nodes"}}, std::move(cb));
}

void SteerClient::updateSubscription(const QString& id, Callback cb) {
    QJsonObject req{{"operation", "subscription-update"}};
    if (!id.trimmed().isEmpty()) {
        req.insert("id", id.trimmed());
    }
    request(req, std::move(cb));
}
