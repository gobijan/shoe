/*
 * The smoke test's driver (macos/smoke-test.py): loaded into foot with
 * DYLD_INSERT_LIBRARIES, it runs the menu actions the test asks for,
 * on the first terminal window. No keystrokes, and no window needs to
 * be key: what the test does doesn't depend on what the user does
 * meanwhile.
 *
 * The test writes an action's selector (e.g. "splitRight:") to
 * $FOOT_SMOKE_DIR/action; it's removed once performed. Actions go to
 * the first terminal window that's shown (its selected tab, or its first
 * pane). "windows" (not a selector) writes the terminal windows that are
 * shown to $FOOT_SMOKE_DIR/windows instead, as JSON, each tab a window:
 * their tabs, and how many panes each has; the tabs' numbers, left to
 * right ("order"), and the selected one's ("selected").
 * "dragSelection" drags a selection in the first pane, beyond its top
 * and bottom edges and back, again and again (the events are the
 * view's only, not the system's), and creates $FOOT_SMOKE_DIR/dragged
 * when it's done. "palette TEXT" opens the command palette (View >
 * Command Palette), types TEXT there, and presses Return. "optionClick
 * PERCENT" clicks in the first pane's first row, that far from the left,
 * with Option; "commandClick PERCENT" with Command.
 *
 * Menus that pop up (e.g. Shell > Open Port of's) would wait for the
 * mouse: they aren't shown here. Their items' titles are written to
 * $FOOT_SMOKE_DIR/menu instead (JSON), and "menu TITLE" chooses one of
 * the last one's. "sheet" writes the window's sheet to
 * $FOOT_SMOKE_DIR/sheet: its "texts" and its "buttons" titles (none:
 * an empty object); "sheetText TEXT" fills in its text field, and
 * "sheetButton TITLE" presses a button. "modal" and "modalButton TITLE"
 * are that for the application's modal window (an alert that isn't a
 * sheet), in $FOOT_SMOKE_DIR/modal.
 */

#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>

#include <objc/message.h>
#include <objc/runtime.h>
#include <stdio.h>
#include <stdlib.h>

static NSString *action_path;

/* The menu that would have popped up last */
static NSMenu *shown_menu;

/* A drag's information, as far as a pane asks it: what's dragged */
@interface SmokeDrop : NSObject
@property NSPasteboard *draggingPasteboard;
@end

@implementation SmokeDrop
@end

/*
 * A menu with Fn+Control+X, as macOS' own Window > Move & Resize has
 * Fn+Control+F, C, R and arrows (an item of an application's can't
 * have Fn: AppKit takes it away); 'fn_menu' says it had the key
 */
@interface SmokeFnMenu : NSObject <NSMenuDelegate>
@end

/* (At once: the test may read the file at any time) */
static void
write_json(NSString *name, id object)
{
    NSData *json = [NSJSONSerialization dataWithJSONObject:object options:0 error:nil];
    NSString *dir = action_path.stringByDeletingLastPathComponent;
    NSString *tmp = [dir stringByAppendingPathComponent:[name stringByAppendingString:@".tmp"]];
    [json writeToFile:tmp atomically:NO];
    rename(tmp.fileSystemRepresentation,
           [dir stringByAppendingPathComponent:name].fileSystemRepresentation);
}

@implementation SmokeFnMenu
- (BOOL)menuHasKeyEquivalent:(NSMenu *)menu
                    forEvent:(NSEvent *)event
                      target:(id *)target
                      action:(SEL *)action
{
    const NSEventModifierFlags flags =
        event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
    if (flags != (NSEventModifierFlagControl | NSEventModifierFlagFunction) ||
        ![event.charactersIgnoringModifiers isEqualToString:@"x"])
    {
        return NO;
    }
    *target = self;
    *action = @selector(performed:);
    return YES;
}

- (void)performed:(id)sender
{
    write_json(@"fn_menu", @{});
}
@end

/* What a sheet has: its labels' texts, its buttons, and its text field (to type in) */
static void
sheet_parts(NSView *view, NSMutableArray<NSString *> *texts, NSMutableArray<NSButton *> *buttons,
            NSTextField **field)
{
    if ([view isKindOfClass:[NSButton class]]) {
        [buttons addObject:(NSButton *)view];
        return;
    }
    if ([view isKindOfClass:[NSTextField class]]) {
        NSTextField *text = (NSTextField *)view;
        if (text.editable)
            *field = text;
        else if (text.stringValue.length > 0)
            [texts addObject:text.stringValue];
        return;
    }

    for (NSView *subview in view.subviews)
        sheet_parts(subview, texts, buttons, field);
}

static void
sheet(NSWindow *window, NSString *action)
{
    NSMutableArray<NSString *> *texts = [NSMutableArray array];
    NSMutableArray<NSButton *> *buttons = [NSMutableArray array];
    NSTextField *field = nil;

    NSWindow *sheet = window.attachedSheet;
    if (sheet != nil)
        sheet_parts(sheet.contentView, texts, buttons, &field);

    if ([action isEqualToString:@"sheet"]) {
        NSMutableArray<NSString *> *titles = [NSMutableArray array];
        for (NSButton *button in buttons)
            [titles addObject:button.title];
        write_json(@"sheet", sheet != nil ? @{@"texts": texts, @"buttons": titles} : @{});
        return;
    }

    if ([action hasPrefix:@"sheetText "] && field != nil) {
        field.stringValue = [action substringFromIndex:10];
        return;
    }

    if ([action hasPrefix:@"sheetButton "]) {
        for (NSButton *button in buttons) {
            if ([button.title isEqualToString:[action substringFromIndex:12]]) {
                [button performClick:nil];
                return;
            }
        }
    }

    fprintf(stderr, "smoke-driver: %s: not with this sheet\n", action.UTF8String);
}

/* An alert that isn't a window's sheet: the application's modal window */
static void
modal(NSString *action)
{
    NSMutableArray<NSString *> *texts = [NSMutableArray array];
    NSMutableArray<NSButton *> *buttons = [NSMutableArray array];
    NSTextField *field = nil;

    NSWindow *window = NSApp.modalWindow;
    if (window != nil)
        sheet_parts(window.contentView, texts, buttons, &field);

    if ([action isEqualToString:@"modal"]) {
        NSMutableArray<NSString *> *titles = [NSMutableArray array];
        for (NSButton *button in buttons)
            [titles addObject:button.title];
        write_json(@"modal", window != nil ? @{@"texts": texts, @"buttons": titles} : @{});
        return;
    }

    if ([action hasPrefix:@"modalButton "]) {
        for (NSButton *button in buttons) {
            if ([button.title isEqualToString:[action substringFromIndex:12]]) {
                [button performClick:nil];
                return;
            }
        }
    }

    fprintf(stderr, "smoke-driver: %s: not with this modal window\n", action.UTF8String);
}

static NSEvent *
mouse_event_with(NSView *view, NSEventType type, NSPoint p, NSEventModifierFlags flags)
{
    return [NSEvent mouseEventWithType:type
                              location:[view convertPoint:p toView:nil]
                         modifierFlags:flags
                             timestamp:NSProcessInfo.processInfo.systemUptime
                          windowNumber:view.window.windowNumber
                               context:nil
                           eventNumber:1
                            clickCount:1
                              pressure:1];
}

static NSEvent *
mouse_event(NSView *view, NSEventType type, NSPoint p)
{
    return mouse_event_with(view, type, p, 0);
}

/* In the first row (below the padding), 'percent' of the width from the left */
static void
click(NSView *view, int percent, NSEventModifierFlags flags)
{
    const NSRect b = view.bounds;
    const NSPoint p = NSMakePoint(
        NSMinX(b) + b.size.width * percent / 100, view.isFlipped ? NSMinY(b) + 16 : NSMaxY(b) - 16);

    [view mouseDown:mouse_event_with(view, NSEventTypeLeftMouseDown, p, flags)];
    [view mouseUp:mouse_event_with(view, NSEventTypeLeftMouseUp, p, flags)];
}

/*
 * Beyond an edge, the selection scrolls, on a timer; each move sets it
 * again, and back inside stops it. The run loop runs in between.
 */
static void
drag_selection(NSView *view)
{
    const int steps = 150;
    __block int step = 0;

    const NSRect b = view.bounds;
    const NSPoint center = NSMakePoint(NSMidX(b), NSMidY(b));
    [view mouseDown:mouse_event(view, NSEventTypeLeftMouseDown, center)];

    NSTimer *timer = [NSTimer timerWithTimeInterval:.03 repeats:YES block:^(NSTimer *t) {
        if (view.window == nil || step == steps) {
            [t invalidate];
            if (view.window != nil)
                [view mouseUp:mouse_event(view, NSEventTypeLeftMouseUp, center)];

            NSString *done = [action_path.stringByDeletingLastPathComponent
                stringByAppendingPathComponent:@"dragged"];
            [[NSFileManager defaultManager] createFileAtPath:done contents:nil attributes:nil];
            return;
        }

        CGFloat y;
        switch (step++ % 4) {
        case 0:  y = NSMinY(b) - 5 - arc4random_uniform(200); break;
        case 2:  y = NSMaxY(b) + 5 + arc4random_uniform(200); break;
        default: y = NSMinY(b) + arc4random_uniform((uint32_t)NSHeight(b)); break;
        }

        const int moves = 1 + (int)arc4random_uniform(4);
        for (int i = 0; i < moves; i++) {
            const NSPoint p = NSMakePoint(NSMinX(b) + arc4random_uniform((uint32_t)NSWidth(b)), y + i);
            [view mouseDragged:mouse_event(view, NSEventTypeLeftMouseDragged, p)];
        }
    }];
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
}

