#import "app.h"
#import "modal.h"

#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <unistd.h>
#include <sys/wait.h>

/* The system's, not foot's spawn.h (the project's root is an include directory) */
#include <sys/../spawn.h>

extern char **environ;

#define LOG_MODULE "updates"
#define LOG_ENABLE_DBG 0
#include "log.h"

/*
 * Shoe > Check for Updates…, with Sparkle 2 (https://sparkle-project.org)
 * and a custom translucent modal UI (modal.h) implementing SPUUserDriver.
 *
 * Only the released Shoe.app (macos/dist.sh) contains Sparkle.framework.
 * It's loaded at runtime so no other build depends on it. The appcast and
 * EdDSA public key are in Info.plist (SUFeedURL, SUPublicEDKey).
 *
 * If Shoe.app was replaced while running (e.g. `brew upgrade`), there is
 * nothing to download: Shoe shows the same compact restart modal instead.
 */

/* Sparkle 2.x enums (from SPUUserUpdateState.h) */
typedef NS_ENUM(NSInteger, FootSparkleChoice) {
    FootSparkleChoiceSkip = 0,
    FootSparkleChoiceInstall = 1,
    FootSparkleChoiceDismiss = 2,
};

typedef NS_ENUM(NSInteger, FootSparkleStage) {
    FootSparkleStageNotDownloaded = 0,
    FootSparkleStageDownloaded = 1,
    FootSparkleStageInstalling = 2,
};

/* Minimal runtime-matched Sparkle 2.10 protocols */
@protocol FootSparkleUpdater <NSObject>
- (instancetype)initWithHostBundle:(NSBundle *)hostBundle
                 applicationBundle:(NSBundle *)applicationBundle
                        userDriver:(id)userDriver
                          delegate:(id)delegate;
- (BOOL)startUpdater:(NSError * __autoreleasing *)error;
- (void)checkForUpdates;
@property (nonatomic, readonly) BOOL canCheckForUpdates;
@end

@protocol FootSparkleAppcastItem <NSObject>
@property (nonatomic, copy, readonly) NSString *versionString;
@property (nonatomic, copy, readonly) NSString *displayVersionString;
@property (nonatomic, readonly) NSURL *infoURL;
@property (nonatomic, getter=isInformationOnlyUpdate, readonly) BOOL informationOnlyUpdate;
@property (nonatomic, copy, readonly) NSString *itemDescription;
@end

@protocol FootSparkleUpdateState <NSObject>
@property (nonatomic, readonly) FootSparkleStage stage;
@property (nonatomic, readonly) BOOL userInitiated;
@end

@protocol FootSparkleDownloadData <NSObject>
@property (nonatomic, readonly) NSData *data;
@end

@protocol FootSparklePermissionResponse <NSObject>
- (instancetype)initWithAutomaticUpdateChecks:(BOOL)automaticUpdateChecks
                   automaticUpdateDownloading:(NSNumber *)automaticUpdateDownloading
                            sendSystemProfile:(BOOL)sendSystemProfile;
@end

/*
 * Slim 4pt monochrome progress bar (zero timers: uses a Core Animation slide
 * while indeterminate, stopped when hidden or under Reduce Motion).
 */
@interface FootUpdateProgressBar : NSView
@property (nonatomic) BOOL indeterminate;
@property (nonatomic) double progress;  /* 0.0 .. 1.0 */
@end

@implementation FootUpdateProgressBar {
    CALayer *_fill;
}

- (instancetype)initWithFrame:(NSRect)frame
{
    self = [super initWithFrame:frame];
    if (self == nil)
        return nil;

    self.wantsLayer = YES;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.layer.cornerRadius = 2.0;
    self.layer.masksToBounds = YES;

    _fill = [CALayer layer];
    _fill.cornerRadius = 2.0;
    [self.layer addSublayer:_fill];

    [self.heightAnchor constraintEqualToConstant:4.0].active = YES;
    [self refreshAppearance];
    return self;
}

- (void)setIndeterminate:(BOOL)indeterminate
{
    _indeterminate = indeterminate;
    [self updateFill];
}

- (void)setProgress:(double)progress
{
    _progress = MAX(0.0, MIN(1.0, progress));
    if (!_indeterminate)
        [self updateFill];
}

- (void)setHidden:(BOOL)hidden
{
    [super setHidden:hidden];
    if (hidden)
        [_fill removeAnimationForKey:@"indeterminate"];
    else
        [self updateFill];
}

- (void)layout
{
    [super layout];
    [self updateFill];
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
            ? [NSColor.whiteColor colorWithAlphaComponent:0.10]
            : [NSColor.blackColor colorWithAlphaComponent:0.08]).CGColor;
        _fill.backgroundColor = (dark
            ? [NSColor colorWithSRGBRed:0.96 green:0.96 blue:0.955 alpha:0.92]
            : [NSColor colorWithSRGBRed:0.08 green:0.08 blue:0.09 alpha:0.88]).CGColor;
    }];
}

