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

#include "main.h"

/* ==========================================================================
 *  State
 * ========================================================================== */

typedef struct {
    /* ---- host (CDC) -> peer : pending send bytes ---- */
    uint8_t           tx_buf[TUNNEL_TX_BUF_SIZE];
    volatile uint32_t tx_head;                 /* produced by core 0 */
    volatile uint32_t tx_tail;                 /* consumed by core 0 */

    /* ---- go-back-N send window ---- */
    uint8_t           re_buf[TUNNEL_WINDOW][TUNNEL_DATA_PER_FRAME];
    volatile uint16_t tx_base;                 /* oldest unacknowledged seq */
    volatile uint16_t tx_next;                 /* next seq to assign */
    volatile uint16_t peer_ack;                /* cumulative ack from peer (core 1) */
    volatile uint16_t peer_credit;             /* in-flight granted by peer (core 1) */
    uint16_t          window_limit;
    uint64_t          last_send_us;

    /* ---- peer -> host (CDC) : delivered bytes ---- */
    uint8_t           rx_buf[TUNNEL_RX_BUF_SIZE];
    volatile uint32_t rx_head;                 /* produced by core 1 */
    volatile uint32_t rx_tail;                 /* consumed by core 0 */
    volatile uint16_t rx_next;                 /* next expected seq (core 1) */

    /* Cleared by tunnel_reset(). The first frame the peer sends after a
       (re)enable makes us adopt its sequence number. Without this a one-sided
       host reconnect (or a DTR drop the peer failed to observe) leaves the
       peer's tx_base stranded above our rx_next by an amount the old
       "|diff| > TUNNEL_WINDOW" heuristic can never reach -- the peer's send
       window is itself capped at TUNNEL_WINDOW, so the HELLO/HELLO_ACK burst
       gets dropped as "out of order" until the host's connect times out. */
    volatile bool     rx_synced;

    uint64_t          last_ctrl_us;

    /* Data frames received since the last control frame we managed to queue.
       Bumped by core 1, drained by the control frame it triggers. */
    volatile uint8_t  ack_pending;

    /* Set by core 0, read by core 1 to know whether tunnel frames are ours. */
    volatile bool     active;

    /* Board-role banner: re-sent a few times right after a host connects, until
       the host starts sending us data, so a host-side purge around the DTR
       reset cannot lose it. */
    uint8_t           banner_count;
    uint64_t          last_banner_us;
    bool              host_started;
} tunnel_state_t;

static tunnel_state_t tn;

#ifdef DH_USB_DISK
/* Writer: the disk protocol shares CDC interface 0 with this tunnel. The first
   two bytes the host sends decide who owns the port ("DW" -> disk, anything
   else -> relayed to the peer board untouched). While a disk session is up the
   tunnel stays completely silent, and if the host goes quiet for this long we
   hand the port back so a crashed Writer app cannot mute DeskHop forever. */
#define DISK_IDLE_RELEASE_US 5000000ull

/* Last time the disk session showed signs of life. Updated on CDC receive *and*
   whenever core 1 finishes a disk operation, because one command can take a
   while: OPEN pre-allocates the whole cluster chain with f_expand(), which is
   seconds of FAT traffic on a multi-gigabyte file with 32 KB clusters. Judging
   liveness by received bytes alone would reset the session right in the middle
   of that. */
static uint64_t disk_last_rx_us;

void tunnel_disk_touch(void) { disk_last_rx_us = time_us_64(); }
#endif

/* ==========================================================================
 *  Bitmask ring buffer helpers  (SPSC, sizes are powers of two)
 * ========================================================================== */

#define TX_MASK (TUNNEL_TX_BUF_SIZE - 1)
#define RX_MASK (TUNNEL_RX_BUF_SIZE - 1)

static inline uint32_t tx_used(void) { return (tn.tx_head - tn.tx_tail) & TX_MASK; }
static inline uint32_t tx_free(void) { return TUNNEL_TX_BUF_SIZE - 1 - tx_used(); }

