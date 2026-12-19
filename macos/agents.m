#import "app.h"
#import "modal.h"

#define LOG_MODULE "agents"
#define LOG_ENABLE_DBG 0
#include "log.h"
#include "status.h"

#include "agents-install.h"

/*
 * Shoe > Set Up Shoe for Agents…: writes Shoe's skill (agents/SKILL.md)
 * for installed coding agents (Claude Code, Codex, opencode, Pi) via
 * agents_install() and presents the outcome in a translucent modal panel.
 */

static NSString *
list(NSArray<NSString *> *names)
{
    if (names.count <= 1)
        return names.firstObject;

    NSArray<NSString *> *first = [names subarrayWithRange:NSMakeRange(0, names.count - 1)];
    return [NSString stringWithFormat:@"%@ and %@",
            [first componentsJoinedByString:@", "], names.lastObject];
}

static NSArray<NSString *> *
strings(const char *const *items, size_t count)
{
    NSMutableArray<NSString *> *array = [NSMutableArray array];
    for (size_t i = 0; i < count; i++)
        [array addObject:@(items[i])];
    return array;
}

static NSView *
agent_row(NSString *name, NSString *stateText, int statusState)
{
    NSView *row = [[NSView alloc] initWithFrame:NSZeroRect];
    row.translatesAutoresizingMaskIntoConstraints = NO;

    NSView *dot = [[NSView alloc] initWithFrame:NSZeroRect];
    dot.translatesAutoresizingMaskIntoConstraints = NO;
    dot.wantsLayer = YES;
    dot.layer.cornerRadius = 3.5;
    NSColor *accent = status_accent_color(statusState);
    dot.layer.backgroundColor = (accent != nil ? accent : NSColor.tertiaryLabelColor).CGColor;
    [row addSubview:dot];

    NSTextField *nameLabel = [NSTextField labelWithString:name];
    nameLabel.translatesAutoresizingMaskIntoConstraints = NO;
    nameLabel.font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightMedium];
    nameLabel.textColor = NSColor.labelColor;
    [row addSubview:nameLabel];

    NSTextField *stateLabel = [NSTextField labelWithString:stateText];
    stateLabel.translatesAutoresizingMaskIntoConstraints = NO;
    stateLabel.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
    stateLabel.textColor = accent != nil ? accent : NSColor.secondaryLabelColor;
    [row addSubview:stateLabel];

    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintEqualToConstant:30.0],
        [dot.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:12.0],
        [dot.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [dot.widthAnchor constraintEqualToConstant:7.0],
        [dot.heightAnchor constraintEqualToConstant:7.0],
        [nameLabel.leadingAnchor constraintEqualToAnchor:dot.trailingAnchor constant:9.0],
        [nameLabel.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [stateLabel.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-12.0],
        [stateLabel.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
    ]];
    return row;
}

@interface FootAgentsDismiss : NSObject
@property (nonatomic, weak) FootModalPanel *panel;
- (void)ok:(id)sender;
@end

@implementation FootAgentsDismiss
- (void)ok:(id)sender
{
    (void)sender;
    [self.panel dismissWithResponse:NSModalResponseOK];
}
@end

