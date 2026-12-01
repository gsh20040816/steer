// SPDX-License-Identifier: GPL-3.0-or-later
#include "MainWindow.h"

#include <QApplication>
#include <QCloseEvent>
#include <QDialog>
#include <QDialogButtonBox>
#include <QFontDatabase>
#include <QFormLayout>
#include <QGridLayout>
#include <QGroupBox>
#include <QHBoxLayout>
#include <QHeaderView>
#include <QIcon>
#include <QJsonDocument>
#include <QMenu>
#include <QMessageBox>
#include <QPointer>
#include <QSplitter>
#include <QStatusBar>
#include <QStyle>
#include <QTabWidget>
#include <QToolBar>
#include <QUrl>
#include <QVBoxLayout>

namespace {
QFrame* makePanel(QWidget* parent = nullptr) {
    auto* f = new QFrame(parent);
    f->setFrameShape(QFrame::StyledPanel);
    f->setFrameShadow(QFrame::Plain);
    f->setAutoFillBackground(true);
    return f;
}

void setMuted(QLabel* label) {
    QPalette p = label->palette();
    p.setColor(QPalette::WindowText, p.color(QPalette::PlaceholderText));
    label->setPalette(p);
}

void setMono(QWidget* w) {
    w->setFont(QFontDatabase::systemFont(QFontDatabase::FixedFont));
}

QTableWidget* makeTable(const QStringList& headers, QWidget* parent = nullptr) {
    auto* t = new QTableWidget(0, headers.size(), parent);
    t->setHorizontalHeaderLabels(headers);
    t->verticalHeader()->setVisible(false);
    t->setEditTriggers(QAbstractItemView::NoEditTriggers);
    t->setSelectionBehavior(QAbstractItemView::SelectRows);
    t->setSelectionMode(QAbstractItemView::SingleSelection);
    t->setAlternatingRowColors(true);
    t->horizontalHeader()->setStretchLastSection(true);
    t->horizontalHeader()->setHighlightSections(false);
    return t;
}

QStringList splitCSV(const QString& text) {
    QStringList out;
    for (const auto& part : text.split(',', Qt::SkipEmptyParts)) {
        const auto s = part.trimmed();
        if (!s.isEmpty()) out.append(s);
    }
    return out;
}

QString joinJsonArray(const QJsonArray& arr) {
    QStringList parts;
    for (const auto& v : arr) {
        if (v.isString()) parts.append(v.toString());
        else if (v.isDouble()) parts.append(QString::number(v.toInt()));
    }
    return parts.join(QStringLiteral(", "));
}
} // namespace

MainWindow::MainWindow(SteerClient* client, QWidget* parent)
    : QMainWindow(parent), m_client(client) {
    setWindowTitle(QStringLiteral("Steer"));
    resize(1060, 700);
    setMinimumSize(860, 580);

    buildUI();
    setupTray();

    m_pollTimer = new QTimer(this);
    m_pollTimer->setInterval(2000);
    connect(m_pollTimer, &QTimer::timeout, this, &MainWindow::pollTelemetry);
    m_pollTimer->start();

    refreshState();
    pollTelemetry();
}

void MainWindow::buildUI() {
    // Native QToolBar (integrates directly with KDE Breeze)
    auto* toolbar = addToolBar(QStringLiteral("Steer"));
    toolbar->setMovable(false);
    toolbar->setFloatable(false);
    toolbar->setToolButtonStyle(Qt::ToolButtonTextBesideIcon);

    auto* titleLabel = new QLabel(QStringLiteral("  Steer  "), toolbar);
    QFont titleFont = titleLabel->font();
    titleFont.setBold(true);
    titleLabel->setFont(titleFont);
    toolbar->addWidget(titleLabel);

    auto* spacer = new QWidget(toolbar);
    spacer->setSizePolicy(QSizePolicy::Expanding, QSizePolicy::Preferred);
    toolbar->addWidget(spacer);

    m_topRateLabel = new QLabel(QStringLiteral("↓ 0 B/s  ↑ 0 B/s  "), toolbar);
    setMono(m_topRateLabel);
    setMuted(m_topRateLabel);
    toolbar->addWidget(m_topRateLabel);

    m_topStatusLabel = new QLabel(QStringLiteral("连接中...  "), toolbar);
    toolbar->addWidget(m_topStatusLabel);

    m_toggleBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("media-playback-start")), QStringLiteral("启用"), toolbar);
    toolbar->addWidget(m_toggleBtn);

    auto* refreshAction = toolbar->addAction(
        QIcon::fromTheme(QStringLiteral("view-refresh"), style()->standardIcon(QStyle::SP_BrowserReload)),
        QStringLiteral("刷新"));
    connect(refreshAction, &QAction::triggered, this, &MainWindow::refreshState);

    // Central widget: native sidebar QListWidget + QStackedWidget + pending bar
    auto* root = new QWidget(this);
    auto* rootLayout = new QVBoxLayout(root);
    rootLayout->setContentsMargins(0, 0, 0, 0);
    rootLayout->setSpacing(0);

    auto* body = new QSplitter(Qt::Horizontal, root);
    body->setChildrenCollapsible(false);

    // Left Navigation Rail (native Breeze QListWidget)
    auto* sideWrap = new QWidget(body);
    sideWrap->setMinimumWidth(180);
    sideWrap->setMaximumWidth(230);
    auto* sideLayout = new QVBoxLayout(sideWrap);
    sideLayout->setContentsMargins(6, 8, 6, 8);
    sideLayout->setSpacing(6);

    m_navList = new QListWidget(sideWrap);
    m_navList->setFrameShape(QFrame::NoFrame);
    m_navList->setIconSize(QSize(18, 18));
    m_navList->setSpacing(2);
    struct NavDef { const char* title; const char* icon; QStyle::StandardPixmap fallback; };
    const NavDef navDefs[] = {
        {"概览与统计", "utilities-system-monitor", QStyle::SP_ComputerIcon},
        {"节点与出口", "network-server", QStyle::SP_DriveNetIcon},
        {"规则与旁路", "security-high", QStyle::SP_FileDialogListView},
        {"连接与日志", "network-transmit-receive", QStyle::SP_FileDialogDetailedView},
        {"网络与设置", "configure", QStyle::SP_FileDialogInfoView},
    };
    for (const auto& def : navDefs) {
        auto* item = new QListWidgetItem(
            QIcon::fromTheme(QString::fromUtf8(def.icon), style()->standardIcon(def.fallback)),
            QString::fromUtf8(def.title), m_navList);
        item->setSizeHint(QSize(0, 34));
    }
    connect(m_navList, &QListWidget::currentRowChanged, this, &MainWindow::switchPage);
    sideLayout->addWidget(m_navList, 1);

    auto* footer = makePanel(sideWrap);
    auto* fl = new QVBoxLayout(footer);
    fl->setContentsMargins(8, 6, 8, 6);
    fl->setSpacing(2);
    m_sidebarProxyTotal = new QLabel(QStringLiteral("代理流量: 0 B"), footer);
    m_sidebarBypassTotal = new QLabel(QStringLiteral("内核旁路: 0 B"), footer);
    setMuted(m_sidebarProxyTotal);
    setMuted(m_sidebarBypassTotal);
    fl->addWidget(m_sidebarProxyTotal);
    fl->addWidget(m_sidebarBypassTotal);
    sideLayout->addWidget(footer);

    body->addWidget(sideWrap);

    m_pages = new QStackedWidget(body);
    m_pages->addWidget(buildOverviewPage());
    m_pages->addWidget(buildNodesPage());
    m_pages->addWidget(buildRulesPage());
    m_pages->addWidget(buildConnectionsPage());
    m_pages->addWidget(buildSettingsPage());
    body->addWidget(m_pages);
    body->setStretchFactor(0, 0);
    body->setStretchFactor(1, 1);

    rootLayout->addWidget(body, 1);

    // Pending changes bar (native StyledPanel, hidden until dirty)
    m_pendingBar = makePanel(root);
    m_pendingBar->setVisible(false);
    auto* pendingLayout = new QHBoxLayout(m_pendingBar);
    pendingLayout->setContentsMargins(12, 6, 12, 6);
    m_pendingLabel = new QLabel(QStringLiteral("有未应用的配置更改"), m_pendingBar);
    auto* discardBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("edit-undo")), QStringLiteral("放弃更改"), m_pendingBar);
    auto* applyBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("dialog-ok-apply")), QStringLiteral("校验并应用"), m_pendingBar);
    pendingLayout->addWidget(m_pendingLabel, 1);
    pendingLayout->addWidget(discardBtn);
    pendingLayout->addWidget(applyBtn);
    rootLayout->addWidget(m_pendingBar);

    setCentralWidget(root);
    statusBar()->showMessage(QStringLiteral("steerd · 原生 Qt6"));

    connect(m_toggleBtn, &QPushButton::clicked, this, &MainWindow::toggleEnabled);
    connect(discardBtn, &QPushButton::clicked, this, &MainWindow::discardDraft);
    connect(applyBtn, &QPushButton::clicked, this, &MainWindow::applyDraft);

    m_navList->setCurrentRow(0);
}

