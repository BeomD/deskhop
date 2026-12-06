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
#include "hid_report.h"

_Static_assert(MAX_DEVICES <= CFG_TUH_DEVICE_MAX,
               "MAX_DEVICES must not exceed CFG_TUH_DEVICE_MAX");

/* ================================================== *
 * ===========  TinyUSB Device Callbacks  =========== *
 * ================================================== */

/* Answer GET_REPORT with the current LED state. */
static uint16_t get_led_report(uint8_t *buffer, uint16_t request_len) {
    /* Guardrails for size ... */
    if (request_len < 1)
        return 0;

    /* ... to ensure we don't write to memory outside the provided buffer */
    buffer[0] = global_state.keyboard_leds_desired[BOARD_ROLE];

    /* Return the number of bytes written to the buffer. LED report is 1 byte. */
    return 1;
}

/* Answer GET_REPORT with the current keyboard state. */
static uint16_t get_keyboard_report(uint8_t *buffer, uint16_t request_len) {
    hid_keyboard_report_t report = {0};

    /* If the request buffer is too small, we cannot provide the report */
    if (request_len < sizeof(report))
        return 0;

    /* Inactive output should not be able to read the keyboard state */
    if (CURRENT_BOARD_IS_ACTIVE_OUTPUT)
        combine_kbd_states(&global_state, &report);

    memcpy(buffer, &report, sizeof(report));
    return sizeof(report);
}

/* Return the current keyboard and LED state for GET_REPORT. */
uint16_t tud_hid_get_report_cb(uint8_t instance,
                               uint8_t report_id,
                               hid_report_type_t report_type,
                               uint8_t *buffer,
                               uint16_t request_len) {
    /* Only the keyboard interface answers GET reports. */
    if (instance != ITF_NUM_HID)
        return 0;

    /* Boot protocol omits the report ID, report protocol uses REPORT_ID_KEYBOARD. */
    if (report_id != REPORT_ID_NONE && report_id != REPORT_ID_KEYBOARD)
        return 0;

    switch (report_type) {
        case HID_REPORT_TYPE_OUTPUT:
            return get_led_report(buffer, request_len);

        case HID_REPORT_TYPE_INPUT:
            return get_keyboard_report(buffer, request_len);

        default:
            return 0;
    }
}

/**
 * Computer controls our LEDs by sending USB SetReport messages with a payload
 * of just 1 byte and report type output. It's type 0x21 (USB_REQ_DIR_OUT |
 * USB_REQ_TYP_CLASS | USB_REQ_REC_IFACE) Request code for SetReport is 0x09,
 * report type is 0x02 (HID_REPORT_TYPE_OUTPUT). We get a set_report callback
 * from TinyUSB device HID and then figure out what to do with the LEDs.
 */
void tud_hid_set_report_cb(uint8_t instance,
                           uint8_t report_id,
                           hid_report_type_t report_type,
                           uint8_t const *buffer,
                           uint16_t bufsize) {

    /* We received a report on the config report ID */
    if (instance == ITF_NUM_HID_VENDOR && report_id == REPORT_ID_VENDOR) {
        /* Security - only if config mode is enabled are we allowed to do anything. While the report_id
           isn't even advertised when not in config mode, security must always be explicit and never assume */
        if (!global_state.config_mode_active)
            return;

        /* We insist on a fixed size packet. No overflows. */
        if (bufsize != RAW_PACKET_LENGTH)
            return;

        /* Rebuild the packet from the on-wire frame. The in-memory uart_packet_t
           has a larger data field than a normal frame, so the trailing checksum
           must be mapped explicitly instead of assuming it directly follows the
           data field. */
        uart_packet_t packet = {0};
        packet.type = buffer[START_LENGTH];
        memcpy(packet.data, buffer + START_LENGTH + TYPE_LENGTH, PACKET_DATA_LENGTH);
        packet.checksum = buffer[START_LENGTH + TYPE_LENGTH + PACKET_DATA_LENGTH];

        /* Only a certain packet types are accepted */
        if (!validate_packet(&packet))
            return;

        process_packet(&packet, &global_state);
    }

    /* LED reports use REPORT_ID_KEYBOARD, or 0 in boot protocol (no report ID byte). */
    if (report_id != REPORT_ID_KEYBOARD && report_id != REPORT_ID_NONE)
        return;

    /* The LED report is exactly one byte of "output" type. */
    if (bufsize != 1 || report_type != HID_REPORT_TYPE_OUTPUT)
        return;

    uint8_t leds = buffer[0];

    /* If we are using caps lock LED to indicate the chosen output, that has priority */
    if (global_state.config.kbd_led_as_indicator) {
        leds = leds & 0xFD; /* 1111 1101 (Clear Caps Lock bit) */

        if (global_state.active_output)
            leds |= KEYBOARD_LED_CAPSLOCK;
    }

    global_state.keyboard_leds_desired[BOARD_ROLE] = leds;

    /* If the board has a keyboard connected directly, restore those leds. */
    if (global_state.keyboard_connected && CURRENT_BOARD_IS_ACTIVE_OUTPUT)
        restore_leds(&global_state);

    /* Always send to the other one, so it is aware of the change */
    send_value(leds, KBD_SET_REPORT_MSG);
}

