/*
 * In-process capture driver for macos/site/capture.py.
 *
 * Loaded into a dedicated Shoe instance via DYLD_INSERT_LIBRARIES (never
 * shipped in Shoe itself). Captures true 2x Retina frames of Shoe's own
 * NSWindow + floating panels (FootSwitcherPanel, FootPalettePanel) via
 * AppKit/CoreGraphics without requiring macOS Screen Recording permission
 * or touching the user's running Shoe windows.
 *
 * Protocol: capture.py writes a single command line to $SHOE_CAPTURE_DIR/cmd
 * and waits for $SHOE_CAPTURE_DIR/done (removed before the next command).
 */

#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreImage/CoreImage.h>
#import <CoreText/CoreText.h>
#import <objc/runtime.h>
#include <stdio.h>
#include <stdlib.h>

static NSString *capture_dir;
static NSString *cmd_path;
static NSString *done_path;
static BOOL capturing_panel = NO;

/*
 * NSTableRowView's vibrant selection renders black inside offscreen
 * cacheDisplayInRect: on dark HUD panels (via an internal visual-effect
 * backdrop view in NSTableViewStyleInset). While capturing a floating panel,
 * replace selected row backgrounds with macOS's translucent white inset pill.
 */
static IMP orig_draw_selection;

static void
swizzled_draw_selection(NSTableRowView *self, SEL _cmd, NSRect dirtyRect)
{
    if (!capturing_panel) {
        ((void (*)(id, SEL, NSRect))orig_draw_selection)(self, _cmd, dirtyRect);
        return;
    }

    if (self.selectionHighlightStyle == NSTableViewSelectionHighlightStyleNone)
        return;

    NSRect inset = NSInsetRect(self.bounds, 10, 1);
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:inset xRadius:6 yRadius:6];
    [[NSColor colorWithWhite:1.0 alpha:0.15] setFill];
    [path fill];
}

static void
prepare_table_rows_for_capture(NSView *view, NSMutableArray<NSView *> *hiddenViews)
{
    if ([view isKindOfClass:[NSTableRowView class]]) {
        NSTableRowView *row = (NSTableRowView *)view;
        if (row.selected) {
            for (NSView *sub in row.subviews) {
                if ([sub isKindOfClass:[NSVisualEffectView class]] ||
                    [NSStringFromClass([sub class]) containsString:@"Selection"] ||
                    [NSStringFromClass([sub class]) containsString:@"Background"])
                {
                    if (!sub.hidden) {
                        sub.hidden = YES;
                        [hiddenViews addObject:sub];
                    }
                }
            }
        }
    }
    for (NSView *sub in view.subviews)
        prepare_table_rows_for_capture(sub, hiddenViews);
}

static NSWindow *
main_terminal_window(void)
{
    for (NSWindow *w in NSApp.orderedWindows) {
        if (w.isVisible &&
            [NSStringFromClass([w.contentView class]) isEqualToString:@"FootSplitView"])
        {
            return w.tabGroup.selectedWindow ?: w;
        }
    }
    for (NSWindow *w in NSApp.windows) {
        if (w.isVisible &&
            [NSStringFromClass([w.contentView class]) isEqualToString:@"FootSplitView"])
        {
            return w.tabGroup.selectedWindow ?: w;
        }
    }
    return nil;
}

static NSWindow *
visible_floating_panel(void)
{
    for (NSWindow *w in NSApp.windows) {
        if (!w.isVisible)
            continue;
        NSString *cls = NSStringFromClass([w class]);
        if ([cls isEqualToString:@"FootSwitcherPanel"] ||
            [cls isEqualToString:@"FootPalettePanel"])
        {
            return w;
        }
    }
    return nil;
}

static NSView *
find_subview_of_class(NSView *root, Class cls)
{
    if (root == nil)
        return nil;
    for (NSView *v in root.subviews) {
        if ([v isKindOfClass:cls])
            return v;
        NSView *nested = find_subview_of_class(v, cls);
        if (nested != nil)
            return nested;
    }
    return nil;
}

static NSTextField *
panel_field(NSWindow *panel)
{
    return (NSTextField *)find_subview_of_class(panel.contentView, [NSTextField class]);
}

static NSTableView *
panel_table(NSWindow *panel)
{
    NSScrollView *scroll = (NSScrollView *)find_subview_of_class(panel.contentView, [NSScrollView class]);
    if (scroll != nil && [scroll.documentView isKindOfClass:[NSTableView class]])
        return (NSTableView *)scroll.documentView;
    return nil;
}

static CGPathRef
rounded_rect_path(CGRect r, CGFloat radius)
{
    return CGPathCreateWithRoundedRect(r, radius, radius, NULL);
}

/*
 * Renders `win` (plus any visible floating switcher/palette panel on top,
 * with frosted-glass backdrop blur) into a 2x Retina PNG.
 *
 * When `padded` is YES, adds a 40pt transparent margin and realistic macOS
 * window drop shadow (for standalone README/docs screenshots).
 * When `padded` is NO, writes the exact rounded window bitmap with alpha
 * (for compositing onto the 1080p studio video canvas).
 */
