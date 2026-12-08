// Copyright 2026 XMOS LIMITED.
// This Software is subject to the terms of the XMOS Public Licence: Version 1.

#ifndef _ADDRESSES_H_
#define _ADDRESSES_H_

/* The addresses and the name of the device, for the C sources. They are
 * defined in ethernet.xc. */

/* IP addresses of the USB device (server) and the host (client). They can
 * change at run time: see arp.h. */
extern int ipAddressServer;
extern int ipAddressClient;

/* MAC addresses of the USB device and the host */
extern const char macAddressServer[6];
extern const char macAddressClient[6];

/* Name of the device as the labels of a DNS name, each preceded by its
 * length, e.g. "\x08xmos-ncm\x05local" */
extern unsigned char localName[];

#endif
