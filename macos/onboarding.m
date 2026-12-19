#import "app.h"
#import "modal.h"

#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/QuartzCore.h>
#import <UserNotifications/UserNotifications.h>

#include <fcntl.h>
#include <stdlib.h>
#include <unistd.h>

#include "agents-install.h"
#include "config.h"
#include "status.h"
#include "windows.h"

/*
 * First-run onboarding wizard (Shoe > Welcome to Shoe…).
 *
 * Shown once when launched as Shoe.app on a fresh machine (no shoe.ini or
 * foot.ini yet, and never during smoke/isolated test runs). Completion is
 * recorded in NSUserDefaults so shoe.ini stays clean and user-owned.
 * Every appearance, window-style, tab-bar, and theme choice reads the real
 * configuration and writes directly to shoe.ini with live preview.
 */

static NSString *const onboarding_done_key = @"ShoeOnboardingCompleted";
static NSString *const onboarding_step_key = @"ShoeOnboardingResumeStep";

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
    if ([slug isEqualToString:@"tokyonight-night"])
        return @"Tokyo Night";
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

static NSString *
onboarding_home(BOOL *is_test)
{
    const char *test_home = getenv("SHOE_AGENTS_HOME");
    if (test_home != NULL && test_home[0] == '/') {
        if (is_test != NULL)
            *is_test = YES;
        return @(test_home);
    }
    if (is_test != NULL)
        *is_test = NO;
    return NSHomeDirectory();
}

static void
read_current_look(NSString **appearance, NSString **windowStyle, NSString **tabBar)
{
    NSString *app = @"auto";
    NSString *style = @"classic";
    NSString *tabs = @"tabs";

    struct config conf;
    if (windows_load_config(&conf)) {
        if (conf.macos.follow_appearance)
            app = @"auto";
        else if (conf.initial_color_theme == COLOR_THEME_LIGHT)
            app = @"light";
        else
            app = @"dark";

        style = (conf.colors_dark.blur || conf.colors_light.blur) ? @"glass" : @"classic";
        tabs = conf.macos.titlebar_style == MACOS_TITLEBAR_TABS ? @"tabs" : @"native";
    }
    config_free(&conf);

    if (appearance != NULL)
        *appearance = app;
    if (windowStyle != NULL)
        *windowStyle = style;
    if (tabBar != NULL)
        *tabBar = tabs;
}

static BOOL
has_full_disk_access(void)
{
    NSString *path = [NSHomeDirectory()
        stringByAppendingPathComponent:@"Library/Application Support/com.apple.TCC/TCC.db"];
    const int fd = open(path.fileSystemRepresentation, O_RDONLY);
    if (fd >= 0) {
        close(fd);
        return YES;
    }
    return NO;
}

static BOOL
has_screen_recording_access(void)
{
    return CGPreflightScreenCaptureAccess() ? YES : NO;
}

static NSString *
agent_dir_path(NSString *home, BOOL is_test, const char *env, NSString *rel)
{
    if (!is_test && env != NULL) {
        const char *v = getenv(env);
        if (v != NULL && v[0] == '/')
            return @(v);
    }
    return [home stringByAppendingPathComponent:rel];
}

static NSSet<NSString *> *
detect_agent_set(void)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL test = NO;
    NSString *home = onboarding_home(&test);

    NSMutableSet<NSString *> *found = [NSMutableSet set];
    if ([fm fileExistsAtPath:agent_dir_path(home, test, "CLAUDE_CONFIG_DIR", @".claude")])
        [found addObject:@"claude"];
    if ([fm fileExistsAtPath:agent_dir_path(home, test, "CODEX_HOME", @".codex")])
        [found addObject:@"codex"];
    if ([fm fileExistsAtPath:agent_dir_path(home, test, NULL, @".config/opencode")])
        [found addObject:@"opencode"];
    if ([fm fileExistsAtPath:agent_dir_path(home, test, NULL, @".pi")])
        [found addObject:@"pi"];
    return found;
}

static NSArray<NSString *> *
detect_agents(BOOL *allInstalled)
{
    BOOL test = NO;
    NSString *home = onboarding_home(&test);
    NSSet<NSString *> *set = detect_agent_set();

    NSMutableArray<NSString *> *found = [NSMutableArray array];
    const BOOL hasClaude = [set containsObject:@"claude"];
    const BOOL hasShared = [set containsObject:@"codex"] ||
        [set containsObject:@"opencode"] || [set containsObject:@"pi"];
    if (hasClaude) [found addObject:@"Claude Code"];
    if ([set containsObject:@"codex"]) [found addObject:@"Codex"];
    if ([set containsObject:@"opencode"]) [found addObject:@"opencode"];
    if ([set containsObject:@"pi"]) [found addObject:@"Pi"];

    if (allInstalled != NULL) {
        BOOL ok = found.count > 0;
        if (hasClaude) {
            NSString *claude = agent_dir_path(home, test, "CLAUDE_CONFIG_DIR", @".claude");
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

static NSArray<NSString *> *
detect_foreign_configs(void)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *home = onboarding_home(NULL);
    BOOL (^hasAny)(NSArray<NSString *> *) = ^BOOL(NSArray<NSString *> *rels) {
        for (NSString *rel in rels) {
            if ([fm fileExistsAtPath:[home stringByAppendingPathComponent:rel]])
                return YES;
        }
        return NO;
    };

    NSMutableArray<NSString *> *found = [NSMutableArray array];
    if (hasAny(@[@".config/ghostty/config",
                 @"Library/Application Support/com.mitchellh.ghostty/config"]))
    {
        [found addObject:@"Ghostty"];
    }
    if (hasAny(@[@"Library/Preferences/com.googlecode.iterm2.plist"]))
        [found addObject:@"iTerm2"];
    if (hasAny(@[@".config/kitty/kitty.conf"]))
        [found addObject:@"Kitty"];
    if (hasAny(@[@".config/alacritty/alacritty.toml", @".config/alacritty/alacritty.yml"]))
        [found addObject:@"Alacritty"];
    if (hasAny(@[@".config/wezterm/wezterm.lua", @".wezterm.lua"]))
        [found addObject:@"WezTerm"];
    if (hasAny(@[@".tmux.conf", @".config/tmux/tmux.conf"]))
        [found addObject:@"tmux"];
    return found;
}

static BOOL
cli_in_path(void)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    return [fm isExecutableFileAtPath:@"/opt/homebrew/bin/shoe"] ||
           [fm isExecutableFileAtPath:@"/usr/local/bin/shoe"];
}

static NSString *
cli_install_target_dir(void)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *dir in @[@"/opt/homebrew/bin", @"/usr/local/bin"]) {
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:dir isDirectory:&isDir] && isDir &&
            [fm isWritableFileAtPath:dir])
        {
            return dir;
        }
    }
    return nil;
}

static BOOL
bundle_is_ephemeral(void)
{
    NSString *path = NSBundle.mainBundle.bundlePath;
    return [path containsString:@"/AppTranslocation/"] ||
           [path hasPrefix:@"/Volumes/"];
}

static BOOL
cli_can_install_directly(void)
{
    return in_app_bundle() && !bundle_is_ephemeral() && cli_install_target_dir() != nil;
}

static BOOL
cli_install_symlink(NSString **installedPath, NSString **errorOut)
{
    NSString *dir = cli_install_target_dir();
    NSString *exe = NSBundle.mainBundle.executablePath;
    if (dir == nil || exe.length == 0 || bundle_is_ephemeral()) {
        if (errorOut != NULL)
            *errorOut = @"Move Shoe.app to /Applications first.";
        return NO;
    }

    NSString *link = [dir stringByAppendingPathComponent:@"shoe"];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDictionary *attrs = [fm attributesOfItemAtPath:link error:nil];
    if (attrs != nil) {
        NSString *type = attrs[NSFileType];
        if ([type isEqualToString:NSFileTypeSymbolicLink]) {
            NSString *dest = [fm destinationOfSymbolicLinkAtPath:link error:nil];
            const BOOL isShoe = dest.length > 0 && [dest.lowercaseString containsString:@"shoe.app"];
            if (!isShoe) {
                if (errorOut != NULL)
                    *errorOut = [NSString stringWithFormat:@"%@ already points elsewhere.", link];
                return NO;
            }
            NSError *rmErr = nil;
            if (![fm removeItemAtPath:link error:&rmErr]) {
                if (errorOut != NULL) {
                    NSString *desc = rmErr.localizedDescription;
                    *errorOut = desc != nil ? desc : @"Couldn't replace existing link.";
                }
                return NO;
            }
        } else {
            if (errorOut != NULL)
                *errorOut = [NSString stringWithFormat:@"%@ already exists.", link];
            return NO;
        }
    }

    NSError *err = nil;
    if (![fm createSymbolicLinkAtPath:link withDestinationPath:exe error:&err]) {
        if (errorOut != NULL) {
            NSString *desc = err.localizedDescription;
            *errorOut = desc != nil ? desc : @"Couldn't create symlink.";
        }
        return NO;
    }
    if (installedPath != NULL)
        *installedPath = link;
    return YES;
}

static NSString *
cli_copy_command(void)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL isDir = NO;
    NSString *dir = ([fm fileExistsAtPath:@"/opt/homebrew/bin" isDirectory:&isDir] && isDir)
        ? @"/opt/homebrew/bin" : @"/usr/local/bin";
    NSString *dest = [dir stringByAppendingPathComponent:@"shoe"];
    NSString *exe = (in_app_bundle() && !bundle_is_ephemeral() &&
                     NSBundle.mainBundle.executablePath.length > 0)
        ? NSBundle.mainBundle.executablePath
        : @"/Applications/Shoe.app/Contents/MacOS/shoe";
    if ([fm fileExistsAtPath:dir isDirectory:&isDir] && isDir &&
        [fm isWritableFileAtPath:dir])
    {
        return [NSString stringWithFormat:@"ln -sf \"%@\" \"%@\"", exe, dest];
    }
    return [NSString stringWithFormat:@"sudo mkdir -p \"%@\" && sudo ln -sf \"%@\" \"%@\"",
            dir, exe, dest];
}

static void
open_system_settings(NSString *urlString)
{
    NSURL *url = [NSURL URLWithString:urlString];
    if (url != nil)
        [NSWorkspace.sharedWorkspace openURL:url];
}

/*
 * Quiet feature chip shown on Step 0 (Welcome)
 */
@interface FootFeatureChip : NSView
- (instancetype)initWithSymbol:(NSString *)symbol title:(NSString *)title;
@end

@implementation FootFeatureChip {
    NSImageView *_icon;
    NSTextField *_label;
}

- (instancetype)initWithSymbol:(NSString *)symbol title:(NSString *)title
{
    self = [super initWithFrame:NSZeroRect];
    if (self == nil)
        return nil;

    self.wantsLayer = YES;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.layer.cornerRadius = 13.0;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.layer.borderWidth = 0.5;

    _icon = [[NSImageView alloc] initWithFrame:NSZeroRect];
    _icon.translatesAutoresizingMaskIntoConstraints = NO;
    NSImage *img = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil];
    NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration
        configurationWithPointSize:11.0 weight:NSFontWeightMedium];
    NSImage *configured = [img imageWithSymbolConfiguration:cfg];
    _icon.image = configured != nil ? configured : img;
    _icon.contentTintColor = NSColor.secondaryLabelColor;
    [_icon setAccessibilityElement:NO];

    _label = [NSTextField labelWithString:title];
    _label.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
    _label.textColor = NSColor.secondaryLabelColor;
    _label.translatesAutoresizingMaskIntoConstraints = NO;

    [self addSubview:_icon];
    [self addSubview:_label];

    [NSLayoutConstraint activateConstraints:@[
        [self.heightAnchor constraintEqualToConstant:26.0],
        [_icon.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:10.0],
        [_icon.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [_icon.widthAnchor constraintEqualToConstant:14.0],
        [_icon.heightAnchor constraintEqualToConstant:14.0],
        [_label.leadingAnchor constraintEqualToAnchor:_icon.trailingAnchor constant:6.0],
        [_label.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-12.0],
        [_label.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
    ]];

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
            ? [NSColor.whiteColor colorWithAlphaComponent:0.055]
            : [NSColor.blackColor colorWithAlphaComponent:0.04]).CGColor;
        self.layer.borderColor = (dark
            ? [NSColor.whiteColor colorWithAlphaComponent:0.10]
            : [NSColor.blackColor colorWithAlphaComponent:0.08]).CGColor;
    }];
}

