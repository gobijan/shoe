#import "modal.h"

#import <QuartzCore/QuartzCore.h>

BOOL
modal_is_dark(NSAppearance *appearance)
{
    NSAppearance *a = appearance != nil ? appearance : NSApp.effectiveAppearance;
    NSAppearanceName match = [a bestMatchFromAppearancesWithNames:@[
        NSAppearanceNameDarkAqua, NSAppearanceNameAqua]];
    return [match isEqualToString:NSAppearanceNameDarkAqua];
}

static NSColor *
modal_surface_color(void)
{
    static NSColor *c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        c = [NSColor colorWithName:@"shoeModalSurface" dynamicProvider:^NSColor *(NSAppearance *a) {
            return modal_is_dark(a)
                ? [NSColor colorWithSRGBRed:0.067 green:0.067 blue:0.075 alpha:1.0]
                : [NSColor colorWithSRGBRed:0.961 green:0.961 blue:0.961 alpha:1.0];
        }];
    });
    return c;
}

/*
 * Solid Grok-toned surface (#111113 obsidian in dark mode, #f5f5f5 Grok Day
 * in light mode); NSThemeFrame owns window corners, rim, and shadow.
 */
@implementation FootModalSurfaceView

- (instancetype)initWithFrame:(NSRect)frame
{
    self = [super initWithFrame:frame];
    if (self == nil)
        return nil;

    self.wantsLayer = YES;
    [self refreshAppearance];
    return self;
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    [self refreshAppearance];
}

- (void)refreshAppearance
{
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        self.layer.backgroundColor = modal_surface_color().CGColor;
    }];
}

@end

/*
 * Soft warm-cream radial glow (#fbf1c7) + ultra-subtle ambient motes.
 * Particles only emit while the view is in a visible window and Reduce Motion is off.
 */
@implementation FootAmbientBackdrop {
    CAGradientLayer *_glow;
    CAEmitterLayer *_emitter;
    BOOL _animating;
}

+ (CGImageRef)softDotImage
{
    static CGImageRef img;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const int sz = 16;
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef ctx = CGBitmapContextCreate(
            NULL, sz, sz, 8, sz * 4, cs,
            (CGBitmapInfo)(kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big));
        CGFloat comps[] = {
            1.0, 1.0, 1.0, 1.0,
            1.0, 1.0, 1.0, 0.45,
            1.0, 1.0, 1.0, 0.0,
        };
        CGFloat locs[] = {0.0, 0.38, 1.0};
        CGGradientRef g = CGGradientCreateWithColorComponents(cs, comps, locs, 3);
        CGPoint c = CGPointMake(sz * 0.5, sz * 0.5);
        CGContextDrawRadialGradient(ctx, g, c, 0, c, sz * 0.5, 0);
        img = CGBitmapContextCreateImage(ctx);
        CGGradientRelease(g);
        CGContextRelease(ctx);
        CGColorSpaceRelease(cs);
    });
    return img;
}

- (instancetype)initWithFrame:(NSRect)frame
{
    self = [super initWithFrame:frame];
    if (self == nil)
        return nil;

    self.wantsLayer = YES;
    self.layer.masksToBounds = YES;
    _particlesEnabled = YES;

    _glow = [CAGradientLayer layer];
    _glow.type = kCAGradientLayerRadial;
    _glow.startPoint = CGPointMake(0.5, 0.62);
    _glow.endPoint = CGPointMake(1.05, 0.02);
    [self.layer addSublayer:_glow];

    [self refreshAppearance];
    return self;
}

- (NSView *)hitTest:(NSPoint)point
{
    return nil;
}

- (void)layout
{
    [super layout];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _glow.frame = self.bounds;
    if (_emitter != nil) {
        _emitter.frame = self.bounds;
        _emitter.emitterPosition = CGPointMake(NSWidth(self.bounds) * 0.5,
                                               NSHeight(self.bounds) * 0.52);
        _emitter.emitterSize = CGSizeMake(NSWidth(self.bounds) * 0.86,
                                          NSHeight(self.bounds) * 0.78);
    }
    [CATransaction commit];
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    [self refreshAppearance];
}

