#import "app.h"
#import "modal.h"

/*
 * Shoe > About Shoe: translucent centered panel with a soft warm-cream
 * radial glow echoing Shoe's app icon, click-to-copy version pill, and
 * quiet links to documentation and source. Ambient particles run only
 * while the panel is visible (and stay off under Reduce Motion).
 */

@interface FootAboutController : NSObject <NSWindowDelegate>
@end

@implementation FootAboutController {
    FootModalPanel *_panel;
    FootAmbientBackdrop *_backdrop;
    FootModalPillButton *_versionPill;
    NSString *_versionLabel;
    NSString *_copyString;
    NSUInteger _copyGen;
}

- (void)buildPanel
{
    NSBundle *bundle = NSBundle.mainBundle;
    NSString *shortVer = [bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    if (![shortVer isKindOfClass:NSString.class] || shortVer.length == 0)
        shortVer = @SHOE_VERSION;
    NSString *build = [bundle objectForInfoDictionaryKey:@"CFBundleVersion"];
    const BOOL hasBuild = [build isKindOfClass:NSString.class] && build.length > 0 &&
        ![build isEqualToString:shortVer];

    _versionLabel = hasBuild
        ? [NSString stringWithFormat:@"%@ (%@)", shortVer, build] : shortVer;
    _copyString = [NSString stringWithFormat:@"Shoe %@", _versionLabel];

    _panel = [[FootModalPanel alloc] initWithWidth:340.0];
    _panel.delegate = self;
    _panel.accessibilityTitle = @"About Shoe";
    __weak FootAboutController *weakSelf = self;
    _panel.onCancel = ^{
        [weakSelf close:nil];
    };

    NSView *surface = _panel.surface;

    /* Ambient glow + drifting motes spanning the upper hero */
    _backdrop = [[FootAmbientBackdrop alloc] initWithFrame:NSZeroRect];
    _backdrop.translatesAutoresizingMaskIntoConstraints = NO;
    [surface addSubview:_backdrop];

    NSImageView *icon = modal_icon_view(84.0);
    [surface addSubview:icon];

    NSTextField *title = [NSTextField labelWithString:@"Shoe"];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.alignment = NSTextAlignmentCenter;
    title.attributedStringValue = [[NSAttributedString alloc]
        initWithString:@"Shoe"
            attributes:@{
                NSFontAttributeName: [NSFont systemFontOfSize:21.0 weight:NSFontWeightSemibold],
                NSForegroundColorAttributeName: NSColor.labelColor,
                NSKernAttributeName: @(-0.35),
            }];
    [surface addSubview:title];

    _versionPill = [FootModalPillButton pillWithTitle:_versionLabel
                                               target:self
                                               action:@selector(copyVersion:)];
    _versionPill.toolTip = @"Click to copy version";
    _versionPill.accessibilityLabel = [NSString stringWithFormat:@"Version %@, click to copy", _versionLabel];
    [surface addSubview:_versionPill];

    NSTextField *subtitle = [NSTextField labelWithString:@"Native macOS terminal · built on foot"];
    subtitle.translatesAutoresizingMaskIntoConstraints = NO;
    subtitle.alignment = NSTextAlignmentCenter;
    subtitle.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightRegular];
    subtitle.textColor = NSColor.secondaryLabelColor;
    [surface addSubview:subtitle];

    NSView *divider = modal_hairline();
    [surface addSubview:divider];

    FootModalButton *siteBtn = [FootModalButton buttonWithTitle:@"Website"
                                                          style:FootModalButtonGhost
                                                         target:self
                                                         action:@selector(openLink:)];
    siteBtn.identifier = @"https://screenisland.com/shoe/";

    FootModalButton *changelogBtn = [FootModalButton buttonWithTitle:@"Changelog"
                                                               style:FootModalButtonGhost
                                                              target:self
                                                              action:@selector(openLink:)];
    changelogBtn.identifier = @"https://screenisland.com/shoe/docs/changelog/";

    FootModalButton *githubBtn = [FootModalButton buttonWithTitle:@"GitHub"
                                                            style:FootModalButtonGhost
                                                           target:self
                                                           action:@selector(openLink:)];
    githubBtn.identifier = @"https://github.com/gobijan/shoe";

    FootModalButton *licenseBtn = [FootModalButton buttonWithTitle:@"License"
                                                             style:FootModalButtonGhost
                                                            target:self
                                                            action:@selector(openLink:)];
    licenseBtn.identifier = @"https://github.com/gobijan/shoe/blob/main/LICENSE";

    NSStackView *links = [NSStackView stackViewWithViews:@[
        siteBtn, changelogBtn, githubBtn, licenseBtn]];
    links.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    links.alignment = NSLayoutAttributeCenterY;
    links.spacing = 10.0;
    links.translatesAutoresizingMaskIntoConstraints = NO;
    [surface addSubview:links];

    [NSLayoutConstraint activateConstraints:@[
        [_backdrop.topAnchor constraintEqualToAnchor:surface.topAnchor],
        [_backdrop.leadingAnchor constraintEqualToAnchor:surface.leadingAnchor],
        [_backdrop.trailingAnchor constraintEqualToAnchor:surface.trailingAnchor],
        [_backdrop.bottomAnchor constraintEqualToAnchor:divider.topAnchor],

        [icon.topAnchor constraintEqualToAnchor:surface.topAnchor constant:32.0],
        [icon.centerXAnchor constraintEqualToAnchor:surface.centerXAnchor],

        [title.topAnchor constraintEqualToAnchor:icon.bottomAnchor constant:12.0],
        [title.centerXAnchor constraintEqualToAnchor:surface.centerXAnchor],

        [_versionPill.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:10.0],
        [_versionPill.centerXAnchor constraintEqualToAnchor:surface.centerXAnchor],

        [subtitle.topAnchor constraintEqualToAnchor:_versionPill.bottomAnchor constant:12.0],
        [subtitle.centerXAnchor constraintEqualToAnchor:surface.centerXAnchor],
        [subtitle.leadingAnchor constraintGreaterThanOrEqualToAnchor:surface.leadingAnchor constant:20.0],
        [subtitle.trailingAnchor constraintLessThanOrEqualToAnchor:surface.trailingAnchor constant:-20.0],

        [divider.topAnchor constraintEqualToAnchor:subtitle.bottomAnchor constant:24.0],
        [divider.leadingAnchor constraintEqualToAnchor:surface.leadingAnchor],
        [divider.trailingAnchor constraintEqualToAnchor:surface.trailingAnchor],

        [links.topAnchor constraintEqualToAnchor:divider.bottomAnchor constant:12.0],
        [links.bottomAnchor constraintEqualToAnchor:surface.bottomAnchor constant:-14.0],
        [links.centerXAnchor constraintEqualToAnchor:surface.centerXAnchor],
    ]];
}

