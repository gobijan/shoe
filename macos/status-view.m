#import "app.h"
#import "split-view.h"
#import "view.h"

#import <QuartzCore/QuartzCore.h>

#include <math.h>
#include <string.h>

#define LOG_MODULE "status-view"
#define LOG_ENABLE_DBG 0
#include "log.h"
#include "control.h"
#include "notify.h"
#include "session.h"
#include "status.h"
#include "terminal.h"
#include "xmalloc.h"

/*
 * What the terminals' programs say about themselves (status.h), for
 * who isn't looking at them:
 *
 * - a tab shows the most urgent of what its panes say (tabs.m)
 * - the Dock counts the terminals that wait for the user, are done, or
 *   failed: all but the one with the keyboard
 * - a notification, when one starts to wait, is done or failed (not
 *   for the terminal with the keyboard, as all notifications)
 * - Window > Show Next Waiting Terminal goes to them, one by one
 * - foot @ ls and events (control.m)
 *
 * What's done or failed has been seen once its terminal has the
 * keyboard: it's forgotten then (in footd too, for a session).
 */

static const char *
text_of(const struct status_record *status)
{
    return status->msg != NULL ? status->msg : status->title;
}

/* The tabs and the Dock: as it is now */
static void
update(void)
{
    struct wayland *wayl = app_wayland();
    const struct seat *seat = app_seat();
    if (wayl == NULL)
        return;

    /* Each window's most urgent */
    NSMapTable<NSWindow *, NSValue *> *shown = [NSMapTable strongToStrongObjectsMapTable];
    NSUInteger waiting = 0, blocked = 0, errors = 0, done = 0;
    enum status_state waiting_state = STATUS_NONE;
    static const int urgency[] = {
        [STATUS_BLOCKED] = 4, [STATUS_ERROR] = 3, [STATUS_WORKING] = 2, [STATUS_DONE] = 1,
    };

    tll_foreach(wayl->terms, it) {
        const struct terminal *term = it->item;
        const struct wl_window *win = term->window;

        struct status_record status;
        if (win == NULL || win->nswindow == NULL || !status_get(term, &status))
            continue;

        if ((status.state == STATUS_BLOCKED || status.state == STATUS_DONE ||
             status.state == STATUS_ERROR) &&
            (seat == NULL || seat->kbd_focus != term))
        {
            waiting++;
            if (status.state == STATUS_BLOCKED)
                blocked++;
            else if (status.state == STATUS_ERROR)
                errors++;
            else if (status.state == STATUS_DONE)
                done++;
            if (urgency[status.state] > urgency[waiting_state])
                waiting_state = status.state;
        }

        NSWindow *window = (__bridge NSWindow *)win->nswindow;
        NSValue *value = [shown objectForKey:window];

        struct status_record other;
        if (value != nil) {
            [value getValue:&other size:sizeof(other)];

            /* (As status_get(): who waits, what failed, what works, what's done) */
            if (urgency[other.state] >= urgency[status.state])
                continue;
        }

        [shown setObject:[NSValue valueWithBytes:&status objCType:@encode(struct status_record)]
                  forKey:window];
    }

    NSString *waiting_detail = nil;
    if (waiting > 0) {
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        if (blocked > 0)
            [parts addObject:[NSString stringWithFormat:@"%lu waiting", (unsigned long)blocked]];
        if (errors > 0)
            [parts addObject:[NSString stringWithFormat:@"%lu %@", (unsigned long)errors,
                              errors == 1 ? @"error" : @"errors"]];
        if (done > 0)
            [parts addObject:[NSString stringWithFormat:@"%lu done", (unsigned long)done]];
        waiting_detail = [parts componentsJoinedByString:@", "];
    }

    for (NSWindow *window in NSApp.windows) {
        NSValue *value = [shown objectForKey:window];
        if (value == nil) {
            tabs_window_set_status(window, STATUS_NONE, -1, nil);
        } else {
            struct status_record status;
            [value getValue:&status size:sizeof(status)];

            const char *text = text_of(&status);
            tabs_window_set_status(window, status.state, status.progress,
                                   text != NULL ? [NSString stringWithUTF8String:text] : nil);
        }
        tabs_window_set_waiting(window, waiting_state, waiting, waiting_detail);
    }

    NSString *badge = waiting > 0 ? [NSString stringWithFormat:@"%lu", (unsigned long)waiting] : nil;
    NSDockTile *dock = NSApp.dockTile;
    if (!(badge == dock.badgeLabel || [badge isEqualToString:dock.badgeLabel]))
        dock.badgeLabel = badge;

    if (switcher_is_open())
        switcher_refresh();
}

