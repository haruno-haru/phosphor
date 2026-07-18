/*
 * Phosphor - Pure Linux DRM/KMS UAPI NIF
 *
 * Speaks directly to the Linux kernel DRM UAPI (<drm/drm.h>, <drm/drm_mode.h>,
 * <drm/drm_fourcc.h>) with zero external library dependencies.
 */

#define _GNU_SOURCE

#include <erl_nif.h>

#include <drm/drm.h>
#include <drm/drm_fourcc.h>
#include <drm/drm_mode.h>

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

#ifndef DRM_CLOEXEC
#define DRM_CLOEXEC O_CLOEXEC
#endif

#ifndef DRM_RDWR
#define DRM_RDWR O_RDWR
#endif

#define PHOSPHOR_MAX_RETRY 8
#define PHOSPHOR_MAX_ATOMIC_OBJS 256U
#define PHOSPHOR_MAX_ATOMIC_PROPS 8192U
#define PHOSPHOR_MAX_EVENTS_PER_READ 64U

typedef struct {
    uint32_t handle;
    uint32_t refcount;
} gem_ref_entry_t;

typedef struct {
    ErlNifMutex *lock;
    int fd;
    int closed;
    int selected;
    int ever_selected;
    int active_ops;
    int has_monitor;
    ErlNifMonitor select_mon;
    gem_ref_entry_t *gem_refs;
    size_t gem_refs_len;
    size_t gem_refs_cap;
} phosphor_dev_t;

typedef struct {
    phosphor_dev_t *dev;
    ErlNifMutex *lock;
    uint32_t fb_id;
    uint32_t handles[4];
    int handle_count;
    uint32_t width;
    uint32_t height;
    uint32_t pitch;
    uint32_t fourcc;
    uint32_t bpp;
    uint64_t size;
    uint8_t *map;
    int is_dumb;
    int destroyed;
} phosphor_buf_t;

typedef struct {
    ErlNifMutex *lock;
    int fd;
    int closed;
    uint64_t size;
} phosphor_dmabuf_t;

static ErlNifResourceType *DEV_RES_TYPE = NULL;
static ErlNifResourceType *BUF_RES_TYPE = NULL;
static ErlNifResourceType *DMABUF_RES_TYPE = NULL;

static ERL_NIF_TERM ATOM_OK;
static ERL_NIF_TERM ATOM_ERROR;
static ERL_NIF_TERM ATOM_TRUE;
static ERL_NIF_TERM ATOM_FALSE;
static ERL_NIF_TERM ATOM_CLOSED;
static ERL_NIF_TERM ATOM_READ_TAG;
static ERL_NIF_TERM ATOM_VBLANK;
static ERL_NIF_TERM ATOM_FLIP_COMPLETE;
static ERL_NIF_TERM ATOM_CRTC_SEQUENCE;
static ERL_NIF_TERM ATOM_UNKNOWN;

static int drm_ioctl(int fd, unsigned long req, void *arg) {
    int ret;
    do {
        ret = ioctl(fd, req, arg);
    } while (ret == -1 && errno == EINTR);
    return ret;
}

static ERL_NIF_TERM errno_to_term(ErlNifEnv *env, int err) {
    switch (err) {
        case EACCES: return enif_make_atom(env, "eacces");
        case EAGAIN: return enif_make_atom(env, "eagain");
        case EBADF: return enif_make_atom(env, "ebadf");
        case EBUSY: return enif_make_atom(env, "ebusy");
        case EFAULT: return enif_make_atom(env, "efault");
        case EINTR: return enif_make_atom(env, "eintr");
        case EINVAL: return enif_make_atom(env, "einval");
        case EIO: return enif_make_atom(env, "eio");
        case ENODEV: return enif_make_atom(env, "enodev");
        case ENOENT: return enif_make_atom(env, "enoent");
        case ENOMEM: return enif_make_atom(env, "enomem");
        case ENOSPC: return enif_make_atom(env, "enospc");
        case ENOTTY: return enif_make_atom(env, "enotty");
        case EOPNOTSUPP: return enif_make_atom(env, "eopnotsupp");
        case EPERM: return enif_make_atom(env, "eperm");
        case ERANGE: return enif_make_atom(env, "erange");
        default:
            return enif_make_tuple2(env, enif_make_atom(env, "errno"), enif_make_int(env, err));
    }
}

static ERL_NIF_TERM make_error_errno(ErlNifEnv *env, int err) {
    return enif_make_tuple2(env, ATOM_ERROR, errno_to_term(env, err));
}

static ERL_NIF_TERM make_error_atom(ErlNifEnv *env, const char *name) {
    return enif_make_tuple2(env, ATOM_ERROR, enif_make_atom(env, name));
}

static ERL_NIF_TERM make_binary_from_str(ErlNifEnv *env, const char *s, size_t max_len) {
    size_t len = s ? strnlen(s, max_len) : 0;
    ERL_NIF_TERM bin;
    unsigned char *dst = enif_make_new_binary(env, len, &bin);
    if (len > 0) {
        memcpy(dst, s, len);
    }
    return bin;
}

static ERL_NIF_TERM make_binary_from_bytes(ErlNifEnv *env, const void *src, size_t len) {
    ERL_NIF_TERM bin;
    unsigned char *dst = enif_make_new_binary(env, len, &bin);
    if (len > 0 && src != NULL) {
        memcpy(dst, src, len);
    }
    return bin;
}

static ERL_NIF_TERM make_u32_list(ErlNifEnv *env, const uint32_t *arr, uint32_t count) {
    ERL_NIF_TERM list = enif_make_list(env, 0);
    if (!arr || count == 0) {
        return list;
    }
    for (uint32_t i = count; i > 0; i--) {
        list = enif_make_list_cell(env, enif_make_uint(env, arr[i - 1]), list);
    }
    return list;
}

static ERL_NIF_TERM make_u64_list(ErlNifEnv *env, const uint64_t *arr, uint32_t count) {
    ERL_NIF_TERM list = enif_make_list(env, 0);
    if (!arr || count == 0) {
        return list;
    }
    for (uint32_t i = count; i > 0; i--) {
        list = enif_make_list_cell(env, enif_make_uint64(env, arr[i - 1]), list);
    }
    return list;
}

static int get_bool_arg(ErlNifEnv *env, ERL_NIF_TERM term, int *out) {
    (void)env;
    if (enif_is_identical(term, ATOM_TRUE)) {
        *out = 1;
        return 1;
    }
    if (enif_is_identical(term, ATOM_FALSE)) {
        *out = 0;
        return 1;
    }
    return 0;
}

static uint32_t min_u32(uint32_t a, uint32_t b) {
    return a < b ? a : b;
}

/* ---------- Per-Device GEM Handle Refcounting ---------- */

static int gem_ref_inc_locked(phosphor_dev_t *dev, uint32_t handle) {
    if (handle == 0) return 1;
    for (size_t i = 0; i < dev->gem_refs_len; i++) {
        if (dev->gem_refs[i].handle == handle) {
            dev->gem_refs[i].refcount++;
            return 1;
        }
    }
    if (dev->gem_refs_len == dev->gem_refs_cap) {
        size_t new_cap = dev->gem_refs_cap ? dev->gem_refs_cap * 2 : 16;
        gem_ref_entry_t *next = (gem_ref_entry_t *)realloc(dev->gem_refs, new_cap * sizeof(gem_ref_entry_t));
        if (!next) {
            return 0;
        }
        dev->gem_refs = next;
        dev->gem_refs_cap = new_cap;
    }
    dev->gem_refs[dev->gem_refs_len].handle = handle;
    dev->gem_refs[dev->gem_refs_len].refcount = 1;
    dev->gem_refs_len++;
    return 1;
}

/* Returns 1 if handle refcount hit 0 and should be closed in kernel, else 0. */
static int gem_ref_dec_locked(phosphor_dev_t *dev, uint32_t handle) {
    if (handle == 0) return 0;
    for (size_t i = 0; i < dev->gem_refs_len; i++) {
        if (dev->gem_refs[i].handle == handle) {
            if (dev->gem_refs[i].refcount > 1) {
                dev->gem_refs[i].refcount--;
                return 0;
            }
            dev->gem_refs[i] = dev->gem_refs[dev->gem_refs_len - 1];
            dev->gem_refs_len--;
            return 1;
        }
    }
    return 1;
}

/* ---------- Device FD Acquisition & Lifecycle ---------- */

static int acquire_fd(phosphor_dev_t *dev, int *fd_out) {
    enif_mutex_lock(dev->lock);
    if (dev->closed || dev->fd < 0) {
        enif_mutex_unlock(dev->lock);
        return 0;
    }
    dev->active_ops++;
    *fd_out = dev->fd;
    enif_mutex_unlock(dev->lock);
    return 1;
}

static void release_fd(phosphor_dev_t *dev) {
    int fd_to_close = -1;
    enif_mutex_lock(dev->lock);
    if (dev->active_ops > 0) {
        dev->active_ops--;
    }
    if (dev->closed && dev->active_ops == 0 && !dev->ever_selected && dev->fd >= 0) {
        fd_to_close = dev->fd;
        dev->fd = -1;
    }
    enif_mutex_unlock(dev->lock);
    if (fd_to_close >= 0) {
        close(fd_to_close);
    }
}

static void dev_res_stop(ErlNifEnv *env, void *obj, ErlNifEvent event, int is_direct_call) {
    (void)env;
    (void)is_direct_call;
    phosphor_dev_t *dev = (phosphor_dev_t *)obj;
    int fd_to_close = -1;
    enif_mutex_lock(dev->lock);
    dev->selected = 0;
    dev->ever_selected = 0;
    if (dev->closed && dev->active_ops == 0 && dev->fd == (int)event && dev->fd >= 0) {
        fd_to_close = dev->fd;
        dev->fd = -1;
    }
    enif_mutex_unlock(dev->lock);
    if (fd_to_close >= 0) {
        close(fd_to_close);
    }
}

static void dev_res_down(ErlNifEnv *env, void *obj, ErlNifPid *pid, ErlNifMonitor *mon) {
    (void)pid;
    (void)mon;
    phosphor_dev_t *dev = (phosphor_dev_t *)obj;
    int fd_to_stop = -1;
    enif_mutex_lock(dev->lock);
    dev->has_monitor = 0;
    if (!dev->closed && dev->ever_selected && dev->fd >= 0) {
        fd_to_stop = dev->fd;
        dev->selected = 0;
    }
    enif_mutex_unlock(dev->lock);
    if (fd_to_stop >= 0) {
        enif_select(env, (ErlNifEvent)fd_to_stop, ERL_NIF_SELECT_STOP, dev, NULL, ATOM_OK);
    }
}

static void dev_res_dtor(ErlNifEnv *env, void *obj) {
    (void)env;
    phosphor_dev_t *dev = (phosphor_dev_t *)obj;
    if (dev->lock) {
        enif_mutex_lock(dev->lock);
        if (dev->fd >= 0) {
            close(dev->fd);
            dev->fd = -1;
        }
        dev->closed = 1;
        dev->selected = 0;
        dev->ever_selected = 0;
        free(dev->gem_refs);
        dev->gem_refs = NULL;
        dev->gem_refs_len = 0;
        dev->gem_refs_cap = 0;
        enif_mutex_unlock(dev->lock);
        enif_mutex_destroy(dev->lock);
        dev->lock = NULL;
    }
}

/* ---------- Buffer & DMA-BUF Cleanup ---------- */

static void buf_cleanup_locked(phosphor_buf_t *buf) {
    if (buf->destroyed) {
        return;
    }
    buf->destroyed = 1;

    if (buf->map != NULL) {
        munmap(buf->map, (size_t)buf->size);
        buf->map = NULL;
    }

    phosphor_dev_t *dev = buf->dev;
    buf->dev = NULL;
    if (dev == NULL) {
        return;
    }

    int fd = -1;
    if (acquire_fd(dev, &fd)) {
        if (buf->fb_id != 0) {
            uint32_t fb_id = buf->fb_id;
            drm_ioctl(fd, DRM_IOCTL_MODE_RMFB, &fb_id);
            buf->fb_id = 0;
        }

        uint32_t to_close[4] = {0, 0, 0, 0};
        int to_close_cnt = 0;

        enif_mutex_lock(dev->lock);
        for (int i = 0; i < buf->handle_count; i++) {
            uint32_t h = buf->handles[i];
            buf->handles[i] = 0;
            if (h == 0) continue;
            int dup = 0;
            for (int j = 0; j < to_close_cnt; j++) {
                if (to_close[j] == h) {
                    dup = 1;
                    break;
                }
            }
            if (!dup && gem_ref_dec_locked(dev, h)) {
                to_close[to_close_cnt++] = h;
            }
        }
        enif_mutex_unlock(dev->lock);

        for (int i = 0; i < to_close_cnt; i++) {
            if (buf->is_dumb && i == 0) {
                struct drm_mode_destroy_dumb dd;
                memset(&dd, 0, sizeof(dd));
                dd.handle = to_close[i];
                drm_ioctl(fd, DRM_IOCTL_MODE_DESTROY_DUMB, &dd);
            } else {
                struct drm_gem_close gc;
                memset(&gc, 0, sizeof(gc));
                gc.handle = to_close[i];
                drm_ioctl(fd, DRM_IOCTL_GEM_CLOSE, &gc);
            }
        }

        release_fd(dev);
    }

    enif_release_resource(dev);
}

