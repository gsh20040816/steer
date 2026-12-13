// SPDX-License-Identifier: GPL-3.0-or-later
#include "MainWindow.h"

#include <QAbstractItemView>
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
#include <QHostAddress>
#include <QIcon>
#include <QJsonDocument>
#include <QMenu>
#include <QMessageBox>
#include <QPointer>
#include <QRegularExpression>
#include <QSignalBlocker>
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

QLabel* makeSectionLabel(const QString& text, QWidget* parent = nullptr) {
    auto* label = new QLabel(text, parent);
    QFont f = label->font();
    f.setBold(true);
    label->setFont(f);
    return label;
}

QTableWidget* makeTable(const QStringList& headers, QWidget* parent = nullptr, int stretchCol = 0) {
    auto* t = new QTableWidget(0, headers.size(), parent);
    t->setHorizontalHeaderLabels(headers);
    t->verticalHeader()->setVisible(false);
    t->setEditTriggers(QAbstractItemView::NoEditTriggers);
    t->setSelectionBehavior(QAbstractItemView::SelectRows);
    t->setSelectionMode(QAbstractItemView::SingleSelection);
    t->setAlternatingRowColors(true);
    auto* hdr = t->horizontalHeader();
    hdr->setStretchLastSection(false);
    hdr->setHighlightSections(false);
    hdr->setMinimumSectionSize(48);
    for (int col = 0; col < headers.size(); ++col) {
        hdr->setSectionResizeMode(col, col == stretchCol ? QHeaderView::Stretch : QHeaderView::ResizeToContents);
    }
    return t;
}

void setFormRowVisible(QFormLayout* form, QWidget* field, bool visible) {
    if (auto* lbl = form->labelForField(field)) lbl->setVisible(visible);
    field->setVisible(visible);
}

