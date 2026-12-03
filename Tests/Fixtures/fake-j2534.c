/* Synthetic J2534 library: no USB, adapter, or vehicle access. */
#define _POSIX_C_SOURCE 200809L
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <time.h>
#ifdef FAKE_MIXED_REPLY_GATE
#include <unistd.h>
#endif

typedef struct {
    unsigned long ProtocolID, RxStatus, TxFlags, Timestamp, DataSize, ExtraDataIndex;
    unsigned char Data[4128];
} fake_message;

/* A separately launched helper loads these fixture defaults in its own process. */
#ifndef FAKE_INITIAL_MODE
#define FAKE_INITIAL_MODE 0
#endif
#ifndef FAKE_INITIAL_BACKLOG
#define FAKE_INITIAL_BACKLOG 0
#endif
static int mode = FAKE_INITIAL_MODE;
static int active, read_step, raw_connected, raw_step, pending_broadcasts;
static unsigned long stale_count = FAKE_INITIAL_BACKLOG;
static unsigned long stats[16], rx_id, tx_id;
static int proved_empty;
static unsigned long drain_broadcast_count;
static fake_message last_tx, last_mask, last_pattern, last_flow;
static const unsigned long device_id = 0x100000007UL, channel_id = 0x100000009UL, raw_id = 0x10000000AUL;

void fake_reset(void) {
    mode = active = read_step = raw_connected = raw_step = pending_broadcasts = 0;
    rx_id = tx_id = stale_count = 0;
    proved_empty = 0;
    drain_broadcast_count = 0;
    memset(stats, 0, sizeof(stats));
    memset(&last_tx, 0, sizeof(last_tx));
}
unsigned long fake_drain_broadcast_count(void) { return drain_broadcast_count; }
void fake_backlog(unsigned long count) { stale_count = count; proved_empty = 0; }
void fake_mode(int value) { mode = value; }
unsigned long fake_stat(unsigned int index) { return index < 16 ? stats[index] : 0; }
size_t fake_message_size(void) { return sizeof(fake_message); }
size_t fake_data_offset(void) { return offsetof(fake_message, Data); }
const unsigned char *fake_tx(void) { return last_tx.Data; }
const unsigned char *fake_filter(unsigned int index) {
    return index == 0 ? last_mask.Data : (index == 1 ? last_pattern.Data : last_flow.Data);
}

static void pause_ms(unsigned long value) {
    struct timespec delay = { (time_t)(value / 1000), (long)(value % 1000) * 1000000L };
    nanosleep(&delay, NULL);
}
static int mixed_reply_pending(void) {
#ifdef FAKE_MIXED_REPLY_GATE
    return access(FAKE_MIXED_REPLY_GATE, F_OK) != 0;
#else
    /* In-process bridge tests release the reply when the in-flight frame is read. */
    return pending_broadcasts == 1;
#endif
}
static unsigned long address(const unsigned char *data) {
    return ((unsigned long)data[0] << 24) | ((unsigned long)data[1] << 16)
        | ((unsigned long)data[2] << 8) | data[3];
}
static void put_address(unsigned char *data, unsigned long value) {
    data[0] = (unsigned char)(value >> 24); data[1] = (unsigned char)(value >> 16);
    data[2] = (unsigned char)(value >> 8); data[3] = (unsigned char)value;
}

