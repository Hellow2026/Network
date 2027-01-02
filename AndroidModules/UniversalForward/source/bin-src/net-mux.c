/* net-mux: 原始 TCP+UDP 映射合并监听器，一个进程听全部映射端口，
 * 对应性：本文件由 work 树 bin-src/tcp-mux.c 同源改名而来（v40 部署时
 * bin/tcp-mux 二进制改名为 bin/net-mux，service.sh/spec 已是 net-mux 名）；
 * 除名称/日志前缀/env 名（旧 TCP_MUX_* 仍兼容读取）外逻辑与部署版一致。
 * 代替每路 nc+wrapper（TCP）与每路 rev-proxy -proto udp（UDP）。
 * TCP 语义复刻 forward.sh：节点解析 tailscale status -> DNS -> fallback_ip；
 * 来源标注（本机/Serve、尾网节点名、局域网）、forward.log 格式、stats.sh fw 计数、
 * 空闲超时 600 秒。
 * UDP 语义复刻 rev-proxy -proto udp：按来源（IP+端口）分会话、每会话一个已连接
 * 上游 socket、每映射上限 256 会话、空闲 120 秒回收、解析顺序
 * 字面 IP -> 15 秒缓存 -> tailscale status -> DNS -> fallback_ip，
 * 日志沿用 rev-proxy 格式写 forward.log，UDP 不计 stats（与旧版一致）。
 * UDP 解析放独立线程，不阻塞其它映射；解析期间同来源数据报排队（上限 16）不丢首包。
 * 每路监听 bind 失败独立退避重试（5/10/20/40/60 秒封顶），不拖垮其它路。
 * rev-proxy 的 proxy/HTTP 部分不在此进程内（保留独立进程，见 service.sh）。
 * spec 文件（service.sh 生成 state/net-mux.spec）每行：name|lport|node|tport|fallback|bindaddr|extra127|proto
 * extra127=1 时 TCP 同端口再听 127.0.0.1（bind=both 的回环路；UDP 与旧版一致只听 bindaddr）。
 * proto=tcp|udp|both，缺省 tcp（兼容 v39 spec）。
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define MAX_LISTENERS 128
#define MAX_CONN_DEFAULT 256
#define IDLE_DEFAULT 600
#define UDP_IDLE_DEFAULT 120
#define UDP_SESS_PER_MAP 256
#define UDP_SESS_TOTAL 1024
#define UDP_QUEUE_MAX 16
#define CONNECT_TIMEOUT 15
#define TS_TIMEOUT 3
#define BUFSZ 65536

static char g_logpath[512] = "/data/adb/universal_forward/forward.log";
static char g_moddir[512] = "/data/adb/modules/universal_forward";
static char g_tailscale[512] = "/data/adb/modules/ts_ssh_gateway/bin/tailscale";
static int g_idle = IDLE_DEFAULT;
static int g_udp_idle = UDP_IDLE_DEFAULT;
static int g_maxconn = MAX_CONN_DEFAULT;
static volatile int g_conn = 0;
static pthread_mutex_t g_log_mu = PTHREAD_MUTEX_INITIALIZER;

enum { PROTO_TCP = 0, PROTO_UDP = 1, PROTO_BOTH = 2 };
typedef struct {
  char name[64];
  int lport;
  char node[128];
  int tport;
  char fallback[64];
  char bindaddr[64];
  int extra127;
  int proto;
  char udp_cache_ip[64]; /* UDP 解析缓存（rev-proxy 同口径 15 秒） */
  long udp_cache_at;
} Mapping;

typedef struct {
  Mapping *m;
  char addr[64];
  int fd;            /* -1 未绑 */
  long next_retry;   /* 下次 bind 尝试时刻 */
  int fails;         /* 连续 bind 失败次数，算退避 */
  int is_udp;
} Listener;

static Mapping g_maps[MAX_LISTENERS];
static int g_nmaps = 0;
static Listener g_lis[MAX_LISTENERS * 3]; /* 每映射至多 TCP 主 + TCP 127 + UDP */
static int g_nlis = 0;

static void ts_now(char *buf, size_t n) {
  time_t t = time(NULL);
  struct tm tmv;
  localtime_r(&t, &tmv);
  strftime(buf, n, "%Y-%m-%d %H:%M:%S", &tmv);
}

/* forward.log 追加一行；超 200KB 保留最近 300 行（与 forward.sh 一致，原地截断不换 inode） */
static void fwlog_line(const char *line) {
  pthread_mutex_lock(&g_log_mu);
  FILE *f = fopen(g_logpath, "a");
  if (f) {
    fputs(line, f);
    fputc('\n', f);
    fclose(f);
  }
  struct stat st;
  if (stat(g_logpath, &st) == 0 && st.st_size > 204800) {
    FILE *in = fopen(g_logpath, "r");
    if (in) {
      /* 读尾部：只留最后 300 行 */
      fseek(in, 0, SEEK_END);
      long sz = ftell(in);
      long start = sz > 262144 ? sz - 262144 : 0;
      fseek(in, start, SEEK_SET);
      char *buf = malloc(sz - start + 1);
      if (buf) {
        size_t rd = fread(buf, 1, sz - start, in);
        buf[rd] = 0;
        int lines = 0;
        char *p = buf + rd;
        while (p > buf && lines <= 300) {
          p--;
          if (*p == '\n') lines++;
        }
        if (*p == '\n') p++;
        char tmp[600];
        snprintf(tmp, sizeof tmp, "%s.tmp.%d", g_logpath, (int)getpid());
        FILE *out = fopen(tmp, "w");
        if (out) {
          fputs(p, out);
          fclose(out);
          /* cat 回原文件保 inode（守护/面板 tail 不断） */
          FILE *src = fopen(tmp, "r");
          FILE *dst = fopen(g_logpath, "w");
          if (src && dst) {
            char chunk[8192];
            size_t r;
            while ((r = fread(chunk, 1, sizeof chunk, src)) > 0)
              fwrite(chunk, 1, r, dst);
          }
          if (src) fclose(src);
          if (dst) fclose(dst);
          unlink(tmp);
        }
        free(buf);
      }
      fclose(in);
    }
  }
  pthread_mutex_unlock(&g_log_mu);
}

