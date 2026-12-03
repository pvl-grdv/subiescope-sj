#define _POSIX_C_SOURCE 200809L
#include "CJ2534.h"
#include <errno.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32

static const char unavailable[] = "The native J2534 helper bridge is unavailable on Windows";
ss_j2534 *ss_j2534_create(const char *path, char *error, size_t capacity) {
    (void)path;
    if (error && capacity) snprintf(error, capacity, "%s", unavailable);
    return NULL;
}
long ss_j2534_open(ss_j2534 *bridge, const char *name, unsigned long baud, int extended) {
    (void)bridge; (void)name; (void)baud; (void)extended;
    return SS_J2534_UNAVAILABLE;
}
long ss_j2534_open_can(ss_j2534 *bridge) { (void)bridge; return SS_J2534_UNAVAILABLE; }
long ss_j2534_open_mixed(ss_j2534 *bridge, ss_j2534_can_observer observer) {
    (void)bridge; (void)observer; return SS_J2534_UNAVAILABLE;
}
long ss_j2534_read_can(ss_j2534 *bridge, ss_j2534_can_frame *frames, size_t capacity, size_t *count) {
    (void)bridge; (void)frames; (void)capacity;
    if (count) *count = 0;
    return SS_J2534_UNAVAILABLE;
}
long ss_j2534_exchange(ss_j2534 *bridge, unsigned long tx, unsigned long rx,
                       const unsigned char *request, size_t request_size,
                       unsigned char *response, size_t capacity, size_t *size,
                       unsigned long *stamp, unsigned long timeout) {
    (void)bridge; (void)tx; (void)rx; (void)request; (void)request_size;
    (void)response; (void)capacity; (void)timeout;
    if (size) *size = 0;
    if (stamp) *stamp = 0;
    return SS_J2534_UNAVAILABLE;
}
long ss_j2534_identify_ssm4(ss_j2534 *bridge, unsigned long tx, unsigned long rx,
                            unsigned char *response, size_t capacity, size_t *size,
                            unsigned long *stamp, unsigned long timeout) {
    return ss_j2534_exchange(bridge, tx, rx, NULL, 0, response, capacity, size, stamp, timeout);
}
long ss_j2534_close(ss_j2534 *bridge) { (void)bridge; return SS_J2534_UNAVAILABLE; }
void ss_j2534_destroy(ss_j2534 *bridge) { (void)bridge; }
const char *ss_j2534_error(ss_j2534 *bridge) { (void)bridge; return unavailable; }
const char *ss_j2534_version(ss_j2534 *bridge) { (void)bridge; return ""; }
long ss_j2534_voltage(ss_j2534 *bridge, unsigned long *voltage) {
    (void)bridge; if (voltage) *voltage = 0; return SS_J2534_UNAVAILABLE;
}
void ss_j2534_set_trace(ss_j2534 *bridge, ss_j2534_trace trace) { (void)bridge; (void)trace; }
long ss_ipc_read(int fd, unsigned char *out, size_t capacity, unsigned long timeout) {
    (void)fd; (void)out; (void)capacity; (void)timeout; return -1;
}
long ss_ipc_write(int fd, const unsigned char *data, size_t count, unsigned long timeout) {
    (void)fd; (void)data; (void)count; (void)timeout; return -1;
}
void ss_kill_process(int pid) { (void)pid; }

#else

#include <dlfcn.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

/* API layout independently declared from the J2534 interface. Verified against
 * bisak/openport-j2534 364440ee8652035415971ab0692aa1cb80b23fae,
 * include/j2534/j2534.h: six native unsigned longs, not uint32_t fields. */
typedef struct {
    unsigned long ProtocolID, RxStatus, TxFlags, Timestamp, DataSize, ExtraDataIndex;
    unsigned char Data[4128];
} native_message;

_Static_assert(offsetof(native_message, Data) == 6 * sizeof(unsigned long), "J2534 message ABI");
_Static_assert(sizeof(unsigned long) != 8 || sizeof(native_message) == 4176, "J2534 LP64 message ABI");

enum { CAN_PROTOCOL = 5, ISO15765_PROTOCOL = 6, PASS_FILTER = 1, FLOW_CONTROL_FILTER = 3,
       SNIFF_MODE = 0x10000000, CAN_ID_BOTH = 0x800, FRAME_PAD = 0x40,
       CAN_29BIT = 0x100, READ_VBATT = 3, DRAIN_BATCH = 16 };