static NSView *
find_subview_of_class(NSView *root, Class cls)
{
    if (root == nil)
        return nil;
    for (NSView *view in root.subviews) {
        if ([view isKindOfClass:cls])
            return view;
        NSView *nested = find_subview_of_class(view, cls);
        if (nested != nil)
            return nested;
    }
    return nil;
}

/* 'open': View > Command Palette first; else it's open (e.g. to choose a command for a shortcut) */
static void
palette(NSString *text, BOOL open)
{
    if (open)
        [NSApp tryToPerform:NSSelectorFromString(@"showCommandPalette:") with:nil];

    for (NSWindow *window in NSApp.windows) {
        if (![NSStringFromClass([window class]) isEqualToString:@"FootPalettePanel"])
            continue;

        NSTextField *field = (NSTextField *)find_subview_of_class(window.contentView, [NSTextField class]);
        if (field == nil)
            continue;

        id<NSTextFieldDelegate> delegate = field.delegate;
        field.stringValue = text;
        [delegate controlTextDidChange:
            [NSNotification notificationWithName:NSControlTextDidChangeNotification object:field]];
        [delegate control:field textView:(NSTextView *)field.currentEditor
            doCommandBySelector:@selector(insertNewline:)];
        return;
    }

    fprintf(stderr, "smoke-driver: no command palette\n");
}

static void
palette_edit_test(void)
{
    [NSApp tryToPerform:NSSelectorFromString(@"showCommandPalette:") with:nil];

    NSWindow *panel = nil;
    for (NSWindow *window in NSApp.windows) {
        if (window.isVisible &&
            [NSStringFromClass([window class]) isEqualToString:@"FootPalettePanel"])
        {
            panel = window;
            break;
        }
    }
    if (panel == nil) {
        write_json(@"palette_edit", @{@"error": @"no FootPalettePanel"});
        return;
    }

    NSTextField *field = (NSTextField *)find_subview_of_class(panel.contentView, [NSTextField class]);
    if (field == nil) {
        write_json(@"palette_edit", @{@"error": @"no field"});
        return;
    }

    NSTextView *editor = (NSTextView *)[panel fieldEditor:YES forObject:field];
    [panel makeFirstResponder:field];
    editor = (NSTextView *)panel.firstResponder;

    /* 1. Empty-results panel collapses cleanly to header height (50 pt) */
    [editor setString:@"zzzz-no-match-zzzz"];
    [field.delegate controlTextDidChange:
        [NSNotification notificationWithName:NSControlTextDidChangeNotification object:field]];
    NSView *surface = find_subview_of_class(panel.contentView, [NSVisualEffectView class]);
    const CGFloat empty_height = NSHeight(surface != nil ? surface.frame : panel.frame);

    /* 2. Cmd+A selects all text (ASCII and non-Latin keyCode fallback) */
    [editor setString:@"hello world"];
    [editor setSelectedRange:NSMakeRange(11, 0)];
    NSEvent *cmd_a = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                      location:NSZeroPoint
                                 modifierFlags:NSEventModifierFlagCommand
                                     timestamp:NSProcessInfo.processInfo.systemUptime
                                  windowNumber:panel.windowNumber
                                       context:nil
                                    characters:@"a"
                   charactersIgnoringModifiers:@"a"
                                     isARepeat:NO
                                       keyCode:kVK_ANSI_A];
    const BOOL handled_a = [panel performKeyEquivalent:cmd_a];
    const NSRange range_a = editor.selectedRange;

    [editor setSelectedRange:NSMakeRange(11, 0)];
    NSEvent *cmd_cyr_a = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                          location:NSZeroPoint
                                     modifierFlags:NSEventModifierFlagCommand
                                         timestamp:NSProcessInfo.processInfo.systemUptime
                                      windowNumber:panel.windowNumber
                                           context:nil
                                        characters:@"ф"
                       charactersIgnoringModifiers:@"ф"
                                         isARepeat:NO
                                           keyCode:kVK_ANSI_A];
    const BOOL handled_cyr_a = [panel performKeyEquivalent:cmd_cyr_a];
    const NSRange range_cyr_a = editor.selectedRange;

    /* 3. Option+Left jumps left by one word (11 -> 6) */
    [editor setSelectedRange:NSMakeRange(11, 0)];
    unichar left_ch = NSLeftArrowFunctionKey;
    NSString *left_s = [NSString stringWithCharacters:&left_ch length:1];
    NSEvent *opt_left = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                         location:NSZeroPoint
                                    modifierFlags:NSEventModifierFlagOption | NSEventModifierFlagNumericPad | NSEventModifierFlagFunction
                                        timestamp:NSProcessInfo.processInfo.systemUptime
                                     windowNumber:panel.windowNumber
                                          context:nil
                                       characters:left_s
                      charactersIgnoringModifiers:left_s
                                        isARepeat:NO
                                          keyCode:kVK_LeftArrow];
    [editor keyDown:opt_left];
    const NSUInteger opt_left_pos = editor.selectedRange.location;

    /* 4. Cmd+Delete clears text to beginning of line */
    [editor setSelectedRange:NSMakeRange(editor.string.length, 0)];
    unichar del_ch = NSDeleteCharacter;
    NSString *del_s = [NSString stringWithCharacters:&del_ch length:1];
    NSEvent *cmd_del = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                        location:NSZeroPoint
                                   modifierFlags:NSEventModifierFlagCommand
                                       timestamp:NSProcessInfo.processInfo.systemUptime
                                    windowNumber:panel.windowNumber
                                         context:nil
                                      characters:del_s
                     charactersIgnoringModifiers:del_s
                                       isARepeat:NO
                                         keyCode:kVK_Delete];
    const BOOL handled_del = [panel performKeyEquivalent:cmd_del];
    NSString *after_del = [editor.string copy] ?: @"";

    /* 5. Reopening clears undo history so Cmd+Z never restores stale text or throws */
    [editor insertText:@"stale" replacementRange:NSMakeRange(0, editor.string.length)];
    [field.delegate control:field textView:editor doCommandBySelector:@selector(cancelOperation:)];

    [NSApp tryToPerform:NSSelectorFromString(@"showCommandPalette:") with:nil];
    [panel makeFirstResponder:field];
    editor = (NSTextView *)panel.firstResponder;
    NSEvent *cmd_z = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                      location:NSZeroPoint
                                 modifierFlags:NSEventModifierFlagCommand
                                     timestamp:NSProcessInfo.processInfo.systemUptime
                                  windowNumber:panel.windowNumber
                                       context:nil
                                    characters:@"z"
                   charactersIgnoringModifiers:@"z"
                                     isARepeat:NO
                                       keyCode:kVK_ANSI_Z];
    const BOOL handled_reopen_undo = [panel performKeyEquivalent:cmd_z];
    NSString *after_reopen_undo = [editor.string copy] ?: @"";

    [field.delegate control:field textView:editor doCommandBySelector:@selector(cancelOperation:)];

    write_json(@"palette_edit", @{
        @"emptyHeight": @(empty_height),
        @"handledA": @(handled_a),
        @"selectAllLoc": @(range_a.location),
        @"selectAllLen": @(range_a.length),
        @"handledCyrA": @(handled_cyr_a),
        @"cyrLoc": @(range_cyr_a.location),
        @"cyrLen": @(range_cyr_a.length),
        @"optLeftPos": @(opt_left_pos),
        @"handledDel": @(handled_del),
        @"afterDel": after_del,
        @"handledReopenUndo": @(handled_reopen_undo),
        @"afterReopenUndo": after_reopen_undo,
    });
}

