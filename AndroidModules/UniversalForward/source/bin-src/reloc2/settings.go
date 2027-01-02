package main

import (
	"bytes"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"io"
	"log"
	"math"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
)

// targetState mirrors the persisted wloc_settings object. Nil pointers mean
// "no target saved" (passthrough mode, matching wloc.js).
// utcPlus8 is used for the updatedAt timestamp so it matches the +08:00
// suffix produced by wloc-settings.js regardless of the host timezone.
var utcPlus8 = time.FixedZone("UTC+8", 8*60*60)

type favorite struct {
	Name         string  `json:"name"`
	Longitude    float64 `json:"longitude"`
	Latitude     float64 `json:"latitude"`
	Accuracy     int     `json:"accuracy"`
	RandomRadius float64 `json:"randomRadius"`
}

type targetState struct {
	Longitude    *float64   `json:"longitude"`
	Latitude     *float64   `json:"latitude"`
	Accuracy     int        `json:"accuracy"`
	RandomRadius float64    `json:"randomRadius"`
	UpdatedAt    string     `json:"updatedAt,omitempty"`
	Favorites    []favorite `json:"favorites,omitempty"`
}

type stateStore struct {
	mu    sync.RWMutex
	path  string
	state targetState
	logf  func(format string, args ...any)
}

func newStateStore(path string, logf func(string, ...any)) *stateStore {
	s := &stateStore{path: path, logf: logf}
	if s.logf == nil {
		s.logf = log.Printf
	}
	s.load()
	return s
}

func (s *stateStore) load() {
	if s.path == "" {
		return
	}
	data, err := os.ReadFile(s.path)
	if err != nil {
		if !errors.Is(err, os.ErrNotExist) {
			s.logf("[RELOC] 读取状态文件 %s 失败: %v", s.path, err)
		}
		return
	}
	var st targetState
	if err := json.Unmarshal(data, &st); err != nil {
		s.logf("[RELOC] 解析状态文件 %s 失败: %v", s.path, err)
		return
	}
	// 收藏地点独立保留：坐标无效/透传时也不能丢收藏
	favs := st.Favorites[:0]
	seen := map[string]bool{}
	for _, f := range st.Favorites {
		if len(favs) >= 50 {
			break
		}
		f.Name = strings.Map(func(r rune) rune { if r < 0x20 || r == 0x7f { return -1 }; return r }, strings.TrimSpace(f.Name))
		if f.Name == "" || math.IsNaN(f.Latitude) || math.IsNaN(f.Longitude) ||
			f.Latitude < -90 || f.Latitude > 90 || f.Longitude < -180 || f.Longitude > 180 {
			continue
		}
		if f.Accuracy <= 0 {
			f.Accuracy = 25
		}
		if f.RandomRadius < 0 || math.IsNaN(f.RandomRadius) {
			f.RandomRadius = 0
		}
		if f.Accuracy > 1000 {
			f.Accuracy = 1000
		}
		if f.RandomRadius > 5000 {
			f.RandomRadius = 5000
		}
		if seen[f.Name] {
			continue
		}
		seen[f.Name] = true
		favs = append(favs, f)
	}
	st.Favorites = favs
	if st.Latitude == nil || st.Longitude == nil ||
		math.IsNaN(*st.Latitude) || math.IsNaN(*st.Longitude) ||
		*st.Latitude < -90 || *st.Latitude > 90 || *st.Longitude < -180 || *st.Longitude > 180 {
		st.Latitude, st.Longitude = nil, nil
		s.state = st
		return
	}
	if st.Accuracy <= 0 {
		st.Accuracy = 25
	}
	if st.RandomRadius < 0 || math.IsNaN(st.RandomRadius) || math.IsInf(st.RandomRadius, 0) {
		st.RandomRadius = 0
	}
	s.state = st
	s.logf("[RELOC] 已加载坐标 acc=%d radius=%.1f", st.Accuracy, st.RandomRadius)
}

// Target returns the stored target, or ok=false in passthrough mode.
func (s *stateStore) Target() (target, bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if s.state.Latitude == nil || s.state.Longitude == nil {
		return target{}, false
	}
	return target{
		Latitude:     *s.state.Latitude,
		Longitude:    *s.state.Longitude,
		Accuracy:     s.state.Accuracy,
		RandomRadius: s.state.RandomRadius,
	}, true
}