struct ss_j2534 {
    void *library;
    int opened, connected, filter_active, extended, may_own_device, raw_connected, raw_filter_active;
    unsigned long raw_channel, raw_filter;
    ss_j2534_can_observer can_observer;
    unsigned long device, channel, filter, tx_id, rx_id;
    char error[512], version[768];
    ss_j2534_trace trace;
    long (*open)(const void *, unsigned long *);
    long (*close)(unsigned long);
    long (*connect)(unsigned long, unsigned long, unsigned long, unsigned long, unsigned long *);
    long (*disconnect)(unsigned long);
    long (*read)(unsigned long, native_message *, unsigned long *, unsigned long);
    long (*write)(unsigned long, const native_message *, unsigned long *, unsigned long);
    long (*start_filter)(unsigned long, unsigned long, const native_message *, const native_message *, const native_message *, unsigned long *);
    long (*stop_filter)(unsigned long, unsigned long);
    long (*read_version)(unsigned long, char *, char *, char *);
    long (*last_error)(char *);
    long (*ioctl)(unsigned long, unsigned long, const void *, void *);
};

static uint64_t monotonic_ms(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (uint64_t)now.tv_sec * UINT64_C(1000) + (uint64_t)now.tv_nsec / UINT64_C(1000000);
}
static uint64_t deadline_after(unsigned long timeout) {
    uint64_t now = monotonic_ms();
    return UINT64_MAX - now < (uint64_t)timeout ? UINT64_MAX : now + (uint64_t)timeout;
}
static unsigned long remaining_ms(uint64_t deadline) {
    uint64_t now = monotonic_ms();
    if (now >= deadline) return 0;
    uint64_t remaining = deadline - now;
    return remaining > ULONG_MAX ? ULONG_MAX : (unsigned long)remaining;
}
static void trace_event(ss_j2534 *bridge, const char *operation, long code,
                        const unsigned char *bytes, size_t count, unsigned long timestamp) {
    if (bridge->trace) bridge->trace(operation, code, bytes, count, timestamp);
}
static long fail(ss_j2534 *bridge, long code, const char *message) {
    if (bridge) snprintf(bridge->error, sizeof(bridge->error), "%s", message);
    return code;
}
static long native_error(ss_j2534 *bridge, const char *operation, long code) {
    char detail[256] = {0};
    trace_event(bridge, "PassThruGetLastError", -1, NULL, 0, 0);
    long error_code = bridge->last_error(detail);
    trace_event(bridge, "PassThruGetLastError", error_code, NULL, 0, 0);
    detail[sizeof(detail) - 1] = '\0';
    snprintf(bridge->error, sizeof(bridge->error), "%s failed (%ld)%s%s", operation, code,
             detail[0] ? ": " : "", detail);
    return code == 9 ? SS_J2534_TIMEOUT : code;
}
static long timed_out(ss_j2534 *bridge) {
    return fail(bridge, SS_J2534_TIMEOUT, "The diagnostic request deadline expired; the request was not resent");
}
static void address_bytes(unsigned char *bytes, unsigned long id) {
    bytes[0] = (unsigned char)(id >> 24); bytes[1] = (unsigned char)(id >> 16);
    bytes[2] = (unsigned char)(id >> 8); bytes[3] = (unsigned char)id;
}
static unsigned long address_id(const unsigned char *bytes) {
    return ((unsigned long)bytes[0] << 24) | ((unsigned long)bytes[1] << 16)
        | ((unsigned long)bytes[2] << 8) | (unsigned long)bytes[3];
}
static unsigned long tx_flags(const ss_j2534 *bridge) {
    return FRAME_PAD | (bridge->extended ? CAN_29BIT : 0);
}

ss_j2534 *ss_j2534_create(const char *path, char *error, size_t capacity) {
    if (error && capacity) error[0] = '\0';
    if (!path || !path[0]) {
        if (error && capacity) snprintf(error, capacity, "A J2534 library path is required");
        return NULL;
    }
    ss_j2534 *bridge = calloc(1, sizeof(*bridge));
    if (!bridge) {
        if (error && capacity) snprintf(error, capacity, "Could not allocate the J2534 bridge");
        return NULL;
    }
    bridge->library = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!bridge->library) {
        const char *detail = dlerror();
        if (error && capacity) snprintf(error, capacity, "Could not load J2534 library: %s", detail ? detail : "unknown loader error");
        free(bridge);
        return NULL;
    }
