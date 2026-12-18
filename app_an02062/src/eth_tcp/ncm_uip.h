// Copyright 2026 XMOS LIMITED.
// This Software is subject to the terms of the XMOS Public Licence: Version 1.

#ifndef NCM_UIP_H_
#define NCM_UIP_H_

/* The IPv4 stack of the device: uIP, from lib_uip, with an HTTP server on TCP
 * and the DHCP server and mDNS responder of dhcp.h and mdns.h on UDP. uIP
 * also answers ICMP echo requests. ARP is apart from it, in arp.h.
 *
 * The HTTP server assembles one bounded request per connection and keeps its
 * response until it has been acknowledged, so that sending a response again
 * does not repeat what the request did. It closes the connection after one
 * response. Chunked requests are not supported. */

#define NCM_UIP_CONNECTIONS 8
/* HTTP buffers shared by the connections, each for one request then its
 * response. A request that arrives while every buffer is in use is not
 * acknowledged, and is accepted when the client sends it again. An
 * application which sends its scripts and style sheets with
 * ncm_uip_set_static_response() can use fewer. */
#ifndef NCM_UIP_BUFFERS
#define NCM_UIP_BUFFERS 4
#endif
/* The most bytes of a request, and of a response other than a static one */
#define NCM_UIP_HTTP_LIMIT 1460u
#define NCM_UIP_BODY_SIZE (NCM_UIP_HTTP_LIMIT - 100 + 1)
#define NCM_UIP_FRAME_SIZE 1514
/* Service one connection per tick; uIP expects a 500 ms period per connection. */
#define NCM_UIP_TICK_HZ (2 * NCM_UIP_CONNECTIONS)

/* Closes every connection. Call before the others, and when the link to the
 * host is lost. */
void ncm_uip_reset(void);

/* uIP has no frame buffer of its own. It works in the caller's tx storage,
 * which is word aligned with room for a 1514-byte Ethernet frame, such as
 * free space in a USB transfer being built. Each call returns the length of
 * the frame it leaves there to be sent, or zero. */

/* An IPv4 frame from the host; the caller handles the other EtherTypes. rx
 * needs no alignment and is not changed, unless it is tx itself. local_ip
 * and local_mac are the addresses of the device. */
unsigned ncm_uip_input(const unsigned char rx[], unsigned length, unsigned char tx[],
                       unsigned local_ip, const char local_mac[]);
/* The timers of uIP. Call NCM_UIP_TICK_HZ times a second. */
unsigned ncm_uip_tick(unsigned char tx[]);
/* An unprompted announcement of the name of the device by mDNS */
unsigned ncm_uip_announce(unsigned char tx[], unsigned local_ip, const char local_mac[]);

/* A complete request discovered during the last input call. Copy it to
 * caller storage before dispatch; the same slot is reused for its response.
 * That storage may be tx: ncm_uip_flush() then replaces the frame from the
 * input call, and its response acknowledges the request. */
unsigned ncm_uip_take_request(unsigned char request[]);
/* Valid while dispatching a taken request; the first 100 bytes are left
 * free for the HTTP header. The body may be passed to set_response(). */
#ifdef __XC__
char * unsafe ncm_uip_response_body(void);
#else
char *ncm_uip_response_body(void);
#endif
void ncm_uip_set_response(const char header[], unsigned header_length,
                          const char body[], unsigned body_length);
/* As ncm_uip_set_response() for "200 OK" with a body of any length that is
 * never modified, such as a script. It is sent from where it is, so the
 * request's HTTP buffer is free for another connection at once. type is a
 * constant string of at most NCM_UIP_TYPE_LIMIT characters. */
#define NCM_UIP_TYPE_LIMIT 40
void ncm_uip_set_static_response(const char type[], const char body[], unsigned body_length);
unsigned ncm_uip_flush(unsigned char tx[]);

#endif
