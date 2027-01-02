/* rev-proxy.c - C port of bin-src/rev-proxy.go (通用转发).
 * TCP mode: HTTP/1.1 reverse proxy for one mapping row. Scheme auto =
 * HTTPS preferred (bare TLS probe, cached, background refresh) with
 * plain-HTTP fallback. Probe is tri-state: TCP connect failure means
 * "unknown" and never downgrades to plaintext (previous scheme kept;
 * no scheme yet = 502, nothing sent). Only a TCP-accepted-but-TLS-
 * rejected probe positively means plain HTTP; sending an Authorization
 * header then is logged, and a https->http flip retry never replays a
 * request carrying Authorization in plaintext. A failed attempt is
 * retried once only when the scheme actually flipped and either
 * nothing was sent upstream or the method is idempotent, so a write
 * is never replayed against a server that may have taken it. Host rewrite: empty = upstream,
 * "-" = keep original. A Serve path prefix equal to the mapping name
 * is stripped. Upstream TLS may use a self CA: chain verification is
 * off, the leaf SAN is checked against the upstream host and its
 * fingerprint logged (same policy as the Go original).
 * UDP mode (-proto udp): raw datagram forwarding, one upstream socket
 * per client source, upstream resolved per session (literal IP ->
 * tailscale status node name -> DNS -> fallback), idle reaped.
 *
 * Differences from Go: request body is buffered with a 64MB cap
 * (Go buffered unbounded); one request per client connection
 * (Connection: close), responses stream through unmodified.
 */
#define _POSIX_C_SOURCE 200809L
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#include "mbedtls/ctr_drbg.h"
#include "mbedtls/entropy.h"
#include "mbedtls/net_sockets.h"
#include "mbedtls/sha256.h"
#include "mbedtls/ssl.h"
#include "mbedtls/x509_crt.h"

static char g_name[128] = "";
static void logmsg(const char *fmt, ...) {
    char ts[32]; time_t t = time(NULL); struct tm tmv;
    localtime_r(&t, &tmv); strftime(ts, sizeof ts, "%Y/%m/%d %H:%M:%S", &tmv);
    fprintf(stderr, "rev-proxy[%s] %s ", g_name, ts);
    va_list ap; va_start(ap, fmt); vfprintf(stderr, fmt, ap); va_end(ap);
    fputc('\n', stderr); fflush(stderr);
}

/* ---------- dynamic buffer ---------- */
typedef struct { unsigned char *p; size_t len, cap; } buf_t;
static bool buf_add(buf_t *b, const void *d, size_t n) {
    if (n > SIZE_MAX - b->len - 1) return false;
    if (b->len + n + 1 > b->cap) {
        size_t nc = b->cap ? b->cap : 8192;
        while (nc < b->len + n + 1) {
            if (nc > SIZE_MAX / 2) return false;
            nc *= 2;
        }
        unsigned char *np = realloc(b->p, nc);
        if (!np) return false;
        b->p = np; b->cap = nc;
    }
    memcpy(b->p + b->len, d, n); b->len += n; b->p[b->len] = 0;
    return true;
}
static bool buf_adds(buf_t *b, const char *s) { return buf_add(b, s, strlen(s)); }

/* ---------- socket helpers ---------- */
static int set_timeout(int fd, int sec) {
    struct timeval tv = { sec, 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
    return fd;
}
static void set_timeout_ms(int fd, int64_t ms) {
    if (ms < 1) ms = 1;
    struct timeval tv = { (time_t)(ms / 1000), (suseconds_t)(ms % 1000) * 1000 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
}
static int64_t now_ms(void) {
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}
static bool send_all(int fd, const void *d, size_t n) {
    const unsigned char *p = d;
    while (n) { ssize_t w = send(fd, p, n, MSG_NOSIGNAL);
        if (w < 0) { if (errno == EINTR) continue; return false; }
        p += w; n -= (size_t)w; }
    return true;
}
/* resolve host (IP or name) and connect TCP with timeout; -1 on failure */
static int tcp_connect(const char *host, int port, int timeout_sec) {
    char ps[16]; snprintf(ps, sizeof ps, "%d", port);
    struct addrinfo hints = {0}, *res = NULL;
    hints.ai_socktype = SOCK_STREAM; hints.ai_family = AF_UNSPEC;
    if (getaddrinfo(host, ps, &hints, &res) != 0) return -1;
    int fd = -1;
    for (struct addrinfo *ai = res; ai; ai = ai->ai_next) {
        fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
        if (fd < 0) continue;
        int fl = fcntl(fd, F_GETFL, 0);
        fcntl(fd, F_SETFL, fl | O_NONBLOCK);
        int r = connect(fd, ai->ai_addr, ai->ai_addrlen);
        if (r < 0 && errno == EINPROGRESS) {
            struct pollfd pfd = { fd, POLLOUT, 0 };
            r = poll(&pfd, 1, timeout_sec * 1000);
            int err = 0; socklen_t el = sizeof err;
            if (r <= 0 || getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &el) < 0 || err)
                r = -1; else r = 0;
        }
        fcntl(fd, F_SETFL, fl);
        if (r == 0) break;
        close(fd); fd = -1;
    }
    freeaddrinfo(res);
    if (fd >= 0) { int one = 1; setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one); }
    return fd;
}
static int listen_tcp(const char *addr) {
    char host[256]; int port;
    const char *c = strrchr(addr, ':');
    if (!c || (size_t)(c - addr) >= sizeof host) return -1;
    memcpy(host, addr, c - addr); host[c - addr] = 0;
    port = atoi(c + 1);
    if (port < 1 || port > 65535) return -1;
    struct addrinfo hints = {0}, *res = NULL; char ps[16];
    snprintf(ps, sizeof ps, "%d", port);
    hints.ai_socktype = SOCK_STREAM; hints.ai_flags = AI_PASSIVE;
    if (getaddrinfo(host[0] ? host : NULL, ps, &hints, &res) != 0) return -1;
    int fd = -1;
    for (struct addrinfo *ai = res; ai; ai = ai->ai_next) {
        fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
        if (fd < 0) continue;
        int one = 1; setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
        if (bind(fd, ai->ai_addr, ai->ai_addrlen) == 0 && listen(fd, 128) == 0) break;
        close(fd); fd = -1;
    }
    freeaddrinfo(res);
    return fd;
}
static bool split_hostport(const char *s, char *host, size_t hcap, int *port) {
    const char *c = strrchr(s, ':');
    if (!c || c == s || (size_t)(c - s) >= hcap) return false;
    memcpy(host, s, c - s); host[c - s] = 0;
    char *end; long p = strtol(c + 1, &end, 10);
    if (*end || p < 1 || p > 65535) return false;
    *port = (int)p; return true;
}

