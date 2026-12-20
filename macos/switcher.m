#import "app.h"
#import "picker.h"
#import "split-view.h"

#import <Carbon/Carbon.h>
#import <QuartzCore/QuartzCore.h>

#include <libproc.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>

#include "session.h"
#include "status.h"
#include "terminal.h"

/*
 * Window > Switch Terminal (Cmd+P): fuzzy switcher across all open
 * terminals (windows, tabs, splits, remote SSH sessions, and the Quake
 * terminal), showing live Program Status, host, folder, and foreground
 * program.
 *
 * When empty, terminals keep a stable structural order — OS windows in
 * creation order, tabs left-to-right, splits in visual order, with Quake
 * last — so Cmd+1..Cmd+9 and Cmd+0 stay predictable for muscle memory.
 * The current terminal stays in place and starts selected for immediate
 * orientation; Up/Down navigate relative to it with wrap-around.
 *
 * Visual structure is progressive: multi-split tabs get a subtle left
 * vertical rail, multiple OS windows (and Quake) are separated by a fine
 * horizontal hairline, and quiet scope icons indicate same-tab split
 * refocus vs. another OS window (helpful while filtering too).
 *
 * Typing matches across title, host, program (substring + fuzzy
 * subsequence), shortened folder and status message (substring), and
 * status keywords / "quake" (exact/prefix word match), selecting the top
 * match.
 */

#define WIDTH 520
#define MIN_WIDTH 340
#define ROW_HEIGHT 52
#define MAX_ROWS 10

typedef NS_ENUM(NSInteger, FootSwitcherScope) {
    FootSwitcherScopeCurrent = 0,
    FootSwitcherScopeSplit,   /* Another split in the current tab */
    FootSwitcherScopeTab,     /* Another tab in the current window */
    FootSwitcherScopeWindow,  /* Another OS window */
    FootSwitcherScopeQuake,   /* The Quake terminal */
};

typedef NS_ENUM(NSInteger, FootSwitcherIconKind) {
    FootSwitcherIconShell = 0,
    FootSwitcherIconClaude,
    FootSwitcherIconAntigravity,
    FootSwitcherIconGemini,
    FootSwitcherIconCodex,
    FootSwitcherIconAgent,
    FootSwitcherIconEditor,
    FootSwitcherIconGit,
    FootSwitcherIconDocker,
    FootSwitcherIconK8s,
    FootSwitcherIconMonitor,
    FootSwitcherIconBuild,
    FootSwitcherIconRemote,
    FootSwitcherIconCount,
};

/* Class name kept for smoke-driver.m / capture-driver.m */
@interface FootSwitcherPanel : FootPickerPanel
@end

@implementation FootSwitcherPanel
@end

@interface FootTerminalEntry : NSObject
@property (nonatomic) struct terminal *term;
@property (nonatomic) struct wl_window *win;
@property (nonatomic) uint64_t switcherId;

@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *subtitle;
@property (nonatomic, copy) NSString *shortCwd;
@property (nonatomic, copy) NSString *program;
@property (nonatomic, copy) NSString *host;
@property (nonatomic, copy) NSString *hostTitle;
@property (nonatomic, copy) NSString *hostBadge;

@property (nonatomic) enum status_state status;
@property (nonatomic) int progress;
@property (nonatomic, copy) NSString *statusText;
@property (nonatomic, copy) NSString *statusApp;
@property (nonatomic, copy) NSString *statusLabel;
@property (nonatomic, copy) NSArray<NSString *> *statusTokens;

@property (nonatomic) BOOL quake;
@property (nonatomic) BOOL current;
@property (nonatomic) uint64_t focusSerial;
@property (nonatomic) uint64_t windowOrder;
@property (nonatomic) uint64_t windowGroupTieId;
@property (nonatomic) NSUInteger tabIndex;
@property (nonatomic) NSUInteger paneIndex;
@property (nonatomic) NSUInteger windowGroupKey;
@property (nonatomic) NSUInteger tabKey;
@property (nonatomic) FootSwitcherScope scope;
@property (nonatomic) FootSwitcherIconKind iconKind;
@property (nonatomic) FootPickerSplitPos splitPos;
@property (nonatomic) NSInteger tableRow;
@property (nonatomic) NSUInteger entryIndex;
@property (nonatomic) int score;
@end

@implementation FootTerminalEntry
@end

static bool switcher_switching;
static uint64_t next_switcher_id;

uint64_t
switcher_next_id(void)
{
    return ++next_switcher_id;
}

static uint64_t
switcher_id_of(struct wl_window *win)
{
    if (win->switcher_id == 0)
        win->switcher_id = switcher_next_id();
    return win->switcher_id;
}

static NSUInteger
window_group_key_of(NSWindow *nswin)
{
    if (nswin == nil)
        return 0;
    NSWindowTabGroup *group = nswin.tabGroup;
    if (group != nil)
        return (NSUInteger)(__bridge void *)group;
    NSArray<NSWindow *> *tabs = nswin.tabbedWindows;
    if (tabs.count > 0)
        return (NSUInteger)(__bridge void *)tabs.firstObject;
    return (NSUInteger)(__bridge void *)nswin;
}

static NSString *
safe_string(const char *s)
{
    if (s == NULL || s[0] == '\0')
        return @"";
    NSString *str = [NSString stringWithUTF8String:s];
    return str != nil ? str : @"";
}

static NSString *
shorten_home(NSString *path)
{
    if (path.length == 0)
        return @"";
    static NSString *home;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *h = getenv("HOME");
        home = (h != NULL && h[0] == '/') ? [NSString stringWithUTF8String:h] : nil;
    });
    if (home.length > 1) {
        if ([path isEqualToString:home])
            return @"~";
        NSString *prefix = [home stringByAppendingString:@"/"];
        if ([path hasPrefix:prefix])
            return [@"~/" stringByAppendingString:[path substringFromIndex:prefix.length]];
    }
    return path;
}

static BOOL
is_command_token(NSString *cmd)
{
    if (cmd.length == 0)
        return NO;
    const unichar c0 = [cmd characterAtIndex:0];
    if (!((c0 >= 'A' && c0 <= 'Z') || (c0 >= 'a' && c0 <= 'z') || c0 == '_'))
        return NO;
    for (NSUInteger i = 1; i < cmd.length; i++) {
        const unichar c = [cmd characterAtIndex:i];
        const BOOL ok = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
                        (c >= '0' && c <= '9') || c == '.' || c == '_' ||
                        c == '+' || c == '-';
        if (!ok)
            return NO;
    }
    return YES;
}

static NSString *
normalize_path_token(NSString *tok)
{
    if (tok.length == 0)
        return @"";
    const NSRange colon = [tok rangeOfString:@":"];
    if (colon.location != NSNotFound && colon.location > 0 && colon.location + 1 < tok.length) {
        NSString *after = [tok substringFromIndex:colon.location + 1];
        if ([after hasPrefix:@"~/"] || [after hasPrefix:@"/"])
            tok = after;
    }
    while (tok.length > 1 && [tok hasSuffix:@"/"])
        tok = [tok substringToIndex:tok.length - 1];
    return tok;
}

static NSString *
matched_path_token(NSString *tok, NSString *short_cwd, BOOL *exact_out)
{
    if (exact_out != NULL)
        *exact_out = NO;
    if (tok.length == 0 || short_cwd.length == 0)
        return nil;

    NSString *norm = normalize_path_token(tok);
    NSString *norm_cwd = normalize_path_token(short_cwd);
    if (norm.length == 0 || norm_cwd.length == 0)
        return nil;

    if ([norm isEqualToString:norm_cwd]) {
        if (exact_out != NULL)
            *exact_out = YES;
        return norm;
    }

    NSArray<NSString *> *tc = [norm componentsSeparatedByString:@"/"];
    NSArray<NSString *> *cc = [norm_cwd componentsSeparatedByString:@"/"];
    if (tc.count < 2 || tc.count != cc.count)
        return nil;
    if (![tc.lastObject isEqualToString:cc.lastObject])
        return nil;

    for (NSUInteger i = 0; i < tc.count - 1; i++) {
        if (tc[i].length == 0 && cc[i].length == 0)
            continue;
        if (tc[i].length == 0 || tc[i].length > cc[i].length || ![cc[i] hasPrefix:tc[i]])
            return nil;
    }
    return norm;
}

static NSString *
matched_cwd_token_in_title(NSString *title, NSString *short_cwd, BOOL *exact_out)
{
    if (exact_out != NULL)
        *exact_out = NO;
    if (title.length == 0 || short_cwd.length == 0)
        return nil;

    NSArray<NSString *> *tokens =
        [title componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    for (NSString *tok in tokens) {
        if (tok.length == 0)
            continue;
        BOOL exact = NO;
        NSString *matched = matched_path_token(tok, short_cwd, &exact);
        if (matched != nil) {
            if (exact_out != NULL)
                *exact_out = exact;
            return matched;
        }
    }
    return nil;
}

static BOOL
title_has_word(NSString *title, NSString *word)
{
    if (title.length == 0 || word.length == 0)
        return NO;
    NSArray<NSString *> *tokens =
        [title componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    for (NSString *tok in tokens) {
        if ([tok caseInsensitiveCompare:word] == NSOrderedSame)
            return YES;
    }
    return NO;
}

static NSString *
basename_token(const char *path)
{
    if (path == NULL || path[0] == '\0')
        return @"";
    const char *slash = strrchr(path, '/');
    const char *base = slash != NULL ? slash + 1 : path;
    while (*base == '-')
        base++;
    return safe_string(base);
}

static BOOL
is_known_shell(NSString *tok)
{
    static NSSet<NSString *> *shells;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        shells = [NSSet setWithArray:@[
            @"fish", @"zsh", @"bash", @"sh", @"dash", @"ash", @"ksh",
            @"tcsh", @"csh", @"nu", @"nushell", @"pwsh", @"elvish", @"xonsh",
        ]];
    });
    return [shells containsObject:tok];
}

static BOOL
is_wrapper_runtime(NSString *tok)
{
    if (tok.length == 0)
        return NO;
    /* Version-named executables (e.g. ~/.local/share/claude/versions/2.1.x) */
    const unichar c0 = [tok characterAtIndex:0];
    if (c0 >= '0' && c0 <= '9')
        return YES;
    if ([tok hasPrefix:@"python"])
        return YES;

    static NSSet<NSString *> *wrappers;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        wrappers = [NSSet setWithArray:@[
            @"node", @"nodejs", @"bun", @"deno", @"ruby", @"perl",
            @"env", @"npx", @"pnpx", @"uv", @"uvx", @"npm", @"pnpm", @"yarn",
        ]];
    });
    return [wrappers containsObject:tok];
}

