/* sshgw (C candidate): supervisor + ctl helper subcommands.
 *
 * Drop-in replacement for the Go sshgw binary from ctl.sh's point of view:
 *   sshgw                 serve (supervise sibling ./dropbear)
 *   sshgw hashpw          stdin password -> "salthex:sha256hex"
 *   sshgw fingerprint     ensure host key, print SHA256 fingerprint
 *   sshgw keyinfo         stdin authorized_keys -> "fp|comment|type" per line
 *   sshgw checkkey        stdin public key -> normalized single line
 * Data dir: $SSH_GATEWAY_DATA, default /data/adb/ssh_gateway (same as Go).
 * Config files read: port, bind_all, password_enabled (dropbear patch reads
 * password_enabled/password_hash per attempt), authorized_keys (via -D),
 * host_key (OpenSSH PEM, Go format) <-> host_key.db (dropbear format).
 * Both host key files are kept in sync for ed25519 so rollback to the Go
 * binary keeps the same host identity/fingerprint.
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <limits.h>
#include <net/if.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

/* ---------------- SHA-256 (self-contained) ---------------- */
typedef struct { uint32_t h[8]; uint64_t len; unsigned char buf[64]; size_t n; } sha256_ctx;
static const uint32_t K256[64] = {
 0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
 0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
 0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
 0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
 0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
 0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
 0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
 0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2};
#define ROR(x,n) (((x)>>(n))|((x)<<(32-(n))))
static void sha256_block(sha256_ctx *c, const unsigned char *p) {
    uint32_t w[64];
    for (int i = 0; i < 16; i++)
        w[i] = (uint32_t)p[i*4]<<24 | (uint32_t)p[i*4+1]<<16 | (uint32_t)p[i*4+2]<<8 | p[i*4+3];
    for (int i = 16; i < 64; i++) {
        uint32_t s0 = ROR(w[i-15],7)^ROR(w[i-15],18)^(w[i-15]>>3);
        uint32_t s1 = ROR(w[i-2],17)^ROR(w[i-2],19)^(w[i-2]>>10);
        w[i] = w[i-16]+s0+w[i-7]+s1;
    }
    uint32_t a=c->h[0],b=c->h[1],d=c->h[3],e=c->h[4],f=c->h[5],g=c->h[6],h=c->h[7],cc=c->h[2];
    for (int i = 0; i < 64; i++) {
        uint32_t S1 = ROR(e,6)^ROR(e,11)^ROR(e,25);
        uint32_t ch = (e&f)^(~e&g);
        uint32_t t1 = h+S1+ch+K256[i]+w[i];
        uint32_t S0 = ROR(a,2)^ROR(a,13)^ROR(a,22);
        uint32_t mj = (a&b)^(a&cc)^(b&cc);
        uint32_t t2 = S0+mj;
        h=g; g=f; f=e; e=d+t1; d=cc; cc=b; b=a; a=t1+t2;
    }
    c->h[0]+=a;c->h[1]+=b;c->h[2]+=cc;c->h[3]+=d;c->h[4]+=e;c->h[5]+=f;c->h[6]+=g;c->h[7]+=h;
}
static void sha256_init(sha256_ctx *c) {
    memcpy(c->h, (uint32_t[]){0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,
                              0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19}, 32);
    c->len = 0; c->n = 0;
}
static void sha256_update(sha256_ctx *c, const void *data, size_t len) {
    const unsigned char *p = data;
    c->len += len;
    while (len) {
        size_t take = 64 - c->n; if (take > len) take = len;
        memcpy(c->buf + c->n, p, take); c->n += take; p += take; len -= take;
        if (c->n == 64) { sha256_block(c, c->buf); c->n = 0; }
    }
}
static void sha256_final(sha256_ctx *c, unsigned char out[32]) {
    uint64_t bits = c->len * 8;
    unsigned char pad = 0x80;
    sha256_update(c, &pad, 1);
    unsigned char zero = 0;
    while (c->n != 56) sha256_update(c, &zero, 1);
    unsigned char lb[8];
    for (int i = 0; i < 8; i++) lb[i] = bits >> (56 - 8*i);
    /* feed length without counting it: temporarily fix c->len accounting by
       direct block handling */
    memcpy(c->buf + 56, lb, 8);
    sha256_block(c, c->buf);
    for (int i = 0; i < 8; i++) {
        out[i*4] = c->h[i]>>24; out[i*4+1] = c->h[i]>>16;
        out[i*4+2] = c->h[i]>>8; out[i*4+3] = c->h[i];
    }
}
static void sha256(const void *a, size_t alen, const void *b, size_t blen, unsigned char out[32]) {
    sha256_ctx c; sha256_init(&c);
    if (alen) sha256_update(&c, a, alen);
    if (blen) sha256_update(&c, b, blen);
    sha256_final(&c, out);
}