static void buf_res_dtor(ErlNifEnv *env, void *obj) {
    (void)env;
    phosphor_buf_t *buf = (phosphor_buf_t *)obj;
    if (buf->lock) {
        enif_mutex_lock(buf->lock);
        buf_cleanup_locked(buf);
        enif_mutex_unlock(buf->lock);
        enif_mutex_destroy(buf->lock);
        buf->lock = NULL;
    }
}

static void dmabuf_res_dtor(ErlNifEnv *env, void *obj) {
    (void)env;
    phosphor_dmabuf_t *dmabuf = (phosphor_dmabuf_t *)obj;
    if (dmabuf->lock) {
        enif_mutex_lock(dmabuf->lock);
        if (dmabuf->fd >= 0) {
            close(dmabuf->fd);
            dmabuf->fd = -1;
        }
        dmabuf->closed = 1;
        enif_mutex_unlock(dmabuf->lock);
        enif_mutex_destroy(dmabuf->lock);
        dmabuf->lock = NULL;
    }
}

/* ---------- Device NIFs ---------- */

static ERL_NIF_TERM nif_device_open(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    ErlNifBinary path_bin;
    int req_universal = 1;
    int req_atomic = 1;

    if (argc != 3 ||
        !enif_inspect_iolist_as_binary(env, argv[0], &path_bin) ||
        !get_bool_arg(env, argv[1], &req_universal) ||
        !get_bool_arg(env, argv[2], &req_atomic)) {
        return enif_make_badarg(env);
    }

    if (path_bin.size == 0 || path_bin.size > 4095 ||
        memchr(path_bin.data, '\0', path_bin.size) != NULL) {
        return make_error_atom(env, "einval");
    }

    char path[4096];
    memcpy(path, path_bin.data, path_bin.size);
    path[path_bin.size] = '\0';

    int fd = open(path, O_RDWR | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) {
        return make_error_errno(env, errno);
    }

    int universal_ok = 0;
    int atomic_ok = 0;

    if (req_universal) {
        struct drm_set_client_cap cap = {DRM_CLIENT_CAP_UNIVERSAL_PLANES, 1};
        if (drm_ioctl(fd, DRM_IOCTL_SET_CLIENT_CAP, &cap) == 0) {
            universal_ok = 1;
        }
    }
    if (req_atomic) {
        struct drm_set_client_cap cap = {DRM_CLIENT_CAP_ATOMIC, 1};
        if (drm_ioctl(fd, DRM_IOCTL_SET_CLIENT_CAP, &cap) == 0) {
            atomic_ok = 1;
        }
    }

    struct drm_version ver;
    memset(&ver, 0, sizeof(ver));
    if (drm_ioctl(fd, DRM_IOCTL_VERSION, &ver) != 0) {
        int err = errno;
        close(fd);
        return make_error_errno(env, err);
    }

    size_t name_cap = ver.name_len > 4096 ? 4096 : ver.name_len;
    size_t date_cap = ver.date_len > 4096 ? 4096 : ver.date_len;
    size_t desc_cap = ver.desc_len > 4096 ? 4096 : ver.desc_len;

    char *v_name = name_cap ? (char *)calloc(1, name_cap + 1) : NULL;
    char *v_date = date_cap ? (char *)calloc(1, date_cap + 1) : NULL;
    char *v_desc = desc_cap ? (char *)calloc(1, desc_cap + 1) : NULL;

    if ((name_cap && !v_name) || (date_cap && !v_date) || (desc_cap && !v_desc)) {
        free(v_name);
        free(v_date);
        free(v_desc);
        close(fd);
        return make_error_atom(env, "enomem");
    }

    ver.name_len = name_cap;
    ver.date_len = date_cap;
    ver.desc_len = desc_cap;
    ver.name = v_name;
    ver.date = v_date;
    ver.desc = v_desc;
    if (drm_ioctl(fd, DRM_IOCTL_VERSION, &ver) != 0) {
        int err = errno;
        free(v_name);
        free(v_date);
        free(v_desc);
        close(fd);
        return make_error_errno(env, err);
    }

    phosphor_dev_t *dev = enif_alloc_resource(DEV_RES_TYPE, sizeof(phosphor_dev_t));
    if (!dev) {
        free(v_name);
        free(v_date);
        free(v_desc);
        close(fd);
        return make_error_atom(env, "enomem");
    }
    memset(dev, 0, sizeof(*dev));
    dev->fd = -1;
    dev->lock = enif_mutex_create("phosphor_dev");
    if (!dev->lock) {
        enif_release_resource(dev);
        free(v_name);
        free(v_date);
        free(v_desc);
        close(fd);
        return make_error_atom(env, "enomem");
    }
    dev->fd = fd;

    size_t name_len = ver.name_len < name_cap ? ver.name_len : name_cap;
    size_t date_len = ver.date_len < date_cap ? ver.date_len : date_cap;
    size_t desc_len = ver.desc_len < desc_cap ? ver.desc_len : desc_cap;

    ERL_NIF_TERM keys[8] = {
        enif_make_atom(env, "name"),
        enif_make_atom(env, "date"),
        enif_make_atom(env, "desc"),
        enif_make_atom(env, "major"),
        enif_make_atom(env, "minor"),
        enif_make_atom(env, "patchlevel"),
        enif_make_atom(env, "universal_planes"),
        enif_make_atom(env, "atomic")
    };
    ERL_NIF_TERM vals[8] = {
        make_binary_from_str(env, v_name, name_len),
        make_binary_from_str(env, v_date, date_len),
        make_binary_from_str(env, v_desc, desc_len),
        enif_make_int(env, ver.version_major),
        enif_make_int(env, ver.version_minor),
        enif_make_int(env, ver.version_patchlevel),
        universal_ok ? ATOM_TRUE : ATOM_FALSE,
        atomic_ok ? ATOM_TRUE : ATOM_FALSE
    };

    free(v_name);
    free(v_date);
    free(v_desc);

    ERL_NIF_TERM info_map;
    enif_make_map_from_arrays(env, keys, vals, 8, &info_map);

    ERL_NIF_TERM dev_term = enif_make_resource(env, dev);
    enif_release_resource(dev);

    return enif_make_tuple2(env, ATOM_OK, enif_make_tuple2(env, dev_term, info_map));
}

static ERL_NIF_TERM nif_device_close(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_dev_t *dev;
    if (argc != 1 || !enif_get_resource(env, argv[0], DEV_RES_TYPE, (void **)&dev)) {
        return enif_make_badarg(env);
    }

    int fd_to_stop = -1;
    int was_ever_selected = 0;
    int close_now = 0;
    int had_monitor = 0;
    ErlNifMonitor mon_copy;

    enif_mutex_lock(dev->lock);
    if (!dev->closed && dev->fd >= 0) {
        dev->closed = 1;
        fd_to_stop = dev->fd;
        was_ever_selected = dev->ever_selected;
        if (dev->has_monitor) {
            had_monitor = 1;
            mon_copy = dev->select_mon;
            dev->has_monitor = 0;
        }
        if (!was_ever_selected && dev->active_ops == 0) {
            dev->fd = -1;
            close_now = 1;
        }
    }
    enif_mutex_unlock(dev->lock);

    if (had_monitor) {
        enif_demonitor_process(env, dev, &mon_copy);
    }

    if (fd_to_stop >= 0) {
        if (was_ever_selected) {
            int sret = enif_select(env, (ErlNifEvent)fd_to_stop, ERL_NIF_SELECT_STOP, dev, NULL, ATOM_OK);
            if (sret < 0 || !(sret & (ERL_NIF_SELECT_STOP_CALLED | ERL_NIF_SELECT_STOP_SCHEDULED))) {
                int fallback_fd = -1;
                enif_mutex_lock(dev->lock);
                dev->selected = 0;
                dev->ever_selected = 0;
                if (dev->active_ops == 0 && dev->fd == fd_to_stop) {
                    fallback_fd = dev->fd;
                    dev->fd = -1;
                }
                enif_mutex_unlock(dev->lock);
                if (fallback_fd >= 0) {
                    close(fallback_fd);
                }
            }
        } else if (close_now) {
            close(fd_to_stop);
        }
    }
    return ATOM_OK;
}

