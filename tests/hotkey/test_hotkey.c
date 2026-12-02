/*
 * Host-side unit test for the output-switching hotkey.
 *
 * The hotkey table itself lives in src/keyboard.c, which drags in the whole
 * Pico SDK. What actually decides whether a keypress switches outputs is
 * (a) the HOTKEY_MODIFIER / HOTKEY_TOGGLE values from src/include/user_config.h
 * and (b) the matching rule in check_specific_hotkey(). The test below pulls
 * the real values from the real header and mirrors the matching rule, so a
 * change that re-introduces the plain Ctrl + Tab shortcut fails here.
 *
 * Build + run:  tests/hotkey/run.sh
 */

#include <stdio.h>

#include "class/hid/hid.h" /* HID_KEY_*, KEYBOARD_MODIFIER_* */
#include "user_config.h"   /* HOTKEY_MODIFIER, HOTKEY_TOGGLE */

/* ==========================================================================
 *  Minimal test framework
 * ========================================================================== */

static int checks;
static int failures;

#define CHECK(cond)                                                          \
    do {                                                                     \
        checks++;                                                            \
        if (!(cond)) {                                                       \
            failures++;                                                      \
            printf("  FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond);         \
        }                                                                    \
    } while (0)

/* ==========================================================================
 *  Mirrors of the firmware-side definitions we need
 * ========================================================================== */

#define KEYS_IN_USB_REPORT 6

/* hotkey_combo_t as defined in src/include/structs.h (minus the handler
   pointer and the flags we don't need here). */
typedef struct {
    uint8_t modifier;
    uint8_t keys[KEYS_IN_USB_REPORT];
    uint8_t key_count;
} hotkey_combo_t;

/* The output-switching hotkey, exactly as registered in src/keyboard.c */
static const hotkey_combo_t toggle_hotkey = {.modifier  = HOTKEY_MODIFIER,
                                             .keys      = {HOTKEY_TOGGLE},
                                             .key_count = 1};

/* Copy of key_in_report() from src/keyboard.c */
static bool key_in_report(uint8_t key, const hid_keyboard_report_t *report) {
    for (int j = 0; j < KEYS_IN_USB_REPORT; j++) {
        if (key == report->keycode[j])
            return true;
    }

    return false;
}

/* Copy of check_specific_hotkey() from src/keyboard.c: every modifier listed
   in the hotkey must be held down, and every key must be in the report. */
static bool check_specific_hotkey(hotkey_combo_t keypress, const hid_keyboard_report_t *report) {
    if (keypress.modifier != (report->modifier & keypress.modifier))
        return false;

    for (int n = 0; n < keypress.key_count; n++) {
        if (!key_in_report(keypress.keys[n], report))
            return false;
    }

    return true;
}

/* Build a one-key report with the given modifier byte */
static hid_keyboard_report_t report_with(uint8_t modifier, uint8_t key) {
    hid_keyboard_report_t report = {0};
    report.modifier              = modifier;
    report.keycode[0]            = key;
    return report;
}

int main(void) {
    printf("output-switching hotkey\n");

    /* --- What the firmware is configured with ---------------------------- */
    printf("  modifier=0x%02X key=0x%02X\n", HOTKEY_MODIFIER, HOTKEY_TOGGLE);

    CHECK(HOTKEY_TOGGLE == HID_KEY_TAB);
    CHECK(HOTKEY_MODIFIER == (KEYBOARD_MODIFIER_LEFTCTRL | KEYBOARD_MODIFIER_LEFTALT));

    /* --- The documented shortcut must switch ------------------------------ */
    hid_keyboard_report_t ctrl_alt_tab =
        report_with(KEYBOARD_MODIFIER_LEFTCTRL | KEYBOARD_MODIFIER_LEFTALT, HID_KEY_TAB);
    CHECK(check_specific_hotkey(toggle_hotkey, &ctrl_alt_tab));

    /* Modifier order / extra modifiers must not matter, as long as Ctrl+Alt
       are both held (check_specific_hotkey is a subset test). */
    hid_keyboard_report_t ctrl_alt_shift_tab =
        report_with(KEYBOARD_MODIFIER_LEFTCTRL | KEYBOARD_MODIFIER_LEFTALT |
                        KEYBOARD_MODIFIER_LEFTSHIFT,
                    HID_KEY_TAB);
    CHECK(check_specific_hotkey(toggle_hotkey, &ctrl_alt_shift_tab));

    /* --- Plain Ctrl + Tab must NOT switch anymore ------------------------- */
    hid_keyboard_report_t ctrl_tab = report_with(KEYBOARD_MODIFIER_LEFTCTRL, HID_KEY_TAB);
    CHECK(!check_specific_hotkey(toggle_hotkey, &ctrl_tab));

    /* ... and neither may any other near miss. */
    hid_keyboard_report_t rctrl_tab = report_with(KEYBOARD_MODIFIER_RIGHTCTRL, HID_KEY_TAB);
    CHECK(!check_specific_hotkey(toggle_hotkey, &rctrl_tab));

    hid_keyboard_report_t alt_tab = report_with(KEYBOARD_MODIFIER_LEFTALT, HID_KEY_TAB);
    CHECK(!check_specific_hotkey(toggle_hotkey, &alt_tab));

    hid_keyboard_report_t tab_only = report_with(0, HID_KEY_TAB);
    CHECK(!check_specific_hotkey(toggle_hotkey, &tab_only));

    /* Everyday Ctrl + C / Ctrl + V must keep going to the OS untouched. */
    hid_keyboard_report_t ctrl_c = report_with(KEYBOARD_MODIFIER_LEFTCTRL, HID_KEY_C);
    CHECK(!check_specific_hotkey(toggle_hotkey, &ctrl_c));

    hid_keyboard_report_t ctrl_alt_c =
        report_with(KEYBOARD_MODIFIER_LEFTCTRL | KEYBOARD_MODIFIER_LEFTALT, HID_KEY_C);
    CHECK(!check_specific_hotkey(toggle_hotkey, &ctrl_alt_c));

    printf("%d checks, %d failures\n", checks, failures);

    return failures ? 1 : 0;
}
