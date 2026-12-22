// SPDX-License-Identifier: GPL-3.0-or-later

package necore

import (
	"archive/tar"
	"bufio"
	"bytes"
	"compress/gzip"
	"crypto/sha256"
	"encoding/binary"
	"fmt"
	"io"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/gsh20040816/steer/go/internal/compiler"
	"github.com/gsh20040816/steer/go/internal/geodata"
	macosplatform "github.com/gsh20040816/steer/go/internal/platform/macos"
	"github.com/klauspost/compress/zstd"
	"go4.org/netipx"
)

const (
	registryName = "ip-registration.gz"
	updateMarker = ".steer-updated"
)

type databaseInfo struct {
	Version   string `json:"version"`
	UpdatedAt int64  `json:"updated_at"`
	GeoSite   int    `json:"geosite"`
	GeoIP     int    `json:"geoip"`
}

func geoInfo(m geodata.Manifest) databaseInfo {
	info := databaseInfo{Version: m.Upstream.Version}
	for _, rule := range m.Rules {
		switch rule.Kind {
		case "geosite":
			info.GeoSite++
		case "geoip":
			info.GeoIP++
		}
	}
	return info
}

func databaseStatus(paths EnvironmentPaths, kind string) OperationResponse {
	switch kind {
	case "geo":
		m, err := geodata.ReadManifest(paths.GeoDataDirectory)
		if err != nil {
			return errResp("本机缺少有效的 GeoSite / GeoIP 数据，请更新。")
		}
		info := geoInfo(m)
		if f, err := os.Stat(filepath.Join(paths.GeoDataDirectory, updateMarker)); err == nil {
			info.UpdatedAt = f.ModTime().Unix()
		}
		return okPayload(info)
	case "nro":
		data, updated := currentRegistry(paths.StateDirectory)
		if data == nil {
			return errResp("本机缺少 NRO 数据，请更新。")
		}
		return okPayload(databaseInfo{Version: string(data[:8]), UpdatedAt: updated})
	}
	return errResp("未知数据源")
}

var databaseInstallLock sync.Mutex

// Only called by the local app bridge. No configuration save or tunnel restart.
func installDatabase(paths EnvironmentPaths, kind, download string) OperationResponse {
	if !filepath.IsAbs(download) || !filepath.IsAbs(paths.StateDirectory) ||
		(kind == "geo" && filepath.Clean(paths.GeoDataDirectory) != filepath.Join(filepath.Dir(paths.StateDirectory), "geodata-seed")) {
		return errResp("无效的数据目录")
	}
	f, err := os.Open(download)
	if err != nil {
		return errResp("无法打开下载文件")
	}
	defer f.Close()
	stat, err := f.Stat()
	if err != nil || !stat.Mode().IsRegular() || stat.Size() <= 0 || stat.Size() > 100<<20 {
		return errResp("下载文件大小异常")
	}
	databaseInstallLock.Lock()
	defer databaseInstallLock.Unlock()
	switch kind {
	case "geo":
		err = installGeo(paths, f)
	case "nro":
		var data []byte
		data, err = buildRegistry(f)
		if err == nil {
			current, _ := currentRegistry(paths.StateDirectory)
			if current != nil && bytes.Compare(current[:8], data[:8]) > 0 {
				return errResp("下载的 NRO 数据早于本机版本，已保留本机数据。")
			}
			var compressed bytes.Buffer
			w := gzip.NewWriter(&compressed)
			if _, err = w.Write(data); err == nil {
				err = w.Close()
			}
			if err == nil {
				err = atomicWriteFile(filepath.Join(paths.StateDirectory, registryName), compressed.Bytes(), 0600)
			}
		}
	default:
		return errResp("未知数据源")
	}
	if err != nil {
		return errResp("更新失败，已保留原数据。" + err.Error())
	}
	return databaseStatus(paths, kind)
}