@end

/*
 * Compact status pill badge (e.g. Recommended, Installed, 1 of 3 granted)
 */
typedef NS_ENUM(NSInteger, FootStatusPillTone) {
    FootStatusPillNeutral = 0,
    FootStatusPillAccent,
    FootStatusPillSuccess,
};

@interface FootStatusPill : NSView
@property (nonatomic, copy) NSString *text;
@property (nonatomic) FootStatusPillTone tone;
- (instancetype)initWithText:(NSString *)text tone:(FootStatusPillTone)tone;
@end

@implementation FootStatusPill {
    NSTextField *_label;
}

- (instancetype)initWithText:(NSString *)text tone:(FootStatusPillTone)tone
{
    self = [super initWithFrame:NSZeroRect];
    if (self == nil)
        return nil;

    self.wantsLayer = YES;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.layer.cornerRadius = 10.0;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.layer.borderWidth = 0.5;

    _label = [NSTextField labelWithString:text != nil ? text : @""];
    _label.font = [NSFont systemFontOfSize:10.5 weight:NSFontWeightMedium];
    _label.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_label];

    [NSLayoutConstraint activateConstraints:@[
        [self.heightAnchor constraintEqualToConstant:20.0],
        [_label.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:9.0],
        [_label.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-9.0],
        [_label.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
    ]];

    _text = [text copy];
    _tone = tone;
    [self refreshAppearance];
    return self;
}

- (void)setText:(NSString *)text
{
    _text = [text copy];
    _label.stringValue = text != nil ? text : @"";
    [self invalidateIntrinsicContentSize];
}

- (void)setTone:(FootStatusPillTone)tone
{
    _tone = tone;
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
        NSColor *bg, *border, *fg;
        switch (_tone) {
        case FootStatusPillSuccess:
            bg = [NSColor.systemGreenColor colorWithAlphaComponent:dark ? 0.18 : 0.13];
            border = [NSColor.systemGreenColor colorWithAlphaComponent:dark ? 0.36 : 0.30];
            fg = dark
                ? [NSColor colorWithSRGBRed:0.46 green:0.89 blue:0.54 alpha:1.0]
                : [NSColor colorWithSRGBRed:0.11 green:0.50 blue:0.22 alpha:1.0];
            break;
        case FootStatusPillAccent:
            bg = [NSColor.controlAccentColor colorWithAlphaComponent:dark ? 0.22 : 0.12];
            border = [NSColor.controlAccentColor colorWithAlphaComponent:dark ? 0.44 : 0.32];
            fg = dark
                ? [NSColor colorWithSRGBRed:0.56 green:0.78 blue:1.0 alpha:1.0]
                : [NSColor.controlAccentColor blendedColorWithFraction:0.25 ofColor:NSColor.blackColor];
            break;
        default:
            bg = dark
                ? [NSColor.whiteColor colorWithAlphaComponent:0.06]
                : [NSColor.blackColor colorWithAlphaComponent:0.045];
            border = dark
                ? [NSColor.whiteColor colorWithAlphaComponent:0.14]
                : [NSColor.blackColor colorWithAlphaComponent:0.12];
            fg = NSColor.secondaryLabelColor;
            break;
        }
        self.layer.backgroundColor = bg.CGColor;
        self.layer.borderColor = border.CGColor;
        _label.textColor = fg;
    }];
}

@end

/*
 * Custom-drawn mini-window thumbnail card for Appearance, Window Style, and Tab bar.
 * Paints everything in drawRect: so AppKit appearance changes never wipe selection state.
 */
typedef NS_ENUM(NSInteger, FootVisualCardKind) {
    FootVisualCardAuto = 0,
    FootVisualCardLight,
    FootVisualCardDark,
    FootVisualCardClassic,
    FootVisualCardGlass,
    FootVisualCardTabsAbove,
    FootVisualCardTabsBelow,
};

@interface FootVisualOptionCard : NSButton
@property (nonatomic, copy) NSString *optionKey;
@property (nonatomic, copy) NSString *optionTitle;
@property (nonatomic) FootVisualCardKind kind;
@property (nonatomic) BOOL chosen;
- (instancetype)initWithKey:(NSString *)key
                      title:(NSString *)title
                       kind:(FootVisualCardKind)kind;
@end

@implementation FootVisualOptionCard {
    NSTrackingArea *_tracking;
    BOOL _hovered;
}

- (instancetype)initWithKey:(NSString *)key
                      title:(NSString *)title
                       kind:(FootVisualCardKind)kind
{
    self = [super initWithFrame:NSZeroRect];
    if (self == nil)
        return nil;

    _optionKey = [key copy];
    _optionTitle = [title copy];
    _kind = kind;

    self.bordered = NO;
    self.title = title;
    self.accessibilityLabel = title;
    self.accessibilityRole = NSAccessibilityRadioButtonRole;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.focusRingType = NSFocusRingTypeDefault;
    [self setButtonType:NSButtonTypeMomentaryChange];
    [self.heightAnchor constraintEqualToConstant:78.0].active = YES;
    return self;
}

- (BOOL)isFlipped
{
    return YES;
}

- (void)setChosen:(BOOL)chosen
{
    _chosen = chosen;
    self.accessibilityValue = @(chosen);
    [self setNeedsDisplay:YES];
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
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

- (void)drawFocusRingMask
{
    const NSRect box = NSMakeRect(1.0, 1.0, MAX(0, NSWidth(self.bounds) - 2.0), 56.0);
    [[NSBezierPath bezierPathWithRoundedRect:box xRadius:9.0 yRadius:9.0] fill];
}

static void
draw_traffic_lights(CGFloat x, CGFloat y, CGFloat d, CGFloat gap)
{
    NSArray<NSColor *> *dots = @[
        [NSColor colorWithSRGBRed:1.0 green:0.37 blue:0.34 alpha:1.0],
        [NSColor colorWithSRGBRed:1.0 green:0.74 blue:0.18 alpha:1.0],
        [NSColor colorWithSRGBRed:0.15 green:0.79 blue:0.25 alpha:1.0],
    ];
    for (NSUInteger i = 0; i < dots.count; i++) {
        [dots[i] setFill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(x + i * (d + gap), y, d, d)] fill];
    }
}

static void
draw_wallpaper_bg(NSRect rect, BOOL vibrant, BOOL darkUI)
{
    NSGradient *grad;
    if (vibrant) {
        grad = [[NSGradient alloc] initWithColors:@[
            [NSColor colorWithSRGBRed:0.10 green:0.22 blue:0.46 alpha:1.0],
            [NSColor colorWithSRGBRed:0.24 green:0.16 blue:0.48 alpha:1.0],
            [NSColor colorWithSRGBRed:0.14 green:0.36 blue:0.56 alpha:1.0],
        ]];
    } else if (darkUI) {
        grad = [[NSGradient alloc] initWithColors:@[
            [NSColor colorWithSRGBRed:0.118 green:0.125 blue:0.157 alpha:1.0],
            [NSColor colorWithSRGBRed:0.153 green:0.165 blue:0.208 alpha:1.0],
        ]];
    } else {
        grad = [[NSGradient alloc] initWithColors:@[
            [NSColor colorWithSRGBRed:0.863 green:0.875 blue:0.910 alpha:1.0],
            [NSColor colorWithSRGBRed:0.804 green:0.824 blue:0.875 alpha:1.0],
        ]];
    }
    [grad drawInRect:rect angle:35.0];

    if (vibrant) {
        [[NSColor colorWithSRGBRed:0.98 green:0.62 blue:0.42 alpha:0.42] setFill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(
            NSMaxX(rect) - 34.0, NSMinY(rect) - 10.0, 46.0, 46.0)] fill];
        [[NSColor colorWithSRGBRed:0.24 green:0.82 blue:0.86 alpha:0.38] setFill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(
            NSMinX(rect) - 12.0, NSMaxY(rect) - 24.0, 44.0, 38.0)] fill];
    } else {
        [(darkUI
            ? [NSColor.whiteColor colorWithAlphaComponent:0.045]
            : [NSColor.blackColor colorWithAlphaComponent:0.04]) setFill];
        NSBezierPath *diag = [NSBezierPath bezierPath];
        [diag moveToPoint:NSMakePoint(NSMinX(rect) + NSWidth(rect) * 0.35, NSMinY(rect))];
        [diag lineToPoint:NSMakePoint(NSMaxX(rect), NSMinY(rect))];
        [diag lineToPoint:NSMakePoint(NSMaxX(rect), NSMaxY(rect))];
        [diag lineToPoint:NSMakePoint(NSMinX(rect) + NSWidth(rect) * 0.12, NSMaxY(rect))];
        [diag closePath];
        [diag fill];
    }
}

- (void)drawMiniWindowHalf:(NSRect)winRect isLight:(BOOL)isLight
{
    [(isLight
        ? [NSColor colorWithSRGBRed:0.961 green:0.961 blue:0.961 alpha:1.0]
        : [NSColor colorWithSRGBRed:0.039 green:0.039 blue:0.039 alpha:1.0]) setFill];
    NSRectFill(winRect);

    /* Subtle titlebar tint */
    NSRect tb = NSMakeRect(NSMinX(winRect), NSMinY(winRect), NSWidth(winRect), 11.0);
    [(isLight
        ? [NSColor colorWithSRGBRed:0.90 green:0.90 blue:0.92 alpha:1.0]
        : [NSColor colorWithSRGBRed:0.098 green:0.098 blue:0.114 alpha:1.0]) setFill];
    NSRectFill(tb);

    /* Two tiny text bars representing terminal lines */
    NSColor *lineColor = isLight
        ? [NSColor colorWithSRGBRed:0.20 green:0.22 blue:0.26 alpha:0.24]
        : [NSColor colorWithSRGBRed:0.90 green:0.92 blue:0.96 alpha:0.22];
    NSColor *accentLine = isLight
        ? [NSColor colorWithSRGBRed:0.20 green:0.46 blue:0.86 alpha:0.55]
        : [NSColor colorWithSRGBRed:0.48 green:0.68 blue:0.98 alpha:0.65];
    [accentLine setFill];
    [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(NSMinX(winRect) + 6.0, NSMinY(winRect) + 17.0,
                                                        MAX(8.0, NSWidth(winRect) * 0.42), 2.5)
                                     xRadius:1.25 yRadius:1.25] fill];
    [lineColor setFill];
    [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(NSMinX(winRect) + 6.0, NSMinY(winRect) + 23.0,
                                                        MAX(10.0, NSWidth(winRect) * 0.65), 2.5)
                                     xRadius:1.25 yRadius:1.25] fill];
    [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(NSMinX(winRect) + 6.0, NSMinY(winRect) + 29.0,
                                                        MAX(8.0, NSWidth(winRect) * 0.48), 2.5)
                                     xRadius:1.25 yRadius:1.25] fill];
}

