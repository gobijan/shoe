#import "app.h"
#import "modal.h"

#import <QuartzCore/QuartzCore.h>
#import <UserNotifications/UserNotifications.h>

#include <stdlib.h>

#include "agents-install.h"
#include "status.h"

/*
 * First-run onboarding wizard (Shoe > Welcome to Shoe…).
 *
 * Shown once when launched as Shoe.app on a fresh machine (no shoe.ini or
 * foot.ini yet, and never during smoke/isolated test runs). Completion is
 * recorded in NSUserDefaults so shoe.ini stays clean and user-owned.
 * Every appearance/theme choice writes directly to shoe.ini and previews live.
 */

static NSString *const onboarding_done_key = @"ShoeOnboardingCompleted";

static NSColor *
hex_color(NSString *hex, NSColor *fallback)
{
    if (hex.length != 6)
        return fallback;
    unsigned int rgb = 0;
    NSScanner *scanner = [NSScanner scannerWithString:hex];
    if (![scanner scanHexInt:&rgb])
        return fallback;
    return [NSColor colorWithSRGBRed:((rgb >> 16) & 0xFF) / 255.0
                               green:((rgb >> 8) & 0xFF) / 255.0
                                blue:(rgb & 0xFF) / 255.0
                               alpha:1.0];
}

static NSString *
pretty_theme_name(NSString *slug)
{
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSString *p in [slug componentsSeparatedByString:@"-"]) {
        if ([p isEqualToString:@"tokyonight"])
            [parts addObject:@"Tokyo Night"];
        else if (p.length > 0)
            [parts addObject:[p capitalizedString]];
    }
    return [parts componentsJoinedByString:@" "];
}

static BOOL
in_app_bundle(void)
{
    NSBundle *b = NSBundle.mainBundle;
    return b.bundleIdentifier.length > 0 && [b.bundlePath hasSuffix:@".app"];
}

static NSArray<NSString *> *
detect_agents(BOOL *allInstalled)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    const char *test_home = getenv("SHOE_AGENTS_HOME");
    NSString *home = (test_home != NULL && test_home[0] == '/')
        ? @(test_home) : NSHomeDirectory();
    const BOOL test = (test_home != NULL && test_home[0] == '/');

    NSString *(^resolve)(const char *, NSString *) = ^NSString *(const char *env, NSString *rel) {
        if (!test && env != NULL) {
            const char *v = getenv(env);
            if (v != NULL && v[0] == '/')
                return @(v);
        }
        return [home stringByAppendingPathComponent:rel];
    };

    NSString *claude = resolve("CLAUDE_CONFIG_DIR", @".claude");
    NSString *codex = resolve("CODEX_HOME", @".codex");
    NSString *opencode = resolve(NULL, @".config/opencode");
    NSString *pi = resolve(NULL, @".pi");

    NSMutableArray<NSString *> *found = [NSMutableArray array];
    BOOL hasClaude = NO, hasShared = NO;
    if ([fm fileExistsAtPath:claude]) { [found addObject:@"Claude Code"]; hasClaude = YES; }
    if ([fm fileExistsAtPath:codex]) { [found addObject:@"Codex"]; hasShared = YES; }
    if ([fm fileExistsAtPath:opencode]) { [found addObject:@"opencode"]; hasShared = YES; }
    if ([fm fileExistsAtPath:pi]) { [found addObject:@"Pi"]; hasShared = YES; }

    if (allInstalled != NULL) {
        BOOL ok = found.count > 0;
        if (hasClaude) {
            NSString *p = [claude stringByAppendingPathComponent:@"skills/shoe/SKILL.md"];
            NSString *t = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:nil];
            ok &= [t containsString:@"<!-- Shoe:"];
        }
        if (hasShared) {
            NSString *p = [home stringByAppendingPathComponent:@".agents/skills/shoe/SKILL.md"];
            NSString *t = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:nil];
            ok &= [t containsString:@"<!-- Shoe:"];
        }
        *allInstalled = ok;
    }
    return found;
}

static BOOL
cli_in_path(void)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    return [fm isExecutableFileAtPath:@"/opt/homebrew/bin/shoe"] ||
           [fm isExecutableFileAtPath:@"/usr/local/bin/shoe"];
}

/*
 * Mini terminal swatch button for Step 2 (Look & Feel)
 */
@interface FootThemeSwatchButton : NSButton
@property (nonatomic, copy) NSString *themeSlug;
@property (nonatomic) BOOL chosen;
- (instancetype)initWithSlug:(NSString *)slug colors:(NSDictionary<NSString *, NSString *> *)colors;
@end

@implementation FootThemeSwatchButton {
    NSColor *_bg;
    NSColor *_fg;
    NSArray<NSColor *> *_dots;
    NSTrackingArea *_tracking;
    BOOL _hovered;
}

- (instancetype)initWithSlug:(NSString *)slug colors:(NSDictionary<NSString *, NSString *> *)colors
{
    self = [super initWithFrame:NSZeroRect];
    if (self == nil)
        return nil;

    _themeSlug = [slug copy];
    _bg = hex_color(colors[@"background"], [NSColor colorWithSRGBRed:0.06 green:0.06 blue:0.07 alpha:1.0]);
    _fg = hex_color(colors[@"foreground"], NSColor.whiteColor);
    NSMutableArray<NSColor *> *dots = [NSMutableArray array];
    for (int i = 1; i <= 6; i++) {
        NSString *k = [NSString stringWithFormat:@"regular%d", i];
        NSColor *c = hex_color(colors[k], nil);
        if (c != nil)
            [dots addObject:c];
    }
    _dots = dots;

    self.bordered = NO;
    self.title = pretty_theme_name(slug);
    self.accessibilityLabel = [NSString stringWithFormat:@"%@ theme", self.title];
    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.wantsLayer = YES;
    self.layer.cornerRadius = 10.0;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.layer.masksToBounds = YES;
    [self setButtonType:NSButtonTypeMomentaryChange];
    [self.heightAnchor constraintEqualToConstant:70.0].active = YES;
    return self;
}