#define LOAD(member, symbol) do { \
    dlerror(); \
    void *resolved = dlsym(bridge->library, symbol); \
    const char *symbol_error = dlerror(); \
    if (symbol_error || !resolved) { \
        if (error && capacity) snprintf(error, capacity, "Missing J2534 symbol %s: %s", symbol, symbol_error ? symbol_error : "symbol is null"); \
        dlclose(bridge->library); free(bridge); return NULL; \
    } \
    _Static_assert(sizeof(bridge->member) == sizeof(resolved), "POSIX function pointer ABI"); \
    memcpy(&bridge->member, &resolved, sizeof(resolved)); \
} while (0)
    LOAD(open, "PassThruOpen"); LOAD(close, "PassThruClose");
    LOAD(connect, "PassThruConnect"); LOAD(disconnect, "PassThruDisconnect");
    LOAD(read, "PassThruReadMsgs"); LOAD(write, "PassThruWriteMsgs");
    LOAD(start_filter, "PassThruStartMsgFilter"); LOAD(stop_filter, "PassThruStopMsgFilter");
    LOAD(read_version, "PassThruReadVersion"); LOAD(last_error, "PassThruGetLastError");
    LOAD(ioctl, "PassThruIoctl");
#undef LOAD
    return bridge;
}

static long open_channel(ss_j2534 *bridge, const char *name, unsigned long baud, int extended, int raw_can) {
    if (!bridge) return SS_J2534_MALFORMED;
    bridge->error[0] = '\0';
    if (name && name[0]) return fail(bridge, SS_J2534_MALFORMED, "Device name selection is unsupported by the pinned single-device driver; use NULL");
    if (bridge->opened || bridge->connected || bridge->may_own_device)
        return fail(bridge, SS_J2534_MALFORMED, "The J2534 device is already open or its state is uncertain; use a new helper after a fault");
    if (!baud || baud > 0xFFFFFFFFUL || (extended != 0 && extended != 1))
        return fail(bridge, SS_J2534_MALFORMED, "Invalid J2534 baud rate or extended-ID selection");
    /* A failing native open may already have started library worker threads.
     * Only an explicit successful close proves that unloading is safe. */
    bridge->may_own_device = 1;
    trace_event(bridge, "PassThruOpen", -1, NULL, 0, 0);
    long code = bridge->open(NULL, &bridge->device);
    trace_event(bridge, "PassThruOpen", code, NULL, 0, 0);
    if (code) return native_error(bridge, "PassThruOpen", code);
    bridge->opened = 1;
    bridge->extended = extended;
    trace_event(bridge, "PassThruConnect", -1, NULL, 0, 0);
    code = bridge->connect(bridge->device, raw_can ? CAN_PROTOCOL : ISO15765_PROTOCOL,
                           raw_can ? SNIFF_MODE | CAN_ID_BOTH : (extended ? CAN_29BIT : 0),
                           baud, raw_can ? &bridge->raw_channel : &bridge->channel);
    trace_event(bridge, "PassThruConnect", code, NULL, 0, 0);
    if (code) return native_error(bridge, "PassThruConnect", code);
    if (raw_can) bridge->raw_connected = 1;
    else bridge->connected = 1;
    char firmware[256] = {0}, library[256] = {0}, api[256] = {0};
    trace_event(bridge, "PassThruReadVersion", -1, NULL, 0, 0);
    code = bridge->read_version(bridge->device, firmware, library, api);
    trace_event(bridge, "PassThruReadVersion", code, NULL, 0, 0);
    if (code) return native_error(bridge, "PassThruReadVersion", code);
    firmware[255] = library[255] = api[255] = '\0';
    snprintf(bridge->version, sizeof(bridge->version), "firmware=%.240s; driver=%.240s; API=%.240s", firmware, library, api);
    return 0;
}

long ss_j2534_open(ss_j2534 *bridge, const char *name, unsigned long baud, int extended) {
    return open_channel(bridge, name, baud, extended, 0);
}

long ss_j2534_open_can(ss_j2534 *bridge) {
    long code = open_channel(bridge, NULL, 500000, 0, 1);
    if (code) return code;
    native_message match_all = {0};
    match_all.ProtocolID = CAN_PROTOCOL;
    match_all.DataSize = 4;
    trace_event(bridge, "PassThruStartMsgFilter", -1, NULL, 0, 0);
    code = bridge->start_filter(bridge->raw_channel, PASS_FILTER, &match_all, &match_all, NULL, &bridge->raw_filter);
    trace_event(bridge, "PassThruStartMsgFilter", code, NULL, 0, 0);
    if (code) return native_error(bridge, "PassThruStartMsgFilter", code);
    bridge->raw_filter_active = 1;
    return 0;
}