- (void)updateFill
{
    const CGFloat w = NSWidth(self.bounds);
    const CGFloat h = NSHeight(self.bounds);
    if (w <= 0 || h <= 0)
        return;

    [_fill removeAnimationForKey:@"indeterminate"];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (_indeterminate) {
        if (NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion) {
            _fill.frame = CGRectMake(w * 0.28, 0, w * 0.44, h);
        } else {
            const CGFloat barW = w * 0.34;
            _fill.frame = CGRectMake(-barW, 0, barW, h);
        }
    } else {
        const CGFloat fillW = _progress > 0 ? MAX(4.0, w * _progress) : 0.0;
        _fill.frame = CGRectMake(0, 0, fillW, h);
    }
    [CATransaction commit];

    if (_indeterminate && !self.hidden &&
        !NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion)
    {
        const CGFloat barW = w * 0.34;
        CABasicAnimation *anim = [CABasicAnimation animationWithKeyPath:@"position.x"];
        anim.fromValue = @(-barW * 0.5);
        anim.toValue = @(w + barW * 0.5);
        anim.duration = 1.25;
        anim.repeatCount = HUGE_VALF;
        anim.timingFunction = [CAMediaTimingFunction
            functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        [_fill addAnimation:anim forKey:@"indeterminate"];
    }
}

@end

/*
 * Converts simple release-notes HTML (<ul><li>, <p>, <code>, <a>) from
 * publish.sh's appcast into clean plain-text bullets without WebKit.
 */
static NSString *
html_to_notes(NSString *html)
{
    if (html.length == 0)
        return @"";

    NSMutableString *s = [html mutableCopy];
    [s replaceOccurrencesOfString:@"\r\n" withString:@"\n" options:0 range:NSMakeRange(0, s.length)];

    NSRegularExpression *li = [NSRegularExpression regularExpressionWithPattern:@"<li[^>]*>"
                                                                        options:NSRegularExpressionCaseInsensitive
                                                                          error:nil];
    [li replaceMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@"\n• "];

    NSRegularExpression *br = [NSRegularExpression regularExpressionWithPattern:@"<(/p|/li|br\\s*/?)>"
                                                                        options:NSRegularExpressionCaseInsensitive
                                                                          error:nil];
    [br replaceMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@"\n"];

    NSRegularExpression *tags = [NSRegularExpression regularExpressionWithPattern:@"<[^>]+>"
                                                                          options:0
                                                                            error:nil];
    [tags replaceMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@""];

    NSDictionary<NSString *, NSString *> *entities = @{
        @"&amp;": @"&", @"&lt;": @"<", @"&gt;": @">",
        @"&quot;": @"\"", @"&#39;": @"'", @"&#x27;": @"'", @"&nbsp;": @" ",
    };
    for (NSString *k in entities)
        [s replaceOccurrencesOfString:k withString:entities[k] options:0 range:NSMakeRange(0, s.length)];

    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSCharacterSet *ws = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    for (NSString *raw in [s componentsSeparatedByString:@"\n"]) {
        NSString *line = [raw stringByTrimmingCharactersInSet:ws];
        if (line.length > 0 && ![line isEqualToString:@"•"])
            [lines addObject:line];
    }
    return [lines componentsJoinedByString:@"\n"];
}

/*
 * Shoe.app as it's on disk now, if replaced while running (e.g. `brew upgrade`).
 */
static NSString *
replaced_version(void)
{
    NSBundle *bundle = NSBundle.mainBundle;
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfURL:
        [bundle.bundleURL URLByAppendingPathComponent:@"Contents/Info.plist"]];
    NSString *build = info[@"CFBundleVersion"];
    NSString *running = [bundle objectForInfoDictionaryKey:@"CFBundleVersion"];

    if (![build isKindOfClass:NSString.class] || running == nil || [build isEqualToString:running])
        return nil;

    NSString *version = info[@"CFBundleShortVersionString"];
    return [version isKindOfClass:NSString.class] ? version : build;
}

static NSString *
current_version(void)
{
    NSString *v = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    return [v isKindOfClass:NSString.class] && v.length > 0 ? v : @SHOE_VERSION;
}

static int
relaunch_when_gone(pid_t *shell)
{
    int fds[2];
    if (pipe(fds) < 0)
        return -1;
    fcntl(fds[1], F_SETFD, FD_CLOEXEC);

    char *const argv[] = {
        "/bin/sh", "-c", "read -r _; exec /usr/bin/open -n \"$0\"",
        (char *)NSBundle.mainBundle.bundlePath.fileSystemRepresentation, NULL,
    };

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_adddup2(&actions, fds[0], 0);
    posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_adddup2(&actions, 1, 2);

    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(
        &attr, POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT |
               POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF);

    sigset_t mask;
    sigemptyset(&mask);
    posix_spawnattr_setsigmask(&attr, &mask);

    sigset_t defaults;
    sigfillset(&defaults);
    posix_spawnattr_setsigdefault(&attr, &defaults);

    const int err = posix_spawn(shell, argv[0], &actions, &attr, argv, environ);

    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&actions);
    close(fds[0]);

    if (err != 0) {
        errno = err;
        LOG_ERRNO("failed to start the shell that starts Shoe again");
        close(fds[1]);
        return -1;
    }
    return fds[1];
}

@interface FootUpdates : NSObject <NSMenuItemValidation>
@end

