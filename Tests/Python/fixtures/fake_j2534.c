/*
 * Synthetic J2534 shared library for SubaruKit's offline integration tests.
 * It never enumerates, opens, or communicates with any hardware.
 * This is an independently written test double, not an upstream driver.
 *
 * ABI reference (unsigned long fields, signed long return values):
 * https://github.com/bisak/openport-j2534/blob/
 * 364440ee8652035415971ab0692aa1cb80b23fae/include/j2534/j2534.h
 *
 * Build on Linux:
 *   cc -std=c11 -Wall -Wextra -Werror -shared -fPIC fake_j2534.c -o fake.so
 * Build on macOS:
 *   cc -std=c11 -Wall -Wextra -Werror -dynamiclib fake_j2534.c -o fake.dylib
 *
 * FAKE_J2534_TRACE: append one flushed JSON object per API call to this file.
 * FAKE_J2534_SCENARIO (default "normal"):
 *   normal          Valid Mode 01 data, preceded by synthetic TX echo, TX_DONE,
 *                   and first-frame indications. A short timed batch returns
 *                   ERR_TIMEOUT with its messages, as the real driver does.
 *   partial_timeout Valid data with ERR_TIMEOUT (for testing partial returns).
 *   overflow        A valid reply with ERR_BUFFER_OVERFLOW, without indications.
 *   wrong_pid       Replies only for the wrong PID; never a matching sample.
 *   stale_pid       An old/wrong-PID reply followed by a valid reply.
 *   wrong_ecu       A reply from 0x7E9, never a matching engine sample.
 *   invalid_size    A message declaring DataSize=4129 (buffer capacity is 4128).
 *   invalid_extra   A message declaring ExtraDataIndex=1, inside its CAN ID.
 *   negative        A matching-source negative response: 7F 01 12.
 *   no_response     Only TX/first-frame indications, never an ECU reply.
 *   disconnect      Read returns ERR_DEVICE_NOT_CONNECTED and zero messages.
 *   fatal           Alias of disconnect.
 *   stall           Read stalls; the application's process watchdog must act.
 *   stall_read      Alias of stall.
 *   stall_write     Write stalls before enqueueing a response.
 *   stall_open      Open stalls before assigning a device handle.
 *   crash           Read aborts the worker process, to test isolation.
 *
 * Fault scenarios start at the first non-capability request by default;
 * capability pages 00/20/40 always work. FAKE_J2534_FAIL_AFTER=N changes that
 * threshold to the Nth non-capability request (minimum 1).
 * FAKE_J2534_STALL_MS changes a stall's duration (default 30000 ms).
 * Timing is intentionally approximate; this fixture does not model CAN timing.
 *
 * The ISO15765 path accepts a padded 7E8->7E0 flow-control filter and Mode01
 * requests. The raw CAN path accepts only a pass-all filter and rejects writes.
 * On LP64 the handles exceed 32 bits to expose a truncated binding.
 */
#define _POSIX_C_SOURCE 200809L

#include <errno.h>
#include <limits.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

typedef unsigned long J_U32;

typedef struct {
    J_U32 ProtocolID;
    J_U32 RxStatus;
    J_U32 TxFlags;
    J_U32 Timestamp;
    J_U32 DataSize;
    J_U32 ExtraDataIndex;
    unsigned char Data[4128];
} PASSTHRU_MSG;

typedef struct { J_U32 Parameter, Value; } SCONFIG;
typedef struct { J_U32 NumOfParams; SCONFIG *ConfigPtr; } SCONFIG_LIST;

_Static_assert(offsetof(PASSTHRU_MSG, Data) == 6 * sizeof(J_U32),
               "J2534 message fields must use native unsigned long");
_Static_assert(sizeof(PASSTHRU_MSG) == 6 * sizeof(J_U32) + 4128,
               "J2534 message has unexpected padding");
