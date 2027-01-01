#pragma once

#import <AppKit/AppKit.h>

#include <stdbool.h>

/*
 * Unified floating Spotlight-style picker panel shared by:
 *   - Window > Switch Terminal (Cmd+P, macos/switcher.m)
 *   - View > Command Palette & shortcut picker (Shift+Cmd+P, macos/palette.m)
 *
 * Centralizes borderless panel setup, vertically centered search header,
 * empty-results collapse, screen clamping, Quake-level elevation,
 * emphasized row views (with optional left split rail and horizontal
 * window/group dividers), wrap-around keyboard navigation, VoiceOver
 * announcements, dismiss tracking, exclusivity, and offscreen pre-warming.
 */

typedef NS_ENUM(NSInteger, FootPickerSplitPos) {
    FootPickerSplitNone = 0,
    FootPickerSplitTop,
    FootPickerSplitMiddle,
    FootPickerSplitBottom,
};

typedef NS_ENUM(NSInteger, FootPickerHeaderKind) {
    FootPickerHeaderNone = 0,
    FootPickerHeaderWindow,
    FootPickerHeaderTab,
};

typedef NS_OPTIONS(NSUInteger, FootPickerTreeGuides) {
    FootPickerTreeNone         = 0,
    FootPickerTreeWindowTrunk  = 1 << 0,
    FootPickerTreeWindowBranch = 1 << 1,
    FootPickerTreeWindowLast   = 1 << 2,
    FootPickerTreeTabBranch    = 1 << 3,
    FootPickerTreeTabLast      = 1 << 4,
    FootPickerTreeStemDown     = 1 << 5,
};

#define FOOT_POPOVER_SHADOW_PAD 28.0
#define FOOT_POPOVER_RADIUS 22.0

@interface FootPopoverHostView : NSView
@property (nonatomic, readonly) NSVisualEffectView *surface;
@property (nonatomic, copy) void (^onOutsideClick)(void);
- (instancetype)initWithCornerRadius:(CGFloat)radius;
@end

@interface FootPickerPanel : NSPanel
@property (nonatomic, copy) BOOL (^onKey)(NSEvent *event);
@end

@interface FootPickerRowView : NSTableRowView
@property (nonatomic) FootPickerSplitPos splitPos;
@property (nonatomic) BOOL separator;
@property (nonatomic) BOOL showDivider;
@property (nonatomic) FootPickerHeaderKind headerKind;
@property (nonatomic, copy) NSString *headerTitle;
@property (nonatomic, copy) NSString *headerMeta;
@property (nonatomic, copy) NSString *headerBadge;
@property (nonatomic, copy) NSString *headerSymbol;
@property (nonatomic) BOOL headerTopDivider;
@property (nonatomic) BOOL headerEmphasized;
@property (nonatomic) FootPickerTreeGuides treeGuides;
@end

@class FootPicker;

@protocol FootPickerDelegate <NSObject>

- (void)picker:(FootPicker *)picker configureTable:(NSTableView *)table;
- (NSInteger)numberOfRowsInPicker:(FootPicker *)picker;
- (NSView *)picker:(FootPicker *)picker
    viewForTableColumn:(NSTableColumn *)column
                   row:(NSInteger)row;
- (void)picker:(FootPicker *)picker queryDidChange:(NSString *)query;
- (void)picker:(FootPicker *)picker didConfirmRow:(NSInteger)row;
- (NSString *)picker:(FootPicker *)picker announcementWithCount:(BOOL)withCount;

@optional
- (BOOL)picker:(FootPicker *)picker isSeparatorRow:(NSInteger)row;
- (CGFloat)picker:(FootPicker *)picker heightForRow:(NSInteger)row;
- (void)picker:(FootPicker *)picker configureRowView:(FootPickerRowView *)rowView forRow:(NSInteger)row;
- (FootPickerSplitPos)picker:(FootPicker *)picker splitPositionForRow:(NSInteger)row;
- (BOOL)picker:(FootPicker *)picker handleKeyEquivalent:(NSEvent *)event;
- (void)picker:(FootPicker *)picker selectionDidChange:(NSInteger)row;
- (void)pickerDidClose:(FootPicker *)picker;

@end

@interface FootPicker : NSObject

- (instancetype)initWithDelegate:(id<FootPickerDelegate>)delegate
                      panelClass:(Class)panelClass
                           width:(CGFloat)width
                        minWidth:(CGFloat)minWidth
                         maxRows:(NSUInteger)maxRows;

@property (nonatomic, readonly) FootPickerPanel *panel;
@property (nonatomic, readonly) NSTextField *field;
@property (nonatomic, readonly) NSTableView *table;
@property (nonatomic, readonly) BOOL open;
@property (nonatomic, readonly, weak) NSWindow *sourceWindow;

@property (nonatomic, copy) NSString *accessibilityTitle;
@property (nonatomic, copy) NSString *fieldAccessibilityLabel;
@property (nonatomic, copy) NSString *placeholderString;
@property (nonatomic) BOOL showsRowDividers;

/* Pre-create the offscreen panel and view hierarchy so first open is instant */
- (void)warmUp;

/* Open over window (or active screen); clears query and prepares layout frame */
- (void)openOverWindow:(NSWindow *)window;

/* Reload table, resize panel (collapsing cleanly when empty), and select targetRow */
- (void)reloadSelectingRow:(NSInteger)targetRow;

/* Clear search query, discard IME composition, and wipe undo history in place */
- (void)clearQuery;

/* Close panel; restores focus to sourceWindow when restore == YES */
- (void)closeRestoringFocus:(BOOL)restore;
- (void)close;

/* True if the picker was just dismissed by this mouse-down event (e.g. titlebar toggle) */
- (BOOL)dismissedByEvent:(NSEvent *)event;

- (void)scheduleAnnouncement;

@end

bool picker_is_open(void);
void picker_close_active(void);
void picker_warmup_all(void);