- (void)viewDidMoveToWindow
{
    [super viewDidMoveToWindow];
    if (self.window == nil)
        [self stopAnimating];
}

- (void)refreshAppearance
{
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        const BOOL dark = modal_is_dark(self.effectiveAppearance);
        if (dark) {
            _glow.colors = @[
                (__bridge id)[NSColor colorWithSRGBRed:0.984 green:0.945 blue:0.780 alpha:0.065].CGColor,
                (__bridge id)[NSColor colorWithSRGBRed:0.984 green:0.945 blue:0.780 alpha:0.020].CGColor,
                (__bridge id)[NSColor colorWithSRGBRed:0.984 green:0.945 blue:0.780 alpha:0.0].CGColor,
            ];
        } else {
            _glow.colors = @[
                (__bridge id)[NSColor colorWithSRGBRed:0.65 green:0.60 blue:0.48 alpha:0.070].CGColor,
                (__bridge id)[NSColor colorWithSRGBRed:0.65 green:0.60 blue:0.48 alpha:0.020].CGColor,
                (__bridge id)[NSColor colorWithSRGBRed:0.65 green:0.60 blue:0.48 alpha:0.0].CGColor,
            ];
        }
        _glow.locations = @[@0.0, @0.48, @1.0];

        if (_emitter != nil)
            [self configureEmitterCells:dark];
    }];
}

- (void)configureEmitterCells:(BOOL)dark
{
    CAEmitterCell *cell = [CAEmitterCell emitterCell];
    cell.contents = (__bridge id)[FootAmbientBackdrop softDotImage];
    cell.birthRate = 2.6;
    cell.lifetime = 6.5;
    cell.lifetimeRange = 2.5;
    cell.velocity = 7.0;
    cell.velocityRange = 4.0;
    cell.emissionLongitude = (CGFloat)M_PI_2;
    cell.emissionRange = (CGFloat)M_PI;
    cell.scale = 0.20;
    cell.scaleRange = 0.14;
    cell.alphaSpeed = -0.045;
    cell.alphaRange = 0.16;
    cell.color = (dark
        ? [NSColor colorWithSRGBRed:0.984 green:0.945 blue:0.780 alpha:0.30]
        : [NSColor colorWithSRGBRed:0.20 green:0.18 blue:0.14 alpha:0.16]).CGColor;
    _emitter.emitterCells = @[cell];
}

- (void)startAnimating
{
    if (_animating || !self.particlesEnabled)
        return;
    if (NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion)
        return;

    _animating = YES;
    if (_emitter == nil) {
        _emitter = [CAEmitterLayer layer];
        _emitter.emitterShape = kCAEmitterLayerRectangle;
        _emitter.emitterMode = kCAEmitterLayerSurface;
        _emitter.renderMode = kCAEmitterLayerUnordered;
        [self.layer addSublayer:_emitter];
        [self configureEmitterCells:modal_is_dark(self.effectiveAppearance)];
    }
    _emitter.frame = self.bounds;
    _emitter.emitterPosition = CGPointMake(NSWidth(self.bounds) * 0.5,
                                           NSHeight(self.bounds) * 0.52);
    _emitter.emitterSize = CGSizeMake(MAX(10, NSWidth(self.bounds) * 0.86),
                                      MAX(10, NSHeight(self.bounds) * 0.78));
    _emitter.birthRate = 1.0;
    _emitter.hidden = NO;
}

- (void)stopAnimating
{
    _animating = NO;
    if (_emitter != nil) {
        _emitter.birthRate = 0.0;
        _emitter.hidden = YES;
    }
}

@end

