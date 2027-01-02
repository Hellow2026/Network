/* mail-tool.c - full C port of bin-src/mail-tool.go (通用转发):
 * smtp (465 implicit TLS / STARTTLS enforced, AUTH PLAIN, attachments),
 * imap (993 / STARTTLS enforced, LOGIN, SELECT, UID SEARCH/FETCH,
 * -state UIDVALIDITY, -delete-uids to Trash, MIME snippet, modified UTF-7),
 * crypto (GWENC1 AES-256-GCM + PBKDF2), bark-enc (AES gcm|cbc|ecb).
 * Shared layer: route memory file, mihomo CONNECT proxy, DoH fallback,
 * direct/proxy smart order. Flags, env vars, output lines and exit codes
 * match the Go original. TLS verifies against the system CA store
 * (SSL_CERT_FILE / SSL_CERT_DIR, else /system/etc/security/cacerts),
 * like Go; a handshake or verification failure is fatal before any
 * password is sent.
 */
#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE
#include <arpa/inet.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "mbedtls/aes.h"
#include "mbedtls/base64.h"
#include "mbedtls/ctr_drbg.h"
#include "mbedtls/entropy.h"
#include "mbedtls/gcm.h"
#include "mbedtls/sha256.h"
#include "mbedtls/net_sockets.h"
#include "mbedtls/ssl.h"
#include "mbedtls/x509_crt.h"

/* ---------- dynamic buffer ---------- */
/* Short-lived CLI: OOM is fatal with a message instead of a NULL deref or a
 * half-grown array pair (literals/litlens) being written out of bounds. */
static void *xrealloc(void *p, size_t n) {
    void *np = realloc(p, n);
    if (!np) { fprintf(stderr, "out of memory\n"); exit(1); }
    return np;
}
static void *xmalloc(size_t n) { return xrealloc(NULL, n ? n : 1); }
typedef struct { unsigned char *p; size_t len, cap; } buf_t;
static bool buf_add(buf_t *b, const void *data, size_t n) {
    if (n > SIZE_MAX - b->len - 1) return false;
    if (b->len + n + 1 > b->cap) {
        size_t nc = b->cap ? b->cap : 4096;
        while (nc < b->len + n + 1) {
            if (nc > SIZE_MAX / 2) return false;
            nc *= 2;
        }
        unsigned char *np = realloc(b->p, nc);
        if (!np) return false;
        b->p = np; b->cap = nc;
    }
    memcpy(b->p + b->len, data, n);
    b->len += n;
    b->p[b->len] = 0;
    return true;
}
static bool buf_adds(buf_t *b, const char *s) { return buf_add(b, s, strlen(s)); }
static bool buf_addf(buf_t *b, const char *fmt, ...) {
    char tmp[4096];
    va_list ap; va_start(ap, fmt);
    int n = vsnprintf(tmp, sizeof tmp, fmt, ap);
    va_end(ap);
    if (n < 0) return false;
    if ((size_t)n < sizeof tmp) return buf_add(b, tmp, n);
    char *big = malloc(n + 1);
    if (!big) return false;
    va_start(ap, fmt);
    vsnprintf(big, n + 1, fmt, ap);
    va_end(ap);
    bool ok = buf_add(b, big, n);
    free(big);
    return ok;
}
static void buf_free(buf_t *b) { free(b->p); b->p = NULL; b->len = b->cap = 0; }
static char *xstrndup(const char *s, size_t n) {
    char *p = malloc(n + 1);
    if (!p) return NULL;
    memcpy(p, s, n); p[n] = 0;
    return p;
}
static char *xstrdup(const char *s) { return xstrndup(s, strlen(s)); }

/* last error text for connect/auth style messages */
static char g_err[1024];
static void set_err(const char *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    vsnprintf(g_err, sizeof g_err, fmt, ap);
    va_end(ap);
}

/* ---------- RNG ---------- */
static mbedtls_entropy_context g_entropy;
static mbedtls_ctr_drbg_context g_drbg;
static bool g_rng_ready;
static bool rng_init(void) {
    if (g_rng_ready) return true;
    mbedtls_entropy_init(&g_entropy);
    mbedtls_ctr_drbg_init(&g_drbg);
    g_rng_ready = mbedtls_ctr_drbg_seed(&g_drbg, mbedtls_entropy_func,
                                        &g_entropy,
                                        (const unsigned char *)"mail-tool",
                                        9) == 0;
    return g_rng_ready;
}
static bool rand_bytes(unsigned char *p, size_t n) {
    return rng_init() && mbedtls_ctr_drbg_random(&g_drbg, p, n) == 0;
}

/* ---------- base64 (Go StdEncoding semantics, tolerant decode) ---------- */
static char *b64_encode(const unsigned char *in, size_t len) {
    size_t cap = 4 * ((len + 2) / 3) + 1;
    unsigned char *out = malloc(cap);
    if (!out) return NULL;
    size_t olen = 0;
    mbedtls_base64_encode(out, cap, &olen, in, len);
    out[olen] = 0;
    return (char *)out;
}
/* Decode; returns NULL on error like Go DecodeString. Whitespace \r\n
 * is ignored by Go's decoder. */
static unsigned char *b64_decode(const char *in, size_t inlen, size_t *outlen) {
    buf_t clean = {0};
    for (size_t i = 0; i < inlen; i++)
        if (in[i] != '\r' && in[i] != '\n') buf_add(&clean, in + i, 1);
    if (!clean.p) { *outlen = 0; return (unsigned char *)xstrdup(""); }
    size_t cap = clean.len * 3 / 4 + 4;
    unsigned char *out = malloc(cap);
    if (!out) { buf_free(&clean); return NULL; }
    size_t olen = 0;
    int r = mbedtls_base64_decode(out, cap, &olen, clean.p, clean.len);
    buf_free(&clean);
    if (r != 0) { free(out); return NULL; }
    *outlen = olen;
    return out;
}

/* ---------- UTF-8 cleanup (Go bytesToUTF8) ---------- */
static int utf8_decode(const unsigned char *s, size_t n, uint32_t *rune) {
    if (n == 0) { *rune = 0xFFFD; return 0; }
    unsigned char c = s[0];
    if (c < 0x80) { *rune = c; return 1; }
    int size; uint32_t r, min;
    if ((c & 0xE0) == 0xC0) { size = 2; r = c & 0x1F; min = 0x80; }
    else if ((c & 0xF0) == 0xE0) { size = 3; r = c & 0x0F; min = 0x800; }
    else if ((c & 0xF8) == 0xF0) { size = 4; r = c & 0x07; min = 0x10000; }
    else { *rune = 0xFFFD; return 1; }
    if (n < (size_t)size) { *rune = 0xFFFD; return 1; }
    for (int i = 1; i < size; i++) {
        if ((s[i] & 0xC0) != 0x80) { *rune = 0xFFFD; return 1; }
        r = (r << 6) | (s[i] & 0x3F);
    }
    if (r < min || r > 0x10FFFF || (r >= 0xD800 && r <= 0xDFFF)) {
        *rune = 0xFFFD; return 1;
    }
    *rune = r;
    return size;
}
static void utf8_encode(buf_t *b, uint32_t r) {
    unsigned char tmp[4];
    int n;
    if (r < 0x80) { tmp[0] = r; n = 1; }
    else if (r < 0x800) { tmp[0] = 0xC0 | (r >> 6); tmp[1] = 0x80 | (r & 0x3F); n = 2; }
    else if (r < 0x10000) { tmp[0] = 0xE0 | (r >> 12); tmp[1] = 0x80 | ((r >> 6) & 0x3F); tmp[2] = 0x80 | (r & 0x3F); n = 3; }
    else { tmp[0] = 0xF0 | (r >> 18); tmp[1] = 0x80 | ((r >> 12) & 0x3F); tmp[2] = 0x80 | ((r >> 6) & 0x3F); tmp[3] = 0x80 | (r & 0x3F); n = 4; }
    buf_add(b, tmp, n);
}
static bool utf8_valid(const unsigned char *s, size_t n) {
    size_t i = 0;
    while (i < n) {
        uint32_t r;
        int sz = utf8_decode(s + i, n - i, &r);
        if (r == 0xFFFD && sz == 1 && !(s[i] == 0xEF)) {
            /* could still be a real U+FFFD (3 bytes) handled below */
            if (!(n - i >= 3 && s[i] == 0xEF && s[i+1] == 0xBF && s[i+2] == 0xBD))
                return false;
        }
        if (sz <= 0) return false;
        i += sz;
    }
    return true;
}
/* Go bytesToUTF8: valid UTF-8 passes; else keep valid runs, drop bad bytes */
static char *bytes_to_utf8(const unsigned char *raw, size_t n) {
    if (utf8_valid(raw, n)) return xstrndup((const char *)raw, n);
    buf_t b = {0};
    size_t i = 0;
    while (i < n) {
        uint32_t r;
        int sz = utf8_decode(raw + i, n - i, &r);
        if (r == 0xFFFD && sz == 1) { i += 1; continue; }
        utf8_encode(&b, r);
        i += sz;
    }
    if (!b.p) return xstrdup("");
    return (char *)b.p;
}

/* ---------- shared validation (Go) ---------- */
static bool has_crlf(const char *s) {
    return strchr(s, '\r') || strchr(s, '\n') || strchr(s, '\0') != s + strlen(s);
}
static bool valid_host(const char *host) {
    size_t n = strlen(host);
    if (n == 0 || n > 253) return false;
    for (size_t i = 0; i < n; i++) {
        unsigned char c = host[i];
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
            (c >= '0' && c <= '9') || c == '.' || c == '-' || c == '_' ||
            c == ':' || c == '[' || c == ']')
            continue;
        return false;
    }
    return true;
}
static bool valid_port(const char *port) {
    if (!*port) return false;
    char *end;
    long n = strtol(port, &end, 10);
    return *end == 0 && n >= 1 && n <= 65535;
}
static bool is_ip_literal(const char *s) {
    unsigned char tmp[16];
    return inet_pton(AF_INET, s, tmp) == 1 || inet_pton(AF_INET6, s, tmp) == 1;
}

/* ---------- Go-style flag parsing ---------- */
enum flag_type { FT_STR, FT_INT, FT_INT64, FT_BOOL, FT_ATTACH };
typedef struct {
    const char *name;
    enum flag_type type;
    void *ptr;          /* char** / int* / long long* / bool* / attach list */
    const char *usage;
    const char *def;    /* default display, NULL = none/zero */
    bool seen;
} flagdef_t;
typedef struct { char **items; int n, cap; } attach_list_t;

static void print_usage(FILE *out, const char *prog, flagdef_t *defs, int ndefs) {
    fprintf(out, "Usage of %s:\n", prog);
    for (int i = 0; i < ndefs; i++) {
        flagdef_t *d = &defs[i];
        const char *tn = d->type == FT_STR ? " string" :
                         d->type == FT_INT || d->type == FT_INT64 ? " int" :
                         d->type == FT_ATTACH ? " value" : "";
        fprintf(out, "  -%s%s\n    \t%s", d->name, tn, d->usage);
        if (d->def) {
            if (d->type == FT_STR) fprintf(out, " (default \"%s\")", d->def);
            else fprintf(out, " (default %s)", d->def);
        }
        fprintf(out, "\n");
    }
}
/* Returns 0 ok, or exits the process like Go flag.ExitOnError. */
static int parse_flags(const char *prog, flagdef_t *defs, int ndefs,
                       int argc, char **argv) {
    int i = 0;
    for (; i < argc; i++) {
        char *a = argv[i];
        if (a[0] != '-' || a[1] == 0) break;      /* positional: stop */
        if (strcmp(a, "--") == 0) { i++; break; }
        const char *name = a + 1;
        if (name[0] == '-') name++;
        if (name[0] == 0 || name[0] == '-' || name[0] == '=') {
            fprintf(stderr, "bad flag syntax: %s\n", a);
            print_usage(stderr, prog, defs, ndefs);
            exit(2);
        }
        char namebuf[128];
        const char *eq = strchr(name, '=');
        size_t nl = eq ? (size_t)(eq - name) : strlen(name);
        if (nl >= sizeof namebuf) nl = sizeof namebuf - 1;
        memcpy(namebuf, name, nl); namebuf[nl] = 0;
        flagdef_t *d = NULL;
        for (int j = 0; j < ndefs; j++)
            if (strcmp(defs[j].name, namebuf) == 0) { d = &defs[j]; break; }
        if (!d) {
            if (strcmp(namebuf, "h") == 0 || strcmp(namebuf, "help") == 0) {
                print_usage(stderr, prog, defs, ndefs);
                exit(0);
            }
            fprintf(stderr, "flag provided but not defined: -%s\n", namebuf);
            print_usage(stderr, prog, defs, ndefs);
            exit(2);
        }
        d->seen = true;
        const char *val = eq ? eq + 1 : NULL;
        if (d->type == FT_BOOL) {
            bool v = true;
            if (val) {
                if (!strcmp(val, "1") || !strcasecmp(val, "t") ||
                    !strcasecmp(val, "true")) v = true;
                else if (!strcmp(val, "0") || !strcasecmp(val, "f") ||
                         !strcasecmp(val, "false")) v = false;
                else {
                    fprintf(stderr, "invalid boolean value \"%s\" for -%s\n",
                            val, namebuf);
                    print_usage(stderr, prog, defs, ndefs);
                    exit(2);
                }
            }
            *(bool *)d->ptr = v;
            continue;
        }
        if (!val) {
            if (i + 1 >= argc) {
                fprintf(stderr, "flag needs an argument: -%s\n", namebuf);
                print_usage(stderr, prog, defs, ndefs);
                exit(2);
            }
            val = argv[++i];
        }
        switch (d->type) {
        case FT_STR:
            *(const char **)d->ptr = val;
            break;
        case FT_INT: case FT_INT64: {
            char *end;
            long long v = strtoll(val, &end, 10);
            if (*end || end == val) {
                fprintf(stderr, "invalid value \"%s\" for flag -%s: parse error\n",
                        val, namebuf);
                print_usage(stderr, prog, defs, ndefs);
                exit(2);
            }
            if (d->type == FT_INT) *(int *)d->ptr = (int)v;
            else *(long long *)d->ptr = v;
            break;
        }
        case FT_ATTACH: {
            attach_list_t *al = d->ptr;
            if (al->n == al->cap) {
                al->cap = al->cap ? al->cap * 2 : 4;
                al->items = xrealloc(al->items, al->cap * sizeof(char *));
            }
            al->items[al->n++] = (char *)val;
            break;
        }
        default: break;
        }
    }
    return i;
}
static bool flag_seen(flagdef_t *defs, int ndefs, const char *name) {
    for (int i = 0; i < ndefs; i++)
        if (strcmp(defs[i].name, name) == 0) return defs[i].seen;
    return false;
}
/* explicit -pass wins; else MAIL_TOOL_PASS env */
static const char *resolve_pass(flagdef_t *defs, int ndefs, const char *pass) {
    if (!flag_seen(defs, ndefs, "pass")) {
        const char *env = getenv("MAIL_TOOL_PASS");
        if (env) return env;
    }
    return pass;
}
/* NULL on read error (ferror) or OOM: a short fread is EOF only when
 * ferror is clear; the old code silently returned truncated input as if
 * complete (e.g. a half-read attachment or state file). Callers must
 * check for NULL. Reaching cap exactly is not an error. */
