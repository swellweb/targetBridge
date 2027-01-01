/* Sign-in screen mode: which packets are ignored, which app locations may be
 * installed, and the pattern that stops only our own instance. */

#include <stdio.h>
#include <string.h>

#include "signin_policy.h"

static int checks = 0;
static int failures = 0;

#define CHECK(cond) do { \
    checks++; \
    if (!(cond)) { failures++; fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); } \
} while (0)

static void test_blocked_packets(void) {
    /* Anything that operates the iMac or changes its settings. */
    CHECK(tb_signin_blocks_packet(TB_PKT_INPUT_EVENT));
    CHECK(tb_signin_blocks_packet(TB_PKT_INPUT_CONTROL));
    CHECK(tb_signin_blocks_packet(TB_PKT_CLIPBOARD));
    CHECK(tb_signin_blocks_packet(TB_PKT_VOLUME));
    CHECK(tb_signin_blocks_packet(TB_PKT_BRIGHTNESS));
    CHECK(tb_signin_blocks_packet(TB_PKT_DISPLAY_TWEAKS));

    /* Picture, sound and session control still work. */
    CHECK(!tb_signin_blocks_packet(TB_PKT_HELLO_RECEIVER));
    CHECK(!tb_signin_blocks_packet(TB_PKT_CREATE_SESSION_ACK));
    CHECK(!tb_signin_blocks_packet(TB_PKT_UI_LANGUAGE));
    CHECK(!tb_signin_blocks_packet(TB_PKT_PARAM_SETS));
    CHECK(!tb_signin_blocks_packet(TB_PKT_FRAME));
    CHECK(!tb_signin_blocks_packet(TB_PKT_RAW_FRAME));
    CHECK(!tb_signin_blocks_packet(TB_PKT_RAW_REGIONS));
    CHECK(!tb_signin_blocks_packet(TB_PKT_RAW_REGIONS_PART));
    CHECK(!tb_signin_blocks_packet(TB_PKT_RAW_DPCM));
    CHECK(!tb_signin_blocks_packet(TB_PKT_AUDIO_FRAME));
    CHECK(!tb_signin_blocks_packet(TB_PKT_CURSOR));
    CHECK(!tb_signin_blocks_packet(TB_PKT_HEARTBEAT));
    CHECK(!tb_signin_blocks_packet(TB_PKT_TEARDOWN));
    CHECK(!tb_signin_blocks_packet(TB_PKT_TEST_DATA));
}

static void test_app_location(void) {
    CHECK(tb_signin_app_path_allowed("/Applications/TargetBridge Receiver.app"));
    CHECK(tb_signin_app_path_allowed("/Applications/Renamed.app"));

    CHECK(!tb_signin_app_path_allowed(NULL));
    CHECK(!tb_signin_app_path_allowed(""));
    CHECK(!tb_signin_app_path_allowed("/Applications/"));
    CHECK(!tb_signin_app_path_allowed("/Applications/.app"));
    CHECK(!tb_signin_app_path_allowed("/Users/me/Applications/TargetBridge Receiver.app"));
    CHECK(!tb_signin_app_path_allowed("/Users/me/Downloads/TargetBridge Receiver.app"));
    CHECK(!tb_signin_app_path_allowed("/Users/Shared/TargetBridge Receiver.app"));
    CHECK(!tb_signin_app_path_allowed("/private/tmp/TargetBridge Receiver.app"));
    /* App Translocation: started from the download folder. */
    CHECK(!tb_signin_app_path_allowed(
        "/private/var/folders/ab/x/T/AppTranslocation/1234/d/TargetBridge Receiver.app"));
    CHECK(!tb_signin_app_path_allowed("/Applications/Folder/TargetBridge Receiver.app"));
    CHECK(!tb_signin_app_path_allowed("/Applications/../tmp/TargetBridge Receiver.app"));
    CHECK(!tb_signin_app_path_allowed("/ApplicationsX/TargetBridge Receiver.app"));
    CHECK(!tb_signin_app_path_allowed("/Applications/TargetBridge Receiver.app/Contents"));
    CHECK(!tb_signin_app_path_allowed("/Applications/TargetBridge Receiver"));
}

static void test_regex_escape(void) {
    char out[128];
    CHECK(tb_signin_regex_escape("/Applications/TargetBridge Receiver.app/Contents/MacOS/TargetBridgeReceiver",
                                 out, sizeof(out)) == 0);
    CHECK(strcmp(out, "/Applications/TargetBridge Receiver\\.app/Contents/MacOS/TargetBridgeReceiver") == 0);

    CHECK(tb_signin_regex_escape("a.b[c]{d}(e)*+?^$|\\", out, sizeof(out)) == 0);
    CHECK(strcmp(out, "a\\.b\\[c\\]\\{d\\}\\(e\\)\\*\\+\\?\\^\\$\\|\\\\") == 0);

    char tiny[4];
    CHECK(tb_signin_regex_escape("abc", tiny, sizeof(tiny)) == 0);
    CHECK(strcmp(tiny, "abc") == 0);
    CHECK(tb_signin_regex_escape("abcd", tiny, sizeof(tiny)) == -1);
    CHECK(tiny[0] == '\0');
    CHECK(tb_signin_regex_escape("a.b", tiny, sizeof(tiny)) == -1);
    CHECK(tb_signin_regex_escape(NULL, tiny, sizeof(tiny)) == -1);
}

int main(void) {
    test_blocked_packets();
    test_app_location();
    test_regex_escape();
    if (failures) {
        fprintf(stderr, "signin policy: %d of %d checks failed\n", failures, checks);
        return 1;
    }
    printf("signin policy tests passed (%d checks)\n", checks);
    return 0;
}