/*
 * Tactile monochrome NSButton matching Shoe's website and picker aesthetics.
 * Stays a genuine NSButton so VoiceOver, keyEquivalent, and smoke-driver work natively.
 */
@implementation FootModalButton {
    NSTrackingArea *_tracking;
    BOOL _hovered;
}

+ (instancetype)buttonWithTitle:(NSString *)title
                          style:(FootModalButtonStyle)style
                         target:(id)target
                         action:(SEL)action
{
    FootModalButton *btn = [[FootModalButton alloc] initWithFrame:NSZeroRect];
    btn.buttonStyle = style;
    btn.title = title != nil ? title : @"";
    btn.target = target;
    btn.action = action;
    btn.bordered = NO;
    btn.wantsLayer = YES;
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    btn.focusRingType = NSFocusRingTypeDefault;
    [btn setButtonType:NSButtonTypeMomentaryChange];

    if (style != FootModalButtonGhost) {
        btn.layer.cornerRadius = FOOT_MODAL_BUTTON_RADIUS;
        btn.layer.cornerCurve = kCACornerCurveContinuous;
        btn.layer.masksToBounds = YES;
        [btn.heightAnchor constraintEqualToConstant:36.0].active = YES;
        [btn setContentHuggingPriority:NSLayoutPriorityDefaultLow
                        forOrientation:NSLayoutConstraintOrientationHorizontal];
    } else {
        [btn.heightAnchor constraintGreaterThanOrEqualToConstant:22.0].active = YES;
    }

    [btn refreshAppearance];
    return btn;
}

- (void)setTitle:(NSString *)title
{
    [super setTitle:title];
    [self refreshAppearance];
}

- (void)setEnabled:(BOOL)enabled
{
    [super setEnabled:enabled];
    [self refreshAppearance];
}

- (void)setButtonStyle:(FootModalButtonStyle)buttonStyle
{
    _buttonStyle = buttonStyle;
    [self refreshAppearance];
}

- (void)updateTrackingAreas
{
    [super updateTrackingAreas];
    if (_tracking != nil)
        [self removeTrackingArea:_tracking];
    _tracking = [[NSTrackingArea alloc]
        initWithRect:self.bounds
             options:(NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow |
                      NSTrackingInVisibleRect)
               owner:self
            userInfo:nil];
    [self addTrackingArea:_tracking];
}

- (void)mouseEntered:(NSEvent *)event
{
    _hovered = YES;
    [self refreshAppearance];
}

- (void)mouseExited:(NSEvent *)event
{
    _hovered = NO;
    [self refreshAppearance];
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    [self refreshAppearance];
}

- (NSSize)intrinsicContentSize
{
    NSSize sz = [super intrinsicContentSize];
    if (self.buttonStyle == FootModalButtonGhost)
        return NSMakeSize(ceil(sz.width) + 8.0, MAX(22.0, ceil(sz.height)));
    return NSMakeSize(MAX(96.0, ceil(sz.width) + 28.0), 36.0);
}

- (void)drawFocusRingMask
{
    if (self.buttonStyle == FootModalButtonGhost) {
        NSRectFill(self.bounds);
        return;
    }
    [[NSBezierPath bezierPathWithRoundedRect:self.bounds
                                     xRadius:FOOT_MODAL_BUTTON_RADIUS
                                     yRadius:FOOT_MODAL_BUTTON_RADIUS] fill];
}