- (void)show
{
    if (_panel == nil)
        [self buildPanel];

    if (!_panel.isVisible)
        [_panel centerOverWindow:nil];

    [NSApp activate];
    [_panel makeKeyAndOrderFront:nil];
    [_panel makeFirstResponder:nil];
    [_backdrop startAnimating];
}

- (void)close:(id)sender
{
    [_backdrop stopAnimating];
    [_panel orderOut:nil];
}

- (void)copyVersion:(id)sender
{
    NSPasteboard *pb = NSPasteboard.generalPasteboard;
    [pb clearContents];
    [pb setString:_copyString forType:NSPasteboardTypeString];

    const NSUInteger gen = ++_copyGen;
    _versionPill.title = @"Copied";
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (self->_copyGen == gen)
            self->_versionPill.title = self->_versionLabel;
    });
}

- (void)openLink:(NSButton *)sender
{
    if (sender.identifier.length == 0)
        return;
    NSURL *url = [NSURL URLWithString:sender.identifier];
    if (url != nil)
        [NSWorkspace.sharedWorkspace openURL:url];
}

- (void)windowWillClose:(NSNotification *)notification
{
    [_backdrop stopAnimating];
}

@end

void
about_show(void)
{
    static FootAboutController *controller;
    if (controller == nil)
        controller = [[FootAboutController alloc] init];
    [controller show];
}
