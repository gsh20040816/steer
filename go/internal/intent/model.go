// SPDX-License-Identifier: GPL-3.0-or-later

// Package model defines Steer's platform-neutral canonical intent.
package intent

const SchemaVersion = 10

type Intent struct {
	WireGuardTunnels []WireGuardTunnel `json:"wireguard_tunnels,omitempty"`
	RuleSets         []RuleSet         `json:"rule_sets,omitempty"`
	Main             Main              `json:"main"`
	Bootstrap        Bootstrap         `json:"bootstrap"`
	Nodes            []Node            `json:"nodes"`
	Subscriptions    []Subscription    `json:"subscriptions"`
	Routes           []Route           `json:"routes"`
	DNSProfiles      []DNSProfile      `json:"dns_profiles"`
	LocalProxies     []LocalProxy      `json:"local_proxies"`
	Rules            []Rule            `json:"rules"`
}

type Main struct {
	DNSGroups          []DNSGroup     `json:"dns_groups,omitempty"`
	SelectorAutos      []SelectorAuto `json:"selector_autos,omitempty"`
	ID                 string         `json:"id"`
	SchemaVersion      int            `json:"schema_version"`
	Enabled            bool           `json:"enabled"`
	LogLevel           string         `json:"log_level"`
	ProbeDirectURL     string         `json:"probe_direct"`
	ProbeProxyURL      string         `json:"probe_proxy"`
	SpeedtestProxyURL  string         `json:"speedtest_proxy"`
	DNSCacheCapacity   int            `json:"dns_cache_capacity,omitempty"`
	DNSCachePersist    bool           `json:"dns_cache_persist,omitempty"`
	DNSOptimisticCache bool           `json:"dns_optimistic_cache,omitempty"`
	DefaultInterface   string         `json:"default_interface,omitempty"`
	InfraDomains       []string       `json:"infra_domains,omitempty"`
	Bypass             Bypass         `json:"bypass,omitempty"`
}

// Bypass configures kernel-level L3/interface static bypass primitives
// (rendered into platform nftables 0x2024 sets on OpenWrt/Linux).
type Bypass struct {
	GeoIPCN          bool     `json:"geoip_cn,omitempty"`
	Interfaces       []string `json:"interfaces,omitempty"`
	SourceCIDRs      []string `json:"source_cidrs,omitempty"`
	DestCIDRs        []string `json:"dest_cidrs,omitempty"`
	IPv6Suffixes     []string `json:"ipv6_suffixes,omitempty"`
	Ports            []int    `json:"ports,omitempty"`
	PortRanges       []string `json:"port_ranges,omitempty"`
	ProxyOverrideIPs []string `json:"proxy_override_ips,omitempty"`
}

type Bootstrap struct {
	ID         string `json:"id"`
	Protocol   string `json:"protocol"`
	Server     string `json:"server"`
	ServerPort int    `json:"server_port"`
	Strategy   string `json:"strategy"`
}

type Node struct {
	ID         string `json:"id"`
	Enabled    bool   `json:"enabled"`
	Name       string `json:"name,omitempty"`
	Type       string `json:"type"`
	Server     string `json:"server"`
	ServerPort int    `json:"server_port"`
	// DomainStrategy is the address strategy used to resolve a domain server.
	// Empty follows bootstrap.strategy; IP literal servers are not resolved.
	DomainStrategy string `json:"domain_strategy,omitempty"`
	NodeCredentials
	NodeTransport
	NodeProtocol
	NodeTLS
	NodeSource
}

// NodeCredentials contains authentication and host-key material shared by
// proxy protocols. It is embedded in Node so the canonical model stays easy
// to consume while the ownership of fields remains explicit.
type NodeCredentials struct {
	UUID              string   `json:"uuid,omitempty"`
	Username          string   `json:"username,omitempty"`
	Password          string   `json:"password,omitempty"`
	PrivateKey        string   `json:"private_key,omitempty"`
	HostKey           string   `json:"host_key,omitempty"`
	HostKeyAlgorithms []string `json:"host_key_algorithms,omitempty"`
}

type NodeTransport struct {
	Network        string `json:"network,omitempty"`
	Transport      string `json:"transport,omitempty"`
	TransportPath  string `json:"transport_path,omitempty"`
	TransportHost  string `json:"transport_host,omitempty"`
	ServiceName    string `json:"service_name,omitempty"`
	PacketEncoding string `json:"packet_encoding,omitempty"`
	Flow           string `json:"flow,omitempty"`
}