- (void)refreshAppearance
{
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        const BOOL dark = modal_is_dark(self.effectiveAppearance);
        const BOOL enabled = self.enabled;
        const BOOL hc = NSWorkspace.sharedWorkspace.accessibilityDisplayShouldIncreaseContrast;

        NSColor *bg = NSColor.clearColor;
        NSColor *border = NSColor.clearColor;
        NSColor *fg = NSColor.labelColor;
        NSFont *font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightMedium];
        CGFloat bw = 0.0;

        switch (self.buttonStyle) {
        case FootModalButtonPrimary:
            font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightSemibold];
            if (dark) {
                bg = [NSColor colorWithSRGBRed:0.96 green:0.96 blue:0.955
                                         alpha:_hovered && enabled ? 0.90 : 1.0];
                fg = [NSColor colorWithSRGBRed:0.04 green:0.04 blue:0.045 alpha:1.0];
            } else {
                bg = [NSColor colorWithSRGBRed:0.05 green:0.05 blue:0.055
                                         alpha:_hovered && enabled ? 0.86 : 1.0];
                fg = NSColor.whiteColor;
            }
            if (!enabled)
                bg = [bg colorWithAlphaComponent:0.40];
            break;

        case FootModalButtonSecondary:
            bw = hc ? 1.0 : 0.5;
            if (dark) {
                bg = _hovered && enabled
                    ? [NSColor colorWithSRGBRed:0.173 green:0.173 blue:0.200 alpha:1.0]
                    : [NSColor colorWithSRGBRed:0.137 green:0.137 blue:0.157 alpha:1.0];
                border = [NSColor.whiteColor colorWithAlphaComponent:hc ? 0.30 : 0.10];
            } else {
                bg = _hovered && enabled
                    ? [NSColor colorWithSRGBRed:0.937 green:0.937 blue:0.949 alpha:1.0]
                    : [NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:1.0];
                border = [NSColor.blackColor colorWithAlphaComponent:hc ? 0.26 : 0.10];
            }
            fg = enabled ? NSColor.labelColor : NSColor.tertiaryLabelColor;
            break;

        case FootModalButtonGhost:
            font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
            fg = !enabled ? NSColor.tertiaryLabelColor
                : (_hovered ? NSColor.labelColor : NSColor.secondaryLabelColor);
            break;
        }

        self.layer.backgroundColor = bg.CGColor;
        self.layer.borderWidth = bw;
        self.layer.borderColor = border.CGColor;

        NSMutableParagraphStyle *para = [[NSMutableParagraphStyle alloc] init];
        para.alignment = NSTextAlignmentCenter;
        para.lineBreakMode = NSLineBreakByTruncatingTail;
        self.attributedTitle = [[NSAttributedString alloc]
            initWithString:self.title != nil ? self.title : @""
                attributes:@{
                    NSFontAttributeName: font,
                    NSForegroundColorAttributeName: fg,
                    NSParagraphStyleAttributeName: para,
                }];
    }];
}

@end

@implementation FootModalCardView

- (instancetype)initWithFrame:(NSRect)frame
{
    self = [super initWithFrame:frame];
    if (self == nil)
        return nil;

    self.wantsLayer = YES;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.layer.cornerRadius = FOOT_MODAL_CARD_RADIUS;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.layer.masksToBounds = YES;
    self.layer.borderWidth = 0.5;
    [self refreshAppearance];
    return self;
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    [self refreshAppearance];
}

- (void)refreshAppearance
{
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        const BOOL dark = modal_is_dark(self.effectiveAppearance);
        const BOOL hc = NSWorkspace.sharedWorkspace.accessibilityDisplayShouldIncreaseContrast;
        self.layer.borderWidth = hc ? 1.0 : 0.5;
        self.layer.backgroundColor = (dark
            ? [NSColor colorWithSRGBRed:0.098 green:0.098 blue:0.114 alpha:1.0]
            : [NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:1.0]).CGColor;
        self.layer.borderColor = (dark
            ? [NSColor.whiteColor colorWithAlphaComponent:hc ? 0.24 : 0.085]
            : [NSColor.blackColor colorWithAlphaComponent:hc ? 0.22 : 0.085]).CGColor;
    }];
}

@end

@implementation FootModalPillButton {
    NSTrackingArea *_tracking;
    BOOL _hovered;
}