QWidget* MainWindow::buildOverviewPage() {
    auto* page = new QWidget();
    auto* layout = new QVBoxLayout(page);
    layout->setContentsMargins(16, 12, 16, 12);
    layout->setSpacing(12);

    // 4-cell metrics panel
    auto* metricsPanel = makePanel(page);
    auto* metricsGrid = new QGridLayout(metricsPanel);
    metricsGrid->setContentsMargins(14, 10, 14, 10);
    auto addMetric = [&](int col, const QString& caption, QLabel*& valueLabel) {
        auto* cap = new QLabel(caption, metricsPanel);
        setMuted(cap);
        valueLabel = new QLabel(QStringLiteral("—"), metricsPanel);
        QFont f = QFontDatabase::systemFont(QFontDatabase::FixedFont);
        f.setBold(true);
        f.setPointSize(f.pointSize() + 1);
        valueLabel->setFont(f);
        metricsGrid->addWidget(cap, 0, col);
        metricsGrid->addWidget(valueLabel, 1, col);
    };
    addMetric(0, QStringLiteral("实时代理速率"), m_metricRate);
    addMetric(1, QStringLiteral("累计代理 / 旁路流量"), m_metricTraffic);
    addMetric(2, QStringLiteral("内核 0x2024 旁路占比"), m_metricBypassPct);
    addMetric(3, QStringLiteral("运行态健康"), m_metricHealth);
    layout->addWidget(metricsPanel);

    // Throughput Chart GroupBox
    auto* chartBox = new QGroupBox(QStringLiteral("实时代理吞吐（60 秒滑动窗）与内核旁路占比"), page);
    auto* chartLayout = new QVBoxLayout(chartBox);
    auto* chartHdr = new QHBoxLayout();
    m_ratioSummary = new QLabel(QStringLiteral("内核 0x2024 旁路 0 B · 代理隧道 0 B"), chartBox);
    setMuted(m_ratioSummary);
    auto* probeDirectBtn = new QPushButton(QStringLiteral("直连探测"), chartBox);
    auto* probeProxyBtn = new QPushButton(QStringLiteral("代理探测"), chartBox);
    chartHdr->addWidget(m_ratioSummary, 1);
    chartHdr->addWidget(probeDirectBtn);
    chartHdr->addWidget(probeProxyBtn);
    chartLayout->addLayout(chartHdr);

    m_throughputChart = new ThroughputChartWidget(chartBox);
    chartLayout->addWidget(m_throughputChart);
    m_ratioChart = new TrafficRatioWidget(chartBox);
    chartLayout->addWidget(m_ratioChart);
    layout->addWidget(chartBox);

    connect(probeDirectBtn, &QPushButton::clicked, this, [this]() {
        m_client->runProbe(QStringLiteral("direct"), [this](const QJsonObject& r, const QString& e) {
            QMessageBox::information(this, QStringLiteral("直连探测"),
                e.isEmpty() ? QString::fromUtf8(QJsonDocument(r).toJson(QJsonDocument::Indented)) : e);
        });
    });
    connect(probeProxyBtn, &QPushButton::clicked, this, [this]() {
        m_client->runProbe(QStringLiteral("proxy"), [this](const QJsonObject& r, const QString& e) {
            QMessageBox::information(this, QStringLiteral("代理探测"),
                e.isEmpty() ? QString::fromUtf8(QJsonDocument(r).toJson(QJsonDocument::Indented)) : e);
        });
    });

    auto* routesBox = new QGroupBox(QStringLiteral("活跃路由组"), page);
    auto* rbl = new QVBoxLayout(routesBox);
    m_overviewRoutesTable = makeTable(
        {QStringLiteral("路由"), QStringLiteral("模式"), QStringLiteral("主出口 / 序列"), QStringLiteral("UDP 出口"), QStringLiteral("状态")}, routesBox);
    rbl->addWidget(m_overviewRoutesTable);
    layout->addWidget(routesBox, 1);

    return page;
}

