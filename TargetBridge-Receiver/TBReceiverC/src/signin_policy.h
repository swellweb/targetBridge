/* signin_policy.h — rules of the sign-in screen mode that need no macOS
 * frameworks, so the tests can check them.
 *
 * At the sign-in window nobody is logged in, and the Receiver accepts
 * connections from the network without knowing who connects. In this mode it
 * therefore only shows a picture and plays sound: nothing a connected device
 * sends may operate the iMac or change its settings. */

#ifndef TB_SIGNIN_POLICY_H
#define TB_SIGNIN_POLICY_H

#include <stddef.h>
#include <stdint.h>
#include <string.h>

#include "proto.h"

/* 1 for packets that are ignored in sign-in screen mode: mouse and keyboard
 * events, the input control request, clipboard text, and the system volume,
 * brightness, Night Shift and True Tone of the iMac. */
static inline int tb_signin_blocks_packet(uint8_t type) {
    switch (type) {
    case TB_PKT_INPUT_EVENT:
    case TB_PKT_INPUT_CONTROL:
    case TB_PKT_CLIPBOARD:
    case TB_PKT_VOLUME:
    case TB_PKT_BRIGHTNESS:
    case TB_PKT_DISPLAY_TWEAKS:
        return 1;
    default:
        return 0;
    }
}

/* 1 if an app at `resolved_path` (symbolic links already resolved) may be
 * registered for the sign-in window: an app bundle directly in
 * /Applications, which only administrators can change. */
static inline int tb_signin_app_path_allowed(const char *resolved_path) {
    static const char prefix[] = "/Applications/";
    static const char suffix[] = ".app";
    if (!resolved_path) return 0;
    const size_t len = strlen(resolved_path);
    const size_t prefix_len = sizeof(prefix) - 1;
    const size_t suffix_len = sizeof(suffix) - 1;
    if (len <= prefix_len + suffix_len) return 0;
    if (strncmp(resolved_path, prefix, prefix_len) != 0) return 0;
    if (strcmp(resolved_path + len - suffix_len, suffix) != 0) return 0;
    /* Directly in /Applications, not in a folder inside it. */
    if (strchr(resolved_path + prefix_len, '/') != NULL) return 0;
    if (strstr(resolved_path, "/../") != NULL) return 0;
    return 1;
}

/* Writes `text` to `dest` with every character that is special in an
 * extended regular expression escaped. Returns 0, or -1 if it doesn't fit. */
static inline int tb_signin_regex_escape(const char *text, char *dest, size_t size) {
    size_t j = 0;
    if (!text || !dest || size == 0) return -1;
    for (size_t i = 0; text[i] != '\0'; i++) {
        const int special = strchr(".[]{}()*+?^$|\\", text[i]) != NULL;
        if (j + (special ? 2 : 1) >= size) { dest[0] = '\0'; return -1; }
        if (special) dest[j++] = '\\';
        dest[j++] = text[i];
    }
    dest[j] = '\0';
    return 0;
}

#endif