type NodeProtocol struct {
	Security              string   `json:"security,omitempty"`
	AlterID               int      `json:"alter_id,omitempty"`
	Version               int      `json:"version,omitempty"`
	Method                string   `json:"method,omitempty"`
	Plugin                string   `json:"plugin,omitempty"`
	PluginOptions         string   `json:"plugin_options,omitempty"`
	CongestionControl     string   `json:"congestion_control,omitempty"`
	UDPRelayMode          string   `json:"udp_relay_mode,omitempty"`
	UDPOverStream         bool     `json:"udp_over_stream,omitempty"`
	ZeroRTTHandshake      bool     `json:"zero_rtt_handshake,omitempty"`
	Heartbeat             string   `json:"heartbeat,omitempty"`
	QUIC                  bool     `json:"quic,omitempty"`
	QUICCongestionControl string   `json:"quic_congestion_control,omitempty"`
	InsecureConcurrency   int      `json:"insecure_concurrency,omitempty"`
	ServerPorts           []string `json:"server_ports,omitempty"`
	HopInterval           string   `json:"hop_interval,omitempty"`
	ObfsType              string   `json:"obfs_type,omitempty"`
	ObfsPassword          string   `json:"obfs_password,omitempty"`
	UpMbps                int      `json:"up_mbps,omitempty"`
	DownMbps              int      `json:"down_mbps,omitempty"`
	ExecutablePath        string   `json:"executable_path,omitempty"`
	ExtraArgs             []string `json:"extra_args,omitempty"`
	DataDirectory         string   `json:"data_directory,omitempty"`
}

type NodeTLS struct {
	TLSServerName    string   `json:"tls_server_name,omitempty"`
	ALPN             []string `json:"alpn,omitempty"`
	Insecure         bool     `json:"insecure,omitempty"`
	RealityPublicKey string   `json:"reality_public_key,omitempty"`
	RealityShortID   string   `json:"reality_short_id,omitempty"`
	UTLSFingerprint  string   `json:"utls_fingerprint,omitempty"`
}

// NodeSource marks a node owned by a subscription. Since schema 10 these
// fields appear only on nodes attached from the subscription node store; a
// node written in the Saved configuration never carries them.
type NodeSource struct {
	SourceSubscription string `json:"source_subscription,omitempty"`
	SourceFingerprint  string `json:"source_fingerprint,omitempty"`
	PinnedStale        bool   `json:"pinned_stale,omitempty"`
}

type Subscription struct {
	ID             string `json:"id"`
	Enabled        bool   `json:"enabled"`
	Name           string `json:"name,omitempty"`
	URL            string `json:"url"`
	Mode           string `json:"mode,omitempty"`
	DownloadRoute  string `json:"download_route,omitempty"` // Empty means automatic. A route ID pins downloads only.
	UpdateInterval string `json:"update_interval,omitempty"`

	// Omitted flags preserve legacy nodes-only and full-policy subscriptions.
	// Mode retains policy ownership even while rule updates are paused.
	AutoApplyNodes *bool `json:"auto_apply_nodes,omitempty"`
	AutoApplyRules *bool `json:"auto_apply_rules,omitempty"`

	// DNSHosts are exact static records owned by this policy subscription.
	// Keep them with the owner so subscription deletion and ordering are atomic.
	DNSHosts map[string][]string `json:"dns_hosts,omitempty"`
}

func (s Subscription) AppliesNodes() bool {
	return s.AutoApplyNodes == nil || *s.AutoApplyNodes
}

func (s Subscription) AppliesRules() bool {
	return s.Mode == "policy" && (s.AutoApplyRules == nil || *s.AutoApplyRules)
}

func (s Subscription) SyncEnabled() bool {
	return s.Enabled && (s.AppliesNodes() || s.AppliesRules())
}

// HasSingleRuleSource allows local-only rules and reserves the selection even
// when its subscription is disabled, so re-enabling it cannot create a conflict.
func (v Intent) HasSingleRuleSource() bool {
	found := false
	for _, s := range v.Subscriptions {
		if s.AppliesRules() {
			if found {
				return false
			}
			found = true
		}
	}
	return true
}

type RuleSet struct {
	ID                 string `json:"id"`
	Enabled            bool   `json:"enabled"`
	Name               string `json:"name,omitempty"`
	Format             string `json:"format"`
	URL                string `json:"url"`
	Detour             string `json:"detour,omitempty"`
	UpdateInterval     string `json:"update_interval,omitempty"`
	SourceSubscription string `json:"source_subscription,omitempty"`
}

