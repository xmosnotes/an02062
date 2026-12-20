// Copyright 2026 XMOS LIMITED.
// This Software is subject to the terms of the XMOS Public Licence: Version 1.

#ifndef _TEXT_H_
#define _TEXT_H_

/* Building of text in a fixed size array, using the bounds checked string
 * functions of safestring.h. This is used in place of the C library's
 * snprintf(), which requires around 16KB of memory.
 *
 * text[] holds size bytes and contains a string of length characters. Each
 * function appends to it and returns the new length. If the result would not
 * fit, with its terminating null, nothing is appended and size is returned.
 * Once size has been returned later calls also return size, so a sequence of
 * calls needs only one check at the end:
 *
 *     unsigned length = 0;
 *     length = textAppend(text, length, sizeof(text), "Count: ");
 *     length = textAppendUint(text, length, sizeof(text), count);
 *     if (length == sizeof(text))
 *         // Did not fit
 */

/* Appends a string */
unsigned textAppend(char text[], unsigned length, unsigned size, const char s[]);

/* Appends an unsigned number in decimal */
unsigned textAppendUint(char text[], unsigned length, unsigned size, unsigned value);

#endif
