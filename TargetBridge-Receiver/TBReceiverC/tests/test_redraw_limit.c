/* test_redraw_limit.c — the waiting screen is not drawn on every loop pass. */

#include "redraw_limit.h"

#include <stdio.h>
#include <string.h>

static int checks;
static int failures;

#define CHECK(condition) do { \
    checks++; \
    if (!(condition)) { \
        failures++; \
        fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #condition); \
    } \
} while (0)

static void test_interval(void) {
    struct tb_redraw_limit r;
    memset(&r, 0, sizeof(r));
    /* The first picture is always drawn, at any clock value (0 included). */
    CHECK(tb_redraw_due(&r, 0, 500) == 1);
    CHECK(tb_redraw_due(&r, 1, 500) == 0);
    CHECK(tb_redraw_due(&r, 499, 500) == 0);
    CHECK(tb_redraw_due(&r, 500, 500) == 1);
    CHECK(tb_redraw_due(&r, 501, 500) == 0);
}

static void test_change_is_drawn_at_once(void) {
    struct tb_redraw_limit r;
    memset(&r, 0, sizeof(r));
    CHECK(tb_redraw_due(&r, 1000, 500) == 1);
    tb_redraw_invalidate(&r);
    CHECK(tb_redraw_due(&r, 1001, 500) == 1);
    CHECK(tb_redraw_due(&r, 1002, 500) == 0);
}

/* One second of loop passes, 1 ms apart. */
static void test_one_second(void) {
    struct tb_redraw_limit r;
    memset(&r, 0, sizeof(r));
    int drawn = 0;
    for (uint32_t t = 0; t < 1000; t++) drawn += tb_redraw_due(&r, t, 500);
    CHECK(drawn == 2);
}

static void test_clock_wraps(void) {
    struct tb_redraw_limit r;
    memset(&r, 0, sizeof(r));
    CHECK(tb_redraw_due(&r, UINT32_MAX - 99, 500) == 1);
    CHECK(tb_redraw_due(&r, 100, 500) == 0);
    CHECK(tb_redraw_due(&r, 400, 500) == 1);
}

int main(void) {
    test_interval();
    test_change_is_drawn_at_once();
    test_one_second();
    test_clock_wraps();
    if (failures) {
        fprintf(stderr, "redraw limit tests: %d of %d checks failed\n", failures, checks);
        return 1;
    }
    printf("redraw limit tests: %d checks passed\n", checks);
    return 0;
}