@implementation FootUpdates {
    id<FootSparkleUpdater> _updater;

    /* Shared Alcove-inspired modal window */
    FootModalPanel *_panel;
    FootAmbientBackdrop *_backdrop;
    FootModalPillButton *_versionPill;
    NSTextField *_titleLabel;
    NSTextField *_detailLabel;
    FootModalCardView *_notesCard;
    NSTextField *_notesLabel;
    NSLayoutConstraint *_notesHeight;
    FootUpdateProgressBar *_progressBar;
    NSStackView *_bodyStack;
    NSStackView *_buttonRow;
    FootModalButton *_secondaryBtn;
    FootModalButton *_primaryBtn;
    FootModalButton *_ghostBtn;
    NSView *_divider;
    NSStackView *_footerStack;

    /* Active callbacks (each consumed at most once) */
    void (^_primaryAction)(void);
    void (^_secondaryAction)(void);
    void (^_ghostAction)(void);
    void (^_cancelAction)(void);

    /* Download / version state */
    NSString *_pendingVersion;
    uint64_t _expectedLength;
    uint64_t _receivedLength;
    NSByteCountFormatter *_bytes;
}

- (instancetype)init
{
    self = [super init];
    if (self == nil)
        return nil;

    _bytes = [[NSByteCountFormatter alloc] init];
    _bytes.countStyle = NSByteCountFormatterCountStyleFile;
    _bytes.zeroPadsFractionDigits = YES;
    return self;
}

- (void)start
{
    Protocol *driverProto = objc_getProtocol("SPUUserDriver");
    if (driverProto != NULL && !class_conformsToProtocol(self.class, driverProto))
        class_addProtocol(self.class, driverProto);

    Class updaterClass = NSClassFromString(@"SPUUpdater");
    _updater = [[updaterClass alloc] initWithHostBundle:NSBundle.mainBundle
                                      applicationBundle:NSBundle.mainBundle
                                             userDriver:self
                                               delegate:self];
    NSError *error = nil;
    if (![_updater startUpdater:&error])
        LOG_WARN("failed to start Sparkle updater: %s", error.localizedDescription.UTF8String);
}

- (void)ensurePanel
{
    if (_panel != nil)
        return;

    _panel = [[FootModalPanel alloc] initWithWidth:360.0];
    _panel.accessibilityTitle = @"Software Update";
    __weak FootUpdates *weakSelf = self;
    _panel.onCancel = ^{
        [weakSelf handleCancel];
    };

    NSView *surface = _panel.surface;

    _backdrop = [[FootAmbientBackdrop alloc] initWithFrame:NSZeroRect];
    _backdrop.translatesAutoresizingMaskIntoConstraints = NO;
    [surface addSubview:_backdrop];

    NSImageView *icon = modal_icon_view(84.0);

    _versionPill = [FootModalPillButton pillWithTitle:@""
                                               target:self
                                               action:@selector(openVersionChangelog:)];
    _versionPill.toolTip = @"View changelog";
    _versionPill.accessibilityLabel = @"View changelog";
    _versionPill.hidden = YES;

    _titleLabel = [NSTextField labelWithString:@""];
    _titleLabel.alignment = NSTextAlignmentCenter;
    _titleLabel.font = [NSFont systemFontOfSize:20.0 weight:NSFontWeightSemibold];
    _titleLabel.textColor = NSColor.labelColor;
    _titleLabel.maximumNumberOfLines = 2;
    _titleLabel.lineBreakMode = NSLineBreakByWordWrapping;
    _titleLabel.preferredMaxLayoutWidth = 312.0;
    _titleLabel.hidden = YES;

    _detailLabel = [NSTextField wrappingLabelWithString:@""];
    _detailLabel.alignment = NSTextAlignmentCenter;
    _detailLabel.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightRegular];
    _detailLabel.textColor = NSColor.secondaryLabelColor;
    _detailLabel.selectable = NO;
    _detailLabel.preferredMaxLayoutWidth = 312.0;
    _detailLabel.hidden = YES;

    _notesCard = [[FootModalCardView alloc] initWithFrame:NSZeroRect];
    _notesCard.hidden = YES;

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.drawsBackground = NO;
    scroll.borderType = NSNoBorder;
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;

    _notesLabel = [NSTextField wrappingLabelWithString:@""];
    _notesLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _notesLabel.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular];
    _notesLabel.textColor = NSColor.secondaryLabelColor;
    _notesLabel.selectable = NO;
    _notesLabel.preferredMaxLayoutWidth = 288.0;
    scroll.documentView = _notesLabel;
    [_notesCard addSubview:scroll];

    _notesHeight = [_notesCard.heightAnchor constraintEqualToConstant:80.0];
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:_notesCard.topAnchor constant:10.0],
        [scroll.bottomAnchor constraintEqualToAnchor:_notesCard.bottomAnchor constant:-10.0],
        [scroll.leadingAnchor constraintEqualToAnchor:_notesCard.leadingAnchor constant:12.0],
        [scroll.trailingAnchor constraintEqualToAnchor:_notesCard.trailingAnchor constant:-12.0],
        [_notesLabel.widthAnchor constraintEqualToAnchor:scroll.contentView.widthAnchor],
        _notesHeight,
    ]];

    _progressBar = [[FootUpdateProgressBar alloc] initWithFrame:NSZeroRect];
    _progressBar.hidden = YES;

    _bodyStack = [NSStackView stackViewWithViews:@[
        icon, _titleLabel, _versionPill, _detailLabel, _notesCard, _progressBar]];
    _bodyStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    _bodyStack.alignment = NSLayoutAttributeCenterX;
    _bodyStack.spacing = 12.0;
    _bodyStack.detachesHiddenViews = YES;
    _bodyStack.translatesAutoresizingMaskIntoConstraints = NO;
    [_bodyStack setCustomSpacing:12.0 afterView:icon];
    [_bodyStack setCustomSpacing:10.0 afterView:_titleLabel];
    [_bodyStack setCustomSpacing:12.0 afterView:_versionPill];
    [_bodyStack setCustomSpacing:14.0 afterView:_detailLabel];
    [surface addSubview:_bodyStack];

    _divider = modal_hairline();
    [surface addSubview:_divider];

    _secondaryBtn = [FootModalButton buttonWithTitle:@"Remind Later"
                                               style:FootModalButtonSecondary
                                              target:self
                                              action:@selector(handleSecondary:)];
    _primaryBtn = [FootModalButton buttonWithTitle:@"OK"
                                             style:FootModalButtonPrimary
                                            target:self
                                            action:@selector(handlePrimary:)];
    _primaryBtn.keyEquivalent = @"\r";
    _secondaryBtn.keyEquivalent = @"\033";

    _buttonRow = modal_button_row(@[_secondaryBtn, _primaryBtn]);
    _buttonRow.detachesHiddenViews = YES;

    _ghostBtn = [FootModalButton buttonWithTitle:@""
                                           style:FootModalButtonGhost
                                          target:self
                                          action:@selector(handleGhost:)];
    _ghostBtn.hidden = YES;

    _footerStack = [NSStackView stackViewWithViews:@[_buttonRow, _ghostBtn]];
    _footerStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    _footerStack.alignment = NSLayoutAttributeCenterX;
    _footerStack.spacing = 8.0;
    _footerStack.detachesHiddenViews = YES;
    _footerStack.translatesAutoresizingMaskIntoConstraints = NO;
    [surface addSubview:_footerStack];

    [NSLayoutConstraint activateConstraints:@[
        [_backdrop.topAnchor constraintEqualToAnchor:surface.topAnchor],
        [_backdrop.leadingAnchor constraintEqualToAnchor:surface.leadingAnchor],
        [_backdrop.trailingAnchor constraintEqualToAnchor:surface.trailingAnchor],
        [_backdrop.bottomAnchor constraintEqualToAnchor:_divider.topAnchor],

        [_bodyStack.topAnchor constraintEqualToAnchor:surface.topAnchor constant:32.0],
        [_bodyStack.leadingAnchor constraintEqualToAnchor:surface.leadingAnchor constant:24.0],
        [_bodyStack.trailingAnchor constraintEqualToAnchor:surface.trailingAnchor constant:-24.0],
        [_notesCard.widthAnchor constraintEqualToAnchor:_bodyStack.widthAnchor],
        [_progressBar.widthAnchor constraintEqualToAnchor:_bodyStack.widthAnchor constant:-32.0],

        [_divider.topAnchor constraintEqualToAnchor:_bodyStack.bottomAnchor constant:24.0],
        [_divider.leadingAnchor constraintEqualToAnchor:surface.leadingAnchor],
        [_divider.trailingAnchor constraintEqualToAnchor:surface.trailingAnchor],

        [_footerStack.topAnchor constraintEqualToAnchor:_divider.bottomAnchor constant:12.0],
        [_footerStack.bottomAnchor constraintEqualToAnchor:surface.bottomAnchor constant:-14.0],
        [_footerStack.leadingAnchor constraintEqualToAnchor:surface.leadingAnchor constant:16.0],
        [_footerStack.trailingAnchor constraintEqualToAnchor:surface.trailingAnchor constant:-16.0],
        [_buttonRow.widthAnchor constraintEqualToAnchor:_footerStack.widthAnchor],
    ]];
}