static NSArray<NSNumber *> *
all_panes_bg_rgb(NSView *splits)
{
    NSMutableArray<NSNumber *> *bgs = [NSMutableArray array];
    for (NSView *view in splits.subviews) {
        if ([NSStringFromClass([view class]) isEqualToString:@"FootView"] &&
            view.layer != nil && view.layer.backgroundColor != NULL)
        {
            NSColor *c = [[NSColor colorWithCGColor:view.layer.backgroundColor]
                colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
            if (c != nil) {
                const NSInteger rgb = ((NSInteger)llround(c.redComponent * 255.0) << 16) |
                                      ((NSInteger)llround(c.greenComponent * 255.0) << 8) |
                                      (NSInteger)llround(c.blueComponent * 255.0);
                [bgs addObject:@(rgb)];
            } else {
                [bgs addObject:@(-1)];
            }
        }
    }
    return bgs;
}

static NSInteger
pane_bg_rgb(NSView *splits)
{
    NSArray<NSNumber *> *bgs = all_panes_bg_rgb(splits);
    return bgs.count > 0 ? bgs[0].integerValue : -1;
}

static NSWindow *
visible_palette_panel(void)
{
    for (NSWindow *window in NSApp.windows) {
        if (window.isVisible &&
            [NSStringFromClass([window class]) isEqualToString:@"FootPalettePanel"])
        {
            return window;
        }
    }
    return nil;
}

static NSTableView *
palette_table(NSWindow *panel)
{
    NSScrollView *scroll = (NSScrollView *)find_subview_of_class(panel.contentView, [NSScrollView class]);
    if (scroll != nil && [scroll.documentView isKindOfClass:[NSTableView class]])
        return (NSTableView *)scroll.documentView;
    return nil;
}

static void
set_palette_query(NSWindow *panel, NSTextField *field, NSString *query)
{
    [panel makeFirstResponder:field];
    field.stringValue = query;
    [field.delegate controlTextDidChange:
        [NSNotification notificationWithName:NSControlTextDidChangeNotification object:field]];
}

static void
theme_picker_test(NSView *splits)
{
    NSArray<NSNumber *> *initial_bgs = all_panes_bg_rgb(splits);

    /* 1. Direct entry via showThemePicker: no flash on open without saved theme */
    [NSApp tryToPerform:NSSelectorFromString(@"showThemePicker:") with:nil];
    NSWindow *panel = visible_palette_panel();
    if (panel == nil) {
        write_json(@"theme_picker_test", @{@"error": @"no FootPalettePanel"});
        return;
    }

    NSTextField *field = (NSTextField *)find_subview_of_class(panel.contentView, [NSTextField class]);
    if (field == nil) {
        write_json(@"theme_picker_test", @{@"error": @"no field"});
        return;
    }

    NSArray<NSNumber *> *bgs_on_open = all_panes_bg_rgb(splits);

    /* 2. Preview "nord" updates all panes; no-match query reverts all panes */
    set_palette_query(panel, field, @"nord");
    NSArray<NSNumber *> *nord_preview_bgs = all_panes_bg_rgb(splits);

    set_palette_query(panel, field, @"zzzzno_such_theme");
    const BOOL open_on_empty = (visible_palette_panel() != nil);
    NSArray<NSNumber *> *bgs_on_empty = all_panes_bg_rgb(splits);

    /* 3. Escape closes and reverts all panes */
    NSTextView *editor = (NSTextView *)panel.firstResponder;
    [field.delegate control:field textView:editor doCommandBySelector:@selector(cancelOperation:)];
    const BOOL closed_after_cancel = (visible_palette_panel() == nil);
    NSArray<NSNumber *> *bgs_after_cancel = all_panes_bg_rgb(splits);

    /* 4. Cmd+Shift+P toggle closes Theme sub-list and reverts all panes */
    [NSApp tryToPerform:NSSelectorFromString(@"showThemePicker:") with:nil];
    panel = visible_palette_panel();
    field = panel != nil
        ? (NSTextField *)find_subview_of_class(panel.contentView, [NSTextField class]) : nil;
    if (panel == nil || field == nil) {
        write_json(@"theme_picker_test", @{@"error": @"reopen failed"});
        return;
    }
    set_palette_query(panel, field, @"nord");
    [NSApp tryToPerform:NSSelectorFromString(@"showCommandPalette:") with:nil];
    const BOOL closed_after_toggle = (visible_palette_panel() == nil);
    NSArray<NSNumber *> *bgs_after_toggle = all_panes_bg_rgb(splits);

    /* 5. In-place drill-down from normal Command Palette ("select theme") */
    [NSApp tryToPerform:NSSelectorFromString(@"showCommandPalette:") with:nil];
    panel = visible_palette_panel();
    field = panel != nil
        ? (NSTextField *)find_subview_of_class(panel.contentView, [NSTextField class]) : nil;
    if (panel == nil || field == nil) {
        write_json(@"theme_picker_test", @{@"error": @"palette open failed"});
        return;
    }
    set_palette_query(panel, field, @"select theme");
    editor = (NSTextView *)panel.firstResponder;
    [field.delegate control:field textView:editor doCommandBySelector:@selector(insertNewline:)];

    const BOOL drilled_down = (visible_palette_panel() != nil);
    if (!drilled_down) {
        write_json(@"theme_picker_test", @{@"error": @"drill-down closed palette"});
        return;
    }

    /* 6. Multi-word search ("night tokyo") matches tokyo-night; confirm "nord" */
    set_palette_query(panel, field, @"night tokyo");
    NSTableView *table = palette_table(panel);
    const BOOL multi_word_matched = (table != nil && table.numberOfRows > 0);

    set_palette_query(panel, field, @"nord");
    editor = (NSTextView *)panel.firstResponder;
    [field.delegate control:field textView:editor doCommandBySelector:@selector(insertNewline:)];

    const BOOL closed_after_confirm = (visible_palette_panel() == nil);
    NSArray<NSNumber *> *bgs_after_confirm = all_panes_bg_rgb(splits);

    /* 7. External config reload during preview closes picker and keeps saved theme */
    [NSApp tryToPerform:NSSelectorFromString(@"showThemePicker:") with:nil];
    panel = visible_palette_panel();
    field = panel != nil
        ? (NSTextField *)find_subview_of_class(panel.contentView, [NSTextField class]) : nil;
    if (panel == nil || field == nil) {
        write_json(@"theme_picker_test", @{@"error": @"reload test open failed"});
        return;
    }
    set_palette_query(panel, field, @"catppuccin-latte");
    const NSInteger latte_preview_bg = pane_bg_rgb(splits);
    [NSApp tryToPerform:NSSelectorFromString(@"reloadConfiguration:") with:nil];
    const BOOL closed_after_reload = (visible_palette_panel() == nil);
    NSArray<NSNumber *> *bgs_after_reload = all_panes_bg_rgb(splits);

    /* 8. Dual theme ("gruvbox") preview matches committed colors */
    [NSApp tryToPerform:NSSelectorFromString(@"showThemePicker:") with:nil];
    panel = visible_palette_panel();
    field = panel != nil
        ? (NSTextField *)find_subview_of_class(panel.contentView, [NSTextField class]) : nil;
    if (panel == nil || field == nil) {
        write_json(@"theme_picker_test", @{@"error": @"gruvbox open failed"});
        return;
    }
    set_palette_query(panel, field, @"gruvbox");
    const NSInteger gruvbox_preview_bg = pane_bg_rgb(splits);
    editor = (NSTextView *)panel.firstResponder;
    [field.delegate control:field textView:editor doCommandBySelector:@selector(insertNewline:)];
    const NSInteger gruvbox_commit_bg = pane_bg_rgb(splits);

    write_json(@"theme_picker_test", @{
        @"initialBgs": initial_bgs,
        @"bgsOnOpen": bgs_on_open,
        @"nordPreviewBgs": nord_preview_bgs,
        @"openOnEmpty": @(open_on_empty),
        @"bgsOnEmpty": bgs_on_empty,
        @"closedAfterCancel": @(closed_after_cancel),
        @"bgsAfterCancel": bgs_after_cancel,
        @"closedAfterToggle": @(closed_after_toggle),
        @"bgsAfterToggle": bgs_after_toggle,
        @"drilledDown": @(drilled_down),
        @"multiWordMatched": @(multi_word_matched),
        @"closedAfterConfirm": @(closed_after_confirm),
        @"bgsAfterConfirm": bgs_after_confirm,
        @"lattePreviewBg": @(latte_preview_bg),
        @"closedAfterReload": @(closed_after_reload),
        @"bgsAfterReload": bgs_after_reload,
        @"gruvboxPreviewBg": @(gruvbox_preview_bg),
        @"gruvboxCommitBg": @(gruvbox_commit_bg),
    });
}

static NSWindow *
visible_modal_panel(NSString *title)
{
    for (NSWindow *window in NSApp.windows) {
        if (window.isVisible &&
            [NSStringFromClass([window class]) isEqualToString:@"FootModalPanel"] &&
            [window.accessibilityTitle isEqualToString:title])
        {
            return window;
        }
    }
    return nil;
}

static NSButton *
find_button_titled(NSView *view, NSString *title)
{
    if ([view isKindOfClass:[NSButton class]] && [((NSButton *)view).title isEqualToString:title])
        return (NSButton *)view;
    for (NSView *sub in view.subviews) {
        NSButton *found = find_button_titled(sub, title);
        if (found != nil)
            return found;
    }
    return nil;
}

static NSButton *
find_card(NSView *view, NSString *className, NSString *keyName, NSString *value)
{
    if ([NSStringFromClass([view class]) isEqualToString:className]) {
        id got = [view valueForKey:keyName];
        if ([got isKindOfClass:[NSString class]] && [got isEqualToString:value])
            return (NSButton *)view;
    }
    for (NSView *sub in view.subviews) {
        NSButton *found = find_card(sub, className, keyName, value);
        if (found != nil)
            return found;
    }
    return nil;
}

static void
onboarding_test(void)
{
    /* 1. Open onboarding wizard */
    [NSApp tryToPerform:NSSelectorFromString(@"showOnboarding:") with:nil];
    NSWindow *panel = visible_modal_panel(@"Welcome to Shoe");
    if (panel == nil) {
        write_json(@"onboarding_test", @{@"error": @"no Welcome to Shoe panel"});
        return;
    }
    const BOOL opened = YES;

    /* 2. Advance to Step 1 (Look & Feel) */
    NSButton *next = find_button_titled(panel.contentView, @"Get Started →");
    if (next == nil) {
        write_json(@"onboarding_test", @{@"error": @"no Get Started button"});
        return;
    }
    [next performClick:nil];

    NSButton *autoCard = find_card(panel.contentView, @"FootVisualOptionCard", @"optionKey", @"auto");
    NSButton *classicCard = find_card(panel.contentView, @"FootVisualOptionCard", @"optionKey", @"classic");
    NSButton *glassCard = find_card(panel.contentView, @"FootVisualOptionCard", @"optionKey", @"glass");
    NSButton *nordSwatch = find_card(panel.contentView, @"FootThemeSwatchButton", @"themeSlug", @"nord");
    if (autoCard == nil || classicCard == nil || glassCard == nil || nordSwatch == nil) {
        write_json(@"onboarding_test", @{@"error": @"missing Look & Feel cards"});
        return;
    }

    const BOOL auto_initial = [[autoCard valueForKey:@"chosen"] boolValue];
    const BOOL classic_initial = [[classicCard valueForKey:@"chosen"] boolValue];

    /* 3. Pick Glass and Nord; test Appearance sync (Light -> Dark -> Auto) */
    [glassCard performClick:nil];
    [nordSwatch performClick:nil];
    const BOOL glass_after_click = [[glassCard valueForKey:@"chosen"] boolValue];
    const BOOL nord_after_click = [[nordSwatch valueForKey:@"chosen"] boolValue];

    NSButton *darkCard = find_card(panel.contentView, @"FootVisualOptionCard", @"optionKey", @"dark");
    [darkCard performClick:nil];
    const BOOL dark_after_click = [[darkCard valueForKey:@"chosen"] boolValue];

    /* 4. Advance to Step 2 (Integrations & Permissions) and test Manage Permissions panel */
    next = find_button_titled(panel.contentView, @"Continue");
    if (next == nil) {
        write_json(@"onboarding_test", @{@"error": @"no Continue button on step 1"});
        return;
    }
    [next performClick:nil];

    NSButton *manageBtn = find_button_titled(panel.contentView, @"Manage…");
    if (manageBtn == nil) {
        write_json(@"onboarding_test", @{@"error": @"no Manage… button on step 2"});
        return;
    }

    [panel.contentView layoutSubtreeIfNeeded];
    NSView *rightCol = manageBtn.superview;
    NSView *heroCard = rightCol.superview;
    NSView *leftCol = nil;
    for (NSView *sub in heroCard.subviews) {
        if ([sub isKindOfClass:[NSStackView class]] && sub != rightCol) {
            leftCol = sub;
            break;
        }
    }
    const BOOL hero_balanced = (leftCol != nil && rightCol != nil && heroCard != nil &&
        fabs(NSWidth(leftCol.frame) - NSWidth(rightCol.frame)) <= 2.0 &&
        fabs(NSMaxX(rightCol.frame) - NSWidth(heroCard.bounds)) <= 2.0);

    [manageBtn performClick:nil];
    NSWindow *permsPanel = visible_modal_panel(@"Manage Permissions");
    const BOOL perms_opened = (permsPanel != nil);
    const BOOL perms_is_child = (permsPanel != nil && permsPanel.parentWindow == panel);

    /* Going back must automatically dismiss the attached Manage Permissions child window */
    NSButton *backBtn = find_button_titled(panel.contentView, @"Back");
    if (backBtn == nil) {
        write_json(@"onboarding_test", @{@"error": @"no Back button on step 2"});
        return;
    }
    [backBtn performClick:nil];
    const BOOL perms_closed_on_nav = (visible_modal_panel(@"Manage Permissions") == nil);

    /* 5. Verify live shoe.ini state persisted on Step 1 */
    classicCard = find_card(panel.contentView, @"FootVisualOptionCard", @"optionKey", @"classic");
    glassCard = find_card(panel.contentView, @"FootVisualOptionCard", @"optionKey", @"glass");
    darkCard = find_card(panel.contentView, @"FootVisualOptionCard", @"optionKey", @"dark");
    nordSwatch = find_card(panel.contentView, @"FootThemeSwatchButton", @"themeSlug", @"nord");
    const BOOL glass_persisted = [[glassCard valueForKey:@"chosen"] boolValue];
    const BOOL nord_persisted = [[nordSwatch valueForKey:@"chosen"] boolValue];
    const BOOL dark_persisted = [[darkCard valueForKey:@"chosen"] boolValue];

    /* Restore Classic (opaque) */
    [classicCard performClick:nil];

    /* 6. Advance through Step 2 to Step 3 (Migrate) and verify detected Ghostty config */
    [find_button_titled(panel.contentView, @"Continue") performClick:nil];
    [find_button_titled(panel.contentView, @"Continue") performClick:nil];

    BOOL prompt_mentions_ghostty = NO;
    NSButton *copyBtn = find_button_titled(panel.contentView, @"Copy Prompt");
    if (copyBtn != nil && copyBtn.superview != nil) {
        for (NSView *sub in copyBtn.superview.subviews) {
            if ([sub isKindOfClass:[NSTextField class]] &&
                [((NSTextField *)sub).stringValue containsString:@"Ghostty"])
            {
                prompt_mentions_ghostty = YES;
            }
        }
    }
    NSButton *skipCard = find_card(panel.contentView, @"FootAgentOptionCard", @"agentKey", @"skip");
    if (copyBtn == nil || skipCard == nil) {
        write_json(@"onboarding_test", @{@"error": @"missing Migrate controls"});
        return;
    }
    const BOOL copy_enabled_initially = copyBtn.enabled;
    [skipCard performClick:nil];
    const BOOL copy_disabled_on_skip = !copyBtn.enabled;

    /* 7. Finish closes cleanly */
    NSButton *finishBtn = find_button_titled(panel.contentView, @"Start Using Shoe");
    if (finishBtn == nil) {
        write_json(@"onboarding_test", @{@"error": @"no Start Using Shoe button"});
        return;
    }
    [finishBtn performClick:nil];
    const BOOL closed_after_finish = (visible_modal_panel(@"Welcome to Shoe") == nil);

    write_json(@"onboarding_test", @{
        @"opened": @(opened),
        @"autoInitial": @(auto_initial),
        @"classicInitial": @(classic_initial),
        @"glassAfterClick": @(glass_after_click),
        @"nordAfterClick": @(nord_after_click),
        @"darkAfterClick": @(dark_after_click),
        @"heroBalanced": @(hero_balanced),
        @"permsOpened": @(perms_opened),
        @"permsIsChild": @(perms_is_child),
        @"permsClosedOnNav": @(perms_closed_on_nav),
        @"glassPersisted": @(glass_persisted),
        @"nordPersisted": @(nord_persisted),
        @"darkPersisted": @(dark_persisted),
        @"promptMentionsGhostty": @(prompt_mentions_ghostty),
        @"copyEnabledInitially": @(copy_enabled_initially),
        @"copyDisabledOnSkip": @(copy_disabled_on_skip),
        @"closedAfterFinish": @(closed_after_finish),
    });
}

static NSWindow *
visible_switcher_panel(void)
{
    for (NSWindow *window in NSApp.windows) {
        if (window.isVisible &&
            [NSStringFromClass([window class]) isEqualToString:@"FootSwitcherPanel"])
        {
            return window;
        }
    }
    return nil;
}

static NSWindow *
ensure_switcher_open(void)
{
    NSWindow *panel = visible_switcher_panel();
    if (panel == nil) {
        [NSApp tryToPerform:NSSelectorFromString(@"showTerminalSwitcher:") with:nil];
        panel = visible_switcher_panel();
    }
    return panel;
}

static NSTextField *
switcher_field(NSWindow *panel)
{
    return (NSTextField *)find_subview_of_class(panel.contentView, [NSTextField class]);
}

static NSTableView *
switcher_table(NSWindow *panel)
{
    NSScrollView *scroll = (NSScrollView *)find_subview_of_class(panel.contentView, [NSScrollView class]);
    if (scroll != nil && [scroll.documentView isKindOfClass:[NSTableView class]])
        return (NSTableView *)scroll.documentView;
    return nil;
}

static void
close_switcher_panel(NSWindow *panel)
{
    if (panel == nil || !panel.isVisible)
        return;
    NSTextField *field = switcher_field(panel);
    if (field != nil && field.delegate != nil) {
        [field.delegate control:field textView:(NSTextView *)field.currentEditor
            doCommandBySelector:@selector(cancelOperation:)];
    } else {
        [panel orderOut:nil];
    }
}

static void
switcher(NSString *text)
{
    NSWindow *panel = ensure_switcher_open();
    NSTextField *field = panel != nil ? switcher_field(panel) : nil;
    if (field == nil) {
        close_switcher_panel(panel);
        fprintf(stderr, "smoke-driver: no terminal switcher\n");
        return;
    }

    id<NSTextFieldDelegate> delegate = field.delegate;
    field.stringValue = text;
    [delegate controlTextDidChange:
        [NSNotification notificationWithName:NSControlTextDidChangeNotification object:field]];
    [delegate control:field textView:(NSTextView *)field.currentEditor
        doCommandBySelector:@selector(insertNewline:)];
}

static void
switcher_inspect(NSString *query)
{
    NSWindow *panel = ensure_switcher_open();
    if (panel == nil) {
        write_json(@"switcher_state", @{@"error": @"no FootSwitcherPanel"});
        return;
    }

    NSTextField *field = switcher_field(panel);
    NSTableView *table = switcher_table(panel);
    if (field == nil || table == nil) {
        close_switcher_panel(panel);
        write_json(@"switcher_state", @{@"error": @"missing field or table"});
        return;
    }

    id<NSTextFieldDelegate> delegate = field.delegate;
    if (query.length > 0) {
        field.stringValue = query;
        [delegate controlTextDidChange:
            [NSNotification notificationWithName:NSControlTextDidChangeNotification object:field]];
    }
    [panel.contentView layoutSubtreeIfNeeded];

    NSMutableArray *rows = [NSMutableArray array];
    const NSInteger icon_col = [table columnWithIdentifier:@"icon"];
    const NSInteger main_col = [table columnWithIdentifier:@"main"];
    const NSInteger meta_col = [table columnWithIdentifier:@"meta"];

    for (NSInteger r = 0; r < table.numberOfRows; r++) {
        BOOL selectable = YES;
        if ([table.delegate respondsToSelector:@selector(tableView:shouldSelectRow:)])
            selectable = [table.delegate tableView:table shouldSelectRow:r];
        NSTableRowView *rv = [table rowViewAtRow:r makeIfNecessary:YES];
        if (!selectable) {
            NSMutableDictionary *sep = [@{@"separator": @YES} mutableCopy];
            if (rv != nil && [rv respondsToSelector:NSSelectorFromString(@"headerKind")]) {
                NSNumber *hk = [rv valueForKey:@"headerKind"];
                if (hk != nil && hk.integerValue > 0) {
                    sep[@"headerKind"] = hk;
                    NSString *ht = [rv valueForKey:@"headerTitle"];
                    NSString *hm = [rv valueForKey:@"headerMeta"];
                    NSString *hb = [rv valueForKey:@"headerBadge"];
                    if (ht != nil) sep[@"headerTitle"] = ht;
                    if (hm != nil) sep[@"headerMeta"] = hm;
                    if (hb != nil) sep[@"headerBadge"] = hb;
                }
            }
            [rows addObject:sep];
            continue;
        }

        NSNumber *split_pos = @0;
        if (rv != nil && [rv respondsToSelector:NSSelectorFromString(@"splitPos")])
            split_pos = [rv valueForKey:@"splitPos"] ?: @0;

        NSNumber *icon_kind = @0;
        NSNumber *icon_min_x = nil;
        NSView *iv = nil;
        if (icon_col >= 0) {
            NSView *ic = [table viewAtColumn:icon_col row:r makeIfNecessary:YES];
            if (ic != nil && [ic respondsToSelector:NSSelectorFromString(@"iconView")])
                iv = [ic valueForKey:@"iconView"];
        }

        NSString *title = @"";
        NSString *subtitle = @"";
        if (main_col >= 0) {
            NSTableCellView *mc = [table viewAtColumn:main_col row:r makeIfNecessary:YES];
            if (mc != nil) {
                [mc layoutSubtreeIfNeeded];
                if (iv == nil && [mc respondsToSelector:NSSelectorFromString(@"iconView")])
                    iv = [mc valueForKey:@"iconView"];
                if (mc.textField != nil)
                    title = mc.textField.stringValue ?: @"";
                if ([mc respondsToSelector:NSSelectorFromString(@"secondary")]) {
                    NSTextField *sec = [mc valueForKey:@"secondary"];
                    if (sec != nil && !sec.hidden)
                        subtitle = sec.stringValue ?: @"";
                }
            }
        }
        if (iv != nil) {
            if ([iv respondsToSelector:NSSelectorFromString(@"iconKind")])
                icon_kind = [iv valueForKey:@"iconKind"] ?: @0;
            if (rv != nil) {
                const NSRect ir = [iv convertRect:iv.bounds toView:rv];
                icon_min_x = @(NSMinX(ir));
            }
        }

        NSString *key = @"";
        NSString *scope = @"";
        NSString *tag = @"";
        NSString *status = @"";
        NSNumber *pill_min_x = nil;
        NSNumber *pill_max_x = nil;
        NSNumber *icon_max_x = nil;
        if (meta_col >= 0) {
            NSView *meta = [table viewAtColumn:meta_col row:r makeIfNecessary:YES];
            if (meta != nil) {
                [meta layoutSubtreeIfNeeded];
                NSTextField *key_lbl = [meta valueForKey:@"keyLabel"];
                if (key_lbl != nil && !key_lbl.hidden)
                    key = key_lbl.stringValue ?: @"";
                NSTextField *tag_lbl = [meta valueForKey:@"tagLabel"];
                if (tag_lbl != nil && !tag_lbl.hidden)
                    tag = tag_lbl.stringValue ?: @"";
                NSImageView *icon = [meta valueForKey:@"scopeIcon"];
                if (icon != nil && !icon.hidden) {
                    scope = icon.toolTip ?: @"icon";
                    const NSRect ir = [icon convertRect:icon.bounds toView:meta];
                    icon_max_x = @(NSMaxX(ir));
                }
                if ([meta respondsToSelector:NSSelectorFromString(@"statusPill")]) {
                    NSView *pill = [meta valueForKey:@"statusPill"];
                    if (pill != nil && !pill.hidden &&
                        [pill respondsToSelector:NSSelectorFromString(@"label")])
                    {
                        NSString *lbl = [pill valueForKey:@"label"];
                        status = lbl != nil ? lbl.lowercaseString : @"";
                        const NSRect pr = [pill convertRect:pill.bounds toView:meta];
                        pill_min_x = @(NSMinX(pr));
                        pill_max_x = @(NSMaxX(pr));
                    }
                }
            }
        }

        NSMutableDictionary *row_info = [@{
            @"title": title,
            @"subtitle": subtitle,
            @"key": key,
            @"scope": scope,
            @"tag": tag,
            @"status": status,
            @"splitPos": split_pos,
            @"iconKind": icon_kind,
        } mutableCopy];
        if (icon_min_x != nil)
            row_info[@"iconMinX"] = icon_min_x;
        if (pill_min_x != nil)
            row_info[@"pillMinX"] = pill_min_x;
        if (pill_max_x != nil)
            row_info[@"pillMaxX"] = pill_max_x;
        if (icon_max_x != nil)
            row_info[@"iconMaxX"] = icon_max_x;
        [rows addObject:row_info];
    }

    const NSInteger sel = table.selectedRow;
    NSScrollView *scroll = table.enclosingScrollView;
    const BOOL scrollable = scroll != nil && scroll.hasVerticalScroller;
    const CGFloat overflow = scroll != nil
        ? MAX(0.0, NSHeight(table.frame) - NSHeight(scroll.contentView.bounds)) : 0.0;
    CGFloat max_clip_y = scroll != nil ? fabs(scroll.contentView.bounds.origin.y) : 0.0;

    /* Verify keyboard traversal across short lists never shifts the clip origin */
    if (!scrollable && table.numberOfRows > 1) {
        for (NSInteger i = 0; i < table.numberOfRows; i++) {
            [delegate control:field textView:(NSTextView *)field.currentEditor
                doCommandBySelector:@selector(moveDown:)];
            if (scroll != nil)
                max_clip_y = MAX(max_clip_y, fabs(scroll.contentView.bounds.origin.y));
        }
    }

    close_switcher_panel(panel);

    write_json(@"switcher_state", @{
        @"selected": @(sel),
        @"rows": rows,
        @"scrollable": @(scrollable),
        @"overflow": @(overflow),
        @"maxClipY": @(max_clip_y),
    });
}

static void
switcher_move(NSInteger delta)
{
    NSWindow *panel = ensure_switcher_open();
    NSTextField *field = panel != nil ? switcher_field(panel) : nil;
    if (field == nil) {
        close_switcher_panel(panel);
        fprintf(stderr, "smoke-driver: no terminal switcher for move\n");
        return;
    }

    id<NSTextFieldDelegate> delegate = field.delegate;
    const SEL sel = delta >= 0 ? @selector(moveDown:) : @selector(moveUp:);
    const NSInteger steps = labs(delta);
    for (NSInteger i = 0; i < steps; i++) {
        [delegate control:field textView:(NSTextView *)field.currentEditor
            doCommandBySelector:sel];
    }
    [delegate control:field textView:(NSTextView *)field.currentEditor
        doCommandBySelector:@selector(insertNewline:)];
}

static void
switcher_key(NSInteger digit)
{
    static const unsigned short codes[] = {
        kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4,
        kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9,
    };
    if (digit < 0 || digit > 9)
        return;

    NSWindow *panel = ensure_switcher_open();
    if (panel == nil) {
        fprintf(stderr, "smoke-driver: no terminal switcher for key\n");
        return;
    }

    NSString *ch = [NSString stringWithFormat:@"%ld", (long)digit];
    NSEvent *ev = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                   location:NSZeroPoint
                              modifierFlags:NSEventModifierFlagCommand
                                  timestamp:NSProcessInfo.processInfo.systemUptime
                               windowNumber:panel.windowNumber
                                    context:nil
                                 characters:ch
                charactersIgnoringModifiers:ch
                                  isARepeat:NO
                                    keyCode:codes[digit]];
    [panel performKeyEquivalent:ev];
}