/* ---------------- small utilities ---------------- */
static const char *data_dir(void) {
    const char *v = getenv("SSH_GATEWAY_DATA");
    return (v && *v) ? v : "/data/adb/ssh_gateway";
}
static void join_path(char *dst, size_t cap, const char *dir, const char *name) {
    snprintf(dst, cap, "%s/%s", dir, name);
}
static char *read_file(const char *path, size_t *len_out) {
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    size_t cap = 8192, len = 0;
    char *buf = malloc(cap);
    if (!buf) { fclose(f); return NULL; }
    for (;;) {
        if (len + 4096 + 1 > cap) { cap *= 2; buf = realloc(buf, cap); if (!buf) { fclose(f); return NULL; } }
        size_t r = fread(buf + len, 1, 4096, f);
        len += r;
        if (r < 4096) break;
    }
    fclose(f);
    buf[len] = 0;
    if (len_out) *len_out = len;
    return buf;
}
static int write_file_atomic(const char *path, const void *data, size_t len, mode_t mode) {
    char tmp[PATH_MAX];
    snprintf(tmp, sizeof tmp, "%s.tmp.%ld", path, (long)getpid());
    int fd = open(tmp, O_WRONLY|O_CREAT|O_TRUNC, mode);
    if (fd < 0) return -1;
    const unsigned char *p = data;
    while (len) { ssize_t w = write(fd, p, len); if (w <= 0) { close(fd); unlink(tmp); return -1; } p += w; len -= w; }
    if (fsync(fd) < 0) { /* best effort on some filesystems */ }
    close(fd);
    chmod(tmp, mode);
    if (rename(tmp, path) < 0) { unlink(tmp); return -1; }
    return 0;
}
static char *read_conf(const char *name, const char *def) {
    char path[PATH_MAX]; join_path(path, sizeof path, data_dir(), name);
    char *s = read_file(path, NULL);
    if (!s) return strdup(def);
    /* trim whitespace like Go strings.TrimSpace */
    char *a = s; while (*a && isspace((unsigned char)*a)) a++;
    char *e = a + strlen(a);
    while (e > a && isspace((unsigned char)e[-1])) *--e = 0;
    if (!*a) { free(s); return strdup(def); }
    char *r = strdup(a); free(s); return r;
}
static int random_bytes(unsigned char *buf, size_t len) {
    int fd = open("/dev/urandom", O_RDONLY);
    if (fd < 0) return -1;
    size_t got = 0;
    while (got < len) { ssize_t r = read(fd, buf + got, len - got); if (r <= 0) { close(fd); return -1; } got += r; }
    close(fd);
    return 0;
}
static const char B64[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
static char *b64_encode(const unsigned char *in, size_t len, int pad) {
    char *out = malloc((len + 2) / 3 * 4 + 1);
    size_t o = 0;
    for (size_t i = 0; i < len; i += 3) {
        int rem = len - i; if (rem > 3) rem = 3;
        uint32_t v = in[i] << 16;
        if (rem > 1) v |= in[i+1] << 8;
        if (rem > 2) v |= in[i+2];
        out[o++] = B64[(v >> 18) & 63];
        out[o++] = B64[(v >> 12) & 63];
        if (rem > 1) out[o++] = B64[(v >> 6) & 63]; else if (pad) out[o++] = '=';
        if (rem > 2) out[o++] = B64[v & 63]; else if (pad) out[o++] = '=';
    }
    out[o] = 0;
    return out;
}
static int b64_val(int ch) {
    if (ch >= 'A' && ch <= 'Z') return ch - 'A';
    if (ch >= 'a' && ch <= 'z') return ch - 'a' + 26;
    if (ch >= '0' && ch <= '9') return ch - '0' + 52;
    if (ch == '+') return 62;
    if (ch == '/') return 63;
    return -1;
}
/* strict-ish decode: whitespace already stripped by caller; '=' padding only at end */
static unsigned char *b64_decode(const char *in, size_t *len_out) {
    size_t n = strlen(in);
    if (n == 0 || n % 4 == 1) return NULL;
    unsigned char *out = malloc(n * 3 / 4 + 3);
    size_t o = 0; uint32_t acc = 0; int nbits = 0;
    for (size_t i = 0; i < n; i++) {
        if (in[i] == '=') {
            /* remaining must all be '=' and at most 2 */
            if (n - i > 2) { free(out); return NULL; }
            for (size_t j = i; j < n; j++) if (in[j] != '=') { free(out); return NULL; }
            break;
        }
        int v = b64_val((unsigned char)in[i]);
        if (v < 0) { free(out); return NULL; }
        acc = (acc << 6) | v; nbits += 6;
        if (nbits >= 8) { nbits -= 8; out[o++] = (acc >> nbits) & 0xff; }
    }
    if (o == 0) { free(out); return NULL; }
    *len_out = o;
    return out;
}
static void hex_encode(const unsigned char *in, size_t len, char *out) {
    static const char *H = "0123456789abcdef";
    for (size_t i = 0; i < len; i++) { out[i*2] = H[in[i]>>4]; out[i*2+1] = H[in[i]&15]; }
    out[len*2] = 0;
}
static char *read_stdin_all(size_t *len_out) {
    size_t cap = 8192, len = 0;
    char *buf = malloc(cap);
    for (;;) {
        if (len + 4096 + 1 > cap) { cap *= 2; buf = realloc(buf, cap); }
        ssize_t r = read(0, buf + len, 4096);
        if (r < 0) { if (errno == EINTR) continue; break; }
        if (r == 0) break;
        len += r;
    }
    buf[len] = 0;
    if (len_out) *len_out = len;
    return buf;
}

/* ---------------- SSH wire helpers ---------------- */
typedef struct { const unsigned char *p; size_t len, pos; } reader;
static int rd_u32(reader *r, uint32_t *v) {
    if (r->len - r->pos < 4) return -1;
    *v = (uint32_t)r->p[r->pos]<<24 | (uint32_t)r->p[r->pos+1]<<16 |
         (uint32_t)r->p[r->pos+2]<<8 | r->p[r->pos+3];
    r->pos += 4; return 0;
}
static int rd_str(reader *r, const unsigned char **s, uint32_t *n) {
    if (rd_u32(r, n) < 0) return -1;
    if (r->len - r->pos < *n) return -1;
    *s = r->p + r->pos; r->pos += *n; return 0;
}
static int rd_str_eq(reader *r, const char *expect) {
    const unsigned char *s; uint32_t n;
    if (rd_str(r, &s, &n) < 0) return -1;
    return (n == strlen(expect) && memcmp(s, expect, n) == 0) ? 0 : -1;
}

/* Validate a public-key blob for the given type; exact consumption required. */
static int validate_pubkey_blob(const char *type, const unsigned char *blob, size_t len) {
    reader r = { blob, len, 0 };
    const unsigned char *s; uint32_t n;
    if (rd_str_eq(&r, type) < 0) return -1;
    if (!strcmp(type, "ssh-ed25519")) {
        if (rd_str(&r, &s, &n) < 0 || n != 32) return -1;
    } else if (!strcmp(type, "sk-ssh-ed25519@openssh.com")) {
        if (rd_str(&r, &s, &n) < 0 || n != 32) return -1;
        if (rd_str(&r, &s, &n) < 0) return -1; /* application */
    } else if (!strcmp(type, "ssh-rsa")) {
        if (rd_str(&r, &s, &n) < 0 || n == 0 || n > 16) return -1;      /* e */
        if (rd_str(&r, &s, &n) < 0 || n < 64 || n > 1024) return -1;    /* n */
    } else if (!strcmp(type, "ssh-dss")) {
        for (int i = 0; i < 4; i++)
            if (rd_str(&r, &s, &n) < 0 || n == 0 || n > 512) return -1;
    } else if (!strncmp(type, "ecdsa-sha2-", 11) || !strcmp(type, "sk-ecdsa-sha2-nistp256@openssh.com")) {
        const char *curve = !strcmp(type, "ecdsa-sha2-nistp256") || strstr(type, "nistp256") ? "nistp256" :
                            !strcmp(type, "ecdsa-sha2-nistp384") ? "nistp384" : "nistp521";
        size_t pointlen = !strcmp(curve, "nistp256") ? 65 : !strcmp(curve, "nistp384") ? 97 : 133;
        if (rd_str_eq(&r, curve) < 0) return -1;
        if (rd_str(&r, &s, &n) < 0 || n != pointlen || s[0] != 4) return -1;
        if (strstr(type, "sk-") == type && rd_str(&r, &s, &n) < 0) return -1;
    } else return -1;
    return r.pos == r.len ? 0 : -1;
}

static const char *KEY_TYPES[] = {
    "ssh-ed25519", "ssh-rsa", "ssh-dss",
    "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521",
    "sk-ssh-ed25519@openssh.com", "sk-ecdsa-sha2-nistp256@openssh.com", NULL
};
static int is_key_type(const char *s) {
    for (int i = 0; KEY_TYPES[i]; i++) if (!strcmp(s, KEY_TYPES[i])) return 1;
    return 0;
}

/* Normalize a pasted public key like the Go version: strip BOM/zero-width/
 * NBSP/ideographic space/backticks, find the type token, re-join a blob that
 * was line-wrapped, or guess the type for a bare blob.
 * On success returns malloc'd "type blob[ comment]" and sets fp/comment/type
 * outputs (comment/type malloc'd, may be ""). */
static char *normalize_key(const char *input, char **fp_out, char **comment_out, char **type_out) {
    /* UTF-8 sequences to drop/replace with space */
    static const char *drop[] = {"\xef\xbb\xbf", "\xe2\x80\x8b", "\xe2\x80\x8c",
                                 "\xe2\x80\x8d", "\xef\xb8\x8f", NULL};
    size_t cap = strlen(input) + 1;
    char *clean = malloc(cap), *w = clean;
    for (const char *p = input; *p; ) {
        int matched = 0;
        for (int i = 0; drop[i]; i++) {
            size_t l = strlen(drop[i]);
            if (!strncmp(p, drop[i], l)) { p += l; matched = 1; break; }
        }
        if (matched) continue;
        if (!strncmp(p, "\xc2\xa0", 2) || !strncmp(p, "\xe3\x80\x80", 3)) {
            *w++ = ' '; p += (*p == '\xc2' ? 2 : 3); continue;
        }
        if (*p == '`') { *w++ = ' '; p++; continue; }
        *w++ = *p++;
    }
    *w = 0;
    /* split fields */
    int maxf = 64, nf = 0;
    char **fields = malloc(maxf * sizeof(char*));
    char *save = NULL;
    for (char *tok = strtok_r(clean, " \t\r\n\v\f", &save); tok;
         tok = strtok_r(NULL, " \t\r\n\v\f", &save)) {
        if (nf == maxf) { maxf *= 2; fields = realloc(fields, maxf * sizeof(char*)); }
        fields[nf++] = tok;
    }
    char *result = NULL;
    int ti = -1;
    for (int i = 0; i < nf; i++) if (is_key_type(fields[i])) { ti = i; break; }
    if (ti < 0) {
        if (nf == 0) goto out;
        /* bare blob: join all fields, try common types */
        size_t bl = 0; for (int i = 0; i < nf; i++) bl += strlen(fields[i]);
        char *blob = malloc(bl + 1); blob[0] = 0;
        for (int i = 0; i < nf; i++) strcat(blob, fields[i]);
        size_t dlen; unsigned char *dec = b64_decode(blob, &dlen);
        if (dec) {
            static const char *try_types[] = {"ssh-ed25519","ssh-rsa","ecdsa-sha2-nistp256",
                                              "ecdsa-sha2-nistp384","ecdsa-sha2-nistp521",NULL};
            for (int i = 0; try_types[i] && !result; i++) {
                if (validate_pubkey_blob(try_types[i], dec, dlen) == 0) {
                    result = malloc(strlen(try_types[i]) + bl + 2);
                    sprintf(result, "%s %s", try_types[i], blob);
                    if (type_out) *type_out = strdup(try_types[i]);
                    if (comment_out) *comment_out = strdup("");
                    if (fp_out) {
                        unsigned char digest[32]; sha256(dec, dlen, NULL, 0, digest);
                        char *e = b64_encode(digest, 32, 0);
                        *fp_out = malloc(strlen(e) + 8); sprintf(*fp_out, "SHA256:%s", e); free(e);
                    }
                }
            }
            free(dec);
        }
        free(blob);
        goto out;
    }
    {
        const char *type = fields[ti];
        int rest = nf - ti - 1;
        for (int take = 1; take <= rest && !result; take++) {
            size_t bl = 0;
            for (int i = 0; i < take; i++) bl += strlen(fields[ti+1+i]);
            char *blob = malloc(bl + 1); blob[0] = 0;
            for (int i = 0; i < take; i++) strcat(blob, fields[ti+1+i]);
            size_t dlen; unsigned char *dec = b64_decode(blob, &dlen);
            if (dec && validate_pubkey_blob(type, dec, dlen) == 0) {
                /* comment = remaining fields joined with single spaces */
                size_t cl = 0;
                for (int i = ti+1+take; i < nf; i++) cl += strlen(fields[i]) + 1;
                char *comment = malloc(cl + 1); comment[0] = 0;
                for (int i = ti+1+take; i < nf; i++) {
                    if (comment[0]) strcat(comment, " ");
                    strcat(comment, fields[i]);
                }
                result = malloc(strlen(type) + bl + cl + 3);
                sprintf(result, "%s %s%s%s", type, blob, comment[0] ? " " : "", comment);
                if (type_out) *type_out = strdup(type);
                if (comment_out) *comment_out = comment; else free(comment);
                if (fp_out) {
                    unsigned char digest[32]; sha256(dec, dlen, NULL, 0, digest);
                    char *e = b64_encode(digest, 32, 0);
                    *fp_out = malloc(strlen(e) + 8); sprintf(*fp_out, "SHA256:%s", e); free(e);
                }
            }
            free(dec); free(blob);
        }
    }
out:
    free(fields); free(clean);
    return result;
}

/* ---------------- host key handling (ed25519) ---------------- */
/* Parse unencrypted OpenSSH PEM private key; extract seed+pub (64 bytes). */
static int parse_openssh_ed25519(const char *pem, unsigned char seed_pub[64], unsigned char pub[32]) {
    const char *begin = strstr(pem, "-----BEGIN OPENSSH PRIVATE KEY-----");
    const char *end = strstr(pem, "-----END OPENSSH PRIVATE KEY-----");
    if (!begin || !end || end < begin) return -1;
    begin += strlen("-----BEGIN OPENSSH PRIVATE KEY-----");
    size_t cap = end - begin + 1;
    char *b64 = malloc(cap); size_t o = 0;
    for (const char *p = begin; p < end; p++)
        if (!isspace((unsigned char)*p)) b64[o++] = *p;
    b64[o] = 0;
    size_t len; unsigned char *der = b64_decode(b64, &len);
    free(b64);
    if (!der) return -1;
    int rc = -1;
    reader r = { der, len, 0 };
    const unsigned char *s; uint32_t n, v;
    static const char magic[] = "openssh-key-v1";
    if (len < sizeof magic || memcmp(der, magic, sizeof magic) != 0) goto out;
    r.pos = sizeof magic; /* includes NUL */
    if (rd_str_eq(&r, "none") < 0) goto out;       /* cipher */
    if (rd_str_eq(&r, "none") < 0) goto out;       /* kdf */
    if (rd_str(&r, &s, &n) < 0) goto out;          /* kdfoptions */
    if (rd_u32(&r, &v) < 0 || v != 1) goto out;    /* nkeys */
    if (rd_str(&r, &s, &n) < 0) goto out;          /* public blob */
    if (validate_pubkey_blob("ssh-ed25519", s, n) < 0) goto out;
    memcpy(pub, s + 4 + 11 + 4, 32);
    if (rd_str(&r, &s, &n) < 0) goto out;          /* private section */
    {
        reader pr = { s, n, 0 };
        uint32_t c1, c2;
        if (rd_u32(&pr, &c1) < 0 || rd_u32(&pr, &c2) < 0 || c1 != c2) goto out;
        if (rd_str_eq(&pr, "ssh-ed25519") < 0) goto out;
        const unsigned char *ps; uint32_t pn;
        if (rd_str(&pr, &ps, &pn) < 0 || pn != 32 || memcmp(ps, pub, 32)) goto out;
        if (rd_str(&pr, &ps, &pn) < 0 || pn != 64) goto out;
        memcpy(seed_pub, ps, 64);
        if (memcmp(seed_pub + 32, pub, 32)) goto out;
    }
    rc = 0;
out:
    memset(der, 0, len); free(der);
    return rc;
}
/* Build OpenSSH PEM from seed+pub. */
static char *build_openssh_ed25519(const unsigned char seed_pub[64]) {
    /* private section */
    unsigned char priv[512]; size_t po = 0;
    #define PUT32(buf, off, v) do { uint32_t _v=(v); (buf)[(off)++]=_v>>24; (buf)[(off)++]=_v>>16; (buf)[(off)++]=_v>>8; (buf)[(off)++]=_v; } while(0)
    #define PUTSTR(buf, off, data, n) do { PUT32(buf, off, n); memcpy((buf)+(off), (data), (n)); (off)+=(n); } while(0)
    unsigned char check[4]; random_bytes(check, 4);
    uint32_t cv = (uint32_t)check[0]<<24|check[1]<<16|check[2]<<8|check[3];
    PUT32(priv, po, cv); PUT32(priv, po, cv);
    PUTSTR(priv, po, "ssh-ed25519", 11);
    PUTSTR(priv, po, seed_pub + 32, 32);
    PUTSTR(priv, po, seed_pub, 64);
    PUTSTR(priv, po, "", 0);
    int pad = 1;
    while (po % 8) priv[po++] = pad++;
    unsigned char der[1024]; size_t o = 0;
    memcpy(der, "openssh-key-v1", 15); o = 15;
    PUTSTR(der, o, "none", 4);
    PUTSTR(der, o, "none", 4);
    PUTSTR(der, o, "", 0);
    PUT32(der, o, 1);
    /* public blob as a string */
    unsigned char pubblob[64]; size_t pbo = 0;
    PUTSTR(pubblob, pbo, "ssh-ed25519", 11);
    PUTSTR(pubblob, pbo, seed_pub + 32, 32);
    PUTSTR(der, o, pubblob, pbo);
    PUTSTR(der, o, priv, po);
    char *e = b64_encode(der, o, 1);
    size_t cap = strlen(e) + strlen(e)/70 + 128;
    char *pem = malloc(cap); size_t w = 0;
    w += sprintf(pem + w, "-----BEGIN OPENSSH PRIVATE KEY-----\n");
    for (size_t i = 0, elen = strlen(e); i < elen; i += 70) {
        int chunk = elen - i; if (chunk > 70) chunk = 70;
        memcpy(pem + w, e + i, chunk); w += chunk; pem[w++] = '\n';
    }
    w += sprintf(pem + w, "-----END OPENSSH PRIVATE KEY-----\n");
    free(e);
    memset(priv, 0, sizeof priv); memset(der, 0, sizeof der);
    return pem;
    #undef PUT32
    #undef PUTSTR
}
/* dropbear ed25519 host key file: string type, string seed||pub */
static int parse_dropbear_ed25519(const unsigned char *data, size_t len,
                                  unsigned char seed_pub[64], unsigned char pub[32]) {
    reader r = { data, len, 0 };
    const unsigned char *s; uint32_t n;
    if (rd_str_eq(&r, "ssh-ed25519") < 0) return -1;
    if (rd_str(&r, &s, &n) < 0 || n != 64) return -1;
    memcpy(seed_pub, s, 64);
    memcpy(pub, s + 32, 32);
    return 0;
}
static void sibling_path(char *dst, size_t cap, const char *name) {
    ssize_t n = readlink("/proc/self/exe", dst, cap - 1);
    if (n > 0) {
        dst[n] = 0;
        char *slash = strrchr(dst, '/');
        if (slash) { snprintf(slash + 1, cap - (slash + 1 - dst), "%s", name); return; }
    }
    snprintf(dst, cap, "./%s", name);
}
/* Ensure host_key (OpenSSH) and host_key.db (dropbear) exist and agree.
 * Returns 0 and fills pub[32] on success. */
static int ensure_host_keys(unsigned char pub[32]) {
    char hk[PATH_MAX], hkdb[PATH_MAX];
    join_path(hk, sizeof hk, data_dir(), "host_key");
    join_path(hkdb, sizeof hkdb, data_dir(), "host_key.db");
    unsigned char seed_pub[64], p1[32], p2[32];
    int have_ossh = 0, have_db = 0;
    char *pem = read_file(hk, NULL);
    if (pem) { have_ossh = parse_openssh_ed25519(pem, seed_pub, p1) == 0; free(pem); }
    size_t dblen; char *db = read_file(hkdb, &dblen);
    unsigned char seed_pub_db[64];
    if (db) { have_db = parse_dropbear_ed25519((unsigned char*)db, dblen, seed_pub_db, p2) == 0; free(db); }
    if (!have_ossh && access(hk, F_OK) == 0)
        return -1; /* existing host_key unparseable/non-ed25519: never
                      silently switch identity to host_key.db */
    if (have_ossh && have_db && memcmp(p1, p2, 32) != 0) {
        /* OpenSSH file wins (Go/ctl fingerprint history); rewrite .db */
        have_db = 0;
    }
    if (!have_ossh && !have_db) {
        if (access(hk, F_OK) == 0 || access(hkdb, F_OK) == 0)
            return -1; /* existing but unparseable/non-ed25519: don't clobber */
        /* generate via sibling dropbearkey */
        char keygen[PATH_MAX]; sibling_path(keygen, sizeof keygen, "dropbearkey");
        char tmpdb[PATH_MAX]; snprintf(tmpdb, sizeof tmpdb, "%s.tmp.%ld", hkdb, (long)getpid());
        pid_t pid = fork();
        if (pid == 0) {
            int devnull = open("/dev/null", O_WRONLY);
            if (devnull >= 0) { dup2(devnull, 1); dup2(devnull, 2); }
            execl(keygen, "dropbearkey", "-t", "ed25519", "-f", tmpdb, (char*)NULL);
            _exit(127);
        }
        int status = 0; waitpid(pid, &status, 0);
        if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) { unlink(tmpdb); return -1; }
        { char tmppub[PATH_MAX]; snprintf(tmppub, sizeof tmppub, "%s.pub", tmpdb); unlink(tmppub); }
        chmod(tmpdb, 0600);
        if (rename(tmpdb, hkdb) < 0) { unlink(tmpdb); return -1; }
        db = read_file(hkdb, &dblen);
        if (!db || parse_dropbear_ed25519((unsigned char*)db, dblen, seed_pub_db, p2) < 0) { free(db); return -1; }
        free(db);
        have_db = 1;
    }
    if (have_ossh && !have_db) {
        unsigned char buf[4 + 11 + 4 + 64]; size_t o = 0;
        #define P32(v) do { uint32_t _v=(v); buf[o++]=_v>>24; buf[o++]=_v>>16; buf[o++]=_v>>8; buf[o++]=_v; } while(0)
        P32(11); memcpy(buf + o, "ssh-ed25519", 11); o += 11;
        P32(64); memcpy(buf + o, seed_pub, 64); o += 64;
        #undef P32
        if (write_file_atomic(hkdb, buf, o, 0600) < 0) return -1;
        memcpy(pub, p1, 32);
        memset(seed_pub, 0, 64);
        return 0;
    }
    if (have_db && !have_ossh) {
        if (access(hk, F_OK) != 0) {
            char *newpem = build_openssh_ed25519(seed_pub_db);
            int rc = write_file_atomic(hk, newpem, strlen(newpem), 0600);
            memset(newpem, 0, strlen(newpem)); free(newpem);
            if (rc < 0) return -1;
        }
        memcpy(pub, p2, 32);
        memset(seed_pub_db, 0, 64);
        return 0;
    }
    memcpy(pub, p1, 32);
    return 0;
}
static char *host_fingerprint(void) {
    unsigned char pub[32];
    if (ensure_host_keys(pub) < 0) return NULL;
    unsigned char blob[4 + 11 + 4 + 32]; size_t o = 0;
    #define P32(v) do { uint32_t _v=(v); blob[o++]=_v>>24; blob[o++]=_v>>16; blob[o++]=_v>>8; blob[o++]=_v; } while(0)
    P32(11); memcpy(blob + o, "ssh-ed25519", 11); o += 11;
    P32(32); memcpy(blob + o, pub, 32); o += 32;
    #undef P32
    unsigned char digest[32]; sha256(blob, o, NULL, 0, digest);
    char *e = b64_encode(digest, 32, 0);
    char *fp = malloc(strlen(e) + 8);
    sprintf(fp, "SHA256:%s", e); free(e);
    return fp;
}