long ss_j2534_open_mixed(ss_j2534 *bridge, ss_j2534_can_observer observer) {
    if (!observer) return fail(bridge, SS_J2534_MALFORMED, "A mixed session requires a raw CAN receiver");
    long code = ss_j2534_open_can(bridge);
    if (!code) bridge->can_observer = observer;
    return code;
}

static long read_can(ss_j2534 *bridge, ss_j2534_can_frame *frames, size_t capacity, size_t *count,
                     unsigned long timeout) {
    if (count) *count = 0;
    if (!bridge || !bridge->raw_connected || !bridge->raw_filter_active ||
        !frames || !count || !capacity || capacity > SS_J2534_CAN_BATCH)
        return fail(bridge, SS_J2534_MALFORMED, "Invalid raw CAN session or receive buffer");

    native_message messages[SS_J2534_CAN_BATCH] = {0};
    unsigned long received = (unsigned long)capacity;
    if (timeout) trace_event(bridge, "PassThruReadMsgs", -1, NULL, 0, 0);
    long code = bridge->read(bridge->raw_channel, messages, &received, timeout);
    if (code && code != 9 && code != 16) {
        trace_event(bridge, "PassThruReadMsgs", code, NULL, 0, 0);
        return native_error(bridge, "PassThruReadMsgs", code);
    }
    if (received > capacity)
        return fail(bridge, SS_J2534_MALFORMED, "Raw CAN read returned more frames than requested");
    size_t valid = 0;
    for (unsigned long i = 0; i < received; ++i) {
        const native_message *message = &messages[i];
        if (message->ProtocolID != CAN_PROTOCOL || message->DataSize > sizeof(message->Data)
            || message->ExtraDataIndex > message->DataSize)
            return fail(bridge, SS_J2534_MALFORMED, "Raw CAN read returned invalid protocol or message bounds");
        if (message->RxStatus & (0x01UL | 0x02UL | 0x08UL)) continue;
        unsigned long end = message->ExtraDataIndex ? message->ExtraDataIndex : message->DataSize;
        if (end < 4 || end > 12)
            return fail(bridge, SS_J2534_MALFORMED, "Invalid classic CAN frame length");
        int extended = (message->RxStatus & CAN_29BIT) != 0;
        unsigned long id = address_id(message->Data);
        if (id > (extended ? 0x1FFFFFFFUL : 0x7FFUL))
            return fail(bridge, SS_J2534_MALFORMED, "Invalid CAN identifier for the indicated width");
        ss_j2534_can_frame *frame = &frames[valid++];
        frame->id = id;
        frame->timestamp = message->Timestamp;
        frame->length = end - 4;
        frame->is_extended = extended;
        memcpy(frame->data, message->Data + 4, frame->length);
    }
    *count = valid;
    return 0;
}

long ss_j2534_read_can(ss_j2534 *bridge, ss_j2534_can_frame *frames, size_t capacity, size_t *count) {
    return read_can(bridge, frames, capacity, count, 20);
}

static long pump_raw_can(ss_j2534 *bridge) {
    ss_j2534_can_frame frames[SS_J2534_CAN_BATCH];
    size_t count;
    long code = read_can(bridge, frames, SS_J2534_CAN_BATCH, &count, 0);
    if (!code && count) bridge->can_observer(frames, count);
    return code;
}

static long configure_filter(ss_j2534 *bridge, unsigned long tx, unsigned long rx, uint64_t deadline) {
    if (bridge->filter_active && bridge->tx_id == tx && bridge->rx_id == rx) return 0;
    if (bridge->filter_active) {
        trace_event(bridge, "PassThruStopMsgFilter", -1, NULL, 0, 0);
        long code = bridge->stop_filter(bridge->channel, bridge->filter);
        trace_event(bridge, "PassThruStopMsgFilter", code, NULL, 0, 0);
        if (code) return native_error(bridge, "PassThruStopMsgFilter", code);
        bridge->filter_active = 0;
    }
    if (!remaining_ms(deadline)) return timed_out(bridge);
    native_message mask = {0}, pattern = {0}, flow = {0};
    mask.ProtocolID = pattern.ProtocolID = flow.ProtocolID = ISO15765_PROTOCOL;
    mask.TxFlags = pattern.TxFlags = flow.TxFlags = tx_flags(bridge);
    mask.DataSize = pattern.DataSize = flow.DataSize = 4;
    memset(mask.Data, 0xFF, 4);
    address_bytes(pattern.Data, rx);
    address_bytes(flow.Data, tx);
    trace_event(bridge, "PassThruStartMsgFilter", -1, pattern.Data, 4, 0);
    long code = bridge->start_filter(bridge->channel, FLOW_CONTROL_FILTER, &mask, &pattern, &flow, &bridge->filter);
    trace_event(bridge, "PassThruStartMsgFilter", code, pattern.Data, 4, 0);
    if (code) return native_error(bridge, "PassThruStartMsgFilter", code);
    bridge->filter_active = 1;
    bridge->tx_id = tx;
    bridge->rx_id = rx;
    return 0;
}

