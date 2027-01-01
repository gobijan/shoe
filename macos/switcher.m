#import "app.h"
#import "icons.h"
#import "picker.h"
#import "split-view.h"

#import <Carbon/Carbon.h>
#import <QuartzCore/QuartzCore.h>

#include <math.h>
#include <stdlib.h>
#include <string.h>

#include "session.h"
#include "status.h"
#include "terminal.h"

/*
 * Window > Switch Terminal (Cmd+P): fuzzy switcher across all open
 * terminals (windows, tabs, splits, remote SSH sessions, and the Quake
 * terminal), showing live Program Status, host, folder, and foreground
 * program.
 *
 * When empty, terminals are grouped into a structural tree — OS windows
 * in creation order (with "Current" on the active window), tabs left-to-
 * right, and splits indented under their tab (with a compact Tab sub-
 * header when a multi-tab window has split tabs), with Quake last — so
 * it is immediately clear what sits in which window/tab/split and
 * Cmd+1..Cmd+9 / Cmd+0 stay predictable for muscle memory.
 *
 * Typing switches to a flat relevance-ranked list with quiet window/tab
 * location tags so you still know whether confirming switches windows.
 */

#define WIDTH 560
#define MIN_WIDTH 360
#define ROW_HEIGHT 50
#define WINDOW_HEADER_HEIGHT 26.0
#define WINDOW_HEADER_DIVIDER_HEIGHT 34.0
#define TAB_HEADER_HEIGHT 24.0
#define MAX_ROWS 10

typedef NS_ENUM(NSInteger, FootSwitcherScope) {
    FootSwitcherScopeCurrent = 0,
    FootSwitcherScopeSplit,   /* Another split in the current tab */
    FootSwitcherScopeTab,     /* Another tab in the current window */
    FootSwitcherScopeWindow,  /* Another OS window */
    FootSwitcherScopeQuake,   /* The Quake terminal */
};

/* Non-selectable section header row in the unfiltered tree view */
@interface FootSwitcherHeader : NSObject
@property (nonatomic) FootPickerHeaderKind kind;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *meta;
@property (nonatomic, copy) NSString *badge;
@property (nonatomic, copy) NSString *symbol;
@property (nonatomic) BOOL topDivider;
@property (nonatomic) BOOL emphasized;
@property (nonatomic) FootPickerTreeGuides guides;
@end

@implementation FootSwitcherHeader
@end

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
@property (nonatomic) NSUInteger windowNumber;
@property (nonatomic) NSUInteger tabCountInWindow;
@property (nonatomic) NSUInteger paneCountInTab;
@property (nonatomic) NSUInteger treeDepth;
@property (nonatomic) FootPickerTreeGuides treeGuides;
@property (nonatomic) BOOL filtered;
@property (nonatomic) FootSwitcherScope scope;
@property (nonatomic) FootProgramIconKind iconKind;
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

/*
 * Extract the trailing cwd path from shell auto-titles such as:
 *   "agy ~/W/shoe"
 *   "agy ~/My Projects/app"
 *   "agy --conversation=4 ~/W/usetix-workspace"
 *   "agy --conversation=4 ~/My Projects/app"
 * Only skips leading option flags ("-..." tokens) between the command and the
 * path; never swallows positional arguments (e.g. "vim -R notes.txt ~/W/shoe").
 */
