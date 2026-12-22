// SPDX-License-Identifier: GPL-3.0-or-later

package subscription

import (
	"errors"
	"regexp"
	"strconv"
	"strings"

	model "github.com/gsh20040816/steer/go/internal/intent"
	"gopkg.in/yaml.v3"
)

// Decode entries separately: a bad proxy must not invalidate its siblings.
// Never follow provider URLs or interpret DNS, rules, groups or scripts.
var mihomoKey = regexp.MustCompile(`(?m)(?:^|[,{])[ \t]*["']?(?:proxies|proxy-providers|proxy-groups)["']?[ \t]*:`)

func parseMihomoDocument(text string) (ParseResult, bool) {
	if !mihomoKey.MatchString(text) {
		return ParseResult{}, false
	}
	result := ParseResult{Nodes: []model.Node{}}
	var doc struct {
		Proxies []yaml.Node `yaml:"proxies"`
	}
	if err := yaml.Unmarshal([]byte(text), &doc); err != nil || len(doc.Proxies) == 0 {
		// Do not pass YAML diagnostics or arbitrary document lines to the UI.
		appendParsedNode(&result, model.Node{}, errors.New("invalid proxies"), "mihomo://")
		return result, true
	}
	for _, entry := range doc.Proxies {
		var proxy mihomoProxy
		if err := entry.Decode(&proxy); err != nil {
			appendParsedNode(&result, model.Node{}, errors.New("invalid proxy"), "mihomo://")
			continue
		}
		node, err := proxy.node()
		appendParsedNode(&result, node, err, "mihomo://")
	}
	return result, true
}

type mihomoProxy struct {
	Name, Type, Server, Port          string
	UUID, Username, Password, Cipher  string
	AlterID                           int `yaml:"alterId"`
	Flow, Network, Plugin, Encryption string
	PacketEncoding                    string `yaml:"packet-encoding"`
	Dialer                            string `yaml:"dialer-proxy"`
	TLS                               bool
	SNI, ServerName, Fingerprint      string
	ALPN                              []string
	Insecure                          bool   `yaml:"skip-cert-verify"`
	ClientFingerprint                 string `yaml:"client-fingerprint"`
	Reality                           *struct {
		PublicKey string `yaml:"public-key"`
		ShortID   string `yaml:"short-id"`
	} `yaml:"reality-opts"`
	WS struct {
		Path      string
		Headers   map[string]string
		EarlyData int `yaml:"max-early-data"`
	} `yaml:"ws-opts"`
	GRPC struct {
		Service string `yaml:"grpc-service-name"`
	} `yaml:"grpc-opts"`
	Obfs, Ports, Token string
	ObfsPassword       string `yaml:"obfs-password"`
	Congestion         string `yaml:"congestion-controller"`
	Relay              string `yaml:"udp-relay-mode"`
	DisableSNI         bool   `yaml:"disable-sni"`
}

func (p mihomoProxy) node() (model.Node, error) {
	unsupported := errors.New("unsupported Mihomo option")
	port, err := strconv.Atoi(p.Port)
	if err != nil {
		return model.Node{}, errors.New("invalid port")
	}
	// Do not silently discard chaining, certificate pins or extra encryption.
	if p.Dialer != "" || p.Fingerprint != "" || p.DisableSNI || p.Plugin != "" ||
		(p.Encryption != "" && p.Encryption != "none") || p.Ports != "" || p.Token != "" {
		return model.Node{}, unsupported
	}
	n := model.Node{Enabled: true, Name: strings.TrimSpace(p.Name), Type: strings.ToLower(p.Type),
		Server: strings.TrimSpace(p.Server), ServerPort: port}
	if n.Name == "" {
		n.Name = n.Type + " " + n.Server
	}
	tls := p.TLS
	switch n.Type {
	case "ss", "shadowsocks":
		n.Type, n.Method, n.Password = "shadowsocks", p.Cipher, p.Password
		if tls {
			return model.Node{}, unsupported
		}
	case "socks5", "socks", "http", "https":
		if n.Type == "socks5" {
			n.Type = "socks"
		}
		if n.Type == "https" {
			n.Type, tls = "http", true
		}
		n.Username, n.Password = p.Username, p.Password
	case "vmess":
		n.UUID, n.Security, n.AlterID = p.UUID, first(p.Cipher, "auto"), p.AlterID
	case "vless":
		n.UUID, n.Flow, n.PacketEncoding = p.UUID, p.Flow, p.PacketEncoding
	case "trojan", "anytls":
		n.Password, tls = p.Password, true
	case "hysteria2", "hy2":
		n.Type, n.Password, tls = "hysteria2", p.Password, true
		n.ObfsType, n.ObfsPassword = p.Obfs, p.ObfsPassword
	case "tuic":
		n.UUID, n.Password, tls = p.UUID, p.Password, true
		n.CongestionControl, n.UDPRelayMode = p.Congestion, p.Relay
	default:
		return model.Node{}, errors.New("unsupported node URI scheme")
	}
	if tls {
		n.TLSServerName, n.Insecure = first(p.SNI, p.ServerName, n.Server), p.Insecure
		n.ALPN, n.UTLSFingerprint = p.ALPN, p.ClientFingerprint
		if err := validateALPNValues(n.ALPN); err != nil {
			return model.Node{}, errors.New("invalid ALPN")
		}
	}
	if p.Reality != nil {
		if !tls || n.Type != "vless" || p.Reality.PublicKey == "" || (p.SNI == "" && p.ServerName == "") {
			return model.Node{}, unsupported
		}
		n.RealityPublicKey, n.RealityShortID = p.Reality.PublicKey, p.Reality.ShortID
		n.UTLSFingerprint = first(p.ClientFingerprint, "chrome")
	}
	if p.Network != "" && p.Network != "tcp" {
		if n.Type != "vless" && n.Type != "vmess" && n.Type != "trojan" {
			return model.Node{}, unsupported
		}
		n.Transport = p.Network
		switch p.Network {
		case "ws":
			if p.WS.EarlyData != 0 {
				return model.Node{}, unsupported
			}
			n.TransportPath = first(p.WS.Path, "/")
			for key, value := range p.WS.Headers {
				if !strings.EqualFold(key, "host") {
					return model.Node{}, unsupported
				}
				n.TransportHost = value
			}
		case "grpc":
			n.ServiceName = p.GRPC.Service
		default:
			return model.Node{}, unsupported
		}
	}
	return n, nil
}