QString nonEmpty(const QString& primary, const QString& fallback) {
    return primary.trimmed().isEmpty() ? fallback : primary;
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

QStringList jsonStringList(const QJsonArray& arr) {
    QStringList out;
    for (const auto& v : arr) {
        if (v.isString()) out.append(v.toString());
    }
    return out;
}

QString localizeRouteKind(const QString& kind) {
    if (kind == QLatin1String("direct")) return QStringLiteral("直连");
    if (kind == QLatin1String("block")) return QStringLiteral("拦截");
    if (kind == QLatin1String("single")) return QStringLiteral("单节点");
    if (kind == QLatin1String("wireguard")) return QStringLiteral("WireGuard");
    return kind;
}

QString localizeNodeType(const QString& type) {
    if (type == QLatin1String("socks")) return QStringLiteral("SOCKS");
    if (type == QLatin1String("http")) return QStringLiteral("HTTP CONNECT");
    if (type == QLatin1String("shadowsocks")) return QStringLiteral("Shadowsocks");
    if (type == QLatin1String("vmess")) return QStringLiteral("VMess");
    if (type == QLatin1String("vless")) return QStringLiteral("VLESS");
    if (type == QLatin1String("trojan")) return QStringLiteral("Trojan");
    if (type == QLatin1String("hysteria")) return QStringLiteral("Hysteria");
    if (type == QLatin1String("hysteria2")) return QStringLiteral("Hysteria2");
    if (type == QLatin1String("shadowtls")) return QStringLiteral("ShadowTLS");
    if (type == QLatin1String("tuic")) return QStringLiteral("TUIC");
    if (type == QLatin1String("anytls")) return QStringLiteral("AnyTLS");
    if (type == QLatin1String("naive")) return QStringLiteral("NaiveProxy");
    if (type == QLatin1String("ssh")) return QStringLiteral("SSH");
    if (type == QLatin1String("tor")) return QStringLiteral("Tor");
    return type;
}

QString localizeDnsProtocol(const QString& proto) {
    if (proto == QLatin1String("udp")) return QStringLiteral("UDP");
    if (proto == QLatin1String("tcp")) return QStringLiteral("TCP");
    if (proto == QLatin1String("tls")) return QStringLiteral("DoT");
    if (proto == QLatin1String("https")) return QStringLiteral("DoH");
    if (proto == QLatin1String("quic")) return QStringLiteral("DoQ");
    if (proto == QLatin1String("h3")) return QStringLiteral("DoH3");
    return proto;
}

QString localizeStrategy(const QString& strategy) {
    if (strategy.isEmpty() || strategy == QLatin1String("default")) return QStringLiteral("跟随默认");
    if (strategy == QLatin1String("auto")) return QStringLiteral("自动");
    if (strategy == QLatin1String("prefer_ipv4")) return QStringLiteral("优先 IPv4");
    if (strategy == QLatin1String("prefer_ipv6")) return QStringLiteral("优先 IPv6");
    if (strategy == QLatin1String("ipv4_only")) return QStringLiteral("仅 IPv4");
    if (strategy == QLatin1String("ipv6_only")) return QStringLiteral("仅 IPv6");
    return strategy;
}

QString localizeLocalProxyProtocol(const QString& proto) {
    if (proto == QLatin1String("mixed")) return QStringLiteral("混合 (SOCKS+HTTP)");
    if (proto == QLatin1String("socks")) return QStringLiteral("SOCKS");
    if (proto == QLatin1String("http")) return QStringLiteral("HTTP CONNECT");
    return proto;
}

void populateStrategyCombo(QComboBox* combo, bool includeFollowDefault) {
    if (includeFollowDefault) combo->addItem(QStringLiteral("跟随默认"), QString());
    combo->addItem(QStringLiteral("优先 IPv4"), QStringLiteral("prefer_ipv4"));
    combo->addItem(QStringLiteral("优先 IPv6"), QStringLiteral("prefer_ipv6"));
    combo->addItem(QStringLiteral("仅 IPv4"), QStringLiteral("ipv4_only"));
    combo->addItem(QStringLiteral("仅 IPv6"), QStringLiteral("ipv6_only"));
}

bool isSystemProtectedRoute(const QJsonObject& route) {
    const QString kind = route.value("kind").toString();
    const QString id = route.value("id").toString();
    return kind == QLatin1String("direct") || kind == QLatin1String("block") ||
           id == QLatin1String("direct") || id == QLatin1String("block");
}

QString normalizeHostToCIDR(const QString& raw, bool* isIp = nullptr) {
    QString clean = raw.trimmed();
    if (clean.startsWith('[') && clean.endsWith(']') && clean.size() > 2) {
        clean = clean.mid(1, clean.size() - 2);
    }
    QHostAddress addr(clean);
    if (addr.isNull()) {
        if (isIp) *isIp = false;
        return {};
    }
    if (isIp) *isIp = true;
    addr.setScopeId(QString());
    const int prefix = (addr.protocol() == QAbstractSocket::IPv4Protocol) ? 32 : 128;
    return QStringLiteral("%1/%2").arg(addr.toString()).arg(prefix);
}

int defaultPortForDnsProtocol(const QString& proto) {
    if (proto == QLatin1String("https") || proto == QLatin1String("h3")) return 443;
    if (proto == QLatin1String("tls") || proto == QLatin1String("quic")) return 853;
    return 53;
}

bool isEncryptedDnsProtocol(const QString& proto) {
    return proto == QLatin1String("tls") || proto == QLatin1String("https") ||
           proto == QLatin1String("quic") || proto == QLatin1String("h3");
}

QString selectedRowId(const QTableWidget* table) {
    if (!table) return {};
    const int row = table->currentRow();
    if (row < 0) return {};
    auto* item = table->item(row, 0);
    return item ? item->data(Qt::UserRole).toString() : QString();
}

int findIndexById(const QJsonArray& arr, const QString& id) {
    if (id.isEmpty()) return -1;
    for (int i = 0; i < arr.size(); ++i) {
        if (arr[i].toObject().value("id").toString() == id) return i;
    }
    return -1;
}

bool isHttpDnsProtocol(const QString& proto) {
    return proto == QLatin1String("https") || proto == QLatin1String("h3");
}

bool isUdpPreferredNodeType(const QString& type) {
    return type == QLatin1String("hysteria2") ||
           type == QLatin1String("hysteria") ||
           type == QLatin1String("tuic") ||
           type == QLatin1String("shadowsocks");
}

QStringList routePrimaryNodeIds(const QJsonObject& route) {
    QStringList out = jsonStringList(route.value("nodes").toArray());
    if (out.isEmpty()) {
        const QString single = route.value("node").toString();
        if (!single.isEmpty()) out.append(single);
    }
    return out;
}

QStringList routeUdpNodeIds(const QJsonObject& route) {
    QStringList out = jsonStringList(route.value("udp_nodes").toArray());
    if (out.isEmpty()) {
        const QString single = route.value("udp_node").toString();
        if (!single.isEmpty()) out.append(single);
    }
    return out;
}

QString localizeRouteMode(const QJsonObject& route) {
    const QString kind = route.value("kind").toString();
    if (kind == QLatin1String("single") && routePrimaryNodeIds(route).size() > 1) {
        return QStringLiteral("节点池 (%1)").arg(routePrimaryNodeIds(route).size());
    }
    return localizeRouteKind(kind);
}

QHash<QString, QString> buildIdNameMap(const QJsonArray& arr) {
    QHash<QString, QString> out;
    for (const auto& v : arr) {
        const auto o = v.toObject();
        const QString id = o.value("id").toString();
        if (!id.isEmpty()) out.insert(id, nonEmpty(o.value("name").toString(), id));
    }
    return out;
}

QString formatNodeListTooltip(const QString& title, const QStringList& names, const QString& fallback) {
    if (names.size() <= 1) return fallback;
    QStringList lines;
    lines.reserve(names.size() + 1);
    lines.append(QStringLiteral("%1（共 %2 个）:").arg(title).arg(names.size()));
    for (int i = 0; i < names.size(); ++i) {
        lines.append(QStringLiteral("%1. %2").arg(i + 1).arg(names[i]));
    }
    return lines.join('\n');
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
    auto* diffBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("document-preview")), QStringLiteral("变更详情"), m_pendingBar);
    auto* discardBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("edit-undo")), QStringLiteral("放弃更改"), m_pendingBar);
    m_applyBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("dialog-ok-apply")), QStringLiteral("校验并应用"), m_pendingBar);
    m_applyBtn->setToolTip(QStringLiteral("悬停或点击「变更详情」可查看与当前运行配置的差异"));
    pendingLayout->addWidget(m_pendingLabel, 1);
    pendingLayout->addWidget(diffBtn);
    pendingLayout->addWidget(discardBtn);
    pendingLayout->addWidget(m_applyBtn);
    rootLayout->addWidget(m_pendingBar);

    setCentralWidget(root);
    statusBar()->showMessage(QStringLiteral("steerd · 原生 Qt6"));

    connect(m_toggleBtn, &QPushButton::clicked, this, &MainWindow::toggleEnabled);
    connect(diffBtn, &QPushButton::clicked, this, &MainWindow::openDiffDialog);
    connect(discardBtn, &QPushButton::clicked, this, &MainWindow::discardDraft);
    connect(m_applyBtn, &QPushButton::clicked, this, &MainWindow::applyDraft);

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
    auto* routesHdr = new QHBoxLayout();
    auto* routesHint = new QLabel(QStringLiteral("多节点路由可直接切换出口或自动选优"), routesBox);
    setMuted(routesHint);
    m_delayTestBtn = new QPushButton(QStringLiteral("实时测速"), routesBox);
    m_delayTestBtn->setToolTip(QStringLiteral("通过运行中的 Clash API 实时测试活跃路由及候选节点延迟"));
    connect(m_delayTestBtn, &QPushButton::clicked, this, &MainWindow::testActiveRouteDelays);
    routesHdr->addWidget(routesHint, 1);
    routesHdr->addWidget(m_delayTestBtn);
    rbl->addLayout(routesHdr);
    m_overviewRoutesTable = makeTable(
        {QStringLiteral("路由"), QStringLiteral("模式"), QStringLiteral("主出口 / 序列"), QStringLiteral("UDP 出口"), QStringLiteral("状态")},
        routesBox, 2);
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

    // Tab 1: Routes + CRUD buttons
    auto* routesTab = new QWidget(tabs);
    auto* routesLayout = new QHBoxLayout(routesTab);
    routesLayout->setContentsMargins(0, 8, 0, 0);
    routesLayout->setSpacing(10);

    m_routesTable = makeTable(
        {QStringLiteral("路由名称"), QStringLiteral("类型"), QStringLiteral("主节点 / 节点池"), QStringLiteral("UDP 节点"), QStringLiteral("链式 Detour"), QStringLiteral("状态")},
        routesTab, 2);
    m_routesTable->setToolTip(QStringLiteral("双击路由可编辑名称、类型、候选节点池、UDP 节点、前置路由或 WireGuard 隧道"));
    connect(m_routesTable, &QTableWidget::cellDoubleClicked, this, [this](int row, int) {
        openRouteDialog(row);
    });
    connect(m_routesTable, &QTableWidget::currentCellChanged, this, [this](int, int, int, int) {
        updateRouteActionButtons();
    });
    routesLayout->addWidget(m_routesTable, 1);

    auto* routeBtnCol = new QVBoxLayout();
    routeBtnCol->setSpacing(6);
    auto* routeAddBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("list-add")), QStringLiteral("添加路由"), routesTab);
    m_routeEditBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("document-edit")), QStringLiteral("编辑路由"), routesTab);
    m_routeToggleBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("media-playback-pause")), QStringLiteral("启用 / 停用"), routesTab);
    m_routeDeleteBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("edit-delete")), QStringLiteral("删除路由"), routesTab);
    routeBtnCol->addWidget(routeAddBtn);
    routeBtnCol->addWidget(m_routeEditBtn);
    routeBtnCol->addWidget(m_routeToggleBtn);
    routeBtnCol->addWidget(m_routeDeleteBtn);
    routeBtnCol->addStretch(1);
    routesLayout->addLayout(routeBtnCol);

    connect(routeAddBtn, &QPushButton::clicked, this, [this]() { openRouteDialog(-1); });
    connect(m_routeEditBtn, &QPushButton::clicked, this, [this]() {
        openRouteDialog(m_routesTable->currentRow());
    });
    connect(m_routeToggleBtn, &QPushButton::clicked, this, [this]() {
        toggleRouteEnabled(m_routesTable->currentRow());
    });
    connect(m_routeDeleteBtn, &QPushButton::clicked, this, [this]() {
        deleteRoute(m_routesTable->currentRow());
    });
    updateRouteActionButtons();

    tabs->addTab(routesTab, QStringLiteral("路由组"));

    // Tab 2: Subscriptions & Nodes with section headers
    auto* subNodeSplit = new QSplitter(Qt::Vertical, tabs);

    auto* subsWrap = new QWidget(subNodeSplit);
    auto* subsLayout = new QVBoxLayout(subsWrap);
    subsLayout->setContentsMargins(0, 6, 0, 4);
    subsLayout->setSpacing(4);
    auto* subsHdr = new QHBoxLayout();
    subsHdr->addWidget(makeSectionLabel(QStringLiteral("订阅源"), subsWrap), 1);
    auto* subAddBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("list-add")), QStringLiteral("添加订阅"), subsWrap);
    m_subEditBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("document-edit")), QStringLiteral("编辑"), subsWrap);
    m_subRefreshBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("view-refresh")), QStringLiteral("更新订阅"), subsWrap);
    m_subDeleteBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("edit-delete")), QStringLiteral("删除"), subsWrap);
    subsHdr->addWidget(subAddBtn);
    subsHdr->addWidget(m_subEditBtn);
    subsHdr->addWidget(m_subRefreshBtn);
    subsHdr->addWidget(m_subDeleteBtn);
    subsLayout->addLayout(subsHdr);
    m_subsTable = makeTable({QStringLiteral("订阅名称"), QStringLiteral("模式"), QStringLiteral("主机"), QStringLiteral("更新周期"), QStringLiteral("启用")}, subsWrap, 2);
    subsLayout->addWidget(m_subsTable, 1);

    connect(m_subsTable, &QTableWidget::currentCellChanged, this, [this](int, int, int, int) {
        updateSubscriptionActionButtons();
    });
    connect(m_subsTable, &QTableWidget::cellDoubleClicked, this, [this](int, int) {
        const QString id = selectedRowId(m_subsTable);
        if (!id.isEmpty()) openSubscriptionDialog(id);
    });
    connect(subAddBtn, &QPushButton::clicked, this, [this]() { openSubscriptionDialog(QString()); });
    connect(m_subEditBtn, &QPushButton::clicked, this, [this]() {
        const QString id = selectedRowId(m_subsTable);
        if (!id.isEmpty()) openSubscriptionDialog(id);
    });
    connect(m_subRefreshBtn, &QPushButton::clicked, this, &MainWindow::refreshSelectedSubscription);
    connect(m_subDeleteBtn, &QPushButton::clicked, this, [this]() {
        const QString id = selectedRowId(m_subsTable);
        if (!id.isEmpty()) deleteSubscription(id);
    });
    updateSubscriptionActionButtons();

    auto* nodesWrap = new QWidget(subNodeSplit);
    auto* nodesLayout = new QVBoxLayout(nodesWrap);
    nodesLayout->setContentsMargins(0, 4, 0, 0);
    nodesLayout->setSpacing(4);
    nodesLayout->addWidget(makeSectionLabel(QStringLiteral("节点列表"), nodesWrap));
    m_nodesTable = makeTable({QStringLiteral("节点名称"), QStringLiteral("协议"), QStringLiteral("服务器"), QStringLiteral("来源订阅"), QStringLiteral("状态")}, nodesWrap, 0);
    nodesLayout->addWidget(m_nodesTable, 1);

    subNodeSplit->addWidget(subsWrap);
    subNodeSplit->addWidget(nodesWrap);
    subNodeSplit->setStretchFactor(0, 1);
    subNodeSplit->setStretchFactor(1, 2);
    tabs->addTab(subNodeSplit, QStringLiteral("订阅与节点"));

    // Tab 3: WireGuard Tunnels (without fake empty interface column)
    m_wgTable = makeTable(
        {QStringLiteral("隧道名称"), QStringLiteral("本地地址"), QStringLiteral("监听端口"), QStringLiteral("Peer 数量"), QStringLiteral("本机访问规则")},
        tabs, 1);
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
    m_ruleSearch->setPlaceholderText(QStringLiteral("搜索规则名、匹配条件、路由或 DNS 方案..."));
    m_ruleSearch->setClearButtonEnabled(true);
    connect(m_ruleSearch, &QLineEdit::textChanged, this, [this]() {
        rebuildRulesTable();
        updateRuleActionButtons();
    });

    m_newRuleType = new QComboBox(rulesTab);
    m_newRuleType->addItem(QStringLiteral("域名后缀"), QStringLiteral("domain"));
    m_newRuleType->addItem(QStringLiteral("完整域名"), QStringLiteral("full"));
    m_newRuleType->addItem(QStringLiteral("域名关键字"), QStringLiteral("keyword"));
    m_newRuleType->addItem(QStringLiteral("正则域名"), QStringLiteral("regexp"));
    m_newRuleType->addItem(QStringLiteral("GeoSite 集合"), QStringLiteral("geosite"));
    m_newRuleType->addItem(QStringLiteral("目标 IP / CIDR"), QStringLiteral("ip_cidr"));
    m_newRuleType->addItem(QStringLiteral("GeoIP 集合"), QStringLiteral("geoip"));

    m_newRuleMatch = new QLineEdit(rulesTab);
    m_newRuleMatch->setPlaceholderText(QStringLiteral("新增规则值（如 example.com 或 1.2.3.0/24）"));
    m_newRuleRoute = new QComboBox(rulesTab);
    auto* addRuleBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("list-add")), QStringLiteral("添加"), rulesTab);
    connect(addRuleBtn, &QPushButton::clicked, this, [this]() {
        QString match = m_newRuleMatch->text().trimmed();
        if (match.isEmpty()) return;

        const QString dnsProfileId = firstEnabledDnsProfileId();
        if (dnsProfileId.isEmpty()) {
            QMessageBox::warning(this, QStringLiteral("无法添加规则"), QStringLiteral("请先启用至少一个 DNS 方案。"));
            return;
        }
        const QString selectedRoute = m_newRuleRoute->currentData().toString();
        if (selectedRoute.isEmpty()) {
            QMessageBox::warning(this, QStringLiteral("无法添加规则"), QStringLiteral("请先选择有效的启用目标路由。"));
            return;
        }

        const QString ruleType = m_newRuleType->currentData().toString();
        QJsonArray rules = m_draftIntent.value("rules").toArray();
        QJsonObject r;
        r.insert("id", generateUniqueId(QStringLiteral("rule")));
        r.insert("enabled", true);
        r.insert("default", false);
        r.insert("name", match);
        r.insert("dns_profile", dnsProfileId);
        r.insert("route", selectedRoute);

        if (ruleType == QLatin1String("ip_cidr")) {
            bool isIp = false;
            const QString cidr = normalizeHostToCIDR(match, &isIp);
            r.insert("ip_match", QJsonArray{isIp ? cidr : match});
        } else if (ruleType == QLatin1String("geoip")) {
            const QString val = match.startsWith(QStringLiteral("geoip:")) ? match : (QStringLiteral("geoip:") + match);
            r.insert("ip_match", QJsonArray{val});
        } else if (match.startsWith(QStringLiteral("geoip:"))) {
            r.insert("ip_match", QJsonArray{match});
        } else {
            // Normalize accidental legacy "domain_suffix:" prefix if typed manually
            if (match.startsWith(QStringLiteral("domain_suffix:"))) {
                match = QStringLiteral("domain:") + match.mid(14);
            }
            bool isIp = false;
            const QString cidr = (ruleType == QLatin1String("domain")) ? normalizeHostToCIDR(match, &isIp) : QString();
            if (isIp) {
                r.insert("ip_match", QJsonArray{cidr});
            } else if (ruleType == QLatin1String("keyword")) {
                r.insert("domain_match", QJsonArray{match});
            } else {
                const bool hasKnownPrefix = match.startsWith(QStringLiteral("domain:")) ||
                                            match.startsWith(QStringLiteral("full:")) ||
                                            match.startsWith(QStringLiteral("regexp:")) ||
                                            match.startsWith(QStringLiteral("geosite:"));
                const QString expr = hasKnownPrefix ? match : QStringLiteral("%1:%2").arg(ruleType, match);
                r.insert("domain_match", QJsonArray{expr});
            }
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

    auto* ruleActionsBar = new QHBoxLayout();
    ruleActionsBar->setSpacing(6);
    m_ruleEditBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("document-edit")), QStringLiteral("编辑"), rulesTab);
    m_ruleToggleBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("media-playback-pause")), QStringLiteral("启用 / 停用"), rulesTab);
    m_ruleUpBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("go-up")), QStringLiteral("上移"), rulesTab);
    m_ruleDownBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("go-down")), QStringLiteral("下移"), rulesTab);
    m_ruleDeleteBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("edit-delete")), QStringLiteral("删除"), rulesTab);
    auto* ruleHint = new QLabel(QStringLiteral("双击规则可编辑全部匹配条件；默认兜底规则固定在末尾"), rulesTab);
    setMuted(ruleHint);
    ruleActionsBar->addWidget(m_ruleEditBtn);
    ruleActionsBar->addWidget(m_ruleToggleBtn);
    ruleActionsBar->addWidget(m_ruleUpBtn);
    ruleActionsBar->addWidget(m_ruleDownBtn);
    ruleActionsBar->addWidget(m_ruleDeleteBtn);
    ruleActionsBar->addStretch(1);
    ruleActionsBar->addWidget(ruleHint);
    rl->addLayout(ruleActionsBar);

    m_rulesTable = makeTable(
        {QStringLiteral("规则名称"), QStringLiteral("匹配条件"), QStringLiteral("目标路由"), QStringLiteral("DNS 方案"), QStringLiteral("启用")},
        rulesTab, 1);
    rl->addWidget(m_rulesTable, 1);

    connect(m_rulesTable, &QTableWidget::currentCellChanged, this, [this](int, int, int, int) {
        updateRuleActionButtons();
    });
    connect(m_rulesTable, &QTableWidget::cellDoubleClicked, this, [this](int, int) {
        const QString id = selectedRowId(m_rulesTable);
        if (!id.isEmpty()) openRuleDialog(id);
    });
    connect(m_ruleEditBtn, &QPushButton::clicked, this, [this]() {
        const QString id = selectedRowId(m_rulesTable);
        if (!id.isEmpty()) openRuleDialog(id);
    });
    connect(m_ruleToggleBtn, &QPushButton::clicked, this, [this]() {
        const QString id = selectedRowId(m_rulesTable);
        if (!id.isEmpty()) toggleRuleEnabled(id);
    });
    connect(m_ruleUpBtn, &QPushButton::clicked, this, [this]() {
        const QString id = selectedRowId(m_rulesTable);
        if (!id.isEmpty()) moveRule(id, -1);
    });
    connect(m_ruleDownBtn, &QPushButton::clicked, this, [this]() {
        const QString id = selectedRowId(m_rulesTable);
        if (!id.isEmpty()) moveRule(id, 1);
    });
    connect(m_ruleDeleteBtn, &QPushButton::clicked, this, [this]() {
        const QString id = selectedRowId(m_rulesTable);
        if (!id.isEmpty()) deleteRule(id);
    });
    updateRuleActionButtons();

    tabs->addTab(rulesTab, QStringLiteral("分流规则"));

    // Tab 2: Remote Rule-Sets
    auto* rsTab = new QWidget(tabs);
    auto* rsl = new QHBoxLayout(rsTab);
    rsl->setContentsMargins(0, 8, 0, 0);
    rsl->setSpacing(10);
    m_ruleSetsTable = makeTable(
        {QStringLiteral("规则集名称"), QStringLiteral("格式"), QStringLiteral("地址"), QStringLiteral("前置路由"), QStringLiteral("更新周期"), QStringLiteral("状态")},
        rsTab, 2);
    m_ruleSetsTable->setToolTip(QStringLiteral("双击可编辑远程 sing-box 规则集 (.srs 二进制或 .json 源码)"));
    connect(m_ruleSetsTable, &QTableWidget::currentCellChanged, this, [this](int, int, int, int) {
        updateRuleSetActionButtons();
    });
    connect(m_ruleSetsTable, &QTableWidget::cellDoubleClicked, this, [this](int, int) {
        const QString id = selectedRowId(m_ruleSetsTable);
        if (!id.isEmpty()) openRuleSetDialog(id);
    });
    rsl->addWidget(m_ruleSetsTable, 1);

    auto* rsBtnCol = new QVBoxLayout();
    rsBtnCol->setSpacing(6);
    auto* rsAddBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("list-add")), QStringLiteral("添加规则集"), rsTab);
    m_rsEditBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("document-edit")), QStringLiteral("编辑"), rsTab);
    m_rsToggleBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("media-playback-pause")), QStringLiteral("启用 / 停用"), rsTab);
    m_rsDeleteBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("edit-delete")), QStringLiteral("删除"), rsTab);
    rsBtnCol->addWidget(rsAddBtn);
    rsBtnCol->addWidget(m_rsEditBtn);
    rsBtnCol->addWidget(m_rsToggleBtn);
    rsBtnCol->addWidget(m_rsDeleteBtn);
    rsBtnCol->addStretch(1);
    rsl->addLayout(rsBtnCol);

    connect(rsAddBtn, &QPushButton::clicked, this, [this]() { openRuleSetDialog(QString()); });
    connect(m_rsEditBtn, &QPushButton::clicked, this, [this]() {
        const QString id = selectedRowId(m_ruleSetsTable);
        if (!id.isEmpty()) openRuleSetDialog(id);
    });
    connect(m_rsToggleBtn, &QPushButton::clicked, this, [this]() {
        const QString id = selectedRowId(m_ruleSetsTable);
        if (!id.isEmpty()) toggleRuleSetEnabled(id);
    });
    connect(m_rsDeleteBtn, &QPushButton::clicked, this, [this]() {
        const QString id = selectedRowId(m_ruleSetsTable);
        if (!id.isEmpty()) deleteRuleSet(id);
    });
    updateRuleSetActionButtons();
    tabs->addTab(rsTab, QStringLiteral("远程规则集"));

    // Tab 3: Kernel 0x2024 Bypass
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
    m_bypassPortRanges = new QLineEdit(bypassBox);
    m_bypassPortRanges->setPlaceholderText(QStringLiteral("旁路端口范围，如 30000:31000"));
    m_bypassProxyOverride = new QLineEdit(bypassBox);
    m_bypassProxyOverride->setPlaceholderText(QStringLiteral("强制走代理覆盖 IP（优先级高于 GeoIP）"));

    form->addRow(QStringLiteral("GeoIP CN 旁路:"), m_bypassGeoIP);
    form->addRow(QStringLiteral("旁路接口:"), m_bypassIfaces);
    form->addRow(QStringLiteral("源 CIDR:"), m_bypassSrcCIDRs);
    form->addRow(QStringLiteral("目标 CIDR:"), m_bypassDstCIDRs);
    form->addRow(QStringLiteral("IPv6 后缀:"), m_bypassIPv6Suffixes);
    form->addRow(QStringLiteral("旁路端口:"), m_bypassPorts);
    form->addRow(QStringLiteral("旁路端口范围:"), m_bypassPortRanges);
    form->addRow(QStringLiteral("强制代理覆盖 IP:"), m_bypassProxyOverride);

    auto wireBypass = [this]() { syncBypassFromUI(); };
    connect(m_bypassGeoIP, &QCheckBox::toggled, this, wireBypass);
    for (auto* edit : {m_bypassIfaces, m_bypassSrcCIDRs, m_bypassDstCIDRs, m_bypassIPv6Suffixes, m_bypassPorts, m_bypassPortRanges, m_bypassProxyOverride}) {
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
    m_connTable = makeTable(
        {QStringLiteral("目标地址"), QStringLiteral("协议"), QStringLiteral("来源"), QStringLiteral("出口链路"), QStringLiteral("下载 / 上传")},
        split, 0);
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
    m_inspHost->setTextInteractionFlags(Qt::TextSelectableByMouse);
    m_inspMeta = new QLabel(QStringLiteral(""), inspector);
    setMuted(m_inspMeta);
    m_inspMeta->setWordWrap(true);
    m_inspMeta->setTextInteractionFlags(Qt::TextSelectableByMouse);

    auto* btnDirect = new QPushButton(QStringLiteral("加入直连规则"), inspector);
    auto* btnProxy = new QPushButton(QStringLiteral("加入代理规则"), inspector);
    auto* btnClose = new QPushButton(QIcon::fromTheme(QStringLiteral("window-close")), QStringLiteral("断开此连接"), inspector);

    connect(btnDirect, &QPushButton::clicked, this, [this]() {
        const QString directId = firstEnabledRouteId(false);
        if (directId.isEmpty()) {
            QMessageBox::warning(this, QStringLiteral("无法添加规则"), QStringLiteral("当前没有可用的直连路由。"));
            return;
        }
        quickAddRuleFromSelectedConn(directId);
    });
    connect(btnProxy, &QPushButton::clicked, this, [this]() {
        const QString proxyId = firstEnabledRouteId(true);
        if (proxyId.isEmpty()) {
            QMessageBox::warning(this, QStringLiteral("无法添加规则"), QStringLiteral("当前没有可用的代理路由（非 direct/block），请先创建并启用节点与路由。"));
            return;
        }
        quickAddRuleFromSelectedConn(proxyId);
    });
    connect(btnClose, &QPushButton::clicked, this, [this]() {
        if (m_selectedConnId.isEmpty()) return;
        m_client->closeConnection(m_selectedConnId, [this](const QJsonObject&, const QString&) { pollTelemetry(); });
    });

    il->addWidget(m_inspHost);
    il->addWidget(m_inspMeta);
    il->addStretch(1);
    il->addWidget(btnDirect);
    il->addWidget(btnProxy);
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

    // Tab 1: Bootstrap DNS, DNS Profiles & Local Proxies
    auto* netTab = new QWidget(tabs);
    auto* nl = new QVBoxLayout(netTab);
    nl->setContentsMargins(0, 8, 0, 0);
    nl->setSpacing(10);

    auto* bootBox = new QGroupBox(QStringLiteral("引导 DNS (Bootstrap)"), netTab);
    auto* bootLayout = new QHBoxLayout(bootBox);
    bootLayout->setSpacing(8);

    m_bootProtoCombo = new QComboBox(bootBox);
    m_bootProtoCombo->addItem(QStringLiteral("UDP"), QStringLiteral("udp"));
    m_bootProtoCombo->addItem(QStringLiteral("TCP"), QStringLiteral("tcp"));

    m_bootServerEdit = new QLineEdit(bootBox);
    m_bootServerEdit->setPlaceholderText(QStringLiteral("引导 DNS IP（如 1.1.1.1）"));

    m_bootPortSpin = new QSpinBox(bootBox);
    m_bootPortSpin->setRange(1, 65535);
    m_bootPortSpin->setValue(53);

    m_bootStrategyCombo = new QComboBox(bootBox);
    populateStrategyCombo(m_bootStrategyCombo, false);

    bootLayout->addWidget(new QLabel(QStringLiteral("协议:"), bootBox));
    bootLayout->addWidget(m_bootProtoCombo);
    bootLayout->addWidget(new QLabel(QStringLiteral("服务器 IP:"), bootBox));
    bootLayout->addWidget(m_bootServerEdit, 1);
    bootLayout->addWidget(new QLabel(QStringLiteral("端口:"), bootBox));
    bootLayout->addWidget(m_bootPortSpin);
    bootLayout->addWidget(new QLabel(QStringLiteral("解析策略:"), bootBox));
    bootLayout->addWidget(m_bootStrategyCombo);

    connect(m_bootProtoCombo, &QComboBox::currentIndexChanged, this, [this]() { syncBootstrapFromUI(); });
    connect(m_bootServerEdit, &QLineEdit::textEdited, this, [this]() { syncBootstrapFromUI(); });
    connect(m_bootPortSpin, &QSpinBox::valueChanged, this, [this]() { syncBootstrapFromUI(); });
    connect(m_bootStrategyCombo, &QComboBox::currentIndexChanged, this, [this]() { syncBootstrapFromUI(); });
    nl->addWidget(bootBox);

    // DNS Profiles section
    auto* dnsHdr = new QHBoxLayout();
    dnsHdr->addWidget(makeSectionLabel(QStringLiteral("DNS 方案"), netTab));
    dnsHdr->addStretch(1);
    auto* dnsAddBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("list-add")), QStringLiteral("添加"), netTab);
    m_dnsEditBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("document-edit")), QStringLiteral("编辑"), netTab);
    m_dnsToggleBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("media-playback-pause")), QStringLiteral("启用 / 停用"), netTab);
    m_dnsDeleteBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("edit-delete")), QStringLiteral("删除"), netTab);
    dnsHdr->addWidget(dnsAddBtn);
    dnsHdr->addWidget(m_dnsEditBtn);
    dnsHdr->addWidget(m_dnsToggleBtn);
    dnsHdr->addWidget(m_dnsDeleteBtn);
    nl->addLayout(dnsHdr);

    m_dnsTable = makeTable(
        {QStringLiteral("DNS 方案"), QStringLiteral("协议"), QStringLiteral("服务器"), QStringLiteral("地址策略"), QStringLiteral("状态")},
        netTab, 2);
    nl->addWidget(m_dnsTable, 1);

    connect(m_dnsTable, &QTableWidget::currentCellChanged, this, [this](int, int, int, int) { updateDnsActionButtons(); });
    connect(m_dnsTable, &QTableWidget::cellDoubleClicked, this, [this](int, int) {
        const QString id = selectedRowId(m_dnsTable);
        if (!id.isEmpty()) openDnsProfileDialog(id);
    });
    connect(dnsAddBtn, &QPushButton::clicked, this, [this]() { openDnsProfileDialog({}); });
    connect(m_dnsEditBtn, &QPushButton::clicked, this, [this]() {
        const QString id = selectedRowId(m_dnsTable);
        if (!id.isEmpty()) openDnsProfileDialog(id);
    });
    connect(m_dnsToggleBtn, &QPushButton::clicked, this, [this]() {
        const QString id = selectedRowId(m_dnsTable);
        if (!id.isEmpty()) toggleDnsProfileEnabled(id);
    });
    connect(m_dnsDeleteBtn, &QPushButton::clicked, this, [this]() {
        const QString id = selectedRowId(m_dnsTable);
        if (!id.isEmpty()) deleteDnsProfile(id);
    });
    updateDnsActionButtons();

    // Local Proxies section
    auto* lpHdr = new QHBoxLayout();
    lpHdr->addWidget(makeSectionLabel(QStringLiteral("本地入站代理"), netTab));
    lpHdr->addStretch(1);
    auto* lpAddBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("list-add")), QStringLiteral("添加"), netTab);
    m_lpEditBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("document-edit")), QStringLiteral("编辑"), netTab);
    m_lpToggleBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("media-playback-pause")), QStringLiteral("启用 / 停用"), netTab);
    m_lpDeleteBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("edit-delete")), QStringLiteral("删除"), netTab);
    lpHdr->addWidget(lpAddBtn);
    lpHdr->addWidget(m_lpEditBtn);
    lpHdr->addWidget(m_lpToggleBtn);
    lpHdr->addWidget(m_lpDeleteBtn);
    nl->addLayout(lpHdr);

    m_localProxyTable = makeTable(
        {QStringLiteral("本地入站"), QStringLiteral("协议"), QStringLiteral("监听地址"), QStringLiteral("端口"), QStringLiteral("启用")},
        netTab, 0);
    nl->addWidget(m_localProxyTable, 1);

    connect(m_localProxyTable, &QTableWidget::currentCellChanged, this, [this](int, int, int, int) { updateLocalProxyActionButtons(); });
    connect(m_localProxyTable, &QTableWidget::cellDoubleClicked, this, [this](int, int) {
        const QString id = selectedRowId(m_localProxyTable);
        if (!id.isEmpty()) openLocalProxyDialog(id);
    });
    connect(lpAddBtn, &QPushButton::clicked, this, [this]() { openLocalProxyDialog({}); });
    connect(m_lpEditBtn, &QPushButton::clicked, this, [this]() {
        const QString id = selectedRowId(m_localProxyTable);
        if (!id.isEmpty()) openLocalProxyDialog(id);
    });
    connect(m_lpToggleBtn, &QPushButton::clicked, this, [this]() {
        const QString id = selectedRowId(m_localProxyTable);
        if (!id.isEmpty()) toggleLocalProxyEnabled(id);
    });
    connect(m_lpDeleteBtn, &QPushButton::clicked, this, [this]() {
        const QString id = selectedRowId(m_localProxyTable);
        if (!id.isEmpty()) deleteLocalProxy(id);
    });
    updateLocalProxyActionButtons();

    tabs->addTab(netTab, QStringLiteral("DNS 与本地入站"));

    // Tab 2: System & Raw JSON
    auto* sysTab = new QWidget(tabs);
    auto* sl = new QVBoxLayout(sysTab);
    sl->setContentsMargins(0, 8, 0, 0);
    sl->setSpacing(10);

    auto* sysBox = new QGroupBox(QStringLiteral("系统与运行参数"), sysTab);
    auto* sysCols = new QHBoxLayout(sysBox);
    sysCols->setSpacing(16);

    auto* leftForm = new QFormLayout();
    leftForm->setSpacing(8);
    m_logLevelCombo = new QComboBox(sysBox);
    m_logLevelCombo->addItem(QStringLiteral("错误 (Error)"), QStringLiteral("error"));
    m_logLevelCombo->addItem(QStringLiteral("警告 (Warn)"), QStringLiteral("warn"));
    m_logLevelCombo->addItem(QStringLiteral("信息 (Info)"), QStringLiteral("info"));
    m_logLevelCombo->addItem(QStringLiteral("调试 (Debug)"), QStringLiteral("debug"));

    m_defaultIfaceEdit = new QLineEdit(sysBox);
    m_defaultIfaceEdit->setPlaceholderText(QStringLiteral("留空则自动探测默认网卡"));

    m_dnsCacheCapSpin = new QSpinBox(sysBox);
    m_dnsCacheCapSpin->setRange(0, 10000000);
    m_dnsCacheCapSpin->setSingleStep(1024);
    m_dnsCacheCapSpin->setSpecialValueText(QStringLiteral("默认 (0)"));
    m_dnsCacheCapSpin->setToolTip(QStringLiteral("0 表示使用默认容量，自定义范围 1024..10000000"));

    m_dnsCachePersistCheck = new QCheckBox(QStringLiteral("持久化 DNS 缓存"), sysBox);
    m_dnsOptimisticCheck = new QCheckBox(QStringLiteral("启用乐观 DNS 缓存"), sysBox);

    leftForm->addRow(QStringLiteral("日志级别:"), m_logLevelCombo);
    leftForm->addRow(QStringLiteral("默认出口接口:"), m_defaultIfaceEdit);
    leftForm->addRow(QStringLiteral("DNS 缓存容量:"), m_dnsCacheCapSpin);
    leftForm->addRow(QStringLiteral("缓存持久化:"), m_dnsCachePersistCheck);
    leftForm->addRow(QStringLiteral("乐观缓存:"), m_dnsOptimisticCheck);

    auto* rightForm = new QFormLayout();
    rightForm->setSpacing(8);
    m_probeDirectEdit = new QLineEdit(sysBox);
    m_probeDirectEdit->setPlaceholderText(QStringLiteral("https://www.baidu.com/"));
    m_probeProxyEdit = new QLineEdit(sysBox);
    m_probeProxyEdit->setPlaceholderText(QStringLiteral("https://www.google.com/generate_204"));
    m_speedtestProxyEdit = new QLineEdit(sysBox);
    m_speedtestProxyEdit->setPlaceholderText(QStringLiteral("https://speed.cloudflare.com/__down?bytes=1000000"));
    m_infraDomainsEdit = new QLineEdit(sysBox);
    m_infraDomainsEdit->setPlaceholderText(QStringLiteral("逗号分隔的基础设施直连域名"));

    rightForm->addRow(QStringLiteral("直连探测 URL:"), m_probeDirectEdit);
    rightForm->addRow(QStringLiteral("代理探测 URL:"), m_probeProxyEdit);
    rightForm->addRow(QStringLiteral("测速 URL:"), m_speedtestProxyEdit);
    rightForm->addRow(QStringLiteral("基础设施直连域名:"), m_infraDomainsEdit);

    sysCols->addLayout(leftForm, 1);
    sysCols->addLayout(rightForm, 1);

    connect(m_logLevelCombo, &QComboBox::currentIndexChanged, this, [this]() { syncMainSettingsFromUI(); });
    connect(m_dnsCacheCapSpin, &QSpinBox::valueChanged, this, [this]() { syncMainSettingsFromUI(); });
    connect(m_dnsCachePersistCheck, &QCheckBox::toggled, this, [this]() { syncMainSettingsFromUI(); });
    connect(m_dnsOptimisticCheck, &QCheckBox::toggled, this, [this]() { syncMainSettingsFromUI(); });
    for (auto* edit : {m_defaultIfaceEdit, m_infraDomainsEdit, m_probeDirectEdit, m_probeProxyEdit, m_speedtestProxyEdit}) {
        connect(edit, &QLineEdit::textEdited, this, [this]() { syncMainSettingsFromUI(); });
    }
    sl->addWidget(sysBox);

    auto* rawHdr = new QHBoxLayout();
    rawHdr->addWidget(makeSectionLabel(QStringLiteral("原始 Canonical JSON 配置"), sysTab));
    m_rawJsonStatusLabel = new QLabel(QString(), sysTab);
    setMuted(m_rawJsonStatusLabel);
    rawHdr->addWidget(m_rawJsonStatusLabel, 1);
    auto* validateRawBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("dialog-information")), QStringLiteral("校验 JSON"), sysTab);
    auto* applyRawBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("dialog-ok-apply")), QStringLiteral("应用原始 JSON"), sysTab);
    rawHdr->addWidget(validateRawBtn);
    rawHdr->addWidget(applyRawBtn);
    sl->addLayout(rawHdr);

    m_rawJsonEditor = new QPlainTextEdit(sysTab);
    setMono(m_rawJsonEditor);
    sl->addWidget(m_rawJsonEditor, 1);

    connect(m_rawJsonEditor, &QPlainTextEdit::textChanged, this, [this]() {
        if (m_syncing || m_updatingRawJson) return;
        m_rawJsonDirty = true;
        m_dirty = true;
        m_pendingBar->setVisible(true);
        m_pendingLabel->setText(QStringLiteral("原始 JSON 已手动修改 — 点击「校验 JSON」或「应用原始 JSON」"));
        m_rawJsonStatusLabel->setText(QStringLiteral("已手动修改（未应用）"));
    });
    connect(validateRawBtn, &QPushButton::clicked, this, &MainWindow::validateRawJson);
    connect(applyRawBtn, &QPushButton::clicked, this, [this]() {
        m_rawJsonDirty = true;
        applyDraft();
    });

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