- (BOOL)isFlipped
{
    return YES;
}

- (void)setChosen:(BOOL)chosen
{
    _chosen = chosen;
    self.accessibilityValue = chosen ? @"Selected" : @"";
    [self setNeedsDisplay:YES];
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

- (void)mouseEntered:(NSEvent *)event { _hovered = YES; [self setNeedsDisplay:YES]; }
- (void)mouseExited:(NSEvent *)event { _hovered = NO; [self setNeedsDisplay:YES]; }

- (void)drawRect:(NSRect)dirtyRect
{
    const NSRect r = self.bounds;
    const BOOL dark = modal_is_dark(self.effectiveAppearance);

    /* Outer card container */
    const NSRect card = NSInsetRect(r, 0.75, 0.75);
    NSBezierPath *cardPath = [NSBezierPath bezierPathWithRoundedRect:card xRadius:9.25 yRadius:9.25];
    [(dark
        ? [NSColor.whiteColor colorWithAlphaComponent:_hovered ? 0.09 : 0.045]
        : [NSColor.blackColor colorWithAlphaComponent:_hovered ? 0.07 : 0.035]) setFill];
    [cardPath fill];

    /* Terminal preview box */
    const NSRect preview = NSMakeRect(5.0, 5.0, NSWidth(r) - 10.0, 41.0);
    NSBezierPath *pPath = [NSBezierPath bezierPathWithRoundedRect:preview xRadius:6.0 yRadius:6.0];
    [_bg setFill];
    [pPath fill];

    NSBezierPath *pBorder = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(preview, 0.25, 0.25)
                                                            xRadius:5.75 yRadius:5.75];
    pBorder.lineWidth = 0.5;
    [[NSColor.whiteColor colorWithAlphaComponent:0.12] setStroke];
    [pBorder stroke];

    /* "Aa ~/" glyph sample */
    [@"Aa" drawAtPoint:NSMakePoint(12.0, 10.0)
        withAttributes:@{
            NSFontAttributeName: [NSFont systemFontOfSize:13.0 weight:NSFontWeightSemibold],
            NSForegroundColorAttributeName: _fg,
        }];
    [@"~/" drawAtPoint:NSMakePoint(33.0, 11.5)
        withAttributes:@{
            NSFontAttributeName: [NSFont monospacedSystemFontOfSize:11.0 weight:NSFontWeightMedium],
            NSForegroundColorAttributeName: [_fg colorWithAlphaComponent:0.65],
        }];

    /* ANSI palette dots */
    const CGFloat dotSz = 6.5;
    const CGFloat gap = 3.5;
    CGFloat dx = 12.0;
    const CGFloat dy = 33.5;
    for (NSColor *c in _dots) {
        if (dx + dotSz > NSMaxX(preview) - 8.0)
            break;
        [c setFill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(dx, dy, dotSz, dotSz)] fill];
        dx += dotSz + gap;
    }

    /* Theme title */
    NSMutableParagraphStyle *para = [[NSMutableParagraphStyle alloc] init];
    para.alignment = NSTextAlignmentCenter;
    para.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.title drawInRect:NSMakeRect(4.0, 50.0, NSWidth(r) - 8.0, 15.0)
            withAttributes:@{
                NSFontAttributeName: [NSFont systemFontOfSize:10.5
                                                       weight:_chosen ? NSFontWeightSemibold : NSFontWeightRegular],
                NSForegroundColorAttributeName: _chosen ? NSColor.labelColor : NSColor.secondaryLabelColor,
                NSParagraphStyleAttributeName: para,
            }];

    /* Selection border */
    if (_chosen) {
        cardPath.lineWidth = 1.5;
        [(dark
            ? [NSColor colorWithSRGBRed:0.96 green:0.96 blue:0.955 alpha:0.90]
            : [NSColor colorWithSRGBRed:0.06 green:0.06 blue:0.07 alpha:0.88]) setStroke];
        [cardPath stroke];
    } else {
        cardPath.lineWidth = 0.5;
        [(dark
            ? [NSColor.whiteColor colorWithAlphaComponent:_hovered ? 0.18 : 0.08]
            : [NSColor.blackColor colorWithAlphaComponent:_hovered ? 0.18 : 0.08]) setStroke];
        [cardPath stroke];
    }
}

@end

/*
 * Quiet step-progress indicator dots (4 steps)
 */
@interface FootStepDots : NSView
@property (nonatomic) NSInteger currentStep;
@property (nonatomic) NSInteger totalSteps;
@end

@implementation FootStepDots

- (NSSize)intrinsicContentSize
{
    return NSMakeSize(self.totalSteps * 6.0 + MAX(0, self.totalSteps - 1) * 7.0 + 10.0, 8.0);
}