/* Once back in the run loop, once (the terminals' lists and focus are as they'll be) */
void
status_view_update(void)
{
    static bool pending;
    if (pending)
        return;

    pending = true;
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
        pending = false;
        @autoreleasepool {
            update();
        }
    });
    CFRunLoopWakeUp(CFRunLoopGetMain());
}

/* The terminal has the keyboard: what was done or failed has been seen */
static void
seen(struct terminal *term)
{
    if (!status_seen(term))
        return;

    session_link_seen(term->session);
    control_status(term);
}

void
status_view_focused(struct wl_window *win)
{
    const struct seat *seat = app_seat();
    if (win->term != NULL && seat != NULL && seat->kbd_focus == win->term) {
        switcher_note_focus(win);
        seen(win->term);
    } else if (win->term != NULL && (seat == NULL || seat->kbd_focus == NULL) &&
               win->splits != NULL && ((__bridge FootSplitView *)win->splits).focused == win)
    {
        switcher_note_focus(win);
    }
    status_view_update();
}

bool
status_view_next(bool show)
{
    struct wayland *wayl = app_wayland();
    const struct seat *seat = app_seat();
    if (wayl == NULL)
        return false;

    const struct terminal *current = seat != NULL ? seat->kbd_focus : NULL;

    /* From the one after the current terminal on, around: the first of the most urgent */
    static const int urgency[] = {[STATUS_BLOCKED] = 3, [STATUS_ERROR] = 2, [STATUS_DONE] = 1};
    struct terminal *next = NULL;
    int most = 0;

    for (int after = current != NULL; after >= 0; after--) {
        bool passed = current == NULL;

        tll_foreach(wayl->terms, it) {
            struct terminal *term = it->item;
            if (term == current) {
                passed = true;
                continue;
            }

            /* (First those after it, then those before it) */
            struct status_record status;
            if (passed != (after || current == NULL) || term->window == NULL ||
                term->window->nswindow == NULL || term->shutdown.in_progress ||
                !status_get(term, &status))
            {
                continue;
            }

            if (urgency[status.state] > most) {
                most = urgency[status.state];
                next = term;
            }
        }
    }

    if (next == NULL)
        return false;
    if (!show)
        return true;

    struct wl_window *win = next->window;
    NSWindow *window = (__bridge NSWindow *)win->nswindow;
    [NSApp activateIgnoringOtherApps:YES];
    [window makeKeyAndOrderFront:nil];
    [(__bridge FootSplitView *)win->splits focusPane:win];
    return true;
}

/* A notification: for who is elsewhere (in another application, window or split) */
static void
tell(struct terminal *term, const char *title, char *body)
{
    struct notification notif = {
        .title = xstrdup(title),
        .body = body,
        .expire_time = -1,
        .focus = true,
    };

    /* Not with the keyboard focus, as the programs' (inhibit-when-focused) */
    notify_notify(term, &notif);
    notify_free(term, &notif);
}

void
status_changed(struct terminal *term, bool quiet)
{
    struct wl_window *win = term->window;
    if (win == NULL)
        return;

    window_refresh_title(win);
    control_status(term);

    const struct seat *seat = app_seat();
    const char *title;
    char *body;
    if (status_to_tell(term, quiet, &title, &body))
        tell(term, title, body);

    if (win->view != NULL)
        [(__bridge FootView *)win->view accessibilityStatusChanged];

    if (seat != NULL && seat->kbd_focus == term)
        seen(term);

    status_view_update();
}