static inline uint32_t rx_used(void) { return (tn.rx_head - tn.rx_tail) & RX_MASK; }
static inline uint32_t rx_free(void) { return TUNNEL_RX_BUF_SIZE - 1 - rx_used(); }

static void tx_push(const uint8_t *src, uint32_t n) {
    uint32_t space = tx_free();

    if (n > space)
        n = space;

    for (uint32_t i = 0; i < n; i++) {
        tn.tx_buf[tn.tx_head] = src[i];
        tn.tx_head = (tn.tx_head + 1) & TX_MASK;
    }
}

static void tx_pop(uint8_t *dst, uint32_t n) {
    for (uint32_t i = 0; i < n; i++) {
        dst[i] = tn.tx_buf[tn.tx_tail];
        tn.tx_tail = (tn.tx_tail + 1) & TX_MASK;
    }
}

static uint32_t rx_pop(uint8_t *dst, uint32_t n) {
    uint32_t used = rx_used();

    if (n > used)
        n = used;

    for (uint32_t i = 0; i < n; i++) {
        dst[i] = tn.rx_buf[tn.rx_tail];
        tn.rx_tail = (tn.rx_tail + 1) & RX_MASK;
    }

    return n;
}

/* ==========================================================================
 *  Enable / reset
 * ========================================================================== */

/* The tunnel is usable whenever the peer host has the CDC port open and is not
   using that same port to inject keystrokes. */
static bool tunnel_enabled(void) {
#ifdef DH_CDC_ENABLED
    return (!cdc_inject_active() && tud_cdc_n_connected(0));
#else
    return false;
#endif
}

static void tunnel_reset(void) {
    tn.tx_head = tn.tx_tail = 0;
    tn.rx_head = tn.rx_tail = 0;
    tn.tx_base = tn.tx_next = 0;
    tn.peer_ack = tn.peer_credit = 0;
    tn.rx_next = 0;
    tn.rx_synced = false;
    tn.window_limit = TUNNEL_WINDOW;
    tn.last_send_us = 0;
    tn.last_ctrl_us = 0;
    tn.ack_pending = 0;
    tn.banner_count = 0;
    tn.last_banner_us = 0;
    tn.host_started = false;
}

/* ==========================================================================
 *  CDC receive path (core 0)
 * ========================================================================== */

/* Route n host bytes: the disk protocol gets first refusal (it only claims the
   bytes of a "DW" frame, in order), and whatever it does not claim is relayed to
   the peer board. */
void tunnel_cdc_push(const uint8_t *buf, uint32_t n) {
#ifdef DH_CDC_ENABLED
#ifdef DH_USB_DISK
    uint8_t relay[64];

    while (n > 0) {
        uint32_t room = dp_rx_room();

        /* Core 1 is behind: drop rather than split a disk frame. The only caller
           that can see this is the 2-byte prefix hand-off, which happens before
           any disk session exists. */
        if (room == 0)
            return;

        uint32_t take = (n > room) ? room : n;

        if (take > sizeof(relay))
            take = sizeof(relay);

        uint32_t relay_len = 0;

        dp_feed(buf, take, relay, sizeof(relay), &relay_len);

        if (relay_len)
            tx_push(relay, relay_len);

        disk_last_rx_us = time_us_64();

        buf += take;
        n -= take;
    }
#else
    tx_push(buf, n);
#endif

    tn.host_started = true; /* host is now talking to us: stop the banner */
#endif
}