#if ULONG_MAX > 0xffffffffUL
_Static_assert(sizeof(PASSTHRU_MSG) == 4176, "LP64 ABI size mismatch");
static const J_U32 device_id = 0x100000011UL;
static const J_U32 channel_id = 0x100000022UL;
static const J_U32 filter_id = 0x100000033UL;
#else
_Static_assert(sizeof(PASSTHRU_MSG) == 4152, "32-bit long ABI mismatch");
static const J_U32 device_id = 17UL;
static const J_U32 channel_id = 34UL;
static const J_U32 filter_id = 51UL;
#endif

enum {
    OK = 0, NOT_SUPPORTED = 1, INVALID_CHANNEL = 2, NULL_PARAMETER = 4,
    FAILED = 7, DISCONNECTED = 8, TIMEOUT = 9, INVALID_MSG = 10,
    BUFFER_EMPTY = 16, BUFFER_OVERFLOW = 18, INVALID_DEVICE = 26,
    ISO15765 = 6, FLOW_CONTROL_FILTER = 3, FRAME_PAD = 0x40,
    TX_MSG_TYPE = 1, START_OF_MESSAGE = 2, TX_DONE = 8,
    SET_CONFIG = 2, READ_VBATT = 3, CLEAR_RX_BUFFER = 8
};

static int opened, connected, filtered, dead, listening;
static int last_request_is_capability = 1;
static unsigned live_requests, read_calls;
static J_U32 ticks;
static PASSTHRU_MSG queue[32];
static size_t queued;
static char last_error[80] = "synthetic fixture: no error";

static void pause_ms(unsigned long ms)
{
    struct timespec wanted = {(time_t)(ms / 1000), (long)(ms % 1000) * 1000000L};
    while (nanosleep(&wanted, &wanted) != 0 && errno == EINTR) {}
}

static unsigned long positive_env(const char *key, unsigned long fallback)
{
    const char *value = getenv(key);
    char *end = NULL;
    unsigned long result;
    if (!value || !*value) return fallback;
    errno = 0;
    result = strtoul(value, &end, 10);
    if (errno || !end || *end || result == 0) return fallback;
    return result;
}

static const char *scenario(void)
{
    const char *value = getenv("FAKE_J2534_SCENARIO");
    return value && *value ? value : "normal";
}

static int is_scenario(const char *name) { return strcmp(scenario(), name) == 0; }

static int fault_active(void)
{
    return listening || (!last_request_is_capability &&
                         live_requests >= positive_env("FAKE_J2534_FAIL_AFTER", 1));
}

static void stall(void)
{
    pause_ms(positive_env("FAKE_J2534_STALL_MS", 30000));
}

static FILE *trace_begin(const char *api)
{
    const char *path = getenv("FAKE_J2534_TRACE");
    FILE *file;
    if (!path || !*path) return NULL;
    file = fopen(path, "a");
    if (!file) return NULL;
    fprintf(file, "{\"synthetic\":true,\"api\":\"%s\"", api);
    return file;
}

static void trace_end(FILE *file)
{
    if (!file) return;
    fputs("}\n", file);
    fflush(file);
    fclose(file);
}

static void trace_call(const char *api)
{
    trace_end(trace_begin(api));
}

static long failure(long code, const char *message)
{
    snprintf(last_error, sizeof last_error, "synthetic fixture: %s", message);
    return code;
}

static int valid_channel(J_U32 channel)
{
    return opened && connected && channel == channel_id;
}

static uint32_t identifier(const PASSTHRU_MSG *message)
{
    return ((uint32_t)message->Data[0] << 24) |
           ((uint32_t)message->Data[1] << 16) |
           ((uint32_t)message->Data[2] << 8) | message->Data[3];
}

static void enqueue(uint32_t id, J_U32 status, const unsigned char *data, size_t length)
{
    PASSTHRU_MSG *message;
    if (queued >= sizeof queue / sizeof queue[0] || length > 4124) abort();
    message = &queue[queued++];
    memset(message, 0, sizeof *message);
    message->ProtocolID = ISO15765;
    message->RxStatus = status;
    message->Timestamp = ++ticks * 1000;
    message->DataSize = 4 + (J_U32)length;
    message->ExtraDataIndex = status & (START_OF_MESSAGE | TX_DONE) ? 0 : message->DataSize;
    message->Data[0] = (unsigned char)(id >> 24);
    message->Data[1] = (unsigned char)(id >> 16);
    message->Data[2] = (unsigned char)(id >> 8);
    message->Data[3] = (unsigned char)id;
    if (length) memcpy(message->Data + 4, data, length);
}