static BOOL
match_tool_icon(NSString *raw, FootSwitcherIconKind *out_kind, NSString **out_clean_name)
{
    if (raw.length == 0)
        return NO;

    NSString *tok = [raw.lowercaseString
        stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"-:"]];
    if (tok.length == 0)
        return NO;

    static NSDictionary<NSString *, NSNumber *> *table;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        table = @{
            /* AI coding agents */
            @"claude":       @(FootSwitcherIconClaude),
            @"claude-code":  @(FootSwitcherIconClaude),
            @"agy":          @(FootSwitcherIconAntigravity),
            @"antigravity":  @(FootSwitcherIconAntigravity),
            @"gemini":       @(FootSwitcherIconGemini),
            @"gemini-cli":   @(FootSwitcherIconGemini),
            @"codex":        @(FootSwitcherIconCodex),
            @"openai":       @(FootSwitcherIconCodex),
            @"opencode":     @(FootSwitcherIconAgent),
            @"aider":        @(FootSwitcherIconAgent),
            @"amp":          @(FootSwitcherIconAgent),
            @"goose":        @(FootSwitcherIconAgent),
            @"pi":           @(FootSwitcherIconAgent),
            @"cline":        @(FootSwitcherIconAgent),
            @"roo":          @(FootSwitcherIconAgent),
            @"kilo":         @(FootSwitcherIconAgent),
            @"copilot":      @(FootSwitcherIconAgent),
            @"droid":        @(FootSwitcherIconAgent),
            @"kiro":         @(FootSwitcherIconAgent),
            @"crush":        @(FootSwitcherIconAgent),
            @"cursor-agent": @(FootSwitcherIconAgent),
            @"qwen":         @(FootSwitcherIconAgent),
            @"mistral-vibe": @(FootSwitcherIconAgent),

            /* Editors */
            @"hx":           @(FootSwitcherIconEditor),
            @"helix":        @(FootSwitcherIconEditor),
            @"nvim":         @(FootSwitcherIconEditor),
            @"vim":          @(FootSwitcherIconEditor),
            @"vi":           @(FootSwitcherIconEditor),
            @"vimdiff":      @(FootSwitcherIconEditor),
            @"nano":         @(FootSwitcherIconEditor),
            @"emacs":        @(FootSwitcherIconEditor),
            @"micro":        @(FootSwitcherIconEditor),
            @"kak":          @(FootSwitcherIconEditor),
            @"kakoune":      @(FootSwitcherIconEditor),
            @"fresh":        @(FootSwitcherIconEditor),

            /* Git */
            @"gitui":        @(FootSwitcherIconGit),
            @"lazygit":      @(FootSwitcherIconGit),
            @"tig":          @(FootSwitcherIconGit),
            @"git":          @(FootSwitcherIconGit),
            @"gh":           @(FootSwitcherIconGit),
            @"jj":           @(FootSwitcherIconGit),
            @"jujutsu":      @(FootSwitcherIconGit),
            @"gitk":         @(FootSwitcherIconGit),

            /* Containers */
            @"docker":       @(FootSwitcherIconDocker),
            @"podman":       @(FootSwitcherIconDocker),
            @"lazydocker":   @(FootSwitcherIconDocker),
            @"colima":       @(FootSwitcherIconDocker),
            @"orb":          @(FootSwitcherIconDocker),
            @"orbctl":       @(FootSwitcherIconDocker),
            @"nerdctl":      @(FootSwitcherIconDocker),
            @"lima":         @(FootSwitcherIconDocker),
            @"limactl":      @(FootSwitcherIconDocker),

            /* Kubernetes */
            @"k9s":          @(FootSwitcherIconK8s),
            @"kubectl":      @(FootSwitcherIconK8s),
            @"helm":         @(FootSwitcherIconK8s),
            @"kubectx":      @(FootSwitcherIconK8s),
            @"kubens":       @(FootSwitcherIconK8s),
            @"minikube":     @(FootSwitcherIconK8s),
            @"kind":         @(FootSwitcherIconK8s),
            @"k3d":          @(FootSwitcherIconK8s),
            @"stern":        @(FootSwitcherIconK8s),
            @"tilt":         @(FootSwitcherIconK8s),

            /* System monitors */
            @"btop":         @(FootSwitcherIconMonitor),
            @"htop":         @(FootSwitcherIconMonitor),
            @"top":          @(FootSwitcherIconMonitor),
            @"btm":          @(FootSwitcherIconMonitor),
            @"bottom":       @(FootSwitcherIconMonitor),
            @"glances":      @(FootSwitcherIconMonitor),
            @"nvtop":        @(FootSwitcherIconMonitor),
            @"mactop":       @(FootSwitcherIconMonitor),
            @"asitop":       @(FootSwitcherIconMonitor),
            @"ctop":         @(FootSwitcherIconMonitor),
            @"bandwhich":    @(FootSwitcherIconMonitor),

            /* Build & test runners */
            @"make":         @(FootSwitcherIconBuild),
            @"gmake":        @(FootSwitcherIconBuild),
            @"ninja":        @(FootSwitcherIconBuild),
            @"meson":        @(FootSwitcherIconBuild),
            @"cmake":        @(FootSwitcherIconBuild),
            @"cargo":        @(FootSwitcherIconBuild),
            @"turbo":        @(FootSwitcherIconBuild),
            @"turborepo":    @(FootSwitcherIconBuild),
            @"vite":         @(FootSwitcherIconBuild),
            @"webpack":      @(FootSwitcherIconBuild),
            @"esbuild":      @(FootSwitcherIconBuild),
            @"tsc":          @(FootSwitcherIconBuild),
            @"pytest":       @(FootSwitcherIconBuild),
            @"jest":         @(FootSwitcherIconBuild),
            @"vitest":       @(FootSwitcherIconBuild),
            @"go":           @(FootSwitcherIconBuild),
            @"gradle":       @(FootSwitcherIconBuild),
            @"mvn":          @(FootSwitcherIconBuild),
            @"bazel":        @(FootSwitcherIconBuild),
            @"just":         @(FootSwitcherIconBuild),

            /* Local SSH / remote sessions */
            @"ssh":          @(FootSwitcherIconRemote),
            @"mosh":         @(FootSwitcherIconRemote),
            @"mosh-client":  @(FootSwitcherIconRemote),
            @"sftp":         @(FootSwitcherIconRemote),
            @"scp":          @(FootSwitcherIconRemote),
        };
    });

    NSNumber *n = table[tok];
    if (n == nil)
        return NO;

    if (out_kind != NULL)
        *out_kind = (FootSwitcherIconKind)n.integerValue;
    if (out_clean_name != NULL)
        *out_clean_name = tok;
    return YES;
}

/* Short/common words that are fine for exact process names, but too noisy in titles or parent dirs */
static BOOL
is_ambiguous_tool_word(NSString *raw)
{
    if (raw.length == 0)
        return YES;
    NSString *tok = [raw.lowercaseString
        stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"-:"]];

    static NSSet<NSString *> *ambiguous;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        ambiguous = [NSSet setWithArray:@[
            @"go", @"top", @"kind", @"just", @"fresh", @"crush", @"amp",
            @"pi", @"roo", @"orb", @"lima", @"tilt", @"stern", @"turbo",
            @"micro", @"bottom", @"goose", @"kilo", @"vi", @"gh", @"jj",
        ]];
    });
    return [ambiguous containsObject:tok];
}

static BOOL
is_generic_entrypoint(NSString *name)
{
    if (name.length == 0)
        return NO;
    const unichar c0 = [name characterAtIndex:0];
    if (c0 >= '0' && c0 <= '9')
        return YES;

    static NSSet<NSString *> *entries;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        entries = [NSSet setWithArray:@[
            @"cli.js", @"index.js", @"main.js",
            @"cli.mjs", @"index.mjs", @"main.mjs",
            @"cli.cjs", @"index.cjs", @"main.cjs",
            @"cli.py", @"main.py", @"__main__.py",
            @"bin",
        ]];
    });
    return [entries containsObject:name.lowercaseString];
}

static BOOL
is_packaging_subdir(NSString *dir)
{
    static NSSet<NSString *> *dirs;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dirs = [NSSet setWithArray:@[
            @"versions", @"dist", @"lib", @"build", @"out", @"src", @"bin", @"libexec",
        ]];
    });
    return [dirs containsObject:dir.lowercaseString];
}

static BOOL
match_path_components(const char *path, FootSwitcherIconKind *out_kind, NSString **out_clean_name)
{
    if (path == NULL || path[0] == '\0')
        return NO;
    NSString *s = safe_string(path);
    if (s.length == 0)
        return NO;

    NSArray<NSString *> *parts = [s componentsSeparatedByString:@"/"];
    if (parts.count == 0)
        return NO;

    /* 1. Exact basename (e.g. /opt/homebrew/bin/aider, node_modules/.bin/vite) */
    NSString *base = parts.lastObject;
    if (match_tool_icon(base, out_kind, out_clean_name))
        return YES;

    /* 2. Package directory immediately after the last node_modules/ (skipping @scope) */
    for (NSInteger i = (NSInteger)parts.count - 2; i >= 0; i--) {
        if ([parts[(NSUInteger)i] isEqualToString:@"node_modules"]) {
            NSUInteger pkg_idx = (NSUInteger)i + 1;
            if (pkg_idx < parts.count && [parts[pkg_idx] hasPrefix:@"@"])
                pkg_idx++;
            if (pkg_idx < parts.count &&
                match_tool_icon(parts[pkg_idx], out_kind, out_clean_name))
            {
                return YES;
            }
            break;
        }
    }

    /*
     * 3. For version-named binaries (~/.local/share/claude/versions/2.1.x) or
     * generic entrypoints (cli.js, index.js, main.py), walk up past packaging
     * subdirectories to the owning tool directory (ignoring ambiguous words
     * such as ~/go/bin/index.js or ~/src/kind/index.js).
     */
    if (is_generic_entrypoint(base) && parts.count >= 2) {
        NSInteger idx = (NSInteger)parts.count - 2;
        int skipped = 0;
        while (idx >= 0 && skipped < 2 && is_packaging_subdir(parts[(NSUInteger)idx])) {
            idx--;
            skipped++;
        }
        if (idx >= 0 && !is_ambiguous_tool_word(parts[(NSUInteger)idx]) &&
            match_tool_icon(parts[(NSUInteger)idx], out_kind, out_clean_name))
        {
            return YES;
        }
    }

    return NO;
}

static size_t
procargs_max_size(void)
{
    static size_t limit = 262144;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        int argmax = 0;
        size_t len = sizeof(argmax);
        if (sysctlbyname("kern.argmax", &argmax, &len, NULL, 0) == 0 && argmax > 0)
            limit = MIN(MAX((size_t)argmax, (size_t)262144), (size_t)1048576);
    });
    return limit;
}

static void
inspect_pid_procargs(pid_t pid, NSString **out_program, FootSwitcherIconKind *out_icon,
                     BOOL *out_matched)
{
    int mib[3] = {CTL_KERN, KERN_PROCARGS2, pid};
    size_t size = 0;
    if (sysctl(mib, 3, NULL, &size, NULL, 0) != 0 ||
        size <= sizeof(int) || size > procargs_max_size())
    {
        return;
    }

    char *buf = malloc(size);
    if (buf == NULL)
        return;
    if (sysctl(mib, 3, buf, &size, NULL, 0) != 0 || size <= sizeof(int)) {
        free(buf);
        return;
    }

    int argc = 0;
    memcpy(&argc, buf, sizeof(argc));
    if (argc < 1) {
        free(buf);
        return;
    }
    if (argc > 4)
        argc = 4;

    size_t pos = sizeof(int);
    const char *exec_path = NULL;
    char *nul = memchr(buf + pos, '\0', size - pos);
    if (nul != NULL) {
        exec_path = buf + pos;
        pos = (size_t)(nul - buf) + 1;
        while (pos < size && buf[pos] == '\0')
            pos++;
    } else {
        free(buf);
        return;
    }

    const char *argv[4] = {NULL, NULL, NULL, NULL};
    int got = 0;
    for (int i = 0; i < argc && pos < size; i++) {
        nul = memchr(buf + pos, '\0', size - pos);
        if (nul == NULL)
            break;
        argv[got++] = buf + pos;
        pos = (size_t)(nul - buf) + 1;
    }

    /* Check argv[0] first, then script args / exec_path for wrapped or versioned binaries */
    NSString *arg0 = got > 0 ? basename_token(argv[0]) : @"";
    NSString *clean = nil;
    if (match_tool_icon(arg0, out_icon, &clean)) {
        *out_matched = YES;
        if (clean.length > 0)
            *out_program = clean;
        free(buf);
        return;
    }

    NSString *arg0_lower = arg0.lowercaseString;
    NSString *prog_lower = (*out_program).lowercaseString;
    if (is_wrapper_runtime(arg0_lower) ||
        (![arg0_lower isEqualToString:prog_lower] && is_wrapper_runtime(prog_lower)))
    {
        for (int i = 1; i < got; i++) {
            if (argv[i][0] == '\0' || argv[i][0] == '-')
                continue;
            if (match_path_components(argv[i], out_icon, &clean)) {
                *out_matched = YES;
                if (clean.length > 0)
                    *out_program = clean;
                free(buf);
                return;
            }
        }
        if (match_path_components(exec_path, out_icon, &clean)) {
            *out_matched = YES;
            if (clean.length > 0)
                *out_program = clean;
            free(buf);
            return;
        }
    }

    free(buf);
}

@interface FootProcInfo : NSObject
@property (nonatomic, copy) NSString *procName;
@property (nonatomic, copy) NSString *program;
@property (nonatomic) FootSwitcherIconKind icon;
@property (nonatomic) BOOL matched;
@end

@implementation FootProcInfo
@end

static NSString *
program_and_icon_of(const struct terminal *term, bool is_remote,
                    NSMutableDictionary<NSNumber *, FootProcInfo *> *proc_cache,
                    FootSwitcherIconKind *out_icon, BOOL *out_icon_matched)
{
    *out_icon = FootSwitcherIconShell;
    *out_icon_matched = NO;

    /* On remote machines, PIDs belong to the remote host, not this Mac */
    if (is_remote)
        return @"";

    const pid_t pids[] = {terminal_foreground_pgrp(term), terminal_pid(term)};
    for (size_t i = 0; i < sizeof(pids) / sizeof(pids[0]); i++) {
        char name[2 * MAXCOMLEN + 1];
        if (pids[i] > 0 && proc_name(pids[i], name, sizeof(name)) > 0) {
            NSString *raw_proc = safe_string(name);
            NSNumber *key = @(pids[i]);
            FootProcInfo *cached = proc_cache != nil ? proc_cache[key] : nil;
            if (cached != nil && [cached.procName isEqualToString:raw_proc]) {
                *out_icon = cached.icon;
                *out_icon_matched = cached.matched;
                return cached.program;
            }

            NSString *prog = raw_proc;
            NSString *clean = nil;
            if (match_tool_icon(prog, out_icon, &clean)) {
                *out_icon_matched = YES;
                if (clean.length > 0)
                    prog = clean;
            } else if (!is_known_shell(prog.lowercaseString)) {
                inspect_pid_procargs(pids[i], &prog, out_icon, out_icon_matched);
            }

            if (proc_cache != nil) {
                FootProcInfo *info = [[FootProcInfo alloc] init];
                info.procName = raw_proc;
                info.program = prog;
                info.icon = *out_icon;
                info.matched = *out_icon_matched;
                proc_cache[key] = info;
            }
            return prog;
        }
    }
    return @"";
}