/* Invoked when device is mounted */
void tud_mount_cb(void) {
    global_state.tud_connected = true;
}

/* Invoked when device is unmounted */
void tud_umount_cb(void) {
    global_state.tud_connected = false;
}

#ifdef DH_CDC_ENABLED
/* ==========================================================================
 *  CDC port arbitration
 *
 *  One CDC port, three mutually exclusive streams:
 *
 *    "KI"    virtual keyboard injection (KeyTyper): 8-byte HID reports follow
 *    "DW"    Writer disk session   (diskproto.c)
 *    "DH"    Transfer tunnel       (tunnel.c)
 *
 *  The first two bytes of a connection decide. This replaces the old
 *  mirror-mode flag, which had the side effect of switching the port between
 *  keystrokes and data -- so a file transfer and the keyboard mirroring hotkey
 *  could not coexist, and the user had to toggle a hotkey first.
 *
 *  Injection is now opt-in per connection by the host app (KeyTyper sends "KI"
 *  right after opening the port). No hotkey, and it cannot be entered by
 *  accident: no tunnel or disk frame starts with 'K'.
 * ========================================================================== */

static uint8_t cdc_prefix[2];
static uint8_t cdc_prefix_len; /* bytes sniffed so far for this connection */
static bool cdc_routed;        /* prefix decided, stream type known        */
static bool cdc_inject;        /* stream is HID reports, not tunnel data   */

/* True while the host is injecting keystrokes: the tunnel must stay silent (no
   role banner, no relay bytes) or it would garble the report stream. */
bool cdc_inject_active(void) { return cdc_inject; }

static void cdc_route_reset(void) {
    cdc_prefix_len = 0;
    cdc_routed     = false;
    cdc_inject     = false;
}

/* Dropping DTR means the host closed the port: the next open starts a new
   stream and has to be sniffed again. */
void tud_cdc_line_state_cb(uint8_t itf, bool dtr, bool rts) {
    (void) rts;

    if (itf == 0 && !dtr)
        cdc_route_reset();
}

static void cdc_inject_bytes(const uint8_t *buf, uint32_t n) {
    static uint8_t report[KBD_REPORT_LENGTH];
    static uint8_t len = 0;

    /* Frames are exactly one HID keyboard report (modifier + 6 keycodes). */
    for (uint32_t i = 0; i < n; i++) {
        report[len++] = buf[i];

        if (len >= KBD_REPORT_LENGTH) {
            inject_keyboard_report(&global_state, report, KBD_REPORT_LENGTH);
            len = 0;
        }
    }
}

