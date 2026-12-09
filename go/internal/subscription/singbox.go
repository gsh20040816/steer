// SPDX-License-Identifier: GPL-3.0-or-later

package subscription

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"strconv"
	"strings"
	"unicode/utf16"

	model "github.com/gsh20040816/steer/go/internal/intent"
)

type singBoxDocument struct {
	Outbounds []json.RawMessage `json:"outbounds"`
}

type singBoxOutbound struct {
	Type                  string          `json:"type"`
	Tag                   string          `json:"tag"`
	Server                string          `json:"server"`
	ServerPort            int             `json:"server_port"`
	ServerPorts           []string        `json:"server_ports"`
	UUID                  string          `json:"uuid"`
	Username              string          `json:"username"`
	User                  string          `json:"user"`
	Password              string          `json:"password"`
	AuthStr               string          `json:"auth_str"`
	PrivateKey            string          `json:"private_key"`
	HostKey               []string        `json:"host_key"`
	HostKeyAlgorithms     []string        `json:"host_key_algorithms"`
	Method                string          `json:"method"`
	Plugin                string          `json:"plugin"`
	PluginOpts            json.RawMessage `json:"plugin_opts"`
	Security              string          `json:"security"`
	AlterID               int             `json:"alter_id"`
	Network               string          `json:"network"`
	Flow                  string          `json:"flow"`
	PacketEncoding        string          `json:"packet_encoding"`
	Version               int             `json:"version"`
	CongestionControl     string          `json:"congestion_control"`
	UDPRelayMode          string          `json:"udp_relay_mode"`
	UDPOverStream         bool            `json:"udp_over_stream"`
	ZeroRTTHandshake      bool            `json:"zero_rtt_handshake"`
	Heartbeat             string          `json:"heartbeat"`
	HopInterval           string          `json:"hop_interval"`
	UpMbps                int             `json:"up_mbps"`
	DownMbps              int             `json:"down_mbps"`
	Obfs                  json.RawMessage `json:"obfs"`
	QUIC                  bool            `json:"quic"`
	QUICCongestionControl string          `json:"quic_congestion_control"`
	InsecureConcurrency   int             `json:"insecure_concurrency"`
	TLS                   *singBoxTLS     `json:"tls"`
	Transport             *singBoxTrans   `json:"transport"`
}

type singBoxTLS struct {
	Enabled    *bool           `json:"enabled"`
	ServerName string          `json:"server_name"`
	Insecure   bool            `json:"insecure"`
	ALPN       []string        `json:"alpn"`
	UTLS       *singBoxUTLS    `json:"utls"`
	Reality    *singBoxReality `json:"reality"`
}

type singBoxUTLS struct {
	Enabled     *bool  `json:"enabled"`
	Fingerprint string `json:"fingerprint"`
}

type singBoxReality struct {
	Enabled   *bool  `json:"enabled"`
	PublicKey string `json:"public_key"`
	ShortID   string `json:"short_id"`
}

type singBoxTrans struct {
	Type        string            `json:"type"`
	Path        string            `json:"path"`
	Host        json.RawMessage   `json:"host"`
	Headers     map[string]string `json:"headers"`
	ServiceName string            `json:"service_name"`
}

// parseSingBoxDocument parses a sing-box JSON document containing an
// "outbounds" array (such as NekoBox nodes.json or full-config.json).
// It returns (_, false) when text is not a JSON object with an "outbounds" key.
func parseSingBoxDocument(text string) (ParseResult, bool) {
	trimmed := strings.TrimSpace(text)
	if !strings.HasPrefix(trimmed, "{") {
		return ParseResult{}, false
	}
	var rawMap map[string]json.RawMessage
	if err := json.Unmarshal([]byte(trimmed), &rawMap); err != nil {
		return ParseResult{}, false
	}
	rawOutbounds, hasOutbounds := rawMap["outbounds"]
	if !hasOutbounds {
		return ParseResult{}, false
	}

	result := ParseResult{Nodes: []model.Node{}}
	var doc singBoxDocument
	if err := json.Unmarshal(rawOutbounds, &doc.Outbounds); err != nil {
		appendParsedNode(&result, model.Node{}, fmt.Errorf("invalid sing-box outbounds array"), "singbox")
		return result, true
	}

	for _, entry := range doc.Outbounds {
		var peek struct {
			Type string `json:"type"`
		}
		if err := json.Unmarshal(entry, &peek); err != nil {
			appendParsedNode(&result, model.Node{}, fmt.Errorf("invalid sing-box outbound"), "unknown")
			continue
		}
		kind := strings.ToLower(strings.TrimSpace(peek.Type))
		// Ignore synthetic routing / built-in sing-box outbounds when importing full configs.
		switch kind {
		case "direct", "block", "dns", "selector", "urltest":
			continue
		}
		node, err := parseSingBoxOutbound(entry)
		scheme := kind
		if scheme == "" {
			scheme = "unknown"
		}
		appendParsedNode(&result, node, err, scheme+"://")
	}
	return result, true
}