static BOOL
match_title_icon(NSString *title, FootSwitcherIconKind *out_kind)
{
    if (title.length == 0)
        return NO;

    NSCharacterSet *ws = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    NSString *trimmed = [title stringByTrimmingCharactersInSet:ws];
    if (trimmed.length == 0)
        return NO;

    /* Skip path titles (~/Work/claude-app, /usr/local/...) to avoid false positives */
    const unichar c0 = [trimmed characterAtIndex:0];
    if (c0 == '/' || c0 == '~' || c0 == '.')
        return NO;

    NSCharacterSet *sep = [NSCharacterSet characterSetWithCharactersInString:@" \t·—|()[]"];
    NSArray<NSString *> *parts = [trimmed componentsSeparatedByCharactersInSet:sep];
    for (NSString *part in parts) {
        if (part.length == 0)
            continue;
        /* Only check the leading non-empty word token, excluding ambiguous English words */
        if (is_ambiguous_tool_word(part))
            return NO;
        return match_tool_icon(part, out_kind, NULL);
    }
    return NO;
}

static int
status_urgency(enum status_state state)
{
    switch (state) {
    case STATUS_BLOCKED: return 4;
    case STATUS_ERROR:   return 3;
    case STATUS_DONE:    return 2;
    case STATUS_WORKING: return 1;
    case STATUS_IDLE:
    case STATUS_NONE:
    default:
        return 0;
    }
}

static BOOL
is_boundary_cp(uint32_t cp)
{
    return cp == ' ' || cp == '/' || cp == '-' || cp == '_' || cp == ':' || cp == '.' || cp == '~';
}

/* Convert an NSString into an array of UTF-32 code points (surrogate-safe) */
static size_t
to_utf32(NSString *s, uint32_t **out)
{
    *out = NULL;
    if (s.length == 0)
        return 0;
    NSData *data = [s dataUsingEncoding:NSUTF32LittleEndianStringEncoding];
    if (data == nil || data.length == 0)
        return 0;
    const size_t n = data.length / sizeof(uint32_t);
    uint32_t *buf = malloc(n * sizeof(uint32_t));
    if (buf == NULL)
        return 0;
    memcpy(buf, data.bytes, n * sizeof(uint32_t));
    *out = buf;
    return n;
}

static int
substring_word_score(NSString *word, NSString *field)
{
    if (word.length == 0 || field.length == 0)
        return 0;

    const NSStringCompareOptions opts = NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch;
    const NSRange sub = [field rangeOfString:word options:opts];
    if (sub.location == NSNotFound)
        return 0;

    /* Substring matches always score >= 70 (higher than any subsequence fuzzy match) */
    int score = 100;
    if (sub.location == 0)
        score += 45;
    else if (is_boundary_cp([field characterAtIndex:sub.location - 1]))
        score += 30;
    if (sub.length == field.length)
        score += 20;
    score -= (int)MIN(sub.location, (NSUInteger)30);
    return MAX(score, 70);
}

/*
 * Score a single query word against a high-signal field (title, host, program).
 * Prefers exact prefix / word-boundary substring matches, then UTF-32
 * subsequence fuzzy matches with consecutive-character and boundary bonuses.
 */
static int
fuzzy_word_score(NSString *word, NSString *field)
{
    const int sub = substring_word_score(word, field);
    if (sub > 0)
        return sub;

    if (word.length == 0 || field.length == 0)
        return 0;

    const NSStringCompareOptions opts = NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch;
    NSString *w_fold = [word stringByFoldingWithOptions:opts locale:nil];
    NSString *f_fold = [field stringByFoldingWithOptions:opts locale:nil];

    uint32_t *wcp = NULL, *fcp = NULL;
    const size_t wlen = to_utf32(w_fold, &wcp);
    const size_t flen = to_utf32(f_fold, &fcp);
    if (wlen == 0 || wlen > flen) {
        free(wcp);
        free(fcp);
        return 0;
    }

    /* Original code points for CamelCase detection only when lengths align */
    uint32_t *orig = NULL;
    const size_t olen = to_utf32(field, &orig);
    NSCharacterSet *upper = NSCharacterSet.uppercaseLetterCharacterSet;

    int score = 20;
    size_t wi = 0;
    size_t prev = SIZE_MAX;

    for (size_t fi = 0; fi < flen && wi < wlen; fi++) {
        if (fcp[fi] != wcp[wi])
            continue;

        score += 10;
        if (fi == 0)
            score += 18;
        else if (prev != SIZE_MAX && fi == prev + 1)
            score += 15;
        else if (is_boundary_cp(fcp[fi - 1]))
            score += 12;
        else if (olen == flen &&
                 [upper longCharacterIsMember:orig[fi]] &&
                 ![upper longCharacterIsMember:orig[fi - 1]])
        {
            score += 10;
        }

        prev = fi;
        wi++;
    }

    free(wcp);
    free(fcp);
    free(orig);

    if (wi < wlen)
        return 0;

    /* Scale subsequence score into 1..69 so true substring matches (>= 70) always win */
    score -= (int)MIN(flen - wlen, (size_t)25);
    if (score < 1)
        return 1;
    const int capped = 1 + ((score * 68) / (int)(wlen * 28 + 20));
    return MIN(MAX(capped, 1), 69);
}

/* Exact or prefix match for status keywords (so "error" never fuzzy-matches unrelated paths) */
static int
token_prefix_score(NSString *word, NSArray<NSString *> *tokens)
{
    if (word.length == 0 || tokens.count == 0)
        return 0;

    const NSStringCompareOptions opts =
        NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch | NSAnchoredSearch;
    int best = 0;
    for (NSString *tok in tokens) {
        if (tok.length < word.length)
            continue;
        if ([tok rangeOfString:word options:opts].location == 0) {
            const int s = (tok.length == word.length) ? 160 : 130;
            if (s > best)
                best = s;
        }
    }
    return best;
}

static int
entry_match_score(FootTerminalEntry *e, NSArray<NSString *> *words)
{
    int total = 0;
    for (NSString *word in words) {
        if (word.length == 0)
            continue;

        int best = 0;
        int s;

        /* High-signal fields: substring + fuzzy subsequence */
        s = (fuzzy_word_score(word, e.title) * 135) / 100;
        if (s > best) best = s;

        s = (fuzzy_word_score(word, e.hostTitle) * 120) / 100;
        if (s > best) best = s;

        s = (fuzzy_word_score(word, e.host) * 115) / 100;
        if (s > best) best = s;

        s = (fuzzy_word_score(word, e.program) * 115) / 100;
        if (s > best) best = s;

        /* Status keywords & "quake": exact or prefix word match only */
        s = (token_prefix_score(word, e.statusTokens) * 115) / 100;
        if (s > best) best = s;

        if (e.quake) {
            s = (token_prefix_score(word, @[@"quake"]) * 115) / 100;
            if (s > best) best = s;
        }

        /* Shortened cwd and status message: substring only (no noisy subsequence hits) */
        s = substring_word_score(word, e.statusText);
        if (s > best) best = s;

        s = substring_word_score(word, e.shortCwd);
        if (s > best) best = s;

        if (best == 0)
            return 0;
        total += best;
    }
    return total;
}

static struct terminal *
focused_in_window(struct wayland *wayl, NSWindow *window)
{
    if (window == nil)
        return NULL;

    tll_foreach(wayl->terms, it) {
        struct wl_window *win = it->item->window;
        if (win == NULL || win->nswindow != (__bridge void *)window ||
            it->item->shutdown.in_progress)
        {
            continue;
        }
        if (((__bridge FootSplitView *)win->splits).focused == win)
            return it->item;
    }
    return NULL;
}

static struct terminal *
active_terminal(void)
{
    const struct seat *seat = app_seat();
    if (seat != NULL && seat->kbd_focus != NULL &&
        seat->kbd_focus->window != NULL && !seat->kbd_focus->shutdown.in_progress)
    {
        return seat->kbd_focus;
    }

    struct wayland *wayl = app_wayland();
    if (wayl == NULL)
        return NULL;

    struct terminal *term = focused_in_window(wayl, NSApp.keyWindow);
    if (term == NULL)
        term = focused_in_window(wayl, NSApp.mainWindow);

    /* Shoe isn't in front: use its frontmost terminal window (as control.m) */
    for (NSWindow *window in NSApp.orderedWindows) {
        if (term != NULL)
            break;
        term = focused_in_window(wayl, window);
    }
    return term;
}

