/* tb_clipboard.m — general pasteboard access without spawning processes. */

#import <AppKit/AppKit.h>
#include <string.h>

#include "tb_clipboard.h"

long tb_clipboard_change_count(void) {
    @autoreleasepool {
        return (long)[[NSPasteboard generalPasteboard] changeCount];
    }
}

int tb_clipboard_get_text(char *dest, size_t size) {
    if (!dest || size == 0) return 0;
    dest[0] = '\0';
    @autoreleasepool {
        NSString *text = [[NSPasteboard generalPasteboard] stringForType:NSPasteboardTypeString];
        if (!text) return 0;
        const char *utf8 = text.UTF8String;
        if (!utf8) return 0;
        size_t len = strlen(utf8);
        if (len >= size) {
            len = size - 1;
            /* Do not cut a multi-byte UTF-8 sequence in half. */
            while (len > 0 && (((unsigned char)utf8[len]) & 0xC0) == 0x80) len--;
        }
        memcpy(dest, utf8, len);
        dest[len] = '\0';
        return 1;
    }
}

void tb_clipboard_set_text(const char *text) {
    @autoreleasepool {
        NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
        [pasteboard clearContents];
        if (text && *text) {
            NSString *value = [NSString stringWithUTF8String:text];
            if (value) [pasteboard setString:value forType:NSPasteboardTypeString];
        }
    }
}
