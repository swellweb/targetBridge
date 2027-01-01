/* tb_signin_mode.m — see tb_signin_mode.h. */

#import "tb_signin_mode.h"
#import "signin_policy.h"

#import <AppKit/AppKit.h>
#import <SystemConfiguration/SystemConfiguration.h>

#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int g_signin_active = 0;

void tb_signin_set_active(int active) {
    g_signin_active = active ? 1 : 0;
}

int tb_signin_active(void) {
    return g_signin_active;
}

void tb_signin_prepare_windows(void) {
    if (!g_signin_active) return;
    for (NSWindow *window in NSApp.windows) {
        /* Without this, AppKit keeps the window hidden while no user is
         * logged in. */
        window.canBecomeVisibleWithoutLogin = YES;
        window.collectionBehavior |= NSWindowCollectionBehaviorCanJoinAllSpaces |
                                     NSWindowCollectionBehaviorFullScreenAuxiliary;
    }
    /* Take the keyboard from the sign-in window while the picture is shown,
     * so Esc reaches the Receiver. */
    [NSApp activateIgnoringOtherApps:YES];
}

int tb_signin_console_user_logged_in(void) {
    uid_t uid = 0;
    CFStringRef user = SCDynamicStoreCopyConsoleUser(NULL, &uid, NULL);
    if (!user) return 0;
    const int logged_in = CFStringCompare(user, CFSTR("loginwindow"), 0) != kCFCompareEqualTo;
    CFRelease(user);
    return logged_in;
}

int tb_signin_installed(void) {
    return access(TB_SIGNIN_LAUNCH_AGENT_PATH, F_OK) == 0;
}

static void tb_signin_set_error(char *error, size_t error_size, NSString *message) {
    if (error && error_size > 0) {
        snprintf(error, error_size, "%s", message.UTF8String ? message.UTF8String : "unknown error");
    }
}