- (void)clearActions
{
    _primaryAction = nil;
    _secondaryAction = nil;
    _ghostAction = nil;
    _cancelAction = nil;
}

- (void)setNotesText:(NSString *)text
{
    if (text.length == 0) {
        _notesCard.hidden = YES;
        return;
    }
    _notesLabel.stringValue = text;
    NSSize fit = [_notesLabel sizeThatFits:NSMakeSize(304.0, 1000.0)];
    _notesHeight.constant = MIN(132.0, MAX(38.0, ceil(fit.height) + 22.0));
    _notesCard.hidden = NO;
}

- (void)presentVersion:(NSString *)version
                 title:(NSString *)title
                detail:(NSString *)detail
                 notes:(NSString *)notes
          showProgress:(BOOL)showProgress
         indeterminate:(BOOL)indeterminate
             secondary:(NSString *)secondaryTitle
       secondaryAction:(void (^)(void))secondaryAction
               primary:(NSString *)primaryTitle
         primaryAction:(void (^)(void))primaryAction
                 ghost:(NSString *)ghostTitle
           ghostAction:(void (^)(void))ghostAction
          cancelAction:(void (^)(void))cancelAction
{
    [self ensurePanel];
    [self clearActions];

    _primaryAction = [primaryAction copy];
    _secondaryAction = [secondaryAction copy];
    _ghostAction = [ghostAction copy];
    _cancelAction = [cancelAction copy];

    _versionPill.title = version != nil ? version : @"";
    _versionPill.hidden = (version.length == 0);
    if (version.length > 0)
        _versionPill.accessibilityLabel = [NSString stringWithFormat:@"Version %@, view changelog", version];

    _panel.showsCloseButton = (cancelAction != nil);

    if (title.length > 0) {
        NSMutableParagraphStyle *para = [[NSMutableParagraphStyle alloc] init];
        para.alignment = NSTextAlignmentCenter;
        _titleLabel.attributedStringValue = [[NSAttributedString alloc]
            initWithString:title
                attributes:@{
                    NSFontAttributeName: [NSFont systemFontOfSize:20.0 weight:NSFontWeightSemibold],
                    NSForegroundColorAttributeName: NSColor.labelColor,
                    NSKernAttributeName: @(-0.35),
                    NSParagraphStyleAttributeName: para,
                }];
        _titleLabel.hidden = NO;
    } else {
        _titleLabel.stringValue = @"";
        _titleLabel.hidden = YES;
    }

    _detailLabel.stringValue = detail != nil ? detail : @"";
    _detailLabel.hidden = (detail.length == 0);

    [self setNotesText:notes];

    _progressBar.hidden = !showProgress;
    if (showProgress) {
        _progressBar.indeterminate = indeterminate;
        if (!indeterminate)
            _progressBar.progress = 0.0;
    }

    _secondaryBtn.title = secondaryTitle != nil ? secondaryTitle : @"";
    _secondaryBtn.hidden = (secondaryTitle.length == 0);

    _primaryBtn.title = primaryTitle != nil ? primaryTitle : @"";
    _primaryBtn.hidden = (primaryTitle.length == 0);
    _primaryBtn.keyEquivalent = primaryTitle.length > 0 ? @"\r" : @"";

    _buttonRow.hidden = (secondaryTitle.length == 0 && primaryTitle.length == 0);

    _ghostBtn.title = ghostTitle != nil ? ghostTitle : @"";
    _ghostBtn.hidden = (ghostTitle.length == 0);
    _ghostBtn.keyEquivalent = (_buttonRow.hidden && ghostTitle.length > 0 && cancelAction != nil)
        ? @"\r" : @"";

    const BOOL hasFooter = secondaryTitle.length > 0 || primaryTitle.length > 0 ||
        ghostTitle.length > 0;
    _divider.hidden = !hasFooter;
    _footerStack.hidden = !hasFooter;

    if (_panel.isVisible) {
        [_panel fitToContent];
    } else {
        [_panel centerOverWindow:nil];
        [NSApp activate];
        [_panel makeKeyAndOrderFront:nil];
    }
    [_panel makeFirstResponder:nil];
    [_backdrop startAnimating];
}