- (void)drawRect:(NSRect)dirtyRect
{
    const CGFloat h = 5.5;
    const CGFloat gap = 6.5;
    CGFloat totalW = 0;
    for (NSInteger i = 0; i < self.totalSteps; i++)
        totalW += (i == self.currentStep ? 16.0 : h) + (i > 0 ? gap : 0);

    CGFloat x = (NSWidth(self.bounds) - totalW) * 0.5;
    const CGFloat y = (NSHeight(self.bounds) - h) * 0.5;
    for (NSInteger i = 0; i < self.totalSteps; i++) {
        const CGFloat w = (i == self.currentStep) ? 16.0 : h;
        [[NSColor.labelColor colorWithAlphaComponent:(i == self.currentStep) ? 0.85 : 0.22] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(x, y, w, h)
                                         xRadius:h * 0.5 yRadius:h * 0.5] fill];
        x += w + gap;
    }
}

@end

/*
 * Compact segmented pill toggle (e.g. Auto / Light / Dark)
 */
@interface FootSegmentGroup : NSView
@property (nonatomic, copy) NSString *selectedKey;
@property (nonatomic, copy) void (^onChange)(NSString *key);
- (instancetype)initWithItems:(NSArray<NSArray<NSString *> *> *)items;
@end

@implementation FootSegmentGroup {
    NSArray<FootModalButton *> *_buttons;
}

- (instancetype)initWithItems:(NSArray<NSArray<NSString *> *> *)items
{
    self = [super initWithFrame:NSZeroRect];
    if (self == nil)
        return nil;

    self.wantsLayer = YES;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.layer.cornerRadius = 9.0;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.layer.borderWidth = 0.5;

    NSMutableArray<FootModalButton *> *btns = [NSMutableArray array];
    for (NSArray<NSString *> *pair in items) {
        FootModalButton *b = [FootModalButton buttonWithTitle:pair[1]
                                                        style:FootModalButtonGhost
                                                       target:self
                                                       action:@selector(pick:)];
        b.identifier = pair[0];
        b.layer.cornerRadius = 7.0;
        b.layer.cornerCurve = kCACornerCurveContinuous;
        b.layer.masksToBounds = YES;
        [b.heightAnchor constraintEqualToConstant:26.0].active = YES;
        [btns addObject:b];
    }
    _buttons = btns;

    NSStackView *row = [NSStackView stackViewWithViews:btns];
    row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    row.distribution = NSStackViewDistributionFillEqually;
    row.spacing = 2.0;
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:row];
    [NSLayoutConstraint activateConstraints:@[
        [row.topAnchor constraintEqualToAnchor:self.topAnchor constant:2.0],
        [row.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-2.0],
        [row.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:2.0],
        [row.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-2.0],
    ]];

    [self refreshAppearance];
    return self;
}

- (void)setSelectedKey:(NSString *)selectedKey
{
    _selectedKey = [selectedKey copy];
    [self refreshAppearance];
}

- (void)pick:(FootModalButton *)sender
{
    if ([sender.identifier isEqualToString:_selectedKey])
        return;
    _selectedKey = [sender.identifier copy];
    [self refreshAppearance];
    if (self.onChange != nil)
        self.onChange(_selectedKey);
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
            ? [NSColor.blackColor colorWithAlphaComponent:0.24]
            : [NSColor.blackColor colorWithAlphaComponent:0.045]).CGColor;
        self.layer.borderColor = (dark
            ? [NSColor.whiteColor colorWithAlphaComponent:0.08]
            : [NSColor.blackColor colorWithAlphaComponent:0.075]).CGColor;

        for (FootModalButton *b in _buttons) {
            const BOOL active = [b.identifier isEqualToString:_selectedKey];
            b.layer.backgroundColor = active
                ? (dark
                    ? [NSColor.whiteColor colorWithAlphaComponent:0.14]
                    : NSColor.whiteColor).CGColor
                : NSColor.clearColor.CGColor;
            b.layer.borderWidth = active ? 0.5 : 0.0;
            b.layer.borderColor = active
                ? (dark
                    ? [NSColor.whiteColor colorWithAlphaComponent:0.14]
                    : [NSColor.blackColor colorWithAlphaComponent:0.09]).CGColor
                : NSColor.clearColor.CGColor;

            NSMutableParagraphStyle *para = [[NSMutableParagraphStyle alloc] init];
            para.alignment = NSTextAlignmentCenter;
            b.attributedTitle = [[NSAttributedString alloc]
                initWithString:b.title
                    attributes:@{
                        NSFontAttributeName: [NSFont systemFontOfSize:11.5
                                                               weight:active ? NSFontWeightSemibold : NSFontWeightRegular],
                        NSForegroundColorAttributeName: active ? NSColor.labelColor : NSColor.secondaryLabelColor,
                        NSParagraphStyleAttributeName: para,
                    }];
        }
    }];
}

@end

@interface FootOnboardingController : NSObject <NSWindowDelegate>
@end

@implementation FootOnboardingController {
    FootModalPanel *_panel;
    FootAmbientBackdrop *_backdrop;
    NSView *_contentHost;
    FootStepDots *_dots;
    FootModalButton *_backBtn;
    FootModalButton *_skipBtn;
    FootModalButton *_nextBtn;

    NSInteger _step;
    NSArray<FootThemeSwatchButton *> *_swatches;
    FootModalButton *_agentsBtn;
    NSTextField *_agentsSubtitle;
    FootModalButton *_cliBtn;
    FootModalButton *_notifBtn;
    FootModalButton *_copyPromptBtn;
    NSUInteger _copyGen;
}

static const NSInteger kTotalSteps = 4;