/* Called when the host sends data over the CDC (virtual serial) interface. */
void tud_cdc_rx_cb(uint8_t itf) {
    /* Everything here uses CDC interface 0. Anything else is ignored. */
    if (itf != 0)
        return;

    uint8_t buf[64];

    /* 1) Hold back the first two bytes of a connection until we know which
          stream this is. Both sniffed bytes are then handed to the chosen path,
          so nothing is lost and no frame is ever split. */
    if (!cdc_routed) {
        uint32_t avail = tud_cdc_n_available(itf);

        if (avail == 0)
            return;

        uint32_t want = (uint32_t) (2 - cdc_prefix_len);

        if (want > avail)
            want = avail;

        cdc_prefix_len += (uint8_t) tud_cdc_n_read(itf, cdc_prefix + cdc_prefix_len, want);

        if (cdc_prefix_len < 2)
            return;

        cdc_routed = true;

        if (cdc_prefix[0] == 'K' && cdc_prefix[1] == 'I') {
            cdc_inject     = true;
            cdc_prefix_len = 0; /* the marker itself is not data */
        }

#ifdef DH_DEBUG_CDC_FLASH
        if (cdc_prefix[0] == 'f' && cdc_prefix[1] == 'l') {
            char rest[3];

            if (tud_cdc_n_read(itf, rest, 3) == 3 && memcmp(rest, "ash", 3) == 0) {
                reset_usb_boot(0, 0);
                return;
            }
        }
#endif
    }

    /* 2) Injection stream: collect 8-byte reports. */
    if (cdc_inject) {
        uint32_t count = tud_cdc_n_available(itf);

        if (count == 0)
            return;

        if (count > sizeof(buf))
            count = sizeof(buf);

        count = tud_cdc_n_read(itf, buf, count);
        cdc_inject_bytes(buf, count);
        return;
    }

    /* 3) Data stream: replay the sniffed prefix, then let the tunnel/disk path
          drain the FIFO as usual. */
    if (cdc_prefix_len) {
        tunnel_cdc_push(cdc_prefix, cdc_prefix_len);
        cdc_prefix_len = 0;
    }

    tunnel_cdc_rx();
}
#endif

/* ================================================== *
 * ===============  USB HOST Section  =============== *
 * ================================================== */

void tuh_hid_umount_cb(uint8_t dev_addr, uint8_t instance) {
    uint8_t itf_protocol = tuh_hid_interface_protocol(dev_addr, instance);

    if (dev_addr > MAX_DEVICES || instance >= MAX_INTERFACES)
        return;

    hid_interface_t *iface = &global_state.iface[dev_addr-1][instance];

    switch (itf_protocol) {
        case HID_ITF_PROTOCOL_KEYBOARD:
            global_state.keyboard_connected = false;
            break;

        case HID_ITF_PROTOCOL_MOUSE:
            global_state.mouse_connected = false;
            break;
    }

    /* Also clear the interface structure, otherwise plugging something else later
       might be a fun (and confusing) experience */
    memset(iface, 0, sizeof(hid_interface_t));
}

void tuh_hid_mount_cb(uint8_t dev_addr, uint8_t instance, uint8_t const *desc_report, uint16_t desc_len) {
    uint8_t itf_protocol = tuh_hid_interface_protocol(dev_addr, instance);

    if (dev_addr > MAX_DEVICES || instance >= MAX_INTERFACES)
        return;

    /* Get interface information */
    hid_interface_t *iface = &global_state.iface[dev_addr-1][instance];

    iface->protocol = tuh_hid_get_protocol(dev_addr, instance);

    /* Parse the report descriptor into our internal structure. */
    parse_report_descriptor(iface, desc_report, desc_len);

    switch (itf_protocol) {
        case HID_ITF_PROTOCOL_KEYBOARD:
            if (global_state.config.enforce_ports && BOARD_ROLE == OUTPUT_B)
                return;

            if (global_state.config.force_kbd_boot_protocol)
                tuh_hid_set_protocol(dev_addr, instance, HID_PROTOCOL_BOOT);

            /* Keeping this is required for setting leds from device set_report callback */
            global_state.kbd_dev_addr       = dev_addr;
            global_state.kbd_instance       = instance;
            global_state.keyboard_connected = true;
            break;

        case HID_ITF_PROTOCOL_MOUSE:
            if (global_state.config.enforce_ports && BOARD_ROLE == OUTPUT_A)
                return;

            if (global_state.config.force_mouse_boot_mode) {
                /* User requested boot mode - simpler protocol for compatibility.
                   Note: many mice still send wheel data even in boot mode. */
                tuh_hid_set_protocol(dev_addr, instance, HID_PROTOCOL_BOOT);
            } else {
                /* Switch to using report protocol instead of boot, it's more complicated but
                   at least we get all the information we need (looking at you, mouse wheel) */
                if (tuh_hid_get_protocol(dev_addr, instance) == HID_PROTOCOL_BOOT) {
                    tuh_hid_set_protocol(dev_addr, instance, HID_PROTOCOL_REPORT);
                }
            }
            global_state.mouse_connected = true;
            break;

        case HID_ITF_PROTOCOL_NONE:
            break;
    }

    /* Also set mouse_connected if report descriptor contains mouse, even if interface
       protocol says keyboard. This handles composite devices like QMK. */
    if (iface->mouse.is_found) {
        global_state.mouse_connected = true;
    }

    /* Flash local led to indicate a device was connected */
    blink_led(&global_state);

    /* Also signal the other board to flash LED, to enable easy verification if serial works */
    send_value(ENABLE, FLASH_LED_MSG);

    /* Kick off the report querying */
    tuh_hid_receive_report(dev_addr, instance);
}