/* ---------- TLS (mbedTLS, verify-none + SAN check like Go) ---------- */
static mbedtls_entropy_context g_entropy;
static mbedtls_ctr_drbg_context g_drbg;
static pthread_mutex_t g_tls_mu = PTHREAD_MUTEX_INITIALIZER;
static char g_cert_fp[32] = "";

typedef struct {
    int fd;
    bool tls;          /* handshake completed */
    bool tls_init;     /* ssl/conf initialized, must be freed even on failure */
    int io_timeout_sec;/* stall budget for one TLS read/write call */
    int64_t deadline_ms; /* monotonic deadline for current TLS op, 0 = none */
    mbedtls_ssl_context ssl;
    mbedtls_ssl_config conf;
} conn_t;

/* BIO ctx is the conn_t itself so each blocking send/recv is capped at the
 * time left to the operation deadline: a socket timeout (EAGAIN -> WANT_*)
 * or a peer trickling bytes can no longer stretch one handshake/read/write
 * past its deadline, however often mbedTLS retries the BIO. */
static bool bio_arm_deadline(conn_t *c) {
    if (!c->deadline_ms) return true;
    int64_t left = c->deadline_ms - now_ms();
    if (left <= 0) return false;
    set_timeout_ms(c->fd, left);
    return true;
}
static int bio_send(void *ctx, const unsigned char *buf, size_t len) {
    conn_t *c = ctx;
    if (!bio_arm_deadline(c)) return MBEDTLS_ERR_NET_SEND_FAILED;
    ssize_t w = send(c->fd, buf, len, MSG_NOSIGNAL);
    if (w < 0) return (errno == EAGAIN || errno == EWOULDBLOCK) ? MBEDTLS_ERR_SSL_WANT_WRITE : MBEDTLS_ERR_NET_SEND_FAILED;
    return (int)w;
}
static int bio_recv(void *ctx, unsigned char *buf, size_t len) {
    conn_t *c = ctx;
    if (!bio_arm_deadline(c)) return MBEDTLS_ERR_NET_RECV_FAILED;
    ssize_t r = recv(c->fd, buf, len, 0);
    if (r < 0) return (errno == EAGAIN || errno == EWOULDBLOCK) ? MBEDTLS_ERR_SSL_WANT_READ : MBEDTLS_ERR_NET_RECV_FAILED;
    if (r == 0) return MBEDTLS_ERR_SSL_CONN_EOF;
    return (int)r;
}
static void check_cert(conn_t *c, const char *host) {
    const mbedtls_x509_crt *cert = mbedtls_ssl_get_peer_cert(&c->ssl);
    if (!cert) return;
    bool ok = false;
    struct in_addr ia; struct in6_addr ia6;
    bool is_ip = inet_pton(AF_INET, host, &ia) == 1 || inet_pton(AF_INET6, host, &ia6) == 1;
    for (const mbedtls_x509_sequence *s = &cert->subject_alt_names; s; s = s->next) {
        char san[256]; size_t n = s->buf.len < sizeof san - 1 ? s->buf.len : sizeof san - 1;
        /* IP SANs are raw bytes, DNS SANs are IA5 strings */
        if (is_ip) {
            if ((s->buf.len == 4 && memcmp(s->buf.p, &ia, 4) == 0) ||
                (s->buf.len == 16 && memcmp(s->buf.p, &ia6, 16) == 0)) ok = true;
        } else {
            memcpy(san, s->buf.p, n); san[n] = 0;
            if (strcasecmp(san, host) == 0) ok = true;
        }
        if (!s->next) break;
    }
    if (!ok) logmsg("upstream cert SANs do not include %s (continuing, self CA)", host);
    unsigned char sum[32];
    mbedtls_sha256(cert->raw.p, cert->raw.len, sum, 0);
    char fp[17]; for (int i = 0; i < 8; i++) sprintf(fp + i * 2, "%02x", sum[i]);
    pthread_mutex_lock(&g_tls_mu);
    if (strcmp(fp, g_cert_fp)) { strcpy(g_cert_fp, fp); logmsg("upstream TLS cert fingerprint %s…", fp); }
    pthread_mutex_unlock(&g_tls_mu);
}
/* timeout_sec bounds the whole handshake, not each BIO wait. On failure
 * ssl/conf stay initialized (tls_init) for conn_close to free: the old code
 * returned without freeing and conn_close only freed on success, so every
 * failed probe/attempt (picker probes every 10s) leaked both contexts. */