static unsigned char *read_all_cap(FILE *f, size_t cap, size_t *out_len) {
    buf_t b = {0};
    unsigned char tmp[65536];
    *out_len = 0;
    for (;;) {
        size_t want = sizeof tmp;
        if (cap && b.len + want > cap) want = cap - b.len;
        if (want == 0) break;
        size_t r = fread(tmp, 1, want, f);
        if (r && !buf_add(&b, tmp, r)) { buf_free(&b); return NULL; }
        if (r < want) {
            if (ferror(f)) { buf_free(&b); return NULL; }
            break;
        }
    }
    *out_len = b.len;
    if (!b.p) return (unsigned char *)xstrdup("");
    return b.p;
}

/* ---------- connection IO (plain or TLS, buffered) ---------- */
#define IO_CHUNK 16384
typedef struct {
    int fd;
    mbedtls_ssl_context *ssl;
    unsigned char rbuf[IO_CHUNK];
    size_t rlen, rpos;
} io_t;
static void io_init(io_t *io, int fd) {
    memset(io, 0, sizeof *io);
    io->fd = fd;
}
static void set_timeouts(int fd, int sec) {
    struct timeval tv = { sec, 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
}
static ssize_t io_raw_read(io_t *io, unsigned char *dst, size_t n) {
    if (io->ssl) {
        for (;;) {
            int r = mbedtls_ssl_read(io->ssl, dst, n);
            if (r > 0) return r;
            if (r == MBEDTLS_ERR_SSL_WANT_WRITE) continue;
            if (r == MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY || r == 0) return 0;
            return -1; /* incl. WANT_READ from a socket timeout */
        }
    }
    for (;;) {
        ssize_t r = recv(io->fd, dst, n, 0);
        if (r < 0 && errno == EINTR) continue;
        return r;
    }
}
static bool io_write_all(io_t *io, const void *data, size_t n) {
    const unsigned char *p = data;
    while (n > 0) {
        if (io->ssl) {
            int r = mbedtls_ssl_write(io->ssl, p, n);
            if (r == MBEDTLS_ERR_SSL_WANT_READ ||
                r == MBEDTLS_ERR_SSL_WANT_WRITE) continue;
            if (r <= 0) return false;
            p += r; n -= (size_t)r;
        } else {
            ssize_t r = send(io->fd, p, n, MSG_NOSIGNAL);
            if (r < 0 && errno == EINTR) continue;
            if (r <= 0) return false;
            p += r; n -= (size_t)r;
        }
    }
    return true;
}
static bool io_fill(io_t *io) {
    if (io->rpos < io->rlen) return true;
    ssize_t r = io_raw_read(io, io->rbuf, sizeof io->rbuf);
    if (r <= 0) return false;
    io->rlen = (size_t)r; io->rpos = 0;
    return true;
}
static bool io_read_exact(io_t *io, unsigned char *dst, size_t n) {
    while (n > 0) {
        if (!io_fill(io)) return false;
        size_t avail = io->rlen - io->rpos;
        size_t take = avail < n ? avail : n;
        if (dst) memcpy(dst, io->rbuf + io->rpos, take);
        io->rpos += take;
        if (dst) dst += take;
        n -= take;
    }
    return true;
}
/* read one line incl \n into line (reset first); cap = max bytes.
 * Returns false on EOF/error/over cap (partial line kept in line). */
static bool io_read_line(io_t *io, buf_t *line, size_t cap) {
    line->len = 0;
    if (line->p) line->p[0] = 0;
    for (;;) {
        if (!io_fill(io)) return false;
        size_t i = io->rpos;
        while (i < io->rlen && io->rbuf[i] != '\n') i++;
        bool has_nl = i < io->rlen;
        size_t take = (has_nl ? i + 1 : io->rlen) - io->rpos;
        if (line->len + take > cap) return false;
        if (!buf_add(line, io->rbuf + io->rpos, take)) return false;
        io->rpos += take;
        if (has_nl) return true;
    }
}
static void io_close(io_t *io) {
    if (io->ssl) {
        mbedtls_ssl_close_notify(io->ssl);
        mbedtls_ssl_free(io->ssl);
        free(io->ssl);
        io->ssl = NULL;
    }
    if (io->fd >= 0) close(io->fd);
    io->fd = -1;
}

/* ---------- TLS client with CA verification (like Go) ---------- */
static mbedtls_ssl_config g_ssl_conf;
static mbedtls_x509_crt g_ca;
static bool g_tls_ready;
static bool tls_init(void) {
    if (g_tls_ready) return true;
    if (!rng_init()) return false;
    mbedtls_x509_crt_init(&g_ca);
    int loaded = 0;
    const char *cert_file = getenv("SSL_CERT_FILE");
    const char *cert_dir = getenv("SSL_CERT_DIR");
    if (cert_file && cert_file[0]) {
        int r = mbedtls_x509_crt_parse_file(&g_ca, cert_file);
        if (r == 0) loaded++;
    }
    if (cert_dir && cert_dir[0]) {
        char *dirs = xstrdup(cert_dir);
        for (char *save = NULL, *d = strtok_r(dirs, ":", &save); d;
             d = strtok_r(NULL, ":", &save)) {
            int before = 0; for (mbedtls_x509_crt *c = &g_ca; c; c = c->next) if (c->raw.len) before++;
            mbedtls_x509_crt_parse_path(&g_ca, d); /* 返回0=全成功,负数=失败张数,不能按>0判 */
            int after = 0; for (mbedtls_x509_crt *c = &g_ca; c; c = c->next) if (c->raw.len) after++;
            loaded += after - before;
        }
        free(dirs);
    }
    if (!loaded) {
        static const char *defaults[] = {
            "/apex/com.android.conscrypt/cacerts", "/system/etc/security/cacerts", "/etc/ssl/certs", NULL
        };
        for (int i = 0; defaults[i] && !loaded; i++) {
            int before = 0; for (mbedtls_x509_crt *c = &g_ca; c; c = c->next) if (c->raw.len) before++;
            mbedtls_x509_crt_parse_path(&g_ca, defaults[i]);
            int after = 0; for (mbedtls_x509_crt *c = &g_ca; c; c = c->next) if (c->raw.len) after++;
            loaded += after - before;
        }
    }
    if (!loaded) {
        set_err("no CA certificates found (SSL_CERT_DIR)");
        return false;
    }
    mbedtls_ssl_config_init(&g_ssl_conf);
    if (mbedtls_ssl_config_defaults(&g_ssl_conf, MBEDTLS_SSL_IS_CLIENT,
                                    MBEDTLS_SSL_TRANSPORT_STREAM,
                                    MBEDTLS_SSL_PRESET_DEFAULT) != 0)
        return false;
    mbedtls_ssl_conf_authmode(&g_ssl_conf, MBEDTLS_SSL_VERIFY_REQUIRED);
    mbedtls_ssl_conf_ca_chain(&g_ssl_conf, &g_ca, NULL);
    mbedtls_ssl_conf_rng(&g_ssl_conf, mbedtls_ctr_drbg_random, &g_drbg);
    g_tls_ready = true;
    return true;
}
static int bio_send(void *ctx, const unsigned char *buf, size_t len) {
    int fd = *(int *)ctx;
    for (;;) {
        ssize_t r = send(fd, buf, len, MSG_NOSIGNAL);
        if (r < 0 && errno == EINTR) continue;
        if (r < 0) return MBEDTLS_ERR_NET_SEND_FAILED;
        return (int)r;
    }
}
static int bio_recv(void *ctx, unsigned char *buf, size_t len) {
    int fd = *(int *)ctx;
    for (;;) {
        ssize_t r = recv(fd, buf, len, 0);
        if (r < 0 && errno == EINTR) continue;
        if (r < 0) return MBEDTLS_ERR_NET_RECV_FAILED; /* incl. timeout */
        return (int)r;
    }
}
/* Wrap io's fd in TLS for host (SNI + hostname verify). Buffered plain
 * bytes must be empty (STARTTLS point), like Go dropping its bufio. */
static bool io_start_tls(io_t *io, const char *host, int timeout_sec) {
    if (io->rpos < io->rlen) {
        set_err("unexpected buffered data before TLS");
        return false;
    }
    if (!tls_init()) return false;
    mbedtls_ssl_context *ssl = calloc(1, sizeof *ssl);
    if (!ssl) return false;
    mbedtls_ssl_init(ssl);
    if (mbedtls_ssl_setup(ssl, &g_ssl_conf) != 0) goto fail;
    /* hostname for verification; mbedtls suppresses SNI for IP literals */
    if (mbedtls_ssl_set_hostname(ssl, host) != 0) goto fail;
    mbedtls_ssl_set_bio(ssl, &io->fd, bio_send, bio_recv, NULL);
    set_timeouts(io->fd, timeout_sec);
    struct timespec deadline;
    clock_gettime(CLOCK_MONOTONIC, &deadline);
    deadline.tv_sec += timeout_sec;
    for (;;) {
        int r = mbedtls_ssl_handshake(ssl);
        if (r == 0) break;
        if (r == MBEDTLS_ERR_SSL_WANT_READ ||
            r == MBEDTLS_ERR_SSL_WANT_WRITE) {
            struct timespec now;
            clock_gettime(CLOCK_MONOTONIC, &now);
            if (now.tv_sec > deadline.tv_sec) {
                set_err("tls handshake timeout");
                goto fail;
            }
            continue;
        }
        uint32_t flags = mbedtls_ssl_get_verify_result(ssl);
        if (flags != 0) {
            char vbuf[256];
            mbedtls_x509_crt_verify_info(vbuf, sizeof vbuf, "", flags);
            /* trim trailing newline */
            size_t vl = strlen(vbuf);
            while (vl && (vbuf[vl-1] == '\n' || vbuf[vl-1] == ' '))
                vbuf[--vl] = 0;
            set_err("tls certificate verify failed for %s: %s", host, vbuf);
        } else {
            set_err("tls handshake failed (-0x%x)", -r);
        }
        goto fail;
    }
    io->ssl = ssl;
    io->rlen = io->rpos = 0;
    return true;
fail:
    mbedtls_ssl_free(ssl);
    free(ssl);
    return false;
}

/* ---------- DNS fallback (musl has no resolv.conf on Android) ---------- */
static int connect_one(struct sockaddr *addr, socklen_t alen, int timeout_sec);
static int dns_parse_resp(const unsigned char *resp, ssize_t n,
                          const unsigned char *query, int qtype,
                          struct sockaddr_storage *out, int maxout) {
    if (n < 12) return 0;
    if (resp[0] != query[0] || resp[1] != query[1]) return 0;
    int qd = (resp[4] << 8) | resp[5];
    int an = (resp[6] << 8) | resp[7];
    size_t off = 12;
    for (int i = 0; i < qd; i++) {
        while (off < (size_t)n && resp[off]) {
            if ((resp[off] & 0xc0) == 0xc0) { off += 2; goto qdone; }
            off += resp[off] + 1;
        }
        off++;
        qdone:
        off += 4;
    }
    int found = 0;
    for (int i = 0; i < an && found < maxout; i++) {
        if (off >= (size_t)n) break;
        if ((resp[off] & 0xc0) == 0xc0) off += 2;
        else {
            while (off < (size_t)n && resp[off]) off += resp[off] + 1;
            off++;
        }
        if (off + 10 > (size_t)n) break;
        int type = (resp[off] << 8) | resp[off+1];
        int rdlen = (resp[off+8] << 8) | resp[off+9];
        off += 10;
        if (off + rdlen > (size_t)n) break;
        if (type == qtype && ((qtype == 1 && rdlen == 4) ||
                              (qtype == 28 && rdlen == 16))) {
            memset(&out[found], 0, sizeof out[found]);
            if (qtype == 1) {
                struct sockaddr_in *sin = (struct sockaddr_in *)&out[found];
                sin->sin_family = AF_INET;
                memcpy(&sin->sin_addr, resp + off, 4);
            } else {
                struct sockaddr_in6 *sin6 = (struct sockaddr_in6 *)&out[found];
                sin6->sin6_family = AF_INET6;
                memcpy(&sin6->sin6_addr, resp + off, 16);
            }
            found++;
        }
        off += rdlen;
    }
    return found;
}
static int dns_query(const char *server, const char *host, int qtype,
                     struct sockaddr_storage *out, int maxout) {
    unsigned char pkt[512];
    size_t hl = strlen(host);
    if (hl > 253) return 0;
    uint16_t id = (uint16_t)(getpid() ^ (uintptr_t)host ^ time(NULL));
    memset(pkt, 0, 12);
    pkt[0] = id >> 8; pkt[1] = id & 0xff;
    pkt[2] = 0x01;
    pkt[5] = 1;
    size_t pos = 12;
    const char *p = host;
    while (*p) {
        const char *dot = strchr(p, '.');
        size_t ll = dot ? (size_t)(dot - p) : strlen(p);
        if (ll == 0 || ll > 63 || pos + ll + 1 > sizeof pkt - 4) return 0;
        pkt[pos++] = (unsigned char)ll;
        memcpy(pkt + pos, p, ll);
        pos += ll;
        p += ll + (dot ? 1 : 0);
    }
    pkt[pos++] = 0;
    pkt[pos++] = 0; pkt[pos++] = (unsigned char)qtype;
    pkt[pos++] = 0; pkt[pos++] = 1;
    struct sockaddr_in srv = { .sin_family = AF_INET, .sin_port = htons(53) };
    char ipbuf[64];
    snprintf(ipbuf, sizeof ipbuf, "%s", server);
    char *colon = strrchr(ipbuf, ':');
    if (colon) { *colon = 0; srv.sin_port = htons(atoi(colon + 1)); }
    if (inet_pton(AF_INET, ipbuf, &srv.sin_addr) != 1) return 0;
    unsigned char resp[2048];
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd >= 0) {
        struct timeval tv = { 2, 0 };
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
        ssize_t n = -1;
        if (sendto(fd, pkt, pos, 0, (struct sockaddr *)&srv, sizeof srv) >= 0)
            n = recv(fd, resp, sizeof resp, 0);
        close(fd);
        int found = dns_parse_resp(resp, n, pkt, qtype, out, maxout);
        if (found > 0) return found;
    }
    fd = connect_one((struct sockaddr *)&srv, sizeof srv, 3);
    if (fd < 0) return 0;
    struct timeval tv = { 3, 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
    int found = 0;
    if (1) {
        unsigned char lenbuf[2] = { (unsigned char)(pos >> 8),
                                    (unsigned char)(pos & 0xff) };
        if (send(fd, lenbuf, 2, MSG_NOSIGNAL) == 2 &&
            send(fd, pkt, pos, MSG_NOSIGNAL) == (ssize_t)pos &&
            recv(fd, lenbuf, 2, MSG_WAITALL) == 2) {
            size_t want = (lenbuf[0] << 8) | lenbuf[1];
            if (want <= sizeof resp &&
                recv(fd, resp, want, MSG_WAITALL) == (ssize_t)want)
                found = dns_parse_resp(resp, (ssize_t)want, pkt, qtype,
                                       out, maxout);
        }
    }
    close(fd);
    return found;
}
static int dns_fallback(const char *host, struct sockaddr_storage *out,
                        int maxout) {
    static const char *servers[] = { "223.5.5.5", "8.8.8.8", "1.1.1.1" };
    const char *override = getenv("MAIL_TOOL_DNS_SERVER");
    if (override && override[0]) {
        int n = dns_query(override, host, 1, out, maxout);
        if (n > 0 && n < maxout)
            n += dns_query(override, host, 28, out + n, maxout - n);
        return n;
    }
    for (int i = 0; i < 3; i++) {
        int n = dns_query(servers[i], host, 1, out, maxout);
        if (n > 0) {
            if (n < maxout)
                n += dns_query(servers[i], host, 28, out + n, maxout - n);
            return n;
        }
    }
    return 0;
}
static int connect_one(struct sockaddr *addr, socklen_t alen, int timeout_sec) {
    int fd = socket(addr->sa_family, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    int flags = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    int r = connect(fd, addr, alen);
    if (r != 0 && errno == EINPROGRESS) {
        struct pollfd pfd = { .fd = fd, .events = POLLOUT };
        r = poll(&pfd, 1, timeout_sec * 1000);
        int err = 0; socklen_t el = sizeof err;
        if (r > 0 && getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &el) == 0 &&
            err == 0)
            r = 0;
        else {
            if (r > 0 && err) errno = err;
            else if (r == 0) errno = ETIMEDOUT;
            r = -1;
        }
    }
    int saved = errno;
    fcntl(fd, F_SETFL, flags);
    if (r != 0) { close(fd); errno = saved; return -1; }
    return fd;
}
/* strip brackets for dialing */
static void unbracket(const char *host, char *out, size_t cap) {
    size_t n = strlen(host);
    if (n >= 2 && host[0] == '[' && host[n-1] == ']')
        snprintf(out, cap, "%.*s", (int)(n - 2), host + 1);
    else
        snprintf(out, cap, "%s", host);
}
static int dial_direct(const char *host, const char *port, int timeout_sec) {
    char bare[300];
    unbracket(host, bare, sizeof bare);
    int portnum = atoi(port);
    if (!getenv("MAIL_TOOL_FORCE_DNS_FALLBACK")) {
        struct addrinfo hints = { .ai_socktype = SOCK_STREAM,
                                  .ai_family = AF_UNSPEC };
        struct addrinfo *res = NULL;
        if (getaddrinfo(bare, port, &hints, &res) == 0) {
            int fd = -1;
            for (struct addrinfo *ai = res; ai; ai = ai->ai_next) {
                fd = connect_one(ai->ai_addr, ai->ai_addrlen, timeout_sec);
                if (fd >= 0) break;
            }
            int saved = errno;
            freeaddrinfo(res);
            if (fd >= 0) return fd;
            errno = saved;
            if (is_ip_literal(bare)) {
                set_err("dial %s:%s: %s", host, port, strerror(errno));
                return -1;
            }
            /* resolved but connects failed: still try fallback DNS */
        } else if (is_ip_literal(bare)) {
            set_err("dial %s:%s: %s", host, port, strerror(errno));
            return -1;
        }
    }
    if (is_ip_literal(bare)) {
        struct sockaddr_storage ss;
        memset(&ss, 0, sizeof ss);
        socklen_t alen;
        if (strchr(bare, ':')) {
            struct sockaddr_in6 *s6 = (struct sockaddr_in6 *)&ss;
            s6->sin6_family = AF_INET6;
            s6->sin6_port = htons(portnum);
            inet_pton(AF_INET6, bare, &s6->sin6_addr);
            alen = sizeof *s6;
        } else {
            struct sockaddr_in *s4 = (struct sockaddr_in *)&ss;
            s4->sin_family = AF_INET;
            s4->sin_port = htons(portnum);
            inet_pton(AF_INET, bare, &s4->sin_addr);
            alen = sizeof *s4;
        }
        int fd = connect_one((struct sockaddr *)&ss, alen, timeout_sec);
        if (fd < 0) set_err("dial %s:%s: %s", host, port, strerror(errno));
        return fd;
    }
    struct sockaddr_storage addrs[8];
    int n = dns_fallback(bare, addrs, 8);
    for (int i = 0; i < n; i++) {
        if (addrs[i].ss_family == AF_INET)
            ((struct sockaddr_in *)&addrs[i])->sin_port = htons(portnum);
        else
            ((struct sockaddr_in6 *)&addrs[i])->sin6_port = htons(portnum);
        socklen_t alen = addrs[i].ss_family == AF_INET
            ? sizeof(struct sockaddr_in) : sizeof(struct sockaddr_in6);
        int fd = connect_one((struct sockaddr *)&addrs[i], alen, timeout_sec);
        if (fd >= 0) return fd;
    }
    set_err("dial %s:%s: %s", host, port,
            n ? strerror(errno) : "no such host");
    return -1;
}

/* ---------- route memory (shared with common.sh/gwcloud.sh) ---------- */
static const char *route_file(void) {
    const char *p = getenv("MAIL_TOOL_ROUTE_FILE");
    if (p && p[0]) return p;
    return "/data/adb/universal_forward/state/route-memory.conf";
}
static void route_get(const char *host, char *out, size_t cap) {
    out[0] = 0;
    FILE *f = fopen(route_file(), "r");
    if (!f) return;
    char line[1024];
    while (fgets(line, sizeof line, f)) {
        char *s = line;
        while (isspace((unsigned char)*s)) s++;
        char *e = s + strlen(s);
        while (e > s && isspace((unsigned char)e[-1])) *--e = 0;
        char *eq = strchr(s, '=');
        if (!eq) continue;
        *eq = 0;
        if (strcmp(s, host) == 0 &&
            (strcmp(eq + 1, "direct") == 0 || strcmp(eq + 1, "proxy") == 0)) {
            snprintf(out, cap, "%s", eq + 1);
            break;
        }
    }
    fclose(f);
}
static void route_set(const char *host, const char *route) {
    const char *path = route_file();
    buf_t b = {0};
    FILE *f = fopen(path, "r");
    if (f) {
        char line[1024];
        while (fgets(line, sizeof line, f)) {
            char *s = line;
            while (isspace((unsigned char)*s)) s++;
            char *e = s + strlen(s);
            while (e > s && isspace((unsigned char)e[-1])) *--e = 0;
            if (!*s) continue;
            char *eq = strchr(s, '=');
            if (eq) {
                *eq = 0;
                if (strcmp(s, host) == 0) continue;
                *eq = '=';
            }
            buf_adds(&b, s);
            buf_adds(&b, "\n");
        }
        fclose(f);
    }
    buf_addf(&b, "%s=%s\n", host, route);
    char *tmp = xmalloc(strlen(path) + 5);
    sprintf(tmp, "%s.tmp", path);
    FILE *o = fopen(tmp, "w");
    if (o) {
        chmod(tmp, 0600);
        if (b.len) fwrite(b.p, 1, b.len, o);
        if (fclose(o) == 0) rename(tmp, path);
        else unlink(tmp);
    }
    free(tmp);
    buf_free(&b);
}
static bool guess_proxy_first(const char *host) {
    static const char *foreign[] = {
        "gmail.", "google.", "outlook.", "hotmail.", "live.", "yahoo.",
        "icloud.", "me.com", "proton.", "protonmail.", "aol.", "zoho.",
        "gmx.", "mail.com", "yandex.", "fastmail.", NULL
    };
    char low[300];
    size_t n = strlen(host);
    if (n >= sizeof low) n = sizeof low - 1;
    for (size_t i = 0; i < n; i++) low[i] = tolower((unsigned char)host[i]);
    low[n] = 0;
    for (int i = 0; foreign[i]; i++)
        if (strstr(low, foreign[i])) return true;
    return false;
}

/* ---------- proxy CONNECT + smart dial + DoH ---------- */
static bool dial_via_proxy(const char *host, const char *port, io_t *io) {
    const char *proxy = getenv("MAIL_TOOL_PROXY");
    if (!proxy || !proxy[0]) proxy = "127.0.0.1:7890";
    if (strcmp(proxy, "off") == 0) {
        set_err("proxy disabled");
        return false;
    }
    char phost[300], pport[16];
    const char *colon = strrchr(proxy, ':');
    if (!colon || colon == proxy) {
        set_err("bad proxy %s", proxy);
        return false;
    }
    snprintf(phost, sizeof phost, "%.*s", (int)(colon - proxy), proxy);
    snprintf(pport, sizeof pport, "%s", colon + 1);
    int fd = dial_direct(phost, pport, 3);
    if (fd < 0) return false;
    io_init(io, fd);
    set_timeouts(fd, 8);
    char target[400];
    if (strchr(host, ':') && host[0] != '[')
        snprintf(target, sizeof target, "[%s]:%s", host, port);
    else
        snprintf(target, sizeof target, "%s:%s", host, port);
    buf_t req = {0};
    buf_addf(&req, "CONNECT %s HTTP/1.1\r\nHost: %s\r\n\r\n", target, target);
    bool ok = io_write_all(io, req.p, req.len);
    buf_free(&req);
    if (!ok) { set_err("proxy CONNECT write failed"); goto fail; }
    buf_t line = {0};
    if (!io_read_line(io, &line, 8192)) {
        set_err("proxy CONNECT: no response");
        buf_free(&line);
        goto fail;
    }
    if (!strstr((char *)line.p, " 200")) {
        char *s = (char *)line.p;
        size_t l = strlen(s);
        while (l && (s[l-1] == '\r' || s[l-1] == '\n' || s[l-1] == ' '))
            s[--l] = 0;
        set_err("proxy CONNECT: %s", s);
        buf_free(&line);
        goto fail;
    }
    for (;;) {
        if (!io_read_line(io, &line, 8192)) {
            set_err("proxy CONNECT: truncated headers");
            buf_free(&line);
            goto fail;
        }
        if (strcmp((char *)line.p, "\r\n") == 0 ||
            strcmp((char *)line.p, "\n") == 0)
            break;
    }
    buf_free(&line);
    set_timeouts(fd, 0);
    return true;
fail:
    io_close(io);
    return false;
}
static char *dechunk(const char *s) {
    buf_t b = {0};
    const char *p = s;
    for (;;) {
        const char *nl = strstr(p, "\r\n");
        if (!nl) break;
        char szbuf[64];
        size_t ll = nl - p;
        if (ll >= sizeof szbuf) break;
        memcpy(szbuf, p, ll); szbuf[ll] = 0;
        char *semi = strchr(szbuf, ';');
        if (semi) *semi = 0;
        char *end;
        long n = strtol(szbuf, &end, 16);
        if (end == szbuf || n == 0) break;
        p = nl + 2;
        size_t avail = strlen(p);
        if (avail < (size_t)n) { buf_add(&b, p, avail); break; }
        buf_add(&b, p, n);
        p += n;
        if (strncmp(p, "\r\n", 2) == 0) p += 2;
    }
    if (!b.p) return xstrdup("");
    return (char *)b.p;
}
static bool doh_query(const char *server_ip, const char *sni,
                      const char *host, char *out_ip, size_t cap) {
    int fd = dial_direct(server_ip, "443", 3);
    if (fd < 0) return false;
    io_t io;
    io_init(&io, fd);
    if (!io_start_tls(&io, sni, 12)) { io_close(&io); return false; }
    set_timeouts(fd, 12);
    buf_t req = {0};
    buf_addf(&req, "GET /resolve?name=%s&type=A HTTP/1.1\r\nHost: %s\r\n"
                   "Accept: application/dns-json\r\nConnection: close\r\n\r\n",
             host, sni);
    bool ok = io_write_all(&io, req.p, req.len);
    buf_free(&req);
    buf_t raw = {0};
    if (ok) {
        unsigned char tmp[8192];
        while (raw.len < (1u << 20)) {
            ssize_t r = io_raw_read(&io, tmp, sizeof tmp);
            if (r <= 0) break;
            buf_add(&raw, tmp, r);
        }
    }
    io_close(&io);
    if (!raw.p) { set_err("bad DoH response"); return false; }
    char *split = strstr((char *)raw.p, "\r\n\r\n");
    if (!split) { buf_free(&raw); set_err("bad DoH response"); return false; }
    *split = 0;
    char *body = split + 4;
    char *dechunked = NULL;
    /* case-insensitive chunked check in headers */
    bool chunked = false;
    for (char *p = (char *)raw.p; *p; p++)
        if (strncasecmp(p, "transfer-encoding: chunked", 26) == 0)
            chunked = true;
    if (chunked) { dechunked = dechunk(body); body = dechunked; }
    bool found = false;
    for (char *p = body; *p && !found; p++) {
        if (*p != '{') continue;
        char *close = strchr(p, '}');
        if (!close) break;
        /* nested object: Go regex \{[^{}]*\} matches innermost first;
         * scan segment p..close only if no '{' inside */
        char *inner = strchr(p + 1, '{');
        if (inner && inner < close) continue;
        size_t seglen = close - p + 1;
        char *seg = xstrndup(p, seglen);
        /* "type" : 1 not followed by digit */
        bool type1 = false;
        for (char *q = seg; (q = strstr(q, "\"type\"")) != NULL; q++) {
            q += 6;
            while (*q == ' ' || *q == '\t') q++;
            if (*q != ':') continue;
            q++;
            while (*q == ' ' || *q == '\t') q++;
            if (q[0] == '1' && !isdigit((unsigned char)q[1])) type1 = true;
        }
        if (type1) {
            char *q = strstr(seg, "\"data\"");
            if (q) {
                q += 6;
                while (*q == ' ' || *q == '\t') q++;
                if (*q == ':') {
                    q++;
                    while (*q == ' ' || *q == '\t') q++;
                    if (*q == '"') {
                        char *e = strchr(q + 1, '"');
                        if (e) {
                            char ip[64];
                            size_t il = e - (q + 1);
                            if (il < sizeof ip) {
                                memcpy(ip, q + 1, il); ip[il] = 0;
                                if (is_ip_literal(ip)) {
                                    snprintf(out_ip, cap, "%s", ip);
                                    found = true;
                                }
                            }
                        }
                    }
                }
            }
        }
        free(seg);
    }
    free(dechunked);
    buf_free(&raw);
    if (!found) set_err("no A record for %s", host);
    return found;
}
static bool resolve_doh(const char *host, char *out_ip, size_t cap) {
    static const struct { const char *ip, *sni; } servers[] = {
        { "223.5.5.5", "dns.alidns.com" },
        { "8.8.8.8", "dns.google" },
        { "1.1.1.1", "cloudflare-dns.com" },
    };
    for (int i = 0; i < 3; i++)
        if (doh_query(servers[i].ip, servers[i].sni, host, out_ip, cap))
            return true;
    return false;
}
/* remembered route first; on failure switch fast; DoH/IP direct last */
static bool dial_raw(const char *host, const char *port, io_t *io) {
    char remembered[16];
    route_get(host, remembered, sizeof remembered);
    const char *order[2] = { "direct", "proxy" };
    if (strcmp(remembered, "proxy") == 0 ||
        (remembered[0] == 0 && guess_proxy_first(host))) {
        order[0] = "proxy"; order[1] = "direct";
    }
    for (int i = 0; i < 2; i++) {
        bool ok;
        if (strcmp(order[i], "proxy") == 0) {
            ok = dial_via_proxy(host, port, io);
        } else {
            int fd = dial_direct(host, port, 2);
            ok = fd >= 0;
            if (ok) io_init(io, fd);
        }
        if (ok) {
            route_set(host, order[i]);
            return true;
        }
    }
    char bare[300];
    unbracket(host, bare, sizeof bare);
    if (!is_ip_literal(bare)) {
        char ip[64];
        if (resolve_doh(bare, ip, sizeof ip)) {
            int fd = dial_direct(ip, port, 8);
            if (fd >= 0) {
                io_init(io, fd);
                route_set(host, "direct");
                return true;
            }
        }
    }
    return false;
}
static bool dial_tls(const char *host, const char *port, io_t *io) {
    if (!dial_raw(host, port, io)) return false;
    char bare[300];
    unbracket(host, bare, sizeof bare);
    if (!io_start_tls(io, bare, 8)) {
        io_close(io);
        return false;
    }
    return true;
}

/* ---------- SMTP client (net/smtp semantics) ---------- */
typedef struct {
    io_t io;
    char host[300];
    bool hello_done;
    bool tls;
    char ext_auth[256];
    bool ext_starttls;
} smtp_t;
/* read SMTP response; returns code or -1; text (joined lines) in out */
static int smtp_read_resp(smtp_t *c, buf_t *out) {
    out->len = 0;
    if (out->p) out->p[0] = 0;
    buf_t line = {0};
    int code = -1;
    for (;;) {
        if (!io_read_line(&c->io, &line, 65536)) { buf_free(&line); return -1; }
        if (line.len < 3 || !isdigit(line.p[0]) || !isdigit(line.p[1]) ||
            !isdigit(line.p[2])) {
            set_err("%s", line.p ? (char *)line.p : "");
            buf_free(&line);
            return -1;
        }
        code = (line.p[0] - '0') * 100 + (line.p[1] - '0') * 10 +
               (line.p[2] - '0');
        buf_add(out, line.p, line.len);
        if (line.len >= 4 && line.p[3] == '-') continue;
        break;
    }
    buf_free(&line);
    /* trim trailing CRLF for error messages */
    while (out->len && (out->p[out->len-1] == '\r' ||
                        out->p[out->len-1] == '\n'))
        out->p[--out->len] = 0;
    return code;
}
static bool smtp_cmd(smtp_t *c, int expect, const char *fmt, ...) {
    char tmp[8192];
    va_list ap; va_start(ap, fmt);
    vsnprintf(tmp, sizeof tmp, fmt, ap);
    va_end(ap);
    buf_t req = {0};
    buf_adds(&req, tmp);
    buf_adds(&req, "\r\n");
    bool ok = io_write_all(&c->io, req.p, req.len);
    buf_free(&req);
    if (!ok) { set_err("write failed"); return false; }
    buf_t resp = {0};
    int code = smtp_read_resp(c, &resp);
    if (code < 0) {
        if (!g_err[0]) set_err("no response");
        buf_free(&resp);
        return false;
    }
    if (expect && code != expect) {
        set_err("%s", resp.p ? (char *)resp.p : "");
        buf_free(&resp);
        return false;
    }
    buf_free(&resp);
    return true;
}
static bool smtp_hello(smtp_t *c) {
    if (c->hello_done) return true;
    c->ext_auth[0] = 0;
    c->ext_starttls = false;
    buf_t req = {0};
    buf_adds(&req, "EHLO localhost\r\n");
    bool ok = io_write_all(&c->io, req.p, req.len);
    buf_free(&req);
    if (!ok) { set_err("write failed"); return false; }
    buf_t resp = {0};
    int code = smtp_read_resp(c, &resp);
    if (code != 250) {
        buf_free(&resp);
        /* Go falls back to HELO */
        if (!smtp_cmd(c, 250, "HELO localhost")) return false;
        c->hello_done = true;
        return true;
    }
    /* parse extensions from lines after the first */
    char *save = NULL;
    char *line = strtok_r((char *)resp.p, "\r\n", &save);
    bool first = true;
    while (line) {
        if (!first && strlen(line) > 4) {
            const char *ext = line + 4;
            char key[64];
            size_t kl = strcspn(ext, " ");
            if (kl >= sizeof key) kl = sizeof key - 1;
            memcpy(key, ext, kl); key[kl] = 0;
            for (size_t i = 0; key[i]; i++)
                key[i] = toupper((unsigned char)key[i]);
            const char *val = ext + strcspn(ext, " ");
            while (*val == ' ') val++;
            if (strcmp(key, "STARTTLS") == 0) c->ext_starttls = true;
            if (strcmp(key, "AUTH") == 0)
                snprintf(c->ext_auth, sizeof c->ext_auth, "%s", val);
        }
        first = false;
        line = strtok_r(NULL, "\r\n", &save);
    }
    buf_free(&resp);
    c->hello_done = true;
    return true;
}
static bool dial_smtp(const char *host, const char *port, smtp_t *c) {
    memset(c, 0, sizeof *c);
    snprintf(c->host, sizeof c->host, "%s", host);
    if (strcmp(port, "465") == 0) {
        if (!dial_tls(host, port, &c->io)) return false;
        c->tls = true;
        set_timeouts(c->io.fd, 30);
    } else {
        if (!dial_raw(host, port, &c->io)) return false;
        set_timeouts(c->io.fd, 30);
    }
    buf_t resp = {0};
    int code = smtp_read_resp(c, &resp);
    buf_free(&resp);
    if (code != 220) {
        if (code > 0) set_err("unexpected greeting code %d", code);
        io_close(&c->io);
        return false;
    }
    if (strcmp(port, "465") != 0) {
        if (!smtp_hello(c)) {
            char saved[1024];
            snprintf(saved, sizeof saved, "%s", g_err);
            set_err("ehlo: %s", saved);
            io_close(&c->io);
            return false;
        }
        if (!c->ext_starttls) {
            set_err("server does not advertise STARTTLS on port %s, "
                    "refusing plaintext login", port);
            io_close(&c->io);
            return false;
        }
        if (!smtp_cmd(c, 220, "STARTTLS")) {
            char saved[1024];
            snprintf(saved, sizeof saved, "%s", g_err);
            set_err("starttls: %s", saved);
            io_close(&c->io);
            return false;
        }
        char bare[300];
        unbracket(host, bare, sizeof bare);
        if (!io_start_tls(&c->io, bare, 30)) {
            char saved[1024];
            snprintf(saved, sizeof saved, "%s", g_err);
            set_err("starttls: %s", saved);
            io_close(&c->io);
            return false;
        }
        c->tls = true;
        c->hello_done = false;
        set_timeouts(c->io.fd, 30);
    }
    return true;
}
static int smtp_main(int argc, char **argv) {
    const char *host = "", *port = "465", *user = "", *pass = "";
    const char *from = "", *to = "", *subject = "短信转发";
    attach_list_t attaches = {0};
    flagdef_t defs[] = {
        { "attach", FT_ATTACH, &attaches, "attachment file (repeatable)", NULL, false },
        { "from", FT_STR, &from, "from address", NULL, false },
        { "host", FT_STR, &host, "SMTP server", NULL, false },
        { "pass", FT_STR, &pass, "password / auth code", NULL, false },
        { "port", FT_STR, &port, "SMTP port", "465", false },
        { "subject", FT_STR, &subject, "subject", "短信转发", false },
        { "to", FT_STR, &to, "to address", NULL, false },
        { "user", FT_STR, &user, "login user", NULL, false },
    };
    int ndefs = sizeof defs / sizeof defs[0];
    parse_flags("smtp", defs, ndefs, argc, argv);
    pass = resolve_pass(defs, ndefs, pass);
    if (!host[0] || !user[0] || !from[0] || !to[0]) {
        fprintf(stderr, "missing required flags\n");
        return 2;
    }
    if (!valid_host(host) || !valid_port(port) || has_crlf(user) ||
        has_crlf(from) || has_crlf(to) || strpbrk(from, " <>") ||
        strpbrk(to, " <>")) {
        fprintf(stderr, "invalid host/port/address\n");
        return 2;
    }
    size_t bodylen;
    unsigned char *body = read_all_cap(stdin, (1 << 20) + 1, &bodylen);
    if (!body || bodylen > (1 << 20)) {
        fprintf(stderr, "body too large or unreadable\n");
        return 2;
    }
    smtp_t c;
    g_err[0] = 0;
    if (!dial_smtp(host, port, &c)) {
        fprintf(stderr, "connect: %s\n", g_err);
        return 1;
    }
    /* AUTH PLAIN (Go PlainAuth: identity empty) */
    if (!smtp_hello(&c)) {
        fprintf(stderr, "auth: %s\n", g_err);
        io_close(&c.io);
        return 1;
    }
    {
        buf_t plain = {0};
        buf_add(&plain, "", 1);
        buf_adds(&plain, user);
        buf_add(&plain, "", 1);
        buf_adds(&plain, pass);
        char *enc = b64_encode(plain.p, plain.len);
        buf_free(&plain);
        buf_t req = {0};
        buf_addf(&req, "AUTH PLAIN %s\r\n", enc);
        free(enc);
        bool ok = io_write_all(&c.io, req.p, req.len);
        buf_free(&req);
        buf_t resp = {0};
        int code = ok ? smtp_read_resp(&c, &resp) : -1;
        if (code == 334) {
            fprintf(stderr, "auth: unexpected server challenge\n");
            buf_free(&resp);
            io_close(&c.io);
            return 1;
        }
        if (code != 235) {
            fprintf(stderr, "auth: %s\n",
                    resp.p && resp.len ? (char *)resp.p : g_err);
            buf_free(&resp);
            io_close(&c.io);
            return 1;
        }
        buf_free(&resp);
    }
    if (!smtp_cmd(&c, 250, "MAIL FROM:<%s>", from)) {
        fprintf(stderr, "mail from: %s\n", g_err);
        io_close(&c.io);
        return 1;
    }
    if (!smtp_cmd(&c, 250, "RCPT TO:<%s>", to)) {
        fprintf(stderr, "rcpt: %s\n", g_err);
        io_close(&c.io);
        return 1;
    }
    if (!smtp_cmd(&c, 354, "DATA")) {
        fprintf(stderr, "data: %s\n", g_err);
        io_close(&c.io);
        return 1;
    }
    /* build message like Go */
    buf_t msg = {0};
    char *enc_subject = b64_encode((const unsigned char *)subject,
                                   strlen(subject));
    char datebuf[64];
    time_t now = time(NULL);
    struct tm tmv;
    localtime_r(&now, &tmv);
    /* RFC1123Z with English names regardless of locale */
    static const char *wdays[] = { "Sun","Mon","Tue","Wed","Thu","Fri","Sat" };
    static const char *mons[] = { "Jan","Feb","Mar","Apr","May","Jun",
                                  "Jul","Aug","Sep","Oct","Nov","Dec" };
    long gmtoff = tmv.tm_gmtoff;
    int sign = gmtoff < 0 ? -1 : 1;
    long ao = gmtoff < 0 ? -gmtoff : gmtoff;
    snprintf(datebuf, sizeof datebuf, "%s, %02d %s %d %02d:%02d:%02d %c%02ld%02ld",
             wdays[tmv.tm_wday], tmv.tm_mday, mons[tmv.tm_mon],
             tmv.tm_year + 1900, tmv.tm_hour, tmv.tm_min, tmv.tm_sec,
             sign < 0 ? '-' : '+', ao / 3600, (ao % 3600) / 60);
    buf_addf(&msg, "From: %s\r\nTo: %s\r\nSubject: =?UTF-8?B?%s?=\r\n"
                   "Date: %s\r\nMIME-Version: 1.0\r\n",
             from, to, enc_subject, datebuf);
    free(enc_subject);
    /* text part: normalize to CRLF + trailing CRLF */
    buf_t text = {0};
    for (size_t i = 0; i < bodylen; i++) {
        if (body[i] == '\r' && i + 1 < bodylen && body[i+1] == '\n') continue;
        if (body[i] == '\n') buf_adds(&text, "\r\n");
        else buf_add(&text, body + i, 1);
    }
    buf_adds(&text, "\r\n");
    if (attaches.n == 0) {
        buf_adds(&msg, "Content-Type: text/plain; charset=UTF-8\r\n\r\n");
        buf_add(&msg, text.p, text.len);
    } else {
        struct timespec ts;
        clock_gettime(CLOCK_REALTIME, &ts);
        char boundary[64];
        snprintf(boundary, sizeof boundary, "gf-boundary-%lld",
                 (long long)ts.tv_sec * 1000000000LL + ts.tv_nsec);
        buf_addf(&msg, "Content-Type: multipart/mixed; boundary=\"%s\"\r\n\r\n",
                 boundary);
        buf_addf(&msg, "--%s\r\nContent-Type: text/plain; charset=UTF-8\r\n\r\n",
                 boundary);
        buf_add(&msg, text.p, text.len);
        for (int i = 0; i < attaches.n; i++) {
            const char *path = attaches.items[i];
            FILE *f = fopen(path, "rb");
            if (!f) {
                fprintf(stderr, "attach: open %s: %s\n", path,
                        strerror(errno));
                return 1;
            }
            size_t dlen;
            unsigned char *data = read_all_cap(f, 0, &dlen);
            fclose(f);
            if (!data) {
                fprintf(stderr, "attach: read %s failed\n", path);
                return 1;
            }
            const char *name = strrchr(path, '/');
            name = name ? name + 1 : path;
            const char *ctype = "application/octet-stream";
            size_t nl = strlen(name);
            if ((nl > 4 && strcasecmp(name + nl - 4, ".jpg") == 0) ||
                (nl > 5 && strcasecmp(name + nl - 5, ".jpeg") == 0))
                ctype = "image/jpeg";
            buf_addf(&msg, "--%s\r\nContent-Type: %s; name=\"%s\"\r\n"
                           "Content-Disposition: attachment; filename=\"%s\"\r\n"
                           "Content-Transfer-Encoding: base64\r\n\r\n",
                     boundary, ctype, name, name);
            char *enc = b64_encode(data, dlen);
            free(data);
            size_t el = strlen(enc);
            for (size_t off = 0; off < el; off += 76) {
                size_t take = el - off > 76 ? 76 : el - off;
                buf_add(&msg, enc + off, take);
                buf_adds(&msg, "\r\n");
            }
            if (el == 0) buf_adds(&msg, "\r\n");
            free(enc);
        }
        buf_addf(&msg, "--%s--\r\n", boundary);
    }
    buf_free(&text);
    /* dot-stuffing like Go textproto DotWriter */
    buf_t wire = {0};
    bool line_start = true;
    for (size_t i = 0; i < msg.len; i++) {
        if (line_start && msg.p[i] == '.') buf_adds(&wire, ".");
        buf_add(&wire, msg.p + i, 1);
        line_start = msg.p[i] == '\n';
    }
    buf_free(&msg);
    if (wire.len < 2 || wire.p[wire.len-2] != '\r' ||
        wire.p[wire.len-1] != '\n')
        buf_adds(&wire, "\r\n");
    buf_adds(&wire, ".\r\n");
    if (!io_write_all(&c.io, wire.p, wire.len)) {
        fprintf(stderr, "write: write failed\n");
        buf_free(&wire);
        io_close(&c.io);
        return 1;
    }
    buf_free(&wire);
    {
        buf_t resp = {0};
        int code = smtp_read_resp(&c, &resp);
        if (code != 250) {
            fprintf(stderr, "close: %s\n",
                    resp.p && resp.len ? (char *)resp.p : g_err);
            buf_free(&resp);
            io_close(&c.io);
            return 1;
        }
        buf_free(&resp);
    }
    smtp_cmd(&c, 221, "QUIT"); /* result ignored, like Go */
    io_close(&c.io);
    printf("sent\n");
    return 0;
}

/* ---------- MIME decoding ---------- */
static unsigned char *qp_decode(const char *in, size_t inlen, size_t *outlen) {
    buf_t b = {0};
    for (size_t i = 0; i < inlen; i++) {
        if (in[i] == '=' && i + 2 < inlen &&
            isxdigit((unsigned char)in[i+1]) &&
            isxdigit((unsigned char)in[i+2])) {
            char hx[3] = { in[i+1], in[i+2], 0 };
            unsigned char v = strtol(hx, NULL, 16);
            buf_add(&b, &v, 1);
            i += 2;
        } else if (in[i] == '=' && i + 1 < inlen &&
                   (in[i+1] == '\n' ||
                    (in[i+1] == '\r' && i + 2 < inlen && in[i+2] == '\n'))) {
            /* soft line break */
            i += in[i+1] == '\r' ? 2 : 1;
        } else {
            buf_add(&b, in + i, 1);
        }
    }
    *outlen = b.len;
    if (!b.p) return (unsigned char *)xstrdup("");
    return b.p;
}
static char *decode_words(const char *s) {
    /* adjacent encoded-words separated by whitespace join without space */
    buf_t joined = {0};
    for (size_t i = 0; s[i];) {
        if (s[i] == '?' && s[i+1] == '=' &&
            (s[i+2] == ' ' || s[i+2] == '\t')) {
            size_t j = i + 2;
            while (s[j] == ' ' || s[j] == '\t') j++;
            if (s[j] == '=' && s[j+1] == '?') {
                buf_adds(&joined, "?=");
                i = j;
                continue;
            }
        }
        buf_add(&joined, s + i, 1);
        i++;
    }
    const char *in = joined.p ? (char *)joined.p : "";
    buf_t out = {0};
    size_t n = strlen(in);
    for (size_t i = 0; i < n;) {
        if (in[i] == '=' && i + 1 < n && in[i+1] == '?') {
            const char *q1 = strchr(in + i + 2, '?');
            if (q1 && q1 > in + i + 2 && q1[1] &&
                (q1[1] == 'B' || q1[1] == 'b' || q1[1] == 'Q' ||
                 q1[1] == 'q') && q1[2] == '?') {
                const char *q2 = strchr(q1 + 3, '?');
                if (q2 && q2[1] == '=') {
                    char *charset = xstrndup(in + i + 2, q1 - (in + i + 2));
                    char *payload = xstrndup(q1 + 3, q2 - (q1 + 3));
                    unsigned char *raw = NULL;
                    size_t rawlen = 0;
                    if (q1[1] == 'B' || q1[1] == 'b') {
                        raw = b64_decode(payload, strlen(payload), &rawlen);
                    } else {
                        for (char *p = payload; *p; p++)
                            if (*p == '_') *p = ' ';
                        raw = qp_decode(payload, strlen(payload), &rawlen);
                    }
                    if (raw) {
                        char *u = bytes_to_utf8(raw, rawlen);
                        buf_adds(&out, u);
                        free(u);
                        free(raw);
                    } else {
                        buf_add(&out, in + i, (q2 + 2) - (in + i));
                    }
                    free(charset);
                    free(payload);
                    i = (q2 + 2) - in;
                    continue;
                }
            }
        }
        buf_add(&out, in + i, 1);
        i++;
    }
    buf_free(&joined);
    if (!out.p) return xstrdup("");
    return (char *)out.p;
}
typedef struct { char *key, *val; } header_t;
typedef struct { header_t *h; int n, cap; } headers_t;
static const char *header_get(headers_t *hs, const char *key) {
    for (int i = 0; i < hs->n; i++)
        if (strcmp(hs->h[i].key, key) == 0) return hs->h[i].val;
    return "";
}
static void headers_free(headers_t *hs) {
    for (int i = 0; i < hs->n; i++) { free(hs->h[i].key); free(hs->h[i].val); }
    free(hs->h);
    hs->h = NULL; hs->n = hs->cap = 0;
}
/* returns body pointer inside raw copy; caller frees *head_copy */
static const char *parse_headers(const char *raw, headers_t *hs,
                                 char **head_copy) {
    const char *body = "";
    const char *split = strstr(raw, "\r\n\r\n");
    size_t headlen;
    if (split) { headlen = split - raw; body = split + 4; }
    else {
        split = strstr(raw, "\n\n");
        if (split) { headlen = split - raw; body = split + 2; }
        else headlen = strlen(raw);
    }
    char *head = xstrndup(raw, headlen);
    *head_copy = head;
    /* normalize CRLF, unfold */
    buf_t norm = {0};
    for (size_t i = 0; head[i]; i++) {
        if (head[i] == '\r' && head[i+1] == '\n') continue;
        buf_add(&norm, head + i, 1);
    }
    buf_t unfolded = {0};
    const char *np = norm.p ? (char *)norm.p : "";
    for (size_t i = 0; np[i]; i++) {
        if (np[i] == '\n' && (np[i+1] == ' ' || np[i+1] == '\t')) {
            buf_adds(&unfolded, " ");
            i++;
            while (np[i+1] == ' ' || np[i+1] == '\t') i++;
            continue;
        }
        buf_add(&unfolded, np + i, 1);
    }
    buf_free(&norm);
    char *save = NULL;
    for (char *line = strtok_r(unfolded.p ? (char *)unfolded.p : "",
                               "\n", &save);
         line; line = strtok_r(NULL, "\n", &save)) {
        char *colon = strchr(line, ':');
        if (!colon || colon == line) continue;
        *colon = 0;
        char *k = line;
        while (isspace((unsigned char)*k)) k++;
        char *ke = k + strlen(k);
        while (ke > k && isspace((unsigned char)ke[-1])) *--ke = 0;
        for (char *p = k; *p; p++) *p = tolower((unsigned char)*p);
        char *v = colon + 1;
        while (isspace((unsigned char)*v)) v++;
        char *ve = v + strlen(v);
        while (ve > v && isspace((unsigned char)ve[-1])) *--ve = 0;
        bool dup = false;
        for (int i = 0; i < hs->n; i++)
            if (strcmp(hs->h[i].key, k) == 0) dup = true;
        if (dup) continue;
        if (hs->n == hs->cap) {
            hs->cap = hs->cap ? hs->cap * 2 : 16;
            hs->h = xrealloc(hs->h, hs->cap * sizeof(header_t));
        }
        hs->h[hs->n].key = xstrdup(k);
        hs->h[hs->n].val = xstrdup(v);
        hs->n++;
    }
    buf_free(&unfolded);
    return body;
}
static char *decode_body(const char *body, const char *cte) {
    char low[64];
    size_t n = strlen(cte);
    while (n && isspace((unsigned char)cte[n-1])) n--;
    size_t start = 0;
    while (start < n && isspace((unsigned char)cte[start])) start++;
    size_t ll = n - start;
    if (ll >= sizeof low) ll = sizeof low - 1;
    for (size_t i = 0; i < ll; i++)
        low[i] = tolower((unsigned char)cte[start + i]);
    low[ll] = 0;
    unsigned char *raw;
    size_t rawlen;
    if (strcmp(low, "base64") == 0) {
        buf_t clean = {0};
        for (const char *p = body; *p; p++)
            if (isalnum((unsigned char)*p) || *p == '+' || *p == '/' ||
                *p == '=')
                buf_add(&clean, p, 1);
        raw = b64_decode(clean.p ? (char *)clean.p : "", clean.len, &rawlen);
        buf_free(&clean);
        if (!raw) { raw = (unsigned char *)xstrdup(body); rawlen = strlen(body); }
    } else if (strcmp(low, "quoted-printable") == 0) {
        raw = qp_decode(body, strlen(body), &rawlen);
    } else {
        raw = (unsigned char *)xstrdup(body);
        rawlen = strlen(body);
    }
    char *u = bytes_to_utf8(raw, rawlen);
    free(raw);
    return u;
}
static char *param_of(const char *ct, const char *key) {
    size_t kl = strlen(key);
    for (const char *p = ct; *p; p++) {
        if (strncasecmp(p, key, kl) != 0) continue;
        const char *q = p + kl;
        while (*q == ' ' || *q == '\t') q++;
        if (*q != '=') continue;
        q++;
        while (*q == ' ' || *q == '\t') q++;
        if (*q == '"') q++;
        const char *e = q;
        while (*e && *e != '"' && *e != ';') e++;
        while (e > q && isspace((unsigned char)e[-1])) e--;
        return xstrndup(q, e - q);
    }
    return xstrdup("");
}
static char *snippet_of(const char *raw) {
    headers_t hs = {0};
    char *head_copy = NULL;
    const char *body = parse_headers(raw, &hs, &head_copy);
    const char *ct_raw = header_get(&hs, "content-type");
    char *ct = xstrdup(ct_raw);
    for (char *p = ct; *p; p++) *p = tolower((unsigned char)*p);
    char *text = NULL;
    if (strncmp(ct, "multipart/", 10) == 0) {
        char *boundary = param_of(ct_raw, "boundary");
        if (boundary[0]) {
            buf_t delim = {0};
            buf_adds(&delim, "--");
            buf_adds(&delim, boundary);
            char *html_part = NULL;
            const char *p = body;
            bool first = true;
            while (p) {
                const char *next = strstr(p, (char *)delim.p);
                const char *part_end = next ? next : p + strlen(p);
                if (!first) {
                    char *part = xstrndup(p, part_end - p);
                    char *trimmed = part;
                    while (*trimmed == '\r' || *trimmed == '\n') trimmed++;
                    headers_t ph = {0};
                    char *phc = NULL;
                    const char *pb = parse_headers(trimmed, &ph, &phc);
                    const char *pct_raw = header_get(&ph, "content-type");
                    char *pct = xstrdup(pct_raw);
                    for (char *q = pct; *q; q++)
                        *q = tolower((unsigned char)*q);
                    if (strncmp(pct, "multipart/", 10) == 0) {
                        char *s = snippet_of(trimmed);
                        if (s[0]) { text = s; }
                        else free(s);
                    } else if (strncmp(pct, "text/plain", 10) == 0) {
                        char *t = decode_body(pb, header_get(&ph, "content-transfer-encoding"));
                        /* TrimSpace check */
                        bool nonspace = false;
                        for (char *q = t; *q; q++)
                            if (!isspace((unsigned char)*q)) nonspace = true;
                        if (nonspace) text = t;
                        else free(t);
                    } else if (strncmp(pct, "text/html", 9) == 0 &&
                               !html_part) {
                        html_part = decode_body(pb, header_get(&ph, "content-transfer-encoding"));
                    }
                    free(pct);
                    headers_free(&ph);
                    free(phc);
                    free(part);
                    if (text) break;
                }
                first = false;
                if (!next) break;
                p = next + delim.len;
            }
            if (!text) text = html_part ? html_part : xstrdup("");
            else free(html_part);
            buf_free(&delim);
        } else {
            text = xstrdup("");
        }
        free(boundary);
    } else {
        text = decode_body(body, header_get(&hs, "content-transfer-encoding"));
    }
    free(ct);
    headers_free(&hs);
    free(head_copy);
    /* strip HTML */
    if (strchr(text, '<') && strchr(text, '>')) {
        buf_t b = {0};
        const char *p = text;
        while (*p) {
            if (*p == '<') {
                /* script/style block */
                const char *tag = NULL;
                if (strncasecmp(p, "<script", 7) == 0) tag = "</script>";
                else if (strncasecmp(p, "<style", 6) == 0) tag = "</style>";
                if (tag) {
                    /* find closing tag case-insensitively */
                    const char *q = p;
                    const char *found = NULL;
                    size_t tl = strlen(tag);
                    for (; *q; q++)
                        if (strncasecmp(q, tag, tl) == 0) { found = q; break; }
                    if (found) {
                        const char *gt = strchr(found, '>');
                        buf_adds(&b, " ");
                        p = gt ? gt + 1 : found + tl;
                        continue;
                    }
                }
                const char *gt = strchr(p, '>');
                if (gt) { buf_adds(&b, " "); p = gt + 1; continue; }
            }
            buf_add(&b, p, 1);
            p++;
        }
        free(text);
        text = b.p ? (char *)b.p : xstrdup("");
    }
    /* &nbsp; -> space, collapse whitespace, trim */
    buf_t b = {0};
    bool last_space = true; /* trims leading */
    for (const char *p = text; *p;) {
        if (strncmp(p, "&nbsp;", 6) == 0) {
            if (!last_space) buf_adds(&b, " ");
            last_space = true;
            p += 6;
            continue;
        }
        if (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r' ||
            *p == '\f' || *p == '\v') {
            if (!last_space) buf_adds(&b, " ");
            last_space = true;
            p++;
            continue;
        }
        buf_add(&b, p, 1);
        last_space = false;
        p++;
    }
    free(text);
    text = b.p ? (char *)b.p : xstrdup("");
    size_t tl = strlen(text);
    while (tl && text[tl-1] == ' ') text[--tl] = 0;
    /* truncate to 200 runes + … */
    size_t i = 0;
    int runes = 0;
    while (i < tl && runes < 200) {
        uint32_t r;
        int sz = utf8_decode((unsigned char *)text + i, tl - i, &r);
        i += sz > 0 ? sz : 1;
        runes++;
    }
    if (i < tl) {
        char *trunc = xmalloc(i + 4);
        memcpy(trunc, text, i);
        memcpy(trunc + i, "…", 3);
        trunc[i + 3] = 0;
        free(text);
        text = trunc;
    }
    return text;
}

/* ---------- IMAP client ---------- */
#define IMAP_MAX_LINE (64 << 10)
#define IMAP_MAX_LITERAL (8 << 20)
#define IMAP_MAX_LINES 10000
#define IMAP_MAX_LITERAL_TOTAL (16 << 20)
typedef struct {
    io_t io;
    int tag;
} imap_t;
typedef struct {
    char **lines; int nlines, caplines;
    char **literals; size_t *litlens; int nlits, caplits;
} imap_resp_t;
static void imap_resp_free(imap_resp_t *r) {
    for (int i = 0; i < r->nlines; i++) free(r->lines[i]);
    for (int i = 0; i < r->nlits; i++) free(r->literals[i]);
    free(r->lines); free(r->literals); free(r->litlens);
    memset(r, 0, sizeof *r);
}
static void imap_resp_line(imap_resp_t *r, const char *s, size_t n) {
    if (r->nlines == r->caplines) {
        r->caplines = r->caplines ? r->caplines * 2 : 16;
        r->lines = xrealloc(r->lines, r->caplines * sizeof(char *));
    }
    r->lines[r->nlines++] = xstrndup(s, n);
}
static void imap_resp_lit(imap_resp_t *r, char *data, size_t n) {
    if (r->nlits == r->caplits) {
        r->caplits = r->caplits ? r->caplits * 2 : 4;
        r->literals = xrealloc(r->literals, r->caplits * sizeof(char *));
        r->litlens = xrealloc(r->litlens, r->caplits * sizeof(size_t));
    }
    r->literals[r->nlits] = data;
    r->litlens[r->nlits] = n;
    r->nlits++;
}
/* literal size at end of line: {n}\r\n ; -1 if none */
static long long literal_size(const char *line, size_t len) {
    size_t end = len;
    if (end && line[end-1] == '\n') end--;
    if (end && line[end-1] == '\r') end--;
    if (end == 0 || line[end-1] != '}') return -1;
    size_t i = end - 1;
    while (i > 0 && isdigit((unsigned char)line[i-1])) i--;
    if (i == end - 1 || i == 0 || line[i-1] != '{') return -1;
    char num[32];
    size_t nl = end - 1 - i;
    if (nl >= sizeof num) return -2;
    memcpy(num, line + i, nl); num[nl] = 0;
    return strtoll(num, NULL, 10);
}
static bool imap_cmd(imap_t *c, imap_resp_t *resp, const char *fmt, ...) {
    memset(resp, 0, sizeof *resp);
    set_timeouts(c->io.fd, 45);
    c->tag++;
    char tag[16];
    snprintf(tag, sizeof tag, "a%03d", c->tag);
    char cmdbuf[8192];
    va_list ap; va_start(ap, fmt);
    vsnprintf(cmdbuf, sizeof cmdbuf, fmt, ap);
    va_end(ap);
    buf_t req = {0};
    buf_addf(&req, "%s %s\r\n", tag, cmdbuf);
    bool ok = io_write_all(&c->io, req.p, req.len);
    buf_free(&req);
    if (!ok) { set_err("write failed"); return false; }
    long long literal_total = 0;
    buf_t line = {0};
    for (;;) {
        if (resp->nlines > IMAP_MAX_LINES) {
            set_err("too many response lines");
            buf_free(&line);
            return false;
        }
        if (!io_read_line(&c->io, &line, IMAP_MAX_LINE)) {
            if (line.len > IMAP_MAX_LINE)
                set_err("imap line exceeds %d bytes", IMAP_MAX_LINE);
            else if (!g_err[0])
                set_err("connection closed");
            buf_free(&line);
            return false;
        }
        long long lit = literal_size((char *)line.p, line.len);
        if (lit == -2 || lit > IMAP_MAX_LITERAL) {
            set_err("literal size exceeds limit %d", IMAP_MAX_LITERAL);
            buf_free(&line);
            return false;
        }
        if (lit >= 0) {
            literal_total += lit;
            if (literal_total > IMAP_MAX_LITERAL_TOTAL) {
                set_err("literal total exceeds limit %d",
                        IMAP_MAX_LITERAL_TOTAL);
                buf_free(&line);
                return false;
            }
            char *data = xmalloc(lit + 1);
            if (!io_read_exact(&c->io, (unsigned char *)data, lit)) {
                free(data);
                set_err("connection closed in literal");
                buf_free(&line);
                return false;
            }
            data[lit] = 0;
            imap_resp_lit(resp, data, lit);
            size_t tl = line.len;
            while (tl && (line.p[tl-1] == '\r' || line.p[tl-1] == '\n')) tl--;
            imap_resp_line(resp, (char *)line.p, tl);
            continue;
        }
        size_t tl = line.len;
        while (tl && (line.p[tl-1] == '\r' || line.p[tl-1] == '\n')) tl--;
        line.p[tl] = 0;
        size_t taglen = strlen(tag);
        if (tl > taglen && strncmp((char *)line.p, tag, taglen) == 0 &&
            line.p[taglen] == ' ') {
            const char *rest = (char *)line.p + taglen;
            while (*rest == ' ') rest++;
            bool good = strncmp(rest, "OK", 2) == 0;
            if (!good) set_err("%s", rest);
            buf_free(&line);
            return good;
        }
        imap_resp_line(resp, (char *)line.p, tl);
    }
}
static bool dial_imap(const char *host, const char *port, imap_t *c) {
    memset(c, 0, sizeof *c);
    bool implicit = strcmp(port, "993") == 0;
    if (implicit) {
        if (!dial_tls(host, port, &c->io)) return false;
    } else {
        if (!dial_raw(host, port, &c->io)) return false;
    }
    set_timeouts(c->io.fd, 45);
    buf_t greet = {0};
    if (!io_read_line(&c->io, &greet, IMAP_MAX_LINE)) {
        set_err("no greeting");
        buf_free(&greet);
        io_close(&c->io);
        return false;
    }
    bool greet_ok = strncmp((char *)greet.p, "* OK", 4) == 0 ||
                    strncmp((char *)greet.p, "* PREAUTH", 9) == 0;
    if (!greet_ok) {
        size_t gl = greet.len;
        while (gl && isspace(greet.p[gl-1])) greet.p[--gl] = 0;
        set_err("bad greeting: %s", (char *)greet.p);
        buf_free(&greet);
        io_close(&c->io);
        return false;
    }
    buf_free(&greet);
    if (!implicit) {
        imap_resp_t resp;
        if (!imap_cmd(c, &resp, "CAPABILITY")) {
            char saved[1024];
            snprintf(saved, sizeof saved, "%s", g_err);
            set_err("capability before starttls: %s", saved);
            imap_resp_free(&resp);
            io_close(&c->io);
            return false;
        }
        bool advertised = false;
        for (int i = 0; i < resp.nlines; i++) {
            char *save = NULL;
            char *copy = xstrdup(resp.lines[i]);
            for (char *f = strtok_r(copy, " \t", &save); f;
                 f = strtok_r(NULL, " \t", &save))
                if (strcasecmp(f, "STARTTLS") == 0) advertised = true;
            free(copy);
        }
        imap_resp_free(&resp);
        if (!advertised) {
            set_err("server does not advertise STARTTLS on port %s, "
                    "refusing plaintext login", port);
            io_close(&c->io);
            return false;
        }
        if (!imap_cmd(c, &resp, "STARTTLS")) {
            char saved[1024];
            snprintf(saved, sizeof saved, "%s", g_err);
            set_err("starttls refused: %s", saved);
            imap_resp_free(&resp);
            io_close(&c->io);
            return false;
        }
        imap_resp_free(&resp);
        char bare[300];
        unbracket(host, bare, sizeof bare);
        if (!io_start_tls(&c->io, bare, 45)) {
            char saved[1024];
            snprintf(saved, sizeof saved, "%s", g_err);
            set_err("starttls: %s", saved);
            io_close(&c->io);
            return false;
        }
        set_timeouts(c->io.fd, 45);
    }
    return true;
}
static char *imap_quote(const char *s) {
    if (has_crlf(s)) return NULL;
    buf_t b = {0};
    buf_adds(&b, "\"");
    for (const char *p = s; *p; p++) {
        if (*p == '\\' || *p == '"') buf_adds(&b, "\\");
        buf_add(&b, p, 1);
    }
    buf_adds(&b, "\"");
    return (char *)b.p;
}
/* ---------- IMAP state / search / trash ---------- */
typedef struct {
    long long validity, last_uid;
    bool exists, malformed;
} imap_state_t;
static bool read_imap_state(const char *path, imap_state_t *st) {
    memset(st, 0, sizeof *st);
    FILE *f = fopen(path, "r");
    if (!f) {
        if (errno == ENOENT) return true;
        set_err("%s", strerror(errno));
        return false;
    }
    size_t len;
    unsigned char *data = read_all_cap(f, 0, &len);
    fclose(f);
    if (!data) { set_err("read state file failed"); return false; }
    char *s = (char *)data;
    while (*s && isspace((unsigned char)*s)) s++;
    char *e = s + strlen(s);
    while (e > s && isspace((unsigned char)e[-1])) *--e = 0;
    if (!*s) { free(data); return true; }
    char *fields[4];
    int nf = 0;
    char *p = s;
    while (*p && nf < 4) {
        while (*p == ':' || *p == '\n' || *p == '\r' || *p == '\t' ||
               *p == ' ')
            p++;
        if (!*p) break;
        fields[nf++] = p;
        while (*p && *p != ':' && *p != '\n' && *p != '\r' && *p != '\t' &&
               *p != ' ')
            p++;
        if (*p) *p++ = 0;
    }
    if (nf != 2) {
        st->exists = true; st->malformed = true;
        free(data);
        return true;
    }
    char *e1, *e2;
    long long v = strtoll(fields[0], &e1, 10);
    long long l = strtoll(fields[1], &e2, 10);
    if (*e1 || *e2 || v <= 0 || l < 0) {
        st->exists = true; st->malformed = true;
    } else {
        st->validity = v; st->last_uid = l; st->exists = true;
    }
    free(data);
    return true;
}
static bool write_imap_state(const char *path, long long validity,
                             long long last_uid) {
    char *tmp = xmalloc(strlen(path) + 5);
    sprintf(tmp, "%s.tmp", path);
    FILE *o = fopen(tmp, "w");
    if (!o) { set_err("%s", strerror(errno)); free(tmp); return false; }
    chmod(tmp, 0600);
    fprintf(o, "%lld:%lld\n", validity, last_uid);
    bool ok = fclose(o) == 0 && rename(tmp, path) == 0;
    if (!ok) { set_err("%s", strerror(errno)); unlink(tmp); }
    free(tmp);
    return ok;
}
static int cmp_ll(const void *a, const void *b) {
    long long x = *(const long long *)a, y = *(const long long *)b;
    return x < y ? -1 : x > y ? 1 : 0;
}
static bool search_uids(imap_t *c, const char *criteria,
                        long long **out, int *nout) {
    imap_resp_t resp;
    *out = NULL; *nout = 0;
    if (!imap_cmd(c, &resp, "%s", criteria)) {
        imap_resp_free(&resp);
        return false;
    }
    int cap = 0;
    for (int i = 0; i < resp.nlines; i++) {
        if (strncmp(resp.lines[i], "* SEARCH", 8) != 0) continue;
        char *save = NULL;
        char *copy = xstrdup(resp.lines[i]);
        int idx = 0;
        for (char *f = strtok_r(copy, " \t", &save); f;
             f = strtok_r(NULL, " \t", &save), idx++) {
            if (idx < 2) continue;
            char *end;
            long long n = strtoll(f, &end, 10);
            if (*end) continue;
            if (*nout == cap) {
                cap = cap ? cap * 2 : 64;
                *out = xrealloc(*out, cap * sizeof(long long));
            }
            (*out)[(*nout)++] = n;
        }
        free(copy);
    }
    imap_resp_free(&resp);
    if (*nout > 1) qsort(*out, *nout, sizeof(long long), cmp_ll);
    return true;
}
static bool current_max_uid(imap_t *c, long long uidnext, long long *out) {
    if (uidnext > 0) { *out = uidnext - 1; return true; }
    long long *uids; int n;
    if (!search_uids(c, "UID SEARCH ALL", &uids, &n)) return false;
    *out = n ? uids[n-1] : 0;
    free(uids);
    return true;
}
static char *decode_utf7_name(const char *s) {
    buf_t out = {0};
    const char *p = s;
    while (*p) {
        const char *amp = strchr(p, '&');
        if (!amp) { buf_adds(&out, p); break; }
        buf_add(&out, p, amp - p);
        p = amp + 1;
        if (*p == '-') { buf_adds(&out, "&"); p++; continue; }
        const char *dash = strchr(p, '-');
        if (!dash) {
            buf_adds(&out, "&");
            buf_adds(&out, p);
            break;
        }
        char *seg = xstrndup(p, dash - p);
        for (char *q = seg; *q; q++) if (*q == ',') *q = '/';
        size_t sl = strlen(seg);
        size_t pad = (4 - sl % 4) % 4;
        buf_t padded = {0};
        buf_adds(&padded, seg);
        for (size_t i = 0; i < pad; i++) buf_adds(&padded, "=");
        size_t rawlen;
        unsigned char *raw = b64_decode((char *)padded.p, padded.len, &rawlen);
        buf_free(&padded);
        if (!raw) {
            buf_adds(&out, "&");
            buf_add(&out, p, dash - p);
            buf_adds(&out, "-");
        } else {
            for (size_t k = 0; k + 1 < rawlen; k += 2) {
                uint32_t r = (raw[k] << 8) | raw[k+1];
                utf8_encode(&out, r);
            }
            free(raw);
        }
        free(seg);
        p = dash + 1;
    }
    if (!out.p) return xstrdup("");
    return (char *)out.p;
}
static char *find_trash_folder(imap_t *c) {
    imap_resp_t resp;
    if (!imap_cmd(c, &resp, "LIST \"\" \"*\"")) {
        imap_resp_free(&resp);
        return xstrdup("");
    }
    char *fallback = xstrdup("");
    for (int i = 0; i < resp.nlines; i++) {
        const char *l = resp.lines[i];
        if (strncmp(l, "* LIST ", 7) != 0) continue;
        char *name = NULL;
        const char *lastq = strrchr(l, '"');
        if (lastq && lastq > l) {
            const char *start = NULL;
            for (const char *q = l; q < lastq; q++)
                if (*q == '"') start = q;
            if (start) name = xstrndup(start + 1, lastq - start - 1);
        }
        if (!name || !name[0]) {
            free(name);
            const char *sp = strrchr(l, ' ');
            name = xstrdup(sp ? sp + 1 : l);
        }
        /* unescape \" and \\ */
        buf_t un = {0};
        for (char *p = name; *p; p++) {
            if (*p == '\\' && (p[1] == '"' || p[1] == '\\')) p++;
            buf_add(&un, p, 1);
        }
        free(name);
        name = un.p ? (char *)un.p : xstrdup("");
        if (strcasecmp(name, "INBOX") == 0) { free(name); continue; }
        char *low = xstrdup(l);
        for (char *p = low; *p; p++) *p = tolower((unsigned char)*p);
        if (strstr(low, "\\trash")) {
            free(low);
            free(fallback);
            imap_resp_free(&resp);
            return name;
        }
        free(low);
        char *dec = decode_utf7_name(name);
        for (char *p = dec; *p; p++) *p = tolower((unsigned char)*p);
        static const char *kws[] = { "trash", "deleted", "已删除",
                                     "垃圾", "回收站", NULL };
        for (int k = 0; kws[k]; k++) {
            if (strstr(dec, kws[k])) {
                free(fallback);
                fallback = xstrdup(name);
            }
        }
        free(dec);
        free(name);
    }
    imap_resp_free(&resp);
    return fallback;
}
static long long scan_num_after(const char *line, const char *key) {
    const char *p = strstr(line, key);
    if (!p) return -1;
    p += strlen(key);
    if (!isdigit((unsigned char)*p)) return -1;
    return strtoll(p, NULL, 10);
}
/* $UFTrashed keyword marks "already copied to Trash by a previous run":
 * COPY succeeded but STORE/EXPUNGE failed, a retry must not COPY again
 * (duplicate in Trash). Set right after COPY, never before: a crash
 * between COPY and flag can still duplicate on retry, but flag-before-
 * copy could delete the original with no Trash copy at all. */
static bool uid_has_uftrashed(imap_t *c, long long uid) {
    imap_resp_t r;
    bool ok = imap_cmd(c, &r, "UID FETCH %lld (FLAGS)", uid);
    bool found = false;
    if (ok) {
        for (int i = 0; i < r.nlines; i++)
            if (strstr(r.lines[i], "$UFTrashed")) found = true;
    }
    imap_resp_free(&r);
    return found;
}
static bool uid_exists(imap_t *c, long long uid, bool *exists) {
    char crit[64];
    snprintf(crit, sizeof crit, "UID SEARCH UID %lld", uid);
    long long *found; int nfound;
    if (!search_uids(c, crit, &found, &nfound)) return false;
    *exists = nfound > 0;
    free(found);
    return true;
}
static int imap_main(int argc, char **argv) {
    const char *host = "", *port = "993", *user = "", *pass = "";
    const char *state_path = "", *delete_uids = "";
    long long last = 0, expect_validity = 0;
    int days = 0, max_n = 20;
    bool init = false, test = false;
    flagdef_t defs[] = {
        { "days", FT_INT, &days, "only mail from last N days (0=all)", NULL, false },
        { "delete-uids", FT_STR, &delete_uids, "comma UIDs: move to Trash folder if found, else mark \\Deleted", NULL, false },
        { "host", FT_STR, &host, "IMAP server", NULL, false },
        { "init", FT_BOOL, &init, "print current max UID only", NULL, false },
        { "last", FT_INT64, &last, "only UIDs greater than this", NULL, false },
        { "max", FT_INT, &max_n, "max mails per run", "20", false },
        { "pass", FT_STR, &pass, "password / auth code (or MAIL_TOOL_PASS env)", NULL, false },
        { "port", FT_STR, &port, "IMAP port", "993", false },
        { "state", FT_STR, &state_path, "UIDVALIDITY state file (uidvalidity:lastuid)", NULL, false },
        { "test", FT_BOOL, &test, "login+select only", NULL, false },
        { "uidvalidity", FT_INT64, &expect_validity, "expected UIDVALIDITY for -delete-uids (refuse on mismatch)", NULL, false },
        { "user", FT_STR, &user, "login user", NULL, false },
    };
    int ndefs = sizeof defs / sizeof defs[0];
    parse_flags("imap", defs, ndefs, argc, argv);
    pass = resolve_pass(defs, ndefs, pass);
    if (!host[0] || !user[0]) {
        fprintf(stderr, "missing required flags\n");
        return 2;
    }
    if (!valid_host(host) || !valid_port(port) || last < 0 ||
        days < 0 || days > 3650 || max_n < 0 || max_n > 1000) {
        fprintf(stderr, "invalid host/port/last/days/max\n");
        return 2;
    }
    char *q_user = imap_quote(user);
    if (!q_user) {
        fprintf(stderr, "invalid user: value contains CR/LF\n");
        return 2;
    }
    char *q_pass = imap_quote(pass);
    if (!q_pass) {
        fprintf(stderr, "invalid password: value contains CR/LF\n");
        return 2;
    }
    bool last_explicit = flag_seen(defs, ndefs, "last");
    imap_t c;
    g_err[0] = 0;
    if (!dial_imap(host, port, &c)) {
        fprintf(stderr, "connect: %s\n", g_err);
        return 1;
    }
    imap_resp_t resp;
    if (!imap_cmd(&c, &resp, "LOGIN %s %s", q_user, q_pass)) {
        fprintf(stderr, "auth: %s\n", g_err);
        imap_resp_free(&resp);
        io_close(&c.io);
        return 1;
    }
    imap_resp_free(&resp);
    free(q_user); free(q_pass);
    if (!imap_cmd(&c, &resp, "SELECT INBOX")) {
        fprintf(stderr, "select: %s\n", g_err);
        imap_resp_free(&resp);
        io_close(&c.io);
        return 1;
    }
    long long exists = 0, uidnext = 0, uidvalidity = 0;
    for (int i = 0; i < resp.nlines; i++) {
        const char *l = resp.lines[i];
        if (l[0] == '*' && l[1] == ' ' && isdigit((unsigned char)l[2])) {
            char *end;
            long long n = strtoll(l + 2, &end, 10);
            if (strncmp(end, " EXISTS", 7) == 0) exists = n;
        }
        long long v;
        if ((v = scan_num_after(l, "UIDNEXT ")) >= 0) uidnext = v;
        if ((v = scan_num_after(l, "UIDVALIDITY ")) >= 0) uidvalidity = v;
    }
    imap_resp_free(&resp);
    if (delete_uids[0]) {
        long long uids[1024];
        int nuids = 0;
        char *copy = xstrdup(delete_uids);
        char *save = NULL;
        for (char *part = strtok_r(copy, ",", &save); part;
             part = strtok_r(NULL, ",", &save)) {
            while (isspace((unsigned char)*part)) part++;
            char *end;
            long long n = strtoll(part, &end, 10);
            while (isspace((unsigned char)*end)) end++;
            if (*end || end == part || n <= 0 || nuids >= 1024) {
                fprintf(stderr, "invalid delete uid\n");
                return 2;
            }
            uids[nuids++] = n;
        }
        free(copy);
        /* dedupe input: same UID twice would COPY twice on the fallback path */
        {
            int w = 0;
            for (int i = 0; i < nuids; i++) {
                bool dup = false;
                for (int j = 0; j < w; j++)
                    if (uids[j] == uids[i]) dup = true;
                if (!dup) uids[w++] = uids[i];
            }
            nuids = w;
        }
        /* UIDVALIDITY verification before deleting anything: UIDs are only
         * meaningful under the validity they were listed with. Baseline
         * from -uidvalidity and/or the -state file; mismatch, malformed
         * or missing state, or server not reporting validity = refuse.
         * With neither baseline (legacy panel call) we can only warn. */
        {
            long long baseline = expect_validity;
            bool refuse = false;
            if (state_path[0]) {
                imap_state_t st;
                if (!read_imap_state(state_path, &st) || st.malformed ||
                    !st.exists) {
                    fprintf(stderr, "delete: no usable UIDVALIDITY baseline in -state file, refusing\n");
                    refuse = true;
                } else if (baseline && baseline != st.validity) {
                    fprintf(stderr, "delete: -uidvalidity and -state disagree, refusing\n");
                    refuse = true;
                } else {
                    baseline = st.validity;
                }
            }
            if (!refuse && baseline) {
                if (uidvalidity <= 0) {
                    fprintf(stderr, "delete: server did not provide UIDVALIDITY, refusing\n");
                    refuse = true;
                } else if (uidvalidity != baseline) {
                    fprintf(stderr, "delete: UIDVALIDITY changed (%lld -> %lld), refusing to delete by stale UIDs\n",
                            baseline, uidvalidity);
                    refuse = true;
                }
            }
            if (!baseline && !refuse)
                fprintf(stderr, "delete: WARNING no -uidvalidity/-state baseline, deleting without UIDVALIDITY verification\n");
            if (refuse) {
                for (int i = 0; i < nuids; i++)
                    printf("%lld\tfail\n", uids[i]);
                fflush(stdout);
                imap_resp_t r;
                imap_cmd(&c, &r, "LOGOUT");
                imap_resp_free(&r);
                io_close(&c.io);
                return 1;
            }
        }
        char *trash = find_trash_folder(&c);
        for (int i = 0; i < nuids; i++) {
            long long uid = uids[i];
            const char *status = "fail";
            if (trash[0]) {
                char *qt = imap_quote(trash);
                if (qt) {
                    imap_resp_t r;
                    if (imap_cmd(&c, &r, "UID MOVE %lld %s", uid, qt)) {
                        status = "moved";
                        imap_resp_free(&r);
                    } else {
                        imap_resp_free(&r);
                        /* MOVE error may be ambiguous (response lost after
                         * the server moved it): if the UID is gone from
                         * INBOX it did move; COPYing would duplicate. */
                        bool exists = true;
                        if (uid_exists(&c, uid, &exists) && !exists) {
                            status = "moved";
                        } else {
                            bool copied = uid_has_uftrashed(&c, uid);
                            if (!copied &&
                                imap_cmd(&c, &r, "UID COPY %lld %s", uid, qt)) {
                                copied = true;
                                imap_resp_free(&r);
                                /* mark before STORE/EXPUNGE so a retry
                                 * after their failure skips the COPY */
                                imap_resp_t r2;
                                if (!imap_cmd(&c, &r2,
                                              "UID STORE %lld +FLAGS.SILENT ($UFTrashed)",
                                              uid))
                                    fprintf(stderr, "delete %lld: cannot set $UFTrashed, retry may duplicate in Trash\n", uid);
                                imap_resp_free(&r2);
                            } else if (!copied) {
                                imap_resp_free(&r);
                            }
                            if (copied) {
                                if (imap_cmd(&c, &r,
                                             "UID STORE %lld +FLAGS.SILENT (\\Deleted)",
                                             uid)) {
                                    imap_resp_free(&r);
                                    if (imap_cmd(&c, &r, "UID EXPUNGE %lld",
                                                 uid)) {
                                        status = "moved";
                                    } else {
                                        status = "copied-marked";
                                    }
                                    imap_resp_free(&r);
                                } else {
                                    status = "copied";
                                    imap_resp_free(&r);
                                }
                            }
                        }
                    }
                    free(qt);
                }
            } else {
                imap_resp_t r;
                if (imap_cmd(&c, &r,
                             "UID STORE %lld +FLAGS.SILENT (\\Deleted)",
                             uid))
                    status = "marked";
                imap_resp_free(&r);
            }
            if (strcmp(status, "moved") == 0) {
                char crit[64];
                snprintf(crit, sizeof crit, "UID SEARCH UID %lld", uid);
                long long *found; int nfound;
                if (search_uids(&c, crit, &found, &nfound)) {
                    if (nfound > 0) status = "fail";
                    free(found);
                }
            }
            printf("%lld\t%s\n", uid, status);
            fflush(stdout);
        }
        free(trash);
        imap_resp_t r;
        imap_cmd(&c, &r, "LOGOUT");
        imap_resp_free(&r);
        io_close(&c.io);
        return 0;
    }
    if (test) {
        printf("ok exists=%lld uidnext=%lld uidvalidity=%lld\n",
               exists, uidnext, uidvalidity);
        imap_resp_t r;
        imap_cmd(&c, &r, "LOGOUT");
        imap_resp_free(&r);
        io_close(&c.io);
        return 0;
    }
    long long eff_last = last;
    if (state_path[0]) {
        if (uidvalidity <= 0) {
            fprintf(stderr,
                    "server did not provide UIDVALIDITY, refusing with -state\n");
            io_close(&c.io);
            return 1;
        }
        imap_state_t st;
        if (!read_imap_state(state_path, &st)) {
            fprintf(stderr, "state: %s\n", g_err);
            io_close(&c.io);
            return 1;
        }
        if (!init && (st.malformed ||
                      (st.exists && st.validity != uidvalidity))) {
            long long max_uid;
            if (!current_max_uid(&c, uidnext, &max_uid)) {
                fprintf(stderr, "search: %s\n", g_err);
                io_close(&c.io);
                return 1;
            }
            if (!write_imap_state(state_path, uidvalidity, max_uid)) {
                fprintf(stderr, "state write: %s\n", g_err);
                io_close(&c.io);
                return 1;
            }
            printf("__UIDVALIDITY_CHANGED__\n");
            imap_resp_t r;
            imap_cmd(&c, &r, "LOGOUT");
            imap_resp_free(&r);
            io_close(&c.io);
            return 0;
        }
        if (!st.exists && !init) {
            if (!write_imap_state(state_path, uidvalidity, eff_last)) {
                fprintf(stderr, "state write: %s\n", g_err);
                io_close(&c.io);
                return 1;
            }
        } else if (st.exists && !last_explicit) {
            eff_last = st.last_uid;
        }
    }
    char search[256];
    if (eff_last > 0)
        snprintf(search, sizeof search, "UID SEARCH UID %lld:*",
                 eff_last + 1);
    else
        snprintf(search, sizeof search, "UID SEARCH ALL");
    if (days > 0) {
        time_t t = time(NULL) - (time_t)days * 86400;
        struct tm tmv;
        localtime_r(&t, &tmv);
        static const char *mons[] = { "Jan","Feb","Mar","Apr","May","Jun",
                                      "Jul","Aug","Sep","Oct","Nov","Dec" };
        char since[64];
        snprintf(since, sizeof since, " SINCE %d-%s-%d", tmv.tm_mday,
                 mons[tmv.tm_mon], tmv.tm_year + 1900);
        strncat(search, since, sizeof search - strlen(search) - 1);
    }
    long long *all_uids; int n_all;
    if (!search_uids(&c, search, &all_uids, &n_all)) {
        fprintf(stderr, "search: %s\n", g_err);
        io_close(&c.io);
        return 1;
    }
    long long *uids = xmalloc(sizeof(long long) * (n_all ? n_all : 1));
    int n_uids = 0;
    for (int i = 0; i < n_all; i++)
        if (all_uids[i] > eff_last) uids[n_uids++] = all_uids[i];
    free(all_uids);
    if (init) {
        long long max_uid = eff_last;
        if (uidnext > 0 && uidnext - 1 > max_uid) max_uid = uidnext - 1;
        if (n_uids > 0 && uids[n_uids-1] > max_uid) max_uid = uids[n_uids-1];
        if (state_path[0]) {
            if (!write_imap_state(state_path, uidvalidity, max_uid)) {
                fprintf(stderr, "state write: %s\n", g_err);
                io_close(&c.io);
                return 1;
            }
        }
        printf("%lld\n", max_uid);
        imap_resp_t r;
        imap_cmd(&c, &r, "LOGOUT");
        imap_resp_free(&r);
        io_close(&c.io);
        return 0;
    }
    if (n_uids > max_n) n_uids = max_n;
    for (int i = 0; i < n_uids; i++) {
        long long uid = uids[i];
        imap_resp_t r;
        bool ok = imap_cmd(&c, &r, "UID FETCH %lld (BODY.PEEK[]<0.16384>)",
                           uid);
        if (!ok || r.nlits == 0) {
            printf("__FETCH_ERROR__\t%lld\n", uid);
            fflush(stdout);
            fprintf(stderr, "fetch %lld %s\n", uid, ok ? "" : g_err);
            imap_resp_free(&r);
            imap_resp_t r2;
            imap_cmd(&c, &r2, "LOGOUT");
            imap_resp_free(&r2);
            io_close(&c.io);
            return 1;
        }
        const char *raw = r.literals[0];
        headers_t hs = {0};
        char *head_copy = NULL;
        parse_headers(raw, &hs, &head_copy);
        char *from = decode_words(header_get(&hs, "from"));
        char *subject = decode_words(header_get(&hs, "subject"));
        if (!subject[0]) {
            free(subject);
            subject = xstrdup("(无主题)");
        }
        char *snippet = snippet_of(raw);
        char *b_from = b64_encode((unsigned char *)from, strlen(from));
        char *b_subj = b64_encode((unsigned char *)subject, strlen(subject));
        const char *date = header_get(&hs, "date");
        char *b_date = b64_encode((unsigned char *)date, strlen(date));
        char *b_snip = b64_encode((unsigned char *)snippet, strlen(snippet));
        printf("%lld\t%s\t%s\t%s\t%s\n", uid, b_from, b_subj, b_date, b_snip);
        fflush(stdout);
        free(from); free(subject); free(snippet);
        free(b_from); free(b_subj); free(b_date); free(b_snip);
        headers_free(&hs);
        free(head_copy);
        imap_resp_free(&r);
    }
    free(uids);
    imap_resp_t r;
    imap_cmd(&c, &r, "LOGOUT");
    imap_resp_free(&r);
    io_close(&c.io);
    return 0;
}

/* ---------- crypto + bark-enc (from mail-crypto.c, verified) ---------- */
static void hmac_sha256(const unsigned char *key, size_t klen,
                        const unsigned char *data, size_t dlen,
                        unsigned char out[32]) {
    unsigned char k[64] = {0}, pad[64], inner[32];
    if (klen > 64) mbedtls_sha256(key, klen, k, 0);
    else memcpy(k, key, klen);
    mbedtls_sha256_context ctx;
    for (int i = 0; i < 64; i++) pad[i] = k[i] ^ 0x36;
    mbedtls_sha256_init(&ctx);
    mbedtls_sha256_starts(&ctx, 0);
    mbedtls_sha256_update(&ctx, pad, 64);
    mbedtls_sha256_update(&ctx, data, dlen);
    mbedtls_sha256_finish(&ctx, inner);
    for (int i = 0; i < 64; i++) pad[i] = k[i] ^ 0x5c;
    mbedtls_sha256_starts(&ctx, 0);
    mbedtls_sha256_update(&ctx, pad, 64);
    mbedtls_sha256_update(&ctx, inner, 32);
    mbedtls_sha256_finish(&ctx, out);
    mbedtls_sha256_free(&ctx);
}
static void pbkdf2_sha256(const unsigned char *pass, size_t plen,
                          const unsigned char *salt, size_t slen,
                          int iter, unsigned char *dk, size_t dklen) {
    unsigned char u[32], t[32];
    uint32_t block = 1;
    size_t done = 0;
    while (done < dklen) {
        unsigned char *msg = xmalloc(slen + 4);
        memcpy(msg, salt, slen);
        msg[slen] = block >> 24; msg[slen+1] = block >> 16;
        msg[slen+2] = block >> 8; msg[slen+3] = block;
        hmac_sha256(pass, plen, msg, slen + 4, u);
        free(msg);
        memcpy(t, u, 32);
        for (int i = 1; i < iter; i++) {
            hmac_sha256(pass, plen, u, 32, u);
            for (int j = 0; j < 32; j++) t[j] ^= u[j];
        }
        size_t take = dklen - done < 32 ? dklen - done : 32;
        memcpy(dk + done, t, take);
        done += take;
        block++;
    }
}
static int bark_enc_main(void) {
    const char *key = getenv("BARK_ENC_KEY");
    size_t klen = key ? strlen(key) : 0;
    if (klen != 16 && klen != 24 && klen != 32) {
        fprintf(stderr, "bad key length\n");
        return 2;
    }
    const char *mode_env = getenv("BARK_ENC_MODE");
    char mode[8] = "gcm";
    if (mode_env && mode_env[0]) {
        size_t i;
        for (i = 0; i < sizeof mode - 1 && mode_env[i]; i++)
            mode[i] = tolower((unsigned char)mode_env[i]);
        mode[i] = 0;
        if (mode_env[i]) { fprintf(stderr, "bad mode\n"); return 2; }
    }
    size_t plen;
    unsigned char *plain = read_all_cap(stdin, 1 << 20, &plen);
    if (!plain) {
        fprintf(stderr, "read plaintext failed\n");
        return 1;
    }
    if (plen == 0) {
        fprintf(stderr, "empty plaintext\n");
        return 2;
    }
    static const char iv_chars[] =
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
    unsigned char iv[17] = {0};
    unsigned char *ct = NULL;
    size_t ctlen = 0;
    if (strcmp(mode, "gcm") == 0) {
        unsigned char raw[12];
        if (!rand_bytes(raw, sizeof raw)) return 1;
        for (int i = 0; i < 12; i++) iv[i] = iv_chars[raw[i] % 62];
        ct = xmalloc(plen + 16);
        mbedtls_gcm_context g;
        mbedtls_gcm_init(&g);
        if (mbedtls_gcm_setkey(&g, MBEDTLS_CIPHER_ID_AES,
                               (const unsigned char *)key, klen * 8) != 0)
            return 1;
        if (mbedtls_gcm_crypt_and_tag(&g, MBEDTLS_GCM_ENCRYPT, plen, iv, 12,
                                      NULL, 0, plain, ct, 16, ct + plen) != 0)
            return 1;
        mbedtls_gcm_free(&g);
        ctlen = plen + 16;
    } else if (strcmp(mode, "cbc") == 0 || strcmp(mode, "ecb") == 0) {
        bool cbc = mode[0] == 'c';
        if (cbc) {
            unsigned char raw[16];
            if (!rand_bytes(raw, sizeof raw)) return 1;
            for (int i = 0; i < 16; i++) iv[i] = iv_chars[raw[i] % 62];
        } else {
            strcpy((char *)iv, "-");
        }
        size_t pad = 16 - (plen % 16);
        size_t padded = plen + pad;
        unsigned char *buf = xmalloc(padded);
        memcpy(buf, plain, plen);
        memset(buf + plen, (int)pad, pad);
        ct = xmalloc(padded);
        mbedtls_aes_context aes;
        mbedtls_aes_init(&aes);
        mbedtls_aes_setkey_enc(&aes, (const unsigned char *)key, klen * 8);
        if (cbc) {
            unsigned char iv_copy[16];
            memcpy(iv_copy, iv, 16);
            mbedtls_aes_crypt_cbc(&aes, MBEDTLS_AES_ENCRYPT, padded,
                                  iv_copy, buf, ct);
        } else {
            for (size_t i = 0; i < padded; i += 16)
                mbedtls_aes_crypt_ecb(&aes, MBEDTLS_AES_ENCRYPT, buf + i,
                                      ct + i);
        }
        mbedtls_aes_free(&aes);
        free(buf);
        ctlen = padded;
    } else {
        fprintf(stderr, "bad mode\n");
        return 2;
    }
    char *b64 = b64_encode(ct, ctlen);
    printf("%s\t%s\n", iv, b64);
    return 0;
}
static int crypto_main(int argc, char **argv) {
    if (argc != 3 || (strcmp(argv[0], "enc") != 0 &&
                      strcmp(argv[0], "dec") != 0)) {
        fprintf(stderr,
                "usage: mail-tool crypto enc|dec <in> <out> (pass in GW_CRYPTO_PASS)\n");
        return 2;
    }
    const char *pass = getenv("GW_CRYPTO_PASS");
    if (!pass || !pass[0]) {
        fprintf(stderr, "empty password\n");
        return 2;
    }
    FILE *f = fopen(argv[1], "rb");
    if (!f) {
        fprintf(stderr, "open %s: %s\n", argv[1], strerror(errno));
        return 1;
    }
    size_t rawlen;
    unsigned char *raw = read_all_cap(f, 0, &rawlen);
    fclose(f);
    if (!raw) {
        fprintf(stderr, "read %s failed\n", argv[1]);
        return 1;
    }
    unsigned char *out = NULL;
    size_t outlen = 0;
    if (strcmp(argv[0], "enc") == 0) {
        unsigned char salt[16], nonce[12], key[32];
        if (!rand_bytes(salt, 16) || !rand_bytes(nonce, 12)) return 1;
        pbkdf2_sha256((const unsigned char *)pass, strlen(pass), salt, 16,
                      200000, key, 32);
        outlen = 6 + 16 + 12 + rawlen + 16;
        out = xmalloc(outlen);
        memcpy(out, "GWENC1", 6);
        memcpy(out + 6, salt, 16);
        memcpy(out + 22, nonce, 12);
        mbedtls_gcm_context g;
        mbedtls_gcm_init(&g);
        mbedtls_gcm_setkey(&g, MBEDTLS_CIPHER_ID_AES, key, 256);
        if (mbedtls_gcm_crypt_and_tag(&g, MBEDTLS_GCM_ENCRYPT, rawlen,
                                      nonce, 12, NULL, 0, raw, out + 34,
                                      16, out + 34 + rawlen) != 0)
            return 1;
        mbedtls_gcm_free(&g);
    } else {
        if (rawlen < 6 + 16 + 12 + 16 || memcmp(raw, "GWENC1", 6) != 0) {
            fprintf(stderr, "bad format\n");
            return 3;
        }
        const unsigned char *salt = raw + 6, *nonce = raw + 22,
                            *ct = raw + 34;
        size_t ctlen = rawlen - 34;
        unsigned char key[32];
        pbkdf2_sha256((const unsigned char *)pass, strlen(pass), salt, 16,
                      200000, key, 32);
        outlen = ctlen - 16;
        out = xmalloc(outlen);
        mbedtls_gcm_context g;
        mbedtls_gcm_init(&g);
        mbedtls_gcm_setkey(&g, MBEDTLS_CIPHER_ID_AES, key, 256);
        int r = mbedtls_gcm_auth_decrypt(&g, outlen, nonce, 12, NULL, 0,
                                         ct + outlen, 16, ct, out);
        mbedtls_gcm_free(&g);
        if (r != 0) {
            fprintf(stderr,
                    "decrypt failed: wrong password or corrupted\n");
            return 3;
        }
    }
    char *tmp = xmalloc(strlen(argv[2]) + 5);
    sprintf(tmp, "%s.tmp", argv[2]);
    FILE *o = fopen(tmp, "wb");
    if (!o) {
        fprintf(stderr, "open %s: %s\n", tmp, strerror(errno));
        return 1;
    }
    chmod(tmp, 0600);
    if (outlen && fwrite(out, 1, outlen, o) != outlen) {
        fclose(o);
        return 1;
    }
    if (fclose(o) != 0) return 1;
    if (rename(tmp, argv[2]) != 0) return 1;
    printf("ok\n");
    return 0;
}

int main(int argc, char **argv) {
    /* argv0 compat: invoked as smtp-send / imap-check */
    if (strstr(argv[0], "smtp")) return smtp_main(argc - 1, argv + 1);
    if (strstr(argv[0], "imap")) return imap_main(argc - 1, argv + 1);
    if (argc < 2) {
        fprintf(stderr, "usage: mail-tool <smtp|imap|crypto> [flags]\n");
        return 2;
    }
    if (strcmp(argv[1], "smtp") == 0) return smtp_main(argc - 2, argv + 2);
    if (strcmp(argv[1], "imap") == 0) return imap_main(argc - 2, argv + 2);
    if (strcmp(argv[1], "crypto") == 0) return crypto_main(argc - 2, argv + 2);
    if (strcmp(argv[1], "bark-enc") == 0) return bark_enc_main();
    fprintf(stderr, "usage: mail-tool <smtp|imap|crypto> [flags]\n");
    return 2;
}