static NSView *
find_class_view(NSView *view, NSString *name)
{
    if ([NSStringFromClass([view class]) isEqualToString:name])
        return view;
    for (NSView *sub in view.subviews) {
        NSView *found = find_class_view(sub, name);
        if (found != nil)
            return found;
    }
    return nil;
}

/*
 * Clicks the titlebar Switch Terminal button 4 times (open, close, open, close).
 * On click 2 (i == 1), simulates macOS resigning key on the panel during the
 * same mouse-down event (before the button handles mouseDown:); on click 4
 * (i == 3), tests clicking while the panel is still open on mouseDown:.
 */
static void
switcher_button(NSWindow *window)
{
    NSView *frame = window.contentView;
    while (frame.superview != nil)
        frame = frame.superview;
    NSView *btn = frame != nil ? find_class_view(frame, @"FootSwitcherButton") : nil;
    if (btn == nil) {
        write_json(@"switcher_button", @{@"error": @"no FootSwitcherButton"});
        return;
    }

    const NSPoint center = [btn convertPoint:NSMakePoint(NSMidX(btn.bounds), NSMidY(btn.bounds))
                                      toView:nil];
    NSMutableArray<NSNumber *> *states = [NSMutableArray array];
    const NSTimeInterval base = NSProcessInfo.processInfo.systemUptime;

    for (NSInteger i = 0; i < 4; i++) {
        const NSTimeInterval ts = base + i;
        NSEvent *down = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown
                                           location:center
                                      modifierFlags:0
                                          timestamp:ts
                                       windowNumber:window.windowNumber
                                            context:nil
                                        eventNumber:100 + i
                                         clickCount:1
                                           pressure:1.0];
        NSEvent *up = [NSEvent mouseEventWithType:NSEventTypeLeftMouseUp
                                         location:center
                                    modifierFlags:0
                                        timestamp:ts + 0.02
                                     windowNumber:window.windowNumber
                                          context:nil
                                      eventNumber:100 + i
                                       clickCount:1
                                         pressure:0.0];

        /*
         * Simulate the real active-app event sequence on click 2: the panel
         * resigns key inside NSLeftMouseDown (while NSApp.currentEvent == down)
         * right before FootSwitcherButton receives mouseDown:.
         */
        id monitor = nil;
        if (i == 1) {
            monitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown
                                                            handler:^NSEvent *(NSEvent *ev) {
                NSWindow *panel = visible_switcher_panel();
                if (panel != nil && [panel.delegate respondsToSelector:@selector(windowDidResignKey:)]) {
                    [panel.delegate windowDidResignKey:
                        [NSNotification notificationWithName:NSWindowDidResignKeyNotification
                                                      object:panel]];
                }
                return ev;
            }];
        }

        [NSApp postEvent:down atStart:NO];
        [NSApp postEvent:up atStart:NO];
        NSEvent *ev = [NSApp nextEventMatchingMask:NSEventMaskLeftMouseDown
                                         untilDate:[NSDate dateWithTimeIntervalSinceNow:0.5]
                                            inMode:NSDefaultRunLoopMode
                                           dequeue:YES];
        if (ev != nil)
            [NSApp sendEvent:ev];
        if (monitor != nil)
            [NSEvent removeMonitor:monitor];

        /* Drain any unmatched mouse-up left in the queue */
        [NSApp nextEventMatchingMask:NSEventMaskLeftMouseUp
                           untilDate:nil
                              inMode:NSEventTrackingRunLoopMode
                             dequeue:YES];

        [states addObject:@(visible_switcher_panel() != nil)];
    }

    write_json(@"switcher_button", states);
}

