#import "app.h"
#import "icons.h"
#import "session-layout.h"
#import "split-view.h"

#import <QuartzCore/QuartzCore.h>

#define LOG_MODULE "tabs"
#define LOG_ENABLE_DBG 0
#include "log.h"
#include "status.h"
#include "terminal.h"

/*
 * Terminal windows (FootWindow), and their tabs:
 *
 * - Each tab shows the shortcut that selects it (Cmd+1 to Cmd+8, and
 *   Cmd+9 the last one; view.m), as Ghostty's.
 *
 * - Before it, what its terminals' programs say about themselves
 *   (status.h): a dot if one waits for the user, a check mark if one is
 *   done, a cross if one failed, and how far one is that works (a
 *   circle that fills). Nothing of it moves: no animation runs while
 *   foot is idle.
 *
 * - With macos-titlebar-style=tabs (the default), the tab bar is in the
 *   titlebar, next to the window's buttons, and the titlebar has the
 *   terminal's background color, as Ghostty's titlebar tabs; with native,
 *   it's macOS' own, below the titlebar. There's no API for
 *   that: like Ghostty (TitlebarTabsTahoeTerminalWindow.swift), this
 *   moves AppKit's own (private) views of the titlebar, found by their
 *   class names. macOS 26 and later; before, the tab bar stays below the
 *   titlebar. Should a macOS update change those views, the tab bar may
 *   end up below the titlebar again; nothing else depends on it.
 */

@interface FootWindow : NSWindow <NSToolbarDelegate>
@property (nonatomic, readonly) FootProgramIconKind programIcon;
- (instancetype)initWithContentRect:(NSRect)rect titlebarTabs:(BOOL)titlebar_tabs;
- (void)relabel;
- (void)setProgramIcon:(FootProgramIconKind)icon;
- (void)setStatus:(enum status_state)state progress:(int)progress toolTip:(NSString *)tip;
- (void)setWaitingState:(enum status_state)state count:(NSUInteger)count detail:(NSString *)detail;
- (void)setTitlebarColor:(NSColor *)color;
@end

static NSToolbarItemIdentifier const title_item = @"io.github.gobijan.shoe.title";
static NSUserInterfaceItemIdentifier const tab_bar_identifier = @"io.github.gobijan.shoe.tab-bar";

/* The window buttons' width, left of the tabs */
#define WINDOW_BUTTONS_WIDTH 70

static void
perform_soon(void (^block)(void))
{
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, block);
    CFRunLoopWakeUp(CFRunLoopGetMain());
}

/*
 * Shortcuts
 */

static void
relabel(void)
{
    for (NSWindow *window in NSApp.windows) {
        if ([window isKindOfClass:[FootWindow class]])
            [(FootWindow *)window relabel];
    }
}

/* Once back in the run loop, once (e.g. while the tab bar is laid out) */
static void
relabel_soon(void)
{
    static bool pending;
    if (pending)
        return;

    pending = true;
    perform_soon(^{
        pending = false;
        relabel();
    });
}

/*
 * AppKit's views: the first one of class 'name' in 'view' (itself
 * included), or around it
 */

static NSView *
find_view(NSView *view, NSString *name)
{
    if ([NSStringFromClass([view class]) isEqualToString:name])
        return view;

    for (NSView *subview in view.subviews) {
        NSView *found = find_view(subview, name);
        if (found != nil)
            return found;
    }
    return nil;
}

static NSView *
find_superview(NSView *view, NSString *name)
{
    for (NSView *it = view.superview; it != nil; it = it.superview) {
        if ([NSStringFromClass([it class]) isEqualToString:name])
            return it;
    }
    return nil;
}

static NSView *
find_view_suffix(NSView *view, NSString *suffix)
{
    if ([NSStringFromClass([view class]) hasSuffix:suffix])
        return view;

    for (NSView *subview in view.subviews) {
        NSView *found = find_view_suffix(subview, suffix);
        if (found != nil)
            return found;
    }
    return nil;
}

static void
tint_glass_views(NSView *view, NSColor *tint)
{
#if defined(__MAC_26_0)
    if (@available(macOS 26.0, *)) {
        if ([view isKindOfClass:[NSGlassEffectView class]])
            ((NSGlassEffectView *)view).tintColor = tint;
    }
#else
    (void)tint;
#endif
    for (NSView *subview in view.subviews)
        tint_glass_views(subview, tint);
}

static void
tint_tab_buttons(NSView *view, NSColor *tint)
{
    if ([NSStringFromClass([view class]) isEqualToString:@"NSTabButton"]) {
        tint_glass_views(view, tint);
        return;
    }
    for (NSView *subview in view.subviews)
        tint_tab_buttons(subview, tint);
}

/* The window's title without tabs (in the toolbar, or titlebar in full screen): it takes no clicks */
@interface FootTitleLabel : NSTextField
@end

@implementation FootTitleLabel

- (NSView *)hitTest:(NSPoint)point
{
    return nil;
}

@end

static FootTitleLabel *
make_title_label(void)
{
    FootTitleLabel *label = [FootTitleLabel labelWithString:@"Shoe"];
    label.font = [NSFont titleBarFontOfSize:0];
    label.alignment = NSTextAlignmentCenter;
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    label.accessibilityElement = NO;
    [label setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                    forOrientation:NSLayoutConstraintOrientationHorizontal];
    return label;
}

/* Crisp vector status badge for a tab (GPU-only spinner while working; 0 idle wakeups) */
@interface FootTabStatusBadge : NSView
@property (nonatomic) enum status_state status;
@property (nonatomic) int progress;
- (void)updateWorkingLayers;
@end