static void mux_log(const char *fmt, ...) {
  char ts[32], body[512], line[600];
  ts_now(ts, sizeof ts);
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(body, sizeof body, fmt, ap);
  va_end(ap);
  snprintf(line, sizeof line, "%s net-mux %s", ts, body);
  fwlog_line(line);
}

/* UDP 日志沿用 rev-proxy 格式：rev-proxy[name] YYYY/MM/DD HH:MM:SS ... */
static void udp_log(const char *name, const char *fmt, ...) {
  char ts[32], body[512], line[700];
  time_t t = time(NULL);
  struct tm tmv;
  localtime_r(&t, &tmv);
  strftime(ts, sizeof ts, "%Y/%m/%d %H:%M:%S", &tmv);
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(body, sizeof body, fmt, ap);
  va_end(ap);
  snprintf(line, sizeof line, "rev-proxy[%s] %s %s", name, ts, body);
  fwlog_line(line);
}

/* stats.sh fw <ok> <fail>，与 forward.sh 同口径；fork+exec 不阻塞连接线程太久 */
static void stats_fw(int ok, int fail) {
  pid_t pid = fork();
  if (pid == 0) {
    char path[600], a[8], b[8];
    snprintf(path, sizeof path, "%s/stats.sh", g_moddir);
    snprintf(a, sizeof a, "%d", ok);
    snprintf(b, sizeof b, "%d", fail);
    int devnull = open("/dev/null", O_WRONLY);
    if (devnull >= 0) {
      dup2(devnull, 1);
      dup2(devnull, 2);
    }
    execl("/system/bin/sh", "sh", path, "fw", a, b, (char *)NULL);
    execl("/bin/sh", "sh", path, "fw", a, b, (char *)NULL);
    _exit(127);
  }
  if (pid > 0) {
    /* 不等它：SIGCHLD 已设 SIG_IGN 自动回收 */
  }
}

static int valid_ipv4(const char *s) {
  struct in_addr a;
  return s && *s && inet_pton(AF_INET, s, &a) == 1;
}

/* 跑 tailscale status（3 秒超时），输出存 buf。返回 0 成功。 */
static int ts_status(char *buf, size_t n) {
  buf[0] = 0;
  int pfd[2];
  if (pipe(pfd) != 0) return -1;
  pid_t pid = fork();
  if (pid == 0) {
    dup2(pfd[1], 1);
    int devnull = open("/dev/null", O_WRONLY);
    if (devnull >= 0) dup2(devnull, 2);
    close(pfd[0]);
    close(pfd[1]);
    execl(g_tailscale, "tailscale", "status", (char *)NULL);
    _exit(127);
  }
  close(pfd[1]);
  if (pid < 0) {
    close(pfd[0]);
    return -1;
  }
  size_t used = 0;
  long deadline = time(NULL) + TS_TIMEOUT;
  int rc = -1;
  while (used + 1 < n) {
    long remain = deadline - time(NULL);
    if (remain <= 0) break;
    struct pollfd p = {.fd = pfd[0], .events = POLLIN};
    int r = poll(&p, 1, (int)remain * 1000);
    if (r <= 0) break;
    ssize_t rd = read(pfd[0], buf + used, n - 1 - used);
    if (rd < 0) {
      if (errno == EINTR) continue;
      break;
    }
    if (rd == 0) {
      rc = 0;
      break;
    }
    used += (size_t)rd;
  }
  buf[used] = 0;
  close(pfd[0]);
  /* 超时/读满都杀子进程防僵尸堆积（SIG_IGN 自动回收） */
  kill(pid, SIGKILL);
  return rc;
}

/* 在 tailscale status 输出里按第 2 列节点名找第 1 列 IP，或按 IP 反查节点名 */
static int ts_lookup(const char *status, const char *key, int by_name, char *out, size_t n) {
  const char *p = status;
  while (*p) {
    const char *eol = strchr(p, '\n');
    size_t len = eol ? (size_t)(eol - p) : strlen(p);
    char line[512];
    if (len >= sizeof line) len = sizeof line - 1;
    memcpy(line, p, len);
    line[len] = 0;
    char f1[128] = "", f2[128] = "";
    if (sscanf(line, "%127s %127s", f1, f2) == 2) {
      if (by_name && strcmp(f2, key) == 0 && valid_ipv4(f1)) {
        snprintf(out, n, "%s", f1);
        return 0;
      }
      if (!by_name && strcmp(f1, key) == 0) {
        snprintf(out, n, "%s", f2);
        return 0;
      }
    }
    if (!eol) break;
    p = eol + 1;
  }
  return -1;
}