QWidget* MainWindow::buildNodesPage() {
    auto* page = new QWidget();
    auto* layout = new QVBoxLayout(page);
    layout->setContentsMargins(16, 12, 16, 12);

    auto* tabs = new QTabWidget(page);
    tabs->setDocumentMode(true);

    m_routesTable = makeTable(
        {QStringLiteral("路由名称"), QStringLiteral("类型"), QStringLiteral("主节点"), QStringLiteral("UDP 节点"), QStringLiteral("链式 Detour")}, tabs);
    m_routesTable->setToolTip(QStringLiteral("双击单节点路由可修改主节点、UDP 独立节点与前置路由"));
    connect(m_routesTable, &QTableWidget::cellDoubleClicked, this, [this](int row, int) {
        QJsonArray routes = m_draftIntent.value("routes").toArray();
        if (row < 0 || row >= routes.size()) return;
        QJsonObject route = routes[row].toObject();
        if (route.value("kind").toString() != QStringLiteral("single")) return;

        QDialog dlg(this);
        dlg.setWindowTitle(QStringLiteral("编辑路由 — %1").arg(route.value("name").toString(route.value("id").toString())));
        auto* form = new QFormLayout(&dlg);

        auto* nodeCombo = new QComboBox(&dlg);
        auto* udpCombo = new QComboBox(&dlg);
        udpCombo->addItem(QStringLiteral("同主节点（默认）"), QString());
        for (const auto& nv : m_draftIntent.value("nodes").toArray()) {
            const auto n = nv.toObject();
            const QString nid = n.value("id").toString();
            const QString nname = n.value("name").toString(nid);
            nodeCombo->addItem(nname, nid);
            udpCombo->addItem(nname, nid);
        }
        const int curNode = nodeCombo->findData(route.value("node").toString());
        if (curNode >= 0) nodeCombo->setCurrentIndex(curNode);
        const int curUdp = udpCombo->findData(route.value("udp_node").toString());
        if (curUdp >= 0) udpCombo->setCurrentIndex(curUdp);

        auto* detourCombo = new QComboBox(&dlg);
        detourCombo->addItem(QStringLiteral("直连（无前置）"), QString());
        const QString selfID = route.value("id").toString();
        for (const auto& rv : routes) {
            const auto r = rv.toObject();
            const QString rid = r.value("id").toString();
            if (rid == selfID || r.value("kind").toString() != QStringLiteral("single")) continue;
            detourCombo->addItem(r.value("name").toString(rid), rid);
        }
        const int curDetour = detourCombo->findData(route.value("detour").toString());
        if (curDetour >= 0) detourCombo->setCurrentIndex(curDetour);

        form->addRow(QStringLiteral("主节点："), nodeCombo);
        form->addRow(QStringLiteral("UDP 独立节点："), udpCombo);
        form->addRow(QStringLiteral("前置路由："), detourCombo);

        auto* buttons = new QDialogButtonBox(QDialogButtonBox::Ok | QDialogButtonBox::Cancel, &dlg);
        connect(buttons, &QDialogButtonBox::accepted, &dlg, &QDialog::accept);
        connect(buttons, &QDialogButtonBox::rejected, &dlg, &QDialog::reject);
        form->addRow(buttons);

        if (dlg.exec() == QDialog::Accepted) {
            route.insert("node", nodeCombo->currentData().toString());
            const QString newUdp = udpCombo->currentData().toString();
            if (newUdp.isEmpty()) route.remove("udp_node");
            else route.insert("udp_node", newUdp);
            const QString newDetour = detourCombo->currentData().toString();
            if (newDetour.isEmpty()) route.remove("detour");
            else route.insert("detour", newDetour);
            routes[row] = route;
            m_draftIntent.insert("routes", routes);
            markDirty();
            syncIntentToViews();
        }
    });
    tabs->addTab(m_routesTable, QStringLiteral("路由组"));

    auto* subNodeSplit = new QSplitter(Qt::Vertical, tabs);
    m_subsTable = makeTable({QStringLiteral("订阅名称"), QStringLiteral("主机"), QStringLiteral("更新周期"), QStringLiteral("启用")}, subNodeSplit);
    m_nodesTable = makeTable({QStringLiteral("节点名称"), QStringLiteral("协议"), QStringLiteral("服务器"), QStringLiteral("来源订阅"), QStringLiteral("状态")}, subNodeSplit);
    subNodeSplit->addWidget(m_subsTable);
    subNodeSplit->addWidget(m_nodesTable);
    subNodeSplit->setStretchFactor(0, 1);
    subNodeSplit->setStretchFactor(1, 2);
    tabs->addTab(subNodeSplit, QStringLiteral("订阅与节点"));

    m_wgTable = makeTable({QStringLiteral("隧道名称"), QStringLiteral("接口"), QStringLiteral("本地地址"), QStringLiteral("Peer 数量")}, tabs);
    tabs->addTab(m_wgTable, QStringLiteral("WireGuard 隧道"));

    layout->addWidget(tabs, 1);
    return page;
}

QWidget* MainWindow::buildRulesPage() {
    auto* page = new QWidget();
    auto* layout = new QVBoxLayout(page);
    layout->setContentsMargins(16, 12, 16, 12);

    auto* tabs = new QTabWidget(page);
    tabs->setDocumentMode(true);

    // Tab 1: Routing Rules
    auto* rulesTab = new QWidget(tabs);
    auto* rl = new QVBoxLayout(rulesTab);
    rl->setContentsMargins(0, 8, 0, 0);
    rl->setSpacing(8);

    auto* bar = new QHBoxLayout();
    m_ruleSearch = new QLineEdit(rulesTab);
    m_ruleSearch->setPlaceholderText(QStringLiteral("搜索域名、IP、路由或 DNS 方案..."));
    m_ruleSearch->setClearButtonEnabled(true);
    connect(m_ruleSearch, &QLineEdit::textChanged, this, &MainWindow::rebuildRulesTable);

    m_newRuleType = new QComboBox(rulesTab);
    m_newRuleType->addItems({QStringLiteral("domain_suffix"), QStringLiteral("ip_cidr")});
    m_newRuleMatch = new QLineEdit(rulesTab);
    m_newRuleMatch->setPlaceholderText(QStringLiteral("新增规则值（如 dmm.co.jp）"));
    m_newRuleRoute = new QComboBox(rulesTab);
    m_newRuleRoute->addItems({QStringLiteral("default"), QStringLiteral("direct")});
    auto* addRuleBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("list-add")), QStringLiteral("添加"), rulesTab);
    connect(addRuleBtn, &QPushButton::clicked, this, [this]() {
        const auto match = m_newRuleMatch->text().trimmed();
        if (match.isEmpty()) return;
        QJsonArray rules = m_draftIntent.value("rules").toArray();
        QJsonObject r;
        r.insert("id", QStringLiteral("rule-%1").arg(rules.size() + 1));
        r.insert("enabled", true);
        const QString selectedRoute = m_newRuleRoute->currentData().toString();
        r.insert("route", selectedRoute.isEmpty() ? m_newRuleRoute->currentText() : selectedRoute);
        if (m_newRuleType->currentText() == "ip_cidr") {
            r.insert("ip_match", QJsonArray{match});
        } else {
            r.insert("domain_match", QJsonArray{QStringLiteral("domain_suffix:") + match});
        }
        rules.prepend(r);
        m_draftIntent.insert("rules", rules);
        m_newRuleMatch->clear();
        rebuildRulesTable();
        markDirty();
    });

    bar->addWidget(m_ruleSearch, 1);
    bar->addWidget(m_newRuleType);
    bar->addWidget(m_newRuleMatch, 1);
    bar->addWidget(m_newRuleRoute);
    bar->addWidget(addRuleBtn);
    rl->addLayout(bar);

    m_rulesTable = makeTable({QStringLiteral("规则名称"), QStringLiteral("匹配条件"), QStringLiteral("目标路由"), QStringLiteral("DNS 方案"), QStringLiteral("启用")}, rulesTab);
    rl->addWidget(m_rulesTable, 1);
    tabs->addTab(rulesTab, QStringLiteral("分流规则"));

    // Tab 2: Kernel 0x2024 Bypass
    auto* bypassTab = new QWidget(tabs);
    auto* bl = new QVBoxLayout(bypassTab);
    bl->setContentsMargins(0, 8, 0, 0);
    auto* bypassBox = new QGroupBox(QStringLiteral("内核 0x2024 静态旁路（绕过 sing-box，零用户态拷贝）"), bypassTab);
    auto* form = new QFormLayout(bypassBox);
    form->setSpacing(10);

    m_bypassGeoIP = new QCheckBox(QStringLiteral("启用国内 GeoIP（IPv4 + IPv6）内核直连"), bypassBox);
    m_bypassIfaces = new QLineEdit(bypassBox);
    m_bypassIfaces->setPlaceholderText(QStringLiteral("逗号分隔，如 br-qb, br-docker6"));
    m_bypassSrcCIDRs = new QLineEdit(bypassBox);
    m_bypassSrcCIDRs->setPlaceholderText(QStringLiteral("源网段 CIDR，逗号分隔"));
    m_bypassDstCIDRs = new QLineEdit(bypassBox);
    m_bypassDstCIDRs->setPlaceholderText(QStringLiteral("目标网段 CIDR，逗号分隔"));
    m_bypassIPv6Suffixes = new QLineEdit(bypassBox);
    m_bypassIPv6Suffixes->setPlaceholderText(QStringLiteral("IPv6 EUI-64 后缀，如 ::42:acff:fe11:10"));
    m_bypassPorts = new QLineEdit(bypassBox);
    m_bypassPorts->setPlaceholderText(QStringLiteral("旁路端口，如 6881, 51413"));
    m_bypassProxyOverride = new QLineEdit(bypassBox);
    m_bypassProxyOverride->setPlaceholderText(QStringLiteral("强制走代理覆盖 IP（优先级高于 GeoIP）"));

    form->addRow(QStringLiteral("GeoIP CN 旁路:"), m_bypassGeoIP);
    form->addRow(QStringLiteral("旁路接口:"), m_bypassIfaces);
    form->addRow(QStringLiteral("源 CIDR:"), m_bypassSrcCIDRs);
    form->addRow(QStringLiteral("目标 CIDR:"), m_bypassDstCIDRs);
    form->addRow(QStringLiteral("IPv6 后缀:"), m_bypassIPv6Suffixes);
    form->addRow(QStringLiteral("旁路端口:"), m_bypassPorts);
    form->addRow(QStringLiteral("强制代理覆盖 IP:"), m_bypassProxyOverride);

    auto wireBypass = [this]() { syncBypassFromUI(); };
    connect(m_bypassGeoIP, &QCheckBox::toggled, this, wireBypass);
    for (auto* edit : {m_bypassIfaces, m_bypassSrcCIDRs, m_bypassDstCIDRs, m_bypassIPv6Suffixes, m_bypassPorts, m_bypassProxyOverride}) {
        connect(edit, &QLineEdit::textEdited, this, wireBypass);
    }

    bl->addWidget(bypassBox);
    bl->addStretch(1);
    tabs->addTab(bypassTab, QStringLiteral("内核 0x2024 旁路"));

    layout->addWidget(tabs, 1);
    return page;
}