static NSString *
strip_shell_auto_title(NSString *title, NSString *short_cwd, NSString *program,
                       NSString **cmd_out)
{
    const NSRange sp = [title rangeOfString:@" "];
    if (sp.location == NSNotFound || sp.location == 0 || sp.location + 1 >= title.length)
        return nil;

    NSString *cmd = [title substringToIndex:sp.location];
    if (!is_command_token(cmd))
        return nil;
    if (program.length > 0 && [cmd caseInsensitiveCompare:program] != NSOrderedSame)
        return nil;

    NSCharacterSet *ws = NSCharacterSet.whitespaceCharacterSet;
    NSString *rest = [[title substringFromIndex:sp.location + 1] stringByTrimmingCharactersInSet:ws];
    if (rest.length == 0)
        return nil;

    /* 1. Whole remainder matches cwd (preserves paths with spaces like "agy ~/My Projects/app") */
    if (matched_path_token(rest, short_cwd, NULL) != nil) {
        if (cmd_out != NULL)
            *cmd_out = cmd;
        return rest;
    }

    /* 2. Skip leading CLI flags ("-...") when the foreground program matches, then match remainder */
    if (program.length == 0)
        return nil;

    NSString *cur = rest;
    BOOL skipped_flag = NO;
    while ([cur hasPrefix:@"-"]) {
        const NSRange next_sp = [cur rangeOfString:@" "];
        if (next_sp.location == NSNotFound || next_sp.location + 1 >= cur.length)
            return nil;
        cur = [[cur substringFromIndex:next_sp.location + 1] stringByTrimmingCharactersInSet:ws];
        skipped_flag = YES;
        if (cur.length > 0 && matched_path_token(cur, short_cwd, NULL) != nil) {
            if (cmd_out != NULL)
                *cmd_out = cmd;
            return cur;
        }
    }
    (void)skipped_flag;
    return nil;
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
        NSString *session_title = safe_string(status_session_title(term));
        NSString *session_app = safe_string(status_session_app(term));

        NSString *raw_title;
        BOOL used_session_title = NO;
        if (win->fixed_title != NULL) {
            raw_title = safe_string(win->fixed_title);
        } else if (session_title.length > 0) {
            raw_title = session_title;
            used_session_title = YES;
        } else {
            raw_title = safe_string(window_clean_title(term->window_title));
        }

        e.shortCwd = short_cwd;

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
            NSString *st_str = safe_string(status.msg != NULL ? status.msg : status.title);
            if (used_session_title && status.msg == NULL && [st_str isEqualToString:raw_title])
                st_str = @"";
            e.statusText = st_str;
            e.statusApp = status.app != NULL ? safe_string(status.app) : session_app;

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
            e.statusApp = session_app;
            e.statusLabel = @"";
            e.statusTokens = session_app.length > 0 ? @[session_app] : @[];
        }

        NSString *program = @"";
        e.iconKind = program_icon_resolve(term, is_remote, raw_title, e.statusApp,
                                          proc_cache, &program);
        e.program = program;

        if (raw_title.length > 0)
            e.title = raw_title;
        else if (program.length > 0)
            e.title = program;
        else if (short_cwd.length > 0)
            e.title = short_cwd;
        else
            e.title = @"Shoe";

        /* Split shell auto-titles like fish's "agy ~/W/s/shoe" or
         * "agy --conversation=4 ~/W/usetix-workspace" into a clean path title */
        if (win->fixed_title == NULL && !used_session_title &&
            e.title.length > 0 && short_cwd.length > 0)
        {
            NSString *cmd = nil;
            NSString *path_title = strip_shell_auto_title(e.title, short_cwd, e.program, &cmd);
            if (path_title != nil) {
                e.title = path_title;
                if (e.program.length == 0 && cmd != nil)
                    e.program = cmd;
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

        const BOOL has_distinct_icon =
            e.iconKind != FootProgramIconShell && e.iconKind != FootProgramIconRemote;
        const BOOL show_prog = e.program.length > 0 &&
            !title_has_word(e.title, e.program) &&
            (!has_distinct_icon || (e.statusText.length == 0 && !show_cwd));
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

@interface FootSwitcherIconView : NSView
@property (nonatomic) FootProgramIconKind iconKind;
@property (nonatomic) enum status_state status;
@property (nonatomic) int progress;
@property (nonatomic) BOOL emphasized;
@end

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

    NSAppearanceName match = [self.effectiveAppearance
        bestMatchFromAppearancesWithNames:@[NSAppearanceNameDarkAqua, NSAppearanceNameAqua]];
    const BOOL dark = [match isEqualToString:NSAppearanceNameDarkAqua];
    program_icon_draw(ctx, CGRectMake(1.0, 2.0, 24.0, 24.0), self.iconKind,
                      dark, self.emphasized, 1.0);
}

@end

@interface FootSwitcherCurrentDot : NSView
@end

@implementation FootSwitcherCurrentDot

- (void)drawRect:(NSRect)dirtyRect
{
    NSBezierPath *dot = [NSBezierPath bezierPathWithOvalInRect:self.bounds];
    [NSColor.controlAccentColor setFill];
    [dot fill];
}

@end

@interface FootSwitcherCell : NSTableCellView
@property (nonatomic) FootSwitcherIconView *iconView;
@property (nonatomic) NSLayoutConstraint *iconLeading;
@property (nonatomic) NSTextField *primary;
@property (nonatomic) FootSwitcherCurrentDot *currentDot;
@property (nonatomic) NSTextField *secondary;
@property (nonatomic) NSLayoutConstraint *primaryTop;
@property (nonatomic) NSLayoutConstraint *primaryCenterY;
@property (nonatomic) NSLayoutConstraint *secondaryTop;
@property (nonatomic) NSLayoutConstraint *secondaryBottom;
- (void)setHasSubtitle:(BOOL)hasSubtitle;
- (void)setTreeDepth:(NSUInteger)depth;
- (void)updateAppearance;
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

- (void)setTreeDepth:(NSUInteger)depth
{
    const CGFloat lead = depth == 0 ? 16.0 : depth == 1 ? 36.0 : 56.0;
    if (self.iconLeading.constant != lead)
        self.iconLeading.constant = lead;
}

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
    const CGFloat badge = 11.0;
    const CGFloat bx = 6.0;
    const CGFloat by = (NSHeight(self.bounds) - badge) * 0.5;
    const CGRect badgeRect = NSWidth(self.bounds) > 0 && NSHeight(self.bounds) > 0
        ? CGRectMake(bx, by, badge, badge) : CGRectZero;
    const BOOL active = status_update_working_layers(
        self, _trackLayer, _arcLayer, badgeRect,
        self.status, self.progress, self.label.length > 0);
    if (active != _workingLayersActive) {
        _workingLayersActive = active;
        [self setNeedsDisplay:YES];
    }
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
        status_draw_badge(ctx, CGRectMake(bx, by, badge, badge), self.status, self.progress, dark, YES, NO);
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
    static NSImage *split_img;
    static NSImage *window_img;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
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

    FootSwitcherIconView *iv = [[FootSwitcherIconView alloc] init];
    iv.translatesAutoresizingMaskIntoConstraints = NO;
    [iv setAccessibilityElement:NO];
    [cell addSubview:iv];
    cell.iconView = iv;

    NSTextField *primary = [NSTextField labelWithString:@""];
    primary.alignment = alignment;
    primary.lineBreakMode = NSLineBreakByTruncatingTail;
    primary.translatesAutoresizingMaskIntoConstraints = NO;
    [primary setContentHuggingPriority:NSLayoutPriorityDefaultHigh
                        forOrientation:NSLayoutConstraintOrientationHorizontal];
    [primary setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                      forOrientation:NSLayoutConstraintOrientationHorizontal];
    [cell addSubview:primary];
    cell.primary = primary;
    cell.textField = primary;

    FootSwitcherCurrentDot *dot = [[FootSwitcherCurrentDot alloc] init];
    dot.translatesAutoresizingMaskIntoConstraints = NO;
    dot.hidden = YES;
    [dot setAccessibilityElement:NO];
    [dot setContentHuggingPriority:NSLayoutPriorityRequired
                    forOrientation:NSLayoutConstraintOrientationHorizontal];
    [dot setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                  forOrientation:NSLayoutConstraintOrientationHorizontal];
    [cell addSubview:dot];
    cell.currentDot = dot;

    NSTextField *secondary = [NSTextField labelWithString:@""];
    secondary.alignment = alignment;
    secondary.lineBreakMode = NSLineBreakByTruncatingTail;
    secondary.translatesAutoresizingMaskIntoConstraints = NO;
    [cell addSubview:secondary];
    cell.secondary = secondary;

    NSLayoutGuide *textGroup = [[NSLayoutGuide alloc] init];
    [cell addLayoutGuide:textGroup];

    cell.iconLeading = [iv.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:16.0];
    cell.primaryTop = [primary.topAnchor constraintEqualToAnchor:textGroup.topAnchor];
    cell.primaryCenterY = [primary.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor];
    cell.secondaryTop = [secondary.topAnchor constraintEqualToAnchor:primary.bottomAnchor constant:1.5];
    cell.secondaryBottom = [secondary.bottomAnchor constraintEqualToAnchor:textGroup.bottomAnchor];

    [NSLayoutConstraint activateConstraints:@[
        cell.iconLeading,
        [iv.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        [iv.widthAnchor constraintEqualToConstant:26.0],
        [iv.heightAnchor constraintEqualToConstant:28.0],

        [textGroup.leadingAnchor constraintEqualToAnchor:iv.trailingAnchor constant:9.0],
        [textGroup.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-6.0],
        [textGroup.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],

        [primary.leadingAnchor constraintEqualToAnchor:textGroup.leadingAnchor],
        [primary.trailingAnchor constraintLessThanOrEqualToAnchor:textGroup.trailingAnchor],
        cell.primaryTop,

        [dot.leadingAnchor constraintEqualToAnchor:primary.trailingAnchor constant:6.0],
        [dot.trailingAnchor constraintLessThanOrEqualToAnchor:textGroup.trailingAnchor],
        [dot.centerYAnchor constraintEqualToAnchor:primary.centerYAnchor],
        [dot.widthAnchor constraintEqualToConstant:6.0],
        [dot.heightAnchor constraintEqualToConstant:6.0],

        [secondary.leadingAnchor constraintEqualToAnchor:textGroup.leadingAnchor],
        [secondary.trailingAnchor constraintEqualToAnchor:textGroup.trailingAnchor],
        cell.secondaryTop,
        cell.secondaryBottom,
    ]];
    return cell;
}

static CGFloat
key_badge_width(NSFont *font)
{
    static CGFloat width;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSTextField *sample = [NSTextField labelWithString:@"⌘0"];
        sample.font = font;
        width = ceil(MAX(28.0, sample.intrinsicContentSize.width + 14.0));
    });
    return width;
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

    NSFont *keyFont = [NSFont monospacedDigitSystemFontOfSize:11.0 weight:NSFontWeightMedium];
    const CGFloat badgeWidth = key_badge_width(keyFont);

    NSTextField *key = [NSTextField labelWithString:@""];
    key.alignment = NSTextAlignmentCenter;
    key.font = keyFont;
    key.textColor = [NSColor.labelColor colorWithAlphaComponent:0.82];
    key.translatesAutoresizingMaskIntoConstraints = NO;
    [keyBadge addSubview:key];
    [NSLayoutConstraint activateConstraints:@[
        [key.leadingAnchor constraintEqualToAnchor:keyBadge.leadingAnchor constant:7.0],
        [key.trailingAnchor constraintEqualToAnchor:keyBadge.trailingAnchor constant:-7.0],
        [key.centerYAnchor constraintEqualToAnchor:keyBadge.centerYAnchor],
        [keyBadge.widthAnchor constraintEqualToConstant:badgeWidth],
        [keyBadge.heightAnchor constraintEqualToConstant:26.0],
    ]];
    cell.keyLabel = key;
    cell.textField = key;

    /*
     * Keep the shortcut badge in a fixed trailing slot and place scope/extra
     * icons to the left of the status pill so status pills stay anchored to
     * a steady vertical rail across all rows.
     */
    NSStackView *row = [NSStackView stackViewWithViews:@[tag, icon, pill]];
    row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    row.alignment = NSLayoutAttributeCenterY;
    row.spacing = 8.0;
    row.detachesHiddenViews = YES;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [cell addSubview:row];
    [cell addSubview:keyBadge];

    [NSLayoutConstraint activateConstraints:@[
        [icon.widthAnchor constraintEqualToConstant:13],
        [icon.heightAnchor constraintEqualToConstant:13],

        [keyBadge.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-16],
        [keyBadge.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],

        [row.leadingAnchor constraintGreaterThanOrEqualToAnchor:cell.leadingAnchor constant:4],
        [row.trailingAnchor constraintEqualToAnchor:keyBadge.leadingAnchor constant:-8],
        [row.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
    ]];
    return cell;
}