func parseSingBoxOutbound(raw json.RawMessage) (model.Node, error) {
	var ob singBoxOutbound
	if err := json.Unmarshal(raw, &ob); err != nil {
		return model.Node{}, fmt.Errorf("invalid sing-box outbound JSON: %w", err)
	}
	kind := strings.ToLower(strings.TrimSpace(ob.Type))
	if kind == "" {
		return model.Node{}, fmt.Errorf("unsupported node URI scheme %q", "")
	}
	if kind == "wireguard" {
		return model.Node{}, fmt.Errorf("unsupported node URI scheme %q", "wireguard")
	}

	serverPort := ob.ServerPort
	var serverPorts []string
	if len(ob.ServerPorts) > 0 {
		serverPorts = make([]string, 0, len(ob.ServerPorts))
		for _, p := range ob.ServerPorts {
			clean := strings.ReplaceAll(strings.TrimSpace(p), "-", ":")
			if clean != "" {
				serverPorts = append(serverPorts, clean)
			}
		}
		if serverPort == 0 && len(serverPorts) > 0 {
			serverPort = firstPortFromRange(serverPorts[0], 443)
		}
	}

	name := strings.TrimSpace(ob.Tag)
	if name == "" && ob.Server != "" {
		name = kind + " " + ob.Server
	}

	node := model.Node{
		Enabled:    true,
		Name:       name,
		Type:       kind,
		Server:     strings.TrimSpace(ob.Server),
		ServerPort: serverPort,
	}
	node.ServerPorts = serverPorts

	if ob.TLS != nil && (ob.TLS.Enabled == nil || *ob.TLS.Enabled) {
		node.TLSServerName = strings.TrimSpace(ob.TLS.ServerName)
		node.Insecure = ob.TLS.Insecure
		if len(ob.TLS.ALPN) > 0 {
			if err := validateALPNValues(ob.TLS.ALPN); err != nil {
				return model.Node{}, err
			}
			node.ALPN = append([]string(nil), ob.TLS.ALPN...)
		}
		if ob.TLS.UTLS != nil && (ob.TLS.UTLS.Enabled == nil || *ob.TLS.UTLS.Enabled) {
			node.UTLSFingerprint = strings.TrimSpace(ob.TLS.UTLS.Fingerprint)
		}
		if ob.TLS.Reality != nil && (ob.TLS.Reality.Enabled == nil || *ob.TLS.Reality.Enabled) {
			node.RealityPublicKey = strings.TrimSpace(ob.TLS.Reality.PublicKey)
			node.RealityShortID = strings.TrimSpace(ob.TLS.Reality.ShortID)
		}
	}

	if ob.Transport != nil && ob.Transport.Type != "" {
		node.Transport = strings.ToLower(strings.TrimSpace(ob.Transport.Type))
		node.TransportPath = ob.Transport.Path
		node.ServiceName = ob.Transport.ServiceName
		node.TransportHost = extractSingBoxTransportHost(ob.Transport)
	}

	switch kind {
	case "socks":
		node.Username = ob.Username
		node.Password = ob.Password
	case "http":
		node.Username = ob.Username
		node.Password = ob.Password
		if ob.TLS != nil && (ob.TLS.Enabled == nil || *ob.TLS.Enabled) && node.TLSServerName == "" {
			node.TLSServerName = node.Server
		}
	case "shadowsocks":
		node.Method = ob.Method
		node.Password = ob.Password
		node.Plugin = ob.Plugin
		if len(ob.PluginOpts) > 0 {
			var opts string
			if err := json.Unmarshal(ob.PluginOpts, &opts); err != nil {
				return model.Node{}, fmt.Errorf("unsupported Shadowsocks plugin_opts")
			}
			node.PluginOptions = opts
		}
	case "vmess":
		node.UUID = ob.UUID
		node.Security = ob.Security
		node.AlterID = ob.AlterID
		node.Network = ob.Network
		node.PacketEncoding = ob.PacketEncoding
		if ob.TLS != nil && (ob.TLS.Enabled == nil || *ob.TLS.Enabled) && node.TLSServerName == "" {
			node.TLSServerName = node.Server
		}
	case "vless":
		node.UUID = ob.UUID
		node.Flow = ob.Flow
		node.PacketEncoding = ob.PacketEncoding
		if node.Transport == "" {
			node.Transport = "tcp"
		}
	case "trojan":
		node.Password = ob.Password
		if node.TLSServerName == "" {
			node.TLSServerName = node.Server
		}
		if node.Transport == "" {
			node.Transport = "tcp"
		}
	case "hysteria":
		node.Password = first(ob.AuthStr, ob.Password)
		node.HopInterval = ob.HopInterval
		node.UpMbps = ob.UpMbps
		node.DownMbps = ob.DownMbps
		if node.TLSServerName == "" {
			node.TLSServerName = node.Server
		}
		if len(ob.Obfs) > 0 {
			var obfsPassword string
			if err := json.Unmarshal(ob.Obfs, &obfsPassword); err == nil {
				node.ObfsPassword = obfsPassword
			}
		}
	case "hysteria2":
		node.Password = ob.Password
		node.HopInterval = ob.HopInterval
		node.UpMbps = ob.UpMbps
		node.DownMbps = ob.DownMbps
		if node.TLSServerName == "" {
			node.TLSServerName = node.Server
		}
		if len(ob.Obfs) > 0 && string(ob.Obfs) != "null" {
			var obfsObj struct {
				Type     string `json:"type"`
				Password string `json:"password"`
			}
			if err := json.Unmarshal(ob.Obfs, &obfsObj); err != nil {
				return model.Node{}, fmt.Errorf("invalid Hysteria2 obfs object")
			}
			node.ObfsType = obfsObj.Type
			node.ObfsPassword = obfsObj.Password
		}
	case "shadowtls":
		node.Version = ob.Version
		if node.Version == 0 {
			node.Version = 1
		}
		node.Password = ob.Password
		if node.TLSServerName == "" {
			node.TLSServerName = node.Server
		}
	case "tuic":
		node.UUID = ob.UUID
		node.Password = ob.Password
		node.CongestionControl = ob.CongestionControl
		node.UDPRelayMode = ob.UDPRelayMode
		node.UDPOverStream = ob.UDPOverStream
		node.ZeroRTTHandshake = ob.ZeroRTTHandshake
		node.Heartbeat = ob.Heartbeat
		if node.TLSServerName == "" {
			node.TLSServerName = node.Server
		}
	case "anytls":
		node.Password = ob.Password
		if node.TLSServerName == "" {
			node.TLSServerName = node.Server
		}
	case "naive":
		node.Username = ob.Username
		node.Password = ob.Password
		node.QUIC = ob.QUIC
		node.QUICCongestionControl = ob.QUICCongestionControl
		node.InsecureConcurrency = ob.InsecureConcurrency
		if node.TLSServerName == "" {
			node.TLSServerName = node.Server
		}
	case "ssh":
		node.Username = first(ob.User, ob.Username)
		node.Password = ob.Password
		node.PrivateKey = ob.PrivateKey
		node.HostKeyAlgorithms = ob.HostKeyAlgorithms
		if len(ob.HostKey) > 0 {
			node.HostKey = ob.HostKey[0]
		}
	default:
		return model.Node{}, fmt.Errorf("unsupported node URI scheme %q", kind)
	}

	return node, nil
}