/*
 * Verifies the titlebar layout when entering/exiting full screen without tabs:
 * the toolbar hides, native left-aligned title stays hidden, and the centered
 * fullscreen title label does not overlap the Switch Terminal button.
 */
static void
titlebar_fullscreen(NSWindow *window)
{
    SEL sel = NSSelectorFromString(@"updateToolbarInFullScreen:");
    if (![window respondsToSelector:sel] || window.toolbar == nil) {
        write_json(@"titlebar_fullscreen", @{@"skipped": @YES});
        return;
    }

    NSView *frame = window.contentView;
    while (frame.superview != nil)
        frame = frame.superview;
    NSView *titlebar = (frame != nil && [frame respondsToSelector:NSSelectorFromString(@"titlebarView")])
        ? [frame valueForKey:@"titlebarView"] : nil;
    if (![titlebar isKindOfClass:[NSView class]]) {
        write_json(@"titlebar_fullscreen", @{@"error": @"no titlebarView"});
        return;
    }

    NSString *savedTitle = window.title;
    window.title = @"Shoe";

    void (*update)(id, SEL, BOOL) = (void (*)(id, SEL, BOOL))objc_msgSend;
    update(window, sel, YES);
    [frame layoutSubtreeIfNeeded];
    [titlebar layoutSubtreeIfNeeded];

    NSView *btn = find_class_view(titlebar, @"FootSwitcherButton");
    NSTextField *label = nil;
    for (NSView *sub in titlebar.subviews) {
        if ([NSStringFromClass([sub class]) isEqualToString:@"FootTitleLabel"]) {
            label = (NSTextField *)sub;
            break;
        }
    }

    const NSRect btnRect = btn != nil ? [btn convertRect:btn.bounds toView:titlebar] : NSZeroRect;
    const NSRect labelRect = label != nil ? [label convertRect:label.bounds toView:titlebar] : NSZeroRect;
    const BOOL fsToolbarVisible = window.toolbar.visible;
    const BOOL fsTitleHidden = window.titleVisibility == NSWindowTitleHidden;
    const BOOL labelVisible = label != nil && !label.hidden && !NSIsEmptyRect(labelRect);
    const BOOL overlaps = btn != nil && label != nil && NSIntersectsRect(btnRect, labelRect);

    /* Very long title must stay clear of the Switch Terminal button and right edge */
    window.title = [@"" stringByPaddingToLength:240 withString:@"long-path-segment/" startingAtIndex:0];
    [frame layoutSubtreeIfNeeded];
    [titlebar layoutSubtreeIfNeeded];
    const NSRect longRect = label != nil ? [label convertRect:label.bounds toView:titlebar] : NSZeroRect;
    const BOOL longOverlaps = btn != nil && label != nil && NSIntersectsRect(btnRect, longRect);

    NSDictionary *fs = @{
        @"toolbarVisible": @(fsToolbarVisible),
        @"titleHidden": @(fsTitleHidden),
        @"titlebarWidth": @(NSWidth(titlebar.bounds)),
        @"hasButton": @((BOOL)(btn != nil && !btn.hidden)),
        @"buttonX": @(NSMinX(btnRect)),
        @"buttonMaxX": @(NSMaxX(btnRect)),
        @"labelVisible": @(labelVisible),
        @"labelText": @"Shoe",
        @"labelX": @(NSMinX(labelRect)),
        @"labelMidX": @(NSMidX(labelRect)),
        @"overlaps": @(overlaps),
        @"longLabelX": @(NSMinX(longRect)),
        @"longOverlaps": @(longOverlaps),
    };

    window.title = savedTitle;
    update(window, sel, NO);
    [frame layoutSubtreeIfNeeded];
    [titlebar layoutSubtreeIfNeeded];

    BOOL restoredDirectLabel = NO;
    for (NSView *sub in titlebar.subviews) {
        if ([NSStringFromClass([sub class]) isEqualToString:@"FootTitleLabel"] && !sub.hidden) {
            restoredDirectLabel = YES;
            break;
        }
    }

    write_json(@"titlebar_fullscreen", @{
        @"fullscreen": fs,
        @"restoredToolbarVisible": @(window.toolbar.visible),
        @"restoredTitleHidden": @((BOOL)(window.titleVisibility == NSWindowTitleHidden)),
        @"restoredDirectLabel": @(restoredDirectLabel),
    });
}