@implementation FootTabStatusBadge {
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

- (NSSize)intrinsicContentSize
{
    return NSMakeSize(12.0, 12.0);
}

- (void)updateWorkingLayers
{
    const BOOL active = status_update_working_layers(
        self, _trackLayer, _arcLayer, NSRectToCGRect(self.bounds),
        self.status, self.progress, YES);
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
    if (self.status == STATUS_NONE || self.status == STATUS_IDLE || _workingLayersActive)
        return;

    CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    if (ctx == nil)
        return;

    NSAppearanceName match = [self.effectiveAppearance bestMatchFromAppearancesWithNames:@[
        NSAppearanceNameDarkAqua, NSAppearanceNameAqua]];
    const BOOL dark = [match isEqualToString:NSAppearanceNameDarkAqua];
    status_draw_badge(ctx, NSRectToCGRect(self.bounds), self.status, self.progress, dark, YES, NO);
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    [self updateWorkingLayers];
    [self setNeedsDisplay:YES];
}

@end

/* Tab accessory view: vector status badge + shortcut label; speaks plain-language status */
@interface FootTabLabel : NSView
@property (nonatomic, copy) NSString *spokenValue;
@property (nonatomic, copy) NSString *stringValue;
@property (nonatomic, readonly) FootTabStatusBadge *badge;
@property (nonatomic, readonly) NSTextField *keyLabel;
- (void)updateWithStatus:(enum status_state)status
                progress:(int)progress
                    text:(NSString *)text
                   color:(NSColor *)color;
@end

@implementation FootTabLabel {
    NSStackView *_stack;
    BOOL _hasBadge;
}

- (instancetype)initWithFrame:(NSRect)frame
{
    self = [super initWithFrame:frame];
    if (self == nil)
        return nil;

    self.accessibilityElement = YES;
    self.accessibilityRole = NSAccessibilityStaticTextRole;

    _badge = [[FootTabStatusBadge alloc] initWithFrame:NSMakeRect(0, 0, 12, 12)];
    _badge.hidden = YES;
    [_badge setAccessibilityElement:NO];
    [_badge setContentHuggingPriority:NSLayoutPriorityRequired
                        forOrientation:NSLayoutConstraintOrientationHorizontal];
    [_badge setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                     forOrientation:NSLayoutConstraintOrientationHorizontal];

    _keyLabel = [NSTextField labelWithString:@""];
    _keyLabel.font = [NSFont monospacedDigitSystemFontOfSize:NSFont.smallSystemFontSize
                                                      weight:NSFontWeightRegular];
    [_keyLabel setAccessibilityElement:NO];
    [_keyLabel setContentHuggingPriority:NSLayoutPriorityRequired
                           forOrientation:NSLayoutConstraintOrientationHorizontal];
    [_keyLabel setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                        forOrientation:NSLayoutConstraintOrientationHorizontal];

    _stack = [NSStackView stackViewWithViews:@[_badge, _keyLabel]];
    _stack.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    _stack.alignment = NSLayoutAttributeCenterY;
    _stack.spacing = 5.0;
    _stack.detachesHiddenViews = YES;
    _stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_stack];

    [NSLayoutConstraint activateConstraints:@[
        [_badge.widthAnchor constraintEqualToConstant:12.0],
        [_badge.heightAnchor constraintEqualToConstant:12.0],
        [_stack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [_stack.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [_stack.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [self.heightAnchor constraintGreaterThanOrEqualToConstant:14.0],
    ]];

    _stringValue = @"";
    return self;
}

- (NSSize)intrinsicContentSize
{
    const NSSize keySz = _keyLabel.hidden ? NSZeroSize : _keyLabel.intrinsicContentSize;
    CGFloat w = keySz.width;
    if (_hasBadge)
        w += 12.0 + (keySz.width > 0 ? 5.0 : 0.0);
    return NSMakeSize(ceil(w), ceil(MAX(14.0, keySz.height)));
}

- (void)updateWithStatus:(enum status_state)status
                progress:(int)progress
                    text:(NSString *)text
                   color:(NSColor *)color
{
    const BOOL showBadge = (status != STATUS_NONE && status != STATUS_IDLE);
    const BOOL badgeChanged = (_hasBadge != showBadge || _badge.status != status ||
                               _badge.progress != progress);
    _hasBadge = showBadge;
    _badge.status = status;
    _badge.progress = progress;
    _badge.hidden = !showBadge;
    [_badge updateWorkingLayers];
    if (badgeChanged)
        [_badge setNeedsDisplay:YES];

    NSString *safeText = text != nil ? text : @"";
    const BOOL showKey = safeText.length > 0;
    const BOOL textChanged = (_keyLabel.hidden == showKey ||
                              ![_keyLabel.stringValue isEqualToString:safeText]);
    _keyLabel.stringValue = safeText;
    _keyLabel.hidden = !showKey;
    _keyLabel.textColor = color;

    if (badgeChanged || textChanged) {
        [self invalidateIntrinsicContentSize];
        NSSize sz = self.intrinsicContentSize;
        if (!NSEqualSizes(self.frame.size, sz))
            [self setFrameSize:sz];
    }
}

- (id)accessibilityValue
{
    return self.spokenValue != nil ? self.spokenValue : [super accessibilityValue];
}

@end

/*
 * Titlebar button for Switch Terminal.
 * macOS 26+: native Liquid Glass (NSBezelStyleGlass) matching the titlebar
 * tab bar and "+" button — circular when idle, expanding into a capsule with
 * an accent-tinted symbol and tabular count when terminals wait/finish/fail.
 * macOS 14–15: clean borderless CALayer pill fallback.
 */
@interface FootSwitcherButton : NSButton
@property (nonatomic) BOOL hovered;
@property (nonatomic) BOOL compact;
@property (nonatomic) NSUInteger badgeCount;
- (CGFloat)preferredHeight;
- (CGFloat)preferredWidth;
@end

@implementation FootSwitcherButton {
    NSTrackingArea *_tracking;
}

- (instancetype)initWithFrame:(NSRect)frame
{
    self = [super initWithFrame:frame];
    if (self == nil)
        return nil;

    self.title = @"";
    self.refusesFirstResponder = YES;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    [self setButtonType:NSButtonTypeMomentaryPushIn];
    self.image = [NSImage imageWithSystemSymbolName:@"square.stack"
                           accessibilityDescription:nil];
    self.imageScaling = NSImageScaleProportionallyDown;
    self.imagePosition = NSImageOnly;
    self.imageHugsTitle = YES;

#if defined(__MAC_26_0)
    if (@available(macOS 26, *)) {
        self.bordered = YES;
        self.bezelStyle = NSBezelStyleGlass;
        self.borderShape = NSControlBorderShapeCircle;
        self.controlSize = NSControlSizeLarge;
        self.bezelColor = nil;
        self.tintProminence = NSTintProminenceAutomatic;
    } else
#endif
    {
        self.bordered = NO;
        self.wantsLayer = YES;
        self.layer.masksToBounds = YES;
    }
    return self;
}

- (CGFloat)preferredHeight
{
    return self.compact ? 24.0 : 28.0;
}

- (CGFloat)preferredWidth
{
    if (self.badgeCount == 0)
        return [self preferredHeight];
#if defined(__MAC_26_0)
    if (@available(macOS 26, *))
        return ceil(MAX(self.fittingSize.width, self.compact ? 46.0 : 52.0));
#endif
    return self.badgeCount >= 10 ? 50.0 : 44.0;
}

- (NSString *)accessibilityTitle
{
    return nil;
}

- (void)updateTrackingAreas
{
    [super updateTrackingAreas];
#if defined(__MAC_26_0)
    if (@available(macOS 26, *))
        return;
#endif
    if (_tracking != nil)
        [self removeTrackingArea:_tracking];
    _tracking = [[NSTrackingArea alloc]
        initWithRect:self.bounds
             options:(NSTrackingMouseEnteredAndExited | NSTrackingActiveInActiveApp |
                      NSTrackingInVisibleRect)
               owner:self
            userInfo:nil];
    [self addTrackingArea:_tracking];
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    [self refreshAppearance];
}

- (void)viewDidChangeBackingProperties
{
    [super viewDidChangeBackingProperties];
    [self refreshAppearance];
}

- (void)refreshAppearance
{
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        const BOOL active = (self.badgeCount > 0);
#if defined(__MAC_26_0)
        if (@available(macOS 26, *)) {
            self.controlSize = self.compact ? NSControlSizeRegular : NSControlSizeLarge;
            if (active) {
                const CGFloat pt = self.compact ? 11.5 : 12.5;
                self.borderShape = NSControlBorderShapeCapsule;
                self.title = [NSString stringWithFormat:@"%lu", (unsigned long)self.badgeCount];
                self.font = [NSFont monospacedDigitSystemFontOfSize:pt
                                                             weight:NSFontWeightSemibold];
                self.imagePosition = NSImageLeading;
                NSImageSymbolConfiguration *sizeCfg = [NSImageSymbolConfiguration
                    configurationWithPointSize:pt weight:NSFontWeightMedium];
                NSImageSymbolConfiguration *colorCfg = [NSImageSymbolConfiguration
                    configurationWithHierarchicalColor:NSColor.controlAccentColor];
                self.symbolConfiguration = [sizeCfg configurationByApplyingConfiguration:colorCfg];
            } else {
                self.borderShape = NSControlBorderShapeCircle;
                self.title = @"";
                self.imagePosition = NSImageOnly;
                self.symbolConfiguration = [NSImageSymbolConfiguration
                    configurationWithPointSize:(self.compact ? 12.0 : 13.0)
                                        weight:NSFontWeightMedium];
            }
            self.bezelColor = nil;
            self.tintProminence = NSTintProminenceAutomatic;
        } else
#endif
        {
            NSAppearanceName match = [self.effectiveAppearance bestMatchFromAppearancesWithNames:@[
                NSAppearanceNameDarkAqua, NSAppearanceNameAqua]];
            const BOOL dark = [match isEqualToString:NSAppearanceNameDarkAqua];
            self.layer.cornerRadius = [self preferredHeight] * 0.5;
            if (active) {
                NSColor *accent = NSColor.controlAccentColor;
                self.layer.backgroundColor = (dark
                    ? [NSColor colorWithSRGBRed:0.03 green:0.04 blue:0.06 alpha:self.hovered ? 0.68 : 0.80]
                    : [NSColor.whiteColor colorWithAlphaComponent:self.hovered ? 0.94 : 0.82]).CGColor;
                self.layer.borderWidth = 1.0;
                self.layer.borderColor = [accent colorWithAlphaComponent:dark ? (self.hovered ? 0.65 : 0.45) : 0.40].CGColor;
                NSImageSymbolConfiguration *sizeCfg = [NSImageSymbolConfiguration
                    configurationWithPointSize:11.5 weight:NSFontWeightMedium];
                NSImageSymbolConfiguration *colorCfg = [NSImageSymbolConfiguration
                    configurationWithHierarchicalColor:accent];
                self.symbolConfiguration = [sizeCfg configurationByApplyingConfiguration:colorCfg];
                NSFont *font = [NSFont monospacedDigitSystemFontOfSize:11.5
                                                               weight:NSFontWeightSemibold];
                self.attributedTitle = [[NSAttributedString alloc]
                    initWithString:[NSString stringWithFormat:@"%lu", (unsigned long)self.badgeCount]
                        attributes:@{
                            NSFontAttributeName: font,
                            NSForegroundColorAttributeName: NSColor.labelColor,
                        }];
                self.imagePosition = NSImageLeading;
            } else {
                self.layer.backgroundColor = self.hovered
                    ? [NSColor.labelColor colorWithAlphaComponent:0.09].CGColor
                    : NSColor.clearColor.CGColor;
                self.layer.borderWidth = 0.0;
                self.layer.borderColor = NSColor.clearColor.CGColor;
                NSImageSymbolConfiguration *sizeCfg = [NSImageSymbolConfiguration
                    configurationWithPointSize:12.0 weight:NSFontWeightMedium];
                NSImageSymbolConfiguration *colorCfg = [NSImageSymbolConfiguration
                    configurationWithHierarchicalColor:(self.hovered ? NSColor.labelColor : NSColor.secondaryLabelColor)];
                self.symbolConfiguration = [sizeCfg configurationByApplyingConfiguration:colorCfg];
                self.title = @"";
                self.imagePosition = NSImageOnly;
            }
        }
    }];
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event
{
    return YES;
}

- (BOOL)mouseDownCanMoveWindow
{
    return NO;
}

- (void)mouseDown:(NSEvent *)event
{
    if (switcher_is_open()) {
        NSWindow *target = [self.target isKindOfClass:[NSWindow class]]
            ? (NSWindow *)self.target : self.window;
        [target makeKeyAndOrderFront:nil];
        switcher_close();
        return;
    }
    if (switcher_dismissed_by_event(event))
        return;
    [super mouseDown:event];
}

- (void)mouseEntered:(NSEvent *)event
{
#if defined(__MAC_26_0)
    if (@available(macOS 26, *))
        return;
#endif
    self.hovered = YES;
    [self refreshAppearance];
}

- (void)mouseExited:(NSEvent *)event
{
#if defined(__MAC_26_0)
    if (@available(macOS 26, *))
        return;
#endif
    self.hovered = NO;
    [self refreshAppearance];
}

@end

@implementation FootWindow {
    FootTabLabel *_shortcut;
    id _shortcutObserver;

    /* What its terminals' programs say (the most urgent of it) */
    enum status_state _status;
    int _progress;

    /* Program/agent icon shown next to the tab and titlebar title */
    FootProgramIconKind _programIcon;
    BOOL _displayedIconActive;
    FootProgramIconKind _displayedIcon;
    NSString *_displayedTitle;

    /* macos-titlebar-style=tabs */
    BOOL _titlebarTabs;
    FootTitleLabel *_titleLabel;
    FootTitleLabel *_fullScreenTitleLabel;
    NSLayoutConstraint *_fullScreenTitleLeft;
    NSColor *_titlebarColor;
    id _tabBarObserver;
    BOOL _hasTabBar;

    /* AppKit's views of the tab bar, as moved (they're put back once it's gone) */
    __weak NSView *_tabBarClip;
    __weak NSView *_tabBarAccessory;
    NSArray<NSLayoutConstraint *> *_tabBarConstraints;
    NSLayoutConstraint *_tabBarLeft;
    NSArray<id> *_fullScreenObservers;

    /* Titlebar Switch Terminal button (native Liquid Glass on macOS 26+) */
    enum status_state _waitingState;
    NSUInteger _waitingCount;
    NSString *_waitingDetail;
    FootSwitcherButton *_waitingButton;
    NSLayoutConstraint *_waitingWidth;
    NSTitlebarAccessoryViewController *_waitingAccessory;
    BOOL _waitingReady;
}

- (instancetype)initWithContentRect:(NSRect)rect titlebarTabs:(BOOL)titlebar_tabs
{
    self = [super initWithContentRect:rect
                            styleMask:(NSWindowStyleMaskTitled |
                                       NSWindowStyleMaskClosable |
                                       NSWindowStyleMaskMiniaturizable |
                                       NSWindowStyleMaskResizable)
                              backing:NSBackingStoreBuffered
                                defer:NO];
    if (self == nil)
        return nil;

    _shortcut = [[FootTabLabel alloc] initWithFrame:NSZeroRect];
    [_shortcut setContentCompressionResistancePriority:NSLayoutPriorityWindowSizeStayPut
                                        forOrientation:NSLayoutConstraintOrientationHorizontal];
    self.tab.accessoryView = _shortcut;

    /*
     * Tabs moved with the mouse: nothing tells, but the tab bar lays its
     * tabs out again (as in Ghostty)
     */
    _shortcut.postsFrameChangedNotifications = YES;
    _shortcutObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:NSViewFrameDidChangeNotification
                    object:_shortcut
                     queue:nil
                usingBlock:^(NSNotification *notification) {
                    relabel_soon();
                }];

    if (@available(macOS 26, *)) {
        if (titlebar_tabs)
            [self setUpTitlebarTabs];
    }

    if (!_titlebarTabs)
        [self updateWaitingIndicator];

    return self;
}

- (void)dealloc
{
    [NSNotificationCenter.defaultCenter removeObserver:_shortcutObserver];
    if (_tabBarObserver != nil)
        [NSNotificationCenter.defaultCenter removeObserver:_tabBarObserver];
    for (id observer in _fullScreenObservers)
        [NSNotificationCenter.defaultCenter removeObserver:observer];
}

/* Its shortcut, if it's a tab: Cmd+1 to Cmd+8, and Cmd+9 for the last one */
- (void)relabel
{
    NSArray<NSWindow *> *tabs = self.tabbedWindows;
    const NSUInteger index = tabs.count > 1 ? [tabs indexOfObjectIdenticalTo:self] : NSNotFound;

    NSString *text = @"";
    if (index != NSNotFound) {
        if (index < 8)
            text = [NSString stringWithFormat:@"⌘%lu", (unsigned long)index + 1];
        else if (index == tabs.count - 1)
            text = @"⌘9";
    }

    NSColor *color = (self.isKeyWindow || self.isMainWindow)
        ? NSColor.labelColor : NSColor.secondaryLabelColor;

    /* The status, before it (tabs only: a window alone has no place for it) */
    enum status_state shown_status = STATUS_NONE;
    NSString *sign = nil;
    NSString *sign_label = nil;
    if (tabs.count > 1) {
        shown_status = _status;
        switch (_status) {
        case STATUS_BLOCKED:
            sign = @"●";
            sign_label = @"Waiting for input";
            break;
        case STATUS_ERROR:
            sign = @"✕";
            sign_label = @"Error";
            break;
        case STATUS_DONE:
            sign = @"✓";
            sign_label = @"Done";
            break;
        case STATUS_WORKING:
            sign = _progress < 0 ? @"◌" : _progress < 25 ? @"○" : _progress < 50 ? @"◔"
                 : _progress < 75 ? @"◑" : _progress < 100 ? @"◕" : @"●";
            sign_label = _progress >= 0
                ? [NSString stringWithFormat:@"Working %d%%", _progress] : @"Working";
            break;
        case STATUS_IDLE:
        case STATUS_NONE:
            break;
        }
    }

    [_shortcut updateWithStatus:shown_status progress:_progress text:text color:color];
    _shortcut.stringValue = sign != nil
        ? (text.length > 0 ? [NSString stringWithFormat:@"%@ %@", sign, text] : sign)
        : text;

    /* Readable spoken value so VoiceOver does not read raw geometric shapes */
    NSMutableArray<NSString *> *ax = [NSMutableArray array];
    if (sign_label != nil) {
        [ax addObject:_shortcut.toolTip.length > 0
            ? [NSString stringWithFormat:@"%@: %@", sign_label, _shortcut.toolTip] : sign_label];
    }
    if (text.length > 0)
        [ax addObject:text];
    NSString *spoken = ax.count > 0 ? [ax componentsJoinedByString:@", "] : nil;
    _shortcut.spokenValue = spoken;
    _shortcut.accessibilityLabel = spoken;

    if (_titlebarTabs && _hasTabBar && self.isMainWindow) {
        NSView *titlebar = [self titlebarView];
        if (titlebar != nil) {
            NSView *container = find_superview(titlebar, @"NSTitlebarContainerView");
            [self styleTabBarInContainer:container != nil ? container : titlebar];
        }
    }

    [self updateDisplayedTitles];
}

- (void)setStatus:(enum status_state)state progress:(int)progress toolTip:(NSString *)tip
{
    const BOOL tip_changed = !(tip == _shortcut.toolTip || [tip isEqualToString:_shortcut.toolTip]);
    if (tip_changed)
        _shortcut.toolTip = tip;

    if (state == _status && progress == _progress && !tip_changed)
        return;

    _status = state;
    _progress = progress;
    [self relabel];
}

- (FootProgramIconKind)programIcon
{
    return _programIcon;
}

- (void)setProgramIcon:(FootProgramIconKind)icon
{
    if (icon < 0 || icon >= FootProgramIconCount)
        icon = FootProgramIconShell;
    if (_programIcon == icon)
        return;
    _programIcon = icon;
    [self updateDisplayedTitles];
}

- (NSAttributedString *)attributedTitleWithIcon:(BOOL)active forLabel:(BOOL)forLabel
{
    NSString *title = self.title.length > 0 ? self.title : (forLabel ? @" " : @"");
    NSTextAttachment *att = [[NSTextAttachment alloc] init];
    att.image = program_icon_tab_image(_programIcon, active);
    const CGFloat size = forLabel ? 14.0 : 13.0;
    const CGFloat y = forLabel ? -2.4 : -2.6;
    att.bounds = CGRectMake(0.0, y, size, size);

    NSMutableAttributedString *out = [[NSMutableAttributedString alloc] init];
    [out appendAttributedString:[NSAttributedString attributedStringWithAttachment:att]];
    if (title.length > 0) {
        NSString *text = [@" " stringByAppendingString:title];
        [out appendAttributedString:[[NSAttributedString alloc] initWithString:text]];
    }

    if (forLabel) {
        NSMutableParagraphStyle *para = [[NSMutableParagraphStyle alloc] init];
        para.alignment = NSTextAlignmentCenter;
        para.lineBreakMode = NSLineBreakByTruncatingTail;
        [out addAttributes:@{
            NSFontAttributeName: [NSFont titleBarFontOfSize:0],
            NSParagraphStyleAttributeName: para,
        } range:NSMakeRange(0, out.length)];
    }
    return out;
}

- (void)updateDisplayedTitles
{
    NSString *title = self.title != nil ? self.title : @"";
    const BOOL active = self.isKeyWindow || self.isMainWindow ||
        self.tabGroup.selectedWindow == self;

    if (_displayedTitle != nil && [_displayedTitle isEqualToString:title] &&
        _displayedIcon == _programIcon && _displayedIconActive == active)
    {
        return;
    }

    _displayedTitle = [title copy];
    _displayedIcon = _programIcon;
    _displayedIconActive = active;

    self.tab.attributedTitle = [self attributedTitleWithIcon:active forLabel:NO];

    if (_titleLabel != nil || _fullScreenTitleLabel != nil) {
        NSAttributedString *labelTitle = [self attributedTitleWithIcon:active forLabel:YES];
        _titleLabel.attributedStringValue = labelTitle;
        _fullScreenTitleLabel.attributedStringValue = labelTitle;
    }
}

- (void)becomeKeyWindow
{
    [super becomeKeyWindow];
    relabel_soon();
}

- (void)resignKeyWindow
{
    [super resignKeyWindow];
    relabel_soon();
}

- (void)close
{
    [super close];
    relabel_soon();
}

- (void)mergeAllWindows:(id)sender
{
    [super mergeAllWindows:sender];
    relabel_soon();
}

/*
 * Move Tab Left and Right (Window menu, Cmd+Option+Shift+[ and ]): the
 * tab changes places with its neighbor; not past the ends. Taken out of
 * the group first: inserted as it is, the tab bar would keep its old
 * place's title and shortcut. AppKit selects the neighbor meanwhile: the
 * tab is selected again.
 */
- (void)moveTabBy:(NSInteger)offset
{
    NSWindowTabGroup *group = self.tabGroup;
    NSArray<NSWindow *> *tabs = self.tabbedWindows;
    const NSUInteger index = [tabs indexOfObjectIdenticalTo:self];
    const NSInteger to = (NSInteger)index + offset;

    if (group == nil || index == NSNotFound || to < 0 || to >= (NSInteger)tabs.count) {
        NSBeep();
        return;
    }

    const BOOL key = self.isKeyWindow;
    [group removeWindow:self];
    [group insertWindow:self atIndex:to];
    group.selectedWindow = self;
    if (key)
        [self makeKeyWindow];

    relabel_soon();
    session_layout_changed();
    app_run_hooks();
}

- (void)moveTabLeft:(id)sender   { [self moveTabBy:-1]; }
- (void)moveTabRight:(id)sender  { [self moveTabBy:1]; }

/* Without tabs, programs get the keys */
- (BOOL)validateMenuItem:(NSMenuItem *)item
{
    if (item.action == @selector(moveTabLeft:) || item.action == @selector(moveTabRight:))
        return self.tabbedWindows.count > 1;
    return [super validateMenuItem:item];
}

/*
 * AppKit asks each window that's shown, whenever one is ordered out
 * (a menu that closes, too). With tabs in a state it doesn't expect (a
 * tab bar without a selected tab), that's an exception: nothing catches
 * it where a menu is closed for foot (e.g. another application is
 * activated), and foot would be gone.
 */
- (BOOL)isOnActiveSpace
{
    @try {
        return [super isOnActiveSpace];
    } @catch (NSException *exception) {
        LOG_WARN("AppKit's tabs: %s", exception.reason.UTF8String);
        return YES;
    }
}

/*
 * macos-titlebar-style=tabs
 */

- (void)setUpTitlebarTabs API_AVAILABLE(macos(26))
{
    _titlebarTabs = YES;

    /*
     * The tabs have the titles. Without tabs, the toolbar has it (or our
     * titlebar label in full screen, when the toolbar is hidden): in the
     * middle, as usual (a window's own title would be on the left, over
     * the Switch Terminal button)
     */
    self.titleVisibility = NSWindowTitleHidden;

    _titleLabel = make_title_label();
    _fullScreenTitleLabel = make_title_label();
    _fullScreenTitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _fullScreenTitleLabel.hidden = YES;

    /*
     * Its own: AppKit keeps toolbars with the same identifier alike (e.g.
     * shown or not), and this one isn't shown in full screen without tabs
     */
    NSToolbar *toolbar = [[NSToolbar alloc] initWithIdentifier:
        [@"io.github.gobijan.shoe.toolbar." stringByAppendingString:NSUUID.UUID.UUIDString]];
    toolbar.delegate = self;
    toolbar.centeredItemIdentifiers = [NSSet setWithObject:title_item];
    toolbar.allowsUserCustomization = NO;
    self.toolbar = toolbar;
    self.toolbarStyle = NSWindowToolbarStyleUnifiedCompact;

    /* The titlebar and the terminal are one (same color) */
    self.titlebarSeparatorStyle = NSTitlebarSeparatorStyleNone;
    self.titlebarAppearsTransparent = YES;

    /* Before the window changes, so that it doesn't change twice */
    __weak FootWindow *weak_self = self;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    _fullScreenObservers = @[
        [center addObserverForName:NSWindowWillEnterFullScreenNotification
                            object:self queue:nil usingBlock:^(NSNotification *n) {
                                [weak_self updateToolbarInFullScreen:YES];
                            }],
        [center addObserverForName:NSWindowDidEnterFullScreenNotification
                            object:self queue:nil usingBlock:^(NSNotification *n) {
                                [weak_self updateToolbar];
                                [weak_self updateTitlebar];
                                [weak_self updateWaitingIndicator];
                            }],
        [center addObserverForName:NSWindowWillExitFullScreenNotification
                            object:self queue:nil usingBlock:^(NSNotification *n) {
                                [weak_self updateToolbarInFullScreen:NO];
                            }],
        [center addObserverForName:NSWindowDidExitFullScreenNotification
                            object:self queue:nil usingBlock:^(NSNotification *n) {
                                [weak_self updateToolbar];
                                [weak_self updateTitlebar];
                                [weak_self updateWaitingIndicator];
                            }],
    ];
}

/*
 * In full screen, the toolbar is there for the tabs only: without them,
 * it'd be a bar with nothing in it. The titlebar is then as usual in full
 * screen (shown with the menu bar), with our centered title label so it
 * stays clear of the Switch Terminal button next to the window buttons.
 */
- (void)updateToolbar
{
    [self updateToolbarInFullScreen:(self.styleMask & NSWindowStyleMaskFullScreen) != 0];
}

- (void)updateToolbarInFullScreen:(BOOL)full_screen
{
    if (!_titlebarTabs)
        return;

    const BOOL visible = !full_screen || _hasTabBar;

    if (self.toolbar.visible != visible)
        self.toolbar.visible = visible;

    const BOOL custom_title = [self updateFullScreenTitle:full_screen];
    const NSWindowTitleVisibility title = (visible || custom_title)
        ? NSWindowTitleHidden : NSWindowTitleVisible;
    if (self.titleVisibility != title)
        self.titleVisibility = title;
}

- (BOOL)updateFullScreenTitle:(BOOL)full_screen
{
    if (!_titlebarTabs || _fullScreenTitleLabel == nil)
        return NO;

    const BOOL show = full_screen && !_hasTabBar;
    if (!show) {
        _fullScreenTitleLabel.hidden = YES;
        if (_fullScreenTitleLabel.superview != nil) {
            [_fullScreenTitleLabel removeFromSuperview];
            _fullScreenTitleLeft = nil;
        }
        return NO;
    }

    NSView *titlebar = [self titlebarView];
    if (titlebar == nil) {
        _fullScreenTitleLabel.hidden = YES;
        return NO;
    }

    if (_fullScreenTitleLabel.superview != titlebar) {
        [_fullScreenTitleLabel removeFromSuperview];
        [titlebar addSubview:_fullScreenTitleLabel];

        NSLayoutConstraint *centerX = [_fullScreenTitleLabel.centerXAnchor
            constraintEqualToAnchor:titlebar.centerXAnchor];
        centerX.priority = NSLayoutPriorityDefaultLow - 1;
        _fullScreenTitleLeft = [_fullScreenTitleLabel.leftAnchor
            constraintGreaterThanOrEqualToAnchor:titlebar.leftAnchor
                                        constant:[self tabBarLeftOffset] + 10];
        [NSLayoutConstraint activateConstraints:@[
            centerX,
            [_fullScreenTitleLabel.centerYAnchor constraintEqualToAnchor:titlebar.centerYAnchor],
            _fullScreenTitleLeft,
            [_fullScreenTitleLabel.rightAnchor
                constraintLessThanOrEqualToAnchor:titlebar.rightAnchor
                                         constant:-12],
        ]];
    }
    _fullScreenTitleLabel.appearance = self.appearance;
    _fullScreenTitleLabel.hidden = NO;
    return YES;
}

- (void)setTitle:(NSString *)title
{
    [super setTitle:title];
    [self updateDisplayedTitles];
}

- (NSArray<NSToolbarItemIdentifier> *)toolbarAllowedItemIdentifiers:(NSToolbar *)toolbar
{
    return @[title_item, NSToolbarFlexibleSpaceItemIdentifier];
}

- (NSArray<NSToolbarItemIdentifier> *)toolbarDefaultItemIdentifiers:(NSToolbar *)toolbar
{
    return @[NSToolbarFlexibleSpaceItemIdentifier, title_item, NSToolbarFlexibleSpaceItemIdentifier];
}

- (NSToolbarItem *)toolbar:(NSToolbar *)toolbar
     itemForItemIdentifier:(NSToolbarItemIdentifier)identifier
 willBeInsertedIntoToolbar:(BOOL)flag
{
    if (![identifier isEqualToString:title_item])
        return nil;

    NSToolbarItem *item = [[NSToolbarItem alloc] initWithItemIdentifier:identifier];
    item.view = _titleLabel;
    item.visibilityPriority = NSToolbarItemVisibilityPriorityUser;
    item.enabled = NO;
    item.bordered = NO;     /* No glass around it */
    return item;
}

- (void)becomeMainWindow
{
    [super becomeMainWindow];
    _titleLabel.textColor = NSColor.labelColor;
    _fullScreenTitleLabel.textColor = NSColor.labelColor;
    [self updateDisplayedTitles];

    /* Only the main window of the tabs has the tab bar */
    if (_titlebarTabs) {
        [self updateToolbar];
        [self setUpTabBar];
        [self updateTitlebar];
        [self updateWaitingIndicator];
    }
}

/* Its titlebar is there once it's shown */
- (void)orderWindow:(NSWindowOrderingMode)place relativeTo:(NSInteger)other
{
    [super orderWindow:place relativeTo:other];

    if (_titlebarTabs && place != NSWindowOut) {
        __weak FootWindow *weak_self = self;
        perform_soon(^{
            [weak_self updateToolbar];
            [weak_self updateTitlebar];
            [weak_self updateWaitingIndicator];
        });
    }
}

- (void)resignMainWindow
{
    [super resignMainWindow];
    _titleLabel.textColor = NSColor.secondaryLabelColor;
    _fullScreenTitleLabel.textColor = NSColor.secondaryLabelColor;
    [self updateDisplayedTitles];
}

/* The view in the titlebar (out of the window, in full screen) */
- (NSView *)titlebarView
{
    NSView *frame = self.contentView;
    while (frame.superview != nil)
        frame = frame.superview;

    if (frame == nil || ![frame respondsToSelector:NSSelectorFromString(@"titlebarView")])
        return nil;

    id view = [frame valueForKey:@"titlebarView"];
    return [view isKindOfClass:[NSView class]] ? view : nil;
}

- (BOOL)isTabBar:(NSTitlebarAccessoryViewController *)controller
{
    if (controller.identifier != nil)
        return [controller.identifier isEqualToString:tab_bar_identifier];

    if (find_view(controller.view, @"NSTabBar") != nil)
        return YES;

    /* A new tab's: empty at first, the tab bar comes later */
    return controller.layoutAttribute == NSLayoutAttributeBottom &&
        [NSStringFromClass([controller.view class]) isEqualToString:@"NSView"] &&
        controller.view.subviews.count == 0;
}

/* AppKit adds the tab bar as an accessory, below the titlebar */
- (void)addTitlebarAccessoryViewController:(NSTitlebarAccessoryViewController *)controller
{
    if (!_titlebarTabs || ![self isTabBar:controller]) {
        [super addTitlebarAccessoryViewController:controller];
        return;
    }

    controller.identifier = tab_bar_identifier;
    [self forgetTabBar];

    /* In full screen, the toolbar is back for it */
    _hasTabBar = YES;
    [self updateToolbar];

    /* Before it's added (an exception otherwise) */
    controller.layoutAttribute = NSLayoutAttributeRight;
    [super addTitlebarAccessoryViewController:controller];

    /* Once it's laid out */
    __weak FootWindow *weak_self = self;
    perform_soon(^{
        [weak_self setUpTabBar];
    });
}

- (void)removeTitlebarAccessoryViewControllerAtIndex:(NSInteger)index
{
    NSArray<NSTitlebarAccessoryViewController *> *controllers = self.titlebarAccessoryViewControllers;
    const BOOL tab_bar = _titlebarTabs && index >= 0 && (NSUInteger)index < controllers.count &&
        [self isTabBar:controllers[index]];

    /* AppKit's views as they were (they may stay, e.g. in full screen) */
    if (tab_bar)
        [self restoreTabBarViews];

    [super removeTitlebarAccessoryViewControllerAtIndex:index];

    if (tab_bar) {
        [self forgetTabBar];
        _hasTabBar = NO;
        _titleLabel.alphaValue = 1.;
        [self updateToolbar];
        [self updateTitlebar];
    }
}

- (void)restoreTabBarViews
{
    [NSLayoutConstraint deactivateConstraints:_tabBarConstraints];
    _tabBarConstraints = nil;
    _tabBarLeft = nil;

    _tabBarClip.translatesAutoresizingMaskIntoConstraints = YES;
    _tabBarAccessory.translatesAutoresizingMaskIntoConstraints = YES;
    _tabBarClip = nil;
    _tabBarAccessory = nil;
}

- (void)forgetTabBar
{
    if (_tabBarObserver != nil)
        [NSNotificationCenter.defaultCenter removeObserver:_tabBarObserver];
    _tabBarObserver = nil;
}

#define SWITCHER_BUTTON_WIDTH 28

- (CGFloat)tabBarLeftOffset
{
    const CGFloat w = _waitingButton != nil
        ? [_waitingButton preferredWidth]
        : (_titlebarTabs ? SWITCHER_BUTTON_WIDTH : 24.0);
    return WINDOW_BUTTONS_WIDTH + 14 + w;
}

/*
 * The tab bar, moved into the titlebar: its container fills the
 * toolbar, right of the window buttons. Again whenever AppKit lays it
 * out anew (e.g. the appearance changed), which may undo it.
 */
- (void)setUpTabBar
{
    if (!_titlebarTabs || _tabBarObserver != nil)
        return;

    NSView *titlebar = [self titlebarView];
    NSView *tab_bar = titlebar != nil ? find_view(titlebar, @"NSTabBar") : nil;
    if (tab_bar == nil)
        return;

    _titleLabel.alphaValue = 0.;

    /* macOS 26: a clip view; 27: a container view */
    NSView *clip = find_superview(tab_bar, @"NSTitlebarAccessoryClipView");
    if (clip == nil)
        clip = find_superview(tab_bar, @"NSTitlebarAccessoryContainerView");
    NSView *accessory = clip.subviews.firstObject;
    NSView *toolbar = find_view(titlebar, @"NSToolbarView");
    if (clip == nil || accessory == nil || toolbar == nil) {
        LOG_WARN("titlebar tabs: AppKit's titlebar isn't as expected");
        return;
    }

    /* As high as its new tab button (else it's stretched) */
    NSView *new_tab = find_view(titlebar, @"NSTabBarNewTabButton");
    if (new_tab != nil)
        [tab_bar setFrameSize:NSMakeSize(NSWidth(tab_bar.frame), NSWidth(new_tab.frame))];

    [self restoreTabBarViews];

    clip.translatesAutoresizingMaskIntoConstraints = NO;
    accessory.translatesAutoresizingMaskIntoConstraints = NO;
    _tabBarClip = clip;
    _tabBarAccessory = accessory;

    _tabBarLeft = [clip.leftAnchor constraintEqualToAnchor:toolbar.leftAnchor
                                                  constant:[self tabBarLeftOffset]];
    _tabBarConstraints = @[
        _tabBarLeft,
        [clip.rightAnchor constraintEqualToAnchor:toolbar.rightAnchor],
        [clip.topAnchor constraintEqualToAnchor:toolbar.topAnchor constant:2],
        [clip.heightAnchor constraintEqualToAnchor:toolbar.heightAnchor],
        [accessory.leftAnchor constraintEqualToAnchor:clip.leftAnchor],
        [accessory.rightAnchor constraintEqualToAnchor:clip.rightAnchor],
        [accessory.topAnchor constraintEqualToAnchor:clip.topAnchor],
        [accessory.heightAnchor constraintEqualToAnchor:clip.heightAnchor],
    ];
    [NSLayoutConstraint activateConstraints:_tabBarConstraints];

    clip.needsLayout = YES;
    accessory.needsLayout = YES;

    [self updateTitlebar];

    __weak FootWindow *weak_self = self;
    tab_bar.postsFrameChangedNotifications = YES;
    _tabBarObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:NSViewFrameDidChangeNotification
                    object:tab_bar
                     queue:nil
                usingBlock:^(NSNotification *notification) {
                    [weak_self forgetTabBar];
                    perform_soon(^{
                        [weak_self setUpTabBar];
                    });
                }];
}