static int read_code_has_data(long code) { return code == 0 || code == 9 || code == 16 || code == 18; }

/* Validate before accessing or tracing any payload, including transmit indications. */
static long validate_message(ss_j2534 *bridge, const native_message *message, long code) {
    if (message->DataSize > sizeof(message->Data))
        return fail(bridge, SS_J2534_MALFORMED, "PassThruReadMsgs returned an oversized DataSize");
    if (message->ProtocolID != ISO15765_PROTOCOL || message->ExtraDataIndex > message->DataSize)
        return fail(bridge, SS_J2534_MALFORMED, "PassThruReadMsgs returned an invalid protocol or ExtraDataIndex");
    /* A zero-data loopback START/TX_DONE indication is valid in the pinned driver. */
    if (!(message->RxStatus & (0x01UL | 0x02UL | 0x08UL)) &&
        (message->DataSize < 4 || (message->ExtraDataIndex && message->ExtraDataIndex < 4)))
        return fail(bridge, SS_J2534_MALFORMED, "PassThruReadMsgs returned an invalid ISO15765 address or payload length");
    trace_event(bridge, "rx", code, message->Data, (size_t)message->DataSize, message->Timestamp);
    return 0;
}

static long read_messages(ss_j2534 *bridge, native_message *messages, unsigned long capacity,
                          unsigned long *count, unsigned long timeout, int draining) {
    memset(messages, 0, capacity * sizeof(*messages));
    *count = capacity;
    trace_event(bridge, "PassThruReadMsgs", -1, NULL, 0, 0);
    long code = bridge->read(bridge->channel, messages, count, timeout);
    trace_event(bridge, "PassThruReadMsgs", code, NULL, 0, 0);
    if (*count > capacity) return fail(bridge, SS_J2534_MALFORMED, "PassThruReadMsgs returned more messages than requested");
    if (!read_code_has_data(code) || (code == 18 && (draining || bridge->can_observer)))
        return native_error(bridge, "PassThruReadMsgs", code);
    for (unsigned long i = 0; i < *count; ++i) {
        long result = validate_message(bridge, &messages[i], code);
        if (result) return result;
    }
    return 0;
}

static long drain_before_send(ss_j2534 *bridge, uint64_t deadline) {
    /* bisak/openport-j2534 v0.5.0: op_device.h OP_RXQ_BYTES and op_device.c
     * op_qhdr. A finite, already queued snapshot occupies at most one MiB of
     * 24-byte headers plus payloads. Requiring a further empty read handles an
     * exactly full snapshot; continuous arrivals cannot make this unbounded. */
    const size_t rx_ring_bytes = 1024 * 1024;
    size_t bytes = 0, discarded = 0;
    native_message messages[DRAIN_BATCH];
    unsigned long remaining = remaining_ms(deadline);
    if (!remaining) return timed_out(bridge);
    /* Reserve time to send and receive. Chunking services the raw channel
     * between stale batches and avoids one IPC/native round trip per frame. */
    const uint64_t drain_deadline = deadline_after(remaining < 4 ? 1 : remaining / 4);
    for (;;) {
        unsigned long count;
        long code = read_messages(bridge, messages, DRAIN_BATCH, &count, 0, 1);
        if (code) return code;
        if (!remaining_ms(deadline)) return timed_out(bridge);
        if (!count) return 0;
        discarded += count;
        for (unsigned long i = 0; i < count; ++i) bytes += 24 + (size_t)messages[i].DataSize;
        if (bridge->can_observer) {
            code = pump_raw_can(bridge);
            if (code) return code;
        }
        if (!remaining_ms(deadline)) return timed_out(bridge);
        if (bytes > rx_ring_bytes || !remaining_ms(drain_deadline)) {
            snprintf(bridge->error, sizeof(bridge->error),
                     "Pre-send ISO15765 drain stopped after %zu queued messages without an empty read; request not sent",
                     discarded);
            return SS_J2534_RX_BACKLOG;
        }
    }
}