static bool conn_tls_start(conn_t *c, const char *host, int timeout_sec) {
    mbedtls_ssl_init(&c->ssl); mbedtls_ssl_config_init(&c->conf);
    c->tls_init = true;
    if (mbedtls_ssl_config_defaults(&c->conf, MBEDTLS_SSL_IS_CLIENT,
            MBEDTLS_SSL_TRANSPORT_STREAM, MBEDTLS_SSL_PRESET_DEFAULT) != 0) return false;
    mbedtls_ssl_conf_authmode(&c->conf, MBEDTLS_SSL_VERIFY_NONE);
    mbedtls_ssl_conf_rng(&c->conf, mbedtls_ctr_drbg_random, &g_drbg);
    /* HTTP/1.1 only, no h2 (Go ForceAttemptHTTP2=false) */
    static const char *alpn[] = { "http/1.1", NULL };
    mbedtls_ssl_conf_alpn_protocols(&c->conf, alpn);
    if (mbedtls_ssl_setup(&c->ssl, &c->conf) != 0) return false;
    if (mbedtls_ssl_set_hostname(&c->ssl, host) != 0) return false;
    mbedtls_ssl_set_bio(&c->ssl, c, bio_send, bio_recv, NULL);
    c->deadline_ms = now_ms() + (int64_t)timeout_sec * 1000;
    int r;
    while ((r = mbedtls_ssl_handshake(&c->ssl)) != 0) {
        if (r != MBEDTLS_ERR_SSL_WANT_READ && r != MBEDTLS_ERR_SSL_WANT_WRITE) break;
        if (now_ms() >= c->deadline_ms) { r = MBEDTLS_ERR_SSL_TIMEOUT; break; }
    }
    c->deadline_ms = 0;
    if (r != 0) return false;
    c->tls = true;
    check_cert(c, host);
    return true;
}
static bool conn_write(conn_t *c, const void *d, size_t n) {
    if (!c->tls) return send_all(c->fd, d, n);
    const unsigned char *p = d;
    /* stall budget, renewed on progress: a slow-but-moving upload may take
     * longer than io_timeout_sec in total, a stuck one may not */
    c->deadline_ms = now_ms() + (int64_t)c->io_timeout_sec * 1000;
    bool ok = true;
    while (n) { int w = mbedtls_ssl_write(&c->ssl, p, n);
        if (w == MBEDTLS_ERR_SSL_WANT_READ || w == MBEDTLS_ERR_SSL_WANT_WRITE) {
            if (now_ms() >= c->deadline_ms) { ok = false; break; }
            continue;
        }
        if (w <= 0) { ok = false; break; }
        p += w; n -= (size_t)w;
        c->deadline_ms = now_ms() + (int64_t)c->io_timeout_sec * 1000; }
    c->deadline_ms = 0;
    return ok;
}
static ssize_t conn_read(conn_t *c, void *d, size_t n) {
    if (!c->tls) return recv(c->fd, d, n, 0);
    /* one call = one stall budget; callers loop for streaming, and close
     * the connection on error, so a mid-record timeout is safe */
    c->deadline_ms = now_ms() + (int64_t)c->io_timeout_sec * 1000;
    ssize_t out;
    for (;;) { int r = mbedtls_ssl_read(&c->ssl, d, n);
        if (r == MBEDTLS_ERR_SSL_WANT_READ || r == MBEDTLS_ERR_SSL_WANT_WRITE) {
            if (now_ms() >= c->deadline_ms) { errno = ETIMEDOUT; out = -1; break; }
            continue;
        }
        if (r == MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY || r == MBEDTLS_ERR_SSL_CONN_EOF) out = 0;
        else out = r;
        break; }
    c->deadline_ms = 0;
    return out;
}
static void conn_close(conn_t *c) {
    if (c->tls) {
        /* close_notify must not stall on a dead peer: short deadline, and
         * the BIO caps its send at the time left */
        c->deadline_ms = now_ms() + 1000;
        mbedtls_ssl_close_notify(&c->ssl);
        c->deadline_ms = 0;
    }
    if (c->tls_init) { mbedtls_ssl_free(&c->ssl); mbedtls_ssl_config_free(&c->conf); }
    if (c->fd >= 0) close(c->fd);
    c->fd = -1; c->tls = false; c->tls_init = false;
}

/* ---------- scheme picker ---------- */
static char g_upstream[512], g_up_host[256], g_mode[16] = "auto", g_hostrw[512] = "";
static int g_up_port;
static pthread_mutex_t g_pick_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_probe_mu = PTHREAD_MUTEX_INITIALIZER;
static char g_scheme[8] = ""; static time_t g_checked_at = 0;

/* Tri-state probe: "https" = TLS handshake ok; "http" = TCP accepted but
 * TLS rejected (positively a plain server); "" = unknown (TCP connect
 * failed: upstream down/unreachable). Unknown must never be treated as
 * http: that silently downgraded Authorization-bearing requests to
 * plaintext whenever a probe transiently failed. */