static NSBitmapImageRep *
make_retina_rep(NSSize size, CGFloat scale)
{
    const NSInteger pxW = (NSInteger)llround(size.width * scale);
    const NSInteger pxH = (NSInteger)llround(size.height * scale);
    if (pxW <= 0 || pxH <= 0)
        return nil;

    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:NULL
                      pixelsWide:pxW
                      pixelsHigh:pxH
                   bitsPerSample:8
                 samplesPerPixel:4
                        hasAlpha:YES
                        isPlanar:NO
                  colorSpaceName:NSCalibratedRGBColorSpace
                    bitmapFormat:0
                     bytesPerRow:pxW * 4
                    bitsPerPixel:32];
    rep.size = size;
    return rep;
}

static NSView *
find_view_by_class(NSView *view, NSString *name)
{
    if ([NSStringFromClass([view class]) isEqualToString:name])
        return view;
    for (NSView *sub in view.subviews) {
        NSView *found = find_view_by_class(sub, name);
        if (found != nil)
            return found;
    }
    return nil;
}

static void
collect_views_by_class(NSView *view, NSString *name, NSMutableArray<NSView *> *out)
{
    if ([NSStringFromClass([view class]) isEqualToString:name])
        [out addObject:view];
    for (NSView *sub in view.subviews)
        collect_views_by_class(sub, name, out);
}