+ (instancetype)pillWithTitle:(NSString *)title target:(id)target action:(SEL)action
{
    FootModalPillButton *btn = [[FootModalPillButton alloc] initWithFrame:NSZeroRect];
    btn.title = title != nil ? title : @"";
    btn.target = target;
    btn.action = action;
    btn.refusesFirstResponder = (action == nil);
    btn.bordered = NO;
    btn.wantsLayer = YES;
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    btn.layer.cornerRadius = 8.0;
    btn.layer.cornerCurve = kCACornerCurveContinuous;
    btn.layer.borderWidth = 0.5;
    btn.layer.masksToBounds = YES;
    [btn setButtonType:NSButtonTypeMomentaryChange];
    [btn.heightAnchor constraintEqualToConstant:26.0].active = YES;
    [btn refreshAppearance];
    return btn;
}

- (void)setTitle:(NSString *)title
{
    [super setTitle:title];
    [self refreshAppearance];
    [self invalidateIntrinsicContentSize];
}

- (NSSize)intrinsicContentSize
{
    NSSize sz = [super intrinsicContentSize];
    return NSMakeSize(ceil(sz.width) + 20.0, 26.0);
}

- (void)updateTrackingAreas
{
    [super updateTrackingAreas];
    if (_tracking != nil)
        [self removeTrackingArea:_tracking];
    _tracking = [[NSTrackingArea alloc]
        initWithRect:self.bounds
             options:(NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow |
                      NSTrackingInVisibleRect)
               owner:self
            userInfo:nil];
    [self addTrackingArea:_tracking];
}

- (void)mouseEntered:(NSEvent *)event
{
    _hovered = YES;
    [self refreshAppearance];
}

- (void)mouseExited:(NSEvent *)event
{
    _hovered = NO;
    [self refreshAppearance];
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    [self refreshAppearance];
}

- (void)refreshAppearance
{
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        const BOOL dark = modal_is_dark(self.effectiveAppearance);
        const BOOL interactive = (self.action != nil);
        self.layer.backgroundColor = (dark
            ? [NSColor.whiteColor colorWithAlphaComponent:(_hovered && interactive) ? 0.11 : 0.065]
            : [NSColor.blackColor colorWithAlphaComponent:(_hovered && interactive) ? 0.075 : 0.04]).CGColor;
        self.layer.borderColor = (dark
            ? [NSColor.whiteColor colorWithAlphaComponent:(_hovered && interactive) ? 0.18 : 0.10]
            : [NSColor.blackColor colorWithAlphaComponent:(_hovered && interactive) ? 0.16 : 0.085]).CGColor;

        NSMutableParagraphStyle *para = [[NSMutableParagraphStyle alloc] init];
        para.alignment = NSTextAlignmentCenter;
        self.attributedTitle = [[NSAttributedString alloc]
            initWithString:self.title != nil ? self.title : @""
                attributes:@{
                    NSFontAttributeName: [NSFont monospacedSystemFontOfSize:11.5
                                                                     weight:NSFontWeightMedium],
                    NSForegroundColorAttributeName: (_hovered && interactive)
                        ? NSColor.labelColor : NSColor.secondaryLabelColor,
                    NSParagraphStyleAttributeName: para,
                }];
    }];
}

@end

@implementation FootModalPanel {
    BOOL _runningModal;
    CGFloat _fixedWidth;
}

