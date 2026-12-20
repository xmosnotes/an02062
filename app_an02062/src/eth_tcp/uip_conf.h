// Copyright 2026 XMOS LIMITED.
// This Software is subject to the terms of the XMOS Public Licence: Version 1.

/* The settings of uIP for this application, which lib_uip includes. */

#ifndef UIP_CONF_H_
#define UIP_CONF_H_

#include "ncm_uip.h"

/* The state of the HTTP server for a TCP connection */
typedef struct {
    uint8_t slot; /* HTTP buffer in use plus one, or zero for none. */
    uint8_t idle;
    uint8_t peer[6];
    /* A response being sent from constant storage, which needs no buffer. */
    const char *type;
    const char *body; /* NULL for none. */
    uint32_t length;
    uint32_t sent;
    uint16_t in_flight;
} ncm_uip_state_t;
#define UIP_CONF_TCP_APPSTATE ncm_uip_state_t

void ncm_uip_appcall(void);
#define UIP_APPCALL ncm_uip_appcall
void ncm_uip_udp_appcall(void);
#define UIP_UDP_APPCALL ncm_uip_udp_appcall

#define UIP_CONF_MAX_CONNECTIONS NCM_UIP_CONNECTIONS
#define UIP_CONF_MAX_LISTENPORTS 1
#define UIP_CONF_BUFFER_SIZE NCM_UIP_FRAME_SIZE
/* uIP works in the frame which the caller of ncm_uip.h supplies. */
extern u8_t *ncm_uip_frame;
#define UIP_CONF_EXTERNAL_BUFFER ncm_uip_frame
#define UIP_CONF_BYTE_ORDER UIP_LITTLE_ENDIAN
/* The device only accepts connections. */
#define UIP_CONF_ACTIVE_OPEN 0
/* UDP for the DHCP server, which hears from a host that has no address yet,
 * and for the mDNS responder, which hears what is sent to the mDNS group. */
#define UIP_CONF_UDP 1
#define UIP_CONF_UDP_CONNS 2
#define UIP_CONF_UDP_CHECKSUMS 1
#define UIP_CONF_BROADCAST 1
#define UIP_CONF_IPV4_MULTICAST 1
#define UIP_CONF_LOGGING 0
#define UIP_CONF_STATISTICS 0

#endif
