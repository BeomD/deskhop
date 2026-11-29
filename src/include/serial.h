/*
 * This file is part of DeskHop (https://github.com/hrvach/deskhop).
 * Copyright (c) 2025 Hrvoje Cavrak
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, version 3.
 *
 * See the file LICENSE for the full license text.
 */
#pragma once

#include <hardware/uart.h>
#include "structs.h"

/*==============================================================================
 *  Constants
 *==============================================================================*/

/* UART link between the two boards. clk_peri runs at 120 MHz (see initial_setup),
   so the RP2040 PL011 ceiling is clk_peri / 16 = 7.5 Mbaud, and 7.5 Mbaud divides
   exactly (divisor 16.0, zero fractional error).

   7.5 Mbps is the top of what the link can do without moving to a PIO transmitter;
   it is also under the 10 Mbps rating of the ADuM1201BR isolator (the preferred
   ISO7721 is rated 100 Mbps), so no isolator swap is needed for this step.
   Both boards must run the same SERIAL_BAUDRATE: the UART is not auto-bauding. */
#define SERIAL_BAUDRATE   7500000
#define SERIAL_DATA_BITS  8
#define SERIAL_PARITY     UART_PARITY_NONE
#define SERIAL_STOP_BITS  1
#define SERIAL_UART       uart0

/*==============================================================================
 *  Serial Communication Functions
 *==============================================================================*/

bool get_packet_from_buffer(device_t *);
void process_packet(uart_packet_t *, device_t *);
void queue_packet(const uint8_t *, enum packet_type_e, int);
void send_value(const uint8_t, enum packet_type_e);
void write_raw_packet(uint8_t *, uart_packet_t *);