- (void)hidePanel
{
    [_backdrop stopAnimating];
    _progressBar.hidden = YES;
    [_panel orderOut:nil];
}

- (void)openVersionChangelog:(id)sender
{
    (void)sender;
    NSString *ver = _versionPill.title;
    const NSRange arrow = [ver rangeOfString:@"→" options:NSBackwardsSearch];
    if (arrow.location != NSNotFound)
        ver = [ver substringFromIndex:NSMaxRange(arrow)];
    ver = [ver stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([ver hasPrefix:@"v"] || [ver hasPrefix:@"V"])
        ver = [ver substringFromIndex:1];

    /* Match build-docs.py slugify("v<version>"): lowercase, runs of [^a-z0-9] -> '-' */
    NSMutableString *slug = [NSMutableString stringWithCapacity:ver.length];
    BOOL prevDash = NO;
    for (NSUInteger i = 0; i < ver.length; i++) {
        unichar c = [ver characterAtIndex:i];
        if (c >= 'A' && c <= 'Z')
            c = (unichar)(c - 'A' + 'a');
        if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')) {
            [slug appendFormat:@"%C", c];
            prevDash = NO;
        } else if (!prevDash && slug.length > 0) {
            [slug appendString:@"-"];
            prevDash = YES;
        }
    }
    while ([slug hasSuffix:@"-"])
        [slug deleteCharactersInRange:NSMakeRange(slug.length - 1, 1)];

    NSString *urlStr = slug.length > 0
        ? [NSString stringWithFormat:@"https://screenisland.com/shoe/docs/changelog/#v%@", slug]
        : @"https://screenisland.com/shoe/docs/changelog/";
    NSURL *url = [NSURL URLWithString:urlStr];
    if (url != nil)
        [NSWorkspace.sharedWorkspace openURL:url];
}

- (void)handlePrimary:(id)sender
{
    void (^action)(void) = _primaryAction;
    [self clearActions];
    if (action != nil)
        action();
}

- (void)handleSecondary:(id)sender
{
    void (^action)(void) = _secondaryAction;
    [self clearActions];
    if (action != nil)
        action();
}

- (void)handleGhost:(id)sender
{
    void (^action)(void) = _ghostAction;
    [self clearActions];
    if (action != nil)
        action();
}

- (void)handleCancel
{
    void (^action)(void) = _cancelAction;
    if (action == nil)
        return;
    [self clearActions];
    action();
}

/*
 * Menu action & already-replaced-on-disk restart modal
 */
- (void)checkForUpdates:(id)sender
{
    if (replaced_version() == nil) {
        [_updater checkForUpdates];
        return;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        [self promptRestartReplaced:sender];
    });
}

- (void)promptRestartReplaced:(id)sender
{
    NSString *version = replaced_version();
    if (version == nil)
        return;

    __weak FootUpdates *weakSelf = self;
    void (^later)(void) = ^{
        [weakSelf hidePanel];
    };
    void (^restart)(void) = ^{
        [weakSelf hidePanel];
        [weakSelf performRestart:sender];
    };

    [self presentVersion:version
                   title:@"Ready to restart"
                  detail:@"Shoe was updated while running. Your sessions will keep running."
                   notes:nil
            showProgress:NO
           indeterminate:NO
               secondary:@"Remind Later"
         secondaryAction:later
                 primary:@"Restart Shoe"
           primaryAction:restart
                   ghost:nil
             ghostAction:nil
            cancelAction:later];
}