QWidget* MainWindow::buildConnectionsPage() {
    auto* page = new QWidget();
    auto* layout = new QVBoxLayout(page);
    layout->setContentsMargins(16, 12, 16, 12);

    auto* tabs = new QTabWidget(page);
    tabs->setDocumentMode(true);

    // Tab 1: Live Connections + Inspector
    auto* connTab = new QWidget(tabs);
    auto* cl = new QVBoxLayout(connTab);
    cl->setContentsMargins(0, 8, 0, 0);
    cl->setSpacing(8);

    auto* bar = new QHBoxLayout();
    m_connSearch = new QLineEdit(connTab);
    m_connSearch->setPlaceholderText(QStringLiteral("过滤目标域名、来源 IP、规则或出口节点..."));
    m_connSearch->setClearButtonEnabled(true);
    connect(m_connSearch, &QLineEdit::textChanged, this, &MainWindow::rebuildConnectionsTable);
    auto* closeAllBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("process-stop")), QStringLiteral("断开全部"), connTab);
    connect(closeAllBtn, &QPushButton::clicked, this, [this]() {
        m_client->closeConnection({}, [this](const QJsonObject&, const QString&) { pollTelemetry(); });
    });
    bar->addWidget(m_connSearch, 1);
    bar->addWidget(closeAllBtn);
    cl->addLayout(bar);

    auto* split = new QSplitter(Qt::Horizontal, connTab);
    m_connTable = makeTable({QStringLiteral("目标地址"), QStringLiteral("协议"), QStringLiteral("来源"), QStringLiteral("出口链路"), QStringLiteral("下载 / 上传")}, split);
    connect(m_connTable, &QTableWidget::currentCellChanged, this, [this](int row, int, int, int) {
        updateConnectionInspector(row);
    });

    auto* inspector = new QGroupBox(QStringLiteral("连接详情"), split);
    inspector->setMinimumWidth(240);
    auto* il = new QVBoxLayout(inspector);
    il->setSpacing(8);
    m_inspHost = new QLabel(QStringLiteral("选择左侧连接查看详情"), inspector);
    setMono(m_inspHost);
    m_inspHost->setWordWrap(true);
    m_inspMeta = new QLabel(QStringLiteral(""), inspector);
    setMuted(m_inspMeta);
    m_inspMeta->setWordWrap(true);

    auto* btnDirect = new QPushButton(QStringLiteral("加入直连规则"), inspector);
    auto* btnDefault = new QPushButton(QStringLiteral("加入默认代理"), inspector);
    auto* btnClose = new QPushButton(QIcon::fromTheme(QStringLiteral("window-close")), QStringLiteral("断开此连接"), inspector);

    connect(btnDirect, &QPushButton::clicked, this, [this]() { quickAddRuleFromSelectedConn(QStringLiteral("direct")); });
    connect(btnDefault, &QPushButton::clicked, this, [this]() { quickAddRuleFromSelectedConn(QStringLiteral("default")); });
    connect(btnClose, &QPushButton::clicked, this, [this]() {
        if (m_selectedConnId.isEmpty()) return;
        m_client->closeConnection(m_selectedConnId, [this](const QJsonObject&, const QString&) { pollTelemetry(); });
    });

    il->addWidget(m_inspHost);
    il->addWidget(m_inspMeta);
    il->addStretch(1);
    il->addWidget(btnDirect);
    il->addWidget(btnDefault);
    il->addWidget(btnClose);

    split->addWidget(m_connTable);
    split->addWidget(inspector);
    split->setStretchFactor(0, 3);
    split->setStretchFactor(1, 1);
    cl->addWidget(split, 1);
    tabs->addTab(connTab, QStringLiteral("实时连接"));

    // Tab 2: Live Logs
    auto* logsTab = new QWidget(tabs);
    auto* ll = new QVBoxLayout(logsTab);
    ll->setContentsMargins(0, 8, 0, 0);
    auto* logBar = new QHBoxLayout();
    auto* refreshLogBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("view-refresh")), QStringLiteral("刷新日志"), logsTab);
    connect(refreshLogBtn, &QPushButton::clicked, this, &MainWindow::refreshLogs);
    logBar->addStretch(1);
    logBar->addWidget(refreshLogBtn);
    ll->addLayout(logBar);
    m_logsView = new QPlainTextEdit(logsTab);
    m_logsView->setReadOnly(true);
    setMono(m_logsView);
    ll->addWidget(m_logsView, 1);
    tabs->addTab(logsTab, QStringLiteral("实时日志"));

    layout->addWidget(tabs, 1);
    return page;
}