- (void)drawRect:(NSRect)dirtyRect
{
    (void)dirtyRect;
    const NSRect r = self.bounds;
    const BOOL darkUI = modal_is_dark(self.effectiveAppearance);
    const NSRect box = NSMakeRect(1.5, 1.5, MAX(0, NSWidth(r) - 3.0), 55.0);
    NSBezierPath *clip = [NSBezierPath bezierPathWithRoundedRect:box xRadius:9.0 yRadius:9.0];

    [NSGraphicsContext saveGraphicsState];
    [clip addClip];

    const BOOL isGlass = (_kind == FootVisualCardGlass);
    draw_wallpaper_bg(box, isGlass, darkUI);

    /* Centered mini terminal window inside the thumbnail frame */
    const CGFloat padX = (_kind == FootVisualCardTabsAbove || _kind == FootVisualCardTabsBelow)
        ? 18.0 : 10.0;
    const NSRect win = NSMakeRect(NSMinX(box) + padX, NSMinY(box) + 9.0,
                                  MAX(24.0, NSWidth(box) - padX * 2.0), NSHeight(box) - 9.0);
    NSBezierPath *winPath = [NSBezierPath bezierPathWithRoundedRect:win xRadius:6.0 yRadius:6.0];

    [NSGraphicsContext saveGraphicsState];
    [winPath addClip];

    switch (_kind) {
    case FootVisualCardAuto: {
        NSRect leftHalf = NSMakeRect(NSMinX(win), NSMinY(win), NSWidth(win) * 0.5, NSHeight(win));
        NSRect rightHalf = NSMakeRect(NSMidX(win), NSMinY(win), NSWidth(win) * 0.5, NSHeight(win));
        [self drawMiniWindowHalf:leftHalf isLight:YES];
        [self drawMiniWindowHalf:rightHalf isLight:NO];
        [[NSColor.blackColor colorWithAlphaComponent:0.22] setFill];
        NSRectFillUsingOperation(NSMakeRect(NSMidX(win) - 0.5, NSMinY(win), 1.0, NSHeight(win)),
                                 NSCompositingOperationSourceOver);
        draw_traffic_lights(NSMinX(win) + 5.0, NSMinY(win) + 4.0, 3.2, 2.2);
        break;
    }
    case FootVisualCardLight:
        [self drawMiniWindowHalf:win isLight:YES];
        draw_traffic_lights(NSMinX(win) + 5.0, NSMinY(win) + 4.0, 3.2, 2.2);
        break;
    case FootVisualCardDark:
        [self drawMiniWindowHalf:win isLight:NO];
        draw_traffic_lights(NSMinX(win) + 5.0, NSMinY(win) + 4.0, 3.2, 2.2);
        break;
    case FootVisualCardClassic:
        [self drawMiniWindowHalf:win isLight:NO];
        draw_traffic_lights(NSMinX(win) + 5.0, NSMinY(win) + 4.0, 3.2, 2.2);
        break;
    case FootVisualCardGlass: {
        /* Translucent tinted glass terminal card over vibrant wallpaper */
        [[NSColor colorWithSRGBRed:0.10 green:0.11 blue:0.16 alpha:0.52] setFill];
        NSRectFillUsingOperation(win, NSCompositingOperationSourceOver);
        NSGradient *sheen = [[NSGradient alloc] initWithStartingColor:
            [NSColor.whiteColor colorWithAlphaComponent:0.18]
                                                          endingColor:
            [NSColor.whiteColor colorWithAlphaComponent:0.0]];
        [sheen drawInRect:NSMakeRect(NSMinX(win), NSMinY(win), NSWidth(win), 14.0) angle:90.0];
        draw_traffic_lights(NSMinX(win) + 5.0, NSMinY(win) + 4.0, 3.2, 2.2);
        [[NSColor.whiteColor colorWithAlphaComponent:0.55] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(NSMinX(win) + 6.0, NSMinY(win) + 18.0,
                                                            MAX(10.0, NSWidth(win) * 0.48), 2.5)
                                         xRadius:1.25 yRadius:1.25] fill];
        [[NSColor.whiteColor colorWithAlphaComponent:0.32] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(NSMinX(win) + 6.0, NSMinY(win) + 24.0,
                                                            MAX(10.0, NSWidth(win) * 0.68), 2.5)
                                         xRadius:1.25 yRadius:1.25] fill];
        break;
    }
    case FootVisualCardTabsAbove: {
        [self drawMiniWindowHalf:win isLight:!darkUI];
        draw_traffic_lights(NSMinX(win) + 5.0, NSMinY(win) + 4.0, 3.2, 2.2);
        /* Two pill tabs integrated directly inside the titlebar */
        const CGFloat tx = NSMinX(win) + 24.0;
        const CGFloat tw = MAX(18.0, (NSWidth(win) - 34.0) * 0.5);
        [(darkUI
            ? [NSColor.whiteColor colorWithAlphaComponent:0.20]
            : [NSColor.whiteColor colorWithAlphaComponent:0.95]) setFill];
        [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(tx, NSMinY(win) + 2.5, tw, 6.2)
                                         xRadius:3.0 yRadius:3.0] fill];
        [(darkUI
            ? [NSColor.whiteColor colorWithAlphaComponent:0.07]
            : [NSColor.blackColor colorWithAlphaComponent:0.08]) setFill];
        [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(tx + tw + 3.0, NSMinY(win) + 2.5, tw, 6.2)
                                         xRadius:3.0 yRadius:3.0] fill];
        break;
    }
    case FootVisualCardTabsBelow: {
        [self drawMiniWindowHalf:win isLight:!darkUI];
        draw_traffic_lights(NSMinX(win) + 5.0, NSMinY(win) + 4.0, 3.2, 2.2);
        /* Separate full-width tab strip directly below the titlebar */
        NSRect strip = NSMakeRect(NSMinX(win), NSMinY(win) + 11.0, NSWidth(win), 8.0);
        [(darkUI
            ? [NSColor colorWithSRGBRed:0.18 green:0.18 blue:0.22 alpha:1.0]
            : [NSColor colorWithSRGBRed:0.84 green:0.85 blue:0.88 alpha:1.0]) setFill];
        NSRectFill(strip);
        const CGFloat tw = NSWidth(win) * 0.5;
        [(darkUI
            ? [NSColor colorWithSRGBRed:0.28 green:0.29 blue:0.34 alpha:1.0]
            : [NSColor colorWithSRGBRed:0.96 green:0.96 blue:0.98 alpha:1.0]) setFill];
        NSRectFill(NSMakeRect(NSMinX(win), NSMinY(strip), tw, NSHeight(strip)));
        [[NSColor.labelColor colorWithAlphaComponent:0.18] setFill];
        NSRectFillUsingOperation(NSMakeRect(NSMinX(win), NSMaxY(strip) - 0.5, NSWidth(win), 0.5),
                                 NSCompositingOperationSourceOver);
        break;
    }
    }

    [NSGraphicsContext restoreGraphicsState];

    /* Rim around mini window */
    winPath.lineWidth = 0.75;
    [(isGlass
        ? [NSColor.whiteColor colorWithAlphaComponent:0.40]
        : [NSColor.whiteColor colorWithAlphaComponent:0.18]) setStroke];
    [winPath stroke];

    [NSGraphicsContext restoreGraphicsState];

    /* Outer card selection / hover ring */
    if (_chosen) {
        clip.lineWidth = 2.0;
        [NSColor.controlAccentColor setStroke];
        [clip stroke];
    } else {
        clip.lineWidth = 0.75;
        [(darkUI
            ? [NSColor.whiteColor colorWithAlphaComponent:_hovered ? 0.30 : 0.14]
            : [NSColor.blackColor colorWithAlphaComponent:_hovered ? 0.28 : 0.14]) setStroke];
        [clip stroke];
    }

    /* Label below thumbnail */
    NSMutableParagraphStyle *para = [[NSMutableParagraphStyle alloc] init];
    para.alignment = NSTextAlignmentCenter;
    para.lineBreakMode = NSLineBreakByTruncatingTail;
    [(_optionTitle != nil ? _optionTitle : @"") drawInRect:NSMakeRect(0, 61.0, NSWidth(r), 16.0)
                       withAttributes:@{
                           NSFontAttributeName: [NSFont systemFontOfSize:11.5
                                                                  weight:_chosen ? NSFontWeightSemibold : NSFontWeightRegular],
                           NSForegroundColorAttributeName: _chosen ? NSColor.labelColor : NSColor.secondaryLabelColor,
                           NSParagraphStyleAttributeName: para,
                       }];
}

@end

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
    self.accessibilityRole = NSAccessibilityRadioButtonRole;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.focusRingType = NSFocusRingTypeDefault;
    [self setButtonType:NSButtonTypeMomentaryChange];
    [self.heightAnchor constraintEqualToConstant:68.0].active = YES;
    return self;
}

- (BOOL)isFlipped
{
    return YES;
}

- (void)setChosen:(BOOL)chosen
{
    _chosen = chosen;
    self.accessibilityValue = @(chosen);
    [self setNeedsDisplay:YES];
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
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

- (void)drawFocusRingMask
{
    [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 1.0, 1.0)
                                     xRadius:9.0 yRadius:9.0] fill];
}

- (void)drawRect:(NSRect)dirtyRect
{
    (void)dirtyRect;
    const NSRect r = self.bounds;
    const BOOL dark = modal_is_dark(self.effectiveAppearance);

    const NSRect card = NSInsetRect(r, 1.0, 1.0);
    NSBezierPath *cardPath = [NSBezierPath bezierPathWithRoundedRect:card xRadius:9.5 yRadius:9.5];
    [(dark
        ? (_hovered
            ? [NSColor colorWithSRGBRed:0.118 green:0.118 blue:0.141 alpha:1.0]
            : [NSColor colorWithSRGBRed:0.078 green:0.078 blue:0.094 alpha:1.0])
        : (_hovered
            ? [NSColor colorWithSRGBRed:0.937 green:0.937 blue:0.949 alpha:1.0]
            : [NSColor colorWithSRGBRed:0.969 green:0.969 blue:0.976 alpha:1.0])) setFill];
    [cardPath fill];

    const NSRect preview = NSMakeRect(5.5, 5.5, NSWidth(r) - 11.0, 40.0);
    NSBezierPath *pPath = [NSBezierPath bezierPathWithRoundedRect:preview xRadius:6.0 yRadius:6.0];
    [_bg setFill];
    [pPath fill];

    NSBezierPath *pBorder = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(preview, 0.25, 0.25)
                                                            xRadius:5.75 yRadius:5.75];
    pBorder.lineWidth = 0.5;
    [[NSColor.whiteColor colorWithAlphaComponent:0.12] setStroke];
    [pBorder stroke];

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

    const CGFloat dotSz = 6.5;
    const CGFloat gap = 3.5;
    CGFloat dx = 12.0;
    const CGFloat dy = 33.0;
    for (NSColor *c in _dots) {
        if (dx + dotSz > NSMaxX(preview) - 8.0)
            break;
        [c setFill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(dx, dy, dotSz, dotSz)] fill];
        dx += dotSz + gap;
    }

    NSMutableParagraphStyle *para = [[NSMutableParagraphStyle alloc] init];
    para.alignment = NSTextAlignmentCenter;
    para.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.title drawInRect:NSMakeRect(4.0, 49.0, NSWidth(r) - 8.0, 15.0)
            withAttributes:@{
                NSFontAttributeName: [NSFont systemFontOfSize:10.5
                                                       weight:_chosen ? NSFontWeightSemibold : NSFontWeightRegular],
                NSForegroundColorAttributeName: _chosen ? NSColor.labelColor : NSColor.secondaryLabelColor,
                NSParagraphStyleAttributeName: para,
            }];

    if (_chosen) {
        cardPath.lineWidth = 2.0;
        [NSColor.controlAccentColor setStroke];
        [cardPath stroke];
    } else {
        cardPath.lineWidth = 0.5;
        [(dark
            ? [NSColor.whiteColor colorWithAlphaComponent:_hovered ? 0.22 : 0.10]
            : [NSColor.blackColor colorWithAlphaComponent:_hovered ? 0.22 : 0.10]) setStroke];
        [cardPath stroke];
    }
}