func (s *stateStore) Snapshot() targetState {
	s.mu.RLock()
	defer s.mu.RUnlock()
	st := s.state
	if st.Favorites != nil {
		st.Favorites = append([]favorite(nil), st.Favorites...)
	}
	if st.Longitude != nil {
		v := *st.Longitude
		st.Longitude = &v
	}
	if st.Latitude != nil {
		v := *st.Latitude
		st.Latitude = &v
	}
	return st
}

func (s *stateStore) Save(lon, lat float64, acc int, radius *float64) error {
	if math.IsNaN(lon) || math.IsNaN(lat) || math.IsInf(lon, 0) || math.IsInf(lat, 0) {
		return errors.New("坐标无效")
	}
	if lat < -90 || lat > 90 || lon < -180 || lon > 180 {
		return errors.New("坐标超出范围")
	}
	if acc <= 0 {
		acc = 25
	}
	if acc > 1000 {
		acc = 1000
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	old := s.state
	lonCopy, latCopy := lon, lat
	s.state.Longitude = &lonCopy
	s.state.Latitude = &latCopy
	s.state.Accuracy = acc
	if radius != nil {
		r := *radius
		if math.IsNaN(r) || math.IsInf(r, 0) || r < 0 {
			r = 0
		}
		if r > 5000 {
			r = 5000
		}
		s.state.RandomRadius = r
	}
	if math.IsNaN(s.state.RandomRadius) || s.state.RandomRadius < 0 {
		s.state.RandomRadius = 0
	}
	// wloc-settings.js writes new Date(Date.now() + 8h).toISOString()
	// with "Z" replaced by "+08:00"; keep the exact same format.
	s.state.UpdatedAt = time.Now().In(utcPlus8).Format("2006-01-02T15:04:05.000-07:00")
	if err := s.persistLocked(); err != nil {
		s.state = old
		return err
	}
	return nil
}

func (s *stateStore) Clear() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	old := s.state
	s.state = targetState{Favorites: old.Favorites}
	if err := s.persistLocked(); err != nil {
		s.state = old
		return err
	}
	return nil
}

func (s *stateStore) Favorites() []favorite {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]favorite, len(s.state.Favorites))
	copy(out, s.state.Favorites)
	return out
}

func (s *stateStore) FavSave(f favorite) error {
	f.Name = strings.Map(func(r rune) rune { if r < 0x20 || r == 0x7f { return -1 }; return r }, strings.TrimSpace(f.Name))
	if f.Name == "" || len([]rune(f.Name)) > 40 {
		return errors.New("收藏名为空或太长")
	}
	if math.IsNaN(f.Longitude) || math.IsNaN(f.Latitude) || f.Latitude < -90 || f.Latitude > 90 || f.Longitude < -180 || f.Longitude > 180 {
		return errors.New("坐标超出范围")
	}
	if f.Accuracy <= 0 {
		f.Accuracy = 25
	}
	if f.RandomRadius < 0 || math.IsNaN(f.RandomRadius) {
		f.RandomRadius = 0
	}
	if f.Accuracy > 1000 {
		f.Accuracy = 1000
	}
	if f.RandomRadius > 5000 {
		f.RandomRadius = 5000
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	// 持久化失败回滚（与 Save/Clear 同口径）：不能内存已改、磁盘没改，
	// 否则重启后收藏悄悄变回旧值、且本次已向调用方报失败。
	old := append([]favorite(nil), s.state.Favorites...)
	for i := range s.state.Favorites {
		if s.state.Favorites[i].Name == f.Name {
			s.state.Favorites[i] = f
			if err := s.persistLocked(); err != nil {
				s.state.Favorites = old
				return err
			}
			return nil
		}
	}
	if len(s.state.Favorites) >= 50 {
		return errors.New("收藏已满（50）")
	}
	s.state.Favorites = append(s.state.Favorites, f)
	if err := s.persistLocked(); err != nil {
		s.state.Favorites = old
		return err
	}
	return nil
}

func (s *stateStore) FavDelete(name string) error {
	name = strings.TrimSpace(name)
	s.mu.Lock()
	defer s.mu.Unlock()
	old := append([]favorite(nil), s.state.Favorites...)
	for i := range s.state.Favorites {
		if s.state.Favorites[i].Name == name {
			s.state.Favorites = append(s.state.Favorites[:i], s.state.Favorites[i+1:]...)
			if err := s.persistLocked(); err != nil {
				s.state.Favorites = old
				return err
			}
			return nil
		}
	}
	return errors.New("没有这个收藏")
}

func (s *stateStore) FavUse(name string) (favorite, error) {
	name = strings.TrimSpace(name)
	s.mu.RLock()
	var found *favorite
	for i := range s.state.Favorites {
		if s.state.Favorites[i].Name == name {
			f := s.state.Favorites[i]
			found = &f
			break
		}
	}
	s.mu.RUnlock()
	if found == nil {
		return favorite{}, errors.New("没有这个收藏")
	}
	r := found.RandomRadius
	if err := s.Save(found.Longitude, found.Latitude, found.Accuracy, &r); err != nil {
		return favorite{}, err
	}
	return *found, nil
}

func (s *stateStore) persistLocked() error {
	if s.path == "" {
		return nil
	}
	data, err := json.MarshalIndent(s.state, "", "  ")
	if err != nil {
		return err
	}
	data = append(data, '\n')
	dir := filepath.Dir(s.path)
	if dir != "" && dir != "." {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			return err
		}
	}
	tmp, err := os.CreateTemp(dir, ".reloc-state-*")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	_ = tmp.Chmod(0o600)
	if _, err := tmp.Write(data); err != nil {
		tmp.Close()
		os.Remove(tmpName)
		return err
	}
	if err := tmp.Sync(); err != nil {
		tmp.Close()
		os.Remove(tmpName)
		return err
	}
	if err := tmp.Close(); err != nil {
		os.Remove(tmpName)
		return err
	}
	if err := os.Rename(tmpName, s.path); err != nil {
		os.Remove(tmpName)
		return err
	}
	if d, err := os.Open(dir); err == nil {
		_ = d.Sync()
		d.Close()
	}
	return nil
}

