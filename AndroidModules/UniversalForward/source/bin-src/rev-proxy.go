// rev-proxy: generic HTTP reverse proxy for one mapping row of 通用转发.
// Any mapping can enable 反代 in the panel: fill upstream host/port, scheme
// (auto = HTTPS preferred with plain-HTTP fallback, https, http) and Host
// rewrite; service.sh starts one rev-proxy per such row and stops it when
// the row is disabled/deleted. Pipe was the first user (its API only accepts
// Host = localhost / LAN address / its own Serve name, so requests arriving
// via the Android Serve name get 403 without the rewrite).
//
// Upstream TLS often uses a self CA (e.g. Pipe sharing.api.tls, cert name =
// access IP, not publicly trusted), so CA verification is impossible without
// the CA cert; we check the leaf carries the upstream host as SAN (IP or DNS)
// and log its fingerprint. Encryption still applies, and tailnet upstreams
// are additionally encrypted by the tailnet itself.
// In auto mode the proxy probes the upstream with a bare TLS handshake
// (cached, background) and prefers HTTPS, falling back to plain HTTP; a
// request that fails because the scheme just flipped is retried once on the
// new scheme (the old attempt cannot have been processed by a server that
// no longer speaks that scheme).
//
//	Usage: rev-proxy -listen 127.0.0.1:9275 -upstream 100.64.0.1:6171 \
//	         -scheme auto -host 100.64.0.1:6171 -name pipe
//
// -host empty = upstream host:port; -host - = keep the original Host.
//
// UDP mode (-proto udp): raw datagram forwarding with a session table
// (one upstream socket per client source address, idle sessions reaped).
// Upstream host may be a tailnet node name / hostname / IP; it is resolved
// per new session the same way forward.sh resolves TCP targets
// (tailscale status -> DNS -> -fallback), cached briefly, so a node IP
// change is followed without restarting. Usage:
//
//	rev-proxy -proto udp -listen 127.0.0.1:5353 -upstream node:53 \
//	          -fallback 100.64.0.1 -name dns
package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"flag"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"time"
)

type schemePicker struct {
	upstream string
	host     string // host part of upstream
	mode     string // auto | https | http

	mu        sync.Mutex
	scheme    string // "https" or "http"; "" = unknown
	checkedAt time.Time
	certFP    string
}

func (p *schemePicker) tlsConfig() *tls.Config {
	return &tls.Config{
		InsecureSkipVerify: true, // self CA possible; SAN checked below
		ServerName:         p.host,
		VerifyPeerCertificate: func(rawCerts [][]byte, _ [][]*x509.Certificate) error {
			if len(rawCerts) == 0 {
				return io.ErrUnexpectedEOF
			}
			leaf, err := x509.ParseCertificate(rawCerts[0])
			if err != nil {
				return err
			}
			ok := false
			if ip := net.ParseIP(p.host); ip != nil {
				for _, san := range leaf.IPAddresses {
					if san.Equal(ip) {
						ok = true
						break
					}
				}
			} else {
				for _, san := range leaf.DNSNames {
					if strings.EqualFold(san, p.host) {
						ok = true
						break
					}
				}
			}
			if !ok {
				log.Printf("rev-proxy: upstream cert SANs ip=%v dns=%v do not include %s (continuing, self CA)", leaf.IPAddresses, leaf.DNSNames, p.host)
			}
			sum := sha256.Sum256(rawCerts[0])
			fp := hex.EncodeToString(sum[:8])
			p.mu.Lock()
			if fp != p.certFP {
				p.certFP = fp
				log.Printf("rev-proxy: upstream TLS cert fingerprint %s…", fp)
			}
			p.mu.Unlock()
			return nil
		},
	}
}

// probe does a bare TLS handshake; success means upstream TLS is on.
func (p *schemePicker) probe() string {
	d := &net.Dialer{Timeout: 3 * time.Second}
	conn, err := tls.DialWithDialer(d, "tcp", p.upstream, p.tlsConfig())
	if err != nil {
		return "http"
	}
	conn.Close()
	return "https"
}