void
agents_set_up(void)
{
    struct agents_set_up result;
    agents_install(&result);

    NSArray<NSString *> *ready = strings(result.ready, result.ready_count);
    NSArray<NSString *> *foreign = strings(result.foreign, result.foreign_count);
    NSArray<NSString *> *failed = strings(result.failed, result.failed_count);
    NSArray<NSString *> *where =
        strings((const char *const *)result.where, result.where_count);
    agents_install_free(&result);

    NSString *headline;
    NSMutableArray<NSString *> *paragraphs = [NSMutableArray array];

    if (ready.count > 0) {
        headline = [NSString stringWithFormat:@"%@ can use Shoe now", list(ready)];
        [paragraphs addObject:
            @"In Shoe, an agent can open splits, tabs and windows, run commands there, "
            @"and read what they show. It knows how from its next session on."];
        [paragraphs addObject:[NSString stringWithFormat:@"To undo this, delete %@.", list(where)]];
        [paragraphs addObject:
            @"For agents on a server: run shoe @ skill --install in a window there."];
    } else if (foreign.count == 0 && failed.count == 0) {
        headline = @"No agent found";
        [paragraphs addObject:
            @"Shoe looked for Claude Code, Codex, opencode and Pi. "
            @"Choose this again once one of them is installed."];
    } else {
        headline = @"Shoe wasn't set up for agents";
    }

    if (foreign.count > 0) {
        [paragraphs addObject:[NSString stringWithFormat:
            @"%@ already %@ a skill named shoe that isn't this one. It was left as it is.",
            list(foreign), foreign.count > 1 ? @"have" : @"has"]];
    }
    if (failed.count > 0) {
        [paragraphs addObject:[NSString stringWithFormat:
            @"The skill for %@ couldn't be written.", list(failed)]];
    }

    FootModalPanel *panel = [[FootModalPanel alloc] initWithWidth:400.0];
    panel.accessibilityTitle = headline;
    panel.showsCloseButton = NO;
    NSView *surface = panel.surface;

    FootAmbientBackdrop *backdrop = [[FootAmbientBackdrop alloc] initWithFrame:NSZeroRect];
    backdrop.particlesEnabled = NO;
    backdrop.translatesAutoresizingMaskIntoConstraints = NO;
    [surface addSubview:backdrop];

    NSImageView *icon = modal_icon_view(56.0);

    NSTextField *titleLabel = [NSTextField wrappingLabelWithString:headline];
    titleLabel.alignment = NSTextAlignmentCenter;
    titleLabel.font = [NSFont systemFontOfSize:16.0 weight:NSFontWeightSemibold];
    titleLabel.textColor = NSColor.labelColor;
    titleLabel.selectable = NO;
    titleLabel.preferredMaxLayoutWidth = 344.0;

    NSMutableArray<NSView *> *bodyViews = [NSMutableArray arrayWithObjects:icon, titleLabel, nil];

    if (ready.count > 0 || foreign.count > 0 || failed.count > 0) {
        FootModalCardView *card = [[FootModalCardView alloc] initWithFrame:NSZeroRect];
        NSMutableArray<NSView *> *rows = [NSMutableArray array];
        for (NSString *n in ready)
            [rows addObject:agent_row(n, @"Ready", STATUS_DONE)];
        for (NSString *n in foreign)
            [rows addObject:agent_row(n, @"Existing skill", STATUS_BLOCKED)];
        for (NSString *n in failed)
            [rows addObject:agent_row(n, @"Failed", STATUS_ERROR)];

        NSMutableArray<NSView *> *stacked = [NSMutableArray array];
        for (NSUInteger i = 0; i < rows.count; i++) {
            if (i > 0)
                [stacked addObject:modal_hairline()];
            [stacked addObject:rows[i]];
        }
        NSStackView *listStack = [NSStackView stackViewWithViews:stacked];
        listStack.orientation = NSUserInterfaceLayoutOrientationVertical;
        listStack.spacing = 0;
        listStack.translatesAutoresizingMaskIntoConstraints = NO;
        [card addSubview:listStack];
        [NSLayoutConstraint activateConstraints:@[
            [listStack.topAnchor constraintEqualToAnchor:card.topAnchor constant:4.0],
            [listStack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-4.0],
            [listStack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor],
            [listStack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor],
        ]];
        for (NSView *v in stacked)
            [v.widthAnchor constraintEqualToAnchor:listStack.widthAnchor].active = YES;
        [bodyViews addObject:card];
    }

    NSTextField *info = [NSTextField wrappingLabelWithString:
        [paragraphs componentsJoinedByString:@"\n\n"]];
    info.alignment = NSTextAlignmentCenter;
    info.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightRegular];
    info.textColor = NSColor.secondaryLabelColor;
    info.selectable = NO;
    info.preferredMaxLayoutWidth = 344.0;
    [bodyViews addObject:info];

    NSStackView *body = [NSStackView stackViewWithViews:bodyViews];
    body.orientation = NSUserInterfaceLayoutOrientationVertical;
    body.alignment = NSLayoutAttributeCenterX;
    body.spacing = 14.0;
    body.translatesAutoresizingMaskIntoConstraints = NO;
    [surface addSubview:body];

    for (NSView *v in bodyViews) {
        if ([v isKindOfClass:[FootModalCardView class]])
            [v.widthAnchor constraintEqualToAnchor:body.widthAnchor].active = YES;
    }

    NSView *divider = modal_hairline();
    [surface addSubview:divider];

    FootAgentsDismiss *dismiss = [[FootAgentsDismiss alloc] init];
    dismiss.panel = panel;
    FootModalButton *okBtn = [FootModalButton buttonWithTitle:@"OK"
                                                        style:FootModalButtonPrimary
                                                       target:dismiss
                                                       action:@selector(ok:)];
    okBtn.keyEquivalent = @"\r";
    [surface addSubview:okBtn];

    [NSLayoutConstraint activateConstraints:@[
        [backdrop.topAnchor constraintEqualToAnchor:surface.topAnchor],
        [backdrop.leadingAnchor constraintEqualToAnchor:surface.leadingAnchor],
        [backdrop.trailingAnchor constraintEqualToAnchor:surface.trailingAnchor],
        [backdrop.bottomAnchor constraintEqualToAnchor:divider.topAnchor],

        [body.topAnchor constraintEqualToAnchor:surface.topAnchor constant:28.0],
        [body.leadingAnchor constraintEqualToAnchor:surface.leadingAnchor constant:24.0],
        [body.trailingAnchor constraintEqualToAnchor:surface.trailingAnchor constant:-24.0],

        [divider.topAnchor constraintEqualToAnchor:body.bottomAnchor constant:22.0],
        [divider.leadingAnchor constraintEqualToAnchor:surface.leadingAnchor],
        [divider.trailingAnchor constraintEqualToAnchor:surface.trailingAnchor],

        [okBtn.topAnchor constraintEqualToAnchor:divider.bottomAnchor constant:14.0],
        [okBtn.bottomAnchor constraintEqualToAnchor:surface.bottomAnchor constant:-16.0],
        [okBtn.leadingAnchor constraintEqualToAnchor:surface.leadingAnchor constant:16.0],
        [okBtn.trailingAnchor constraintEqualToAnchor:surface.trailingAnchor constant:-16.0],
    ]];

    [panel runModalOverWindow:nil];
}