func parseQueryFloat(v string) (float64, bool) {
	v = strings.TrimSpace(strings.ReplaceAll(v, ",", "."))
	if v == "" {
		return 0, false
	}
	f, err := strconv.ParseFloat(v, 64)
	if err != nil || math.IsNaN(f) || math.IsInf(f, 0) {
		return 0, false
	}
	return f, true
}

// settingsJSON implements the same GET API as wloc's wloc-settings.js:
//
//	?lon=&lat=&acc=&randomRadius=   save (default)
//	?action=query                   query
//	?action=clear                   clear
// v36 口径：GET/POST 均可用、无 token。relocToken 仅当启动传 -tokenfile
// 时才非空，部署脚本 reloc2.sh 不传（且会删旧 token 文件），故默认不验。
// 不要在此加 token/POST 门控（硬约束，快捷指令 GET 直调依赖无门控）。
var relocToken string

func tokenOK(r *http.Request) bool {
	if relocToken == "" {
		return true
	}
	got := r.Header.Get("X-Reloc-Token")
	if got == "" {
		got = r.URL.Query().Get("token")
	}
	return subtle.ConstantTimeCompare([]byte(got), []byte(relocToken)) == 1
}

func (s *stateStore) settingsJSON(r *http.Request) ([]byte, string) {
	if !tokenOK(r) {
		b, _ := json.Marshal(map[string]any{"success": false, "error": "token 无效"})
		return b, "401"
	}
	q := r.URL.Query()
	action := q.Get("action")
	if action == "" {
		action = "save"
	}
	if r.Method == http.MethodHead && action != "query" {
		b, _ := json.Marshal(map[string]any{"success": false, "error": "HEAD 不改状态"})
		return b, ""
	}
	respond := func(m map[string]any) []byte {
		b, _ := json.Marshal(m)
		return b
	}
	switch action {
	case "query":
		st := s.Snapshot()
		if st.Latitude == nil || st.Longitude == nil {
			return respond(map[string]any{"success": false, "error": "无已保存的坐标"}), ""
		}
		m := map[string]any{
			"success":      true,
			"longitude":    *st.Longitude,
			"latitude":     *st.Latitude,
			"accuracy":     st.Accuracy,
			"randomRadius": st.RandomRadius,
		}
		if st.UpdatedAt != "" {
			m["updatedAt"] = st.UpdatedAt
		}
		return respond(m), ""
	case "clear":
		if err := s.Clear(); err != nil {
			s.logf("[RELOC] 清除坐标失败: %v", err)
			return respond(map[string]any{"success": false, "error": "清除失败: " + err.Error()}), ""
		}
		s.logf("[RELOC] 已清除坐标，恢复真实定位（透传模式）")
		return respond(map[string]any{"success": true}), ""
	case "import-apple", "import":
		res, err := s.importSharedLink(q.Get("url"))
		if err != nil {
			return respond(map[string]any{"success": false, "error": err.Error()}), ""
		}
		s.logf("[RELOC] 分享导入已储存: %s", res.Name)
		return respond(map[string]any{"success": true, "name": res.Name, "longitude": res.Longitude, "latitude": res.Latitude, "lon": res.Longitude, "lat": res.Latitude, "accuracy": 25, "converted": res.Converted, "favorites": s.Favorites()}), ""
	case "resolve-apple":
		final, err := resolveAppleLink(q.Get("url"))
		if err != nil {
			return respond(map[string]any{"success": false, "error": err.Error()}), ""
		}
		return respond(map[string]any{"success": true, "url": final}), ""
	case "fav-list":
		favs := s.Favorites()
		if favs == nil {
			favs = []favorite{}
		}
		return respond(map[string]any{"success": true, "favorites": favs}), ""
	case "fav-del":
		if err := s.FavDelete(q.Get("name")); err != nil {
			return respond(map[string]any{"success": false, "error": err.Error()}), ""
		}
		return respond(map[string]any{"success": true, "favorites": s.Favorites()}), ""
	case "fav-use":
		f, err := s.FavUse(q.Get("name"))
		if err != nil {
			return respond(map[string]any{"success": false, "error": err.Error()}), ""
		}
		s.logf("[RELOC] 已切换到收藏地点 %s", f.Name)
		return respond(map[string]any{"success": true, "name": f.Name, "longitude": f.Longitude, "latitude": f.Latitude, "accuracy": f.Accuracy, "randomRadius": f.RandomRadius}), ""
	case "fav-save":
		lon, okLon := parseQueryFloat(q.Get("lon"))
		lat, okLat := parseQueryFloat(q.Get("lat"))
		if !okLon || !okLat {
			return respond(map[string]any{"success": false, "error": "缺少 lon/lat 参数"}), ""
		}
		acc := 25
		if v, ok := parseQueryFloat(q.Get("acc")); ok && v > 0 {
			acc = int(v)
		}
		radius := 0.0
		if v, ok := parseQueryFloat(q.Get("randomRadius")); ok && v >= 0 {
			radius = v
		}
		f := favorite{Name: q.Get("name"), Longitude: lon, Latitude: lat, Accuracy: acc, RandomRadius: radius}
		if err := s.FavSave(f); err != nil {
			return respond(map[string]any{"success": false, "error": err.Error()}), ""
		}
		return respond(map[string]any{"success": true, "favorites": s.Favorites()}), ""
	case "save":
		lonStr := q.Get("lon")
		if lonStr == "" {
			lonStr = q.Get("longitude")
		}
		latStr := q.Get("lat")
		if latStr == "" {
			latStr = q.Get("latitude")
		}
		lon, okLon := parseQueryFloat(lonStr)
		lat, okLat := parseQueryFloat(latStr)
		if !okLon || !okLat || lat < -90 || lat > 90 || lon < -180 || lon > 180 {
			return respond(map[string]any{"success": false, "error": "缺少 lon/lat 参数"}), ""
		}
		accStr := q.Get("acc")
		if accStr == "" {
			accStr = q.Get("accuracy")
		}
		acc := 25
		if accStr != "" {
			if v, ok := parseQueryFloat(accStr); ok && v > 0 {
				acc = int(v)
				if acc <= 0 {
					acc = 25
				}
			}
		}
		var radius *float64
		if rStr := q.Get("randomRadius"); rStr != "" {
			if v, ok := parseQueryFloat(rStr); ok && v >= 0 {
				radius = &v
			}
		}
		if err := s.Save(lon, lat, acc, radius); err != nil {
			return respond(map[string]any{"success": false, "error": err.Error()}), ""
		}
		st := s.Snapshot()
		s.logf("[RELOC] 已保存目标坐标 acc=%d radius=%.1f", acc, st.RandomRadius)
		return respond(map[string]any{
			"success":      true,
			"longitude":    lon,
			"latitude":     lat,
			"accuracy":     acc,
			"randomRadius": st.RandomRadius,
		}), ""
	default:
		return respond(map[string]any{"success": false, "error": "未知 action"}), ""
	}
}