/*
 * A key is pressed, e.g. "cmd+shift+y", "fn+ctrl+x", "delete", "escape": an event of
 * this application's only (nothing is posted to the system). The key is
 * the one that types the character in the keyboard layout there is.
 * It goes to 'pane' (nil: to the menus only, as without a window), as
 * AppKit would send it if its window were the key window (with nobody
 * at the Mac, none is); while a new shortcut is asked for, to the
 * application.
 */
static void
press(NSString *keys, NSView *pane)
{
    NSArray<NSString *> *parts = [keys componentsSeparatedByString:@"+"];
    NSString *name = parts.lastObject;

    CGEventFlags flags = 0;
    for (NSUInteger i = 0; i + 1 < parts.count; i++) {
        flags |= [parts[i] isEqualToString:@"cmd"] ? kCGEventFlagMaskCommand
            : [parts[i] isEqualToString:@"shift"] ? kCGEventFlagMaskShift
            : [parts[i] isEqualToString:@"ctrl"] ? kCGEventFlagMaskControl
            : [parts[i] isEqualToString:@"option"] ? kCGEventFlagMaskAlternate
            : [parts[i] isEqualToString:@"fn"] ? kCGEventFlagMaskSecondaryFn : 0;
    }

    int keycode = [name isEqualToString:@"delete"] ? 51
        : [name isEqualToString:@"escape"] ? 53
        : [name isEqualToString:@"return"] ? 36 : -1;

    for (int code = 0; keycode < 0 && code < 128; code++) {
        CGEventRef probe = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)code, true);
        NSEvent *event = probe != NULL ? [NSEvent eventWithCGEvent:probe] : nil;
        if ([[event charactersByApplyingModifiers:0] isEqualToString:name])
            keycode = code;
        if (probe != NULL)
            CFRelease(probe);
    }

    if (keycode < 0) {
        fprintf(stderr, "smoke-driver: press %s: no such key\n", keys.UTF8String);
        return;
    }

    CGEventRef down = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)keycode, true);
    CGEventSetFlags(down, flags);
    NSEvent *event = [NSEvent eventWithCGEvent:down];
    CFRelease(down);

    for (NSWindow *window in NSApp.windows) {
        if (window.isVisible &&
            [NSStringFromClass([window class]) isEqualToString:@"FootShortcutPanel"])
        {
            [NSApp postEvent:event atStart:NO];
            return;
        }
    }

    if (![pane performKeyEquivalent:event] && ![NSApp.mainMenu performKeyEquivalent:event])
        fprintf(stderr, "smoke-driver: press %s: nobody's key\n", keys.UTF8String);
}