static int capability(unsigned char pid)
{
    return pid == 0x00 || pid == 0x20 || pid == 0x40;
}

static size_t response(unsigned char pid, unsigned char *data)
{
    uint32_t bits = 0;
    static const unsigned char supported[] = {
        0x04, 0x05, 0x06, 0x07, 0x0B, 0x0C, 0x0D, 0x0E,
        0x0F, 0x10, 0x11, 0x20, 0x40, 0x42, 0x5C
    };
    size_t index;
    data[0] = 0x41;
    data[1] = pid;
    if (capability(pid)) {
        for (index = 0; index < sizeof supported; ++index) {
            unsigned offset = (unsigned)supported[index] - (unsigned)pid;
            if (offset >= 1 && offset <= 32) bits |= UINT32_C(1) << (32 - offset);
        }
        data[2] = (unsigned char)(bits >> 24);
        data[3] = (unsigned char)(bits >> 16);
        data[4] = (unsigned char)(bits >> 8);
        data[5] = (unsigned char)bits;
        return 6;
    }
    switch (pid) {
    case 0x04: data[2] = 64; return 3;       /* ~25% load */
    case 0x05: data[2] = 130; return 3;      /* 90 C coolant */
    case 0x06: data[2] = 128; return 3;      /* 0% short trim */
    case 0x07: data[2] = 132; return 3;      /* 3.125% long trim */
    case 0x0B: data[2] = 100; return 3;      /* 100 kPa */
    case 0x0C: data[2] = 0x0B; data[3] = 0xB8; return 4; /* 750 rpm */
    case 0x0D: data[2] = 0; return 3;        /* stationary */
    case 0x0E: data[2] = 148; return 3;      /* 10 degrees */
    case 0x0F: data[2] = 65; return 3;       /* 25 C intake */
    case 0x10: data[2] = 0x01; data[3] = 0x2C; return 4; /* 3 g/s */
    case 0x11: data[2] = 32; return 3;
    case 0x42: data[2] = 0x36; data[3] = 0xB0; return 4; /* 14 V */
    case 0x5C: data[2] = 130; return 3;
    default: data[0] = 0x7F; data[1] = 0x01; data[2] = 0x12; return 3;
    }
}

long PassThruOpen(const void *name, J_U32 *device)
{
    FILE *file = trace_begin("PassThruOpen");
    if (file) fprintf(file, ",\"ulong_size\":%zu,\"message_size\":%zu,\"data_offset\":%zu",
                      sizeof(J_U32), sizeof(PASSTHRU_MSG), offsetof(PASSTHRU_MSG, Data));
    trace_end(file);
    (void)name;
    if (!device) return failure(NULL_PARAMETER, "null device handle");
    if (is_scenario("stall_open")) stall();
    opened = 1;
    connected = filtered = dead = listening = 0;
    queued = 0;
    live_requests = read_calls = 0;
    last_request_is_capability = 1;
    ticks = 0;
    *device = device_id;
    return OK;
}

long PassThruClose(J_U32 device)
{
    trace_call("PassThruClose");
    if (!opened || device != device_id) return failure(INVALID_DEVICE, "bad device handle");
    opened = connected = filtered = 0;
    queued = 0;
    return OK;
}

long PassThruReadVersion(J_U32 device, char *firmware, char *library, char *api)
{
    trace_call("PassThruReadVersion");
    if (!opened || device != device_id) return failure(INVALID_DEVICE, "bad device handle");
    if (!firmware || !library || !api) return failure(NULL_PARAMETER, "null version buffer");
    strcpy(firmware, "1.17.4877");
    strcpy(library, "openport-j2534 0.5.0");
    strcpy(api, "04.04");
    return OK;
}