// ---- 分享导入（快捷指令分享页直调）----
// GET /reloc-settings/save?action=import-apple&url=<URL编码的分享链接或文本>
// 服务端解析坐标、GCJ-02 转 WGS84、储存为当前目标，有名称自动收藏。

type importResult struct {
	Name      string
	Latitude  float64
	Longitude float64
	Converted bool
}

var sharedURLRe = regexp.MustCompile(`(?i)(?:https?://|maps://|map://)[^\s"'<>]+`)
var coordPairRe = regexp.MustCompile(`(-?\d+(?:\.\d+)?)\s*,\s*(-?\d+(?:\.\d+)?)`)

func parseCoordPair(v string) (lat, lon float64, ok bool) {
	m := coordPairRe.FindStringSubmatch(strings.TrimSpace(v))
	if m == nil {
		return 0, 0, false
	}
	lat, e1 := strconv.ParseFloat(m[1], 64)
	lon, e2 := strconv.ParseFloat(m[2], 64)
	if e1 != nil || e2 != nil || lat < -90 || lat > 90 || lon < -180 || lon > 180 || (lat == 0 && lon == 0) {
		return 0, 0, false
	}
	return lat, lon, true
}

// 中国陆地粗多边形（lon,lat），GCJ 转换只在多边形内做，日本/韩国/蒙古等不再误转
var chinaPoly = [][2]float64{
	{73.5, 39.5}, {74.5, 42.5}, {80, 45.5}, {82.5, 48}, {85, 47.5}, {87, 49}, {90, 48.5}, {92, 46.5}, {95, 43.5}, {97.5, 42.5}, {100, 42}, {103, 42.5}, {106, 42}, {108, 42.5}, {110, 43.5}, {112, 44}, {115, 46.5}, {117, 49.5}, {119.5, 50.5}, {121, 53}, {124, 53.3}, {127, 49.5}, {130, 48.5}, {132.5, 47.5}, {134.5, 48.3}, {133, 45.5}, {131, 43}, {130.5, 42.3}, {128, 41.8}, {126.5, 41}, {124.5, 40}, {122.5, 38.8}, {121.5, 37.5}, {119, 35}, {120.5, 34}, {121.8, 31.5}, {120, 28.5}, {118, 25}, {115, 22.8}, {112, 21.8}, {109.5, 20.5}, {108, 21.5}, {106.8, 21.5}, {105, 22.5}, {103, 22.8}, {101, 21.5}, {99, 22}, {97.5, 24}, {97, 28}, {92, 27.8}, {89, 28}, {85, 28.5}, {81, 30.5}, {78.5, 32.5}, {75, 35}, {73.8, 37},
}