void MainWindow::setRawJsonText(const QString& text) {
    m_updatingRawJson = true;
    m_rawJsonEditor->setPlainText(text);
    m_updatingRawJson = false;
}

void MainWindow::markDirty() {
    if (m_syncing) return;
    m_dirty = true;
    m_pendingBar->setVisible(true);
    m_pendingLabel->setText(QStringLiteral("有未应用的配置更改 — 正在校验..."));
    const QString doc = QString::fromUtf8(QJsonDocument(m_draftIntent).toJson(QJsonDocument::Indented));
    if (!m_rawJsonDirty) {
        setRawJsonText(doc);
        if (m_rawJsonStatusLabel) m_rawJsonStatusLabel->clear();
    }
    const QString validatePayload = m_rawJsonDirty ? m_rawJsonEditor->toPlainText() : doc;
    QPointer<MainWindow> self(this);
    m_client->validateDocument(validatePayload, [self](const QJsonObject& resp, const QString& err) {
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
            self->refreshPendingDiff();
        } else if (!val.isEmpty()) {
            self->m_pendingLabel->setText(QStringLiteral("校验未通过（%1 个错误，%2 条告警）").arg(errs).arg(warns));
        } else {
            self->m_pendingLabel->setText(QStringLiteral("校验未通过: %1").arg(resp.value("error").toString()));
        }
    });
}

void MainWindow::discardDraft() {
    m_rawJsonDirty = false;
    m_draftIntent = m_savedIntent;
    m_dirty = false;
    m_pendingBar->setVisible(false);
    if (m_rawJsonStatusLabel) m_rawJsonStatusLabel->clear();
    syncIntentToViews();
}

void MainWindow::applyDraft() {
    QString doc;
    if (m_rawJsonDirty) {
        QJsonParseError err{};
        const auto parsed = QJsonDocument::fromJson(m_rawJsonEditor->toPlainText().toUtf8(), &err);
        if (err.error != QJsonParseError::NoError || !parsed.isObject()) {
            QMessageBox::warning(this, QStringLiteral("JSON 语法错误"),
                                 QStringLiteral("第 %1 字节处解析失败：%2").arg(err.offset).arg(err.errorString()));
            return;
        }
        m_draftIntent = parsed.object();
        doc = m_rawJsonEditor->toPlainText();
    } else {
        doc = QString::fromUtf8(QJsonDocument(m_draftIntent).toJson(QJsonDocument::Indented));
    }

    QPointer<MainWindow> self(this);
    m_client->applyDocument(doc, m_revision, [self](const QJsonObject& resp, const QString& err) {
        if (!self) return;
        if (!err.isEmpty() || !resp.value("ok").toBool()) {
            const QString msg = err.isEmpty() ? self->formatValidationIssues(resp) : err;
            QMessageBox::warning(self, QStringLiteral("应用失败"), msg);
            return;
        }
        self->m_rawJsonDirty = false;
        self->m_dirty = false;
        self->m_pendingBar->setVisible(false);
        if (self->m_rawJsonStatusLabel) self->m_rawJsonStatusLabel->clear();
        self->refreshState();
    });
}

void MainWindow::validateRawJson() {
    QJsonParseError err{};
    const QString rawText = m_rawJsonEditor->toPlainText();
    const auto parsed = QJsonDocument::fromJson(rawText.toUtf8(), &err);
    if (err.error != QJsonParseError::NoError || !parsed.isObject()) {
        const QString msg = QStringLiteral("JSON 语法错误（偏移 %1）：%2").arg(err.offset).arg(err.errorString());
        if (m_rawJsonStatusLabel) m_rawJsonStatusLabel->setText(msg);
        QMessageBox::warning(this, QStringLiteral("JSON 校验失败"), msg);
        return;
    }

    QPointer<MainWindow> self(this);
    m_client->validateDocument(rawText, [self](const QJsonObject& resp, const QString& netErr) {
        if (!self) return;
        if (!netErr.isEmpty()) {
            if (self->m_rawJsonStatusLabel) self->m_rawJsonStatusLabel->setText(QStringLiteral("无法连接 steerd 进行校验"));
            QMessageBox::warning(self, QStringLiteral("JSON 校验失败"), netErr);
            return;
        }
        const auto val = resp.value("validation").toObject();
        const int errs = val.value("errors").toArray().size();
        const int warns = val.value("warnings").toArray().size();
        if (resp.value("ok").toBool()) {
            const QString summary = QStringLiteral("JSON 校验通过（%1 条告警）").arg(warns);
            if (self->m_rawJsonStatusLabel) self->m_rawJsonStatusLabel->setText(summary);
            if (warns > 0) {
                QMessageBox::information(self, QStringLiteral("JSON 校验通过"), self->formatValidationIssues(resp));
            } else {
                QMessageBox::information(self, QStringLiteral("JSON 校验通过"), QStringLiteral("Canonical JSON 语法与配置语义均已通过校验。"));
            }
        } else {
            const QString summary = QStringLiteral("校验未通过（%1 个错误，%2 条告警）").arg(errs).arg(warns);
            if (self->m_rawJsonStatusLabel) self->m_rawJsonStatusLabel->setText(summary);
            QMessageBox::warning(self, QStringLiteral("JSON 校验未通过"), self->formatValidationIssues(resp));
        }
    });
}

QString MainWindow::formatValidationIssues(const QJsonObject& resp) const {
    QStringList lines;
    const QString topErr = resp.value("error").toString();
    if (!topErr.isEmpty()) lines.append(topErr);
    const auto val = resp.value("validation").toObject();
    const auto errs = val.value("errors").toArray();
    if (!errs.isEmpty()) {
        if (!lines.isEmpty()) lines.append(QString());
        lines.append(QStringLiteral("错误:"));
        for (const auto& ev : errs) {
            const auto e = ev.toObject();
            const QString target = e.value("object_id").toString().isEmpty()
                ? e.value("object_type").toString()
                : QStringLiteral("%1/%2").arg(e.value("object_type").toString(), e.value("object_id").toString());
            const QString opt = e.value("option").toString();
            lines.append(QStringLiteral("• [%1] %2%3: %4")
                .arg(e.value("code").toString(),
                     target,
                     opt.isEmpty() ? QString() : (QStringLiteral(".") + opt),
                     e.value("message").toString()));
        }
    }
    const auto warns = val.value("warnings").toArray();
    if (!warns.isEmpty()) {
        if (!lines.isEmpty()) lines.append(QString());
        lines.append(QStringLiteral("告警:"));
        for (const auto& wv : warns) {
            const auto w = wv.toObject();
            lines.append(QStringLiteral("• [%1] %2").arg(w.value("code").toString(), w.value("message").toString()));
        }
    }
    return lines.join('\n');
}

void MainWindow::refreshState() {
    QPointer<MainWindow> self(this);
    m_client->fetchState([self](const QJsonObject& resp, const QString& err) {
        if (!self) return;
        if (!err.isEmpty()) {
            self->m_daemonConnected = false;
            self->clearTelemetryUI(true, err);
            return;
        }
        if (!resp.value("ok").toBool()) {
            self->m_topStatusLabel->setText(resp.value("error").toString() + QStringLiteral("  "));
            self->statusBar()->showMessage(resp.value("error").toString());
            return;
        }
        self->m_daemonConnected = true;
        self->updateStatusUI(resp);
        self->refreshSubscriptionNodes();
    });
}

void MainWindow::pollTelemetry() {
    QPointer<MainWindow> self(this);
    m_client->fetchTelemetry([self](const QJsonObject& resp, const QString& err) {
        if (!self) return;
        if (!err.isEmpty() || !resp.value("ok").toBool()) {
            self->m_daemonConnected = false;
            self->clearTelemetryUI(true, err.isEmpty() ? resp.value("error").toString() : err);
            return;
        }
        const bool reconnected = !self->m_daemonConnected;
        self->m_daemonConnected = true;
        self->updateTelemetryUI(resp.value("payload").toObject());
        if (reconnected) {
            self->refreshState();
        }
    });
}

void MainWindow::clearTelemetryUI(bool daemonDisconnected, const QString& statusMsg) {
    m_prevDownBytes = 0;
    m_prevUpBytes = 0;
    m_hasPrevBytes = false;

    const QString zeroRate = QStringLiteral("↓ 0 B/s  ↑ 0 B/s");
    m_topRateLabel->setText(zeroRate + QStringLiteral("  "));
    m_metricRate->setText(zeroRate);
    m_throughputChart->pushSample(0.0, 0.0);

    if (daemonDisconnected) {
        m_topStatusLabel->setText(QStringLiteral("未连接 steerd  "));
        m_metricHealth->setText(QStringLiteral("离线"));
        m_metricTraffic->setText(QStringLiteral("—"));
        m_metricBypassPct->setText(QStringLiteral("—"));
        m_ratioChart->setBytes(0, 0);
        m_ratioSummary->setText(QStringLiteral("内核 0x2024 旁路 0 B · 代理隧道 0 B"));
        m_sidebarProxyTotal->setText(QStringLiteral("代理流量: 0 B"));
        m_sidebarBypassTotal->setText(QStringLiteral("内核旁路: 0 B"));
        statusBar()->showMessage(statusMsg.isEmpty() ? QStringLiteral("未连接 steerd") : statusMsg);
    }

    m_proxies = QJsonObject();
    syncOverviewRoutesTable();
    m_connections = QJsonArray();
    rebuildConnectionsTable();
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
                                 err.isEmpty() ? self->formatValidationIssues(resp) : err);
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
    m_metricHealth->setText(m_enabled ? (healthy ? QStringLiteral("健康") : QStringLiteral("未就绪")) : QStringLiteral("已暂停"));
    statusBar()->showMessage(m_enabled
        ? (healthy ? QStringLiteral("已连接 steerd · 运行中") : QStringLiteral("已连接 steerd · 服务未就绪"))
        : QStringLiteral("已连接 steerd · 已暂停"));

    syncIntentToViews();
}

void MainWindow::updateTelemetryUI(const QJsonObject& snap) {
    const bool available = snap.value("available").toBool();
    const quint64 bypassBytes = static_cast<quint64>(snap.value("kernel_bypass").toObject().value("bytes").toDouble());

    if (!available) {
        m_prevDownBytes = 0;
        m_prevUpBytes = 0;
        m_hasPrevBytes = false;
        m_throughputChart->pushSample(0.0, 0.0);
        m_ratioChart->setBytes(bypassBytes, 0);
        const QString zeroRate = QStringLiteral("↓ 0 B/s  ↑ 0 B/s");
        m_topRateLabel->setText(zeroRate + QStringLiteral("  "));
        m_metricRate->setText(zeroRate);
        m_metricTraffic->setText(QStringLiteral("%1 / %2").arg(formatBytes(0), formatBytes(bypassBytes)));
        m_metricBypassPct->setText(bypassBytes > 0 ? QStringLiteral("100.0%") : QStringLiteral("0.0%"));
        m_ratioSummary->setText(QStringLiteral("内核 0x2024 旁路 %1 · 代理隧道 %2").arg(formatBytes(bypassBytes), formatBytes(0)));
        m_sidebarProxyTotal->setText(QStringLiteral("代理流量: %1").arg(formatBytes(0)));
        m_sidebarBypassTotal->setText(QStringLiteral("内核旁路: %1").arg(formatBytes(bypassBytes)));
        m_proxies = QJsonObject();
        syncOverviewRoutesTable();
        m_connections = QJsonArray();
        rebuildConnectionsTable();
        return;
    }

    const quint64 downTotal = static_cast<quint64>(snap.value("download_total").toDouble());
    const quint64 upTotal = static_cast<quint64>(snap.value("upload_total").toDouble());
    const quint64 proxyTotal = downTotal + upTotal;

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

    m_proxies = snap.value("proxies").toObject();
    syncOverviewRoutesTable();

    m_connections = snap.value("connections").toArray();
    rebuildConnectionsTable();
}

QString MainWindow::generateUniqueId(const QString& prefix) const {
    QSet<QString> used;
    const QString mainId = m_draftIntent.value("main").toObject().value("id").toString();
    if (!mainId.isEmpty()) used.insert(mainId);
    const QString bootId = m_draftIntent.value("bootstrap").toObject().value("id").toString();
    if (!bootId.isEmpty()) used.insert(bootId);
    for (const char* key : {"nodes", "subscriptions", "routes", "dns_profiles", "local_proxies", "rule_sets", "rules", "wireguard_tunnels"}) {
        for (const auto& v : m_draftIntent.value(QLatin1String(key)).toArray()) {
            const QString id = v.toObject().value("id").toString();
            if (!id.isEmpty()) used.insert(id);
        }
    }
    for (const auto& v : m_subscriptionNodes) {
        const QString id = v.toObject().value("id").toString();
        if (!id.isEmpty()) used.insert(id);
    }
    QString cleanPrefix = prefix.toLower();
    if (cleanPrefix.isEmpty() || !cleanPrefix.at(0).isLetter() || cleanPrefix.at(0).unicode() > 127) {
        cleanPrefix = QStringLiteral("item");
    }
    cleanPrefix.truncate(20);
    for (int i = 1; ; ++i) {
        const QString candidate = QStringLiteral("%1-%2").arg(cleanPrefix).arg(i);
        if (!used.contains(candidate)) return candidate;
    }
}

QString MainWindow::firstEnabledDnsProfileId() const {
    for (const auto& v : m_draftIntent.value("dns_profiles").toArray()) {
        const auto obj = v.toObject();
        if (obj.value("enabled").toBool() && !obj.value("id").toString().isEmpty()) {
            return obj.value("id").toString();
        }
    }
    return {};
}

QString MainWindow::firstEnabledRouteId(bool proxyOnly) const {
    for (const auto& v : m_draftIntent.value("routes").toArray()) {
        const auto obj = v.toObject();
        if (!obj.value("enabled").toBool()) continue;
        const QString kind = obj.value("kind").toString();
        const QString id = obj.value("id").toString();
        if (id.isEmpty()) continue;
        if (proxyOnly) {
            if (kind != QLatin1String("direct") && kind != QLatin1String("block")) return id;
        } else {
            if (kind == QLatin1String("direct")) return id;
        }
    }
    return {};
}

QString MainWindow::routeDisplayName(const QJsonObject& route) const {
    const QString id = route.value("id").toString();
    const QString name = route.value("name").toString().trimmed();
    if (!name.isEmpty()) return name;
    const QString kind = route.value("kind").toString();
    if (kind == QLatin1String("direct") || id == QLatin1String("direct")) return QStringLiteral("直连");
    if (kind == QLatin1String("block") || id == QLatin1String("block")) return QStringLiteral("拦截");
    return id;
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
    m_bypassPortRanges->setText(joinJsonArray(bypass.value("port_ranges").toArray()));
    m_bypassProxyOverride->setText(joinJsonArray(bypass.value("proxy_override_ips").toArray()));

    const QJsonArray allNodes = combinedNodesArray();
    const QHash<QString, QString> nodeNames = buildIdNameMap(allNodes);
    const QHash<QString, QString> subNames = buildIdNameMap(m_draftIntent.value("subscriptions").toArray());
    const QHash<QString, QString> wgNames = buildIdNameMap(m_draftIntent.value("wireguard_tunnels").toArray());
    QHash<QString, QString> routeNames;
    for (const auto& v : m_draftIntent.value("routes").toArray()) {
        const auto o = v.toObject();
        routeNames.insert(o.value("id").toString(), routeDisplayName(o));
    }
    auto resolveNode = [&](const QString& id) { return nodeNames.value(id, wgNames.value(id, id)); };

    const auto routes = m_draftIntent.value("routes").toArray();
    const QString prevNewRuleRoute = m_newRuleRoute->currentData().toString();
    const int prevRouteRow = m_routesTable->currentRow();

    {
        QSignalBlocker blocker(m_routesTable);
        m_routesTable->setRowCount(routes.size());
    }
    m_newRuleRoute->clear();
    int firstProxyComboIdx = -1;

    for (int i = 0; i < routes.size(); ++i) {
        const auto r = routes[i].toObject();
        const QString id = r.value("id").toString();
        const QString name = routeDisplayName(r);
        const bool enabled = r.value("enabled").toBool();
        const QString kind = r.value("kind").toString();
        const QString kindDisplay = localizeRouteMode(r);

        if (enabled) {
            m_newRuleRoute->addItem(name, id);
            if (firstProxyComboIdx < 0 && kind != QLatin1String("direct") && kind != QLatin1String("block")) {
                firstProxyComboIdx = m_newRuleRoute->count() - 1;
            }
        }

        QStringList primaryNames;
        for (const QString& nid : routePrimaryNodeIds(r)) {
            primaryNames.append(resolveNode(nid));
        }
        QString primary = primaryNames.join(QStringLiteral(" → "));
        if (primary.isEmpty()) primary = resolveNode(r.value("tunnel").toString());
        if (primary.isEmpty()) {
            primary = (kind == QLatin1String("direct") || kind == QLatin1String("block"))
                ? kindDisplay
                : QStringLiteral("—");
        }

        QStringList udpNames;
        for (const QString& uid : routeUdpNodeIds(r)) {
            udpNames.append(resolveNode(uid));
        }
        const QString udp = (kind == QLatin1String("single"))
            ? (udpNames.isEmpty() ? QStringLiteral("同主节点") : udpNames.join(QStringLiteral(" → ")))
            : QStringLiteral("—");
        const QString rawDetour = r.value("detour").toString();
        const QString detour = rawDetour.isEmpty() ? QStringLiteral("—") : routeNames.value(rawDetour, rawDetour);
        const QString statusText = enabled ? QStringLiteral("启用") : QStringLiteral("停用");

        auto* routeNameItem = new QTableWidgetItem(name);
        routeNameItem->setData(Qt::UserRole, id);
        auto* primaryItem = new QTableWidgetItem(primary);
        primaryItem->setToolTip(formatNodeListTooltip(QStringLiteral("候选节点池"), primaryNames, primary));
        auto* udpItem = new QTableWidgetItem(udp);
        udpItem->setToolTip(formatNodeListTooltip(QStringLiteral("UDP 节点池"), udpNames, udp));

        m_routesTable->setItem(i, 0, routeNameItem);
        m_routesTable->setItem(i, 1, new QTableWidgetItem(kindDisplay));
        m_routesTable->setItem(i, 2, primaryItem);
        m_routesTable->setItem(i, 3, udpItem);
        m_routesTable->setItem(i, 4, new QTableWidgetItem(detour));
        m_routesTable->setItem(i, 5, new QTableWidgetItem(statusText));
    }
    syncOverviewRoutesTable();

    if (!prevNewRuleRoute.isEmpty()) {
        const int idx = m_newRuleRoute->findData(prevNewRuleRoute);
        if (idx >= 0) m_newRuleRoute->setCurrentIndex(idx);
        else if (firstProxyComboIdx >= 0) m_newRuleRoute->setCurrentIndex(firstProxyComboIdx);
    } else if (firstProxyComboIdx >= 0) {
        m_newRuleRoute->setCurrentIndex(firstProxyComboIdx);
    }
    if (prevRouteRow >= 0 && prevRouteRow < m_routesTable->rowCount()) {
        m_routesTable->setCurrentCell(prevRouteRow, 0);
    }
    updateRouteActionButtons();

    const auto subs = m_draftIntent.value("subscriptions").toArray();
    const QString prevSubId = selectedRowId(m_subsTable);
    int restoreSubRow = -1;
    {
        QSignalBlocker blocker(m_subsTable);
        m_subsTable->setRowCount(subs.size());
        for (int i = 0; i < subs.size(); ++i) {
            const auto s = subs[i].toObject();
            const QString id = s.value("id").toString();
            if (!prevSubId.isEmpty() && id == prevSubId) restoreSubRow = i;
            const QUrl subUrl(s.value("url").toString());
            const QString mode = s.value("mode").toString() == QLatin1String("policy")
                ? QStringLiteral("完整分流策略")
                : QStringLiteral("仅节点");
            auto* nameItem = new QTableWidgetItem(nonEmpty(s.value("name").toString(), id));
            nameItem->setData(Qt::UserRole, id);
            m_subsTable->setItem(i, 0, nameItem);
            m_subsTable->setItem(i, 1, new QTableWidgetItem(mode));
            m_subsTable->setItem(i, 2, new QTableWidgetItem(subUrl.host().isEmpty() ? s.value("url").toString() : subUrl.host()));
            m_subsTable->setItem(i, 3, new QTableWidgetItem(nonEmpty(s.value("update_interval").toString(), QStringLiteral("6h"))));
            m_subsTable->setItem(i, 4, new QTableWidgetItem(s.value("enabled").toBool() ? QStringLiteral("启用") : QStringLiteral("停用")));
        }
    }
    if (restoreSubRow >= 0) m_subsTable->setCurrentCell(restoreSubRow, 0);
    updateSubscriptionActionButtons();

    const auto nodes = allNodes;
    m_nodesTable->setRowCount(nodes.size());
    for (int i = 0; i < nodes.size(); ++i) {
        const auto n = nodes[i].toObject();
        const bool stale = n.value("pinned_stale").toBool();
        const QString srcSub = n.value("source_subscription").toString();
        const QString type = n.value("type").toString();
        const QString server = n.value("server").toString();
        const int port = n.value("server_port").toInt();
        const QString endpoint = (type == QLatin1String("tor") || server.isEmpty())
            ? QStringLiteral("—")
            : QStringLiteral("%1:%2").arg(server).arg(port);
        m_nodesTable->setItem(i, 0, new QTableWidgetItem(nonEmpty(n.value("name").toString(), n.value("id").toString())));
        m_nodesTable->setItem(i, 1, new QTableWidgetItem(localizeNodeType(type)));
        m_nodesTable->setItem(i, 2, new QTableWidgetItem(endpoint));
        m_nodesTable->setItem(i, 3, new QTableWidgetItem(srcSub.isEmpty() ? QStringLiteral("手动") : subNames.value(srcSub, srcSub)));
        m_nodesTable->setItem(i, 4, new QTableWidgetItem(stale ? QStringLiteral("订阅已失联") : (n.value("enabled").toBool() ? QStringLiteral("正常") : QStringLiteral("停用"))));
    }

    const auto wgs = m_draftIntent.value("wireguard_tunnels").toArray();
    m_wgTable->setRowCount(wgs.size());
    for (int i = 0; i < wgs.size(); ++i) {
        const auto w = wgs[i].toObject();
        QString name = nonEmpty(w.value("name").toString(), w.value("id").toString());
        if (!w.value("enabled").toBool()) name += QStringLiteral(" (停用)");
        const int listenPort = w.value("listen_port").toInt();
        const int accessCount = w.value("access").toArray().size();
        m_wgTable->setItem(i, 0, new QTableWidgetItem(name));
        m_wgTable->setItem(i, 1, new QTableWidgetItem(joinJsonArray(w.value("address").toArray())));
        m_wgTable->setItem(i, 2, new QTableWidgetItem(listenPort > 0 ? QString::number(listenPort) : QStringLiteral("自动")));
        m_wgTable->setItem(i, 3, new QTableWidgetItem(QString::number(w.value("peers").toArray().size())));
        m_wgTable->setItem(i, 4, new QTableWidgetItem(accessCount > 0 ? QStringLiteral("%1 条").arg(accessCount) : QStringLiteral("无")));
    }

    // Bootstrap DNS
    const auto boot = m_draftIntent.value("bootstrap").toObject();
    const int bProtoIdx = m_bootProtoCombo->findData(boot.value("protocol").toString(QStringLiteral("udp")));
    m_bootProtoCombo->setCurrentIndex(bProtoIdx >= 0 ? bProtoIdx : 0);
    m_bootServerEdit->setText(boot.value("server").toString());
    m_bootPortSpin->setValue(boot.value("server_port").toInt(53) > 0 ? boot.value("server_port").toInt(53) : 53);
    const int bStratIdx = m_bootStrategyCombo->findData(boot.value("strategy").toString(QStringLiteral("prefer_ipv4")));
    m_bootStrategyCombo->setCurrentIndex(bStratIdx >= 0 ? bStratIdx : 0);

    // DNS Profiles table
    const auto dnsList = m_draftIntent.value("dns_profiles").toArray();
    const int prevDnsRow = m_dnsTable->currentRow();
    {
        QSignalBlocker blocker(m_dnsTable);
        m_dnsTable->setRowCount(dnsList.size());
        for (int i = 0; i < dnsList.size(); ++i) {
            const auto d = dnsList[i].toObject();
            const QString id = d.value("id").toString();
            const QString proto = d.value("protocol").toString();
            auto* nameItem = new QTableWidgetItem(nonEmpty(d.value("name").toString(), id));
            nameItem->setData(Qt::UserRole, id);
            QString serverDisp = QStringLiteral("%1:%2").arg(d.value("server").toString()).arg(d.value("server_port").toInt());
            if (!d.value("path").toString().isEmpty()) serverDisp += d.value("path").toString();
            m_dnsTable->setItem(i, 0, nameItem);
            m_dnsTable->setItem(i, 1, new QTableWidgetItem(localizeDnsProtocol(proto)));
            m_dnsTable->setItem(i, 2, new QTableWidgetItem(serverDisp));
            m_dnsTable->setItem(i, 3, new QTableWidgetItem(localizeStrategy(d.value("domain_strategy").toString())));
            m_dnsTable->setItem(i, 4, new QTableWidgetItem(d.value("enabled").toBool() ? QStringLiteral("启用") : QStringLiteral("停用")));
        }
    }
    if (prevDnsRow >= 0 && prevDnsRow < m_dnsTable->rowCount()) {
        m_dnsTable->setCurrentCell(prevDnsRow, 0);
    }
    updateDnsActionButtons();

    // Local Proxies table
    const auto lps = m_draftIntent.value("local_proxies").toArray();
    const int prevLpRow = m_localProxyTable->currentRow();
    {
        QSignalBlocker blocker(m_localProxyTable);
        m_localProxyTable->setRowCount(lps.size());
        for (int i = 0; i < lps.size(); ++i) {
            const auto lp = lps[i].toObject();
            const QString id = lp.value("id").toString();
            auto* nameItem = new QTableWidgetItem(nonEmpty(lp.value("name").toString(), id));
            nameItem->setData(Qt::UserRole, id);
            m_localProxyTable->setItem(i, 0, nameItem);
            m_localProxyTable->setItem(i, 1, new QTableWidgetItem(localizeLocalProxyProtocol(lp.value("protocol").toString())));
            m_localProxyTable->setItem(i, 2, new QTableWidgetItem(lp.value("listen").toString()));
            m_localProxyTable->setItem(i, 3, new QTableWidgetItem(QString::number(lp.value("listen_port").toInt())));
            m_localProxyTable->setItem(i, 4, new QTableWidgetItem(lp.value("enabled").toBool() ? QStringLiteral("启用") : QStringLiteral("停用")));
        }
    }
    if (prevLpRow >= 0 && prevLpRow < m_localProxyTable->rowCount()) {
        m_localProxyTable->setCurrentCell(prevLpRow, 0);
    }
    updateLocalProxyActionButtons();

    // System & General Settings
    const int logIdx = m_logLevelCombo->findData(mainObj.value("log_level").toString(QStringLiteral("warn")));
    m_logLevelCombo->setCurrentIndex(logIdx >= 0 ? logIdx : 1);
    m_defaultIfaceEdit->setText(mainObj.value("default_interface").toString());
    m_dnsCacheCapSpin->setValue(mainObj.value("dns_cache_capacity").toInt(0));
    m_dnsCachePersistCheck->setChecked(mainObj.value("dns_cache_persist").toBool());
    m_dnsOptimisticCheck->setChecked(mainObj.value("dns_optimistic_cache").toBool());
    m_probeDirectEdit->setText(mainObj.value("probe_direct").toString());
    m_probeProxyEdit->setText(mainObj.value("probe_proxy").toString());
    m_speedtestProxyEdit->setText(mainObj.value("speedtest_proxy").toString());
    m_infraDomainsEdit->setText(joinJsonArray(mainObj.value("infra_domains").toArray()));

    if (!m_rawJsonDirty) {
        setRawJsonText(QString::fromUtf8(QJsonDocument(m_draftIntent).toJson(QJsonDocument::Indented)));
        if (m_rawJsonStatusLabel) m_rawJsonStatusLabel->clear();
    }

    // Remote Rule-Sets table
    if (m_ruleSetsTable) {
        const auto ruleSets = m_draftIntent.value("rule_sets").toArray();
        const QString prevRsId = selectedRowId(m_ruleSetsTable);
        int restoreRsRow = -1;
        QSignalBlocker rsBlocker(m_ruleSetsTable);
        m_ruleSetsTable->setRowCount(ruleSets.size());
        for (int i = 0; i < ruleSets.size(); ++i) {
            const auto rs = ruleSets[i].toObject();
            const QString id = rs.value("id").toString();
            if (!prevRsId.isEmpty() && id == prevRsId) restoreRsRow = i;
            const QString fmt = rs.value("format").toString() == QLatin1String("source")
                ? QStringLiteral("源码 (.json)")
                : QStringLiteral("二进制 (.srs)");
            const QString detourId = rs.value("detour").toString();
            const QString detourLabel = detourId.isEmpty() ? QStringLiteral("直连") : routeNames.value(detourId, detourId);
            auto* nameItem = new QTableWidgetItem(nonEmpty(rs.value("name").toString(), id));
            nameItem->setData(Qt::UserRole, id);
            m_ruleSetsTable->setItem(i, 0, nameItem);
            m_ruleSetsTable->setItem(i, 1, new QTableWidgetItem(fmt));
            m_ruleSetsTable->setItem(i, 2, new QTableWidgetItem(rs.value("url").toString()));
            m_ruleSetsTable->setItem(i, 3, new QTableWidgetItem(detourLabel));
            m_ruleSetsTable->setItem(i, 4, new QTableWidgetItem(nonEmpty(rs.value("update_interval").toString(), QStringLiteral("24h"))));
            m_ruleSetsTable->setItem(i, 5, new QTableWidgetItem(rs.value("enabled").toBool(true) ? QStringLiteral("启用") : QStringLiteral("停用")));
        }
        if (restoreRsRow >= 0) m_ruleSetsTable->setCurrentCell(restoreRsRow, 0);
        updateRuleSetActionButtons();
    }

    rebuildRulesTable();
    m_syncing = false;
}

