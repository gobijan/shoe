#import "icons.h"
#import "app.h"

#include <libproc.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>

#include "session.h"
#include "status.h"
#include "terminal.h"

@implementation FootProcInfo
@end

static NSString *
safe_string(const char *s)
{
    if (s == NULL || s[0] == '\0')
        return @"";
    NSString *str = [NSString stringWithUTF8String:s];
    return str != nil ? str : @"";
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
match_tool_icon(NSString *raw, FootProgramIconKind *out_kind, NSString **out_clean_name)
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
            @"claude":       @(FootProgramIconClaude),
            @"claude-code":  @(FootProgramIconClaude),
            @"agy":          @(FootProgramIconAntigravity),
            @"antigravity":  @(FootProgramIconAntigravity),
            @"gemini":       @(FootProgramIconGemini),
            @"gemini-cli":   @(FootProgramIconGemini),
            @"codex":        @(FootProgramIconCodex),
            @"openai":       @(FootProgramIconCodex),
            @"grok":         @(FootProgramIconGrok),
            @"grok-cli":     @(FootProgramIconGrok),
            @"opencode":     @(FootProgramIconAgent),
            @"aider":        @(FootProgramIconAgent),
            @"amp":          @(FootProgramIconAgent),
            @"goose":        @(FootProgramIconAgent),
            @"pi":           @(FootProgramIconAgent),
            @"cline":        @(FootProgramIconAgent),
            @"roo":          @(FootProgramIconAgent),
            @"kilo":         @(FootProgramIconAgent),
            @"copilot":      @(FootProgramIconAgent),
            @"droid":        @(FootProgramIconAgent),
            @"kiro":         @(FootProgramIconAgent),
            @"crush":        @(FootProgramIconAgent),
            @"cursor-agent": @(FootProgramIconAgent),
            @"qwen":         @(FootProgramIconAgent),
            @"mistral-vibe": @(FootProgramIconAgent),

            /* Editors */
            @"hx":           @(FootProgramIconEditor),
            @"helix":        @(FootProgramIconEditor),
            @"nvim":         @(FootProgramIconEditor),
            @"vim":          @(FootProgramIconEditor),
            @"vi":           @(FootProgramIconEditor),
            @"vimdiff":      @(FootProgramIconEditor),
            @"nano":         @(FootProgramIconEditor),
            @"emacs":        @(FootProgramIconEditor),
            @"micro":        @(FootProgramIconEditor),
            @"kak":          @(FootProgramIconEditor),
            @"kakoune":      @(FootProgramIconEditor),
            @"fresh":        @(FootProgramIconEditor),

            /* Git */
            @"gitui":        @(FootProgramIconGit),
            @"lazygit":      @(FootProgramIconGit),
            @"tig":          @(FootProgramIconGit),
            @"git":          @(FootProgramIconGit),
            @"gh":           @(FootProgramIconGit),
            @"jj":           @(FootProgramIconGit),
            @"jujutsu":      @(FootProgramIconGit),
            @"gitk":         @(FootProgramIconGit),

            /* Containers */
            @"docker":       @(FootProgramIconDocker),
            @"podman":       @(FootProgramIconDocker),
            @"lazydocker":   @(FootProgramIconDocker),
            @"colima":       @(FootProgramIconDocker),
            @"orb":          @(FootProgramIconDocker),
            @"orbctl":       @(FootProgramIconDocker),
            @"nerdctl":      @(FootProgramIconDocker),
            @"lima":         @(FootProgramIconDocker),
            @"limactl":      @(FootProgramIconDocker),

            /* Kubernetes */
            @"k9s":          @(FootProgramIconK8s),
            @"kubectl":      @(FootProgramIconK8s),
            @"helm":         @(FootProgramIconK8s),
            @"kubectx":      @(FootProgramIconK8s),
            @"kubens":       @(FootProgramIconK8s),
            @"minikube":     @(FootProgramIconK8s),
            @"kind":         @(FootProgramIconK8s),
            @"k3d":          @(FootProgramIconK8s),
            @"stern":        @(FootProgramIconK8s),
            @"tilt":         @(FootProgramIconK8s),

            /* System monitors */
            @"btop":         @(FootProgramIconMonitor),
            @"htop":         @(FootProgramIconMonitor),
            @"top":          @(FootProgramIconMonitor),
            @"btm":          @(FootProgramIconMonitor),
            @"bottom":       @(FootProgramIconMonitor),
            @"glances":      @(FootProgramIconMonitor),
            @"nvtop":        @(FootProgramIconMonitor),
            @"mactop":       @(FootProgramIconMonitor),
            @"asitop":       @(FootProgramIconMonitor),
            @"ctop":         @(FootProgramIconMonitor),
            @"bandwhich":    @(FootProgramIconMonitor),

            /* Build & test runners */
            @"make":         @(FootProgramIconBuild),
            @"gmake":        @(FootProgramIconBuild),
            @"ninja":        @(FootProgramIconBuild),
            @"meson":        @(FootProgramIconBuild),
            @"cmake":        @(FootProgramIconBuild),
            @"cargo":        @(FootProgramIconBuild),
            @"turbo":        @(FootProgramIconBuild),
            @"turborepo":    @(FootProgramIconBuild),
            @"vite":         @(FootProgramIconBuild),
            @"webpack":      @(FootProgramIconBuild),
            @"esbuild":      @(FootProgramIconBuild),
            @"tsc":          @(FootProgramIconBuild),
            @"pytest":       @(FootProgramIconBuild),
            @"jest":         @(FootProgramIconBuild),
            @"vitest":       @(FootProgramIconBuild),
            @"go":           @(FootProgramIconBuild),
            @"gradle":       @(FootProgramIconBuild),
            @"mvn":          @(FootProgramIconBuild),
            @"bazel":        @(FootProgramIconBuild),
            @"just":         @(FootProgramIconBuild),

            /* Local SSH / remote sessions */
            @"ssh":          @(FootProgramIconRemote),
            @"mosh":         @(FootProgramIconRemote),
            @"mosh-client":  @(FootProgramIconRemote),
            @"sftp":         @(FootProgramIconRemote),
            @"scp":          @(FootProgramIconRemote),
        };
    });

    NSNumber *n = table[tok];
    if (n == nil)
        return NO;

    if (out_kind != NULL)
        *out_kind = (FootProgramIconKind)n.integerValue;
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
match_path_components(const char *path, FootProgramIconKind *out_kind, NSString **out_clean_name)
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
     * subdirectories to the owning tool directory.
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
inspect_pid_procargs(pid_t pid, NSString **out_program, FootProgramIconKind *out_icon,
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

static NSMutableDictionary<NSNumber *, FootProcInfo *> *
shared_proc_cache(void)
{
    static NSMutableDictionary<NSNumber *, FootProcInfo *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSMutableDictionary dictionary];
    });
    if (cache.count > 128)
        [cache removeAllObjects];
    return cache;
}