// 海南岛（lon,lat）：大陆多边形南缘在 20.5N 以北，整岛曾被排除、GCJ 坐标
// 未转（偏差数百米）。海南属 GCJ-02 适用区，单独加岛多边形。
var hainanPoly = [][2]float64{
	{108.6, 19.9}, {109.6, 20.15}, {110.7, 20.05}, {111.05, 19.55},
	{110.6, 18.65}, {109.7, 18.15}, {108.85, 18.35}, {108.55, 19.15},
}

// 台湾（lon,lat）：GCJ-02 不适用（地图坐标为 WGS84），明确排除，
// 防大陆多边形东缘粗糙时误转。香港/澳门同理（见 inChina 内小框）。
var taiwanPoly = [][2]float64{
	{120.0, 23.0}, {120.15, 24.85}, {121.0, 25.35}, {122.05, 25.0},
	{121.95, 23.95}, {121.05, 22.55}, {120.7, 21.85}, {120.05, 22.5},
}

var hongKongPoly = [][2]float64{
	{113.83, 22.28}, {113.95, 22.45}, {114.03, 22.53}, {114.2, 22.55},
	{114.45, 22.52}, {114.42, 22.3}, {114.25, 22.16}, {114.05, 22.15},
	{113.88, 22.2},
}

var macauPoly = [][2]float64{
	{113.53, 22.12}, {113.56, 22.21}, {113.6, 22.2}, {113.59, 22.11},
}

