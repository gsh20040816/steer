// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include "SteerClient.h"

#include <QAction>
#include <QLabel>
#include <QMainWindow>
#include <QPlainTextEdit>
#include <QPushButton>
#include <QSystemTrayIcon>

class MainWindow : public QMainWindow {
    Q_OBJECT
public:
    explicit MainWindow(SteerClient* client, QWidget* parent = nullptr);

protected:
    void closeEvent(QCloseEvent* event) override;

private:
    void setupTray();
    void refreshState();
    void toggleEnabled();
    void applyConfig();
    void updateStatusUI(const QJsonObject& resp);

    SteerClient* m_client;
    QString m_revision;
    bool m_enabled = false;

    QLabel* m_statusLabel = nullptr;
    QPushButton* m_toggleBtn = nullptr;
    QPlainTextEdit* m_statusJson = nullptr;
    QPlainTextEdit* m_configEditor = nullptr;
    QSystemTrayIcon* m_tray = nullptr;
    QAction* m_trayToggle = nullptr;
};