static NSString *
program_and_icon_of(const struct terminal *term, bool is_remote,
                    NSMutableDictionary<NSNumber *, FootProcInfo *> *proc_cache,
                    FootProgramIconKind *out_icon, BOOL *out_icon_matched)
{
    *out_icon = FootProgramIconShell;
    *out_icon_matched = NO;

    /* On remote machines, PIDs belong to the remote host, not this Mac */
    if (is_remote || term == NULL)
        return @"";

    if (proc_cache == nil)
        proc_cache = shared_proc_cache();

    const pid_t pids[] = {terminal_foreground_pgrp(term), terminal_pid(term)};
    for (size_t i = 0; i < sizeof(pids) / sizeof(pids[0]); i++) {
        char name[2 * MAXCOMLEN + 1];
        if (pids[i] > 0 && proc_name(pids[i], name, sizeof(name)) > 0) {
            NSString *raw_proc = safe_string(name);
            NSNumber *key = @(pids[i]);
            FootProcInfo *cached = proc_cache[key];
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

            FootProcInfo *info = [[FootProcInfo alloc] init];
            info.procName = raw_proc;
            info.program = prog;
            info.icon = *out_icon;
            info.matched = *out_icon_matched;
            proc_cache[key] = info;
            return prog;
        }
    }
    return @"";
}

static BOOL
match_title_icon(NSString *title, FootProgramIconKind *out_kind)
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