static NSArray<FootTerminalEntry *> *
collect_entries(NSMutableDictionary<NSNumber *, FootProcInfo *> *proc_cache)
{
    struct wayland *wayl = app_wayland();
    if (wayl == NULL)
        return @[];

    const struct terminal *current = active_terminal();
    NSWindow *current_nswin = (current != NULL && current->window != NULL &&
                               current->window->nswindow != NULL)
        ? (__bridge NSWindow *)current->window->nswindow : nil;
    const NSUInteger current_group_key = window_group_key_of(current_nswin);
    const NSUInteger current_tab_key = (NSUInteger)(__bridge void *)current_nswin;

    NSMutableArray<FootTerminalEntry *> *entries = [NSMutableArray array];
    NSMutableDictionary<NSNumber *, NSNumber *> *group_order = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSNumber *, NSNumber *> *group_tie = [NSMutableDictionary dictionary];

    tll_foreach(wayl->terms, it) {
        struct terminal *term = it->item;
        struct wl_window *win = term->window;
        if (win == NULL || win->nswindow == NULL || term->shutdown.in_progress)
            continue;

        NSWindow *nswin = (__bridge NSWindow *)win->nswindow;
        const char *host = term->session != NULL ? session_link_host(term->session) : NULL;
        const bool is_remote = host != NULL && host[0] != '\0';

        FootTerminalEntry *e = [[FootTerminalEntry alloc] init];
        e.term = term;
        e.win = win;
        e.switcherId = switcher_id_of(win);
        e.quake = win->quake;
        e.current = (term == current);
        e.focusSerial = win->focus_serial;

        e.windowGroupKey = window_group_key_of(nswin);
        e.tabKey = (NSUInteger)(__bridge void *)nswin;
        if (e.quake) {
            e.windowOrder = UINT64_MAX;
            e.windowGroupTieId = UINT64_MAX;
        } else {
            const uint64_t ord = win->window_order != 0 ? win->window_order : e.switcherId;
            NSNumber *gkey = @(e.windowGroupKey);
            NSNumber *cur_ord = group_order[gkey];
            if (cur_ord == nil || ord < cur_ord.unsignedLongLongValue)
                group_order[gkey] = @(ord);
            NSNumber *cur_tie = group_tie[gkey];
            if (cur_tie == nil || e.switcherId < cur_tie.unsignedLongLongValue)
                group_tie[gkey] = @(e.switcherId);
        }

        NSArray<NSWindow *> *tabs = nswin.tabbedWindows;
        const NSUInteger tab_idx = tabs != nil ? [tabs indexOfObjectIdenticalTo:nswin] : NSNotFound;
        e.tabIndex = (tab_idx != NSNotFound) ? tab_idx : 0;

        FootSplitView *splits = (__bridge FootSplitView *)win->splits;
        NSUInteger pane_idx = NSNotFound;
        if (splits != nil && win->view != NULL)
            pane_idx = [splits.panes indexOfObjectIdenticalTo:(__bridge id)win->view];
        e.paneIndex = (pane_idx != NSNotFound) ? pane_idx : 0;

        if (e.current) {
            e.scope = FootSwitcherScopeCurrent;
        } else if (current_nswin != nil && e.tabKey == current_tab_key) {
            e.scope = FootSwitcherScopeSplit;
        } else if (e.quake) {
            e.scope = FootSwitcherScopeQuake;
        } else if (current_nswin != nil && e.windowGroupKey == current_group_key) {
            e.scope = FootSwitcherScopeTab;
        } else if (current_nswin != nil) {
            e.scope = FootSwitcherScopeWindow;
        } else {
            e.scope = FootSwitcherScopeTab;
        }

        NSString *cwd = safe_string(term->cwd);
        NSString *short_cwd = shorten_home(cwd);
        FootSwitcherIconKind proc_icon = FootSwitcherIconShell;
        BOOL proc_icon_matched = NO;
        NSString *program = program_and_icon_of(term, is_remote, proc_cache,
                                                &proc_icon, &proc_icon_matched);
        NSString *raw_title = safe_string(win->fixed_title != NULL
                                          ? win->fixed_title : term->window_title);

        if (raw_title.length > 0)
            e.title = raw_title;
        else if (program.length > 0)
            e.title = program;
        else if (short_cwd.length > 0)
            e.title = short_cwd;
        else
            e.title = @"Shoe";

        e.shortCwd = short_cwd;
        e.program = program;

        if (is_remote) {
            e.host = safe_string(host);
            e.hostTitle = connections_title(e.host);
            e.hostBadge = connections_badge(e.host);
        } else {
            e.host = @"";
            e.hostTitle = @"";
            e.hostBadge = @"";
        }

        struct status_record status;
        if (status_get(term, &status)) {
            e.status = status.state;
            e.progress = status.progress;
            e.statusText = safe_string(status.msg != NULL ? status.msg : status.title);
            e.statusApp = safe_string(status.app);

            switch (status.state) {
            case STATUS_BLOCKED:
                e.statusLabel = status.kind == STATUS_KIND_PERMISSION ? @"Permission"
                    : status.kind == STATUS_KIND_AUTH ? @"Auth"
                    : status.kind == STATUS_KIND_QUESTION ? @"Question" : @"Waiting";
                break;
            case STATUS_ERROR:
                e.statusLabel = @"Error";
                break;
            case STATUS_DONE:
                e.statusLabel = @"Done";
                break;
            case STATUS_WORKING:
                e.statusLabel = status.progress >= 0
                    ? [NSString stringWithFormat:@"%d%%", status.progress] : @"Working";
                break;
            case STATUS_IDLE:
            case STATUS_NONE:
            default:
                e.statusLabel = @"";
                break;
            }

            NSMutableArray<NSString *> *tokens = [NSMutableArray array];
            const char *sname = status_state_name(status.state);
            if (sname != NULL)
                [tokens addObject:@(sname)];
            if (status.state == STATUS_BLOCKED)
                [tokens addObject:@"waiting"];
            if (e.statusLabel.length > 0)
                [tokens addObject:e.statusLabel.lowercaseString];
            if (e.statusApp.length > 0)
                [tokens addObject:e.statusApp];
            e.statusTokens = tokens;
        } else {
            e.status = STATUS_NONE;
            e.progress = -1;
            e.statusText = @"";
            e.statusApp = @"";
            e.statusLabel = @"";
            e.statusTokens = @[];
        }

        /* Resolve program/agent icon: OSC 7501 app -> local foreground process -> title -> remote/shell */
        FootSwitcherIconKind icon = is_remote ? FootSwitcherIconRemote : FootSwitcherIconShell;
        FootSwitcherIconKind matched_icon = FootSwitcherIconShell;
        if (e.statusApp.length > 0 && match_tool_icon(e.statusApp, &matched_icon, NULL))
            icon = matched_icon;
        else if (proc_icon_matched)
            icon = proc_icon;
        else if (match_title_icon(e.title, &matched_icon))
            icon = matched_icon;
        e.iconKind = icon;

        /* Split shell auto-titles like fish's "agy ~/W/s/shoe" into title + program for a clean 2-line rhythm */
        if (win->fixed_title == NULL && e.title.length > 0 && short_cwd.length > 0) {
            const NSRange sp = [e.title rangeOfString:@" "];
            if (sp.location != NSNotFound && sp.location > 0 && sp.location + 1 < e.title.length) {
                NSString *cmd = [e.title substringToIndex:sp.location];
                NSString *rest = [[e.title substringFromIndex:sp.location + 1]
                    stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                if (is_command_token(cmd) &&
                    matched_path_token(rest, short_cwd, NULL) != nil &&
                    (e.program.length == 0 || [cmd caseInsensitiveCompare:e.program] == NSOrderedSame))
                {
                    e.title = rest;
                    if (e.program.length == 0)
                        e.program = cmd;
                }
            }
        }

        [entries addObject:e];
    }

    /* Detect abbreviated-path collisions across open terminals with different folders */
    NSMutableDictionary<NSString *, NSString *> *token_to_cwd = [NSMutableDictionary dictionary];
    NSMutableSet<NSString *> *ambiguous_tokens = [NSMutableSet set];
    for (FootTerminalEntry *e in entries) {
        if (e.title.length == 0 || e.shortCwd.length == 0)
            continue;
        BOOL exact = NO;
        NSString *tok = matched_cwd_token_in_title(e.title, e.shortCwd, &exact);
        if (tok == nil || exact)
            continue;
        NSString *prev = token_to_cwd[tok];
        if (prev == nil)
            token_to_cwd[tok] = e.shortCwd;
        else if (![prev isEqualToString:e.shortCwd])
            [ambiguous_tokens addObject:tok];
    }

    for (FootTerminalEntry *e in entries) {
        if (!e.quake) {
            NSNumber *gkey = @(e.windowGroupKey);
            NSNumber *ord = group_order[gkey];
            NSNumber *tie = group_tie[gkey];
            e.windowOrder = ord != nil ? ord.unsignedLongLongValue : e.switcherId;
            e.windowGroupTieId = tie != nil ? tie.unsignedLongLongValue : e.switcherId;
        }

        /* Subtitle: status text (if any), folder (unless unambiguously in title), and foreground program */
        NSMutableArray<NSString *> *sub = [NSMutableArray array];
        if (e.statusText.length > 0)
            [sub addObject:e.statusText];

        BOOL exact_cwd = NO;
        NSString *cwd_tok = matched_cwd_token_in_title(e.title, e.shortCwd, &exact_cwd);
        const BOOL ambiguous = cwd_tok != nil && !exact_cwd && [ambiguous_tokens containsObject:cwd_tok];
        const BOOL show_cwd = e.shortCwd.length > 0 && (cwd_tok == nil || ambiguous);
        if (show_cwd)
            [sub addObject:e.shortCwd];

        const BOOL show_prog = e.program.length > 0 &&
            !title_has_word(e.title, e.program) &&
            (e.statusText.length == 0 ||
             e.iconKind == FootSwitcherIconShell ||
             e.iconKind == FootSwitcherIconRemote);
        if (show_prog)
            [sub addObject:e.program];

        if (sub.count == 0) {
            NSArray<NSString *> *fallbacks = @[
                e.hostTitle != nil ? e.hostTitle : @"",
                (!exact_cwd && e.shortCwd != nil) ? e.shortCwd : @"",
                e.program != nil ? e.program : @"",
            ];
            for (NSString *cand in fallbacks) {
                if (cand.length > 0 && [cand caseInsensitiveCompare:e.title] != NSOrderedSame) {
                    [sub addObject:cand];
                    break;
                }
            }
        }
        e.subtitle = [sub componentsJoinedByString:@" · "];
    }

    return entries;
}

@interface FootSwitcherCell : NSTableCellView
@property (nonatomic) NSTextField *primary;
@property (nonatomic) NSTextField *secondary;
@property (nonatomic) NSLayoutConstraint *primaryTop;
@property (nonatomic) NSLayoutConstraint *primaryCenterY;
@property (nonatomic) NSLayoutConstraint *secondaryTop;
@property (nonatomic) NSLayoutConstraint *secondaryBottom;
- (void)setHasSubtitle:(BOOL)hasSubtitle;
@end

@implementation FootSwitcherCell

- (void)setHasSubtitle:(BOOL)hasSubtitle
{
    self.secondary.hidden = !hasSubtitle;
    if (hasSubtitle) {
        self.primaryCenterY.active = NO;
        self.primaryTop.active = YES;
        self.secondaryTop.active = YES;
        self.secondaryBottom.active = YES;
    } else {
        self.primaryTop.active = NO;
        self.secondaryTop.active = NO;
        self.secondaryBottom.active = NO;
        self.primaryCenterY.active = YES;
    }
}

@end

/* Refined soft-tinted status capsule rendered inline on the right of a switcher row */
@interface FootSwitcherStatusPill : NSView
@property (nonatomic) enum status_state status;
@property (nonatomic) int progress;
@property (nonatomic, copy) NSString *label;
- (void)updateWorkingLayers;
@end

@implementation FootSwitcherStatusPill {
    CAShapeLayer *_trackLayer;
    CAShapeLayer *_arcLayer;
    BOOL _workingLayersActive;
}

- (instancetype)initWithFrame:(NSRect)frame
{
    self = [super initWithFrame:frame];
    if (self == nil)
        return nil;

    self.wantsLayer = YES;

    _trackLayer = [CAShapeLayer layer];
    _trackLayer.fillColor = nil;
    _trackLayer.hidden = YES;

    _arcLayer = [CAShapeLayer layer];
    _arcLayer.fillColor = nil;
    _arcLayer.lineCap = kCALineCapRound;
    _arcLayer.hidden = YES;

    return self;
}

- (BOOL)isFlipped
{
    return YES;
}

- (NSFont *)pillFont
{
    return [NSFont monospacedDigitSystemFontOfSize:10.5 weight:NSFontWeightMedium];
}

- (NSSize)intrinsicContentSize
{
    if (self.label.length == 0 || self.status == STATUS_NONE || self.status == STATUS_IDLE)
        return NSZeroSize;

    const NSSize textSz = [self.label sizeWithAttributes:@{NSFontAttributeName: [self pillFont]}];
    const CGFloat badge = 11.0;
    const CGFloat padL = 6.0;
    const CGFloat gap = 4.0;
    const CGFloat padR = 8.0;
    return NSMakeSize(ceil(padL + badge + gap + textSz.width + padR), 22.0);
}

- (void)updateWorkingLayers
{
    const BOOL active = self.status == STATUS_WORKING &&
        self.label.length > 0 &&
        !self.hidden &&
        self.window != nil &&
        self.layer != nil &&
        NSWidth(self.bounds) > 0 &&
        NSHeight(self.bounds) > 0 &&
        !NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion;

    const BOOL toggled = (active != _workingLayersActive);
    _workingLayersActive = active;

    if (!active) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _trackLayer.hidden = YES;
        _arcLayer.hidden = YES;
        [_arcLayer removeAnimationForKey:@"spin"];
        [_arcLayer removeAnimationForKey:@"pulse"];
        [CATransaction commit];
        if (toggled)
            [self setNeedsDisplay:YES];
        return;
    }

    if (self.layer != nil) {
        if (_trackLayer.superlayer != self.layer)
            [self.layer addSublayer:_trackLayer];
        if (_arcLayer.superlayer != self.layer)
            [self.layer addSublayer:_arcLayer];
    }

    const CGFloat scale = self.window.backingScaleFactor > 0
        ? self.window.backingScaleFactor : 2.0;
    const CGFloat badge = 11.0;
    const CGFloat bx = 6.0;
    const CGFloat by = (NSHeight(self.bounds) - badge) * 0.5;
    const CGFloat lw = MAX(1.25, badge * 0.135);
    const CGFloat r = badge * 0.38 - lw * 0.5;
    const CGFloat c = badge * 0.5;

    __block CGColorRef trackColor = NULL;
    __block CGColorRef arcColor = NULL;
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        trackColor = CGColorRetain([NSColor.labelColor colorWithAlphaComponent:0.20].CGColor);
        arcColor = CGColorRetain([NSColor.labelColor colorWithAlphaComponent:0.78].CGColor);
    }];

    const BOOL indeterminate = (self.progress < 0);
    const CGFloat frac = indeterminate
        ? 0.28 : MAX(0.08, MIN((CGFloat)self.progress / 100.0, 1.0));
    const CGFloat start = (CGFloat)(-M_PI_2);

    CGMutablePathRef trackPath = CGPathCreateMutable();
    CGPathAddArc(trackPath, NULL, c, c, r, 0, (CGFloat)(2.0 * M_PI), false);

    CGMutablePathRef arcPath = CGPathCreateMutable();
    CGPathAddArc(arcPath, NULL, c, c, r, start, start + (CGFloat)(2.0 * M_PI) * frac, false);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];

    _trackLayer.contentsScale = scale;
    _trackLayer.bounds = CGRectMake(0, 0, badge, badge);
    _trackLayer.position = CGPointMake(bx + c, by + c);
    _trackLayer.lineWidth = lw;
    _trackLayer.strokeColor = trackColor;
    _trackLayer.path = trackPath;
    _trackLayer.hidden = NO;

    _arcLayer.contentsScale = scale;
    _arcLayer.bounds = CGRectMake(0, 0, badge, badge);
    _arcLayer.position = CGPointMake(bx + c, by + c);
    _arcLayer.lineWidth = lw;
    _arcLayer.strokeColor = arcColor;
    _arcLayer.path = arcPath;
    _arcLayer.hidden = NO;

    [CATransaction commit];

    CGPathRelease(trackPath);
    CGPathRelease(arcPath);
    CGColorRelease(trackColor);
    CGColorRelease(arcColor);

    if (indeterminate) {
        if ([_arcLayer animationForKey:@"spin"] == nil) {
            CABasicAnimation *spin = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
            spin.fromValue = @0.0;
            spin.toValue = @(2.0 * M_PI);
            spin.duration = 1.05;
            spin.repeatCount = HUGE_VALF;
            spin.removedOnCompletion = NO;
            [_arcLayer addAnimation:spin forKey:@"spin"];
        }
    } else {
        [_arcLayer removeAnimationForKey:@"spin"];
    }

    if ([_arcLayer animationForKey:@"pulse"] == nil) {
        CABasicAnimation *pulse = [CABasicAnimation animationWithKeyPath:@"opacity"];
        pulse.fromValue = @0.95;
        pulse.toValue = @0.48;
        pulse.duration = 1.35;
        pulse.autoreverses = YES;
        pulse.repeatCount = HUGE_VALF;
        pulse.removedOnCompletion = NO;
        pulse.timingFunction = [CAMediaTimingFunction
            functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        [_arcLayer addAnimation:pulse forKey:@"pulse"];
    }

    if (toggled)
        [self setNeedsDisplay:YES];
}

