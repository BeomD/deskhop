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

/*
 * ============================================================================
 *  CDC <-> UART data tunnel ("Method B")
 * ============================================================================
 *
 *  This provides a *bidirectional, reliable, in-order byte pipe* between the two
 *  hosts, relayed through the two Pico boards. It deliberately does NOT use the
 *  USB Mass Storage class and does NOT use any networking:
 *
 *      PC A  <--USB CDC (virtual serial)-->  Pico A  <--UART-->  Pico B  <--USB CDC-->  PC B
 *
 *  The host-side application writes raw bytes into its local board's CDC port and
 *  reads raw bytes from it; the firmware forwards them over the shared UART link.
 *  On the receiving board the bytes are written back out over CDC to the peer host.
 *
 *  Reliability on the UART hop (which has no hardware flow control) is provided by
 *  a small go-back-N ARQ:
 *
 *    - The sender fragments the byte stream into TUNNEL_DATA_MSG frames, each
 *      carrying a 16-bit sequence number and TUNNEL_DATA_PER_FRAME payload bytes.
 *    - The receiver acknowledges the next expected sequence and advertises how
 *      many more frames it can buffer (credit), using TUNNEL_CTRL_MSG.
 *    - Unacknowledged frames are retransmitted after TUNNEL_RTO_US.
 *
 *  The CDC hop itself needs no framing here (USB is already reliable and ordered);
 *  the application is free to impose its own structure on top of the byte pipe.
 *
 *  The tunnel is enabled automatically whenever a host has the CDC port open
 *  (DTR asserted) and is not using the port for something else (virtual keyboard
 *  injection, see usb.c). No extra handshake is required.
 *
 *  The port is shared with the Writer disk protocol: bytes starting with "DW"
 *  go to diskproto.c, bytes starting with "KI" drive virtual keyboard injection,
 *  and everything else is the byte pipe described above. No mode switch, no
 *  hotkey.
 */

#pragma once

#include <stdint.h>
#include <stdbool.h>

#include "structs.h"
#include "protocol.h"

/*==============================================================================
 *  Tunables
 *============================================================================*/

/* Byte FIFOs. Must be powers of two (indexing relies on a bitmask).
   At 7.5 Mbaud the link moves ~937 KB/s, so 8 KB is ~9 ms of slack in each
   direction: enough to ride out a USB scheduling hiccup without stalling the
   UART, while still leaving plenty of RAM for the rest of the firmware. */
#define TUNNEL_TX_BUF_SIZE     8192   /* host -> UART backlog */
#define TUNNEL_RX_BUF_SIZE     8192   /* UART -> host backlog */

/* Sliding window (number of unacknowledged frames allowed in flight). The peer's
   credit is capped by TUNNEL_RX_BUF_SIZE / TUNNEL_DATA_PER_FRAME, so keep this
   below that ceiling or it has no effect. */
#define TUNNEL_WINDOW          64

/* Payload bytes carried by one UART DATA frame: the frame's data field minus the
   16-bit sequence number. TUNNEL_DATA_LEN (packet.h) makes tunnel frames larger
   than the normal 12-byte frames. */
#define TUNNEL_DATA_PER_FRAME  (TUNNEL_DATA_LEN - 2)

/* Acknowledge from the UART receive path (core 1) every N data frames instead of
   only from the 1 ms tunnel_task tick. The send window is a few KB, i.e. a few
   milliseconds of wire time, so waiting up to 1 ms for a tick stalls the peer
   for a large slice of every window (measured ~16% of the link). The periodic
   tick is kept as a safety net for credit updates and lost acks. */
#define TUNNEL_ACK_EVERY       8

/* Retransmission timeout and how often we emit a control (ack + credit) frame.
   RTO must exceed the real ack round-trip, or the sender retransmits the whole
   window needlessly and wastes UART bandwidth (this was a throughput cap for the
   file tunnel). The control period is bounded by the tunnel_task cadence
   (_HZ(1000)), so it effectively acks every 1 ms. */
#define TUNNEL_RTO_US          12000
#define TUNNEL_CTRL_PERIOD_US  1000

/* Never queue more than this many tunnel frames, so KVM traffic keeps headroom. */
#define TUNNEL_MAX_QUEUED      64

/* Board-role banner ("#ROLE:A\n") is (re)sent this often right after a host
   connects, up to this many times, until the host starts talking to us. */
#define TUNNEL_BANNER_PERIOD_US  50000  /* 50 ms */
#define TUNNEL_BANNER_MAX        8

/*==============================================================================
 *  API
 *============================================================================*/

/* Periodic task (runs on core 0): drains both directions and drives the ARQ. */
void tunnel_task(device_t *state);

/* Pull any pending bytes out of the CDC RX FIFO into the pending-send buffer.
   Safe to call from the TinyUSB CDC RX callback (core 0 as well). */
void tunnel_cdc_rx(void);

/* Implemented in usb.c: true while the host is using the CDC port for virtual
   keyboard injection ("KI" prefix) rather than as a data pipe. The tunnel has to
   fall silent then, banner included. */
bool cdc_inject_active(void);


/* Feed host bytes that were already taken out of the CDC FIFO (the port
   arbitration in usb.c has to hold the first two bytes back to tell an injection
   stream from a tunnel stream). Same routing rules as tunnel_cdc_rx(): the disk
   protocol gets first refusal, the rest is relayed to the peer board. */
void tunnel_cdc_push(const uint8_t *buf, uint32_t n);

/* UART message handlers (run on core 1). */
void handle_tunnel_data(uart_packet_t *packet, device_t *state);
void handle_tunnel_ctrl(uart_packet_t *packet, device_t *state);