static const char *probe_scheme(void) {
    int fd = tcp_connect(g_up_host, g_up_port, 3);
    if (fd < 0) return "";
    set_timeout(fd, 3);
    conn_t c = { .fd = fd, .tls = false, .io_timeout_sec = 3 };
    bool ok = conn_tls_start(&c, g_up_host, 3);
    conn_close(&c);
    return ok ? "https" : "http";
}
/* Caller-owned out buffer: the old picker_current returned a pointer to a
 * shared static, so concurrent client threads overwrote each other's
 * scheme between picker_current and attempt. Probes are serialized with
 * g_probe_mu so a slow stale probe cannot overwrite a newer result. */
static void picker_refresh(char *out, size_t cap) {
    if (!strcmp(g_mode, "https") || !strcmp(g_mode, "http")) {
        snprintf(out, cap, "%s", g_mode);
        return;
    }
    pthread_mutex_lock(&g_probe_mu);
    const char *s = probe_scheme();
    pthread_mutex_lock(&g_pick_mu);
    if (s[0]) {
        if (strcmp(s, g_scheme)) logmsg("upstream scheme -> %s (%s)", s, g_upstream);
        strcpy(g_scheme, s);
    } else if (g_scheme[0]) {
        logmsg("upstream probe failed, keeping scheme %s (no plaintext downgrade)", g_scheme);
    }
    g_checked_at = time(NULL);
    snprintf(out, cap, "%s", g_scheme);
    pthread_mutex_unlock(&g_pick_mu);
    pthread_mutex_unlock(&g_probe_mu);
}
static void picker_current(char *out, size_t cap) {
    if (!strcmp(g_mode, "https") || !strcmp(g_mode, "http")) {
        snprintf(out, cap, "%s", g_mode);
        return;
    }
    pthread_mutex_lock(&g_pick_mu);
    bool fresh = g_scheme[0] && time(NULL) - g_checked_at < 15;
    snprintf(out, cap, "%s", g_scheme);
    pthread_mutex_unlock(&g_pick_mu);
    if (!fresh) picker_refresh(out, cap);
}
static void *picker_thread(void *arg) {
    (void)arg;
    char cur[8];
    for (;;) { picker_refresh(cur, sizeof cur); sleep(10); }
    return NULL;
}

/* ---------- HTTP proxy ---------- */
#define HDR_CAP 65536
#define BODY_CAP (64u * 1024 * 1024)

typedef struct {
    char method[16], target[4096], version[16];
    buf_t headers;      /* raw header lines, CRLF separated, no trailing blank */
    buf_t body;
    bool has_body, upgrade;
    char client_ip[64];
} request_t;

static bool read_until(int fd, buf_t *b, const char *mark, size_t cap) {
    size_t ml = strlen(mark);
    unsigned char tmp[8192];
    for (;;) {
        if (b->len >= ml && memmem(b->p, b->len, mark, ml)) return true;
        if (b->len > cap) return false;
        ssize_t r = recv(fd, tmp, sizeof tmp, 0);
        if (r <= 0) return false;
        if (!buf_add(b, tmp, (size_t)r)) return false;
    }
}
/* Caller-owned buffer: the old __thread static was overwritten by the next
 * call in the same thread, so reading Transfer-Encoding then Content-Length
 * left both pointers naming the CL value and a chunked body with a CL was
 * read as CL bytes (truncated). Separate buffers keep TE+CL chunked. */
static bool header_get(const buf_t *h, const char *name, char *val, size_t cap) {
    size_t nl = strlen(name);
    const char *p = (const char *)h->p;
    while (p && *p) {
        const char *eol = strstr(p, "\r\n");
        size_t ll = eol ? (size_t)(eol - p) : strlen(p);
        if (ll > nl && p[nl] == ':' && strncasecmp(p, name, nl) == 0) {
            const char *v = p + nl + 1;
            while (*v == ' ' || *v == '\t') v++;
            size_t vl = (size_t)((p + ll) - v);
            if (vl >= cap) vl = cap - 1;
            memcpy(val, v, vl); val[vl] = 0;
            return true;
        }
        p = eol ? eol + 2 : NULL;
    }
    if (cap) val[0] = 0;
    return false;
}
static bool hop_by_hop(const char *name, size_t nl) {
    static const char *hop[] = { "connection", "proxy-connection", "keep-alive",
        "te", "trailer", "transfer-encoding", "proxy-authorization",
        "proxy-authenticate", "host", "content-length", "expect", NULL };
    for (int i = 0; hop[i]; i++)
        if (strlen(hop[i]) == nl && strncasecmp(name, hop[i], nl) == 0) return true;
    return false;
}