static long exchange(ss_j2534 *bridge, unsigned long tx, unsigned long rx,
                       const unsigned char *request, size_t request_size,
                       unsigned char *response, size_t capacity, size_t *size,
                       unsigned long *timestamp, unsigned long timeout, int allow_no_reply) {
    if (size) *size = 0;
    if (timestamp) *timestamp = 0;
    if (!bridge) return SS_J2534_MALFORMED;
    bridge->error[0] = '\0';
    if (!bridge->connected && !bridge->can_observer)
        return fail(bridge, SS_J2534_MALFORMED, "Sending requires an open ISO15765 channel");
    if (!request || !request_size || request_size > 4124 || !response || !capacity || !size || !timestamp)
        return fail(bridge, SS_J2534_MALFORMED, "Invalid request or response buffer capacity; ISO15765 payloads must be 1 to 4124 bytes");
    unsigned long max_id = bridge->extended ? 0x1FFFFFFFUL : 0x7FFUL;
    if (tx > max_id || rx > max_id) return fail(bridge, SS_J2534_MALFORMED, "CAN address exceeds the configured 11-bit or 29-bit identifier width");
    uint64_t deadline = deadline_after(timeout);
    if (!remaining_ms(deadline)) return timed_out(bridge);
    if (!bridge->connected) {
        trace_event(bridge, "PassThruConnect(ISO15765)", -1, NULL, 0, 0);
        long connect_code = bridge->connect(bridge->device, ISO15765_PROTOCOL, 0, 500000, &bridge->channel);
        trace_event(bridge, "PassThruConnect(ISO15765)", connect_code, NULL, 0, 0);
        if (connect_code) return native_error(bridge, "PassThruConnect(ISO15765)", connect_code);
        bridge->connected = 1;
    }
    long code = configure_filter(bridge, tx, rx, deadline);
    if (code) return code;
    code = drain_before_send(bridge, deadline);
    if (code) return code;
    unsigned long remaining = remaining_ms(deadline);
    if (!remaining) return timed_out(bridge);
    native_message outgoing = {0};
    outgoing.ProtocolID = ISO15765_PROTOCOL;
    outgoing.TxFlags = tx_flags(bridge);
    outgoing.DataSize = (unsigned long)request_size + 4;
    address_bytes(outgoing.Data, tx);
    memcpy(outgoing.Data + 4, request, request_size);
    unsigned long written = 1;
    trace_event(bridge, "PassThruWriteMsgs", -1, outgoing.Data, (size_t)outgoing.DataSize, 0);
    code = bridge->write(bridge->channel, &outgoing, &written, remaining);
    trace_event(bridge, "PassThruWriteMsgs", code, outgoing.Data, (size_t)outgoing.DataSize, 0);
    trace_event(bridge, "tx", code, outgoing.Data, (size_t)outgoing.DataSize, 0);
    if (written > 1 || (!code && written != 1)) return fail(bridge, SS_J2534_MALFORMED, "PassThruWriteMsgs returned an invalid message count");
    if (code) return native_error(bridge, "PassThruWriteMsgs", code);

    int response_pending = 0;
    // Service both receive queues serially. No vendor entry point is called
    // concurrently, and a slow ECU does not suspend delivery of broadcasts.
    const unsigned long read_slice = bridge->can_observer ? 5 : 50;
    for (;;) {
        if (bridge->can_observer) {
            code = pump_raw_can(bridge);
            if (code) return code;
        }
        remaining = remaining_ms(deadline);
        if (!remaining)
            return allow_no_reply && !response_pending ? SS_J2534_NO_REPLY : timed_out(bridge);
        native_message incoming;
        unsigned long count;
        code = read_messages(bridge, &incoming, 1, &count, remaining < read_slice ? remaining : read_slice, 0);
        if (code) return code;
        if (monotonic_ms() > deadline)
            return allow_no_reply && !response_pending && !count ? SS_J2534_NO_REPLY : timed_out(bridge);
        if (!count) {
            /* Defend against a driver that returns an empty result immediately. */
            struct timespec pause = {0, 1000000L};
            nanosleep(&pause, NULL);
            continue;
        }
        if (incoming.RxStatus & (0x01UL | 0x02UL | 0x08UL)) continue;
        if (address_id(incoming.Data) != rx) continue;
        size_t end = (size_t)(incoming.ExtraDataIndex ? incoming.ExtraDataIndex : incoming.DataSize);
        if (end <= 4) return fail(bridge, SS_J2534_MALFORMED, "ISO15765 response has no payload");
        const unsigned char *payload = incoming.Data + 4;
        size_t payload_size = end - 4;
        if (payload_size >= 3 && payload[0] == 0x7F && payload[1] == request[0] && payload[2] == 0x78) {
            if (payload_size != 3) return fail(bridge, SS_J2534_MALFORMED, "Response-pending message has trailing bytes");
            response_pending = 1;
            continue;
        }
        if (payload_size > capacity) return fail(bridge, SS_J2534_MALFORMED, "ISO15765 response exceeds the caller's buffer capacity");
        memcpy(response, payload, payload_size);
        *size = payload_size;
        *timestamp = incoming.Timestamp;
        return 0;
    }
}

