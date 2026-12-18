// Copyright 2026 XMOS LIMITED.
// This Software is subject to the terms of the XMOS Public Licence: Version 1.

/* USB endpoint task for the CDC-NCM function.
 *
 * NCM groups Ethernet frames into Network Transfer Blocks (NTBs) sent as multi-
 * packet USB bulk transfers, accompanied by an interrupt IN notification
 * endpoint. This task owns all mutable transport state and holds three fixed
 * NTB buffers:
 *
 *   - One receive NTB (`rx_words`). XUD writes each USB OUT packet directly at
 *     the current offset in `rx_words`; once the transfer ends, the block is
 *     validated by `ncm_ntb_parse()` and held (not re-armed) until the frame
 *     handler has read every datagram out of it, providing USB flow control.
 *   - Two transmit NTBs (`tx_words[build]` and `tx_words[sending]`), double-
 *     buffered so the frame handler can append outgoing frames to `build` while
 *     XUD streams `sending` to the host one USB packet at a time.
 *
 * Outgoing frames are aggregated in `tx_words[build]` until the buffer cannot
 * fit another full-size Ethernet frame, `NCM_TX_DATAGRAMS` frames have been
 * queued, or `FLUSH_TICKS` (250 us) has elapsed since the first frame was
 * added. */

#include <string.h>
#include <timer.h>
#include "xud_ncm.h"

#define FLUSH_TICKS (250 * XS1_TIMER_MHZ) /* 250 us maximum aggregation wait */
#define EP_ADDR_NCM_NOTIFY_IN 0x81       /* Communications interface interrupt IN */

/* Bulk endpoint max packet size for the active bus speed (USB 2.0 HS or FS). */
static unsigned packet_size(XUD_BusSpeed_t speed)
{
    return speed == XUD_SPEED_HS ? 512 : 64;
}

/* Arm the next pending CDC notification on the interrupt IN endpoint.
 * `pending` is a two-bit mask:
 *   bit 0: CONNECTION_SPEED_CHANGE (sent first so the host knows link speed
 *          before the link is reported up, per NCM 1.0 section 7.1)
 *   bit 1: NETWORK_CONNECTION (wValue = 1 when data alt-setting 1 is active) */
static void notify_start(XUD_ep ep, unsigned char data[], unsigned &pending,
                          unsigned &busy, unsigned connected, unsigned packet)
{
    if (!busy && pending) {
        memset(data, 0, 16);
        data[0] = 0xa1; /* bmRequestType: device-to-host, class, interface */
        if (pending & 1) {
            data[1] = 0x2a; /* CONNECTION_SPEED_CHANGE, wIndex = interface 0 */
            data[6] = 8;    /* wLength: two 32-bit bit-rate values follow */
            unsigned bitrate = packet == 512 ? 480000000 : 12000000;
            ncm_put32(data + 8, bitrate);  /* DLBitRate */
            ncm_put32(data + 12, bitrate); /* ULBitRate */
            XUD_SetReady_In(ep, data, 16);
            pending &= ~1u;
        } else {
            data[1] = 0;         /* NETWORK_CONNECTION, wIndex = interface 0 */
            data[2] = connected; /* little-endian wValue: 0 disconnected, 1 connected */
            XUD_SetReady_In(ep, data, 8);
            pending &= ~2u;
        }
        busy = 1;
    }
}