/* Runs `command` as root after the standard administrator prompt. */
static int tb_signin_run_as_admin(NSString *command, char *error, size_t error_size) {
    NSString *escaped = [[command stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
        stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
    NSString *source = [NSString stringWithFormat:
        @"do shell script \"%@\" with administrator privileges", escaped];
    NSAppleScript *script = [[NSAppleScript alloc] initWithSource:source];
    NSDictionary *info = nil;
    [script executeAndReturnError:&info];
    if (!info) return 0;
    NSNumber *code = info[NSAppleScriptErrorNumber];
    if (code.integerValue == -128) return 1; /* cancelled */
    tb_signin_set_error(error, error_size, info[NSAppleScriptErrorMessage] ?: @"unknown error");
    return -1;
}

static NSString *tb_signin_shell_quote(NSString *value) {
    return [NSString stringWithFormat:@"'%@'",
            [value stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"]];
}

int tb_signin_install(char *error, size_t error_size) {
    @autoreleasepool {
        NSString *executable = NSBundle.mainBundle.executablePath;
        if (executable.length == 0) {
            tb_signin_set_error(error, error_size, @"Receiver executable not found");
            return -1;
        }
        /* macOS starts this path as root's LaunchAgent at the sign-in window,
         * so it must be a place that only administrators can change. An app
         * started from the download folder runs from a temporary copy and is
         * refused here too. */
        char resolved[PATH_MAX];
        const char *bundle_path = NSBundle.mainBundle.bundlePath.fileSystemRepresentation;
        if (!bundle_path || !realpath(bundle_path, resolved) ||
            !tb_signin_app_path_allowed(resolved)) {
            fprintf(stderr, "[signin] not installing: %s is not in /Applications\n",
                    bundle_path ? bundle_path : "(unknown)");
            tb_signin_set_error(error, error_size,
                                @"Move TargetBridge Receiver to the Applications folder first");
            return TB_SIGNIN_NOT_IN_APPLICATIONS;
        }
        NSDictionary *plist = @{
            @"Label": @TB_SIGNIN_LAUNCH_AGENT_LABEL,
            @"ProgramArguments": @[ executable, @"--login-window" ],
            /* Only in the sign-in window's session, never in a user's. */
            @"LimitLoadToSessionType": @"LoginWindow",
            @"RunAtLoad": @YES,
            /* Restart after a crash, but not after a normal exit (someone
             * logged in). */
            @"KeepAlive": @{ @"SuccessfulExit": @NO },
            @"ProcessType": @"Interactive",
            /* Someone logging in ends the sign-in window's session; don't
             * let launchd wait the default 20 s for this instance. */
            @"ExitTimeOut": @5,
            @"StandardOutPath": @TB_SIGNIN_LOG_PATH,
            @"StandardErrorPath": @TB_SIGNIN_LOG_PATH,
        };
        NSError *serializeError = nil;
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:plist
                                                                  format:NSPropertyListXMLFormat_v1_0
                                                                 options:0
                                                                   error:&serializeError];
        NSString *temp = [NSTemporaryDirectory() stringByAppendingPathComponent:
                          @TB_SIGNIN_LAUNCH_AGENT_LABEL ".plist"];
        if (!data || ![data writeToFile:temp atomically:YES]) {
            tb_signin_set_error(error, error_size,
                                serializeError.localizedDescription ?: @"could not write the LaunchAgent");
            return -1;
        }
        NSString *target = @TB_SIGNIN_LAUNCH_AGENT_PATH;
        NSString *logDir = @TB_SIGNIN_LOG_DIR;
        NSString *command = [NSString stringWithFormat:
            /* The log folder: writable by root only, readable by everyone. */
            @"/bin/mkdir -p /Library/LaunchAgents %@ && "
             "/usr/sbin/chown root:wheel %@ && /bin/chmod 755 %@ && "
             "/bin/cp %@ %@ && /usr/sbin/chown root:wheel %@ && /bin/chmod 644 %@ ; "
             "status=$? ; /bin/rm -f %@ ; exit $status",
            tb_signin_shell_quote(logDir), tb_signin_shell_quote(logDir), tb_signin_shell_quote(logDir),
            tb_signin_shell_quote(temp), tb_signin_shell_quote(target),
            tb_signin_shell_quote(target), tb_signin_shell_quote(target),
            tb_signin_shell_quote(@TB_SIGNIN_OLD_LOG_PATH)];
        const int result = tb_signin_run_as_admin(command, error, error_size);
        [NSFileManager.defaultManager removeItemAtPath:temp error:nil];
        if (result == 0) fprintf(stderr, "[signin] installed %s\n", TB_SIGNIN_LAUNCH_AGENT_PATH);
        return result;
    }
}

/* The command line of the sign-in screen instance, as an anchored regular
 * expression for pkill: the executable the installed LaunchAgent names (this
 * Receiver's own if the plist can't be read) with the argument --login-window.
 * Nothing else on the Mac matches it. */
static NSString *tb_signin_instance_pattern(void) {
    NSString *executable = nil;
    NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:@TB_SIGNIN_LAUNCH_AGENT_PATH];
    NSArray *arguments = plist[@"ProgramArguments"];
    if ([arguments isKindOfClass:NSArray.class] && arguments.count > 0 &&
        [arguments[0] isKindOfClass:NSString.class]) {
        executable = arguments[0];
    }
    if (executable.length == 0) executable = NSBundle.mainBundle.executablePath;
    const char *raw = executable.fileSystemRepresentation;
    char escaped[2 * PATH_MAX + 1];
    if (!raw || tb_signin_regex_escape(raw, escaped, sizeof(escaped)) != 0) return nil;
    /* Other arguments may stand before or after --login-window. */
    return [NSString stringWithFormat:@"^%s( .*)? --login-window( .*)?$", escaped];
}

int tb_signin_uninstall(char *error, size_t error_size) {
    @autoreleasepool {
        /* Stop a running sign-in screen instance (normally none while a user
         * is logged in), then remove the plist and the log. */
        NSString *pattern = tb_signin_instance_pattern();
        NSString *stop = pattern
            ? [NSString stringWithFormat:@"/usr/bin/pkill -f -- %@ ; ", tb_signin_shell_quote(pattern)]
            : @"";
        NSString *command = [NSString stringWithFormat:
            @"%@/bin/rm -f %@ ; status=$? ; /bin/rm -f %@ %@ ; "
             "/bin/rmdir %@ 2>/dev/null ; exit $status",
            stop,
            tb_signin_shell_quote(@TB_SIGNIN_LAUNCH_AGENT_PATH),
            tb_signin_shell_quote(@TB_SIGNIN_LOG_PATH),
            tb_signin_shell_quote(@TB_SIGNIN_OLD_LOG_PATH),
            tb_signin_shell_quote(@TB_SIGNIN_LOG_DIR)];
        const int result = tb_signin_run_as_admin(command, error, error_size);
        if (result == 0) fprintf(stderr, "[signin] uninstalled %s\n", TB_SIGNIN_LAUNCH_AGENT_PATH);
        return result;
    }
}