QWidget* MainWindow::buildSettingsPage() {
    auto* page = new QWidget();
    auto* layout = new QVBoxLayout(page);
    layout->setContentsMargins(16, 12, 16, 12);

    auto* tabs = new QTabWidget(page);
    tabs->setDocumentMode(true);

    // DNS & Local Proxies
    auto* netTab = new QWidget(tabs);
    auto* nl = new QVBoxLayout(netTab);
    nl->setContentsMargins(0, 8, 0, 0);
    nl->setSpacing(10);

    auto* bootPanel = makePanel(netTab);
    auto* bootLayout = new QVBoxLayout(bootPanel);
    m_bootstrapSummary = new QLabel(QStringLiteral("Bootstrap DNS: —"), bootPanel);
    setMono(m_bootstrapSummary);
    bootLayout->addWidget(m_bootstrapSummary);
    nl->addWidget(bootPanel);

    m_dnsTable = makeTable({QStringLiteral("DNS 方案"), QStringLiteral("协议"), QStringLiteral("服务器"), QStringLiteral("地址策略")}, netTab);
    m_localProxyTable = makeTable({QStringLiteral("本地入站"), QStringLiteral("协议"), QStringLiteral("监听地址"), QStringLiteral("端口"), QStringLiteral("启用")}, netTab);
    nl->addWidget(m_dnsTable, 1);
    nl->addWidget(m_localProxyTable, 1);
    tabs->addTab(netTab, QStringLiteral("DNS 与本地入站"));

    // System & Raw JSON
    auto* sysTab = new QWidget(tabs);
    auto* sl = new QVBoxLayout(sysTab);
    sl->setContentsMargins(0, 8, 0, 0);
    sl->setSpacing(10);

    auto* sysBox = new QGroupBox(QStringLiteral("系统参数"), sysTab);
    auto* form = new QFormLayout(sysBox);
    m_defaultIfaceEdit = new QLineEdit(sysBox);
    m_infraDomainsEdit = new QLineEdit(sysBox);
    form->addRow(QStringLiteral("默认出口接口:"), m_defaultIfaceEdit);
    form->addRow(QStringLiteral("基础设施直连域名:"), m_infraDomainsEdit);
    connect(m_defaultIfaceEdit, &QLineEdit::textEdited, this, [this](const QString& s) {
        auto mainObj = m_draftIntent.value("main").toObject();
        mainObj.insert("default_interface", s.trimmed());
        m_draftIntent.insert("main", mainObj);
        markDirty();
    });
    connect(m_infraDomainsEdit, &QLineEdit::textEdited, this, [this](const QString& s) {
        auto mainObj = m_draftIntent.value("main").toObject();
        mainObj.insert("infra_domains", QJsonArray::fromStringList(splitCSV(s)));
        m_draftIntent.insert("main", mainObj);
        markDirty();
    });
    sl->addWidget(sysBox);

    m_rawJsonEditor = new QPlainTextEdit(sysTab);
    setMono(m_rawJsonEditor);
    sl->addWidget(m_rawJsonEditor, 1);
    auto* applyRawBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("dialog-ok-apply")), QStringLiteral("应用原始 JSON"), sysTab);
    connect(applyRawBtn, &QPushButton::clicked, this, [this]() {
        QJsonParseError err{};
        const auto doc = QJsonDocument::fromJson(m_rawJsonEditor->toPlainText().toUtf8(), &err);
        if (err.error != QJsonParseError::NoError || !doc.isObject()) {
            QMessageBox::warning(this, QStringLiteral("JSON 语法错误"), err.errorString());
            return;
        }
        m_draftIntent = doc.object();
        markDirty();
        applyDraft();
    });
    sl->addWidget(applyRawBtn, 0, Qt::AlignRight);
    tabs->addTab(sysTab, QStringLiteral("系统与原始配置"));

    layout->addWidget(tabs, 1);
    return page;
}