static BOOL
appearance_is_dark(NSAppearance *appearance)
{
    NSAppearanceName match = [appearance bestMatchFromAppearancesWithNames:@[
        NSAppearanceNameDarkAqua, NSAppearanceNameAqua]];
    return [match isEqualToString:NSAppearanceNameDarkAqua];
}

NSColor *
status_accent_color(int state)
{
    switch ((enum status_state)state) {
    case STATUS_DONE: {
        static NSColor *c;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            c = [NSColor colorWithName:@"shoeStatusDone" dynamicProvider:^NSColor *(NSAppearance *a) {
                return appearance_is_dark(a)
                    ? [NSColor colorWithSRGBRed:0.56 green:0.74 blue:0.62 alpha:1.0]
                    : [NSColor colorWithSRGBRed:0.24 green:0.46 blue:0.32 alpha:1.0];
            }];
        });
        return c;
    }
    case STATUS_BLOCKED: {
        static NSColor *c;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            c = [NSColor colorWithName:@"shoeStatusBlocked" dynamicProvider:^NSColor *(NSAppearance *a) {
                return appearance_is_dark(a)
                    ? [NSColor colorWithSRGBRed:0.84 green:0.72 blue:0.50 alpha:1.0]
                    : [NSColor colorWithSRGBRed:0.56 green:0.42 blue:0.16 alpha:1.0];
            }];
        });
        return c;
    }
    case STATUS_ERROR: {
        static NSColor *c;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            c = [NSColor colorWithName:@"shoeStatusError" dynamicProvider:^NSColor *(NSAppearance *a) {
                return appearance_is_dark(a)
                    ? [NSColor colorWithSRGBRed:0.84 green:0.56 blue:0.56 alpha:1.0]
                    : [NSColor colorWithSRGBRed:0.58 green:0.26 blue:0.26 alpha:1.0];
            }];
        });
        return c;
    }
    case STATUS_WORKING:
    case STATUS_IDLE:
    case STATUS_NONE:
    default:
        return nil;
    }
}