func (p *schemePicker) current() string {
	if p.mode == "https" || p.mode == "http" {
		return p.mode
	}
	p.mu.Lock()
	s, at := p.scheme, p.checkedAt
	p.mu.Unlock()
	if s != "" && time.Since(at) < 15*time.Second {
		return s
	}
	return p.refresh()
}

func (p *schemePicker) refresh() string {
	if p.mode == "https" || p.mode == "http" {
		return p.mode
	}
	s := p.probe()
	p.mu.Lock()
	if s != p.scheme {
		log.Printf("rev-proxy: upstream scheme -> %s (%s)", s, p.upstream)
	}
	p.scheme, p.checkedAt = s, time.Now()
	p.mu.Unlock()
	return s
}

type fallbackTransport struct {
	picker *schemePicker
	https  *http.Transport
	http   *http.Transport
}

func (t *fallbackTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	// Buffer body so a scheme-flip retry can replay it.
	var body []byte
	if req.Body != nil {
		b, err := io.ReadAll(req.Body)
		req.Body.Close()
		if err != nil {
			return nil, err
		}
		body = b
	}
	attempt := func(scheme string) (*http.Response, error) {
		r := req.Clone(req.Context())
		r.URL.Scheme = scheme
		if body != nil {
			r.Body = io.NopCloser(bytes.NewReader(body))
			r.ContentLength = int64(len(body))
		}
		if scheme == "https" {
			return t.https.RoundTrip(r)
		}
		return t.http.RoundTrip(r)
	}

	scheme := t.picker.current()
	resp, err := attempt(scheme)
	if err == nil {
		return resp, nil
	}
	if t.picker.mode != "auto" {
		return nil, err
	}
	// Failed: re-probe. Retry once only if the scheme actually flipped,
	// so a write is never replayed against a server that may have taken it.
	if flipped := t.picker.refresh(); flipped != scheme {
		log.Printf("rev-proxy: %s failed (%v), retrying via %s", scheme, err, flipped)
		return attempt(flipped)
	}
	return nil, err
}

// ---- UDP raw forwarding ----

type udpResolver struct {
	host     string // upstream host: tailnet node name, hostname or IP
	port     int
	fallback string

	mu       sync.Mutex
	addr     *net.UDPAddr
	resolved time.Time
}

// resolve mirrors forward.sh target resolution: literal IP, then tailnet
// node name via `tailscale status`, then DNS, then the fallback IP.
// Results are cached 15s; a failed resolve is not cached.
func (r *udpResolver) resolve() (*net.UDPAddr, error) {
	r.mu.Lock()
	if r.addr != nil && time.Since(r.resolved) < 15*time.Second {
		a := r.addr
		r.mu.Unlock()
		return a, nil
	}
	r.mu.Unlock()

	ip := net.ParseIP(r.host)
	if ip == nil {
		ip = tailnetNodeIP(r.host)
	}
	if ip == nil {
		if ips, err := net.LookupIP(r.host); err == nil {
			for _, cand := range ips {
				if v4 := cand.To4(); v4 != nil {
					ip = v4
					break
				}
			}
			if ip == nil && len(ips) > 0 {
				ip = ips[0]
			}
		}
	}
	if ip == nil && r.fallback != "" {
		ip = net.ParseIP(r.fallback)
	}
	if ip == nil {
		return nil, &net.DNSError{Err: "cannot resolve upstream", Name: r.host}
	}
	addr := &net.UDPAddr{IP: ip, Port: r.port}
	r.mu.Lock()
	r.addr, r.resolved = addr, time.Now()
	r.mu.Unlock()
	return addr, nil
}

func tailnetNodeIP(node string) net.IP {
	if node == "" || strings.ContainsAny(node, " \t/") {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, "/data/adb/modules/ts_ssh_gateway/bin/tailscale", "status").Output()
	if err != nil {
		return nil
	}
	for _, line := range strings.Split(string(out), "\n") {
		f := strings.Fields(line)
		if len(f) >= 2 && f[1] == node {
			return net.ParseIP(f[0])
		}
	}
	return nil
}