void MainWindow::syncOverviewRoutesTable() {
    if (!m_overviewRoutesTable) return;
    const QHash<QString, QString> nodeNames = buildIdNameMap(combinedNodesArray());
    const QHash<QString, QString> wgNames = buildIdNameMap(m_draftIntent.value("wireguard_tunnels").toArray());
    auto resolveNode = [&](const QString& id) { return nodeNames.value(id, wgNames.value(id, id)); };

    const auto routes = m_draftIntent.value("routes").toArray();
    const int prevRows = m_overviewRoutesTable->rowCount();
    if (prevRows != routes.size()) {
        m_overviewRoutesTable->setRowCount(routes.size());
    }

    bool widgetsChanged = (prevRows != routes.size());
    for (int i = 0; i < routes.size(); ++i) {
        const auto r = routes[i].toObject();
        const QString id = r.value("id").toString();
        const QString name = routeDisplayName(r);
        const bool enabled = r.value("enabled").toBool();
        const QString kind = r.value("kind").toString();
        const QString modeDisplay = localizeRouteMode(r);

        QStringList primaryNames;
        for (const QString& nid : routePrimaryNodeIds(r)) {
            primaryNames.append(resolveNode(nid));
        }
        QString primaryText = primaryNames.join(QStringLiteral(" → "));
        if (primaryText.isEmpty()) primaryText = resolveNode(r.value("tunnel").toString());
        if (primaryText.isEmpty()) {
            primaryText = (kind == QLatin1String("direct") || kind == QLatin1String("block"))
                ? modeDisplay
                : QStringLiteral("—");
        }

        QStringList udpNames;
        for (const QString& uid : routeUdpNodeIds(r)) {
            udpNames.append(resolveNode(uid));
        }
        const QString udpText = (kind == QLatin1String("single"))
            ? (udpNames.isEmpty() ? QStringLiteral("同主节点") : udpNames.join(QStringLiteral(" → ")))
            : QStringLiteral("—");
        const QString statusText = enabled ? QStringLiteral("启用") : QStringLiteral("停用");

        auto setTextCell = [&](int col, const QString& text, const QString& tip = QString()) {
            auto* item = m_overviewRoutesTable->item(i, col);
            if (!item) {
                item = new QTableWidgetItem(text);
                m_overviewRoutesTable->setItem(i, col, item);
            } else if (item->text() != text) {
                item->setText(text);
            }
            item->setToolTip(tip.isEmpty() ? text : tip);
        };

        setTextCell(0, name);
        setTextCell(1, modeDisplay);
        if (applyOverviewSelectorCell(i, 2, QStringLiteral("steer-route-") + id, id, primaryText, nodeNames, wgNames)) {
            widgetsChanged = true;
        }
        if (applyOverviewSelectorCell(i, 3, QStringLiteral("steer-route-") + id + QStringLiteral("-udp"), id, udpText, nodeNames, wgNames)) {
            widgetsChanged = true;
        }
        setTextCell(4, statusText);
    }

    if (widgetsChanged) {
        m_overviewRoutesTable->resizeRowsToContents();
        m_overviewRoutesTable->resizeColumnToContents(3);
    }
}

bool MainWindow::applyOverviewSelectorCell(
    int row,
    int col,
    const QString& groupTag,
    const QString& routeId,
    const QString& fallbackText,
    const QHash<QString, QString>& nodeNames,
    const QHash<QString, QString>& wgNames)
{
    auto setStaticCell = [&]() -> bool {
        bool changed = false;
        if (m_overviewRoutesTable->cellWidget(row, col) != nullptr) {
            m_overviewRoutesTable->removeCellWidget(row, col);
            changed = true;
        }
        auto* item = m_overviewRoutesTable->item(row, col);
        if (!item) {
            item = new QTableWidgetItem(fallbackText);
            m_overviewRoutesTable->setItem(row, col, item);
            changed = true;
        } else if (item->text() != fallbackText) {
            item->setText(fallbackText);
            changed = true;
        }
        item->setToolTip(fallbackText);
        return changed;
    };

    const auto proxyObj = m_proxies.value(groupTag).toObject();
    const auto allArr = proxyObj.value("all").toArray();
    if (allArr.size() <= 1) {
        return setStaticCell();
    }

    auto resolveNode = [&](const QString& id) { return nodeNames.value(id, wgNames.value(id, id)); };
    const QString autoTag = groupTag + QStringLiteral("-auto");
    const QString udpMemberPrefix = QStringLiteral("steer-route-%1-udp-node-").arg(routeId);
    const QString primaryMemberPrefix = QStringLiteral("steer-route-%1-node-").arg(routeId);

    auto delayForTag = [&](const QString& tag) -> int {
        const int live = m_memberDelays.value(tag, 0);
        if (live > 0) return live;
        return m_proxies.value(tag).toObject().value("delay_ms").toInt();
    };
    auto memberLabel = [&](const QString& memberTag) -> QString {
        QString base;
        if (memberTag == autoTag) base = QStringLiteral("自动选优");
        else if (memberTag.startsWith(udpMemberPrefix)) base = resolveNode(memberTag.mid(udpMemberPrefix.size()));
        else if (memberTag.startsWith(primaryMemberPrefix)) base = resolveNode(memberTag.mid(primaryMemberPrefix.size()));
        else base = memberTag;
        const int ms = delayForTag(memberTag);
        return ms > 0 ? QStringLiteral("%1 · %2 ms").arg(base).arg(ms) : base;
    };

    QVector<QPair<QString, QString>> options;
    options.reserve(allArr.size());
    for (const auto& mv : allArr) {
        const QString mTag = mv.toString();
        if (!mTag.isEmpty()) options.append({mTag, memberLabel(mTag)});
    }
    if (options.size() <= 1) {
        return setStaticCell();
    }

    const QString nowTag = proxyObj.value("now").toString();
    QString tip = QStringLiteral("选择出口节点（立即生效，无需重启）");
    if (nowTag == autoTag) {
        const QString autoNow = m_proxies.value(autoTag).toObject().value("now").toString();
        if (!autoNow.isEmpty()) {
            tip = QStringLiteral("当前自动选优: %1").arg(memberLabel(autoNow));
        }
    } else if (!nowTag.isEmpty()) {
        const int delayMs = m_proxies.value(nowTag).toObject().value("delay_ms").toInt();
        if (delayMs > 0) {
            tip = QStringLiteral("当前节点: %1 (%2 ms)").arg(memberLabel(nowTag)).arg(delayMs);
        } else {
            tip = QStringLiteral("当前节点: %1").arg(memberLabel(nowTag));
        }
    }

    if (auto* existing = qobject_cast<QComboBox*>(m_overviewRoutesTable->cellWidget(row, col));
        existing && existing->property("group_tag").toString() == groupTag) {
        if (existing->view() && existing->view()->isVisible()) {
            return false;
        }
        bool sameOptions = (existing->count() == options.size());
        if (sameOptions) {
            for (int k = 0; k < options.size(); ++k) {
                if (existing->itemData(k).toString() != options[k].first ||
                    existing->itemText(k) != options[k].second) {
                    sameOptions = false;
                    break;
                }
            }
        }
        if (sameOptions) {
            if (existing->isEnabled()) {
                const int targetIdx = existing->findData(nowTag);
                if (targetIdx >= 0 && existing->currentIndex() != targetIdx) {
                    QSignalBlocker blocker(existing);
                    existing->setCurrentIndex(targetIdx);
                }
            }
            existing->setToolTip(tip);
            return false;
        }
    }

    auto* item = m_overviewRoutesTable->item(row, col);
    if (!item) {
        item = new QTableWidgetItem();
        m_overviewRoutesTable->setItem(row, col, item);
    } else {
        item->setText(QString());
        item->setToolTip(QString());
    }

    auto* combo = new QComboBox(m_overviewRoutesTable);
    combo->setProperty("group_tag", groupTag);
    combo->setSizeAdjustPolicy(QComboBox::AdjustToContents);
    for (const auto& opt : options) {
        combo->addItem(opt.second, opt.first);
    }
    const int targetIdx = combo->findData(nowTag);
    if (targetIdx >= 0) combo->setCurrentIndex(targetIdx);
    combo->setToolTip(tip);

    connect(combo, &QComboBox::activated, this, [this, combo, groupTag](int idx) {
        if (idx < 0 || !m_client) return;
        const QString targetTag = combo->itemData(idx).toString();
        if (targetTag.isEmpty()) return;
        combo->setEnabled(false);
        QPointer<MainWindow> self(this);
        QPointer<QComboBox> safeCombo(combo);
        m_client->selectProxy(groupTag, targetTag, [self, safeCombo](const QJsonObject& resp, const QString& err) {
            if (safeCombo) safeCombo->setEnabled(true);
            if (!self) return;
            if (!err.isEmpty() || !resp.value("ok").toBool()) {
                const QString msg = err.isEmpty() ? resp.value("error").toString() : err;
                self->statusBar()->showMessage(QStringLiteral("切换出口失败: %1").arg(msg), 5000);
                self->pollTelemetry();
                return;
            }
            self->statusBar()->showMessage(QStringLiteral("已热切换出口节点"), 3000);
            self->pollTelemetry();
        });
    });

    m_overviewRoutesTable->setCellWidget(row, col, combo);
    return true;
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
    bypass.insert("port_ranges", QJsonArray::fromStringList(splitCSV(m_bypassPortRanges->text())));
    bypass.insert("proxy_override_ips", QJsonArray::fromStringList(splitCSV(m_bypassProxyOverride->text())));
    mainObj.insert("bypass", bypass);
    m_draftIntent.insert("main", mainObj);
    markDirty();
}

void MainWindow::syncBootstrapFromUI() {
    if (m_syncing) return;
    QJsonObject boot = m_draftIntent.value("bootstrap").toObject();
    if (boot.value("id").toString().isEmpty()) boot.insert("id", QStringLiteral("bootstrap"));
    boot.insert("protocol", m_bootProtoCombo->currentData().toString());
    boot.insert("server", m_bootServerEdit->text().trimmed());
    boot.insert("server_port", m_bootPortSpin->value());
    boot.insert("strategy", m_bootStrategyCombo->currentData().toString());
    m_draftIntent.insert("bootstrap", boot);
    markDirty();
}

void MainWindow::syncMainSettingsFromUI() {
    if (m_syncing) return;
    QJsonObject mainObj = m_draftIntent.value("main").toObject();
    mainObj.insert("log_level", m_logLevelCombo->currentData().toString());

    const QString iface = m_defaultIfaceEdit->text().trimmed();
    if (iface.isEmpty()) mainObj.remove("default_interface");
    else mainObj.insert("default_interface", iface);

    const int cap = m_dnsCacheCapSpin->value();
    if (cap <= 0) mainObj.remove("dns_cache_capacity");
    else mainObj.insert("dns_cache_capacity", cap);

    if (m_dnsCachePersistCheck->isChecked()) mainObj.insert("dns_cache_persist", true);
    else mainObj.remove("dns_cache_persist");

    if (m_dnsOptimisticCheck->isChecked()) mainObj.insert("dns_optimistic_cache", true);
    else mainObj.remove("dns_optimistic_cache");

    mainObj.insert("probe_direct", m_probeDirectEdit->text().trimmed());
    mainObj.insert("probe_proxy", m_probeProxyEdit->text().trimmed());
    mainObj.insert("speedtest_proxy", m_speedtestProxyEdit->text().trimmed());

    const QStringList infra = splitCSV(m_infraDomainsEdit->text());
    if (infra.isEmpty()) mainObj.remove("infra_domains");
    else mainObj.insert("infra_domains", QJsonArray::fromStringList(infra));

    m_draftIntent.insert("main", mainObj);
    markDirty();
}

void MainWindow::rebuildRulesTable() {
    QHash<QString, QString> routeNames, dnsNames, localProxyNames, ruleSetNames;
    for (const auto& v : m_draftIntent.value("routes").toArray()) {
        const auto o = v.toObject();
        routeNames.insert(o.value("id").toString(), routeDisplayName(o));
    }
    for (const auto& v : m_draftIntent.value("dns_profiles").toArray()) {
        const auto o = v.toObject();
        const QString id = o.value("id").toString();
        dnsNames.insert(id, nonEmpty(o.value("name").toString(), id));
    }
    for (const auto& v : m_draftIntent.value("local_proxies").toArray()) {
        const auto o = v.toObject();
        const QString id = o.value("id").toString();
        localProxyNames.insert(id, nonEmpty(o.value("name").toString(), id));
    }
    for (const auto& v : m_draftIntent.value("rule_sets").toArray()) {
        const auto o = v.toObject();
        const QString id = o.value("id").toString();
        ruleSetNames.insert(id, nonEmpty(o.value("name").toString(), id));
    }

    const QString prevRuleId = selectedRowId(m_rulesTable);

    const QString filter = m_ruleSearch ? m_ruleSearch->text().trimmed().toLower() : QString();
    const auto rules = m_draftIntent.value("rules").toArray();

    QSignalBlocker blocker(m_rulesTable);
    m_rulesTable->setRowCount(0);
    int restoreRow = -1;

    for (const auto& v : rules) {
        const auto r = v.toObject();
        const QString id = r.value("id").toString();
        const bool isDefault = r.value("default").toBool();

        QStringList matches;
        if (isDefault) matches.append(QStringLiteral("* (默认兜底)"));
        if (r.value("allowed_ips").toBool()) matches.append(QStringLiteral("WireGuard AllowedIPs"));

        const auto inboundArr = r.value("inbound").toArray();
        if (!inboundArr.isEmpty()) {
            QStringList inboundNames;
            for (const auto& iv : inboundArr) {
                const QString lid = iv.toString();
                inboundNames.append(localProxyNames.value(lid, lid));
            }
            matches.append(QStringLiteral("入站: ") + inboundNames.join(QStringLiteral(", ")));
        }
        const auto rsArr = r.value("rule_set").toArray();
        if (!rsArr.isEmpty()) {
            QStringList rsLabels;
            for (const auto& rsv : rsArr) {
                const QString rsid = rsv.toString();
                rsLabels.append(ruleSetNames.value(rsid, rsid));
            }
            matches.append(QStringLiteral("规则集: ") + rsLabels.join(QStringLiteral(", ")));
        }
        const auto dm = joinJsonArray(r.value("domain_match").toArray());
        if (!dm.isEmpty()) matches.append(QStringLiteral("域名: ") + dm);

        const auto im = joinJsonArray(r.value("ip_match").toArray());
        if (!im.isEmpty()) matches.append(QStringLiteral("目标IP: ") + im);

        const auto srcIp = joinJsonArray(r.value("source_ip_cidr").toArray());
        if (!srcIp.isEmpty()) matches.append(QStringLiteral("源IP: ") + srcIp);

        const auto srcMac = joinJsonArray(r.value("source_mac_address").toArray());
        if (!srcMac.isEmpty()) matches.append(QStringLiteral("源MAC: ") + srcMac);

        const auto netArr = r.value("network").toArray();
        if (!netArr.isEmpty()) {
            QStringList nets;
            for (const auto& nv : netArr) nets.append(nv.toString().toUpper());
            matches.append(QStringLiteral("传输: ") + nets.join(QStringLiteral(", ")));
        }

        const auto protoArr = r.value("protocol").toArray();
        if (!protoArr.isEmpty()) {
            QStringList protos;
            for (const auto& pv : protoArr) protos.append(pv.toString().toUpper());
            matches.append(QStringLiteral("协议: ") + protos.join(QStringLiteral(", ")));
        }

        const auto ports = joinJsonArray(r.value("port").toArray());
        if (!ports.isEmpty()) matches.append(QStringLiteral("端口: ") + ports);
        const auto portRanges = joinJsonArray(r.value("port_range").toArray());
        if (!portRanges.isEmpty()) matches.append(QStringLiteral("端口范围: ") + portRanges);

        const QString matchStr = matches.isEmpty() ? QStringLiteral("—") : matches.join(QStringLiteral(" | "));
        const QString routeId = r.value("route").toString();
        const QString dnsId = r.value("dns_profile").toString();
        const QString route = routeNames.value(routeId, routeId);
        const QString dns = dnsNames.value(dnsId, dnsId);
        const QString ruleName = nonEmpty(r.value("name").toString(),
                                          isDefault ? QStringLiteral("默认规则") : id);

        if (!filter.isEmpty() &&
            !id.toLower().contains(filter) &&
            !matchStr.toLower().contains(filter) &&
            !route.toLower().contains(filter) &&
            !dns.toLower().contains(filter) &&
            !ruleName.toLower().contains(filter)) {
            continue;
        }

        const int row = m_rulesTable->rowCount();
        m_rulesTable->insertRow(row);
        if (!prevRuleId.isEmpty() && id == prevRuleId) restoreRow = row;

        auto* nameItem = new QTableWidgetItem(ruleName);
        nameItem->setData(Qt::UserRole, id);
        auto* matchItem = new QTableWidgetItem(matchStr);
        matchItem->setToolTip(matchStr);

        m_rulesTable->setItem(row, 0, nameItem);
        m_rulesTable->setItem(row, 1, matchItem);
        m_rulesTable->setItem(row, 2, new QTableWidgetItem(route));
        m_rulesTable->setItem(row, 3, new QTableWidgetItem(dns));
        m_rulesTable->setItem(row, 4, new QTableWidgetItem(r.value("enabled").toBool() ? QStringLiteral("启用") : QStringLiteral("停用")));
    }

    if (restoreRow >= 0) {
        m_rulesTable->setCurrentCell(restoreRow, 0);
    }
    updateRuleActionButtons();
}

