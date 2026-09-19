/*
 * Cadence - Pure Linux HDMI CEC UAPI NIF
 *
 * Speaks directly to the Linux kernel CEC UAPI (<linux/cec.h>) with zero
 * external shared library dependencies.
 */

#define _GNU_SOURCE

#include <erl_nif.h>

#include <linux/cec.h>

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <sys/ioctl.h>
#include <time.h>
#include <unistd.h>

#define CADENCE_MAX_RECEIVE_TIMEOUT_MS 60000U

typedef struct {
    ErlNifMutex *lock;
    ErlNifMutex *rx_lock;
    ErlNifMutex *dq_lock;
    ErlNifCond *watch_cond;

    int fd;
    int wakeup_fd;
    int watch_wake_fd;
    int closed;
    int active_ops;

    int watching;
    int watch_armed;
    int watch_stop;
    ErlNifPid watch_pid;
    ErlNifMonitor watch_mon;
    int has_watch_mon;
    ErlNifTid watch_tid;
    int has_watch_tid;
} cadence_adap_t;

static ErlNifResourceType *ADAP_RES_TYPE = NULL;

static ERL_NIF_TERM ATOM_OK;
static ERL_NIF_TERM ATOM_ERROR;
static ERL_NIF_TERM ATOM_NIL;
static ERL_NIF_TERM ATOM_CLOSED;
static ERL_NIF_TERM ATOM_CADENCE_READY;
static ERL_NIF_TERM ATOM_RX;
static ERL_NIF_TERM ATOM_EVENT;
static ERL_NIF_TERM ATOM_HUP;
static ERL_NIF_TERM ATOM_STATE_CHANGE;
static ERL_NIF_TERM ATOM_LOST_MSGS;
static ERL_NIF_TERM ATOM_PIN_CEC_LOW;
static ERL_NIF_TERM ATOM_PIN_CEC_HIGH;
static ERL_NIF_TERM ATOM_PIN_HPD_LOW;
static ERL_NIF_TERM ATOM_PIN_HPD_HIGH;
static ERL_NIF_TERM ATOM_PIN_5V_LOW;
static ERL_NIF_TERM ATOM_PIN_5V_HIGH;
static ERL_NIF_TERM ATOM_UNKNOWN;
static ERL_NIF_TERM ATOM_NONE;
static ERL_NIF_TERM ATOM_DRM;

static int cec_ioctl(int fd, unsigned long req, void *arg) {
    int ret;
    do {
        ret = ioctl(fd, req, arg);
    } while (ret == -1 && errno == EINTR);
    return ret;
}

static void signal_eventfd(int efd) {
    if (efd < 0) return;
    uint64_t one = 1;
    ssize_t r;
    do {
        r = write(efd, &one, sizeof(one));
    } while (r == -1 && errno == EINTR);
    (void)r;
}

static void drain_eventfd(int efd) {
    if (efd < 0) return;
    uint64_t val = 0;
    for (;;) {
        ssize_t r = read(efd, &val, sizeof(val));
        if (r > 0) continue;
        if (r == -1 && errno == EINTR) continue;
        break;
    }
}

static int64_t monotonic_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        return 0;
    }
    return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000LL);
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
#ifdef ENONET
        case ENONET: return enif_make_atom(env, "enonet");
#endif
        case ENOTTY: return enif_make_atom(env, "enotty");
        case EOPNOTSUPP: return enif_make_atom(env, "eopnotsupp");
        case EPERM: return enif_make_atom(env, "eperm");
        case ETIMEDOUT: return enif_make_atom(env, "etimedout");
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
    size_t len = strnlen(s, max_len);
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
    if (len > 0) {
        memcpy(dst, src, len);
    }
    return bin;
}

static ERL_NIF_TERM make_u8_list(ErlNifEnv *env, const uint8_t *arr, uint32_t count) {
    ERL_NIF_TERM list = enif_make_list(env, 0);
    for (uint32_t i = count; i > 0; i--) {
        list = enif_make_list_cell(env, enif_make_uint(env, arr[i - 1]), list);
    }
    return list;
}

static int acquire_fd(cadence_adap_t *adap, int *fd_out, int *wakeup_fd_out) {
    enif_mutex_lock(adap->lock);
    if (adap->closed || adap->fd < 0) {
        enif_mutex_unlock(adap->lock);
        return 0;
    }
    adap->active_ops++;
    *fd_out = adap->fd;
    if (wakeup_fd_out) {
        *wakeup_fd_out = adap->wakeup_fd;
    }
    enif_mutex_unlock(adap->lock);
    return 1;
}

static void collect_closeable_fds_locked(cadence_adap_t *adap, int fds[3]) {
    fds[0] = fds[1] = fds[2] = -1;
    if (adap->closed && adap->active_ops == 0) {
        if (adap->fd >= 0) {
            fds[0] = adap->fd;
            adap->fd = -1;
        }
        if (!adap->watching && !adap->has_watch_tid) {
            if (adap->wakeup_fd >= 0) {
                fds[1] = adap->wakeup_fd;
                adap->wakeup_fd = -1;
            }
            if (adap->watch_wake_fd >= 0) {
                fds[2] = adap->watch_wake_fd;
                adap->watch_wake_fd = -1;
            }
        }
    }
}

static void close_fd_array(int fds[3]) {
    for (int i = 0; i < 3; i++) {
        if (fds[i] >= 0) {
            close(fds[i]);
        }
    }
}

static void release_fd(cadence_adap_t *adap) {
    int fds[3];
    enif_mutex_lock(adap->lock);
    if (adap->active_ops > 0) {
        adap->active_ops--;
    }
    collect_closeable_fds_locked(adap, fds);
    enif_mutex_unlock(adap->lock);
    close_fd_array(fds);
}

