// SSH 网关服务端：root 公钥/密码登录，loopback+尾网监听（可选局域网），shell/exec/pty/sftp/本地转发
package main

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/binary"
	"encoding/hex"
	"encoding/pem"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/creack/pty"
	"github.com/pkg/sftp"
	"golang.org/x/crypto/ssh"
)

var dataDir = "/data/adb/ssh_gateway"

func readConf(name, def string) string {
	b, err := os.ReadFile(filepath.Join(dataDir, name))
	if err != nil {
		return def
	}
	s := strings.TrimSpace(string(b))
	if s == "" {
		return def
	}
	return s
}

func hostKey() (ssh.Signer, error) {
	p := filepath.Join(dataDir, "host_key")
	b, err := os.ReadFile(p)
	if err == nil {
		return ssh.ParsePrivateKey(b)
	}
	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return nil, err
	}
	der, err := ssh.MarshalPrivateKey(priv, "")
	if err != nil {
		return nil, err
	}
	if err := os.WriteFile(p, pem.EncodeToMemory(der), 0600); err != nil {
		return nil, err
	}
	return ssh.NewSignerFromKey(priv)
}

var keyTypes = map[string]bool{
	"ssh-ed25519": true, "ssh-rsa": true, "ssh-dss": true,
	"ecdsa-sha2-nistp256": true, "ecdsa-sha2-nistp384": true, "ecdsa-sha2-nistp521": true,
	"sk-ssh-ed25519@openssh.com": true, "sk-ecdsa-sha2-nistp256@openssh.com": true,
}

// normalizeKey 容错解析粘贴的公钥：去掉代码围栏/BOM/零宽/不换行空格，
// 拼接被聊天软件折行拆开的 base64，缺类型时按常见类型试。
// 返回规范化单行（类型 blob 注释）、公钥、注释。
func normalizeKey(b []byte) (string, ssh.PublicKey, string, error) {
	s := string(b)
	s = strings.NewReplacer(
		"\ufeff", "", "\u200b", "", "\u200c", "", "\u200d", "", "\ufe0f", "",
		"\u00a0", " ", "\u3000", " ", "```", " ", "`", " ",
	).Replace(s)
	fields := strings.Fields(s)
	// 找类型 token（前面可能有围栏残留/说明文字）
	ti := -1
	for i, f := range fields {
		if keyTypes[f] {
			ti = i
			break
		}
	}
	if ti < 0 {
		// 只粘了 blob：拼上常见类型逐个试
		if len(fields) == 0 {
			return "", nil, "", fmt.Errorf("empty key")
		}
		blob := strings.Join(fields, "")
		for _, t := range []string{"ssh-ed25519", "ssh-rsa", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521"} {
			if k, _, _, _, err := ssh.ParseAuthorizedKey([]byte(t + " " + blob)); err == nil {
				return t + " " + blob, k, "", nil
			}
		}
		return "", nil, "", fmt.Errorf("no key type")
	}
	typ, rest := fields[ti], fields[ti+1:]
	if len(rest) == 0 {
		return "", nil, "", fmt.Errorf("no key blob")
	}
	// blob 可能被折行拆成多段：从短到长拼接试，注释留在后面
	for n := 1; n <= len(rest); n++ {
		blob := strings.Join(rest[:n], "")
		comment := strings.Join(rest[n:], " ")
		line := typ + " " + blob
		if comment != "" {
			line += " " + comment
		}
		if k, c, _, _, err := ssh.ParseAuthorizedKey([]byte(line)); err == nil {
			return line, k, c, nil
		}
	}
	return "", nil, "", fmt.Errorf("bad key")
}

func authorizedKeys() []ssh.PublicKey {
	b, _ := os.ReadFile(filepath.Join(dataDir, "authorized_keys"))
	var out []ssh.PublicKey
	for _, line := range strings.Split(string(b), "\n") {
		if strings.TrimSpace(line) == "" {
			continue
		}
		if _, k, _, err := normalizeKey([]byte(line)); err == nil {
			out = append(out, k)
		}
	}
	return out
}

