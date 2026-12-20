// Copyright 2015-2026 XMOS LIMITED.
// This Software is subject to the terms of the XMOS Public Licence: Version 1.

#ifndef _DHCP_H_
#define _DHCP_H_

/* A DHCP server for the one host of the link, on UDP of uIP. It offers the
 * host the address ipAddressClient. */

/* Opens the UDP connection of the server. Call after uip_init(). */
void dhcpInit(void);

/* Called by uIP for an event on a UDP connection */
void dhcpAppcall(void);

/* Returns non-zero once for each reply that the server has sent */
int dhcpReplied(void);

#endif
