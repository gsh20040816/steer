// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include "Charts.h"
#include "SteerClient.h"

#include <QCheckBox>
#include <QComboBox>
#include <QFrame>
#include <QHash>
#include <QJsonArray>
#include <QJsonObject>
#include <QLabel>
#include <QLineEdit>
#include <QListWidget>
#include <QMainWindow>
#include <QPlainTextEdit>
#include <QPushButton>
#include <QSpinBox>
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
    void syncOverviewRoutesTable();
    bool applyOverviewSelectorCell(int row, int col, const QString& groupTag, const QString& routeId,
                                   const QString& fallbackText, const QHash<QString, QString>& nodeNames,
                                   const QHash<QString, QString>& wgNames);
    void syncBypassFromUI();
    void syncBootstrapFromUI();
    void syncMainSettingsFromUI();
    void setRawJsonText(const QString& text);
    void validateRawJson();
    void rebuildRulesTable();
    void rebuildConnectionsTable();
    void updateConnectionInspector(int row);
    void quickAddRuleFromSelectedConn(const QString& routeId);
    void updateStatusUI(const QJsonObject& resp);
    void updateTelemetryUI(const QJsonObject& snap);
    void clearTelemetryUI(bool daemonDisconnected, const QString& statusMsg = QString());

    QString generateUniqueId(const QString& prefix) const;
    QString firstEnabledDnsProfileId() const;
    QString firstEnabledRouteId(bool proxyOnly) const;
    QString routeDisplayName(const QJsonObject& route) const;
    QString formatValidationIssues(const QJsonObject& resp) const;

    void openRouteDialog(int routeIndex);
    void toggleRouteEnabled(int routeIndex);
    void deleteRoute(int routeIndex);
    void updateRouteActionButtons();

    void openRuleDialog(const QString& ruleId);
    void toggleRuleEnabled(const QString& ruleId);
    void deleteRule(const QString& ruleId);
    void moveRule(const QString& ruleId, int delta);
    void updateRuleActionButtons();

    void openDnsProfileDialog(const QString& dnsId);
    void toggleDnsProfileEnabled(const QString& dnsId);
    void deleteDnsProfile(const QString& dnsId);
    void updateDnsActionButtons();

    void openLocalProxyDialog(const QString& proxyId);
    void toggleLocalProxyEnabled(const QString& proxyId);
    void deleteLocalProxy(const QString& proxyId);
    void updateLocalProxyActionButtons();

    void openSubscriptionDialog(const QString& subId);
    void refreshSelectedSubscription();
    void deleteSubscription(const QString& subId);
    void updateSubscriptionActionButtons();
    void refreshSubscriptionNodes();
    void prunePolicyObjectsInDraft(const QString& subId);
    QJsonArray combinedNodesArray() const;

    void openRuleSetDialog(const QString& ruleSetId);
    void toggleRuleSetEnabled(const QString& ruleSetId);
    void deleteRuleSet(const QString& ruleSetId);
    void updateRuleSetActionButtons();

    void openDiffDialog();
    void testActiveRouteDelays();
    void refreshPendingDiff();

    static QString formatBytes(quint64 bytes);
    static QString formatRate(double bytesPerSec);

    SteerClient* m_client = nullptr;
    QSystemTrayIcon* m_tray = nullptr;
    QAction* m_trayToggle = nullptr;
    QTimer* m_pollTimer = nullptr;

    bool m_enabled = false;
    bool m_dirty = false;
    bool m_syncing = false;
    bool m_daemonConnected = false;
    bool m_rawJsonDirty = false;
    bool m_updatingRawJson = false;
    QString m_revision;
    QJsonObject m_savedIntent;
    QJsonObject m_draftIntent;
    QJsonObject m_lastStatus;
    QJsonObject m_proxies;
    QHash<QString, int> m_memberDelays;
    QJsonObject m_pendingDiff;
    QJsonArray m_connections;
    QJsonArray m_subscriptionNodes;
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
    QPushButton* m_applyBtn = nullptr;
    QPushButton* m_delayTestBtn = nullptr;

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
    QPushButton* m_routeEditBtn = nullptr;
    QPushButton* m_routeToggleBtn = nullptr;
    QPushButton* m_routeDeleteBtn = nullptr;
    QTableWidget* m_subsTable = nullptr;
    QPushButton* m_subEditBtn = nullptr;
    QPushButton* m_subRefreshBtn = nullptr;
    QPushButton* m_subDeleteBtn = nullptr;
    QTableWidget* m_nodesTable = nullptr;
    QTableWidget* m_wgTable = nullptr;

    // Rules & Bypass page
    QLineEdit* m_ruleSearch = nullptr;
    QTableWidget* m_rulesTable = nullptr;
    QComboBox* m_newRuleType = nullptr;
    QLineEdit* m_newRuleMatch = nullptr;
    QComboBox* m_newRuleRoute = nullptr;
    QPushButton* m_ruleEditBtn = nullptr;
    QPushButton* m_ruleToggleBtn = nullptr;
    QPushButton* m_ruleUpBtn = nullptr;
    QPushButton* m_ruleDownBtn = nullptr;
    QPushButton* m_ruleDeleteBtn = nullptr;
    QTableWidget* m_ruleSetsTable = nullptr;
    QPushButton* m_rsEditBtn = nullptr;
    QPushButton* m_rsToggleBtn = nullptr;
    QPushButton* m_rsDeleteBtn = nullptr;
    QCheckBox* m_bypassGeoIP = nullptr;
    QLineEdit* m_bypassIfaces = nullptr;
    QLineEdit* m_bypassSrcCIDRs = nullptr;
    QLineEdit* m_bypassDstCIDRs = nullptr;
    QLineEdit* m_bypassIPv6Suffixes = nullptr;
    QLineEdit* m_bypassPorts = nullptr;
    QLineEdit* m_bypassPortRanges = nullptr;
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
    QComboBox* m_bootProtoCombo = nullptr;
    QLineEdit* m_bootServerEdit = nullptr;
    QSpinBox* m_bootPortSpin = nullptr;
    QComboBox* m_bootStrategyCombo = nullptr;
    QTableWidget* m_dnsTable = nullptr;
    QPushButton* m_dnsEditBtn = nullptr;
    QPushButton* m_dnsToggleBtn = nullptr;
    QPushButton* m_dnsDeleteBtn = nullptr;
    QTableWidget* m_localProxyTable = nullptr;
    QPushButton* m_lpEditBtn = nullptr;
    QPushButton* m_lpToggleBtn = nullptr;
    QPushButton* m_lpDeleteBtn = nullptr;
    QComboBox* m_logLevelCombo = nullptr;
    QLineEdit* m_defaultIfaceEdit = nullptr;
    QSpinBox* m_dnsCacheCapSpin = nullptr;
    QCheckBox* m_dnsCachePersistCheck = nullptr;
    QCheckBox* m_dnsOptimisticCheck = nullptr;
    QLineEdit* m_probeDirectEdit = nullptr;
    QLineEdit* m_probeProxyEdit = nullptr;
    QLineEdit* m_speedtestProxyEdit = nullptr;
    QLineEdit* m_infraDomainsEdit = nullptr;
    QLabel* m_rawJsonStatusLabel = nullptr;
    QPlainTextEdit* m_rawJsonEditor = nullptr;
};
