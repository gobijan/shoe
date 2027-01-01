#import "picker.h"
#import "app.h"
#import "split-view.h"

#import <Carbon/Carbon.h>
#import <QuartzCore/QuartzCore.h>

#include "terminal.h"

#define PAD 8.0
#define ITEM_RADIUS 14.0
#define SEARCH_HEIGHT 34.0
#define LIST_GAP 6.0
#define SEPARATOR_HEIGHT 13.0

@interface FootPickerRowView ()
@property (nonatomic) BOOL hovered;
@end

@interface FootPickerContentView : NSVisualEffectView
- (instancetype)initWithCornerRadius:(CGFloat)radius;
@end

@implementation FootPickerContentView

- (instancetype)initWithCornerRadius:(CGFloat)radius
{
    self = [super initWithFrame:NSZeroRect];
    if (self == nil)
        return nil;

    self.material = NSVisualEffectMaterialUnderWindowBackground;
    self.state = NSVisualEffectStateActive;
    self.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    self.wantsLayer = YES;
    self.layer.cornerRadius = radius;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.layer.masksToBounds = YES;
    self.layer.borderWidth = 0.5;
    [self refreshChrome];
    return self;
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    [self refreshChrome];
}

- (void)refreshChrome
{
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        NSAppearanceName match = [self.effectiveAppearance
            bestMatchFromAppearancesWithNames:@[NSAppearanceNameDarkAqua, NSAppearanceNameAqua]];
        const BOOL dark = [match isEqualToString:NSAppearanceNameDarkAqua];
        self.layer.borderColor = (dark
            ? [NSColor.whiteColor colorWithAlphaComponent:0.12]
            : [NSColor.blackColor colorWithAlphaComponent:0.10]).CGColor;
    }];
}

@end

@implementation FootPopoverHostView {
    CALayer *_shadowLayer;
    CGFloat _cornerRadius;
    FootPickerContentView *_surface;
}

- (instancetype)initWithCornerRadius:(CGFloat)radius
{
    self = [super initWithFrame:NSZeroRect];
    if (self == nil)
        return nil;

    _cornerRadius = radius;
    self.wantsLayer = YES;
    self.layer.masksToBounds = NO;

    _shadowLayer = [CALayer layer];
    _shadowLayer.zPosition = -1;
    _shadowLayer.masksToBounds = NO;
    _shadowLayer.shadowColor = NSColor.blackColor.CGColor;
    _shadowLayer.shadowRadius = 12.0;
    _shadowLayer.shadowOffset = CGSizeMake(0.0, -4.0);
    [self.layer addSublayer:_shadowLayer];

    _surface = [[FootPickerContentView alloc] initWithCornerRadius:radius];
    _surface.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_surface];

    [NSLayoutConstraint activateConstraints:@[
        [_surface.topAnchor constraintEqualToAnchor:self.topAnchor constant:FOOT_POPOVER_SHADOW_PAD],
        [_surface.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-FOOT_POPOVER_SHADOW_PAD],
        [_surface.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:FOOT_POPOVER_SHADOW_PAD],
        [_surface.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-FOOT_POPOVER_SHADOW_PAD],
    ]];

    [self refreshShadow];
    return self;
}

- (NSVisualEffectView *)surface
{
    return _surface;
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    [self refreshShadow];
}

- (void)refreshShadow
{
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        NSAppearanceName match = [self.effectiveAppearance
            bestMatchFromAppearancesWithNames:@[NSAppearanceNameDarkAqua, NSAppearanceNameAqua]];
        const BOOL dark = [match isEqualToString:NSAppearanceNameDarkAqua];
        _shadowLayer.shadowOpacity = dark ? 0.28f : 0.16f;
    }];
}

- (void)layout
{
    [super layout];
    const NSRect sf = _surface.frame;
    const NSRect sb = _surface.bounds;
    const CGFloat r = MIN(_cornerRadius, MIN(NSWidth(sb), NSHeight(sb)) * 0.5);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _shadowLayer.frame = sf;
    if (NSWidth(sb) > 0 && NSHeight(sb) > 0) {
        CGPathRef path = CGPathCreateWithRoundedRect(sb, r, r, NULL);
        _shadowLayer.shadowPath = path;
        CGPathRelease(path);
    } else {
        _shadowLayer.shadowPath = NULL;
    }
    [CATransaction commit];
}

- (void)mouseDown:(NSEvent *)event
{
    const NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    if (!NSPointInRect(p, _surface.frame) && self.onOutsideClick != nil) {
        self.onOutsideClick();
        return;
    }
    [super mouseDown:event];
}

@end

@interface FootPickerSearchBox : NSView
@property (nonatomic, weak) NSTextField *field;
@end

@implementation FootPickerSearchBox

- (instancetype)initWithFrame:(NSRect)frame
{
    self = [super initWithFrame:frame];
    if (self == nil)
        return nil;

    self.wantsLayer = YES;
    self.layer.cornerRadius = ITEM_RADIUS;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.layer.masksToBounds = YES;
    self.layer.borderWidth = 0.5;
    [self refreshChrome];
    return self;
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    [self refreshChrome];
}

- (void)refreshChrome
{
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        NSAppearanceName match = [self.effectiveAppearance
            bestMatchFromAppearancesWithNames:@[NSAppearanceNameDarkAqua, NSAppearanceNameAqua]];
        const BOOL dark = [match isEqualToString:NSAppearanceNameDarkAqua];
        self.layer.backgroundColor = (dark
            ? [NSColor.whiteColor colorWithAlphaComponent:0.075]
            : [NSColor.blackColor colorWithAlphaComponent:0.045]).CGColor;
        self.layer.borderColor = (dark
            ? [NSColor.whiteColor colorWithAlphaComponent:0.06]
            : [NSColor.blackColor colorWithAlphaComponent:0.06]).CGColor;
    }];
}

- (void)mouseDown:(NSEvent *)event
{
    if (self.field != nil && self.window != nil)
        [self.window makeFirstResponder:self.field];
    else
        [super mouseDown:event];
}

@end

@interface FootPickerScrollView : NSScrollView
@property (nonatomic) BOOL scrollingEnabled;
@end

@implementation FootPickerScrollView

- (void)scrollWheel:(NSEvent *)event
{
    if (!self.scrollingEnabled)
        return;
    [super scrollWheel:event];
}

@end

@interface FootPickerTableView : NSTableView
@property (nonatomic) NSInteger hoveredRow;
@property (nonatomic, copy) BOOL (^canHoverRow)(NSInteger row);
- (void)clearHover;
@end

@implementation FootPickerTableView {
    NSTrackingArea *_hoverTracking;
}

- (instancetype)initWithFrame:(NSRect)frame
{
    self = [super initWithFrame:frame];
    if (self != nil)
        _hoveredRow = -1;
    return self;
}

- (void)updateTrackingAreas
{
    [super updateTrackingAreas];
    if (_hoverTracking != nil)
        [self removeTrackingArea:_hoverTracking];
    _hoverTracking = [[NSTrackingArea alloc]
        initWithRect:self.bounds
             options:(NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited |
                      NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect)
               owner:self
            userInfo:nil];
    [self addTrackingArea:_hoverTracking];
}