type Route struct {
	ID      string `json:"id"`
	Enabled bool   `json:"enabled"`
	Name    string `json:"name,omitempty"`
	Kind    string `json:"kind"`
	Tunnel  string `json:"tunnel,omitempty"`
	// Members lists direct, WireGuard or proxy route IDs in selector order. The
	// first member is the default until the user chooses another at runtime.
	Members            []string `json:"members,omitempty"`
	Node               string   `json:"node,omitempty"`
	Nodes              []string `json:"nodes,omitempty"`
	UDPNode            string   `json:"udp_node,omitempty"`
	UDPNodes           []string `json:"udp_nodes,omitempty"`
	Selection          string   `json:"selection,omitempty"`
	Detour             string   `json:"detour,omitempty"`
	SourceSubscription string   `json:"source_subscription,omitempty"`
}

// PrimaryNodes returns the ordered list of primary nodes configured for a
// single/failover route, normalizing the legacy Node field and Nodes list.
func (r Route) PrimaryNodes() []string {
	if len(r.Nodes) > 0 {
		return r.Nodes
	}
	if r.Node != "" {
		return []string{r.Node}
	}
	return nil
}

// UDPNodePool returns the ordered list of UDP nodes configured for a
// single/failover route, normalizing the legacy UDPNode field and UDPNodes list.
func (r Route) UDPNodePool() []string {
	if len(r.UDPNodes) > 0 {
		return r.UDPNodes
	}
	if r.UDPNode != "" {
		return []string{r.UDPNode}
	}
	return nil
}

type DNSProfile struct {
	ID         string `json:"id"`
	Enabled    bool   `json:"enabled"`
	Name       string `json:"name,omitempty"`
	Protocol   string `json:"protocol"`
	Server     string `json:"server"`
	ServerPort int    `json:"server_port"`
	// QueryRoute overrides the default of following the business route.
	QueryRoute         string `json:"query_route,omitempty"`
	DomainStrategy     string `json:"domain_strategy,omitempty"`
	TLSServerName      string `json:"tls_server_name,omitempty"`
	Path               string `json:"path,omitempty"`
	Insecure           bool   `json:"insecure,omitempty"`
	SourceSubscription string `json:"source_subscription,omitempty"`
}

type LocalProxy struct {
	ID         string `json:"id"`
	Enabled    bool   `json:"enabled"`
	Name       string `json:"name,omitempty"`
	Protocol   string `json:"protocol"`
	Listen     string `json:"listen"`
	ListenPort int    `json:"listen_port"`
	Username   string `json:"username,omitempty"`
	Password   string `json:"password,omitempty"`
}

type Rule struct {
	ID                 string   `json:"id"`
	Enabled            bool     `json:"enabled"`
	AllowedIPs         bool     `json:"allowed_ips,omitempty"`
	Default            bool     `json:"default"`
	Name               string   `json:"name,omitempty"`
	DNSProfile         string   `json:"dns_profile"`
	Route              string   `json:"route"`
	Inbound            []string `json:"inbound,omitempty"`
	RuleSet            []string `json:"rule_set,omitempty"`
	DomainMatch        []string `json:"domain_match,omitempty"`
	IPMatch            []string `json:"ip_match,omitempty"`
	SourceIPCIDR       []string `json:"source_ip_cidr,omitempty"`
	SourceMACAddress   []string `json:"source_mac_address,omitempty"`
	Network            []string `json:"network,omitempty"`
	Protocol           []string `json:"protocol,omitempty"`
	Port               []int    `json:"port,omitempty"`
	PortRange          []string `json:"port_range,omitempty"`
	SourceSubscription string   `json:"source_subscription,omitempty"`
}

type Issue struct {
	Code       string `json:"code"`
	ObjectType string `json:"object_type,omitempty"`
	ObjectID   string `json:"object_id,omitempty"`
	Option     string `json:"option,omitempty"`
	Message    string `json:"message"`
}

// WarningGroup is the bounded, user-facing representation of one class of
// runtime warning. Object IDs and raw validation messages deliberately stay
// in Warnings for field-level actions and never enter this overview contract.
type WarningGroup struct {
	Code        string `json:"code"`
	ObjectType  string `json:"object_type"`
	Option      string `json:"option"`
	Count       int    `json:"count"`
	Summary     string `json:"summary"`
	Destination string `json:"destination,omitempty"`
}

type Validation struct {
	OK            bool           `json:"ok"`
	Errors        []Issue        `json:"errors"`
	Warnings      []Issue        `json:"warnings"`
	WarningGroups []WarningGroup `json:"warning_groups"`
}