- (void)performRestart:(id)sender
{
    pid_t shell;
    const int fd = relaunch_when_gone(&shell);
    if (fd < 0)
        return;

    [NSApp terminate:sender];

    if (!app_terminating()) {
        kill(shell, SIGTERM);
        close(fd);
        waitpid(shell, NULL, 0);
    }
}

- (BOOL)validateMenuItem:(NSMenuItem *)item
{
    if (replaced_version() != nil)
        return YES;
    return _updater != nil && _updater.canCheckForUpdates;
}

/*
 * SPUUpdaterDelegate
 */
- (BOOL)updater:(id)updater mayPerformUpdateCheck:(NSInteger)check error:(NSError **)error
{
    NSString *version = replaced_version();
    if (version == nil)
        return YES;

    if (error != NULL) {
        *error = [NSError errorWithDomain:@"shoe" code:0 userInfo:@{
            NSLocalizedDescriptionKey: [NSString stringWithFormat:
                @"Shoe %@ is installed already. Restart Shoe to use it.", version],
        }];
    }
    return NO;
}

/*
 * SPUUserDriver (Sparkle 2.x)
 */
- (void)showUpdatePermissionRequest:(id)request reply:(void (^)(id))reply
{
    __weak FootUpdates *weakSelf = self;
    void (^respond)(BOOL) = ^(BOOL allow) {
        [weakSelf hidePanel];
        Class respClass = NSClassFromString(@"SUUpdatePermissionResponse");
        id resp = [[respClass alloc] initWithAutomaticUpdateChecks:allow
                                        automaticUpdateDownloading:@(NO)
                                                 sendSystemProfile:NO];
        if (reply != nil)
            reply(resp);
    };

    [self presentVersion:current_version()
                   title:@"Check for updates automatically?"
                  detail:@"Shoe checks once a day and lets you know when a new release is ready. "
                          "No system information is sent."
                   notes:nil
            showProgress:NO
           indeterminate:NO
               secondary:@"Don’t Check"
         secondaryAction:^{ respond(NO); }
                 primary:@"Check Automatically"
           primaryAction:^{ respond(YES); }
                   ghost:nil
             ghostAction:nil
            cancelAction:^{ respond(NO); }];
}

- (void)showUserInitiatedUpdateCheckWithCancellation:(void (^)(void))cancellation
{
    __weak FootUpdates *weakSelf = self;
    void (^cancel)(void) = ^{
        [weakSelf hidePanel];
        if (cancellation != nil)
            cancellation();
    };

    [self presentVersion:nil
                   title:@"Checking for updates…"
                  detail:nil
                   notes:nil
            showProgress:YES
           indeterminate:YES
               secondary:@"Cancel"
         secondaryAction:cancel
                 primary:nil
           primaryAction:nil
                   ghost:nil
             ghostAction:nil
            cancelAction:cancel];
}

- (void)showUpdateFoundWithAppcastItem:(id<FootSparkleAppcastItem>)appcastItem
                                 state:(id<FootSparkleUpdateState>)state
                                 reply:(void (^)(FootSparkleChoice))reply
{
    NSString *ver = appcastItem.displayVersionString.length > 0
        ? appcastItem.displayVersionString : appcastItem.versionString;
    _pendingVersion = [ver copy];

    __weak FootUpdates *weakSelf = self;
    void (^choose)(FootSparkleChoice) = ^(FootSparkleChoice choice) {
        if (choice != FootSparkleChoiceInstall)
            [weakSelf hidePanel];
        if (reply != nil)
            reply(choice);
    };

    if (appcastItem.isInformationOnlyUpdate) {
        NSURL *infoURL = appcastItem.infoURL;
        NSString *notes = html_to_notes(appcastItem.itemDescription);
        [self presentVersion:ver
                       title:[NSString stringWithFormat:@"Shoe %@ is available", ver]
                      detail:@"This update must be downloaded manually."
                       notes:notes
                showProgress:NO
               indeterminate:NO
                   secondary:@"Remind Later"
             secondaryAction:^{ choose(FootSparkleChoiceDismiss); }
                     primary:infoURL != nil ? @"Download…" : @"OK"
               primaryAction:^{
                   if (infoURL != nil)
                       [NSWorkspace.sharedWorkspace openURL:infoURL];
                   choose(FootSparkleChoiceDismiss);
               }
                       ghost:@"Skip this version"
                 ghostAction:^{ choose(FootSparkleChoiceSkip); }
                cancelAction:^{ choose(FootSparkleChoiceDismiss); }];
        return;
    }

    if (state.stage == FootSparkleStageInstalling) {
        [self presentVersion:ver
                       title:@"Ready to restart"
                      detail:@"Your running sessions will keep running."
                       notes:nil
                showProgress:NO
               indeterminate:NO
                   secondary:@"Remind Later"
             secondaryAction:^{ choose(FootSparkleChoiceDismiss); }
                     primary:@"Restart Shoe"
               primaryAction:^{ choose(FootSparkleChoiceInstall); }
                       ghost:nil
                 ghostAction:nil
                cancelAction:^{ choose(FootSparkleChoiceDismiss); }];
        return;
    }

    NSString *pill = [NSString stringWithFormat:@"%@ → %@", current_version(), ver];
    NSString *notes = html_to_notes(appcastItem.itemDescription);
    NSString *primary = state.stage == FootSparkleStageDownloaded
        ? @"Install Update" : @"Update Now";

    [self presentVersion:pill
                   title:@"A new version is available"
                  detail:notes.length > 0 ? nil : @"Your running sessions will stay open during restart."
                   notes:notes
            showProgress:NO
           indeterminate:NO
               secondary:@"Remind Later"
         secondaryAction:^{ choose(FootSparkleChoiceDismiss); }
                 primary:primary
           primaryAction:^{ choose(FootSparkleChoiceInstall); }
                   ghost:@"Skip this version"
             ghostAction:^{ choose(FootSparkleChoiceSkip); }
            cancelAction:^{ choose(FootSparkleChoiceDismiss); }];
}