/* ---------------- helper subcommands ---------------- */
static int cmd_hashpw(void) {
    size_t len; char *pw = read_stdin_all(&len);
    while (len && (pw[len-1] == '\r' || pw[len-1] == '\n')) pw[--len] = 0;
    unsigned char salt[16];
    if (random_bytes(salt, 16) < 0) return 1;
    unsigned char digest[32];
    sha256(salt, 16, pw, len, digest);
    char salt_hex[33], hash_hex[65];
    hex_encode(salt, 16, salt_hex);
    hex_encode(digest, 32, hash_hex);
    printf("%s:%s\n", salt_hex, hash_hex);
    memset(pw, 0, len); free(pw);
    return 0;
}
static int cmd_fingerprint(void) {
    mkdir(data_dir(), 0700);
    char *fp = host_fingerprint();
    if (!fp) { printf("error=host key unavailable\n"); return 1; }
    printf("%s\n", fp);
    free(fp);
    return 0;
}
static int cmd_keyinfo(void) {
    size_t len; char *in = read_stdin_all(&len);
    char *save = NULL;
    for (char *line = strtok_r(in, "\n", &save); line; line = strtok_r(NULL, "\n", &save)) {
        char *fp = NULL, *comment = NULL, *type = NULL;
        char *norm = normalize_key(line, &fp, &comment, &type);
        if (norm) printf("%s|%s|%s\n", fp, comment, type);
        free(norm); free(fp); free(comment); free(type);
    }
    free(in);
    return 0;
}
static int cmd_checkkey(void) {
    size_t len; char *in = read_stdin_all(&len);
    char *norm = normalize_key(in, NULL, NULL, NULL);
    free(in);
    if (!norm) { printf("ok=0\n"); return 1; }
    printf("%s\n", norm);
    free(norm);
    return 0;
}