func checkPassword(pw string) bool {
	if readConf("password_enabled", "0") != "1" {
		return false
	}
	stored := readConf("password_hash", "")
	parts := strings.SplitN(stored, ":", 2)
	if len(parts) != 2 {
		return false
	}
	salt, err1 := hex.DecodeString(parts[0])
	want, err2 := hex.DecodeString(parts[1])
	if err1 != nil || err2 != nil {
		return false
	}
	h := sha256.New()
	h.Write(salt)
	h.Write([]byte(pw))
	return subtle.ConstantTimeCompare(h.Sum(nil), want) == 1
}

func hashPassword(pw string) string {
	salt := make([]byte, 16)
	rand.Read(salt)
	h := sha256.New()
	h.Write(salt)
	h.Write([]byte(pw))
	return hex.EncodeToString(salt) + ":" + hex.EncodeToString(h.Sum(nil))
}

func serverConfig() (*ssh.ServerConfig, error) {
	cfg := &ssh.ServerConfig{
		ServerVersion: "SSH-2.0-ssh-gateway",
		MaxAuthTries:  6,
		PublicKeyCallback: func(c ssh.ConnMetadata, key ssh.PublicKey) (*ssh.Permissions, error) {
			if c.User() != "root" {
				return nil, fmt.Errorf("user not allowed")
			}
			for _, k := range authorizedKeys() {
				if subtle.ConstantTimeCompare(k.Marshal(), key.Marshal()) == 1 {
					log.Printf("auth ok pubkey %s from %s", ssh.FingerprintSHA256(key), c.RemoteAddr())
					return nil, nil
				}
			}
			log.Printf("auth fail pubkey %s from %s", ssh.FingerprintSHA256(key), c.RemoteAddr())
			return nil, fmt.Errorf("key not authorized")
		},
		PasswordCallback: func(c ssh.ConnMetadata, pw []byte) (*ssh.Permissions, error) {
			if c.User() == "root" && checkPassword(string(pw)) {
				log.Printf("auth ok password from %s", c.RemoteAddr())
				return nil, nil
			}
			log.Printf("auth fail password from %s", c.RemoteAddr())
			return nil, fmt.Errorf("bad password")
		},
		KeyboardInteractiveCallback: func(c ssh.ConnMetadata, client ssh.KeyboardInteractiveChallenge) (*ssh.Permissions, error) {
			ans, err := client("", "", []string{"Password: "}, []bool{false})
			if err == nil && len(ans) == 1 && c.User() == "root" && checkPassword(ans[0]) {
				log.Printf("auth ok keyboard from %s", c.RemoteAddr())
				return nil, nil
			}
			return nil, fmt.Errorf("bad password")
		},
	}
	signer, err := hostKey()
	if err != nil {
		return nil, err
	}
	cfg.AddHostKey(signer)
	return cfg, nil
}

type session struct {
	ch      ssh.Channel
	env     []string
	ptyReq  *ptyReq
	ptyFile *os.File
	started bool
}
type ptyReq struct {
	term string
	w, h int
}

func parsePty(payload []byte) *ptyReq {
	// string term, uint32 cols, rows, widthPx, heightPx, string modes
	if len(payload) < 4 {
		return &ptyReq{term: "xterm", w: 80, h: 24}
	}
	n := int(binary.BigEndian.Uint32(payload[:4]))
	rest := payload[4:]
	if len(rest) < n+16 {
		return &ptyReq{term: "xterm", w: 80, h: 24}
	}
	term := string(rest[:n])
	rest = rest[n:]
	cols := int(binary.BigEndian.Uint32(rest[0:4]))
	rows := int(binary.BigEndian.Uint32(rest[4:8]))
	if cols <= 0 {
		cols = 80
	}
	if rows <= 0 {
		rows = 24
	}
	if cols > 1000 {
		cols = 1000
	}
	if rows > 1000 {
		rows = 1000
	}
	return &ptyReq{term: term, w: cols, h: rows}
}

