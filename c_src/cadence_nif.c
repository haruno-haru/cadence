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
#include <sys/ioctl.h>
#include <unistd.h>

typedef struct {
    ErlNifMutex *lock;
    ErlNifMutex *rx_lock;
    ErlNifMutex *dq_lock;
    int fd;
    int closed;
    int selected;
} cadence_adap_t;

static ErlNifResourceType *ADAP_RES_TYPE = NULL;

static ERL_NIF_TERM ATOM_OK;
static ERL_NIF_TERM ATOM_ERROR;
static ERL_NIF_TERM ATOM_NIL;
static ERL_NIF_TERM ATOM_CLOSED;
static ERL_NIF_TERM ATOM_READ_TAG;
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

static void adap_res_stop(ErlNifEnv *env, void *obj, ErlNifEvent event, int is_direct_call) {
    (void)env;
    (void)is_direct_call;
    cadence_adap_t *adap = (cadence_adap_t *)obj;
    enif_mutex_lock(adap->lock);
    adap->selected = 0;
    if (adap->fd == (int)event && adap->fd >= 0) {
        close(adap->fd);
        adap->fd = -1;
    }
    enif_mutex_unlock(adap->lock);
}

static void adap_res_dtor(ErlNifEnv *env, void *obj) {
    (void)env;
    cadence_adap_t *adap = (cadence_adap_t *)obj;
    if (adap->lock) {
        enif_mutex_lock(adap->lock);
        if (adap->fd >= 0) {
            close(adap->fd);
            adap->fd = -1;
        }
        adap->closed = 1;
        enif_mutex_unlock(adap->lock);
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

static int get_open_fd(cadence_adap_t *adap, int *fd_out) {
    enif_mutex_lock(adap->lock);
    int fd = adap->closed ? -1 : adap->fd;
    enif_mutex_unlock(adap->lock);
    if (fd < 0) return 0;
    *fd_out = fd;
    return 1;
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
    if (path_bin.size == 0 || path_bin.size > 4095) {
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

    cadence_adap_t *adap = enif_alloc_resource(ADAP_RES_TYPE, sizeof(cadence_adap_t));
    if (!adap) {
        close(fd);
        return make_error_atom(env, "enomem");
    }
    memset(adap, 0, sizeof(*adap));
    adap->fd = -1;
    adap->lock = enif_mutex_create("cadence_adap");
    adap->rx_lock = enif_mutex_create("cadence_adap_rx");
    adap->dq_lock = enif_mutex_create("cadence_adap_dq");
    if (!adap->lock || !adap->rx_lock || !adap->dq_lock) {
        enif_release_resource(adap);
        close(fd);
        return make_error_atom(env, "enomem");
    }
    adap->fd = fd;
    adap->closed = 0;
    adap->selected = 0;

    ERL_NIF_TERM adap_term = enif_make_resource(env, adap);
    enif_release_resource(adap);

    return enif_make_tuple2(env, ATOM_OK, enif_make_tuple2(env, adap_term, encode_caps(env, &caps)));
}

static ERL_NIF_TERM nif_adapter_close(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    cadence_adap_t *adap;
    if (argc != 1 || !enif_get_resource(env, argv[0], ADAP_RES_TYPE, (void **)&adap)) {
        return enif_make_badarg(env);
    }

    int fd_to_stop = -1;
    int was_selected = 0;

    enif_mutex_lock(adap->lock);
    if (!adap->closed && adap->fd >= 0) {
        adap->closed = 1;
        fd_to_stop = adap->fd;
        was_selected = adap->selected;
        if (!was_selected) {
            adap->fd = -1;
        }
    }
    enif_mutex_unlock(adap->lock);

    if (fd_to_stop >= 0) {
        if (was_selected) {
            int sret = enif_select(env, (ErlNifEvent)fd_to_stop, ERL_NIF_SELECT_STOP, adap, NULL, ATOM_OK);
            if (!(sret & (ERL_NIF_SELECT_STOP_CALLED | ERL_NIF_SELECT_STOP_SCHEDULED))) {
                enif_mutex_lock(adap->lock);
                if (adap->fd == fd_to_stop) {
                    close(adap->fd);
                    adap->fd = -1;
                    adap->selected = 0;
                }
                enif_mutex_unlock(adap->lock);
            }
        } else {
            close(fd_to_stop);
        }
    }
    return ATOM_OK;
}

static ERL_NIF_TERM nif_adapter_caps(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    cadence_adap_t *adap;
    int fd;
    if (argc != 1 || !enif_get_resource(env, argv[0], ADAP_RES_TYPE, (void **)&adap)) {
        return enif_make_badarg(env);
    }
    if (!get_open_fd(adap, &fd)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    struct cec_caps caps;
    memset(&caps, 0, sizeof(caps));
    if (cec_ioctl(fd, CEC_ADAP_G_CAPS, &caps) != 0) {
        return make_error_errno(env, errno);
    }
    return enif_make_tuple2(env, ATOM_OK, encode_caps(env, &caps));
}

static ERL_NIF_TERM nif_adapter_get_mode(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    cadence_adap_t *adap;
    int fd;
    if (argc != 1 || !enif_get_resource(env, argv[0], ADAP_RES_TYPE, (void **)&adap)) {
        return enif_make_badarg(env);
    }
    if (!get_open_fd(adap, &fd)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    uint32_t mode = 0;
    if (cec_ioctl(fd, CEC_G_MODE, &mode) != 0) {
        return make_error_errno(env, errno);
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
    if (!get_open_fd(adap, &fd)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    uint32_t m = mode;
    if (cec_ioctl(fd, CEC_S_MODE, &m) != 0) {
        return make_error_errno(env, errno);
    }
    return ATOM_OK;
}

static ERL_NIF_TERM nif_adapter_get_phys_addr(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    cadence_adap_t *adap;
    int fd;
    if (argc != 1 || !enif_get_resource(env, argv[0], ADAP_RES_TYPE, (void **)&adap)) {
        return enif_make_badarg(env);
    }
    if (!get_open_fd(adap, &fd)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    uint16_t pa = CEC_PHYS_ADDR_INVALID;
    if (cec_ioctl(fd, CEC_ADAP_G_PHYS_ADDR, &pa) != 0) {
        return make_error_errno(env, errno);
    }
    return enif_make_tuple2(env, ATOM_OK, enif_make_uint(env, pa));
}

static ERL_NIF_TERM nif_adapter_set_phys_addr(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    cadence_adap_t *adap;
    unsigned int pa;
    int fd;
    if (argc != 2 ||
        !enif_get_resource(env, argv[0], ADAP_RES_TYPE, (void **)&adap) ||
        !enif_get_uint(env, argv[1], &pa) ||
        pa > 0xFFFF) {
        return enif_make_badarg(env);
    }
    if (!get_open_fd(adap, &fd)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    uint16_t pa16 = (uint16_t)pa;
    if (cec_ioctl(fd, CEC_ADAP_S_PHYS_ADDR, &pa16) != 0) {
        return make_error_errno(env, errno);
    }
    return ATOM_OK;
}

static ERL_NIF_TERM nif_adapter_get_log_addrs(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    cadence_adap_t *adap;
    int fd;
    if (argc != 1 || !enif_get_resource(env, argv[0], ADAP_RES_TYPE, (void **)&adap)) {
        return enif_make_badarg(env);
    }
    if (!get_open_fd(adap, &fd)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    struct cec_log_addrs la;
    memset(&la, 0, sizeof(la));
    if (cec_ioctl(fd, CEC_ADAP_G_LOG_ADDRS, &la) != 0) {
        return make_error_errno(env, errno);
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
        !enif_get_list_length(env, argv[5], &n_entries) ||
        n_entries > CEC_MAX_LOG_ADDRS) {
        return enif_make_badarg(env);
    }
    if (!get_open_fd(adap, &fd)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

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
        la.primary_device_type[i] = (uint8_t)pdt;
        la.log_addr_type[i] = (uint8_t)lat;
        la.all_device_types[i] = (uint8_t)adt;
        i++;
        cur = tail;
    }

    if (cec_ioctl(fd, CEC_ADAP_S_LOG_ADDRS, &la) != 0) {
        return make_error_errno(env, errno);
    }
    return enif_make_tuple2(env, ATOM_OK, encode_log_addrs(env, &la));
}

static ERL_NIF_TERM nif_adapter_get_connector_info(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    cadence_adap_t *adap;
    int fd;
    if (argc != 1 || !enif_get_resource(env, argv[0], ADAP_RES_TYPE, (void **)&adap)) {
        return enif_make_badarg(env);
    }
    if (!get_open_fd(adap, &fd)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

#ifdef CEC_ADAP_G_CONNECTOR_INFO
    struct cec_connector_info ci;
    memset(&ci, 0, sizeof(ci));
    if (cec_ioctl(fd, CEC_ADAP_G_CONNECTOR_INFO, &ci) != 0) {
        return make_error_errno(env, errno);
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
    if (msg_bin.size == 0 || msg_bin.size > CEC_MAX_MSG_SIZE) {
        return make_error_atom(env, "einval");
    }
    if (!get_open_fd(adap, &fd)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);

    struct cec_msg msg;
    memset(&msg, 0, sizeof(msg));
    msg.len = (uint32_t)msg_bin.size;
    memcpy(msg.msg, msg_bin.data, msg_bin.size);
    msg.reply = (uint8_t)reply_opcode;
    msg.timeout = timeout_ms;
    msg.flags = flags;

    if (cec_ioctl(fd, CEC_TRANSMIT, &msg) != 0) {
        return make_error_errno(env, errno);
    }

    ERL_NIF_TERM reply_term = ATOM_NIL;
    if (msg.rx_status != 0 && msg.len > 0 && msg.len <= CEC_MAX_MSG_SIZE) {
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
    int fd;

    if (argc != 2 ||
        !enif_get_resource(env, argv[0], ADAP_RES_TYPE, (void **)&adap) ||
        !enif_get_uint(env, argv[1], &timeout_ms)) {
        return enif_make_badarg(env);
    }

    if (timeout_ms > 0) {
        if (!get_open_fd(adap, &fd)) return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
        int poll_ms = timeout_ms > (unsigned int)INT_MAX ? INT_MAX : (int)timeout_ms;
        struct pollfd wpfd = { .fd = fd, .events = POLLIN, .revents = 0 };
        int wret;
        do {
            wret = poll(&wpfd, 1, poll_ms);
        } while (wret == -1 && errno == EINTR);
        if (wret < 0) return make_error_errno(env, errno);
        if (wret == 0) return make_error_errno(env, ETIMEDOUT);
        if ((wpfd.revents & (POLLERR | POLLHUP | POLLNVAL)) && !(wpfd.revents & POLLIN)) {
            return make_error_errno(env, ENODEV);
        }
    }

    struct cec_msg msg;
    memset(&msg, 0, sizeof(msg));

    enif_mutex_lock(adap->rx_lock);
    if (!get_open_fd(adap, &fd)) {
        enif_mutex_unlock(adap->rx_lock);
        return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
    }
    struct pollfd pfd = { .fd = fd, .events = POLLIN, .revents = 0 };
    int pret;
    do {
        pret = poll(&pfd, 1, 0);
    } while (pret == -1 && errno == EINTR);
    if (pret < 0) {
        int err = errno;
        enif_mutex_unlock(adap->rx_lock);
        return make_error_errno(env, err);
    }
    if (pret == 0 || !(pfd.revents & POLLIN)) {
        enif_mutex_unlock(adap->rx_lock);
        return make_error_errno(env, timeout_ms > 0 ? ETIMEDOUT : EAGAIN);
    }
    if (cec_ioctl(fd, CEC_RECEIVE, &msg) != 0) {
        int err = errno;
        enif_mutex_unlock(adap->rx_lock);
        return make_error_errno(env, err);
    }
    enif_mutex_unlock(adap->rx_lock);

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
    int fd;
    if (argc != 1 || !enif_get_resource(env, argv[0], ADAP_RES_TYPE, (void **)&adap)) {
        return enif_make_badarg(env);
    }

    struct cec_event ev;
    memset(&ev, 0, sizeof(ev));

    enif_mutex_lock(adap->dq_lock);
    if (!get_open_fd(adap, &fd)) {
        enif_mutex_unlock(adap->dq_lock);
        return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
    }
    struct pollfd pfd = { .fd = fd, .events = POLLPRI, .revents = 0 };
    int pret;
    do {
        pret = poll(&pfd, 1, 0);
    } while (pret == -1 && errno == EINTR);
    if (pret < 0) {
        int err = errno;
        enif_mutex_unlock(adap->dq_lock);
        return make_error_errno(env, err);
    }
    if (pret == 0 || !(pfd.revents & POLLPRI)) {
        enif_mutex_unlock(adap->dq_lock);
        return make_error_errno(env, EAGAIN);
    }
    if (cec_ioctl(fd, CEC_DQEVENT, &ev) != 0) {
        int err = errno;
        enif_mutex_unlock(adap->dq_lock);
        return make_error_errno(env, err);
    }
    enif_mutex_unlock(adap->dq_lock);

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
        case CEC_EVENT_PIN_CEC_LOW: type_atom = ATOM_PIN_CEC_LOW; break;
        case CEC_EVENT_PIN_CEC_HIGH: type_atom = ATOM_PIN_CEC_HIGH; break;
        case CEC_EVENT_PIN_HPD_LOW: type_atom = ATOM_PIN_HPD_LOW; break;
        case CEC_EVENT_PIN_HPD_HIGH: type_atom = ATOM_PIN_HPD_HIGH; break;
#ifdef CEC_EVENT_PIN_5V_LOW
        case CEC_EVENT_PIN_5V_LOW: type_atom = ATOM_PIN_5V_LOW; break;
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

static ERL_NIF_TERM nif_adapter_select_read(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    cadence_adap_t *adap;
    if (argc != 1 || !enif_get_resource(env, argv[0], ADAP_RES_TYPE, (void **)&adap)) {
        return enif_make_badarg(env);
    }

    enif_mutex_lock(adap->lock);
    if (adap->closed || adap->fd < 0) {
        enif_mutex_unlock(adap->lock);
        return enif_make_tuple2(env, ATOM_ERROR, ATOM_CLOSED);
    }
    int ret = enif_select(env, (ErlNifEvent)adap->fd, ERL_NIF_SELECT_READ, adap, NULL, ATOM_READ_TAG);
    if (ret >= 0) {
        adap->selected = 1;
    }
    enif_mutex_unlock(adap->lock);

    if (ret < 0) {
        return make_error_atom(env, "select_failed");
    }
    return ATOM_OK;
}

static int init_nif_state(ErlNifEnv *env, ErlNifResourceFlags flags) {
    ErlNifResourceTypeInit adap_init = {
        .dtor = adap_res_dtor,
        .stop = adap_res_stop,
        .down = NULL,
        .members = 3,
        .dyncall = NULL
    };
    ADAP_RES_TYPE = enif_init_resource_type(env, "cadence_cec_adapter", &adap_init, flags, NULL);
    if (!ADAP_RES_TYPE) return -1;

    ATOM_OK = enif_make_atom(env, "ok");
    ATOM_ERROR = enif_make_atom(env, "error");
    ATOM_NIL = enif_make_atom(env, "nil");
    ATOM_CLOSED = enif_make_atom(env, "closed");
    ATOM_READ_TAG = enif_make_atom(env, "cadence_cec_read");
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
    {"adapter_open", 2, nif_adapter_open, 0},
    {"adapter_close", 1, nif_adapter_close, 0},
    {"adapter_caps", 1, nif_adapter_caps, 0},
    {"adapter_get_mode", 1, nif_adapter_get_mode, 0},
    {"adapter_set_mode", 2, nif_adapter_set_mode, 0},
    {"adapter_get_phys_addr", 1, nif_adapter_get_phys_addr, 0},
    {"adapter_set_phys_addr", 2, nif_adapter_set_phys_addr, 0},
    {"adapter_get_log_addrs", 1, nif_adapter_get_log_addrs, 0},
    {"adapter_set_log_addrs", 6, nif_adapter_set_log_addrs, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"adapter_get_connector_info", 1, nif_adapter_get_connector_info, 0},
    {"adapter_transmit", 5, nif_adapter_transmit, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"adapter_receive", 2, nif_adapter_receive, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"adapter_dequeue_event", 1, nif_adapter_dequeue_event, 0},
    {"adapter_select_read", 1, nif_adapter_select_read, 0}
};

ERL_NIF_INIT(Elixir.Cadence.NIF, nif_funcs, nif_load, NULL, nif_upgrade, NULL)