static bool read_request(int fd, request_t *req, buf_t *rest) {
    buf_t raw = {0};
    if (!read_until(fd, &raw, "\r\n\r\n", HDR_CAP)) { free(raw.p); return false; }
    char *hdr_end = memmem(raw.p, raw.len, "\r\n\r\n", 4);
    size_t hdr_len = (size_t)((unsigned char *)hdr_end - raw.p);
    /* first line */
    char *line_end = memmem(raw.p, hdr_len, "\r\n", 2);
    if (!line_end) { free(raw.p); return false; }
    *line_end = 0;
    if (sscanf((char *)raw.p, "%15s %4095s %15s", req->method, req->target, req->version) != 3) {
        free(raw.p); return false;
    }
    if (strncmp(req->version, "HTTP/", 5)) { free(raw.p); return false; }
    buf_add(&req->headers, line_end + 2, hdr_len - (size_t)((unsigned char *)line_end + 2 - raw.p));
    buf_adds(&req->headers, "\r\n");
    size_t body_off = hdr_len + 4;
    if (raw.len > body_off) buf_add(rest, raw.p + body_off, raw.len - body_off);
    free(raw.p);

    char expect[256], up[256], te[256], cl[64];
    bool has_expect = header_get(&req->headers, "Expect", expect, sizeof expect);
    if (has_expect && strcasestr(expect, "100-continue"))
        send_all(fd, "HTTP/1.1 100 Continue\r\n\r\n", 25);
    req->upgrade = header_get(&req->headers, "Upgrade", up, sizeof up) && up[0];

    bool has_te = header_get(&req->headers, "Transfer-Encoding", te, sizeof te);
    bool has_cl = header_get(&req->headers, "Content-Length", cl, sizeof cl);
    /* TE+CL both present: chunked wins (RFC 9112), CL is ignored below */
    if (has_te && strcasestr(te, "chunked")) {
        req->has_body = true;
        for (;;) {
            /* need a full chunk-size line in rest */
            while (!memmem(rest->p, rest->len, "\r\n", 2)) {
                unsigned char tmp[8192]; ssize_t r = recv(fd, tmp, sizeof tmp, 0);
                if (r <= 0) return false;
                buf_add(rest, tmp, (size_t)r);
                if (rest->len > BODY_CAP + HDR_CAP) return false;
            }
            char *eol = memmem(rest->p, rest->len, "\r\n", 2);
            long sz = strtol((char *)rest->p, NULL, 16);
            if (sz < 0 || req->body.len + (size_t)sz > BODY_CAP) return false;
            size_t off = (size_t)((unsigned char *)eol + 2 - rest->p);
            while (rest->len < off + (size_t)sz + 2) {
                unsigned char tmp[16384]; ssize_t r = recv(fd, tmp, sizeof tmp, 0);
                if (r <= 0) return false;
                buf_add(rest, tmp, (size_t)r);
            }
            if (sz == 0) break;
            buf_add(&req->body, rest->p + off, (size_t)sz);
            size_t used = off + (size_t)sz + 2;
            memmove(rest->p, rest->p + used, rest->len - used);
            rest->len -= used; if (rest->p) rest->p[rest->len] = 0;
        }
    } else if (has_cl) {
        long n = strtol(cl, NULL, 10);
        if (n < 0 || (size_t)n > BODY_CAP) return false;
        req->has_body = true;
        if (rest->len) buf_add(&req->body, rest->p, rest->len < (size_t)n ? rest->len : (size_t)n);
        while (req->body.len < (size_t)n) {
            unsigned char tmp[16384];
            size_t want = (size_t)n - req->body.len;
            if (want > sizeof tmp) want = sizeof tmp;
            ssize_t r = recv(fd, tmp, want, 0);
            if (r <= 0) return false;
            buf_add(&req->body, tmp, (size_t)r);
        }
    }
    return true;
}

/* one attempt; returns bytes relayed to client (>=0), -1 if failed before
 * anything was sent upstream (safe to retry on a flipped scheme), -2 if
 * the request may already have reached upstream but no response byte was
 * relayed (retry only for idempotent methods). */
