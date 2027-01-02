/* Minimal SFTP v3 server (stdin/stdout), replacing the Go sshgw's internal
 * pkg/sftp subsystem when running on the Dropbear backend.
 * Supports: open/read/write/close, opendir/readdir, stat/lstat/fstat,
 * setstat/fsetstat/lsetstat, remove, mkdir, rmdir, rename, readlink,
 * symlink, and OpenSSH extensions realpath@, expand-path@, posix-rename@,
 * hardlink@, fsync@. No chroot: same full-filesystem access as Go version
 * (authenticated root only, enforced by the SSH layer).
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdint.h>
#include <pwd.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>
#include <utime.h>

enum {
    FXP_INIT = 1, FXP_VERSION = 2, FXP_OPEN = 3, FXP_CLOSE = 4, FXP_READ = 5,
    FXP_WRITE = 6, FXP_LSTAT = 7, FXP_FSTAT = 8, FXP_SETSTAT = 9,
    FXP_FSETSTAT = 10, FXP_OPENDIR = 11, FXP_READDIR = 12, FXP_REMOVE = 13,
    FXP_MKDIR = 14, FXP_RMDIR = 15, FXP_REALPATH = 16, FXP_STAT = 17,
    FXP_RENAME = 18, FXP_READLINK = 19, FXP_SYMLINK = 20, FXP_EXTENDED = 200,
    FXP_STATUS = 101, FXP_HANDLE = 102, FXP_DATA = 103, FXP_NAME = 104,
    FXP_ATTRS = 105
};
enum { SSH_FX_OK = 0, SSH_FX_EOF = 1, SSH_FX_NO_SUCH_FILE = 2,
       SSH_FX_PERMISSION_DENIED = 3, SSH_FX_FAILURE = 4, SSH_FX_BAD_MESSAGE = 5,
       SSH_FX_OP_UNSUPPORTED = 8 };
enum { ATTR_SIZE = 1, ATTR_UIDGID = 2, ATTR_PERMISSIONS = 4, ATTR_ACMODTIME = 8 };
enum { FXF_READ = 1, FXF_WRITE = 2, FXF_APPEND = 4, FXF_CREAT = 8,
       FXF_TRUNC = 16, FXF_EXCL = 32 };

#define MAX_PACKET (1u << 20)
#define MAX_HANDLES 64

/* ---- output buffer ---- */
typedef struct { unsigned char *buf; size_t len, cap; } obuf;
static void ob_put(obuf *o, const void *data, size_t n) {
    if (o->len + n > o->cap) {
        o->cap = (o->len + n) * 2 + 256;
        o->buf = realloc(o->buf, o->cap);
    }
    memcpy(o->buf + o->len, data, n); o->len += n;
}
static void ob_u8(obuf *o, uint8_t v) { ob_put(o, &v, 1); }
static void ob_u32(obuf *o, uint32_t v) {
    unsigned char b[4] = { v>>24, v>>16, v>>8, v }; ob_put(o, b, 4);
}
static void ob_u64(obuf *o, uint64_t v) {
    unsigned char b[8];
    for (int i = 0; i < 8; i++) b[i] = v >> (56 - 8*i);
    ob_put(o, b, 8);
}
static void ob_str(obuf *o, const void *data, size_t n) { ob_u32(o, n); ob_put(o, data, n); }
static void ob_cstr(obuf *o, const char *s) { ob_str(o, s, strlen(s)); }