@interface FootSwitcher : NSObject <FootPickerDelegate>
@property (nonatomic) FootPicker *picker;
@property (nonatomic) struct wl_window *sourceWin;
@property (nonatomic) uint64_t sourceId;
@property (nonatomic) NSArray<FootTerminalEntry *> *entries;
@property (nonatomic) NSArray<FootTerminalEntry *> *shown;
@property (nonatomic) NSArray *rows;  /* FootTerminalEntry * or FootSwitcherHeader * */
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
    _picker.showsRowDividers = NO;
    return self;
}

- (void)picker:(FootPicker *)picker configureTable:(NSTableView *)table
{
    NSTableColumn *mainCol = [[NSTableColumn alloc] initWithIdentifier:@"main"];
    mainCol.resizingMask = NSTableColumnAutoresizingMask;
    [table addTableColumn:mainCol];

    NSTableColumn *metaCol = [[NSTableColumn alloc] initWithIdentifier:@"meta"];
    metaCol.width = metaCol.minWidth = metaCol.maxWidth = 192;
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

static void
assign_structural_metadata(NSArray<FootTerminalEntry *> *entries)
{
    NSArray<FootTerminalEntry *> *ordered = [entries sortedArrayUsingComparator:
        ^NSComparisonResult(FootTerminalEntry *a, FootTerminalEntry *b) {
            return compare_structural(a, b);
        }];

    NSUInteger winNum = 0;
    NSUInteger i = 0;
    while (i < ordered.count) {
        NSUInteger winEnd = i + 1;
        while (winEnd < ordered.count &&
               ordered[winEnd].quake == ordered[i].quake &&
               (ordered[i].quake || ordered[winEnd].windowGroupKey == ordered[i].windowGroupKey))
        {
            winEnd++;
        }

        const NSUInteger num = ordered[i].quake ? 0 : ++winNum;
        NSUInteger tabCount = 0;
        NSUInteger t = i;
        while (t < winEnd) {
            NSUInteger tEnd = t + 1;
            while (tEnd < winEnd && ordered[tEnd].tabKey == ordered[t].tabKey)
                tEnd++;
            tabCount++;
            t = tEnd;
        }

        t = i;
        while (t < winEnd) {
            NSUInteger tEnd = t + 1;
            while (tEnd < winEnd && ordered[tEnd].tabKey == ordered[t].tabKey)
                tEnd++;
            const NSUInteger paneCount = tEnd - t;
            for (NSUInteger k = t; k < tEnd; k++) {
                ordered[k].windowNumber = num;
                ordered[k].tabCountInWindow = tabCount;
                ordered[k].paneCountInTab = paneCount;
            }
            t = tEnd;
        }
        i = winEnd;
    }
}

static NSString *
window_summary(BOOL isQuake, NSUInteger tabCount, NSUInteger paneCount)
{
    if (isQuake || tabCount <= 1) {
        if (paneCount <= 1)
            return @"1 terminal";
        return [NSString stringWithFormat:@"%lu splits", (unsigned long)paneCount];
    }
    if (paneCount == tabCount)
        return [NSString stringWithFormat:@"%lu tabs", (unsigned long)tabCount];
    return [NSString stringWithFormat:@"%lu tabs · %lu panes",
            (unsigned long)tabCount, (unsigned long)paneCount];
}

- (void)filterQuery:(NSString *)typed preservingId:(uint64_t)keepId
{
    assign_structural_metadata(self.entries);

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

    const BOOL filtered = typed.length > 0;
    self.picker.showsRowDividers = filtered;

    for (FootTerminalEntry *e in matched) {
        e.splitPos = FootPickerSplitNone;
        e.treeDepth = 0;
        e.treeGuides = FootPickerTreeNone;
        e.filtered = filtered;
    }

    NSMutableArray *rows = [NSMutableArray arrayWithCapacity:matched.count + 8];
    if (!filtered) {
        NSUInteger entryIdx = 0;
        NSUInteger i = 0;
        while (i < matched.count) {
            NSUInteger winEnd = i + 1;
            while (winEnd < matched.count &&
                   matched[winEnd].quake == matched[i].quake &&
                   (matched[i].quake || matched[winEnd].windowGroupKey == matched[i].windowGroupKey))
            {
                winEnd++;
            }

            const BOOL isQuake = matched[i].quake;
            BOOL isCurrentWin = NO;
            for (NSUInteger k = i; k < winEnd; k++) {
                if (matched[k].current || matched[k].scope == FootSwitcherScopeTab ||
                    matched[k].scope == FootSwitcherScopeSplit)
                {
                    isCurrentWin = YES;
                    break;
                }
            }

            const NSUInteger winPanes = winEnd - i;
            const NSUInteger winTabs = matched[i].tabCountInWindow;

            FootSwitcherHeader *winHdr = [[FootSwitcherHeader alloc] init];
            winHdr.kind = FootPickerHeaderWindow;
            winHdr.title = isQuake
                ? @"Quake"
                : [NSString stringWithFormat:@"Window %lu", (unsigned long)matched[i].windowNumber];
            winHdr.meta = window_summary(isQuake, winTabs, winPanes);
            winHdr.badge = isCurrentWin ? @"Current" : nil;
            winHdr.symbol = isQuake ? @"rectangle.topthird.inset.filled" : @"macwindow";
            winHdr.topDivider = (rows.count > 0);
            winHdr.emphasized = isCurrentWin;
            winHdr.guides = FootPickerTreeStemDown;
            [rows addObject:winHdr];

            NSUInteger tabOrdinal = 0;
            NSUInteger t = i;
            while (t < winEnd) {
                NSUInteger tabEnd = t + 1;
                while (tabEnd < winEnd && matched[tabEnd].tabKey == matched[t].tabKey)
                    tabEnd++;

                const NSUInteger tabPanes = tabEnd - t;
                const BOOL isLastTab = (tabEnd == winEnd);
                if (tabPanes >= 2) {
                    matched[t].splitPos = FootPickerSplitTop;
                    for (NSUInteger k = t + 1; k + 1 < tabEnd; k++)
                        matched[k].splitPos = FootPickerSplitMiddle;
                    matched[tabEnd - 1].splitPos = FootPickerSplitBottom;
                }

                const BOOL showTabHeader = (!isQuake && winTabs > 1 && tabPanes > 1);
                if (showTabHeader) {
                    FootSwitcherHeader *tabHdr = [[FootSwitcherHeader alloc] init];
                    tabHdr.kind = FootPickerHeaderTab;
                    tabHdr.title = [NSString stringWithFormat:@"Tab %lu", (unsigned long)(tabOrdinal + 1)];
                    tabHdr.meta = [NSString stringWithFormat:@"%lu splits", (unsigned long)tabPanes];
                    tabHdr.symbol = @"rectangle.split.2x1";
                    tabHdr.guides = (isLastTab ? FootPickerTreeWindowLast : FootPickerTreeWindowBranch) |
                        FootPickerTreeStemDown;
                    [rows addObject:tabHdr];

                    for (NSUInteger k = t; k < tabEnd; k++) {
                        FootTerminalEntry *e = matched[k];
                        const BOOL isLastSplit = (k + 1 == tabEnd);
                        e.treeDepth = 2;
                        e.treeGuides = (isLastTab ? 0 : FootPickerTreeWindowTrunk) |
                            (isLastSplit ? FootPickerTreeTabLast : FootPickerTreeTabBranch);
                        e.entryIndex = entryIdx++;
                        e.tableRow = (NSInteger)rows.count;
                        [rows addObject:e];
                    }
                } else {
                    for (NSUInteger k = t; k < tabEnd; k++) {
                        FootTerminalEntry *e = matched[k];
                        const BOOL isLastInWin = (k + 1 == winEnd);
                        e.treeDepth = 1;
                        e.treeGuides = isLastInWin
                            ? FootPickerTreeWindowLast : FootPickerTreeWindowBranch;
                        e.entryIndex = entryIdx++;
                        e.tableRow = (NSInteger)rows.count;
                        [rows addObject:e];
                    }
                }

                tabOrdinal++;
                t = tabEnd;
            }

            i = winEnd;
        }
    } else {
        for (NSUInteger i = 0; i < matched.count; i++) {
            FootTerminalEntry *e = matched[i];
            e.entryIndex = i;
            e.tableRow = (NSInteger)rows.count;
            [rows addObject:e];
        }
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
        if (!found && !filtered) {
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
        [parts addObject:[NSString stringWithFormat:@"Window %lu", (unsigned long)e.windowNumber]];
    else if (!e.quake && e.windowNumber > 0)
        [parts addObject:[NSString stringWithFormat:@"Window %lu", (unsigned long)e.windowNumber]];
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
    if (row < 0 || (NSUInteger)row >= self.rows.count)
        return NO;
    return ![self.rows[(NSUInteger)row] isKindOfClass:[FootTerminalEntry class]];
}

- (CGFloat)picker:(FootPicker *)picker heightForRow:(NSInteger)row
{
    if (row < 0 || (NSUInteger)row >= self.rows.count)
        return ROW_HEIGHT;
    id item = self.rows[(NSUInteger)row];
    if ([item isKindOfClass:[FootSwitcherHeader class]]) {
        FootSwitcherHeader *hdr = item;
        if (hdr.kind == FootPickerHeaderWindow)
            return hdr.topDivider ? WINDOW_HEADER_DIVIDER_HEIGHT : WINDOW_HEADER_HEIGHT;
        return TAB_HEADER_HEIGHT;
    }
    return ROW_HEIGHT;
}

- (void)picker:(FootPicker *)picker
configureRowView:(FootPickerRowView *)rowView
        forRow:(NSInteger)row
{
    if (row < 0 || (NSUInteger)row >= self.rows.count)
        return;
    id item = self.rows[(NSUInteger)row];
    if ([item isKindOfClass:[FootSwitcherHeader class]]) {
        FootSwitcherHeader *hdr = item;
        rowView.headerKind = hdr.kind;
        rowView.headerTitle = hdr.title;
        rowView.headerMeta = hdr.meta;
        rowView.headerBadge = hdr.badge;
        rowView.headerSymbol = hdr.symbol;
        rowView.headerTopDivider = hdr.topDivider;
        rowView.headerEmphasized = hdr.emphasized;
        rowView.treeGuides = hdr.guides;
    } else if ([item isKindOfClass:[FootTerminalEntry class]]) {
        FootTerminalEntry *e = item;
        rowView.treeGuides = e.treeGuides;
    }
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

static NSString *
filtered_location_tag(FootTerminalEntry *e)
{
    NSString *loc = nil;
    if (e.quake) {
        loc = @"Quake";
    } else if (e.scope == FootSwitcherScopeWindow && e.windowNumber > 0) {
        loc = [NSString stringWithFormat:@"Window %lu", (unsigned long)e.windowNumber];
    } else if (e.scope == FootSwitcherScopeSplit) {
        loc = @"Split";
    } else if (e.scope == FootSwitcherScopeTab && e.tabCountInWindow > 1) {
        loc = [NSString stringWithFormat:@"Tab %lu", (unsigned long)(e.tabIndex + 1)];
    }

    if (e.hostBadge.length > 0 && loc.length > 0)
        return [NSString stringWithFormat:@"%@ · %@", e.hostBadge, loc];
    return e.hostBadge.length > 0 ? e.hostBadge : (loc != nil ? loc : @"");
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

    if ([column.identifier isEqualToString:@"main"]) {
        FootSwitcherCell *cell = two_line_cell(picker.table, @"main", NSTextAlignmentNatural);
        cell.iconView.iconKind = e.iconKind;
        cell.iconView.status = e.status;
        cell.iconView.progress = e.progress;
        [cell setTreeDepth:e.treeDepth];

        cell.primary.font = [NSFont systemFontOfSize:13.5 weight:NSFontWeightSemibold];
        cell.primary.textColor = NSColor.labelColor;
        cell.primary.stringValue = e.title;
        cell.currentDot.hidden = !e.current;

        cell.secondary.font = [NSFont systemFontOfSize:12.0];
        cell.secondary.textColor = NSColor.secondaryLabelColor;
        cell.secondary.stringValue = e.subtitle;
        [cell setHasSubtitle:e.subtitle.length > 0];
        [cell updateAppearance];
        return cell;
    }

    FootSwitcherMetaCell *cell = meta_cell(picker.table);
    NSString *tag = e.filtered
        ? filtered_location_tag(e)
        : (e.hostBadge.length > 0 ? e.hostBadge : @"");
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
    if (e.statusLabel.length > 0)
        [ax addObject:e.statusLabel];
    if (row_key.length > 0)
        [ax addObject:row_key];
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
