// Copyright 2026 XMOS LIMITED.
// This Software is subject to the terms of the XMOS Public Licence: Version 1.

#include <safestring.h>
#include "text.h"

unsigned textAppend(char text[], unsigned length, unsigned size, const char s[])
{
    unsigned n = safestrlen(s);

    if (length >= size || n >= size - length)
        return size;
    safestrcpy(text + length, s);
    return length + n;
}

unsigned textAppendUint(char text[], unsigned length, unsigned size, unsigned value)
{
    char reversed[10];  /* 32 bits is at most 10 decimal digits */
    char digits[11];
    unsigned count = 0;

    do {
        reversed[count++] = '0' + value % 10;
        value /= 10;
    } while (value);
    for (unsigned i = 0; i < count; i++)
        digits[i] = reversed[count - 1 - i];
    digits[count] = 0;
    return textAppend(text, length, size, digits);
}