void MainWindow::rebuildConnectionsTable() {
    QHash<QString, QString> tagNames, nodeNames, routeNames, wgNames, localProxyNames, dnsNames;
    for (const auto& v : combinedNodesArray()) {
        const auto o = v.toObject();
        const QString id = o.value("id").toString();
        const QString name = nonEmpty(o.value("name").toString(), id);
        nodeNames.insert(id, name);
        tagNames.insert(QStringLiteral("steer-node-") + id, name);
    }
    for (const auto& v : m_draftIntent.value("wireguard_tunnels").toArray()) {
        const auto o = v.toObject();
        const QString id = o.value("id").toString();
        const QString name = nonEmpty(o.value("name").toString(), id);
        wgNames.insert(id, name);
        tagNames.insert(QStringLiteral("steer-wg-") + id, name);
    }
    for (const auto& v : m_draftIntent.value("local_proxies").toArray()) {
        const auto o = v.toObject();
        const QString id = o.value("id").toString();
        const QString name = nonEmpty(o.value("name").toString(), id);
        localProxyNames.insert(id, name);
        tagNames.insert(QStringLiteral("steer-local-") + id, name);
    }
    for (const auto& v : m_draftIntent.value("rule_sets").toArray()) {
        const auto o = v.toObject();
        const QString id = o.value("id").toString();
        const QString name = nonEmpty(o.value("name").toString(), id);
        tagNames.insert(QStringLiteral("steer-ruleset-") + id, name);
    }
    for (const auto& v : m_draftIntent.value("dns_profiles").toArray()) {
        const auto o = v.toObject();
        const QString id = o.value("id").toString();
        dnsNames.insert(id, nonEmpty(o.value("name").toString(), id));
    }
    for (const auto& v : m_draftIntent.value("routes").toArray()) {
        const auto o = v.toObject();
        const QString id = o.value("id").toString();
        const QString name = routeDisplayName(o);
        const QStringList udpNodes = routeUdpNodeIds(o);
        routeNames.insert(id, name);
        tagNames.insert(QStringLiteral("steer-route-") + id, name);
        tagNames.insert(QStringLiteral("steer-route-") + id + QStringLiteral("-auto"), QStringLiteral("自动选优"));
        tagNames.insert(QStringLiteral("steer-route-") + id + QStringLiteral("-udp-auto"), QStringLiteral("自动选优 (UDP)"));
        const QString udpLabel = (udpNodes.size() == 1)
            ? QStringLiteral("%1 (%2)").arg(name, nodeNames.value(udpNodes.first(), QStringLiteral("UDP")))
            : (name + QStringLiteral(" (UDP)"));
        tagNames.insert(QStringLiteral("steer-route-") + id + QStringLiteral("-udp"), udpLabel);
    }

    auto prettyTag = [&](QString t) -> QString {
        if (tagNames.contains(t)) return tagNames.value(t);
        if (t == QLatin1String("direct")) return QStringLiteral("直连");
        if (t == QLatin1String("reject") || t == QLatin1String("block")) return QStringLiteral("拦截");
        if (t == QLatin1String("steer-dns-bootstrap")) return QStringLiteral("引导 DNS");
        if (t.startsWith(QStringLiteral("steer-dns-"))) {
            const QString rest = t.mid(10);
            const int viaIdx = rest.indexOf(QStringLiteral("-via-"));
            if (viaIdx > 0) {
                const QString profId = rest.left(viaIdx);
                const QString routeId = rest.mid(viaIdx + 5);
                return QStringLiteral("%1 (%2)").arg(dnsNames.value(profId, profId), routeNames.value(routeId, routeId));
            }
            return dnsNames.value(rest, rest);
        }
        if (t.startsWith(QStringLiteral("steer-local-"))) {
            const QString lid = t.mid(12);
            return localProxyNames.value(lid, lid);
        }
        if (t.startsWith(QStringLiteral("steer-route-"))) {
            if (t.endsWith(QStringLiteral("-udp-auto"))) return QStringLiteral("自动选优 (UDP)");
            if (t.endsWith(QStringLiteral("-auto"))) return QStringLiteral("自动选优");
            for (auto it = routeNames.cbegin(); it != routeNames.cend(); ++it) {
                const QString udpPrefix = QStringLiteral("steer-route-%1-udp-node-").arg(it.key());
                if (t.startsWith(udpPrefix)) {
                    const QString nid = t.mid(udpPrefix.size());
                    return nodeNames.value(nid, nid);
                }
                const QString priPrefix = QStringLiteral("steer-route-%1-node-").arg(it.key());
                if (t.startsWith(priPrefix)) {
                    const QString nid = t.mid(priPrefix.size());
                    return nodeNames.value(nid, nid);
                }
            }
            const int udpMemberIdx = t.indexOf(QStringLiteral("-udp-node-"));
            if (udpMemberIdx > 0) {
                const QString nid = t.mid(udpMemberIdx + 10);
                return nodeNames.value(nid, nid);
            }
            const int memberIdx = t.indexOf(QStringLiteral("-node-"));
            if (memberIdx > 0) {
                const QString nid = t.mid(memberIdx + 6);
                return nodeNames.value(nid, nid);
            }
            if (t.endsWith(QStringLiteral("-udp"))) {
                const QString rid = t.mid(12, t.size() - 16);
                return routeNames.value(rid, rid) + QStringLiteral(" (UDP)");
            }
        }
        if (t.startsWith(QStringLiteral("steer-geosite-"))) return QStringLiteral("geosite:") + t.mid(14);
        if (t.startsWith(QStringLiteral("steer-geoip-"))) return QStringLiteral("geoip:") + t.mid(12);
        t.remove(QStringLiteral("steer-route-"));
        t.remove(QStringLiteral("steer-node-"));
        t.remove(QStringLiteral("steer-wg-"));
        t.remove(QStringLiteral("steer-local-"));
        t.remove(QStringLiteral("steer-ruleset-"));
        return t;
    };

    static const QRegularExpression routeArrowRe(QStringLiteral("\\s*=>\\s*route\\([^)]*\\)"));
    static const QRegularExpression embeddedTagRe(QStringLiteral("\\bsteer-(?:route|node|wg|local|dns|ruleset)-[A-Za-z0-9_.-]+"));

    const QString prevSelectedId = m_selectedConnId;
    const QString filter = m_connSearch ? m_connSearch->text().trimmed().toLower() : QString();

    QSignalBlocker blocker(m_connTable);
    m_connTable->setRowCount(0);
    int restoreRow = -1;

    for (const auto& v : m_connections) {
        const auto c = v.toObject();
        const QString connId = c.value("id").toString();
        const QString rawHost = c.value("host").toString().trimmed();
        const QString host = rawHost.isEmpty() ? c.value("destination_ip").toString().trimmed() : rawHost;
        const QString port = c.value("destination_port").toString();
        const QString target = port.isEmpty() ? host : QStringLiteral("%1:%2").arg(host, port);
        const QString src = c.value("source_ip").toString();
        const QString network = c.value("network").toString().toUpper();

        QStringList chainParts;
        for (const auto& ch : c.value("chains").toArray()) chainParts.append(prettyTag(ch.toString()));
        const QString chains = chainParts.join(QStringLiteral(" → "));

        QString ruleText = (c.value("rule").toString().trimmed() + QStringLiteral(" ") + c.value("rule_payload").toString().trimmed()).trimmed();
        if (ruleText.isEmpty()) {
            ruleText = QStringLiteral("—");
        } else {
            ruleText.remove(routeArrowRe);
            const int fallbackArrow = ruleText.indexOf(QStringLiteral(" => route("));
            if (fallbackArrow >= 0) ruleText = ruleText.left(fallbackArrow);
            ruleText.remove(QStringLiteral("rule_set="));
            ruleText.replace(QStringLiteral("steer-geosite-"), QStringLiteral("geosite:"));
            ruleText.replace(QStringLiteral("steer-geoip-"), QStringLiteral("geoip:"));
            QString replaced;
            int lastPos = 0;
            auto it = embeddedTagRe.globalMatch(ruleText);
            while (it.hasNext()) {
                const auto m = it.next();
                replaced += ruleText.mid(lastPos, m.capturedStart() - lastPos);
                replaced += prettyTag(m.captured(0));
                lastPos = m.capturedEnd();
            }
            replaced += ruleText.mid(lastPos);
            ruleText = replaced.trimmed();
            if (ruleText == QLatin1String("final")) ruleText = QStringLiteral("默认规则");
        }

        if (!filter.isEmpty() &&
            !target.toLower().contains(filter) &&
            !src.toLower().contains(filter) &&
            !chains.toLower().contains(filter) &&
            !ruleText.toLower().contains(filter)) {
            continue;
        }

        const int row = m_connTable->rowCount();
        m_connTable->insertRow(row);
        if (!prevSelectedId.isEmpty() && connId == prevSelectedId) {
            restoreRow = row;
        }

        const QString trafficStr = QStringLiteral("%1 / %2")
            .arg(formatBytes(static_cast<quint64>(c.value("download").toDouble())),
                 formatBytes(static_cast<quint64>(c.value("upload").toDouble())));

        auto* hostItem = new QTableWidgetItem(target);
        hostItem->setData(Qt::UserRole, connId);
        hostItem->setData(Qt::UserRole + 1, host);
        hostItem->setData(Qt::UserRole + 2, QStringLiteral("协议: %1\n规则: %2\n来源: %3\n链路: %4\n流量: %5")
            .arg(network.isEmpty() ? QStringLiteral("—") : network, ruleText, src, chains, trafficStr));
        m_connTable->setItem(row, 0, hostItem);
        m_connTable->setItem(row, 1, new QTableWidgetItem(network));
        m_connTable->setItem(row, 2, new QTableWidgetItem(src));
        m_connTable->setItem(row, 3, new QTableWidgetItem(chains));
        m_connTable->setItem(row, 4, new QTableWidgetItem(trafficStr));
    }

    if (restoreRow >= 0) {
        m_connTable->setCurrentCell(restoreRow, 0);
        updateConnectionInspector(restoreRow);
    } else if (!prevSelectedId.isEmpty()) {
        m_connTable->clearSelection();
        updateConnectionInspector(-1);
    }
}

void MainWindow::updateConnectionInspector(int row) {
    if (row < 0 || row >= m_connTable->rowCount()) {
        m_selectedConnId.clear();
        m_selectedConnHost.clear();
        m_inspHost->setText(QStringLiteral("选择左侧连接查看详情"));
        m_inspMeta->clear();
        return;
    }
    auto* item = m_connTable->item(row, 0);
    if (!item) return;
    m_selectedConnId = item->data(Qt::UserRole).toString();
    m_selectedConnHost = item->data(Qt::UserRole + 1).toString();
    m_inspHost->setText(item->text());
    m_inspMeta->setText(item->data(Qt::UserRole + 2).toString());
}

void MainWindow::quickAddRuleFromSelectedConn(const QString& routeId) {
    if (m_selectedConnHost.isEmpty()) return;

    QString targetRouteId = routeId;
    if (targetRouteId.isEmpty() || targetRouteId == QLatin1String("proxy")) {
        targetRouteId = firstEnabledRouteId(true);
    } else if (targetRouteId == QLatin1String("direct")) {
        const QString directId = firstEnabledRouteId(false);
        if (!directId.isEmpty()) targetRouteId = directId;
    }
    if (targetRouteId.isEmpty()) {
        QMessageBox::warning(this, QStringLiteral("无法添加规则"), QStringLiteral("找不到有效的启用目标路由。"));
        return;
    }

    const QString dnsProfileId = firstEnabledDnsProfileId();
    if (dnsProfileId.isEmpty()) {
        QMessageBox::warning(this, QStringLiteral("无法添加规则"), QStringLiteral("请先启用至少一个 DNS 方案。"));
        return;
    }

    QString target = m_selectedConnHost.trimmed();
    if (target.endsWith('.')) target.chop(1);

    bool isIp = false;
    const QString cidr = normalizeHostToCIDR(target, &isIp);

    QJsonArray rules = m_draftIntent.value("rules").toArray();
    QJsonObject r;
    r.insert("id", generateUniqueId(QStringLiteral("quick")));
    r.insert("enabled", true);
    r.insert("default", false);
    r.insert("name", target);
    r.insert("dns_profile", dnsProfileId);
    r.insert("route", targetRouteId);
    if (isIp) {
        r.insert("ip_match", QJsonArray{cidr});
    } else {
        r.insert("domain_match", QJsonArray{QStringLiteral("domain:") + target});
    }
    rules.prepend(r);
    m_draftIntent.insert("rules", rules);
    rebuildRulesTable();
    markDirty();
}

// --- Routes CRUD ---

void MainWindow::updateRouteActionButtons() {
    if (!m_routeEditBtn) return;
    const int row = m_routesTable->currentRow();
    const QJsonArray routes = m_draftIntent.value("routes").toArray();
    const bool valid = row >= 0 && row < routes.size();
    const bool protectedRoute = valid && isSystemProtectedRoute(routes[row].toObject());
    m_routeEditBtn->setEnabled(valid);
    m_routeToggleBtn->setEnabled(valid && !protectedRoute);
    m_routeDeleteBtn->setEnabled(valid && !protectedRoute);
}