- (void)buildPanel
{
    _panel = [[FootModalPanel alloc] initWithWidth:540.0];
    _panel.delegate = self;
    _panel.accessibilityTitle = @"Welcome to Shoe";
    __weak FootOnboardingController *weakSelf = self;
    _panel.onCancel = ^{
        [weakSelf finish:nil];
    };

    NSView *surface = _panel.surface;

    _backdrop = [[FootAmbientBackdrop alloc] initWithFrame:NSZeroRect];
    _backdrop.translatesAutoresizingMaskIntoConstraints = NO;
    [surface addSubview:_backdrop];

    _contentHost = [[NSView alloc] initWithFrame:NSZeroRect];
    _contentHost.translatesAutoresizingMaskIntoConstraints = NO;
    [surface addSubview:_contentHost];

    NSView *divider = modal_hairline();
    [surface addSubview:divider];

    NSView *footer = [[NSView alloc] initWithFrame:NSZeroRect];
    footer.translatesAutoresizingMaskIntoConstraints = NO;
    [surface addSubview:footer];

    _backBtn = [FootModalButton buttonWithTitle:@"Back"
                                          style:FootModalButtonSecondary
                                         target:self
                                         action:@selector(goBack:)];
    _skipBtn = [FootModalButton buttonWithTitle:@"Skip for now"
                                          style:FootModalButtonGhost
                                         target:self
                                         action:@selector(finish:)];
    _nextBtn = [FootModalButton buttonWithTitle:@"Get Started →"
                                          style:FootModalButtonPrimary
                                         target:self
                                         action:@selector(goNext:)];
    _nextBtn.keyEquivalent = @"\r";

    _dots = [[FootStepDots alloc] initWithFrame:NSZeroRect];
    _dots.totalSteps = kTotalSteps;
    _dots.translatesAutoresizingMaskIntoConstraints = NO;

    [footer addSubview:_backBtn];
    [footer addSubview:_skipBtn];
    [footer addSubview:_dots];
    [footer addSubview:_nextBtn];

    [NSLayoutConstraint activateConstraints:@[
        [_backdrop.topAnchor constraintEqualToAnchor:surface.topAnchor],
        [_backdrop.leadingAnchor constraintEqualToAnchor:surface.leadingAnchor],
        [_backdrop.trailingAnchor constraintEqualToAnchor:surface.trailingAnchor],
        [_backdrop.bottomAnchor constraintEqualToAnchor:divider.topAnchor],

        [_contentHost.topAnchor constraintEqualToAnchor:surface.topAnchor constant:28.0],
        [_contentHost.leadingAnchor constraintEqualToAnchor:surface.leadingAnchor constant:28.0],
        [_contentHost.trailingAnchor constraintEqualToAnchor:surface.trailingAnchor constant:-28.0],

        [divider.topAnchor constraintEqualToAnchor:_contentHost.bottomAnchor constant:24.0],
        [divider.leadingAnchor constraintEqualToAnchor:surface.leadingAnchor],
        [divider.trailingAnchor constraintEqualToAnchor:surface.trailingAnchor],

        [footer.topAnchor constraintEqualToAnchor:divider.bottomAnchor constant:14.0],
        [footer.bottomAnchor constraintEqualToAnchor:surface.bottomAnchor constant:-14.0],
        [footer.leadingAnchor constraintEqualToAnchor:surface.leadingAnchor constant:18.0],
        [footer.trailingAnchor constraintEqualToAnchor:surface.trailingAnchor constant:-18.0],
        [footer.heightAnchor constraintEqualToConstant:36.0],

        [_backBtn.leadingAnchor constraintEqualToAnchor:footer.leadingAnchor],
        [_backBtn.centerYAnchor constraintEqualToAnchor:footer.centerYAnchor],
        [_backBtn.widthAnchor constraintGreaterThanOrEqualToConstant:88.0],

        [_skipBtn.leadingAnchor constraintEqualToAnchor:footer.leadingAnchor],
        [_skipBtn.centerYAnchor constraintEqualToAnchor:footer.centerYAnchor],

        [_dots.centerXAnchor constraintEqualToAnchor:footer.centerXAnchor],
        [_dots.centerYAnchor constraintEqualToAnchor:footer.centerYAnchor],

        [_nextBtn.trailingAnchor constraintEqualToAnchor:footer.trailingAnchor],
        [_nextBtn.centerYAnchor constraintEqualToAnchor:footer.centerYAnchor],
        [_nextBtn.widthAnchor constraintGreaterThanOrEqualToConstant:136.0],
    ]];
}

- (NSTextField *)makeHeading:(NSString *)text size:(CGFloat)size
{
    NSTextField *l = [NSTextField labelWithString:text];
    l.alignment = NSTextAlignmentCenter;
    l.attributedStringValue = [[NSAttributedString alloc]
        initWithString:text
            attributes:@{
                NSFontAttributeName: [NSFont systemFontOfSize:size weight:NSFontWeightSemibold],
                NSForegroundColorAttributeName: NSColor.labelColor,
                NSKernAttributeName: @(-0.3),
            }];
    return l;
}

- (NSTextField *)makeSubtitle:(NSString *)text
{
    NSTextField *l = [NSTextField wrappingLabelWithString:text];
    l.alignment = NSTextAlignmentCenter;
    l.font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightRegular];
    l.textColor = NSColor.secondaryLabelColor;
    l.selectable = NO;
    l.preferredMaxLayoutWidth = 420.0;
    return l;
}