long ss_j2534_exchange(ss_j2534 *bridge, unsigned long tx, unsigned long rx,
                       const unsigned char *request, size_t request_size,
                       unsigned char *response, size_t capacity, size_t *size,
                       unsigned long *timestamp, unsigned long timeout) {
    return exchange(bridge, tx, rx, request, request_size, response, capacity, size, timestamp, timeout, 0);
}

long ss_j2534_identify_ssm4(ss_j2534 *bridge, unsigned long tx, unsigned long rx,
                            unsigned char *response, size_t capacity, size_t *size,
                            unsigned long *timestamp, unsigned long timeout) {
    static const unsigned char request[] = {0x22, 0xF1, 0x00};
    return exchange(bridge, tx, rx, request, sizeof(request), response, capacity, size, timestamp, timeout, 1);
}

long ss_j2534_close(ss_j2534 *bridge) {
    if (!bridge) return SS_J2534_MALFORMED;
    bridge->can_observer = NULL;
    long first_error = 0;
    char detail[sizeof(bridge->error)] = {0};
    bridge->error[0] = '\0';
#define CLOSE_CALL(operation, invocation) do { \
    trace_event(bridge, operation, -1, NULL, 0, 0); \
    long close_code = (invocation); \
    trace_event(bridge, operation, close_code, NULL, 0, 0); \
    if (close_code && !first_error) { \
        first_error = native_error(bridge, operation, close_code); \
        memcpy(detail, bridge->error, sizeof(detail)); \
    } \
} while (0)
    if (bridge->filter_active) {
        CLOSE_CALL("PassThruStopMsgFilter", bridge->stop_filter(bridge->channel, bridge->filter));
        bridge->filter_active = 0;
    }
    if (bridge->connected) {
        CLOSE_CALL("PassThruDisconnect", bridge->disconnect(bridge->channel));
        bridge->connected = 0;
    }
    if (bridge->raw_filter_active) {
        CLOSE_CALL("PassThruStopMsgFilter", bridge->stop_filter(bridge->raw_channel, bridge->raw_filter));
        bridge->raw_filter_active = 0;
    }
    if (bridge->raw_connected) {
        CLOSE_CALL("PassThruDisconnect", bridge->disconnect(bridge->raw_channel));
        bridge->raw_connected = 0;
    }
    if (bridge->opened) {
        long device_close_code = 0;
        CLOSE_CALL("PassThruClose", (device_close_code = bridge->close(bridge->device)));
        /* The pinned driver closes its session even when reset reports failure. */
        bridge->opened = 0;
        if (!device_close_code) bridge->may_own_device = 0;
    }
#undef CLOSE_CALL
    if (first_error) memcpy(bridge->error, detail, sizeof(detail));
    return first_error;
}

