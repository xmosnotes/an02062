// Copyright 2026 XMOS LIMITED.
// This Software is subject to the terms of the XMOS Public Licence: Version 1.

#ifndef _MDNS_H_
#define _MDNS_H_

/* An mDNS responder for the name of the device, localName, on UDP of uIP. It
 * needs UIP_CONF_IPV4_MULTICAST, to receive what is sent to the mDNS group. */

/* Opens the UDP connection of the responder. Call after uip_init(). */
void mdnsInit(void);

/* Called by uIP for an event on a UDP connection */
void mdnsAppcall(void);

/* Has uIP build an unprompted announcement of the name (RFC 6762 section
 * 8.3) in its buffer, as it does a reply. */
void mdnsAnnounce(void);

#endif