static void adap_res_down(ErlNifEnv *env, void *obj, ErlNifPid *pid, ErlNifMonitor *mon) {
    (void)env;
    (void)pid;
    cadence_adap_t *adap = (cadence_adap_t *)obj;
    int fd_to_close = -1;

    enif_mutex_lock(adap->lock);
    if (adap->has_watch_mon && enif_compare_monitors(mon, &adap->watch_mon) == 0) {
        adap->has_watch_mon = 0;
        adap->closed = 1;
        adap->watch_stop = 1;
        adap->watch_armed = 0;
        if (adap->active_ops == 0 && adap->fd >= 0) {
            fd_to_close = adap->fd;
            adap->fd = -1;
        }
        enif_cond_broadcast(adap->watch_cond);
        signal_eventfd(adap->wakeup_fd);
    }
    enif_mutex_unlock(adap->lock);

    if (fd_to_close >= 0) {
        close(fd_to_close);
    }
}

static void adap_res_dtor(ErlNifEnv *env, void *obj) {
    (void)env;
    cadence_adap_t *adap = (cadence_adap_t *)obj;
    if (adap->lock) {
        enif_mutex_lock(adap->lock);
        adap->closed = 1;
        adap->watch_stop = 1;
        if (adap->fd >= 0) {
            close(adap->fd);
            adap->fd = -1;
        }
        if (adap->wakeup_fd >= 0) {
            close(adap->wakeup_fd);
            adap->wakeup_fd = -1;
        }
        if (adap->watch_wake_fd >= 0) {
            close(adap->watch_wake_fd);
            adap->watch_wake_fd = -1;
        }
        enif_mutex_unlock(adap->lock);
    }
    if (adap->watch_cond) {
        enif_cond_destroy(adap->watch_cond);
        adap->watch_cond = NULL;
    }
    if (adap->lock) {
        enif_mutex_destroy(adap->lock);
        adap->lock = NULL;
    }
    if (adap->rx_lock) {
        enif_mutex_destroy(adap->rx_lock);
        adap->rx_lock = NULL;
    }
    if (adap->dq_lock) {
        enif_mutex_destroy(adap->dq_lock);
        adap->dq_lock = NULL;
    }
}

static void *watcher_thread_main(void *arg) {
    cadence_adap_t *adap = (cadence_adap_t *)arg;
    ErlNifEnv *msg_env = enif_alloc_env();
    if (!msg_env) {
        enif_mutex_lock(adap->lock);
        adap->watching = 0;
        enif_cond_broadcast(adap->watch_cond);
        enif_mutex_unlock(adap->lock);
        enif_release_resource(adap);
        return NULL;
    }

    for (;;) {
        int fd = -1;
        int wakeup_fd = -1;
        int watch_wake_fd = -1;

        enif_mutex_lock(adap->lock);
        while (!adap->watch_stop && !adap->closed && !adap->watch_armed) {
            enif_cond_wait(adap->watch_cond, adap->lock);
        }
        if (adap->watch_stop || adap->closed || adap->fd < 0) {
            enif_mutex_unlock(adap->lock);
            break;
        }
        adap->active_ops++;
        fd = adap->fd;
        wakeup_fd = adap->wakeup_fd;
        watch_wake_fd = adap->watch_wake_fd;
        enif_mutex_unlock(adap->lock);

        struct pollfd pfds[3] = {
            { .fd = fd, .events = POLLIN | POLLPRI, .revents = 0 },
            { .fd = wakeup_fd, .events = POLLIN, .revents = 0 },
            { .fd = watch_wake_fd, .events = POLLIN, .revents = 0 }
        };

        int pret;
        do {
            pret = poll(pfds, 3, -1);
        } while (pret == -1 && errno == EINTR);

        release_fd(adap);

        if (pret < 0) {
            break;
        }
        if ((pfds[1].revents & POLLIN) || (pfds[2].revents & POLLIN)) {
            break;
        }

        short rev = pfds[0].revents;
        if (rev & (POLLIN | POLLPRI | POLLERR | POLLHUP | POLLNVAL)) {
            ErlNifPid target_pid;
            int should_send = 0;

            enif_mutex_lock(adap->lock);
            if (!adap->watch_stop && !adap->closed) {
                adap->watch_armed = 0;
                target_pid = adap->watch_pid;
                should_send = 1;
            }
            enif_mutex_unlock(adap->lock);

            if (should_send) {
                ERL_NIF_TERM flags = enif_make_list(msg_env, 0);
                if (rev & (POLLERR | POLLHUP | POLLNVAL)) {
                    flags = enif_make_list_cell(msg_env, ATOM_HUP, flags);
                }
                if (rev & POLLPRI) {
                    flags = enif_make_list_cell(msg_env, ATOM_EVENT, flags);
                }
                if (rev & POLLIN) {
                    flags = enif_make_list_cell(msg_env, ATOM_RX, flags);
                }
                ERL_NIF_TERM adap_term = enif_make_resource(msg_env, adap);
                ERL_NIF_TERM msg =
                    enif_make_tuple3(msg_env, ATOM_CADENCE_READY, adap_term, flags);
                int sent = enif_send(NULL, &target_pid, msg_env, msg);
                enif_clear_env(msg_env);
                if (!sent) {
                    break;
                }
            }

            if (rev & POLLNVAL) {
                break;
            }
        }
    }

    enif_mutex_lock(adap->lock);
    adap->watching = 0;
    adap->watch_stop = 1;
    adap->watch_armed = 0;
    enif_cond_broadcast(adap->watch_cond);
    enif_mutex_unlock(adap->lock);

    enif_free_env(msg_env);
    enif_release_resource(adap);
    return NULL;
}

static ERL_NIF_TERM encode_caps(ErlNifEnv *env, const struct cec_caps *caps) {
    ERL_NIF_TERM keys[5] = {
        enif_make_atom(env, "driver"),
        enif_make_atom(env, "name"),
        enif_make_atom(env, "available_log_addrs"),
        enif_make_atom(env, "capabilities"),
        enif_make_atom(env, "version")
    };
    ERL_NIF_TERM vals[5] = {
        make_binary_from_str(env, caps->driver, sizeof(caps->driver)),
        make_binary_from_str(env, caps->name, sizeof(caps->name)),
        enif_make_uint(env, caps->available_log_addrs),
        enif_make_uint(env, caps->capabilities),
        enif_make_uint(env, caps->version)
    };
    ERL_NIF_TERM map;
    enif_make_map_from_arrays(env, keys, vals, 5, &map);
    return map;
}