- (void)layout
{
    [super layout];
    [self updateWorkingLayers];
}

- (void)setHidden:(BOOL)hidden
{
    [super setHidden:hidden];
    [self updateWorkingLayers];
}

- (void)viewDidMoveToWindow
{
    [super viewDidMoveToWindow];
    [self updateWorkingLayers];
}

- (void)viewDidChangeBackingProperties
{
    [super viewDidChangeBackingProperties];
    [self updateWorkingLayers];
}

- (void)drawRect:(NSRect)dirtyRect
{
    if (self.label.length == 0 || self.status == STATUS_NONE || self.status == STATUS_IDLE)
        return;

    CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    if (ctx == nil)
        return;

    NSAppearanceName match = [self.effectiveAppearance bestMatchFromAppearancesWithNames:@[
        NSAppearanceNameDarkAqua, NSAppearanceNameAqua]];
    const BOOL dark = [match isEqualToString:NSAppearanceNameDarkAqua];
    const BOOL highContrast = NSWorkspace.sharedWorkspace.accessibilityDisplayShouldIncreaseContrast;

    /* Quiet Apple Control Center-style monochrome capsule pill */
    NSColor *fill = [NSColor.labelColor colorWithAlphaComponent:dark ? (highContrast ? 0.18 : 0.10) : (highContrast ? 0.12 : 0.06)];
    NSColor *textColor = (self.status == STATUS_BLOCKED || self.status == STATUS_ERROR)
        ? [NSColor.labelColor colorWithAlphaComponent:0.88]
        : NSColor.secondaryLabelColor;

    const NSRect r = self.bounds;
    const CGFloat radius = NSHeight(r) * 0.5;
    NSBezierPath *bg = [NSBezierPath bezierPathWithRoundedRect:r xRadius:radius yRadius:radius];
    [fill setFill];
    [bg fill];

    if (highContrast) {
        NSBezierPath *border = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(r, 0.5, 0.5)
                                                               xRadius:MAX(0, radius - 0.5)
                                                               yRadius:MAX(0, radius - 0.5)];
        border.lineWidth = 1.0;
        [[NSColor.labelColor colorWithAlphaComponent:0.28] setStroke];
        [border stroke];
    }

    const CGFloat badge = 11.0;
    const CGFloat bx = 6.0;
    const CGFloat by = (NSHeight(r) - badge) * 0.5;
    if (!_workingLayersActive) {
        if (self.status == STATUS_BLOCKED) {
            /* Single system accent dot matching Apple's titlebar status pill */
            const CGFloat dr = 2.6;
            const CGFloat cx = bx + badge * 0.5;
            const CGFloat cy = by + badge * 0.5;
            [NSColor.controlAccentColor setFill];
            CGContextFillEllipseInRect(ctx, CGRectMake(cx - dr, cy - dr, dr * 2.0, dr * 2.0));
        } else {
            status_draw_badge(ctx, CGRectMake(bx, by, badge, badge), self.status, self.progress, dark, YES, YES);
        }
    }

    NSDictionary *attrs = @{
        NSFontAttributeName: [self pillFont],
        NSForegroundColorAttributeName: textColor,
    };
    const NSSize textSz = [self.label sizeWithAttributes:attrs];
    const CGFloat tx = bx + badge + 4.0;
    const CGFloat ty = floor((NSHeight(r) - textSz.height) * 0.5) - 0.5;
    [self.label drawAtPoint:NSMakePoint(tx, ty) withAttributes:attrs];
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    [self updateWorkingLayers];
    [self setNeedsDisplay:YES];
}

@end

@interface FootSwitcherMetaCell : NSTableCellView
@property (nonatomic) FootSwitcherStatusPill *statusPill;
@property (nonatomic) NSTextField *tagLabel;
@property (nonatomic) NSImageView *scopeIcon;
@property (nonatomic) NSView *keyBadge;
@property (nonatomic) NSTextField *keyLabel;
@property (nonatomic) enum status_state statusState;
@property (nonatomic) int statusProgress;
@property (nonatomic, copy) NSString *statusLabelText;
@property (nonatomic) BOOL isCurrentEntry;
- (void)updateAppearance;
@end

@implementation FootSwitcherMetaCell

- (void)updateAppearance
{
    if (self.isCurrentEntry) {
        self.scopeIcon.contentTintColor = [NSColor.labelColor colorWithAlphaComponent:0.55];
    } else {
        self.scopeIcon.contentTintColor = [NSColor.secondaryLabelColor colorWithAlphaComponent:0.70];
    }

    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        self.keyBadge.layer.backgroundColor =
            [NSColor.labelColor colorWithAlphaComponent:0.11].CGColor;
    }];
    self.keyBadge.hidden = self.keyLabel.hidden;

    const BOOL has_status = self.statusLabelText.length > 0 &&
        self.statusState != STATUS_NONE && self.statusState != STATUS_IDLE;
    self.statusPill.hidden = !has_status;
    if (has_status) {
        const BOOL changed = self.statusPill.status != self.statusState ||
            self.statusPill.progress != self.statusProgress ||
            ![self.statusPill.label isEqualToString:self.statusLabelText];
        self.statusPill.status = self.statusState;
        self.statusPill.progress = self.statusProgress;
        self.statusPill.label = self.statusLabelText;
        if (changed)
            [self.statusPill invalidateIntrinsicContentSize];
        [self.statusPill updateWorkingLayers];
        [self.statusPill setNeedsDisplay:YES];
    }
}

@end

static NSImage *
scope_symbol_image(FootSwitcherScope scope)
{
    static NSImage *current_img;
    static NSImage *split_img;
    static NSImage *window_img;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSImageSymbolConfiguration *cur_cfg = [NSImageSymbolConfiguration
            configurationWithPointSize:5.5 weight:NSFontWeightRegular];
        NSImage *c = [NSImage imageWithSystemSymbolName:@"circle.fill"
                               accessibilityDescription:nil];
        if (c != nil) {
            NSImage *configured = [c imageWithSymbolConfiguration:cur_cfg];
            current_img = configured != nil ? configured : c;
            current_img.template = YES;
        }

        NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration
            configurationWithPointSize:11 weight:NSFontWeightRegular];

        NSImage *s = [NSImage imageWithSystemSymbolName:@"rectangle.split.2x1"
                               accessibilityDescription:nil];
        if (s != nil) {
            NSImage *configured = [s imageWithSymbolConfiguration:cfg];
            split_img = configured != nil ? configured : s;
            split_img.template = YES;
        }

        NSImage *w = [NSImage imageWithSystemSymbolName:@"macwindow"
                               accessibilityDescription:nil];
        if (w != nil) {
            NSImage *configured = [w imageWithSymbolConfiguration:cfg];
            window_img = configured != nil ? configured : w;
            window_img.template = YES;
        }
    });

    switch (scope) {
    case FootSwitcherScopeCurrent: return current_img;
    case FootSwitcherScopeSplit:   return split_img;
    case FootSwitcherScopeWindow:  return window_img;
    default:                       return nil;
    }
}

static FootSwitcherCell *
two_line_cell(NSTableView *table, NSString *identifier, NSTextAlignment alignment)
{
    FootSwitcherCell *cell = [table makeViewWithIdentifier:identifier owner:nil];
    if (cell != nil)
        return cell;

    cell = [[FootSwitcherCell alloc] init];
    cell.identifier = identifier;

    NSTextField *primary = [NSTextField labelWithString:@""];
    primary.alignment = alignment;
    primary.lineBreakMode = NSLineBreakByTruncatingTail;
    primary.translatesAutoresizingMaskIntoConstraints = NO;
    [cell addSubview:primary];
    cell.primary = primary;
    cell.textField = primary;

    NSTextField *secondary = [NSTextField labelWithString:@""];
    secondary.alignment = alignment;
    secondary.lineBreakMode = NSLineBreakByTruncatingTail;
    secondary.translatesAutoresizingMaskIntoConstraints = NO;
    [cell addSubview:secondary];
    cell.secondary = secondary;

    NSLayoutGuide *textGroup = [[NSLayoutGuide alloc] init];
    [cell addLayoutGuide:textGroup];

    cell.primaryTop = [primary.topAnchor constraintEqualToAnchor:textGroup.topAnchor];
    cell.primaryCenterY = [primary.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor];
    cell.secondaryTop = [secondary.topAnchor constraintEqualToAnchor:primary.bottomAnchor constant:1.5];
    cell.secondaryBottom = [secondary.bottomAnchor constraintEqualToAnchor:textGroup.bottomAnchor];

    [NSLayoutConstraint activateConstraints:@[
        [textGroup.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:6],
        [textGroup.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-6],
        [textGroup.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],

        [primary.leadingAnchor constraintEqualToAnchor:textGroup.leadingAnchor],
        [primary.trailingAnchor constraintEqualToAnchor:textGroup.trailingAnchor],
        cell.primaryTop,

        [secondary.leadingAnchor constraintEqualToAnchor:textGroup.leadingAnchor],
        [secondary.trailingAnchor constraintEqualToAnchor:textGroup.trailingAnchor],
        cell.secondaryTop,
        cell.secondaryBottom,
    ]];
    return cell;
}

static FootSwitcherMetaCell *
meta_cell(NSTableView *table)
{
    FootSwitcherMetaCell *cell = [table makeViewWithIdentifier:@"meta" owner:nil];
    if (cell != nil)
        return cell;

    cell = [[FootSwitcherMetaCell alloc] init];
    cell.identifier = @"meta";

    FootSwitcherStatusPill *pill = [[FootSwitcherStatusPill alloc] initWithFrame:NSZeroRect];
    pill.hidden = YES;
    [pill setAccessibilityElement:NO];
    [pill setContentHuggingPriority:NSLayoutPriorityRequired
                     forOrientation:NSLayoutConstraintOrientationHorizontal];
    [pill setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                   forOrientation:NSLayoutConstraintOrientationHorizontal];
    cell.statusPill = pill;

    NSTextField *tag = [NSTextField labelWithString:@""];
    tag.alignment = NSTextAlignmentRight;
    tag.font = [NSFont systemFontOfSize:11.0];
    tag.textColor = NSColor.secondaryLabelColor;
    tag.lineBreakMode = NSLineBreakByTruncatingTail;
    [tag setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                  forOrientation:NSLayoutConstraintOrientationHorizontal];
    cell.tagLabel = tag;

    NSImageView *icon = [[NSImageView alloc] init];
    icon.imageScaling = NSImageScaleProportionallyDown;
    [icon setAccessibilityElement:NO];
    [icon setContentHuggingPriority:NSLayoutPriorityRequired
                     forOrientation:NSLayoutConstraintOrientationHorizontal];
    [icon setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                   forOrientation:NSLayoutConstraintOrientationHorizontal];
    cell.scopeIcon = icon;

    NSView *keyBadge = [[NSView alloc] init];
    keyBadge.wantsLayer = YES;
    keyBadge.layer.cornerRadius = 13.0;
    keyBadge.layer.masksToBounds = YES;
    keyBadge.translatesAutoresizingMaskIntoConstraints = NO;
    [keyBadge setContentHuggingPriority:NSLayoutPriorityRequired
                         forOrientation:NSLayoutConstraintOrientationHorizontal];
    [keyBadge setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                       forOrientation:NSLayoutConstraintOrientationHorizontal];
    cell.keyBadge = keyBadge;

    NSTextField *key = [NSTextField labelWithString:@""];
    key.alignment = NSTextAlignmentCenter;
    key.font = [NSFont monospacedDigitSystemFontOfSize:11.0 weight:NSFontWeightMedium];
    key.textColor = [NSColor.labelColor colorWithAlphaComponent:0.82];
    key.translatesAutoresizingMaskIntoConstraints = NO;
    [keyBadge addSubview:key];
    [NSLayoutConstraint activateConstraints:@[
        [key.leadingAnchor constraintEqualToAnchor:keyBadge.leadingAnchor constant:7.0],
        [key.trailingAnchor constraintEqualToAnchor:keyBadge.trailingAnchor constant:-7.0],
        [key.centerYAnchor constraintEqualToAnchor:keyBadge.centerYAnchor],
        [keyBadge.widthAnchor constraintGreaterThanOrEqualToConstant:28.0],
        [keyBadge.heightAnchor constraintEqualToConstant:26.0],
    ]];
    cell.keyLabel = key;
    cell.textField = key;

    NSStackView *row = [NSStackView stackViewWithViews:@[tag, pill, icon, keyBadge]];
    row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    row.alignment = NSLayoutAttributeCenterY;
    row.spacing = 8.0;
    row.detachesHiddenViews = YES;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [cell addSubview:row];

    [NSLayoutConstraint activateConstraints:@[
        [icon.widthAnchor constraintEqualToConstant:13],
        [icon.heightAnchor constraintEqualToConstant:13],

        [row.leadingAnchor constraintGreaterThanOrEqualToAnchor:cell.leadingAnchor constant:4],
        [row.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-16],
        [row.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
    ]];
    return cell;
}

@interface FootSwitcherIconView : NSView
@property (nonatomic) FootSwitcherIconKind iconKind;
@property (nonatomic) enum status_state status;
@property (nonatomic) int progress;
@property (nonatomic) BOOL emphasized;
@end

static CGColorSpaceRef
srgb_color_space(void)
{
    static CGColorSpaceRef cs;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    });
    return cs;
}