func extractSingBoxTransportHost(trans *singBoxTrans) string {
	if trans == nil {
		return ""
	}
	if len(trans.Host) > 0 {
		var single string
		if json.Unmarshal(trans.Host, &single) == nil && single != "" {
			return single
		}
		var list []string
		if json.Unmarshal(trans.Host, &list) == nil && len(list) > 0 {
			return list[0]
		}
	}
	for k, v := range trans.Headers {
		if strings.EqualFold(k, "Host") && v != "" {
			return v
		}
	}
	return ""
}

func firstPortFromRange(portRange string, fallback int) int {
	head := portRange
	if sep := strings.IndexAny(head, ":-"); sep > 0 {
		head = head[:sep]
	}
	if parsed, err := strconv.Atoi(strings.TrimSpace(head)); err == nil && parsed >= 1 && parsed <= 65535 {
		return parsed
	}
	return fallback
}

// parseNekoBoxConfigURI decodes NekoBox 1.4.2 "sn://config:<base64>" Kryo
// ConfigBean links (emitted by submelo when Naive coexists with other nodes).
func parseNekoBoxConfigURI(raw string) (model.Node, error) {
	const prefix = "sn://config:"
	if !strings.HasPrefix(strings.ToLower(raw), prefix) {
		return model.Node{}, fmt.Errorf("unsupported node URI scheme %q", "sn")
	}
	decoded, err := decodeBase64(raw[len(prefix):])
	if err != nil {
		return model.Node{}, err
	}
	reader := bytes.NewReader([]byte(decoded))
	var version, port, configType, extraVer uint32
	if err := binary.Read(reader, binary.LittleEndian, &version); err != nil || version != 0 {
		return model.Node{}, fmt.Errorf("invalid NekoBox ConfigBean header")
	}
	if _, err := readKryoString(reader); err != nil {
		return model.Node{}, err
	}
	if err := binary.Read(reader, binary.LittleEndian, &port); err != nil {
		return model.Node{}, err
	}
	if err := binary.Read(reader, binary.LittleEndian, &configType); err != nil || configType != 1 {
		return model.Node{}, fmt.Errorf("unsupported NekoBox ConfigBean type")
	}
	configJSON, err := readKryoString(reader)
	if err != nil {
		return model.Node{}, err
	}
	var name string
	if binary.Read(reader, binary.LittleEndian, &extraVer) == nil && extraVer == 1 {
		name, _ = readKryoString(reader)
	}
	node, err := parseSingBoxOutbound(json.RawMessage(configJSON))
	if err != nil {
		return model.Node{}, err
	}
	if name != "" && (node.Name == "" || node.Name == node.Type+" "+node.Server) {
		node.Name = name
	}
	return node, nil
}