static int write_all(int fd, const void *data, size_t n) {
    const unsigned char *p = data;
    while (n) {
        ssize_t w = write(fd, p, n);
        if (w <= 0) { if (errno == EINTR) continue; return -1; }
        p += w; n -= w;
    }
    return 0;
}
static void send_packet(obuf *payload) {
    unsigned char hdr[4];
    uint32_t n = payload->len;
    hdr[0] = n>>24; hdr[1] = n>>16; hdr[2] = n>>8; hdr[3] = n;
    write_all(1, hdr, 4);
    write_all(1, payload->buf, payload->len);
    free(payload->buf); payload->buf = NULL; payload->len = payload->cap = 0;
}
static void send_status(uint32_t id, uint32_t code, const char *msg) {
    obuf o = {0};
    ob_u8(&o, FXP_STATUS); ob_u32(&o, id); ob_u32(&o, code);
    ob_cstr(&o, msg); ob_cstr(&o, "");
    send_packet(&o);
}
static uint32_t errno_to_status(int e) {
    switch (e) {
        case ENOENT: case ENOTDIR: return SSH_FX_NO_SUCH_FILE;
        case EACCES: case EPERM: case EROFS: return SSH_FX_PERMISSION_DENIED;
        default: return SSH_FX_FAILURE;
    }
}
static void send_errno_status(uint32_t id) {
    send_status(id, errno_to_status(errno), strerror(errno));
}

/* ---- input reader ---- */
typedef struct { const unsigned char *p; size_t len, pos; int err; } ibuf;
static uint32_t ib_u32(ibuf *b) {
    if (b->len - b->pos < 4) { b->err = 1; return 0; }
    uint32_t v = (uint32_t)b->p[b->pos]<<24 | (uint32_t)b->p[b->pos+1]<<16 |
                 (uint32_t)b->p[b->pos+2]<<8 | b->p[b->pos+3];
    b->pos += 4; return v;
}
static uint64_t ib_u64(ibuf *b) {
    uint64_t hi = ib_u32(b), lo = ib_u32(b);
    return hi << 32 | lo;
}
static char *ib_str(ibuf *b, uint32_t *len_out) {
    uint32_t n = ib_u32(b);
    if (b->err || b->len - b->pos < n) { b->err = 1; return NULL; }
    char *s = malloc(n + 1);
    memcpy(s, b->p + b->pos, n); s[n] = 0;
    b->pos += n;
    if (len_out) *len_out = n;
    return s;
}
static int read_all(int fd, void *data, size_t n) {
    unsigned char *p = data;
    while (n) {
        ssize_t r = read(fd, p, n);
        if (r == 0) return -1;
        if (r < 0) { if (errno == EINTR) continue; return -1; }
        p += r; n -= r;
    }
    return 0;
}