func inPolygon(poly [][2]float64, lat, lon float64) bool {
	inside := false
	n := len(poly)
	j := n - 1
	for i := 0; i < n; i++ {
		xi, yi := poly[i][0], poly[i][1]
		xj, yj := poly[j][0], poly[j][1]
		if (yi > lat) != (yj > lat) && lon < (xj-xi)*(lat-yi)/(yj-yi)+xi {
			inside = !inside
		}
		j = i
	}
	return inside
}

func inChina(lat, lon float64) bool {
	// 港澳台不转：香港北部曾被大陆多边形南缘扫入，澳门/台湾同理先排除。
	// 用多边形不用矩形框：矩形会把深圳（22.54,114.06）一并排除。
	if inPolygon(hongKongPoly, lat, lon) || inPolygon(macauPoly, lat, lon) {
		return false
	}
	if inPolygon(taiwanPoly, lat, lon) {
		return false
	}
	return inPolygon(chinaPoly, lat, lon) || inPolygon(hainanPoly, lat, lon)
}

func gcjToWgs(lat, lon float64) (float64, float64, bool) {
	if !inChina(lat, lon) {
		return lat, lon, false
	}
	const a = 6378245.0
	const ee = 0.00669342162296594323
	tLat := func(x, y float64) float64 {
		r := -100 + 2*x + 3*y + 0.2*y*y + 0.1*x*y + 0.2*math.Sqrt(math.Abs(x))
		r += (20*math.Sin(6*x*math.Pi) + 20*math.Sin(2*x*math.Pi)) * 2 / 3
		r += (20*math.Sin(y*math.Pi) + 40*math.Sin(y/3*math.Pi)) * 2 / 3
		r += (160*math.Sin(y/12*math.Pi) + 320*math.Sin(y*math.Pi/30)) * 2 / 3
		return r
	}
	tLon := func(x, y float64) float64 {
		r := 300 + x + 2*y + 0.1*x*x + 0.1*x*y + 0.1*math.Sqrt(math.Abs(x))
		r += (20*math.Sin(6*x*math.Pi) + 20*math.Sin(2*x*math.Pi)) * 2 / 3
		r += (20*math.Sin(x*math.Pi) + 40*math.Sin(x/3*math.Pi)) * 2 / 3
		r += (150*math.Sin(x/12*math.Pi) + 300*math.Sin(x/30*math.Pi)) * 2 / 3
		return r
	}
	wLat, wLon := lat, lon
	for i := 0; i < 3; i++ {
		dLat := tLat(wLon-105, wLat-35)
		dLon := tLon(wLon-105, wLat-35)
		rad := wLat / 180 * math.Pi
		magic := 1 - ee*math.Sin(rad)*math.Sin(rad)
		dLat = dLat * 180 / ((a * (1 - ee)) / (magic * math.Sqrt(magic)) * math.Pi)
		dLon = dLon * 180 / (a / math.Sqrt(magic) * math.Cos(rad) * math.Pi)
		wLat = lat - dLat
		wLon = lon - dLon
	}
	return wLat, wLon, true
}

func truncateRunes(s string, n int) string {
	r := []rune(strings.TrimSpace(s))
	if len(r) > n {
		r = r[:n]
	}
	return string(r)
}