type udpSession struct {
	up       *net.UDPConn
	client   *net.UDPAddr
	lastSeen time.Time
}

type udpForwarder struct {
	listen   *net.UDPConn
	resolver *udpResolver
	timeout  time.Duration

	mu       sync.Mutex
	sessions map[string]*udpSession
}

func runUDP(listen, upstream, fallback string, timeout time.Duration) error {
	uhost, uportStr, err := net.SplitHostPort(upstream)
	if err != nil {
		return err
	}
	uport, err := strconv.Atoi(uportStr)
	if err != nil || uport < 1 || uport > 65535 {
		return &net.AddrError{Err: "bad upstream port", Addr: upstream}
	}
	laddr, err := net.ResolveUDPAddr("udp", listen)
	if err != nil {
		return err
	}
	conn, err := net.ListenUDP("udp", laddr)
	if err != nil {
		return err
	}
	f := &udpForwarder{
		listen:   conn,
		resolver: &udpResolver{host: uhost, port: uport, fallback: fallback},
		timeout:  timeout,
		sessions: make(map[string]*udpSession),
	}
	log.Printf("rev-proxy udp %s -> %s fallback=%q idle-timeout=%s", listen, upstream, fallback, timeout)
	go f.reapLoop()
	buf := make([]byte, 65535)
	for {
		n, client, err := conn.ReadFromUDP(buf)
		if err != nil {
			return err
		}
		pkt := make([]byte, n)
		copy(pkt, buf[:n])
		sess, err := f.session(client)
		if err != nil {
			log.Printf("udp session %s: %v", client, err)
			continue
		}
		if _, err := sess.up.Write(pkt); err != nil {
			log.Printf("udp write upstream %s: %v", client, err)
			f.drop(client.String(), sess)
		}
	}
}

func (f *udpForwarder) session(client *net.UDPAddr) (*udpSession, error) {
	key := client.String()
	f.mu.Lock()
	if s, ok := f.sessions[key]; ok {
		s.lastSeen = time.Now()
		f.mu.Unlock()
		return s, nil
	}
	f.mu.Unlock()

	upAddr, err := f.resolver.resolve()
	if err != nil {
		return nil, err
	}
	up, err := net.DialUDP("udp", nil, upAddr)
	if err != nil {
		return nil, err
	}
	s := &udpSession{up: up, client: client, lastSeen: time.Now()}
	f.mu.Lock()
	if old, ok := f.sessions[key]; ok { // raced with another packet
		f.mu.Unlock()
		up.Close()
		old.lastSeen = time.Now()
		return old, nil
	}
	f.sessions[key] = s
	f.mu.Unlock()
	log.Printf("udp session %s -> %s", client, upAddr)
	go f.pumpBack(key, s)
	return s, nil
}

func (f *udpForwarder) pumpBack(key string, s *udpSession) {
	buf := make([]byte, 65535)
	for {
		n, err := s.up.Read(buf)
		if err != nil {
			f.drop(key, s)
			return
		}
		f.mu.Lock()
		s.lastSeen = time.Now()
		f.mu.Unlock()
		if _, err := f.listen.WriteToUDP(buf[:n], s.client); err != nil {
			log.Printf("udp write client %s: %v", s.client, err)
			f.drop(key, s)
			return
		}
	}
}

func (f *udpForwarder) drop(key string, s *udpSession) {
	f.mu.Lock()
	if f.sessions[key] == s {
		delete(f.sessions, key)
	}
	f.mu.Unlock()
	s.up.Close()
}