/* The titlebar has the terminal's background color, and appearance */
- (void)setTitlebarColor:(NSColor *)color
{
    if (!_titlebarTabs)
        return;
    if ([color isEqual:_titlebarColor]) {
        if (self.opaque && ![self.backgroundColor isEqual:_titlebarColor])
            self.backgroundColor = _titlebarColor;
        return;
    }

    _titlebarColor = color;

    CGFloat r, g, b, a;
    [[color colorUsingColorSpace:NSColorSpace.sRGBColorSpace] getRed:&r green:&g blue:&b alpha:&a];
    const BOOL light = .299 * r + .587 * g + .114 * b > .5;
    self.appearance = [NSAppearance appearanceNamed:
        light ? NSAppearanceNameAqua : NSAppearanceNameDarkAqua];
    _fullScreenTitleLabel.appearance = self.appearance;

    [self updateTitlebar];
    if (_waitingButton != nil) {
        _waitingButton.appearance = self.appearance;
        [_waitingButton refreshAppearance];
    }
}

- (void)styleTabBarInContainer:(NSView *)container
{
    if (!_titlebarTabs || _titlebarColor == nil || container == nil)
        return;

    CGFloat r = 0, g = 0, b = 0, a = 1;
    [[_titlebarColor colorUsingColorSpace:NSColorSpace.sRGBColorSpace]
        getRed:&r green:&g blue:&b alpha:&a];
    const BOOL light = .299 * r + .587 * g + .114 * b > .5;

    NSView *subdued = find_view_suffix(container, @"NSSubduedGlassEffectView");
    NSView *track = find_view(container, @"NSTabBarTrackView");
    if (subdued != nil) {
        subdued.subviews.firstObject.alphaValue = 0.0;
        if (track != nil) {
            track.wantsLayer = YES;
            const CGFloat h = NSHeight(track.bounds);
            track.layer.cornerRadius = h > 0 ? h * 0.5 : 14.0;
            track.layer.cornerCurve = kCACornerCurveContinuous;
            track.layer.masksToBounds = YES;
            track.layer.backgroundColor = (light
                ? [NSColor.blackColor colorWithAlphaComponent:0.05]
                : [NSColor.whiteColor colorWithAlphaComponent:0.06]).CGColor;
            track.layer.borderWidth = 0.5;
            track.layer.borderColor = (light
                ? [NSColor.blackColor colorWithAlphaComponent:0.08]
                : [NSColor.whiteColor colorWithAlphaComponent:0.08]).CGColor;
        }
    }

    NSView *tabBar = find_view(container, @"NSTabBar");
    if (tabBar != nil) {
        NSColor *opaqueBg = [NSColor colorWithSRGBRed:r green:g blue:b alpha:1.0];
        NSColor *white = [NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:1.0];
        NSColor *blended = [opaqueBg blendedColorWithFraction:(light ? 0.25 : 0.16) ofColor:white];
        NSColor *tabTint = [(blended != nil ? blended : opaqueBg)
            colorWithAlphaComponent:(light ? 0.80 : 0.75)];
        if (subdued == nil && track != nil)
            tint_glass_views(track, [opaqueBg colorWithAlphaComponent:0.45]);
        tint_tab_buttons(tabBar, tabTint);
    }
}