- (void)showUpdateReleaseNotesWithDownloadData:(id<FootSparkleDownloadData>)downloadData
{
    if (_panel == nil || !_panel.isVisible || downloadData.data.length == 0)
        return;
    NSString *raw = [[NSString alloc] initWithData:downloadData.data encoding:NSUTF8StringEncoding];
    NSString *notes = html_to_notes(raw);
    if (notes.length > 0) {
        [self setNotesText:notes];
        _detailLabel.hidden = YES;
        [_panel fitToContent];
    }
}

- (void)showUpdateReleaseNotesFailedToDownloadWithError:(NSError *)error
{
    (void)error;
}

- (void)showUpdateNotFoundWithError:(NSError *)error acknowledgement:(void (^)(void))acknowledgement
{
    __weak FootUpdates *weakSelf = self;
    void (^ack)(void) = ^{
        [weakSelf hidePanel];
        if (acknowledgement != nil)
            acknowledgement();
    };

    NSString *detail = @"You’re running the latest version of Shoe.";
    if (error.localizedRecoverySuggestion.length > 0)
        detail = error.localizedRecoverySuggestion;

    [self presentVersion:current_version()
                   title:@"Shoe is up to date"
                  detail:detail
                   notes:nil
            showProgress:NO
           indeterminate:NO
               secondary:nil
         secondaryAction:nil
                 primary:nil
           primaryAction:nil
                   ghost:@"Done"
             ghostAction:ack
            cancelAction:ack];
}

- (void)showUpdaterError:(NSError *)error acknowledgement:(void (^)(void))acknowledgement
{
    __weak FootUpdates *weakSelf = self;
    void (^ack)(void) = ^{
        [weakSelf hidePanel];
        if (acknowledgement != nil)
            acknowledgement();
    };

    [self presentVersion:nil
                   title:@"Update failed"
                  detail:error.localizedDescription != nil ? error.localizedDescription : @"An unexpected error occurred."
                   notes:nil
            showProgress:NO
           indeterminate:NO
               secondary:nil
         secondaryAction:nil
                 primary:@"OK"
           primaryAction:ack
                   ghost:nil
             ghostAction:nil
            cancelAction:ack];
}

- (void)showDownloadInitiatedWithCancellation:(void (^)(void))cancellation
{
    _expectedLength = 0;
    _receivedLength = 0;

    __weak FootUpdates *weakSelf = self;
    void (^cancel)(void) = ^{
        [weakSelf hidePanel];
        if (cancellation != nil)
            cancellation();
    };

    [self presentVersion:_pendingVersion
                   title:@"Downloading update…"
                  detail:@"Connecting…"
                   notes:nil
            showProgress:YES
           indeterminate:YES
               secondary:@"Cancel"
         secondaryAction:cancel
                 primary:nil
           primaryAction:nil
                   ghost:nil
             ghostAction:nil
            cancelAction:cancel];
}

- (void)showDownloadDidReceiveExpectedContentLength:(uint64_t)expectedContentLength
{
    _expectedLength = expectedContentLength;
    _receivedLength = 0;
    if (_expectedLength > 0) {
        _progressBar.indeterminate = NO;
        _progressBar.progress = 0.0;
    }
}

- (void)showDownloadDidReceiveDataOfLength:(uint64_t)length
{
    _receivedLength += length;
    if (_expectedLength > 0) {
        _progressBar.indeterminate = NO;
        _progressBar.progress = (double)_receivedLength / (double)_expectedLength;
        _detailLabel.stringValue = [NSString stringWithFormat:@"%@ of %@",
            [_bytes stringFromByteCount:(long long)_receivedLength],
            [_bytes stringFromByteCount:(long long)_expectedLength]];
    } else {
        _detailLabel.stringValue = [_bytes stringFromByteCount:(long long)_receivedLength];
    }
    _detailLabel.hidden = NO;
}

- (void)showDownloadDidStartExtractingUpdate
{
    [self presentVersion:_pendingVersion
                   title:@"Preparing update…"
                  detail:@"Verifying and extracting…"
                   notes:nil
            showProgress:YES
           indeterminate:YES
               secondary:nil
         secondaryAction:nil
                 primary:nil
           primaryAction:nil
                   ghost:nil
             ghostAction:nil
            cancelAction:nil];
}

- (void)showExtractionReceivedProgress:(double)progress
{
    _progressBar.indeterminate = NO;
    _progressBar.progress = progress;
}