void MainWindow::setupTray() {
    if (!QSystemTrayIcon::isSystemTrayAvailable()) return;
    m_tray = new QSystemTrayIcon(QIcon::fromTheme(QStringLiteral("network-vpn"), style()->standardIcon(QStyle::SP_DriveNetIcon)), this);
    auto* menu = new QMenu(this);
    auto* showAction = menu->addAction(QStringLiteral("打开 Steer"));
    m_trayToggle = menu->addAction(QStringLiteral("切换透明代理"));
    menu->addSeparator();
    auto* quitAction = menu->addAction(QStringLiteral("退出"));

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

void MainWindow::switchPage(int index) {
    if (index < 0 || index >= m_pages->count()) return;
    m_pages->setCurrentIndex(index);
    if (index == 3) refreshLogs();
}

void MainWindow::markDirty() {
    if (m_syncing) return;
    m_dirty = true;
    m_pendingBar->setVisible(true);
    m_pendingLabel->setText(QStringLiteral("有未应用的配置更改 — 正在校验..."));
    const QString doc = QString::fromUtf8(QJsonDocument(m_draftIntent).toJson(QJsonDocument::Indented));
    m_rawJsonEditor->setPlainText(doc);
    QPointer<MainWindow> self(this);
    m_client->validateDocument(doc, [self](const QJsonObject& resp, const QString& err) {
        if (!self || !self->m_dirty) return;
        if (!err.isEmpty()) {
            self->m_pendingLabel->setText(QStringLiteral("离线编辑模式（连接 steerd 后可校验应用）"));
            return;
        }
        const auto val = resp.value("validation").toObject();
        const int errs = val.value("errors").toArray().size();
        const int warns = val.value("warnings").toArray().size();
        if (resp.value("ok").toBool()) {
            self->m_pendingLabel->setText(QStringLiteral("校验通过（%1 条告警）— 点击「校验并应用」生效").arg(warns));
        } else {
            self->m_pendingLabel->setText(QStringLiteral("校验未通过（%1 个错误，%2 条告警）").arg(errs).arg(warns));
        }
    });
}

void MainWindow::discardDraft() {
    m_draftIntent = m_savedIntent;
    m_dirty = false;
    m_pendingBar->setVisible(false);
    syncIntentToViews();
}

void MainWindow::applyDraft() {
    const QString doc = QString::fromUtf8(QJsonDocument(m_draftIntent).toJson(QJsonDocument::Indented));
    QPointer<MainWindow> self(this);
    m_client->applyDocument(doc, m_revision, [self](const QJsonObject& resp, const QString& err) {
        if (!self) return;
        if (!err.isEmpty() || !resp.value("ok").toBool()) {
            QMessageBox::warning(self, QStringLiteral("应用失败"),
                                 err.isEmpty() ? resp.value("error").toString() : err);
            return;
        }
        self->m_dirty = false;
        self->m_pendingBar->setVisible(false);
        self->refreshState();
    });
}

void MainWindow::refreshState() {
    QPointer<MainWindow> self(this);
    m_client->fetchState([self](const QJsonObject& resp, const QString& err) {
        if (!self) return;
        if (!err.isEmpty()) {
            self->m_topStatusLabel->setText(QStringLiteral("未连接 steerd  "));
            self->m_metricHealth->setText(QStringLiteral("离线"));
            self->statusBar()->showMessage(err);
            return;
        }
        if (!resp.value("ok").toBool()) {
            self->m_topStatusLabel->setText(resp.value("error").toString() + QStringLiteral("  "));
            return;
        }
        self->updateStatusUI(resp);
    });
}

void MainWindow::pollTelemetry() {
    QPointer<MainWindow> self(this);
    m_client->fetchTelemetry([self](const QJsonObject& resp, const QString& err) {
        if (!self || !err.isEmpty() || !resp.value("ok").toBool()) return;
        self->updateTelemetryUI(resp.value("payload").toObject());
    });
}

void MainWindow::refreshLogs() {
    QPointer<MainWindow> self(this);
    m_client->fetchLogs(150, [self](const QJsonObject& resp, const QString& err) {
        if (!self || !err.isEmpty() || !resp.value("ok").toBool()) return;
        QStringList lines;
        for (const auto& v : resp.value("payload").toObject().value("lines").toArray()) {
            lines.append(v.toString());
        }
        self->m_logsView->setPlainText(lines.join('\n'));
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

void MainWindow::updateStatusUI(const QJsonObject& resp) {
    m_revision = resp.value("revision").toString();
    m_lastStatus = resp.value("status").toObject();
    const auto payload = resp.value("payload").toObject();
    if (!payload.isEmpty()) {
        m_savedIntent = payload;
        if (!m_dirty) m_draftIntent = payload;
    }
    m_enabled = m_savedIntent.value("main").toObject().value("enabled").toBool();
    const bool healthy = m_lastStatus.value("healthy").toBool();
    m_topStatusLabel->setText(m_enabled ? (healthy ? QStringLiteral("运行中  ") : QStringLiteral("异常  ")) : QStringLiteral("已暂停  "));
    m_toggleBtn->setText(m_enabled ? QStringLiteral("暂停") : QStringLiteral("启用"));
    m_toggleBtn->setIcon(QIcon::fromTheme(m_enabled ? QStringLiteral("media-playback-pause") : QStringLiteral("media-playback-start")));
    if (m_trayToggle) m_trayToggle->setText(m_enabled ? QStringLiteral("暂停透明代理") : QStringLiteral("启用透明代理"));
    m_metricHealth->setText(healthy ? QStringLiteral("健康") : QStringLiteral("未就绪"));
    statusBar()->showMessage(QStringLiteral("已连接 steerd · rev %1").arg(m_revision.left(10)));

    syncIntentToViews();
}

void MainWindow::updateTelemetryUI(const QJsonObject& snap) {
    const quint64 downTotal = static_cast<quint64>(snap.value("download_total").toDouble());
    const quint64 upTotal = static_cast<quint64>(snap.value("upload_total").toDouble());
    const quint64 proxyTotal = downTotal + upTotal;
    const quint64 bypassBytes = static_cast<quint64>(snap.value("kernel_bypass").toObject().value("bytes").toDouble());

    double downRate = 0.0;
    double upRate = 0.0;
    if (m_hasPrevBytes && downTotal >= m_prevDownBytes && upTotal >= m_prevUpBytes) {
        downRate = static_cast<double>(downTotal - m_prevDownBytes) / 2.0;
        upRate = static_cast<double>(upTotal - m_prevUpBytes) / 2.0;
    }
    m_prevDownBytes = downTotal;
    m_prevUpBytes = upTotal;
    m_hasPrevBytes = true;

    m_throughputChart->pushSample(downRate / 1024.0, upRate / 1024.0);
    m_ratioChart->setBytes(bypassBytes, proxyTotal);

    const QString rateText = QStringLiteral("↓ %1  ↑ %2").arg(formatRate(downRate), formatRate(upRate));
    m_topRateLabel->setText(rateText + QStringLiteral("  "));
    m_metricRate->setText(rateText);
    m_metricTraffic->setText(QStringLiteral("%1 / %2").arg(formatBytes(proxyTotal), formatBytes(bypassBytes)));
    const quint64 grand = proxyTotal + bypassBytes;
    const double pct = grand > 0 ? (100.0 * static_cast<double>(bypassBytes) / static_cast<double>(grand)) : 0.0;
    m_metricBypassPct->setText(QStringLiteral("%1%").arg(pct, 0, 'f', 1));
    m_ratioSummary->setText(QStringLiteral("内核 0x2024 旁路 %1 · 代理隧道 %2").arg(formatBytes(bypassBytes), formatBytes(proxyTotal)));
    m_sidebarProxyTotal->setText(QStringLiteral("代理流量: %1").arg(formatBytes(proxyTotal)));
    m_sidebarBypassTotal->setText(QStringLiteral("内核旁路: %1").arg(formatBytes(bypassBytes)));

    m_connections = snap.value("connections").toArray();
    rebuildConnectionsTable();
}

void MainWindow::syncIntentToViews() {
    m_syncing = true;
    const auto mainObj = m_draftIntent.value("main").toObject();
    const auto bypass = mainObj.value("bypass").toObject();

    m_bypassGeoIP->setChecked(bypass.value("geoip_cn").toBool());
    m_bypassIfaces->setText(joinJsonArray(bypass.value("interfaces").toArray()));
    m_bypassSrcCIDRs->setText(joinJsonArray(bypass.value("source_cidrs").toArray()));
    m_bypassDstCIDRs->setText(joinJsonArray(bypass.value("dest_cidrs").toArray()));
    m_bypassIPv6Suffixes->setText(joinJsonArray(bypass.value("ipv6_suffixes").toArray()));
    m_bypassPorts->setText(joinJsonArray(bypass.value("ports").toArray()));
    m_bypassProxyOverride->setText(joinJsonArray(bypass.value("proxy_override_ips").toArray()));

    QHash<QString, QString> nodeNames, subNames, routeNames, wgNames;
    for (const auto& v : m_draftIntent.value("nodes").toArray()) {
        const auto o = v.toObject();
        nodeNames.insert(o.value("id").toString(), o.value("name").toString(o.value("id").toString()));
    }
    for (const auto& v : m_draftIntent.value("subscriptions").toArray()) {
        const auto o = v.toObject();
        subNames.insert(o.value("id").toString(), o.value("name").toString(o.value("id").toString()));
    }
    for (const auto& v : m_draftIntent.value("wireguard_tunnels").toArray()) {
        const auto o = v.toObject();
        wgNames.insert(o.value("id").toString(), o.value("name").toString(o.value("interface").toString(o.value("id").toString())));
    }
    for (const auto& v : m_draftIntent.value("routes").toArray()) {
        const auto o = v.toObject();
        routeNames.insert(o.value("id").toString(), o.value("name").toString(o.value("id").toString()));
    }
    auto resolveNode = [&](const QString& id) { return nodeNames.value(id, wgNames.value(id, id)); };

    const auto routes = m_draftIntent.value("routes").toArray();
    m_overviewRoutesTable->setRowCount(routes.size());
    m_routesTable->setRowCount(routes.size());
    m_newRuleRoute->clear();
    for (int i = 0; i < routes.size(); ++i) {
        const auto r = routes[i].toObject();
        const QString id = r.value("id").toString();
        const QString name = r.value("name").toString(id);
        m_newRuleRoute->addItem(name, id);
        QStringList primaryList;
        for (const auto& nv : r.value("nodes").toArray()) primaryList.append(resolveNode(nv.toString()));
        QString primary = primaryList.join(QStringLiteral(" → "));
        if (primary.isEmpty()) primary = resolveNode(r.value("node").toString());
        if (primary.isEmpty()) primary = resolveNode(r.value("tunnel").toString());
        const QString rawUdp = r.value("udp_node").toString();
        const QString udp = rawUdp.isEmpty() ? QStringLiteral("同主节点") : resolveNode(rawUdp);
        const QString rawDetour = r.value("detour").toString();
        const QString detour = rawDetour.isEmpty() ? QStringLiteral("—") : routeNames.value(rawDetour, rawDetour);
        const QString kind = r.value("kind").toString();

        m_overviewRoutesTable->setItem(i, 0, new QTableWidgetItem(name));
        m_overviewRoutesTable->setItem(i, 1, new QTableWidgetItem(kind));
        m_overviewRoutesTable->setItem(i, 2, new QTableWidgetItem(primary));
        m_overviewRoutesTable->setItem(i, 3, new QTableWidgetItem(udp));
        m_overviewRoutesTable->setItem(i, 4, new QTableWidgetItem(r.value("enabled").toBool() ? QStringLiteral("启用") : QStringLiteral("停用")));

        m_routesTable->setItem(i, 0, new QTableWidgetItem(name));
        m_routesTable->setItem(i, 1, new QTableWidgetItem(kind));
        m_routesTable->setItem(i, 2, new QTableWidgetItem(primary));
        m_routesTable->setItem(i, 3, new QTableWidgetItem(udp));
        m_routesTable->setItem(i, 4, new QTableWidgetItem(detour));
    }

    const auto subs = m_draftIntent.value("subscriptions").toArray();
    m_subsTable->setRowCount(subs.size());
    for (int i = 0; i < subs.size(); ++i) {
        const auto s = subs[i].toObject();
        const QUrl subUrl(s.value("url").toString());
        m_subsTable->setItem(i, 0, new QTableWidgetItem(s.value("name").toString(s.value("id").toString())));
        m_subsTable->setItem(i, 1, new QTableWidgetItem(subUrl.host().isEmpty() ? s.value("url").toString() : subUrl.host()));
        m_subsTable->setItem(i, 2, new QTableWidgetItem(s.value("update_interval").toString(QStringLiteral("24h"))));
        m_subsTable->setItem(i, 3, new QTableWidgetItem(s.value("enabled").toBool() ? QStringLiteral("启用") : QStringLiteral("停用")));
    }

    const auto nodes = m_draftIntent.value("nodes").toArray();
    m_nodesTable->setRowCount(nodes.size());
    for (int i = 0; i < nodes.size(); ++i) {
        const auto n = nodes[i].toObject();
        const bool stale = n.value("pinned_stale").toBool();
        const QString srcSub = n.value("source_subscription").toString();
        m_nodesTable->setItem(i, 0, new QTableWidgetItem(n.value("name").toString(n.value("id").toString())));
        m_nodesTable->setItem(i, 1, new QTableWidgetItem(n.value("type").toString()));
        m_nodesTable->setItem(i, 2, new QTableWidgetItem(QStringLiteral("%1:%2").arg(n.value("server").toString()).arg(n.value("server_port").toInt())));
        m_nodesTable->setItem(i, 3, new QTableWidgetItem(srcSub.isEmpty() ? QStringLiteral("手动") : subNames.value(srcSub, srcSub)));
        m_nodesTable->setItem(i, 4, new QTableWidgetItem(stale ? QStringLiteral("订阅已失联") : (n.value("enabled").toBool() ? QStringLiteral("正常") : QStringLiteral("停用"))));
    }

    const auto wgs = m_draftIntent.value("wireguard_tunnels").toArray();
    m_wgTable->setRowCount(wgs.size());
    for (int i = 0; i < wgs.size(); ++i) {
        const auto w = wgs[i].toObject();
        m_wgTable->setItem(i, 0, new QTableWidgetItem(w.value("name").toString(w.value("interface").toString(w.value("id").toString()))));
        m_wgTable->setItem(i, 1, new QTableWidgetItem(w.value("interface").toString()));
        m_wgTable->setItem(i, 2, new QTableWidgetItem(joinJsonArray(w.value("address").toArray())));
        m_wgTable->setItem(i, 3, new QTableWidgetItem(QString::number(w.value("peers").toArray().size())));
    }

    const auto boot = m_draftIntent.value("bootstrap").toObject();
    m_bootstrapSummary->setText(QStringLiteral("Bootstrap DNS: %1://%2:%3 (strategy=%4)")
        .arg(boot.value("protocol").toString(), boot.value("server").toString())
        .arg(boot.value("server_port").toInt())
        .arg(boot.value("strategy").toString(QStringLiteral("auto"))));

    const auto dnsList = m_draftIntent.value("dns_profiles").toArray();
    m_dnsTable->setRowCount(dnsList.size());
    for (int i = 0; i < dnsList.size(); ++i) {
        const auto d = dnsList[i].toObject();
        m_dnsTable->setItem(i, 0, new QTableWidgetItem(d.value("name").toString(d.value("id").toString())));
        m_dnsTable->setItem(i, 1, new QTableWidgetItem(d.value("protocol").toString()));
        m_dnsTable->setItem(i, 2, new QTableWidgetItem(QStringLiteral("%1:%2").arg(d.value("server").toString()).arg(d.value("server_port").toInt())));
        m_dnsTable->setItem(i, 3, new QTableWidgetItem(d.value("domain_strategy").toString(QStringLiteral("default"))));
    }

    const auto lps = m_draftIntent.value("local_proxies").toArray();
    m_localProxyTable->setRowCount(lps.size());
    for (int i = 0; i < lps.size(); ++i) {
        const auto lp = lps[i].toObject();
        m_localProxyTable->setItem(i, 0, new QTableWidgetItem(lp.value("name").toString(lp.value("id").toString())));
        m_localProxyTable->setItem(i, 1, new QTableWidgetItem(lp.value("protocol").toString()));
        m_localProxyTable->setItem(i, 2, new QTableWidgetItem(lp.value("listen").toString()));
        m_localProxyTable->setItem(i, 3, new QTableWidgetItem(QString::number(lp.value("listen_port").toInt())));
        m_localProxyTable->setItem(i, 4, new QTableWidgetItem(lp.value("enabled").toBool() ? QStringLiteral("启用") : QStringLiteral("停用")));
    }

    m_defaultIfaceEdit->setText(mainObj.value("default_interface").toString());
    m_infraDomainsEdit->setText(joinJsonArray(mainObj.value("infra_domains").toArray()));
    m_rawJsonEditor->setPlainText(QString::fromUtf8(QJsonDocument(m_draftIntent).toJson(QJsonDocument::Indented)));

    rebuildRulesTable();
    m_syncing = false;
}

void MainWindow::syncBypassFromUI() {
    if (m_syncing) return;
    QJsonObject mainObj = m_draftIntent.value("main").toObject();
    QJsonObject bypass = mainObj.value("bypass").toObject();
    bypass.insert("geoip_cn", m_bypassGeoIP->isChecked());
    bypass.insert("interfaces", QJsonArray::fromStringList(splitCSV(m_bypassIfaces->text())));
    bypass.insert("source_cidrs", QJsonArray::fromStringList(splitCSV(m_bypassSrcCIDRs->text())));
    bypass.insert("dest_cidrs", QJsonArray::fromStringList(splitCSV(m_bypassDstCIDRs->text())));
    bypass.insert("ipv6_suffixes", QJsonArray::fromStringList(splitCSV(m_bypassIPv6Suffixes->text())));
    QJsonArray ports;
    for (const auto& s : splitCSV(m_bypassPorts->text())) {
        bool ok = false;
        const int v = s.toInt(&ok);
        if (ok && v > 0 && v <= 65535) ports.append(v);
    }
    bypass.insert("ports", ports);
    bypass.insert("proxy_override_ips", QJsonArray::fromStringList(splitCSV(m_bypassProxyOverride->text())));
    mainObj.insert("bypass", bypass);
    m_draftIntent.insert("main", mainObj);
    markDirty();
}

void MainWindow::rebuildRulesTable() {
    QHash<QString, QString> routeNames, dnsNames;
    for (const auto& v : m_draftIntent.value("routes").toArray()) {
        const auto o = v.toObject();
        routeNames.insert(o.value("id").toString(), o.value("name").toString(o.value("id").toString()));
    }
    for (const auto& v : m_draftIntent.value("dns_profiles").toArray()) {
        const auto o = v.toObject();
        dnsNames.insert(o.value("id").toString(), o.value("name").toString(o.value("id").toString()));
    }
    const QString filter = m_ruleSearch ? m_ruleSearch->text().trimmed().toLower() : QString();
    const auto rules = m_draftIntent.value("rules").toArray();
    m_rulesTable->setRowCount(0);
    for (const auto& v : rules) {
        const auto r = v.toObject();
        QStringList matches;
        const auto dm = joinJsonArray(r.value("domain_match").toArray());
        const auto im = joinJsonArray(r.value("ip_match").toArray());
        if (!dm.isEmpty()) matches.append(dm);
        if (!im.isEmpty()) matches.append(im);
        if (r.value("default").toBool()) matches.append(QStringLiteral("* (默认兜底)"));
        const QString matchStr = matches.join(QStringLiteral(" | "));
        const QString routeId = r.value("route").toString();
        const QString dnsId = r.value("dns_profile").toString();
        const QString route = routeNames.value(routeId, routeId);
        const QString dns = dnsNames.value(dnsId, dnsId);
        const QString ruleName = r.value("name").toString(r.value("default").toBool() ? QStringLiteral("默认") : QStringLiteral("规则"));
        if (!filter.isEmpty() &&
            !matchStr.toLower().contains(filter) &&
            !route.toLower().contains(filter) &&
            !dns.toLower().contains(filter) &&
            !ruleName.toLower().contains(filter)) {
            continue;
        }
        const int row = m_rulesTable->rowCount();
        m_rulesTable->insertRow(row);
        m_rulesTable->setItem(row, 0, new QTableWidgetItem(ruleName));
        m_rulesTable->setItem(row, 1, new QTableWidgetItem(matchStr));
        m_rulesTable->setItem(row, 2, new QTableWidgetItem(route));
        m_rulesTable->setItem(row, 3, new QTableWidgetItem(dns));
        m_rulesTable->setItem(row, 4, new QTableWidgetItem(r.value("enabled").toBool() ? QStringLiteral("启用") : QStringLiteral("停用")));
    }
}

void MainWindow::rebuildConnectionsTable() {
    QHash<QString, QString> tagNames, nodeNames, routeNames;
    for (const auto& v : m_draftIntent.value("nodes").toArray()) {
        const auto o = v.toObject();
        const QString id = o.value("id").toString();
        const QString name = o.value("name").toString(id);
        nodeNames.insert(id, name);
        tagNames.insert(QStringLiteral("steer-node-") + id, name);
    }
    for (const auto& v : m_draftIntent.value("wireguard_tunnels").toArray()) {
        const auto o = v.toObject();
        const QString id = o.value("id").toString();
        tagNames.insert(QStringLiteral("steer-wg-") + id, o.value("name").toString(o.value("interface").toString(id)));
    }
    for (const auto& v : m_draftIntent.value("routes").toArray()) {
        const auto o = v.toObject();
        const QString id = o.value("id").toString();
        const QString name = o.value("name").toString(id);
        const QString udpNode = o.value("udp_node").toString();
        routeNames.insert(id, name);
        tagNames.insert(QStringLiteral("steer-route-") + id, name);
        tagNames.insert(QStringLiteral("steer-route-") + id + QStringLiteral("-udp"),
            udpNode.isEmpty() ? (name + QStringLiteral(" (UDP)")) : QStringLiteral("%1 (%2)").arg(name, nodeNames.value(udpNode, QStringLiteral("UDP"))));
    }
    auto prettyTag = [&](QString t) {
        if (tagNames.contains(t)) return tagNames.value(t);
        const int memberIdx = t.indexOf(QStringLiteral("-node-"));
        if (t.startsWith(QStringLiteral("steer-route-")) && memberIdx > 0) {
            const QString nid = t.mid(memberIdx + 6);
            return nodeNames.value(nid, nid);
        }
        t.remove(QStringLiteral("steer-route-"));
        t.remove(QStringLiteral("steer-node-"));
        t.remove(QStringLiteral("steer-wg-"));
        t.remove(QStringLiteral("steer-local-"));
        return t;
    };
    const QString filter = m_connSearch ? m_connSearch->text().trimmed().toLower() : QString();
    m_connTable->setRowCount(0);
    for (const auto& v : m_connections) {
        const auto c = v.toObject();
        const QString host = c.value("host").toString();
        const QString port = c.value("destination_port").toString();
        const QString target = port.isEmpty() ? host : QStringLiteral("%1:%2").arg(host, port);
        const QString src = c.value("source_ip").toString();
        QStringList chainParts;
        for (const auto& ch : c.value("chains").toArray()) chainParts.append(prettyTag(ch.toString()));
        const QString chains = chainParts.join(QStringLiteral(" → "));
        QString ruleText = (c.value("rule").toString() + QStringLiteral(" ") + c.value("rule_payload").toString()).trimmed();
        ruleText.replace(QStringLiteral("steer-geosite-"), QStringLiteral("geosite:"));
        ruleText.replace(QStringLiteral("steer-geoip-"), QStringLiteral("geoip:"));
        for (auto it = tagNames.constBegin(); it != tagNames.constEnd(); ++it) {
            if (it.key().startsWith(QStringLiteral("steer-"))) ruleText.replace(it.key(), it.value());
        }
        if (!filter.isEmpty() &&
            !target.toLower().contains(filter) &&
            !src.toLower().contains(filter) &&
            !chains.toLower().contains(filter)) {
            continue;
        }
        const int row = m_connTable->rowCount();
        m_connTable->insertRow(row);
        auto* hostItem = new QTableWidgetItem(target);
        hostItem->setData(Qt::UserRole, c.value("id").toString());
        hostItem->setData(Qt::UserRole + 1, host);
        hostItem->setData(Qt::UserRole + 2, QStringLiteral("规则: %1\n来源: %2\n链路: %3")
            .arg(ruleText, src, chains));
        m_connTable->setItem(row, 0, hostItem);
        m_connTable->setItem(row, 1, new QTableWidgetItem(c.value("network").toString()));
        m_connTable->setItem(row, 2, new QTableWidgetItem(src));
        m_connTable->setItem(row, 3, new QTableWidgetItem(chains));
        m_connTable->setItem(row, 4, new QTableWidgetItem(QStringLiteral("%1 / %2")
            .arg(formatBytes(static_cast<quint64>(c.value("download").toDouble())),
                 formatBytes(static_cast<quint64>(c.value("upload").toDouble())))));
    }
}

void MainWindow::updateConnectionInspector(int row) {
    if (row < 0 || row >= m_connTable->rowCount()) return;
    auto* item = m_connTable->item(row, 0);
    if (!item) return;
    m_selectedConnId = item->data(Qt::UserRole).toString();
    m_selectedConnHost = item->data(Qt::UserRole + 1).toString();
    m_inspHost->setText(item->text());
    m_inspMeta->setText(item->data(Qt::UserRole + 2).toString());
}

void MainWindow::quickAddRuleFromSelectedConn(const QString& routeId) {
    if (m_selectedConnHost.isEmpty()) return;
    QJsonArray rules = m_draftIntent.value("rules").toArray();
    QJsonObject r;
    r.insert("id", QStringLiteral("quick-%1").arg(rules.size() + 1));
    r.insert("enabled", true);
    r.insert("route", routeId);
    r.insert("domain_match", QJsonArray{QStringLiteral("domain_suffix:") + m_selectedConnHost});
    rules.prepend(r);
    m_draftIntent.insert("rules", rules);
    rebuildRulesTable();
    markDirty();
}

QString MainWindow::formatBytes(quint64 b) {
    if (b >= (1ULL << 30)) return QStringLiteral("%1 GB").arg(static_cast<double>(b) / (1ULL << 30), 0, 'f', 2);
    if (b >= (1ULL << 20)) return QStringLiteral("%1 MB").arg(static_cast<double>(b) / (1ULL << 20), 0, 'f', 1);
    if (b >= (1ULL << 10)) return QStringLiteral("%1 KB").arg(static_cast<double>(b) / (1ULL << 10), 0, 'f', 1);
    return QStringLiteral("%1 B").arg(b);
}

QString MainWindow::formatRate(double bps) {
    return formatBytes(static_cast<quint64>(bps)) + QStringLiteral("/s");
}