static ERL_NIF_TERM encode_log_addrs(ErlNifEnv *env, const struct cec_log_addrs *la) {
    uint32_t n = la->num_log_addrs;
    if (n > CEC_MAX_LOG_ADDRS) n = CEC_MAX_LOG_ADDRS;

    ERL_NIF_TERM keys[9] = {
        enif_make_atom(env, "log_addr_mask"),
        enif_make_atom(env, "cec_version"),
        enif_make_atom(env, "num_log_addrs"),
        enif_make_atom(env, "vendor_id"),
        enif_make_atom(env, "flags"),
        enif_make_atom(env, "osd_name"),
        enif_make_atom(env, "log_addrs"),
        enif_make_atom(env, "primary_device_types"),
        enif_make_atom(env, "log_addr_types")
    };
    ERL_NIF_TERM vals[9] = {
        enif_make_uint(env, la->log_addr_mask),
        enif_make_uint(env, la->cec_version),
        enif_make_uint(env, n),
        enif_make_uint(env, la->vendor_id),
        enif_make_uint(env, la->flags),
        make_binary_from_str(env, la->osd_name, sizeof(la->osd_name)),
        make_u8_list(env, la->log_addr, n),
        make_u8_list(env, la->primary_device_type, n),
        make_u8_list(env, la->log_addr_type, n)
    };
    ERL_NIF_TERM map;
    enif_make_map_from_arrays(env, keys, vals, 9, &map);
    return map;
}

/* ---------- Adapter NIFs ---------- */

static ERL_NIF_TERM nif_adapter_open(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    ErlNifBinary path_bin;
    unsigned int mode;

    if (argc != 2 ||
        !enif_inspect_iolist_as_binary(env, argv[0], &path_bin) ||
        !enif_get_uint(env, argv[1], &mode)) {
        return enif_make_badarg(env);
    }
    if (path_bin.size == 0 || path_bin.size > 4095 ||
        memchr(path_bin.data, '\0', path_bin.size) != NULL) {
        return make_error_atom(env, "einval");
    }

    char path[4096];
    memcpy(path, path_bin.data, path_bin.size);
    path[path_bin.size] = '\0';

    int fd = open(path, O_RDWR | O_CLOEXEC);
    if (fd < 0) {
        return make_error_errno(env, errno);
    }

    struct cec_caps caps;
    memset(&caps, 0, sizeof(caps));
    if (cec_ioctl(fd, CEC_ADAP_G_CAPS, &caps) != 0) {
        int err = errno;
        close(fd);
        return make_error_errno(env, err);
    }

    if (mode != 0) {
        uint32_t m = mode;
        if (cec_ioctl(fd, CEC_S_MODE, &m) != 0) {
            int err = errno;
            close(fd);
            return make_error_errno(env, err);
        }
    }

    int wakeup_fd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
    if (wakeup_fd < 0) {
        int err = errno;
        close(fd);
        return make_error_errno(env, err);
    }

    int watch_wake_fd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
    if (watch_wake_fd < 0) {
        int err = errno;
        close(wakeup_fd);
        close(fd);
        return make_error_errno(env, err);
    }

    cadence_adap_t *adap = enif_alloc_resource(ADAP_RES_TYPE, sizeof(cadence_adap_t));
    if (!adap) {
        close(watch_wake_fd);
        close(wakeup_fd);
        close(fd);
        return make_error_atom(env, "enomem");
    }
    memset(adap, 0, sizeof(*adap));
    adap->fd = -1;
    adap->wakeup_fd = -1;
    adap->watch_wake_fd = -1;
    adap->lock = enif_mutex_create("cadence_adap");
    adap->rx_lock = enif_mutex_create("cadence_adap_rx");
    adap->dq_lock = enif_mutex_create("cadence_adap_dq");
    adap->watch_cond = enif_cond_create("cadence_adap_watch");
    if (!adap->lock || !adap->rx_lock || !adap->dq_lock || !adap->watch_cond) {
        enif_release_resource(adap);
        close(watch_wake_fd);
        close(wakeup_fd);
        close(fd);
        return make_error_atom(env, "enomem");
    }

    adap->fd = fd;
    adap->wakeup_fd = wakeup_fd;
    adap->watch_wake_fd = watch_wake_fd;
    adap->closed = 0;
    adap->active_ops = 0;

    ERL_NIF_TERM adap_term = enif_make_resource(env, adap);
    enif_release_resource(adap);

    return enif_make_tuple2(env, ATOM_OK, enif_make_tuple2(env, adap_term, encode_caps(env, &caps)));
}

static ERL_NIF_TERM nif_adapter_close(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    cadence_adap_t *adap;
    if (argc != 1 || !enif_get_resource(env, argv[0], ADAP_RES_TYPE, (void **)&adap)) {
        return enif_make_badarg(env);
    }

    int fds[3] = {-1, -1, -1};
    int should_join = 0;
    int should_demonitor = 0;
    ErlNifTid tid_to_join;
    ErlNifMonitor mon_to_remove;

    enif_mutex_lock(adap->lock);
    adap->closed = 1;
    adap->watch_stop = 1;
    adap->watch_armed = 0;
    if (adap->has_watch_mon) {
        mon_to_remove = adap->watch_mon;
        adap->has_watch_mon = 0;
        should_demonitor = 1;
    }
    if (adap->has_watch_tid) {
        tid_to_join = adap->watch_tid;
        adap->has_watch_tid = 0;
        should_join = 1;
    }
    enif_cond_broadcast(adap->watch_cond);
    signal_eventfd(adap->wakeup_fd);
    if (!should_join) {
        collect_closeable_fds_locked(adap, fds);
    }
    enif_mutex_unlock(adap->lock);

    if (should_demonitor) {
        enif_demonitor_process(env, adap, &mon_to_remove);
    }
    if (should_join) {
        enif_thread_join(tid_to_join, NULL);
        enif_mutex_lock(adap->lock);
        adap->watching = 0;
        collect_closeable_fds_locked(adap, fds);
        enif_cond_broadcast(adap->watch_cond);
        enif_mutex_unlock(adap->lock);
    }
    close_fd_array(fds);
    return ATOM_OK;
}