- (void)setHoveredRow:(NSInteger)row
{
    if (_hoveredRow == row)
        return;

    const NSInteger prev = _hoveredRow;
    _hoveredRow = row;

    if (prev >= 0 && prev < self.numberOfRows) {
        NSTableRowView *rv = [self rowViewAtRow:prev makeIfNecessary:NO];
        if ([rv isKindOfClass:[FootPickerRowView class]]) {
            ((FootPickerRowView *)rv).hovered = NO;
            [rv setNeedsDisplay:YES];
        }
    }
    if (row >= 0 && row < self.numberOfRows) {
        NSTableRowView *rv = [self rowViewAtRow:row makeIfNecessary:NO];
        if ([rv isKindOfClass:[FootPickerRowView class]]) {
            ((FootPickerRowView *)rv).hovered = YES;
            [rv setNeedsDisplay:YES];
        }
    }
}

- (void)clearHover
{
    [self setHoveredRow:-1];
}

- (void)updateHoverFromEvent:(NSEvent *)event
{
    const NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    NSInteger row = [self rowAtPoint:pt];
    if (row >= 0 && self.canHoverRow != nil && !self.canHoverRow(row))
        row = -1;
    [self setHoveredRow:row];
}

- (void)mouseEntered:(NSEvent *)event
{
    [self updateHoverFromEvent:event];
}

- (void)mouseMoved:(NSEvent *)event
{
    [self updateHoverFromEvent:event];
}

- (void)mouseExited:(NSEvent *)event
{
    [self clearHover];
}

@end

@interface FootPicker (Navigation)
- (void)selectFirst;
- (void)selectLast;
@end

/*
 * Prefer ASCII/function characters (so QWERTZ/AZERTY/Dvorak layouts match
 * their logical keys), falling back to ANSI keyCode for non-Latin layouts
 * (Cyrillic, Greek, Hebrew, etc.) where charactersIgnoringModifiers is non-ASCII.
 */
static unichar
edit_key(NSEvent *event)
{
    NSString *ch = event.charactersIgnoringModifiers.lowercaseString;
    const unichar c = ch.length > 0 ? [ch characterAtIndex:0] : 0;
    if (c < 0x80 || c >= 0xF700)
        return c;
    switch (event.keyCode) {
    case kVK_ANSI_A: return 'a';
    case kVK_ANSI_X: return 'x';
    case kVK_ANSI_C: return 'c';
    case kVK_ANSI_V: return 'v';
    case kVK_ANSI_Z: return 'z';
    default:         return c;
    }
}

@implementation FootPickerPanel

- (BOOL)canBecomeKeyWindow
{
    return YES;
}

- (BOOL)performKeyEquivalent:(NSEvent *)event
{
    if (self.onKey != nil && self.onKey(event))
        return YES;

    /*
     * Shoe's Edit menu intentionally omits Select All / Cut / Undo (Cmd+Z is
     * Undo Close) for terminals, so handle standard macOS text-field editing
     * shortcuts directly while a picker's search field editor has focus.
     */
    if (event.type == NSEventTypeKeyDown &&
        [self.firstResponder isKindOfClass:[NSTextView class]])
    {
        NSTextView *editor = (NSTextView *)self.firstResponder;
        if (!editor.hasMarkedText) {
            const NSEventModifierFlags mods = event.modifierFlags &
                (NSEventModifierFlagCommand | NSEventModifierFlagShift |
                 NSEventModifierFlagOption | NSEventModifierFlagControl);
            const unichar key = edit_key(event);

            if (mods == NSEventModifierFlagCommand) {
                switch (key) {
                case 'a':
                    [editor selectAll:self];
                    return YES;
                case 'x':
                    [editor cut:self];
                    return YES;
                case 'c':
                    [editor copy:self];
                    return YES;
                case 'v':
                    [editor paste:self];
                    return YES;
                case 'z':
                    /* Always consume Cmd+Z while open so Edit > Undo Close never fires */
                    if (editor.undoManager.canUndo)
                        [editor.undoManager undo];
                    return YES;
                case NSBackspaceCharacter:
                case NSDeleteCharacter:
                    [editor deleteToBeginningOfLine:self];
                    return YES;
                case NSDeleteFunctionKey:
                    [editor deleteToEndOfLine:self];
                    return YES;
                case NSLeftArrowFunctionKey:
                    [editor moveToLeftEndOfLine:self];
                    return YES;
                case NSRightArrowFunctionKey:
                    [editor moveToRightEndOfLine:self];
                    return YES;
                case NSUpArrowFunctionKey:
                    if ([self.delegate isKindOfClass:[FootPicker class]])
                        [(FootPicker *)self.delegate selectFirst];
                    return YES;
                case NSDownArrowFunctionKey:
                    if ([self.delegate isKindOfClass:[FootPicker class]])
                        [(FootPicker *)self.delegate selectLast];
                    return YES;
                default:
                    break;
                }
            } else if (mods == (NSEventModifierFlagCommand | NSEventModifierFlagShift)) {
                switch (key) {
                case 'z':
                    if (editor.undoManager.canRedo)
                        [editor.undoManager redo];
                    return YES;
                case NSLeftArrowFunctionKey:
                    [editor moveToLeftEndOfLineAndModifySelection:self];
                    return YES;
                case NSRightArrowFunctionKey:
                    [editor moveToRightEndOfLineAndModifySelection:self];
                    return YES;
                default:
                    break;
                }
            }
        }
    }

    return [super performKeyEquivalent:event];
}

@end

@implementation FootPickerRowView

- (BOOL)isEmphasized
{
    return NO;
}

- (void)drawBackgroundInRect:(NSRect)dirtyRect
{
    if (self.separator || self.selected || !self.hovered)
        return;

    const NSRect pill = NSInsetRect(self.bounds, PAD, 1.0);
    if (NSIsEmptyRect(pill))
        return;

    const CGFloat r = MIN(ITEM_RADIUS, NSHeight(pill) / 2.0);
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:pill xRadius:r yRadius:r];
    [[NSColor.labelColor colorWithAlphaComponent:0.055] setFill];
    [path fill];
}

- (void)drawSelectionInRect:(NSRect)dirtyRect
{
    if (self.separator || self.selectionHighlightStyle == NSTableViewSelectionHighlightStyleNone)
        return;

    const NSRect pill = NSInsetRect(self.bounds, PAD, 1.0);
    if (NSIsEmptyRect(pill))
        return;

    NSAppearanceName match = [self.effectiveAppearance bestMatchFromAppearancesWithNames:@[
        NSAppearanceNameDarkAqua, NSAppearanceNameAqua]];
    const BOOL dark = [match isEqualToString:NSAppearanceNameDarkAqua];
    const BOOL highContrast = NSWorkspace.sharedWorkspace.accessibilityDisplayShouldIncreaseContrast;

    const CGFloat r = MIN(ITEM_RADIUS, NSHeight(pill) / 2.0);
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:pill xRadius:r yRadius:r];
    [(dark
        ? [NSColor.whiteColor colorWithAlphaComponent:highContrast ? 0.20 : 0.12]
        : [NSColor.blackColor colorWithAlphaComponent:highContrast ? 0.14 : 0.075]) setFill];
    [path fill];

    if (highContrast) {
        const NSRect strokeRect = NSInsetRect(pill, 0.5, 0.5);
        NSBezierPath *border = [NSBezierPath bezierPathWithRoundedRect:strokeRect
                                                               xRadius:MAX(0, r - 0.5)
                                                               yRadius:MAX(0, r - 0.5)];
        border.lineWidth = 1.0;
        [(dark
            ? [NSColor.whiteColor colorWithAlphaComponent:0.36]
            : [NSColor.blackColor colorWithAlphaComponent:0.28]) setStroke];
        [border stroke];
    }
}

