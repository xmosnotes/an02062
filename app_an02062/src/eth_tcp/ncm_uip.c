// Copyright 2026 XMOS LIMITED.
// This Software is subject to the terms of the XMOS Public Licence: Version 1.

/* The HTTP server and the use of uIP by the application: see ncm_uip.h. */

#include <string.h>
#include "ncm_uip.h"
#include "uip.h"
#include "dhcp.h"
#include "mdns.h"

enum {
    FREE, READING, READY, DISPATCHING, WRITING,
    ETH_HEADER = 14,
    REQUEST_TICKS = 20,
    STATIC_HEADER_LIMIT = 94 + NCM_UIP_TYPE_LIMIT
};

typedef struct {
    char data[NCM_UIP_HTTP_LIMIT + 1]; /* Terminating NUL when rendering a body. */
    uint16_t used;
    uint16_t header_end;
    uint16_t request_length;
    uint16_t sent;
    uint16_t in_flight;
    uint8_t phase;
} http_slot_t;

/* A connection holds a buffer only from the first byte of its request until
 * its response has been acknowledged, so fewer buffers than connections are
 * needed. Request data which arrives while every buffer is in use is dropped
 * before it reaches uIP, and is retransmitted by the client. */
static http_slot_t requests[NCM_UIP_BUFFERS];
u8_t *ncm_uip_frame;
static struct uip_conn *ready_connection;
static uint8_t source_mac[6], peer_mac[6];
static unsigned next_tick;
static unsigned local_address;
static const char rejected[] = "HTTP/1.0 400 Bad Request\r\nContent-Length: 0\r\n\r\n";
static const char too_large[] = "HTTP/1.0 413 Content Too Large\r\nContent-Length: 0\r\n\r\n";
static const char internal_error[] = "HTTP/1.0 500 Internal Server Error\r\nContent-Length: 0\r\n\r\n";

static http_slot_t *http_slot(const struct uip_conn *connection)
{
    const unsigned slot = connection->appstate.slot;
    return slot ? &requests[slot - 1] : NULL;
}

static void release(struct uip_conn *connection)
{
    http_slot_t *slot = http_slot(connection);
    if (slot)
        slot->phase = FREE;
    connection->appstate.slot = 0;
    connection->appstate.body = NULL;
    if (ready_connection == connection)
        ready_connection = NULL;
}

static http_slot_t *free_slot(void)
{
    for (unsigned i = 0; i < NCM_UIP_BUFFERS; ++i)
        if (requests[i].phase == FREE)
            return &requests[i];
    return NULL;
}

static http_slot_t *allocate(struct uip_conn *connection)
{
    http_slot_t *slot = free_slot();
    if (slot) {
        slot->used = slot->header_end = 0;
        slot->phase = READING;
        connection->appstate.slot = slot - requests + 1;
    }
    return slot;
}

static int header_matches(const char *line, unsigned length, const char *name)
{
    for (unsigned i = 0; name[i]; ++i) {
        if (i >= length)
            return 0;
        char c = line[i];
        if (c >= 'A' && c <= 'Z')
            c += 'a' - 'A';
        if (c != name[i])
            return 0;
    }
    return 1;
}

static int request_size(const char *request, unsigned header_end)
{
    unsigned payload = 0;
    int have_length = 0;
    /* Skip the request line; then inspect only complete header lines. */
    const char *line = memchr(request, '\n', header_end);
    const char *end = request + header_end;
    if (!line)
        return -1;
    while (++line < end && *line != '\r') {
        const char *next = memchr(line, '\n', end - line);
        if (!next || next == line || next[-1] != '\r')
            return -1;
        unsigned size = next - line;
        const char *colon = memchr(line, ':', size);
        if (!colon || colon == line || *line == ' ' || *line == '\t' ||
            colon[-1] == ' ' || colon[-1] == '\t')
            return -1;
        if (header_matches(line, size, "transfer-encoding:"))
            return -1;
        if (header_matches(line, size, "content-length:")) {
            if (have_length)
                return -1;
            const char *p = line + sizeof("content-length:") - 1;
            while (*p == ' ' || *p == '\t')
                ++p;
            if (*p < '0' || *p > '9')
                return -1;
            do {
                payload = 10 * payload + (*p++ - '0');
                if (payload > NCM_UIP_HTTP_LIMIT - header_end)
                    return -2;
            } while (*p >= '0' && *p <= '9');
            while (*p == ' ' || *p == '\t')
                ++p;
            if (p != next - 1)
                return -1;
            have_length = 1;
        }
        line = next;
    }
    return header_end + payload;
}

