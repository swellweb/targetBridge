/* tb_clipboard.h — in-process access to the general pasteboard.
 *
 * Replaces popen("pbpaste") / popen("pbcopy"): spawning a shell and a helper
 * process on the main thread blocked the render/decode loop for tens of
 * milliseconds per call, and receiverMaster mode polled it every 100 ms. */

#ifndef TB_CLIPBOARD_H
#define TB_CLIPBOARD_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Pasteboard change counter; cheap to poll. Changes on every copy. */
long tb_clipboard_change_count(void);

/* Copies the current plain-text contents into dest (NUL-terminated, truncated
 * on a UTF-8 boundary to fit). Returns 1 on success, 0 if there is no text. */
int tb_clipboard_get_text(char *dest, size_t size);

/* Replaces the pasteboard contents with text (empty clears it). */
void tb_clipboard_set_text(const char *text);

#ifdef __cplusplus
}
#endif

#endif
