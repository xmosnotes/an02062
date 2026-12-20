// Copyright 2015-2026 XMOS LIMITED.
// This Software is subject to the terms of the XMOS Public Licence: Version 1.

#include <stdint.h>
#include "uip.h"
#include "addresses.h"
#include "mdns.h"

enum {
    MDNS_PORT = 5353,
    DNS_HEADER = 12,
    /* Offsets in a DNS header */
    FLAGS = 2,
    QUESTIONS = 4,
    ANSWERS = 6,
    ADDITIONAL = 10,
    /* Record types and class */
    TYPE_A = 1,
    TYPE_NSEC = 47,
    CLASS_IN_FLUSH = 0x8001     /* IN, with the cache-flush bit of mDNS */
};

static struct uip_udp_conn *connection;
static int announcing;

void mdnsInit(void)
{
    uip_ipaddr_t group;

    uip_ipaddr(group, 224, 0, 0, 251);
    connection = uip_udp_new(&group, HTONS(MDNS_PORT));
    if (connection) {
        uip_udp_bind(connection, HTONS(MDNS_PORT));
        connection->ttl = 255;  /* RFC 6762 section 11 */
    }
}

/* Returns the index just after the DNS name at index i of a message */
static unsigned skipName(const uint8_t m[], unsigned length, unsigned i)
{
    while (i < length) {
        unsigned c = m[i];
        if (c == 0)
            return i + 1;               /* End of name */
        if ((c & 0xC0) == 0xC0)
            return i + 2;               /* Compression pointer ends the name */
        i += c + 1;                     /* Skip label */
    }
    return length;
}

/* Returns 1 if the DNS name at index i of a message is our local name. Names
 * in questions after the first are usually compressed, i.e. they contain a
 * pointer back to an earlier name in the message. */
static int nameIsLocal(const uint8_t m[], unsigned length, unsigned i)
{
    unsigned j = 0;
    unsigned jumps = 0;

    while (i < length) {
        unsigned c = m[i];
        if ((c & 0xC0) == 0xC0) {
            if (++jumps > 4 || i + 1 >= length)
                return 0;
            i = ((c & 0x3F) << 8) | m[i + 1];
            continue;
        }
        if (c >= 'A' && c <= 'Z')
            c += 'a' - 'A';             /* Names are case insensitive */
        if (c != localName[j])
            return 0;
        if (c == 0)
            return 1;                   /* Matched up to and including the end of name */
        i++;
        j++;
    }
    return 0;
}

static unsigned put16(uint8_t m[], unsigned k, unsigned value)
{
    m[k++] = (uint8_t)(value >> 8);
    m[k++] = (uint8_t)value;
    return k;
}

/* The header of a record with a TTL of 255 seconds */
static unsigned putRecord(uint8_t m[], unsigned k, unsigned type, unsigned dataLength)
{
    unsigned i = 0;

    do {
        m[k++] = localName[i];
    } while (localName[i++]);
    k = put16(m, k, type);
    k = put16(m, k, CLASS_IN_FLUSH);
    k = put16(m, k, 0);
    k = put16(m, k, 255);
    return put16(m, k, dataLength);
}

/* Builds our response: the A record for our local name, and an NSEC record
 * stating that the name has no records of other types. Returns its length. */
static unsigned makeResponse(uint8_t m[])
{
    unsigned k;

    for (k = 0; k < DNS_HEADER; k++)
        m[k] = 0;
    m[FLAGS] = 0x84;                    /* Response, authoritative */
    m[ANSWERS + 1] = 1;
    m[ADDITIONAL + 1] = 1;

    k = putRecord(m, DNS_HEADER, TYPE_A, 4);
    m[k++] = (uint8_t)((unsigned)ipAddressServer >> 24);
    m[k++] = (uint8_t)((unsigned)ipAddressServer >> 16);
    m[k++] = (uint8_t)((unsigned)ipAddressServer >> 8);
    m[k++] = (uint8_t)ipAddressServer;

    k = putRecord(m, k, TYPE_NSEC, 5);
    /* Next domain name. In mDNS this is the record's own name, sent as a
     * compression pointer to the name in the A record, which follows the
     * 12 byte DNS header (RFC 6762 section 6.1) */
    m[k++] = 0xC0;
    m[k++] = DNS_HEADER;
    /* Type bit map: block 0, 1 byte, only an A record (type 1) exists */
    m[k++] = 0;
    m[k++] = 1;
    m[k++] = 0x40;
    return k;
}

void mdnsAppcall(void)
{
    uint8_t *m = (uint8_t *)uip_appdata;
    int respond = 0;

    if (uip_udp_conn != connection)
        return;

    if (uip_newdata()) {
        unsigned length = uip_datalen();
        if (length >= DNS_HEADER && m[FLAGS] == 0 && m[FLAGS + 1] == 0) {
            /* A standard query. Look through all the questions for our name.
             * The question type and class are not checked: hosts often ask
             * for other record types (e.g. AAAA) and may set the "unicast
             * response" bit in the class. The NSEC record of the response
             * tells the host that only the A record exists, which it caches
             * whichever type it asked for. */
            unsigned questions = ((unsigned)m[QUESTIONS] << 8) | m[QUESTIONS + 1];
            unsigned index = DNS_HEADER;
            for (unsigned i = 0; i < questions && index < length; i++) {
                if (nameIsLocal(m, length, index))
                    respond = 1;
                /* Skip the name, QTYPE and QCLASS */
                index = skipName(m, length, index) + 4;
            }
        }
    } else if (uip_poll() && announcing) {
        respond = 1;
    }
    announcing = 0;

    if (respond)
        uip_udp_send(makeResponse(m));
}

void mdnsAnnounce(void)
{
    if (!connection)
        return;
    announcing = 1;
    uip_udp_periodic_conn(connection);
}