- (NSView *)buildWelcomeStep
{
    NSImageView *icon = modal_icon_view(88.0);
    NSTextField *title = [self makeHeading:@"Welcome to Shoe" size:22.0];
    NSTextField *sub = [self makeSubtitle:
        @"A fast, native macOS terminal with persistent sessions, native tabs and splits, "
         "and effortless SSH remotes."];

    NSStackView *stack = [NSStackView stackViewWithViews:@[icon, title, sub]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeCenterX;
    stack.spacing = 12.0;
    stack.edgeInsets = NSEdgeInsetsMake(26.0, 0, 22.0, 0);
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [stack setCustomSpacing:18.0 afterView:icon];
    return stack;
}

- (NSView *)buildLookAndFeelStep
{
    NSTextField *title = [self makeHeading:@"Make Shoe yours" size:19.0];
    NSTextField *sub = [self makeSubtitle:
        @"Changes preview live and write straight to ~/.config/shoe/shoe.ini."];

    FootModalCardView *card = [[FootModalCardView alloc] initWithFrame:NSZeroRect];

    NSTextField *appLabel = [NSTextField labelWithString:@"Appearance"];
    appLabel.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
    appLabel.textColor = NSColor.secondaryLabelColor;

    FootSegmentGroup *appearanceSeg = [[FootSegmentGroup alloc] initWithItems:@[
        @[@"auto", @"Auto"], @[@"light", @"Light"], @[@"dark", @"Dark"]]];
    appearanceSeg.selectedKey = @"auto";
    appearanceSeg.onChange = ^(NSString *key) {
        themes_set_appearance_mode(key);
    };

    NSTextField *tabLabel = [NSTextField labelWithString:@"Tab bar"];
    tabLabel.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
    tabLabel.textColor = NSColor.secondaryLabelColor;

    FootSegmentGroup *tabSeg = [[FootSegmentGroup alloc] initWithItems:@[
        @[@"tabs", @"Titlebar"], @[@"native", @"Below"]]];
    tabSeg.selectedKey = @"tabs";
    tabSeg.onChange = ^(NSString *key) {
        FootIni *ini = [FootIni load:YES];
        if (ini != nil) {
            [ini set:@"macos-titlebar-style" in:@"main" to:key];
            if ([ini save])
                app_reload_config();
        }
    };

    NSStackView *leftCol = [NSStackView stackViewWithViews:@[appLabel, appearanceSeg]];
    leftCol.orientation = NSUserInterfaceLayoutOrientationVertical;
    leftCol.alignment = NSLayoutAttributeLeading;
    leftCol.spacing = 6.0;
    [appearanceSeg.widthAnchor constraintEqualToAnchor:leftCol.widthAnchor].active = YES;

    NSStackView *rightCol = [NSStackView stackViewWithViews:@[tabLabel, tabSeg]];
    rightCol.orientation = NSUserInterfaceLayoutOrientationVertical;
    rightCol.alignment = NSLayoutAttributeLeading;
    rightCol.spacing = 6.0;
    [tabSeg.widthAnchor constraintEqualToAnchor:rightCol.widthAnchor].active = YES;

    NSMutableArray<NSView *> *topCols = [NSMutableArray arrayWithObject:leftCol];
    if (@available(macOS 26, *))
        [topCols addObject:rightCol];
    NSStackView *topRow = [NSStackView stackViewWithViews:topCols];
    topRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    topRow.distribution = NSStackViewDistributionFillEqually;
    topRow.spacing = 14.0;

    NSTextField *themeLabel = [NSTextField labelWithString:@"Theme"];
    themeLabel.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
    themeLabel.textColor = NSColor.secondaryLabelColor;

    NSArray<NSString *> *curated = @[
        @"grok-night", @"grok-day", @"modus-vivendi", @"modus-operandi",
        @"tokyonight-night", @"catppuccin-mocha", @"nord", @"gruvbox-dark",
    ];
    NSString *current = themes_current_name();
    NSMutableArray<FootThemeSwatchButton *> *swatches = [NSMutableArray array];
    for (NSString *slug in curated) {
        NSDictionary<NSString *, NSString *> *colors = themes_read_colors(slug);
        if (colors == nil)
            continue;
        FootThemeSwatchButton *btn = [[FootThemeSwatchButton alloc] initWithSlug:slug colors:colors];
        btn.target = self;
        btn.action = @selector(selectTheme:);
        btn.chosen = current != nil && [current isEqualToString:slug];
        [swatches addObject:btn];
    }
    _swatches = swatches;

    NSMutableArray<NSView *> *gridRows = [NSMutableArray array];
    for (NSUInteger i = 0; i < swatches.count; i += 4) {
        NSUInteger len = MIN(4, swatches.count - i);
        NSStackView *r = [NSStackView stackViewWithViews:[swatches subarrayWithRange:NSMakeRange(i, len)]];
        r.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        r.distribution = NSStackViewDistributionFillEqually;
        r.spacing = 8.0;
        [gridRows addObject:r];
    }

    NSStackView *grid = [NSStackView stackViewWithViews:gridRows];
    grid.orientation = NSUserInterfaceLayoutOrientationVertical;
    grid.spacing = 8.0;
    for (NSView *r in gridRows)
        [r.widthAnchor constraintEqualToAnchor:grid.widthAnchor].active = YES;

    NSStackView *cardStack = [NSStackView stackViewWithViews:@[
        topRow, modal_hairline(), themeLabel, grid]];
    cardStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    cardStack.alignment = NSLayoutAttributeLeading;
    cardStack.spacing = 12.0;
    cardStack.translatesAutoresizingMaskIntoConstraints = NO;
    [cardStack setCustomSpacing:8.0 afterView:themeLabel];
    [card addSubview:cardStack];

    [NSLayoutConstraint activateConstraints:@[
        [cardStack.topAnchor constraintEqualToAnchor:card.topAnchor constant:14.0],
        [cardStack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-14.0],
        [cardStack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14.0],
        [cardStack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14.0],
        [topRow.widthAnchor constraintEqualToAnchor:cardStack.widthAnchor],
        [grid.widthAnchor constraintEqualToAnchor:cardStack.widthAnchor],
    ]];
    for (NSView *v in cardStack.views) {
        if (![v isKindOfClass:[NSTextField class]])
            [v.widthAnchor constraintEqualToAnchor:cardStack.widthAnchor].active = YES;
    }

    NSStackView *stack = [NSStackView stackViewWithViews:@[title, sub, card]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeCenterX;
    stack.spacing = 8.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [stack setCustomSpacing:18.0 afterView:sub];
    [card.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;
    return stack;
}

- (NSView *)integrationRowWithSymbol:(NSString *)symbol
                               title:(NSString *)title
                            subtitle:(NSString *)subtitle
                         subtitleOut:(NSTextField **)subtitleOut
                              button:(FootModalButton *)button
{
    FootModalCardView *card = [[FootModalCardView alloc] initWithFrame:NSZeroRect];

    NSImageView *icon = [[NSImageView alloc] initWithFrame:NSZeroRect];
    icon.translatesAutoresizingMaskIntoConstraints = NO;
    NSImage *img = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil];
    NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration
        configurationWithPointSize:16.0 weight:NSFontWeightMedium];
    NSImage *configured = [img imageWithSymbolConfiguration:cfg];
    icon.image = configured != nil ? configured : img;
    icon.contentTintColor = NSColor.labelColor;
    [icon setAccessibilityElement:NO];

    NSTextField *t = [NSTextField labelWithString:title];
    t.font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightSemibold];
    t.textColor = NSColor.labelColor;

    NSTextField *s = [NSTextField wrappingLabelWithString:subtitle];
    s.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular];
    s.textColor = NSColor.secondaryLabelColor;
    s.selectable = NO;
    s.preferredMaxLayoutWidth = 280.0;
    if (subtitleOut != NULL)
        *subtitleOut = s;

    NSStackView *text = [NSStackView stackViewWithViews:@[t, s]];
    text.orientation = NSUserInterfaceLayoutOrientationVertical;
    text.alignment = NSLayoutAttributeLeading;
    text.spacing = 2.0;
    text.translatesAutoresizingMaskIntoConstraints = NO;

    [card addSubview:icon];
    [card addSubview:text];
    [card addSubview:button];

    [NSLayoutConstraint activateConstraints:@[
        [icon.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
        [icon.centerYAnchor constraintEqualToAnchor:card.centerYAnchor],
        [icon.widthAnchor constraintEqualToConstant:24.0],
        [icon.heightAnchor constraintEqualToConstant:24.0],

        [text.leadingAnchor constraintEqualToAnchor:icon.trailingAnchor constant:12.0],
        [text.topAnchor constraintEqualToAnchor:card.topAnchor constant:13.0],
        [text.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-13.0],
        [text.trailingAnchor constraintLessThanOrEqualToAnchor:button.leadingAnchor constant:-12.0],

        [button.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14.0],
        [button.centerYAnchor constraintEqualToAnchor:card.centerYAnchor],
        [button.widthAnchor constraintGreaterThanOrEqualToConstant:106.0],
    ]];
    return card;
}

