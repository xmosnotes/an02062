// Copyright 2015-2026 XMOS LIMITED.
// This Software is subject to the terms of the XMOS Public Licence: Version 1.

#include <stdint.h>
#include "uip.h"
#include "addresses.h"
#include "dhcp.h"

enum {
    BOOT_REQUEST = 1,
    BOOT_REPLY = 2,
    /* Offsets in a DHCP message */
    OP = 0,
    SECS = 8,
    YOUR_IP = 16,
    SERVER_IP = 20,
    OPTIONS = 240,
    /* Options */
    OPTION_PAD = 0,
    OPTION_SUBNET_MASK = 1,
    OPTION_LEASE_TIME = 51,
    OPTION_MESSAGE_TYPE = 53,
    OPTION_SERVER_ID = 54,
    OPTION_END = 255,
    /* Message types */
    DHCP_DISCOVER = 1,
    DHCP_OFFER = 2,
    DHCP_REQUEST = 3,
    DHCP_ACK = 5
};

static struct uip_udp_conn *connection;
static int replied;

void dhcpInit(void)
{
    uip_ipaddr_t all;

    /* A client has no address yet: it is sent to, and heard from, as all */
    uip_ipaddr(all, 255, 255, 255, 255);
    connection = uip_udp_new(&all, HTONS(68));
    if (connection)
        uip_udp_bind(connection, HTONS(67));
}

static unsigned putIp(uint8_t m[], unsigned k, int ip)
{
    m[k++] = (uint8_t)((unsigned)ip >> 24);
    m[k++] = (uint8_t)((unsigned)ip >> 16);
    m[k++] = (uint8_t)((unsigned)ip >> 8);
    m[k++] = (uint8_t)ip;
    return k;
}

/* Returns the type of a DHCP message from its options, or -1 */
static int messageType(const uint8_t m[], unsigned length)
{
    unsigned index = OPTIONS;

    while (index < length) {
        unsigned option = m[index];
        if (option == OPTION_MESSAGE_TYPE) {
            if (index + 2 >= length || m[index + 1] != 1)
                return -1;
            return m[index + 2];
        }
        if (option == OPTION_END)
            break;
        if (option == OPTION_PAD) {
            index++;
        } else {
            unsigned optionLength;
            if (index + 1 >= length)
                return -1;
            optionLength = m[index + 1];
            if (optionLength > length - index - 2)
                return -1;
            index += 2 + optionLength;
        }
    }
    return -1;
}

void dhcpAppcall(void)
{
    uint8_t *m = (uint8_t *)uip_appdata;
    unsigned k = OPTIONS;
    int type;

    if (uip_udp_conn != connection || !uip_newdata())
        return;
    if (uip_datalen() < OPTIONS || m[OP] != BOOT_REQUEST)
        return;
    type = messageType(m, uip_datalen());
    if (type != DHCP_DISCOVER && type != DHCP_REQUEST)
        return;

    /* The reply is the request, changed in place: the transaction ID, the
     * flags and the hardware address of the client are as it sent them. */
    m[OP] = BOOT_REPLY;
    m[SECS] = m[SECS + 1] = 0;
    putIp(m, YOUR_IP, ipAddressClient);
    putIp(m, SERVER_IP, ipAddressServer);

    m[k++] = OPTION_MESSAGE_TYPE;
    m[k++] = 1;
    m[k++] = type == DHCP_DISCOVER ? DHCP_OFFER : DHCP_ACK;

    m[k++] = OPTION_LEASE_TIME;     /* 256 seconds */
    m[k++] = 4;
    m[k++] = 0;
    m[k++] = 0;
    m[k++] = 1;
    m[k++] = 0;

    m[k++] = OPTION_SERVER_ID;
    m[k++] = 4;
    k = putIp(m, k, ipAddressServer);

    m[k++] = OPTION_SUBNET_MASK;    /* 255.255.0.0 */
    m[k++] = 4;
    m[k++] = 255;
    m[k++] = 255;
    m[k++] = 0;
    m[k++] = 0;

    m[k++] = OPTION_END;

    uip_udp_send(k);
    replied = 1;
}

int dhcpReplied(void)
{
    int result = replied;

    replied = 0;
    return result;
}