static void
poll_action(void)
{
    NSString *action = [NSString stringWithContentsOfFile:action_path
                                                 encoding:NSUTF8StringEncoding
                                                    error:nil];
    if (action == nil)
        return;

    action = [action stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];

    /* (Not a window that's being closed, or isn't shown yet) */
    NSView *splits = nil;
    for (NSWindow *window in NSApp.windows) {
        if (window.isVisible &&
            [NSStringFromClass([window.contentView class]) isEqualToString:@"FootSplitView"])
        {
            splits = (window.tabGroup.selectedWindow ?: window).contentView;
            break;
        }
    }

    /* Not yet */
    if (splits == nil)
        return;

    [[NSFileManager defaultManager] removeItemAtPath:action_path error:nil];

    if ([action isEqualToString:@"accessibility"]) {
        NSView *pane = nil;
        for (NSView *view in splits.subviews) {
            if ([NSStringFromClass([view class]) isEqualToString:@"FootView"]) {
                pane = view;
                break;
            }
        }
        NSMutableDictionary *info = [NSMutableDictionary dictionary];
        if (pane != nil) {
            NSString *val = [pane accessibilityValue] ?: @"";
            const NSRange sel = [pane accessibilitySelectedTextRange];
            const NSRect zero_rect = [pane accessibilityFrameForRange:NSMakeRange(0, 0)];
            const NSRect first_rect = val.length > 0
                ? [pane accessibilityFrameForRange:NSMakeRange(0, 1)] : NSZeroRect;
            info[@"element"] = @([pane isAccessibilityElement]);
            info[@"role"] = [pane accessibilityRole] ?: @"";
            info[@"roleDescription"] = [pane accessibilityRoleDescription] ?: @"";
            info[@"label"] = [pane accessibilityLabel] ?: @"";
            info[@"value"] = val;
            info[@"chars"] = @([pane accessibilityNumberOfCharacters]);
            info[@"selectedText"] = [pane accessibilitySelectedText] ?: @"";
            info[@"selectedLocation"] = @(sel.location);
            info[@"selectedLength"] = @(sel.length);
            info[@"zeroRectW"] = @(zero_rect.size.width);
            info[@"zeroRectH"] = @(zero_rect.size.height);
            info[@"firstRectW"] = @(first_rect.size.width);
            info[@"firstRectH"] = @(first_rect.size.height);
        }
        NSMutableArray *tab_ax = [NSMutableArray array];
        for (NSWindow *tab in splits.window.tabbedWindows ?: @[splits.window]) {
            NSView *acc = tab.tab.accessoryView;
            id axval = [acc accessibilityValue];
            [tab_ax addObject:[axval isKindOfClass:[NSString class]] ? axval : (acc.accessibilityLabel ?: @"")];
        }
        info[@"tabLabels"] = tab_ax;
        write_json(@"accessibility", info);
        return;
    }

    if ([action isEqualToString:@"windows"]) {
        NSMutableArray *windows = [NSMutableArray array];
        for (NSWindow *window in NSApp.orderedWindows) {
            if (!window.isVisible ||
                ![NSStringFromClass([window.contentView class]) isEqualToString:@"FootSplitView"])
            {
                continue;
            }

            /* Panes are FootViews (the dividers are views too) */
            NSUInteger panes = 0;
            for (NSView *view in window.contentView.subviews)
                panes += [NSStringFromClass([view class]) isEqualToString:@"FootView"];

            /* The tabs, and what each one's label says (its shortcut, and its status before it) */
            NSMutableArray *order = [NSMutableArray array];
            NSMutableArray *labels = [NSMutableArray array];
            for (NSWindow *tab in window.tabbedWindows ?: @[window]) {
                [order addObject:@(tab.windowNumber)];

                NSView *label = tab.tab.accessoryView;
                NSString *text = [label respondsToSelector:@selector(stringValue)]
                    ? [(id)label stringValue] : @"";
                [labels addObject:text ?: @""];
            }

            [windows addObject:@{
                @"tabs": @(MAX(window.tabbedWindows.count, 1)),
                @"panes": @(panes),
                @"order": order,
                @"labels": labels,
                @"selected": @((window.tabGroup.selectedWindow ?: window).windowNumber),
                @"badge": NSApp.dockTile.badgeLabel ?: @"",
            }];
        }

        write_json(@"windows", windows);
        return;
    }

    /* The menu with Fn+Control+X (SmokeFnMenu) */
    if ([action isEqualToString:@"fnMenu"]) {
        static SmokeFnMenu *delegate;
        delegate = [[SmokeFnMenu alloc] init];
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:@"Fn" action:nil keyEquivalent:@""];
        item.submenu = [[NSMenu alloc] initWithTitle:@"Fn"];
        item.submenu.delegate = delegate;
        [NSApp.windowsMenu addItem:item];
        return;
    }

    /*
     * The selected tab's window is the key window, as far as foot is told:
     * what AppKit says when it is. (For a test that runs while nobody is at
     * the Mac: with the screen locked, no window becomes key.)
     */
    if ([action isEqualToString:@"key"]) {
        for (NSWindow *window in NSApp.windows) {
            if (window != splits.window &&
                [NSStringFromClass([window.contentView class]) isEqualToString:@"FootSplitView"])
            {
                [NSNotificationCenter.defaultCenter
                    postNotificationName:NSWindowDidResignKeyNotification object:window];
            }
        }
        [NSNotificationCenter.defaultCenter
            postNotificationName:NSWindowDidBecomeKeyNotification object:splits.window];
        return;
    }

    if ([action isEqualToString:@"unkey"]) {
        for (NSWindow *window in NSApp.windows) {
            if ([NSStringFromClass([window.contentView class]) isEqualToString:@"FootSplitView"]) {
                [NSNotificationCenter.defaultCenter
                    postNotificationName:NSWindowDidResignKeyNotification object:window];
            }
        }
        return;
    }

    if ([action hasPrefix:@"keyWindow "]) {
        const NSInteger number = [action substringFromIndex:10].integerValue;
        NSWindow *target = nil;
        for (NSWindow *window in NSApp.windows) {
            if ([NSStringFromClass([window.contentView class]) isEqualToString:@"FootSplitView"]) {
                if (window.windowNumber == number)
                    target = window;
                else
                    [NSNotificationCenter.defaultCenter
                        postNotificationName:NSWindowDidResignKeyNotification object:window];
            }
        }
        if (target != nil) {
            [NSNotificationCenter.defaultCenter
                postNotificationName:NSWindowDidBecomeKeyNotification object:target];
        }
        return;
    }

    if ([action isEqualToString:@"connectionsInspect"] ||
        [action hasPrefix:@"connectionsInspect "])
    {
        NSString *query = [action hasPrefix:@"connectionsInspect "]
            ? [action substringFromIndex:19] : nil;
        NSWindow *panel = nil;
        for (NSWindow *w in NSApp.windows) {
            if ([w.title isEqualToString:@"Connections"] &&
                [NSStringFromClass([w.delegate class]) isEqualToString:@"FootConnections"])
            {
                panel = w;
                break;
            }
        }
        if (panel == nil) {
            [NSApp sendAction:@selector(showConnections:) to:nil from:nil];
            for (NSWindow *w in NSApp.windows) {
                if ([w.title isEqualToString:@"Connections"] &&
                    [NSStringFromClass([w.delegate class]) isEqualToString:@"FootConnections"])
                {
                    panel = w;
                    break;
                }
            }
        }
        if (panel == nil) {
            write_json(@"connections", @{@"error": @"no Connections panel"});
            return;
        }
        id delegate = panel.delegate;
        NSSearchField *search = [delegate valueForKey:@"search"];
        NSTableView *table = [delegate valueForKey:@"table"];
        if (query != nil && search != nil) {
            search.stringValue = query;
            [NSNotificationCenter.defaultCenter
                postNotificationName:NSControlTextDidChangeNotification object:search];
        }
        NSArray *servers = [delegate valueForKey:@"servers"] ?: @[];
        NSMutableArray *rows = [NSMutableArray array];
        NSTableColumn *col = table.tableColumns.count > 0 ? table.tableColumns[0] : nil;
        for (NSInteger i = 0; i < (NSInteger)servers.count; i++) {
            id s = servers[i];
            NSString *title = [s valueForKey:@"title"] ?: @"";
            NSString *address = [s valueForKey:@"address"] ?: @"";
            NSString *subtitle = @"";
            if (col != nil) {
                NSView *cell = [table.delegate tableView:table viewForTableColumn:col row:i];
                NSTextField *sub = [cell valueForKey:@"subtitle"];
                if (sub != nil && !sub.hidden)
                    subtitle = sub.stringValue ?: @"";
            }
            [rows addObject:@{@"title": title, @"address": address, @"subtitle": subtitle}];
        }
        write_json(@"connections", @{@"rows": rows});
        return;
    }

    /*
     * "drop WINDOW PATH...": files (one in a line) are dropped on the first
     * pane of the window with that number; "PNG": a picture that isn't a
     * file instead (a few bytes that say they're one)
     */
    if ([action hasPrefix:@"drop "]) {
        NSArray<NSString *> *lines = [[action substringFromIndex:5]
            componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
        NSArray<NSString *> *first = [lines[0] componentsSeparatedByString:@" "];
        const NSInteger number = first[0].integerValue;

        NSPasteboard *pasteboard = [NSPasteboard pasteboardWithUniqueName];
        [pasteboard clearContents];
        if (first.count > 1 && [first[1] isEqualToString:@"PNG"]) {
            static const char png[] = "\x89PNG, for a test";
            [pasteboard setData:[NSData dataWithBytes:png length:sizeof(png) - 1]
                        forType:NSPasteboardTypePNG];
        } else {
            /* By reference (file:///.file/id=...), as the Finder gives them */
            NSMutableArray<NSString *> *paths = [lines mutableCopy];
            paths[0] = [lines[0] substringFromIndex:first[0].length + 1];
            NSMutableArray<NSURL *> *urls = [NSMutableArray array];
            for (NSString *path in paths) {
                NSURL *url = [NSURL fileURLWithPath:path];
                NSURL *reference = url.fileReferenceURL;
                [urls addObject:reference != nil ? reference : url];
            }
            [pasteboard writeObjects:urls];
        }

        SmokeDrop *drop = [[SmokeDrop alloc] init];
        drop.draggingPasteboard = pasteboard;
        for (NSWindow *window in NSApp.windows) {
            if (window.windowNumber != number)
                continue;
            for (NSView *view in window.contentView.subviews) {
                if ([NSStringFromClass([view class]) isEqualToString:@"FootView"]) {
                    [(id<NSDraggingDestination>)view performDragOperation:(id<NSDraggingInfo>)drop];
                    break;
                }
            }
        }
        [pasteboard releaseGlobally];
        return;
    }

    if ([action hasPrefix:@"sheet"]) {
        sheet(splits.window, action);
        return;
    }

    if ([action hasPrefix:@"modal"]) {
        modal(action);
        return;
    }

    if ([action hasPrefix:@"menu "]) {
        for (NSMenuItem *item in shown_menu.itemArray) {
            if ([item.title isEqualToString:[action substringFromIndex:5]]) {
                [NSApp sendAction:item.action to:item.target from:item];
                return;
            }
        }
        fprintf(stderr, "smoke-driver: %s: no such item\n", action.UTF8String);
        return;
    }

    if ([action hasPrefix:@"selectRange "]) {
        NSArray<NSString *> *parts = [[action substringFromIndex:12] componentsSeparatedByString:@" "];
        if (parts.count == 2) {
            const NSUInteger loc = (NSUInteger)MAX(0, parts[0].integerValue);
            const NSUInteger len = (NSUInteger)MAX(1, parts[1].integerValue);
            for (NSView *view in splits.subviews) {
                if ([NSStringFromClass([view class]) isEqualToString:@"FootView"]) {
                    NSString *val = [view accessibilityValue] ?: @"";
                    if (loc + len <= val.length) {
                        const NSRect s0 = [view accessibilityFrameForRange:NSMakeRange(loc, 1)];
                        const NSRect s1 = [view accessibilityFrameForRange:NSMakeRange(loc + len - 1, 1)];
                        if (!NSIsEmptyRect(s0) && !NSIsEmptyRect(s1)) {
                            const NSRect r0 = [view convertRect:[view.window convertRectFromScreen:s0]
                                                       fromView:nil];
                            const NSRect r1 = [view convertRect:[view.window convertRectFromScreen:s1]
                                                       fromView:nil];
                            const NSPoint from = NSMakePoint(NSMidX(r0), NSMidY(r0));
                            const NSPoint to = NSMakePoint(NSMidX(r1), NSMidY(r1));
                            [view mouseDown:mouse_event(view, NSEventTypeLeftMouseDown, from)];
                            [view mouseDragged:mouse_event(view, NSEventTypeLeftMouseDragged, to)];
                            [view mouseUp:mouse_event(view, NSEventTypeLeftMouseUp, to)];
                        }
                    }
                    break;
                }
            }
        }
        return;
    }

    if ([action isEqualToString:@"dragSelection"]) {
        for (NSView *view in splits.subviews) {
            if ([NSStringFromClass([view class]) isEqualToString:@"FootView"]) {
                drag_selection(view);
                break;
            }
        }
        return;
    }

    const BOOL command = [action hasPrefix:@"commandClick "];
    if (command || [action hasPrefix:@"optionClick "]) {
        const int percent = [action componentsSeparatedByString:@" "].lastObject.intValue;
        for (NSView *view in splits.subviews) {
            if ([NSStringFromClass([view class]) isEqualToString:@"FootView"]) {
                click(view, percent,
                      command ? NSEventModifierFlagCommand : NSEventModifierFlagOption);
                break;
            }
        }
        return;
    }

    if ([action isEqualToString:@"paletteEditTest"]) {
        palette_edit_test();
        return;
    }

    if ([action isEqualToString:@"themePickerTest"]) {
        theme_picker_test(splits);
        return;
    }

    if ([action isEqualToString:@"onboardingTest"]) {
        @try {
            onboarding_test();
        } @catch (NSException *e) {
            write_json(@"onboarding_test", @{
                @"error": [NSString stringWithFormat:@"exception %@: %@",
                           e.name ?: @"", e.reason ?: @""],
            });
        }
        return;
    }

    if ([action hasPrefix:@"palette "]) {
        palette([action substringFromIndex:8], YES);
        return;
    }

    if ([action hasPrefix:@"paletteType "]) {
        palette([action substringFromIndex:12], NO);
        return;
    }

    if ([action isEqualToString:@"tabIcons"]) {
        NSMutableArray *list = [NSMutableArray array];
        for (NSWindow *w in NSApp.windows) {
            if (![NSStringFromClass([w class]) isEqualToString:@"FootWindow"])
                continue;
            NSNumber *kind = [w respondsToSelector:NSSelectorFromString(@"programIcon")]
                ? ([w valueForKey:@"programIcon"] ?: @0) : @0;
            NSAttributedString *attr = w.tab.attributedTitle;
            BOOL hasAtt = NO;
            if (attr != nil && attr.length > 0) {
                id att = [attr attribute:NSAttachmentAttributeName atIndex:0 effectiveRange:NULL];
                hasAtt = [att isKindOfClass:[NSTextAttachment class]] &&
                    ((NSTextAttachment *)att).image != nil;
            }
            [list addObject:@{
                @"title": w.title ?: @"",
                @"iconKind": kind,
                @"hasAttachment": @(hasAtt),
            }];
        }
        write_json(@"tab_icons", list);
        return;
    }

    if ([action isEqualToString:@"switcherButton"]) {
        switcher_button(splits.window);
        return;
    }

    if ([action isEqualToString:@"titlebarFullScreen"]) {
        titlebar_fullscreen(splits.window);
        return;
    }

    if ([action isEqualToString:@"switcherOpen"]) {
        write_json(@"switcher_open", @{@"open": @(visible_switcher_panel() != nil)});
        return;
    }

    if ([action isEqualToString:@"switcherInspect"]) {
        switcher_inspect(@"");
        return;
    }

    if ([action hasPrefix:@"switcherInspect "]) {
        switcher_inspect([action substringFromIndex:16]);
        return;
    }

    if ([action hasPrefix:@"switcherMove "]) {
        switcher_move([action substringFromIndex:13].integerValue);
        return;
    }

    if ([action hasPrefix:@"switcherKey "]) {
        switcher_key([action substringFromIndex:12].integerValue);
        return;
    }

    if ([action isEqualToString:@"switcher"]) {
        switcher(@"");
        return;
    }

    if ([action hasPrefix:@"switcher "]) {
        switcher([action substringFromIndex:9]);
        return;
    }

    const BOOL in_menus = [action hasPrefix:@"pressInMenus "];
    if (in_menus || [action hasPrefix:@"press "]) {
        NSView *pane = nil;
        for (NSView *view in splits.subviews) {
            if (!in_menus && pane == nil &&
                [NSStringFromClass([view class]) isEqualToString:@"FootView"])
            {
                pane = view;
            }
        }
        press([action substringFromIndex:in_menus ? 13 : 6], pane);
        return;
    }

    /* The window's, its first pane's, or the application's (e.g. terminate:, Cmd+Q) */
    const SEL selector = NSSelectorFromString(action);
    NSView *pane = nil;
    for (NSView *view in splits.subviews) {
        if ([NSStringFromClass([view class]) isEqualToString:@"FootView"]) {
            pane = view;
            break;
        }
    }

    if (![splits tryToPerform:selector with:nil] && ![pane tryToPerform:selector with:nil] &&
        ![NSApp tryToPerform:selector with:nil])
    {
        fprintf(stderr, "smoke-driver: %s: not performed\n", action.UTF8String);
    }
}

__attribute__((constructor))
static void
init(void)
{
    /* Not for foot's children */
    unsetenv("DYLD_INSERT_LIBRARIES");

    const char *dir = getenv("SHOE_SMOKE_DIR");
    if (dir == NULL)
        return;

    action_path = [@(dir) stringByAppendingPathComponent:@"action"];

    /* A menu that pops up: its items, for the test to choose from */
    Method pop_up = class_getInstanceMethod(
        [NSMenu class], @selector(popUpMenuPositioningItem:atLocation:inView:));
    method_setImplementation(pop_up, imp_implementationWithBlock(
        ^BOOL(NSMenu *menu, NSMenuItem *item, NSPoint at, NSView *view) {
            NSMutableArray<NSString *> *titles = [NSMutableArray array];
            for (NSMenuItem *each in menu.itemArray) {
                if (!each.separatorItem && !each.hidden)
                    [titles addObject:each.title];
            }
            shown_menu = menu;
            write_json(@"menu", titles);
            return NO;
        }));

    dispatch_async(dispatch_get_main_queue(), ^{
        NSTimer *timer = [NSTimer timerWithTimeInterval:.05 repeats:YES block:^(NSTimer *t) {
            poll_action();
        }];
        [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    });
}
