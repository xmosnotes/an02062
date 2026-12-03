// Copyright 2026 XMOS LIMITED.
// This Software is subject to the terms of the XMOS Public Licence: Version 1.

#include <platform.h>
#include <xs1.h>
#include "gpio.h"

#ifdef AN02062_AIV
on GPIO_TILE: out port p_leds = PORT_LED;
on GPIO_TILE: in port p_buttons = PORT_BUTTON;
#else
on GPIO_TILE: out port p_leds = PORT_LEDS;
on GPIO_TILE: in port p_buttons = PORT_BUTTONS;
#endif

#define LED_MASK ((1u << NUM_LEDS) - 1)

static void driveLeds(unsigned mask)
{
#ifdef AN02062_AIV
    /* The green and red channels occupy bits 0 and 1 of a shared 32-bit
     * port and are both active low, as in AN02010. Preserve the other bits. */
    p_leds <: (peek(p_leds) & ~LED_MASK) | (mask ^ LED_MASK);
#else
    p_leds <: mask;
#endif
}

void BoardGpio(server interface board_gpio_if gpio)
{
    unsigned ledState = 0;
    driveLeds(ledState);

    while (1) {
        select {
        case gpio.set_leds(unsigned mask):
            ledState = mask & LED_MASK;
            driveLeds(ledState);
            break;
        case gpio.get_leds() -> unsigned mask:
            mask = ledState;
            break;
        case gpio.get_buttons() -> unsigned mask:
            p_buttons :> mask;
            mask = ~mask & ((1u << NUM_BUTTONS) - 1);
            break;
        }
    }
}