// parseSharedLink 返回 lat/lon/name；无坐标时 nameOnly 非空；短链时 short 非空。
func parseSharedLink(text string) (lat, lon float64, name, nameOnly, short string, err error) {
	raw := sharedURLRe.FindString(text)
	if raw == "" {
		return 0, 0, "", "", "", errors.New("没认出地图分享链接")
	}
	raw = strings.TrimRight(raw, "，。；、）】")
	lower := strings.ToLower(raw)
	if strings.HasPrefix(lower, "maps://") || strings.HasPrefix(lower, "map://") {
		raw = "https://maps.apple.com/" + raw[strings.Index(raw, "://")+3:]
	}
	u, e := url.Parse(raw)
	if e != nil || u.Host == "" {
		return 0, 0, "", "", "", errors.New("链接无效")
	}
	host := strings.ToLower(u.Hostname())
	p := u.Query()
	if host == "uri.amap.com" || strings.HasSuffix(host, ".amap.com") {
		// 高德 position=经度,纬度
		if v := p.Get("position"); v != "" {
			parts := strings.Split(v, ",")
			if len(parts) == 2 {
				lo, e1 := strconv.ParseFloat(strings.TrimSpace(parts[0]), 64)
				la, e2 := strconv.ParseFloat(strings.TrimSpace(parts[1]), 64)
				if e1 == nil && e2 == nil && la >= -90 && la <= 90 && lo >= -180 && lo <= 180 {
					return la, lo, truncateRunes(p.Get("name"), 40), "", "", nil
				}
			}
		}
		if q := strings.TrimSpace(p.Get("name")); q != "" {
			return 0, 0, "", q, "", nil
		}
		return 0, 0, "", "", raw, nil
	}
	if host != "maps.apple" && host != "maps.apple.com" {
		return 0, 0, "", "", "", errors.New("只支持 Apple 地图/高德分享链接")
	}
	for _, k := range []string{"coordinate", "ll", "center", "daddr", "destination"} {
		if la, lo, ok := parseCoordPair(p.Get(k)); ok {
			lat, lon = la, lo
			break
		}
	}
	name = strings.TrimSpace(p.Get("name"))
	q := strings.TrimSpace(p.Get("q"))
	if name == "" && q != "" {
		if _, _, ok := parseCoordPair(q); !ok {
			name = q
		}
	}
	if name == "" {
		name = strings.TrimSpace(strings.Split(p.Get("address"), "\n")[0])
	}
	if name == "" {
		if d := strings.TrimSpace(p.Get("destination")); d != "" {
			if _, _, ok := parseCoordPair(d); !ok {
				name = d
			}
		}
	}
	name = truncateRunes(name, 40)
	if lat != 0 || lon != 0 {
		return lat, lon, name, "", "", nil
	}
	query := name
	if query == "" {
		query = q
	}
	if query == "" {
		query = strings.TrimSpace(p.Get("query"))
	}
	if query == "" {
		query = strings.TrimSpace(p.Get("address"))
	}
	if query != "" {
		return 0, 0, "", query, "", nil
	}
	return 0, 0, "", "", raw, nil
}

func searchPlaceName(query string) (lat, lon float64, err error) {
	endpoint := "https://nominatim.openstreetmap.org/search?format=json&limit=1&accept-language=zh-CN,zh&q=" + url.QueryEscape(query)
	client := &http.Client{Timeout: 10 * time.Second}
	req, e := http.NewRequest(http.MethodGet, endpoint, nil)
	if e != nil {
		return 0, 0, e
	}
	req.Header.Set("User-Agent", "Reloc2/1.0 (personal location picker)")
	resp, e := client.Do(req)
	if e != nil {
		return 0, 0, errors.New("名称搜索失败: " + e.Error())
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return 0, 0, errors.New("名称搜索失败: HTTP " + strconv.Itoa(resp.StatusCode))
	}
	var results []struct {
		Lat string `json:"lat"`
		Lon string `json:"lon"`
	}
	if e := json.NewDecoder(io.LimitReader(resp.Body, 64<<10)).Decode(&results); e != nil || len(results) == 0 {
		return 0, 0, errors.New("链接无坐标，名称也搜不到")
	}
	lat, e1 := strconv.ParseFloat(results[0].Lat, 64)
	lon, e2 := strconv.ParseFloat(results[0].Lon, 64)
	if e1 != nil || e2 != nil {
		return 0, 0, errors.New("名称搜索结果无效")
	}
	return lat, lon, nil
}