func shellPath() string {
	if _, err := os.Stat("/system/bin/sh"); err == nil {
		return "/system/bin/sh"
	}
	return "/bin/sh"
}

func (s *session) run(cmdStr string) {
	sh := shellPath()
	var cmd *exec.Cmd
	if cmdStr == "" {
		cmd = exec.Command(sh)
	} else {
		cmd = exec.Command(sh, "-c", cmdStr)
	}
	cmd.Env = append(os.Environ(),
		"HOME="+filepath.Join(dataDir, "home"), "USER=root", "LOGNAME=root",
		"SHELL="+sh, "PATH=/data/adb/ksu/bin:/system/bin:/system/xbin:/vendor/bin:/product/bin:/usr/bin:/bin")
	cmd.Env = append(cmd.Env, s.env...)
	if s.ptyReq != nil {
		cmd.Env = append(cmd.Env, "TERM="+s.ptyReq.term)
		f, err := pty.StartWithSize(cmd, &pty.Winsize{Cols: uint16(s.ptyReq.w), Rows: uint16(s.ptyReq.h)})
		if err != nil {
			fmt.Fprintf(s.ch.Stderr(), "pty failed: %v\n", err)
			s.ch.SendRequest("exit-status", false, []byte{0, 0, 0, 1})
			s.ch.Close()
			return
		}
		s.ptyFile = f
		go io.Copy(f, s.ch)
		io.Copy(s.ch, f)
		f.Close()
		cmd.Wait() // 不 Wait 会留僵尸进程且退出码恒为 0
	} else {
		// 不能直接把 channel 赋给 Stdin/Stdout：Wait 会等拷贝协程，客户端不关 stdin 就死等
		stdin, _ := cmd.StdinPipe()
		stdout, _ := cmd.StdoutPipe()
		stderr, _ := cmd.StderrPipe()
		if err := cmd.Start(); err == nil {
			go func() { io.Copy(stdin, s.ch); stdin.Close() }()
			var wg sync.WaitGroup
			wg.Add(1)
			go func() { defer wg.Done(); io.Copy(s.ch.Stderr(), stderr) }()
			io.Copy(s.ch, stdout)
			wg.Wait() // 先读完 stdout/stderr 再 Wait，避免 stderr 被截断
			cmd.Wait()
		}
	}
	code := 0
	if cmd.ProcessState != nil {
		code = cmd.ProcessState.ExitCode()
		if code < 0 {
			code = 1
		}
	}
	s.ch.SendRequest("exit-status", false, []byte{byte(code >> 24), byte(code >> 16), byte(code >> 8), byte(code)})
	s.ch.Close()
}