#define ATTEMPT_FAIL_UNSENT (-1)
#define ATTEMPT_FAIL_SENT   (-2)
static long attempt(int cfd, request_t *req, const char *scheme) {
    int ufd = tcp_connect(g_up_host, g_up_port, 5);
    if (ufd < 0) return ATTEMPT_FAIL_UNSENT;
    set_timeout(ufd, 30);
    conn_t up = { .fd = ufd, .tls = false, .io_timeout_sec = 30 };
    if (!strcmp(scheme, "https")) {
        if (!conn_tls_start(&up, g_up_host, 10)) {
            conn_close(&up); return ATTEMPT_FAIL_UNSENT;
        }
        set_timeout(ufd, 30); /* BIO capped it at handshake time left */
    }
    /* path: strip /<name> prefix */
    const char *path = req->target;
    char pathbuf[4096];
    if (g_name[0]) {
        size_t nl = strlen(g_name);
        if (path[0] == '/' && strncmp(path + 1, g_name, nl) == 0 &&
            (path[1 + nl] == '/' || path[1 + nl] == '?' || path[1 + nl] == 0)) {
            snprintf(pathbuf, sizeof pathbuf, "%s", path + 1 + nl);
            if (!pathbuf[0]) strcpy(pathbuf, "/");
            path = pathbuf;
        }
    }
    buf_t out = {0};
    char line[4608];
    snprintf(line, sizeof line, "%s %s HTTP/1.1\r\n", req->method, path);
    buf_adds(&out, line);
    char hostbuf[512];
    const char *host = g_upstream;
    if (!strcmp(g_hostrw, "-")) {
        if (header_get(&req->headers, "Host", hostbuf, sizeof hostbuf) && hostbuf[0])
            host = hostbuf;
    } else if (g_hostrw[0]) host = g_hostrw;
    snprintf(line, sizeof line, "Host: %s\r\n", host);
    buf_adds(&out, line);
    /* copy headers minus hop-by-hop */
    const char *p = (const char *)req->headers.p;
    while (p && *p) {
        const char *eol = strstr(p, "\r\n");
        if (!eol) break;
        size_t ll = (size_t)(eol - p);
        const char *colon = memchr(p, ':', ll);
        if (colon && !hop_by_hop(p, (size_t)(colon - p))) {
            buf_add(&out, p, ll); buf_adds(&out, "\r\n");
        }
        p = eol + 2;
    }
    snprintf(line, sizeof line, "X-Forwarded-For: %s\r\n", req->client_ip);
    buf_adds(&out, line);
    if (req->has_body || req->body.len) {
        snprintf(line, sizeof line, "Content-Length: %zu\r\n", req->body.len);
        buf_adds(&out, line);
    }
    buf_adds(&out, req->upgrade ? "Connection: Upgrade\r\n\r\n" : "Connection: close\r\n\r\n");
    bool ok = conn_write(&up, out.p, out.len);
    free(out.p);
    if (ok && req->body.len) ok = conn_write(&up, req->body.p, req->body.len);
    if (!ok) { conn_close(&up); return ATTEMPT_FAIL_SENT; }

    if (req->upgrade) {
        /* raw bidirectional relay until either side closes */
        long total = 0;
        for (;;) {
            struct pollfd pf[2] = { { cfd, POLLIN, 0 }, { ufd, POLLIN, 0 } };
            if (poll(pf, 2, 60000) <= 0) break;
            unsigned char tmp[16384];
            if (pf[0].revents & POLLIN) {
                ssize_t r = recv(cfd, tmp, sizeof tmp, 0);
                if (r <= 0) break;
                if (!conn_write(&up, tmp, (size_t)r)) break;
            }
            if (pf[1].revents & POLLIN) {
                ssize_t r = conn_read(&up, tmp, sizeof tmp);
                if (r <= 0) break;
                if (!send_all(cfd, tmp, (size_t)r)) break;
                total += r;
            }
        }
        conn_close(&up);
        return total;
    }
    long total = 0;
    unsigned char tmp[16384];
    for (;;) {
        ssize_t r = conn_read(&up, tmp, sizeof tmp);
        if (r < 0) break;
        if (r == 0) break;
        if (!send_all(cfd, tmp, (size_t)r)) break;
        total += r;
    }
    conn_close(&up);
    /* Sent but zero response bytes (reset/EOF/timeout): not a success,
     * and not safe to replay a non-idempotent request. */
    return total ? total : ATTEMPT_FAIL_SENT;
}

#define MAX_CLIENTS 64
static atomic_int g_active_clients = 0;

static bool method_idempotent(const char *m) {
    static const char *idem[] = { "GET", "HEAD", "PUT", "DELETE",
                                  "OPTIONS", "TRACE", NULL };
    for (int i = 0; idem[i]; i++)
        if (!strcasecmp(m, idem[i])) return true;
    return false;
}

static void *client_thread(void *arg) {
    int cfd = (int)(intptr_t)arg;
    set_timeout(cfd, 15);
    request_t req = {0};
    struct sockaddr_in sa; socklen_t sl = sizeof sa;
    if (getpeername(cfd, (struct sockaddr *)&sa, &sl) == 0)
        inet_ntop(AF_INET, &sa.sin_addr, req.client_ip, sizeof req.client_ip);
    buf_t rest = {0};
    if (read_request(cfd, &req, &rest)) {
        char auth[64];
        bool sensitive = header_get(&req.headers, "Authorization",
                                    auth, sizeof auth) && auth[0];
        char scheme[8];
        picker_current(scheme, sizeof scheme);
        long r;
        if (!scheme[0]) {
            /* Probe unknown (upstream unreachable): never guess http and
             * send the request (possibly with Authorization) in plaintext. */
            logmsg("upstream scheme unknown (probe failed), refusing plaintext downgrade");
            r = ATTEMPT_FAIL_UNSENT;
        } else {
            if (!strcmp(g_mode, "auto") && !strcmp(scheme, "http") && sensitive)
                logmsg("WARNING: auto scheme is http (probe confirmed non-TLS upstream), sending Authorization in plaintext");
            r = attempt(cfd, &req, scheme);
        }
        if (r < 0 && !strcmp(g_mode, "auto")) {
            char flipped[8];
            picker_refresh(flipped, sizeof flipped);
            bool can = flipped[0] && strcmp(flipped, scheme) != 0;
            if (can && r == ATTEMPT_FAIL_SENT && !method_idempotent(req.method)) {
                logmsg("%s %s may have reached upstream, not replaying non-idempotent request via %s",
                       req.method, req.target, flipped);
                can = false;
            }
            if (can && scheme[0] && !strcmp(flipped, "http") && sensitive) {
                logmsg("refusing https->http downgrade retry with Authorization header");
                can = false;
            }
            if (can) {
                if (!strcmp(flipped, "http") && sensitive)
                    logmsg("WARNING: auto scheme is http (probe confirmed non-TLS upstream), sending Authorization in plaintext");
                logmsg("%s failed, retrying via %s", scheme[0] ? scheme : "unknown", flipped);
                r = attempt(cfd, &req, flipped);
            }
        }
        if (r < 0) {
            logmsg("upstream error: %s unreachable", g_upstream);
            const char *body = "{\"error\":\"upstream unreachable\"}\n";
            char hdr[256];
            int hl = snprintf(hdr, sizeof hdr,
                "HTTP/1.1 502 Bad Gateway\r\nContent-Type: text/plain; charset=utf-8\r\n"
                "Content-Length: %zu\r\nConnection: close\r\n\r\n", strlen(body));
            send_all(cfd, hdr, (size_t)hl);
            send_all(cfd, body, strlen(body));
        }
    }
    free(req.headers.p); free(req.body.p); free(rest.p);
    close(cfd);
    atomic_fetch_sub(&g_active_clients, 1);
    return NULL;
}