func installGeo(paths EnvironmentPaths, source io.Reader) error {
	dir := paths.GeoDataDirectory
	parent := filepath.Dir(dir)
	if err := os.MkdirAll(parent, 0700); err != nil {
		return err
	}
	stage, err := os.MkdirTemp(parent, ".geodata-update-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(stage)
	if err := os.Mkdir(filepath.Join(stage, "rules"), 0700); err != nil {
		return err
	}
	decoder, err := zstd.NewReader(source, zstd.WithDecoderMaxMemory(64<<20), zstd.WithDecoderConcurrency(1))
	if err != nil {
		return err
	}
	defer decoder.Close()
	limited := &io.LimitedReader{R: decoder, N: 96 << 20}
	tr := tar.NewReader(limited)
	sums := map[string][32]byte{}
	for n := 0; ; n++ {
		h, err := tr.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			return err
		}
		name := strings.TrimPrefix(h.Name, "./")
		if n > 8000 || h.Size < 0 || h.Size > 16<<20 {
			return fmt.Errorf("Geo 数据包过大")
		}
		if h.Typeflag == tar.TypeDir && (name == "" || name == "rules/") {
			continue
		}
		rule := filepath.Dir(name) == "rules" && filepath.Clean(name) == name && (strings.HasPrefix(name, "rules/steer-geoip-") || strings.HasPrefix(name, "rules/steer-geosite-")) && strings.HasSuffix(name, ".srs")
		if h.Typeflag != tar.TypeReg || (!rule && name != "manifest.json" && name != "rules/steer-geoip-cn.nft") {
			return fmt.Errorf("Geo 数据包包含意外文件")
		}
		if name == "rules/steer-geoip-cn.nft" {
			continue
		}
		data, err := io.ReadAll(tr)
		if err != nil {
			return err
		}
		if rule {
			if len(data) < 4 || string(data[:3]) != "SRS" {
				return fmt.Errorf("无效的 SRS 规则")
			}
			sums[name] = sha256.Sum256(data)
		}
		f, err := os.OpenFile(filepath.Join(stage, name), os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
		if err != nil {
			return err
		}
		_, err = f.Write(data)
		closeErr := f.Close()
		if err != nil {
			return err
		}
		if closeErr != nil {
			return closeErr
		}
	}
	if _, err = io.Copy(io.Discard, limited); err != nil {
		return err
	}
	if limited.N == 0 {
		return fmt.Errorf("Geo 数据包过大")
	}
	manifest, err := geodata.ReadManifest(stage)
	if err != nil {
		return fmt.Errorf("Geo 规则清单无效")
	}
	info := geoInfo(manifest)
	if _, err = time.Parse("200601021504", info.Version); err != nil || manifest.Upstream.Repository != geodata.UpstreamRepository ||
		info.GeoSite == 0 || info.GeoIP == 0 || info.GeoSite+info.GeoIP != len(manifest.Rules) || len(sums) != len(manifest.Rules) {
		return fmt.Errorf("Geo 规则清单不完整")
	}
	for _, r := range manifest.Rules {
		tag := "steer-" + r.Kind + "-" + r.Category
		name := "rules/" + tag + ".srs"
		digest, ok := sums[name]
		file, err := os.Stat(filepath.Join(stage, name))
		if !ok || r.Path != name || r.Tag != tag || err != nil || file.Size() != r.Size || fmt.Sprintf("%x", digest) != r.SHA256 {
			return fmt.Errorf("规则校验失败 %s", tag)
		}
	}
	// Do not publish a release that would invalidate a saved, enabled rule.
	if paths.RunDirectory != "" {
		lock, err := acquireOperationLock(paths.RunDirectory)
		if err != nil {
			return err
		}
		defer lock.Close()
	}
	if _, err := os.Stat(paths.ConfigPath); err == nil {
		saved, _, err := macosplatform.SavedStore(paths.ConfigPath, paths.StateDirectory).Load()
		if err != nil {
			return fmt.Errorf("无法核对当前配置使用的 Geo 分类")
		}
		// Subscription-generated local Geo sets are referenced by rule-set
		// ID rather than by geoip:/geosite: expressions in the user's rules.
		projected := compiler.Compile(saved, macosplatform.NewPlan(saved).NECompilerOptions(paths.StateDirectory, stage))
		if _, err := localRuleDigests(projected.SingBox); err != nil {
			return fmt.Errorf("新版缺少已启用规则引用的本地规则文件: %w", err)
		}
		for _, issue := range macosplatform.ValidateWithGeoDataDirectory(saved, stage).Errors {
			if issue.Code == geodata.ErrorCategoryNotFound {
				return fmt.Errorf("新版缺少已启用规则引用的分类，%s", issue.Message)
			}
		}
	} else if !os.IsNotExist(err) {
		return err
	}
	if err = os.WriteFile(filepath.Join(stage, updateMarker), []byte(info.Version), 0600); err != nil {
		return err
	}
	existing, err := os.Lstat(dir)
	if os.IsNotExist(err) {
		return os.Rename(stage, dir)
	}
	if err != nil || !existing.IsDir() {
		return fmt.Errorf("Geo 数据目录不可用")
	}
	if old, err := geodata.ReadManifest(dir); err == nil && old.Upstream.Version > info.Version {
		return fmt.Errorf("下载的 Geo 数据早于本机版本")
	}
	// Atomic on APFS. On success stage now holds the previous seed.
	return exchangeGeoDirectories(stage, dir)
}

// Cache immutable, validated records. A newer embedded snapshot wins over a stale download.
var registryCache struct {
	sync.Mutex
	file  os.FileInfo
	index []byte
}

func currentRegistry(dir string) ([]byte, int64) {
	embedded := registrationIndex()
	if dir == "" {
		return embedded, 0
	}
	registryCache.Lock()
	defer registryCache.Unlock()
	path := filepath.Join(dir, registryName)
	file, err := os.Stat(path)
	if err != nil || !file.Mode().IsRegular() || file.Size() > 64<<20 {
		return embedded, 0
	}
	if f := registryCache.file; f == nil || !os.SameFile(f, file) || f.ModTime() != file.ModTime() || f.Size() != file.Size() {
		registryCache.file = file
		registryCache.index = nil
		data, err := os.ReadFile(path)
		if err == nil {
			index := decodeRegistry(data)
			if index != nil && (embedded == nil || bytes.Compare(index[:8], embedded[:8]) >= 0) {
				registryCache.index = index
			}
		}
	}
	if registryCache.index == nil {
		return embedded, 0
	}
	return registryCache.index, file.ModTime().Unix()
}

func buildRegistry(source io.Reader) ([]byte, error) {
	scanner := bufio.NewScanner(source)
	invalid := fmt.Errorf("NRO 数据格式不正确或下载不完整")
	if !scanner.Scan() {
		return nil, invalid
	}
	h := strings.Split(scanner.Text(), "|")
	if len(h) < 7 || h[0] != "2" || h[1] != "nro" {
		return nil, invalid
	}
	if _, err := time.Parse("20060102", h[2]); err != nil {
		return nil, invalid
	}
	count, err := strconv.Atoi(h[3])
	if err != nil || count <= 0 || count > 1500000 {
		return nil, invalid
	}
	rows := make([][recordWidth]byte, 0, count)
	for scanner.Scan() {
		line := scanner.Text()
		if line == "" || line[0] == '#' || strings.HasSuffix(line, "|summary") {
			continue
		}
		f := strings.SplitN(line, "|", 8)
		count--
		if count < 0 || len(f) < 7 {
			return nil, invalid
		}
		code, kind := f[1], f[2]
		if (kind != "ipv4" && kind != "ipv6") || (f[6] != "allocated" && f[6] != "assigned") ||
			len(code) != 2 || code[0] < 'A' || code[0] > 'Z' || code[1] < 'A' || code[1] > 'Z' || code == "ZZ" || code == "EU" || code == "AP" {
			continue
		}
		first, err := netip.ParseAddr(f[3])
		if err != nil || first.Zone() != "" || first.Is4() != (kind == "ipv4") {
			return nil, invalid
		}
		value, err := strconv.ParseUint(f[4], 10, 32)
		if err != nil {
			return nil, invalid
		}
		var last netip.Addr
		if kind == "ipv4" {
			b := first.As4()
			end := uint64(binary.BigEndian.Uint32(b[:])) + value - 1
			if value == 0 || end > 0xffffffff {
				return nil, invalid
			}
			binary.BigEndian.PutUint32(b[:], uint32(end))
			last = netip.AddrFrom4(b)
		} else {
			p := netip.PrefixFrom(first, int(value))
			if !p.IsValid() || p.Masked() != p {
				return nil, invalid
			}
			last = netipx.RangeOfPrefix(p).To()
		}
		var row [recordWidth]byte
		a, b := first.As16(), last.As16()
		copy(row[:16], a[:])
		copy(row[16:32], b[:])
		copy(row[32:], code)
		rows = append(rows, row)
	}
	if scanner.Err() != nil || count != 0 || len(rows) == 0 {
		return nil, invalid
	}
	slices.SortFunc(rows, func(a, b [recordWidth]byte) int { return bytes.Compare(a[:16], b[:16]) })
	result := make([]byte, 8, 8+len(rows)*recordWidth)
	copy(result, h[2])
	for i, r := range rows {
		if i > 0 && bytes.Compare(rows[i-1][16:32], r[:16]) >= 0 {
			return nil, fmt.Errorf("NRO 地址段重叠")
		}
		if i > 0 && bytes.Equal(rows[i-1][32:], r[32:]) {
			// Collapse adjacent allocations for the same country, as in the bundled snapshot.
			last := netip.AddrFrom16([16]byte(rows[i-1][16:32]))
			if last.Next() == netip.AddrFrom16([16]byte(r[:16])) {
				copy(result[len(result)-18:], r[16:32])
				continue
			}
		}
		result = append(result, r[:]...)
	}
	return result, nil
}
