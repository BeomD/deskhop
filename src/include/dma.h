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

#include <hardware/dma.h>

/*==============================================================================
 *  DMA Buffer Sizes
 *==============================================================================*/

/* The RX ring is a power-of-two circular buffer driven by DMA (ring size 2^bits).
   It only needs to hold a couple of frames: at 7.5 Mbaud a 2048-byte ring is
   ~2 ms of headroom, and the parser drains every complete frame per call. */
#define DMA_RX_RING_BITS   11
#define DMA_RX_BUFFER_SIZE (1 << DMA_RX_RING_BITS)

/* Must be a power of two and at least MAX_FRAME_LENGTH (the largest UART frame). */
#define DMA_TX_BUFFER_SIZE 128

/*==============================================================================
 *  DMA Buffers
 *==============================================================================*/

extern uint8_t uart_rxbuf[DMA_RX_BUFFER_SIZE] __attribute__((aligned(DMA_RX_BUFFER_SIZE)));
extern uint8_t uart_txbuf[DMA_TX_BUFFER_SIZE] __attribute__((aligned(DMA_TX_BUFFER_SIZE)));

/*==============================================================================
 *  Ring Buffer Macro
 *==============================================================================*/

#define NEXT_RING_IDX(x) ((x + 1) & (DMA_RX_BUFFER_SIZE - 1))