/* ---------------- supervisor ---------------- */
static volatile sig_atomic_t stop_requested = 0;
static void on_signal(int sig) { (void)sig; stop_requested = 1; }

static void log_line(const char *fmt, ...) {
    char ts[32];
    time_t now = time(NULL);
    struct tm tmv; localtime_r(&now, &tmv);
    strftime(ts, sizeof ts, "%Y/%m/%d %H:%M:%S", &tmv);
    fprintf(stdout, "%s ", ts);
    va_list ap; va_start(ap, fmt);
    vfprintf(stdout, fmt, ap);
    va_end(ap);
    fputc('\n', stdout);
    fflush(stdout);
}
static int count_keys(void) {
    char path[PATH_MAX]; join_path(path, sizeof path, data_dir(), "authorized_keys");
    char *s = read_file(path, NULL);
    if (!s) return 0;
    int n = 0, line_has = 0;
    for (char *p = s; *p; p++) {
        if (*p == '\n') { if (line_has) n++; line_has = 0; }
        else if (!isspace((unsigned char)*p)) line_has = 1;
    }
    if (line_has) n++;
    free(s);
    return n;
}
/* Desired listen set signature: "port|bind_all|addr,addr..." */
static void desired_signature(char *sig, size_t cap, int *port_out) {
    char *port_s = read_conf("port", "2222");
    char *bind_all = read_conf("bind_all", "0");
    int port = 0, port_ok = port_s[0] != 0;
    for (const char *p = port_s; *p; p++) {
        if (!isdigit((unsigned char)*p)) { port_ok = 0; break; }
        port = port * 10 + (*p - '0');
        if (port > 65535) { port_ok = 0; break; }
    }
    if (!port_ok || port < 1024 || port > 65535) port = 2222;
    *port_out = port;
    if (!strcmp(bind_all, "1")) {
        snprintf(sig, cap, "%d|all|0.0.0.0", port);
    } else {
        /* 127.0.0.1 + tailnet 100.64.0.0/10, sorted for stable compare */
        char addrs[16][INET_ADDRSTRLEN]; int na = 0;
        strcpy(addrs[na++], "127.0.0.1");
        struct ifaddrs *ifa = NULL;
        if (getifaddrs(&ifa) == 0) {
            for (struct ifaddrs *p = ifa; p; p = p->ifa_next) {
                if (!p->ifa_addr || p->ifa_addr->sa_family != AF_INET) continue;
                struct sockaddr_in *sin = (struct sockaddr_in*)p->ifa_addr;
                unsigned char *b = (unsigned char*)&sin->sin_addr.s_addr;
                if (b[0] == 100 && b[1] >= 64 && b[1] <= 127 && na < 16) {
                    char tmp[INET_ADDRSTRLEN];
                    inet_ntop(AF_INET, &sin->sin_addr, tmp, sizeof tmp);
                    int dup = 0;
                    for (int i = 0; i < na; i++) if (!strcmp(addrs[i], tmp)) dup = 1;
                    if (!dup) strcpy(addrs[na++], tmp);
                }
            }
            freeifaddrs(ifa);
        }
        for (int i = 0; i < na; i++)
            for (int j = i + 1; j < na; j++)
                if (strcmp(addrs[i], addrs[j]) > 0) {
                    char t[INET_ADDRSTRLEN]; strcpy(t, addrs[i]); strcpy(addrs[i], addrs[j]); strcpy(addrs[j], t);
                }
        int o = snprintf(sig, cap, "%d|tailnet|", port);
        for (int i = 0; i < na && o < (int)cap - 20; i++)
            o += snprintf(sig + o, cap - o, "%s%s", i ? "," : "", addrs[i]);
    }
    free(port_s); free(bind_all);
}