func (s *stateStore) importSharedLink(text string) (importResult, error) {
	lat, lon, name, nameOnly, short, err := parseSharedLink(text)
	if err != nil {
		return importResult{}, err
	}
	if short != "" {
		final, e := resolveAppleLink(short)
		if e != nil {
			return importResult{}, e
		}
		lat, lon, name, nameOnly, short, err = parseSharedLink(final)
		if err != nil || short != "" {
			return importResult{}, errors.New("短链没解析出坐标")
		}
	}
	alreadyWgs := false
	if nameOnly != "" {
		lat, lon, err = searchPlaceName(nameOnly)
		if err != nil {
			return importResult{}, err
		}
		name = truncateRunes(nameOnly, 40)
		alreadyWgs = true // Nominatim 是 WGS84，不再转
	}
	wLat, wLon, converted := lat, lon, false
	if !alreadyWgs {
		wLat, wLon, converted = gcjToWgs(lat, lon)
	}
	radius := 0.0
	if err := s.Save(wLon, wLat, 25, &radius); err != nil {
		return importResult{}, err
	}
	if name != "" {
		_ = s.FavSave(favorite{Name: name, Longitude: wLon, Latitude: wLat, Accuracy: 25, RandomRadius: 0})
	}
	return importResult{Name: name, Latitude: wLat, Longitude: wLon, Converted: converted}, nil
}

// resolveAppleLink 跟随 Apple 地图短链（maps.apple/…）重定向，返回最终长链。
// 只允许 Apple 地图域名，防止被当成任意 URL 跳转器。
func resolveAppleLink(raw string) (string, error) {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || u.Host == "" {
		return "", errors.New("链接无效")
	}
	if u.Scheme != "https" && u.Scheme != "http" {
		return "", errors.New("只支持 Apple 地图链接")
	}
	u.Scheme = "https"
	allowed := func(h string) bool {
		h = strings.ToLower(h)
		return h == "maps.apple" || h == "maps.apple.com"
	}
	if !allowed(u.Hostname()) || u.User != nil || (u.Port() != "" && u.Port() != "443") {
		return "", errors.New("只支持 Apple 地图链接")
	}
	client := &http.Client{
		Timeout: 10 * time.Second,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if len(via) >= 5 {
				return errors.New("重定向太多")
			}
			if !allowed(req.URL.Hostname()) || req.URL.User != nil || (req.URL.Port() != "" && req.URL.Port() != "443") {
				return errors.New("重定向到非 Apple 域名")
			}
			return nil
		},
	}
	req, err := http.NewRequest(http.MethodGet, u.String(), nil)
	if err != nil {
		return "", err
	}
	req.Header.Set("User-Agent", "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15")
	resp, err := client.Do(req)
	if err != nil {
		return "", errors.New("短链解析失败: " + err.Error())
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
	return resp.Request.URL.String(), nil
}

func addSettingsHeaders(h http.Header) {
	h.Set("Content-Type", "application/json; charset=utf-8")
	h.Set("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
	h.Set("Access-Control-Allow-Headers", "X-Reloc-Token, Content-Type")
	h.Set("Cache-Control", "no-store")
}

func (s *server) settingsResponse(req *http.Request) *http.Response {
	h := http.Header{}
	addSettingsHeaders(h)
	resp := &http.Response{
		Proto:      "HTTP/1.1",
		ProtoMajor: 1,
		ProtoMinor: 1,
		Header:     h,
		Request:    req,
	}
	if req.Method == http.MethodOptions {
		resp.Status = "204 No Content"
		resp.StatusCode = http.StatusNoContent
		resp.Body = http.NoBody
		return resp
	}
	body, codeStr := s.store.settingsJSON(req)
	code, _ := strconv.Atoi(codeStr)
	if code == 0 {
		if bytes.Contains(body, []byte(`"success":false`)) {
			code = 400
		} else {
			code = 200
		}
	}
	resp.Status = strconv.Itoa(code) + " " + http.StatusText(code)
	resp.StatusCode = code
	resp.Body = io.NopCloser(bytes.NewReader(body))
	resp.ContentLength = int64(len(body))
	return resp
}

func (s *server) handleSettingsHTTP(w http.ResponseWriter, r *http.Request) {
	addSettingsHeaders(w.Header())
	if r.Method == http.MethodOptions {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	if r.Method != http.MethodGet && r.Method != http.MethodHead && r.Method != http.MethodPost {
		w.Header().Set("Allow", "GET, HEAD, POST, OPTIONS")
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	body, codeStr := s.store.settingsJSON(r)
	code, _ := strconv.Atoi(codeStr)
	if code == 0 {
		if bytes.Contains(body, []byte(`"success":false`)) {
			code = 400
		} else {
			code = 200
		}
	}
	w.Header().Set("Content-Length", strconv.Itoa(len(body)))
	w.WriteHeader(code)
	if r.Method == http.MethodHead {
		return
	}
	_, _ = w.Write(body)
}
