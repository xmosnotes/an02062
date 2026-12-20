// Copyright 2015-2026 XMOS LIMITED.
// This Software is subject to the terms of the XMOS Public Licence: Version 1.

#ifndef _HTTP_H_
#define _HTTP_H_

/* Handles an HTTP request of length bytes. Its response is given to
 * ncm_uip.h, of which the request has a buffer. */
void httpProcess(unsigned char request[], unsigned length);

#endif