static pid_t child_pid = -1;

/* KSU freezer guard: processes started from the panel inherit the KSU app
 * cgroup and get frozen when it goes to background, which looks like an
 * SSH disconnect while the panel still shows green. ctl.sh migrates the
 * supervisor, but dropbear may fork before that happens, so migrate
 * ourselves, the dropbear listener and its session descendants to the
 * root cgroup, and re-check periodically. Best effort: on a plain Linux
 * host /sys/fs/cgroup/cgroup.procs may not be writable, then this is a
 * no-op. */
static int pid_in_root_cgroup(pid_t pid) {
    char path[64], buf[256];
    snprintf(path, sizeof path, "/proc/%ld/cgroup", (long)pid);
    FILE *f = fopen(path, "r");
    if (!f) return 1; /* gone: nothing to do */
    int root = 1;
    while (fgets(buf, sizeof buf, f)) {
        char *p = strstr(buf, "::");
        if (p) { p += 2; root = (p[0] == '/' && (p[1] == '\n' || p[1] == 0)); break; }
    }
    fclose(f);
    return root;
}
static void migrate_pid_root_cgroup(pid_t pid) {
    if (pid <= 0 || pid_in_root_cgroup(pid)) return;
    FILE *f = fopen("/sys/fs/cgroup/cgroup.procs", "w");
    if (!f) return;
    fprintf(f, "%ld\n", (long)pid);
    fclose(f);
}
/* Collect descendant pids of root via /proc ppid links. Returns count. */
static int collect_descendants(pid_t root, pid_t *out, int cap) {
    /* two passes over a small pid/ppid table */
    static pid_t pids[4096], ppids[4096];
    int n = 0;
    DIR *d = opendir("/proc");
    if (!d) return 0;
    struct dirent *de;
    while ((de = readdir(d)) != NULL && n < 4096) {
        if (!isdigit((unsigned char)de->d_name[0])) continue;
        char path[320];
        snprintf(path, sizeof path, "/proc/%s/stat", de->d_name);
        FILE *f = fopen(path, "r");
        if (!f) continue;
        char buf[1024];
        size_t r = fread(buf, 1, sizeof buf - 1, f);
        fclose(f);
        if (!r) continue;
        buf[r] = 0;
        char *rp = strrchr(buf, ')');
        if (!rp) continue;
        long ppid = 0;
        if (sscanf(rp + 2, "%*c %ld", &ppid) != 1) continue;
        pids[n] = atoi(de->d_name);
        ppids[n] = (pid_t)ppid;
        n++;
    }
    closedir(d);
    int count = 0;
    /* BFS from root */
    pid_t queue[512]; int qh = 0, qt = 0;
    queue[qt++] = root;
    while (qh < qt && count < cap) {
        pid_t cur = queue[qh++];
        for (int i = 0; i < n; i++) {
            if (ppids[i] == cur && pids[i] != root) {
                out[count++] = pids[i];
                if (qt < 512) queue[qt++] = pids[i];
                if (count >= cap) break;
            }
        }
    }
    return count;
}
static void migrate_child_tree(void) {
    migrate_pid_root_cgroup(getpid());
    if (child_pid <= 0) return;
    migrate_pid_root_cgroup(child_pid);
    pid_t desc[256];
    int nd = collect_descendants(child_pid, desc, 256);
    for (int i = 0; i < nd; i++) migrate_pid_root_cgroup(desc[i]);
}