static ERL_NIF_TERM nif_device_set_master(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_dev_t *dev;
    int fd;
    if (argc != 1 || !enif_get_resource(env, argv[0], DEV_RES_TYPE, (void **)&dev)) {
        return enif_make_badarg(env);
    }
    if (!acquire_fd(dev, &fd)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
    int ret = drm_ioctl(fd, DRM_IOCTL_SET_MASTER, NULL);
    int err = errno;
    release_fd(dev);
    if (ret != 0) {
        return make_error_errno(env, err);
    }
    return ATOM_OK;
}

static ERL_NIF_TERM nif_device_drop_master(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_dev_t *dev;
    int fd;
    if (argc != 1 || !enif_get_resource(env, argv[0], DEV_RES_TYPE, (void **)&dev)) {
        return enif_make_badarg(env);
    }
    if (!acquire_fd(dev, &fd)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
    int ret = drm_ioctl(fd, DRM_IOCTL_DROP_MASTER, NULL);
    int err = errno;
    release_fd(dev);
    if (ret != 0) {
        return make_error_errno(env, err);
    }
    return ATOM_OK;
}

static ERL_NIF_TERM nif_device_get_cap(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_dev_t *dev;
    ErlNifUInt64 cap_id;
    int fd;
    if (argc != 2 ||
        !enif_get_resource(env, argv[0], DEV_RES_TYPE, (void **)&dev) ||
        !enif_get_uint64(env, argv[1], &cap_id)) {
        return enif_make_badarg(env);
    }
    if (!acquire_fd(dev, &fd)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    struct drm_get_cap gc;
    memset(&gc, 0, sizeof(gc));
    gc.capability = cap_id;
    int ret = drm_ioctl(fd, DRM_IOCTL_GET_CAP, &gc);
    int err = errno;
    release_fd(dev);
    if (ret != 0) {
        return make_error_errno(env, err);
    }
    return enif_make_tuple2(env, ATOM_OK, enif_make_uint64(env, gc.value));
}

static ERL_NIF_TERM nif_device_get_resources(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_dev_t *dev;
    int fd;
    if (argc != 1 || !enif_get_resource(env, argv[0], DEV_RES_TYPE, (void **)&dev)) {
        return enif_make_badarg(env);
    }
    if (!acquire_fd(dev, &fd)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    struct drm_mode_card_res res;
    uint32_t *fbs = NULL, *crtcs = NULL, *conns = NULL, *encs = NULL;
    uint32_t alloc_fbs = 0, alloc_crtcs = 0, alloc_conns = 0, alloc_encs = 0;

    for (int attempt = 0; attempt < PHOSPHOR_MAX_RETRY; attempt++) {
        memset(&res, 0, sizeof(res));
        if (drm_ioctl(fd, DRM_IOCTL_MODE_GETRESOURCES, &res) != 0) {
            int err = errno;
            release_fd(dev);
            return make_error_errno(env, err);
        }

        alloc_fbs = res.count_fbs;
        alloc_crtcs = res.count_crtcs;
        alloc_conns = res.count_connectors;
        alloc_encs = res.count_encoders;

        fbs = alloc_fbs ? (uint32_t *)calloc(alloc_fbs, sizeof(uint32_t)) : NULL;
        crtcs = alloc_crtcs ? (uint32_t *)calloc(alloc_crtcs, sizeof(uint32_t)) : NULL;
        conns = alloc_conns ? (uint32_t *)calloc(alloc_conns, sizeof(uint32_t)) : NULL;
        encs = alloc_encs ? (uint32_t *)calloc(alloc_encs, sizeof(uint32_t)) : NULL;

        if ((alloc_fbs && !fbs) || (alloc_crtcs && !crtcs) ||
            (alloc_conns && !conns) || (alloc_encs && !encs)) {
            free(fbs);
            free(crtcs);
            free(conns);
            free(encs);
            release_fd(dev);
            return make_error_atom(env, "enomem");
        }

        res.fb_id_ptr = (uint64_t)(uintptr_t)fbs;
        res.crtc_id_ptr = (uint64_t)(uintptr_t)crtcs;
        res.connector_id_ptr = (uint64_t)(uintptr_t)conns;
        res.encoder_id_ptr = (uint64_t)(uintptr_t)encs;

        if (drm_ioctl(fd, DRM_IOCTL_MODE_GETRESOURCES, &res) != 0) {
            int err = errno;
            free(fbs);
            free(crtcs);
            free(conns);
            free(encs);
            release_fd(dev);
            return make_error_errno(env, err);
        }

        if (res.count_fbs <= alloc_fbs &&
            res.count_crtcs <= alloc_crtcs &&
            res.count_connectors <= alloc_conns &&
            res.count_encoders <= alloc_encs) {
            break;
        }

        free(fbs); fbs = NULL;
        free(crtcs); crtcs = NULL;
        free(conns); conns = NULL;
        free(encs); encs = NULL;

        if (attempt == PHOSPHOR_MAX_RETRY - 1) {
            release_fd(dev);
            return make_error_errno(env, EAGAIN);
        }
    }

    release_fd(dev);

    ERL_NIF_TERM keys[8] = {
        enif_make_atom(env, "fb_ids"),
        enif_make_atom(env, "crtc_ids"),
        enif_make_atom(env, "connector_ids"),
        enif_make_atom(env, "encoder_ids"),
        enif_make_atom(env, "min_width"),
        enif_make_atom(env, "max_width"),
        enif_make_atom(env, "min_height"),
        enif_make_atom(env, "max_height")
    };
    ERL_NIF_TERM vals[8] = {
        make_u32_list(env, fbs, min_u32(res.count_fbs, alloc_fbs)),
        make_u32_list(env, crtcs, min_u32(res.count_crtcs, alloc_crtcs)),
        make_u32_list(env, conns, min_u32(res.count_connectors, alloc_conns)),
        make_u32_list(env, encs, min_u32(res.count_encoders, alloc_encs)),
        enif_make_uint(env, res.min_width),
        enif_make_uint(env, res.max_width),
        enif_make_uint(env, res.min_height),
        enif_make_uint(env, res.max_height)
    };

    free(fbs);
    free(crtcs);
    free(conns);
    free(encs);

    ERL_NIF_TERM map;
    enif_make_map_from_arrays(env, keys, vals, 8, &map);
    return enif_make_tuple2(env, ATOM_OK, map);
}

static ERL_NIF_TERM nif_device_get_connector(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_dev_t *dev;
    unsigned int conn_id;
    int probe = 1;
    int fd;
    if (argc != 3 ||
        !enif_get_resource(env, argv[0], DEV_RES_TYPE, (void **)&dev) ||
        !enif_get_uint(env, argv[1], &conn_id) ||
        !get_bool_arg(env, argv[2], &probe)) {
        return enif_make_badarg(env);
    }
    if (!acquire_fd(dev, &fd)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    struct drm_mode_get_connector conn;
    struct drm_mode_modeinfo dummy_mode;
    uint32_t *props = NULL, *encs = NULL;
    uint64_t *prop_vals = NULL;
    struct drm_mode_modeinfo *modes = NULL;
    uint32_t alloc_props = 0, alloc_modes = 0, alloc_encs = 0;

    for (int attempt = 0; attempt < PHOSPHOR_MAX_RETRY; attempt++) {
        memset(&conn, 0, sizeof(conn));
        memset(&dummy_mode, 0, sizeof(dummy_mode));
        conn.connector_id = conn_id;
        if (!probe) {
            conn.count_modes = 1;
            conn.modes_ptr = (uint64_t)(uintptr_t)&dummy_mode;
        }

        if (drm_ioctl(fd, DRM_IOCTL_MODE_GETCONNECTOR, &conn) != 0) {
            int err = errno;
            release_fd(dev);
            return make_error_errno(env, err);
        }

        alloc_props = conn.count_props;
        alloc_modes = conn.count_modes;
        alloc_encs = conn.count_encoders;

        props = alloc_props ? (uint32_t *)calloc(alloc_props, sizeof(uint32_t)) : NULL;
        prop_vals = alloc_props ? (uint64_t *)calloc(alloc_props, sizeof(uint64_t)) : NULL;
        modes = alloc_modes ? (struct drm_mode_modeinfo *)calloc(alloc_modes, sizeof(struct drm_mode_modeinfo)) : NULL;
        encs = alloc_encs ? (uint32_t *)calloc(alloc_encs, sizeof(uint32_t)) : NULL;

        if ((alloc_props && (!props || !prop_vals)) ||
            (alloc_modes && !modes) ||
            (alloc_encs && !encs)) {
            free(props);
            free(prop_vals);
            free(modes);
            free(encs);
            release_fd(dev);
            return make_error_atom(env, "enomem");
        }

        conn.props_ptr = (uint64_t)(uintptr_t)props;
        conn.prop_values_ptr = (uint64_t)(uintptr_t)prop_vals;
        conn.encoders_ptr = (uint64_t)(uintptr_t)encs;

        if (!probe && alloc_modes == 0) {
            /* Keep non-zero dummy_mode so kernel skips fill_modes() when probe == false */
            conn.count_modes = 1;
            conn.modes_ptr = (uint64_t)(uintptr_t)&dummy_mode;
        } else {
            conn.modes_ptr = (uint64_t)(uintptr_t)modes;
        }

        if (drm_ioctl(fd, DRM_IOCTL_MODE_GETCONNECTOR, &conn) != 0) {
            int err = errno;
            free(props);
            free(prop_vals);
            free(modes);
            free(encs);
            release_fd(dev);
            return make_error_errno(env, err);
        }

        int modes_ok = (!probe && alloc_modes == 0)
                           ? (conn.count_modes == 0)
                           : (conn.count_modes <= alloc_modes);

        if (conn.count_props <= alloc_props &&
            conn.count_encoders <= alloc_encs &&
            modes_ok) {
            break;
        }

        free(props); props = NULL;
        free(prop_vals); prop_vals = NULL;
        free(modes); modes = NULL;
        free(encs); encs = NULL;

        if (attempt == PHOSPHOR_MAX_RETRY - 1) {
            release_fd(dev);
            return make_error_errno(env, EAGAIN);
        }
    }

    release_fd(dev);

    uint32_t safe_modes = modes ? min_u32(conn.count_modes, alloc_modes) : 0;
    uint32_t safe_props = (props && prop_vals) ? min_u32(conn.count_props, alloc_props) : 0;
    uint32_t safe_encs = encs ? min_u32(conn.count_encoders, alloc_encs) : 0;

    ERL_NIF_TERM mode_list = enif_make_list(env, 0);
    for (uint32_t i = safe_modes; i > 0; i--) {
        ERL_NIF_TERM mb = make_binary_from_bytes(env, &modes[i - 1], sizeof(struct drm_mode_modeinfo));
        mode_list = enif_make_list_cell(env, mb, mode_list);
    }

    ERL_NIF_TERM prop_list = enif_make_list(env, 0);
    for (uint32_t i = safe_props; i > 0; i--) {
        ERL_NIF_TERM pair = enif_make_tuple2(env, enif_make_uint(env, props[i - 1]), enif_make_uint64(env, prop_vals[i - 1]));
        prop_list = enif_make_list_cell(env, pair, prop_list);
    }

    ERL_NIF_TERM keys[11] = {
        enif_make_atom(env, "id"),
        enif_make_atom(env, "encoder_id"),
        enif_make_atom(env, "connector_type"),
        enif_make_atom(env, "connector_type_id"),
        enif_make_atom(env, "connection"),
        enif_make_atom(env, "mm_width"),
        enif_make_atom(env, "mm_height"),
        enif_make_atom(env, "subpixel"),
        enif_make_atom(env, "modes"),
        enif_make_atom(env, "props"),
        enif_make_atom(env, "encoder_ids")
    };
    ERL_NIF_TERM vals[11] = {
        enif_make_uint(env, conn.connector_id),
        enif_make_uint(env, conn.encoder_id),
        enif_make_uint(env, conn.connector_type),
        enif_make_uint(env, conn.connector_type_id),
        enif_make_uint(env, conn.connection),
        enif_make_uint(env, conn.mm_width),
        enif_make_uint(env, conn.mm_height),
        enif_make_uint(env, conn.subpixel),
        mode_list,
        prop_list,
        make_u32_list(env, encs, safe_encs)
    };

    free(props);
    free(prop_vals);
    free(modes);
    free(encs);

    ERL_NIF_TERM map;
    enif_make_map_from_arrays(env, keys, vals, 11, &map);
    return enif_make_tuple2(env, ATOM_OK, map);
}

static ERL_NIF_TERM nif_device_get_encoder(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_dev_t *dev;
    unsigned int enc_id;
    int fd;
    if (argc != 2 ||
        !enif_get_resource(env, argv[0], DEV_RES_TYPE, (void **)&dev) ||
        !enif_get_uint(env, argv[1], &enc_id)) {
        return enif_make_badarg(env);
    }
    if (!acquire_fd(dev, &fd)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    struct drm_mode_get_encoder enc;
    memset(&enc, 0, sizeof(enc));
    enc.encoder_id = enc_id;
    int ret = drm_ioctl(fd, DRM_IOCTL_MODE_GETENCODER, &enc);
    int err = errno;
    release_fd(dev);
    if (ret != 0) {
        return make_error_errno(env, err);
    }

    ERL_NIF_TERM keys[5] = {
        enif_make_atom(env, "id"),
        enif_make_atom(env, "encoder_type"),
        enif_make_atom(env, "crtc_id"),
        enif_make_atom(env, "possible_crtcs"),
        enif_make_atom(env, "possible_clones")
    };
    ERL_NIF_TERM vals[5] = {
        enif_make_uint(env, enc.encoder_id),
        enif_make_uint(env, enc.encoder_type),
        enif_make_uint(env, enc.crtc_id),
        enif_make_uint(env, enc.possible_crtcs),
        enif_make_uint(env, enc.possible_clones)
    };
    ERL_NIF_TERM map;
    enif_make_map_from_arrays(env, keys, vals, 5, &map);
    return enif_make_tuple2(env, ATOM_OK, map);
}

static ERL_NIF_TERM nif_device_get_crtc(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_dev_t *dev;
    unsigned int crtc_id;
    int fd;
    if (argc != 2 ||
        !enif_get_resource(env, argv[0], DEV_RES_TYPE, (void **)&dev) ||
        !enif_get_uint(env, argv[1], &crtc_id)) {
        return enif_make_badarg(env);
    }
    if (!acquire_fd(dev, &fd)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    struct drm_mode_crtc crtc;
    memset(&crtc, 0, sizeof(crtc));
    crtc.crtc_id = crtc_id;
    int ret = drm_ioctl(fd, DRM_IOCTL_MODE_GETCRTC, &crtc);
    int err = errno;
    release_fd(dev);
    if (ret != 0) {
        return make_error_errno(env, err);
    }

    ERL_NIF_TERM keys[7] = {
        enif_make_atom(env, "id"),
        enif_make_atom(env, "fb_id"),
        enif_make_atom(env, "x"),
        enif_make_atom(env, "y"),
        enif_make_atom(env, "gamma_size"),
        enif_make_atom(env, "mode_valid"),
        enif_make_atom(env, "mode")
    };
    ERL_NIF_TERM vals[7] = {
        enif_make_uint(env, crtc.crtc_id),
        enif_make_uint(env, crtc.fb_id),
        enif_make_uint(env, crtc.x),
        enif_make_uint(env, crtc.y),
        enif_make_uint(env, crtc.gamma_size),
        crtc.mode_valid ? ATOM_TRUE : ATOM_FALSE,
        make_binary_from_bytes(env, &crtc.mode, sizeof(struct drm_mode_modeinfo))
    };
    ERL_NIF_TERM map;
    enif_make_map_from_arrays(env, keys, vals, 7, &map);
    return enif_make_tuple2(env, ATOM_OK, map);
}

static ERL_NIF_TERM nif_device_get_plane_resources(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_dev_t *dev;
    int fd;
    if (argc != 1 || !enif_get_resource(env, argv[0], DEV_RES_TYPE, (void **)&dev)) {
        return enif_make_badarg(env);
    }
    if (!acquire_fd(dev, &fd)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    struct drm_mode_get_plane_res pres;
    uint32_t *planes = NULL;
    uint32_t alloc_planes = 0;

    for (int attempt = 0; attempt < PHOSPHOR_MAX_RETRY; attempt++) {
        memset(&pres, 0, sizeof(pres));
        if (drm_ioctl(fd, DRM_IOCTL_MODE_GETPLANERESOURCES, &pres) != 0) {
            int err = errno;
            release_fd(dev);
            return make_error_errno(env, err);
        }

        alloc_planes = pres.count_planes;
        planes = alloc_planes ? (uint32_t *)calloc(alloc_planes, sizeof(uint32_t)) : NULL;
        if (alloc_planes && !planes) {
            release_fd(dev);
            return make_error_atom(env, "enomem");
        }

        pres.plane_id_ptr = (uint64_t)(uintptr_t)planes;
        if (drm_ioctl(fd, DRM_IOCTL_MODE_GETPLANERESOURCES, &pres) != 0) {
            int err = errno;
            free(planes);
            release_fd(dev);
            return make_error_errno(env, err);
        }

        if (pres.count_planes <= alloc_planes) {
            break;
        }
        free(planes);
        planes = NULL;
        if (attempt == PHOSPHOR_MAX_RETRY - 1) {
            release_fd(dev);
            return make_error_errno(env, EAGAIN);
        }
    }

    release_fd(dev);

    ERL_NIF_TERM list = make_u32_list(env, planes, min_u32(pres.count_planes, alloc_planes));
    free(planes);
    return enif_make_tuple2(env, ATOM_OK, list);
}

static ERL_NIF_TERM nif_device_get_plane(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_dev_t *dev;
    unsigned int plane_id;
    int fd;
    if (argc != 2 ||
        !enif_get_resource(env, argv[0], DEV_RES_TYPE, (void **)&dev) ||
        !enif_get_uint(env, argv[1], &plane_id)) {
        return enif_make_badarg(env);
    }
    if (!acquire_fd(dev, &fd)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    struct drm_mode_get_plane pl;
    uint32_t *formats = NULL;
    uint32_t alloc_formats = 0;

    for (int attempt = 0; attempt < PHOSPHOR_MAX_RETRY; attempt++) {
        memset(&pl, 0, sizeof(pl));
        pl.plane_id = plane_id;
        if (drm_ioctl(fd, DRM_IOCTL_MODE_GETPLANE, &pl) != 0) {
            int err = errno;
            release_fd(dev);
            return make_error_errno(env, err);
        }

        alloc_formats = pl.count_format_types;
        formats = alloc_formats ? (uint32_t *)calloc(alloc_formats, sizeof(uint32_t)) : NULL;
        if (alloc_formats && !formats) {
            release_fd(dev);
            return make_error_atom(env, "enomem");
        }

        pl.format_type_ptr = (uint64_t)(uintptr_t)formats;
        if (drm_ioctl(fd, DRM_IOCTL_MODE_GETPLANE, &pl) != 0) {
            int err = errno;
            free(formats);
            release_fd(dev);
            return make_error_errno(env, err);
        }

        if (pl.count_format_types <= alloc_formats) {
            break;
        }
        free(formats);
        formats = NULL;
        if (attempt == PHOSPHOR_MAX_RETRY - 1) {
            release_fd(dev);
            return make_error_errno(env, EAGAIN);
        }
    }

    release_fd(dev);

    ERL_NIF_TERM keys[6] = {
        enif_make_atom(env, "id"),
        enif_make_atom(env, "crtc_id"),
        enif_make_atom(env, "fb_id"),
        enif_make_atom(env, "possible_crtcs"),
        enif_make_atom(env, "gamma_size"),
        enif_make_atom(env, "formats")
    };
    ERL_NIF_TERM vals[6] = {
        enif_make_uint(env, pl.plane_id),
        enif_make_uint(env, pl.crtc_id),
        enif_make_uint(env, pl.fb_id),
        enif_make_uint(env, pl.possible_crtcs),
        enif_make_uint(env, pl.gamma_size),
        make_u32_list(env, formats, min_u32(pl.count_format_types, alloc_formats))
    };

    free(formats);
    ERL_NIF_TERM map;
    enif_make_map_from_arrays(env, keys, vals, 6, &map);
    return enif_make_tuple2(env, ATOM_OK, map);
}

static ERL_NIF_TERM nif_device_get_object_properties(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_dev_t *dev;
    unsigned int obj_id;
    unsigned int obj_type;
    int fd;
    if (argc != 3 ||
        !enif_get_resource(env, argv[0], DEV_RES_TYPE, (void **)&dev) ||
        !enif_get_uint(env, argv[1], &obj_id) ||
        !enif_get_uint(env, argv[2], &obj_type)) {
        return enif_make_badarg(env);
    }
    if (!acquire_fd(dev, &fd)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    struct drm_mode_obj_get_properties op;
    uint32_t *props = NULL;
    uint64_t *vals = NULL;
    uint32_t alloc_props = 0;

    for (int attempt = 0; attempt < PHOSPHOR_MAX_RETRY; attempt++) {
        memset(&op, 0, sizeof(op));
        op.obj_id = obj_id;
        op.obj_type = obj_type;
        if (drm_ioctl(fd, DRM_IOCTL_MODE_OBJ_GETPROPERTIES, &op) != 0) {
            int err = errno;
            release_fd(dev);
            return make_error_errno(env, err);
        }

        alloc_props = op.count_props;
        props = alloc_props ? (uint32_t *)calloc(alloc_props, sizeof(uint32_t)) : NULL;
        vals = alloc_props ? (uint64_t *)calloc(alloc_props, sizeof(uint64_t)) : NULL;
        if (alloc_props && (!props || !vals)) {
            free(props);
            free(vals);
            release_fd(dev);
            return make_error_atom(env, "enomem");
        }

        op.props_ptr = (uint64_t)(uintptr_t)props;
        op.prop_values_ptr = (uint64_t)(uintptr_t)vals;

        if (drm_ioctl(fd, DRM_IOCTL_MODE_OBJ_GETPROPERTIES, &op) != 0) {
            int err = errno;
            free(props);
            free(vals);
            release_fd(dev);
            return make_error_errno(env, err);
        }

        if (op.count_props <= alloc_props) {
            break;
        }
        free(props); props = NULL;
        free(vals); vals = NULL;
        if (attempt == PHOSPHOR_MAX_RETRY - 1) {
            release_fd(dev);
            return make_error_errno(env, EAGAIN);
        }
    }

    release_fd(dev);

    uint32_t safe_props = (props && vals) ? min_u32(op.count_props, alloc_props) : 0;
    ERL_NIF_TERM list = enif_make_list(env, 0);
    for (uint32_t i = safe_props; i > 0; i--) {
        ERL_NIF_TERM pair = enif_make_tuple2(env, enif_make_uint(env, props[i - 1]), enif_make_uint64(env, vals[i - 1]));
        list = enif_make_list_cell(env, pair, list);
    }

    free(props);
    free(vals);
    return enif_make_tuple2(env, ATOM_OK, list);
}

static ERL_NIF_TERM nif_device_get_property(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_dev_t *dev;
    unsigned int prop_id;
    int fd;
    if (argc != 2 ||
        !enif_get_resource(env, argv[0], DEV_RES_TYPE, (void **)&dev) ||
        !enif_get_uint(env, argv[1], &prop_id)) {
        return enif_make_badarg(env);
    }
    if (!acquire_fd(dev, &fd)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    struct drm_mode_get_property prop;
    uint64_t *values = NULL;
    struct drm_mode_property_enum *enums = NULL;
    uint32_t alloc_values = 0, alloc_enums = 0;

    for (int attempt = 0; attempt < PHOSPHOR_MAX_RETRY; attempt++) {
        memset(&prop, 0, sizeof(prop));
        prop.prop_id = prop_id;
        if (drm_ioctl(fd, DRM_IOCTL_MODE_GETPROPERTY, &prop) != 0) {
            int err = errno;
            release_fd(dev);
            return make_error_errno(env, err);
        }

        int want_enums = (prop.flags & (DRM_MODE_PROP_ENUM | DRM_MODE_PROP_BITMASK)) != 0;
        alloc_values = prop.count_values;
        alloc_enums = want_enums ? prop.count_enum_blobs : 0;

        values = alloc_values ? (uint64_t *)calloc(alloc_values, sizeof(uint64_t)) : NULL;
        enums = alloc_enums ? (struct drm_mode_property_enum *)calloc(alloc_enums, sizeof(struct drm_mode_property_enum)) : NULL;
        if ((alloc_values && !values) || (alloc_enums && !enums)) {
            free(values);
            free(enums);
            release_fd(dev);
            return make_error_atom(env, "enomem");
        }

        prop.values_ptr = (uint64_t)(uintptr_t)values;
        if (want_enums) {
            prop.enum_blob_ptr = (uint64_t)(uintptr_t)enums;
        } else {
            prop.count_enum_blobs = 0;
        }

        if (drm_ioctl(fd, DRM_IOCTL_MODE_GETPROPERTY, &prop) != 0) {
            int err = errno;
            free(values);
            free(enums);
            release_fd(dev);
            return make_error_errno(env, err);
        }

        if (prop.count_values <= alloc_values &&
            (!want_enums || prop.count_enum_blobs <= alloc_enums)) {
            break;
        }
        free(values); values = NULL;
        free(enums); enums = NULL;
        if (attempt == PHOSPHOR_MAX_RETRY - 1) {
            release_fd(dev);
            return make_error_errno(env, EAGAIN);
        }
    }

    release_fd(dev);

    uint32_t safe_vals = values ? min_u32(prop.count_values, alloc_values) : 0;
    uint32_t safe_enums = enums ? min_u32(prop.count_enum_blobs, alloc_enums) : 0;

    ERL_NIF_TERM enum_list = enif_make_list(env, 0);
    if (enums && (prop.flags & (DRM_MODE_PROP_ENUM | DRM_MODE_PROP_BITMASK))) {
        for (uint32_t i = safe_enums; i > 0; i--) {
            ERL_NIF_TERM ename = make_binary_from_str(env, enums[i - 1].name, DRM_PROP_NAME_LEN);
            ERL_NIF_TERM pair = enif_make_tuple2(env, ename, enif_make_uint64(env, enums[i - 1].value));
            enum_list = enif_make_list_cell(env, pair, enum_list);
        }
    }

    ERL_NIF_TERM keys[5] = {
        enif_make_atom(env, "id"),
        enif_make_atom(env, "flags"),
        enif_make_atom(env, "name"),
        enif_make_atom(env, "values"),
        enif_make_atom(env, "enums")
    };
    ERL_NIF_TERM vals[5] = {
        enif_make_uint(env, prop.prop_id),
        enif_make_uint(env, prop.flags),
        make_binary_from_str(env, prop.name, DRM_PROP_NAME_LEN),
        make_u64_list(env, values, safe_vals),
        enum_list
    };

    free(values);
    free(enums);

    ERL_NIF_TERM map;
    enif_make_map_from_arrays(env, keys, vals, 5, &map);
    return enif_make_tuple2(env, ATOM_OK, map);
}

static ERL_NIF_TERM nif_device_get_blob(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_dev_t *dev;
    unsigned int blob_id;
    int fd;
    if (argc != 2 ||
        !enif_get_resource(env, argv[0], DEV_RES_TYPE, (void **)&dev) ||
        !enif_get_uint(env, argv[1], &blob_id)) {
        return enif_make_badarg(env);
    }
    if (!acquire_fd(dev, &fd)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    for (int attempt = 0; attempt < PHOSPHOR_MAX_RETRY; attempt++) {
        struct drm_mode_get_blob blob;
        memset(&blob, 0, sizeof(blob));
        blob.blob_id = blob_id;
        if (drm_ioctl(fd, DRM_IOCTL_MODE_GETPROPBLOB, &blob) != 0) {
            int err = errno;
            release_fd(dev);
            return make_error_errno(env, err);
        }

        uint32_t orig_len = blob.length;
        if (orig_len == 0) {
            release_fd(dev);
            ERL_NIF_TERM empty_bin;
            enif_make_new_binary(env, 0, &empty_bin);
            return enif_make_tuple2(env, ATOM_OK, empty_bin);
        }

        uint8_t *tmp = (uint8_t *)calloc(1, orig_len);
        if (!tmp) {
            release_fd(dev);
            return make_error_atom(env, "enomem");
        }
        blob.data = (uint64_t)(uintptr_t)tmp;
        if (drm_ioctl(fd, DRM_IOCTL_MODE_GETPROPBLOB, &blob) != 0) {
            int err = errno;
            free(tmp);
            release_fd(dev);
            return make_error_errno(env, err);
        }

        if (blob.length == orig_len) {
            release_fd(dev);
            ERL_NIF_TERM bin = make_binary_from_bytes(env, tmp, orig_len);
            free(tmp);
            return enif_make_tuple2(env, ATOM_OK, bin);
        }
        free(tmp);
    }

    release_fd(dev);
    return make_error_errno(env, EAGAIN);
}

static ERL_NIF_TERM nif_device_create_blob(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_dev_t *dev;
    ErlNifBinary data;
    int fd;
    if (argc != 2 ||
        !enif_get_resource(env, argv[0], DEV_RES_TYPE, (void **)&dev) ||
        !enif_inspect_iolist_as_binary(env, argv[1], &data)) {
        return enif_make_badarg(env);
    }
    if (data.size == 0 || data.size > UINT32_MAX) {
        return make_error_atom(env, "einval");
    }
    if (!acquire_fd(dev, &fd)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    struct drm_mode_create_blob cb;
    memset(&cb, 0, sizeof(cb));
    cb.data = (uint64_t)(uintptr_t)data.data;
    cb.length = (uint32_t)data.size;
    int ret = drm_ioctl(fd, DRM_IOCTL_MODE_CREATEPROPBLOB, &cb);
    int err = errno;
    release_fd(dev);
    if (ret != 0) {
        return make_error_errno(env, err);
    }
    return enif_make_tuple2(env, ATOM_OK, enif_make_uint(env, cb.blob_id));
}

static ERL_NIF_TERM nif_device_destroy_blob(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_dev_t *dev;
    unsigned int blob_id;
    int fd;
    if (argc != 2 ||
        !enif_get_resource(env, argv[0], DEV_RES_TYPE, (void **)&dev) ||
        !enif_get_uint(env, argv[1], &blob_id)) {
        return enif_make_badarg(env);
    }
    if (!acquire_fd(dev, &fd)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    struct drm_mode_destroy_blob db;
    memset(&db, 0, sizeof(db));
    db.blob_id = blob_id;
    int ret = drm_ioctl(fd, DRM_IOCTL_MODE_DESTROYPROPBLOB, &db);
    int err = errno;
    release_fd(dev);
    if (ret != 0) {
        return make_error_errno(env, err);
    }
    return ATOM_OK;
}

static ERL_NIF_TERM nif_device_atomic_commit(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_dev_t *dev;
    unsigned int flags;
    ErlNifUInt64 user_data;
    int fd;
    unsigned int count_objs;

    if (argc != 4 ||
        !enif_get_resource(env, argv[0], DEV_RES_TYPE, (void **)&dev) ||
        !enif_get_list_length(env, argv[1], &count_objs) ||
        !enif_get_uint(env, argv[2], &flags) ||
        !enif_get_uint64(env, argv[3], &user_data)) {
        return enif_make_badarg(env);
    }
    if (count_objs > PHOSPHOR_MAX_ATOMIC_OBJS) {
        return make_error_atom(env, "einval");
    }

    /* First pass: validate structure and overflow-safe total prop count */
    uint32_t total_props = 0;
    ERL_NIF_TERM cur = argv[1];
    ERL_NIF_TERM head, tail;
    while (enif_get_list_cell(env, cur, &head, &tail)) {
        int arity;
        const ERL_NIF_TERM *elems;
        unsigned int obj_id, nprops;
        if (!enif_get_tuple(env, head, &arity, &elems) || arity != 2 ||
            !enif_get_uint(env, elems[0], &obj_id) ||
            !enif_get_list_length(env, elems[1], &nprops)) {
            return enif_make_badarg(env);
        }
        if (nprops > PHOSPHOR_MAX_ATOMIC_PROPS - total_props) {
            return make_error_atom(env, "einval");
        }
        total_props += nprops;
        cur = tail;
    }

    if (!acquire_fd(dev, &fd)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    uint32_t *objs = count_objs ? (uint32_t *)calloc(count_objs, sizeof(uint32_t)) : NULL;
    uint32_t *count_props = count_objs ? (uint32_t *)calloc(count_objs, sizeof(uint32_t)) : NULL;
    uint32_t *props = total_props ? (uint32_t *)calloc(total_props, sizeof(uint32_t)) : NULL;
    uint64_t *prop_vals = total_props ? (uint64_t *)calloc(total_props, sizeof(uint64_t)) : NULL;

    if ((count_objs && (!objs || !count_props)) || (total_props && (!props || !prop_vals))) {
        free(objs);
        free(count_props);
        free(props);
        free(prop_vals);
        release_fd(dev);
        return make_error_atom(env, "enomem");
    }

    /* Second pass: populate arrays with strict bounds assertions */
    uint32_t oi = 0, pi = 0;
    cur = argv[1];
    while (enif_get_list_cell(env, cur, &head, &tail)) {
        int arity;
        const ERL_NIF_TERM *elems;
        unsigned int obj_id;
        if (oi >= count_objs ||
            !enif_get_tuple(env, head, &arity, &elems) || arity != 2 ||
            !enif_get_uint(env, elems[0], &obj_id)) {
            free(objs);
            free(count_props);
            free(props);
            free(prop_vals);
            release_fd(dev);
            return enif_make_badarg(env);
        }
        objs[oi] = obj_id;

        uint32_t obj_pcount = 0;
        ERL_NIF_TERM pcur = elems[1];
        ERL_NIF_TERM phead, ptail;
        while (enif_get_list_cell(env, pcur, &phead, &ptail)) {
            int parity;
            const ERL_NIF_TERM *pelems;
            unsigned int prop_id;
            ErlNifUInt64 prop_val;
            if (pi >= total_props ||
                !enif_get_tuple(env, phead, &parity, &pelems) || parity != 2 ||
                !enif_get_uint(env, pelems[0], &prop_id) ||
                !enif_get_uint64(env, pelems[1], &prop_val)) {
                free(objs);
                free(count_props);
                free(props);
                free(prop_vals);
                release_fd(dev);
                return enif_make_badarg(env);
            }
            props[pi] = prop_id;
            prop_vals[pi] = prop_val;
            pi++;
            obj_pcount++;
            pcur = ptail;
        }
        count_props[oi] = obj_pcount;
        oi++;
        cur = tail;
    }

    struct drm_mode_atomic atomic;
    memset(&atomic, 0, sizeof(atomic));
    atomic.flags = flags;
    atomic.count_objs = count_objs;
    atomic.objs_ptr = (uint64_t)(uintptr_t)objs;
    atomic.count_props_ptr = (uint64_t)(uintptr_t)count_props;
    atomic.props_ptr = (uint64_t)(uintptr_t)props;
    atomic.prop_values_ptr = (uint64_t)(uintptr_t)prop_vals;
    atomic.user_data = user_data;

    int ret = drm_ioctl(fd, DRM_IOCTL_MODE_ATOMIC, &atomic);
    int err = errno;
    release_fd(dev);

    free(objs);
    free(count_props);
    free(props);
    free(prop_vals);

    if (ret != 0) {
        return make_error_errno(env, err);
    }
    return ATOM_OK;
}

static ERL_NIF_TERM nif_device_wait_vblank(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_dev_t *dev;
    unsigned int type_flags;
    unsigned int sequence;
    int fd;
    if (argc != 3 ||
        !enif_get_resource(env, argv[0], DEV_RES_TYPE, (void **)&dev) ||
        !enif_get_uint(env, argv[1], &type_flags) ||
        !enif_get_uint(env, argv[2], &sequence)) {
        return enif_make_badarg(env);
    }
    if (!acquire_fd(dev, &fd)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    union drm_wait_vblank vbl;
    memset(&vbl, 0, sizeof(vbl));
    vbl.request.type = (enum drm_vblank_seq_type)type_flags;
    vbl.request.sequence = sequence;
    int ret = drm_ioctl(fd, DRM_IOCTL_WAIT_VBLANK, &vbl);
    int err = errno;
    release_fd(dev);
    if (ret != 0) {
        return make_error_errno(env, err);
    }

    uint64_t ts_ns = (uint64_t)vbl.reply.tval_sec * 1000000000ULL +
                     (uint64_t)vbl.reply.tval_usec * 1000ULL;

    ERL_NIF_TERM keys[2] = {
        enif_make_atom(env, "sequence"),
        enif_make_atom(env, "timestamp_ns")
    };
    ERL_NIF_TERM vals[2] = {
        enif_make_uint(env, vbl.reply.sequence),
        enif_make_uint64(env, ts_ns)
    };
    ERL_NIF_TERM map;
    enif_make_map_from_arrays(env, keys, vals, 2, &map);
    return enif_make_tuple2(env, ATOM_OK, map);
}

static ERL_NIF_TERM nif_device_select_events(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_dev_t *dev;
    if (argc != 1 || !enif_get_resource(env, argv[0], DEV_RES_TYPE, (void **)&dev)) {
        return enif_make_badarg(env);
    }

    ErlNifPid self_pid;
    if (!enif_self(env, &self_pid)) {
        return make_error_atom(env, "no_calling_process");
    }

    int had_old_mon = 0;
    ErlNifMonitor old_mon;
    int fd_to_select = -1;

    enif_mutex_lock(dev->lock);
    if (dev->closed || dev->fd < 0) {
        enif_mutex_unlock(dev->lock);
        return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
    }
    if (dev->has_monitor) {
        had_old_mon = 1;
        old_mon = dev->select_mon;
        dev->has_monitor = 0;
    }
    if (enif_monitor_process(env, dev, &self_pid, &dev->select_mon) == 0) {
        dev->has_monitor = 1;
    }
    fd_to_select = dev->fd;
    int ret = enif_select(env, (ErlNifEvent)fd_to_select, ERL_NIF_SELECT_READ, dev, NULL, ATOM_READ_TAG);
    if (ret >= 0) {
        dev->selected = 1;
        dev->ever_selected = 1;
    }
    enif_mutex_unlock(dev->lock);

    if (had_old_mon) {
        enif_demonitor_process(env, dev, &old_mon);
    }

    if (ret < 0) {
        return make_error_atom(env, "select_failed");
    }
    return ATOM_OK;
}

static ERL_NIF_TERM nif_device_cancel_select(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_dev_t *dev;
    if (argc != 1 || !enif_get_resource(env, argv[0], DEV_RES_TYPE, (void **)&dev)) {
        return enif_make_badarg(env);
    }

    int fd_to_cancel = -1;
    int had_mon = 0;
    ErlNifMonitor mon_copy;

    enif_mutex_lock(dev->lock);
    if (dev->has_monitor) {
        had_mon = 1;
        mon_copy = dev->select_mon;
        dev->has_monitor = 0;
    }
    if (!dev->closed && dev->selected && dev->fd >= 0) {
        fd_to_cancel = dev->fd;
        dev->selected = 0;
    }
    enif_mutex_unlock(dev->lock);

    if (had_mon) {
        enif_demonitor_process(env, dev, &mon_copy);
    }
    if (fd_to_cancel >= 0) {
        enif_select(env, (ErlNifEvent)fd_to_cancel, ERL_NIF_SELECT_STOP, dev, NULL, ATOM_OK);
    }
    return ATOM_OK;
}

static ERL_NIF_TERM nif_device_read_events(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_dev_t *dev;
    int fd;
    if (argc != 1 || !enif_get_resource(env, argv[0], DEV_RES_TYPE, (void **)&dev)) {
        return enif_make_badarg(env);
    }
    if (!acquire_fd(dev, &fd)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    ERL_NIF_TERM rev_list = enif_make_list(env, 0);
    uint32_t event_count = 0;

    while (event_count < PHOSPHOR_MAX_EVENTS_PER_READ) {
        uint8_t buf[4096];
        ssize_t n;
        do {
            n = read(fd, buf, sizeof(buf));
        } while (n < 0 && errno == EINTR);

        if (n < 0) {
            int err = errno;
            if (err == EAGAIN || err == EWOULDBLOCK) {
                break;
            }
            release_fd(dev);
            return make_error_errno(env, err);
        }
        if (n == 0) {
            break;
        }

        size_t off = 0;
        while (off + sizeof(struct drm_event) <= (size_t)n &&
               event_count < PHOSPHOR_MAX_EVENTS_PER_READ) {
            struct drm_event ev;
            memcpy(&ev, buf + off, sizeof(ev));
            if (ev.length < sizeof(struct drm_event) || ev.length > (size_t)n - off) {
                break;
            }
            if ((ev.type == DRM_EVENT_VBLANK || ev.type == DRM_EVENT_FLIP_COMPLETE) &&
                ev.length >= sizeof(struct drm_event_vblank)) {
                struct drm_event_vblank v;
                memcpy(&v, buf + off, sizeof(v));
                uint64_t ts_ns = (uint64_t)v.tv_sec * 1000000000ULL +
                                 (uint64_t)v.tv_usec * 1000ULL;
                ERL_NIF_TERM keys[5] = {
                    enif_make_atom(env, "type"),
                    enif_make_atom(env, "crtc_id"),
                    enif_make_atom(env, "sequence"),
                    enif_make_atom(env, "timestamp_ns"),
                    enif_make_atom(env, "user_data")
                };
                ERL_NIF_TERM vals[5] = {
                    ev.type == DRM_EVENT_FLIP_COMPLETE ? ATOM_FLIP_COMPLETE : ATOM_VBLANK,
                    enif_make_uint(env, v.crtc_id),
                    enif_make_uint(env, v.sequence),
                    enif_make_uint64(env, ts_ns),
                    enif_make_uint64(env, v.user_data)
                };
                ERL_NIF_TERM map;
                enif_make_map_from_arrays(env, keys, vals, 5, &map);
                rev_list = enif_make_list_cell(env, map, rev_list);
                event_count++;
#ifdef DRM_EVENT_CRTC_SEQUENCE
            } else if (ev.type == DRM_EVENT_CRTC_SEQUENCE &&
                       ev.length >= sizeof(struct drm_event_crtc_sequence)) {
                struct drm_event_crtc_sequence s;
                memcpy(&s, buf + off, sizeof(s));
                ERL_NIF_TERM keys[4] = {
                    enif_make_atom(env, "type"),
                    enif_make_atom(env, "sequence"),
                    enif_make_atom(env, "timestamp_ns"),
                    enif_make_atom(env, "user_data")
                };
                ERL_NIF_TERM vals[4] = {
                    ATOM_CRTC_SEQUENCE,
                    enif_make_uint64(env, s.sequence),
                    enif_make_int64(env, s.time_ns),
                    enif_make_uint64(env, s.user_data)
                };
                ERL_NIF_TERM map;
                enif_make_map_from_arrays(env, keys, vals, 4, &map);
                rev_list = enif_make_list_cell(env, map, rev_list);
                event_count++;
#endif
            } else {
                ERL_NIF_TERM keys[2] = {
                    enif_make_atom(env, "type"),
                    enif_make_atom(env, "raw_type")
                };
                ERL_NIF_TERM vals[2] = {
                    ATOM_UNKNOWN,
                    enif_make_uint(env, ev.type)
                };
                ERL_NIF_TERM map;
                enif_make_map_from_arrays(env, keys, vals, 2, &map);
                rev_list = enif_make_list_cell(env, map, rev_list);
                event_count++;
            }
            off += ev.length;
        }
    }

    release_fd(dev);

    ERL_NIF_TERM ordered;
    enif_make_reverse_list(env, rev_list, &ordered);
    return enif_make_tuple2(env, ATOM_OK, ordered);
}

/* ---------- Buffer NIFs ---------- */

static ERL_NIF_TERM nif_buffer_create_dumb(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_dev_t *dev;
    unsigned int width, height, fourcc, bpp;
    int fd;

    if (argc != 5 ||
        !enif_get_resource(env, argv[0], DEV_RES_TYPE, (void **)&dev) ||
        !enif_get_uint(env, argv[1], &width) ||
        !enif_get_uint(env, argv[2], &height) ||
        !enif_get_uint(env, argv[3], &fourcc) ||
        !enif_get_uint(env, argv[4], &bpp)) {
        return enif_make_badarg(env);
    }
    if (width == 0 || height == 0 || (bpp != 8 && bpp != 16 && bpp != 24 && bpp != 32)) {
        return make_error_atom(env, "einval");
    }
    if (!acquire_fd(dev, &fd)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    struct drm_mode_create_dumb cd;
    memset(&cd, 0, sizeof(cd));
    cd.width = width;
    cd.height = height;
    cd.bpp = bpp;
    if (drm_ioctl(fd, DRM_IOCTL_MODE_CREATE_DUMB, &cd) != 0) {
        int err = errno;
        release_fd(dev);
        return make_error_errno(env, err);
    }

    uint64_t min_row_bytes = (uint64_t)width * (uint64_t)(bpp / 8U);
    if (cd.size == 0 || cd.size > (uint64_t)SIZE_MAX ||
        (uint64_t)cd.pitch < min_row_bytes ||
        cd.pitch == 0 ||
        (uint64_t)height > cd.size / (uint64_t)cd.pitch) {
        struct drm_mode_destroy_dumb dd = {.handle = cd.handle};
        drm_ioctl(fd, DRM_IOCTL_MODE_DESTROY_DUMB, &dd);
        release_fd(dev);
        return make_error_atom(env, "erange");
    }

    struct drm_mode_fb_cmd2 fb;
    memset(&fb, 0, sizeof(fb));
    fb.width = width;
    fb.height = height;
    fb.pixel_format = fourcc;
    fb.handles[0] = cd.handle;
    fb.pitches[0] = cd.pitch;
    fb.offsets[0] = 0;
    if (drm_ioctl(fd, DRM_IOCTL_MODE_ADDFB2, &fb) != 0) {
        int err = errno;
        struct drm_mode_destroy_dumb dd = {.handle = cd.handle};
        drm_ioctl(fd, DRM_IOCTL_MODE_DESTROY_DUMB, &dd);
        release_fd(dev);
        return make_error_errno(env, err);
    }

    struct drm_mode_map_dumb md;
    memset(&md, 0, sizeof(md));
    md.handle = cd.handle;
    if (drm_ioctl(fd, DRM_IOCTL_MODE_MAP_DUMB, &md) != 0) {
        int err = errno;
        drm_ioctl(fd, DRM_IOCTL_MODE_RMFB, &fb.fb_id);
        struct drm_mode_destroy_dumb dd = {.handle = cd.handle};
        drm_ioctl(fd, DRM_IOCTL_MODE_DESTROY_DUMB, &dd);
        release_fd(dev);
        return make_error_errno(env, err);
    }

    void *map = mmap(NULL, (size_t)cd.size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, (off_t)md.offset);
    if (map == MAP_FAILED) {
        int err = errno;
        drm_ioctl(fd, DRM_IOCTL_MODE_RMFB, &fb.fb_id);
        struct drm_mode_destroy_dumb dd = {.handle = cd.handle};
        drm_ioctl(fd, DRM_IOCTL_MODE_DESTROY_DUMB, &dd);
        release_fd(dev);
        return make_error_errno(env, err);
    }
    memset(map, 0, (size_t)cd.size);

    phosphor_buf_t *buf = enif_alloc_resource(BUF_RES_TYPE, sizeof(phosphor_buf_t));
    if (!buf) {
        munmap(map, (size_t)cd.size);
        drm_ioctl(fd, DRM_IOCTL_MODE_RMFB, &fb.fb_id);
        struct drm_mode_destroy_dumb dd = {.handle = cd.handle};
        drm_ioctl(fd, DRM_IOCTL_MODE_DESTROY_DUMB, &dd);
        release_fd(dev);
        return make_error_atom(env, "enomem");
    }
    memset(buf, 0, sizeof(*buf));
    buf->lock = enif_mutex_create("phosphor_buf");
    if (!buf->lock) {
        enif_release_resource(buf);
        munmap(map, (size_t)cd.size);
        drm_ioctl(fd, DRM_IOCTL_MODE_RMFB, &fb.fb_id);
        struct drm_mode_destroy_dumb dd = {.handle = cd.handle};
        drm_ioctl(fd, DRM_IOCTL_MODE_DESTROY_DUMB, &dd);
        release_fd(dev);
        return make_error_atom(env, "enomem");
    }

    enif_mutex_lock(dev->lock);
    int tracked = gem_ref_inc_locked(dev, cd.handle);
    enif_mutex_unlock(dev->lock);
    if (!tracked) {
        enif_mutex_destroy(buf->lock);
        buf->lock = NULL;
        enif_release_resource(buf);
        munmap(map, (size_t)cd.size);
        drm_ioctl(fd, DRM_IOCTL_MODE_RMFB, &fb.fb_id);
        struct drm_mode_destroy_dumb dd = {.handle = cd.handle};
        drm_ioctl(fd, DRM_IOCTL_MODE_DESTROY_DUMB, &dd);
        release_fd(dev);
        return make_error_atom(env, "enomem");
    }

    enif_keep_resource(dev);
    buf->dev = dev;
    buf->fb_id = fb.fb_id;
    buf->handles[0] = cd.handle;
    buf->handle_count = 1;
    buf->width = width;
    buf->height = height;
    buf->pitch = cd.pitch;
    buf->fourcc = fourcc;
    buf->bpp = bpp;
    buf->size = cd.size;
    buf->map = (uint8_t *)map;
    buf->is_dumb = 1;
    buf->destroyed = 0;

    release_fd(dev);

    ERL_NIF_TERM buf_term = enif_make_resource(env, buf);
    enif_release_resource(buf);

    ERL_NIF_TERM tup = enif_make_tuple5(
        env,
        buf_term,
        enif_make_uint(env, fb.fb_id),
        enif_make_uint(env, cd.handle),
        enif_make_uint(env, cd.pitch),
        enif_make_uint64(env, cd.size)
    );
    return enif_make_tuple2(env, ATOM_OK, tup);
}

static ERL_NIF_TERM nif_buffer_destroy(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_buf_t *buf;
    if (argc != 1 || !enif_get_resource(env, argv[0], BUF_RES_TYPE, (void **)&buf)) {
        return enif_make_badarg(env);
    }
    enif_mutex_lock(buf->lock);
    buf_cleanup_locked(buf);
    enif_mutex_unlock(buf->lock);
    return ATOM_OK;
}

static ERL_NIF_TERM nif_buffer_write(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_buf_t *buf;
    ErlNifUInt64 offset;
    ErlNifBinary data;

    if (argc != 3 ||
        !enif_get_resource(env, argv[0], BUF_RES_TYPE, (void **)&buf) ||
        !enif_get_uint64(env, argv[1], &offset) ||
        !enif_inspect_iolist_as_binary(env, argv[2], &data)) {
        return enif_make_badarg(env);
    }

    enif_mutex_lock(buf->lock);
    if (buf->destroyed || buf->map == NULL) {
        enif_mutex_unlock(buf->lock);
        return make_error_atom(env, "not_mapped");
    }
    if (offset > buf->size || data.size > buf->size - offset) {
        enif_mutex_unlock(buf->lock);
        return make_error_atom(env, "out_of_bounds");
    }
    if (data.size > 0) {
        memcpy(buf->map + offset, data.data, data.size);
    }
    enif_mutex_unlock(buf->lock);
    return ATOM_OK;
}

static ERL_NIF_TERM nif_buffer_write_rows(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_buf_t *buf;
    ErlNifBinary data;
    unsigned int src_stride, x, y, w, h;

    if (argc != 7 ||
        !enif_get_resource(env, argv[0], BUF_RES_TYPE, (void **)&buf) ||
        !enif_inspect_iolist_as_binary(env, argv[1], &data) ||
        !enif_get_uint(env, argv[2], &src_stride) ||
        !enif_get_uint(env, argv[3], &x) ||
        !enif_get_uint(env, argv[4], &y) ||
        !enif_get_uint(env, argv[5], &w) ||
        !enif_get_uint(env, argv[6], &h)) {
        return enif_make_badarg(env);
    }

    enif_mutex_lock(buf->lock);
    if (buf->destroyed || buf->map == NULL) {
        enif_mutex_unlock(buf->lock);
        return make_error_atom(env, "not_mapped");
    }

    if (w == 0 || h == 0) {
        enif_mutex_unlock(buf->lock);
        return ATOM_OK;
    }

    if (x >= buf->width || y >= buf->height ||
        w > buf->width - x || h > buf->height - y) {
        enif_mutex_unlock(buf->lock);
        return make_error_atom(env, "out_of_bounds");
    }

    uint64_t bpp_bytes = (uint64_t)(buf->bpp / 8U);
    uint64_t row_bytes = (uint64_t)w * bpp_bytes;
    uint64_t eff_stride = src_stride == 0 ? row_bytes : (uint64_t)src_stride;
    if (eff_stride < row_bytes) {
        enif_mutex_unlock(buf->lock);
        return make_error_atom(env, "einval");
    }

    uint64_t needed = (uint64_t)(h - 1U) * eff_stride + row_bytes;
    if (needed > (uint64_t)data.size) {
        enif_mutex_unlock(buf->lock);
        return make_error_atom(env, "out_of_bounds");
    }

    size_t x_off = (size_t)x * (size_t)bpp_bytes;
    for (uint32_t row = 0; row < h; row++) {
        size_t dst_off = (size_t)(y + row) * (size_t)buf->pitch + x_off;
        size_t src_off = (size_t)row * (size_t)eff_stride;
        if (dst_off > (size_t)buf->size || (size_t)row_bytes > (size_t)buf->size - dst_off) {
            enif_mutex_unlock(buf->lock);
            return make_error_atom(env, "out_of_bounds");
        }
        memcpy(buf->map + dst_off, data.data + src_off, (size_t)row_bytes);
    }

    enif_mutex_unlock(buf->lock);
    return ATOM_OK;
}

static ERL_NIF_TERM nif_buffer_read(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_buf_t *buf;
    ErlNifUInt64 offset;
    ErlNifUInt64 len;

    if (argc != 3 ||
        !enif_get_resource(env, argv[0], BUF_RES_TYPE, (void **)&buf) ||
        !enif_get_uint64(env, argv[1], &offset) ||
        !enif_get_uint64(env, argv[2], &len)) {
        return enif_make_badarg(env);
    }

    enif_mutex_lock(buf->lock);
    if (buf->destroyed || buf->map == NULL) {
        enif_mutex_unlock(buf->lock);
        return make_error_atom(env, "not_mapped");
    }
    if (offset > buf->size || len > buf->size - offset || len > (uint64_t)SIZE_MAX) {
        enif_mutex_unlock(buf->lock);
        return make_error_atom(env, "out_of_bounds");
    }
    ERL_NIF_TERM bin;
    unsigned char *dst = enif_make_new_binary(env, (size_t)len, &bin);
    if (len > 0) {
        memcpy(dst, buf->map + offset, (size_t)len);
    }
    enif_mutex_unlock(buf->lock);
    return enif_make_tuple2(env, ATOM_OK, bin);
}

static void fill_rect_raw(phosphor_buf_t *buf, uint32_t x, uint32_t y, uint32_t w, uint32_t h, uint32_t pixel) {
    if (x >= buf->width || y >= buf->height || w == 0 || h == 0) return;
    if (w > buf->width - x) w = buf->width - x;
    if (h > buf->height - y) h = buf->height - y;

    if (buf->bpp == 32) {
        for (uint32_t row = y; row < y + h; row++) {
            uint32_t *line = (uint32_t *)(buf->map + (size_t)row * (size_t)buf->pitch);
            for (uint32_t col = x; col < x + w; col++) {
                line[col] = pixel;
            }
        }
    } else if (buf->bpp == 16) {
        uint16_t p16 = (uint16_t)(pixel & 0xFFFFU);
        for (uint32_t row = y; row < y + h; row++) {
            uint16_t *line = (uint16_t *)(buf->map + (size_t)row * (size_t)buf->pitch);
            for (uint32_t col = x; col < x + w; col++) {
                line[col] = p16;
            }
        }
    } else if (buf->bpp == 24) {
        uint8_t b0 = (uint8_t)(pixel & 0xFFU);
        uint8_t b1 = (uint8_t)((pixel >> 8) & 0xFFU);
        uint8_t b2 = (uint8_t)((pixel >> 16) & 0xFFU);
        for (uint32_t row = y; row < y + h; row++) {
            uint8_t *line = buf->map + (size_t)row * (size_t)buf->pitch + (size_t)x * 3;
            for (uint32_t col = 0; col < w; col++) {
                line[(size_t)col * 3 + 0] = b0;
                line[(size_t)col * 3 + 1] = b1;
                line[(size_t)col * 3 + 2] = b2;
            }
        }
    } else if (buf->bpp == 8) {
        uint8_t p8 = (uint8_t)(pixel & 0xFFU);
        for (uint32_t row = y; row < y + h; row++) {
            uint8_t *line = buf->map + (size_t)row * (size_t)buf->pitch + (size_t)x;
            memset(line, p8, (size_t)w);
        }
    }
}

static ERL_NIF_TERM nif_buffer_fill_rect(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_buf_t *buf;
    unsigned int x, y, w, h, pixel;

    if (argc != 6 ||
        !enif_get_resource(env, argv[0], BUF_RES_TYPE, (void **)&buf) ||
        !enif_get_uint(env, argv[1], &x) ||
        !enif_get_uint(env, argv[2], &y) ||
        !enif_get_uint(env, argv[3], &w) ||
        !enif_get_uint(env, argv[4], &h) ||
        !enif_get_uint(env, argv[5], &pixel)) {
        return enif_make_badarg(env);
    }

    enif_mutex_lock(buf->lock);
    if (buf->destroyed || buf->map == NULL) {
        enif_mutex_unlock(buf->lock);
        return make_error_atom(env, "not_mapped");
    }
    fill_rect_raw(buf, x, y, w, h, pixel);
    enif_mutex_unlock(buf->lock);
    return ATOM_OK;
}

static ERL_NIF_TERM nif_buffer_clear(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_buf_t *buf;
    unsigned int pixel;

    if (argc != 2 ||
        !enif_get_resource(env, argv[0], BUF_RES_TYPE, (void **)&buf) ||
        !enif_get_uint(env, argv[1], &pixel)) {
        return enif_make_badarg(env);
    }

    enif_mutex_lock(buf->lock);
    if (buf->destroyed || buf->map == NULL) {
        enif_mutex_unlock(buf->lock);
        return make_error_atom(env, "not_mapped");
    }
    fill_rect_raw(buf, 0, 0, buf->width, buf->height, pixel);
    enif_mutex_unlock(buf->lock);
    return ATOM_OK;
}

static uint32_t pack_rgb(uint32_t fourcc, uint32_t r10, uint32_t g10, uint32_t b10) {
    uint32_t r8 = r10 >> 2;
    uint32_t g8 = g10 >> 2;
    uint32_t b8 = b10 >> 2;

    switch (fourcc) {
        case DRM_FORMAT_XRGB8888:
        case DRM_FORMAT_ARGB8888:
            return (0xFFU << 24) | (r8 << 16) | (g8 << 8) | b8;
        case DRM_FORMAT_XBGR8888:
        case DRM_FORMAT_ABGR8888:
            return (0xFFU << 24) | (b8 << 16) | (g8 << 8) | r8;
        case DRM_FORMAT_ARGB2101010:
        case DRM_FORMAT_XRGB2101010:
            return (0x3U << 30) | ((r10 & 0x3FFU) << 20) | ((g10 & 0x3FFU) << 10) | (b10 & 0x3FFU);
        case DRM_FORMAT_ABGR2101010:
        case DRM_FORMAT_XBGR2101010:
            return (0x3U << 30) | ((b10 & 0x3FFU) << 20) | ((g10 & 0x3FFU) << 10) | (r10 & 0x3FFU);
        case DRM_FORMAT_RGB565:
            return ((r8 >> 3) << 11) | ((g8 >> 2) << 5) | (b8 >> 3);
        default:
            return (0xFFU << 24) | (r8 << 16) | (g8 << 8) | b8;
    }
}

static ERL_NIF_TERM nif_buffer_fill_smpte(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_buf_t *buf;
    if (argc != 1 || !enif_get_resource(env, argv[0], BUF_RES_TYPE, (void **)&buf)) {
        return enif_make_badarg(env);
    }

    enif_mutex_lock(buf->lock);
    if (buf->destroyed || buf->map == NULL) {
        enif_mutex_unlock(buf->lock);
        return make_error_atom(env, "not_mapped");
    }

    static const uint16_t top_bars[7][3] = {
        {1023, 1023, 1023},
        {1023, 1023,    0},
        {   0, 1023, 1023},
        {   0, 1023,    0},
        {1023,    0, 1023},
        {1023,    0,    0},
        {   0,    0, 1023}
    };

    uint32_t top_h = (uint32_t)(((uint64_t)buf->height * 7ULL) / 10ULL);
    uint32_t ramp_h = (uint32_t)(((uint64_t)buf->height * 15ULL) / 100ULL);
    uint32_t bot_y = top_h + ramp_h;
    uint32_t bot_h = buf->height - bot_y;

    for (uint32_t i = 0; i < 7; i++) {
        uint32_t x0 = (uint32_t)(((uint64_t)buf->width * (uint64_t)i) / 7ULL);
        uint32_t x1 = (uint32_t)(((uint64_t)buf->width * (uint64_t)(i + 1U)) / 7ULL);
        uint32_t px = pack_rgb(buf->fourcc, top_bars[i][0], top_bars[i][1], top_bars[i][2]);
        fill_rect_raw(buf, x0, 0, x1 - x0, top_h, px);
    }

    if (buf->bpp == 32) {
        for (uint32_t row = top_h; row < top_h + ramp_h; row++) {
            uint32_t *line = (uint32_t *)(buf->map + (size_t)row * (size_t)buf->pitch);
            for (uint32_t col = 0; col < buf->width; col++) {
                uint32_t v = (buf->width > 1)
                                 ? (uint32_t)(((uint64_t)col * 1023ULL) / (uint64_t)(buf->width - 1U))
                                 : 0U;
                line[col] = pack_rgb(buf->fourcc, v, v, v);
            }
        }
    } else {
        for (uint32_t i = 0; i < 16; i++) {
            uint32_t x0 = (uint32_t)(((uint64_t)buf->width * (uint64_t)i) / 16ULL);
            uint32_t x1 = (uint32_t)(((uint64_t)buf->width * (uint64_t)(i + 1U)) / 16ULL);
            uint32_t v = (i * 1023U) / 15U;
            fill_rect_raw(buf, x0, top_h, x1 - x0, ramp_h, pack_rgb(buf->fourcc, v, v, v));
        }
    }

    static const uint16_t bot_patches[6][3] = {
        {   0,    0,    0},
        {1023, 1023, 1023},
        {   0,    0,    0},
        {1023,    0,    0},
        {   0, 1023,    0},
        {   0,    0, 1023}
    };
    for (uint32_t i = 0; i < 6; i++) {
        uint32_t x0 = (uint32_t)(((uint64_t)buf->width * (uint64_t)i) / 6ULL);
        uint32_t x1 = (uint32_t)(((uint64_t)buf->width * (uint64_t)(i + 1U)) / 6ULL);
        uint32_t px = pack_rgb(buf->fourcc, bot_patches[i][0], bot_patches[i][1], bot_patches[i][2]);
        fill_rect_raw(buf, x0, bot_y, x1 - x0, bot_h, px);
    }

    enif_mutex_unlock(buf->lock);
    return ATOM_OK;
}

static ERL_NIF_TERM nif_buffer_export_dmabuf(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_dev_t *dev;
    phosphor_buf_t *buf;
    int fd;
    if (argc != 2 ||
        !enif_get_resource(env, argv[0], DEV_RES_TYPE, (void **)&dev) ||
        !enif_get_resource(env, argv[1], BUF_RES_TYPE, (void **)&buf)) {
        return enif_make_badarg(env);
    }

    enif_mutex_lock(buf->lock);
    if (buf->destroyed || buf->handles[0] == 0) {
        enif_mutex_unlock(buf->lock);
        return make_error_atom(env, "destroyed");
    }
    if (buf->dev != dev) {
        enif_mutex_unlock(buf->lock);
        return make_error_atom(env, "device_mismatch");
    }
    if (!acquire_fd(dev, &fd)) {
        enif_mutex_unlock(buf->lock);
        return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
    }

    struct drm_prime_handle ph;
    memset(&ph, 0, sizeof(ph));
    ph.handle = buf->handles[0];
    ph.flags = DRM_CLOEXEC | DRM_RDWR;
    int ret = drm_ioctl(fd, DRM_IOCTL_PRIME_HANDLE_TO_FD, &ph);
    int err = errno;
    uint64_t buf_size = buf->size;

    release_fd(dev);
    enif_mutex_unlock(buf->lock);

    if (ret != 0) {
        return make_error_errno(env, err);
    }

    if (buf_size == 0) {
        off_t end = lseek(ph.fd, 0, SEEK_END);
        if (end > 0) {
            buf_size = (uint64_t)end;
        }
    }

    phosphor_dmabuf_t *dmabuf = enif_alloc_resource(DMABUF_RES_TYPE, sizeof(phosphor_dmabuf_t));
    if (!dmabuf) {
        close(ph.fd);
        return make_error_atom(env, "enomem");
    }
    memset(dmabuf, 0, sizeof(*dmabuf));
    dmabuf->fd = -1;
    dmabuf->lock = enif_mutex_create("phosphor_dmabuf");
    if (!dmabuf->lock) {
        enif_release_resource(dmabuf);
        close(ph.fd);
        return make_error_atom(env, "enomem");
    }
    dmabuf->fd = ph.fd;
    dmabuf->closed = 0;
    dmabuf->size = buf_size;

    ERL_NIF_TERM dmabuf_term = enif_make_resource(env, dmabuf);
    enif_release_resource(dmabuf);

    return enif_make_tuple2(
        env,
        ATOM_OK,
        enif_make_tuple3(env, dmabuf_term, enif_make_int(env, ph.fd), enif_make_uint64(env, buf_size))
    );
}

static ERL_NIF_TERM nif_dmabuf_close(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_dmabuf_t *dmabuf;
    if (argc != 1 || !enif_get_resource(env, argv[0], DMABUF_RES_TYPE, (void **)&dmabuf)) {
        return enif_make_badarg(env);
    }

    int fd_to_close = -1;
    enif_mutex_lock(dmabuf->lock);
    if (!dmabuf->closed && dmabuf->fd >= 0) {
        fd_to_close = dmabuf->fd;
        dmabuf->fd = -1;
        dmabuf->closed = 1;
    }
    enif_mutex_unlock(dmabuf->lock);

    if (fd_to_close >= 0) {
        close(fd_to_close);
    }
    return ATOM_OK;
}

static ERL_NIF_TERM nif_dmabuf_fd(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_dmabuf_t *dmabuf;
    if (argc != 1 || !enif_get_resource(env, argv[0], DMABUF_RES_TYPE, (void **)&dmabuf)) {
        return enif_make_badarg(env);
    }

    enif_mutex_lock(dmabuf->lock);
    int fd = dmabuf->closed ? -1 : dmabuf->fd;
    enif_mutex_unlock(dmabuf->lock);

    if (fd < 0) {
        return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
    }
    return enif_make_tuple2(env, ATOM_OK, enif_make_int(env, fd));
}

static void rollback_imported_handles(phosphor_dev_t *dev, int fd, const uint32_t *handles, int count) {
    uint32_t to_close[4] = {0, 0, 0, 0};
    int to_close_cnt = 0;

    enif_mutex_lock(dev->lock);
    for (int i = 0; i < count; i++) {
        uint32_t h = handles[i];
        if (h == 0) continue;
        int dup = 0;
        for (int j = 0; j < i; j++) {
            if (handles[j] == h) {
                dup = 1;
                break;
            }
        }
        if (!dup && gem_ref_dec_locked(dev, h)) {
            to_close[to_close_cnt++] = h;
        }
    }
    enif_mutex_unlock(dev->lock);

    for (int i = 0; i < to_close_cnt; i++) {
        struct drm_gem_close gc;
        memset(&gc, 0, sizeof(gc));
        gc.handle = to_close[i];
        drm_ioctl(fd, DRM_IOCTL_GEM_CLOSE, &gc);
    }
}

static ERL_NIF_TERM nif_buffer_import_dmabuf(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    phosphor_dev_t *dev;
    unsigned int width, height, fourcc, fb_flags;
    unsigned int nplanes;
    int fd;

    if (argc != 6 ||
        !enif_get_resource(env, argv[0], DEV_RES_TYPE, (void **)&dev) ||
        !enif_get_uint(env, argv[1], &width) ||
        !enif_get_uint(env, argv[2], &height) ||
        !enif_get_uint(env, argv[3], &fourcc) ||
        !enif_get_list_length(env, argv[4], &nplanes) ||
        !enif_get_uint(env, argv[5], &fb_flags)) {
        return enif_make_badarg(env);
    }
    if (width == 0 || height == 0 || nplanes == 0 || nplanes > 4) {
        return make_error_atom(env, "einval");
    }
    if (!acquire_fd(dev, &fd)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    struct drm_mode_fb_cmd2 fb;
    memset(&fb, 0, sizeof(fb));
    fb.width = width;
    fb.height = height;
    fb.pixel_format = fourcc;
    fb.flags = fb_flags;

    uint32_t imported_handles[4] = {0, 0, 0, 0};
    int imported_count = 0;

    ERL_NIF_TERM cur = argv[4];
    ERL_NIF_TERM head, tail;
    unsigned int idx = 0;
    while (enif_get_list_cell(env, cur, &head, &tail)) {
        int arity;
        const ERL_NIF_TERM *elems;
        int dmabuf_fd;
        unsigned int pitch, offset;
        ErlNifUInt64 modifier;

        if (!enif_get_tuple(env, head, &arity, &elems) || arity != 4 ||
            !enif_get_int(env, elems[0], &dmabuf_fd) || dmabuf_fd < 0 ||
            !enif_get_uint(env, elems[1], &pitch) ||
            !enif_get_uint(env, elems[2], &offset) ||
            !enif_get_uint64(env, elems[3], &modifier)) {
            rollback_imported_handles(dev, fd, imported_handles, imported_count);
            release_fd(dev);
            return enif_make_badarg(env);
        }

        struct drm_prime_handle ph;
        memset(&ph, 0, sizeof(ph));
        ph.fd = dmabuf_fd;
        if (drm_ioctl(fd, DRM_IOCTL_PRIME_FD_TO_HANDLE, &ph) != 0) {
            int err = errno;
            rollback_imported_handles(dev, fd, imported_handles, imported_count);
            release_fd(dev);
            return make_error_errno(env, err);
        }

        int already_in_buf = 0;
        for (int j = 0; j < imported_count; j++) {
            if (imported_handles[j] == ph.handle) {
                already_in_buf = 1;
                break;
            }
        }
        if (!already_in_buf) {
            enif_mutex_lock(dev->lock);
            int tracked = gem_ref_inc_locked(dev, ph.handle);
            enif_mutex_unlock(dev->lock);
            if (!tracked) {
                rollback_imported_handles(dev, fd, imported_handles, imported_count);
                release_fd(dev);
                return make_error_atom(env, "enomem");
            }
        }

        imported_handles[idx] = ph.handle;
        imported_count = (int)(idx + 1);
        fb.handles[idx] = ph.handle;
        fb.pitches[idx] = pitch;
        fb.offsets[idx] = offset;
        fb.modifier[idx] = modifier;
        idx++;
        cur = tail;
    }

    if (drm_ioctl(fd, DRM_IOCTL_MODE_ADDFB2, &fb) != 0) {
        int err = errno;
        rollback_imported_handles(dev, fd, imported_handles, imported_count);
        release_fd(dev);
        return make_error_errno(env, err);
    }

    phosphor_buf_t *buf = enif_alloc_resource(BUF_RES_TYPE, sizeof(phosphor_buf_t));
    if (!buf) {
        drm_ioctl(fd, DRM_IOCTL_MODE_RMFB, &fb.fb_id);
        rollback_imported_handles(dev, fd, imported_handles, imported_count);
        release_fd(dev);
        return make_error_atom(env, "enomem");
    }
    memset(buf, 0, sizeof(*buf));
    buf->lock = enif_mutex_create("phosphor_buf");
    if (!buf->lock) {
        enif_release_resource(buf);
        drm_ioctl(fd, DRM_IOCTL_MODE_RMFB, &fb.fb_id);
        rollback_imported_handles(dev, fd, imported_handles, imported_count);
        release_fd(dev);
        return make_error_atom(env, "enomem");
    }

    enif_keep_resource(dev);
    buf->dev = dev;
    buf->fb_id = fb.fb_id;
    for (int i = 0; i < imported_count; i++) {
        buf->handles[i] = imported_handles[i];
    }
    buf->handle_count = imported_count;
    buf->width = width;
    buf->height = height;
    buf->pitch = fb.pitches[0];
    buf->fourcc = fourcc;
    buf->is_dumb = 0;
    buf->destroyed = 0;

    release_fd(dev);

    ERL_NIF_TERM buf_term = enif_make_resource(env, buf);
    enif_release_resource(buf);

    ERL_NIF_TERM tup = enif_make_tuple3(
        env,
        buf_term,
        enif_make_uint(env, fb.fb_id),
        enif_make_uint(env, imported_handles[0])
    );
    return enif_make_tuple2(env, ATOM_OK, tup);
}

static int init_nif_state(ErlNifEnv *env, ErlNifResourceFlags flags) {
    ErlNifResourceTypeInit dev_init = {
        .dtor = dev_res_dtor,
        .stop = dev_res_stop,
        .down = dev_res_down,
        .members = 3,
        .dyncall = NULL
    };
    DEV_RES_TYPE = enif_init_resource_type(env, "phosphor_drm_device", &dev_init, flags, NULL);
    BUF_RES_TYPE = enif_open_resource_type(env, NULL, "phosphor_drm_buffer", buf_res_dtor, flags, NULL);
    DMABUF_RES_TYPE = enif_open_resource_type(env, NULL, "phosphor_dmabuf", dmabuf_res_dtor, flags, NULL);
    if (!DEV_RES_TYPE || !BUF_RES_TYPE || !DMABUF_RES_TYPE) {
        return -1;
    }

    ATOM_OK = enif_make_atom(env, "ok");
    ATOM_ERROR = enif_make_atom(env, "error");
    ATOM_TRUE = enif_make_atom(env, "true");
    ATOM_FALSE = enif_make_atom(env, "false");
    ATOM_CLOSED = enif_make_atom(env, "closed");
    ATOM_READ_TAG = enif_make_atom(env, "phosphor_drm_read");
    ATOM_VBLANK = enif_make_atom(env, "vblank");
    ATOM_FLIP_COMPLETE = enif_make_atom(env, "flip_complete");
    ATOM_CRTC_SEQUENCE = enif_make_atom(env, "crtc_sequence");
    ATOM_UNKNOWN = enif_make_atom(env, "unknown");
    return 0;
}

static int nif_load(ErlNifEnv *env, void **priv_data, ERL_NIF_TERM load_info) {
    (void)priv_data;
    (void)load_info;
    return init_nif_state(env, ERL_NIF_RT_CREATE);
}

static int nif_upgrade(ErlNifEnv *env, void **priv_data, void **old_priv_data, ERL_NIF_TERM load_info) {
    (void)priv_data;
    (void)old_priv_data;
    (void)load_info;
    return init_nif_state(env, ERL_NIF_RT_CREATE | ERL_NIF_RT_TAKEOVER);
}

static ErlNifFunc nif_funcs[] = {
    {"device_open", 3, nif_device_open, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"device_close", 1, nif_device_close, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"device_set_master", 1, nif_device_set_master, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"device_drop_master", 1, nif_device_drop_master, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"device_get_cap", 2, nif_device_get_cap, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"device_get_resources", 1, nif_device_get_resources, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"device_get_connector", 3, nif_device_get_connector, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"device_get_encoder", 2, nif_device_get_encoder, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"device_get_crtc", 2, nif_device_get_crtc, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"device_get_plane_resources", 1, nif_device_get_plane_resources, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"device_get_plane", 2, nif_device_get_plane, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"device_get_object_properties", 3, nif_device_get_object_properties, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"device_get_property", 2, nif_device_get_property, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"device_get_blob", 2, nif_device_get_blob, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"device_create_blob", 2, nif_device_create_blob, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"device_destroy_blob", 2, nif_device_destroy_blob, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"device_atomic_commit", 4, nif_device_atomic_commit, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"device_wait_vblank", 3, nif_device_wait_vblank, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"device_select_events", 1, nif_device_select_events, 0},
    {"device_cancel_select", 1, nif_device_cancel_select, 0},
    {"device_read_events", 1, nif_device_read_events, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"buffer_create_dumb", 5, nif_buffer_create_dumb, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"buffer_destroy", 1, nif_buffer_destroy, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"buffer_write", 3, nif_buffer_write, ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"buffer_write_rows", 7, nif_buffer_write_rows, ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"buffer_read", 3, nif_buffer_read, ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"buffer_fill_rect", 6, nif_buffer_fill_rect, ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"buffer_clear", 2, nif_buffer_clear, ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"buffer_fill_smpte", 1, nif_buffer_fill_smpte, ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"buffer_export_dmabuf", 2, nif_buffer_export_dmabuf, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"buffer_import_dmabuf", 6, nif_buffer_import_dmabuf, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"dmabuf_close", 1, nif_dmabuf_close, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"dmabuf_fd", 1, nif_dmabuf_fd, 0}
};

ERL_NIF_INIT(Elixir.Phosphor.NIF, nif_funcs, nif_load, NULL, nif_upgrade, NULL)