/* ---- attrs ---- */
typedef struct {
    uint32_t flags;
    uint64_t size;
    uint32_t uid, gid, perm, atime, mtime;
} attrs;
static void ib_attrs(ibuf *b, attrs *a) {
    memset(a, 0, sizeof *a);
    a->flags = ib_u32(b);
    if (a->flags & ATTR_SIZE) a->size = ib_u64(b);
    if (a->flags & ATTR_UIDGID) { a->uid = ib_u32(b); a->gid = ib_u32(b); }
    if (a->flags & ATTR_PERMISSIONS) a->perm = ib_u32(b);
    if (a->flags & ATTR_ACMODTIME) { a->atime = ib_u32(b); a->mtime = ib_u32(b); }
}
static void ob_attrs(obuf *o, const struct stat *st) {
    ob_u32(o, ATTR_SIZE|ATTR_UIDGID|ATTR_PERMISSIONS|ATTR_ACMODTIME);
    ob_u64(o, (uint64_t)st->st_size);
    ob_u32(o, st->st_uid); ob_u32(o, st->st_gid);
    ob_u32(o, st->st_mode);
    ob_u32(o, (uint32_t)st->st_atime); ob_u32(o, (uint32_t)st->st_mtime);
}
static int apply_attrs_fd(int fd, const char *path, const attrs *a, int follow) {
    if (a->flags & ATTR_SIZE) {
        if (fd >= 0) { if (ftruncate(fd, a->size) < 0) return -1; }
        else if (truncate(path, a->size) < 0) return -1;
    }
    if (a->flags & ATTR_PERMISSIONS) {
        mode_t m = a->perm & 07777;
        if (fd >= 0) { if (fchmod(fd, m) < 0) return -1; }
        else if ((follow ? chmod(path, m) : (errno = EOPNOTSUPP, -1)) < 0) return -1;
    }
    if (a->flags & ATTR_UIDGID) {
        int rc = fd >= 0 ? fchown(fd, a->uid, a->gid)
                         : (follow ? chown(path, a->uid, a->gid) : lchown(path, a->uid, a->gid));
        if (rc < 0) return -1;
    }
    if (a->flags & ATTR_ACMODTIME) {
        struct timespec ts[2] = { {a->atime, 0}, {a->mtime, 0} };
        int rc = fd >= 0 ? futimens(fd, ts)
                         : utimensat(AT_FDCWD, path, ts, follow ? 0 : AT_SYMLINK_NOFOLLOW);
        if (rc < 0) return -1;
    }
    return 0;
}
static void longname(char *dst, size_t cap, const char *name, const struct stat *st) {
    char perms[11] = "----------";
    mode_t m = st->st_mode;
    perms[0] = S_ISDIR(m) ? 'd' : S_ISLNK(m) ? 'l' : S_ISCHR(m) ? 'c' :
               S_ISBLK(m) ? 'b' : S_ISFIFO(m) ? 'p' : S_ISSOCK(m) ? 's' : '-';
    static const char *rwx = "rwxrwxrwx";
    for (int i = 0; i < 9; i++) if (m & (1 << (8 - i))) perms[1+i] = rwx[i];
    if (m & S_ISUID) perms[3] = (m & 0100) ? 's' : 'S';
    if (m & S_ISGID) perms[6] = (m & 0010) ? 's' : 'S';
    if (m & S_ISVTX) perms[9] = (m & 0001) ? 't' : 'T';
    char date[32];
    time_t now = time(NULL);
    struct tm tmv; localtime_r(&st->st_mtime, &tmv);
    if (now - st->st_mtime > 15552000 || st->st_mtime > now + 3600)
        strftime(date, sizeof date, "%b %e  %Y", &tmv);
    else
        strftime(date, sizeof date, "%b %e %H:%M", &tmv);
    snprintf(dst, cap, "%s %3lu %-8u %-8u %8lld %s %s",
             perms, (unsigned long)st->st_nlink, st->st_uid, st->st_gid,
             (long long)st->st_size, date, name);
}

/* ---- handles ---- */
typedef struct {
    int used;
    int is_dir;
    int fd;
    DIR *dir;
    char *path;
} handle;
static handle handles[MAX_HANDLES];
static int handle_alloc(void) {
    for (int i = 0; i < MAX_HANDLES; i++) if (!handles[i].used) return i;
    return -1;
}
static handle *handle_get(const char *s, uint32_t n) {
    if (n != 4) return NULL;
    uint32_t idx = (uint32_t)(unsigned char)s[0]<<24 | (uint32_t)(unsigned char)s[1]<<16 |
                   (uint32_t)(unsigned char)s[2]<<8 | (unsigned char)s[3];
    if (idx >= MAX_HANDLES || !handles[idx].used) return NULL;
    return &handles[idx];
}
static void send_handle(uint32_t id, int idx) {
    obuf o = {0};
    ob_u8(&o, FXP_HANDLE); ob_u32(&o, id);
    unsigned char h[4] = { idx>>24, idx>>16, idx>>8, idx };
    ob_str(&o, h, 4);
    send_packet(&o);
}
static void send_attrs(uint32_t id, const struct stat *st) {
    obuf o = {0};
    ob_u8(&o, FXP_ATTRS); ob_u32(&o, id);
    ob_attrs(&o, st);
    send_packet(&o);
}
static void send_name_one(uint32_t id, const char *name, const struct stat *st) {
    char ln[PATH_MAX + 128];
    longname(ln, sizeof ln, name, st);
    obuf o = {0};
    ob_u8(&o, FXP_NAME); ob_u32(&o, id); ob_u32(&o, 1);
    ob_cstr(&o, name); ob_cstr(&o, ln); ob_attrs(&o, st);
    send_packet(&o);
}