@end

/*
 * Agent selector card for Step 3 (Config Migration)
 */
@interface FootAgentOptionCard : NSButton
@property (nonatomic, copy) NSString *agentKey;
@property (nonatomic, copy) NSString *agentTitle;
@property (nonatomic) BOOL detected;
@property (nonatomic) BOOL chosen;
- (instancetype)initWithKey:(NSString *)key
                      title:(NSString *)title
                     symbol:(NSString *)symbol
                   detected:(BOOL)detected;
@end

@implementation FootAgentOptionCard {
    NSString *_symbol;
    NSTrackingArea *_tracking;
    BOOL _hovered;
}

- (instancetype)initWithKey:(NSString *)key
                      title:(NSString *)title
                     symbol:(NSString *)symbol
                   detected:(BOOL)detected
{
    self = [super initWithFrame:NSZeroRect];
    if (self == nil)
        return nil;

    _agentKey = [key copy];
    _agentTitle = [title copy];
    _symbol = [symbol copy];
    _detected = detected;

    self.bordered = NO;
    self.title = title;
    self.accessibilityLabel = detected
        ? [NSString stringWithFormat:@"%@, detected", title] : title;
    self.accessibilityRole = NSAccessibilityRadioButtonRole;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.focusRingType = NSFocusRingTypeDefault;
    [self setButtonType:NSButtonTypeMomentaryChange];
    [self.heightAnchor constraintEqualToConstant:76.0].active = YES;
    return self;
}

- (BOOL)isFlipped { return YES; }

- (void)setChosen:(BOOL)chosen
{
    _chosen = chosen;
    self.accessibilityValue = @(chosen);
    [self setNeedsDisplay:YES];
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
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

- (void)drawFocusRingMask
{
    [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 1.0, 1.0)
                                     xRadius:10.0 yRadius:10.0] fill];
}

- (void)drawRect:(NSRect)dirtyRect
{
    (void)dirtyRect;
    const NSRect r = self.bounds;
    const BOOL dark = modal_is_dark(self.effectiveAppearance);

    const NSRect card = NSInsetRect(r, 1.0, 1.0);
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:card xRadius:10.0 yRadius:10.0];
    [(dark
        ? [NSColor.whiteColor colorWithAlphaComponent:_chosen ? 0.11 : (_hovered ? 0.08 : 0.045)]
        : [NSColor.blackColor colorWithAlphaComponent:_chosen ? 0.07 : (_hovered ? 0.055 : 0.03)]) setFill];
    [path fill];

    /* Subtle monochrome SF Symbol badge */
    const CGFloat tileSz = 32.0;
    const NSRect tile = NSMakeRect(round((NSWidth(r) - tileSz) * 0.5), 11.0, tileSz, tileSz);
    NSBezierPath *tilePath = [NSBezierPath bezierPathWithRoundedRect:tile xRadius:8.0 yRadius:8.0];
    [(dark
        ? [NSColor.whiteColor colorWithAlphaComponent:0.10]
        : [NSColor.blackColor colorWithAlphaComponent:0.06]) setFill];
    [tilePath fill];

    NSImage *img = [NSImage imageWithSystemSymbolName:_symbol accessibilityDescription:nil];
    NSImageSymbolConfiguration *sizeCfg = [NSImageSymbolConfiguration
        configurationWithPointSize:14.0 weight:NSFontWeightMedium];
    NSImageSymbolConfiguration *colorCfg = [NSImageSymbolConfiguration
        configurationWithHierarchicalColor:_chosen ? NSColor.labelColor : NSColor.secondaryLabelColor];
    NSImage *sized = [img imageWithSymbolConfiguration:[sizeCfg configurationByApplyingConfiguration:colorCfg]];
    if (sized == nil)
        sized = img;
    if (sized != nil) {
        const NSSize sz = sized.size;
        [sized drawInRect:NSMakeRect(round(NSMidX(tile) - sz.width * 0.5),
                                     round(NSMidY(tile) - sz.height * 0.5),
                                     sz.width, sz.height)];
    }

    if (_detected) {
        [NSColor.systemGreenColor setFill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(NSMaxX(card) - 13.0,
                                                           NSMinY(card) + 7.0, 6.5, 6.5)] fill];
    }

    NSMutableParagraphStyle *para = [[NSMutableParagraphStyle alloc] init];
    para.alignment = NSTextAlignmentCenter;
    para.lineBreakMode = NSLineBreakByTruncatingTail;
    [(_agentTitle != nil ? _agentTitle : @"") drawInRect:NSMakeRect(6.0, 49.0, NSWidth(r) - 12.0, 16.0)
                      withAttributes:@{
                          NSFontAttributeName: [NSFont systemFontOfSize:11.5
                                                                 weight:_chosen ? NSFontWeightSemibold : NSFontWeightMedium],
                          NSForegroundColorAttributeName: _chosen ? NSColor.labelColor : NSColor.secondaryLabelColor,
                          NSParagraphStyleAttributeName: para,
                      }];

    if (_chosen) {
        path.lineWidth = 2.0;
        [NSColor.controlAccentColor setStroke];
        [path stroke];
    } else {
        path.lineWidth = 0.75;
        [(dark
            ? [NSColor.whiteColor colorWithAlphaComponent:_hovered ? 0.24 : 0.11]
            : [NSColor.blackColor colorWithAlphaComponent:_hovered ? 0.22 : 0.10]) setStroke];
        [path stroke];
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
    (void)dirtyRect;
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

@interface FootSymbolTile : NSView
- (instancetype)initWithSymbol:(NSString *)symbol size:(CGFloat)size pointSize:(CGFloat)pointSize;
@end

@implementation FootSymbolTile

- (instancetype)initWithSymbol:(NSString *)symbol size:(CGFloat)size pointSize:(CGFloat)pointSize
{
    self = [super initWithFrame:NSZeroRect];
    if (self == nil)
        return nil;

    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.wantsLayer = YES;
    self.layer.cornerRadius = round(size * 0.26);
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.layer.borderWidth = 0.5;

    NSImageView *icon = [[NSImageView alloc] initWithFrame:NSZeroRect];
    icon.translatesAutoresizingMaskIntoConstraints = NO;
    NSImage *img = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil];
    NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration
        configurationWithPointSize:pointSize weight:NSFontWeightMedium];
    NSImage *configured = [img imageWithSymbolConfiguration:cfg];
    icon.image = configured != nil ? configured : img;
    icon.contentTintColor = NSColor.labelColor;
    [icon setAccessibilityElement:NO];
    [self addSubview:icon];

    [NSLayoutConstraint activateConstraints:@[
        [self.widthAnchor constraintEqualToConstant:size],
        [self.heightAnchor constraintEqualToConstant:size],
        [icon.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
        [icon.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
    ]];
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
            ? [NSColor.whiteColor colorWithAlphaComponent:0.08]
            : [NSColor.blackColor colorWithAlphaComponent:0.055]).CGColor;
        self.layer.borderColor = (dark
            ? [NSColor.whiteColor colorWithAlphaComponent:0.12]
            : [NSColor.blackColor colorWithAlphaComponent:0.08]).CGColor;
    }];
}

@end

@interface FootVerticalHairline : NSView
@end

@implementation FootVerticalHairline

- (instancetype)initWithFrame:(NSRect)frame
{
    self = [super initWithFrame:frame];
    if (self == nil)
        return nil;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.wantsLayer = YES;
    [self.widthAnchor constraintEqualToConstant:0.5].active = YES;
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

static NSView *
symbol_tile(NSString *symbol, CGFloat size, CGFloat pointSize)
{
    return [[FootSymbolTile alloc] initWithSymbol:symbol size:size pointSize:pointSize];
}

static NSView *
vertical_hairline(void)
{
    return [[FootVerticalHairline alloc] initWithFrame:NSZeroRect];
}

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
    NSArray<FootVisualOptionCard *> *_appearanceCards;
    NSArray<FootVisualOptionCard *> *_styleCards;
    NSArray<FootVisualOptionCard *> *_tabCards;
    NSArray<FootThemeSwatchButton *> *_swatches;

    FootModalButton *_agentsBtn;
    FootStatusPill *_agentsPill;
    NSTextField *_agentsSubtitle;
    FootStatusPill *_permsPill;
    FootModalButton *_permsManageBtn;
    FootModalButton *_cliBtn;
    NSTextField *_cliSubtitle;

    FootModalPanel *_permsPanel;
    FootModalButton *_fdaBtn;
    FootModalButton *_screenBtn;
    FootModalButton *_notifBtn;
    UNAuthorizationStatus _notifStatus;
    BOOL _notifLoaded;

    NSArray<FootAgentOptionCard *> *_agentCards;
    NSString *_selectedAgent;
    NSArray<NSString *> *_detectedConfigs;
    NSTextField *_migrateSubtitle;
    NSTextField *_migratePromptLabel;
    FootModalButton *_copyPromptBtn;

    id _activeObserver;
    NSUInteger _copyGen;
}

static const NSInteger kTotalSteps = 4;

- (void)removeActiveObserver
{
    if (_activeObserver != nil) {
        [NSNotificationCenter.defaultCenter removeObserver:_activeObserver];
        _activeObserver = nil;
    }
}

- (void)dealloc
{
    [self removeActiveObserver];
}

- (void)ensureActiveObserver
{
    if (_activeObserver != nil)
        return;
    __weak FootOnboardingController *weakSelf = self;
    _activeObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:NSApplicationDidBecomeActiveNotification
                    object:nil
                     queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *n) {
        (void)n;
        FootOnboardingController *strong = weakSelf;
        if (strong == nil || !strong->_panel.isVisible)
            return;
        if (strong->_step == 2 || strong->_permsPanel.isVisible)
            [strong refreshPermissions];
    }];
}

- (void)buildPanel
{
    _panel = [[FootModalPanel alloc] initWithWidth:580.0];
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

        [_contentHost.topAnchor constraintEqualToAnchor:surface.topAnchor constant:26.0],
        [_contentHost.leadingAnchor constraintEqualToAnchor:surface.leadingAnchor constant:26.0],
        [_contentHost.trailingAnchor constraintEqualToAnchor:surface.trailingAnchor constant:-26.0],

        [divider.topAnchor constraintEqualToAnchor:_contentHost.bottomAnchor constant:22.0],
        [divider.leadingAnchor constraintEqualToAnchor:surface.leadingAnchor],
        [divider.trailingAnchor constraintEqualToAnchor:surface.trailingAnchor],

        [footer.topAnchor constraintEqualToAnchor:divider.bottomAnchor constant:14.0],
        [footer.bottomAnchor constraintEqualToAnchor:surface.bottomAnchor constant:-14.0],
        [footer.leadingAnchor constraintEqualToAnchor:surface.leadingAnchor constant:20.0],
        [footer.trailingAnchor constraintEqualToAnchor:surface.trailingAnchor constant:-20.0],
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
    l.preferredMaxLayoutWidth = 460.0;
    return l;
}

- (NSTextField *)makeSectionLabel:(NSString *)text
{
    NSTextField *l = [NSTextField labelWithString:text];
    l.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
    l.textColor = NSColor.secondaryLabelColor;
    return l;
}

/*
 * Step 0: Welcome
 */
