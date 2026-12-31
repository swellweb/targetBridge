/* redraw_limit.h — how often a screen that hardly changes is drawn.
 *
 * The main loop asks for the waiting screen on every pass, about 1000 times a
 * second. The picture stays on screen by itself, so it only needs drawing when
 * something changed, and now and then in case the window lost it.
 *
 * Header only, so the portable tests need nothing else.
 */

#ifndef TB_REDRAW_LIMIT_H
#define TB_REDRAW_LIMIT_H

#include <stdint.h>

struct tb_redraw_limit {
    int      drawn;     /* the current picture was drawn */
    uint32_t last_ms;   /* when */
};

/* The next call to tb_redraw_due draws. */
static inline void tb_redraw_invalidate(struct tb_redraw_limit *r) {
    r->drawn = 0;
}

/* 1: draw now, and the interval starts again. 0: the picture is recent enough.
 * Works across the wrap of a 32-bit millisecond clock. */
static inline int tb_redraw_due(struct tb_redraw_limit *r, uint32_t now_ms, uint32_t interval_ms) {
    if (r->drawn && now_ms - r->last_ms < interval_ms) return 0;
    r->drawn = 1;
    r->last_ms = now_ms;
    return 1;
}

#endif