long PassThruConnect(J_U32 device, J_U32 protocol, J_U32 flags, J_U32 baud, J_U32 *channel)
{
    FILE *file = trace_begin("PassThruConnect");
    if (file) fprintf(file, ",\"protocol\":%lu,\"flags\":%lu,\"baud\":%lu", protocol, flags, baud);
    trace_end(file);
    if (!opened || device != device_id) return failure(INVALID_DEVICE, "bad device handle");
    if (!channel) return failure(NULL_PARAMETER, "null channel handle");
    listening = protocol == 5 && flags == 0x10000800;
    if ((!listening && (protocol != ISO15765 || flags != 0)) || baud != 500000)
        return failure(FAILED, "unexpected protocol, flags or bitrate");
    if (listening && is_scenario("reject_listen"))
        return failure(NOT_SUPPORTED, "raw CAN connect flags unavailable");
    connected = 1;
    *channel = channel_id;
    return OK;
}

long PassThruDisconnect(J_U32 channel)
{
    trace_call("PassThruDisconnect");
    if (!valid_channel(channel)) return failure(INVALID_CHANNEL, "bad channel handle");
    connected = filtered = 0;
    queued = 0;
    return OK;
}

long PassThruStartMsgFilter(J_U32 channel, J_U32 type, const PASSTHRU_MSG *mask,
                           const PASSTHRU_MSG *pattern, const PASSTHRU_MSG *flow,
                           J_U32 *filter)
{
    FILE *file = trace_begin("PassThruStartMsgFilter");
    if (file) fprintf(file, ",\"type\":%lu,\"mask_size\":%lu,\"pattern_size\":%lu,\"flow_size\":%lu,\"flow_flags\":%lu",
                      type, mask ? mask->DataSize : 0, pattern ? pattern->DataSize : 0,
                      flow ? flow->DataSize : 0, flow ? flow->TxFlags : 0);
    trace_end(file);
    if (!valid_channel(channel)) return failure(INVALID_CHANNEL, "bad channel handle");
    if (listening) {
        if (!mask || !pattern || !filter || flow || type != 1 ||
            mask->ProtocolID != 5 || pattern->ProtocolID != 5 ||
            mask->DataSize != 4 || pattern->DataSize != 4 || mask->TxFlags || pattern->TxFlags ||
            identifier(mask) || identifier(pattern))
            return failure(INVALID_MSG, "expected raw CAN pass-all filter without flow control");
        filtered = 1;
        *filter = filter_id;
        if (!is_scenario("no_response")) {
            static const unsigned char bytes[] = {0x12, 0x34};
            enqueue(0x123, 0, bytes, sizeof bytes);
            enqueue(0x123, 0x100, NULL, 0); /* same number but different ID width */
            enqueue(0x123, TX_MSG_TYPE, bytes, sizeof bytes);
            for (size_t index = 0; index < queued; ++index)
                queue[index].ProtocolID = 5;
        }
        return OK;
    }
    if (!mask || !pattern || !flow || !filter) return failure(NULL_PARAMETER, "null filter argument");
    if (type != FLOW_CONTROL_FILTER || mask->ProtocolID != ISO15765 ||
        pattern->ProtocolID != ISO15765 || flow->ProtocolID != ISO15765 ||
        mask->DataSize != 4 || pattern->DataSize != 4 || flow->DataSize != 4 ||
        identifier(mask) != UINT32_MAX || identifier(pattern) != 0x7E8 ||
        identifier(flow) != 0x7E0 || flow->TxFlags != FRAME_PAD)
        return failure(INVALID_MSG, "expected padded FFFFFFFF / 7E8 / 7E0 filter");
    filtered = 1;
    *filter = filter_id;
    return OK;
}

long PassThruStopMsgFilter(J_U32 channel, J_U32 filter)
{
    trace_call("PassThruStopMsgFilter");
    if (!valid_channel(channel)) return failure(INVALID_CHANNEL, "bad channel handle");
    if (!filtered || filter != filter_id) return failure(FAILED, "bad filter handle");
    filtered = 0;
    return OK;
}

