// Copyright 2026 XMOS LIMITED.
// This Software is subject to the terms of the XMOS Public Licence: Version 1.

#ifndef _ARP_H_
#define _ARP_H_

#include <xccompat.h>

/* ARP for a link with a single host. The device answers requests for its
 * address and never has to find the address of the host, which is taken from
 * the frames that the host sends. uIP is not involved.
 *
 * Processes the ARP frame of length bytes in rx. Any reply is built in tx,
 * which holds at least 42 bytes, and its length is returned (0 for none).
 *
 * When the host announces an address the device follows it: the address is
 * taken as that of the host, and the device moves to the next address if the
 * host has taken its own. announce is then set, as the name of the device
 * should be announced to the host. */
unsigned arpProcess(const unsigned char rx[], unsigned length, unsigned char tx[],
                    REFERENCE_PARAM(unsigned, announce));

#endif