- (void)updateTitlebar
{
    if (!_titlebarTabs || _titlebarColor == nil)
        return;

    if (self.opaque)
        self.backgroundColor = _titlebarColor;

    NSView *titlebar = [self titlebarView];
    if (titlebar == nil)
        return;

    titlebar.wantsLayer = YES;
    titlebar.layer.backgroundColor = _titlebarColor.CGColor;

    NSView *container = find_superview(titlebar, @"NSTitlebarContainerView");
    if (container == nil)
        container = titlebar;

    /* It has a color of its own */
    find_view(container, @"NSTitlebarBackgroundView").hidden = YES;

    [self styleTabBarInContainer:container];

    /* AppKit resets the tab bar's glass after layout / adding tabs */
    if (@available(macOS 26, *)) {
        __weak FootWindow *weak_self = self;
        __weak NSView *weak_container = container;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            [weak_self styleTabBarInContainer:weak_container];
        });
    }
}

- (void)waitingButtonPressed:(id)sender
{
    switcher_toggle();
}

- (void)setWaitingState:(enum status_state)state count:(NSUInteger)count detail:(NSString *)detail
{
    const BOOL same_detail = (_waitingDetail == detail) ||
        (_waitingDetail != nil && [detail isEqualToString:_waitingDetail]);
    if (_waitingReady && _waitingState == state && _waitingCount == count && same_detail)
        return;

    _waitingState = state;
    _waitingCount = count;
    _waitingDetail = [detail copy];
    [self updateWaitingIndicator];
}