- (NSView *)buildIntegrationsStep
{
    NSTextField *title = [self makeHeading:@"Tools & integrations" size:19.0];
    NSTextField *sub = [self makeSubtitle:
        @"Optional — everything here can also be configured later from the menu."];

    BOOL installed = NO;
    NSArray<NSString *> *found = detect_agents(&installed);
    NSString *agentSub = found.count > 0
        ? (installed
            ? [NSString stringWithFormat:@"Skill installed for %@.",
               [found componentsJoinedByString:@", "]]
            : [NSString stringWithFormat:@"Found %@. Lets agents drive tabs, splits, and status.",
               [found componentsJoinedByString:@", "]])
        : @"No local agents found (Claude Code, Codex, opencode, Pi).";

    _agentsBtn = [FootModalButton buttonWithTitle:installed ? @"Installed" : @"Install Skill"
                                            style:FootModalButtonSecondary
                                           target:self
                                           action:@selector(installAgents:)];
    _agentsBtn.enabled = found.count > 0 && !installed;
    NSTextField *aSub = nil;
    NSView *agentsCard = [self integrationRowWithSymbol:@"sparkles"
                                                  title:@"Coding Agent Skill"
                                               subtitle:agentSub
                                            subtitleOut:&aSub
                                                 button:_agentsBtn];
    _agentsSubtitle = aSub;

    const BOOL hasCli = cli_in_path();
    _cliBtn = [FootModalButton buttonWithTitle:hasCli ? @"Installed" : @"Copy Command"
                                         style:FootModalButtonSecondary
                                        target:self
                                        action:@selector(copyCliCommand:)];
    _cliBtn.enabled = !hasCli;
    NSView *cliCard = [self integrationRowWithSymbol:@"terminal"
                                               title:@"Command-Line Tool (shoe)"
                                            subtitle:hasCli
                                                ? @"Available in your PATH for shoe @ remote control."
                                                : @"Link shoe into /usr/local/bin to use shoe @ outside Shoe."
                                         subtitleOut:NULL
                                              button:_cliBtn];

    NSMutableArray<NSView *> *views = [NSMutableArray arrayWithObjects:
        title, sub, agentsCard, cliCard, nil];

    if (in_app_bundle()) {
        _notifBtn = [FootModalButton buttonWithTitle:@"Allow"
                                               style:FootModalButtonSecondary
                                              target:self
                                              action:@selector(requestNotifications:)];
        NSView *notifCard = [self integrationRowWithSymbol:@"bell"
                                                     title:@"Notifications"
                                                  subtitle:@"Get notified when long commands finish or an agent waits."
                                               subtitleOut:NULL
                                                    button:_notifBtn];
        [views addObject:notifCard];

        __weak FootOnboardingController *weakSelf = self;
        [UNUserNotificationCenter.currentNotificationCenter
            getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *s) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    FootOnboardingController *strong = weakSelf;
                    if (strong == nil || strong->_notifBtn == nil)
                        return;
                    if (s.authorizationStatus == UNAuthorizationStatusAuthorized ||
                        s.authorizationStatus == UNAuthorizationStatusProvisional)
                    {
                        strong->_notifBtn.title = @"Enabled";
                        strong->_notifBtn.enabled = NO;
                    }
                });
            }];
    }

    NSStackView *stack = [NSStackView stackViewWithViews:views];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeCenterX;
    stack.spacing = 10.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [stack setCustomSpacing:8.0 afterView:title];
    [stack setCustomSpacing:18.0 afterView:sub];
    for (NSView *v in views) {
        if ([v isKindOfClass:[FootModalCardView class]])
            [v.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;
    }
    return stack;
}