static void
draw_tree_branch(CGContextRef ctx, CGFloat x, CGFloat armEnd, CGFloat midY,
                 CGFloat height, BOOL continuesDown)
{
    const CGFloat r = 4.5;
    CGContextMoveToPoint(ctx, x, 0.0);
    if (continuesDown) {
        CGContextAddLineToPoint(ctx, x, height);
        CGContextMoveToPoint(ctx, x, MAX(0.0, midY - r));
    } else {
        CGContextAddLineToPoint(ctx, x, MAX(0.0, midY - r));
    }
    CGContextAddQuadCurveToPoint(ctx, x, midY, MIN(armEnd, x + r), midY);
    CGContextAddLineToPoint(ctx, armEnd, midY);
}

static NSImage *
header_sf_symbol(NSString *name, CGFloat ptSize, NSFontWeight weight, NSColor *tint)
{
    if (name.length == 0)
        return nil;
    NSImage *base = [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil];
    if (base == nil)
        return nil;
    NSImageSymbolConfiguration *sizeCfg = [NSImageSymbolConfiguration
        configurationWithPointSize:ptSize weight:weight];
    NSImageSymbolConfiguration *colorCfg = [NSImageSymbolConfiguration
        configurationWithPaletteColors:@[tint]];
    NSImageSymbolConfiguration *cfg = [sizeCfg configurationByApplyingConfiguration:colorCfg];
    NSImage *configured = [base imageWithSymbolConfiguration:cfg];
    return configured != nil ? configured : base;
}

- (void)drawTreeGuidesInRect:(NSRect)bounds dark:(BOOL)dark
{
    if (self.treeGuides == FootPickerTreeNone)
        return;

    CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    if (ctx == NULL)
        return;

    const CGFloat native = self.window.backingScaleFactor > 0
        ? self.window.backingScaleFactor : 2.0;
    const CGFloat scale = app_backing_scale(native);
    const CGFloat h = NSHeight(bounds);
    const CGFloat wx = floor(22.0 * scale) / scale;
    const CGFloat tx = floor(42.0 * scale) / scale;
    const CGFloat midY = floor(NSMidY(bounds) * scale) / scale;

    CGContextSaveGState(ctx);
    CGContextSetLineWidth(ctx, 1.0);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    if (dark)
        CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 0.16);
    else
        CGContextSetRGBStrokeColor(ctx, 0.0, 0.0, 0.0, 0.14);

    if (self.treeGuides & FootPickerTreeWindowTrunk) {
        CGContextMoveToPoint(ctx, wx, 0.0);
        CGContextAddLineToPoint(ctx, wx, h);
    }
    if (self.treeGuides & FootPickerTreeWindowBranch) {
        draw_tree_branch(ctx, wx, 33.0, midY, h, YES);
    } else if (self.treeGuides & FootPickerTreeWindowLast) {
        draw_tree_branch(ctx, wx, 33.0, midY, h, NO);
    }
    if (self.treeGuides & FootPickerTreeTabBranch) {
        draw_tree_branch(ctx, tx, 53.0, midY, h, YES);
    } else if (self.treeGuides & FootPickerTreeTabLast) {
        draw_tree_branch(ctx, tx, 53.0, midY, h, NO);
    }
    if (self.treeGuides & FootPickerTreeStemDown) {
        if (self.headerKind == FootPickerHeaderWindow) {
            const CGFloat topPad = self.headerTopDivider ? 8.0 : 0.0;
            const CGFloat cy = topPad + (h - topPad) * 0.5;
            const CGFloat startY = ceil((cy + 7.5) * scale) / scale;
            if (startY < h) {
                CGContextMoveToPoint(ctx, wx, startY);
                CGContextAddLineToPoint(ctx, wx, h);
            }
        } else if (self.headerKind == FootPickerHeaderTab) {
            const CGFloat startY = ceil((midY + 6.5) * scale) / scale;
            if (startY < h) {
                CGContextMoveToPoint(ctx, tx, startY);
                CGContextAddLineToPoint(ctx, tx, h);
            }
        }
    }

    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);
}