static ERL_NIF_TERM nif_adapter_caps(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    cadence_adap_t *adap;
    int fd;
    if (argc != 1 || !enif_get_resource(env, argv[0], ADAP_RES_TYPE, (void **)&adap)) {
        return enif_make_badarg(env);
    }
    if (!acquire_fd(adap, &fd, NULL)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    struct cec_caps caps;
    memset(&caps, 0, sizeof(caps));
    int rc = cec_ioctl(fd, CEC_ADAP_G_CAPS, &caps);
    int err = errno;
    release_fd(adap);

    if (rc != 0) {
        return make_error_errno(env, err);
    }
    return enif_make_tuple2(env, ATOM_OK, encode_caps(env, &caps));
}

static ERL_NIF_TERM nif_adapter_get_mode(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    cadence_adap_t *adap;
    int fd;
    if (argc != 1 || !enif_get_resource(env, argv[0], ADAP_RES_TYPE, (void **)&adap)) {
        return enif_make_badarg(env);
    }
    if (!acquire_fd(adap, &fd, NULL)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    uint32_t mode = 0;
    int rc = cec_ioctl(fd, CEC_G_MODE, &mode);
    int err = errno;
    release_fd(adap);

    if (rc != 0) {
        return make_error_errno(env, err);
    }
    return enif_make_tuple2(env, ATOM_OK, enif_make_uint(env, mode));
}

static ERL_NIF_TERM nif_adapter_set_mode(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    cadence_adap_t *adap;
    unsigned int mode;
    int fd;
    if (argc != 2 ||
        !enif_get_resource(env, argv[0], ADAP_RES_TYPE, (void **)&adap) ||
        !enif_get_uint(env, argv[1], &mode)) {
        return enif_make_badarg(env);
    }
    if (!acquire_fd(adap, &fd, NULL)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    uint32_t m = mode;
    enif_mutex_lock(adap->rx_lock);
    int rc = cec_ioctl(fd, CEC_S_MODE, &m);
    int err = errno;
    enif_mutex_unlock(adap->rx_lock);
    release_fd(adap);

    if (rc != 0) {
        return make_error_errno(env, err);
    }
    return ATOM_OK;
}

static ERL_NIF_TERM nif_adapter_get_phys_addr(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    cadence_adap_t *adap;
    int fd;
    if (argc != 1 || !enif_get_resource(env, argv[0], ADAP_RES_TYPE, (void **)&adap)) {
        return enif_make_badarg(env);
    }
    if (!acquire_fd(adap, &fd, NULL)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    uint16_t pa = CEC_PHYS_ADDR_INVALID;
    int rc = cec_ioctl(fd, CEC_ADAP_G_PHYS_ADDR, &pa);
    int err = errno;
    release_fd(adap);

    if (rc != 0) {
        return make_error_errno(env, err);
    }
    return enif_make_tuple2(env, ATOM_OK, enif_make_uint(env, pa));
}

static ERL_NIF_TERM nif_adapter_set_phys_addr(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    cadence_adap_t *adap;
    unsigned int pa;
    int fd;
    if (argc != 2 ||
        !enif_get_resource(env, argv[0], ADAP_RES_TYPE, (void **)&adap) ||
        !enif_get_uint(env, argv[1], &pa)) {
        return enif_make_badarg(env);
    }
    if (pa > 0xFFFFU) {
        return make_error_atom(env, "einval");
    }
    if (!acquire_fd(adap, &fd, NULL)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    uint16_t pa16 = (uint16_t)pa;
    int rc = cec_ioctl(fd, CEC_ADAP_S_PHYS_ADDR, &pa16);
    int err = errno;
    release_fd(adap);

    if (rc != 0) {
        return make_error_errno(env, err);
    }
    return ATOM_OK;
}

static ERL_NIF_TERM nif_adapter_get_log_addrs(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    cadence_adap_t *adap;
    int fd;
    if (argc != 1 || !enif_get_resource(env, argv[0], ADAP_RES_TYPE, (void **)&adap)) {
        return enif_make_badarg(env);
    }
    if (!acquire_fd(adap, &fd, NULL)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    struct cec_log_addrs la;
    memset(&la, 0, sizeof(la));
    int rc = cec_ioctl(fd, CEC_ADAP_G_LOG_ADDRS, &la);
    int err = errno;
    release_fd(adap);

    if (rc != 0) {
        return make_error_errno(env, err);
    }
    return enif_make_tuple2(env, ATOM_OK, encode_log_addrs(env, &la));
}

/*
 * adapter_set_log_addrs(adap, cec_version, vendor_id, flags, osd_name_bin,
 *                       [{primary_device_type, log_addr_type, all_device_types}, ...])
 * Passing an empty list clears all logical addresses.
 */
static ERL_NIF_TERM nif_adapter_set_log_addrs(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    cadence_adap_t *adap;
    unsigned int cec_version, vendor_id, flags, n_entries;
    ErlNifBinary osd_bin;
    int fd;

    if (argc != 6 ||
        !enif_get_resource(env, argv[0], ADAP_RES_TYPE, (void **)&adap) ||
        !enif_get_uint(env, argv[1], &cec_version) ||
        !enif_get_uint(env, argv[2], &vendor_id) ||
        !enif_get_uint(env, argv[3], &flags) ||
        !enif_inspect_iolist_as_binary(env, argv[4], &osd_bin) ||
        !enif_get_list_length(env, argv[5], &n_entries)) {
        return enif_make_badarg(env);
    }
    if (cec_version > 0xFFU || vendor_id > 0xFFFFFFU || n_entries > CEC_MAX_LOG_ADDRS) {
        return make_error_atom(env, "einval");
    }

    struct cec_log_addrs la;
    memset(&la, 0, sizeof(la));
    la.cec_version = (uint8_t)cec_version;
    la.num_log_addrs = (uint8_t)n_entries;
    la.vendor_id = vendor_id;
    la.flags = flags;

    size_t copy_len = osd_bin.size < (sizeof(la.osd_name) - 1) ? osd_bin.size : (sizeof(la.osd_name) - 1);
    if (copy_len > 0) {
        memcpy(la.osd_name, osd_bin.data, copy_len);
    }
    la.osd_name[copy_len] = '\0';

    ERL_NIF_TERM cur = argv[5];
    ERL_NIF_TERM head, tail;
    unsigned int i = 0;
    while (enif_get_list_cell(env, cur, &head, &tail)) {
        int arity;
        const ERL_NIF_TERM *elems;
        unsigned int pdt, lat, adt;
        if (!enif_get_tuple(env, head, &arity, &elems) || arity != 3 ||
            !enif_get_uint(env, elems[0], &pdt) ||
            !enif_get_uint(env, elems[1], &lat) ||
            !enif_get_uint(env, elems[2], &adt)) {
            return enif_make_badarg(env);
        }
        if (pdt > 0xFFU || lat > 0xFFU || adt > 0xFFU) {
            return make_error_atom(env, "einval");
        }
        la.primary_device_type[i] = (uint8_t)pdt;
        la.log_addr_type[i] = (uint8_t)lat;
        la.all_device_types[i] = (uint8_t)adt;
        i++;
        cur = tail;
    }

    if (!acquire_fd(adap, &fd, NULL)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    int rc = cec_ioctl(fd, CEC_ADAP_S_LOG_ADDRS, &la);
    int err = errno;
    release_fd(adap);

    if (rc != 0) {
        return make_error_errno(env, err);
    }
    return enif_make_tuple2(env, ATOM_OK, encode_log_addrs(env, &la));
}

static ERL_NIF_TERM nif_adapter_get_connector_info(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    cadence_adap_t *adap;
    int fd;
    if (argc != 1 || !enif_get_resource(env, argv[0], ADAP_RES_TYPE, (void **)&adap)) {
        return enif_make_badarg(env);
    }
    if (!acquire_fd(adap, &fd, NULL)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

#ifdef CEC_ADAP_G_CONNECTOR_INFO
    struct cec_connector_info ci;
    memset(&ci, 0, sizeof(ci));
    int rc = cec_ioctl(fd, CEC_ADAP_G_CONNECTOR_INFO, &ci);
    int err = errno;
    release_fd(adap);

    if (rc != 0) {
        return make_error_errno(env, err);
    }
    if (ci.type == CEC_CONNECTOR_TYPE_DRM) {
        ERL_NIF_TERM keys[3] = {
            enif_make_atom(env, "type"),
            enif_make_atom(env, "card_no"),
            enif_make_atom(env, "connector_id")
        };
        ERL_NIF_TERM vals[3] = {
            ATOM_DRM,
            enif_make_uint(env, ci.drm.card_no),
            enif_make_uint(env, ci.drm.connector_id)
        };
        ERL_NIF_TERM map;
        enif_make_map_from_arrays(env, keys, vals, 3, &map);
        return enif_make_tuple2(env, ATOM_OK, map);
    }
    ERL_NIF_TERM keys[1] = {enif_make_atom(env, "type")};
    ERL_NIF_TERM vals[1] = {ATOM_NONE};
    ERL_NIF_TERM map;
    enif_make_map_from_arrays(env, keys, vals, 1, &map);
    return enif_make_tuple2(env, ATOM_OK, map);
#else
    release_fd(adap);
    return make_error_atom(env, "eopnotsupp");
#endif
}

static ERL_NIF_TERM nif_adapter_transmit(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    cadence_adap_t *adap;
    ErlNifBinary msg_bin;
    unsigned int reply_opcode, timeout_ms, flags;
    int fd;

    if (argc != 5 ||
        !enif_get_resource(env, argv[0], ADAP_RES_TYPE, (void **)&adap) ||
        !enif_inspect_iolist_as_binary(env, argv[1], &msg_bin) ||
        !enif_get_uint(env, argv[2], &reply_opcode) ||
        !enif_get_uint(env, argv[3], &timeout_ms) ||
        !enif_get_uint(env, argv[4], &flags)) {
        return enif_make_badarg(env);
    }
    if (msg_bin.size == 0 || msg_bin.size > CEC_MAX_MSG_SIZE || reply_opcode > 0xFFU) {
        return make_error_atom(env, "einval");
    }
    if (!acquire_fd(adap, &fd, NULL)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    struct cec_msg msg;
    memset(&msg, 0, sizeof(msg));
    msg.len = (uint32_t)msg_bin.size;
    memcpy(msg.msg, msg_bin.data, msg_bin.size);
    msg.reply = (uint8_t)reply_opcode;
    msg.timeout = timeout_ms;
    msg.flags = flags;

    int rc = cec_ioctl(fd, CEC_TRANSMIT, &msg);
    int err = errno;
    release_fd(adap);

    if (rc != 0) {
        return make_error_errno(env, err);
    }

    ERL_NIF_TERM reply_term = ATOM_NIL;
    if ((msg.rx_status & (CEC_RX_STATUS_OK | CEC_RX_STATUS_FEATURE_ABORT)) != 0 &&
        msg.len > 0 && msg.len <= CEC_MAX_MSG_SIZE) {
        reply_term = make_binary_from_bytes(env, msg.msg, msg.len);
    }

    ERL_NIF_TERM keys[10] = {
        enif_make_atom(env, "sequence"),
        enif_make_atom(env, "tx_status"),
        enif_make_atom(env, "rx_status"),
        enif_make_atom(env, "tx_ts_ns"),
        enif_make_atom(env, "rx_ts_ns"),
        enif_make_atom(env, "tx_nack_cnt"),
        enif_make_atom(env, "tx_arb_lost_cnt"),
        enif_make_atom(env, "tx_low_drive_cnt"),
        enif_make_atom(env, "tx_error_cnt"),
        enif_make_atom(env, "reply")
    };
    ERL_NIF_TERM vals[10] = {
        enif_make_uint(env, msg.sequence),
        enif_make_uint(env, msg.tx_status),
        enif_make_uint(env, msg.rx_status),
        enif_make_uint64(env, msg.tx_ts),
        enif_make_uint64(env, msg.rx_ts),
        enif_make_uint(env, msg.tx_nack_cnt),
        enif_make_uint(env, msg.tx_arb_lost_cnt),
        enif_make_uint(env, msg.tx_low_drive_cnt),
        enif_make_uint(env, msg.tx_error_cnt),
        reply_term
    };
    ERL_NIF_TERM map;
    enif_make_map_from_arrays(env, keys, vals, 10, &map);
    return enif_make_tuple2(env, ATOM_OK, map);
}

static ERL_NIF_TERM nif_adapter_receive(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    cadence_adap_t *adap;
    unsigned int timeout_ms;
    int fd, wakeup_fd;

    if (argc != 2 ||
        !enif_get_resource(env, argv[0], ADAP_RES_TYPE, (void **)&adap) ||
        !enif_get_uint(env, argv[1], &timeout_ms)) {
        return enif_make_badarg(env);
    }
    if (timeout_ms > CADENCE_MAX_RECEIVE_TIMEOUT_MS) {
        return make_error_atom(env, "einval");
    }
    if (!acquire_fd(adap, &fd, &wakeup_fd)) {
        return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
    }

    int64_t deadline_ms = timeout_ms > 0 ? monotonic_ms() + (int64_t)timeout_ms : 0;
    struct cec_msg msg;

    for (;;) {
        if (timeout_ms > 0) {
            int64_t rem = deadline_ms - monotonic_ms();
            if (rem <= 0) {
                release_fd(adap);
                return make_error_errno(env, ETIMEDOUT);
            }

            struct pollfd wpfd[2] = {
                { .fd = fd, .events = POLLIN, .revents = 0 },
                { .fd = wakeup_fd, .events = POLLIN, .revents = 0 }
            };
            int wret = poll(wpfd, 2, (int)rem);
            if (wret == -1 && errno == EINTR) {
                continue;
            }
            if (wret < 0) {
                int err = errno;
                release_fd(adap);
                return make_error_errno(env, err);
            }
            if (wret == 0) {
                release_fd(adap);
                return make_error_errno(env, ETIMEDOUT);
            }
            if (wpfd[1].revents & POLLIN) {
                release_fd(adap);
                return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
            }
            if ((wpfd[0].revents & (POLLERR | POLLHUP | POLLNVAL)) &&
                !(wpfd[0].revents & POLLIN)) {
                release_fd(adap);
                return make_error_errno(env, ENODEV);
            }
        }

        memset(&msg, 0, sizeof(msg));
        msg.timeout = 1;

        enif_mutex_lock(adap->rx_lock);

        enif_mutex_lock(adap->lock);
        int is_closed = adap->closed;
        enif_mutex_unlock(adap->lock);
        if (is_closed) {
            enif_mutex_unlock(adap->rx_lock);
            release_fd(adap);
            return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
        }

        struct pollfd pfd[2] = {
            { .fd = fd, .events = POLLIN, .revents = 0 },
            { .fd = wakeup_fd, .events = POLLIN, .revents = 0 }
        };
        int pret;
        do {
            pret = poll(pfd, 2, 0);
        } while (pret == -1 && errno == EINTR);

        if (pret < 0) {
            int err = errno;
            enif_mutex_unlock(adap->rx_lock);
            release_fd(adap);
            return make_error_errno(env, err);
        }
        if (pfd[1].revents & POLLIN) {
            enif_mutex_unlock(adap->rx_lock);
            release_fd(adap);
            return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
        }
        if (pret == 0 || !(pfd[0].revents & POLLIN)) {
            enif_mutex_unlock(adap->rx_lock);
            if (timeout_ms == 0) {
                release_fd(adap);
                return make_error_errno(env, EAGAIN);
            }
            continue;
        }

        int rc = cec_ioctl(fd, CEC_RECEIVE, &msg);
        int err = errno;
        enif_mutex_unlock(adap->rx_lock);

        if (rc != 0) {
            if (timeout_ms == 0 && err == ETIMEDOUT) {
                release_fd(adap);
                return make_error_errno(env, EAGAIN);
            }
            if ((err == ETIMEDOUT || err == EAGAIN) && timeout_ms > 0) {
                enif_mutex_lock(adap->lock);
                int closed_now = adap->closed;
                enif_mutex_unlock(adap->lock);
                if (closed_now) {
                    release_fd(adap);
                    return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
                }
                continue;
            }
            release_fd(adap);
            return make_error_errno(env, err);
        }

        break;
    }

    release_fd(adap);

    uint32_t len = msg.len <= CEC_MAX_MSG_SIZE ? msg.len : CEC_MAX_MSG_SIZE;
    ERL_NIF_TERM keys[4] = {
        enif_make_atom(env, "sequence"),
        enif_make_atom(env, "rx_status"),
        enif_make_atom(env, "rx_ts_ns"),
        enif_make_atom(env, "raw")
    };
    ERL_NIF_TERM vals[4] = {
        enif_make_uint(env, msg.sequence),
        enif_make_uint(env, msg.rx_status),
        enif_make_uint64(env, msg.rx_ts),
        make_binary_from_bytes(env, msg.msg, len)
    };
    ERL_NIF_TERM map;
    enif_make_map_from_arrays(env, keys, vals, 4, &map);
    return enif_make_tuple2(env, ATOM_OK, map);
}

static ERL_NIF_TERM nif_adapter_dequeue_event(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    cadence_adap_t *adap;
    int fd, wakeup_fd;
    if (argc != 1 || !enif_get_resource(env, argv[0], ADAP_RES_TYPE, (void **)&adap)) {
        return enif_make_badarg(env);
    }
    if (!acquire_fd(adap, &fd, &wakeup_fd)) {
        return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
    }

    struct cec_event ev;
    memset(&ev, 0, sizeof(ev));

    enif_mutex_lock(adap->dq_lock);

    enif_mutex_lock(adap->lock);
    int is_closed = adap->closed;
    enif_mutex_unlock(adap->lock);
    if (is_closed) {
        enif_mutex_unlock(adap->dq_lock);
        release_fd(adap);
        return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
    }

    struct pollfd pfd[2] = {
        { .fd = fd, .events = POLLPRI, .revents = 0 },
        { .fd = wakeup_fd, .events = POLLIN, .revents = 0 }
    };
    int pret;
    do {
        pret = poll(pfd, 2, 0);
    } while (pret == -1 && errno == EINTR);
    if (pret < 0) {
        int err = errno;
        enif_mutex_unlock(adap->dq_lock);
        release_fd(adap);
        return make_error_errno(env, err);
    }
    if (pfd[1].revents & POLLIN) {
        enif_mutex_unlock(adap->dq_lock);
        release_fd(adap);
        return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
    }
    if (pret == 0 || !(pfd[0].revents & POLLPRI)) {
        enif_mutex_unlock(adap->dq_lock);
        release_fd(adap);
        return make_error_errno(env, EAGAIN);
    }
    int rc = cec_ioctl(fd, CEC_DQEVENT, &ev);
    int err = errno;
    enif_mutex_unlock(adap->dq_lock);
    release_fd(adap);

    if (rc != 0) {
        return make_error_errno(env, err);
    }

    if (ev.event == CEC_EVENT_STATE_CHANGE) {
        ERL_NIF_TERM keys[5] = {
            enif_make_atom(env, "type"),
            enif_make_atom(env, "ts_ns"),
            enif_make_atom(env, "flags"),
            enif_make_atom(env, "phys_addr"),
            enif_make_atom(env, "log_addr_mask")
        };
        ERL_NIF_TERM vals[5] = {
            ATOM_STATE_CHANGE,
            enif_make_uint64(env, ev.ts),
            enif_make_uint(env, ev.flags),
            enif_make_uint(env, ev.state_change.phys_addr),
            enif_make_uint(env, ev.state_change.log_addr_mask)
        };
        ERL_NIF_TERM map;
        enif_make_map_from_arrays(env, keys, vals, 5, &map);
        return enif_make_tuple2(env, ATOM_OK, map);
    }

    if (ev.event == CEC_EVENT_LOST_MSGS) {
        ERL_NIF_TERM keys[4] = {
            enif_make_atom(env, "type"),
            enif_make_atom(env, "ts_ns"),
            enif_make_atom(env, "flags"),
            enif_make_atom(env, "lost_msgs")
        };
        ERL_NIF_TERM vals[4] = {
            ATOM_LOST_MSGS,
            enif_make_uint64(env, ev.ts),
            enif_make_uint(env, ev.flags),
            enif_make_uint(env, ev.lost_msgs.lost_msgs)
        };
        ERL_NIF_TERM map;
        enif_make_map_from_arrays(env, keys, vals, 4, &map);
        return enif_make_tuple2(env, ATOM_OK, map);
    }

    ERL_NIF_TERM type_atom = ATOM_UNKNOWN;
    switch (ev.event) {
#ifdef CEC_EVENT_PIN_CEC_LOW
        case CEC_EVENT_PIN_CEC_LOW: type_atom = ATOM_PIN_CEC_LOW; break;
#endif
#ifdef CEC_EVENT_PIN_CEC_HIGH
        case CEC_EVENT_PIN_CEC_HIGH: type_atom = ATOM_PIN_CEC_HIGH; break;
#endif
#ifdef CEC_EVENT_PIN_HPD_LOW
        case CEC_EVENT_PIN_HPD_LOW: type_atom = ATOM_PIN_HPD_LOW; break;
#endif
#ifdef CEC_EVENT_PIN_HPD_HIGH
        case CEC_EVENT_PIN_HPD_HIGH: type_atom = ATOM_PIN_HPD_HIGH; break;
#endif
#ifdef CEC_EVENT_PIN_5V_LOW
        case CEC_EVENT_PIN_5V_LOW: type_atom = ATOM_PIN_5V_LOW; break;
#endif
#ifdef CEC_EVENT_PIN_5V_HIGH
        case CEC_EVENT_PIN_5V_HIGH: type_atom = ATOM_PIN_5V_HIGH; break;
#endif
        default: break;
    }

    ERL_NIF_TERM keys[4] = {
        enif_make_atom(env, "type"),
        enif_make_atom(env, "raw_event"),
        enif_make_atom(env, "ts_ns"),
        enif_make_atom(env, "flags")
    };
    ERL_NIF_TERM vals[4] = {
        type_atom,
        enif_make_uint(env, ev.event),
        enif_make_uint64(env, ev.ts),
        enif_make_uint(env, ev.flags)
    };
    ERL_NIF_TERM map;
    enif_make_map_from_arrays(env, keys, vals, 4, &map);
    return enif_make_tuple2(env, ATOM_OK, map);
}

static ERL_NIF_TERM nif_adapter_watch_start(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    cadence_adap_t *adap;
    ErlNifPid self_pid;
    if (argc != 1 ||
        !enif_get_resource(env, argv[0], ADAP_RES_TYPE, (void **)&adap) ||
        !enif_self(env, &self_pid)) {
        return enif_make_badarg(env);
    }

    enif_mutex_lock(adap->lock);
    if (adap->closed || adap->fd < 0) {
        enif_mutex_unlock(adap->lock);
        return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
    }
    if (adap->watching) {
        enif_mutex_unlock(adap->lock);
        return make_error_atom(env, "ebusy");
    }
    adap->watching = 1;
    adap->watch_stop = 0;
    adap->watch_armed = 1;
    drain_eventfd(adap->watch_wake_fd);
    enif_mutex_unlock(adap->lock);

    ErlNifMonitor mon;
    if (enif_monitor_process(env, adap, &self_pid, &mon) != 0) {
        enif_mutex_lock(adap->lock);
        adap->watching = 0;
        adap->watch_armed = 0;
        enif_mutex_unlock(adap->lock);
        return make_error_atom(env, "noproc");
    }

    enif_keep_resource(adap);

    enif_mutex_lock(adap->lock);
    if (adap->closed || adap->fd < 0) {
        adap->watching = 0;
        adap->watch_armed = 0;
        enif_mutex_unlock(adap->lock);
        enif_demonitor_process(env, adap, &mon);
        enif_release_resource(adap);
        return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
    }

    adap->watch_pid = self_pid;
    adap->watch_mon = mon;
    adap->has_watch_mon = 1;

    ErlNifTid tid;
    char tname[] = "cadence_watch";
    if (enif_thread_create(tname, &tid, watcher_thread_main, adap, NULL) != 0) {
        adap->watching = 0;
        adap->watch_armed = 0;
        adap->has_watch_mon = 0;
        enif_mutex_unlock(adap->lock);
        enif_demonitor_process(env, adap, &mon);
        enif_release_resource(adap);
        return make_error_atom(env, "enomem");
    }
    adap->watch_tid = tid;
    adap->has_watch_tid = 1;
    enif_mutex_unlock(adap->lock);

    return ATOM_OK;
}

static ERL_NIF_TERM nif_adapter_watch_arm(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    cadence_adap_t *adap;
    if (argc != 1 || !enif_get_resource(env, argv[0], ADAP_RES_TYPE, (void **)&adap)) {
        return enif_make_badarg(env);
    }

    enif_mutex_lock(adap->lock);
    if (adap->closed || adap->fd < 0) {
        enif_mutex_unlock(adap->lock);
        return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
    }
    if (!adap->watching || adap->watch_stop) {
        enif_mutex_unlock(adap->lock);
        return make_error_atom(env, "not_watching");
    }
    adap->watch_armed = 1;
    enif_cond_signal(adap->watch_cond);
    enif_mutex_unlock(adap->lock);

    return ATOM_OK;
}

static ERL_NIF_TERM nif_adapter_watch_stop(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    cadence_adap_t *adap;
    if (argc != 1 || !enif_get_resource(env, argv[0], ADAP_RES_TYPE, (void **)&adap)) {
        return enif_make_badarg(env);
    }

    int should_join = 0;
    int should_demonitor = 0;
    ErlNifTid tid_to_join;
    ErlNifMonitor mon_to_remove;

    enif_mutex_lock(adap->lock);
    adap->watch_stop = 1;
    adap->watch_armed = 0;
    if (adap->has_watch_mon) {
        mon_to_remove = adap->watch_mon;
        adap->has_watch_mon = 0;
        should_demonitor = 1;
    }
    if (adap->has_watch_tid) {
        tid_to_join = adap->watch_tid;
        adap->has_watch_tid = 0;
        should_join = 1;
    }
    enif_cond_broadcast(adap->watch_cond);
    signal_eventfd(adap->watch_wake_fd);
    enif_mutex_unlock(adap->lock);

    if (should_demonitor) {
        enif_demonitor_process(env, adap, &mon_to_remove);
    }
    if (should_join) {
        enif_thread_join(tid_to_join, NULL);
        enif_mutex_lock(adap->lock);
        adap->watching = 0;
        if (!adap->closed) {
            adap->watch_stop = 0;
            drain_eventfd(adap->watch_wake_fd);
        }
        enif_cond_broadcast(adap->watch_cond);
        enif_mutex_unlock(adap->lock);
    }

    return ATOM_OK;
}

static int init_nif_state(ErlNifEnv *env, ErlNifResourceFlags flags) {
    ErlNifResourceTypeInit adap_init = {
        .dtor = adap_res_dtor,
        .stop = NULL,
        .down = adap_res_down,
        .members = 3,
        .dyncall = NULL
    };
    ADAP_RES_TYPE = enif_init_resource_type(env, "cadence_cec_adapter", &adap_init, flags, NULL);
    if (!ADAP_RES_TYPE) return -1;

    ATOM_OK = enif_make_atom(env, "ok");
    ATOM_ERROR = enif_make_atom(env, "error");
    ATOM_NIL = enif_make_atom(env, "nil");
    ATOM_CLOSED = enif_make_atom(env, "closed");
    ATOM_CADENCE_READY = enif_make_atom(env, "cadence_ready");
    ATOM_RX = enif_make_atom(env, "rx");
    ATOM_EVENT = enif_make_atom(env, "event");
    ATOM_HUP = enif_make_atom(env, "hup");
    ATOM_STATE_CHANGE = enif_make_atom(env, "state_change");
    ATOM_LOST_MSGS = enif_make_atom(env, "lost_msgs");
    ATOM_PIN_CEC_LOW = enif_make_atom(env, "pin_cec_low");
    ATOM_PIN_CEC_HIGH = enif_make_atom(env, "pin_cec_high");
    ATOM_PIN_HPD_LOW = enif_make_atom(env, "pin_hpd_low");
    ATOM_PIN_HPD_HIGH = enif_make_atom(env, "pin_hpd_high");
    ATOM_PIN_5V_LOW = enif_make_atom(env, "pin_5v_low");
    ATOM_PIN_5V_HIGH = enif_make_atom(env, "pin_5v_high");
    ATOM_UNKNOWN = enif_make_atom(env, "unknown");
    ATOM_NONE = enif_make_atom(env, "none");
    ATOM_DRM = enif_make_atom(env, "drm");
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
    {"adapter_open", 2, nif_adapter_open, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"adapter_close", 1, nif_adapter_close, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"adapter_caps", 1, nif_adapter_caps, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"adapter_get_mode", 1, nif_adapter_get_mode, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"adapter_set_mode", 2, nif_adapter_set_mode, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"adapter_get_phys_addr", 1, nif_adapter_get_phys_addr, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"adapter_set_phys_addr", 2, nif_adapter_set_phys_addr, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"adapter_get_log_addrs", 1, nif_adapter_get_log_addrs, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"adapter_set_log_addrs", 6, nif_adapter_set_log_addrs, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"adapter_get_connector_info", 1, nif_adapter_get_connector_info, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"adapter_transmit", 5, nif_adapter_transmit, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"adapter_receive", 2, nif_adapter_receive, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"adapter_dequeue_event", 1, nif_adapter_dequeue_event, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"adapter_watch_start", 1, nif_adapter_watch_start, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"adapter_watch_arm", 1, nif_adapter_watch_arm, 0},
    {"adapter_watch_stop", 1, nif_adapter_watch_stop, ERL_NIF_DIRTY_JOB_IO_BOUND}
};

ERL_NIF_INIT(Elixir.Cadence.NIF, nif_funcs, nif_load, NULL, nif_upgrade, NULL)