- (NSString *)migrationPrompt
{
    return @"Inspect my existing terminal configuration (Ghostty, iTerm2, Kitty, Alacritty, "
            "or tmux) and translate my font, theme preference, scrollback, and custom "
            "keybindings into ~/.config/shoe/shoe.ini. Show me a diff before writing anything.";
}

- (NSView *)buildMigrateStep
{
    NSTextField *title = [self makeHeading:@"Coming from another terminal?" size:19.0];
    NSTextField *sub = [self makeSubtitle:
        @"Paste this prompt into Claude Code, Codex, or opencode to translate your existing "
         "config into shoe.ini."];

    FootModalCardView *card = [[FootModalCardView alloc] initWithFrame:NSZeroRect];
    NSTextField *prompt = [NSTextField wrappingLabelWithString:[self migrationPrompt]];
    prompt.font = [NSFont monospacedSystemFontOfSize:11.5 weight:NSFontWeightRegular];
    prompt.textColor = NSColor.secondaryLabelColor;
    prompt.selectable = YES;
    prompt.preferredMaxLayoutWidth = 448.0;
    prompt.translatesAutoresizingMaskIntoConstraints = NO;

    _copyPromptBtn = [FootModalButton buttonWithTitle:@"Copy Prompt"
                                                style:FootModalButtonSecondary
                                               target:self
                                               action:@selector(copyMigrationPrompt:)];

    [card addSubview:prompt];
    [card addSubview:_copyPromptBtn];
    [NSLayoutConstraint activateConstraints:@[
        [prompt.topAnchor constraintEqualToAnchor:card.topAnchor constant:16.0],
        [prompt.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
        [prompt.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0],
        [_copyPromptBtn.topAnchor constraintEqualToAnchor:prompt.bottomAnchor constant:14.0],
        [_copyPromptBtn.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-14.0],
        [_copyPromptBtn.centerXAnchor constraintEqualToAnchor:card.centerXAnchor],
        [_copyPromptBtn.widthAnchor constraintGreaterThanOrEqualToConstant:156.0],
    ]];

    NSTextField *note = [NSTextField labelWithString:
        @"Already use foot? Shoe reads ~/.config/foot/foot.ini automatically."];
    note.alignment = NSTextAlignmentCenter;
    note.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular];
    note.textColor = NSColor.tertiaryLabelColor;

    NSStackView *stack = [NSStackView stackViewWithViews:@[title, sub, card, note]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeCenterX;
    stack.spacing = 10.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [stack setCustomSpacing:8.0 afterView:title];
    [stack setCustomSpacing:18.0 afterView:sub];
    [card.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;
    return stack;
}

- (void)renderStep:(NSInteger)step
{
    _step = MAX(0, MIN(kTotalSteps - 1, step));
    for (NSView *sub in [_contentHost.subviews copy])
        [sub removeFromSuperview];

    _swatches = nil;
    _agentsBtn = nil;
    _cliBtn = nil;
    _notifBtn = nil;
    _copyPromptBtn = nil;

    NSView *page = nil;
    switch (_step) {
    case 0: page = [self buildWelcomeStep]; break;
    case 1: page = [self buildLookAndFeelStep]; break;
    case 2: page = [self buildIntegrationsStep]; break;
    default: page = [self buildMigrateStep]; break;
    }

    [_contentHost addSubview:page];
    [NSLayoutConstraint activateConstraints:@[
        [page.topAnchor constraintEqualToAnchor:_contentHost.topAnchor],
        [page.bottomAnchor constraintEqualToAnchor:_contentHost.bottomAnchor],
        [page.leadingAnchor constraintEqualToAnchor:_contentHost.leadingAnchor],
        [page.trailingAnchor constraintEqualToAnchor:_contentHost.trailingAnchor],
    ]];

    _dots.currentStep = _step;
    [_dots setNeedsDisplay:YES];

    _skipBtn.hidden = (_step != 0);
    _backBtn.hidden = (_step == 0);
    _nextBtn.title = _step == 0 ? @"Get Started →"
        : _step == kTotalSteps - 1 ? @"Start Using Shoe" : @"Continue";

    _backdrop.particlesEnabled = (_step == 0);
    if (_step == 0)
        [_backdrop startAnimating];
    else
        [_backdrop stopAnimating];

    if (_panel.isVisible)
        [_panel fitToContent];
}

- (void)show
{
    if (_panel == nil)
        [self buildPanel];

    [self renderStep:0];
    [_panel centerOverWindow:nil];
    [NSApp activate];
    [_panel makeKeyAndOrderFront:nil];
    [_backdrop startAnimating];
}

- (void)goBack:(id)sender
{
    (void)sender;
    if (_step > 0)
        [self renderStep:_step - 1];
}

- (void)goNext:(id)sender
{
    if (_step < kTotalSteps - 1)
        [self renderStep:_step + 1];
    else
        [self finish:sender];
}

- (void)finish:(id)sender
{
    (void)sender;
    [NSUserDefaults.standardUserDefaults setBool:YES forKey:onboarding_done_key];
    [_backdrop stopAnimating];
    [_panel orderOut:nil];
}

- (void)selectTheme:(FootThemeSwatchButton *)sender
{
    themes_apply_name(sender.themeSlug);
    for (FootThemeSwatchButton *b in _swatches)
        b.chosen = (b == sender);
}

- (void)installAgents:(id)sender
{
    (void)sender;
    struct agents_set_up result;
    agents_install(&result);
    const size_t ready = result.ready_count;
    const size_t foreign = result.foreign_count;
    agents_install_free(&result);

    if (ready > 0) {
        _agentsBtn.title = @"Installed";
        _agentsBtn.enabled = NO;
        _agentsSubtitle.stringValue = foreign > 0
            ? @"Installed. An existing shoe skill for another agent was left untouched."
            : @"Skill installed. Active from your next agent session.";
    } else if (foreign > 0) {
        _agentsBtn.title = @"Skipped";
        _agentsBtn.enabled = NO;
        _agentsSubtitle.stringValue = @"An existing skill named shoe was left untouched.";
    } else {
        _agentsBtn.title = @"No Agents";
        _agentsBtn.enabled = NO;
    }
}

- (void)copyCliCommand:(id)sender
{
    (void)sender;
    NSString *cmd = @"ln -sf /Applications/Shoe.app/Contents/MacOS/shoe /usr/local/bin/shoe";
    NSPasteboard *pb = NSPasteboard.generalPasteboard;
    [pb clearContents];
    [pb setString:cmd forType:NSPasteboardTypeString];

    const NSUInteger gen = ++_copyGen;
    _cliBtn.title = @"Copied";
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (self->_copyGen == gen && self->_cliBtn != nil && self->_cliBtn.enabled)
            self->_cliBtn.title = @"Copy Command";
    });
}

