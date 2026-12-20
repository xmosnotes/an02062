// Copyright 2015-2026 XMOS LIMITED.
// This Software is subject to the terms of the XMOS Public Licence: Version 1.

#include <string.h>
#include "arp.h"
#include "addresses.h"

enum {
    ARP_FRAME = 42,     /* Ethernet header and an IPv4 ARP message */
    ARP_REQUEST = 1,
    ARP_REPLY = 2,
    SENDER_IP = 28,
    TARGET_IP = 38
};

static void putIp(unsigned char to[4], int ip)
{
    to[0] = (unsigned char)((unsigned)ip >> 24);
    to[1] = (unsigned char)((unsigned)ip >> 16);
    to[2] = (unsigned char)((unsigned)ip >> 8);
    to[3] = (unsigned char)ip;
}

/* An ARP message from the device about its own address, sent to all */
static unsigned makeArp(unsigned char tx[], unsigned opcode, int target)
{
    static const unsigned char ethernetIpv4[] = {
        0x08, 0x06,     /* EtherType: ARP */
        0x00, 0x01,     /* Hardware type: Ethernet */
        0x08, 0x00,     /* Protocol type: IPv4 */
        6, 4            /* Lengths of the hardware and protocol addresses */
    };

    memset(tx, 0xff, 6);
    memcpy(tx + 6, macAddressServer, 6);
    memcpy(tx + 12, ethernetIpv4, sizeof(ethernetIpv4));
    tx[20] = 0;
    tx[21] = (unsigned char)opcode;
    memcpy(tx + 22, macAddressServer, 6);
    putIp(tx + SENDER_IP, ipAddressServer);
    memset(tx + 32, 0, 6);
    putIp(tx + TARGET_IP, target);
    return ARP_FRAME;
}

unsigned arpProcess(const unsigned char rx[], unsigned length, unsigned char tx[],
                    unsigned *announce)
{
    const unsigned char *sender = rx + SENDER_IP;
    const unsigned char *target = rx + TARGET_IP;

    if (length < ARP_FRAME)
        return 0;

    if (memcmp(sender, target, 4) == 0) {
        /* The host is announcing its address */
        int ip = (int)(((unsigned)sender[0] << 24) | ((unsigned)sender[1] << 16) |
                       ((unsigned)sender[2] << 8) | sender[3]);
        if (ip != ipAddressClient) {
            /* It missed DHCP and fell back to a link-local address */
            ipAddressClient = ip;
            if (ip == ipAddressServer)
                ipAddressServer = ip + 1;   /* It has taken our address */
        }
        /* Announce our address in turn, and then our name so that it is
         * cached without the host having to ask (RFC 6762 section 8.3) */
        *announce = 1;
        return makeArp(tx, ARP_REQUEST, ipAddressServer);
    }

    /* Link-local (169.254.0.0/16) shortcut for this point-to-point USB link:
     * both ends share the 169.254/16 prefix and no gateway is offered, so
     * matching only the host suffix (or the .255.255 subnet broadcast) is
     * sufficient here. Check all four bytes if adapting for a routed subnet. */
    if ((target[2] == 0xff && target[3] == 0xff) ||
        (target[2] == (((unsigned)ipAddressServer >> 8) & 0xff) &&
         target[3] == ((unsigned)ipAddressServer & 0xff)))
        return makeArp(tx, ARP_REPLY, ipAddressClient);

    return 0;
}