void MainWindow::openRouteDialog(int routeIndex) {
    QJsonArray routes = m_draftIntent.value("routes").toArray();
    const bool isAdd = (routeIndex < 0 || routeIndex >= routes.size());
    QJsonObject route = isAdd ? QJsonObject{{"enabled", true}, {"kind", QStringLiteral("single")}} : routes[routeIndex].toObject();
    const bool isSystem = !isAdd && isSystemProtectedRoute(route);
    const QString selfID = route.value("id").toString();

    QDialog dlg(this);
    dlg.setWindowTitle(isAdd ? QStringLiteral("添加路由") : QStringLiteral("编辑路由 — %1").arg(routeDisplayName(route)));
    dlg.setMinimumWidth(isSystem ? 400 : 540);
    auto* form = new QFormLayout(&dlg);

    auto* nameEdit = new QLineEdit(route.value("name").toString(), &dlg);
    nameEdit->setPlaceholderText(isSystem ? routeDisplayName(route) : QStringLiteral("路由显示名称"));
    auto* enabledCheck = new QCheckBox(QStringLiteral("启用此路由"), &dlg);
    enabledCheck->setChecked(route.value("enabled").toBool(true));
    if (isSystem) enabledCheck->setEnabled(false);

    auto* kindCombo = new QComboBox(&dlg);
    if (isSystem) {
        const QString kind = route.value("kind").toString();
        kindCombo->addItem(localizeRouteKind(kind), kind);
        kindCombo->setEnabled(false);
    } else {
        kindCombo->addItem(QStringLiteral("单节点 / 节点池"), QStringLiteral("single"));
        kindCombo->addItem(QStringLiteral("WireGuard 隧道"), QStringLiteral("wireguard"));
        const int curKind = kindCombo->findData(route.value("kind").toString());
        if (curKind >= 0) kindCombo->setCurrentIndex(curKind);
    }

    QHash<QString, QJsonObject> nodeMap;
    QStringList allNodeIds;
    for (const auto& nv : combinedNodesArray()) {
        const auto n = nv.toObject();
        const QString nid = n.value("id").toString();
        if (nid.isEmpty()) continue;
        nodeMap.insert(nid, n);
        allNodeIds.append(nid);
    }

    struct CandidateEntry {
        QString nodeId;
        bool udp = false;
    };
    QVector<CandidateEntry> pool;
    const QStringList initPrimary = routePrimaryNodeIds(route);
    const QStringList initUdp = routeUdpNodeIds(route);
    QSet<QString> initUdpSet(initUdp.cbegin(), initUdp.cend());
    QSet<QString> seenInit;
    for (const QString& nid : initPrimary) {
        if (nid.isEmpty() || seenInit.contains(nid)) continue;
        seenInit.insert(nid);
        pool.append({nid, initUdpSet.contains(nid)});
    }
    QStringList orphanUdpNames;
    for (const QString& uid : initUdp) {
        if (!uid.isEmpty() && !seenInit.contains(uid)) {
            const auto nObj = nodeMap.value(uid);
            orphanUdpNames.append(nodeMap.contains(uid) ? nonEmpty(nObj.value("name").toString(), uid) : uid);
        }
    }

    auto* poolWrap = new QWidget(&dlg);
    auto* poolLayout = new QVBoxLayout(poolWrap);
    poolLayout->setContentsMargins(0, 0, 0, 0);
    poolLayout->setSpacing(6);

    auto* addBar = new QHBoxLayout();
    addBar->setSpacing(6);
    auto* addNodeCombo = new QComboBox(poolWrap);
    auto* addNodeBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("list-add")), QStringLiteral("添加节点"), poolWrap);
    addBar->addWidget(addNodeCombo, 1);
    addBar->addWidget(addNodeBtn);
    poolLayout->addLayout(addBar);

    auto* poolBody = new QHBoxLayout();
    poolBody->setSpacing(6);
    auto* poolTable = makeTable({QStringLiteral("候选节点"), QStringLiteral("协议"), QStringLiteral("UDP")}, poolWrap, 0);
    poolTable->setMinimumHeight(150);
    poolBody->addWidget(poolTable, 1);

    auto* poolBtns = new QVBoxLayout();
    poolBtns->setSpacing(6);
    auto* upBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("go-up")), QStringLiteral("上移"), poolWrap);
    auto* downBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("go-down")), QStringLiteral("下移"), poolWrap);
    auto* removeBtn = new QPushButton(QIcon::fromTheme(QStringLiteral("list-remove")), QStringLiteral("移除"), poolWrap);
    poolBtns->addWidget(upBtn);
    poolBtns->addWidget(downBtn);
    poolBtns->addWidget(removeBtn);
    poolBtns->addStretch(1);
    poolBody->addLayout(poolBtns);
    poolLayout->addLayout(poolBody);

    auto* poolHint = new QLabel(QStringLiteral("按列表顺序作为首选与故障转移；多节点自动启用选优与热切换；未勾选 UDP 时跟随主出口"), poolWrap);
    setMuted(poolHint);
    poolHint->setWordWrap(true);
    poolLayout->addWidget(poolHint);

    if (!orphanUdpNames.isEmpty()) {
        auto* orphanHint = new QLabel(
            QStringLiteral("提示：原独立 UDP 节点「%1」不在候选池中；如需继续用于 UDP，请添加并勾选 UDP")
                .arg(orphanUdpNames.join(QStringLiteral(", "))),
            poolWrap);
        setMuted(orphanHint);
        orphanHint->setWordWrap(true);
        poolLayout->addWidget(orphanHint);
    }

    auto updatePoolButtons = [&]() {
        const int row = poolTable->currentRow();
        const bool hasSel = (row >= 0 && row < pool.size());
        upBtn->setEnabled(hasSel && row > 0);
        downBtn->setEnabled(hasSel && row + 1 < pool.size());
        removeBtn->setEnabled(hasSel);
        addNodeBtn->setEnabled(addNodeCombo->isEnabled() && !addNodeCombo->currentData().toString().isEmpty());
    };

    auto refreshAddCombo = [&]() {
        const QString prevId = addNodeCombo->currentData().toString();
        QSet<QString> inPool;
        for (const auto& entry : pool) inPool.insert(entry.nodeId);

        QSignalBlocker blocker(addNodeCombo);
        addNodeCombo->clear();
        int firstEnabledIdx = -1;
        for (const QString& nid : allNodeIds) {
            if (inPool.contains(nid)) continue;
            const auto n = nodeMap.value(nid);
            const QString type = n.value("type").toString();
            QString label = nonEmpty(n.value("name").toString(), nid);
            if (!type.isEmpty()) label += QStringLiteral(" (%1)").arg(localizeNodeType(type));
            if (!n.value("enabled").toBool()) label += QStringLiteral(" (停用)");
            else if (firstEnabledIdx < 0) firstEnabledIdx = addNodeCombo->count();
            addNodeCombo->addItem(label, nid);
        }
        if (addNodeCombo->count() == 0) {
            addNodeCombo->addItem(QStringLiteral("暂无更多可添加节点"), QString());
            addNodeCombo->setEnabled(false);
        } else {
            addNodeCombo->setEnabled(true);
            const int prevIdx = prevId.isEmpty() ? -1 : addNodeCombo->findData(prevId);
            if (prevIdx >= 0) addNodeCombo->setCurrentIndex(prevIdx);
            else if (firstEnabledIdx >= 0) addNodeCombo->setCurrentIndex(firstEnabledIdx);
        }
    };

    auto rebuildPoolTable = [&](int selectRow) {
        {
            QSignalBlocker blocker(poolTable);
            poolTable->setRowCount(pool.size());
            for (int i = 0; i < pool.size(); ++i) {
                const QString nid = pool[i].nodeId;
                const bool exists = nodeMap.contains(nid);
                const auto nObj = nodeMap.value(nid);
                const QString type = nObj.value("type").toString();
                QString disp = exists ? nonEmpty(nObj.value("name").toString(), nid) : (nid + QStringLiteral(" (缺失)"));
                if (exists && !nObj.value("enabled").toBool()) disp += QStringLiteral(" (停用)");

                auto* nameItem = new QTableWidgetItem(disp);
                nameItem->setData(Qt::UserRole, nid);
                poolTable->setItem(i, 0, nameItem);
                poolTable->setItem(i, 1, new QTableWidgetItem(exists ? localizeNodeType(type) : QStringLiteral("—")));

                auto* cbWrap = new QWidget(poolTable);
                auto* cbLayout = new QHBoxLayout(cbWrap);
                cbLayout->setContentsMargins(6, 2, 6, 2);
                cbLayout->setAlignment(Qt::AlignCenter);
                auto* udpCheck = new QCheckBox(cbWrap);
                udpCheck->setChecked(pool[i].udp);
                udpCheck->setToolTip(QStringLiteral("勾选此节点参与该路由的 UDP 出口"));
                cbLayout->addWidget(udpCheck);
                connect(udpCheck, &QCheckBox::toggled, &dlg, [&pool, i](bool checked) {
                    if (i >= 0 && i < pool.size()) pool[i].udp = checked;
                });
                poolTable->setItem(i, 2, new QTableWidgetItem());
                poolTable->setCellWidget(i, 2, cbWrap);
            }
        }
        poolTable->resizeRowsToContents();
        poolTable->resizeColumnToContents(2);
        if (selectRow >= 0 && selectRow < pool.size()) {
            poolTable->setCurrentCell(selectRow, 0);
        } else if (!pool.isEmpty() && poolTable->currentRow() < 0) {
            poolTable->setCurrentCell(0, 0);
        }
        refreshAddCombo();
        updatePoolButtons();
    };

    connect(poolTable, &QTableWidget::currentCellChanged, &dlg, [&](int, int, int, int) {
        updatePoolButtons();
    });
    connect(addNodeBtn, &QPushButton::clicked, &dlg, [&]() {
        const QString nid = addNodeCombo->currentData().toString();
        if (nid.isEmpty()) return;
        const QString type = nodeMap.value(nid).value("type").toString();
        pool.append({nid, isUdpPreferredNodeType(type)});
        rebuildPoolTable(static_cast<int>(pool.size()) - 1);
    });
    connect(upBtn, &QPushButton::clicked, &dlg, [&]() {
        const int row = poolTable->currentRow();
        if (row <= 0 || row >= pool.size()) return;
        pool.swapItemsAt(row, row - 1);
        rebuildPoolTable(row - 1);
    });
    connect(downBtn, &QPushButton::clicked, &dlg, [&]() {
        const int row = poolTable->currentRow();
        if (row < 0 || row + 1 >= pool.size()) return;
        pool.swapItemsAt(row, row + 1);
        rebuildPoolTable(row + 1);
    });
    connect(removeBtn, &QPushButton::clicked, &dlg, [&]() {
        const int row = poolTable->currentRow();
        if (row < 0 || row >= pool.size()) return;
        pool.removeAt(row);
        const int nextSel = pool.isEmpty() ? -1 : qMin(row, static_cast<int>(pool.size()) - 1);
        rebuildPoolTable(nextSel);
    });
    rebuildPoolTable(pool.isEmpty() ? -1 : 0);

    auto* detourCombo = new QComboBox(&dlg);
    detourCombo->addItem(QStringLiteral("直连（无前置）"), QString());
    for (const auto& rv : routes) {
        const auto r = rv.toObject();
        const QString rid = r.value("id").toString();
        if (rid == selfID || r.value("kind").toString() != QLatin1String("single")) continue;
        detourCombo->addItem(routeDisplayName(r), rid);
    }
    const int curDetour = detourCombo->findData(route.value("detour").toString());
    if (curDetour >= 0) detourCombo->setCurrentIndex(curDetour);

    auto* tunnelCombo = new QComboBox(&dlg);
    for (const auto& wv : m_draftIntent.value("wireguard_tunnels").toArray()) {
        const auto w = wv.toObject();
        const QString wid = w.value("id").toString();
        QString wname = nonEmpty(w.value("name").toString(), wid);
        if (!w.value("enabled").toBool()) wname += QStringLiteral(" (停用)");
        tunnelCombo->addItem(wname, wid);
    }
    const int curTunnel = tunnelCombo->findData(route.value("tunnel").toString());
    if (curTunnel >= 0) tunnelCombo->setCurrentIndex(curTunnel);

    form->addRow(QStringLiteral("路由名称："), nameEdit);
    form->addRow(QStringLiteral("状态："), enabledCheck);
    form->addRow(QStringLiteral("路由类型："), kindCombo);
    form->addRow(QStringLiteral("候选节点池："), poolWrap);
    form->addRow(QStringLiteral("前置路由："), detourCombo);
    form->addRow(QStringLiteral("WireGuard 隧道："), tunnelCombo);

    auto* buttons = new QDialogButtonBox(QDialogButtonBox::Ok | QDialogButtonBox::Cancel, &dlg);
    connect(buttons, &QDialogButtonBox::accepted, &dlg, [&]() {
        const QString kind = kindCombo->currentData().toString();
        if (kind == QLatin1String("single") && pool.isEmpty()) {
            QMessageBox::warning(&dlg, QStringLiteral("缺少候选节点"), QStringLiteral("单节点路由的候选节点池至少需要包含一个节点。"));
            return;
        }
        if (kind == QLatin1String("wireguard") && tunnelCombo->currentData().toString().isEmpty()) {
            QMessageBox::warning(&dlg, QStringLiteral("缺少隧道"), QStringLiteral("WireGuard 路由必须选择一个隧道。"));
            return;
        }
        dlg.accept();
    });
    connect(buttons, &QDialogButtonBox::rejected, &dlg, &QDialog::reject);
    form->addRow(buttons);

    auto updateVisibility = [&]() {
        const QString kind = kindCombo->currentData().toString();
        const bool isSingle = (kind == QLatin1String("single"));
        const bool isWg = (kind == QLatin1String("wireguard"));
        setFormRowVisible(form, poolWrap, isSingle);
        setFormRowVisible(form, detourCombo, isSingle);
        setFormRowVisible(form, tunnelCombo, isWg);
        dlg.adjustSize();
    };
    connect(kindCombo, &QComboBox::currentIndexChanged, &dlg, updateVisibility);
    updateVisibility();

    if (dlg.exec() != QDialog::Accepted) return;

    if (isAdd) {
        route.insert("id", generateUniqueId(QStringLiteral("route")));
    }
    const QString name = nameEdit->text().trimmed();
    if (name.isEmpty()) route.remove("name");
    else route.insert("name", name);
    route.insert("enabled", enabledCheck->isChecked());
    const QString kind = kindCombo->currentData().toString();
    route.insert("kind", kind);

    if (kind == QLatin1String("single")) {
        route.remove("tunnel");
        QStringList primaryIds;
        QStringList udpIds;
        for (const auto& entry : pool) {
            primaryIds.append(entry.nodeId);
            if (entry.udp) udpIds.append(entry.nodeId);
        }
        if (primaryIds.size() == 1) {
            route.insert("node", primaryIds.first());
            route.remove("nodes");
        } else {
            route.insert("nodes", QJsonArray::fromStringList(primaryIds));
            route.remove("node");
        }
        if (udpIds.isEmpty()) {
            route.remove("udp_node");
            route.remove("udp_nodes");
        } else if (udpIds.size() == 1) {
            route.insert("udp_node", udpIds.first());
            route.remove("udp_nodes");
        } else {
            route.insert("udp_nodes", QJsonArray::fromStringList(udpIds));
            route.remove("udp_node");
        }

        const QString newDetour = detourCombo->currentData().toString();
        if (newDetour.isEmpty()) route.remove("detour");
        else route.insert("detour", newDetour);
    } else {
        route.remove("node");
        route.remove("nodes");
        route.remove("udp_node");
        route.remove("udp_nodes");
        route.remove("detour");
        if (kind == QLatin1String("wireguard")) {
            route.insert("tunnel", tunnelCombo->currentData().toString());
        }
    }

    if (isAdd) routes.append(route);
    else routes[routeIndex] = route;
    m_draftIntent.insert("routes", routes);
    markDirty();
    syncIntentToViews();
}

void MainWindow::toggleRouteEnabled(int routeIndex) {
    QJsonArray routes = m_draftIntent.value("routes").toArray();
    if (routeIndex < 0 || routeIndex >= routes.size()) return;
    QJsonObject route = routes[routeIndex].toObject();
    if (isSystemProtectedRoute(route)) return;
    route.insert("enabled", !route.value("enabled").toBool());
    routes[routeIndex] = route;
    m_draftIntent.insert("routes", routes);
    markDirty();
    syncIntentToViews();
}

void MainWindow::deleteRoute(int routeIndex) {
    QJsonArray routes = m_draftIntent.value("routes").toArray();
    if (routeIndex < 0 || routeIndex >= routes.size()) return;
    const QJsonObject route = routes[routeIndex].toObject();
    if (isSystemProtectedRoute(route)) return;
    const QString rid = route.value("id").toString();

    QStringList refs;
    for (const auto& rv : m_draftIntent.value("rules").toArray()) {
        const auto rule = rv.toObject();
        if (rule.value("route").toString() == rid) {
            refs.append(QStringLiteral("规则「%1」").arg(nonEmpty(rule.value("name").toString(), rule.value("id").toString())));
        }
    }
    for (const auto& rv : routes) {
        const auto other = rv.toObject();
        if (other.value("detour").toString() == rid) {
            refs.append(QStringLiteral("前置路由「%1」").arg(routeDisplayName(other)));
        }
    }
    for (const auto& rsv : m_draftIntent.value("rule_sets").toArray()) {
        const auto rs = rsv.toObject();
        if (rs.value("detour").toString() == rid) {
            refs.append(QStringLiteral("远程规则集「%1」").arg(nonEmpty(rs.value("name").toString(), rs.value("id").toString())));
        }
    }
    if (!refs.isEmpty()) {
        QMessageBox::warning(this, QStringLiteral("无法删除路由"),
                             QStringLiteral("以下配置正在引用此路由，请先修改引用后再删除：\n%1").arg(refs.join('\n')));
        return;
    }

    routes.removeAt(routeIndex);
    m_draftIntent.insert("routes", routes);
    markDirty();
    syncIntentToViews();
}

// --- Rules CRUD ---

void MainWindow::updateRuleActionButtons() {
    if (!m_ruleEditBtn) return;
    const QString ruleId = selectedRowId(m_rulesTable);
    const QJsonArray rules = m_draftIntent.value("rules").toArray();
    const int idx = findIndexById(rules, ruleId);
    const bool valid = idx >= 0;
    const bool isDefault = valid && rules[idx].toObject().value("default").toBool();
    const bool searching = m_ruleSearch && !m_ruleSearch->text().trimmed().isEmpty();
    const bool canMoveUp = valid && !isDefault && !searching && idx > 0;
    const bool nextIsDefault = (idx >= 0 && idx + 1 < rules.size()) ? rules[idx + 1].toObject().value("default").toBool() : true;
    const bool canMoveDown = valid && !isDefault && !searching && idx + 1 < rules.size() && !nextIsDefault;

    m_ruleEditBtn->setEnabled(valid);
    m_ruleToggleBtn->setEnabled(valid && !isDefault);
    m_ruleDeleteBtn->setEnabled(valid && !isDefault);
    m_ruleUpBtn->setEnabled(canMoveUp);
    m_ruleDownBtn->setEnabled(canMoveDown);
}

void MainWindow::openRuleDialog(const QString& ruleId) {
    QJsonArray rules = m_draftIntent.value("rules").toArray();
    const int idx = findIndexById(rules, ruleId);
    if (idx < 0) return;

    QJsonObject rule = rules[idx].toObject();
    const bool isDefault = rule.value("default").toBool();

    QDialog dlg(this);
    dlg.setWindowTitle(isDefault ? QStringLiteral("编辑默认兜底规则")
                                 : QStringLiteral("编辑规则 — %1").arg(nonEmpty(rule.value("name").toString(), ruleId)));
    dlg.setMinimumWidth(480);
    auto* form = new QFormLayout(&dlg);

    auto* nameEdit = new QLineEdit(rule.value("name").toString(), &dlg);
    auto* enabledCheck = new QCheckBox(QStringLiteral("启用此规则"), &dlg);
    enabledCheck->setChecked(rule.value("enabled").toBool(true));
    if (isDefault) enabledCheck->setEnabled(false);

    auto* routeCombo = new QComboBox(&dlg);
    for (const auto& rv : m_draftIntent.value("routes").toArray()) {
        const auto r = rv.toObject();
        const QString rid = r.value("id").toString();
        QString label = routeDisplayName(r);
        if (!r.value("enabled").toBool()) label += QStringLiteral(" (停用)");
        routeCombo->addItem(label, rid);
    }
    if (const int curR = routeCombo->findData(rule.value("route").toString()); curR >= 0) {
        routeCombo->setCurrentIndex(curR);
    }

    auto* dnsCombo = new QComboBox(&dlg);
    for (const auto& dv : m_draftIntent.value("dns_profiles").toArray()) {
        const auto d = dv.toObject();
        const QString did = d.value("id").toString();
        QString label = nonEmpty(d.value("name").toString(), did);
        if (!d.value("enabled").toBool()) label += QStringLiteral(" (停用)");
        dnsCombo->addItem(label, did);
    }
    if (const int curD = dnsCombo->findData(rule.value("dns_profile").toString()); curD >= 0) {
        dnsCombo->setCurrentIndex(curD);
    }

    form->addRow(QStringLiteral("规则名称："), nameEdit);
    form->addRow(QStringLiteral("状态："), enabledCheck);
    form->addRow(QStringLiteral("目标路由："), routeCombo);
    form->addRow(QStringLiteral("DNS 方案："), dnsCombo);

    QCheckBox* allowedIpsCheck = nullptr;
    QList<QCheckBox*> inboundChecks;
    QStringList unknownInbounds;
    QList<QCheckBox*> ruleSetChecks;
    QStringList unknownRuleSets;
    QLineEdit* domainEdit = nullptr;
    QLineEdit* ipEdit = nullptr;
    QLineEdit* srcIpEdit = nullptr;
    QLineEdit* srcMacEdit = nullptr;
    QCheckBox* tcpCheck = nullptr;
    QCheckBox* udpCheck = nullptr;
    QLineEdit* protoEdit = nullptr;
    QLineEdit* portEdit = nullptr;
    QLineEdit* portRangeEdit = nullptr;

    if (!isDefault) {
        allowedIpsCheck = new QCheckBox(QStringLiteral("自动匹配 WireGuard 隧道的 AllowedIPs"), &dlg);
        allowedIpsCheck->setChecked(rule.value("allowed_ips").toBool());
        form->addRow(QStringLiteral("WireGuard："), allowedIpsCheck);

        const QStringList selectedInbounds = jsonStringList(rule.value("inbound").toArray());
        const auto lps = m_draftIntent.value("local_proxies").toArray();
        if (!lps.isEmpty()) {
            auto* inboundWrap = new QWidget(&dlg);
            auto* inboundLayout = new QHBoxLayout(inboundWrap);
            inboundLayout->setContentsMargins(0, 0, 0, 0);
            for (const auto& lv : lps) {
                const auto lp = lv.toObject();
                const QString lid = lp.value("id").toString();
                auto* cb = new QCheckBox(nonEmpty(lp.value("name").toString(), lid), inboundWrap);
                cb->setProperty("proxy_id", lid);
                cb->setChecked(selectedInbounds.contains(lid));
                inboundChecks.append(cb);
                inboundLayout->addWidget(cb);
            }
            inboundLayout->addStretch(1);
            form->addRow(QStringLiteral("本地入站："), inboundWrap);
        }
        for (const auto& lid : selectedInbounds) {
            bool matched = false;
            for (auto* cb : inboundChecks) {
                if (cb->property("proxy_id").toString() == lid) { matched = true; break; }
            }
            if (!matched) unknownInbounds.append(lid);
        }

        const QStringList selectedRuleSets = jsonStringList(rule.value("rule_set").toArray());
        const auto rss = m_draftIntent.value("rule_sets").toArray();
        if (!rss.isEmpty()) {
            auto* rsWrap = new QWidget(&dlg);
            auto* rsGrid = new QGridLayout(rsWrap);
            rsGrid->setContentsMargins(0, 0, 0, 0);
            int col = 0, row = 0;
            for (const auto& rsv : rss) {
                const auto rs = rsv.toObject();
                const QString rsid = rs.value("id").toString();
                QString rsLabel = nonEmpty(rs.value("name").toString(), rsid);
                if (!rs.value("enabled").toBool(true)) rsLabel += QStringLiteral(" (停用)");
                auto* cb = new QCheckBox(rsLabel, rsWrap);
                cb->setProperty("ruleset_id", rsid);
                cb->setChecked(selectedRuleSets.contains(rsid));
                ruleSetChecks.append(cb);
                rsGrid->addWidget(cb, row, col);
                if (++col >= 2) { col = 0; ++row; }
            }
            form->addRow(QStringLiteral("远程规则集："), rsWrap);
        }
        for (const auto& rsid : selectedRuleSets) {
            bool matched = false;
            for (auto* cb : ruleSetChecks) {
                if (cb->property("ruleset_id").toString() == rsid) { matched = true; break; }
            }
            if (!matched) unknownRuleSets.append(rsid);
        }

        domainEdit = new QLineEdit(joinJsonArray(rule.value("domain_match").toArray()), &dlg);
        domainEdit->setPlaceholderText(QStringLiteral("逗号分隔，如 domain:example.com, full:a.b, geosite:cn"));
        ipEdit = new QLineEdit(joinJsonArray(rule.value("ip_match").toArray()), &dlg);
        ipEdit->setPlaceholderText(QStringLiteral("逗号分隔，如 1.2.3.0/24, geoip:cn"));
        srcIpEdit = new QLineEdit(joinJsonArray(rule.value("source_ip_cidr").toArray()), &dlg);
        srcIpEdit->setPlaceholderText(QStringLiteral("逗号分隔，如 192.168.1.0/24"));
        srcMacEdit = new QLineEdit(joinJsonArray(rule.value("source_mac_address").toArray()), &dlg);
        srcMacEdit->setPlaceholderText(QStringLiteral("逗号分隔，如 02:00:00:00:00:77"));

        const QStringList nets = jsonStringList(rule.value("network").toArray());
        auto* netWrap = new QWidget(&dlg);
        auto* netLayout = new QHBoxLayout(netWrap);
        netLayout->setContentsMargins(0, 0, 0, 0);
        tcpCheck = new QCheckBox(QStringLiteral("TCP"), netWrap);
        udpCheck = new QCheckBox(QStringLiteral("UDP"), netWrap);
        tcpCheck->setChecked(nets.contains(QStringLiteral("tcp")));
        udpCheck->setChecked(nets.contains(QStringLiteral("udp")));
        netLayout->addWidget(tcpCheck);
        netLayout->addWidget(udpCheck);
        netLayout->addStretch(1);

        protoEdit = new QLineEdit(joinJsonArray(rule.value("protocol").toArray()), &dlg);
        protoEdit->setPlaceholderText(QStringLiteral("tls, http, quic, dns, stun, bittorrent, dtls, ssh, rdp, ntp"));
        portEdit = new QLineEdit(joinJsonArray(rule.value("port").toArray()), &dlg);
        portEdit->setPlaceholderText(QStringLiteral("逗号分隔端口，如 80, 443"));
        portRangeEdit = new QLineEdit(joinJsonArray(rule.value("port_range").toArray()), &dlg);
        portRangeEdit->setPlaceholderText(QStringLiteral("逗号分隔端口范围，如 30000:31000"));

        form->addRow(QStringLiteral("域名匹配："), domainEdit);
        form->addRow(QStringLiteral("目标 IP 匹配："), ipEdit);
        form->addRow(QStringLiteral("源 IP CIDR："), srcIpEdit);
        form->addRow(QStringLiteral("源 MAC 地址："), srcMacEdit);
        form->addRow(QStringLiteral("传输层协议："), netWrap);
        form->addRow(QStringLiteral("嗅探应用协议："), protoEdit);
        form->addRow(QStringLiteral("目标端口："), portEdit);
        form->addRow(QStringLiteral("目标端口范围："), portRangeEdit);
    }

    auto* buttons = new QDialogButtonBox(QDialogButtonBox::Ok | QDialogButtonBox::Cancel, &dlg);
    connect(buttons, &QDialogButtonBox::accepted, &dlg, &QDialog::accept);
    connect(buttons, &QDialogButtonBox::rejected, &dlg, &QDialog::reject);
    form->addRow(buttons);

    if (dlg.exec() != QDialog::Accepted) return;

    const QString name = nameEdit->text().trimmed();
    if (name.isEmpty()) rule.remove("name");
    else rule.insert("name", name);
    rule.insert("enabled", isDefault ? true : enabledCheck->isChecked());
    rule.insert("route", routeCombo->currentData().toString());
    rule.insert("dns_profile", dnsCombo->currentData().toString());

    if (!isDefault) {
        if (allowedIpsCheck->isChecked()) rule.insert("allowed_ips", true);
        else rule.remove("allowed_ips");

        QStringList inbounds = unknownInbounds;
        for (auto* cb : inboundChecks) {
            if (cb->isChecked()) inbounds.append(cb->property("proxy_id").toString());
        }
        if (inbounds.isEmpty()) rule.remove("inbound");
        else rule.insert("inbound", QJsonArray::fromStringList(inbounds));

        QStringList pickedRuleSets = unknownRuleSets;
        for (auto* cb : ruleSetChecks) {
            if (cb->isChecked()) pickedRuleSets.append(cb->property("ruleset_id").toString());
        }
        if (pickedRuleSets.isEmpty()) rule.remove("rule_set");
        else rule.insert("rule_set", QJsonArray::fromStringList(pickedRuleSets));

        auto setOrRemoveStringArray = [&](const char* key, const QString& rawText) {
            const QStringList list = splitCSV(rawText);
            if (list.isEmpty()) rule.remove(QLatin1String(key));
            else rule.insert(QLatin1String(key), QJsonArray::fromStringList(list));
        };
        setOrRemoveStringArray("domain_match", domainEdit->text());
        setOrRemoveStringArray("ip_match", ipEdit->text());
        setOrRemoveStringArray("source_ip_cidr", srcIpEdit->text());
        setOrRemoveStringArray("source_mac_address", srcMacEdit->text());

        QStringList nets;
        if (tcpCheck->isChecked()) nets.append(QStringLiteral("tcp"));
        if (udpCheck->isChecked()) nets.append(QStringLiteral("udp"));
        if (nets.isEmpty()) rule.remove("network");
        else rule.insert("network", QJsonArray::fromStringList(nets));

        QStringList protos;
        for (const auto& p : splitCSV(protoEdit->text())) protos.append(p.toLower());
        if (protos.isEmpty()) rule.remove("protocol");
        else rule.insert("protocol", QJsonArray::fromStringList(protos));

        QJsonArray ports;
        for (const auto& ps : splitCSV(portEdit->text())) {
            bool ok = false;
            const int pv = ps.toInt(&ok);
            if (ok && pv >= 1 && pv <= 65535) ports.append(pv);
        }
        if (ports.isEmpty()) rule.remove("port");
        else rule.insert("port", ports);
        setOrRemoveStringArray("port_range", portRangeEdit->text());
    }

    rules[idx] = rule;
    m_draftIntent.insert("rules", rules);
    rebuildRulesTable();
    markDirty();
}

