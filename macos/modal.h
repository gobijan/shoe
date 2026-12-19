#pragma once

#import <AppKit/AppKit.h>

/*
 * Shared native modal window and primitives for Shoe's macOS UI
 * (About, Sparkle updater, Agents setup, First-run onboarding).
 *
 * Uses a native titled full-size-content window with solid Grok-toned
 * surfaces (Grok Night #111113 in dark mode, Grok Day #f5f5f5 in light mode),
 * standard red close button, continuous-corner cards and buttons, monochrome
 * neutral surfaces, SF Pro / SF Mono typography, and a quiet warm-cream
 * ambient glow (#fbf1c7) echoing Shoe's app icon.
 */

#define FOOT_MODAL_CARD_RADIUS 14.0
#define FOOT_MODAL_BUTTON_RADIUS 12.0

typedef NS_ENUM(NSInteger, FootModalButtonStyle) {
    FootModalButtonPrimary = 0,
    FootModalButtonSecondary,
    FootModalButtonGhost,
};

BOOL modal_is_dark(NSAppearance *appearance);

@interface FootModalSurfaceView : NSView
- (void)refreshAppearance;
@end

@interface FootAmbientBackdrop : NSView
@property (nonatomic) BOOL particlesEnabled;
- (void)startAnimating;
- (void)stopAnimating;
@end

@interface FootModalButton : NSButton
+ (instancetype)buttonWithTitle:(NSString *)title
                          style:(FootModalButtonStyle)style
                         target:(id)target
                         action:(SEL)action;
@property (nonatomic) FootModalButtonStyle buttonStyle;
- (void)refreshAppearance;
@end

@interface FootModalCardView : NSView
@end

@interface FootModalPillButton : NSButton
+ (instancetype)pillWithTitle:(NSString *)title target:(id)target action:(SEL)action;
@end

@interface FootModalPanel : NSPanel
@property (nonatomic, readonly) NSView *surface;
@property (nonatomic, copy) void (^onCancel)(void);
@property (nonatomic, readonly) BOOL runningModal;
@property (nonatomic) BOOL showsCloseButton;

- (instancetype)initWithWidth:(CGFloat)width;
- (void)centerOverWindow:(NSWindow *)window;
- (void)fitToContent;
- (NSModalResponse)runModalOverWindow:(NSWindow *)window;
- (void)dismissWithResponse:(NSModalResponse)response;
@end

NSView *modal_hairline(void);
NSImageView *modal_icon_view(CGFloat size);
NSStackView *modal_button_row(NSArray<FootModalButton *> *buttons);
