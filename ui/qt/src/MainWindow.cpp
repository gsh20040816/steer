// SPDX-License-Identifier: GPL-3.0-or-later
#include "MainWindow.h"

#include <QApplication>
#include <QCloseEvent>
#include <QHBoxLayout>
#include <QJsonDocument>
#include <QMenu>
#include <QMessageBox>
#include <QPointer>
#include <QStyle>
#include <QTabWidget>
#include <QVBoxLayout>

MainWindow::MainWindow(SteerClient* client, QWidget* parent)
    : QMainWindow(parent), m_client(client) {
    setWindowTitle(QStringLiteral("Steer"));
    resize(720, 520);

    auto* tabs = new QTabWidget(this);

    // Overview tab
    auto* overview = new QWidget(tabs);
    auto* ovLayout = new QVBoxLayout(overview);
    auto* controls = new QHBoxLayout();
    m_statusLabel = new QLabel(QStringLiteral("Connecting to steerd..."), overview);
    m_toggleBtn = new QPushButton(QStringLiteral("Enable"), overview);
    auto* refreshBtn = new QPushButton(QStringLiteral("Refresh"), overview);
    controls->addWidget(m_statusLabel, 1);
    controls->addWidget(m_toggleBtn);
    controls->addWidget(refreshBtn);
    ovLayout->addLayout(controls);

    m_statusJson = new QPlainTextEdit(overview);
    m_statusJson->setReadOnly(true);
    ovLayout->addWidget(m_statusJson, 1);
    tabs->addTab(overview, QStringLiteral("Overview"));

    // Config tab
    auto* configTab = new QWidget(tabs);
    auto* cfgLayout = new QVBoxLayout(configTab);
    m_configEditor = new QPlainTextEdit(configTab);
    auto* applyBtn = new QPushButton(QStringLiteral("Save & Apply"), configTab);
    cfgLayout->addWidget(m_configEditor, 1);
    cfgLayout->addWidget(applyBtn);
    tabs->addTab(configTab, QStringLiteral("Config (JSON)"));

    setCentralWidget(tabs);

    connect(m_toggleBtn, &QPushButton::clicked, this, &MainWindow::toggleEnabled);
    connect(refreshBtn, &QPushButton::clicked, this, &MainWindow::refreshState);
    connect(applyBtn, &QPushButton::clicked, this, &MainWindow::applyConfig);

    setupTray();
    refreshState();
}

void MainWindow::setupTray() {
    if (!QSystemTrayIcon::isSystemTrayAvailable()) return;
    m_tray = new QSystemTrayIcon(style()->standardIcon(QStyle::SP_DriveNetIcon), this);
    auto* menu = new QMenu(this);
    auto* showAction = menu->addAction(QStringLiteral("Open Steer"));
    m_trayToggle = menu->addAction(QStringLiteral("Toggle Proxy"));
    menu->addSeparator();
    auto* quitAction = menu->addAction(QStringLiteral("Quit"));

    connect(showAction, &QAction::triggered, this, [this]() { showNormal(); raise(); activateWindow(); });
    connect(m_trayToggle, &QAction::triggered, this, &MainWindow::toggleEnabled);
    connect(quitAction, &QAction::triggered, qApp, &QApplication::quit);
    connect(m_tray, &QSystemTrayIcon::activated, this, [this](QSystemTrayIcon::ActivationReason r) {
        if (r == QSystemTrayIcon::Trigger) { showNormal(); raise(); activateWindow(); }
    });

    m_tray->setContextMenu(menu);
    m_tray->show();
    QApplication::setQuitOnLastWindowClosed(false);
}

void MainWindow::closeEvent(QCloseEvent* event) {
    if (m_tray && m_tray->isVisible()) {
        hide();
        event->ignore();
        return;
    }
    QMainWindow::closeEvent(event);
}

void MainWindow::refreshState() {
    QPointer<MainWindow> self(this);
    m_client->fetchState([self](const QJsonObject& resp, const QString& err) {
        if (!self) return;
        if (!err.isEmpty()) {
            self->m_statusLabel->setText(err);
            return;
        }
        if (!resp.value("ok").toBool()) {
            self->m_statusLabel->setText(resp.value("error").toString(QStringLiteral("steerd error")));
            return;
        }
        self->updateStatusUI(resp);
    });
}

void MainWindow::toggleEnabled() {
    QPointer<MainWindow> self(this);
    m_client->setEnabled(!m_enabled, [self](const QJsonObject& resp, const QString& err) {
        if (!self) return;
        if (!err.isEmpty() || !resp.value("ok").toBool()) {
            QMessageBox::warning(self, QStringLiteral("Steer"),
                                 err.isEmpty() ? resp.value("error").toString() : err);
            return;
        }
        self->refreshState();
    });
}

void MainWindow::applyConfig() {
    QPointer<MainWindow> self(this);
    m_client->applyDocument(m_configEditor->toPlainText(), m_revision,
                            [self](const QJsonObject& resp, const QString& err) {
        if (!self) return;
        if (!err.isEmpty() || !resp.value("ok").toBool()) {
            QMessageBox::warning(self, QStringLiteral("Apply Failed"),
                                 err.isEmpty() ? resp.value("error").toString() : err);
            return;
        }
        self->refreshState();
    });
}

void MainWindow::updateStatusUI(const QJsonObject& resp) {
    m_revision = resp.value("revision").toString();
    const auto payload = resp.value("payload").toObject();
    m_enabled = payload.value("main").toObject().value("enabled").toBool();
    m_statusLabel->setText(m_enabled ? QStringLiteral("Steer: Enabled") : QStringLiteral("Steer: Disabled"));
    m_toggleBtn->setText(m_enabled ? QStringLiteral("Disable") : QStringLiteral("Enable"));
    if (m_trayToggle) m_trayToggle->setText(m_enabled ? QStringLiteral("Disable Proxy") : QStringLiteral("Enable Proxy"));

    m_statusJson->setPlainText(QString::fromUtf8(
        QJsonDocument(resp.value("status").toObject()).toJson(QJsonDocument::Indented)));
    if (!payload.isEmpty()) {
        m_configEditor->setPlainText(QString::fromUtf8(
            QJsonDocument(payload).toJson(QJsonDocument::Indented)));
    }
}