- (void)drawHeaderInRect:(NSRect)bounds dark:(BOOL)dark
{
    const CGFloat native = self.window.backingScaleFactor > 0
        ? self.window.backingScaleFactor : 2.0;
    const CGFloat scale = app_backing_scale(native);
    const CGFloat px = 1.0 / scale;
    const CGFloat w = NSWidth(bounds);
    const CGFloat h = NSHeight(bounds);

    if (self.headerKind == FootPickerHeaderWindow) {
        const CGFloat topPad = self.headerTopDivider ? 8.0 : 0.0;
        if (self.headerTopDivider) {
            const CGFloat y = floor(3.5 * scale) / scale;
            const CGFloat inset = 14.0;
            if (w > 2.0 * inset) {
                [[NSColor.labelColor colorWithAlphaComponent:0.11] setFill];
                NSRectFillUsingOperation(NSMakeRect(inset, y, w - 2.0 * inset, px),
                                         NSCompositingOperationSourceOver);
            }
        }

        const CGFloat cy = topPad + (h - topPad) * 0.5;
        NSColor *iconTint = self.headerEmphasized
            ? NSColor.controlAccentColor
            : [NSColor.secondaryLabelColor colorWithAlphaComponent:0.80];
        NSImage *sym = header_sf_symbol(self.headerSymbol, 11.5, NSFontWeightMedium, iconTint);
        if (sym != nil) {
            const NSSize sz = sym.size;
            const CGFloat maxDim = 13.0;
            const CGFloat s = (sz.width > maxDim || sz.height > maxDim)
                ? MIN(maxDim / sz.width, maxDim / sz.height) : 1.0;
            const CGFloat dw = sz.width * s;
            const CGFloat dh = sz.height * s;
            [sym drawInRect:NSMakeRect(22.0 - dw * 0.5, cy - dh * 0.5, dw, dh)
                   fromRect:NSZeroRect
                  operation:NSCompositingOperationSourceOver
                   fraction:1.0
             respectFlipped:YES
                      hints:nil];
        }

        NSFont *titleFont = [NSFont systemFontOfSize:11.5 weight:NSFontWeightSemibold];
        NSColor *titleColor = self.headerEmphasized
            ? [NSColor.labelColor colorWithAlphaComponent:0.90]
            : NSColor.secondaryLabelColor;
        NSDictionary *titleAttrs = @{
            NSFontAttributeName: titleFont,
            NSForegroundColorAttributeName: titleColor,
        };
        NSString *title = self.headerTitle != nil ? self.headerTitle : @"";
        const NSSize titleSz = [title sizeWithAttributes:titleAttrs];
        const CGFloat titleX = 34.0;
        const CGFloat titleY = floor((cy - titleSz.height * 0.5) * scale) / scale;
        [title drawAtPoint:NSMakePoint(titleX, titleY) withAttributes:titleAttrs];

        if (self.headerBadge.length > 0) {
            NSColor *lifted = dark
                ? [NSColor.controlAccentColor blendedColorWithFraction:0.35 ofColor:NSColor.whiteColor]
                : nil;
            NSColor *badgeText = lifted != nil ? lifted : NSColor.controlAccentColor;
            NSFont *badgeFont = [NSFont systemFontOfSize:9.5 weight:NSFontWeightSemibold];
            NSDictionary *badgeAttrs = @{
                NSFontAttributeName: badgeFont,
                NSForegroundColorAttributeName: badgeText,
            };
            const NSSize bsz = [self.headerBadge sizeWithAttributes:badgeAttrs];
            const CGFloat pillW = ceil(bsz.width + 11.0);
            const CGFloat pillH = 15.0;
            const NSRect pillR = NSMakeRect(ceil(titleX + titleSz.width + 7.0),
                                            floor((cy - pillH * 0.5) * scale) / scale,
                                            pillW, pillH);
            NSBezierPath *bp = [NSBezierPath bezierPathWithRoundedRect:pillR
                                                               xRadius:pillH * 0.5
                                                               yRadius:pillH * 0.5];
            [[NSColor.controlAccentColor colorWithAlphaComponent:dark ? 0.22 : 0.13] setFill];
            [bp fill];
            [self.headerBadge drawAtPoint:NSMakePoint(NSMinX(pillR) + 5.5,
                                                      floor((cy - bsz.height * 0.5) * scale) / scale)
                           withAttributes:badgeAttrs];
        }

        if (self.headerMeta.length > 0) {
            NSFont *metaFont = [NSFont systemFontOfSize:10.5 weight:NSFontWeightRegular];
            NSDictionary *metaAttrs = @{
                NSFontAttributeName: metaFont,
                NSForegroundColorAttributeName: [NSColor.secondaryLabelColor colorWithAlphaComponent:dark ? 0.78 : 0.80],
            };
            const NSSize msz = [self.headerMeta sizeWithAttributes:metaAttrs];
            const CGFloat mx = w - 16.0 - msz.width;
            const CGFloat my = floor((cy - msz.height * 0.5) * scale) / scale;
            if (mx > titleX + titleSz.width + 12.0)
                [self.headerMeta drawAtPoint:NSMakePoint(mx, my) withAttributes:metaAttrs];
        }
    } else if (self.headerKind == FootPickerHeaderTab) {
        const CGFloat cy = h * 0.5;
        NSColor *iconTint = [NSColor.labelColor colorWithAlphaComponent:dark ? 0.55 : 0.50];
        NSImage *sym = header_sf_symbol(self.headerSymbol, 10.0, NSFontWeightMedium, iconTint);
        if (sym != nil) {
            const NSSize sz = sym.size;
            const CGFloat maxDim = 12.0;
            const CGFloat s = (sz.width > maxDim || sz.height > maxDim)
                ? MIN(maxDim / sz.width, maxDim / sz.height) : 1.0;
            const CGFloat dw = sz.width * s;
            const CGFloat dh = sz.height * s;
            [sym drawInRect:NSMakeRect(42.0 - dw * 0.5, cy - dh * 0.5, dw, dh)
                   fromRect:NSZeroRect
                  operation:NSCompositingOperationSourceOver
                   fraction:1.0
             respectFlipped:YES
                      hints:nil];
        }

        NSFont *titleFont = [NSFont systemFontOfSize:11.0 weight:NSFontWeightMedium];
        NSDictionary *titleAttrs = @{
            NSFontAttributeName: titleFont,
            NSForegroundColorAttributeName: [NSColor.labelColor colorWithAlphaComponent:dark ? 0.70 : 0.66],
        };
        NSString *title = self.headerTitle != nil ? self.headerTitle : @"";
        const NSSize titleSz = [title sizeWithAttributes:titleAttrs];
        const CGFloat titleX = 53.0;
        const CGFloat titleY = floor((cy - titleSz.height * 0.5) * scale) / scale;
        [title drawAtPoint:NSMakePoint(titleX, titleY) withAttributes:titleAttrs];

        if (self.headerMeta.length > 0) {
            NSString *suffix = [@" · " stringByAppendingString:self.headerMeta];
            NSFont *metaFont = [NSFont systemFontOfSize:10.5 weight:NSFontWeightRegular];
            NSDictionary *metaAttrs = @{
                NSFontAttributeName: metaFont,
                NSForegroundColorAttributeName: [NSColor.secondaryLabelColor colorWithAlphaComponent:dark ? 0.75 : 0.78],
            };
            const NSSize msz = [suffix sizeWithAttributes:metaAttrs];
            const CGFloat my = floor((cy - msz.height * 0.5) * scale) / scale;
            [suffix drawAtPoint:NSMakePoint(titleX + titleSz.width, my) withAttributes:metaAttrs];
        }
    }
}

- (void)drawRect:(NSRect)dirtyRect
{
    [super drawRect:dirtyRect];

    NSAppearanceName match = [self.effectiveAppearance
        bestMatchFromAppearancesWithNames:@[NSAppearanceNameDarkAqua, NSAppearanceNameAqua]];
    const BOOL dark = [match isEqualToString:NSAppearanceNameDarkAqua];

    if (self.separator) {
        if (self.headerKind != FootPickerHeaderNone) {
            [self drawTreeGuidesInRect:self.bounds dark:dark];
            [self drawHeaderInRect:self.bounds dark:dark];
            return;
        }
        const CGFloat native = self.window.backingScaleFactor > 0
            ? self.window.backingScaleFactor : 2.0;
        const CGFloat scale = app_backing_scale(native);
        const CGFloat px = 1.0 / scale;
        const CGFloat y = floor(NSMidY(self.bounds) * scale) / scale;
        const CGFloat inset = 16.0;
        const CGFloat width = NSWidth(self.bounds) - 2.0 * inset;
        if (width > 0) {
            [[NSColor.labelColor colorWithAlphaComponent:0.10] setFill];
            NSRectFillUsingOperation(NSMakeRect(inset, y, width, px),
                                     NSCompositingOperationSourceOver);
        }
        return;
    }

    if (self.treeGuides != FootPickerTreeNone)
        [self drawTreeGuidesInRect:self.bounds dark:dark];

    /* Subtle Apple Control Center-style inset hairline between flat rows */
    if (self.showDivider && !self.selected && !self.nextRowSelected && !self.hovered) {
        const CGFloat native = self.window.backingScaleFactor > 0
            ? self.window.backingScaleFactor : 2.0;
        const CGFloat scale = app_backing_scale(native);
        const CGFloat px = 1.0 / scale;
        const CGFloat y = self.isFlipped ? (NSHeight(self.bounds) - px) : 0.0;
        const CGFloat inset = 16.0;
        const CGFloat width = NSWidth(self.bounds) - 2.0 * inset;
        if (width > 0) {
            [[NSColor.labelColor colorWithAlphaComponent:0.10] setFill];
            NSRectFillUsingOperation(NSMakeRect(inset, y, width, px),
                                     NSCompositingOperationSourceOver);
        }
    }

    if (self.treeGuides != FootPickerTreeNone || self.splitPos == FootPickerSplitNone)
        return;

    const CGFloat w = 2.0;
    const CGFloat r = w / 2.0;
    const CGFloat x = 3.0;
    const CGFloat h = NSHeight(self.bounds);
    const CGFloat cap = 6.0;
    CGFloat top = 0.0;
    CGFloat bottom = h;
    BOOL round_top = NO;
    BOOL round_bottom = NO;

    switch (self.splitPos) {
    case FootPickerSplitTop:
        top = cap;
        round_top = YES;
        break;
    case FootPickerSplitMiddle:
        break;
    case FootPickerSplitBottom:
        bottom = h - cap;
        round_bottom = YES;
        break;
    case FootPickerSplitNone:
        return;
    }

    if (bottom <= top)
        return;

    if (!self.isFlipped) {
        const CGFloat orig_top = top;
        top = h - bottom;
        bottom = h - orig_top;
        const BOOL tmp = round_top;
        round_top = round_bottom;
        round_bottom = tmp;
    }

    [NSGraphicsContext saveGraphicsState];
    [NSBezierPath clipRect:self.bounds];

    /* Extend unrounded ends past bounds so clipping makes them seamlessly flat */
    const CGFloat rect_top = round_top ? top : top - r;
    const CGFloat rect_bottom = round_bottom ? bottom : bottom + r;
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:
        NSMakeRect(x, rect_top, w, rect_bottom - rect_top) xRadius:r yRadius:r];

    [[NSColor.secondaryLabelColor colorWithAlphaComponent:0.38] setFill];
    [path fill];
    [NSGraphicsContext restoreGraphicsState];
}