static int dns_resolve(const char *node, char *out, size_t n) {
  struct addrinfo hints, *res = NULL;
  memset(&hints, 0, sizeof hints);
  hints.ai_family = AF_INET;
  hints.ai_socktype = SOCK_STREAM;
  if (getaddrinfo(node, NULL, &hints, &res) != 0 || !res) return -1;
  struct sockaddr_in *sin = (struct sockaddr_in *)res->ai_addr;
  inet_ntop(AF_INET, &sin->sin_addr, out, (socklen_t)n);
  freeaddrinfo(res);
  return valid_ipv4(out) ? 0 : -1;
}

static int connect_timeout(const char *ip, int port, int timeout_sec) {
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) return -1;
  int flags = fcntl(fd, F_GETFL, 0);
  fcntl(fd, F_SETFL, flags | O_NONBLOCK);
  struct sockaddr_in sa;
  memset(&sa, 0, sizeof sa);
  sa.sin_family = AF_INET;
  sa.sin_port = htons((uint16_t)port);
  inet_pton(AF_INET, ip, &sa.sin_addr);
  int r = connect(fd, (struct sockaddr *)&sa, sizeof sa);
  if (r != 0) {
    if (errno != EINPROGRESS) {
      close(fd);
      return -1;
    }
    struct pollfd p = {.fd = fd, .events = POLLOUT};
    if (poll(&p, 1, timeout_sec * 1000) <= 0) {
      close(fd);
      errno = ETIMEDOUT;
      return -1;
    }
    int err = 0;
    socklen_t el = sizeof err;
    if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &el) != 0 || err != 0) {
      close(fd);
      errno = err ? err : ECONNREFUSED;
      return -1;
    }
  }
  fcntl(fd, F_SETFL, flags);
  int one = 1;
  setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
  return fd;
}

/* 双向转发：poll + 每向缓冲，半关闭透传，空闲 g_idle 秒回收。返回 0 正常结束。 */
static int relay(int a, int b) {
  static const int SZ = BUFSZ;
  char *ab = malloc(SZ), *ba = malloc(SZ);
  if (!ab || !ba) {
    free(ab);
    free(ba);
    return -1;
  }
  size_t ab_len = 0, ab_off = 0, ba_len = 0, ba_off = 0;
  int a_open = 1, b_open = 1;       /* 还能读 */
  int a_wr_done = 0, b_wr_done = 0; /* 已 shutdown 写 */
  long last = time(NULL);
  int rc = 0;
  while (1) {
    if (!a_open && ab_off >= ab_len && !b_wr_done) {
      shutdown(b, SHUT_WR);
      b_wr_done = 1;
    }
    if (!b_open && ba_off >= ba_len && !a_wr_done) {
      shutdown(a, SHUT_WR);
      a_wr_done = 1;
    }
    if (!a_open && !b_open && ab_off >= ab_len && ba_off >= ba_len) break;
    if (time(NULL) - last >= g_idle) {
      rc = 1; /* 空闲超时回收，与 nc -w 600 同义 */
      break;
    }
    struct pollfd p[2];
    p[0].fd = a;
    p[0].events = 0;
    if (a_open && ab_len < (size_t)SZ) p[0].events |= POLLIN;
    if (ba_off < ba_len) p[0].events |= POLLOUT;
    p[1].fd = b;
    p[1].events = 0;
    if (b_open && ba_len < (size_t)SZ) p[1].events |= POLLIN;
    if (ab_off < ab_len) p[1].events |= POLLOUT;
    if (!p[0].events && !p[1].events) break;
    int r = poll(p, 2, 1000);
    if (r < 0) {
      if (errno == EINTR) continue;
      rc = -1;
      break;
    }
    if (r == 0) continue;
    if (p[0].revents & (POLLIN | POLLHUP | POLLERR)) {
      if (ab_off > 0) {
        memmove(ab, ab + ab_off, ab_len - ab_off);
        ab_len -= ab_off;
        ab_off = 0;
      }
      ssize_t rd = recv(a, ab + ab_len, SZ - ab_len, 0);
      if (rd > 0) {
        ab_len += (size_t)rd;
        last = time(NULL);
      } else if (rd == 0) {
        a_open = 0;
      } else if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
        a_open = 0;
      }
    }
    if (p[1].revents & (POLLIN | POLLHUP | POLLERR)) {
      if (ba_off > 0) {
        memmove(ba, ba + ba_off, ba_len - ba_off);
        ba_len -= ba_off;
        ba_off = 0;
      }
      ssize_t rd = recv(b, ba + ba_len, SZ - ba_len, 0);
      if (rd > 0) {
        ba_len += (size_t)rd;
        last = time(NULL);
      } else if (rd == 0) {
        b_open = 0;
      } else if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
        b_open = 0;
      }
    }
    if ((p[1].revents & POLLOUT) && ab_off < ab_len) {
      ssize_t wr = send(b, ab + ab_off, ab_len - ab_off, MSG_NOSIGNAL);
      if (wr > 0) {
        ab_off += (size_t)wr;
        last = time(NULL);
        if (ab_off >= ab_len) ab_off = ab_len = 0;
      } else if (wr < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
        b_open = 0;
        ab_off = ab_len = 0; /* 对端已死，丢弃待发 */
      }
    }
    if ((p[0].revents & POLLOUT) && ba_off < ba_len) {
      ssize_t wr = send(a, ba + ba_off, ba_len - ba_off, MSG_NOSIGNAL);
      if (wr > 0) {
        ba_off += (size_t)wr;
        last = time(NULL);
        if (ba_off >= ba_len) ba_off = ba_len = 0;
      } else if (wr < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
        a_open = 0;
        ba_off = ba_len = 0;
      }
    }
  }
  free(ab);
  free(ba);
  return rc;
}