long PassThruOpen(const void *name, unsigned long *device) {
    ++stats[0]; stats[13] = name != NULL;
    *device = device_id;
    if (mode == 26) return 7;
    return 0;
}
long PassThruConnect(unsigned long device, unsigned long protocol, unsigned long flags,
                     unsigned long baud, unsigned long *channel) {
    if (device != device_id || (protocol != 6 && protocol != 5) || baud == 0) return 26;
    if (protocol == 5) {
        if (flags != 0x10000800UL || baud != 500000) return 10;
        raw_connected = 1;
        raw_step = pending_broadcasts = 0;
    } else if (mode == 30) { return 7; }
    ++stats[1]; stats[7] = flags; stats[8] = baud;
    *channel = protocol == 5 ? raw_id : channel_id;
    return 0;
}
long PassThruDisconnect(unsigned long channel) {
    if (channel != channel_id && channel != raw_id) return 2;
    if (channel == raw_id) raw_connected = 0;
    ++stats[5]; return 0;
}
long PassThruClose(unsigned long device) {
    if (device != device_id) return 26;
    ++stats[6]; return 0;
}
long PassThruStartMsgFilter(unsigned long channel, unsigned long kind,
                           const fake_message *mask, const fake_message *pattern,
                           const fake_message *flow, unsigned long *filter) {
    if (channel == raw_id) {
        if (!raw_connected || kind != 1 || !mask || !pattern || flow ||
            mask->ProtocolID != 5 || pattern->ProtocolID != 5 || mask->DataSize != 4 ||
            pattern->DataSize != 4 || address(mask->Data) || address(pattern->Data)) return 4;
        ++stats[3];
        *filter = 0x10000000BUL;
        return 0;
    }
    if (channel != channel_id || kind != 3 || !mask || !pattern || !flow) return 4;
    if (mask->DataSize != 4 || pattern->DataSize != 4 || flow->DataSize != 4
        || flow->ProtocolID != 6) return 10;
    ++stats[3]; last_mask = *mask; last_pattern = *pattern; last_flow = *flow;
    rx_id = address(pattern->Data); tx_id = address(flow->Data);
    stats[9] = flow->TxFlags;
    *filter = 0x10000000BUL;
    return 0;
}
long PassThruStopMsgFilter(unsigned long channel, unsigned long filter) {
    if ((channel != channel_id && channel != raw_id) || filter != 0x10000000BUL) return 22;
    if (mode == 25) return 9;
    ++stats[4]; return 0;
}
long PassThruWriteMsgs(unsigned long channel, const fake_message *message,
                      unsigned long *count, unsigned long timeout) {
    if (channel != channel_id || *count != 1 || timeout == 0) return 4;
    if (!proved_empty || stale_count) ++stats[15];
    ++stats[2]; last_tx = *message; stats[10] = message->DataSize; stats[11] = message->TxFlags;
    if (message->ProtocolID != 6 || address(message->Data) != tx_id) return 10;
    active = 1; read_step = 0;
    if (raw_connected) pending_broadcasts = 1;
    if (mode == 21) pause_ms(timeout + 5);
    if (mode == 22) *count = 0;
    if (mode == 23) *count = 2;
    if (mode == 24) return 9;
    return 0;
}
long PassThruReadMsgs(unsigned long channel, fake_message *message,
                     unsigned long *count, unsigned long timeout) {
    if (channel == raw_id) {
        if (!raw_connected || *count < 10 || (timeout != 20 && timeout != 0)) return 4;
        ++stats[12];
        if (mode == 29) { *count = 0; return 18; }
        if (pending_broadcasts) {
            if (mode == 31) { *count = 0; return 18; }
            memset(message, 0, sizeof(*message));
            message->ProtocolID = 5;
            message->DataSize = 12;
            message->Timestamp = 400 + 100 * pending_broadcasts;
            if (pending_broadcasts == 3) {
                put_address(message->Data, 0x149);
                message->Timestamp = drain_broadcast_count;
            } else {
                put_address(message->Data, pending_broadcasts == 1 ? 0x368 : 0x360);
            }
            message->Data[7] = 81;
            *count = 1;
            pending_broadcasts = 0;
            return 0;
        }
        if (raw_step++) { *count = 0; return 16; }
        memset(message, 0, 10 * sizeof(*message));
        message[0].ProtocolID = message[1].ProtocolID = 5;
        message[0].RxStatus = 1;
        message[1].RxStatus = 0x100;
        message[1].DataSize = 6;
        message[1].Timestamp = 0xFFFFFE9CUL;
        put_address(message[1].Data, 0x1ABCDE);
        message[1].Data[4] = 0xAB;
        message[1].Data[5] = 0xCD;
        const unsigned int ids[] = {0x140, 0xD4, 0x149, 0x360, 0x368, 0x140, 0x152, 0x777};
        const unsigned char payloads[][8] = {
            {0xAA, 9, 0xDC, 5, 0, 0, 0x15, 1},
            {0xE8, 3, 0xE8, 3, 0xE8, 3, 0xE8, 3},
            {0, 0, 100}, {0, 0, 101, 121, 0, 0, 8}, {0, 0x40, 0, 73},
            {0xAA, 9, 0xE8, 3, 0, 0, 0x15, 1}, {0, 0, 0, 0, 0, 0, 0, 4}, {0}
        };
        for (unsigned int i = 0; i < sizeof(ids) / sizeof(ids[0]); ++i) {
            fake_message *frame = &message[i + 2];
            frame->ProtocolID = 5;
            frame->DataSize = 12;
            frame->Timestamp = (0xFFFFFF00UL + 100 * i) & 0xFFFFFFFFUL;
            put_address(frame->Data, ids[i]);
            memcpy(frame->Data + 4, payloads[i], 8);
        }
        *count = 10;
        return 0;
    }
    if (channel != channel_id || !*count) return 4;
    ++stats[12];
    if (timeout == 0) {
        unsigned long want = *count;
        unsigned long n = mode == 17 || stale_count >= want ? want : stale_count;
        *count = n;
        for (unsigned long i = 0; i < n; ++i) {
            fake_message *stale = &message[i];
            memset(stale, 0, sizeof(*stale));
            stale->ProtocolID = 6;
            stale->DataSize = stale->ExtraDataIndex = 7;
            stale->Timestamp = ++stats[14] * 160000UL;
            put_address(stale->Data, rx_id);
            memcpy(stale->Data + 4, "\x41\x07\x7d", 3);
            if (mode == 32 && stats[14] == 2) stale->DataSize = 5000;
        }
        if (mode != 17) stale_count -= n;
        if (n && raw_connected) {
            pending_broadcasts = 3;
            ++drain_broadcast_count;
        }
        if (!n) proved_empty = 1;
        if (mode == 33 && n) return 18;
        if (n && n < want && mode == 34) return 9;
        if (n && n < want && mode == 35) return 16;
        /* Pinned driver: a zero-timeout partial batch succeeds; empty is 16. */
        return n ? 0 : 16;
    }
    if (*count != 1) return 4;
    if (!active) { *count = 0; return 16; }
    if (raw_connected && mode == 0 && mixed_reply_pending()) {
        pause_ms(timeout);
        *count = 0;
        return 16;
    }
    if (mode == 11) { pause_ms(timeout); *count = 0; return 16; }
    if (mode == 16) { *count = 0; return 7; }
    memset(message, 0, sizeof(*message));
    message->ProtocolID = 6; message->Timestamp = 0x12345678UL;
    message->RxStatus = stats[7];
    put_address(message->Data, rx_id);
    message->Data[4] = 0x62; message->Data[5] = 0xF1;
    message->Data[6] = 0x90; message->Data[7] = 0x5A;
    message->DataSize = message->ExtraDataIndex = 8;
    *count = 1;
    ++read_step;
    if (mode == 27) {
        message->Data[4] = 0x7F; message->Data[5] = last_tx.Data[4]; message->Data[6] = 0x78;
        return 0;
    }
    if (mode == 4 || (mode == 5 && read_step == 1)) {
        pause_ms(timeout < 5 ? timeout : 5);
        message->Data[4] = 0x7F; message->Data[5] = last_tx.Data[4]; message->Data[6] = 0x78;
        message->DataSize = message->ExtraDataIndex = 7;
        return 0;
    }
    if (mode == 28 && read_step <= 3) {
        static const unsigned long empty_statuses[] = { 1, 9, 2 };
        message->RxStatus |= empty_statuses[read_step - 1];
        message->DataSize = message->ExtraDataIndex = 0;
        return 0;
    }
    if (mode == 12 && read_step <= 4) {
        static const unsigned long statuses[] = { 1, 8, 2, 0 };
        message->RxStatus |= statuses[read_step - 1];
        if (read_step == 4) put_address(message->Data, rx_id + 1);
        return 0;
    }
    if (mode == 6) message->DataSize = 4129;
    if (mode == 7) message->ExtraDataIndex = 3;
    if (mode == 8) message->ExtraDataIndex = 9;
    if (mode == 9) *count = 2;
    if (mode == 10) message->DataSize = message->ExtraDataIndex = 0;
    if (mode == 13) {
        message->DataSize = message->ExtraDataIndex = 4100;
        for (unsigned int i = 0; i < 4096; ++i) message->Data[4 + i] = (unsigned char)i;
    }
    if (mode == 14 || mode == 15) {
        message->Data[4] = 0x7F;
        message->Data[5] = mode == 14 ? 0x99 : last_tx.Data[4];
        message->Data[6] = mode == 14 ? 0x78 : 0x11;
        message->DataSize = message->ExtraDataIndex = 7;
    }
    if (mode == 18) { message->DataSize = 10; message->Data[8] = 0xEE; message->Data[9] = 0xFF; }
    if (mode == 19) message->ExtraDataIndex = 0;
    if (mode == 20) message->ProtocolID = 5;
    if (raw_connected) pending_broadcasts = 2;
    if (mode != 17) active = 0;
    if (mode == 1) return 9;
    if (mode == 2) return 16;
    if (mode == 3) return 18;
    return 0;
}
long PassThruReadVersion(unsigned long device, char *firmware, char *library, char *api) {
    if (device != device_id) return 26;
    strcpy(firmware, "synthetic-firmware"); strcpy(library, "synthetic-driver"); strcpy(api, "04.04");
    return 0;
}
long PassThruGetLastError(char *error) { strcpy(error, "synthetic read fault"); return 0; }
long PassThruIoctl(unsigned long device, unsigned long ioctl, const void *input, void *output) {
    (void)input;
    if (device != device_id || ioctl != 3 || !output) return 5;
    *(unsigned long *)output = 12345;
    return 0;
}
