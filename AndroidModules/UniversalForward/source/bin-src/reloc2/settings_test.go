package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestInChinaGCJRegions(t *testing.T) {
	cases := []struct {
		name     string
		lat, lon float64
		want     bool
	}{
		{"beijing", 39.9042, 116.4074, true},
		{"shenzhen", 22.5431, 114.0579, true},
		{"haikou-hainan", 20.02, 110.35, true},
		{"sanya-hainan", 18.25, 109.51, true},
		{"taipei", 25.033, 121.565, false},
		{"kaohsiung", 22.62, 120.31, false},
		{"hongkong", 22.319, 114.169, false},
		{"hongkong-north", 22.5, 114.2, false},
		{"macau", 22.198, 113.543, false},
		{"tokyo", 35.68, 139.69, false},
		{"seoul", 37.57, 126.98, false},
	}
	for _, c := range cases {
		if got := inChina(c.lat, c.lon); got != c.want {
			t.Errorf("%s inChina(%v,%v)=%v want %v", c.name, c.lat, c.lon, got, c.want)
		}
	}
	if _, _, converted := gcjToWgs(20.02, 110.35); !converted {
		t.Errorf("hainan GCJ should convert")
	}
	if _, _, converted := gcjToWgs(22.319, 114.169); converted {
		t.Errorf("hongkong should not convert")
	}
}

func TestFavoritesPersistFailureRollsBack(t *testing.T) {
	dir := t.TempDir()
	good := filepath.Join(dir, "state.json")
	s := newStateStore(good, func(string, ...any) {})
	if err := s.FavSave(favorite{Name: "a", Longitude: 116.4, Latitude: 39.9}); err != nil {
		t.Fatal(err)
	}
	// 让 persist 失败：state 路径指向已存在的目录，rename 必失败
	blocker := filepath.Join(dir, "blocker")
	if err := os.Mkdir(blocker, 0o755); err != nil {
		t.Fatal(err)
	}
	s.path = blocker
	if err := s.FavSave(favorite{Name: "a", Longitude: 121.5, Latitude: 31.2}); err == nil {
		t.Fatal("FavSave overwrite should fail")
	}
	if err := s.FavSave(favorite{Name: "b", Longitude: 121.5, Latitude: 31.2}); err == nil {
		t.Fatal("FavSave append should fail")
	}
	if err := s.FavDelete("a"); err == nil {
		t.Fatal("FavDelete should fail")
	}
	favs := s.Favorites()
	if len(favs) != 1 || favs[0].Name != "a" || favs[0].Longitude != 116.4 {
		t.Fatalf("favorites not rolled back: %+v", favs)
	}
}

func TestAllowedSettingsHostAndPlainPort(t *testing.T) {
	for _, h := range []string{"", "100.64.0.1:8464", "192.168.1.4", "[::1]:8464",
		"localhost:8464", "reloc.setup", "node.tailnet.ts.net:8464",
		"gs-loc.apple.com", "gs-loc-cn.apple.com:443"} {
		if !allowedSettingsHost(h) {
			t.Errorf("host %q should be allowed", h)
		}
	}
	for _, h := range []string{"evil.example.com", "evil.example.com:8464",
		"gs-loc.apple.com.evil.com", "ts.net.evil.com"} {
		if allowedSettingsHost(h) {
			t.Errorf("host %q should be rejected", h)
		}
	}
	for _, a := range []string{"gs-loc.apple.com", "gs-loc.apple.com:80"} {
		if !plainPortAllowed(a) {
			t.Errorf("authority %q should be allowed", a)
		}
	}
	for _, a := range []string{"gs-loc.apple.com:443", "gs-loc.apple.com:8464",
		"gs-loc.apple.com:22", "gs-loc.apple.com:bad:80"} {
		if plainPortAllowed(a) {
			t.Errorf("authority %q should be rejected", a)
		}
	}
}