@end

static NSTableCellView *
separator_cell(NSTableView *table)
{
    NSTableCellView *cell = [table makeViewWithIdentifier:@"sep" owner:nil];
    if (cell != nil)
        return cell;

    cell = [[NSTableCellView alloc] init];
    cell.identifier = @"sep";
    [cell setAccessibilityElement:NO];
    return cell;
}

static __weak FootPicker *active_picker;

@interface FootPicker () <NSTableViewDataSource, NSTableViewDelegate,
                          NSTextFieldDelegate, NSWindowDelegate>
@property (nonatomic, weak) id<FootPickerDelegate> delegate;
@property (nonatomic) Class panelClass;
@property (nonatomic) CGFloat preferredWidth;
@property (nonatomic) CGFloat minWidth;
@property (nonatomic) NSUInteger maxRows;
@property (nonatomic) CGFloat defaultRowHeight;

@property (nonatomic, readwrite) FootPickerPanel *panel;
@property (nonatomic) FootPickerSearchBox *searchBox;
@property (nonatomic, readwrite) NSTextField *field;
@property (nonatomic) FootPickerScrollView *scroll;
@property (nonatomic) NSLayoutConstraint *scrollBottom;
@property (nonatomic) NSLayoutConstraint *scrollZeroHeight;
@property (nonatomic, readwrite) NSTableView *table;
@property (nonatomic) FootPickerTableView *pickerTable;
@property (nonatomic) BOOL scrollable;
@property (nonatomic) id sourceCloseObserver;

@property (nonatomic, readwrite) BOOL open;
@property (nonatomic) NSRect anchorFrame;
@property (nonatomic) NSRect visibleBounds;
@property (nonatomic, readwrite, weak) NSWindow *sourceWindow;

@property (nonatomic) BOOL hasDismissEvent;
@property (nonatomic) NSInteger dismissEventNumber;
@property (nonatomic) NSTimeInterval dismissEventTimestamp;
@property (nonatomic) NSTimeInterval dismissTime;
@end

@implementation FootPicker

- (instancetype)initWithDelegate:(id<FootPickerDelegate>)delegate
                      panelClass:(Class)panelClass
                           width:(CGFloat)width
                        minWidth:(CGFloat)minWidth
                         maxRows:(NSUInteger)maxRows
{
    self = [super init];
    if (self == nil)
        return nil;

    _delegate = delegate;
    _panelClass = (panelClass != Nil && [panelClass isSubclassOfClass:[FootPickerPanel class]])
        ? panelClass : [FootPickerPanel class];
    _preferredWidth = width;
    _minWidth = minWidth;
    _maxRows = maxRows;
    _defaultRowHeight = 32;
    return self;
}

- (void)createPanel
{
    if (self.panel != nil)
        return;

    const CGFloat empty_height = PAD + SEARCH_HEIGHT + PAD;
    FootPickerPanel *panel = [[self.panelClass alloc]
        initWithContentRect:NSMakeRect(0, 0,
                                       self.preferredWidth + FOOT_POPOVER_SHADOW_PAD * 2,
                                       empty_height + FOOT_POPOVER_SHADOW_PAD * 2)
                  styleMask:NSWindowStyleMaskBorderless
                    backing:NSBackingStoreBuffered
                      defer:YES];
    panel.releasedWhenClosed = NO;
    panel.hidesOnDeactivate = NO;
    panel.opaque = NO;
    panel.backgroundColor = NSColor.clearColor;
    panel.hasShadow = NO;
    panel.tabbingMode = NSWindowTabbingModeDisallowed;
    panel.movable = NO;
    panel.collectionBehavior = NSWindowCollectionBehaviorFullScreenAuxiliary |
        NSWindowCollectionBehaviorTransient;
    panel.delegate = self;
    if (self.accessibilityTitle.length > 0)
        panel.accessibilityTitle = self.accessibilityTitle;

    __weak FootPicker *weak_self = self;
    panel.onKey = ^BOOL(NSEvent *event) {
        FootPicker *strong = weak_self;
        if (strong == nil || !strong.open)
            return NO;
        id<FootPickerDelegate> d = strong.delegate;
        if ([d respondsToSelector:@selector(picker:handleKeyEquivalent:)])
            return [d picker:strong handleKeyEquivalent:event];
        return NO;
    };
    self.panel = panel;

    FootPopoverHostView *host = [[FootPopoverHostView alloc]
        initWithCornerRadius:FOOT_POPOVER_RADIUS];
    host.onOutsideClick = ^{
        [weak_self close];
    };
    panel.contentView = host;
    NSView *content = host.surface;

    FootPickerSearchBox *searchBox = [[FootPickerSearchBox alloc] init];
    searchBox.translatesAutoresizingMaskIntoConstraints = NO;
    self.searchBox = searchBox;

    NSImageView *searchIcon = [[NSImageView alloc] init];
    NSImage *glass = [NSImage imageWithSystemSymbolName:@"magnifyingglass"
                               accessibilityDescription:nil];
    if (glass != nil) {
        NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration
            configurationWithPointSize:13 weight:NSFontWeightMedium];
        NSImage *configured = [glass imageWithSymbolConfiguration:cfg];
        searchIcon.image = configured != nil ? configured : glass;
    }
    searchIcon.contentTintColor = [NSColor.secondaryLabelColor colorWithAlphaComponent:0.75];
    searchIcon.imageScaling = NSImageScaleProportionallyDown;
    searchIcon.translatesAutoresizingMaskIntoConstraints = NO;
    [searchIcon setAccessibilityElement:NO];
    [searchBox addSubview:searchIcon];

    NSTextField *field = [[NSTextField alloc] init];
    field.font = [NSFont systemFontOfSize:14];
    field.bordered = NO;
    field.drawsBackground = NO;
    field.focusRingType = NSFocusRingTypeNone;
    field.usesSingleLineMode = YES;
    field.cell.scrollable = YES;
    field.cell.wraps = NO;
    field.delegate = self;
    field.translatesAutoresizingMaskIntoConstraints = NO;
    if (self.placeholderString.length > 0)
        field.placeholderString = self.placeholderString;
    if (self.fieldAccessibilityLabel.length > 0)
        field.accessibilityLabel = self.fieldAccessibilityLabel;
    [searchBox addSubview:field];
    searchBox.field = field;
    self.field = field;

    FootPickerTableView *table = [[FootPickerTableView alloc] init];
    table.headerView = nil;
    table.style = NSTableViewStylePlain;
    table.intercellSpacing = NSZeroSize;
    table.rowHeight = self.defaultRowHeight;
    table.backgroundColor = NSColor.clearColor;
    table.allowsEmptySelection = NO;
    table.refusesFirstResponder = YES;  /* Keep keyboard focus in the search field */
    table.selectionHighlightStyle = NSTableViewSelectionHighlightStyleRegular;
    [self.delegate picker:self configureTable:table];
    /* Enforce zero vertical intercell spacing so list height matches row heights exactly */
    table.intercellSpacing = NSMakeSize(table.intercellSpacing.width, 0);
    self.defaultRowHeight = table.rowHeight;
    table.canHoverRow = ^BOOL(NSInteger row) {
        FootPicker *strong = weak_self;
        return strong != nil && ![strong isSeparatorRow:row];
    };
    table.dataSource = self;
    table.delegate = self;
    table.target = self;
    table.action = @selector(clicked:);
    self.pickerTable = table;
    self.table = table;

    FootPickerScrollView *scroll = [[FootPickerScrollView alloc] init];
    scroll.documentView = table;
    scroll.hasVerticalScroller = NO;
    scroll.hasHorizontalScroller = NO;
    scroll.scrollerStyle = NSScrollerStyleOverlay;
    scroll.verticalScrollElasticity = NSScrollElasticityNone;
    scroll.horizontalScrollElasticity = NSScrollElasticityNone;
    scroll.scrollingEnabled = NO;
    scroll.drawsBackground = NO;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    self.scroll = scroll;

    [content addSubview:searchBox];
    [content addSubview:scroll];

    self.scrollBottom = [scroll.bottomAnchor
        constraintEqualToAnchor:content.bottomAnchor constant:-PAD];
    self.scrollZeroHeight = [scroll.heightAnchor constraintEqualToConstant:0];
    scroll.hidden = YES;

    [NSLayoutConstraint activateConstraints:@[
        [searchBox.topAnchor constraintEqualToAnchor:content.topAnchor constant:PAD],
        [searchBox.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:PAD],
        [searchBox.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-PAD],
        [searchBox.heightAnchor constraintEqualToConstant:SEARCH_HEIGHT],

        [searchIcon.leadingAnchor constraintEqualToAnchor:searchBox.leadingAnchor constant:10],
        [searchIcon.centerYAnchor constraintEqualToAnchor:searchBox.centerYAnchor],
        [searchIcon.widthAnchor constraintEqualToConstant:15],
        [searchIcon.heightAnchor constraintEqualToConstant:15],

        [field.leadingAnchor constraintEqualToAnchor:searchIcon.trailingAnchor constant:7],
        [field.trailingAnchor constraintEqualToAnchor:searchBox.trailingAnchor constant:-10],
        [field.centerYAnchor constraintEqualToAnchor:searchBox.centerYAnchor],

        [scroll.topAnchor constraintEqualToAnchor:searchBox.bottomAnchor constant:LIST_GAP],
        [scroll.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        self.scrollZeroHeight,
    ]];
}

