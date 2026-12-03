#ifndef SUBIESCOPE_CJ2534_H
#define SUBIESCOPE_CJ2534_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/* This bridge belongs in a supervised helper process, never in the UI process.
 * Native calls can block despite their timeout; the parent owns the watchdog.
 * It targets bisak/openport-j2534's native-long ABI, not a packed uint32 ABI. */
typedef struct ss_j2534 ss_j2534;
enum { SS_J2534_TIMEOUT = -2, SS_J2534_MALFORMED = -3, SS_J2534_UNAVAILABLE = -4, SS_J2534_NO_REPLY = -5,
       SS_J2534_RX_BACKLOG = -6 };
/* RX_BACKLOG is a pre-transmit refusal: validated stale ISO traffic was still
 * arriving at the bounded drain limit. The request was never sent. */

typedef void (*ss_j2534_trace)(const char *operation, long code,
                              const unsigned char *bytes, size_t count,
                              unsigned long timestamp);

ss_j2534 *ss_j2534_create(const char *library_path, char *error, size_t error_capacity);
/* The pinned single-device driver ignores pName. A nonempty name is rejected;
 * NULL selects the first adapter according to the driver's normal discovery. */
long ss_j2534_open(ss_j2534 *, const char *device_name, unsigned long baud, int extended);
/* Open a fixed 500 kbit/s raw CAN receive channel and pass filter. */
long ss_j2534_open_can(ss_j2534 *);
enum { SS_J2534_CAN_BATCH = 64 };
typedef struct {
    unsigned long id, timestamp;
    size_t length;
    unsigned char data[8];
    int is_extended;
} ss_j2534_can_frame;
/* Single device, raw CAN immediately, ISO15765 opened by the first exchange.
 * While waiting for a reply, raw batches are delivered on the same helper thread. */
typedef void (*ss_j2534_can_observer)(const ss_j2534_can_frame *, size_t);
long ss_j2534_open_mixed(ss_j2534 *, ss_j2534_can_observer);
/* Classic data frames. Empty receive windows are successful. */
long ss_j2534_read_can(ss_j2534 *, ss_j2534_can_frame *, size_t capacity, size_t *count);
/* One ISO-TP payload, with no service allowlist or interpretation except a
 * matching 7F <request service> 78 response-pending message. Payload maximum:
 * 4124 bytes, excluding the four-byte J2534 CAN address. No retransmission.
 * Response size/timestamp are zero on failure. Positive errors are native RCs;
 * native timeout 9 becomes -2, retaining the original RC in error text/trace. */
long ss_j2534_exchange(ss_j2534 *, unsigned long tx_id, unsigned long rx_id,
                       const unsigned char *request, size_t request_size,
                       unsigned char *response, size_t response_capacity,
                       size_t *response_size, unsigned long *rx_timestamp,
                       unsigned long timeout_ms);
/* Fixed read-only SSM4 identification. SS_J2534_NO_REPLY indicates a completed
 * send and an expired receive window without an ECU response or pending reply. */
long ss_j2534_identify_ssm4(ss_j2534 *, unsigned long tx_id, unsigned long rx_id,
                           unsigned char *response, size_t response_capacity,
                           size_t *response_size, unsigned long *rx_timestamp,
                           unsigned long timeout_ms);
long ss_j2534_close(ss_j2534 *);
/* No implicit disconnect/close/reset. An open library remains loaded until
 * process exit so its worker threads cannot execute unloaded code after a fault. */
void ss_j2534_destroy(ss_j2534 *);
const char *ss_j2534_error(ss_j2534 *);
const char *ss_j2534_version(ss_j2534 *);
long ss_j2534_voltage(ss_j2534 *, unsigned long *millivolts);
/* Synchronous borrowed bytes: copy them during the callback. Before native
 * calls: code=-1; after: native RC. tx/rx include address+data, never ISO-TP PCI. */
void ss_j2534_set_trace(ss_j2534 *, ss_j2534_trace);

/* Owned POSIX pipe descriptors only. These leave O_NONBLOCK enabled. Timeouts
 * are absolute monotonic budgets, including partial writes and interruptions.
 * Read: >0 bytes, 0 timeout, -1 EOF/error. Write: count, or -1 on error/timeout. */
long ss_ipc_read(int fd, unsigned char *out, size_t capacity, unsigned long timeout_ms);
long ss_ipc_write(int fd, const unsigned char *data, size_t count, unsigned long timeout_ms);
/* Verifies child ownership with waitid without reaping; never signals groups,
 * the caller, unrelated processes, or an already exited child. The caller must
 * serialize this with its own reaping of the supervised child. */
void ss_kill_process(int pid);

#ifdef __cplusplus
}
#endif
#endif