func readKryoString(r *bytes.Reader) (string, error) {
	firstByte, err := r.ReadByte()
	if err != nil {
		return "", err
	}
	if (firstByte & 0x80) == 0 {
		// ASCII string of 2..32 characters where the last byte sets bit 7.
		buf := []byte{firstByte}
		for {
			b, readErr := r.ReadByte()
			if readErr != nil {
				return "", readErr
			}
			if (b & 0x80) != 0 {
				buf = append(buf, b&0x7f)
				return string(buf), nil
			}
			buf = append(buf, b)
			if len(buf) > 64 {
				return "", fmt.Errorf("invalid Kryo ASCII string")
			}
		}
	}

	charCount := int(firstByte & 0x3f)
	if (firstByte & 0x40) != 0 {
		shift := 6
		for {
			b, readErr := r.ReadByte()
			if readErr != nil {
				return "", readErr
			}
			charCount |= int(b&0x7f) << shift
			if (b & 0x80) == 0 {
				break
			}
			shift += 7
			if shift > 27 {
				return "", fmt.Errorf("invalid Kryo string length")
			}
		}
	}
	if charCount == 0 {
		return "", fmt.Errorf("null Kryo string")
	}
	if charCount == 1 {
		return "", nil
	}
	units := make([]uint16, 0, charCount-1)
	for i := 0; i < charCount-1; i++ {
		b0, readErr := r.ReadByte()
		if readErr != nil {
			return "", readErr
		}
		switch {
		case b0 <= 0x7f:
			units = append(units, uint16(b0))
		case (b0 >> 5) == 0x6:
			b1, err1 := r.ReadByte()
			if err1 != nil {
				return "", err1
			}
			units = append(units, (uint16(b0&0x1f)<<6)|uint16(b1&0x3f))
		case (b0 >> 4) == 0xe:
			b1, err1 := r.ReadByte()
			b2, err2 := r.ReadByte()
			if err1 != nil || err2 != nil {
				return "", fmt.Errorf("truncated Kryo UTF-8 unit")
			}
			units = append(units, (uint16(b0&0x0f)<<12)|(uint16(b1&0x3f)<<6)|uint16(b2&0x3f))
		default:
			return "", fmt.Errorf("invalid Kryo UTF-8 unit")
		}
	}
	return string(utf16.Decode(units)), nil
}