func (f *udpForwarder) reapLoop() {
	tick := f.timeout / 4
	if tick < time.Second {
		tick = time.Second
	}
	if tick > 15*time.Second {
		tick = 15 * time.Second
	}
	for {
		time.Sleep(tick)
		cutoff := time.Now().Add(-f.timeout)
		f.mu.Lock()
		var dead []*udpSession
		for key, s := range f.sessions {
			if s.lastSeen.Before(cutoff) {
				delete(f.sessions, key)
				dead = append(dead, s)
			}
		}
		f.mu.Unlock()
		for _, s := range dead {
			log.Printf("udp session %s idle timeout, closed", s.client)
			s.up.Close()
		}
	}
}

func main() {
	listen := flag.String("listen", "127.0.0.1:9275", "listen address")
	upstream := flag.String("upstream", "", "upstream host:port")
	scheme := flag.String("scheme", "auto", "auto|https|http")
	host := flag.String("host", "", "Host rewrite (empty=upstream, -=keep original)")
	name := flag.String("name", "", "mapping name for logs")
	proto := flag.String("proto", "tcp", "tcp (HTTP reverse proxy) | udp (raw datagram forwarding)")
	fallback := flag.String("fallback", "", "UDP: fallback upstream IP when resolution fails")
	udpTimeout := flag.Duration("udp-timeout", 120*time.Second, "UDP session idle timeout")
	flag.Parse()
	if *upstream == "" {
		log.Fatal("rev-proxy: -upstream required")
	}
	if *proto == "udp" {
		log.SetPrefix("rev-proxy[" + *name + "] ")
		log.SetFlags(log.LstdFlags)
		log.Fatal(runUDP(*listen, *upstream, *fallback, *udpTimeout))
	}
	if *scheme != "auto" && *scheme != "https" && *scheme != "http" {
		*scheme = "auto"
	}
	log.SetPrefix("rev-proxy[" + *name + "] ")
	log.SetFlags(log.LstdFlags)

	uhost, _, err := net.SplitHostPort(*upstream)
	if err != nil {
		uhost = *upstream
	}
	picker := &schemePicker{upstream: *upstream, host: uhost, mode: *scheme}
	if *scheme == "auto" {
		// Background re-probe keeps the cached scheme fresh without adding
		// probe latency (a TLS probe against plain HTTP hangs seconds).
		go func() {
			for {
				picker.refresh()
				time.Sleep(10 * time.Second)
			}
		}()
	}

	dialer := &net.Dialer{Timeout: 5 * time.Second}
	transport := &fallbackTransport{
		picker: picker,
		https: &http.Transport{
			DialContext:         dialer.DialContext,
			TLSClientConfig:     picker.tlsConfig(),
			TLSHandshakeTimeout: 5 * time.Second,
			ForceAttemptHTTP2:   false,
		},
		http: &http.Transport{
			DialContext: dialer.DialContext,
		},
	}

	proxy := &httputil.ReverseProxy{
		Transport:     transport,
		FlushInterval: -1, // stream SSE immediately
		Rewrite: func(r *httputil.ProxyRequest) {
			r.Out.URL.Scheme = "http" // real scheme picked by transport
			r.Out.URL.Host = *upstream
			switch *host {
			case "":
				r.Out.Host = *upstream
			case "-":
				// keep original Host
			default:
				r.Out.Host = *host
			}
			// Tolerate a Serve path prefix equal to the mapping name.
			if *name != "" {
				r.Out.URL.Path = strings.TrimPrefix(r.Out.URL.Path, "/"+*name)
				if r.Out.URL.Path == "" {
					r.Out.URL.Path = "/"
				}
			}
		},
		ErrorHandler: func(w http.ResponseWriter, req *http.Request, err error) {
			log.Printf("upstream error: %v", err)
			http.Error(w, `{"error":"upstream unreachable"}`, http.StatusBadGateway)
		},
	}
	srv := &http.Server{
		Addr:              *listen,
		Handler:           proxy,
		ReadHeaderTimeout: 15 * time.Second,
	}
	log.Printf("rev-proxy %s -> %s scheme=%s host=%q", *listen, *upstream, *scheme, *host)
	log.Fatal(srv.ListenAndServe())
}
