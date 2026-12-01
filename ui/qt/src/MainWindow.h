// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include "Charts.h"
#include "SteerClient.h"

#include <QCheckBox>
#include <QComboBox>
#include <QFrame>
#include <QJsonArray>
#include <QJsonObject>
#include <QLabel>
#include <QLineEdit>
#include <QListWidget>
#include <QMainWindow>
#include <QPlainTextEdit>
#include <QPushButton>
#include <QStackedWidget>
#include <QSystemTrayIcon>
#include <QTableWidget>
#include <QTimer>

class MainWindow : public QMainWindow {
    Q_OBJECT
public:
    explicit MainWindow(SteerClient* client, QWidget* parent = nullptr);

protected:
    void closeEvent(QCloseEvent* event) override;

private slots:
    void refreshState();
    void pollTelemetry();
    void refreshLogs();
    void toggleEnabled();
    void applyDraft();
    void discardDraft();

private:
    void buildUI();
    QWidget* buildOverviewPage();
    QWidget* buildNodesPage();
    QWidget* buildRulesPage();
    QWidget* buildConnectionsPage();
    QWidget* buildSettingsPage();
    void setupTray();
    void switchPage(int index);
    void markDirty();
    void syncIntentToViews();
    void syncBypassFromUI();
    void rebuildRulesTable();
    void rebuildConnectionsTable();
    void updateConnectionInspector(int row);
    void quickAddRuleFromSelectedConn(const QString& routeId);
    void updateStatusUI(const QJsonObject& resp);
    void updateTelemetryUI(const QJsonObject& snap);
    static QString formatBytes(quint64 bytes);
    static QString formatRate(double bytesPerSec);

    SteerClient* m_client = nullptr;
    QSystemTrayIcon* m_tray = nullptr;
    QAction* m_trayToggle = nullptr;
    QTimer* m_pollTimer = nullptr;

    bool m_enabled = false;
    bool m_dirty = false;
    bool m_syncing = false;
    QString m_revision;
    QJsonObject m_savedIntent;
    QJsonObject m_draftIntent;
    QJsonObject m_lastStatus;
    QJsonArray m_connections;
    quint64 m_prevDownBytes = 0;
    quint64 m_prevUpBytes = 0;
    bool m_hasPrevBytes = false;

    // Native chrome & navigation
    QListWidget* m_navList = nullptr;
    QStackedWidget* m_pages = nullptr;
    QLabel* m_topRateLabel = nullptr;
    QLabel* m_topStatusLabel = nullptr;
    QPushButton* m_toggleBtn = nullptr;
    QLabel* m_sidebarProxyTotal = nullptr;
    QLabel* m_sidebarBypassTotal = nullptr;

    // Pending changes bar
    QFrame* m_pendingBar = nullptr;
    QLabel* m_pendingLabel = nullptr;

    // Overview page
    QLabel* m_metricRate = nullptr;
    QLabel* m_metricTraffic = nullptr;
    QLabel* m_metricBypassPct = nullptr;
    QLabel* m_metricHealth = nullptr;
    QLabel* m_ratioSummary = nullptr;
    ThroughputChartWidget* m_throughputChart = nullptr;
    TrafficRatioWidget* m_ratioChart = nullptr;
    QTableWidget* m_overviewRoutesTable = nullptr;

    // Nodes & Outbounds page
    QTableWidget* m_routesTable = nullptr;
    QTableWidget* m_subsTable = nullptr;
    QTableWidget* m_nodesTable = nullptr;
    QTableWidget* m_wgTable = nullptr;

    // Rules & Bypass page
    QLineEdit* m_ruleSearch = nullptr;
    QTableWidget* m_rulesTable = nullptr;
    QComboBox* m_newRuleType = nullptr;
    QLineEdit* m_newRuleMatch = nullptr;
    QComboBox* m_newRuleRoute = nullptr;
    QCheckBox* m_bypassGeoIP = nullptr;
    QLineEdit* m_bypassIfaces = nullptr;
    QLineEdit* m_bypassSrcCIDRs = nullptr;
    QLineEdit* m_bypassDstCIDRs = nullptr;
    QLineEdit* m_bypassIPv6Suffixes = nullptr;
    QLineEdit* m_bypassPorts = nullptr;
    QLineEdit* m_bypassProxyOverride = nullptr;

    // Connections & Logs page
    QLineEdit* m_connSearch = nullptr;
    QTableWidget* m_connTable = nullptr;
    QLabel* m_inspHost = nullptr;
    QLabel* m_inspMeta = nullptr;
    QString m_selectedConnId;
    QString m_selectedConnHost;
    QPlainTextEdit* m_logsView = nullptr;

    // Network & Settings page
    QLabel* m_bootstrapSummary = nullptr;
    QTableWidget* m_dnsTable = nullptr;
    QTableWidget* m_localProxyTable = nullptr;
    QLineEdit* m_defaultIfaceEdit = nullptr;
    QLineEdit* m_infraDomainsEdit = nullptr;
    QPlainTextEdit* m_rawJsonEditor = nullptr;
};