void ss_j2534_destroy(ss_j2534 *bridge) {
    if (!bridge) return;
    if (!bridge->may_own_device) dlclose(bridge->library);
    free(bridge);
}
const char *ss_j2534_error(ss_j2534 *bridge) { return bridge ? bridge->error : "Invalid J2534 bridge"; }
const char *ss_j2534_version(ss_j2534 *bridge) { return bridge ? bridge->version : ""; }
void ss_j2534_set_trace(ss_j2534 *bridge, ss_j2534_trace trace) { if (bridge) bridge->trace = trace; }
long ss_j2534_voltage(ss_j2534 *bridge, unsigned long *millivolts) {
    if (millivolts) *millivolts = 0;
    if (!bridge) return SS_J2534_MALFORMED;
    bridge->error[0] = '\0';
    if (!bridge->opened || !millivolts) return fail(bridge, SS_J2534_MALFORMED, "An open device and voltage output are required");
    trace_event(bridge, "PassThruIoctl(READ_VBATT)", -1, NULL, 0, 0);
    long code = bridge->ioctl(bridge->device, READ_VBATT, NULL, millivolts);
    trace_event(bridge, "PassThruIoctl(READ_VBATT)", code, NULL, 0, 0);
    if (code) { *millivolts = 0; return native_error(bridge, "PassThruIoctl(READ_VBATT)", code); }
    return 0;
}

static int nonblocking(int fd) {
    int flags = fcntl(fd, F_GETFL);
    return flags >= 0 && ((flags & O_NONBLOCK) || fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0);
}
static int wait_pipe(int fd, short events, uint64_t deadline) {
    for (;;) {
        unsigned long left = remaining_ms(deadline);
        struct pollfd descriptor = {fd, events, 0};
        int result = poll(&descriptor, 1, left > INT_MAX ? INT_MAX : (int)left);
        if (result > 0) {
            if (descriptor.revents & POLLNVAL) { errno = EBADF; return -1; }
            if (descriptor.revents & (events | POLLHUP | POLLERR)) return 1;
        } else if (result == 0) {
            if (!remaining_ms(deadline)) return 0;
        } else if (errno != EINTR) {
            return -1;
        }
        if (!remaining_ms(deadline)) return 0;
    }
}

long ss_ipc_read(int fd, unsigned char *out, size_t capacity, unsigned long timeout) {
    if (fd < 0 || !out || !capacity || capacity > LONG_MAX) { errno = EINVAL; return -1; }
    if (!nonblocking(fd)) return -1;
    uint64_t deadline = deadline_after(timeout);
    int first_attempt = 1;
    for (;;) {
        if (!first_attempt && !remaining_ms(deadline)) return 0;
        first_attempt = 0;
        ssize_t count = read(fd, out, capacity);
        if (count > 0) return (long)count;
        if (count == 0) return -1;
        if (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK) return -1;
        int ready = wait_pipe(fd, POLLIN, deadline);
        if (ready <= 0) return ready;
    }
}

long ss_ipc_write(int fd, const unsigned char *data, size_t count, unsigned long timeout) {
    if (fd < 0 || (!data && count) || count > LONG_MAX) { errno = EINVAL; return -1; }
    if (!count) return 0;
    if (!nonblocking(fd)) return -1;
    /* Block SIGPIPE only on this thread and consume only the signal generated
     * by our failed write. Do not alter the application's global disposition. */
    sigset_t set, previous, pending;
    sigemptyset(&set); sigaddset(&set, SIGPIPE);
    int mask_error = pthread_sigmask(SIG_BLOCK, &set, &previous);
    if (mask_error) { errno = mask_error; return -1; }
    int was_pending = sigpending(&pending) == 0 && sigismember(&pending, SIGPIPE);
    uint64_t deadline = deadline_after(timeout);
    size_t offset = 0;
    long result = -1;
    for (;;) {
        ssize_t written = write(fd, data + offset, count - offset);
        if (written > 0) {
            offset += (size_t)written;
            if (offset == count) { result = (long)count; break; }
        } else if (written < 0 && errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK) {
            break;
        }
        int ready = wait_pipe(fd, POLLOUT, deadline);
        if (ready <= 0) { if (!ready) errno = ETIMEDOUT; break; }
        if (!remaining_ms(deadline)) { errno = ETIMEDOUT; break; }
    }
    int saved_errno = errno;
    if (result < 0 && saved_errno == EPIPE && !was_pending
        && sigpending(&pending) == 0 && sigismember(&pending, SIGPIPE)) {
        int received;
        sigwait(&set, &received);
    }
    pthread_sigmask(SIG_SETMASK, &previous, NULL);
    errno = saved_errno;
    return result;
}

void ss_kill_process(int pid) {
    if (pid <= 1) return;
    siginfo_t info;
    memset(&info, 0, sizeof(info));
    if (waitid(P_PID, (id_t)pid, &info, WEXITED | WNOHANG | WNOWAIT) == 0 && info.si_pid == 0)
        (void)kill((pid_t)pid, SIGKILL);
}

#endif