long PassThruWriteMsgs(J_U32 channel, const PASSTHRU_MSG *messages, J_U32 *count, J_U32 timeout)
{
    unsigned char payload[8];
    unsigned char pid;
    size_t length;
    FILE *file = trace_begin("PassThruWriteMsgs");
    if (file) {
        fprintf(file, ",\"timeout\":%lu,\"count\":%lu", timeout, count ? *count : 0);
        if (messages) {
            size_t index, length_to_log = messages->DataSize <= 4128 ? messages->DataSize : 0;
            fprintf(file, ",\"protocol\":%lu,\"flags\":%lu,\"size\":%lu,\"tx_hex\":\"",
                    messages->ProtocolID, messages->TxFlags, messages->DataSize);
            for (index = 0; index < length_to_log; ++index) fprintf(file, "%02x", messages->Data[index]);
            fputc('"', file);
        }
    }
    trace_end(file);
    if (!count || !messages) return failure(NULL_PARAMETER, "null write argument");
    if (*count != 1) { *count = 0; return failure(INVALID_MSG, "one request per write required"); }
    *count = 0;
    if (!valid_channel(channel)) return failure(INVALID_CHANNEL, "bad channel handle");
    if (dead) return failure(DISCONNECTED, "synthetic disconnect");
    if (listening) return failure(NOT_SUPPORTED, "no writes in raw listener tests");
    if (!filtered || messages->ProtocolID != ISO15765 || messages->TxFlags != FRAME_PAD ||
        messages->DataSize != 6 || identifier(messages) != 0x7E0 || messages->Data[4] != 0x01)
        return failure(INVALID_MSG, "only padded 000007E0 01 PID is allowed");
    pid = messages->Data[5];
    last_request_is_capability = capability(pid);
    if (!last_request_is_capability) ++live_requests;
    if (fault_active() && is_scenario("stall_write")) stall();
    length = response(pid, payload);
    *count = 1;

    if (fault_active() && (is_scenario("overflow") || is_scenario("partial_timeout"))) {
        enqueue(0x7E8, 0, payload, length);
        return OK;
    }

    if (fault_active() && (is_scenario("invalid_size") || is_scenario("invalid_extra"))) {
        enqueue(0x7E8, 0, payload, length);
        if (is_scenario("invalid_size")) queue[queued - 1].DataSize = 4129;
        else queue[queued - 1].ExtraDataIndex = 1;
        return OK;
    }

    /* Each indication is independently recognisable by its status, including
     * TX_DONE with a plausible positive payload to catch status-blind parsers. */
    enqueue(0x7E0, TX_MSG_TYPE, messages->Data + 4, 2);
    enqueue(0x7E8, TX_DONE, payload, length);
    enqueue(0x7E8, START_OF_MESSAGE, NULL, 0);

    if (fault_active()) {
        if (is_scenario("no_response")) return OK;
        if (is_scenario("negative")) {
            const unsigned char negative[] = {0x7F, 0x01, 0x12};
            enqueue(0x7E8, 0, negative, sizeof negative);
            return OK;
        }
        if (is_scenario("wrong_pid") || is_scenario("stale_pid")) {
            unsigned char old_payload[8];
            size_t old_length = response(pid == 0x0C ? 0x05 : 0x0C, old_payload);
            enqueue(0x7E8, 0, old_payload, old_length);
            if (is_scenario("wrong_pid")) return OK;
        }
        if (is_scenario("wrong_ecu")) {
            enqueue(0x7E9, 0, payload, length);
            return OK;
        }
    }
    enqueue(0x7E8, 0, payload, length);
    return OK;
}