/* Expand leading ~/ or ~user/ for realpath/expand-path; else strdup. */
static char *expand_tilde(const char *path) {
    if (path[0] != '~') return strdup(path);
    const char *slash = strchr(path, '/');
    const char *rest = slash ? slash : "";
    char user[128];
    size_t ulen = slash ? (size_t)(slash - path - 1) : strlen(path) - 1;
    if (ulen >= sizeof user) return strdup(path);
    memcpy(user, path + 1, ulen); user[ulen] = 0;
    const char *home = NULL;
    if (ulen == 0) home = getenv("HOME");
    else {
        struct passwd *pw = getpwnam(user);
        if (pw) home = pw->pw_dir;
    }
    if (!home) return strdup(path);
    char *out = malloc(strlen(home) + strlen(rest) + 1);
    sprintf(out, "%s%s", home, rest);
    return out;
}

static void do_realpath(uint32_t id, const char *path) {
    char *expanded = path ? expand_tilde(path) : NULL;
    char resolved[PATH_MAX];
    const char *result = NULL;
    if (expanded && realpath(expanded, resolved)) result = resolved;
    else if (expanded) {
        char *copy = strdup(expanded);
        char *slash = strrchr(copy, '/');
        if (slash && slash != copy) {
            *slash = 0;
            char parent[PATH_MAX];
            if (realpath(copy, parent)) {
                snprintf(resolved, sizeof resolved, "%s/%s", parent, slash + 1);
                result = resolved;
            }
        } else if (expanded[0] != '/') {
            char cwd[PATH_MAX];
            if (getcwd(cwd, sizeof cwd)) {
                snprintf(resolved, sizeof resolved, "%s/%s", cwd, expanded);
                result = resolved;
            }
        }
        free(copy);
        if (!result) result = expanded;
    }
    struct stat st;
    if (!result || stat(result, &st) < 0) {
        memset(&st, 0, sizeof st);
        st.st_mode = S_IFDIR | 0755;
    }
    send_name_one(id, result ? result : ".", &st);
    free(expanded);
}