func handleSession(ch ssh.Channel, reqs <-chan *ssh.Request) {
	s := &session{ch: ch}
	for r := range reqs {
		switch r.Type {
		case "pty-req":
			s.ptyReq = parsePty(r.Payload)
			r.Reply(true, nil)
		case "window-change":
			if len(r.Payload) >= 8 && s.ptyFile != nil {
				cols := int(binary.BigEndian.Uint32(r.Payload[0:4]))
				rows := int(binary.BigEndian.Uint32(r.Payload[4:8]))
				if cols > 0 && rows > 0 && cols <= 1000 && rows <= 1000 {
					pty.Setsize(s.ptyFile, &pty.Winsize{Cols: uint16(cols), Rows: uint16(rows)})
				}
			}
			r.Reply(false, nil)
		case "env":
			if len(r.Payload) >= 4 {
				n := int(binary.BigEndian.Uint32(r.Payload[:4]))
				if len(r.Payload) >= 4+n+4 {
					name := string(r.Payload[4 : 4+n])
					rest := r.Payload[4+n:]
					m := int(binary.BigEndian.Uint32(rest[:4]))
					if len(rest) >= 4+m && len(s.env) < 32 && name != "LD_PRELOAD" && name != "LD_LIBRARY_PATH" {
						s.env = append(s.env, name+"="+string(rest[4:4+m]))
					}
				}
			}
			r.Reply(false, nil)
		case "shell":
			if s.started {
				r.Reply(false, nil)
				continue
			}
			s.started = true
			r.Reply(true, nil)
			go s.run("") // 不 return：继续读 reqs，window-change 才能生效
		case "exec":
			if len(r.Payload) < 4 {
				r.Reply(false, nil)
				continue
			}
			n := int(binary.BigEndian.Uint32(r.Payload[:4]))
			if len(r.Payload) < 4+n {
				r.Reply(false, nil)
				continue
			}
			if s.started {
				r.Reply(false, nil)
				continue
			}
			s.started = true
			cmdStr := string(r.Payload[4 : 4+n])
			r.Reply(true, nil)
			go s.run(cmdStr)
		case "subsystem":
			if len(r.Payload) >= 4 {
				n := int(binary.BigEndian.Uint32(r.Payload[:4]))
				if len(r.Payload) >= 4+n && string(r.Payload[4:4+n]) == "sftp" && !s.started {
					s.started = true
					r.Reply(true, nil)
					srv, err := sftp.NewServer(ch)
					if err == nil {
						go func() { srv.Serve(); ch.Close() }()
					} else {
						ch.Close()
					}
					continue
				}
			}
			r.Reply(false, nil)
		case "signal":
			r.Reply(false, nil)
		default:
			r.Reply(false, nil)
		}
	}
}

func handleDirectTCPIP(ch ssh.Channel, payload []byte) {
	// string host, uint32 port, string originHost, uint32 originPort
	readStr := func(b []byte) (string, []byte, bool) {
		if len(b) < 4 {
			return "", nil, false
		}
		n := int(binary.BigEndian.Uint32(b[:4]))
		if len(b) < 4+n {
			return "", nil, false
		}
		return string(b[4 : 4+n]), b[4+n:], true
	}
	host, rest, ok := readStr(payload)
	if !ok || len(rest) < 4 {
		ch.Close()
		return
	}
	port := binary.BigEndian.Uint32(rest[:4])
	if port == 0 || port > 65535 {
		ch.Close()
		return
	}
	dst, err := net.DialTimeout("tcp", net.JoinHostPort(host, strconv.Itoa(int(port))), 10*time.Second)
	if err != nil {
		ch.Close()
		return
	}
	go func() { io.Copy(dst, ch); dst.Close() }()
	io.Copy(ch, dst)
	ch.Close()
	dst.Close()
}

func handleConn(nc net.Conn, cfg *ssh.ServerConfig) {
	defer nc.Close()
	nc.SetDeadline(time.Now().Add(30 * time.Second))
	sconn, chans, reqs, err := ssh.NewServerConn(nc, cfg)
	if err != nil {
		log.Printf("handshake fail from %s: %v", nc.RemoteAddr(), err)
		return
	}
	nc.SetDeadline(time.Time{})
	log.Printf("login %s from %s", sconn.User(), sconn.RemoteAddr())
	go ssh.DiscardRequests(reqs)
	for chReq := range chans {
		switch chReq.ChannelType() {
		case "session":
			ch, r, err := chReq.Accept()
			if err == nil {
				go handleSession(ch, r)
			}
		case "direct-tcpip":
			ch, r, err := chReq.Accept()
			if err == nil {
				go ssh.DiscardRequests(r)
				go handleDirectTCPIP(ch, chReq.ExtraData())
			}
		default:
			chReq.Reject(ssh.UnknownChannelType, "unsupported")
		}
	}
	log.Printf("logout %s from %s", sconn.User(), sconn.RemoteAddr())
}

