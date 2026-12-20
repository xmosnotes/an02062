// Copyright 2026 XMOS LIMITED.
// This Software is subject to the terms of the XMOS Public Licence: Version 1.

/* The addresses and name of the device for the network tests, which
 * ethernet.xc defines in the application. */

#include "addresses.h"

int ipAddressServer = 0xA9FE5555;
int ipAddressClient = 0xA9FEAAAA;
const char macAddressServer[6] = {0x00, 0x22, 0x97, 0x08, 0xA0, 0x02};
const char macAddressClient[6] = {0x00, 0x22, 0x97, 0x08, 0xA0, 0x03};
unsigned char localName[] = "\x08xmos-ncm\x05local";