- (void)updateWaitingIndicator
{
    if (_waitingButton == nil) {
        FootSwitcherButton *btn = [[FootSwitcherButton alloc] initWithFrame:NSZeroRect];
        btn.compact = !_titlebarTabs;
        btn.target = self;
        btn.action = @selector(waitingButtonPressed:);
        _waitingButton = btn;
    }

    const BOOL waiting = _waitingCount > 0 && _waitingState != STATUS_NONE;
    _waitingButton.badgeCount = waiting ? _waitingCount : 0;
    if (waiting) {
        _waitingButton.toolTip = _waitingDetail.length > 0
            ? [NSString stringWithFormat:@"Switch Terminal (⌘P) · %@", _waitingDetail]
            : @"Switch Terminal (⌘P)";
        _waitingButton.accessibilityLabel = _waitingDetail.length > 0
            ? [NSString stringWithFormat:@"Switch Terminal, %@", _waitingDetail]
            : @"Switch Terminal";
        _waitingButton.accessibilityHelp = @"⌘P";
    } else {
        _waitingButton.toolTip = @"Switch Terminal (⌘P)";
        _waitingButton.accessibilityLabel = @"Switch Terminal";
        _waitingButton.accessibilityHelp = @"⌘P";
    }
    _waitingButton.appearance = self.appearance;
    [_waitingButton refreshAppearance];

    const CGFloat btnW = [_waitingButton preferredWidth];
    const CGFloat btnH = [_waitingButton preferredHeight];
    if (_titlebarTabs) {
        NSView *titlebar = [self titlebarView];
        if (titlebar == nil)
            return;

        if (_waitingButton.superview != titlebar) {
            [_waitingButton removeFromSuperview];
            [titlebar addSubview:_waitingButton];
            _waitingWidth = [_waitingButton.widthAnchor constraintEqualToConstant:btnW];
            [NSLayoutConstraint activateConstraints:@[
                [_waitingButton.leftAnchor constraintEqualToAnchor:titlebar.leftAnchor
                                                          constant:WINDOW_BUTTONS_WIDTH + 14],
                [_waitingButton.centerYAnchor constraintEqualToAnchor:titlebar.centerYAnchor],
                _waitingWidth,
                [_waitingButton.heightAnchor constraintEqualToConstant:btnH],
            ]];
        } else if (_waitingWidth != nil) {
            _waitingWidth.constant = btnW;
        }
        const CGFloat leftOffset = [self tabBarLeftOffset];
        if (_tabBarLeft != nil)
            _tabBarLeft.constant = leftOffset;
        if (_fullScreenTitleLeft != nil)
            _fullScreenTitleLeft.constant = leftOffset + 10;
        _waitingButton.hidden = NO;
    } else {
        if (_waitingAccessory == nil) {
            NSView *wrap = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, btnW + 12, 28)];
            [_waitingButton removeFromSuperview];
            [wrap addSubview:_waitingButton];
            _waitingWidth = [_waitingButton.widthAnchor constraintEqualToConstant:btnW];
            [NSLayoutConstraint activateConstraints:@[
                [_waitingButton.centerYAnchor constraintEqualToAnchor:wrap.centerYAnchor],
                [_waitingButton.leadingAnchor constraintEqualToAnchor:wrap.leadingAnchor constant:4],
                [_waitingButton.trailingAnchor constraintEqualToAnchor:wrap.trailingAnchor constant:-8],
                _waitingWidth,
                [_waitingButton.heightAnchor constraintEqualToConstant:btnH],
            ]];

            NSTitlebarAccessoryViewController *acc = [[NSTitlebarAccessoryViewController alloc] init];
            acc.view = wrap;
            acc.layoutAttribute = NSLayoutAttributeRight;
            _waitingAccessory = acc;
            [self addTitlebarAccessoryViewController:acc];
        } else if (_waitingWidth != nil) {
            _waitingWidth.constant = btnW;
        }
        _waitingButton.hidden = NO;
    }
    _waitingReady = YES;
}

