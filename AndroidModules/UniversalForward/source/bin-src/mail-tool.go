// mail-tool: SMTP sender + IMAP checker in one binary (subcommands:
// "smtp" and "imap"), merged to halve module size. Bodies/flags as before.
package main

import (
	"bufio"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"encoding/base64"
	"flag"
	"fmt"
	"io"
	"mime/quotedprintable"
	"net"
	"net/smtp"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

func resolveDoH(host string) (string, error) {
	// AliDNS first (reachable from CN networks), Google as fallback.
	servers := []struct{ ip, sni string }{
		{"223.5.5.5", "dns.alidns.com"},
		{"8.8.8.8", "dns.google"},
		{"1.1.1.1", "cloudflare-dns.com"},
	}
	var lastErr error
	for _, srv := range servers {
		ip, err := dohQuery(srv.ip, srv.sni, host)
		if err == nil {
			return ip, nil
		}
		lastErr = err
	}
	return "", lastErr
}

func dohQuery(serverIP, sni, host string) (string, error) {
	conn, err := tls.DialWithDialer(&net.Dialer{Timeout: 3 * time.Second}, "tcp", serverIP+":443", &tls.Config{ServerName: sni})
	if err != nil {
		return "", err
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(12 * time.Second))
	fmt.Fprintf(conn, "GET /resolve?name=%s&type=A HTTP/1.1\r\nHost: %s\r\nAccept: application/dns-json\r\nConnection: close\r\n\r\n", host, sni)
	raw, err := io.ReadAll(io.LimitReader(conn, 1<<20))
	if err != nil {
		return "", err
	}
	parts := strings.SplitN(string(raw), "\r\n\r\n", 2)
	if len(parts) < 2 {
		return "", fmt.Errorf("bad DoH response")
	}
	body := parts[1]
	if strings.Contains(strings.ToLower(parts[0]), "transfer-encoding: chunked") {
		body = dechunk(body)
	}
	for _, m := range regexp.MustCompile(`\{[^{}]*\}`).FindAllString(body, -1) {
		if !regexp.MustCompile(`"type"\s*:\s*1\b`).MatchString(m) {
			continue
		}
		d := regexp.MustCompile(`"data"\s*:\s*"([^"]+)"`).FindStringSubmatch(m)
		if d != nil && net.ParseIP(d[1]) != nil {
			return d[1], nil
		}
	}
	return "", fmt.Errorf("no A record for %s", host)
}

func dechunk(s string) string {
	var b strings.Builder
	for {
		i := strings.Index(s, "\r\n")
		if i < 0 {
			break
		}
		n, err := strconv.ParseInt(strings.TrimSpace(strings.SplitN(s[:i], ";", 2)[0]), 16, 64)
		if err != nil || n == 0 {
			break
		}
		s = s[i+2:]
		if int64(len(s)) < n {
			b.WriteString(s)
			break
		}
		b.WriteString(s[:n])
		s = s[n:]
		s = strings.TrimPrefix(s, "\r\n")
	}
	return b.String()
}

// ---------- shared validation ----------

func hasCRLF(s string) bool { return strings.ContainsAny(s, "\r\n\x00") }

// validHost rejects anything that could smuggle into the DoH request line,
// TLS SNI or a protocol command. Allows hostnames, IPv4, bracketed/bare IPv6.
func validHost(host string) bool {
	if host == "" || len(host) > 253 {
		return false
	}
	for _, r := range host {
		switch {
		case r >= 'a' && r <= 'z', r >= 'A' && r <= 'Z', r >= '0' && r <= '9':
		case r == '.' || r == '-' || r == '_' || r == ':' || r == '[' || r == ']':
		default:
			return false
		}
	}
	return true
}

func validPort(port string) bool {
	n, err := strconv.Atoi(port)
	return err == nil && n >= 1 && n <= 65535
}

// resolvePass: explicit -pass wins; otherwise MAIL_TOOL_PASS env (keeps the
// password out of argv/ps). -pass remains supported for existing callers.
func resolvePass(fs *flag.FlagSet, pass string) string {
	explicit := false
	fs.Visit(func(f *flag.Flag) {
		if f.Name == "pass" {
			explicit = true
		}
	})
	if !explicit {
		if env, ok := os.LookupEnv("MAIL_TOOL_PASS"); ok {
			return env
		}
	}
	return pass
}

// bufferedConn preserves bytes bufio read past the CONNECT response headers.
type bufferedConn struct {
	net.Conn
	r *bufio.Reader
}

func (c *bufferedConn) Read(p []byte) (int, error) { return c.r.Read(p) }

// dialViaProxy tunnels through the local mihomo mixed port (HTTP CONNECT,
// hostname form). Root pure-IP dials are refused by BOX TUN/REDIRECT, while
// the proxy path works. MAIL_TOOL_PROXY overrides, "off" disables.
func dialViaProxy(host, port string) (net.Conn, error) {
	proxy := os.Getenv("MAIL_TOOL_PROXY")
	if proxy == "" {
		proxy = "127.0.0.1:7890"
	}
	if proxy == "off" {
		return nil, fmt.Errorf("proxy disabled")
	}
	d := &net.Dialer{Timeout: 3 * time.Second}
	conn, err := d.Dial("tcp", proxy)
	if err != nil {
		return nil, err
	}
	target := net.JoinHostPort(host, port)
	conn.SetDeadline(time.Now().Add(8 * time.Second))
	if _, err := fmt.Fprintf(conn, "CONNECT %s HTTP/1.1\r\nHost: %s\r\n\r\n", target, target); err != nil {
		conn.Close()
		return nil, err
	}
	r := bufio.NewReader(conn)
	status, err := r.ReadString('\n')
	if err != nil {
		conn.Close()
		return nil, err
	}
	if !strings.Contains(status, " 200") {
		conn.Close()
		return nil, fmt.Errorf("proxy CONNECT: %s", strings.TrimSpace(status))
	}
	for {
		line, err := r.ReadString('\n')
		if err != nil {
			conn.Close()
			return nil, err
		}
		if line == "\r\n" || line == "\n" {
			break
		}
	}
	conn.SetDeadline(time.Time{})
	return &bufferedConn{Conn: conn, r: r}, nil
}

// Route memory: remember per host whether direct or proxy last worked, so
// domestic mail goes direct and Gmail goes via proxy without a timeout wait
// on every connection. Shared file with common.sh/gwcloud.sh.
func routeFile() string {
	if p := os.Getenv("MAIL_TOOL_ROUTE_FILE"); p != "" {
		return p
	}
	return "/data/adb/universal_forward/state/route-memory.conf"
}

func routeGet(host string) string {
	data, err := os.ReadFile(routeFile())
	if err != nil {
		return ""
	}
	for _, line := range strings.Split(string(data), "\n") {
		if k, v, ok := strings.Cut(strings.TrimSpace(line), "="); ok && k == host {
			if v == "direct" || v == "proxy" {
				return v
			}
		}
	}
	return ""
}

func routeSet(host, route string) {
	path := routeFile()
	var lines []string
	if data, err := os.ReadFile(path); err == nil {
		for _, line := range strings.Split(string(data), "\n") {
			line = strings.TrimSpace(line)
			if line == "" {
				continue
			}
			if k, _, ok := strings.Cut(line, "="); ok && k == host {
				continue
			}
			lines = append(lines, line)
		}
	}
	lines = append(lines, host+"="+route)
	tmp := path + ".tmp"
	if os.WriteFile(tmp, []byte(strings.Join(lines, "\n")+"\n"), 0600) == nil {
		os.Rename(tmp, path)
	}
}

// guessProxyFirst: known foreign mail domains go via proxy first, known
// domestic domains direct first; unknown defaults to a short direct try.
func guessProxyFirst(host string) bool {
	h := strings.ToLower(host)
	foreign := []string{"gmail.", "google.", "outlook.", "hotmail.", "live.", "yahoo.", "icloud.", "me.com", "proton.", "protonmail.", "aol.", "zoho.", "gmx.", "mail.com", "yandex.", "fastmail."}
	for _, s := range foreign {
		if strings.Contains(h, s) {
			return true
		}
	}
	return false
}

func dialDirect(host, port string, timeout time.Duration) (net.Conn, error) {
	d := &net.Dialer{Timeout: timeout}
	return d.Dial("tcp", net.JoinHostPort(host, port))
}

// dialRaw: remembered route first; on failure switch fast (short timeouts).
// Unknown host tries direct briefly, then proxy, then DoH/IP direct last.
func dialRaw(host, port string) (net.Conn, error) {
	order := []string{"direct", "proxy"}
	switch routeGet(host) {
	case "proxy":
		order = []string{"proxy", "direct"}
	case "direct":
		// remembered direct
	default:
		// No memory yet: guess by known mail domain, then learn from result.
		if guessProxyFirst(host) {
			order = []string{"proxy", "direct"}
		}
	}
	var lastErr error
	for _, route := range order {
		var conn net.Conn
		var err error
		if route == "proxy" {
			conn, err = dialViaProxy(host, port)
		} else {
			conn, err = dialDirect(host, port, 2*time.Second)
		}
		if err == nil {
			routeSet(host, route)
			return conn, nil
		}
		lastErr = err
	}
	if net.ParseIP(host) == nil {
		if ip, err := resolveDoH(host); err == nil {
			if conn, err := dialDirect(ip, port, 8*time.Second); err == nil {
				routeSet(host, "direct")
				return conn, nil
			} else {
				lastErr = err
			}
		}
	}
	return nil, lastErr
}

func dialTLS(host, port string) (net.Conn, error) {
	raw, err := dialRaw(host, port)
	if err != nil {
		return nil, err
	}
	raw.SetDeadline(time.Now().Add(8 * time.Second))
	conn := tls.Client(raw, &tls.Config{ServerName: host})
	if err := conn.Handshake(); err != nil {
		raw.Close()
		return nil, err
	}
	return conn, nil
}

func dialSMTP(host, port string) (*smtp.Client, error) {
	var conn net.Conn
	var err error
	if port == "465" {
		conn, err = dialTLS(host, port)
		if err != nil {
			return nil, err
		}
		conn.SetDeadline(time.Now().Add(30 * time.Second))
		return smtp.NewClient(conn, host)
	}
	conn, err = dialRaw(host, port)
	if err != nil {
		return nil, err
	}
	conn.SetDeadline(time.Now().Add(30 * time.Second))
	c, err := smtp.NewClient(conn, host)
	if err != nil {
		conn.Close()
		return nil, err
	}
	// Non-465 must STARTTLS before AUTH: no advertisement or a failed
	// handshake is fatal, the password is never sent in plaintext.
	if err := c.Hello("localhost"); err != nil {
		conn.Close()
		return nil, fmt.Errorf("ehlo: %w", err)
	}
	if ok, _ := c.Extension("STARTTLS"); !ok {
		conn.Close()
		return nil, fmt.Errorf("server does not advertise STARTTLS on port %s, refusing plaintext login", port)
	}
	if err := c.StartTLS(&tls.Config{ServerName: host}); err != nil {
		conn.Close()
		return nil, fmt.Errorf("starttls: %w", err)
	}
	return c, nil
}

type attachList []string

func (a *attachList) String() string { return strings.Join(*a, ",") }
func (a *attachList) Set(v string) error {
	*a = append(*a, v)
	return nil
}

func smtpMain(args []string) {
	fs := flag.NewFlagSet("smtp", flag.ExitOnError)
	host := fs.String("host", "", "SMTP server")
	port := fs.String("port", "465", "SMTP port")
	user := fs.String("user", "", "login user")
	pass := fs.String("pass", "", "password / auth code")
	from := fs.String("from", "", "from address")
	to := fs.String("to", "", "to address")
	subject := fs.String("subject", "短信转发", "subject")
	var attaches attachList
	fs.Var(&attaches, "attach", "attachment file (repeatable)")
	fs.Parse(args)
	*pass = resolvePass(fs, *pass)
	if *host == "" || *user == "" || *from == "" || *to == "" {
		fmt.Fprintln(os.Stderr, "missing required flags")
		os.Exit(2)
	}
	if !validHost(*host) || !validPort(*port) ||
		hasCRLF(*user) || hasCRLF(*from) || hasCRLF(*to) ||
		strings.ContainsAny(*from, " <>") || strings.ContainsAny(*to, " <>") {
		fmt.Fprintln(os.Stderr, "invalid host/port/address")
		os.Exit(2)
	}
	body, err := io.ReadAll(io.LimitReader(os.Stdin, (1<<20)+1))
	if err != nil || len(body) > 1<<20 {
		fmt.Fprintln(os.Stderr, "body too large or unreadable")
		os.Exit(2)
	}
	c, err := dialSMTP(*host, *port)
	if err != nil {
		fmt.Fprintln(os.Stderr, "connect:", err)
		os.Exit(1)
	}
	defer c.Close()
	if err := c.Auth(smtp.PlainAuth("", *user, *pass, *host)); err != nil {
		fmt.Fprintln(os.Stderr, "auth:", err)
		os.Exit(1)
	}
	if err := c.Mail(*from); err != nil {
		fmt.Fprintln(os.Stderr, "mail from:", err)
		os.Exit(1)
	}
	if err := c.Rcpt(*to); err != nil {
		fmt.Fprintln(os.Stderr, "rcpt:", err)
		os.Exit(1)
	}
	w, err := c.Data()
	if err != nil {
		fmt.Fprintln(os.Stderr, "data:", err)
		os.Exit(1)
	}
	encSubject := "=?UTF-8?B?" + base64.StdEncoding.EncodeToString([]byte(*subject)) + "?="
	head := "From: " + *from + "\r\nTo: " + *to + "\r\nSubject: " + encSubject +
		"\r\nDate: " + time.Now().Format(time.RFC1123Z) + "\r\nMIME-Version: 1.0\r\n"
	textPart := strings.ReplaceAll(strings.ReplaceAll(string(body), "\r\n", "\n"), "\n", "\r\n") + "\r\n"
	var msg string
	if len(attaches) == 0 {
		msg = head + "Content-Type: text/plain; charset=UTF-8\r\n\r\n" + textPart
	} else {
		boundary := fmt.Sprintf("gf-boundary-%d", time.Now().UnixNano())
		var b strings.Builder
		b.WriteString(head + "Content-Type: multipart/mixed; boundary=\"" + boundary + "\"\r\n\r\n")
		b.WriteString("--" + boundary + "\r\nContent-Type: text/plain; charset=UTF-8\r\n\r\n" + textPart)
		for _, path := range attaches {
			data, err := os.ReadFile(path)
			if err != nil {
				fmt.Fprintln(os.Stderr, "attach:", err)
				os.Exit(1)
			}
			name := filepath.Base(path)
			ctype := "application/octet-stream"
			if strings.HasSuffix(strings.ToLower(name), ".jpg") || strings.HasSuffix(strings.ToLower(name), ".jpeg") {
				ctype = "image/jpeg"
			}
			b.WriteString("--" + boundary + "\r\nContent-Type: " + ctype + "; name=\"" + name + "\"\r\n" +
				"Content-Disposition: attachment; filename=\"" + name + "\"\r\n" +
				"Content-Transfer-Encoding: base64\r\n\r\n")
			enc := base64.StdEncoding.EncodeToString(data)
			for len(enc) > 76 {
				b.WriteString(enc[:76] + "\r\n")
				enc = enc[76:]
			}
			b.WriteString(enc + "\r\n")
		}
		b.WriteString("--" + boundary + "--\r\n")
		msg = b.String()
	}
	if _, err := w.Write([]byte(msg)); err != nil {
		fmt.Fprintln(os.Stderr, "write:", err)
		os.Exit(1)
	}
	if err := w.Close(); err != nil {
		fmt.Fprintln(os.Stderr, "close:", err)
		os.Exit(1)
	}
	c.Quit()
	fmt.Println("sent")
}

// ---------- IMAP client ----------

type imapClient struct {
	conn net.Conn
	r    *bufio.Reader
	tag  int
	host string
}

func dialIMAP(host, port string) (*imapClient, error) {
	var conn net.Conn
	var err error
	if port == "993" {
		conn, err = dialTLS(host, port)
	} else {
		conn, err = dialRaw(host, port)
	}
	if err != nil {
		return nil, err
	}
	conn.SetDeadline(time.Now().Add(45 * time.Second))
	c := &imapClient{conn: conn, r: bufio.NewReader(conn), host: host}
	greet, err := c.readLine()
	if err != nil {
		conn.Close()
		return nil, err
	}
	if !strings.HasPrefix(greet, "* OK") && !strings.HasPrefix(greet, "* PREAUTH") {
		conn.Close()
		return nil, fmt.Errorf("bad greeting: %s", strings.TrimSpace(greet))
	}
	if port != "993" {
		// Non-993 must STARTTLS before LOGIN: CAPABILITY must succeed and
		// advertise STARTTLS, and the handshake must succeed. Any failure
		// is fatal; the password is never sent in plaintext.
		lines, _, err := c.cmd("CAPABILITY")
		if err != nil {
			conn.Close()
			return nil, fmt.Errorf("capability before starttls: %w", err)
		}
		advertised := false
		for _, l := range lines {
			for _, f := range strings.Fields(l) {
				if strings.EqualFold(f, "STARTTLS") {
					advertised = true
				}
			}
		}
		if !advertised {
			conn.Close()
			return nil, fmt.Errorf("server does not advertise STARTTLS on port %s, refusing plaintext login", port)
		}
		if _, _, err := c.cmd("STARTTLS"); err != nil {
			conn.Close()
			return nil, fmt.Errorf("starttls refused: %w", err)
		}
		tconn := tls.Client(conn, &tls.Config{ServerName: host})
		if err := tconn.Handshake(); err != nil {
			conn.Close()
			return nil, fmt.Errorf("starttls: %w", err)
		}
		tconn.SetDeadline(time.Now().Add(45 * time.Second))
		c.conn = tconn
		c.r = bufio.NewReader(tconn)
	}
	return c, nil
}

// Bounds against a hostile/broken server exhausting memory.
const (
	maxLineBytes    = 64 << 10 // one IMAP response line
	maxLiteralBytes = 8 << 20  // one literal block (FETCH asks for 16KiB)
	maxCmdLines     = 10000    // untagged lines per command
	maxCmdLiterals  = 16 << 20 // total literal bytes per command
)

func (c *imapClient) readLine() (string, error) {
	var buf []byte
	for {
		frag, err := c.r.ReadSlice('\n')
		buf = append(buf, frag...)
		if len(buf) > maxLineBytes {
			return "", fmt.Errorf("imap line exceeds %d bytes", maxLineBytes)
		}
		if err == bufio.ErrBufferFull {
			continue
		}
		if err != nil {
			return string(buf), err
		}
		return string(buf), nil
	}
}

var literalRe = regexp.MustCompile(`\{(\d+)\}\r?\n$`)

// cmd sends a tagged command, returns untagged lines and literal blocks
// (in order), error if tagged result is not OK.
func (c *imapClient) cmd(format string, args ...interface{}) ([]string, []string, error) {
	c.conn.SetDeadline(time.Now().Add(45 * time.Second))
	c.tag++
	tag := fmt.Sprintf("a%03d", c.tag)
	line := tag + " " + fmt.Sprintf(format, args...) + "\r\n"
	if _, err := io.WriteString(c.conn, line); err != nil {
		return nil, nil, err
	}
	var lines, literals []string
	literalTotal := 0
	for {
		if len(lines) > maxCmdLines {
			return lines, literals, fmt.Errorf("too many response lines")
		}
		l, err := c.readLine()
		if err != nil {
			return lines, literals, err
		}
		if m := literalRe.FindStringSubmatch(l); m != nil {
			n, perr := strconv.ParseInt(m[1], 10, 64)
			if perr != nil || n < 0 || n > maxLiteralBytes {
				return lines, literals, fmt.Errorf("literal size %s exceeds limit %d", m[1], maxLiteralBytes)
			}
			literalTotal += int(n)
			if literalTotal > maxCmdLiterals {
				return lines, literals, fmt.Errorf("literal total exceeds limit %d", maxCmdLiterals)
			}
			buf := make([]byte, n)
			if _, err := io.ReadFull(c.r, buf); err != nil {
				return lines, literals, err
			}
			literals = append(literals, string(buf))
			lines = append(lines, strings.TrimRight(l, "\r\n"))
			continue
		}
		trim := strings.TrimRight(l, "\r\n")
		if strings.HasPrefix(trim, tag+" ") {
			rest := strings.TrimSpace(trim[len(tag):])
			if strings.HasPrefix(rest, "OK") {
				return lines, literals, nil
			}
			return lines, literals, fmt.Errorf("%s", rest)
		}
		lines = append(lines, trim)
	}
}

// quote renders an IMAP quoted string; CR/LF/NUL are rejected outright so a
// credential can never inject a second IMAP command.
func quote(s string) (string, error) {
	if hasCRLF(s) {
		return "", fmt.Errorf("value contains CR/LF")
	}
	s = strings.ReplaceAll(s, `\`, `\\`)
	s = strings.ReplaceAll(s, `"`, `\"`)
	return `"` + s + `"`, nil
}

// ---------- MIME decoding ----------

var encWordRe = regexp.MustCompile(`=\?([^?]+)\?([BbQq])\?([^?]*)\?=`)

func decodeWords(s string) string {
	// Adjacent encoded-words separated by whitespace join without space.
	s = regexp.MustCompile(`(\?=)[ \t]+(=\?)`).ReplaceAllString(s, "$1$2")
	return encWordRe.ReplaceAllStringFunc(s, func(m string) string {
		p := encWordRe.FindStringSubmatch(m)
		var raw []byte
		var err error
		if p[2] == "B" || p[2] == "b" {
			raw, err = base64.StdEncoding.DecodeString(p[3])
		} else {
			raw, err = io.ReadAll(quotedprintable.NewReader(strings.NewReader(strings.ReplaceAll(p[3], "_", " "))))
		}
		if err != nil {
			return m
		}
		return bytesToUTF8(raw, p[1])
	})
}

func bytesToUTF8(raw []byte, charset string) string {
	// UTF-8 / ASCII pass through; GBK/GB18030 best-effort (stdlib has no
	// GBK table, keep valid UTF-8 runs, drop invalid bytes).
	if utf8.Valid(raw) {
		return string(raw)
	}
	var b strings.Builder
	for len(raw) > 0 {
		r, size := utf8.DecodeRune(raw)
		if r == utf8.RuneError && size == 1 {
			raw = raw[1:]
			continue
		}
		b.WriteRune(r)
		raw = raw[size:]
	}
	return b.String()
}

func parseHeaders(raw string) (map[string]string, string) {
	head, body := raw, ""
	if i := strings.Index(raw, "\r\n\r\n"); i >= 0 {
		head, body = raw[:i], raw[i+4:]
	} else if i := strings.Index(raw, "\n\n"); i >= 0 {
		head, body = raw[:i], raw[i+2:]
	}
	head = strings.ReplaceAll(head, "\r\n", "\n")
	head = regexp.MustCompile(`\n[ \t]+`).ReplaceAllString(head, " ")
	h := map[string]string{}
	for _, l := range strings.Split(head, "\n") {
		if i := strings.Index(l, ":"); i > 0 {
			k := strings.ToLower(strings.TrimSpace(l[:i]))
			if _, dup := h[k]; !dup {
				h[k] = strings.TrimSpace(l[i+1:])
			}
		}
	}
	return h, body
}

func decodeBody(body, cte, charset string) string {
	var raw []byte
	switch strings.ToLower(strings.TrimSpace(cte)) {
	case "base64":
		clean := regexp.MustCompile(`[^A-Za-z0-9+/=]`).ReplaceAllString(body, "")
		raw, _ = base64.StdEncoding.DecodeString(clean)
		if raw == nil {
			raw = []byte(body)
		}
	case "quoted-printable":
		raw, _ = io.ReadAll(quotedprintable.NewReader(strings.NewReader(body)))
	default:
		raw = []byte(body)
	}
	return bytesToUTF8(raw, charset)
}

func paramOf(ct, key string) string {
	re := regexp.MustCompile(`(?i)` + key + `\s*=\s*"?([^";]+)"?`)
	if m := re.FindStringSubmatch(ct); m != nil {
		return strings.TrimSpace(m[1])
	}
	return ""
}

func snippetOf(raw string) string {
	h, body := parseHeaders(raw)
	ct := strings.ToLower(h["content-type"])
	text := ""
	if strings.HasPrefix(ct, "multipart/") {
		boundary := paramOf(h["content-type"], "boundary")
		if boundary != "" {
			parts := strings.Split(body, "--"+boundary)
			var htmlPart string
			// parts[0] is the preamble before the first boundary (usually
			// empty); it has no headers, so it must not be taken as the
			// text/plain body.
			for _, p := range parts[1:] {
				ph, pb := parseHeaders(strings.TrimLeft(p, "\r\n"))
				pct := strings.ToLower(ph["content-type"])
				if strings.HasPrefix(pct, "multipart/") {
					if s := snippetOf(strings.TrimLeft(p, "\r\n")); s != "" {
						text = s
						break
					}
					continue
				}
				if strings.HasPrefix(pct, "text/plain") {
					if t := decodeBody(pb, ph["content-transfer-encoding"], paramOf(ph["content-type"], "charset")); strings.TrimSpace(t) != "" {
						text = t
						break
					}
				}
				if strings.HasPrefix(pct, "text/html") && htmlPart == "" {
					htmlPart = decodeBody(pb, ph["content-transfer-encoding"], paramOf(ph["content-type"], "charset"))
				}
			}
			if text == "" {
				text = htmlPart
			}
		}
	} else {
		text = decodeBody(body, h["content-transfer-encoding"], paramOf(h["content-type"], "charset"))
	}
	if strings.Contains(text, "<") && strings.Contains(text, ">") {
		text = regexp.MustCompile(`(?is)<(script|style)[^>]*>.*?</(script|style)>`).ReplaceAllString(text, " ")
		text = regexp.MustCompile(`<[^>]+>`).ReplaceAllString(text, " ")
	}
	text = strings.ReplaceAll(text, "&nbsp;", " ")
	text = regexp.MustCompile(`\s+`).ReplaceAllString(text, " ")
	text = strings.TrimSpace(text)
	r := []rune(text)
	if len(r) > 200 {
		text = string(r[:200]) + "…"
	}
	return text
}

// ---------- backup encryption: AES-256-GCM + PBKDF2-HMAC-SHA256 ----------
// Format: "GWENC1" + salt(16) + nonce(12) + ciphertext. Password via env
// GW_CRYPTO_PASS so it never appears in argv/ps.
func pbkdf2SHA256(pass, salt []byte, iter, keyLen int) []byte {
	var dk []byte
	for block := 1; len(dk) < keyLen; block++ {
		mac := hmac.New(sha256.New, pass)
		mac.Write(salt)
		mac.Write([]byte{byte(block >> 24), byte(block >> 16), byte(block >> 8), byte(block)})
		u := mac.Sum(nil)
		t := make([]byte, len(u))
		copy(t, u)
		for i := 1; i < iter; i++ {
			mac = hmac.New(sha256.New, pass)
			mac.Write(u)
			u = mac.Sum(nil)
			for j := range t {
				t[j] ^= u[j]
			}
		}
		dk = append(dk, t...)
	}
	return dk[:keyLen]
}
// barkEncMain: Bark 推送加密（官方协议）：整包 JSON 明文经 stdin 传入，
// 密钥走环境变量 BARK_ENC_KEY（16/24/32 字节对应 AES128/192/256，不进 argv），
// 方式走 BARK_ENC_MODE=gcm|cbc|ecb（默认 gcm），PKCS7 填充（GCM 不填充）。
// IV 随机 ASCII（GCM 12 字符/CBC 16 字符，Bark App 里随便填对应位数，解密用请求带过去的 iv），
// 输出 "<iv>\t<base64密文>"，ECB 无 IV 时 iv 输出 "-"。
func barkEncMain() {
	key := os.Getenv("BARK_ENC_KEY")
	switch len(key) {
	case 16, 24, 32:
	default:
		fmt.Fprintln(os.Stderr, "bad key length")
		os.Exit(2)
	}
	mode := strings.ToLower(os.Getenv("BARK_ENC_MODE"))
	if mode == "" {
		mode = "gcm"
	}
	plain, err := io.ReadAll(io.LimitReader(os.Stdin, 1<<20))
	if err != nil || len(plain) == 0 {
		fmt.Fprintln(os.Stderr, "empty plaintext")
		os.Exit(2)
	}
	block, err := aes.NewCipher([]byte(key))
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	const ivChars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
	randIV := func(n int) []byte {
		raw := make([]byte, n)
		if _, err := rand.Read(raw); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		iv := make([]byte, n)
		for i, b := range raw {
			iv[i] = ivChars[int(b)%len(ivChars)]
		}
		return iv
	}
	pad := func(b []byte) []byte {
		n := aes.BlockSize - len(b)%aes.BlockSize
		for i := 0; i < n; i++ {
			b = append(b, byte(n))
		}
		return b
	}
	var iv []byte
	var ct []byte
	switch mode {
	case "gcm":
		iv = randIV(12)
		gcm, err := cipher.NewGCM(block)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		ct = gcm.Seal(nil, iv, plain, nil)
	case "cbc":
		iv = randIV(16)
		padded := pad(append([]byte{}, plain...))
		ct = make([]byte, len(padded))
		cipher.NewCBCEncrypter(block, iv).CryptBlocks(ct, padded)
	case "ecb":
		iv = []byte("-")
		padded := pad(append([]byte{}, plain...))
		ct = make([]byte, len(padded))
		for i := 0; i < len(padded); i += aes.BlockSize {
			block.Encrypt(ct[i:i+aes.BlockSize], padded[i:i+aes.BlockSize])
		}
	default:
		fmt.Fprintln(os.Stderr, "bad mode")
		os.Exit(2)
	}
	fmt.Printf("%s\t%s\n", iv, base64.StdEncoding.EncodeToString(ct))
}
func cryptoMain(args []string) {
	if len(args) != 3 || (args[0] != "enc" && args[0] != "dec") {
		fmt.Fprintln(os.Stderr, "usage: mail-tool crypto enc|dec <in> <out> (pass in GW_CRYPTO_PASS)")
		os.Exit(2)
	}
	pass := os.Getenv("GW_CRYPTO_PASS")
	if pass == "" {
		fmt.Fprintln(os.Stderr, "empty password")
		os.Exit(2)
	}
	raw, err := os.ReadFile(args[1])
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	var out []byte
	if args[0] == "enc" {
		salt := make([]byte, 16)
		nonce := make([]byte, 12)
		if _, err := rand.Read(salt); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		if _, err := rand.Read(nonce); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		key := pbkdf2SHA256([]byte(pass), salt, 200000, 32)
		block, _ := aes.NewCipher(key)
		gcm, _ := cipher.NewGCM(block)
		out = append([]byte("GWENC1"), salt...)
		out = append(out, nonce...)
		out = gcm.Seal(out, nonce, raw, nil)
	} else {
		if len(raw) < 6+16+12+16 || string(raw[:6]) != "GWENC1" {
			fmt.Fprintln(os.Stderr, "bad format")
			os.Exit(3)
		}
		salt, nonce, ct := raw[6:22], raw[22:34], raw[34:]
		key := pbkdf2SHA256([]byte(pass), salt, 200000, 32)
		block, _ := aes.NewCipher(key)
		gcm, _ := cipher.NewGCM(block)
		plain, err := gcm.Open(nil, nonce, ct, nil)
		if err != nil {
			fmt.Fprintln(os.Stderr, "decrypt failed: wrong password or corrupted")
			os.Exit(3)
		}
		out = plain
	}
	tmp := args[2] + ".tmp"
	if err := os.WriteFile(tmp, out, 0600); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	if err := os.Rename(tmp, args[2]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	fmt.Println("ok")
}

// ---------- main ----------

// ---------- IMAP UIDVALIDITY state (-state) ----------
// State file format written by this tool: "<uidvalidity>:<lastuid>\n".
// The parser also accepts the two numbers on separate lines. Semantics:
//   - missing/empty file: first use; record current validity with the
//     caller's -last baseline and proceed normally.
//   - validity unchanged: proceed; baseline is -last if explicitly given,
//     otherwise the lastuid stored in the state file.
//   - validity changed (or state malformed): rewrite state as
//     newValidity:currentMaxUID, print __UIDVALIDITY_CHANGED__, output no
//     mail. The caller must reset its own baseline to the stored lastuid.
//   - -init always re-baselines state to validity:currentMaxUID and prints
//     the numeric max UID (no marker).
//
// Normal fetches do not advance the stored lastuid; the caller owns the
// baseline so a failed push can be retried.
type imapState struct {
	validity  int64
	lastUID   int64
	exists    bool
	malformed bool
}

func readIMAPState(path string) (imapState, error) {
	data, err := os.ReadFile(path)
	if os.IsNotExist(err) {
		return imapState{}, nil
	}
	if err != nil {
		return imapState{}, err
	}
	s := strings.TrimSpace(string(data))
	if s == "" {
		return imapState{}, nil
	}
	fields := strings.FieldsFunc(s, func(r rune) bool {
		return r == ':' || r == '\n' || r == '\r' || r == '\t' || r == ' '
	})
	if len(fields) != 2 {
		return imapState{exists: true, malformed: true}, nil
	}
	v, err1 := strconv.ParseInt(fields[0], 10, 64)
	l, err2 := strconv.ParseInt(fields[1], 10, 64)
	if err1 != nil || err2 != nil || v <= 0 || l < 0 {
		return imapState{exists: true, malformed: true}, nil
	}
	return imapState{validity: v, lastUID: l, exists: true}, nil
}

func writeIMAPState(path string, validity, lastUID int64) error {
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, []byte(fmt.Sprintf("%d:%d\n", validity, lastUID)), 0600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

func (c *imapClient) searchUIDs(criteria string) ([]int64, error) {
	lines, _, err := c.cmd("%s", criteria)
	if err != nil {
		return nil, err
	}
	var uids []int64
	for _, l := range lines {
		if strings.HasPrefix(l, "* SEARCH") {
			for _, f := range strings.Fields(l)[2:] {
				if n, err := strconv.ParseInt(f, 10, 64); err == nil {
					uids = append(uids, n)
				}
			}
		}
	}
	sort.Slice(uids, func(i, j int) bool { return uids[i] < uids[j] })
	return uids, nil
}

// currentMaxUID is the baseline for a fresh/changed mailbox: UIDNEXT-1 when
// the server provides it, else the largest UID from SEARCH ALL.
func (c *imapClient) currentMaxUID(uidnext int64) (int64, error) {
	if uidnext > 0 {
		return uidnext - 1, nil
	}
	uids, err := c.searchUIDs("UID SEARCH ALL")
	if err != nil {
		return 0, err
	}
	if len(uids) == 0 {
		return 0, nil
	}
	return uids[len(uids)-1], nil
}

func decodeUTF7Name(s string) string {
	// IMAP modified UTF-7: &...- is base64 UTF-16BE with , for /
	var out strings.Builder
	for len(s) > 0 {
		i := strings.Index(s, "&")
		if i < 0 {
			out.WriteString(s)
			break
		}
		out.WriteString(s[:i])
		s = s[i+1:]
		if strings.HasPrefix(s, "-") {
			out.WriteString("&")
			s = s[1:]
			continue
		}
		j := strings.Index(s, "-")
		if j < 0 {
			out.WriteString("&" + s)
			break
		}
		raw, err := base64.StdEncoding.DecodeString(strings.ReplaceAll(s[:j], ",", "/") + strings.Repeat("=", (4-len(s[:j])%4)%4))
		if err != nil {
			out.WriteString("&" + s[:j] + "-")
		} else {
			for k := 0; k+1 < len(raw); k += 2 {
				out.WriteRune(rune(raw[k])<<8 | rune(raw[k+1]))
			}
		}
		s = s[j+1:]
	}
	return out.String()
}
func findTrashFolder(c *imapClient) string {
	lines, _, err := c.cmd(`LIST "" "*"`)
	if err != nil {
		return ""
	}
	var fallback string
	for _, l := range lines {
		if !strings.HasPrefix(l, "* LIST ") {
			continue
		}
		// last quoted string is folder name; flags are first parens
		name := ""
		if idx := strings.LastIndex(l, `"`); idx > 0 {
			if start := strings.LastIndex(l[:idx], `"`); start >= 0 {
				name = l[start+1 : idx]
			}
		}
		if name == "" {
			f := strings.Fields(l)
			name = f[len(f)-1]
		}
		name = strings.ReplaceAll(strings.ReplaceAll(name, `\"`, `"`), `\\`, `\`)
		if strings.EqualFold(name, "INBOX") {
			continue
		}
		low := strings.ToLower(l)
		if strings.Contains(low, `\trash`) {
			return name
		}
		dec := strings.ToLower(decodeUTF7Name(name))
		for _, kw := range []string{"trash", "deleted", "已删除", "垃圾", "回收站"} {
			if strings.Contains(dec, kw) {
				fallback = name
			}
		}
	}
	return fallback
}
func imapMain(args []string) {
	fs := flag.NewFlagSet("imap", flag.ExitOnError)
	host := fs.String("host", "", "IMAP server")
	port := fs.String("port", "993", "IMAP port")
	user := fs.String("user", "", "login user")
	pass := fs.String("pass", "", "password / auth code (or MAIL_TOOL_PASS env)")
	last := fs.Int64("last", 0, "only UIDs greater than this")
	days := fs.Int("days", 0, "only mail from last N days (0=all)")
	maxN := fs.Int("max", 20, "max mails per run")
	init := fs.Bool("init", false, "print current max UID only")
	test := fs.Bool("test", false, "login+select only")
	statePath := fs.String("state", "", "UIDVALIDITY state file (uidvalidity:lastuid)")
	deleteUIDs := fs.String("delete-uids", "", "comma UIDs: move to Trash folder if found, else mark \\Deleted")
	fs.Parse(args)
	*pass = resolvePass(fs, *pass)
	if *host == "" || *user == "" {
		fmt.Fprintln(os.Stderr, "missing required flags")
		os.Exit(2)
	}
	if !validHost(*host) || !validPort(*port) || *last < 0 ||
		*days < 0 || *days > 3650 || *maxN < 0 || *maxN > 1000 {
		fmt.Fprintln(os.Stderr, "invalid host/port/last/days/max")
		os.Exit(2)
	}
	qUser, err := quote(*user)
	if err != nil {
		fmt.Fprintln(os.Stderr, "invalid user:", err)
		os.Exit(2)
	}
	qPass, err := quote(*pass)
	if err != nil {
		fmt.Fprintln(os.Stderr, "invalid password:", err)
		os.Exit(2)
	}
	lastExplicit := false
	fs.Visit(func(f *flag.Flag) {
		if f.Name == "last" {
			lastExplicit = true
		}
	})
	c, err := dialIMAP(*host, *port)
	if err != nil {
		fmt.Fprintln(os.Stderr, "connect:", err)
		os.Exit(1)
	}
	defer c.conn.Close()
	if _, _, err := c.cmd("LOGIN %s %s", qUser, qPass); err != nil {
		fmt.Fprintln(os.Stderr, "auth:", err)
		os.Exit(1)
	}
	lines, _, err := c.cmd("SELECT INBOX")
	if err != nil {
		fmt.Fprintln(os.Stderr, "select:", err)
		os.Exit(1)
	}
	exists, uidnext, uidvalidity := 0, int64(0), int64(0)
	for _, l := range lines {
		if m := regexp.MustCompile(`\* (\d+) EXISTS`).FindStringSubmatch(l); m != nil {
			exists, _ = strconv.Atoi(m[1])
		}
		if m := regexp.MustCompile(`UIDNEXT (\d+)`).FindStringSubmatch(l); m != nil {
			uidnext, _ = strconv.ParseInt(m[1], 10, 64)
		}
		if m := regexp.MustCompile(`UIDVALIDITY (\d+)`).FindStringSubmatch(l); m != nil {
			uidvalidity, _ = strconv.ParseInt(m[1], 10, 64)
		}
	}
	if *deleteUIDs != "" {
		var uids []int64
		for _, part := range strings.Split(*deleteUIDs, ",") {
			n, err := strconv.ParseInt(strings.TrimSpace(part), 10, 64)
			if err != nil || n <= 0 {
				fmt.Fprintln(os.Stderr, "invalid delete uid")
				os.Exit(2)
			}
			uids = append(uids, n)
		}
		trash := findTrashFolder(c)
		for _, uid := range uids {
			status := "fail"
			if trash != "" {
				qt, qerr := quote(trash)
				if qerr == nil {
					if _, _, err := c.cmd("UID MOVE %d %s", uid, qt); err == nil {
						status = "moved"
					} else if _, _, err := c.cmd("UID COPY %d %s", uid, qt); err == nil {
						// Copy to Trash verified first; only then remove from INBOX.
						if _, _, err := c.cmd("UID STORE %d +FLAGS.SILENT (\\Deleted)", uid); err == nil {
							if _, _, err := c.cmd("UID EXPUNGE %d", uid); err == nil {
								status = "moved"
							} else {
								status = "copied-marked"
							}
						} else {
							status = "copied"
						}
					}
				}
			} else {
				if _, _, err := c.cmd("UID STORE %d +FLAGS.SILENT (\\Deleted)", uid); err == nil {
					status = "marked"
				}
			}
			// Verify gone from INBOX for moved; marked/copied stay visible until expunge by server/client.
			if status == "moved" {
				if found, err := c.searchUIDs(fmt.Sprintf("UID SEARCH UID %d", uid)); err == nil && len(found) > 0 {
					status = "fail"
				}
			}
			fmt.Printf("%d\t%s\n", uid, status)
		}
		c.cmd("LOGOUT")
		return
	}
	if *test {
		fmt.Printf("ok exists=%d uidnext=%d uidvalidity=%d\n", exists, uidnext, uidvalidity)
		c.cmd("LOGOUT")
		return
	}
	effLast := *last
	if *statePath != "" {
		if uidvalidity <= 0 {
			fmt.Fprintln(os.Stderr, "server did not provide UIDVALIDITY, refusing with -state")
			os.Exit(1)
		}
		st, err := readIMAPState(*statePath)
		if err != nil {
			fmt.Fprintln(os.Stderr, "state:", err)
			os.Exit(1)
		}
		if !*init && (st.malformed || (st.exists && st.validity != uidvalidity)) {
			maxUID, err := c.currentMaxUID(uidnext)
			if err != nil {
				fmt.Fprintln(os.Stderr, "search:", err)
				os.Exit(1)
			}
			if err := writeIMAPState(*statePath, uidvalidity, maxUID); err != nil {
				fmt.Fprintln(os.Stderr, "state write:", err)
				os.Exit(1)
			}
			fmt.Println("__UIDVALIDITY_CHANGED__")
			c.cmd("LOGOUT")
			return
		}
		if !st.exists && !*init {
			if err := writeIMAPState(*statePath, uidvalidity, effLast); err != nil {
				fmt.Fprintln(os.Stderr, "state write:", err)
				os.Exit(1)
			}
		} else if st.exists && !lastExplicit {
			effLast = st.lastUID
		}
	}
	search := "UID SEARCH ALL"
	if effLast > 0 {
		search = fmt.Sprintf("UID SEARCH UID %d:*", effLast+1)
	}
	if *days > 0 {
		since := time.Now().AddDate(0, 0, -*days).Format("2-Jan-2006")
		search += " SINCE " + since
	}
	allUIDs, err := c.searchUIDs(search)
	if err != nil {
		fmt.Fprintln(os.Stderr, "search:", err)
		os.Exit(1)
	}
	var uids []int64
	for _, n := range allUIDs {
		if n > effLast {
			uids = append(uids, n)
		}
	}
	if *init {
		maxUID := effLast
		if uidnext > 0 && uidnext-1 > maxUID {
			maxUID = uidnext - 1
		}
		if len(uids) > 0 && uids[len(uids)-1] > maxUID {
			maxUID = uids[len(uids)-1]
		}
		if *statePath != "" {
			if err := writeIMAPState(*statePath, uidvalidity, maxUID); err != nil {
				fmt.Fprintln(os.Stderr, "state write:", err)
				os.Exit(1)
			}
		}
		fmt.Println(maxUID)
		c.cmd("LOGOUT")
		return
	}
	if len(uids) > *maxN {
		uids = uids[:*maxN]
	}
	b64 := func(s string) string { return base64.StdEncoding.EncodeToString([]byte(s)) }
	for _, uid := range uids {
		_, literals, err := c.cmd("UID FETCH %d (BODY.PEEK[]<0.16384>)", uid)
		if err != nil || len(literals) == 0 {
			// Stop here: never emit higher UIDs past a failed fetch, and
			// exit nonzero so the caller's baseline cannot advance past
			// this mail. Already-emitted lower UIDs are discarded by a
			// caller that checks the exit code, and retried next run.
			fmt.Printf("__FETCH_ERROR__\t%d\n", uid)
			fmt.Fprintln(os.Stderr, "fetch", uid, err)
			c.cmd("LOGOUT")
			os.Exit(1)
		}
		raw := literals[0]
		h, _ := parseHeaders(raw)
		from := decodeWords(h["from"])
		subject := decodeWords(h["subject"])
		if subject == "" {
			subject = "(无主题)"
		}
		fmt.Printf("%d\t%s\t%s\t%s\t%s\n", uid, b64(from), b64(subject), b64(h["date"]), b64(snippetOf(raw)))
	}
	c.cmd("LOGOUT")
}
func main() {
	args := os.Args[1:]
	// argv0 compat: invoked as smtp-send / imap-check
	if strings.Contains(os.Args[0], "smtp") {
		smtpMain(args)
		return
	}
	if strings.Contains(os.Args[0], "imap") {
		imapMain(args)
		return
	}
	if len(args) < 1 {
		fmt.Fprintln(os.Stderr, "usage: mail-tool <smtp|imap|crypto> [flags]")
		os.Exit(2)
	}
	switch args[0] {
	case "smtp":
		smtpMain(args[1:])
	case "imap":
		imapMain(args[1:])
	case "crypto":
		cryptoMain(args[1:])
	case "bark-enc":
		barkEncMain()
	default:
		fmt.Fprintln(os.Stderr, "usage: mail-tool <smtp|imap|crypto> [flags]")
		os.Exit(2)
	}
}