void
status_draw_badge(CGContextRef ctx, CGRect rect, int state, int progress,
                  BOOL dark, BOOL flipped, BOOL monochrome)
{
    (void)dark;
    const CGFloat s = MIN(CGRectGetWidth(rect), CGRectGetHeight(rect));
    if (s <= 0)
        return;

    const CGFloat cx = CGRectGetMidX(rect);
    const CGFloat cy = CGRectGetMidY(rect);
    const CGFloat ydir = flipped ? 1.0 : -1.0;

    CGContextSaveGState(ctx);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);

    /* Open, distinct micro-glyphs (no filled circles that mimic macOS traffic lights,
     * and an exclamation mark instead of an '×' so errors never look like a close button). */
    switch ((enum status_state)state) {
    case STATUS_DONE: {
        NSColor *ink = monochrome
            ? [NSColor.labelColor colorWithAlphaComponent:0.60]
            : status_accent_color(STATUS_DONE);
        const CGFloat r = s * 0.23;
        [ink setFill];
        CGContextFillEllipseInRect(ctx, CGRectMake(cx - r, cy - r, r * 2.0, r * 2.0));
        break;
    }

    case STATUS_ERROR: {
        NSColor *ink = monochrome
            ? [NSColor.labelColor colorWithAlphaComponent:0.86]
            : status_accent_color(STATUS_ERROR);
        const CGFloat lw = MAX(1.3, s * 0.13);
        [ink setStroke];
        [ink setFill];
        CGContextSetLineWidth(ctx, lw);

        /* Compact rounded outline triangle + exclamation */
        const CGFloat topY = cy - ydir * (s * 0.36);
        const CGFloat botY = cy + ydir * (s * 0.34);
        const CGFloat halfW = s * 0.40;
        CGContextMoveToPoint(ctx, cx, topY);
        CGContextAddLineToPoint(ctx, cx + halfW, botY);
        CGContextAddLineToPoint(ctx, cx - halfW, botY);
        CGContextClosePath(ctx);
        CGContextStrokePath(ctx);

        CGContextSetLineWidth(ctx, MAX(1.2, s * 0.12));
        CGContextMoveToPoint(ctx, cx, cy - ydir * (s * 0.12));
        CGContextAddLineToPoint(ctx, cx, cy + ydir * (s * 0.06));
        CGContextStrokePath(ctx);

        const CGFloat dr = MAX(0.75, s * 0.075);
        const CGFloat dotY = cy + ydir * (s * 0.20);
        CGContextFillEllipseInRect(ctx, CGRectMake(cx - dr, dotY - dr, dr * 2.0, dr * 2.0));
        break;
    }

    case STATUS_BLOCKED: {
        NSColor *ink = monochrome
            ? [NSColor.labelColor colorWithAlphaComponent:0.82]
            : NSColor.controlAccentColor;
        const CGFloat r = s * 0.23;
        [ink setFill];
        CGContextFillEllipseInRect(ctx, CGRectMake(cx - r, cy - r, r * 2.0, r * 2.0));
        break;
    }

    case STATUS_WORKING: {
        if (progress < 0) {
            /* Indeterminate activity: dotted circle (matching ◌ in tabs.m) so a
             * static badge never reads as a frozen percentage. */
            [[NSColor.labelColor colorWithAlphaComponent:0.68] setFill];
            const CGFloat r = s * 0.32;
            const CGFloat dr = MAX(0.62, s * 0.06);
            const int dots = 8;
            for (int i = 0; i < dots; i++) {
                const CGFloat a = (CGFloat)(2.0 * M_PI * i / dots);
                const CGFloat dx = cx + cos(a) * r;
                const CGFloat dy = cy + sin(a) * r;
                CGContextFillEllipseInRect(ctx, CGRectMake(dx - dr, dy - dr, dr * 2.0, dr * 2.0));
            }
            break;
        }

        const CGFloat lw = MAX(1.25, s * 0.135);
        const CGFloat r = s * 0.38 - lw * 0.5;
        CGContextSetLineWidth(ctx, lw);
        [[NSColor.labelColor colorWithAlphaComponent:0.20] setStroke];
        CGContextAddArc(ctx, cx, cy, r, 0, (CGFloat)(2.0 * M_PI), 0);
        CGContextStrokePath(ctx);

        [[NSColor.labelColor colorWithAlphaComponent:0.74] setStroke];
        const CGFloat frac = MAX(0.08, MIN((CGFloat)progress / 100.0, 1.0));
        if (flipped) {
            const CGFloat start = (CGFloat)(-M_PI_2);
            CGContextAddArc(ctx, cx, cy, r, start, start + (CGFloat)(2.0 * M_PI) * frac, 0);
        } else {
            const CGFloat start = (CGFloat)(M_PI_2);
            CGContextAddArc(ctx, cx, cy, r, start, start - (CGFloat)(2.0 * M_PI) * frac, 1);
        }
        CGContextStrokePath(ctx);
        break;
    }

    case STATUS_IDLE:
    case STATUS_NONE:
    default:
        break;
    }

    CGContextRestoreGState(ctx);
}

