// Copyright 2015-2026 XMOS LIMITED.
// This Software is subject to the terms of the XMOS Public Licence: Version 1.

/* The task which handles the Ethernet frames of the CDC-NCM function. ARP is
 * handled by arp.c. IPv4 goes to uIP, from lib_uip, through ncm_uip.c: TCP
 * for the HTTP server of http.xc, UDP for the DHCP server and mDNS responder
 * of dhcp.c and mdns.c, and ICMP echo. */

#include <print.h>
#include <timer.h>
#include "packet_buffer.h"
#include "ethernet.h"
#include "arp.h"
#include "dhcp.h"
#include "http.h"
#include "gpio.h"
#include "ncm_uip.h"

/* IP Addresses of the USB device (Server) and the Host PC (Client) */
int ipAddressServer   = 0xA9FE5555;
int ipAddressClient = 0xA9FEAAAA;
/* Returns byte n (0 = most significant) of an IPv4 address. The addresses
 * can change at run time, so they have a single integer representation. */
static unsigned ipByte(int ip, int n) {
    return ((unsigned)ip >> (24 - 8 * n)) & 0xff;
}

/* MAC Addresses of the USB device and the Host PC */
const char macAddressServer[6] = {0x00, 0x22, 0x97, 0x08, 0xA0, 0x02};
const char macAddressClient[6] = {0x00, 0x22, 0x97, 0x08, 0xA0, 0x03};

/* Server name as found in the DNS query */
unsigned char localName[] = "\x08xmos-ncm\x05local";

struct packet_stats_t stats;

void initPacketStats()
{
    stats.total_tx_packets = 0;
    stats.total_rx_packets = 0;
    stats.arp_rx_packets = 0;
    stats.tcp_rx_packets = 0;
    stats.udp_rx_packets = 0;
    stats.icmp_rx_packets = 0;
    stats.total_rx_bytes = 0;
    stats.total_tx_bytes = 0;
}

/* Sends a frame which has been built in tx_buf, if there is one */
static void sendFrame(client interface usb_cdc_ncm_if cdc_ncm, unsigned int tx_buf[],
                      unsigned len)
{
    if (len) {
        cdc_ncm.send_frame((tx_buf, unsigned char[]), len);
        stats.total_tx_packets++;
        stats.total_tx_bytes += len;
    }
}

/* Task to handle Ethernet frames received from USB endpoints */
void EthernetFrameHandler(client interface usb_cdc_ncm_if cdc_ncm)
{
    unsigned int rx_buf[MAX_FRAME_SIZE/sizeof(int)];
    unsigned rx_len;

    unsigned int tx_buf[MAX_FRAME_SIZE/sizeof(int)];
    unsigned tx_len;

    /* Start with all LEDs off, they are controlled from the web page */
    ledsSet(0);

    printstrln("--XMOS USB CDC-NCM Class demo--");
    printstr("\nServer IP Address: ");
    for(int i = 0; i < 4; i++) {
        printint(ipByte(ipAddressServer, i));
        if(i != 3) printchar('.');
    }
    printstrln("");
    printstrln("Server URL: http://xmos-ncm.local");
    timer tcp_timer;
    unsigned tcp_deadline;
    unsigned link_generation = cdc_ncm.link_generation();
    tcp_timer :> tcp_deadline;
    tcp_deadline += XS1_TIMER_HZ / NCM_UIP_TICK_HZ;
    ncm_uip_reset();
    while(1) {
        int periodic = 0;
        unsigned announce = 0;

        select {
        case cdc_ncm.frame_ready():
            break;
        case tcp_timer when timerafter(tcp_deadline) :> tcp_deadline:
            tcp_deadline += XS1_TIMER_HZ / NCM_UIP_TICK_HZ;
            periodic = 1;
            break;
        }
        unsigned generation = cdc_ncm.link_generation();
        if (generation != link_generation) {
            link_generation = generation;
            ncm_uip_reset();
        }
        if (periodic) {
            /* The timers of uIP, which send a TCP segment again if it has
             * not been acknowledged */
            tx_len = ncm_uip_tick((tx_buf, unsigned char[]));
            sendFrame(cdc_ncm, tx_buf, tx_len);
            continue;
        }
        cdc_ncm.read_frame((rx_buf, unsigned char[]), rx_len);
        if (rx_len < 14)
            continue;
        stats.total_rx_packets++;
        stats.total_rx_bytes += rx_len;

        /* Get packet type */
        int type = (rx_buf, short[])[6];

        if (type == 0x0608) { // ARP packet
            stats.arp_rx_packets++;
            tx_len = arpProcess((rx_buf, unsigned char[]), rx_len,
                                (tx_buf, unsigned char[]), announce);
            sendFrame(cdc_ncm, tx_buf, tx_len);

        } else if (type == 0x0008) { // IP packet
            if (rx_len < 34)
                continue;
            switch ((rx_buf, unsigned char[])[23]) {
            case 0x06: stats.tcp_rx_packets++; break;
            case 0x11: stats.udp_rx_packets++; break;
            case 0x01: stats.icmp_rx_packets++; break;
            }
            tx_len = ncm_uip_input((rx_buf, unsigned char[]), rx_len, (tx_buf, unsigned char[]),
                                   ipAddressServer, macAddressServer);
            /* A complete HTTP request is read into tx_buf, in place of the
             * acknowledgement which uIP put there: its response acknowledges
             * it. */
            unsigned request_len = ncm_uip_take_request((tx_buf, unsigned char[]));
            if (request_len) {
                httpProcess((tx_buf, unsigned char[]), request_len);
                tx_len = ncm_uip_flush((tx_buf, unsigned char[]));
            }
            sendFrame(cdc_ncm, tx_buf, tx_len);

            /* Announce our name as the host is configuring its address */
            if (dhcpReplied())
                announce = 1;
        }

        /* The host has just announced or been given its address: announce
         * our name so that it is cached without the host having to ask
         * (RFC 6762 section 8.3) */
        if (announce) {
            tx_len = ncm_uip_announce((tx_buf, unsigned char[]), ipAddressServer,
                                      macAddressServer);
            sendFrame(cdc_ncm, tx_buf, tx_len);
        }
    }
}