- (instancetype)initWithWidth:(CGFloat)width
{
    self = [super initWithContentRect:NSMakeRect(0, 0, width, 240)
                            styleMask:(NSWindowStyleMaskTitled |
                                       NSWindowStyleMaskClosable |
                                       NSWindowStyleMaskFullSizeContentView)
                              backing:NSBackingStoreBuffered
                                defer:NO];
    if (self == nil)
        return nil;

    _fixedWidth = width;
    self.releasedWhenClosed = NO;
    self.hidesOnDeactivate = NO;
    self.hasShadow = YES;
    self.movableByWindowBackground = YES;
    self.level = NSFloatingWindowLevel;
    self.collectionBehavior = NSWindowCollectionBehaviorMoveToActiveSpace |
        NSWindowCollectionBehaviorFullScreenAuxiliary;

    self.titleVisibility = NSWindowTitleHidden;
    self.titlebarAppearsTransparent = YES;
    self.tabbingMode = NSWindowTabbingModeDisallowed;
    [self standardWindowButton:NSWindowMiniaturizeButton].hidden = YES;
    [self standardWindowButton:NSWindowZoomButton].hidden = YES;
    NSButton *closeBtn = [self standardWindowButton:NSWindowCloseButton];
    closeBtn.target = self;
    closeBtn.action = @selector(performClose:);
    _showsCloseButton = YES;

    self.backgroundColor = modal_surface_color();

    FootModalSurfaceView *ve = [[FootModalSurfaceView alloc] initWithFrame:NSMakeRect(0, 0, width, 240)];
    ve.translatesAutoresizingMaskIntoConstraints = NO;
    _surface = ve;
    self.contentView = ve;
    self.opaque = YES;
    [ve refreshAppearance];
    [_surface.widthAnchor constraintEqualToConstant:width].active = YES;
    return self;
}

- (void)setShowsCloseButton:(BOOL)showsCloseButton
{
    _showsCloseButton = showsCloseButton;
    NSButton *closeBtn = [self standardWindowButton:NSWindowCloseButton];
    closeBtn.hidden = !showsCloseButton;
    closeBtn.enabled = showsCloseButton;
}

- (void)performClose:(id)sender
{
    if (!_showsCloseButton)
        return;
    [self cancelOperation:sender];
}

- (BOOL)canBecomeKeyWindow
{
    return YES;
}

- (BOOL)canBecomeMainWindow
{
    return YES;
}

- (BOOL)runningModal
{
    return _runningModal;
}

- (void)cancelOperation:(id)sender
{
    if (self.onCancel != nil) {
        self.onCancel();
        return;
    }
    [self dismissWithResponse:NSModalResponseCancel];
}

- (BOOL)performKeyEquivalent:(NSEvent *)event
{
    if (event.type == NSEventTypeKeyDown) {
        const NSEventModifierFlags mods = event.modifierFlags &
            (NSEventModifierFlagCommand | NSEventModifierFlagShift |
             NSEventModifierFlagOption | NSEventModifierFlagControl);
        if (mods == NSEventModifierFlagCommand &&
            [event.charactersIgnoringModifiers.lowercaseString isEqualToString:@"w"])
        {
            [self cancelOperation:self];
            return YES;
        }
        if (mods == 0 && event.keyCode == 53) {  /* Escape */
            [self cancelOperation:self];
            return YES;
        }
    }
    return [super performKeyEquivalent:event];
}

- (void)fitToContent
{
    [_surface layoutSubtreeIfNeeded];
    NSSize fit = [_surface fittingSize];
    const CGFloat w = _fixedWidth > 0 ? _fixedWidth : ceil(fit.width);
    const CGFloat h = MAX(120.0, ceil(fit.height));
    const NSSize winSize = [self frameRectForContentRect:NSMakeRect(0, 0, w, h)].size;
    NSRect frame = self.frame;
    const CGFloat top = NSMaxY(frame);
    const CGFloat midX = NSMidX(frame);
    frame.size = winSize;
    if (self.isVisible) {
        frame.origin.x = round(midX - winSize.width * 0.5);
        frame.origin.y = round(top - winSize.height);
    }
    [self setFrame:frame display:self.isVisible];
    [self invalidateShadow];
}