FootProgramIconKind
program_icon_resolve(const struct terminal *term,
                     bool is_remote,
                     NSString *display_title,
                     NSString *status_app,
                     NSMutableDictionary<NSNumber *, FootProcInfo *> *proc_cache,
                     NSString **out_program)
{
    FootProgramIconKind proc_icon = FootProgramIconShell;
    BOOL proc_icon_matched = NO;
    NSString *program = program_and_icon_of(term, is_remote, proc_cache,
                                            &proc_icon, &proc_icon_matched);
    if (out_program != NULL)
        *out_program = program;

    FootProgramIconKind icon = is_remote ? FootProgramIconRemote : FootProgramIconShell;
    FootProgramIconKind matched_icon = FootProgramIconShell;
    if (status_app.length > 0 && match_tool_icon(status_app, &matched_icon, NULL))
        icon = matched_icon;
    else if (proc_icon_matched)
        icon = proc_icon;
    else if (match_title_icon(display_title, &matched_icon))
        icon = matched_icon;

    return icon;
}

FootProgramIconKind
program_icon_for_terminal(const struct terminal *term)
{
    if (term == NULL)
        return FootProgramIconShell;

    const char *host = term->session != NULL ? session_link_host(term->session) : NULL;
    const bool is_remote = host != NULL && host[0] != '\0';

    struct status_record status;
    NSString *status_app = @"";
    if (status_get(term, &status) && status.app != NULL)
        status_app = safe_string(status.app);
    else
        status_app = safe_string(status_session_app(term));

    const char *raw = term->window != NULL
        ? window_display_title(term->window)
        : window_clean_title(term->window_title);
    NSString *title = safe_string(raw);

    return program_icon_resolve(term, is_remote, title, status_app, nil, NULL);
}