long PassThruReadMsgs(J_U32 channel, PASSTHRU_MSG *messages, J_U32 *count, J_U32 timeout)
{
    J_U32 wanted, copied;
    long code;
    FILE *file = trace_begin("PassThruReadMsgs");
    if (file) fprintf(file, ",\"timeout\":%lu,\"capacity\":%lu,\"live_requests\":%u",
                      timeout, count ? *count : 0, live_requests);
    trace_end(file); /* Persist entry before a simulated stall or crash. */
    ++read_calls;
    if (!count) return failure(NULL_PARAMETER, "null read count");
    wanted = *count;
    *count = 0;
    if (!valid_channel(channel)) return failure(INVALID_CHANNEL, "bad channel handle");
    if (!messages && wanted) return failure(NULL_PARAMETER, "null read buffer");
    if (wanted > 256) return failure(INVALID_MSG, "read capacity exceeds synthetic limit");
    if (wanted == 0) return OK;
    if (fault_active()) {
        if (is_scenario("stall") || is_scenario("stall_read")) stall();
        if (is_scenario("crash")) abort();
        if (is_scenario("disconnect") || is_scenario("fatal")) {
            dead = 1;
            return failure(DISCONNECTED, "synthetic disconnect");
        }
    }
    if (dead) return failure(DISCONNECTED, "synthetic disconnect");
    copied = wanted < queued ? wanted : (J_U32)queued;
    if (copied) {
        memcpy(messages, queue, copied * sizeof *messages);
        queued -= copied;
        if (queued) memmove(queue, queue + copied, queued * sizeof queue[0]);
    }
    *count = copied;
    if (!copied) {
        if (timeout) pause_ms(timeout < 25 ? timeout : 25);
        code = BUFFER_EMPTY;
    } else if (fault_active() && is_scenario("overflow")) {
        code = BUFFER_OVERFLOW;
    } else if ((timeout && copied < wanted) || (fault_active() && is_scenario("partial_timeout"))) {
        code = TIMEOUT;
    } else {
        code = OK;
    }
    file = trace_begin("PassThruReadMsgs.result");
    if (file) fprintf(file, ",\"code\":%ld,\"count\":%lu", code, copied);
    trace_end(file);
    if (code != OK) return failure(code, code == TIMEOUT ? "partial timed read" :
                                   code == BUFFER_OVERFLOW ? "synthetic receive overflow" : "empty receive queue");
    return OK;
}

long PassThruIoctl(J_U32 handle, J_U32 ioctl, const void *input, void *output)
{
    FILE *file = trace_begin("PassThruIoctl");
    if (file) fprintf(file, ",\"ioctl\":%lu", ioctl);
    trace_end(file);
    if (!opened) return failure(INVALID_DEVICE, "device is closed");
    if (ioctl == READ_VBATT) {
        if (handle != device_id && !valid_channel(handle)) return failure(INVALID_DEVICE, "bad voltage handle");
        if (!output) return failure(NULL_PARAMETER, "null voltage output");
        *(J_U32 *)output = 12500;
        return OK;
    }
    if (!valid_channel(handle)) return failure(INVALID_CHANNEL, "bad channel handle");
    if (ioctl == CLEAR_RX_BUFFER) { queued = 0; return OK; }
    if (ioctl == SET_CONFIG) {
        const SCONFIG_LIST *list = input;
        J_U32 index;
        if (!list || (!list->ConfigPtr && list->NumOfParams)) return failure(NULL_PARAMETER, "null configuration");
        if (list->NumOfParams > 8) return failure(INVALID_MSG, "configuration count exceeds fixture limit");
        for (index = 0; index < list->NumOfParams; ++index) {
            J_U32 parameter = list->ConfigPtr[index].Parameter;
            if (parameter != 3 && parameter != 30 && parameter != 31)
                return failure(NOT_SUPPORTED, "only LOOPBACK/BS/STMIN configuration allowed");
        }
        return OK;
    }
    return failure(NOT_SUPPORTED, "unsupported ioctl");
}

long PassThruGetLastError(char *description)
{
    trace_call("PassThruGetLastError");
    if (!description) return NULL_PARAMETER;
    strcpy(description, last_error);
    return OK;
}

/* Expose layout facts for optional binding tests without duplicating offsets. */
J_U32 FakeJ2534SizeOfULong(void) { return (J_U32)sizeof(J_U32); }
J_U32 FakeJ2534SizeOfMessage(void) { return (J_U32)sizeof(PASSTHRU_MSG); }
J_U32 FakeJ2534OffsetOfData(void) { return (J_U32)offsetof(PASSTHRU_MSG, Data); }