BOOL
status_update_working_layers(NSView *view,
                             CAShapeLayer *trackLayer,
                             CAShapeLayer *arcLayer,
                             CGRect badgeRect,
                             int state,
                             int progress,
                             BOOL visible)
{
    const CGFloat s = MIN(CGRectGetWidth(badgeRect), CGRectGetHeight(badgeRect));
    const BOOL active = (enum status_state)state == STATUS_WORKING &&
        visible &&
        !view.hidden &&
        view.window != nil &&
        view.layer != nil &&
        s > 0 &&
        !NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion;

    if (!active) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        trackLayer.hidden = YES;
        arcLayer.hidden = YES;
        [arcLayer removeAnimationForKey:@"spin"];
        [arcLayer removeAnimationForKey:@"pulse"];
        [CATransaction commit];
        return NO;
    }

    if (trackLayer.superlayer != view.layer)
        [view.layer addSublayer:trackLayer];
    if (arcLayer.superlayer != view.layer)
        [view.layer addSublayer:arcLayer];

    const CGFloat scale = view.window.backingScaleFactor > 0
        ? view.window.backingScaleFactor : 2.0;
    const CGFloat lw = MAX(1.25, s * 0.135);
    const CGFloat r = s * 0.38 - lw * 0.5;
    const CGFloat c = s * 0.5;
    const CGPoint pos = CGPointMake(CGRectGetMidX(badgeRect), CGRectGetMidY(badgeRect));

    __block CGColorRef trackColor = NULL;
    __block CGColorRef arcColor = NULL;
    [view.effectiveAppearance performAsCurrentDrawingAppearance:^{
        trackColor = CGColorRetain([NSColor.labelColor colorWithAlphaComponent:0.20].CGColor);
        arcColor = CGColorRetain([NSColor.labelColor colorWithAlphaComponent:0.78].CGColor);
    }];

    const BOOL indeterminate = (progress < 0);
    const CGFloat frac = indeterminate
        ? 0.28 : MAX(0.08, MIN((CGFloat)progress / 100.0, 1.0));
    const CGFloat start = (CGFloat)(-M_PI_2);

    CGMutablePathRef trackPath = CGPathCreateMutable();
    CGPathAddArc(trackPath, NULL, c, c, r, 0, (CGFloat)(2.0 * M_PI), false);

    CGMutablePathRef arcPath = CGPathCreateMutable();
    CGPathAddArc(arcPath, NULL, c, c, r, start, start + (CGFloat)(2.0 * M_PI) * frac, false);

    [CATransaction begin];
    [CATransaction setDisableActions:YES];

    trackLayer.contentsScale = scale;
    trackLayer.bounds = CGRectMake(0, 0, s, s);
    trackLayer.position = pos;
    trackLayer.lineWidth = lw;
    trackLayer.strokeColor = trackColor;
    trackLayer.path = trackPath;
    trackLayer.hidden = NO;

    arcLayer.contentsScale = scale;
    arcLayer.bounds = CGRectMake(0, 0, s, s);
    arcLayer.position = pos;
    arcLayer.lineWidth = lw;
    arcLayer.strokeColor = arcColor;
    arcLayer.path = arcPath;
    arcLayer.hidden = NO;

    [CATransaction commit];

    CGPathRelease(trackPath);
    CGPathRelease(arcPath);
    CGColorRelease(trackColor);
    CGColorRelease(arcColor);

    if (indeterminate) {
        if ([arcLayer animationForKey:@"spin"] == nil) {
            CABasicAnimation *spin = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
            spin.fromValue = @0.0;
            spin.toValue = @(2.0 * M_PI);
            spin.duration = 1.05;
            spin.repeatCount = HUGE_VALF;
            spin.removedOnCompletion = NO;
            [arcLayer addAnimation:spin forKey:@"spin"];
        }
    } else {
        [arcLayer removeAnimationForKey:@"spin"];
    }

    if ([arcLayer animationForKey:@"pulse"] == nil) {
        CABasicAnimation *pulse = [CABasicAnimation animationWithKeyPath:@"opacity"];
        pulse.fromValue = @0.95;
        pulse.toValue = @0.48;
        pulse.duration = 1.35;
        pulse.autoreverses = YES;
        pulse.repeatCount = HUGE_VALF;
        pulse.removedOnCompletion = NO;
        pulse.timingFunction = [CAMediaTimingFunction
            functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        [arcLayer addAnimation:pulse forKey:@"pulse"];
    }

    return YES;
}
