// Copyright 2015-2026 XMOS LIMITED.
// This Software is subject to the terms of the XMOS Public Licence: Version 1.

#ifndef _FEMTOTCP_H_
#define _FEMTOTCP_H_

#include "gpio.h"

void processTCPPacket(unsigned int packet[], unsigned len, unsigned int rsp_packet[],
                      unsigned &rsp_len, client interface board_gpio_if gpio);

void tcpString(char s[], unsigned int rsp_packet[], unsigned &rsp_len);

#endif