- (void)dealloc
{
    if (_sourceCloseObserver != nil)
        [NSNotificationCenter.defaultCenter removeObserver:_sourceCloseObserver];
}

- (void)warmUp
{
    [self createPanel];
    [self.panel.contentView layoutSubtreeIfNeeded];
}

- (void)setAccessibilityTitle:(NSString *)accessibilityTitle
{
    _accessibilityTitle = [accessibilityTitle copy];
    if (self.panel != nil && accessibilityTitle != nil)
        self.panel.accessibilityTitle = accessibilityTitle;
}

- (void)setFieldAccessibilityLabel:(NSString *)fieldAccessibilityLabel
{
    _fieldAccessibilityLabel = [fieldAccessibilityLabel copy];
    if (self.field != nil && fieldAccessibilityLabel != nil)
        self.field.accessibilityLabel = fieldAccessibilityLabel;
}

- (void)setPlaceholderString:(NSString *)placeholderString
{
    _placeholderString = [placeholderString copy];
    if (self.field != nil && placeholderString != nil)
        self.field.placeholderString = placeholderString;
}

- (BOOL)isSeparatorRow:(NSInteger)row
{
    id<FootPickerDelegate> d = self.delegate;
    if ([d respondsToSelector:@selector(picker:isSeparatorRow:)])
        return [d picker:self isSeparatorRow:row];
    return NO;
}

- (CGFloat)heightForRow:(NSInteger)row
{
    id<FootPickerDelegate> d = self.delegate;
    if ([d respondsToSelector:@selector(picker:heightForRow:)])
        return [d picker:self heightForRow:row];
    return [self isSeparatorRow:row] ? SEPARATOR_HEIGHT : self.defaultRowHeight;
}

- (void)layoutPanel
{
    const NSInteger total = [self.delegate numberOfRowsInPicker:self];
    NSUInteger entry_rows = 0;
    CGFloat total_height = 0;
    CGFloat visible_height = 0;
    BOOL capped = NO;

    for (NSInteger r = 0; r < total; r++) {
        const BOOL sep = [self isSeparatorRow:r];
        const CGFloat rh = [self heightForRow:r];
        total_height += rh;
        if (!capped && !sep) {
            entry_rows++;
            visible_height = total_height;
            if (entry_rows >= self.maxRows)
                capped = YES;
        }
    }

    const CGFloat empty_height = PAD + SEARCH_HEIGHT + PAD;
    CGFloat height = entry_rows > 0
        ? PAD + SEARCH_HEIGHT + LIST_GAP + visible_height + PAD
        : empty_height;

    self.scroll.hidden = entry_rows == 0;

    /* Clamp to the active screen's visible frame (borderless panels aren't clamped by AppKit) */
    const NSRect bounds = self.visibleBounds;
    BOOL screen_clamped = NO;
    if (!NSIsEmptyRect(bounds) && height > NSHeight(bounds)) {
        height = NSHeight(bounds);
        screen_clamped = YES;
    }

    const BOOL scrollable = entry_rows > 0 &&
        (total_height > visible_height + 0.5 || screen_clamped);
    self.scrollable = scrollable;
    self.scroll.scrollingEnabled = scrollable;
    self.scroll.hasVerticalScroller = scrollable;
    self.scroll.verticalScrollElasticity = scrollable
        ? NSScrollElasticityAllowed : NSScrollElasticityNone;

    NSRect frame = self.anchorFrame;
    frame.origin.y = NSMaxY(frame) - height;
    frame.size.height = height;

    if (!NSIsEmptyRect(bounds)) {
        if (NSMinX(frame) < NSMinX(bounds))
            frame.origin.x = NSMinX(bounds);
        if (NSMaxX(frame) > NSMaxX(bounds))
            frame.origin.x = NSMaxX(bounds) - NSWidth(frame);
        if (NSMaxY(frame) > NSMaxY(bounds))
            frame.origin.y = NSMaxY(bounds) - NSHeight(frame);
        if (NSMinY(frame) < NSMinY(bounds))
            frame.origin.y = NSMinY(bounds);
    }

    if (entry_rows == 0) {
        self.scrollBottom.active = NO;
        self.scrollZeroHeight.active = YES;
    } else {
        self.scrollZeroHeight.active = NO;
    }

    [self.panel setFrame:NSInsetRect(frame, -FOOT_POPOVER_SHADOW_PAD, -FOOT_POPOVER_SHADOW_PAD)
                 display:YES];

    if (entry_rows > 0)
        self.scrollBottom.active = YES;

    [self.panel.contentView layoutSubtreeIfNeeded];
    if (!scrollable) {
        [self.scroll.contentView scrollToPoint:NSZeroPoint];
        [self.scroll reflectScrolledClipView:self.scroll.contentView];
    }
}