- (void)showReadyToInstallAndRelaunch:(void (^)(FootSparkleChoice))reply
{
    __weak FootUpdates *weakSelf = self;
    void (^choose)(FootSparkleChoice) = ^(FootSparkleChoice choice) {
        if (choice != FootSparkleChoiceInstall)
            [weakSelf hidePanel];
        if (reply != nil)
            reply(choice);
    };

    [self presentVersion:_pendingVersion
                   title:@"Ready to restart"
                  detail:@"Your running sessions will keep running."
                   notes:nil
            showProgress:NO
           indeterminate:NO
               secondary:@"Remind Later"
         secondaryAction:^{ choose(FootSparkleChoiceDismiss); }
                 primary:@"Restart Shoe"
           primaryAction:^{ choose(FootSparkleChoiceInstall); }
                   ghost:nil
             ghostAction:nil
            cancelAction:^{ choose(FootSparkleChoiceDismiss); }];
}

- (void)showInstallingUpdateWithApplicationTerminated:(BOOL)applicationTerminated
                          retryTerminatingApplication:(void (^)(void))retryTerminatingApplication
{
    const BOOL canRetry = !applicationTerminated && retryTerminatingApplication != nil;
    __weak FootUpdates *weakSelf = self;
    void (^retryAction)(void) = nil;
    if (canRetry) {
        retryAction = ^{
            [weakSelf showInstallingUpdateWithApplicationTerminated:NO
                                        retryTerminatingApplication:retryTerminatingApplication];
            retryTerminatingApplication();
        };
    }
    [self presentVersion:_pendingVersion
                   title:@"Installing update…"
                  detail:applicationTerminated ? @"Finishing installation…" : @"Restarting Shoe…"
                   notes:nil
            showProgress:YES
           indeterminate:YES
               secondary:nil
         secondaryAction:nil
                 primary:canRetry ? @"Retry Restart" : nil
           primaryAction:retryAction
                   ghost:nil
             ghostAction:nil
            cancelAction:nil];
}

- (void)showUpdateInstalledAndRelaunched:(BOOL)relaunched acknowledgement:(void (^)(void))acknowledgement
{
    (void)relaunched;
    [self hidePanel];
    if (acknowledgement != nil)
        acknowledgement();
}

- (void)dismissUpdateInstallation
{
    [self clearActions];
    [self hidePanel];
}

- (void)showUpdateInFocus
{
    if (_panel == nil)
        return;
    [NSApp activate];
    [_panel makeKeyAndOrderFront:nil];
    [_panel makeFirstResponder:nil];
    [_backdrop startAnimating];
}

#ifdef _DEBUG
- (void)setPreviewVersion:(NSString *)version
{
    _pendingVersion = [version copy];
}
#endif

@end

NSMenuItem *
updates_menu_item(void)
{
    NSString *path = [NSBundle.mainBundle.privateFrameworksPath
        stringByAppendingPathComponent:@"Sparkle.framework"];
    if (![[NSFileManager defaultManager] fileExistsAtPath:path])
        return nil;

    NSError *error = nil;
    NSBundle *sparkle = [NSBundle bundleWithPath:path];
    if (![sparkle loadAndReturnError:&error]) {
        LOG_WARN("failed to load Sparkle: %s", error.localizedDescription.UTF8String);
        return nil;
    }

    if (NSClassFromString(@"SPUUpdater") == nil) {
        LOG_WARN("Sparkle: no SPUUpdater");
        return nil;
    }

    static FootUpdates *updates;
    updates = [[FootUpdates alloc] init];
    [updates start];

    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:@"Check for Updates…"
                                                  action:@selector(checkForUpdates:)
                                           keyEquivalent:@""];
    item.target = updates;
    return item;
}

void
updates_maybe_preview(void)
{
#ifdef _DEBUG
    const char *mode = getenv("SHOE_PREVIEW_UPDATE");
    if (mode == NULL || mode[0] == '\0')
        return;

    NSString *stage = @(mode);
    dispatch_async(dispatch_get_main_queue(), ^{
        static FootUpdates *preview;
        preview = [[FootUpdates alloc] init];
        __weak FootUpdates *weak = preview;
        void (^close)(void) = ^{ [weak hidePanel]; };

        if ([stage isEqualToString:@"restart"]) {
            [preview setPreviewVersion:@"1.0.10"];
            [preview showReadyToInstallAndRelaunch:^(FootSparkleChoice choice) {
                (void)choice;
                close();
            }];
        } else if ([stage isEqualToString:@"available"]) {
            NSString *notes = html_to_notes(
                @"<ul><li>Unified vector status badges across tabs and Switch Terminal</li>"
                 "<li>Translucent About, Sparkle update, and first-run onboarding panels</li>"
                 "<li>Styled drag-and-drop DMG installer for macOS</li></ul>");
            [preview presentVersion:@"1.0.9 → 1.0.10"
                              title:@"A new version is available"
                             detail:nil
                              notes:notes
                       showProgress:NO
                      indeterminate:NO
                          secondary:@"Remind Later"
                    secondaryAction:close
                            primary:@"Update Now"
                      primaryAction:close
                              ghost:@"Skip this version"
                        ghostAction:close
                       cancelAction:close];
        } else if ([stage isEqualToString:@"downloading"]) {
            [preview setPreviewVersion:@"1.0.10"];
            [preview showDownloadInitiatedWithCancellation:close];
            [preview showDownloadDidReceiveExpectedContentLength:12800000];
            [preview showDownloadDidReceiveDataOfLength:8448000];
        } else if ([stage isEqualToString:@"permission"]) {
            [preview showUpdatePermissionRequest:nil reply:^(id r) { (void)r; }];
        } else {
            [preview showUpdateNotFoundWithError:nil acknowledgement:close];
        }
    });
#endif
}