void MainWindow::toggleRuleEnabled(const QString& ruleId) {
    QJsonArray rules = m_draftIntent.value("rules").toArray();
    const int idx = findIndexById(rules, ruleId);
    if (idx < 0) return;
    QJsonObject r = rules[idx].toObject();
    if (r.value("default").toBool()) return;
    r.insert("enabled", !r.value("enabled").toBool());
    rules[idx] = r;
    m_draftIntent.insert("rules", rules);
    rebuildRulesTable();
    markDirty();
}

void MainWindow::deleteRule(const QString& ruleId) {
    QJsonArray rules = m_draftIntent.value("rules").toArray();
    const int idx = findIndexById(rules, ruleId);
    if (idx < 0 || rules[idx].toObject().value("default").toBool()) return;
    rules.removeAt(idx);
    m_draftIntent.insert("rules", rules);
    rebuildRulesTable();
    markDirty();
}

void MainWindow::moveRule(const QString& ruleId, int delta) {
    QJsonArray rules = m_draftIntent.value("rules").toArray();
    const int idx = findIndexById(rules, ruleId);
    if (idx < 0 || rules[idx].toObject().value("default").toBool()) return;
    const int target = idx + delta;
    if (target < 0 || target >= rules.size()) return;
    if (rules[target].toObject().value("default").toBool()) return;

    const QJsonValue moved = rules[idx];
    rules[idx] = rules[target];
    rules[target] = moved;
    m_draftIntent.insert("rules", rules);
    rebuildRulesTable();
    markDirty();
}

// --- DNS Profiles CRUD ---

void MainWindow::updateDnsActionButtons() {
    if (!m_dnsEditBtn) return;
    const bool hasSel = m_dnsTable->currentRow() >= 0;
    m_dnsEditBtn->setEnabled(hasSel);
    m_dnsToggleBtn->setEnabled(hasSel);
    m_dnsDeleteBtn->setEnabled(hasSel);
}

void MainWindow::openDnsProfileDialog(const QString& dnsId) {
    QJsonArray list = m_draftIntent.value("dns_profiles").toArray();
    const int idx = findIndexById(list, dnsId);
    const bool isAdd = (idx < 0);
    QJsonObject dns = isAdd ? QJsonObject{{"enabled", true}, {"protocol", QStringLiteral("udp")}, {"server_port", 53}}
                            : list[idx].toObject();

    QDialog dlg(this);
    dlg.setWindowTitle(isAdd ? QStringLiteral("添加 DNS 方案")
                             : QStringLiteral("编辑 DNS 方案 — %1").arg(nonEmpty(dns.value("name").toString(), dnsId)));
    dlg.setMinimumWidth(420);
    auto* form = new QFormLayout(&dlg);

    auto* nameEdit = new QLineEdit(dns.value("name").toString(), &dlg);
    auto* enabledCheck = new QCheckBox(QStringLiteral("启用此 DNS 方案"), &dlg);
    enabledCheck->setChecked(dns.value("enabled").toBool(true));

    auto* protoCombo = new QComboBox(&dlg);
    protoCombo->addItem(QStringLiteral("UDP"), QStringLiteral("udp"));
    protoCombo->addItem(QStringLiteral("TCP"), QStringLiteral("tcp"));
    protoCombo->addItem(QStringLiteral("DoT (TLS)"), QStringLiteral("tls"));
    protoCombo->addItem(QStringLiteral("DoH (HTTPS)"), QStringLiteral("https"));
    protoCombo->addItem(QStringLiteral("DoQ (QUIC)"), QStringLiteral("quic"));
    protoCombo->addItem(QStringLiteral("DoH3 (HTTP/3)"), QStringLiteral("h3"));
    if (const int pIdx = protoCombo->findData(dns.value("protocol").toString(QStringLiteral("udp"))); pIdx >= 0) {
        protoCombo->setCurrentIndex(pIdx);
    }

    auto* serverEdit = new QLineEdit(dns.value("server").toString(), &dlg);
    serverEdit->setPlaceholderText(QStringLiteral("IP 或域名，如 1.1.1.1 或 dns.google"));

    auto* portSpin = new QSpinBox(&dlg);
    portSpin->setRange(1, 65535);
    portSpin->setValue(dns.value("server_port").toInt(53) > 0 ? dns.value("server_port").toInt(53) : 53);

    auto* strategyCombo = new QComboBox(&dlg);
    populateStrategyCombo(strategyCombo, true);
    if (const int sIdx = strategyCombo->findData(dns.value("domain_strategy").toString()); sIdx >= 0) {
        strategyCombo->setCurrentIndex(sIdx);
    }

    auto* tlsNameEdit = new QLineEdit(dns.value("tls_server_name").toString(), &dlg);
    tlsNameEdit->setPlaceholderText(QStringLiteral("如 dns.google（加密 DNS 必填）"));
    auto* pathEdit = new QLineEdit(dns.value("path").toString(), &dlg);
    pathEdit->setPlaceholderText(QStringLiteral("如 /dns-query（DoH / DoH3 可选）"));
    auto* insecureCheck = new QCheckBox(QStringLiteral("跳过 TLS 证书验证"), &dlg);
    insecureCheck->setChecked(dns.value("insecure").toBool());

    form->addRow(QStringLiteral("方案名称："), nameEdit);
    form->addRow(QStringLiteral("状态："), enabledCheck);
    form->addRow(QStringLiteral("协议："), protoCombo);
    form->addRow(QStringLiteral("服务器："), serverEdit);
    form->addRow(QStringLiteral("端口："), portSpin);
    form->addRow(QStringLiteral("域名解析策略："), strategyCombo);
    form->addRow(QStringLiteral("TLS 服务器名 (SNI)："), tlsNameEdit);
    form->addRow(QStringLiteral("HTTP 路径："), pathEdit);
    form->addRow(QStringLiteral("证书选项："), insecureCheck);

    auto updateDnsFields = [&](bool updatePort) {
        const QString proto = protoCombo->currentData().toString();
        const bool enc = isEncryptedDnsProtocol(proto);
        const bool http = isHttpDnsProtocol(proto);
        setFormRowVisible(form, tlsNameEdit, enc);
        setFormRowVisible(form, insecureCheck, enc);
        setFormRowVisible(form, pathEdit, http);
        if (updatePort) {
            const int cur = portSpin->value();
            if (cur == 53 || cur == 853 || cur == 443) {
                portSpin->setValue(defaultPortForDnsProtocol(proto));
            }
        }
    };
    connect(protoCombo, &QComboBox::currentIndexChanged, &dlg, [updateDnsFields]() { updateDnsFields(true); });
    updateDnsFields(false);

    auto* buttons = new QDialogButtonBox(QDialogButtonBox::Ok | QDialogButtonBox::Cancel, &dlg);
    connect(buttons, &QDialogButtonBox::accepted, &dlg, [&]() {
        if (serverEdit->text().trimmed().isEmpty()) {
            QMessageBox::warning(&dlg, QStringLiteral("缺少服务器"), QStringLiteral("请输入 DNS 服务器地址。"));
            return;
        }
        const QString proto = protoCombo->currentData().toString();
        if (isEncryptedDnsProtocol(proto) && tlsNameEdit->text().trimmed().isEmpty()) {
            QMessageBox::warning(&dlg, QStringLiteral("缺少 SNI"), QStringLiteral("加密 DNS（DoT / DoH / DoQ / DoH3）必须填写 TLS 服务器名。"));
            return;
        }
        const QString path = pathEdit->text().trimmed();
        if (isHttpDnsProtocol(proto) && !path.isEmpty() && !path.startsWith('/')) {
            QMessageBox::warning(&dlg, QStringLiteral("路径格式无效"), QStringLiteral("DoH / DoH3 的 HTTP 路径必须以 / 开头。"));
            return;
        }
        dlg.accept();
    });
    connect(buttons, &QDialogButtonBox::rejected, &dlg, &QDialog::reject);
    form->addRow(buttons);

    if (dlg.exec() != QDialog::Accepted) return;

    if (isAdd) {
        dns.insert("id", generateUniqueId(QStringLiteral("dns")));
    }
    const QString name = nameEdit->text().trimmed();
    if (name.isEmpty()) dns.remove("name");
    else dns.insert("name", name);
    dns.insert("enabled", enabledCheck->isChecked());
    const QString proto = protoCombo->currentData().toString();
    dns.insert("protocol", proto);
    dns.insert("server", serverEdit->text().trimmed());
    dns.insert("server_port", portSpin->value());

    const QString strat = strategyCombo->currentData().toString();
    if (strat.isEmpty()) dns.remove("domain_strategy");
    else dns.insert("domain_strategy", strat);

    if (isEncryptedDnsProtocol(proto)) {
        dns.insert("tls_server_name", tlsNameEdit->text().trimmed());
        if (insecureCheck->isChecked()) dns.insert("insecure", true);
        else dns.remove("insecure");
    } else {
        dns.remove("tls_server_name");
        dns.remove("insecure");
    }

    if (isHttpDnsProtocol(proto) && !pathEdit->text().trimmed().isEmpty()) {
        dns.insert("path", pathEdit->text().trimmed());
    } else {
        dns.remove("path");
    }

    if (isAdd) list.append(dns);
    else list[idx] = dns;
    m_draftIntent.insert("dns_profiles", list);
    markDirty();
    syncIntentToViews();
}

void MainWindow::toggleDnsProfileEnabled(const QString& dnsId) {
    QJsonArray list = m_draftIntent.value("dns_profiles").toArray();
    const int idx = findIndexById(list, dnsId);
    if (idx < 0) return;
    QJsonObject d = list[idx].toObject();
    d.insert("enabled", !d.value("enabled").toBool());
    list[idx] = d;
    m_draftIntent.insert("dns_profiles", list);
    markDirty();
    syncIntentToViews();
}

void MainWindow::deleteDnsProfile(const QString& dnsId) {
    QStringList refs;
    for (const auto& rv : m_draftIntent.value("rules").toArray()) {
        const auto rule = rv.toObject();
        if (rule.value("dns_profile").toString() == dnsId) {
            refs.append(QStringLiteral("规则「%1」").arg(nonEmpty(rule.value("name").toString(), rule.value("id").toString())));
        }
    }
    if (!refs.isEmpty()) {
        QMessageBox::warning(this, QStringLiteral("无法删除 DNS 方案"),
                             QStringLiteral("以下规则正在引用此 DNS 方案，请先修改引用后再删除：\n%1").arg(refs.join('\n')));
        return;
    }

    QJsonArray list = m_draftIntent.value("dns_profiles").toArray();
    const int idx = findIndexById(list, dnsId);
    if (idx < 0) return;
    list.removeAt(idx);
    m_draftIntent.insert("dns_profiles", list);
    markDirty();
    syncIntentToViews();
}

// --- Local Proxies CRUD ---

void MainWindow::updateLocalProxyActionButtons() {
    if (!m_lpEditBtn) return;
    const bool hasSel = m_localProxyTable->currentRow() >= 0;
    m_lpEditBtn->setEnabled(hasSel);
    m_lpToggleBtn->setEnabled(hasSel);
    m_lpDeleteBtn->setEnabled(hasSel);
}

void MainWindow::openLocalProxyDialog(const QString& proxyId) {
    QJsonArray list = m_draftIntent.value("local_proxies").toArray();
    const int idx = findIndexById(list, proxyId);
    const bool isAdd = (idx < 0);
    QJsonObject lp = isAdd ? QJsonObject{{"enabled", true}, {"protocol", QStringLiteral("mixed")}, {"listen", QStringLiteral("127.0.0.1")}, {"listen_port", 1090}}
                           : list[idx].toObject();

    QDialog dlg(this);
    dlg.setWindowTitle(isAdd ? QStringLiteral("添加本地入站代理")
                             : QStringLiteral("编辑本地入站代理 — %1").arg(nonEmpty(lp.value("name").toString(), proxyId)));
    dlg.setMinimumWidth(400);
    auto* form = new QFormLayout(&dlg);

    auto* nameEdit = new QLineEdit(lp.value("name").toString(), &dlg);
    auto* enabledCheck = new QCheckBox(QStringLiteral("启用此本地入站"), &dlg);
    enabledCheck->setChecked(lp.value("enabled").toBool(true));

    auto* protoCombo = new QComboBox(&dlg);
    protoCombo->addItem(QStringLiteral("混合 (SOCKS + HTTP)"), QStringLiteral("mixed"));
    protoCombo->addItem(QStringLiteral("SOCKS"), QStringLiteral("socks"));
    protoCombo->addItem(QStringLiteral("HTTP CONNECT"), QStringLiteral("http"));
    if (const int pIdx = protoCombo->findData(lp.value("protocol").toString(QStringLiteral("mixed"))); pIdx >= 0) {
        protoCombo->setCurrentIndex(pIdx);
    }

    auto* listenEdit = new QLineEdit(lp.value("listen").toString(QStringLiteral("127.0.0.1")), &dlg);
    listenEdit->setPlaceholderText(QStringLiteral("监听 IP，如 127.0.0.1 或 0.0.0.0"));

    auto* portSpin = new QSpinBox(&dlg);
    portSpin->setRange(1, 65535);
    portSpin->setValue(lp.value("listen_port").toInt(1090) > 0 ? lp.value("listen_port").toInt(1090) : 1090);

    auto* userEdit = new QLineEdit(lp.value("username").toString(), &dlg);
    userEdit->setPlaceholderText(QStringLiteral("可选（非回环地址监听时必填）"));
    auto* passEdit = new QLineEdit(lp.value("password").toString(), &dlg);
    passEdit->setEchoMode(QLineEdit::Password);
    passEdit->setPlaceholderText(QStringLiteral("与用户名同时填写或同时留空"));

    form->addRow(QStringLiteral("入站名称："), nameEdit);
    form->addRow(QStringLiteral("状态："), enabledCheck);
    form->addRow(QStringLiteral("协议："), protoCombo);
    form->addRow(QStringLiteral("监听地址："), listenEdit);
    form->addRow(QStringLiteral("监听端口："), portSpin);
    form->addRow(QStringLiteral("用户名："), userEdit);
    form->addRow(QStringLiteral("密码："), passEdit);

    auto* buttons = new QDialogButtonBox(QDialogButtonBox::Ok | QDialogButtonBox::Cancel, &dlg);
    connect(buttons, &QDialogButtonBox::accepted, &dlg, [&]() {
        const QHostAddress listenAddr(listenEdit->text().trimmed());
        if (listenAddr.isNull()) {
            QMessageBox::warning(&dlg, QStringLiteral("地址无效"), QStringLiteral("监听地址必须是一个合法的 IP 地址。"));
            return;
        }
        const QString user = userEdit->text();
        const QString pass = passEdit->text();
        if (user.isEmpty() != pass.isEmpty()) {
            QMessageBox::warning(&dlg, QStringLiteral("认证配置不完整"), QStringLiteral("用户名和密码必须同时填写或同时留空。"));
            return;
        }
        if (!listenAddr.isLoopback() && user.isEmpty()) {
            QMessageBox::warning(&dlg, QStringLiteral("需要认证"), QStringLiteral("监听在非回环地址时必须设置用户名和密码。"));
            return;
        }
        dlg.accept();
    });
    connect(buttons, &QDialogButtonBox::rejected, &dlg, &QDialog::reject);
    form->addRow(buttons);

    if (dlg.exec() != QDialog::Accepted) return;

    if (isAdd) {
        lp.insert("id", generateUniqueId(QStringLiteral("proxy")));
    }
    const QString name = nameEdit->text().trimmed();
    if (name.isEmpty()) lp.remove("name");
    else lp.insert("name", name);
    lp.insert("enabled", enabledCheck->isChecked());
    lp.insert("protocol", protoCombo->currentData().toString());
    lp.insert("listen", listenEdit->text().trimmed());
    lp.insert("listen_port", portSpin->value());

    const QString user = userEdit->text();
    const QString pass = passEdit->text();
    if (user.isEmpty()) {
        lp.remove("username");
        lp.remove("password");
    } else {
        lp.insert("username", user);
        lp.insert("password", pass);
    }

    if (isAdd) list.append(lp);
    else list[idx] = lp;
    m_draftIntent.insert("local_proxies", list);
    markDirty();
    syncIntentToViews();
}

void MainWindow::toggleLocalProxyEnabled(const QString& proxyId) {
    QJsonArray list = m_draftIntent.value("local_proxies").toArray();
    const int idx = findIndexById(list, proxyId);
    if (idx < 0) return;
    QJsonObject lp = list[idx].toObject();
    lp.insert("enabled", !lp.value("enabled").toBool());
    list[idx] = lp;
    m_draftIntent.insert("local_proxies", list);
    markDirty();
    syncIntentToViews();
}