static void
capture_window(NSWindow *win, NSString *outPath, BOOL padded)
{
    NSView *tf = win.contentView.superview;
    [tf layoutSubtreeIfNeeded];
    [tf displayIfNeeded];

    const CGFloat scale = 2.0;

    /*
     * When titlebar tabs / Liquid Glass titlebar controls are visible, hide them
     * during offscreen cacheDisplayInRect: and composite crisp 2x versions directly
     * so macOS 26's offscreen NSGlassEffectView / NSBezelStyleGlass artifacts
     * (missing glass pill, inverted track, black button title) never appear.
     */
    NSView *tabTrack = find_view_by_class(tf, @"NSTabBarTrackView");
    BOOL hadTabTrack = (tabTrack != nil && !tabTrack.hidden && !NSIsEmptyRect(tabTrack.bounds));
    if (hadTabTrack)
        tabTrack.hidden = YES;

    NSView *switcherBtn = find_view_by_class(tf, @"FootSwitcherButton");
    BOOL hadSwitcherBtn = (switcherBtn != nil && !switcherBtn.hidden && !NSIsEmptyRect(switcherBtn.bounds));
    if (hadSwitcherBtn)
        switcherBtn.hidden = YES;

    NSView *newTabBtn = hadTabTrack ? find_view_by_class(tf, @"NSTabBarNewTabButton") : nil;
    BOOL hadNewTabBtn = (newTabBtn != nil && !newTabBtn.hidden && !NSIsEmptyRect(newTabBtn.bounds));
    if (hadNewTabBtn)
        newTabBtn.hidden = YES;

    NSBitmapImageRep *winRep = make_retina_rep(tf.bounds.size, scale);
    if (winRep == nil) {
        if (hadTabTrack)
            tabTrack.hidden = NO;
        if (hadSwitcherBtn)
            switcherBtn.hidden = NO;
        if (hadNewTabBtn)
            newTabBtn.hidden = NO;
        fprintf(stderr, "capture-driver: make_retina_rep failed\n");
        return;
    }
    [tf cacheDisplayInRect:tf.bounds toBitmapImageRep:winRep];

    if (hadTabTrack)
        tabTrack.hidden = NO;
    if (hadSwitcherBtn)
        switcherBtn.hidden = NO;
    if (hadNewTabBtn)
        newTabBtn.hidden = NO;

    const CGFloat winW = tf.bounds.size.width;
    const CGFloat winH = tf.bounds.size.height;

    const CGFloat pad = padded ? 40.0 : 0.0;
    const CGFloat canvasW = winW + pad * 2.0;
    const CGFloat canvasH = winH + pad * 2.0;
    const size_t pxW = (size_t)llround(canvasW * scale);
    const size_t pxH = (size_t)llround(canvasH * scale);

    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(
        NULL, pxW, pxH, 8, pxW * 4, cs,
        (CGBitmapInfo)kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGContextScaleCTM(ctx, scale, scale);

    const CGRect winRect = CGRectMake(pad, pad, winW, winH);
    const CGFloat winRadius = 11.0;
    CGPathRef winClip = rounded_rect_path(winRect, winRadius);

    /* Outer window drop shadow (standalone screenshot mode) */
    if (padded) {
        CGContextSaveGState(ctx);
        CGColorRef shadowColor = CGColorCreateSRGB(0.0, 0.0, 0.0, 0.52);
        CGContextSetShadowWithColor(ctx, CGSizeMake(0, -10), 26.0, shadowColor);
        CGColorRelease(shadowColor);
        CGContextSetRGBFillColor(ctx, 0.04, 0.04, 0.04, 1.0);
        CGContextAddPath(ctx, winClip);
        CGContextFillPath(ctx);
        CGContextRestoreGState(ctx);
    }

    /* Draw main window: rounded + rim for standalone screenshots, flush 1:1 edge-to-edge for video */
    CGContextSaveGState(ctx);
    if (padded) {
        CGContextAddPath(ctx, winClip);
        CGContextClip(ctx);
    }
    CGContextDrawImage(ctx, winRect, winRep.CGImage);

    /*
     * Composite clean 2x Switch Terminal glass button (matching macOS 26
     * NSBezelStyleGlass: subtle circular glass when idle, capsule with accent
     * icon and crisp white tabular count when terminals wait/finish/fail).
     */
    if (hadSwitcherBtn && [switcherBtn isKindOfClass:[NSButton class]]) {
        NSButton *btn = (NSButton *)switcherBtn;
        NSRect sr = [btn convertRect:btn.bounds toView:tf];
        CGFloat srY = tf.isFlipped ? (winH - NSMaxY(sr)) : NSMinY(sr);
        const CGRect sRect = CGRectMake(pad + sr.origin.x, pad + srY, sr.size.width, sr.size.height);
        const CGFloat sRad = sRect.size.height * 0.5;
        NSString *badgeText = btn.title.length > 0 ? btn.title : @"";
        const BOOL hasCount = badgeText.length > 0;

        CGPathRef pillPath = rounded_rect_path(sRect, sRad);
        CGContextSaveGState(ctx);
        if (hasCount) {
            CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 0.09);
            CGContextAddPath(ctx, pillPath);
            CGContextFillPath(ctx);
            CGContextSetRGBStrokeColor(ctx, 0.24, 0.58, 1.0, 0.52);
            CGContextSetLineWidth(ctx, 0.75);
        } else {
            CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 0.065);
            CGContextAddPath(ctx, pillPath);
            CGContextFillPath(ctx);
            CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 0.12);
            CGContextSetLineWidth(ctx, 0.5);
        }
        CGPathRef rimPath = rounded_rect_path(CGRectInset(sRect, 0.375, 0.375), sRad - 0.375);
        CGContextAddPath(ctx, rimPath);
        CGContextStrokePath(ctx);
        CGPathRelease(rimPath);
        CGPathRelease(pillPath);

        NSImage *sym = [NSImage imageWithSystemSymbolName:@"square.stack"
                                 accessibilityDescription:nil];
        NSImageSymbolConfiguration *sizeCfg = [NSImageSymbolConfiguration
            configurationWithPointSize:(hasCount ? 12.5 : 13.0)
                                weight:NSFontWeightMedium];
        NSColor *symColor = hasCount
            ? [NSColor colorWithSRGBRed:0.22 green:0.56 blue:1.0 alpha:1.0]
            : [NSColor colorWithWhite:1.0 alpha:0.86];
        NSImageSymbolConfiguration *colorCfg = [NSImageSymbolConfiguration
            configurationWithHierarchicalColor:symColor];
        NSImage *cfgSym = [sym imageWithSymbolConfiguration:
            [sizeCfg configurationByApplyingConfiguration:colorCfg]];
        if (cfgSym == nil)
            cfgSym = sym;

        const CGFloat midY = CGRectGetMidY(sRect);
        const NSSize symSz = cfgSym.size;

        if (hasCount) {
            NSFont *cntFont = [NSFont monospacedDigitSystemFontOfSize:12.5
                                                               weight:NSFontWeightSemibold];
            NSAttributedString *cntAttr = [[NSAttributedString alloc]
                initWithString:badgeText
                    attributes:@{
                        NSFontAttributeName: cntFont,
                        NSForegroundColorAttributeName: [NSColor colorWithWhite:1.0 alpha:0.95],
                    }];
            CTLineRef cntLine = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)cntAttr);
            const CGFloat cntW = (CGFloat)CTLineGetTypographicBounds(cntLine, NULL, NULL, NULL);
            const CGFloat gap = 4.5;
            const CGFloat totalW = symSz.width + gap + cntW;
            const CGFloat startX = round((CGRectGetMidX(sRect) - totalW * 0.5) * scale) / scale;

            NSGraphicsContext *nsCtx = [NSGraphicsContext graphicsContextWithCGContext:ctx flipped:NO];
            [NSGraphicsContext saveGraphicsState];
            [NSGraphicsContext setCurrentContext:nsCtx];
            [[NSAppearance appearanceNamed:NSAppearanceNameDarkAqua] performAsCurrentDrawingAppearance:^{
                CGFloat symY = round((midY - symSz.height * 0.5) * scale) / scale;
                [cfgSym drawInRect:NSMakeRect(startX, symY, symSz.width, symSz.height)
                          fromRect:NSZeroRect
                         operation:NSCompositingOperationSourceOver
                          fraction:1.0
                    respectFlipped:YES
                             hints:nil];
            }];
            [NSGraphicsContext restoreGraphicsState];

            const CGFloat textX = round((startX + symSz.width + gap) * scale) / scale;
            const CGFloat textY = round((midY - cntFont.capHeight * 0.5) * scale) / scale;
            CGContextSetTextMatrix(ctx, CGAffineTransformIdentity);
            CGContextSetTextPosition(ctx, textX, textY);
            CTLineDraw(cntLine, ctx);
            CFRelease(cntLine);
        } else {
            NSGraphicsContext *nsCtx = [NSGraphicsContext graphicsContextWithCGContext:ctx flipped:NO];
            [NSGraphicsContext saveGraphicsState];
            [NSGraphicsContext setCurrentContext:nsCtx];
            [[NSAppearance appearanceNamed:NSAppearanceNameDarkAqua] performAsCurrentDrawingAppearance:^{
                CGFloat symX = round((CGRectGetMidX(sRect) - symSz.width * 0.5) * scale) / scale;
                CGFloat symY = round((midY - symSz.height * 0.5) * scale) / scale;
                [cfgSym drawInRect:NSMakeRect(symX, symY, symSz.width, symSz.height)
                          fromRect:NSZeroRect
                         operation:NSCompositingOperationSourceOver
                          fraction:1.0
                    respectFlipped:YES
                             hints:nil];
            }];
            [NSGraphicsContext restoreGraphicsState];
        }
        CGContextRestoreGState(ctx);
    }

    /*
     * Composite clean 2x titlebar tab bar (pill track, active tab pill, dividers,
     * tab icons & titles centered with CoreText, and FootTabLabel accessories),
     * avoiding macOS 26's offscreen NSGlassEffectView artifacts.
     */
    if (hadTabTrack) {
        NSRect tr = [tabTrack convertRect:tabTrack.bounds toView:tf];
        CGFloat trY = tf.isFlipped ? (winH - NSMaxY(tr)) : NSMinY(tr);
        const CGRect trackRect = CGRectMake(pad + tr.origin.x, pad + trY, tr.size.width, tr.size.height);
        const CGFloat trackR = trackRect.size.height * 0.5;

        /* Track pill backdrop + crisp hairline rim (remains legible on pure black & video) */
        CGPathRef trackPath = rounded_rect_path(trackRect, trackR);
        CGContextSaveGState(ctx);
        CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 0.072);
        CGContextAddPath(ctx, trackPath);
        CGContextFillPath(ctx);
        CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 0.13);
        CGContextSetLineWidth(ctx, 0.75);
        CGPathRef trackRim = rounded_rect_path(CGRectInset(trackRect, 0.375, 0.375), trackR - 0.375);
        CGContextAddPath(ctx, trackRim);
        CGContextStrokePath(ctx);
        CGPathRelease(trackRim);
        CGPathRelease(trackPath);
        CGContextRestoreGState(ctx);

        NSMutableArray<NSView *> *tabButtons = [NSMutableArray array];
        collect_views_by_class(tabTrack, @"NSTabButton", tabButtons);
        [tabButtons sortUsingComparator:^NSComparisonResult(NSView *a, NSView *b) {
            CGFloat ax = [a convertRect:a.bounds toView:tabTrack].origin.x;
            CGFloat bx = [b convertRect:b.bounds toView:tabTrack].origin.x;
            return ax < bx ? NSOrderedAscending : ax > bx ? NSOrderedDescending : NSOrderedSame;
        }];

        NSArray<NSWindow *> *tabs = win.tabbedWindows ?: @[win];
        NSUInteger selIdx = [tabs indexOfObjectIdenticalTo:win];
        if (selIdx == NSNotFound)
            selIdx = 0;

        NSAppearance *darkApp = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        const NSUInteger count = MIN(tabButtons.count, tabs.count);
        for (NSUInteger i = 0; i < count; i++) {
            NSView *btn = tabButtons[i];
            NSWindow *tabWin = tabs[i];
            NSRect br = [btn convertRect:btn.bounds toView:tf];
            CGFloat brY = tf.isFlipped ? (winH - NSMaxY(br)) : NSMinY(br);
            CGRect bRect = CGRectMake(pad + br.origin.x, pad + brY, br.size.width, br.size.height);
            const CGFloat midY = CGRectGetMidY(bRect);

            if (i == selIdx) {
                CGFloat r = bRect.size.height * 0.5;
                CGPathRef pillPath = rounded_rect_path(bRect, r);
                CGContextSaveGState(ctx);
                CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 0.155);
                CGContextAddPath(ctx, pillPath);
                CGContextFillPath(ctx);
                CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 0.18);
                CGContextSetLineWidth(ctx, 0.5);
                CGPathRef pillRim = rounded_rect_path(CGRectInset(bRect, 0.25, 0.25), r - 0.25);
                CGContextAddPath(ctx, pillRim);
                CGContextStrokePath(ctx);
                CGPathRelease(pillRim);
                CGPathRelease(pillPath);
                CGContextRestoreGState(ctx);
            }

            if (i + 1 < count && i != selIdx && (i + 1) != selIdx) {
                CGFloat sepX = floor((CGRectGetMaxX(bRect) + 0.5) * scale) / scale;
                CGFloat sepH = 12.0;
                CGFloat sepY = midY - sepH * 0.5;
                CGContextSaveGState(ctx);
                CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 0.16);
                CGContextFillRect(ctx, CGRectMake(sepX, sepY, 1.0 / scale, sepH));
                CGContextRestoreGState(ctx);
            }

            /* Draw FootTabLabel status + shortcut accessory cleanly on the right */
            CGFloat rightInset = 10.0;
            NSView *acc = tabWin.tab.accessoryView;
            if (acc != nil && !acc.hidden && !NSIsEmptyRect(acc.bounds)) {
                [acc layoutSubtreeIfNeeded];
                NSSize accSz = acc.bounds.size;
                NSBitmapImageRep *accRep = make_retina_rep(accSz, scale);
                if (accRep != nil) {
                    [acc cacheDisplayInRect:acc.bounds toBitmapImageRep:accRep];
                    CGFloat accX = CGRectGetMaxX(bRect) - accSz.width - 10.0;
                    CGFloat accY = round((midY - accSz.height * 0.5) * scale) / scale;
                    CGContextDrawImage(ctx, CGRectMake(accX, accY, accSz.width, accSz.height), accRep.CGImage);
                    rightInset = accSz.width + 16.0;
                }
            }

            /* Extract program icon attachment (if set on NSWindowTab) and plain title */
            NSImage *iconImg = nil;
            NSAttributedString *baseAttr = tabWin.tab.attributedTitle;
            if (baseAttr != nil && baseAttr.length > 0) {
                NSTextAttachment *att = [baseAttr attribute:NSAttachmentAttributeName
                                                    atIndex:0
                                             effectiveRange:NULL];
                if ([att isKindOfClass:[NSTextAttachment class]])
                    iconImg = att.image;
            }
            NSString *title = tabWin.title.length > 0 ? tabWin.title : @"Shoe";

            /* Draw crisp 2x tab icon + title mathematically centered on midY */
            NSFont *font = [NSFont systemFontOfSize:11.5
                                             weight:(i == selIdx) ? NSFontWeightSemibold : NSFontWeightMedium];
            NSColor *color = (i == selIdx)
                ? [NSColor colorWithWhite:1.0 alpha:0.95]
                : [NSColor colorWithWhite:1.0 alpha:0.64];
            NSDictionary *textAttrs = @{
                NSFontAttributeName: font,
                NSForegroundColorAttributeName: color,
            };
            NSAttributedString *titleAttr = [[NSAttributedString alloc]
                initWithString:title attributes:textAttrs];
            CTLineRef fullLine = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)titleAttr);
            const CGFloat fullTextW = (CGFloat)CTLineGetTypographicBounds(fullLine, NULL, NULL, NULL);

            const CGFloat iconSz = (iconImg != nil) ? 13.0 : 0.0;
            const CGFloat iconGap = (iconImg != nil) ? 5.0 : 0.0;
            const CGFloat leftMin = bRect.origin.x + 10.0;
            const CGFloat rightMax = CGRectGetMaxX(bRect) - rightInset;
            const CGFloat availW = MAX(10.0, rightMax - leftMin);
            const CGFloat maxTextW = MAX(4.0, availW - iconSz - iconGap);

            CTLineRef drawLine = fullLine;
            if (fullTextW > maxTextW) {
                NSAttributedString *ellAttr = [[NSAttributedString alloc]
                    initWithString:@"…" attributes:textAttrs];
                CTLineRef ellLine = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)ellAttr);
                CTLineRef trunc = CTLineCreateTruncatedLine(fullLine, maxTextW, kCTLineTruncationEnd, ellLine);
                CFRelease(ellLine);
                if (trunc != NULL)
                    drawLine = trunc;
            }
            const CGFloat drawTextW = (CGFloat)CTLineGetTypographicBounds(drawLine, NULL, NULL, NULL);
            const CGFloat totalW = iconSz + iconGap + drawTextW;

            /* True pill center when it fits cleanly without crowding the right badge */
            CGFloat startX = CGRectGetMidX(bRect) - totalW * 0.5;
            if (startX + totalW > rightMax)
                startX = rightMax - totalW;
            if (startX < leftMin)
                startX = leftMin;
            startX = round(startX * scale) / scale;

            if (iconImg != nil) {
                const CGFloat iconY = round((midY - iconSz * 0.5) * scale) / scale;
                NSGraphicsContext *nsCtx = [NSGraphicsContext graphicsContextWithCGContext:ctx flipped:NO];
                [NSGraphicsContext saveGraphicsState];
                [NSGraphicsContext setCurrentContext:nsCtx];
                [darkApp performAsCurrentDrawingAppearance:^{
                    [iconImg drawInRect:NSMakeRect(startX, iconY, iconSz, iconSz)
                               fromRect:NSZeroRect
                              operation:NSCompositingOperationSourceOver
                               fraction:1.0
                         respectFlipped:YES
                                  hints:nil];
                }];
                [NSGraphicsContext restoreGraphicsState];
            }

            const CGFloat textX = round((startX + iconSz + iconGap) * scale) / scale;
            const CGFloat textBaselineY = round((midY - font.capHeight * 0.5) * scale) / scale;
            CGContextSaveGState(ctx);
            CGContextSetTextMatrix(ctx, CGAffineTransformIdentity);
            CGContextSetTextPosition(ctx, textX, textBaselineY);
            CTLineDraw(drawLine, ctx);
            CGContextRestoreGState(ctx);

            if (drawLine != fullLine)
                CFRelease(drawLine);
            CFRelease(fullLine);
        }

        /* Composite crisp 2x circular Liquid Glass "+" New Tab button */
        if (hadNewTabBtn) {
            NSRect nr = [newTabBtn convertRect:newTabBtn.bounds toView:tf];
            CGFloat nrY = tf.isFlipped ? (winH - NSMaxY(nr)) : NSMinY(nr);
            const CGRect nRect = CGRectMake(pad + nr.origin.x, pad + nrY, nr.size.width, nr.size.height);
            const CGFloat nRad = nRect.size.height * 0.5;
            CGPathRef nPath = rounded_rect_path(nRect, nRad);
            CGContextSaveGState(ctx);
            CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 0.065);
            CGContextAddPath(ctx, nPath);
            CGContextFillPath(ctx);
            CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 0.12);
            CGContextSetLineWidth(ctx, 0.5);
            CGPathRef nRim = rounded_rect_path(CGRectInset(nRect, 0.25, 0.25), nRad - 0.25);
            CGContextAddPath(ctx, nRim);
            CGContextStrokePath(ctx);
            CGPathRelease(nRim);
            CGPathRelease(nPath);

            const CGFloat cx = CGRectGetMidX(nRect);
            const CGFloat cy = CGRectGetMidY(nRect);
            const CGFloat arm = 5.0;
            CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 0.84);
            CGContextSetLineWidth(ctx, 1.35);
            CGContextSetLineCap(ctx, kCGLineCapRound);
            CGContextMoveToPoint(ctx, cx - arm, cy);
            CGContextAddLineToPoint(ctx, cx + arm, cy);
            CGContextMoveToPoint(ctx, cx, cy - arm);
            CGContextAddLineToPoint(ctx, cx, cy + arm);
            CGContextStrokePath(ctx);
            CGContextRestoreGState(ctx);
        }
    }

    if (padded) {
        /* Subtle macOS window hairline rim */
        CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 0.13);
        CGContextSetLineWidth(ctx, 1.0);
        CGPathRef rimPath = rounded_rect_path(CGRectInset(winRect, 0.5, 0.5), winRadius - 0.5);
        CGContextAddPath(ctx, rimPath);
        CGContextStrokePath(ctx);
        CGPathRelease(rimPath);
    }
    CGContextRestoreGState(ctx);
    CGPathRelease(winClip);

    /* Composite visible floating switcher / command palette panel if open */
    NSWindow *panel = visible_floating_panel();
    if (panel != nil) {
        NSRect wf = win.frame;
        NSRect pf = panel.frame;
        NSView *content = panel.contentView;
        NSView *surface = find_subview_of_class(content, [NSVisualEffectView class]);
        if (surface != nil) {
            NSRect sr = [surface convertRect:surface.bounds toView:nil];
            pf = NSMakeRect(pf.origin.x + sr.origin.x,
                            pf.origin.y + sr.origin.y,
                            sr.size.width,
                            sr.size.height);
            content = surface;
        }
        const CGRect panelRect = CGRectMake(
            pad + (pf.origin.x - wf.origin.x),
            pad + (pf.origin.y - wf.origin.y),
            pf.size.width,
            pf.size.height);
        CGFloat panelRadius = content.layer.cornerRadius > 0 ? content.layer.cornerRadius : 22.0;
#if defined(__MAC_26_0)
        if (@available(macOS 26.0, *)) {
            if ([content isKindOfClass:[NSGlassEffectView class]]) {
                NSGlassEffectView *gv = (NSGlassEffectView *)content;
                if (gv.cornerRadius > 0)
                    panelRadius = gv.cornerRadius;
                if (gv.contentView != nil)
                    content = gv.contentView;
            }
        }
#endif
        CGPathRef panelClip = rounded_rect_path(panelRect, panelRadius);

        /* Snapshot underlying canvas so we can blur it for authentic macOS frosted glass */
        CGImageRef behind = CGBitmapContextCreateImage(ctx);
        CIImage *ciBehind = [CIImage imageWithCGImage:behind];
        CGRect cropPx = CGRectMake(
            panelRect.origin.x * scale,
            panelRect.origin.y * scale,
            panelRect.size.width * scale,
            panelRect.size.height * scale);
        CIImage *clamped = [ciBehind imageByClampingToExtent];
        CIFilter *blur = [CIFilter filterWithName:@"CIGaussianBlur"];
        [blur setValue:clamped forKey:kCIInputImageKey];
        [blur setValue:@(18.0 * scale) forKey:kCIInputRadiusKey];
        CIImage *blurred = [blur.outputImage imageByCroppingToRect:cropPx];
        CIContext *ciCtx = [CIContext contextWithOptions:nil];
        CGImageRef blurredCG = [ciCtx createCGImage:blurred fromRect:cropPx];
        CGImageRelease(behind);

        /* Panel floating drop shadow */
        CGContextSaveGState(ctx);
        CGColorRef pShadow = CGColorCreateSRGB(0.0, 0.0, 0.0, 0.62);
        CGContextSetShadowWithColor(ctx, CGSizeMake(0, -12), 28.0, pShadow);
        CGColorRelease(pShadow);
        CGContextSetRGBFillColor(ctx, 0.14, 0.14, 0.16, 1.0);
        CGContextAddPath(ctx, panelClip);
        CGContextFillPath(ctx);
        CGContextRestoreGState(ctx);

        /* Draw frosted glass backdrop + panel subviews clipped to panel rounded rect */
        CGContextSaveGState(ctx);
        CGContextAddPath(ctx, panelClip);
        CGContextClip(ctx);
        if (blurredCG != NULL) {
            CGContextDrawImage(ctx, panelRect, blurredCG);
            CGImageRelease(blurredCG);
        }
        CGContextSetRGBFillColor(ctx, 0.16, 0.16, 0.18, 0.78);
        CGContextFillRect(ctx, panelRect);

        [panel.contentView layoutSubtreeIfNeeded];
        [content layoutSubtreeIfNeeded];
        [content displayIfNeeded];

        capturing_panel = YES;
        NSMutableArray<NSView *> *hiddenViews = [NSMutableArray array];
        prepare_table_rows_for_capture(content, hiddenViews);
        for (NSView *sub in content.subviews) {
            if (sub.hidden || NSIsEmptyRect(sub.bounds))
                continue;
            NSBitmapImageRep *subRep = make_retina_rep(sub.bounds.size, scale);
            if (subRep == nil)
                continue;
            [sub cacheDisplayInRect:sub.bounds toBitmapImageRep:subRep];
            NSRect r = [sub convertRect:sub.bounds toView:content];
            CGFloat y = content.isFlipped ? (content.bounds.size.height - NSMaxY(r)) : NSMinY(r);
            CGRect dst = CGRectMake(
                panelRect.origin.x + r.origin.x,
                panelRect.origin.y + y,
                r.size.width,
                r.size.height);
            CGContextDrawImage(ctx, dst, subRep.CGImage);
        }
        for (NSView *v in hiddenViews)
            v.hidden = NO;
        capturing_panel = NO;

        /* Crisp 1px panel hairline border */
        CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 0.18);
        CGContextSetLineWidth(ctx, 1.0);
        CGPathRef pRim = rounded_rect_path(CGRectInset(panelRect, 0.5, 0.5), panelRadius - 0.5);
        CGContextAddPath(ctx, pRim);
        CGContextStrokePath(ctx);
        CGPathRelease(pRim);
        CGContextRestoreGState(ctx);
        CGPathRelease(panelClip);
    }

    CGImageRef finalImg = CGBitmapContextCreateImage(ctx);
    NSBitmapImageRep *outRep = [[NSBitmapImageRep alloc] initWithCGImage:finalImg];
    NSData *png = [outRep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    NSString *tmpPath = [outPath stringByAppendingString:@".tmp"];
    [png writeToFile:tmpPath atomically:NO];
    rename(tmpPath.fileSystemRepresentation, outPath.fileSystemRepresentation);

    CGImageRelease(finalImg);
    CGContextRelease(ctx);
    CGColorSpaceRelease(cs);
}