void CdcNcmEndpointsHandler(chanend c_notify, chanend c_out, chanend c_in,
                            server interface usb_cdc_ncm_if ncm,
                            server interface ncm_control_if control)
{
    /* Leave room for one final 512-byte OUT packet plus XUD's two trailing CRC/
     * tail words even when `rx_used` is near `NCM_NTB_MAX_SIZE`, so an oversize
     * host transfer can be absorbed and discarded without overrunning memory. */
    unsigned rx_words[((NCM_NTB_MAX_SIZE + 511) & ~511u) / 4 + 2];
    unsigned tx_words[2][NCM_NTB_MAX_SIZE / 4];
    unsigned notify_words[4];
    unsigned frame_words[(NCM_MAX_FRAME_SIZE + 3) / 4];
    ncm_datagram_t frames[NCM_MAX_DATAGRAMS];
    XUD_ep ep_out = XUD_InitEp(c_out);
    XUD_ep ep_notify = XUD_InitEp(c_notify);
    XUD_ep ep_in = XUD_InitEp(c_in);

    /* Link state. `enabled` is true only when configured and data interface
     * alternate setting 1 is selected. `suspended` tracks USB suspend per
     * endpoint (bit 0 = OUT, bit 1 = IN, bit 2 = notify) because XUD delivers
     * bus-state updates on each endpoint independently. */
    unsigned enabled = 0, configured = 0, suspended = 0;
    unsigned packet = 512;                  /* Bulk max packet size (512 HS, 64 FS) */
    unsigned input_size = NCM_NTB_MAX_SIZE; /* Host's SET_NTB_INPUT_SIZE limit */
    unsigned link_generation = 0;           /* Incremented on any link reset/down */

    /* Receive NTB assembly and datagram delivery state:
     *   rx_used:  bytes accumulated so far in the in-progress OUT transfer
     *   rx_start: offset in `rx_words` passed to the currently armed OUT
     *   rx_drop:  set if an OUT transfer exceeds `NCM_NTB_MAX_SIZE`; remaining
     *             packets of that transfer are received at offset 0 and ignored
     *   rx_count, rx_index: parsed datagrams awaiting `ncm.read_frame()` */
    unsigned rx_used = 0, rx_count = 0, rx_index = 0, rx_armed = 0, rx_drop = 0, rx_start = 0;

    /* Transmit NTB builder (`tx_words[build]`) and active transfer
     * (`tx_words[sending]`) state:
     *   used, count, sequence: byte cursor, datagram count, NTH16 wSequence
     *   tx_length, tx_offset:  finished NTB size and bytes handed to XUD so far
     *   tx_abort:  link changed while XUD owned `sending`; discard on completion
     *   tx_retry, tx_start, tx_packet_length: packet to re-arm after resume */
    unsigned build = 0, used = NCM_TX_HEADER_SIZE, count = 0, sequence = 0;
    unsigned sending = 1, tx_length = 0, tx_offset = 0, tx_busy = 0;
    unsigned tx_abort = 0, tx_retry = 0, tx_start = 0, tx_packet_length = 0;
    unsigned flush = 0, deadline = 0;
    unsigned notify_busy = 0, notify_pending = 0;
    timer flush_timer;
    unsigned length;
    XUD_Result_t result;
    ncm_ntb_init((tx_words[build], unsigned char[]), sequence);

    while (1) {
        /* Re-arm an IN packet that was interrupted by USB suspend. */
        if (enabled && !suspended && tx_busy && tx_retry) {
            XUD_SetReady_In(ep_in, (tx_words[sending], unsigned char[]) + tx_start,
                            tx_packet_length);
            tx_retry = 0;
        }

        /* Arm bulk OUT for the next USB packet once all datagrams from the
         * previous NTB have been read. Keeping OUT unarmed while `rx_count > 0`
         * lets XUD NAK the host instead of dropping received frames. */
        if (enabled && !suspended && !rx_armed && !rx_count) {
            rx_start = rx_drop ? 0 : rx_used;
            XUD_SetReady_Out(ep_out, (rx_words, unsigned char[]) + rx_start);
            rx_armed = 1;
        }

        /* Seal `tx_words[build]` and start sending it when the aggregation
         * timer fires, the NDP datagram table is full, or another maximum-size
         * Ethernet frame would no longer fit within `input_size`. Flip `build`
         * to the other NTB buffer so `send_frame()` can continue immediately. */
        if (enabled && !suspended && !tx_busy && count &&
            (flush || count == NCM_TX_DATAGRAMS ||
             NCM_FRAME_OFFSET(used) + NCM_MAX_FRAME_SIZE > input_size)) {
            sending = build;
            tx_length = ncm_ntb_finish((tx_words[sending], unsigned char[]), used, count);
            build ^= 1;
            ncm_ntb_init((tx_words[build], unsigned char[]), ++sequence);
            used = NCM_TX_HEADER_SIZE;
            count = flush = 0;
            tx_offset = tx_length > packet ? packet : tx_length;
            tx_busy = 1;
            tx_abort = 0;
            tx_start = 0;
            tx_packet_length = tx_offset;
            XUD_SetReady_In(ep_in, (tx_words[sending], unsigned char[]), tx_offset);
        }

        if (configured && !suspended)
            notify_start(ep_notify, (notify_words, unsigned char[]),
                         notify_pending, notify_busy, enabled, packet);

        /* A queued interrupt IN completion updates the toggle in lib_xud.
         * Consume it before resetting the toggle for SET_INTERFACE. An armed
         * packet that has not completed keeps its buffer and uses the new toggle. */
#pragma ordered
        select {
        /* Interrupt IN notification completion or bus-state change. After bus
         * resume while configured, re-send speed and connection state. */
        case XUD_SetData_Select(c_notify, ep_notify, result):
            notify_busy = 0;
            if (result == XUD_RES_UPDATE) {
                XUD_BusState_t state = XUD_GetBusState(ep_notify, null);
                if (state == XUD_BUS_RESET) {
                    XUD_ResetEndpoint(ep_notify, null);
                    notify_pending = configured = enabled = 0;
                    link_generation++;
                    suspended &= ~4u;
                } else {
                    if (state == XUD_BUS_SUSPEND) suspended |= 4;
                    if (state == XUD_BUS_RESUME) {
                        suspended &= ~4u;
                        if (configured) notify_pending = 3;
                    }
                    XUD_AckBusState(ep_notify, null);
                }
            }
            break;

        case control.reset_notification_toggle():
            XUD_ResetEpStateByAddr(EP_ADDR_NCM_NOTIFY_IN);
            break;

        /* EP0: SET_CONFIGURATION or SET_INTERFACE on the NCM data interface.
         * Reset NTB assembly and sequence numbering; if an IN packet is already
         * armed in XUD, leave its buffer untouched until XUD finishes with it. */
        case control.set_link(unsigned config, unsigned alternate):
            link_generation++;
            configured = config;
            enabled = config && alternate;
            rx_used = rx_count = rx_index = rx_drop = 0;
            count = flush = 0;
            used = NCM_TX_HEADER_SIZE;
            sequence = 0;
            ncm_ntb_init((tx_words[build], unsigned char[]), sequence);
            /* Never overwrite a buffer still owned by XUD. */
            if (tx_busy)
                tx_abort = 1;
            notify_pending = config ? 3 : 0;
            break;

        /* EP0: SET_NTB_INPUT_SIZE (or the reset to NCM_NTB_MAX_SIZE on
         * SET_CONFIGURATION). Reject a size change while an active IN NTB is in
         * flight because the host's pending bulk IN read and our terminating-
         * ZLP check both depend on the limit that started the transfer; allow
         * it if that transfer is already marked `tx_abort` after a link reset. */
        case control.set_input_size(unsigned size) -> unsigned accepted:
            accepted = size >= 2048 && size <= NCM_NTB_MAX_SIZE &&
                       (!tx_busy || tx_abort || size == input_size);
            if (accepted) {
                input_size = size;
                /* Discard any unsent frames that exceed the new limit. */
                if (used > size) {
                    count = flush = 0;
                    used = NCM_TX_HEADER_SIZE;
                    ncm_ntb_init((tx_words[build], unsigned char[]), sequence);
                }
            }
            break;

        /* Aggregation window expired: send the partial NTB on the next pass. */
        case (count && !flush) => flush_timer when timerafter(deadline) :> void:
            flush = 1;
            break;

        /* Bulk OUT packet or bus-state change from XUD. On a bad/duplicate DATA
         * PID (`XUD_RES_ERR`), XUD has already re-armed OUT at the same buffer
         * address, so keep `rx_armed` set to avoid arming it a second time. */
        case XUD_GetData_Select(c_out, ep_out, length, result):
            if (result == XUD_RES_ERR)
                break;
            rx_armed = 0;
            if (result == XUD_RES_UPDATE) {
                XUD_BusState_t state = XUD_GetBusState(ep_out, null);
                if (state == XUD_BUS_RESET) {
                    packet = packet_size(XUD_ResetEndpoint(ep_out, null));
                    configured = enabled = 0;
                    link_generation++;
                    rx_used = rx_count = rx_index = rx_drop = 0;
                    input_size = NCM_NTB_MAX_SIZE;
                    suspended &= ~1u;
                } else {
                    if (state == XUD_BUS_SUSPEND) suspended |= 1;
                    if (state == XUD_BUS_RESUME) suspended &= ~1u;
                    XUD_AckBusState(ep_out, null);
                }
            } else if (result == XUD_RES_OKAY && enabled) {
                if (length > NCM_NTB_MAX_SIZE - rx_used)
                    rx_drop = 1;
                if (!rx_drop) {
                    /* If `set_link` reset `rx_used` to 0 while OUT was already
                     * armed at a non-zero `rx_start`, slide the packet down to
                     * the start of `rx_words`. */
                    if (rx_start != rx_used)
                        memmove((rx_words, unsigned char[]) + rx_used,
                                (rx_words, unsigned char[]) + rx_start, length);
                    rx_used += length;
                }
                /* NTH16 wBlockLength at bytes 8..9 gives the NTB size. The USB
                 * transfer ends on a short packet (including a ZLP), at the
                 * buffer limit, or once `wBlockLength` bytes have arrived. */
                unsigned declared = rx_used >= 12 ?
                    ncm_get16((rx_words, unsigned char[]) + 8) : 0;
                if (length < packet || rx_used == NCM_NTB_MAX_SIZE ||
                    (!rx_drop && declared >= 12 && rx_used >= declared)) {
                    if (!rx_drop && rx_used) {
                        int parsed = ncm_ntb_parse((rx_words, unsigned char[]), rx_used, frames);
                        rx_count = parsed > 0 ? parsed : 0;
                        if (rx_count)
                            ncm.frame_ready();
                    }
                    rx_index = rx_used = rx_drop = 0;
                }
            }
            break;

        /* Bulk IN packet completion or bus-state change from XUD. Each NTB is
         * streamed in `packet`-sized chunks; if the final packet is full-sized
         * and the NTB is shorter than `input_size`, USB bulk framing requires a
         * terminating zero-length packet so the host sees end-of-transfer. */
        case XUD_SetData_Select(c_in, ep_in, result):
            if (result == XUD_RES_UPDATE) {
                XUD_BusState_t state = XUD_GetBusState(ep_in, null);
                if (state == XUD_BUS_RESET) {
                    XUD_ResetEndpoint(ep_in, null);
                    configured = enabled = 0;
                    link_generation++;
                    tx_busy = tx_abort = tx_retry = count = flush = 0;
                    used = NCM_TX_HEADER_SIZE;
                    sequence = 0;
                    ncm_ntb_init((tx_words[build], unsigned char[]), sequence);
                    suspended &= ~2u;
                } else {
                    if (state == XUD_BUS_SUSPEND) {
                        suspended |= 2;
                        tx_retry = tx_busy;
                    }
                    if (state == XUD_BUS_RESUME) {
                        suspended &= ~2u;
                    }
                    XUD_AckBusState(ep_in, null);
                }
            } else if (result == XUD_RES_OKAY) {
                if (tx_abort || !enabled) {
                    tx_busy = tx_abort = 0;
                } else if (tx_offset < tx_length) {
                    unsigned bytes = tx_length - tx_offset;
                    if (bytes > packet) bytes = packet;
                    tx_start = tx_offset;
                    tx_packet_length = bytes;
                    XUD_SetReady_In(ep_in, (tx_words[sending], unsigned char[]) + tx_offset, bytes);
                    tx_offset += bytes;
                } else if (tx_offset == tx_length && tx_length % packet == 0 &&
                           tx_length < input_size) {
                    /* Terminate a short NTB whose last USB packet was full.
                     * Bump `tx_offset` past `tx_length` so ZLP completion hits
                     * the final `else` branch below. */
                    XUD_SetReady_In(ep_in, (tx_words[sending], unsigned char[]), 0);
                    tx_start = tx_packet_length = 0;
                    tx_offset++;
                } else {
                    tx_busy = 0;
                }
            } else if (tx_busy) {
                /* Do not reuse an in-flight buffer after an unexpected error. */
                tx_busy = tx_abort = 0;
            }
            break;

        /* Frame handler reads the next Ethernet datagram from `rx_words`.
         * Re-raise `frame_ready()` if more datagrams remain in this NTB; once
         * the last one is consumed (`rx_count == 0`), the top of the loop will
         * re-arm bulk OUT. */
        case ncm.read_frame(unsigned char buf[], unsigned &frame_length):
            frame_length = 0;
            if (enabled && rx_index < rx_count) {
                frame_length = frames[rx_index].length;
                memcpy(buf, (rx_words, unsigned char[]) + frames[rx_index].offset, frame_length);
                if (++rx_index == rx_count)
                    rx_count = rx_index = 0;
                else
                    ncm.frame_ready();
            }
            break;

        /* Frame handler queues an outgoing Ethernet frame into `tx_words[build]`.
         * Guarded when `enabled` so the caller blocks once `build` cannot fit
         * another full-size frame; left unguarded when `!enabled` so frames
         * produced during link-down are dropped instead of stalling the IP task.
         * Copying through `frame_words` gives `ncm_ntb_append` a non-aliasing
         * buffer and starts the 250 us flush timer on the first frame. */
        case (!enabled || (count < NCM_TX_DATAGRAMS &&
              NCM_FRAME_OFFSET(used) + NCM_MAX_FRAME_SIZE <= input_size)) =>
                ncm.send_frame(unsigned char buf[], unsigned &frame_length):
            if (!enabled || frame_length < 14 || frame_length > NCM_MAX_FRAME_SIZE) {
                frame_length = 0;
                break;
            }
            memcpy((frame_words, unsigned char[]), buf, frame_length);
            unsigned next = ncm_ntb_append((tx_words[build], unsigned char[]),
                                           used, count, (frame_words, unsigned char[]),
                                           frame_length, input_size);
            if (next) {
                used = next;
                if (!count) {
                    flush_timer :> deadline;
                    deadline += FLUSH_TICKS;
                }
                count++;
            }
            break;

        /* Let the frame handler detect link resets/reconfiguration so it can
         * reset upper-layer connection state (e.g. uIP). */
        case ncm.link_generation() -> unsigned generation:
            generation = link_generation;
            break;
        }
    }
}