@end

/*
 * Interface (app.h)
 */

NSWindow *
tabs_window_create(NSRect content_rect, bool titlebar_tabs)
{
    return [[FootWindow alloc] initWithContentRect:content_rect titlebarTabs:titlebar_tabs];
}

void
tabs_window_set_status(NSWindow *window, int state, int progress, NSString *tip)
{
    if ([window isKindOfClass:[FootWindow class]])
        [(FootWindow *)window setStatus:state progress:progress toolTip:tip];
}

void
tabs_window_set_waiting(NSWindow *window, int state, NSUInteger count, NSString *detail)
{
    if ([window isKindOfClass:[FootWindow class]])
        [(FootWindow *)window setWaitingState:state count:count detail:detail];
}

void
tabs_window_set_icon(NSWindow *window, int icon_kind)
{
    if ([window isKindOfClass:[FootWindow class]])
        [(FootWindow *)window setProgramIcon:(FootProgramIconKind)icon_kind];
}

void
tabs_window_colors_changed(struct wl_window *win)
{
    NSWindow *window = (__bridge NSWindow *)win->nswindow;
    FootSplitView *splits = (__bridge FootSplitView *)win->splits;
    if (![window isKindOfClass:[FootWindow class]] || splits == nil || splits.focused != win)
        return;

    const struct terminal *term = win->term;
    const uint32_t bg = term->colors.bg;
    const bool transparent = term->colors.alpha < 0xffff && !win->is_fullscreen;

    [(FootWindow *)window setTitlebarColor:[NSColor
        colorWithSRGBRed:((bg >> 16) & 0xff) / 255.
                   green:((bg >> 8) & 0xff) / 255.
                    blue:(bg & 0xff) / 255.
                   alpha:transparent ? term->colors.alpha / 65535. : 1.]];
}