static NSImage *
icon_sf_symbol(FootSwitcherIconKind kind)
{
    if (kind < 0 || kind >= FootSwitcherIconCount)
        return nil;

    static NSImage *cache[FootSwitcherIconCount];
    static BOOL loaded[FootSwitcherIconCount];
    if (loaded[kind])
        return cache[kind];
    loaded[kind] = YES;

    NSString *name = nil;
    CGFloat size = 12.0;
    NSFontWeight weight = NSFontWeightSemibold;
    switch (kind) {
    case FootSwitcherIconAgent:   name = @"sparkles"; break;
    case FootSwitcherIconEditor:  name = @"chevron.left.forwardslash.chevron.right"; size = 11.0; break;
    case FootSwitcherIconGit:     name = @"arrow.triangle.branch"; break;
    case FootSwitcherIconDocker:  name = @"shippingbox.fill"; size = 11.5; break;
    case FootSwitcherIconK8s:     name = @"circle.hexagongrid.fill"; size = 11.5; break;
    case FootSwitcherIconMonitor: name = @"waveform.path.ecg"; size = 11.5; break;
    case FootSwitcherIconBuild:   name = @"hammer.fill"; size = 11.5; break;
    case FootSwitcherIconRemote:  name = @"server.rack"; size = 11.5; break;
    default:                      return nil;
    }

    NSImage *base = [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil];
    if (base == nil)
        return nil;

    NSColor *tint = [NSColor.whiteColor colorWithAlphaComponent:0.97];
    NSImageSymbolConfiguration *size_cfg = [NSImageSymbolConfiguration
        configurationWithPointSize:size weight:weight];
    NSImageSymbolConfiguration *color_cfg = [NSImageSymbolConfiguration
        configurationWithPaletteColors:@[tint]];
    NSImageSymbolConfiguration *cfg = [size_cfg configurationByApplyingConfiguration:color_cfg];
    NSImage *configured = [base imageWithSymbolConfiguration:cfg];
    cache[kind] = configured != nil ? configured : base;
    return cache[kind];
}

static void
icon_palette(FootSwitcherIconKind kind, CGFloat top[4], CGFloat bottom[4])
{
    /* Subtle top -> bottom sRGB gradients inspired by native macOS app icons */
    switch (kind) {
    case FootSwitcherIconClaude:
        top[0] = 0.87; top[1] = 0.48; top[2] = 0.35; top[3] = 1.0;
        bottom[0] = 0.74; bottom[1] = 0.35; bottom[2] = 0.22; bottom[3] = 1.0;
        break;
    case FootSwitcherIconAntigravity:
        top[0] = 0.42; top[1] = 0.44; top[2] = 0.96; top[3] = 1.0;
        bottom[0] = 0.28; bottom[1] = 0.25; bottom[2] = 0.80; bottom[3] = 1.0;
        break;
    case FootSwitcherIconGemini:
        top[0] = 0.32; top[1] = 0.58; top[2] = 0.98; top[3] = 1.0;
        bottom[0] = 0.16; bottom[1] = 0.38; bottom[2] = 0.88; bottom[3] = 1.0;
        break;
    case FootSwitcherIconCodex:
        top[0] = 0.08; top[1] = 0.68; top[2] = 0.53; top[3] = 1.0;
        bottom[0] = 0.05; bottom[1] = 0.49; bottom[2] = 0.38; bottom[3] = 1.0;
        break;
    case FootSwitcherIconAgent:
        top[0] = 0.62; top[1] = 0.36; top[2] = 0.87; top[3] = 1.0;
        bottom[0] = 0.45; bottom[1] = 0.22; bottom[2] = 0.71; bottom[3] = 1.0;
        break;
    case FootSwitcherIconEditor:
        top[0] = 0.19; top[1] = 0.65; top[2] = 0.88; top[3] = 1.0;
        bottom[0] = 0.10; bottom[1] = 0.47; bottom[2] = 0.72; bottom[3] = 1.0;
        break;
    case FootSwitcherIconGit:
        top[0] = 0.22; top[1] = 0.73; top[2] = 0.44; top[3] = 1.0;
        bottom[0] = 0.13; bottom[1] = 0.54; bottom[2] = 0.31; bottom[3] = 1.0;
        break;
    case FootSwitcherIconDocker:
        top[0] = 0.18; top[1] = 0.55; top[2] = 0.94; top[3] = 1.0;
        bottom[0] = 0.11; bottom[1] = 0.38; bottom[2] = 0.77; bottom[3] = 1.0;
        break;
    case FootSwitcherIconK8s:
        top[0] = 0.27; top[1] = 0.46; top[2] = 0.96; top[3] = 1.0;
        bottom[0] = 0.16; bottom[1] = 0.30; bottom[2] = 0.79; bottom[3] = 1.0;
        break;
    case FootSwitcherIconMonitor:
        top[0] = 0.85; top[1] = 0.30; top[2] = 0.30; top[3] = 1.0;
        bottom[0] = 0.64; bottom[1] = 0.17; bottom[2] = 0.17; bottom[3] = 1.0;
        break;
    case FootSwitcherIconBuild:
        top[0] = 0.89; top[1] = 0.56; top[2] = 0.14; top[3] = 1.0;
        bottom[0] = 0.72; bottom[1] = 0.40; bottom[2] = 0.07; bottom[3] = 1.0;
        break;
    case FootSwitcherIconRemote:
        top[0] = 0.36; top[1] = 0.44; top[2] = 0.60; top[3] = 1.0;
        bottom[0] = 0.24; bottom[1] = 0.30; bottom[2] = 0.44; bottom[3] = 1.0;
        break;
    case FootSwitcherIconShell:
    default:
        top[0] = 0.24; top[1] = 0.25; top[2] = 0.29; top[3] = 1.0;
        bottom[0] = 0.18; bottom[1] = 0.19; bottom[2] = 0.22; bottom[3] = 1.0;
        break;
    }
}

static void
draw_custom_agent_glyph(CGContextRef ctx, FootSwitcherIconKind kind, CGFloat cx, CGFloat cy)
{
    CGContextSaveGState(ctx);
    CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 0.97);
    CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 0.97);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);

    switch (kind) {
    case FootSwitcherIconClaude: {
        /* 8-ray geometric starburst */
        CGContextSetLineWidth(ctx, 1.65);
        for (int i = 0; i < 8; i++) {
            const CGFloat a = (CGFloat)i * (CGFloat)(M_PI / 4.0);
            const CGFloat r = (i % 2 == 0) ? 5.8 : 5.1;
            CGContextMoveToPoint(ctx, cx, cy);
            CGContextAddLineToPoint(ctx, cx + cos(a) * r, cy + sin(a) * r);
        }
        CGContextStrokePath(ctx);
        CGContextFillEllipseInRect(ctx, CGRectMake(cx - 1.5, cy - 1.5, 3.0, 3.0));
        break;
    }
    case FootSwitcherIconAntigravity: {
        /* Minimalist prism chevron-A */
        CGContextSetLineWidth(ctx, 2.0);
        CGContextMoveToPoint(ctx, cx - 5.2, cy + 5.0);
        CGContextAddLineToPoint(ctx, cx, cy - 5.4);
        CGContextAddLineToPoint(ctx, cx + 5.2, cy + 5.0);
        CGContextStrokePath(ctx);

        CGContextSetLineWidth(ctx, 1.55);
        CGContextMoveToPoint(ctx, cx - 2.6, cy + 3.2);
        CGContextAddLineToPoint(ctx, cx, cy - 0.8);
        CGContextAddLineToPoint(ctx, cx + 2.6, cy + 3.2);
        CGContextStrokePath(ctx);
        break;
    }
    case FootSwitcherIconGemini: {
        /* 4-point sparkle star */
        const CGFloat r = 6.4;
        CGContextMoveToPoint(ctx, cx, cy - r);
        CGContextAddQuadCurveToPoint(ctx, cx, cy, cx + r, cy);
        CGContextAddQuadCurveToPoint(ctx, cx, cy, cx, cy + r);
        CGContextAddQuadCurveToPoint(ctx, cx, cy, cx - r, cy);
        CGContextAddQuadCurveToPoint(ctx, cx, cy, cx, cy - r);
        CGContextClosePath(ctx);
        CGContextFillPath(ctx);
        break;
    }
    case FootSwitcherIconCodex: {
        /* Clean 6-segment orbital ring around center node */
        CGContextSetLineWidth(ctx, 1.6);
        const CGFloat r = 5.1;
        for (int i = 0; i < 6; i++) {
            const CGFloat a0 = (CGFloat)i * (CGFloat)(M_PI / 3.0) + 0.14;
            const CGFloat a1 = a0 + (CGFloat)(M_PI / 3.0) - 0.34;
            CGContextAddArc(ctx, cx, cy, r, a0, a1, 0);
            CGContextStrokePath(ctx);
        }
        CGContextFillEllipseInRect(ctx, CGRectMake(cx - 1.6, cy - 1.6, 3.2, 3.2));
        break;
    }
    default:
        break;
    }
    CGContextRestoreGState(ctx);
}

@implementation FootSwitcherIconView

- (BOOL)isFlipped
{
    return YES;
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    self.needsDisplay = YES;
}