static void write_response(http_slot_t *slot, const char *header, unsigned header_length,
                           const char *body, unsigned body_length)
{
    /* The body might already be in this slot. Move it before writing the header. */
    memmove(slot->data + header_length, body, body_length);
    memcpy(slot->data, header, header_length);
    slot->used = header_length + body_length;
    slot->sent = slot->in_flight = 0;
    slot->phase = WRITING;
}

static unsigned tcp_header_length(const unsigned char frame[])
{
    return (frame[ETH_HEADER + UIP_IPH_LEN + 12] >> 4) * 4;
}

static void read_data(http_slot_t *slot)
{
    unsigned length = uip_datalen();
    if (length > NCM_UIP_HTTP_LIMIT - slot->used) {
        write_response(slot, too_large, sizeof too_large - 1, "", 0);
        return;
    }
    /* uIP accounts for options in the data length, but its receive pointer
     * assumes a TCP header without options. The input path validates this header. */
    const unsigned char *payload = uip_buf + ETH_HEADER + UIP_IPH_LEN + tcp_header_length(uip_buf);
    unsigned seek = slot->used < 3 ? 0 : slot->used - 3;
    memcpy(slot->data + slot->used, payload, length);
    slot->used += length;
    if (!slot->header_end) {
        for (; seek + 4 <= slot->used; ++seek) {
            if (memcmp(slot->data + seek, "\r\n\r\n", 4) == 0) {
                slot->header_end = seek + 4;
                int size = request_size(slot->data, slot->header_end);
                if (size < 0) {
                    if (size == -2)
                        write_response(slot, too_large, sizeof too_large - 1, "", 0);
                    else
                        write_response(slot, rejected, sizeof rejected - 1, "", 0);
                    return;
                }
                slot->request_length = size;
                break;
            }
        }
    }
    if (slot->header_end && slot->used >= slot->request_length) {
        slot->phase = READY;
        ready_connection = uip_conn;
    } else if (slot->used == NCM_UIP_HTTP_LIMIT) {
        write_response(slot, too_large, sizeof too_large - 1, "", 0);
    }
}

/* The header of a static response. It is short, and cheaper to build again
 * for each segment than to keep with every connection. */
static unsigned static_header(char header[STATIC_HEADER_LIMIT], const ncm_uip_state_t *state)
{
    static const char start[] = "HTTP/1.0 200 OK\r\nContent-Type: ";
    static const char middle[] = "\r\nCache-Control: no-store\r\nContent-Length: ";
    char digits[10];
    unsigned n = sizeof start - 1, count = 0, value = state->length;
    memcpy(header, start, n);
    for (const char *type = state->type; *type; ++type)
        header[n++] = *type;
    memcpy(header + n, middle, sizeof middle - 1);
    n += sizeof middle - 1;
    do {
        digits[count++] = '0' + value % 10;
        value /= 10;
    } while (value);
    while (count)
        header[n++] = digits[--count];
    memcpy(header + n, "\r\n\r\n", 4);
    return n + 4;
}

/* Sends from the header followed by the body, with nothing held in between. */
static void write_static(ncm_uip_state_t *state)
{
    char header[STATIC_HEADER_LIMIT];
    const unsigned header_length = static_header(header, state);
    const unsigned total = header_length + state->length;
    if (uip_acked()) {
        state->sent += state->in_flight;
        state->in_flight = 0;
    }
    if (state->sent == total) {
        state->body = NULL;
        uip_close();
        return;
    }
    if (!uip_rexmit()) {
        if (state->in_flight)
            return;
        const unsigned remaining = total - state->sent;
        state->in_flight = remaining < uip_mss() ? remaining : uip_mss();
    }
    /* Written where uIP sends from, so that uip_send() has nothing to copy. */
    char *const data = (char *)&uip_buf[UIP_LLH_LEN + UIP_IPTCPH_LEN];
    char *segment = data;
    unsigned offset = state->sent, length = state->in_flight;
    if (offset < header_length) {
        const unsigned part = header_length - offset < length ? header_length - offset : length;
        memcpy(segment, header + offset, part);
        segment += part;
        offset += part;
        length -= part;
    }
    memcpy(segment, state->body + offset - header_length, length);
    uip_send(data, state->in_flight);
}