static void
mark_done(void)
{
    NSString *tmp = [done_path stringByAppendingString:@".tmp"];
    [@"ok\n" writeToFile:tmp atomically:NO encoding:NSUTF8StringEncoding error:nil];
    rename(tmp.fileSystemRepresentation, done_path.fileSystemRepresentation);
}

static void
run_cmd(NSString *line)
{
    NSWindow *win = main_terminal_window();
    if (win == nil)
        return;

    [[NSFileManager defaultManager] removeItemAtPath:cmd_path error:nil];

    if ([line isEqualToString:@"activate"]) {
        NSApp.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        [NSApp activateIgnoringOtherApps:YES];
        [win makeKeyAndOrderFront:nil];
        mark_done();
        return;
    }

    if ([line hasPrefix:@"frame "]) {
        NSArray<NSString *> *parts = [line componentsSeparatedByString:@" "];
        if (parts.count >= 3) {
            CGFloat w = parts[1].doubleValue;
            CGFloat h = parts[2].doubleValue;
            NSScreen *screen = win.screen ?: NSScreen.mainScreen;
            NSRect vf = screen.visibleFrame;
            NSRect f = NSMakeRect(
                floor(NSMidX(vf) - w / 2.0),
                floor(NSMidY(vf) - h / 2.0),
                w, h);
            [win setFrame:f display:YES animate:NO];
        }
        mark_done();
        return;
    }

    if ([line hasPrefix:@"selectTab "]) {
        NSInteger idx = [line substringFromIndex:10].integerValue;
        NSArray<NSWindow *> *tabs = win.tabbedWindows ?: @[win];
        if (idx >= 0 && idx < (NSInteger)tabs.count) {
            win.tabGroup.selectedWindow = tabs[(NSUInteger)idx];
            [tabs[(NSUInteger)idx] makeKeyAndOrderFront:nil];
        }
        mark_done();
        return;
    }

    if ([line hasPrefix:@"action "]) {
        NSString *selName = [line substringFromIndex:7];
        SEL sel = NSSelectorFromString(selName);
        NSView *splits = win.contentView;
        NSView *pane = nil;
        for (NSView *v in splits.subviews) {
            if ([NSStringFromClass([v class]) isEqualToString:@"FootView"]) {
                pane = v;
                break;
            }
        }
        if (![splits tryToPerform:sel with:nil] &&
            ![pane tryToPerform:sel with:nil] &&
            ![NSApp tryToPerform:sel with:nil])
        {
            fprintf(stderr, "capture-driver: action %s not performed\n", selName.UTF8String);
        }
        mark_done();
        return;
    }

    if ([line isEqualToString:@"switcher"] || [line hasPrefix:@"switcher "]) {
        NSString *query = line.length > 9 ? [line substringFromIndex:9] : @"";
        NSWindow *panel = visible_floating_panel();
        if (panel == nil ||
            ![NSStringFromClass([panel class]) isEqualToString:@"FootSwitcherPanel"])
        {
            [NSApp activateIgnoringOtherApps:YES];
            [win makeKeyAndOrderFront:nil];
            [NSApp tryToPerform:NSSelectorFromString(@"showTerminalSwitcher:") with:nil];
            panel = visible_floating_panel();
        }
        if (panel != nil) {
            NSTextField *field = panel_field(panel);
            if (field != nil) {
                field.stringValue = query;
                [field.delegate controlTextDidChange:
                    [NSNotification notificationWithName:NSControlTextDidChangeNotification
                                                  object:field]];
                /* Place insertion caret at the end of the typed text */
                NSText *editor = field.currentEditor;
                if (editor != nil)
                    editor.selectedRange = NSMakeRange(query.length, 0);
            }
        }
        mark_done();
        return;
    }

    if ([line hasPrefix:@"switcherHighlight "]) {
        NSInteger row = [line substringFromIndex:18].integerValue;
        NSWindow *panel = visible_floating_panel();
        if (panel != nil) {
            NSTableView *table = panel_table(panel);
            if (table != nil && row >= 0 && row < table.numberOfRows) {
                [table selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row]
                   byExtendingSelection:NO];
                [table scrollRowToVisible:row];
            }
        }
        mark_done();
        return;
    }

    if ([line isEqualToString:@"switcherConfirm"]) {
        NSWindow *panel = visible_floating_panel();
        if (panel != nil) {
            NSTextField *field = panel_field(panel);
            if (field != nil) {
                [field.delegate control:field
                               textView:(NSTextView *)field.currentEditor
                    doCommandBySelector:@selector(insertNewline:)];
            }
        }
        mark_done();
        return;
    }

    if ([line isEqualToString:@"panelClose"]) {
        NSWindow *panel = visible_floating_panel();
        if (panel != nil) {
            NSTextField *field = panel_field(panel);
            if (field != nil && field.delegate != nil) {
                [field.delegate control:field
                               textView:(NSTextView *)field.currentEditor
                    doCommandBySelector:@selector(cancelOperation:)];
            } else {
                [panel orderOut:nil];
            }
        }
        [win makeKeyAndOrderFront:nil];
        mark_done();
        return;
    }

    if ([line isEqualToString:@"palette"] || [line hasPrefix:@"palette "]) {
        NSString *query = line.length > 8 ? [line substringFromIndex:8] : @"";
        NSWindow *panel = visible_floating_panel();
        if (panel == nil ||
            ![NSStringFromClass([panel class]) isEqualToString:@"FootPalettePanel"])
        {
            [NSApp activateIgnoringOtherApps:YES];
            [win makeKeyAndOrderFront:nil];
            [NSApp tryToPerform:NSSelectorFromString(@"showCommandPalette:") with:nil];
            panel = visible_floating_panel();
        }
        if (panel != nil) {
            NSTextField *field = panel_field(panel);
            if (field != nil) {
                field.stringValue = query;
                [field.delegate controlTextDidChange:
                    [NSNotification notificationWithName:NSControlTextDidChangeNotification
                                                  object:field]];
                NSText *editor = field.currentEditor;
                if (editor != nil)
                    editor.selectedRange = NSMakeRange(query.length, 0);
            }
        }
        mark_done();
        return;
    }

    if ([line hasPrefix:@"snap "]) {
        capture_window(win, [line substringFromIndex:5], YES);
        mark_done();
        return;
    }

    if ([line hasPrefix:@"snap-tight "]) {
        capture_window(win, [line substringFromIndex:11], NO);
        mark_done();
        return;
    }

    if ([line isEqualToString:@"quit"]) {
        mark_done();
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSApp terminate:nil];
        });
        return;
    }

    fprintf(stderr, "capture-driver: unknown command: %s\n", line.UTF8String);
    mark_done();
}

static void
poll_cmd(void)
{
    NSString *line = [NSString stringWithContentsOfFile:cmd_path
                                               encoding:NSUTF8StringEncoding
                                                  error:nil];
    if (line == nil)
        return;
    line = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (line.length == 0)
        return;
    run_cmd(line);
}

__attribute__((constructor))
static void
init(void)
{
    unsetenv("DYLD_INSERT_LIBRARIES");
    const char *dir = getenv("SHOE_CAPTURE_DIR");
    if (dir == NULL)
        return;

    capture_dir = @(dir);
    cmd_path = [capture_dir stringByAppendingPathComponent:@"cmd"];
    done_path = [capture_dir stringByAppendingPathComponent:@"done"];

    Method m = class_getInstanceMethod([NSTableRowView class], @selector(drawSelectionInRect:));
    if (m != NULL)
        orig_draw_selection = method_setImplementation(m, (IMP)swizzled_draw_selection);

    dispatch_async(dispatch_get_main_queue(), ^{
        NSTimer *timer = [NSTimer timerWithTimeInterval:0.02 repeats:YES block:^(NSTimer *t) {
            (void)t;
            poll_cmd();
        }];
        [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    });
}