static void process(uint8_t type, uint32_t id, ibuf *b) {
    char *path = NULL, *path2 = NULL, *hstr = NULL;
    uint32_t hlen = 0;
    switch (type) {
    case FXP_OPEN: {
        path = ib_str(b, NULL);
        uint32_t pflags = ib_u32(b);
        attrs a; ib_attrs(b, &a);
        if (b->err || !path) { send_status(id, SSH_FX_BAD_MESSAGE, "bad open"); break; }
        int flags = 0;
        if ((pflags & FXF_READ) && (pflags & FXF_WRITE)) flags |= O_RDWR;
        else if (pflags & FXF_WRITE) flags |= O_WRONLY;
        else flags |= O_RDONLY;
        if (pflags & FXF_APPEND) flags |= O_APPEND;
        if (pflags & FXF_CREAT) flags |= O_CREAT;
        if (pflags & FXF_TRUNC) flags |= O_TRUNC;
        if (pflags & FXF_EXCL) flags |= O_EXCL;
        mode_t mode = (a.flags & ATTR_PERMISSIONS) ? (a.perm & 07777) : 0644;
        int idx = handle_alloc();
        if (idx < 0) { send_status(id, SSH_FX_FAILURE, "too many handles"); break; }
        int fd = open(path, flags, mode);
        if (fd < 0) { send_errno_status(id); break; }
        handles[idx] = (handle){ .used = 1, .is_dir = 0, .fd = fd, .path = strdup(path) };
        send_handle(id, idx);
        break;
    }
    case FXP_CLOSE: {
        hstr = ib_str(b, &hlen);
        handle *h = b->err ? NULL : handle_get(hstr, hlen);
        if (!h) { send_status(id, SSH_FX_FAILURE, "bad handle"); break; }
        if (h->is_dir) closedir(h->dir); else close(h->fd);
        free(h->path); memset(h, 0, sizeof *h);
        send_status(id, SSH_FX_OK, "");
        break;
    }
    case FXP_READ: {
        hstr = ib_str(b, &hlen);
        uint64_t off = ib_u64(b);
        uint32_t len = ib_u32(b);
        handle *h = b->err ? NULL : handle_get(hstr, hlen);
        if (!h || h->is_dir) { send_status(id, SSH_FX_FAILURE, "bad handle"); break; }
        if (len > MAX_PACKET - 64) len = MAX_PACKET - 64;
        char *data = malloc(len ? len : 1);
        ssize_t r = pread(h->fd, data, len, (off_t)off);
        if (r < 0) { free(data); send_errno_status(id); break; }
        if (r == 0) { free(data); send_status(id, SSH_FX_EOF, "eof"); break; }
        obuf o = {0};
        ob_u8(&o, FXP_DATA); ob_u32(&o, id); ob_str(&o, data, r);
        send_packet(&o);
        free(data);
        break;
    }
    case FXP_WRITE: {
        hstr = ib_str(b, &hlen);
        uint64_t off = ib_u64(b);
        uint32_t dlen = 0;
        char *data = ib_str(b, &dlen);
        handle *h = b->err ? NULL : handle_get(hstr, hlen);
        if (!h || h->is_dir) { free(data); send_status(id, SSH_FX_FAILURE, "bad handle"); break; }
        size_t done = 0;
        int failed = (off > (uint64_t)INT64_MAX);
        if (failed) errno = EINVAL;
        while (done < dlen) {
            ssize_t w = pwrite(h->fd, data + done, dlen - done, (off_t)(off + done));
            if (w <= 0) { failed = 1; break; }
            done += w;
        }
        free(data);
        if (failed) send_errno_status(id);
        else send_status(id, SSH_FX_OK, "");
        break;
    }
    case FXP_REALPATH: {
        path = ib_str(b, NULL);
        /* newer clients may append a control byte; ignore trailing data */
        do_realpath(id, path);
        break;
    }
    case FXP_STAT: case FXP_LSTAT: {
        path = ib_str(b, NULL);
        struct stat st;
        int rc = (b->err || !path) ? -1 : (type == FXP_STAT) ? stat(path, &st) : lstat(path, &st);
        if (rc < 0) send_errno_status(id);
        else send_attrs(id, &st);
        break;
    }
    case FXP_FSTAT: {
        hstr = ib_str(b, &hlen);
        handle *h = b->err ? NULL : handle_get(hstr, hlen);
        struct stat st;
        if (!h) { send_status(id, SSH_FX_FAILURE, "bad handle"); break; }
        int rc = h->is_dir ? fstat(dirfd(h->dir), &st) : fstat(h->fd, &st);
        if (rc < 0) send_errno_status(id); else send_attrs(id, &st);
        break;
    }
    case FXP_SETSTAT: {
        path = ib_str(b, NULL);
        attrs a; ib_attrs(b, &a);
        if (b->err || !path || apply_attrs_fd(-1, path, &a, 1) < 0) send_errno_status(id);
        else send_status(id, SSH_FX_OK, "");
        break;
    }
    case FXP_FSETSTAT: {
        hstr = ib_str(b, &hlen);
        attrs a; ib_attrs(b, &a);
        handle *h = b->err ? NULL : handle_get(hstr, hlen);
        if (!h) { send_status(id, SSH_FX_FAILURE, "bad handle"); break; }
        int fd = h->is_dir ? dirfd(h->dir) : h->fd;
        if (apply_attrs_fd(fd, h->path, &a, 1) < 0) send_errno_status(id);
        else send_status(id, SSH_FX_OK, "");
        break;
    }
    case FXP_OPENDIR: {
        path = ib_str(b, NULL);
        int idx = handle_alloc();
        if (idx < 0) { send_status(id, SSH_FX_FAILURE, "too many handles"); break; }
        DIR *d = b->err ? NULL : opendir(path);
        if (!d) { send_errno_status(id); break; }
        handles[idx] = (handle){ .used = 1, .is_dir = 1, .dir = d, .path = strdup(path) };
        send_handle(id, idx);
        break;
    }
    case FXP_READDIR: {
        hstr = ib_str(b, &hlen);
        handle *h = b->err ? NULL : handle_get(hstr, hlen);
        if (!h || !h->is_dir) { send_status(id, SSH_FX_FAILURE, "bad handle"); break; }
        obuf o = {0};
        ob_u8(&o, FXP_NAME); ob_u32(&o, id);
        size_t count_pos = o.len; ob_u32(&o, 0);
        uint32_t count = 0;
        struct dirent *de;
        while (count < 100 && o.len < 60000 && (errno = 0, de = readdir(h->dir)) != NULL) {
            if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, "..")) continue;
            char full[PATH_MAX];
            snprintf(full, sizeof full, "%s/%s", h->path, de->d_name);
            struct stat st;
            if (lstat(full, &st) < 0) memset(&st, 0, sizeof st);
            char ln[PATH_MAX + 128];
            longname(ln, sizeof ln, de->d_name, &st);
            ob_cstr(&o, de->d_name); ob_cstr(&o, ln); ob_attrs(&o, &st);
            count++;
        }
        if (count == 0) {
            free(o.buf);
            if (errno) send_errno_status(id);
            else send_status(id, SSH_FX_EOF, "eof");
            break;
        }
        o.buf[count_pos] = count>>24; o.buf[count_pos+1] = count>>16;
        o.buf[count_pos+2] = count>>8; o.buf[count_pos+3] = count;
        send_packet(&o);
        break;
    }
    case FXP_REMOVE: {
        path = ib_str(b, NULL);
        if (b->err || !path || unlink(path) < 0) send_errno_status(id);
        else send_status(id, SSH_FX_OK, "");
        break;
    }
    case FXP_MKDIR: {
        path = ib_str(b, NULL);
        attrs a; ib_attrs(b, &a);
        mode_t mode = (a.flags & ATTR_PERMISSIONS) ? (a.perm & 07777) : 0755;
        if (b->err || !path || mkdir(path, mode) < 0) send_errno_status(id);
        else send_status(id, SSH_FX_OK, "");
        break;
    }
    case FXP_RMDIR: {
        path = ib_str(b, NULL);
        if (b->err || !path || rmdir(path) < 0) send_errno_status(id);
        else send_status(id, SSH_FX_OK, "");
        break;
    }
    case FXP_RENAME: {
        path = ib_str(b, NULL); path2 = ib_str(b, NULL);
        if (b->err || !path || !path2 || rename(path, path2) < 0) send_errno_status(id);
        else send_status(id, SSH_FX_OK, "");
        break;
    }
    case FXP_READLINK: {
        path = ib_str(b, NULL);
        char target[PATH_MAX];
        ssize_t n = b->err ? -1 : readlink(path, target, sizeof target - 1);
        if (n < 0) { send_errno_status(id); break; }
        target[n] = 0;
        struct stat st;
        if (lstat(path, &st) < 0) memset(&st, 0, sizeof st);
        send_name_one(id, target, &st);
        break;
    }
    case FXP_SYMLINK: {
        /* OpenSSH wire order (opposite to the draft): targetpath, linkpath */
        path = ib_str(b, NULL); path2 = ib_str(b, NULL);
        if (b->err || !path || !path2 || symlink(path, path2) < 0) send_errno_status(id);
        else send_status(id, SSH_FX_OK, "");
        break;
    }
    case FXP_EXTENDED: {
        char *ext = ib_str(b, NULL);
        if (b->err || !ext) { send_status(id, SSH_FX_BAD_MESSAGE, "bad extended"); free(ext); break; }
        if (!strcmp(ext, "realpath@openssh.com") || !strcmp(ext, "expand-path@openssh.com")) {
            path = ib_str(b, NULL);
            do_realpath(id, path);
        } else if (!strcmp(ext, "posix-rename@openssh.com")) {
            path = ib_str(b, NULL); path2 = ib_str(b, NULL);
            if (b->err || !path || !path2 || rename(path, path2) < 0) send_errno_status(id);
            else send_status(id, SSH_FX_OK, "");
        } else if (!strcmp(ext, "hardlink@openssh.com")) {
            path = ib_str(b, NULL); path2 = ib_str(b, NULL);
            if (b->err || !path || !path2 || link(path, path2) < 0) send_errno_status(id);
            else send_status(id, SSH_FX_OK, "");
        } else if (!strcmp(ext, "fsync@openssh.com")) {
            hstr = ib_str(b, &hlen);
            handle *h = b->err ? NULL : handle_get(hstr, hlen);
            if (!h || h->is_dir) send_status(id, SSH_FX_FAILURE, "bad handle");
            else if (fsync(h->fd) < 0) send_errno_status(id);
            else send_status(id, SSH_FX_OK, "");
        } else if (!strcmp(ext, "lsetstat@openssh.com")) {
            path = ib_str(b, NULL);
            attrs a; ib_attrs(b, &a);
            if (b->err || !path || apply_attrs_fd(-1, path, &a, 0) < 0) send_errno_status(id);
            else send_status(id, SSH_FX_OK, "");
        } else {
            send_status(id, SSH_FX_OP_UNSUPPORTED, "unsupported extension");
        }
        free(ext);
        break;
    }
    default:
        send_status(id, SSH_FX_OP_UNSUPPORTED, "unsupported operation");
        break;
    }
    free(path); free(path2); free(hstr);
}