void ncm_uip_appcall(void)
{
    ncm_uip_state_t *state = &uip_conn->appstate;
    if (uip_closed() || uip_aborted() || uip_timedout()) {
        release(uip_conn);
        return;
    }
    if (uip_connected()) {
        release(uip_conn); /* The connection table entry is being reused. */
        state->idle = 0;
    }
    if (state->body) {
        write_static(state);
        return;
    }
    http_slot_t *slot = http_slot(uip_conn);
    if (uip_poll() && (!slot || slot->phase == READING) && state->idle >= REQUEST_TICKS) {
        release(uip_conn);
        uip_abort();
        return;
    }

    if (uip_newdata()) {
        /* ncm_uip_input() only passes on a request when a buffer is free. */
        if (!slot && !(slot = allocate(uip_conn))) {
            uip_abort();
            return;
        }
        if (slot->phase == READING)
            read_data(slot);
    }
    if (slot && slot->phase == WRITING) {
        if (uip_acked()) {
            slot->sent += slot->in_flight;
            slot->in_flight = 0;
        }
        if (slot->sent == slot->used) {
            release(uip_conn);
            uip_close();
        } else if (uip_rexmit()) {
            uip_send(slot->data + slot->sent, slot->in_flight);
        } else if (!slot->in_flight) {
            unsigned remaining = slot->used - slot->sent;
            slot->in_flight = remaining < uip_mss() ? remaining : uip_mss();
            uip_send(slot->data + slot->sent, slot->in_flight);
        }
    }
}

void ncm_uip_reset(void)
{
    memset(uip_conns, 0, sizeof uip_conns);
    for (unsigned i = 0; i < NCM_UIP_BUFFERS; ++i)
        requests[i].phase = FREE;
    ready_connection = NULL;
    next_tick = 0;
    local_address = 0;
    uip_init();
    uip_listen(HTONS(80));
    dhcpInit();
    mdnsInit();
}

/* uIP calls this for an event on a UDP connection, of which each service
 * has one. */
void ncm_uip_udp_appcall(void)
{
    dhcpAppcall();
    mdnsAppcall();
}

static void set_addresses(unsigned local_ip, const char local_mac[])
{
    if (local_address != local_ip) {
        uip_ipaddr_t ip;
        ncm_uip_reset();
        local_address = local_ip;
        uip_ipaddr(ip, local_ip >> 24, (local_ip >> 16) & 255, (local_ip >> 8) & 255, local_ip & 255);
        uip_sethostaddr(ip);
    }
    memcpy(source_mac, local_mac, 6);
}

/* Completes the frame which uIP has left in its buffer, the caller's tx.
 * It is sent to the given Ethernet address of the host, or to that of the IP
 * destination where it is to all or to a multicast group. There is no ARP
 * table: the one host of the link gives its address in each frame it sends. */
static unsigned output(const void *destination)
{
    const uint8_t *ip_destination = uip_buf + ETH_HEADER + 16;
    if (!uip_len)
        return 0;
    if ((ip_destination[0] & 0xf0) == 0xe0) {
        uip_buf[0] = 0x01;
        uip_buf[1] = 0x00;
        uip_buf[2] = 0x5e;
        uip_buf[3] = ip_destination[1] & 0x7f;
        uip_buf[4] = ip_destination[2];
        uip_buf[5] = ip_destination[3];
    } else if ((ip_destination[0] & ip_destination[1] & ip_destination[2] & ip_destination[3]) == 0xff) {
        memset(uip_buf, 0xff, 6);
    } else {
        memcpy(uip_buf, destination, 6);
    }
    memcpy(uip_buf + 6, source_mac, 6);
    uip_buf[12] = 0x08;
    uip_buf[13] = 0;
    return uip_len + ETH_HEADER;
}