/* Dropbear log pipes: keep every generation's read end open so session
 * children of a previous listener (which survive a listen-address
 * restart, like the Go version) keep logging instead of writing to a
 * closed pipe. Entries are dropped on EOF. */
#define MAX_LOG_FDS 16
static struct { int fd; char partial[4096]; size_t len; } log_fds[MAX_LOG_FDS];
static void log_fd_add(int fd) {
    for (int i = 0; i < MAX_LOG_FDS; i++)
        if (log_fds[i].fd == 0) { log_fds[i].fd = fd; log_fds[i].len = 0; return; }
    close(log_fds[0].fd);
    memmove(&log_fds[0], &log_fds[1], sizeof log_fds[0] * (MAX_LOG_FDS - 1));
    log_fds[MAX_LOG_FDS - 1].fd = fd;
    log_fds[MAX_LOG_FDS - 1].len = 0;
}

static int start_dropbear(const char *sig, int port) {
    char dropbear[PATH_MAX], sftp_path[PATH_MAX], hkdb[PATH_MAX], pidfile[PATH_MAX];
    sibling_path(dropbear, sizeof dropbear, "dropbear");
    sibling_path(sftp_path, sizeof sftp_path, "sftp-server");
    join_path(hkdb, sizeof hkdb, data_dir(), "host_key.db");
    char logsdir[PATH_MAX]; join_path(logsdir, sizeof logsdir, data_dir(), "logs");
    mkdir(logsdir, 0700);
    join_path(pidfile, sizeof pidfile, logsdir, "dropbear.pid");
    /* parse addrs from signature */
    const char *addrs_part = strrchr(sig, '|');
    addrs_part = addrs_part ? addrs_part + 1 : "127.0.0.1";
    char addrs_copy[512]; snprintf(addrs_copy, sizeof addrs_copy, "%s", addrs_part);
    char *argv[40]; int ai = 0;
    char portargs[16][64]; int nport = 0;
    argv[ai++] = dropbear;
    argv[ai++] = "-F";            /* foreground; built without syslog/motd,
                                     so logs go to stderr and no motd shown */
    argv[ai++] = "-T"; argv[ai++] = "6";   /* max auth tries, same as Go */
    argv[ai++] = "-k";            /* no remote forwarding (Go rejects it) */
    static char data_copy[PATH_MAX];
    snprintf(data_copy, sizeof data_copy, "%s", data_dir());
    argv[ai++] = "-D"; argv[ai++] = data_copy;
    argv[ai++] = "-r"; argv[ai++] = hkdb;
    argv[ai++] = "-P"; argv[ai++] = pidfile;
    char *save = NULL;
    for (char *a = strtok_r(addrs_copy, ",", &save); a && nport < 16;
         a = strtok_r(NULL, ",", &save)) {
        snprintf(portargs[nport], 64, "%s:%d", a, port);
        argv[ai++] = "-p"; argv[ai++] = portargs[nport++];
        log_line("listen %s:%d", a, port);
    }
    argv[ai] = NULL;
    int pipefd[2];
    if (pipe(pipefd) < 0) return -1;
    pid_t pid = fork();
    if (pid == 0) {
        setsid();
        dup2(pipefd[1], 2);
        close(pipefd[0]); close(pipefd[1]);
        setenv("SSH_GATEWAY_DATA", data_copy, 1);
        setenv("SSHGW_SFTP_PATH", sftp_path, 1);
        execv(dropbear, argv);
        fprintf(stderr, "exec dropbear failed: %s\n", strerror(errno));
        _exit(127);
    }
    close(pipefd[1]);
    if (pid < 0) { close(pipefd[0]); return -1; }
    child_pid = pid;
    int flags = fcntl(pipefd[0], F_GETFL);
    fcntl(pipefd[0], F_SETFL, flags | O_NONBLOCK);
    log_fd_add(pipefd[0]);
    migrate_child_tree();
    return 0;
}
/* kill_sessions=1 on final supervisor stop (Go version kills every
 * connection on stop); 0 on listen-address restart, where existing
 * sessions survive like the Go version's unlisten. Session children
 * setsid() themselves, so killing the listener alone never ends them:
 * collect descendants before killing the listener. */