- (void)openOverWindow:(NSWindow *)window
{
    FootPicker *other = active_picker;
    if (other != nil && other != self && other.open)
        [other close];

    if (window == nil) {
        for (NSWindow *w in NSApp.orderedWindows) {
            if (w.isVisible && [w.contentView isKindOfClass:[FootSplitView class]]) {
                window = w.tabGroup.selectedWindow != nil ? w.tabGroup.selectedWindow : w;
                break;
            }
        }
    }

    [self createPanel];
    if (self.sourceCloseObserver != nil) {
        [NSNotificationCenter.defaultCenter removeObserver:self.sourceCloseObserver];
        self.sourceCloseObserver = nil;
    }
    self.sourceWindow = window;
    if (window != nil) {
        __weak FootPicker *weak_self = self;
        self.sourceCloseObserver = [NSNotificationCenter.defaultCenter
            addObserverForName:NSWindowWillCloseNotification
                        object:window
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *n) {
            [weak_self closeRestoringFocus:NO];
        }];
    }

    NSScreen *screen = (window != nil && window.screen != nil)
        ? window.screen : NSScreen.mainScreen;
    const NSRect vis = screen != nil ? screen.visibleFrame : NSZeroRect;
    self.visibleBounds = vis;

    NSRect frame;
    if (window != nil) {
        const NSRect w = window.frame;
        frame.size.width = MAX(MIN(self.preferredWidth, NSWidth(w) - 40), self.minWidth);
        frame.origin.x = round(NSMidX(w) - NSWidth(frame) / 2);
        frame.origin.y = NSMaxY(w) - MIN(80, NSHeight(w) / 4);
    } else {
        frame.size.width = self.preferredWidth;
        frame.origin.x = round(NSMidX(vis) - self.preferredWidth / 2);
        frame.origin.y = NSMaxY(vis) - round(NSHeight(vis) / 5);
    }
    frame.size.height = 0;
    self.anchorFrame = frame;

    /* Sit above both the source window and any visible Quake terminal */
    NSWindowLevel level = window != nil
        ? MAX(window.level, NSNormalWindowLevel) : NSNormalWindowLevel;
    struct terminal *qterm = quake_terminal();
    if (qterm != NULL && qterm->window != NULL && qterm->window->nswindow != NULL) {
        NSWindow *qwin = (__bridge NSWindow *)qterm->window->nswindow;
        if (qwin.isVisible)
            level = MAX(level, qwin.level + 1);
    }
    self.panel.level = level;

    self.open = YES;
    active_picker = self;
    self.hasDismissEvent = NO;
    self.dismissTime = 0;

    /* End any prior edit session and wipe stale undo history before resetting the field */
    [self.panel makeFirstResponder:nil];
    self.field.stringValue = @"";
    [self.panel.undoManager removeAllActions];
    [self.delegate picker:self queryDidChange:@""];
    [self.panel makeKeyAndOrderFront:nil];
    [self.panel makeFirstResponder:self.field];
    [self scheduleAnnouncement];
}

- (void)notifySelection:(NSInteger)row
{
    if (!self.open)
        return;
    id<FootPickerDelegate> d = self.delegate;
    if ([d respondsToSelector:@selector(picker:selectionDidChange:)])
        [d picker:self selectionDidChange:row];
}

- (void)reloadSelectingRow:(NSInteger)targetRow
{
    [self.pickerTable clearHover];
    [self.table reloadData];
    const NSInteger total = [self.delegate numberOfRowsInPicker:self];
    NSInteger sel = -1;
    if (targetRow >= 0 && targetRow < total && ![self isSeparatorRow:targetRow]) {
        sel = targetRow;
    } else {
        for (NSInteger r = 0; r < total; r++) {
            if (![self isSeparatorRow:r]) {
                sel = r;
                break;
            }
        }
    }

    if (sel >= 0) {
        [self.table selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)sel]
                byExtendingSelection:NO];
    }
    [self layoutPanel];
    if (sel >= 0 && self.scrollable) {
        NSInteger visRow = sel;
        while (visRow > 0 && [self isSeparatorRow:visRow - 1])
            visRow--;
        if (visRow < sel)
            [self.table scrollRowToVisible:visRow];
        [self.table scrollRowToVisible:sel];
    }
    [self notifySelection:sel];
}

- (void)clearQuery
{
    NSText *ed = self.field.currentEditor;
    if ([ed isKindOfClass:[NSTextView class]])
        [((NSTextView *)ed).inputContext discardMarkedText];
    [self.panel makeFirstResponder:nil];
    self.field.stringValue = @"";
    [self.panel.undoManager removeAllActions];
    [self.panel makeFirstResponder:self.field];
}

- (void)closeRestoringFocus:(BOOL)restore
{
    if (!self.open)
        return;

    [NSObject cancelPreviousPerformRequestsWithTarget:self
                                             selector:@selector(announceFiltered)
                                               object:nil];
    self.open = NO;
    if (active_picker == self)
        active_picker = nil;
    if (self.sourceCloseObserver != nil) {
        [NSNotificationCenter.defaultCenter removeObserver:self.sourceCloseObserver];
        self.sourceCloseObserver = nil;
    }

    /* Discard any in-progress IME composition and clear undo history cleanly */
    NSText *ed = self.field.currentEditor;
    if ([ed isKindOfClass:[NSTextView class]])
        [((NSTextView *)ed).inputContext discardMarkedText];
    [self.panel makeFirstResponder:nil];
    [self.panel.undoManager removeAllActions];

    /* Clear the table while open == NO BEFORE the delegate releases its backing model */
    [self.pickerTable clearHover];
    [self.table reloadData];
    id<FootPickerDelegate> d = self.delegate;
    if ([d respondsToSelector:@selector(pickerDidClose:)])
        [d pickerDidClose:self];

    const BOOL was_key = self.panel.keyWindow;
    NSWindow *src = self.sourceWindow;
    [self.panel orderOut:nil];
    if (restore && was_key && src != nil && src.isVisible && !src.miniaturized)
        [src makeKeyWindow];
    self.sourceWindow = nil;
}

- (void)close
{
    [self closeRestoringFocus:YES];
}

- (BOOL)dismissedByEvent:(NSEvent *)event
{
    if (event == nil)
        return NO;

    BOOL matched = NO;
    if (self.hasDismissEvent) {
        matched = event.eventNumber == self.dismissEventNumber &&
                  event.timestamp == self.dismissEventTimestamp;
    } else if (self.dismissTime > 0) {
        matched = NSProcessInfo.processInfo.systemUptime - self.dismissTime < 0.08;
    }

    if (matched) {
        self.hasDismissEvent = NO;
        self.dismissTime = 0;
    }
    return matched;
}

- (void)announceWithCount:(BOOL)withCount priority:(NSAccessibilityPriorityLevel)priority
{
    if (!self.open || !NSWorkspace.sharedWorkspace.isVoiceOverEnabled)
        return;
    NSString *msg = [self.delegate picker:self announcementWithCount:withCount];
    if (msg.length > 0)
        accessibility_announce(msg, priority);
}

- (void)announceFiltered
{
    [self announceWithCount:YES priority:NSAccessibilityPriorityMedium];
}

- (void)scheduleAnnouncement
{
    [NSObject cancelPreviousPerformRequestsWithTarget:self
                                             selector:@selector(announceFiltered)
                                               object:nil];
    if (NSWorkspace.sharedWorkspace.isVoiceOverEnabled) {
        [self performSelector:@selector(announceFiltered)
                   withObject:nil
                   afterDelay:0.15];
    }
}

- (void)selectRow:(NSInteger)row
{
    [NSObject cancelPreviousPerformRequestsWithTarget:self
                                             selector:@selector(announceFiltered)
                                               object:nil];
    [self.pickerTable clearHover];
    [self.table selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row]
            byExtendingSelection:NO];
    if (self.scrollable) {
        NSInteger visRow = row;
        while (visRow > 0 && [self isSeparatorRow:visRow - 1])
            visRow--;
        if (visRow < row)
            [self.table scrollRowToVisible:visRow];
        [self.table scrollRowToVisible:row];
    }
    [self announceWithCount:NO priority:NSAccessibilityPriorityHigh];
    [self notifySelection:row];
}