func listenAddrs(port string) []string {
	addrs := []string{"127.0.0.1:" + port}
	if readConf("bind_all", "0") == "1" {
		return []string{"0.0.0.0:" + port}
	}
	ifaces, _ := net.Interfaces()
	for _, ifc := range ifaces {
		addrsIf, _ := ifc.Addrs()
		for _, a := range addrsIf {
			ipnet, ok := a.(*net.IPNet)
			if !ok {
				continue
			}
			ip := ipnet.IP.To4()
			if ip == nil {
				continue
			}
			// 尾网 100.64.0.0/10
			if ip[0] == 100 && ip[1] >= 64 && ip[1] <= 127 {
				addrs = append(addrs, ip.String()+":"+port)
			}
		}
	}
	return addrs
}

func serve() {
	os.MkdirAll(filepath.Join(dataDir, "home"), 0700)
	port := readConf("port", "2222")
	cfg, err := serverConfig()
	if err != nil {
		log.Fatalf("config: %v", err)
	}
	signer, _ := hostKey()
	log.Printf("ssh-gateway start port=%s bind_all=%s password=%s host=%s keys=%d",
		port, readConf("bind_all", "0"), readConf("password_enabled", "0"),
		ssh.FingerprintSHA256(signer.PublicKey()), len(authorizedKeys()))
	var mu sync.Mutex
	listeners := map[string]net.Listener{}
	failed := map[string]bool{} // 监听失败只记一次，避免端口被占时每 10 秒刷日志
	for {
		want := map[string]bool{}
		for _, a := range listenAddrs(port) {
			want[a] = true
			mu.Lock()
			if _, ok := listeners[a]; !ok {
				ln, err := net.Listen("tcp", a)
				if err != nil {
					if !failed[a] {
						failed[a] = true
						log.Printf("listen %s fail: %v", a, err)
					}
				} else {
					delete(failed, a)
					listeners[a] = ln
					log.Printf("listen %s", a)
					go func(ln net.Listener) {
						for {
							nc, err := ln.Accept()
							if err != nil {
								return
							}
							go handleConn(nc, cfg)
						}
					}(ln)
				}
			}
			mu.Unlock()
		}
		mu.Lock()
		for a, ln := range listeners {
			if !want[a] {
				ln.Close()
				delete(listeners, a)
				log.Printf("unlisten %s", a)
			}
		}
		mu.Unlock()
		time.Sleep(10 * time.Second)
	}
}

func main() {
	log.SetFlags(log.LstdFlags)
	if v := os.Getenv("SSH_GATEWAY_DATA"); v != "" {
		dataDir = v
	}
	args := os.Args[1:]
	if len(args) > 0 {
		switch args[0] {
		case "hashpw":
			b, _ := io.ReadAll(os.Stdin)
			fmt.Println(hashPassword(strings.TrimRight(string(b), "\r\n")))
			return
		case "fingerprint":
			os.MkdirAll(dataDir, 0700)
			signer, err := hostKey()
			if err != nil {
				fmt.Println("error=" + err.Error())
				os.Exit(1)
			}
			fmt.Println(ssh.FingerprintSHA256(signer.PublicKey()))
			return
		case "keyinfo":
			// stdin: authorized_keys 内容，逐行输出 指纹|注释|类型
			b, _ := io.ReadAll(os.Stdin)
			for _, line := range strings.Split(string(b), "\n") {
				if strings.TrimSpace(line) == "" {
					continue
				}
				if _, k, comment, err := normalizeKey([]byte(line)); err == nil {
					fmt.Printf("%s|%s|%s\n", ssh.FingerprintSHA256(k), comment, k.Type())
				}
			}
			return
		case "checkkey":
			// 校验并输出规范化单行公钥，ctl 存这一行
			b, _ := io.ReadAll(os.Stdin)
			line, _, _, err := normalizeKey(b)
			if err != nil {
				fmt.Println("ok=0")
				os.Exit(1)
			}
			fmt.Println(line)
			return
		}
	}
	// 防重复启动由 ctl 管 pid；这里直接服务
	serve()
}