static void stop_dropbear(int kill_sessions) {
    if (child_pid > 0) {
        pid_t desc[256];
        int nd = kill_sessions ? collect_descendants(child_pid, desc, 256) : 0;
        kill(child_pid, SIGTERM);
        for (int i = 0; i < nd; i++) kill(desc[i], SIGTERM);
        for (int i = 0; i < 30; i++) {
            int status;
            pid_t r = waitpid(child_pid, &status, WNOHANG);
            if (r == child_pid) { child_pid = -1; break; }
            usleep(100 * 1000);
        }
        if (child_pid > 0) {
            kill(child_pid, SIGKILL);
            waitpid(child_pid, NULL, 0);
            child_pid = -1;
        }
        for (int i = 0; i < nd; i++)
            if (kill(desc[i], 0) == 0) kill(desc[i], SIGKILL);
        char pidfile[PATH_MAX], logsdir[PATH_MAX];
        join_path(logsdir, sizeof logsdir, data_dir(), "logs");
        join_path(pidfile, sizeof pidfile, logsdir, "dropbear.pid");
        unlink(pidfile);
    }
}
/* Forward one dropbear log line with Go-style timestamp; synthesize the
 * "login root"/"auth fail" lines ctl.sh parses for panel stats. */
static void forward_log_line(char *line) {
    while (*line && (line[strlen(line)-1] == '\n' || line[strlen(line)-1] == '\r'))
        line[strlen(line)-1] = 0;
    if (!*line) return;
    log_line("%s", line);
    const char *from = strstr(line, " from ");
    /* Synthesize the Go-style lines ctl.sh parses. Do not synthesize for
     * "Bad password attempt"/"nonexistent user": ctl already matches
     * those native lines, a second line would double-count failures. */
    if (strstr(line, "Pubkey auth succeeded") && from) {
        const char *key = strstr(line, " key ");
        if (key && key < from) {
            char fp[128];
            size_t fl = (size_t)(from - (key + 5));
            if (fl >= sizeof fp) fl = sizeof fp - 1;
            memcpy(fp, key + 5, fl); fp[fl] = 0;
            log_line("auth ok pubkey %s from %s", fp, from + 6);
        } else log_line("auth ok pubkey from %s", from + 6);
        log_line("login root from %s", from + 6);
    } else if (strstr(line, "Keyboard-interactive auth succeeded") && from) {
        log_line("auth ok keyboard from %s", from + 6);
        log_line("login root from %s", from + 6);
    } else if (strstr(line, "Password auth succeeded") && from) {
        log_line("auth ok password from %s", from + 6);
        log_line("login root from %s", from + 6);
    } else if (strstr(line, "Pubkey auth bad signature") && from) {
        log_line("auth fail pubkey from %s", from + 6);
    }
}
static void drain_child_log(void) {
    for (int k = 0; k < MAX_LOG_FDS; k++) {
        int fd = log_fds[k].fd;
        if (fd <= 0) continue;
        char buf[4096];
        for (;;) {
            ssize_t r = read(fd, buf, sizeof buf);
            if (r == 0) { /* EOF: all writers gone */
                if (log_fds[k].len) {
                    log_fds[k].partial[log_fds[k].len] = 0;
                    forward_log_line(log_fds[k].partial);
                    log_fds[k].len = 0;
                }
                close(fd); log_fds[k].fd = 0;
                break;
            }
            if (r < 0) break; /* EAGAIN */
            for (ssize_t i = 0; i < r; i++) {
                if (buf[i] == '\n' || log_fds[k].len >= sizeof log_fds[k].partial - 1) {
                    log_fds[k].partial[log_fds[k].len] = 0;
                    forward_log_line(log_fds[k].partial);
                    log_fds[k].len = 0;
                    if (buf[i] == '\n') continue;
                }
                log_fds[k].partial[log_fds[k].len++] = buf[i];
            }
        }
    }
}