- (void)requestNotifications:(id)sender
{
    (void)sender;
    if (!in_app_bundle())
        return;

    __weak FootOnboardingController *weakSelf = self;
    [UNUserNotificationCenter.currentNotificationCenter
        requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound |
                                         UNAuthorizationOptionBadge)
                      completionHandler:^(BOOL granted, NSError *error) {
                          (void)error;
                          dispatch_async(dispatch_get_main_queue(), ^{
                              FootOnboardingController *strong = weakSelf;
                              if (strong == nil || strong->_notifBtn == nil)
                                  return;
                              strong->_notifBtn.title = granted ? @"Enabled" : @"Denied";
                              strong->_notifBtn.enabled = NO;
                          });
                      }];
}

- (void)copyMigrationPrompt:(id)sender
{
    (void)sender;
    NSPasteboard *pb = NSPasteboard.generalPasteboard;
    [pb clearContents];
    [pb setString:[self migrationPrompt] forType:NSPasteboardTypeString];

    const NSUInteger gen = ++_copyGen;
    _copyPromptBtn.title = @"Copied to Clipboard";
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (self->_copyGen == gen && self->_copyPromptBtn != nil)
            self->_copyPromptBtn.title = @"Copy Prompt";
    });
}

- (void)windowWillClose:(NSNotification *)notification
{
    [_backdrop stopAnimating];
}

@end

void
onboarding_show(void)
{
    static FootOnboardingController *controller;
    if (controller == nil)
        controller = [[FootOnboardingController alloc] init];
    [controller show];
}

void
onboarding_maybe_show(void)
{
    if ([NSUserDefaults.standardUserDefaults boolForKey:onboarding_done_key])
        return;

    /* Never interrupt automated tests or isolated daemon runs */
    static const char *const skip_envs[] = {
        "SHOE_QUIET_CRASH", "SHOE_SESSIONS_SOCKET", "SHOE_CONTROL_SOCKET",
        "SHOE_SMOKE_DIR", "SHOE_NO_ONBOARDING",
    };
    for (size_t i = 0; i < sizeof(skip_envs) / sizeof(skip_envs[0]); i++) {
        if (getenv(skip_envs[i]) != NULL)
            return;
    }

    /* Existing users with a config file don't need the first-run wizard */
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *home = NSHomeDirectory();
    if ([fm fileExistsAtPath:[home stringByAppendingPathComponent:@".config/shoe/shoe.ini"]] ||
        [fm fileExistsAtPath:[home stringByAppendingPathComponent:@".config/foot/foot.ini"]])
    {
        [NSUserDefaults.standardUserDefaults setBool:YES forKey:onboarding_done_key];
        return;
    }

    onboarding_show();
}