typedef struct {
  Mapping m;
  int cfd;
  char peer[64];
} ConnArg;

static void *conn_thread(void *argp) {
  ConnArg *arg = argp;
  Mapping *m = &arg->m;
  long start = time(NULL);
  char status[16384];
  int have_status = ts_status(status, sizeof status) == 0;

  /* 来源标注（与 forward.sh 一致；对端由 accept 直接拿到，不再猜 /proc） */
  char src[192];
  if (strncmp(arg->peer, "127.", 4) == 0) {
    snprintf(src, sizeof src, "本机/Serve转入(%s)", arg->peer);
  } else if (strncmp(arg->peer, "100.", 4) == 0) {
    char nm[128] = "";
    if (have_status && ts_lookup(status, arg->peer, 0, nm, sizeof nm) == 0 &&
        strspn(nm, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-") == strlen(nm))
      snprintf(src, sizeof src, "%s(%s)", nm, arg->peer);
    else
      snprintf(src, sizeof src, "尾网设备(%s)", arg->peer);
  } else if (arg->peer[0]) {
    snprintf(src, sizeof src, "局域网设备(%s)", arg->peer);
  } else {
    snprintf(src, sizeof src, "未知来源");
  }

  /* 目标解析：tailscale status -> DNS -> fallback（与 forward.sh 顺序一致） */
  char ip[64] = "";
  if (!(have_status && ts_lookup(status, m->node, 1, ip, sizeof ip) == 0)) {
    ip[0] = 0;
    if (dns_resolve(m->node, ip, sizeof ip) != 0) ip[0] = 0;
  }
  if (!valid_ipv4(ip) && valid_ipv4(m->fallback)) snprintf(ip, sizeof ip, "%s", m->fallback);

  char result[96];
  int ok = 0;
  if (!valid_ipv4(ip)) {
    snprintf(result, sizeof result, "失败(目标节点不在线)");
  } else {
    int ufd = connect_timeout(ip, m->tport, CONNECT_TIMEOUT);
    if (ufd < 0) {
      snprintf(result, sizeof result, "失败(连接目标失败:%s)", strerror(errno));
    } else {
      int one = 1;
      setsockopt(arg->cfd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
      int flags = fcntl(arg->cfd, F_GETFL, 0);
      fcntl(arg->cfd, F_SETFL, flags | O_NONBLOCK);
      flags = fcntl(ufd, F_GETFL, 0);
      fcntl(ufd, F_SETFL, flags | O_NONBLOCK);
      int rr = relay(arg->cfd, ufd);
      close(ufd);
      if (rr == 0) {
        snprintf(result, sizeof result, "成功");
        ok = 1;
      } else if (rr == 1) {
        snprintf(result, sizeof result, "失败(空闲超时)");
      } else {
        snprintf(result, sizeof result, "失败(转发中断)");
      }
    }
  }
  long dur = time(NULL) - start;
  if (dur < 0) dur = 0;
  char ts[32], line[640];
  ts_now(ts, sizeof ts);
  snprintf(line, sizeof line,
           "%s TS转发 来源=%s 映射=%s 本地端口=%d 目标=%s:%d 内容=TCP连接转发 结果=%s 时长=%ld秒",
           ts, src, m->name, m->lport, m->node, m->tport, result, dur);
  fwlog_line(line);
  stats_fw(ok, ok ? 0 : 1);
  close(arg->cfd);
  __sync_fetch_and_sub(&g_conn, 1);
  free(arg);
  return NULL;
}


/* ---------- UDP 会话（复刻 rev-proxy -proto udp） ---------- */
typedef struct {
  int used;
  int resolving;          /* 1 解析中（ufd=-1，数据报排队），0 已连接 */
  unsigned gen;           /* 槽位代次，防解析线程回填已回收槽位 */
  Listener *li;
  struct sockaddr_in client;
  int ufd;
  long last;
  int qn;
  unsigned char *q[UDP_QUEUE_MAX];
  size_t qlen[UDP_QUEUE_MAX];
} UdpSess;

static UdpSess g_usess[UDP_SESS_TOTAL];
static pthread_mutex_t g_udp_mu = PTHREAD_MUTEX_INITIALIZER;
static int g_wake[2] = {-1, -1}; /* 解析线程回填后唤醒主 poll 重建 fd 集 */

static void udp_wake(void) {
  if (g_wake[1] >= 0) { char c = 1; ssize_t r = write(g_wake[1], &c, 1); (void)r; }
}

/* 调用方须持 g_udp_mu */
static void udp_sess_free_locked(UdpSess *ss) {
  if (ss->ufd >= 0) close(ss->ufd);
  for (int i = 0; i < ss->qn; i++) free(ss->q[i]);
  unsigned gen = ss->gen + 1;
  memset(ss, 0, sizeof *ss);
  ss->gen = gen;
  ss->ufd = -1;
}

/* UDP 上游解析：字面 IP -> 15 秒缓存 -> tailscale status -> DNS -> fallback */
static int udp_resolve(Mapping *m, char *ip, size_t n) {
  ip[0] = 0;
  if (valid_ipv4(m->node)) { snprintf(ip, n, "%s", m->node); return 0; }
  pthread_mutex_lock(&g_udp_mu);
  if (m->udp_cache_ip[0] && time(NULL) - m->udp_cache_at < 15)
    snprintf(ip, n, "%s", m->udp_cache_ip);
  pthread_mutex_unlock(&g_udp_mu);
  if (ip[0]) return 0;
  char status[16384];
  if (ts_status(status, sizeof status) == 0)
    ts_lookup(status, m->node, 1, ip, n);
  if (!valid_ipv4(ip)) {
    ip[0] = 0;
    struct addrinfo hints, *res = NULL;
    memset(&hints, 0, sizeof hints);
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_DGRAM;
    if (getaddrinfo(m->node, NULL, &hints, &res) == 0 && res) {
      inet_ntop(AF_INET, &((struct sockaddr_in *)res->ai_addr)->sin_addr, ip, (socklen_t)n);
    }
    if (res) freeaddrinfo(res);
    if (!valid_ipv4(ip)) ip[0] = 0;
  }
  if (!ip[0] && valid_ipv4(m->fallback)) snprintf(ip, n, "%s", m->fallback);
  if (!ip[0]) return -1;
  pthread_mutex_lock(&g_udp_mu);
  snprintf(m->udp_cache_ip, sizeof m->udp_cache_ip, "%s", ip);
  m->udp_cache_at = time(NULL);
  pthread_mutex_unlock(&g_udp_mu);
  return 0;
}

typedef struct { int idx; unsigned gen; } UdpResolveArg;

static void *udp_resolve_thread(void *argp) {
  UdpResolveArg *arg = argp;
  UdpSess *ss = &g_usess[arg->idx];
  Mapping *m;
  pthread_mutex_lock(&g_udp_mu);
  if (!ss->used || ss->gen != arg->gen) {
    pthread_mutex_unlock(&g_udp_mu);
    free(arg);
    return NULL;
  }
  m = ss->li->m;
  pthread_mutex_unlock(&g_udp_mu);

  char ip[64] = "";
  int ufd = -1;
  if (udp_resolve(m, ip, sizeof ip) == 0) {
    ufd = socket(AF_INET, SOCK_DGRAM, 0);
    if (ufd >= 0) {
      struct sockaddr_in ua;
      memset(&ua, 0, sizeof ua);
      ua.sin_family = AF_INET;
      ua.sin_port = htons((uint16_t)m->tport);
      inet_pton(AF_INET, ip, &ua.sin_addr);
      if (connect(ufd, (struct sockaddr *)&ua, sizeof ua) < 0) {
        close(ufd);
        ufd = -1;
      } else {
        int flags = fcntl(ufd, F_GETFL, 0);
        fcntl(ufd, F_SETFL, flags | O_NONBLOCK);
      }
    }
  }
  pthread_mutex_lock(&g_udp_mu);
  if (!ss->used || ss->gen != arg->gen) {
    pthread_mutex_unlock(&g_udp_mu);
    if (ufd >= 0) close(ufd);
    free(arg);
    return NULL;
  }
  if (ufd < 0) {
    udp_log(m->name, "udp cannot resolve %s", m->node);
    udp_sess_free_locked(ss);
  } else {
    ss->ufd = ufd;
    ss->resolving = 0;
    ss->last = time(NULL);
    udp_log(m->name, "udp session -> %s:%d", ip, m->tport);
    for (int i = 0; i < ss->qn; i++) {
      ssize_t r = send(ufd, ss->q[i], ss->qlen[i], 0);
      (void)r; /* 非阻塞发送，失败丢包不关会话（首包后由正常路径判死） */
      free(ss->q[i]);
    }
    ss->qn = 0;
  }
  pthread_mutex_unlock(&g_udp_mu);
  udp_wake();
  free(arg);
  return NULL;
}

/* 监听 socket 收到数据报：找/建会话并转发。主线程调用。 */
static void udp_on_client(Listener *li) {
  static unsigned char buf[65535];
  for (int iter = 0; iter < 64; iter++) {
    struct sockaddr_in client;
    socklen_t clen = sizeof client;
    ssize_t n = recvfrom(li->fd, buf, sizeof buf, 0,
                         (struct sockaddr *)&client, &clen);
    if (n < 0) break; /* EAGAIN 排空或出错，下一轮 poll 再来 */
    pthread_mutex_lock(&g_udp_mu);
    UdpSess *ss = NULL, *free_s = NULL;
    int per_map = 0;
    for (int i = 0; i < UDP_SESS_TOTAL; i++) {
      if (!g_usess[i].used) { if (!free_s) free_s = &g_usess[i]; continue; }
      if (g_usess[i].li != li) continue;
      per_map++;
      if (g_usess[i].client.sin_addr.s_addr == client.sin_addr.s_addr &&
          g_usess[i].client.sin_port == client.sin_port)
        ss = &g_usess[i];
    }
    if (!ss) {
      if (!free_s || per_map >= UDP_SESS_PER_MAP) {
        udp_log(li->m->name, "udp sessions full");
        pthread_mutex_unlock(&g_udp_mu);
        continue;
      }
      ss = free_s;
      unsigned gen = ss->gen;
      memset(ss, 0, sizeof *ss);
      ss->gen = gen;
      ss->used = 1;
      ss->resolving = 1;
      ss->li = li;
      ss->client = client;
      ss->ufd = -1;
      ss->last = time(NULL);
      UdpResolveArg *arg = malloc(sizeof *arg);
      pthread_t th;
      if (arg) { arg->idx = (int)(ss - g_usess); arg->gen = gen; }
      if (!arg || pthread_create(&th, NULL, udp_resolve_thread, arg) != 0) {
        free(arg);
        udp_sess_free_locked(ss);
        pthread_mutex_unlock(&g_udp_mu);
        continue;
      }
      pthread_detach(th);
    }
    ss->last = time(NULL);
    if (ss->resolving) {
      if (ss->qn < UDP_QUEUE_MAX) {
        unsigned char *copy = malloc(n > 0 ? (size_t)n : 1);
        if (copy) {
          memcpy(copy, buf, (size_t)n);
          ss->q[ss->qn] = copy;
          ss->qlen[ss->qn] = (size_t)n;
          ss->qn++;
        }
      } /* 队列满丢包，与 UDP 语义一致 */
    } else if (send(ss->ufd, buf, (size_t)n, 0) < 0 &&
               errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
      udp_sess_free_locked(ss); /* 与 rev-proxy 一致：上游发送失败关会话 */
    }
    pthread_mutex_unlock(&g_udp_mu);
  }
}

/* 上游 socket 可读：回包给来源。主线程调用。 */
static void udp_on_upstream(int idx) {
  static unsigned char buf[65535];
  for (int iter = 0; iter < 64; iter++) {
    pthread_mutex_lock(&g_udp_mu);
    UdpSess *ss = &g_usess[idx];
    if (!ss->used || ss->resolving || ss->ufd < 0) {
      pthread_mutex_unlock(&g_udp_mu);
      return;
    }
    ssize_t n = recv(ss->ufd, buf, sizeof buf, 0);
    if (n > 0) {
      ss->last = time(NULL);
      if (ss->li->fd >= 0) {
        ssize_t r = sendto(ss->li->fd, buf, (size_t)n, 0,
                           (struct sockaddr *)&ss->client, sizeof ss->client);
        (void)r;
      }
      pthread_mutex_unlock(&g_udp_mu);
      continue;
    }
    if (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
      /* ICMP 拒绝等：关会话防 POLLERR 空转（旧版靠空闲回收，此处提前，行为等价偏快） */
      udp_sess_free_locked(ss);
    }
    pthread_mutex_unlock(&g_udp_mu);
    return;
  }
}

/* 空闲回收：已连接 120 秒（rev-proxy 同口径）；解析中 60 秒兜底防线程卡死占槽 */
static void udp_reap(long now) {
  pthread_mutex_lock(&g_udp_mu);
  for (int i = 0; i < UDP_SESS_TOTAL; i++) {
    UdpSess *ss = &g_usess[i];
    if (!ss->used) continue;
    long limit = ss->resolving ? 60 : g_udp_idle;
    if (now - ss->last > limit) udp_sess_free_locked(ss);
  }
  pthread_mutex_unlock(&g_udp_mu);
}

static int bind_listener(Listener *li) {
  int fd = socket(AF_INET, li->is_udp ? SOCK_DGRAM : SOCK_STREAM, 0);
  if (fd < 0) return -1;
  int one = 1;
  if (!li->is_udp) /* UDP 不设 REUSEADDR：同端口冲突要如实 bind 失败（rev-proxy 同口径） */
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
  struct sockaddr_in sa;
  memset(&sa, 0, sizeof sa);
  sa.sin_family = AF_INET;
  sa.sin_port = htons((uint16_t)li->m->lport);
  if (inet_pton(AF_INET, li->addr, &sa.sin_addr) != 1) {
    close(fd);
    errno = EINVAL;
    return -1;
  }
  if (bind(fd, (struct sockaddr *)&sa, sizeof sa) != 0 ||
      (!li->is_udp && listen(fd, 128) != 0)) {
    int e = errno;
    close(fd);
    errno = e;
    return -1;
  }
  int flags = fcntl(fd, F_GETFL, 0);
  fcntl(fd, F_SETFL, flags | O_NONBLOCK);
  li->fd = fd;
  li->fails = 0;
  return 0;
}

static int backoff_delay(int fails) {
  int d = 5;
  for (int i = 1; i < fails && d < 60; i++) d *= 2;
  return d > 60 ? 60 : d;
}

static int parse_spec(const char *path) {
  FILE *f = fopen(path, "r");
  if (!f) return -1;
  char line[512];
  while (fgets(line, sizeof line, f) && g_nmaps < MAX_LISTENERS) {
    line[strcspn(line, "\r\n")] = 0;
    if (!line[0] || line[0] == '#') continue;
    Mapping *m = &g_maps[g_nmaps];
    memset(m, 0, sizeof *m);
    /* 手动切分保留空字段（fallback 可空，strtok 会吞掉连续分隔符导致错位） */
    char *tok[8];
    int nt = 0;
    tok[nt++] = line;
    for (char *p = line; *p && nt < 8; p++) {
      if (*p == '|') {
        *p = 0;
        tok[nt++] = p + 1;
      }
    }
    if (nt < 6) continue;
    snprintf(m->name, sizeof m->name, "%s", tok[0]);
    m->lport = atoi(tok[1]);
    snprintf(m->node, sizeof m->node, "%s", tok[2]);
    m->tport = atoi(tok[3]);
    snprintf(m->fallback, sizeof m->fallback, "%s", tok[4]);
    snprintf(m->bindaddr, sizeof m->bindaddr, "%s", tok[5]);
    m->extra127 = nt >= 7 ? atoi(tok[6]) : 0;
    m->proto = PROTO_TCP;
    if (nt >= 8) {
      if (strcmp(tok[7], "udp") == 0) m->proto = PROTO_UDP;
      else if (strcmp(tok[7], "both") == 0) m->proto = PROTO_BOTH;
      else if (strcmp(tok[7], "tcp") != 0) continue;
    }
    if (m->lport < 1 || m->lport > 65535 || m->tport < 1 || m->tport > 65535) continue;
    if (!valid_ipv4(m->bindaddr)) continue;
    if (strspn(m->name, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-") != strlen(m->name))
      continue;
    if (strspn(m->node, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-") != strlen(m->node))
      continue;
    /* 同协议同地址同端口重复行只留第一条，防第二条 bind 永远失败刷退避日志；
     * TCP 与 UDP 同端口不冲突（不同协议），both 与单协议重叠按分量判重 */
    int dup = 0;
    for (int i = 0; i < g_nmaps && !dup; i++) {
      Mapping *o = &g_maps[i];
      if (o->lport != m->lport || strcmp(o->bindaddr, m->bindaddr) != 0) continue;
      int o_tcp = o->proto != PROTO_UDP, o_udp = o->proto != PROTO_TCP;
      int m_tcp = m->proto != PROTO_UDP, m_udp = m->proto != PROTO_TCP;
      if ((o_tcp && m_tcp) || (o_udp && m_udp)) dup = 1;
    }
    if (dup) continue;
    g_nmaps++;
  }
  fclose(f);
  for (int i = 0; i < g_nmaps; i++) {
    if (g_maps[i].proto != PROTO_UDP) {
      Listener *li = &g_lis[g_nlis++];
      li->m = &g_maps[i];
      snprintf(li->addr, sizeof li->addr, "%s", g_maps[i].bindaddr);
      li->fd = -1;
      li->is_udp = 0;
      if (g_maps[i].extra127 && strcmp(g_maps[i].bindaddr, "127.0.0.1") != 0) {
        Listener *ex = &g_lis[g_nlis++];
        ex->m = &g_maps[i];
        snprintf(ex->addr, sizeof ex->addr, "127.0.0.1");
        ex->fd = -1;
        ex->is_udp = 0;
      }
    }
    if (g_maps[i].proto != PROTO_TCP) {
      /* UDP 与旧版一致只听 bindaddr（bind=both 不加 127 路，Serve 无 UDP 回环需求） */
      Listener *li = &g_lis[g_nlis++];
      li->m = &g_maps[i];
      snprintf(li->addr, sizeof li->addr, "%s", g_maps[i].bindaddr);
      li->fd = -1;
      li->is_udp = 1;
    }
  }
  return 0;
}

int main(int argc, char **argv) {
  const char *spec = NULL;
  for (int i = 1; i + 1 < argc; i += 2) {
    if (strcmp(argv[i], "-spec") == 0) spec = argv[i + 1];
    else if (strcmp(argv[i], "-log") == 0) snprintf(g_logpath, sizeof g_logpath, "%s", argv[i + 1]);
    else if (strcmp(argv[i], "-moddir") == 0) snprintf(g_moddir, sizeof g_moddir, "%s", argv[i + 1]);
  }
  const char *e;
  /* env 改名 NET_MUX_*，旧 TCP_MUX_* 兼容兜底（改名前的部署脚本/测试） */
  if ((e = getenv("NET_MUX_TAILSCALE")) || (e = getenv("TCP_MUX_TAILSCALE")))
    snprintf(g_tailscale, sizeof g_tailscale, "%s", e);
  if (((e = getenv("NET_MUX_IDLE")) || (e = getenv("TCP_MUX_IDLE"))) && atoi(e) > 0) g_idle = atoi(e);
  if (((e = getenv("NET_MUX_MAXCONN")) || (e = getenv("TCP_MUX_MAXCONN"))) && atoi(e) > 0) g_maxconn = atoi(e);
  if (((e = getenv("NET_MUX_UDP_IDLE")) || (e = getenv("TCP_MUX_UDP_IDLE"))) && atoi(e) > 0) g_udp_idle = atoi(e);
  for (int i = 0; i < UDP_SESS_TOTAL; i++) g_usess[i].ufd = -1;
  if (pipe(g_wake) == 0) {
    int fl = fcntl(g_wake[0], F_GETFL, 0);
    fcntl(g_wake[0], F_SETFL, fl | O_NONBLOCK);
    fl = fcntl(g_wake[1], F_GETFL, 0);
    fcntl(g_wake[1], F_SETFL, fl | O_NONBLOCK);
  } else {
    g_wake[0] = g_wake[1] = -1; /* 无唤醒管道则靠 poll 5 秒超时兜底 */
  }
  if (!spec || parse_spec(spec) != 0 || g_nmaps == 0) {
    fprintf(stderr, "net-mux: spec 无效或无映射\n");
    return 1;
  }
  signal(SIGPIPE, SIG_IGN);
  signal(SIGCHLD, SIG_IGN); /* stats.sh 子进程自动回收 */
  mux_log("启动 pid=%d 映射=%d 监听=%d", (int)getpid(), g_nmaps, g_nlis);

  while (1) {
    long now = time(NULL);
    struct pollfd pf[MAX_LISTENERS * 3 + UDP_SESS_TOTAL + 1];
    int idx[MAX_LISTENERS * 3 + UDP_SESS_TOTAL + 1];
    int kind[MAX_LISTENERS * 3 + UDP_SESS_TOTAL + 1]; /* 0 监听 1 UDP会话上游 2 唤醒 */
    int np = 0;
    udp_reap(now);
    long next_wake = now + 5;
    for (int i = 0; i < g_nlis; i++) {
      Listener *li = &g_lis[i];
      if (li->fd < 0) {
        if (now >= li->next_retry) {
          if (bind_listener(li) != 0) {
            li->fails++;
            int d = backoff_delay(li->fails);
            li->next_retry = now + d;
            mux_log("映射=%s %s监听 %s:%d 失败(%s)，%d秒后重试",
                    li->m->name, li->is_udp ? "UDP" : "",
                    li->addr, li->m->lport, strerror(errno), d);
          } else if (li->is_udp) {
            udp_log(li->m->name, "udp %s:%d -> %s:%d fallback=%s idle-timeout=%ds",
                    li->addr, li->m->lport, li->m->node, li->m->tport,
                    li->m->fallback, g_udp_idle);
          } else {
            mux_log("映射=%s 监听 %s:%d -> %s:%d", li->m->name, li->addr,
                    li->m->lport, li->m->node, li->m->tport);
          }
        }
        if (li->fd < 0 && li->next_retry < next_wake) next_wake = li->next_retry;
      }
      if (li->fd >= 0) {
        pf[np].fd = li->fd;
        pf[np].events = POLLIN;
        idx[np] = i;
        kind[np] = 0;
        np++;
      }
    }
    pthread_mutex_lock(&g_udp_mu);
    for (int i = 0; i < UDP_SESS_TOTAL; i++) {
      if (g_usess[i].used && !g_usess[i].resolving && g_usess[i].ufd >= 0) {
        pf[np].fd = g_usess[i].ufd;
        pf[np].events = POLLIN;
        idx[np] = i;
        kind[np] = 1;
        np++;
      }
    }
    pthread_mutex_unlock(&g_udp_mu);
    if (g_wake[0] >= 0) {
      pf[np].fd = g_wake[0];
      pf[np].events = POLLIN;
      idx[np] = -1;
      kind[np] = 2;
      np++;
    }
    int timeout_ms = (int)((next_wake - now) * 1000);
    if (timeout_ms < 100) timeout_ms = 100;
    if (timeout_ms > 5000) timeout_ms = 5000;
    int r = poll(pf, np, timeout_ms);
    udp_reap(time(NULL)); /* poll 返回后先回收过期会话再处理（rev-proxy 同序） */
    if (r < 0) {
      if (errno == EINTR) continue;
      mux_log("poll 失败(%s)", strerror(errno));
      sleep(1);
      continue;
    }
    for (int k = 0; k < np; k++) {
      if (kind[k] == 2) {
        if (pf[k].revents & POLLIN) {
          char drain[64];
          ssize_t r;
          while ((r = read(g_wake[0], drain, sizeof drain)) > 0) {}
          (void)r;
        }
        continue;
      }
      if (kind[k] == 1) {
        if (pf[k].revents & (POLLIN | POLLERR)) udp_on_upstream(idx[k]);
        continue;
      }
      if (!(pf[k].revents & POLLIN)) continue;
      Listener *li = &g_lis[idx[k]];
      if (li->is_udp) {
        udp_on_client(li);
        continue;
      }
      while (1) {
        struct sockaddr_in pa;
        socklen_t pl = sizeof pa;
        int cfd = accept(li->fd, (struct sockaddr *)&pa, &pl);
        if (cfd < 0) break;
        if (__sync_fetch_and_add(&g_conn, 1) >= g_maxconn) {
          __sync_fetch_and_sub(&g_conn, 1);
          mux_log("映射=%s 连接数达上限 %d，拒绝新连接", li->m->name, g_maxconn);
          close(cfd);
          continue;
        }
        ConnArg *arg = calloc(1, sizeof *arg);
        if (!arg) {
          __sync_fetch_and_sub(&g_conn, 1);
          close(cfd);
          continue;
        }
        arg->m = *li->m;
        arg->cfd = cfd;
        inet_ntop(AF_INET, &pa.sin_addr, arg->peer, sizeof arg->peer);
        pthread_t th;
        if (pthread_create(&th, NULL, conn_thread, arg) != 0) {
          __sync_fetch_and_sub(&g_conn, 1);
          close(cfd);
          free(arg);
          continue;
        }
        pthread_detach(th);
      }
    }
  }
  return 0;
}