/* ---------- UDP forwarding ---------- */
static char g_fallback[128] = "";
static int g_udp_timeout = 120;

static bool tailnet_node_ip(const char *node, char *ip, size_t cap) {
    if (!node[0] || strpbrk(node, " \t/")) return false;
    FILE *f = popen("timeout 3 /data/adb/modules/ts_ssh_gateway/bin/tailscale status 2>/dev/null", "r");
    if (!f) return false;
    char line[1024]; bool found = false;
    while (fgets(line, sizeof line, f)) {
        char a[128], b[128];
        if (sscanf(line, "%127s %127s", a, b) == 2 && !strcmp(b, node)) {
            snprintf(ip, cap, "%s", a); found = true; break;
        }
    }
    pclose(f);
    return found;
}
typedef struct {
    int fd;                       /* upstream socket, -1 = free */
    struct sockaddr_storage client; socklen_t clen;
    time_t last;
} udp_sess_t;
#define UDP_MAX_SESS 256

static int run_udp(const char *listen, const char *upstream) {
    char uhost[256]; int uport;
    if (!split_hostport(upstream, uhost, sizeof uhost, &uport)) {
        logmsg("bad upstream %s", upstream); return 1;
    }
    char lhost[256]; int lport;
    if (!split_hostport(listen, lhost, sizeof lhost, &lport)) return 1;
    int lfd = socket(AF_INET, SOCK_DGRAM, 0);
    if (lfd < 0) return 1;
    struct sockaddr_in la = {0};
    la.sin_family = AF_INET; la.sin_port = htons((uint16_t)lport);
    if (inet_pton(AF_INET, lhost, &la.sin_addr) != 1) {
        /* Invalid listen address must fail, not silently bind 0.0.0.0
         * (all interfaces). Explicit 0.0.0.0 remains allowed. */
        logmsg("udp bad listen address %s", listen);
        close(lfd);
        return 1;
    }
    if (bind(lfd, (struct sockaddr *)&la, sizeof la) < 0) {
        logmsg("udp bind %s: %s", listen, strerror(errno)); return 1;
    }
    logmsg("udp %s -> %s fallback=%s idle-timeout=%ds", listen, upstream, g_fallback, g_udp_timeout);
    static udp_sess_t sess[UDP_MAX_SESS];
    for (int i = 0; i < UDP_MAX_SESS; i++) sess[i].fd = -1;
    char cached_ip[64] = ""; time_t cached_at = 0;
    unsigned char buf[65535];
    for (;;) {
        struct pollfd pf[UDP_MAX_SESS + 1];
        int idx[UDP_MAX_SESS + 1];
        pf[0] = (struct pollfd){ lfd, POLLIN, 0 }; idx[0] = -1;
        int nf = 1;
        for (int i = 0; i < UDP_MAX_SESS; i++) if (sess[i].fd >= 0) {
            pf[nf] = (struct pollfd){ sess[i].fd, POLLIN, 0 }; idx[nf++] = i;
        }
        int r = poll(pf, nf, 5000);
        time_t now = time(NULL);
        for (int i = 0; i < UDP_MAX_SESS; i++)
            if (sess[i].fd >= 0 && now - sess[i].last > g_udp_timeout) {
                close(sess[i].fd); sess[i].fd = -1;
            }
        if (r <= 0) continue;
        for (int k = 1; k < nf; k++) if (pf[k].revents & POLLIN) {
            udp_sess_t *s = &sess[idx[k]];
            ssize_t n = recv(s->fd, buf, sizeof buf, 0);
            if (n > 0) { sendto(lfd, buf, (size_t)n, 0,
                                 (struct sockaddr *)&s->client, s->clen);
                         s->last = now; }
        }
        if (!(pf[0].revents & POLLIN)) continue;
        struct sockaddr_storage client; socklen_t clen = sizeof client;
        ssize_t n = recvfrom(lfd, buf, sizeof buf, 0, (struct sockaddr *)&client, &clen);
        if (n < 0) continue;
        udp_sess_t *s = NULL, *free_s = NULL;
        for (int i = 0; i < UDP_MAX_SESS; i++) {
            if (sess[i].fd < 0) { if (!free_s) free_s = &sess[i]; continue; }
            if (sess[i].clen == clen && !memcmp(&sess[i].client, &client, clen)) { s = &sess[i]; break; }
        }
        if (!s) {
            if (!free_s) { logmsg("udp sessions full"); continue; }
            /* resolve upstream: IP -> tailnet name -> DNS -> fallback, cache 15s */
            char ip[64] = "";
            struct in_addr ia;
            if (inet_pton(AF_INET, uhost, &ia) == 1) snprintf(ip, sizeof ip, "%s", uhost);
            else if (cached_ip[0] && now - cached_at < 15) snprintf(ip, sizeof ip, "%s", cached_ip);
            else {
                if (!tailnet_node_ip(uhost, ip, sizeof ip)) {
                    struct addrinfo hints = {0}, *res = NULL;
                    hints.ai_socktype = SOCK_DGRAM; hints.ai_family = AF_INET;
                    if (getaddrinfo(uhost, NULL, &hints, &res) == 0 && res) {
                        inet_ntop(AF_INET, &((struct sockaddr_in *)res->ai_addr)->sin_addr, ip, sizeof ip);
                    }
                    if (res) freeaddrinfo(res);
                }
                if (!ip[0] && g_fallback[0]) snprintf(ip, sizeof ip, "%s", g_fallback);
                if (ip[0]) { snprintf(cached_ip, sizeof cached_ip, "%s", ip); cached_at = now; }
            }
            if (!ip[0]) { logmsg("udp cannot resolve %s", uhost); continue; }
            int ufd = socket(AF_INET, SOCK_DGRAM, 0);
            if (ufd < 0) continue;
            struct sockaddr_in ua = {0};
            ua.sin_family = AF_INET; ua.sin_port = htons((uint16_t)uport);
            if (inet_pton(AF_INET, ip, &ua.sin_addr) != 1) {
                logmsg("udp bad upstream address %s", ip);
                close(ufd);
                continue;
            }
            if (connect(ufd, (struct sockaddr *)&ua, sizeof ua) < 0) { close(ufd); continue; }
            s = free_s; s->fd = ufd; s->client = client; s->clen = clen;
            logmsg("udp session -> %s:%d", ip, uport);
        }
        s->last = now;
        if (send(s->fd, buf, (size_t)n, 0) < 0) { close(s->fd); s->fd = -1; }
    }
}

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);
    const char *listen = "127.0.0.1:9275", *proto = "tcp";
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i], *v = NULL;
        char key[32]; const char *eq = strchr(a, '=');
        if (a[0] != '-') continue;
        if (eq) { size_t kl = (size_t)(eq - a); if (kl >= sizeof key) kl = sizeof key - 1;
                  memcpy(key, a, kl); key[kl] = 0; v = eq + 1; a = key; }
        else if (i + 1 < argc) v = argv[++i];
        if (!v) continue;
        if (!strcmp(a, "-listen") || !strcmp(a, "--listen")) listen = v;
        else if (!strcmp(a, "-upstream") || !strcmp(a, "--upstream")) snprintf(g_upstream, sizeof g_upstream, "%s", v);
        else if (!strcmp(a, "-scheme") || !strcmp(a, "--scheme")) snprintf(g_mode, sizeof g_mode, "%s", v);
        else if (!strcmp(a, "-host") || !strcmp(a, "--host")) snprintf(g_hostrw, sizeof g_hostrw, "%s", v);
        else if (!strcmp(a, "-name") || !strcmp(a, "--name")) snprintf(g_name, sizeof g_name, "%s", v);
        else if (!strcmp(a, "-proto") || !strcmp(a, "--proto")) proto = v;
        else if (!strcmp(a, "-fallback") || !strcmp(a, "--fallback")) snprintf(g_fallback, sizeof g_fallback, "%s", v);
        else if (!strcmp(a, "-udp-timeout") || !strcmp(a, "--udp-timeout")) {
            long n = strtol(v, NULL, 10);
            if (strchr(v, 'm')) n *= 60;
            if (n > 0) g_udp_timeout = (int)n;
        }
    }
    if (!g_upstream[0]) { logmsg("-upstream required"); return 1; }
    if (!strcmp(proto, "udp")) return run_udp(listen, g_upstream);
    if (strcmp(g_mode, "auto") && strcmp(g_mode, "https") && strcmp(g_mode, "http"))
        strcpy(g_mode, "auto");
    if (!split_hostport(g_upstream, g_up_host, sizeof g_up_host, &g_up_port)) {
        logmsg("bad upstream %s", g_upstream); return 1;
    }
    mbedtls_entropy_init(&g_entropy);
    mbedtls_ctr_drbg_init(&g_drbg);
    if (mbedtls_ctr_drbg_seed(&g_drbg, mbedtls_entropy_func, &g_entropy,
                              (const unsigned char *)"rev-proxy", 9) != 0) {
        logmsg("drbg seed failed"); return 1;
    }
    if (!strcmp(g_mode, "auto")) {
        pthread_t th; pthread_create(&th, NULL, picker_thread, NULL); pthread_detach(th);
    }
    int lfd = listen_tcp(listen);
    if (lfd < 0) { logmsg("listen %s: %s", listen, strerror(errno)); return 1; }
    logmsg("%s -> %s scheme=%s host=%s", listen, g_upstream, g_mode, g_hostrw);
    for (;;) {
        int cfd = accept(lfd, NULL, NULL);
        if (cfd < 0) { if (errno == EINTR) continue; sleep(1); continue; }
        if (atomic_fetch_add(&g_active_clients, 1) >= MAX_CLIENTS) {
            atomic_fetch_sub(&g_active_clients, 1);
            logmsg("client limit %d reached, rejecting connection", MAX_CLIENTS);
            const char *busy = "HTTP/1.1 503 Service Unavailable\r\n"
                               "Content-Length: 0\r\nConnection: close\r\n\r\n";
            send_all(cfd, busy, strlen(busy));
            close(cfd);
            continue;
        }
        pthread_t th;
        if (pthread_create(&th, NULL, client_thread, (void *)(intptr_t)cfd) == 0)
            pthread_detach(th);
        else {
            atomic_fetch_sub(&g_active_clients, 1);
            close(cfd);
        }
    }
}