int main(void) {
    signal(SIGPIPE, SIG_IGN);
    unsigned char hdr[4];
    if (read_all(0, hdr, 4) < 0) return 0;
    uint32_t len = (uint32_t)hdr[0]<<24 | hdr[1]<<16 | hdr[2]<<8 | hdr[3];
    if (len == 0 || len > MAX_PACKET) return 1;
    unsigned char *pkt = malloc(len);
    if (read_all(0, pkt, len) < 0) return 0;
    if (pkt[0] != FXP_INIT) return 1;
    free(pkt);
    obuf o = {0};
    ob_u8(&o, FXP_VERSION); ob_u32(&o, 3);
    static const char *exts[][2] = {
        {"posix-rename@openssh.com", "1"},
        {"hardlink@openssh.com", "1"},
        {"fsync@openssh.com", "1"},
        {"lsetstat@openssh.com", "1"},
        {"realpath@openssh.com", "1"},
        {"expand-path@openssh.com", "1"},
        {NULL, NULL}
    };
    for (int i = 0; exts[i][0]; i++) { ob_cstr(&o, exts[i][0]); ob_cstr(&o, exts[i][1]); }
    send_packet(&o);
    for (;;) {
        if (read_all(0, hdr, 4) < 0) return 0;
        len = (uint32_t)hdr[0]<<24 | hdr[1]<<16 | hdr[2]<<8 | hdr[3];
        if (len < 5 || len > MAX_PACKET) return 1;
        pkt = malloc(len);
        if (read_all(0, pkt, len) < 0) { free(pkt); return 0; }
        uint8_t type = pkt[0];
        ibuf b = { pkt + 1, len - 1, 0, 0 };
        uint32_t id = ib_u32(&b);
        if (!b.err) process(type, id, &b);
        free(pkt);
    }
}