- (NSView *)buildWelcomeStep
{
    NSImageView *icon = modal_icon_view(88.0);
    NSTextField *title = [self makeHeading:@"Welcome to Shoe" size:22.0];
    NSTextField *sub = [self makeSubtitle:
        @"Take a moment to customize Shoe's look, set up integrations and permissions, "
         "and optionally migrate your existing terminal configuration."];

    NSStackView *row1 = [NSStackView stackViewWithViews:@[
        [[FootFeatureChip alloc] initWithSymbol:@"bolt.fill" title:@"Persistent Sessions"],
        [[FootFeatureChip alloc] initWithSymbol:@"rectangle.split.2x1" title:@"Native Tabs & Splits"],
    ]];
    row1.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    row1.spacing = 8.0;

    NSStackView *row2 = [NSStackView stackViewWithViews:@[
        [[FootFeatureChip alloc] initWithSymbol:@"network" title:@"SSH Remotes"],
        [[FootFeatureChip alloc] initWithSymbol:@"sparkles" title:@"Agent-Ready"],
    ]];
    row2.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    row2.spacing = 8.0;

    NSStackView *chips = [NSStackView stackViewWithViews:@[row1, row2]];
    chips.orientation = NSUserInterfaceLayoutOrientationVertical;
    chips.alignment = NSLayoutAttributeCenterX;
    chips.spacing = 8.0;

    NSStackView *stack = [NSStackView stackViewWithViews:@[icon, title, sub, chips]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeCenterX;
    stack.spacing = 12.0;
    stack.edgeInsets = NSEdgeInsetsMake(22.0, 0, 14.0, 0);
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [stack setCustomSpacing:18.0 afterView:icon];
    [stack setCustomSpacing:22.0 afterView:sub];
    return stack;
}

/*
 * Step 1: Look & Feel
 */
- (NSView *)buildLookAndFeelStep
{
    NSString *curApp = nil, *curStyle = nil, *curTab = nil;
    read_current_look(&curApp, &curStyle, &curTab);

    NSTextField *title = [self makeHeading:@"Make Shoe yours" size:19.0];
    NSTextField *sub = [self makeSubtitle:
        @"Changes preview live in your terminal and save straight to ~/.config/shoe/shoe.ini."];

    FootModalCardView *card = [[FootModalCardView alloc] initWithFrame:NSZeroRect];

    /* Appearance (Auto / Light / Dark) */
    FootVisualOptionCard *cAuto = [[FootVisualOptionCard alloc]
        initWithKey:@"auto" title:@"Auto" kind:FootVisualCardAuto];
    FootVisualOptionCard *cLight = [[FootVisualOptionCard alloc]
        initWithKey:@"light" title:@"Light" kind:FootVisualCardLight];
    FootVisualOptionCard *cDark = [[FootVisualOptionCard alloc]
        initWithKey:@"dark" title:@"Dark" kind:FootVisualCardDark];
    _appearanceCards = @[cAuto, cLight, cDark];
    for (FootVisualOptionCard *c in _appearanceCards) {
        c.target = self;
        c.action = @selector(selectAppearance:);
        c.chosen = [c.optionKey isEqualToString:curApp];
    }

    NSStackView *appRow = [NSStackView stackViewWithViews:_appearanceCards];
    appRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    appRow.distribution = NSStackViewDistributionFillEqually;
    appRow.spacing = 8.0;

    NSStackView *leftCol = [NSStackView stackViewWithViews:@[
        [self makeSectionLabel:@"Appearance"], appRow]];
    leftCol.orientation = NSUserInterfaceLayoutOrientationVertical;
    leftCol.alignment = NSLayoutAttributeLeading;
    leftCol.spacing = 8.0;
    [appRow.widthAnchor constraintEqualToAnchor:leftCol.widthAnchor].active = YES;

    /* Window style (Classic / Glass) */
    FootVisualOptionCard *cClassic = [[FootVisualOptionCard alloc]
        initWithKey:@"classic" title:@"Classic" kind:FootVisualCardClassic];
    FootVisualOptionCard *cGlass = [[FootVisualOptionCard alloc]
        initWithKey:@"glass" title:@"Glass" kind:FootVisualCardGlass];
    _styleCards = @[cClassic, cGlass];
    for (FootVisualOptionCard *c in _styleCards) {
        c.target = self;
        c.action = @selector(selectWindowStyle:);
        c.chosen = [c.optionKey isEqualToString:curStyle];
    }

    NSStackView *styleRow = [NSStackView stackViewWithViews:_styleCards];
    styleRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    styleRow.distribution = NSStackViewDistributionFillEqually;
    styleRow.spacing = 8.0;

    NSStackView *rightCol = [NSStackView stackViewWithViews:@[
        [self makeSectionLabel:@"Window style"], styleRow]];
    rightCol.orientation = NSUserInterfaceLayoutOrientationVertical;
    rightCol.alignment = NSLayoutAttributeLeading;
    rightCol.spacing = 8.0;
    [styleRow.widthAnchor constraintEqualToAnchor:rightCol.widthAnchor].active = YES;

    NSView *vSep = vertical_hairline();
    NSView *topRow = [[NSView alloc] initWithFrame:NSZeroRect];
    topRow.translatesAutoresizingMaskIntoConstraints = NO;
    leftCol.translatesAutoresizingMaskIntoConstraints = NO;
    rightCol.translatesAutoresizingMaskIntoConstraints = NO;
    [topRow addSubview:leftCol];
    [topRow addSubview:vSep];
    [topRow addSubview:rightCol];
    [NSLayoutConstraint activateConstraints:@[
        [leftCol.leadingAnchor constraintEqualToAnchor:topRow.leadingAnchor],
        [leftCol.topAnchor constraintEqualToAnchor:topRow.topAnchor],
        [leftCol.bottomAnchor constraintEqualToAnchor:topRow.bottomAnchor],
        [vSep.leadingAnchor constraintEqualToAnchor:leftCol.trailingAnchor constant:14.0],
        [vSep.topAnchor constraintEqualToAnchor:topRow.topAnchor],
        [vSep.bottomAnchor constraintEqualToAnchor:topRow.bottomAnchor],
        [rightCol.leadingAnchor constraintEqualToAnchor:vSep.trailingAnchor constant:14.0],
        [rightCol.trailingAnchor constraintEqualToAnchor:topRow.trailingAnchor],
        [rightCol.topAnchor constraintEqualToAnchor:topRow.topAnchor],
        [rightCol.bottomAnchor constraintEqualToAnchor:topRow.bottomAnchor],
        /* 3 cards vs 2 cards: give Appearance 3/5 and Window style 2/5 of remaining width */
        [leftCol.widthAnchor constraintEqualToAnchor:rightCol.widthAnchor
                                          multiplier:1.5
                                            constant:4.0],
    ]];

    NSMutableArray<NSView *> *cardItems = [NSMutableArray arrayWithObject:topRow];

    /* Tab bar layout (macOS 26+) */
    if (@available(macOS 26, *)) {
        [cardItems addObject:modal_hairline()];

        NSTextField *tabTitle = [self makeSectionLabel:@"Tab bar"];
        NSTextField *tabNote = [NSTextField labelWithString:@"(new windows)"];
        tabNote.font = [NSFont systemFontOfSize:10.5 weight:NSFontWeightRegular];
        tabNote.textColor = NSColor.tertiaryLabelColor;
        NSStackView *tabHeader = [NSStackView stackViewWithViews:@[tabTitle, tabNote]];
        tabHeader.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        tabHeader.spacing = 6.0;
        [cardItems addObject:tabHeader];

        FootVisualOptionCard *tAbove = [[FootVisualOptionCard alloc]
            initWithKey:@"tabs" title:@"Titlebar" kind:FootVisualCardTabsAbove];
        FootVisualOptionCard *tBelow = [[FootVisualOptionCard alloc]
            initWithKey:@"native" title:@"Below" kind:FootVisualCardTabsBelow];
        _tabCards = @[tAbove, tBelow];
        for (FootVisualOptionCard *c in _tabCards) {
            c.target = self;
            c.action = @selector(selectTabBar:);
            c.chosen = [c.optionKey isEqualToString:curTab];
        }

        NSStackView *tabRow = [NSStackView stackViewWithViews:_tabCards];
        tabRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        tabRow.distribution = NSStackViewDistributionFillEqually;
        tabRow.spacing = 10.0;
        [cardItems addObject:tabRow];
    } else {
        _tabCards = nil;
    }

    /* Curated Themes + Browse all themes… */
    [cardItems addObject:modal_hairline()];

    NSTextField *themeLabel = [self makeSectionLabel:@"Theme"];
    themeLabel.translatesAutoresizingMaskIntoConstraints = NO;
    FootModalButton *browseBtn = [FootModalButton buttonWithTitle:@"Browse all themes…"
                                                            style:FootModalButtonGhost
                                                           target:self
                                                           action:@selector(browseAllThemes:)];
    NSView *themeHeader = [[NSView alloc] initWithFrame:NSZeroRect];
    themeHeader.translatesAutoresizingMaskIntoConstraints = NO;
    [themeHeader addSubview:themeLabel];
    [themeHeader addSubview:browseBtn];
    [NSLayoutConstraint activateConstraints:@[
        [themeLabel.leadingAnchor constraintEqualToAnchor:themeHeader.leadingAnchor],
        [themeLabel.centerYAnchor constraintEqualToAnchor:themeHeader.centerYAnchor],
        [themeLabel.trailingAnchor constraintLessThanOrEqualToAnchor:browseBtn.leadingAnchor constant:-8.0],
        [browseBtn.trailingAnchor constraintEqualToAnchor:themeHeader.trailingAnchor],
        [browseBtn.topAnchor constraintEqualToAnchor:themeHeader.topAnchor],
        [browseBtn.bottomAnchor constraintEqualToAnchor:themeHeader.bottomAnchor],
    ]];
    [cardItems addObject:themeHeader];

    NSArray<NSString *> *curated = @[
        @"grok-night", @"grok-day", @"modus-vivendi", @"modus-operandi",
        @"tokyonight-night", @"catppuccin-mocha", @"nord", @"gruvbox-dark",
    ];
    NSSet<NSString *> *selected = themes_selected_names();
    NSMutableArray<FootThemeSwatchButton *> *swatches = [NSMutableArray array];
    for (NSString *slug in curated) {
        NSDictionary<NSString *, NSString *> *colors = themes_read_colors(slug);
        if (colors == nil)
            continue;
        FootThemeSwatchButton *btn = [[FootThemeSwatchButton alloc] initWithSlug:slug colors:colors];
        btn.target = self;
        btn.action = @selector(selectTheme:);
        btn.chosen = [selected containsObject:slug];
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
    [cardItems addObject:grid];

    NSStackView *cardStack = [NSStackView stackViewWithViews:cardItems];
    cardStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    cardStack.alignment = NSLayoutAttributeLeading;
    cardStack.spacing = 12.0;
    cardStack.translatesAutoresizingMaskIntoConstraints = NO;
    [cardStack setCustomSpacing:8.0 afterView:themeHeader];
    [card addSubview:cardStack];

    [NSLayoutConstraint activateConstraints:@[
        [cardStack.topAnchor constraintEqualToAnchor:card.topAnchor constant:14.0],
        [cardStack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-14.0],
        [cardStack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14.0],
        [cardStack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14.0],
    ]];
    for (NSView *v in cardItems)
        [v.widthAnchor constraintEqualToAnchor:cardStack.widthAnchor].active = YES;

    NSStackView *stack = [NSStackView stackViewWithViews:@[title, sub, card]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeCenterX;
    stack.spacing = 8.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [stack setCustomSpacing:16.0 afterView:sub];
    [card.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;
    return stack;
}

/*
 * Step 2: Integrations & Permissions (2-column hero card + compact CLI row)
 */
- (NSView *)buildHeroColumnWithSymbol:(NSString *)symbol
                                title:(NSString *)title
                                 pill:(FootStatusPill *)pill
                             subtitle:(NSString *)subtitle
                          subtitleOut:(NSTextField **)subtitleOut
                               button:(FootModalButton *)button
{
    NSView *tile = symbol_tile(symbol, 40.0, 17.0);

    NSTextField *t = [NSTextField labelWithString:title];
    t.font = [NSFont systemFontOfSize:13.5 weight:NSFontWeightSemibold];
    t.textColor = NSColor.labelColor;
    t.alignment = NSTextAlignmentCenter;

    NSTextField *s = [NSTextField wrappingLabelWithString:subtitle];
    s.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular];
    s.textColor = NSColor.secondaryLabelColor;
    s.alignment = NSTextAlignmentCenter;
    s.selectable = NO;
    s.preferredMaxLayoutWidth = 220.0;
    if (subtitleOut != NULL)
        *subtitleOut = s;

    NSView *flex = [[NSView alloc] initWithFrame:NSZeroRect];
    flex.translatesAutoresizingMaskIntoConstraints = NO;
    [flex.heightAnchor constraintGreaterThanOrEqualToConstant:4.0].active = YES;
    [flex setContentHuggingPriority:1
                     forOrientation:NSLayoutConstraintOrientationVertical];

    NSStackView *col = [NSStackView stackViewWithViews:@[tile, t, pill, s, flex, button]];
    col.orientation = NSUserInterfaceLayoutOrientationVertical;
    col.distribution = NSStackViewDistributionFill;
    col.alignment = NSLayoutAttributeCenterX;
    col.spacing = 8.0;
    col.edgeInsets = NSEdgeInsetsMake(20.0, 16.0, 18.0, 16.0);
    col.translatesAutoresizingMaskIntoConstraints = NO;
    [col setCustomSpacing:10.0 afterView:tile];
    [col setCustomSpacing:6.0 afterView:t];
    [button.widthAnchor constraintGreaterThanOrEqualToConstant:118.0].active = YES;
    return col;
}

- (NSView *)buildIntegrationsStep
{
    NSTextField *title = [self makeHeading:@"Integrations & permissions" size:19.0];
    NSTextField *sub = [self makeSubtitle:
        @"Optional — everything here can also be changed later from the menu."];

    BOOL installed = NO;
    NSArray<NSString *> *found = detect_agents(&installed);
    NSString *agentSub = found.count > 0
        ? (installed
            ? [NSString stringWithFormat:@"Installed for %@.",
               [found componentsJoinedByString:@", "]]
            : [NSString stringWithFormat:@"Install so %@ can drive tabs, splits, and status.",
               [found componentsJoinedByString:@", "]])
        : @"No local agents found yet (Claude Code, Codex, opencode, Pi).";

    _agentsPill = [[FootStatusPill alloc]
        initWithText:installed ? @"Installed" : (found.count > 0 ? @"Recommended" : @"Not detected")
                tone:installed ? FootStatusPillSuccess
                    : (found.count > 0 ? FootStatusPillAccent : FootStatusPillNeutral)];
    _agentsBtn = [FootModalButton buttonWithTitle:installed ? @"Installed" : @"Install"
                                            style:FootModalButtonSecondary
                                           target:self
                                           action:@selector(installAgents:)];
    _agentsBtn.enabled = found.count > 0 && !installed;
    NSTextField *aSub = nil;
    NSView *leftCol = [self buildHeroColumnWithSymbol:@"sparkles"
                                                title:@"Shoe Agent Skill"
                                                 pill:_agentsPill
                                             subtitle:agentSub
                                          subtitleOut:&aSub
                                               button:_agentsBtn];
    _agentsSubtitle = aSub;

    _permsPill = [[FootStatusPill alloc] initWithText:@"Checking…" tone:FootStatusPillNeutral];
    _permsManageBtn = [FootModalButton buttonWithTitle:@"Manage…"
                                                 style:FootModalButtonSecondary
                                                target:self
                                                action:@selector(openPermissionsPanel:)];
    NSView *rightCol = [self buildHeroColumnWithSymbol:@"hand.raised.fill"
                                                 title:@"System Permissions"
                                                  pill:_permsPill
                                              subtitle:@"Grant access for full disk, screen capture, and notifications."
                                           subtitleOut:NULL
                                                button:_permsManageBtn];

    FootModalCardView *heroCard = [[FootModalCardView alloc] initWithFrame:NSZeroRect];
    NSView *vSep = vertical_hairline();
    [heroCard addSubview:leftCol];
    [heroCard addSubview:vSep];
    [heroCard addSubview:rightCol];

    [NSLayoutConstraint activateConstraints:@[
        [leftCol.topAnchor constraintEqualToAnchor:heroCard.topAnchor],
        [leftCol.bottomAnchor constraintEqualToAnchor:heroCard.bottomAnchor],
        [leftCol.leadingAnchor constraintEqualToAnchor:heroCard.leadingAnchor],
        [vSep.leadingAnchor constraintEqualToAnchor:leftCol.trailingAnchor],
        [vSep.topAnchor constraintEqualToAnchor:heroCard.topAnchor constant:16.0],
        [vSep.bottomAnchor constraintEqualToAnchor:heroCard.bottomAnchor constant:-16.0],
        [rightCol.topAnchor constraintEqualToAnchor:heroCard.topAnchor],
        [rightCol.bottomAnchor constraintEqualToAnchor:heroCard.bottomAnchor],
        [rightCol.leadingAnchor constraintEqualToAnchor:vSep.trailingAnchor],
        [rightCol.trailingAnchor constraintEqualToAnchor:heroCard.trailingAnchor],
        [leftCol.widthAnchor constraintEqualToAnchor:rightCol.widthAnchor],
    ]];

    /* Compact CLI row below hero card */
    FootModalCardView *cliCard = [[FootModalCardView alloc] initWithFrame:NSZeroRect];
    NSView *cliIcon = symbol_tile(@"terminal", 32.0, 14.0);
    NSTextField *cliTitle = [NSTextField labelWithString:@"Command-Line Tool (shoe)"];
    cliTitle.font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightSemibold];
    cliTitle.textColor = NSColor.labelColor;

    const BOOL hasCli = cli_in_path();
    const BOOL canInstall = !hasCli && cli_can_install_directly();
    NSString *targetDir = cli_install_target_dir();
    NSString *cliSubText = hasCli
        ? @"Available in your PATH for shoe @ remote control."
        : (canInstall
            ? [NSString stringWithFormat:@"Link shoe into %@ for shoe @ outside Shoe.", targetDir]
            : @"Copy the symlink command to add shoe to your PATH.");
    _cliSubtitle = [NSTextField wrappingLabelWithString:cliSubText];
    _cliSubtitle.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular];
    _cliSubtitle.textColor = NSColor.secondaryLabelColor;
    _cliSubtitle.selectable = NO;
    _cliSubtitle.preferredMaxLayoutWidth = 320.0;

    NSStackView *cliText = [NSStackView stackViewWithViews:@[cliTitle, _cliSubtitle]];
    cliText.orientation = NSUserInterfaceLayoutOrientationVertical;
    cliText.alignment = NSLayoutAttributeLeading;
    cliText.spacing = 2.0;
    cliText.translatesAutoresizingMaskIntoConstraints = NO;

    _cliBtn = [FootModalButton buttonWithTitle:hasCli ? @"Installed" : (canInstall ? @"Install" : @"Copy Command")
                                         style:FootModalButtonSecondary
                                        target:self
                                        action:@selector(handleCliAction:)];
    _cliBtn.enabled = !hasCli;

    [cliCard addSubview:cliIcon];
    [cliCard addSubview:cliText];
    [cliCard addSubview:_cliBtn];
    [NSLayoutConstraint activateConstraints:@[
        [cliIcon.leadingAnchor constraintEqualToAnchor:cliCard.leadingAnchor constant:16.0],
        [cliIcon.centerYAnchor constraintEqualToAnchor:cliCard.centerYAnchor],
        [cliText.leadingAnchor constraintEqualToAnchor:cliIcon.trailingAnchor constant:12.0],
        [cliText.topAnchor constraintEqualToAnchor:cliCard.topAnchor constant:13.0],
        [cliText.bottomAnchor constraintEqualToAnchor:cliCard.bottomAnchor constant:-13.0],
        [cliText.trailingAnchor constraintLessThanOrEqualToAnchor:_cliBtn.leadingAnchor constant:-12.0],
        [_cliBtn.trailingAnchor constraintEqualToAnchor:cliCard.trailingAnchor constant:-14.0],
        [_cliBtn.centerYAnchor constraintEqualToAnchor:cliCard.centerYAnchor],
        [_cliBtn.widthAnchor constraintGreaterThanOrEqualToConstant:114.0],
    ]];

    NSStackView *stack = [NSStackView stackViewWithViews:@[title, sub, heroCard, cliCard]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeCenterX;
    stack.spacing = 10.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [stack setCustomSpacing:8.0 afterView:title];
    [stack setCustomSpacing:18.0 afterView:sub];
    [heroCard.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;
    [cliCard.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;

    [self refreshPermissions];
    return stack;
}

/*
 * Non-modal floating "Manage Permissions" sub-panel
 */
- (NSView *)permissionRowWithSymbol:(NSString *)symbol
                              title:(NSString *)title
                           subtitle:(NSString *)subtitle
                             button:(FootModalButton *)button
{
    NSView *row = [[NSView alloc] initWithFrame:NSZeroRect];
    row.translatesAutoresizingMaskIntoConstraints = NO;

    NSView *tile = symbol_tile(symbol, 32.0, 14.0);
    NSTextField *t = [NSTextField labelWithString:title];
    t.font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightSemibold];
    t.textColor = NSColor.labelColor;

    NSTextField *s = [NSTextField wrappingLabelWithString:subtitle];
    s.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular];
    s.textColor = NSColor.secondaryLabelColor;
    s.selectable = NO;
    s.preferredMaxLayoutWidth = 240.0;

    NSStackView *text = [NSStackView stackViewWithViews:@[t, s]];
    text.orientation = NSUserInterfaceLayoutOrientationVertical;
    text.alignment = NSLayoutAttributeLeading;
    text.spacing = 2.0;
    text.translatesAutoresizingMaskIntoConstraints = NO;

    [row addSubview:tile];
    [row addSubview:text];
    [row addSubview:button];

    [NSLayoutConstraint activateConstraints:@[
        [tile.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16.0],
        [tile.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [text.leadingAnchor constraintEqualToAnchor:tile.trailingAnchor constant:12.0],
        [text.topAnchor constraintEqualToAnchor:row.topAnchor constant:13.0],
        [text.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-13.0],
        [text.trailingAnchor constraintLessThanOrEqualToAnchor:button.leadingAnchor constant:-12.0],
        [button.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16.0],
        [button.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [button.widthAnchor constraintGreaterThanOrEqualToConstant:106.0],
    ]];
    return row;
}

- (void)buildPermissionsPanel
{
    _permsPanel = [[FootModalPanel alloc] initWithWidth:460.0];
    _permsPanel.accessibilityTitle = @"Manage Permissions";
    __weak FootOnboardingController *weakSelf = self;
    _permsPanel.onCancel = ^{
        [weakSelf closePermissionsPanel:nil];
    };

    NSView *surface = _permsPanel.surface;

    FootAmbientBackdrop *bg = [[FootAmbientBackdrop alloc] initWithFrame:NSZeroRect];
    bg.particlesEnabled = NO;
    bg.translatesAutoresizingMaskIntoConstraints = NO;
    [surface addSubview:bg];

    NSImageView *icon = modal_icon_view(56.0);
    NSTextField *title = [self makeHeading:@"Manage Permissions" size:18.0];

    _fdaBtn = [FootModalButton buttonWithTitle:@"Grant…"
                                         style:FootModalButtonSecondary
                                        target:self
                                        action:@selector(grantFullDiskAccess:)];
    _screenBtn = [FootModalButton buttonWithTitle:@"Grant…"
                                            style:FootModalButtonSecondary
                                           target:self
                                           action:@selector(grantScreenRecording:)];

    NSMutableArray<NSView *> *rows = [NSMutableArray arrayWithObjects:
        [self permissionRowWithSymbol:@"externaldrive"
                                title:@"Full Disk Access"
                             subtitle:@"Allows processes in Shoe to open files in protected folders."
                               button:_fdaBtn],
        modal_hairline(),
        [self permissionRowWithSymbol:@"rectangle.dashed.badge.record"
                                title:@"Screen & System Audio Recording"
                             subtitle:@"Allows processes and agents in Shoe to capture windows and audio."
                               button:_screenBtn],
        nil];

    if (in_app_bundle()) {
        _notifBtn = [FootModalButton buttonWithTitle:@"Allow"
                                               style:FootModalButtonSecondary
                                              target:self
                                              action:@selector(handleNotificationsAction:)];
        [rows addObject:modal_hairline()];
        [rows addObject:[self permissionRowWithSymbol:@"bell"
                                                title:@"Notifications"
                                             subtitle:@"Alerts you when long commands finish or an agent waits."
                                               button:_notifBtn]];
    } else {
        _notifBtn = nil;
    }

    FootModalCardView *card = [[FootModalCardView alloc] initWithFrame:NSZeroRect];
    NSStackView *list = [NSStackView stackViewWithViews:rows];
    list.orientation = NSUserInterfaceLayoutOrientationVertical;
    list.spacing = 0;
    list.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:list];
    [NSLayoutConstraint activateConstraints:@[
        [list.topAnchor constraintEqualToAnchor:card.topAnchor],
        [list.bottomAnchor constraintEqualToAnchor:card.bottomAnchor],
        [list.leadingAnchor constraintEqualToAnchor:card.leadingAnchor],
        [list.trailingAnchor constraintEqualToAnchor:card.trailingAnchor],
    ]];
    for (NSView *r in rows)
        [r.widthAnchor constraintEqualToAnchor:list.widthAnchor].active = YES;

    NSStackView *body = [NSStackView stackViewWithViews:@[icon, title, card]];
    body.orientation = NSUserInterfaceLayoutOrientationVertical;
    body.alignment = NSLayoutAttributeCenterX;
    body.spacing = 12.0;
    body.translatesAutoresizingMaskIntoConstraints = NO;
    [surface addSubview:body];
    [card.widthAnchor constraintEqualToAnchor:body.widthAnchor].active = YES;

    NSView *div = modal_hairline();
    [surface addSubview:div];

    FootModalButton *doneBtn = [FootModalButton buttonWithTitle:@"Done"
                                                          style:FootModalButtonPrimary
                                                         target:self
                                                         action:@selector(closePermissionsPanel:)];
    doneBtn.keyEquivalent = @"\r";
    [surface addSubview:doneBtn];

    [NSLayoutConstraint activateConstraints:@[
        [bg.topAnchor constraintEqualToAnchor:surface.topAnchor],
        [bg.leadingAnchor constraintEqualToAnchor:surface.leadingAnchor],
        [bg.trailingAnchor constraintEqualToAnchor:surface.trailingAnchor],
        [bg.bottomAnchor constraintEqualToAnchor:div.topAnchor],

        [body.topAnchor constraintEqualToAnchor:surface.topAnchor constant:26.0],
        [body.leadingAnchor constraintEqualToAnchor:surface.leadingAnchor constant:22.0],
        [body.trailingAnchor constraintEqualToAnchor:surface.trailingAnchor constant:-22.0],

        [div.topAnchor constraintEqualToAnchor:body.bottomAnchor constant:20.0],
        [div.leadingAnchor constraintEqualToAnchor:surface.leadingAnchor],
        [div.trailingAnchor constraintEqualToAnchor:surface.trailingAnchor],

        [doneBtn.topAnchor constraintEqualToAnchor:div.bottomAnchor constant:14.0],
        [doneBtn.bottomAnchor constraintEqualToAnchor:surface.bottomAnchor constant:-14.0],
        [doneBtn.trailingAnchor constraintEqualToAnchor:surface.trailingAnchor constant:-20.0],
        [doneBtn.widthAnchor constraintGreaterThanOrEqualToConstant:96.0],
    ]];
}

- (void)applyPermissionsUI
{
    const BOOL fda = has_full_disk_access();
    const BOOL screen = has_screen_recording_access();
    const BOOL hasNotif = in_app_bundle();
    const BOOL notifGranted = hasNotif && _notifLoaded &&
        (_notifStatus == UNAuthorizationStatusAuthorized ||
         _notifStatus == UNAuthorizationStatusProvisional);

    NSInteger total = hasNotif ? 3 : 2;
    NSInteger granted = (fda ? 1 : 0) + (screen ? 1 : 0) + (notifGranted ? 1 : 0);

    if (_permsPill != nil) {
        if (hasNotif && !_notifLoaded) {
            _permsPill.text = @"Checking…";
            _permsPill.tone = FootStatusPillNeutral;
        } else if (granted == total) {
            _permsPill.text = @"All granted";
            _permsPill.tone = FootStatusPillSuccess;
        } else if (granted == 0) {
            _permsPill.text = @"None granted yet";
            _permsPill.tone = FootStatusPillNeutral;
        } else {
            _permsPill.text = [NSString stringWithFormat:@"%ld of %ld granted",
                (long)granted, (long)total];
            _permsPill.tone = FootStatusPillAccent;
        }
    }

    if (_fdaBtn != nil) {
        _fdaBtn.title = fda ? @"Granted" : @"Grant…";
        _fdaBtn.enabled = !fda;
    }
    if (_screenBtn != nil) {
        _screenBtn.title = screen ? @"Granted" : @"Grant…";
        _screenBtn.enabled = !screen;
    }
    if (_notifBtn != nil) {
        if (notifGranted) {
            _notifBtn.title = @"Granted";
            _notifBtn.enabled = NO;
        } else if (_notifLoaded && _notifStatus == UNAuthorizationStatusDenied) {
            _notifBtn.title = @"Open Settings";
            _notifBtn.enabled = YES;
        } else {
            _notifBtn.title = @"Allow";
            _notifBtn.enabled = YES;
        }
    }
}

- (void)refreshPermissions
{
    [self applyPermissionsUI];
    if (!in_app_bundle())
        return;

    __weak FootOnboardingController *weakSelf = self;
    [UNUserNotificationCenter.currentNotificationCenter
        getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *s) {
            dispatch_async(dispatch_get_main_queue(), ^{
                FootOnboardingController *strong = weakSelf;
                if (strong == nil)
                    return;
                strong->_notifStatus = s.authorizationStatus;
                strong->_notifLoaded = YES;
                [strong applyPermissionsUI];
            });
        }];
}

- (void)openPermissionsPanel:(id)sender
{
    (void)sender;
    if (_permsPanel == nil)
        [self buildPermissionsPanel];
    [self refreshPermissions];
    [_permsPanel centerOverWindow:_panel];
    if (_panel != nil && _permsPanel.parentWindow != _panel)
        [_panel addChildWindow:_permsPanel ordered:NSWindowAbove];
    [_permsPanel makeKeyAndOrderFront:nil];
}

- (void)closePermissionsPanel:(id)sender
{
    (void)sender;
    if (_permsPanel != nil) {
        if (_panel != nil && _permsPanel.parentWindow == _panel)
            [_panel removeChildWindow:_permsPanel];
        [_permsPanel orderOut:nil];
    }
    if (_panel != nil && _panel.isVisible)
        [_panel makeKeyWindow];
}

- (void)grantFullDiskAccess:(id)sender
{
    (void)sender;
    if (getenv("SHOE_SMOKE_DIR") == NULL)
        [NSUserDefaults.standardUserDefaults setInteger:_step forKey:onboarding_step_key];
    open_system_settings(@"x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles");
}

- (void)grantScreenRecording:(id)sender
{
    (void)sender;
    if (getenv("SHOE_SMOKE_DIR") == NULL)
        [NSUserDefaults.standardUserDefaults setInteger:_step forKey:onboarding_step_key];
    if (!CGRequestScreenCaptureAccess())
        open_system_settings(@"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture");
    [self refreshPermissions];
}

- (void)handleNotificationsAction:(id)sender
{
    (void)sender;
    if (!in_app_bundle())
        return;

    if (_notifLoaded && _notifStatus == UNAuthorizationStatusDenied) {
        NSString *bid = NSBundle.mainBundle.bundleIdentifier;
        NSString *url = bid.length > 0
            ? [NSString stringWithFormat:
                @"x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=%@", bid]
            : @"x-apple.systempreferences:com.apple.preference.notifications";
        open_system_settings(url);
        return;
    }

    __weak FootOnboardingController *weakSelf = self;
    [UNUserNotificationCenter.currentNotificationCenter
        requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound |
                                         UNAuthorizationOptionBadge)
                      completionHandler:^(BOOL granted, NSError *error) {
                          (void)granted;
                          (void)error;
                          dispatch_async(dispatch_get_main_queue(), ^{
                              [weakSelf refreshPermissions];
                          });
                      }];
}

/*
 * Step 3: Migrate config
 */
- (NSString *)agentDisplayName:(NSString *)key
{
    if ([key isEqualToString:@"codex"])
        return @"Codex";
    if ([key isEqualToString:@"opencode"])
        return @"opencode";
    return @"Claude Code";
}

- (NSString *)migrationPromptText
{
    NSString *sources = _detectedConfigs.count > 0
        ? [_detectedConfigs componentsJoinedByString:@", "]
        : @"Ghostty, iTerm2, Kitty, Alacritty, WezTerm, or tmux";
    return [NSString stringWithFormat:
        @"Inspect my existing terminal configuration (%@) and translate my font, theme "
         "preference, scrollback, and custom keybindings into ~/.config/shoe/shoe.ini. "
         "Show me a diff before writing anything.", sources];
}

- (void)updateMigrationUI
{
    if (_selectedAgent == nil)
        _selectedAgent = @"claude";

    const BOOL skipped = [_selectedAgent isEqualToString:@"skip"];
    for (FootAgentOptionCard *c in _agentCards)
        c.chosen = [c.agentKey isEqualToString:_selectedAgent];

    if (_migrateSubtitle != nil) {
        if (skipped) {
            _migrateSubtitle.stringValue =
                @"You can start fresh with Shoe's defaults or edit ~/.config/shoe/shoe.ini anytime.";
        } else if (_detectedConfigs.count > 0) {
            _migrateSubtitle.stringValue = [NSString stringWithFormat:
                @"Found configs for %@. Paste this prompt into %@:",
                [_detectedConfigs componentsJoinedByString:@", "],
                [self agentDisplayName:_selectedAgent]];
        } else {
            _migrateSubtitle.stringValue = [NSString stringWithFormat:
                @"Paste this prompt into %@ to bring over settings from another terminal:",
                [self agentDisplayName:_selectedAgent]];
        }
    }

    if (_migratePromptLabel != nil) {
        _migratePromptLabel.stringValue = [self migrationPromptText];
        _migratePromptLabel.textColor = skipped
            ? NSColor.tertiaryLabelColor : NSColor.secondaryLabelColor;
    }
    if (_copyPromptBtn != nil) {
        _copyPromptBtn.enabled = !skipped;
        _copyPromptBtn.title = @"Copy Prompt";
    }
}

- (NSView *)buildMigrateStep
{
    _detectedConfigs = detect_foreign_configs();
    NSSet<NSString *> *installedAgents = detect_agent_set();

    if (_selectedAgent == nil) {
        if ([installedAgents containsObject:@"claude"])
            _selectedAgent = @"claude";
        else if ([installedAgents containsObject:@"codex"])
            _selectedAgent = @"codex";
        else if ([installedAgents containsObject:@"opencode"])
            _selectedAgent = @"opencode";
        else
            _selectedAgent = @"claude";
    }

    NSTextField *title = [self makeHeading:@"Migrate your config" size:19.0];
    NSTextField *sub = [self makeSubtitle:
        @"Choose your agent to translate key bindings, font, and scrollback into shoe.ini."];

    _agentCards = @[
        [[FootAgentOptionCard alloc] initWithKey:@"claude"
                                           title:@"Claude Code"
                                          symbol:@"sparkles"
                                        detected:[installedAgents containsObject:@"claude"]],
        [[FootAgentOptionCard alloc] initWithKey:@"codex"
                                           title:@"Codex"
                                          symbol:@"chevron.left.forwardslash.chevron.right"
                                        detected:[installedAgents containsObject:@"codex"]],
        [[FootAgentOptionCard alloc] initWithKey:@"opencode"
                                           title:@"opencode"
                                          symbol:@"terminal"
                                        detected:[installedAgents containsObject:@"opencode"]],
        [[FootAgentOptionCard alloc] initWithKey:@"skip"
                                           title:@"Skip"
                                          symbol:@"nosign"
                                        detected:NO],
    ];
    for (FootAgentOptionCard *c in _agentCards) {
        c.target = self;
        c.action = @selector(selectAgent:);
    }

    NSStackView *agentRow = [NSStackView stackViewWithViews:_agentCards];
    agentRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    agentRow.distribution = NSStackViewDistributionFillEqually;
    agentRow.spacing = 10.0;

    FootModalCardView *card = [[FootModalCardView alloc] initWithFrame:NSZeroRect];
    _migrateSubtitle = [NSTextField wrappingLabelWithString:@""];
    _migrateSubtitle.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightMedium];
    _migrateSubtitle.textColor = NSColor.labelColor;
    _migrateSubtitle.alignment = NSTextAlignmentCenter;
    _migrateSubtitle.selectable = NO;
    _migrateSubtitle.preferredMaxLayoutWidth = 480.0;
    _migrateSubtitle.translatesAutoresizingMaskIntoConstraints = NO;

    _migratePromptLabel = [NSTextField wrappingLabelWithString:@""];
    _migratePromptLabel.font = [NSFont monospacedSystemFontOfSize:11.5 weight:NSFontWeightRegular];
    _migratePromptLabel.textColor = NSColor.secondaryLabelColor;
    _migratePromptLabel.selectable = YES;
    _migratePromptLabel.preferredMaxLayoutWidth = 480.0;
    _migratePromptLabel.translatesAutoresizingMaskIntoConstraints = NO;

    _copyPromptBtn = [FootModalButton buttonWithTitle:@"Copy Prompt"
                                                style:FootModalButtonSecondary
                                               target:self
                                               action:@selector(copyMigrationPrompt:)];

    [card addSubview:_migrateSubtitle];
    [card addSubview:_migratePromptLabel];
    [card addSubview:_copyPromptBtn];
    [NSLayoutConstraint activateConstraints:@[
        [_migrateSubtitle.topAnchor constraintEqualToAnchor:card.topAnchor constant:14.0],
        [_migrateSubtitle.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
        [_migrateSubtitle.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0],
        [_migratePromptLabel.topAnchor constraintEqualToAnchor:_migrateSubtitle.bottomAnchor constant:10.0],
        [_migratePromptLabel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
        [_migratePromptLabel.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0],
        [_copyPromptBtn.topAnchor constraintEqualToAnchor:_migratePromptLabel.bottomAnchor constant:14.0],
        [_copyPromptBtn.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-14.0],
        [_copyPromptBtn.centerXAnchor constraintEqualToAnchor:card.centerXAnchor],
        [_copyPromptBtn.widthAnchor constraintGreaterThanOrEqualToConstant:160.0],
    ]];

    NSTextField *note = [NSTextField labelWithString:
        @"Already use foot? Shoe reads ~/.config/foot/foot.ini automatically."];
    note.alignment = NSTextAlignmentCenter;
    note.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular];
    note.textColor = NSColor.tertiaryLabelColor;

    NSStackView *stack = [NSStackView stackViewWithViews:@[title, sub, agentRow, card, note]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeCenterX;
    stack.spacing = 10.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [stack setCustomSpacing:8.0 afterView:title];
    [stack setCustomSpacing:16.0 afterView:sub];
    [stack setCustomSpacing:12.0 afterView:agentRow];
    [agentRow.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;
    [card.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;

    [self updateMigrationUI];
    return stack;
}

/*
 * Navigation & actions
 */
- (void)renderStep:(NSInteger)step
{
    [self closePermissionsPanel:nil];
    _step = MAX(0, MIN(kTotalSteps - 1, step));
    for (NSView *sub in [_contentHost.subviews copy])
        [sub removeFromSuperview];

    _appearanceCards = nil;
    _styleCards = nil;
    _tabCards = nil;
    _swatches = nil;
    _agentsBtn = nil;
    _agentsPill = nil;
    _agentsSubtitle = nil;
    _permsPill = nil;
    _permsManageBtn = nil;
    _cliBtn = nil;
    _cliSubtitle = nil;
    _agentCards = nil;
    _migrateSubtitle = nil;
    _migratePromptLabel = nil;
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

- (void)showAtStep:(NSInteger)step
{
    [self ensureActiveObserver];
    if (_panel == nil)
        [self buildPanel];

    [self renderStep:step];
    [_panel centerOverWindow:nil];
    [NSApp activate];
    [_panel makeKeyAndOrderFront:nil];
    if (step == 0)
        [_backdrop startAnimating];
}

- (void)show
{
    [self showAtStep:0];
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
    if (getenv("SHOE_SMOKE_DIR") == NULL) {
        NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
        [ud setBool:YES forKey:onboarding_done_key];
        [ud removeObjectForKey:onboarding_step_key];
    }
    [self closePermissionsPanel:nil];
    [self removeActiveObserver];
    [_backdrop stopAnimating];
    [_panel orderOut:nil];
}

- (void)syncLookCards
{
    NSString *curApp = nil, *curStyle = nil, *curTab = nil;
    read_current_look(&curApp, &curStyle, &curTab);
    for (FootVisualOptionCard *c in _appearanceCards)
        c.chosen = [c.optionKey isEqualToString:curApp];
    for (FootVisualOptionCard *c in _styleCards)
        c.chosen = [c.optionKey isEqualToString:curStyle];
    for (FootVisualOptionCard *c in _tabCards)
        c.chosen = [c.optionKey isEqualToString:curTab];
    NSSet<NSString *> *selected = themes_selected_names();
    for (FootThemeSwatchButton *b in _swatches)
        b.chosen = [selected containsObject:b.themeSlug];
}

- (void)selectAppearance:(FootVisualOptionCard *)sender
{
    themes_set_appearance_mode(sender.optionKey);
    [self syncLookCards];
}

- (void)selectWindowStyle:(FootVisualOptionCard *)sender
{
    const BOOL glass = [sender.optionKey isEqualToString:@"glass"];
    FootIni *ini = [FootIni load:YES];
    if (ini != nil) {
        [ini set:@"alpha" in:@"colors-dark" to:glass ? @"0.85" : @"1"];
        [ini set:@"alpha" in:@"colors-light" to:glass ? @"0.85" : @"1"];
        [ini set:@"blur" in:@"colors-dark" to:glass ? @"yes" : @"no"];
        [ini set:@"blur" in:@"colors-light" to:glass ? @"yes" : @"no"];
        if ([ini save])
            app_reload_config();
    }
    [self syncLookCards];
}

- (void)selectTabBar:(FootVisualOptionCard *)sender
{
    FootIni *ini = [FootIni load:YES];
    if (ini != nil) {
        [ini set:@"macos-titlebar-style" in:@"main" to:sender.optionKey];
        if ([ini save])
            app_reload_config();
    }
    [self syncLookCards];
}

- (void)selectTheme:(FootThemeSwatchButton *)sender
{
    themes_apply_name(sender.themeSlug);
    [self syncLookCards];
}

- (void)browseAllThemes:(id)sender
{
    (void)sender;
    palette_show_themes();
}

- (void)selectAgent:(FootAgentOptionCard *)sender
{
    _selectedAgent = [sender.agentKey copy];
    [self updateMigrationUI];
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
        _agentsPill.text = @"Installed";
        _agentsPill.tone = FootStatusPillSuccess;
        _agentsSubtitle.stringValue = foreign > 0
            ? @"Installed. An existing shoe skill for another agent was left untouched."
            : @"Skill installed. Active from your next agent session.";
    } else if (foreign > 0) {
        _agentsBtn.title = @"Skipped";
        _agentsBtn.enabled = NO;
        _agentsPill.text = @"Skipped";
        _agentsPill.tone = FootStatusPillNeutral;
        _agentsSubtitle.stringValue = @"An existing skill named shoe was left untouched.";
    } else {
        _agentsBtn.title = @"No Agents";
        _agentsBtn.enabled = NO;
    }
}

- (void)handleCliAction:(id)sender
{
    (void)sender;
    if (cli_can_install_directly()) {
        NSString *installedPath = nil;
        NSString *errText = nil;
        if (cli_install_symlink(&installedPath, &errText)) {
            _cliBtn.title = @"Installed";
            _cliBtn.enabled = NO;
            if (_cliSubtitle != nil)
                _cliSubtitle.stringValue = [NSString stringWithFormat:@"Linked to %@.", installedPath];
            return;
        }
        if (_cliSubtitle != nil && errText.length > 0)
            _cliSubtitle.stringValue = [NSString stringWithFormat:@"%@ Copied command instead.", errText];
    }

    NSPasteboard *pb = NSPasteboard.generalPasteboard;
    [pb clearContents];
    [pb setString:cli_copy_command() forType:NSPasteboardTypeString];

    const NSUInteger gen = ++_copyGen;
    _cliBtn.title = @"Copied";
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (self->_copyGen == gen && self->_cliBtn != nil && self->_cliBtn.enabled)
            self->_cliBtn.title = cli_can_install_directly() ? @"Install" : @"Copy Command";
    });
}

- (void)copyMigrationPrompt:(id)sender
{
    (void)sender;
    NSPasteboard *pb = NSPasteboard.generalPasteboard;
    [pb clearContents];
    [pb setString:[self migrationPromptText] forType:NSPasteboardTypeString];

    const NSUInteger gen = ++_copyGen;
    _copyPromptBtn.title = @"Copied to Clipboard";
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (self->_copyGen == gen && self->_copyPromptBtn != nil && self->_copyPromptBtn.enabled)
            self->_copyPromptBtn.title = @"Copy Prompt";
    });
}