unsigned ncm_uip_input(const unsigned char rx[], unsigned length, unsigned char tx[],
                       unsigned local_ip, const char local_mac[])
{
    /* uIP takes unfragmented IPv4 with a header of 20 bytes, and checks
     * what follows it. */
    if (length < ETH_HEADER + 20 || length > UIP_BUFSIZE || rx[14] != 0x45)
        return 0;
    const unsigned ip_len = ((unsigned) rx[16] << 8) | rx[17];
    if ((rx[20] & 0x3f) || rx[21] || ip_len < 20 || ip_len > length - ETH_HEADER)
        return 0;
    set_addresses(local_ip, local_mac);
    if (rx[23] == UIP_PROTO_TCP) {
        if (ip_len < 40)
            return 0;
        const unsigned tcp_len = tcp_header_length(rx);
        if ((rx[47] & 0x20) || tcp_len < 20 || ip_len < 20 + tcp_len)
            return 0;
        /* Leave request data with the client until there is a buffer for it. */
        if (ip_len > 20 + tcp_len && !free_slot()) {
            const struct uip_conn *connection = NULL;
            for (unsigned i = 0; i < NCM_UIP_CONNECTIONS && !connection; ++i)
                if (uip_conns[i].tcpstateflags != UIP_CLOSED &&
                    memcmp(&uip_conns[i].lport, rx + 36, 2) == 0 &&
                    memcmp(&uip_conns[i].rport, rx + 34, 2) == 0 &&
                    memcmp(uip_conns[i].ripaddr, rx + 26, 4) == 0)
                    connection = &uip_conns[i];
            if (connection && !connection->appstate.slot)
                return 0;
        }
    }

    ready_connection = NULL;
    memcpy(peer_mac, rx + 6, 6);
    ncm_uip_frame = tx;
    if (rx != tx)
        memcpy(tx, rx, length);
    uip_len = ip_len;
    uip_input();
    /* Later segments of a connection go to where its SYN came from. */
    if (uip_len && uip_buf[23] == UIP_PROTO_TCP && uip_buf[47] == 0x12)
        memcpy(uip_conn->appstate.peer, peer_mac, sizeof peer_mac);
    return output(peer_mac);
}

unsigned ncm_uip_announce(unsigned char tx[], unsigned local_ip, const char local_mac[])
{
    set_addresses(local_ip, local_mac);
    ncm_uip_frame = tx;
    uip_len = 0;
    mdnsAnnounce();
    return output(peer_mac);
}

unsigned ncm_uip_take_request(unsigned char request[])
{
    if (!ready_connection)
        return 0;
    http_slot_t *slot = http_slot(ready_connection);
    if (!slot || slot->phase != READY)
        return 0;
    memcpy(request, slot->data, slot->request_length);
    slot->phase = DISPATCHING;
    return slot->request_length;
}

char *ncm_uip_response_body(void)
{
    return http_slot(ready_connection)->data + NCM_UIP_HTTP_LIMIT + 1 - NCM_UIP_BODY_SIZE;
}

void ncm_uip_set_response(const char header[], unsigned header_length,
                          const char body[], unsigned body_length)
{
    if (!ready_connection || !header_length || header_length > NCM_UIP_HTTP_LIMIT ||
        body_length > NCM_UIP_HTTP_LIMIT - header_length)
        return;
    http_slot_t *slot = http_slot(ready_connection);
    if (slot && slot->phase == DISPATCHING)
        write_response(slot, header, header_length, body, body_length);
}

void ncm_uip_set_static_response(const char type[], const char body[], unsigned body_length)
{
    if (!ready_connection || strlen(type) > NCM_UIP_TYPE_LIMIT ||
        body_length > 0xffffffffu - STATIC_HEADER_LIMIT)
        return;
    ncm_uip_state_t *state = &ready_connection->appstate;
    http_slot_t *slot = http_slot(ready_connection);
    if (!slot || slot->phase != DISPATCHING)
        return;
    /* The request has been read: its buffer is not needed for the response. */
    slot->phase = FREE;
    state->slot = 0;
    state->type = type;
    state->body = body;
    state->length = body_length;
    state->sent = state->in_flight = 0;
}

unsigned ncm_uip_flush(unsigned char tx[])
{
    struct uip_conn *connection = ready_connection;
    if (!connection)
        return 0;
    ready_connection = NULL;
    http_slot_t *slot = http_slot(connection);
    if (!slot && !connection->appstate.body)
        return 0;
    if (slot && slot->phase != WRITING)
        write_response(slot, internal_error, sizeof internal_error - 1, "", 0);
    ncm_uip_frame = tx;
    uip_poll_conn(connection);
    return output(connection->appstate.peer);
}

unsigned ncm_uip_tick(unsigned char tx[])
{
    unsigned index = next_tick;
    next_tick = (next_tick + 1) % NCM_UIP_CONNECTIONS;
    struct uip_conn *connection = &uip_conns[index];
    const http_slot_t *slot = http_slot(connection);
    if ((connection->tcpstateflags & UIP_TS_MASK) == UIP_ESTABLISHED &&
        !connection->appstate.body && (!slot || slot->phase == READING) &&
        connection->appstate.idle < REQUEST_TICKS)
        ++connection->appstate.idle;
    ncm_uip_frame = tx;
    uip_periodic(index);
    return output(connection->appstate.peer);
}
