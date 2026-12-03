// Copyright 2026 XMOS LIMITED.
// This Software is subject to the terms of the XMOS Public Licence: Version 1.

#ifndef _GPIO_H_
#define _GPIO_H_

#ifdef AN02062_AIV
#define GPIO_TILE       tile[1]
#define NUM_LEDS        2   /* Green and red channels of one bi-colour LED. */
#define NUM_BUTTONS     1
#else
#define GPIO_TILE       tile[0]
#define NUM_LEDS        4
#define NUM_BUTTONS     2
#endif

interface board_gpio_if {
    void set_leds(unsigned mask);
    unsigned get_leds();
    unsigned get_buttons();
};

void BoardGpio(server interface board_gpio_if gpio);
#endif