- (void)windowDidBecomeKey:(NSNotification *)notification
{
    (void)notification;
    if (_step == 1) {
        [self syncLookCards];
    } else if (_step == 2) {
        [self refreshPermissions];
    }
}

- (void)windowWillClose:(NSNotification *)notification
{
    (void)notification;
    [self closePermissionsPanel:nil];
    [self removeActiveObserver];
    [_backdrop stopAnimating];
}

@end

static FootOnboardingController *
onboarding_controller(void)
{
    static FootOnboardingController *controller;
    if (controller == nil)
        controller = [[FootOnboardingController alloc] init];
    return controller;
}

void
onboarding_show(void)
{
    [onboarding_controller() show];
}

void
onboarding_maybe_show(void)
{
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if ([ud boolForKey:onboarding_done_key])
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

    /* Resume where the user left off (e.g. after macOS "Quit & Reopen" for permissions) */
    if ([ud objectForKey:onboarding_step_key] != nil) {
        [onboarding_controller() showAtStep:[ud integerForKey:onboarding_step_key]];
        return;
    }

    /* Existing users with a config file don't need the first-run wizard */
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *home = NSHomeDirectory();
    if ([fm fileExistsAtPath:[home stringByAppendingPathComponent:@".config/shoe/shoe.ini"]] ||
        [fm fileExistsAtPath:[home stringByAppendingPathComponent:@".config/foot/foot.ini"]])
    {
        [ud setBool:YES forKey:onboarding_done_key];
        return;
    }

    onboarding_show();
}