- (void)drawRect:(NSRect)dirtyRect
{
    CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    if (ctx == NULL)
        return;

    const CGRect sq = CGRectMake(1.0, 3.0, 24.0, 24.0);
    const CGFloat radius = 6.0;
    const CGFloat cx = CGRectGetMidX(sq);
    const CGFloat cy = CGRectGetMidY(sq);

    NSAppearanceName match = [self.effectiveAppearance
        bestMatchFromAppearancesWithNames:@[NSAppearanceNameDarkAqua, NSAppearanceNameAqua]];
    const BOOL dark = [match isEqualToString:NSAppearanceNameDarkAqua];

    CGContextBeginTransparencyLayer(ctx, NULL);

    /* 1. Rounded-rect backdrop */
    CGPathRef sq_path = CGPathCreateWithRoundedRect(sq, radius, radius, NULL);
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, sq_path);
    CGContextClip(ctx);

    if (self.iconKind == FootSwitcherIconShell) {
        if (self.emphasized) {
            CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 0.22);
            CGContextFillRect(ctx, sq);
        } else {
            CGFloat comps[8];
            if (dark) {
                comps[0] = 1.0; comps[1] = 1.0; comps[2] = 1.0; comps[3] = 0.13;
                comps[4] = 1.0; comps[5] = 1.0; comps[6] = 1.0; comps[7] = 0.08;
            } else {
                comps[0] = 0.0; comps[1] = 0.0; comps[2] = 0.0; comps[3] = 0.06;
                comps[4] = 0.0; comps[5] = 0.0; comps[6] = 0.0; comps[7] = 0.10;
            }
            CGGradientRef grad = CGGradientCreateWithColorComponents(srgb_color_space(), comps, NULL, 2);
            CGContextDrawLinearGradient(ctx, grad,
                                        CGPointMake(cx, CGRectGetMinY(sq)),
                                        CGPointMake(cx, CGRectGetMaxY(sq)), 0);
            CGGradientRelease(grad);
        }
    } else {
        CGFloat top[4], bot[4];
        icon_palette(self.iconKind, top, bot);
        CGFloat comps[8] = {
            top[0], top[1], top[2], top[3],
            bot[0], bot[1], bot[2], bot[3],
        };
        CGGradientRef grad = CGGradientCreateWithColorComponents(srgb_color_space(), comps, NULL, 2);
        CGContextDrawLinearGradient(ctx, grad,
                                    CGPointMake(cx, CGRectGetMinY(sq)),
                                    CGPointMake(cx, CGRectGetMaxY(sq)), 0);
        CGGradientRelease(grad);
    }
    CGContextRestoreGState(ctx);

    /* Subtle inner highlight rim so icons pop crisply against dark, light, and blue selection */
    CGPathRef rim_path = CGPathCreateWithRoundedRect(CGRectInset(sq, 0.25, 0.25),
                                                     radius - 0.25, radius - 0.25, NULL);
    CGContextSaveGState(ctx);
    CGContextSetLineWidth(ctx, 0.5);
    if (self.iconKind == FootSwitcherIconShell) {
        if (self.emphasized)
            CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 0.24);
        else if (dark)
            CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 0.11);
        else
            CGContextSetRGBStrokeColor(ctx, 0.0, 0.0, 0.0, 0.09);
    } else {
        CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, self.emphasized ? 0.30 : 0.17);
    }
    CGContextAddPath(ctx, rim_path);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);
    CGPathRelease(rim_path);
    CGPathRelease(sq_path);

    /* 2. Centered program/agent glyph */
    if (self.iconKind == FootSwitcherIconClaude ||
        self.iconKind == FootSwitcherIconAntigravity ||
        self.iconKind == FootSwitcherIconGemini ||
        self.iconKind == FootSwitcherIconCodex)
    {
        draw_custom_agent_glyph(ctx, self.iconKind, cx, cy);
    } else if (self.iconKind == FootSwitcherIconShell) {
        /* Clean >_ prompt directly inside the rounded rect (no box-in-box) */
        CGContextSaveGState(ctx);
        if (self.emphasized)
            CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 0.95);
        else if (dark)
            CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 0.72);
        else
            CGContextSetRGBStrokeColor(ctx, 0.0, 0.0, 0.0, 0.56);
        CGContextSetLineWidth(ctx, 1.65);
        CGContextSetLineCap(ctx, kCGLineCapRound);
        CGContextSetLineJoin(ctx, kCGLineJoinRound);

        CGContextMoveToPoint(ctx, cx - 4.6, cy - 3.2);
        CGContextAddLineToPoint(ctx, cx - 0.8, cy);
        CGContextAddLineToPoint(ctx, cx - 4.6, cy + 3.2);
        CGContextStrokePath(ctx);

        CGContextMoveToPoint(ctx, cx + 0.8, cy + 3.2);
        CGContextAddLineToPoint(ctx, cx + 4.8, cy + 3.2);
        CGContextStrokePath(ctx);
        CGContextRestoreGState(ctx);
    } else {
        NSImage *img = icon_sf_symbol(self.iconKind);
        if (img != nil) {
            const NSSize sz = img.size;
            const CGFloat max_dim = 15.0;
            const CGFloat scale = (sz.width > max_dim || sz.height > max_dim)
                ? MIN(max_dim / sz.width, max_dim / sz.height) : 1.0;
            const CGFloat dw = sz.width * scale;
            const CGFloat dh = sz.height * scale;
            [img drawInRect:NSMakeRect(cx - dw / 2.0, cy - dh / 2.0, dw, dh)
                   fromRect:NSZeroRect
                  operation:NSCompositingOperationSourceOver
                   fraction:1.0
             respectFlipped:YES
                      hints:nil];
        }
    }

    CGContextEndTransparencyLayer(ctx);
}

@end

@interface FootSwitcherIconCell : NSTableCellView
@property (nonatomic) FootSwitcherIconView *iconView;
- (void)updateAppearance;
@end

@implementation FootSwitcherIconCell

- (void)updateAppearance
{
    self.iconView.emphasized = (self.backgroundStyle == NSBackgroundStyleEmphasized);
    [self.iconView setNeedsDisplay:YES];
}

- (void)setBackgroundStyle:(NSBackgroundStyle)backgroundStyle
{
    [super setBackgroundStyle:backgroundStyle];
    [self updateAppearance];
}

@end