/*
 * Vector icon rendering (24x24 reference coordinates, scaled smoothly to any size)
 */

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
icon_sf_symbol(FootProgramIconKind kind, BOOL compact)
{
    if (kind < 0 || kind >= FootProgramIconCount)
        return nil;

    static NSImage *cache[2][FootProgramIconCount];
    static BOOL loaded[2][FootProgramIconCount];
    const int slot = compact ? 1 : 0;
    if (loaded[slot][kind])
        return cache[slot][kind];
    loaded[slot][kind] = YES;

    NSString *name = nil;
    CGFloat size = compact ? 7.8 : 12.0;
    NSFontWeight weight = compact ? NSFontWeightBold : NSFontWeightSemibold;
    switch (kind) {
    case FootProgramIconAgent:   name = @"sparkles"; break;
    case FootProgramIconEditor:  name = @"chevron.left.forwardslash.chevron.right"; size = compact ? 7.2 : 11.0; break;
    case FootProgramIconGit:     name = @"arrow.triangle.branch"; break;
    case FootProgramIconDocker:  name = @"shippingbox.fill"; size = compact ? 7.5 : 11.5; break;
    case FootProgramIconK8s:     name = @"circle.hexagongrid.fill"; size = compact ? 7.5 : 11.5; break;
    case FootProgramIconMonitor: name = @"waveform.path.ecg"; size = compact ? 7.5 : 11.5; break;
    case FootProgramIconBuild:   name = @"hammer.fill"; size = compact ? 7.5 : 11.5; break;
    case FootProgramIconRemote:  name = @"server.rack"; size = compact ? 7.5 : 11.5; break;
    default:                     return nil;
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
    cache[slot][kind] = configured != nil ? configured : base;
    return cache[slot][kind];
}

static void
icon_palette(FootProgramIconKind kind, CGFloat top[4], CGFloat bottom[4])
{
    /* Subtle top -> bottom sRGB gradients inspired by native macOS app icons */
    switch (kind) {
    case FootProgramIconClaude:
        top[0] = 0.87; top[1] = 0.48; top[2] = 0.35; top[3] = 1.0;
        bottom[0] = 0.74; bottom[1] = 0.35; bottom[2] = 0.22; bottom[3] = 1.0;
        break;
    case FootProgramIconAntigravity:
        top[0] = 0.42; top[1] = 0.44; top[2] = 0.96; top[3] = 1.0;
        bottom[0] = 0.28; bottom[1] = 0.25; bottom[2] = 0.80; bottom[3] = 1.0;
        break;
    case FootProgramIconGemini:
        top[0] = 0.32; top[1] = 0.58; top[2] = 0.98; top[3] = 1.0;
        bottom[0] = 0.16; bottom[1] = 0.38; bottom[2] = 0.88; bottom[3] = 1.0;
        break;
    case FootProgramIconCodex:
        top[0] = 0.08; top[1] = 0.68; top[2] = 0.53; top[3] = 1.0;
        bottom[0] = 0.05; bottom[1] = 0.49; bottom[2] = 0.38; bottom[3] = 1.0;
        break;
    case FootProgramIconAgent:
        top[0] = 0.62; top[1] = 0.36; top[2] = 0.87; top[3] = 1.0;
        bottom[0] = 0.45; bottom[1] = 0.22; bottom[2] = 0.71; bottom[3] = 1.0;
        break;
    case FootProgramIconEditor:
        top[0] = 0.19; top[1] = 0.65; top[2] = 0.88; top[3] = 1.0;
        bottom[0] = 0.10; bottom[1] = 0.47; bottom[2] = 0.72; bottom[3] = 1.0;
        break;
    case FootProgramIconGit:
        top[0] = 0.22; top[1] = 0.73; top[2] = 0.44; top[3] = 1.0;
        bottom[0] = 0.13; bottom[1] = 0.54; bottom[2] = 0.31; bottom[3] = 1.0;
        break;
    case FootProgramIconDocker:
        top[0] = 0.18; top[1] = 0.55; top[2] = 0.94; top[3] = 1.0;
        bottom[0] = 0.11; bottom[1] = 0.38; bottom[2] = 0.77; bottom[3] = 1.0;
        break;
    case FootProgramIconK8s:
        top[0] = 0.27; top[1] = 0.46; top[2] = 0.96; top[3] = 1.0;
        bottom[0] = 0.16; bottom[1] = 0.30; bottom[2] = 0.79; bottom[3] = 1.0;
        break;
    case FootProgramIconMonitor:
        top[0] = 0.85; top[1] = 0.30; top[2] = 0.30; top[3] = 1.0;
        bottom[0] = 0.64; bottom[1] = 0.17; bottom[2] = 0.17; bottom[3] = 1.0;
        break;
    case FootProgramIconBuild:
        top[0] = 0.89; top[1] = 0.56; top[2] = 0.14; top[3] = 1.0;
        bottom[0] = 0.72; bottom[1] = 0.40; bottom[2] = 0.07; bottom[3] = 1.0;
        break;
    case FootProgramIconRemote:
        top[0] = 0.36; top[1] = 0.44; top[2] = 0.60; top[3] = 1.0;
        bottom[0] = 0.24; bottom[1] = 0.30; bottom[2] = 0.44; bottom[3] = 1.0;
        break;
    case FootProgramIconGrok:
        top[0] = 0.20; top[1] = 0.21; top[2] = 0.24; top[3] = 1.0;
        bottom[0] = 0.10; bottom[1] = 0.11; bottom[2] = 0.13; bottom[3] = 1.0;
        break;
    case FootProgramIconShell:
    default:
        top[0] = 0.24; top[1] = 0.25; top[2] = 0.29; top[3] = 1.0;
        bottom[0] = 0.18; bottom[1] = 0.19; bottom[2] = 0.22; bottom[3] = 1.0;
        break;
    }
}

static void
draw_custom_agent_glyph(CGContextRef ctx, FootProgramIconKind kind,
                        CGFloat cx, CGFloat cy, CGFloat stroke_boost)
{
    CGContextSaveGState(ctx);
    CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 0.97);
    CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 0.97);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);

    switch (kind) {
    case FootProgramIconClaude: {
        /* 8-ray geometric starburst */
        CGContextSetLineWidth(ctx, 1.65 * stroke_boost);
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
    case FootProgramIconAntigravity: {
        /* Minimalist prism chevron-A */
        CGContextSetLineWidth(ctx, 2.0 * stroke_boost);
        CGContextMoveToPoint(ctx, cx - 5.2, cy + 5.0);
        CGContextAddLineToPoint(ctx, cx, cy - 5.4);
        CGContextAddLineToPoint(ctx, cx + 5.2, cy + 5.0);
        CGContextStrokePath(ctx);

        CGContextSetLineWidth(ctx, 1.55 * stroke_boost);
        CGContextMoveToPoint(ctx, cx - 2.6, cy + 3.2);
        CGContextAddLineToPoint(ctx, cx, cy - 0.8);
        CGContextAddLineToPoint(ctx, cx + 2.6, cy + 3.2);
        CGContextStrokePath(ctx);
        break;
    }
    case FootProgramIconGemini: {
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
    case FootProgramIconCodex: {
        /* Clean 6-segment orbital ring around center node */
        CGContextSetLineWidth(ctx, 1.6 * stroke_boost);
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
    case FootProgramIconGrok: {
        /* Open orbital ring crossed by a clean diagonal slash */
        CGContextSetLineWidth(ctx, 1.7 * stroke_boost);
        const CGFloat r = 4.8;
        CGContextAddArc(ctx, cx, cy, r, (CGFloat)(-0.18 * M_PI), (CGFloat)(1.52 * M_PI), 0);
        CGContextStrokePath(ctx);

        CGContextSetLineWidth(ctx, 1.85 * stroke_boost);
        CGContextMoveToPoint(ctx, cx - 5.1, cy + 4.9);
        CGContextAddLineToPoint(ctx, cx + 5.1, cy - 4.9);
        CGContextStrokePath(ctx);
        break;
    }
    default:
        break;
    }
    CGContextRestoreGState(ctx);
}

void
program_icon_draw(CGContextRef ctx, CGRect rect, FootProgramIconKind kind,
                  BOOL dark, BOOL emphasized, CGFloat alpha)
{
    if (ctx == NULL || CGRectIsEmpty(rect))
        return;

    const CGFloat dim = MIN(CGRectGetWidth(rect), CGRectGetHeight(rect));
    const BOOL compact = dim < 20.0;
    const CGFloat radius = dim * 0.25;
    const CGFloat cx = CGRectGetMidX(rect);
    const CGFloat cy = CGRectGetMidY(rect);

    CGContextSaveGState(ctx);
    if (alpha < 1.0)
        CGContextSetAlpha(ctx, alpha);
    CGContextBeginTransparencyLayer(ctx, NULL);

    /* 1. Rounded-rect backdrop */
    CGPathRef sq_path = CGPathCreateWithRoundedRect(rect, radius, radius, NULL);
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, sq_path);
    CGContextClip(ctx);

    if (kind == FootProgramIconShell) {
        if (emphasized) {
            CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 0.22);
            CGContextFillRect(ctx, rect);
        } else {
            CGFloat comps[8];
            if (dark) {
                comps[0] = 1.0; comps[1] = 1.0; comps[2] = 1.0; comps[3] = 0.14;
                comps[4] = 1.0; comps[5] = 1.0; comps[6] = 1.0; comps[7] = 0.08;
            } else {
                comps[0] = 0.0; comps[1] = 0.0; comps[2] = 0.0; comps[3] = 0.06;
                comps[4] = 0.0; comps[5] = 0.0; comps[6] = 0.0; comps[7] = 0.11;
            }
            CGGradientRef grad = CGGradientCreateWithColorComponents(srgb_color_space(), comps, NULL, 2);
            CGContextDrawLinearGradient(ctx, grad,
                                        CGPointMake(cx, CGRectGetMinY(rect)),
                                        CGPointMake(cx, CGRectGetMaxY(rect)), 0);
            CGGradientRelease(grad);
        }
    } else {
        CGFloat top[4], bot[4];
        icon_palette(kind, top, bot);
        CGFloat comps[8] = {
            top[0], top[1], top[2], top[3],
            bot[0], bot[1], bot[2], bot[3],
        };
        CGGradientRef grad = CGGradientCreateWithColorComponents(srgb_color_space(), comps, NULL, 2);
        CGContextDrawLinearGradient(ctx, grad,
                                    CGPointMake(cx, CGRectGetMinY(rect)),
                                    CGPointMake(cx, CGRectGetMaxY(rect)), 0);
        CGGradientRelease(grad);
    }
    CGContextRestoreGState(ctx);

    /* Subtle inner highlight rim */
    const CGFloat rim_inset = 0.25;
    CGPathRef rim_path = CGPathCreateWithRoundedRect(
        CGRectInset(rect, rim_inset, rim_inset),
        MAX(0.0, radius - rim_inset), MAX(0.0, radius - rim_inset), NULL);
    CGContextSaveGState(ctx);
    CGContextSetLineWidth(ctx, 0.5);
    if (kind == FootProgramIconShell) {
        if (emphasized)
            CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 0.24);
        else if (dark)
            CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 0.12);
        else
            CGContextSetRGBStrokeColor(ctx, 0.0, 0.0, 0.0, 0.10);
    } else {
        CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, emphasized ? 0.30 : 0.17);
    }
    CGContextAddPath(ctx, rim_path);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);
    CGPathRelease(rim_path);
    CGPathRelease(sq_path);

    /* 2. Centered program/agent glyph */
    if (kind == FootProgramIconClaude ||
        kind == FootProgramIconAntigravity ||
        kind == FootProgramIconGemini ||
        kind == FootProgramIconCodex ||
        kind == FootProgramIconGrok)
    {
        const CGFloat s = dim / 24.0;
        const CGFloat boost = compact ? 1.18 : 1.0;
        CGContextSaveGState(ctx);
        CGContextTranslateCTM(ctx, cx, cy);
        CGContextScaleCTM(ctx, s, s);
        draw_custom_agent_glyph(ctx, kind, 0.0, 0.0, boost);
        CGContextRestoreGState(ctx);
    } else if (kind == FootProgramIconShell) {
        const CGFloat s = dim / 24.0;
        const CGFloat boost = compact ? 1.22 : 1.0;
        CGContextSaveGState(ctx);
        CGContextTranslateCTM(ctx, cx, cy);
        CGContextScaleCTM(ctx, s, s);
        if (emphasized)
            CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 0.95);
        else if (dark)
            CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 0.76);
        else
            CGContextSetRGBStrokeColor(ctx, 0.0, 0.0, 0.0, 0.58);
        CGContextSetLineWidth(ctx, 1.65 * boost);
        CGContextSetLineCap(ctx, kCGLineCapRound);
        CGContextSetLineJoin(ctx, kCGLineJoinRound);

        CGContextMoveToPoint(ctx, -4.6, -3.2);
        CGContextAddLineToPoint(ctx, -0.8, 0.0);
        CGContextAddLineToPoint(ctx, -4.6, 3.2);
        CGContextStrokePath(ctx);

        CGContextMoveToPoint(ctx, 0.8, 3.2);
        CGContextAddLineToPoint(ctx, 4.8, 3.2);
        CGContextStrokePath(ctx);
        CGContextRestoreGState(ctx);
    } else {
        NSImage *img = icon_sf_symbol(kind, compact);
        if (img != nil) {
            const NSSize sz = img.size;
            const CGFloat max_dim = dim * (15.0 / 24.0);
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
    CGContextRestoreGState(ctx);
}

NSImage *
program_icon_tab_image(FootProgramIconKind kind, BOOL active)
{
    if (kind < 0 || kind >= FootProgramIconCount)
        kind = FootProgramIconShell;

    static NSImage *cache[2][FootProgramIconCount];
    const int slot = active ? 1 : 0;
    if (cache[slot][kind] != nil)
        return cache[slot][kind];

    const CGFloat alpha = active ? 1.0 : 0.78;
    NSImage *img = [NSImage imageWithSize:NSMakeSize(14.0, 14.0)
                                  flipped:YES
                           drawingHandler:^BOOL(NSRect dstRect) {
        CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
        if (ctx == NULL)
            return NO;
        NSAppearance *app = NSAppearance.currentDrawingAppearance;
        NSAppearanceName match = [app bestMatchFromAppearancesWithNames:@[
            NSAppearanceNameDarkAqua, NSAppearanceNameAqua]];
        const BOOL dark = [match isEqualToString:NSAppearanceNameDarkAqua];
        program_icon_draw(ctx, NSRectToCGRect(dstRect), kind, dark, NO, alpha);
        return YES;
    }];
    cache[slot][kind] = img;
    return img;
}