void MainWindow::deleteLocalProxy(const QString& proxyId) {
    QStringList refs;
    for (const auto& rv : m_draftIntent.value("rules").toArray()) {
        const auto rule = rv.toObject();
        if (jsonStringList(rule.value("inbound").toArray()).contains(proxyId)) {
            refs.append(QStringLiteral("规则「%1」").arg(nonEmpty(rule.value("name").toString(), rule.value("id").toString())));
        }
    }
    if (!refs.isEmpty()) {
        QMessageBox::warning(this, QStringLiteral("无法删除本地入站"),
                             QStringLiteral("以下规则正在引用此本地入站，请先修改引用后再删除：\n%1").arg(refs.join('\n')));
        return;
    }

    QJsonArray list = m_draftIntent.value("local_proxies").toArray();
    const int idx = findIndexById(list, proxyId);
    if (idx < 0) return;
    list.removeAt(idx);
    m_draftIntent.insert("local_proxies", list);
    markDirty();
    syncIntentToViews();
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

namespace {
QString diffSectionLabel(const QString& section) {
    if (section == QLatin1String("main")) return QStringLiteral("基础设置");
    if (section == QLatin1String("bootstrap")) return QStringLiteral("引导 DNS");
    if (section == QLatin1String("nodes")) return QStringLiteral("节点");
    if (section == QLatin1String("subscriptions")) return QStringLiteral("订阅");
    if (section == QLatin1String("routes")) return QStringLiteral("路由");
    if (section == QLatin1String("dns_profiles")) return QStringLiteral("DNS 配置");
    if (section == QLatin1String("local_proxies")) return QStringLiteral("本地入口");
    if (section == QLatin1String("wireguard_tunnels")) return QStringLiteral("WireGuard");
    if (section == QLatin1String("rule_sets")) return QStringLiteral("远程规则集");
    if (section == QLatin1String("rules")) return QStringLiteral("分流规则");
    return section;
}

QString diffActionLabel(const QString& action) {
    if (action == QLatin1String("added")) return QStringLiteral("新增");
    if (action == QLatin1String("removed")) return QStringLiteral("删除");
    if (action == QLatin1String("reordered")) return QStringLiteral("重排");
    return QStringLiteral("修改");
}

QString formatDiffSummary(const QJsonObject& diff) {
    if (!diff.value("has_changes").toBool()) {
        return QStringLiteral("当前草稿与运行中配置一致");
    }
    const QString mode = diff.value("will_restart").toBool()
        ? QStringLiteral("将重启 sing-box 核心")
        : QStringLiteral("热切换（无需重启）");
    const auto arr = diff.value("changes").toArray();
    return QStringLiteral("%1 · 共 %2 处变更（点击「变更详情」查看）").arg(mode).arg(arr.size());
}
} // namespace

void MainWindow::refreshPendingDiff() {
    if (!m_client) return;
    const QString doc = m_rawJsonDirty
        ? m_rawJsonEditor->toPlainText()
        : QString::fromUtf8(QJsonDocument(m_draftIntent).toJson(QJsonDocument::Indented));
    QPointer<MainWindow> self(this);
    m_client->fetchDiff(doc, [self](const QJsonObject& resp, const QString& err) {
        if (!self || !err.isEmpty() || !resp.value("ok").toBool()) return;
        self->m_pendingDiff = resp.value("payload").toObject();
        if (self->m_applyBtn) {
            self->m_applyBtn->setToolTip(formatDiffSummary(self->m_pendingDiff));
        }
    });
}

void MainWindow::openDiffDialog() {
    if (!m_client) return;
    const QString doc = m_rawJsonDirty
        ? m_rawJsonEditor->toPlainText()
        : QString::fromUtf8(QJsonDocument(m_draftIntent).toJson(QJsonDocument::Indented));
    QPointer<MainWindow> self(this);
    m_client->fetchDiff(doc, [self](const QJsonObject& resp, const QString& err) {
        if (!self) return;
        if (!err.isEmpty() || !resp.value("ok").toBool()) {
            const QString msg = err.isEmpty() ? resp.value("error").toString() : err;
            QMessageBox::warning(self, QStringLiteral("获取变更详情失败"), msg);
            return;
        }
        const QJsonObject diff = resp.value("payload").toObject();
        self->m_pendingDiff = diff;
        if (self->m_applyBtn) {
            self->m_applyBtn->setToolTip(formatDiffSummary(diff));
        }

        QDialog dlg(self);
        dlg.setWindowTitle(QStringLiteral("配置变更预览"));
        dlg.resize(520, 380);
        auto* layout = new QVBoxLayout(&dlg);
        auto* summaryLbl = new QLabel(formatDiffSummary(diff), &dlg);
        QFont sf = summaryLbl->font();
        sf.setBold(true);
        summaryLbl->setFont(sf);
        layout->addWidget(summaryLbl);

        auto* list = new QListWidget(&dlg);
        const auto changes = diff.value("changes").toArray();
        if (changes.isEmpty()) {
            list->addItem(QStringLiteral("没有检测到配置差异。"));
        } else {
            for (const auto& cv : changes) {
                const auto c = cv.toObject();
                const QString sec = diffSectionLabel(c.value("section").toString());
                const QString act = diffActionLabel(c.value("action").toString());
                const QString name = c.value("name").toString();
                QStringList fields;
                for (const auto& fv : c.value("fields").toArray()) {
                    fields.append(fv.toString());
                }
                QString line = QStringLiteral("[%1] %2").arg(act, sec);
                if (!name.isEmpty()) line += QStringLiteral(" · ") + name;
                if (!fields.isEmpty()) line += QStringLiteral(" (%1)").arg(fields.join(QStringLiteral(", ")));
                list->addItem(line);
            }
        }
        layout->addWidget(list, 1);

        auto* buttons = new QDialogButtonBox(&dlg);
        auto* closeBtn = buttons->addButton(QStringLiteral("关闭"), QDialogButtonBox::RejectRole);
        auto* applyNowBtn = buttons->addButton(QStringLiteral("立即应用"), QDialogButtonBox::AcceptRole);
        connect(closeBtn, &QPushButton::clicked, &dlg, &QDialog::reject);
        connect(applyNowBtn, &QPushButton::clicked, &dlg, &QDialog::accept);
        layout->addWidget(buttons);

        if (dlg.exec() == QDialog::Accepted) {
            self->applyDraft();
        }
    });
}

void MainWindow::testActiveRouteDelays() {
    if (!m_client || m_proxies.isEmpty()) return;
    QStringList groups;
    QStringList targets;
    for (const auto& rv : m_draftIntent.value("routes").toArray()) {
        const auto r = rv.toObject();
        if (!r.value("enabled").toBool(true) || r.value("kind").toString() != QLatin1String("single")) continue;
        const QString id = r.value("id").toString();
        const QString primaryTag = QStringLiteral("steer-route-") + id;
        const QString udpTag = primaryTag + QStringLiteral("-udp");
        auto classify = [&](const QString& tag) {
            if (!m_proxies.contains(tag)) return;
            const auto all = m_proxies.value(tag).toObject().value("all").toArray();
            if (all.size() > 1) groups.append(tag);
            else targets.append(tag);
        };
        classify(primaryTag);
        classify(udpTag);
    }
    const int total = groups.size() + targets.size();
    if (total == 0) {
        statusBar()->showMessage(QStringLiteral("当前没有可测速的活跃路由"), 3000);
        return;
    }
    if (m_delayTestBtn) m_delayTestBtn->setEnabled(false);
    auto remaining = std::make_shared<int>(total);
    QPointer<MainWindow> self(this);
    auto handleResult = [self, remaining](const QJsonObject& resp, const QString& err) {
        if (!self) return;
        if (err.isEmpty() && resp.value("ok").toBool()) {
            const auto delays = resp.value("payload").toObject().value("delays").toObject();
            for (auto it = delays.begin(); it != delays.end(); ++it) {
                const int ms = it.value().toInt();
                if (ms > 0) self->m_memberDelays.insert(it.key(), ms);
            }
        }
        (*remaining)--;
        if (*remaining <= 0) {
            if (self->m_delayTestBtn) self->m_delayTestBtn->setEnabled(true);
            self->statusBar()->showMessage(QStringLiteral("实时延迟测试完成"), 3000);
            self->pollTelemetry();
        }
    };
    for (const QString& g : groups) m_client->testGroupDelay(g, handleResult);
    for (const QString& t : targets) m_client->testProxyDelay(t, handleResult);
}

// --- Subscriptions & Remote Rule-Sets CRUD ---

QJsonArray MainWindow::combinedNodesArray() const {
    QJsonArray out = m_draftIntent.value("nodes").toArray();
    QSet<QString> configuredSubs;
    for (const auto& sv : m_draftIntent.value("subscriptions").toArray()) {
        const QString sid = sv.toObject().value("id").toString();
        if (!sid.isEmpty()) configuredSubs.insert(sid);
    }
    for (const auto& nv : m_subscriptionNodes) {
        const auto obj = nv.toObject();
        if (configuredSubs.contains(obj.value("source_subscription").toString())) {
            out.append(obj);
        }
    }
    return out;
}

void MainWindow::refreshSubscriptionNodes() {
    if (!m_client) return;
    QPointer<MainWindow> self(this);
    m_client->fetchSubscriptionNodes([self](const QJsonObject& resp, const QString& err) {
        if (!self || !err.isEmpty() || !resp.value("ok").toBool()) return;
        QJsonArray flat;
        for (const auto& gv : resp.value("payload").toObject().value("subscriptions").toArray()) {
            for (const auto& nv : gv.toObject().value("nodes").toArray()) {
                QJsonObject n = nv.toObject();
                n.remove("manual_copy");
                flat.append(n);
            }
        }
        self->m_subscriptionNodes = flat;
        self->syncIntentToViews();
    });
}

void MainWindow::updateSubscriptionActionButtons() {
    if (!m_subEditBtn) return;
    const bool hasSel = !selectedRowId(m_subsTable).isEmpty();
    m_subEditBtn->setEnabled(hasSel);
    m_subRefreshBtn->setEnabled(hasSel);
    m_subDeleteBtn->setEnabled(hasSel);
}

void MainWindow::prunePolicyObjectsInDraft(const QString& subId) {
    if (subId.isEmpty()) return;
    QSet<QString> removedRoutes, removedDns;
    auto filterCollection = [&](const char* key, bool preserveDirectBlock, QSet<QString>* removedOut) {
        QJsonArray out;
        for (const auto& v : m_draftIntent.value(QLatin1String(key)).toArray()) {
            QJsonObject o = v.toObject();
            if (o.value("source_subscription").toString() == subId) {
                if (preserveDirectBlock) {
                    const QString kind = o.value("kind").toString();
                    if (kind == QLatin1String("direct") || kind == QLatin1String("block")) {
                        o.remove("source_subscription");
                        out.append(o);
                        continue;
                    }
                }
                if (removedOut) {
                    const QString id = o.value("id").toString();
                    if (!id.isEmpty()) removedOut->insert(id);
                }
                continue;
            }
            out.append(o);
        }
        m_draftIntent.insert(QLatin1String(key), out);
    };
    filterCollection("wireguard_tunnels", false, nullptr);
    filterCollection("rule_sets", false, nullptr);
    filterCollection("routes", true, &removedRoutes);
    filterCollection("dns_profiles", false, &removedDns);

    bool defaultNeedsFallbackDns = false;
    for (const auto& rv : m_draftIntent.value("rules").toArray()) {
        const auto r = rv.toObject();
        if (r.value("default").toBool() && removedDns.contains(r.value("dns_profile").toString())) {
            defaultNeedsFallbackDns = true;
            break;
        }
    }
    if (defaultNeedsFallbackDns && firstEnabledDnsProfileId().isEmpty()) {
        QString bootServer = m_draftIntent.value("bootstrap").toObject().value("server").toString();
        if (bootServer.isEmpty()) bootServer = QStringLiteral("1.1.1.1");
        QJsonArray nextDns = m_draftIntent.value("dns_profiles").toArray();
        nextDns.append(QJsonObject{
            {"id", generateUniqueId(QStringLiteral("dns"))},
            {"enabled", true},
            {"name", QStringLiteral("Default DNS")},
            {"protocol", QStringLiteral("udp")},
            {"server", bootServer},
            {"server_port", 53},
        });
        m_draftIntent.insert("dns_profiles", nextDns);
    }

    const QString directRouteId = firstEnabledRouteId(false);
    const QString fallbackDnsId = firstEnabledDnsProfileId();

    QJsonArray nextRules;
    for (const auto& rv : m_draftIntent.value("rules").toArray()) {
        QJsonObject r = rv.toObject();
        if (r.value("default").toBool()) {
            if (r.value("source_subscription").toString() == subId) {
                r.remove("source_subscription");
            }
            if (removedRoutes.contains(r.value("route").toString()) && !directRouteId.isEmpty()) {
                r.insert("route", directRouteId);
            }
            if (removedDns.contains(r.value("dns_profile").toString()) && !fallbackDnsId.isEmpty()) {
                r.insert("dns_profile", fallbackDnsId);
            }
            nextRules.append(r);
            continue;
        }
        if (r.value("source_subscription").toString() == subId) continue;
        nextRules.append(r);
    }
    m_draftIntent.insert("rules", nextRules);
}

void MainWindow::openSubscriptionDialog(const QString& subId) {
    QJsonArray list = m_draftIntent.value("subscriptions").toArray();
    const int idx = findIndexById(list, subId);
    const bool isAdd = (idx < 0);
    QJsonObject sub = isAdd
        ? QJsonObject{{"enabled", true}, {"update_interval", QStringLiteral("6h")}}
        : list[idx].toObject();
    const QString prevMode = sub.value("mode").toString();

    QDialog dlg(this);
    dlg.setWindowTitle(isAdd ? QStringLiteral("添加订阅")
                             : QStringLiteral("编辑订阅 — %1").arg(nonEmpty(sub.value("name").toString(), subId)));
    dlg.setMinimumWidth(460);
    auto* form = new QFormLayout(&dlg);

    auto* nameEdit = new QLineEdit(sub.value("name").toString(), &dlg);
    auto* enabledCheck = new QCheckBox(QStringLiteral("启用此订阅"), &dlg);
    enabledCheck->setChecked(sub.value("enabled").toBool(true));

    auto* modeCombo = new QComboBox(&dlg);
    modeCombo->addItem(QStringLiteral("仅节点"), QStringLiteral("nodes"));
    modeCombo->addItem(QStringLiteral("完整分流策略（节点 + 规则）"), QStringLiteral("policy"));
    if (prevMode == QLatin1String("policy")) modeCombo->setCurrentIndex(1);

    auto* urlEdit = new QLineEdit(sub.value("url").toString(), &dlg);
    urlEdit->setPlaceholderText(QStringLiteral("https://example.com/subscription 或 nekobox-full.json"));

    auto* intervalEdit = new QLineEdit(sub.value("update_interval").toString(QStringLiteral("6h")), &dlg);
    intervalEdit->setPlaceholderText(QStringLiteral("如 6h、12h、24h（留空仅手动更新）"));

    form->addRow(QStringLiteral("订阅名称："), nameEdit);
    form->addRow(QStringLiteral("状态："), enabledCheck);
    form->addRow(QStringLiteral("订阅模式："), modeCombo);
    form->addRow(QStringLiteral("订阅地址："), urlEdit);
    form->addRow(QStringLiteral("更新周期："), intervalEdit);

    auto* buttons = new QDialogButtonBox(QDialogButtonBox::Ok | QDialogButtonBox::Cancel, &dlg);
    connect(buttons, &QDialogButtonBox::accepted, &dlg, [&]() {
        const QUrl u(urlEdit->text().trimmed());
        if (!u.isValid() || (u.scheme() != QLatin1String("http") && u.scheme() != QLatin1String("https")) || u.host().isEmpty()) {
            QMessageBox::warning(&dlg, QStringLiteral("地址无效"), QStringLiteral("请输入完整的 HTTP 或 HTTPS 订阅地址。"));
            return;
        }
        dlg.accept();
    });
    connect(buttons, &QDialogButtonBox::rejected, &dlg, &QDialog::reject);
    form->addRow(buttons);

    if (dlg.exec() != QDialog::Accepted) return;

    if (isAdd) {
        sub.insert("id", generateUniqueId(QStringLiteral("subscription")));
    }
    const QString name = nameEdit->text().trimmed();
    if (name.isEmpty()) sub.remove("name");
    else sub.insert("name", name);
    sub.insert("enabled", enabledCheck->isChecked());
    sub.insert("url", urlEdit->text().trimmed());
    const QString nextMode = modeCombo->currentData().toString();
    if (nextMode == QLatin1String("policy")) sub.insert("mode", QStringLiteral("policy"));
    else sub.remove("mode");
    const QString interval = intervalEdit->text().trimmed();
    if (interval.isEmpty()) sub.remove("update_interval");
    else sub.insert("update_interval", interval);

    if (isAdd) list.append(sub);
    else list[idx] = sub;
    m_draftIntent.insert("subscriptions", list);
    if (!isAdd && prevMode == QLatin1String("policy") && nextMode != QLatin1String("policy")) {
        prunePolicyObjectsInDraft(subId);
    }
    markDirty();
    syncIntentToViews();
}

void MainWindow::refreshSelectedSubscription() {
    const QString subId = selectedRowId(m_subsTable);
    if (subId.isEmpty() || !m_client) return;
    if (m_dirty) {
        QMessageBox::information(this, QStringLiteral("请先保存更改"),
                                 QStringLiteral("当前有未应用的配置更改，请先点击「校验并应用」或「放弃更改」后再更新订阅。"));
        return;
    }
    if (m_subRefreshBtn) m_subRefreshBtn->setEnabled(false);
    statusBar()->showMessage(QStringLiteral("正在拉取并同步订阅..."));
    QPointer<MainWindow> self(this);
    m_client->updateSubscription(subId, [self, subId](const QJsonObject& resp, const QString& err) {
        if (!self) return;
        self->updateSubscriptionActionButtons();
        if (!err.isEmpty() || !resp.value("ok").toBool()) {
            const QString msg = err.isEmpty() ? resp.value("error").toString() : err;
            QMessageBox::warning(self, QStringLiteral("更新订阅失败"), msg);
            self->statusBar()->showMessage(QStringLiteral("订阅更新失败"), 5000);
            return;
        }
        self->statusBar()->showMessage(QStringLiteral("订阅已更新；如同步了新策略或节点，点击「启用」或重新应用即可生效"), 5000);
        self->refreshState();
    });
}

void MainWindow::deleteSubscription(const QString& subId) {
    QJsonArray list = m_draftIntent.value("subscriptions").toArray();
    const int idx = findIndexById(list, subId);
    if (idx < 0) return;

    QSet<QString> ownedNodes;
    for (const auto& nv : m_subscriptionNodes) {
        const auto no = nv.toObject();
        if (no.value("source_subscription").toString() == subId) {
            ownedNodes.insert(no.value("id").toString());
        }
    }
    QStringList refs;
    for (const auto& rv : m_draftIntent.value("routes").toArray()) {
        const auto route = rv.toObject();
        if (route.value("source_subscription").toString() == subId) continue;
        for (const QString& nid : routePrimaryNodeIds(route) + routeUdpNodeIds(route)) {
            if (ownedNodes.contains(nid)) {
                refs.append(QStringLiteral("路由「%1」").arg(routeDisplayName(route)));
                break;
            }
        }
    }
    if (!refs.isEmpty()) {
        QMessageBox::warning(this, QStringLiteral("无法删除订阅"),
                             QStringLiteral("以下手动路由正在引用该订阅的节点，请先修改引用后再删除：\n%1").arg(refs.join('\n')));
        return;
    }

    list.removeAt(idx);
    m_draftIntent.insert("subscriptions", list);
    prunePolicyObjectsInDraft(subId);
    markDirty();
    syncIntentToViews();
}

void MainWindow::updateRuleSetActionButtons() {
    if (!m_rsEditBtn) return;
    const bool hasSel = !selectedRowId(m_ruleSetsTable).isEmpty();
    m_rsEditBtn->setEnabled(hasSel);
    m_rsToggleBtn->setEnabled(hasSel);
    m_rsDeleteBtn->setEnabled(hasSel);
}

void MainWindow::openRuleSetDialog(const QString& ruleSetId) {
    QJsonArray list = m_draftIntent.value("rule_sets").toArray();
    const int idx = findIndexById(list, ruleSetId);
    const bool isAdd = (idx < 0);
    QJsonObject rs = isAdd
        ? QJsonObject{{"enabled", true}, {"format", QStringLiteral("binary")}, {"update_interval", QStringLiteral("24h")}}
        : list[idx].toObject();

    QDialog dlg(this);
    dlg.setWindowTitle(isAdd ? QStringLiteral("添加远程规则集")
                             : QStringLiteral("编辑远程规则集 — %1").arg(nonEmpty(rs.value("name").toString(), ruleSetId)));
    dlg.setMinimumWidth(460);
    auto* form = new QFormLayout(&dlg);

    auto* nameEdit = new QLineEdit(rs.value("name").toString(), &dlg);
    auto* enabledCheck = new QCheckBox(QStringLiteral("启用此远程规则集"), &dlg);
    enabledCheck->setChecked(rs.value("enabled").toBool(true));

    auto* formatCombo = new QComboBox(&dlg);
    formatCombo->addItem(QStringLiteral("二进制 (.srs)"), QStringLiteral("binary"));
    formatCombo->addItem(QStringLiteral("源码 (.json)"), QStringLiteral("source"));
    if (rs.value("format").toString() == QLatin1String("source")) formatCombo->setCurrentIndex(1);

    auto* urlEdit = new QLineEdit(rs.value("url").toString(), &dlg);
    urlEdit->setPlaceholderText(QStringLiteral("https://example.com/rules.srs 或 rules.json"));

    auto* detourCombo = new QComboBox(&dlg);
    detourCombo->addItem(QStringLiteral("直连"), QString());
    for (const auto& rv : m_draftIntent.value("routes").toArray()) {
        const auto r = rv.toObject();
        const QString kind = r.value("kind").toString();
        if (kind == QLatin1String("block") || kind == QLatin1String("direct")) continue;
        QString label = routeDisplayName(r);
        if (!r.value("enabled").toBool()) label += QStringLiteral(" (停用)");
        detourCombo->addItem(label, r.value("id").toString());
    }
    if (const int dIdx = detourCombo->findData(rs.value("detour").toString()); dIdx >= 0) {
        detourCombo->setCurrentIndex(dIdx);
    }

    auto* intervalEdit = new QLineEdit(rs.value("update_interval").toString(QStringLiteral("24h")), &dlg);
    intervalEdit->setPlaceholderText(QStringLiteral("如 12h、24h"));

    form->addRow(QStringLiteral("规则集名称："), nameEdit);
    form->addRow(QStringLiteral("状态："), enabledCheck);
    form->addRow(QStringLiteral("格式："), formatCombo);
    form->addRow(QStringLiteral("规则集地址："), urlEdit);
    form->addRow(QStringLiteral("下载路由："), detourCombo);
    form->addRow(QStringLiteral("更新周期："), intervalEdit);

    auto* buttons = new QDialogButtonBox(QDialogButtonBox::Ok | QDialogButtonBox::Cancel, &dlg);
    connect(buttons, &QDialogButtonBox::accepted, &dlg, [&]() {
        const QUrl u(urlEdit->text().trimmed());
        if (!u.isValid() || (u.scheme() != QLatin1String("http") && u.scheme() != QLatin1String("https")) || u.host().isEmpty() || u.hasFragment()) {
            QMessageBox::warning(&dlg, QStringLiteral("地址无效"), QStringLiteral("请输入不带 # 片段的完整 HTTP 或 HTTPS 地址。"));
            return;
        }
        dlg.accept();
    });
    connect(buttons, &QDialogButtonBox::rejected, &dlg, &QDialog::reject);
    form->addRow(buttons);

    if (dlg.exec() != QDialog::Accepted) return;

    if (isAdd) {
        rs.insert("id", generateUniqueId(QStringLiteral("ruleset")));
    }
    const QString name = nameEdit->text().trimmed();
    if (name.isEmpty()) rs.remove("name");
    else rs.insert("name", name);
    rs.insert("enabled", enabledCheck->isChecked());
    rs.insert("format", formatCombo->currentData().toString());
    rs.insert("url", urlEdit->text().trimmed());
    const QString detour = detourCombo->currentData().toString();
    if (detour.isEmpty()) rs.remove("detour");
    else rs.insert("detour", detour);
    const QString interval = intervalEdit->text().trimmed();
    if (interval.isEmpty()) rs.remove("update_interval");
    else rs.insert("update_interval", interval);

    if (isAdd) list.append(rs);
    else list[idx] = rs;
    m_draftIntent.insert("rule_sets", list);
    markDirty();
    syncIntentToViews();
}

void MainWindow::toggleRuleSetEnabled(const QString& ruleSetId) {
    QJsonArray list = m_draftIntent.value("rule_sets").toArray();
    const int idx = findIndexById(list, ruleSetId);
    if (idx < 0) return;
    QJsonObject rs = list[idx].toObject();
    rs.insert("enabled", !rs.value("enabled").toBool(true));
    list[idx] = rs;
    m_draftIntent.insert("rule_sets", list);
    markDirty();
    syncIntentToViews();
}

void MainWindow::deleteRuleSet(const QString& ruleSetId) {
    QStringList refs;
    for (const auto& rv : m_draftIntent.value("rules").toArray()) {
        const auto rule = rv.toObject();
        if (jsonStringList(rule.value("rule_set").toArray()).contains(ruleSetId)) {
            refs.append(QStringLiteral("规则「%1」").arg(nonEmpty(rule.value("name").toString(), rule.value("id").toString())));
        }
    }
    if (!refs.isEmpty()) {
        QMessageBox::warning(this, QStringLiteral("无法删除远程规则集"),
                             QStringLiteral("以下规则正在引用此远程规则集，请先修改引用后再删除：\n%1").arg(refs.join('\n')));
        return;
    }

    QJsonArray list = m_draftIntent.value("rule_sets").toArray();
    const int idx = findIndexById(list, ruleSetId);
    if (idx < 0) return;
    list.removeAt(idx);
    m_draftIntent.insert("rule_sets", list);
    markDirty();
    syncIntentToViews();
}