static FootSwitcherIconCell *
icon_cell(NSTableView *table)
{
    FootSwitcherIconCell *cell = [table makeViewWithIdentifier:@"icon" owner:nil];
    if (cell != nil)
        return cell;

    cell = [[FootSwitcherIconCell alloc] init];
    cell.identifier = @"icon";
    [cell setAccessibilityElement:NO];

    FootSwitcherIconView *iv = [[FootSwitcherIconView alloc] init];
    iv.translatesAutoresizingMaskIntoConstraints = NO;
    [iv setAccessibilityElement:NO];
    [cell addSubview:iv];
    cell.iconView = iv;

    [NSLayoutConstraint activateConstraints:@[
        [iv.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:16],
        [iv.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        [iv.widthAnchor constraintEqualToConstant:30],
        [iv.heightAnchor constraintEqualToConstant:30],
    ]];
    return cell;
}

@interface FootSwitcher : NSObject <FootPickerDelegate>
@property (nonatomic) FootPicker *picker;
@property (nonatomic) struct wl_window *sourceWin;
@property (nonatomic) uint64_t sourceId;
@property (nonatomic) NSArray<FootTerminalEntry *> *entries;
@property (nonatomic) NSArray<FootTerminalEntry *> *shown;
@property (nonatomic) NSArray *rows;  /* FootTerminalEntry * or NSNull (window separator) */
@property (nonatomic) NSMutableDictionary<NSNumber *, FootProcInfo *> *procCache;
@end

@implementation FootSwitcher

- (instancetype)init
{
    self = [super init];
    if (self == nil)
        return nil;

    _picker = [[FootPicker alloc] initWithDelegate:self
                                        panelClass:[FootSwitcherPanel class]
                                             width:WIDTH
                                          minWidth:MIN_WIDTH
                                           maxRows:MAX_ROWS];
    _picker.accessibilityTitle = @"Switch Terminal";
    _picker.fieldAccessibilityLabel = @"Filter terminals";
    _picker.placeholderString = @"Switch terminal…";
    _picker.showsRowDividers = YES;
    return self;
}

- (void)picker:(FootPicker *)picker configureTable:(NSTableView *)table
{
    NSTableColumn *iconCol = [[NSTableColumn alloc] initWithIdentifier:@"icon"];
    iconCol.width = iconCol.minWidth = iconCol.maxWidth = 48;
    iconCol.resizingMask = NSTableColumnNoResizing;
    [table addTableColumn:iconCol];

    NSTableColumn *mainCol = [[NSTableColumn alloc] initWithIdentifier:@"main"];
    mainCol.resizingMask = NSTableColumnAutoresizingMask;
    [table addTableColumn:mainCol];

    NSTableColumn *metaCol = [[NSTableColumn alloc] initWithIdentifier:@"meta"];
    metaCol.width = metaCol.minWidth = metaCol.maxWidth = 186;
    metaCol.resizingMask = NSTableColumnNoResizing;
    [table addTableColumn:metaCol];

    table.rowHeight = ROW_HEIGHT;
    table.intercellSpacing = NSZeroSize;
    table.columnAutoresizingStyle = NSTableViewSequentialColumnAutoresizingStyle;
    table.accessibilityLabel = @"Open terminals";
}

- (FootTerminalEntry *)selectedEntry
{
    const NSInteger row = self.picker.table.selectedRow;
    if (row < 0 || (NSUInteger)row >= self.rows.count)
        return nil;
    id item = self.rows[(NSUInteger)row];
    return [item isKindOfClass:[FootTerminalEntry class]] ? (FootTerminalEntry *)item : nil;
}

static NSComparisonResult
compare_structural(FootTerminalEntry *a, FootTerminalEntry *b)
{
    /* Quake always goes last so toggling it never shifts regular window shortcuts */
    if (a.quake != b.quake)
        return a.quake ? NSOrderedDescending : NSOrderedAscending;

    /* OS windows in stable creation order (not MRU/z-order) */
    if (a.windowOrder != b.windowOrder)
        return a.windowOrder < b.windowOrder ? NSOrderedAscending : NSOrderedDescending;

    if (a.windowGroupTieId != b.windowGroupTieId)
        return a.windowGroupTieId < b.windowGroupTieId ? NSOrderedAscending : NSOrderedDescending;

    if (a.windowGroupKey != b.windowGroupKey)
        return a.windowGroupKey < b.windowGroupKey ? NSOrderedAscending : NSOrderedDescending;

    /* Tabs left-to-right as shown in the tab bar */
    if (a.tabIndex != b.tabIndex)
        return a.tabIndex < b.tabIndex ? NSOrderedAscending : NSOrderedDescending;

    if (a.tabKey != b.tabKey)
        return a.tabKey < b.tabKey ? NSOrderedAscending : NSOrderedDescending;

    /* Splits in visual split-tree order */
    if (a.paneIndex != b.paneIndex)
        return a.paneIndex < b.paneIndex ? NSOrderedAscending : NSOrderedDescending;

    return a.switcherId < b.switcherId ? NSOrderedAscending
        : a.switcherId > b.switcherId ? NSOrderedDescending : NSOrderedSame;
}

- (void)filterQuery:(NSString *)typed preservingId:(uint64_t)keepId
{
    NSCharacterSet *space = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    NSArray<NSString *> *words = typed.length > 0
        ? [typed componentsSeparatedByCharactersInSet:space] : @[];

    NSMutableArray<FootTerminalEntry *> *matched = [NSMutableArray array];
    for (FootTerminalEntry *e in self.entries) {
        if (typed.length == 0) {
            e.score = 0;
            [matched addObject:e];
        } else {
            const int s = entry_match_score(e, words);
            if (s > 0) {
                e.score = s;
                [matched addObject:e];
            }
        }
    }

    [matched sortWithOptions:NSSortStable
             usingComparator:^NSComparisonResult(FootTerminalEntry *a, FootTerminalEntry *b) {
        if (typed.length > 0) {
            if (a.score != b.score)
                return a.score > b.score ? NSOrderedAscending : NSOrderedDescending;

            /* On tie, keep current terminal below other matches */
            if (a.current != b.current)
                return a.current ? NSOrderedDescending : NSOrderedAscending;

            const int ua = status_urgency(a.status);
            const int ub = status_urgency(b.status);
            if (ua != ub)
                return ua > ub ? NSOrderedAscending : NSOrderedDescending;

            if (a.focusSerial != b.focusSerial)
                return a.focusSerial > b.focusSerial ? NSOrderedAscending : NSOrderedDescending;
        }
        return compare_structural(a, b);
    }];

    /* Reset visual grouping markers, then compute split rails and window dividers when unfiltered */
    for (FootTerminalEntry *e in matched)
        e.splitPos = FootPickerSplitNone;

    if (typed.length == 0) {
        NSUInteger i = 0;
        while (i < matched.count) {
            NSUInteger j = i + 1;
            while (j < matched.count && matched[j].tabKey == matched[i].tabKey)
                j++;
            if (j - i >= 2) {
                matched[i].splitPos = FootPickerSplitTop;
                for (NSUInteger k = i + 1; k + 1 < j; k++)
                    matched[k].splitPos = FootPickerSplitMiddle;
                matched[j - 1].splitPos = FootPickerSplitBottom;
            }
            i = j;
        }
    }

    NSMutableArray *rows = [NSMutableArray arrayWithCapacity:matched.count + 4];
    for (NSUInteger i = 0; i < matched.count; i++) {
        FootTerminalEntry *e = matched[i];
        if (typed.length == 0 && i > 0) {
            FootTerminalEntry *prev = matched[i - 1];
            if (e.quake != prev.quake || e.windowGroupKey != prev.windowGroupKey)
                [rows addObject:NSNull.null];
        }
        e.entryIndex = i;
        e.tableRow = (NSInteger)rows.count;
        [rows addObject:e];
    }

    self.shown = matched;
    self.rows = rows;

    NSInteger sel_row = -1;
    if (matched.count > 0) {
        BOOL found = NO;
        NSUInteger sel = 0;
        if (keepId != 0) {
            for (NSUInteger i = 0; i < matched.count; i++) {
                if (matched[i].switcherId == keepId) {
                    sel = i;
                    found = YES;
                    break;
                }
            }
        }
        if (!found && typed.length == 0) {
            for (NSUInteger i = 0; i < matched.count; i++) {
                if (matched[i].current) {
                    sel = i;
                    break;
                }
            }
        }
        sel_row = matched[sel].tableRow;
    }

    [self.picker reloadSelectingRow:sel_row];
}

- (void)picker:(FootPicker *)picker queryDidChange:(NSString *)query
{
    [self filterQuery:query preservingId:0];
}

- (void)scheduleRefresh
{
    if (!self.picker.open)
        return;
    [NSObject cancelPreviousPerformRequestsWithTarget:self
                                             selector:@selector(refreshLive)
                                               object:nil];
    [self performSelector:@selector(refreshLive) withObject:nil afterDelay:0];
}

- (void)refreshLive
{
    if (!self.picker.open)
        return;

    FootTerminalEntry *sel = [self selectedEntry];
    const uint64_t selected_id = sel != nil ? sel.switcherId : 0;

    self.entries = collect_entries(self.procCache);
    if (self.entries.count == 0) {
        [self.picker closeRestoringFocus:YES];
        return;
    }

    NSCharacterSet *space = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    NSString *typed = [self.picker.field.stringValue stringByTrimmingCharactersInSet:space];
    [self filterQuery:typed preservingId:selected_id];
}

- (void)show
{
    /* Never steal focus when triggered by a background shoe @ caller */
    if (app_new_keeps_focus())
        return;

    picker_close_active();

    NSWindow *window = NSApp.keyWindow != nil ? NSApp.keyWindow : NSApp.mainWindow;
    struct terminal *cur = active_terminal();
    self.sourceWin = cur != NULL ? cur->window : NULL;
    self.sourceId = self.sourceWin != NULL ? switcher_id_of(self.sourceWin) : 0;
    self.procCache = [NSMutableDictionary dictionary];
    self.entries = collect_entries(self.procCache);
    if (self.entries.count == 0) {
        self.procCache = nil;
        self.sourceWin = NULL;
        self.sourceId = 0;
        return;
    }

    [self.picker openOverWindow:window];
}

- (void)close
{
    [self.picker close];
}

- (void)pickerDidClose:(FootPicker *)picker
{
    [NSObject cancelPreviousPerformRequestsWithTarget:self
                                             selector:@selector(refreshLive)
                                               object:nil];
    self.entries = self.shown = nil;
    self.rows = nil;
    self.procCache = nil;
    self.sourceWin = NULL;
    self.sourceId = 0;
}

- (void)focusEntry:(FootTerminalEntry *)entry
{
    struct terminal *term = entry.term;
    struct wl_window *win = entry.win;
    const uint64_t target_id = entry.switcherId;
    struct wl_window *source = self.sourceWin;
    const uint64_t source_id = self.sourceId;
    const BOOL is_quake = entry.quake;

    /* Verify both identity and liveness BEFORE touching focus */
    struct wayland *wayl = app_wayland();
    bool alive = false;
    bool source_alive = false;
    if (wayl != NULL) {
        tll_foreach(wayl->terms, it) {
            struct wl_window *w = it->item->window;
            if (it->item == term && w == win && w != NULL && w->switcher_id == target_id &&
                w->nswindow != NULL && !it->item->shutdown.in_progress)
            {
                alive = true;
            }
            if (source != NULL && w == source && w->switcher_id == source_id &&
                !it->item->shutdown.in_progress)
            {
                source_alive = true;
            }
        }
    }
    if (!alive) {
        uint64_t neighbor_id = 0;
        const NSUInteger idx = [self.shown indexOfObjectIdenticalTo:entry];
        if (idx != NSNotFound) {
            if (idx + 1 < self.shown.count)
                neighbor_id = self.shown[idx + 1].switcherId;
            else if (idx > 0)
                neighbor_id = self.shown[idx - 1].switcherId;
        }

        self.entries = collect_entries(self.procCache);
        if (self.entries.count == 0) {
            [self.picker closeRestoringFocus:YES];
        } else {
            NSCharacterSet *space = NSCharacterSet.whitespaceAndNewlineCharacterSet;
            NSString *typed = [self.picker.field.stringValue stringByTrimmingCharactersInSet:space];
            [self filterQuery:typed preservingId:neighbor_id];
        }
        return;
    }

    NSWindow *window = (__bridge NSWindow *)win->nswindow;

    /* Record the terminal we are leaving right before switching */
    if (source_alive && source != win)
        switcher_note_focus(source);

    /*
     * Switch directly to the destination BEFORE ordering out the panel so
     * AppKit never transiently activates an unrelated main window in between.
     */
    switcher_switching = true;
    if (is_quake) {
        quake_show_pane(win);
        [self.picker closeRestoringFocus:NO];
        switcher_switching = false;
        switcher_note_focus(win);
        status_view_focused(win);
        return;
    }

    quake_leave();

    [(__bridge FootSplitView *)win->splits focusPane:win];
    if (window.miniaturized)
        [window deminiaturize:nil];
    if (!NSApp.active)
        [NSApp activate];
    [window makeKeyAndOrderFront:nil];
    [(__bridge FootSplitView *)win->splits focusPane:win];
    [self.picker closeRestoringFocus:NO];
    switcher_switching = false;

    switcher_note_focus(win);
    status_view_focused(win);
}

static int
row_digit_for_keycode(unsigned short code)
{
    static const unsigned short top[] = {
        kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
        kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9, kVK_ANSI_0,
    };
    static const unsigned short pad[] = {
        kVK_ANSI_Keypad1, kVK_ANSI_Keypad2, kVK_ANSI_Keypad3,
        kVK_ANSI_Keypad4, kVK_ANSI_Keypad5, kVK_ANSI_Keypad6,
        kVK_ANSI_Keypad7, kVK_ANSI_Keypad8, kVK_ANSI_Keypad9, kVK_ANSI_Keypad0,
    };
    for (int i = 0; i < 10; i++) {
        if (code == top[i] || code == pad[i])
            return i + 1;
    }
    return 0;
}

- (BOOL)picker:(FootPicker *)picker handleKeyEquivalent:(NSEvent *)event
{
    /* Mask only Shift/Ctrl/Opt/Cmd so Caps Lock and NumPad work cleanly */
    const NSEventModifierFlags mods = event.modifierFlags &
        (NSEventModifierFlagCommand | NSEventModifierFlagShift |
         NSEventModifierFlagOption | NSEventModifierFlagControl);
    const int digit = row_digit_for_keycode(event.keyCode);
    if (mods != NSEventModifierFlagCommand || digit == 0)
        return NO;

    NSTextView *editor = (NSTextView *)[picker.panel fieldEditor:NO forObject:picker.field];
    if (editor.hasMarkedText || (NSUInteger)digit > self.shown.count) {
        NSBeep();
        return YES;  /* Never leak Cmd+1..9/0 through to the menu bar while open */
    }
    [self focusEntry:self.shown[(NSUInteger)(digit - 1)]];
    return YES;
}

- (void)picker:(FootPicker *)picker didConfirmRow:(NSInteger)row
{
    if (row >= 0 && (NSUInteger)row < self.rows.count) {
        id item = self.rows[(NSUInteger)row];
        if ([item isKindOfClass:[FootTerminalEntry class]])
            [self focusEntry:(FootTerminalEntry *)item];
    }
}

- (NSString *)picker:(FootPicker *)picker announcementWithCount:(BOOL)withCount
{
    const NSUInteger count = self.shown.count;
    if (count == 0)
        return @"No matching terminals";

    FootTerminalEntry *e = [self selectedEntry];
    if (e == nil)
        return nil;

    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (e.title.length > 0)
        [parts addObject:e.title];
    if (e.statusLabel.length > 0)
        [parts addObject:e.statusLabel];
    if (e.hostBadge.length > 0)
        [parts addObject:e.hostBadge];
    else if (e.quake)
        [parts addObject:@"Quake"];
    if (e.subtitle.length > 0)
        [parts addObject:e.subtitle];
    if (e.scope == FootSwitcherScopeSplit)
        [parts addObject:@"split in current tab"];
    else if (e.scope == FootSwitcherScopeWindow)
        [parts addObject:@"other window"];
    if (e.current)
        [parts addObject:@"current"];
    if (withCount) {
        [parts addObject:[NSString stringWithFormat:@"%lu %@",
                          (unsigned long)count, count == 1 ? @"terminal" : @"terminals"]];
    }
    return [parts componentsJoinedByString:@", "];
}

- (NSInteger)numberOfRowsInPicker:(FootPicker *)picker
{
    return (NSInteger)self.rows.count;
}

- (BOOL)picker:(FootPicker *)picker isSeparatorRow:(NSInteger)row
{
    return row >= 0 && (NSUInteger)row < self.rows.count &&
        [self.rows[(NSUInteger)row] isKindOfClass:[NSNull class]];
}

- (FootPickerSplitPos)picker:(FootPicker *)picker splitPositionForRow:(NSInteger)row
{
    if (row >= 0 && (NSUInteger)row < self.rows.count) {
        id item = self.rows[(NSUInteger)row];
        if ([item isKindOfClass:[FootTerminalEntry class]])
            return ((FootTerminalEntry *)item).splitPos;
    }
    return FootPickerSplitNone;
}

- (NSView *)picker:(FootPicker *)picker
viewForTableColumn:(NSTableColumn *)column
               row:(NSInteger)row
{
    if (row < 0 || (NSUInteger)row >= self.rows.count)
        return nil;
    id item = self.rows[(NSUInteger)row];
    if (![item isKindOfClass:[FootTerminalEntry class]])
        return nil;
    FootTerminalEntry *e = item;

    if ([column.identifier isEqualToString:@"icon"]) {
        FootSwitcherIconCell *cell = icon_cell(picker.table);
        cell.iconView.iconKind = e.iconKind;
        cell.iconView.status = e.status;
        cell.iconView.progress = e.progress;
        [cell updateAppearance];
        return cell;
    }

    if ([column.identifier isEqualToString:@"main"]) {
        FootSwitcherCell *cell = two_line_cell(picker.table, @"main", NSTextAlignmentNatural);
        cell.primary.font = [NSFont systemFontOfSize:13.5 weight:NSFontWeightSemibold];
        cell.primary.textColor = NSColor.labelColor;
        cell.primary.stringValue = e.title;

        cell.secondary.font = [NSFont systemFontOfSize:12.0];
        cell.secondary.textColor = NSColor.secondaryLabelColor;
        cell.secondary.stringValue = e.subtitle;
        [cell setHasSubtitle:e.subtitle.length > 0];
        return cell;
    }

    FootSwitcherMetaCell *cell = meta_cell(picker.table);
    NSString *tag = e.hostBadge.length > 0 ? e.hostBadge : e.quake ? @"Quake" : @"";
    cell.tagLabel.stringValue = tag;
    cell.tagLabel.hidden = tag.length == 0;

    NSImage *icon = scope_symbol_image(e.scope);
    cell.scopeIcon.image = icon;
    cell.scopeIcon.hidden = (icon == nil);
    NSString *scope_desc = e.scope == FootSwitcherScopeCurrent ? @"Current terminal"
        : e.scope == FootSwitcherScopeSplit ? @"Split in current tab"
        : e.scope == FootSwitcherScopeWindow ? @"Other window" : nil;
    cell.scopeIcon.toolTip = scope_desc;

    const NSUInteger idx = e.entryIndex;
    NSString *row_key = idx < 9
        ? [NSString stringWithFormat:@"⌘%lu", (unsigned long)(idx + 1)]
        : idx == 9 ? @"⌘0" : @"";
    cell.keyLabel.stringValue = row_key;
    cell.keyLabel.hidden = row_key.length == 0;

    cell.statusState = e.status;
    cell.statusProgress = e.progress;
    cell.statusLabelText = e.statusLabel;
    cell.isCurrentEntry = e.current;
    [cell updateAppearance];

    NSMutableArray<NSString *> *ax = [NSMutableArray array];
    if (tag.length > 0)
        [ax addObject:tag];
    if (scope_desc != nil && !e.current)
        [ax addObject:scope_desc];
    if (row_key.length > 0)
        [ax addObject:row_key];
    if (e.statusLabel.length > 0)
        [ax addObject:e.statusLabel];
    if (e.current)
        [ax addObject:@"current"];
    cell.accessibilityLabel = [ax componentsJoinedByString:@", "];
    return cell;
}

@end

static FootSwitcher *switcher;
static uint64_t focus_counter;

void
switcher_warmup(void)
{
    if (switcher == nil)
        switcher = [[FootSwitcher alloc] init];
    [switcher.picker warmUp];
    (void)scope_symbol_image(FootSwitcherScopeSplit);
}

void
switcher_note_focus(struct wl_window *win)
{
    if (win != NULL && !switcher_switching)
        win->focus_serial = ++focus_counter;
}

void
switcher_toggle(void)
{
    if (switcher == nil)
        switcher = [[FootSwitcher alloc] init];

    if (switcher.picker.open)
        [switcher close];
    else
        [switcher show];
}

void
switcher_close(void)
{
    if (switcher != nil && switcher.picker.open)
        [switcher close];
}

bool
switcher_is_open(void)
{
    return switcher != nil && switcher.picker.open;
}

bool
switcher_dismissed_by_event(NSEvent *event)
{
    return switcher != nil && [switcher.picker dismissedByEvent:event];
}

void
switcher_refresh(void)
{
    if (switcher != nil && switcher.picker.open)
        [switcher scheduleRefresh];
}
