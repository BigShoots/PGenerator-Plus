/*
 * Host harness for usr/lib/drm_override.c.
 *
 * The shim is compiled into this program with its syscall() and open()
 * calls redirected: syscall() reaches a fake kernel that records which
 * connector properties each atomic commit actually carried and can fail a
 * commit with a chosen errno; open() of PGenerator.conf is pointed at the
 * file named by $DRM_OVERRIDE_TEST_CONF. Each scenario prints one line per
 * commit, "commit <n> rc=<rc> errno=<e> seen=<prop>=<value>,...", which the
 * Perl tests in t/ read.
 */
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <fcntl.h>

long harness_syscall(long n, ...);
int harness_open(const char *path, int flags, ...);
#define syscall harness_syscall
#define open harness_open
/* The shim builds its ioctl numbers from sizeof(), so on a 64-bit host they
 * become 64-bit constants, while its ioctl() takes the request as unsigned
 * long, which is 32 bits on LLP64 hosts (MinGW): the request comparisons
 * would never match there. On the Pi (ILP32) sizeof is 32 bits; narrowing
 * it here (for the rest of this file too, where the harness builds the
 * same requests) gives the host the same 32-bit request numbers. */
#define sizeof(x) ((unsigned int)sizeof(x))
#include "../../usr/lib/drm_override.c"
#undef open
#undef syscall

#define PROP_MAX_BPC   101
#define PROP_OUT_FMT   102
#define PROP_COLORIM   103
#define PROP_RGB_QR    104
#define PROP_FB_ID     200
#define OBJ_PLANE      50
#define OBJ_CONNECTOR  33

static int fail_next_errno = 0;   /* 0: the next atomic commit succeeds */
static char seen[512];

int harness_open(const char *path, int flags, ...) {
    if (strcmp(path, "/etc/PGenerator/PGenerator.conf") == 0) {
        const char *conf = getenv("DRM_OVERRIDE_TEST_CONF");
        return conf ? open(conf, O_RDONLY) : -1;
    }
    return -1; /* no log file */
}

long harness_syscall(long n, ...) {
    va_list ap;
    va_start(ap, n);
    (void)va_arg(ap, int);
    unsigned long req = va_arg(ap, unsigned long);
    void *arg = va_arg(ap, void *);
    va_end(ap);

    if (req == DRM_IOCTL_MODE_ATOMIC) {
        struct drm_mode_atomic *a = (struct drm_mode_atomic *)arg;
        uint32_t *objs = (uint32_t *)(uintptr_t)a->objs_ptr;
        uint32_t *cnt = (uint32_t *)(uintptr_t)a->count_props_ptr;
        uint32_t *props = (uint32_t *)(uintptr_t)a->props_ptr;
        uint64_t *vals = (uint64_t *)(uintptr_t)a->prop_values_ptr;
        uint32_t idx = 0;
        seen[0] = 0;
        for (uint32_t o = 0; o < a->count_objs; o++) {
            for (uint32_t j = 0; j < cnt[o]; j++, idx++) {
                if (objs[o] != OBJ_CONNECTOR) continue;
                char item[48];
                snprintf(item, sizeof(item), "%s%u=%llu", seen[0] ? "," : "",
                         props[idx], (unsigned long long)vals[idx]);
                strncat(seen, item, sizeof(seen) - strlen(seen) - 1);
            }
        }
        if (fail_next_errno) {
            errno = fail_next_errno;
            fail_next_errno = 0;
            return -1;
        }
        return 0;
    }
    if (req == DRM_IOCTL_MODE_CREATEPROPBLOB) {
        ((struct drm_mode_create_blob *)arg)->blob_id = 900;
        return 0;
    }
    return 0; /* GETPROPERTY and anything else */
}

static void discover(const char *name, uint32_t id) {
    struct drm_mode_get_property gp;
    memset(&gp, 0, sizeof(gp));
    strncpy(gp.name, name, sizeof(gp.name) - 1);
    gp.prop_id = id;
    ioctl(3, DRM_IOCTL_MODE_GETPROPERTY, &gp);
}

/* One renderer-style page flip: a plane property plus the four connector
 * properties with the values the renderer asks for. */
static void commit(int n, uint64_t bpc, uint64_t fmt, uint64_t colorimetry,
                   uint64_t rgb_qr, int fail_errno) {
    uint32_t objs[2] = { OBJ_PLANE, OBJ_CONNECTOR };
    uint32_t cnt[2] = { 1, 4 };
    uint32_t props[5] = { PROP_FB_ID, PROP_MAX_BPC, PROP_OUT_FMT, PROP_COLORIM, PROP_RGB_QR };
    uint64_t vals[5] = { 7, bpc, fmt, colorimetry, rgb_qr };
    struct drm_mode_atomic a;
    memset(&a, 0, sizeof(a));
    a.count_objs = 2;
    a.objs_ptr = (uint64_t)(uintptr_t)objs;
    a.count_props_ptr = (uint64_t)(uintptr_t)cnt;
    a.props_ptr = (uint64_t)(uintptr_t)props;
    a.prop_values_ptr = (uint64_t)(uintptr_t)vals;
    fail_next_errno = fail_errno;
    errno = 0;
    int rc = ioctl(3, DRM_IOCTL_MODE_ATOMIC, &a);
    int e = (rc != 0) ? errno : 0;
    printf("commit %d rc=%d errno=%d seen=%s\n", n, rc, e, seen);
}

int main(int argc, char **argv) {
    const char *scenario = argc > 1 ? argv[1] : "";
    discover("max bpc", PROP_MAX_BPC);
    discover("output format", PROP_OUT_FMT);
    discover("Colorimetry", PROP_COLORIM);
    discover("rgb quant range", PROP_RGB_QR);

    if (strcmp(scenario, "single") == 0) {
        commit(1, 8, 0, 2, 1, 0);
    } else if (strcmp(scenario, "retry") == 0) {
        /* drmIoctl() sends the same struct again after EINTR/EAGAIN. */
        commit(1, 8, 0, 2, 1, EINTR);
        commit(2, 8, 0, 2, 1, 0);
        commit(3, 8, 0, 2, 1, 0);
    } else if (strcmp(scenario, "refused") == 0) {
        /* The kernel refuses a commit; the renderer's next flip carries
         * the same connector values. */
        commit(1, 8, 0, 2, 1, EINVAL);
        commit(2, 8, 0, 2, 1, 0);
        commit(3, 8, 0, 2, 1, 0);
    } else {
        fprintf(stderr, "unknown scenario '%s'\n", scenario);
        return 2;
    }
    return 0;
}