static int serve(void) {
    mkdir(data_dir(), 0700);
    char home[PATH_MAX]; join_path(home, sizeof home, data_dir(), "home");
    mkdir(home, 0700);
    unsigned char pub[32];
    if (ensure_host_keys(pub) < 0) {
        log_line("config: host key unavailable (non-ed25519 or dropbearkey missing)");
        return 1;
    }
    char *fp = host_fingerprint();
    char *bind_all = read_conf("bind_all", "0");
    char *pw = read_conf("password_enabled", "0");
    int port = 2222;
    char sig[640], cur_sig[640] = "";
    desired_signature(sig, sizeof sig, &port);
    log_line("ssh-gateway start port=%d bind_all=%s password=%s host=%s keys=%d (dropbear backend)",
             port, bind_all, pw, fp ? fp : "?", count_keys());
    free(fp); free(bind_all); free(pw);
    signal(SIGTERM, on_signal);
    signal(SIGINT, on_signal);
    signal(SIGPIPE, SIG_IGN);
    signal(SIGCHLD, SIG_DFL);
    int restart_delay_s = 0;
    time_t next_restart = 0;
    while (!stop_requested) {
        desired_signature(sig, sizeof sig, &port);
        int child_dead = 0;
        if (child_pid > 0) {
            int status;
            pid_t r = waitpid(child_pid, &status, WNOHANG);
            if (r == child_pid) {
                drain_child_log();
                log_line("dropbear exited status=%d", WIFEXITED(status) ? WEXITSTATUS(status) : -WTERMSIG(status));
                child_pid = -1;
                child_dead = 1;
                cur_sig[0] = 0;
                restart_delay_s = restart_delay_s ? (restart_delay_s * 2 > 30 ? 30 : restart_delay_s * 2) : 1;
                next_restart = time(NULL) + restart_delay_s;
            }
        }
        if (!child_dead && child_pid > 0 && strcmp(sig, cur_sig) != 0) {
            log_line("listen addresses changed, restarting dropbear");
            stop_dropbear(0);
            cur_sig[0] = 0;
            restart_delay_s = 0; next_restart = 0;
        }
        if (child_pid < 0 && time(NULL) >= next_restart) {
            if (start_dropbear(sig, port) == 0) {
                snprintf(cur_sig, sizeof cur_sig, "%s", sig);
                /* give it a moment; if it dies instantly the loop backs off */
            } else {
                log_line("failed to start dropbear");
                next_restart = time(NULL) + 5;
            }
        }
        drain_child_log();
        /* reset backoff after 60s of stable running is handled implicitly:
           a long-lived child that later dies starts from current delay;
           keep it simple and reset when child survives a full minute */
        static time_t child_since = 0;
        if (child_pid > 0 && child_since == 0) child_since = time(NULL);
        if (child_pid < 0) child_since = 0;
        if (child_since && time(NULL) - child_since > 60) restart_delay_s = 0;
        migrate_child_tree();
        for (int i = 0; i < 10 && !stop_requested; i++) {
            usleep(200 * 1000); /* 2s poll, drain logs every 200ms */
            drain_child_log();
        }
    }
    log_line("ssh-gateway stopping");
    stop_dropbear(1);
    return 0;
}

int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    if (argc > 1) {
        if (!strcmp(argv[1], "hashpw")) return cmd_hashpw();
        if (!strcmp(argv[1], "fingerprint")) return cmd_fingerprint();
        if (!strcmp(argv[1], "keyinfo")) return cmd_keyinfo();
        if (!strcmp(argv[1], "checkkey")) return cmd_checkkey();
        if (!strcmp(argv[1], "help") || !strcmp(argv[1], "--help") || !strcmp(argv[1], "-h")) {
            printf("usage: sshgw [hashpw|fingerprint|keyinfo|checkkey]\n"
                   "  no args: serve SSH via sibling dropbear (data dir $SSH_GATEWAY_DATA)\n");
            return 0;
        }
        /* unknown args: Go version falls through to serve; keep that */
    }
    return serve();
}