/* Invoked when received report from device via interrupt endpoint */
void tuh_hid_report_received_cb(uint8_t dev_addr, uint8_t instance, uint8_t const *report, uint16_t len) {
    uint8_t const itf_protocol = tuh_hid_interface_protocol(dev_addr, instance);

    if (dev_addr > MAX_DEVICES || instance >= MAX_INTERFACES)
        return;

    hid_interface_t *iface = &global_state.iface[dev_addr-1][instance];

    /* Calculate a device index that distinguishes between different devices
       while staying within the bounds of MAX_DEVICES.

       Device index assignment:
       - 0: Primary keyboard (the one set in tuh_hid_mount_cb)
       - 1: Mouse devices
       - MAX_DEVICES-2: Secondary keyboards (e.g., wireless keyboard through unified dongle)
       - (dev_addr-1) % (MAX_DEVICES-1): Other devices

       Note: Slot MAX_DEVICES-1 is reserved for the remote device (used in handle_keyboard_uart_msg) */
    uint8_t device_idx;

    if (itf_protocol == HID_ITF_PROTOCOL_KEYBOARD) {
        if (dev_addr == global_state.kbd_dev_addr && instance == global_state.kbd_instance) {
            /* Primary keyboard */
            device_idx = 0;
        } else {
            /* Secondary keyboard (e.g., wireless keyboard through unified dongle) */
            device_idx = (MAX_DEVICES - 2);
        }
    } else if (itf_protocol == HID_ITF_PROTOCOL_MOUSE) {
        /* Mouse devices */
        device_idx = 1;
    } else {
        /* Other devices */
        device_idx = (dev_addr - 1) % (MAX_DEVICES - 1);
    }

    /* Boot protocol reports omit descriptor report IDs. */
    bool report_has_id = iface->uses_report_id && iface->protocol != HID_PROTOCOL_BOOT;

    /* If the report has an ID, use its report handler. If not, choose by interface protocol. */
    if (report_has_id || itf_protocol == HID_ITF_PROTOCOL_NONE) {
        uint8_t report_id = report_has_id ? report[0] : REPORT_ID_NONE;

        process_report_f receiver = report_receivers[iface->report_handler[report_id]];

        if (receiver != NULL)
            receiver((uint8_t *)report, len, device_idx, iface);
    }
    else if (itf_protocol == HID_ITF_PROTOCOL_KEYBOARD) {
        process_keyboard_report((uint8_t *)report, len, device_idx, iface);
    }
    else if (itf_protocol == HID_ITF_PROTOCOL_MOUSE) {
        process_mouse_report((uint8_t *)report, len, device_idx, iface);
    }

    /* Continue requesting reports */
    tuh_hid_receive_report(dev_addr, instance);
}

/* Set protocol in a callback. This is tied to an interface, not a specific report ID */
void tuh_hid_set_protocol_complete_cb(uint8_t dev_addr, uint8_t idx, uint8_t protocol) {
    if (dev_addr > MAX_DEVICES || idx >= MAX_INTERFACES)
        return;

    hid_interface_t *iface = &global_state.iface[dev_addr-1][idx];
    iface->protocol = protocol;
}