- (void)centerOverWindow:(NSWindow *)window
{
    [self fitToContent];

    NSWindow *anchor = window != nil ? window : (NSApp.keyWindow != nil ? NSApp.keyWindow : NSApp.mainWindow);
    NSScreen *screen = anchor.screen != nil ? anchor.screen
        : (NSScreen.mainScreen != nil ? NSScreen.mainScreen : NSScreen.screens.firstObject);
    NSRect visible = screen != nil ? screen.visibleFrame : NSMakeRect(0, 0, 1280, 800);
    NSSize sz = self.frame.size;

    NSPoint origin;
    if (anchor != nil && anchor.isVisible && anchor != self) {
        NSRect af = anchor.frame;
        origin.x = round(NSMidX(af) - sz.width * 0.5);
        origin.y = round(NSMidY(af) - sz.height * 0.5 + 16.0);
    } else {
        origin.x = round(NSMidX(visible) - sz.width * 0.5);
        origin.y = round(NSMidY(visible) - sz.height * 0.5 + 32.0);
    }

    origin.x = MAX(NSMinX(visible) + 16.0, MIN(origin.x, NSMaxX(visible) - sz.width - 16.0));
    origin.y = MAX(NSMinY(visible) + 16.0, MIN(origin.y, NSMaxY(visible) - sz.height - 16.0));
    [self setFrameOrigin:origin];
}

- (NSModalResponse)runModalOverWindow:(NSWindow *)window
{
    [self centerOverWindow:window];
    _runningModal = YES;
    [self makeKeyAndOrderFront:nil];
    const NSModalResponse resp = [NSApp runModalForWindow:self];
    _runningModal = NO;
    [self orderOut:nil];
    return resp;
}

- (void)dismissWithResponse:(NSModalResponse)response
{
    if (_runningModal) {
        [NSApp stopModalWithCode:response];
    } else {
        [self orderOut:nil];
    }
}

@end

@interface FootModalHairline : NSView
@end

@implementation FootModalHairline

- (instancetype)initWithFrame:(NSRect)frame
{
    self = [super initWithFrame:frame];
    if (self == nil)
        return nil;
    self.wantsLayer = YES;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    [self.heightAnchor constraintEqualToConstant:0.5].active = YES;
    [self refreshAppearance];
    return self;
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    [self refreshAppearance];
}

- (void)refreshAppearance
{
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        const BOOL dark = modal_is_dark(self.effectiveAppearance);
        self.layer.backgroundColor = (dark
            ? [NSColor.whiteColor colorWithAlphaComponent:0.09]
            : [NSColor.blackColor colorWithAlphaComponent:0.08]).CGColor;
    }];
}

@end

NSView *
modal_hairline(void)
{
    return [[FootModalHairline alloc] initWithFrame:NSZeroRect];
}

NSImageView *
modal_icon_view(CGFloat size)
{
    NSImageView *iv = [[NSImageView alloc] initWithFrame:NSMakeRect(0, 0, size, size)];
    iv.translatesAutoresizingMaskIntoConstraints = NO;
    iv.imageScaling = NSImageScaleProportionallyUpOrDown;
    NSImage *icon = [NSBundle.mainBundle imageForResource:@"shoe"];
    iv.image = icon != nil ? icon : NSApp.applicationIconImage;
    iv.accessibilityElement = NO;

    NSShadow *shadow = [[NSShadow alloc] init];
    shadow.shadowBlurRadius = 16.0;
    shadow.shadowOffset = NSMakeSize(0, -6.0);
    shadow.shadowColor = [NSColor.blackColor colorWithAlphaComponent:0.35];
    iv.shadow = shadow;

    [NSLayoutConstraint activateConstraints:@[
        [iv.widthAnchor constraintEqualToConstant:size],
        [iv.heightAnchor constraintEqualToConstant:size],
    ]];
    return iv;
}

NSStackView *
modal_button_row(NSArray<FootModalButton *> *buttons)
{
    NSStackView *row = [NSStackView stackViewWithViews:buttons];
    row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    row.distribution = NSStackViewDistributionFillEqually;
    row.spacing = 10.0;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    return row;
}