void tunnel_cdc_rx(void) {
#ifdef DH_CDC_ENABLED
    uint8_t buf[64];

    /* Nothing to do unless the host actually has the port open. */
    if (!tud_cdc_n_connected(0))
        return;

    /* Only pull from the USB FIFO if we have room to buffer it; otherwise leave
       the data in place so the USB OUT endpoint keeps NAK-ing (backpressure).
       A disk session needs no relay room at all, so do not gate it on that. */
#ifdef DH_USB_DISK
    while (tx_free() >= sizeof(buf) || dp_session_active()) {
#else
    while (tx_free() >= sizeof(buf)) {
#endif
        uint32_t avail = tud_cdc_n_available(0);

        if (!avail)
            return;

        uint32_t n = (avail > sizeof(buf)) ? sizeof(buf) : avail;

#ifdef DH_USB_DISK
        /* Offer the bytes to the disk protocol first. dp_rx_room() says how many
           it can take right now (0 while core 1 is behind), and whatever it does
           not claim comes back as relay data for the peer board.

           The read must be capped BEFORE tud_cdc_n_read(), because bytes taken
           out of the FIFO and then dropped would garble the stream. */
        uint32_t room = dp_rx_room();

        if (room < n)
            n = room;

        if (n == 0)
            return; /* leave it in the FIFO; the OUT endpoint will NAK */
#endif

        n = tud_cdc_n_read(0, buf, n);

        if (!n)
            return;

        tunnel_cdc_push(buf, n);
    }
#endif
}

/* ==========================================================================
 *  CDC transmit path (core 0)
 * ========================================================================== */

static void tunnel_drain_to_host(void) {
#ifdef DH_CDC_ENABLED
    uint8_t chunk[128];

    while (tud_cdc_n_write_available(0) > 0 && rx_used() > 0) {
        uint32_t space = tud_cdc_n_write_available(0);
        uint32_t n = rx_pop(chunk, (space > sizeof(chunk)) ? sizeof(chunk) : space);

        if (!n)
            break;

        tud_cdc_n_write(0, chunk, n);
    }

    tud_cdc_n_write_flush(0);
#endif
}

#ifdef DH_USB_DISK
/* Writer: move queued disk-protocol replies (produced by core 1) to the CDC
   port. This is the only place those bytes may be written, since the USB 
   device stack is driven by core 0. */
static void disk_drain_to_host(void) {
#ifdef DH_CDC_ENABLED
    uint8_t chunk[128];

    while (tud_cdc_n_write_available(0) > 0) {
        uint32_t space = tud_cdc_n_write_available(0);
        uint32_t n = (space > sizeof(chunk)) ? sizeof(chunk) : space;

        if (!dp_out_pop(chunk, &n) || n == 0)
            break;

        tud_cdc_n_write(0, chunk, n);
    }

    tud_cdc_n_write_flush(0);
#endif
}
#endif

/* ==========================================================================
 *  Periodic task (core 0)
 * ========================================================================== */

/* Returns true when the control frame was queued. Called both from core 0 (the
   1 ms tick) and from core 1 (the receive path, right after N data frames), so a
   caller must not consume its "ack is owed" state when this returns false. */
static bool tunnel_send_ctrl(device_t *state) {
    uint16_t credit = (uint16_t) (rx_free() / TUNNEL_DATA_PER_FRAME);

    if (credit > TUNNEL_WINDOW)
        credit = TUNNEL_WINDOW;

    uart_packet_t packet = {
        .type = TUNNEL_CTRL_MSG,
        .data16 = { [0] = tn.rx_next, [1] = credit },
    };

    return queue_try_add(&state->uart_tx_queue, &packet);
}

/* Tell the local host which board role (A/B) this is, so the GUI can show the
   side. The line "#ROLE:A\n" deliberately contains no "DH" magic, so the host's
   frame parser treats it as an ignorable line. Sent once per connection, before
   any relayed bytes, so it cannot split an app frame. Returns true when sent. */
static bool tunnel_send_role_banner(void) {
#ifdef DH_CDC_ENABLED
    if (!tud_cdc_n_connected(0))
        return false;

    char banner[] = "#ROLE:A\n";
    banner[6] = (global_state.board_role == OUTPUT_A) ? 'A' : 'B';

    uint32_t len = (uint32_t) (sizeof(banner) - 1); /* exclude the NUL */

    if (tud_cdc_n_write_available(0) < len)
        return false;

    tud_cdc_n_write(0, banner, len);
    tud_cdc_n_write_flush(0);
    return true;
#else
    return true;
#endif
}

static void tunnel_tx_frame(device_t *state, uint16_t seq) {
    uint8_t slot = seq % TUNNEL_WINDOW;

    uart_packet_t packet = {
        .type = TUNNEL_DATA_MSG,
        .data16 = { [0] = seq },
    };

    memcpy(&packet.data[2], tn.re_buf[slot], TUNNEL_DATA_PER_FRAME);
    queue_try_add(&state->uart_tx_queue, &packet);
}

void tunnel_task(device_t *state) {
    bool enabled = tunnel_enabled();

    /* Disabling (host closed the port, or mirror mode turned on) fully resets
       the ARQ state. Enabling simply resumes with whatever the host queued. */
    if (!enabled) {
        if (tn.active) {
            tn.active = false;
            tunnel_reset();
        }
        return;
    }

    tn.active = true;

    uint64_t now = time_us_64();

#ifdef DH_USB_DISK
    /* While a disk session owns the CDC port every byte on it belongs to the
       disk protocol, so the tunnel must not emit anything (no banner, no relay
       frames, no ARQ) or it would garble the host's reply stream. */
    if (dp_session_active()) {
        if ((now - disk_last_rx_us) > DISK_IDLE_RELEASE_US) {
            /* Host went away without closing the port (crashed app, suspend):
               drop back to relay so DeskHop's own tunnel works again. dp_task()
               closes any half-written file when it sees the reset. */
            dp_reset();
            tunnel_reset();
        } else {
            disk_drain_to_host();
            tunnel_cdc_rx();
            return;
        }
    }

    /* Leftovers from a finished session must not leak into the tunnel bytes. */
    disk_drain_to_host();
#endif

    /* 0) Announce our board role to the host (for the GUI). Re-sent a few times
          right after a host connects, until the host starts sending us data, so
          a host-side purge around the DTR reset cannot lose it. Written before
          relaying peer bytes so it cannot split an app frame. */
    if (!tn.host_started && tn.banner_count < TUNNEL_BANNER_MAX &&
        (tn.banner_count == 0 || (now - tn.last_banner_us) >= TUNNEL_BANNER_PERIOD_US)) {
        if (tunnel_send_role_banner()) {
            tn.banner_count++;
            tn.last_banner_us = now;
        }
    }

    /* 1) Hand anything received from the peer to the local host. */
    tunnel_drain_to_host();

    /* ... and pick up anything the host queued while our buffer was full. */
    tunnel_cdc_rx();

    /* 2) Apply the peer's acknowledgement / credit. */
    uint16_t ack = tn.peer_ack;
    if ((int16_t) (ack - tn.tx_base) > 0 && (int16_t) (ack - tn.tx_next) <= 0)
        tn.tx_base = ack;

    uint16_t credit = tn.peer_credit;
    tn.window_limit = (credit < TUNNEL_WINDOW) ? credit : TUNNEL_WINDOW;

    /* 3) Periodically (re)send our own acknowledgement + credit. This is the
          safety net: the bulk of the acks now leave from core 1 as frames arrive
          (see handle_tunnel_data), which removes the up-to-1 ms stall the peer
          used to hit at the end of every send window. */
    if (now - tn.last_ctrl_us >= TUNNEL_CTRL_PERIOD_US) {
        tn.last_ctrl_us = now;

        if (tunnel_send_ctrl(state))
            tn.ack_pending = 0;
    }

    /* 4) Fill the window with new frames from the pending-send buffer. */
    while ((uint16_t) (tn.tx_next - tn.tx_base) < tn.window_limit &&
           tx_used() >= TUNNEL_DATA_PER_FRAME &&
           queue_get_level(&state->uart_tx_queue) < TUNNEL_MAX_QUEUED) {

        uint8_t slot = tn.tx_next % TUNNEL_WINDOW;
        tx_pop(tn.re_buf[slot], TUNNEL_DATA_PER_FRAME);

        tunnel_tx_frame(state, tn.tx_next);

        tn.tx_next++;
        tn.last_send_us = now;
    }

    /* 5) Retransmit the whole window if the peer went quiet. */
    if ((uint16_t) (tn.tx_next - tn.tx_base) > 0 && (now - tn.last_send_us) >= TUNNEL_RTO_US) {
        if (queue_get_level(&state->uart_tx_queue) < TUNNEL_MAX_QUEUED) {
            for (uint16_t seq = tn.tx_base; seq != tn.tx_next; seq++)
                tunnel_tx_frame(state, seq);
        }

        tn.last_send_us = now;
    }
}

/* ==========================================================================
 *  UART handlers (core 1)
 * ========================================================================== */

void handle_tunnel_data(uart_packet_t *packet, device_t *state) {
    if (!tn.active)
        return;

    uint16_t seq = packet->data16[0];

    /* First frame since we (re)enabled the tunnel: adopt the peer's numbering.
       The two hosts reset their ARQ independently, so after a reconnect the
       peer's sequence may not start at 0 (its tx_base was already advanced by
       an earlier session) while the difference is still well within
       TUNNEL_WINDOW -- exactly the range the gap heuristic below cannot flag.
       Adopting the first sequence makes a one-sided reconnect, or a DTR reset
       this board's firmware missed, heal on the very next frame. */
    if (!tn.rx_synced) {
        tn.rx_head = tn.rx_tail; /* drop anything stale from before the restart */
        tn.rx_next = seq;
        tn.rx_synced = true;
    }

    /* In steady state the peer's sequence can be at most one window ahead of (or
       behind) what we expect. A larger gap means the other board restarted its
       stream (e.g. its host reconnected), so we adopt its numbering and restart.
       This remains as a secondary safety net for gaps the first-frame sync above
       cannot see (e.g. a mid-session restart). */
    if (seq != tn.rx_next) {
        int16_t diff = (int16_t) (seq - tn.rx_next);

        if (diff > TUNNEL_WINDOW || diff < -TUNNEL_WINDOW) {
            tn.rx_head = tn.rx_tail; /* drop stale bytes from before the restart */
            tn.rx_next = seq;
        } else {
            return; /* out-of-order or duplicate */
        }
    }

    /* If the buffer is full we must NOT advance, or the bytes would be lost.
       Credits are sized so this should not happen; the sender will retransmit. */
    uint32_t used = (tn.rx_head - tn.rx_tail) & RX_MASK;
    if (used + TUNNEL_DATA_PER_FRAME >= TUNNEL_RX_BUF_SIZE)
        return;

    for (uint32_t i = 0; i < TUNNEL_DATA_PER_FRAME; i++) {
        tn.rx_buf[tn.rx_head] = packet->data[2 + i];
        tn.rx_head = (tn.rx_head + 1) & RX_MASK;
    }

    tn.rx_next = seq + 1;

    /* Ack from here (core 1) instead of waiting for the next 1 ms tunnel_task
       tick: the peer's send window is only a few KB, so a delayed ack idles the
       link for a measurable part of every window. If the UART queue is full the
       counter is left standing and the frame is retried on the next receive. */
    if (++tn.ack_pending >= TUNNEL_ACK_EVERY) {
        if (tunnel_send_ctrl(state))
            tn.ack_pending = 0;
    }
}

void handle_tunnel_ctrl(uart_packet_t *packet, device_t *state) {
    if (!tn.active)
        return;

    tn.peer_ack = packet->data16[0];
    tn.peer_credit = packet->data16[1];
}