- (void)moveSelectionBy:(NSInteger)delta wrap:(BOOL)wrap
{
    const NSInteger total = [self.delegate numberOfRowsInPicker:self];
    if (total <= 0)
        return;

    NSMutableArray<NSNumber *> *selectable = [NSMutableArray arrayWithCapacity:(NSUInteger)total];
    const NSInteger cur_row = self.table.selectedRow;
    NSInteger cur_pos = -1;
    for (NSInteger r = 0; r < total; r++) {
        if (![self isSeparatorRow:r]) {
            if (r == cur_row)
                cur_pos = (NSInteger)selectable.count;
            [selectable addObject:@(r)];
        }
    }

    const NSInteger count = (NSInteger)selectable.count;
    if (count == 0)
        return;

    NSInteger next_pos;
    if (cur_pos < 0) {
        next_pos = delta >= 0 ? 0 : count - 1;
    } else if (wrap) {
        next_pos = (((cur_pos + delta) % count) + count) % count;
    } else {
        next_pos = MAX(0, MIN(cur_pos + delta, count - 1));
    }

    [self selectRow:selectable[(NSUInteger)next_pos].integerValue];
}

- (void)selectFirst
{
    const NSInteger total = [self.delegate numberOfRowsInPicker:self];
    for (NSInteger r = 0; r < total; r++) {
        if (![self isSeparatorRow:r]) {
            [self selectRow:r];
            return;
        }
    }
}

- (void)selectLast
{
    const NSInteger total = [self.delegate numberOfRowsInPicker:self];
    for (NSInteger r = total - 1; r >= 0; r--) {
        if (![self isSeparatorRow:r]) {
            [self selectRow:r];
            return;
        }
    }
}

- (void)clicked:(id)sender
{
    const NSInteger row = self.table.clickedRow;
    const NSInteger total = [self.delegate numberOfRowsInPicker:self];
    if (row >= 0 && row < total && ![self isSeparatorRow:row])
        [self.delegate picker:self didConfirmRow:row];
}

- (void)controlTextDidChange:(NSNotification *)notification
{
    NSCharacterSet *space = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    NSString *typed = [self.field.stringValue stringByTrimmingCharactersInSet:space];
    [self.delegate picker:self queryDidChange:typed];
    [self scheduleAnnouncement];
}

- (BOOL)control:(NSControl *)control textView:(NSTextView *)view doCommandBySelector:(SEL)selector
{
    if (selector == @selector(moveUp:) || selector == @selector(insertBacktab:)) {
        [self moveSelectionBy:-1 wrap:YES];
    } else if (selector == @selector(moveDown:) || selector == @selector(insertTab:)) {
        [self moveSelectionBy:1 wrap:YES];
    } else if (selector == @selector(scrollPageUp:) || selector == @selector(pageUp:)) {
        [self moveSelectionBy:-(NSInteger)self.maxRows wrap:NO];
    } else if (selector == @selector(scrollPageDown:) || selector == @selector(pageDown:)) {
        [self moveSelectionBy:(NSInteger)self.maxRows wrap:NO];
    } else if (selector == @selector(insertNewline:) ||
               selector == @selector(insertNewlineIgnoringFieldEditor:))
    {
        const NSInteger row = self.table.selectedRow;
        const NSInteger total = [self.delegate numberOfRowsInPicker:self];
        if (row >= 0 && row < total && ![self isSeparatorRow:row])
            [self.delegate picker:self didConfirmRow:row];
    } else if (selector == @selector(cancelOperation:)) {
        [self close];
    } else {
        return NO;
    }
    return YES;
}

- (void)windowDidResignKey:(NSNotification *)notification
{
    if (!self.open)
        return;

    NSEvent *event = NSApp.currentEvent;
    if (event != nil && event.type == NSEventTypeLeftMouseDown) {
        self.dismissEventNumber = event.eventNumber;
        self.dismissEventTimestamp = event.timestamp;
        self.hasDismissEvent = YES;
    } else {
        self.hasDismissEvent = NO;
    }
    self.dismissTime = NSProcessInfo.processInfo.systemUptime;
    [self close];
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)table
{
    if (!self.open)
        return 0;
    return [self.delegate numberOfRowsInPicker:self];
}

- (CGFloat)tableView:(NSTableView *)table heightOfRow:(NSInteger)row
{
    return [self heightForRow:row];
}

- (BOOL)tableView:(NSTableView *)table shouldSelectRow:(NSInteger)row
{
    const NSInteger total = [self.delegate numberOfRowsInPicker:self];
    return row >= 0 && row < total && ![self isSeparatorRow:row];
}

- (NSTableRowView *)tableView:(NSTableView *)table rowViewForRow:(NSInteger)row
{
    FootPickerRowView *view = [table makeViewWithIdentifier:@"row" owner:nil];
    if (view == nil) {
        view = [[FootPickerRowView alloc] init];
        view.identifier = @"row";
    }

    view.headerKind = FootPickerHeaderNone;
    view.headerTitle = nil;
    view.headerMeta = nil;
    view.headerBadge = nil;
    view.headerSymbol = nil;
    view.headerTopDivider = NO;
    view.headerEmphasized = NO;
    view.treeGuides = FootPickerTreeNone;

    id<FootPickerDelegate> d = self.delegate;
    if ([self isSeparatorRow:row]) {
        view.separator = YES;
        view.showDivider = NO;
        view.hovered = NO;
        view.splitPos = FootPickerSplitNone;
        view.selectionHighlightStyle = NSTableViewSelectionHighlightStyleNone;
        view.accessibilityElement = NO;
        view.accessibilityHidden = YES;
    } else {
        const NSInteger total = [self.delegate numberOfRowsInPicker:self];
        view.separator = NO;
        view.showDivider = self.showsRowDividers && (row + 1 < total) && ![self isSeparatorRow:row + 1];
        view.hovered = (row == self.pickerTable.hoveredRow);
        view.splitPos = [d respondsToSelector:@selector(picker:splitPositionForRow:)]
            ? [d picker:self splitPositionForRow:row] : FootPickerSplitNone;
        view.selectionHighlightStyle = NSTableViewSelectionHighlightStyleRegular;
        view.accessibilityElement = YES;
        view.accessibilityHidden = NO;
    }

    if ([d respondsToSelector:@selector(picker:configureRowView:forRow:)])
        [d picker:self configureRowView:view forRow:row];

    [view setNeedsDisplay:YES];
    return view;
}

- (NSView *)tableView:(NSTableView *)table
   viewForTableColumn:(NSTableColumn *)column
                  row:(NSInteger)row
{
    if ([self isSeparatorRow:row])
        return separator_cell(table);
    return [self.delegate picker:self viewForTableColumn:column row:row];
}

@end

bool
picker_is_open(void)
{
    FootPicker *p = active_picker;
    return p != nil && p.open;
}

void
picker_close_active(void)
{
    FootPicker *p = active_picker;
    if (p != nil && p.open)
        [p close];
}

void
picker_warmup_all(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            themes_warmup();
            settings_warmup();
            dispatch_async(dispatch_get_main_queue(), ^{
                if (app_wayland() == NULL)
                    return;
                palette_warmup();
                switcher_warmup();
            });
        });
    });
}
