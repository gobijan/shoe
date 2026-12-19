#import "app.h"
#import "picker.h"

#include <ctype.h>

/*
 * View > Command Palette (Cmd+Shift+P, as Ghostty's and Sublime Text's):
 * what the menus have, found by typing. That's the other machines too
 * (Shell > New Window on, New Tab on), the color themes (View > Theme),
 * the settings (foot > Settings) and the windows (Window): nothing is
 * listed here, so what the menus get, the palette has. What has a
 * check mark in the menus has one here. The settings come last: the
 * list starts with the commands.
 *
 * A command is its menu item, with the target it has while the
 * terminal's window is still key (the palette's panel is, while it's
 * open).
 */

#define WIDTH 480
#define MIN_WIDTH 280
#define MAX_ROWS 12

@implementation FootCommand
@end

/* Distinct panel class name kept for smoke-driver.m and capture-driver.m */
@interface FootPalettePanel : FootPickerPanel
@end

@implementation FootPalettePanel
@end

NSString *
palette_shortcut(NSMenuItem *item)
{
    NSString *key = item.keyEquivalent;
    if (key.length == 0)
        return @"";

    NSEventModifierFlags mods = item.keyEquivalentModifierMask;
    const unichar c = [key characterAtIndex:0];
    if (c < 0x80 && isupper(c))
        mods |= NSEventModifierFlagShift;

    NSString *name;
    switch (c) {
    case '\r': name = @"↩"; break;
    case '\t': name = @"⇥"; break;
    case ' ': name = @"Space"; break;
    case 0x1b: name = @"⎋"; break;
    case '\b': case 0x7f: name = @"⌫"; break;
    case NSUpArrowFunctionKey: name = @"↑"; break;
    case NSDownArrowFunctionKey: name = @"↓"; break;
    case NSLeftArrowFunctionKey: name = @"←"; break;
    case NSRightArrowFunctionKey: name = @"→"; break;
    default:
        name = c >= NSF1FunctionKey && c <= NSF35FunctionKey
            ? [NSString stringWithFormat:@"F%d", c - NSF1FunctionKey + 1]
            : key.uppercaseString;
        break;
    }

    return [NSString stringWithFormat:@"%@%@%@%@%@",
            mods & NSEventModifierFlagControl ? @"⌃" : @"",
            mods & NSEventModifierFlagOption ? @"⌥" : @"",
            mods & NSEventModifierFlagShift ? @"⇧" : @"",
            mods & NSEventModifierFlagCommand ? @"⌘" : @"", name];
}

NSString *
palette_title(NSMenuItem *item)
{
    /* The submenus it's in, from the menu bar's menu down: as collect() goes */
    NSMutableArray<NSMenuItem *> *parents = [NSMutableArray array];
    for (NSMenu *menu = item.menu;
         menu.supermenu != nil && menu.supermenu != NSApp.mainMenu;
         menu = menu.supermenu)
    {
        const NSInteger index = [menu.supermenu indexOfItemWithSubmenu:menu];
        if (index < 0)
            break;
        [parents insertObject:[menu.supermenu itemAtIndex:index] atIndex:0];
    }

    NSString *prefix = nil;
    BOOL path = NO;
    for (NSMenuItem *parent in parents) {
        prefix = prefix == nil ? parent.title
            : path ? [NSString stringWithFormat:@"%@: %@", prefix, parent.title] : prefix;
        path = path || parent.tag == MENU_TAG_PATH || parent.tag == MENU_TAG_TITLES;
    }

    return prefix != nil && ![item.title hasPrefix:prefix]
        ? [NSString stringWithFormat:@"%@: %@", prefix, item.title] : item.title;
}

/*
 * The menu's items that can be chosen now, and its submenus'. Those of
 * a submenu have its title first (e.g. "New Window on: This Mac");
 * 'prefix' is the outermost one's (nil: 'menu' is one of the menu
 * bar's). With 'path',
 * the submenus' in between as well (MENU_TAG_PATH, whose go to 'last',
 * and MENU_TAG_TITLES).
 */
/*
 * As NSApp's targetForAction:to:from: finds it, in 'first's responder
 * chain instead of the key window's: and whether it can be chosen there
 */
static id
target_from(NSResponder *first, NSMenuItem *item)
{
    id target = item.target;

    if (target == nil) {
        for (NSResponder *r = first; r != nil && target == nil; r = r.nextResponder) {
            if ([r respondsToSelector:item.action])
                target = r;
        }

        NSWindow *window = [first isKindOfClass:NSView.class] ? ((NSView *)first).window : nil;
        const id candidates[] = {window.delegate, NSApp, NSApp.delegate};
        for (size_t i = 0; i < sizeof(candidates) / sizeof(candidates[0]); i++) {
            if (target == nil && [candidates[i] respondsToSelector:item.action])
                target = candidates[i];
        }
    }

    if (target == nil || ![target respondsToSelector:item.action])
        return nil;

    if ([target respondsToSelector:@selector(validateMenuItem:)])
        return [target validateMenuItem:item] ? target : nil;
    if ([target respondsToSelector:@selector(validateUserInterfaceItem:)])
        return [target validateUserInterfaceItem:item] ? target : nil;
    return target;
}

/*
 * 'first': the terminal's view (foot @, control.m); nil: the key
 * window's. 'all': those that can't be chosen now too (without a target)
 */
static void
collect(NSMenu *menu, NSString *prefix, BOOL path, NSResponder *first, BOOL all,
        NSMutableArray<FootCommand *> *commands, NSMutableArray<FootCommand *> *last)
{
    /* Some are filled when they're opened */
    id<NSMenuDelegate> delegate = menu.delegate;
    if ([delegate respondsToSelector:@selector(menuNeedsUpdate:)])
        [delegate menuNeedsUpdate:menu];
    [menu update];

    /* (Their keys, if foot.ini has some: they're new items each time) */
    shortcuts_menu_filled(menu);

    for (NSMenuItem *item in menu.itemArray) {
        if (item.separatorItem || item.hidden || item.alternate)
            continue;

        if (item.submenu != nil) {
            if (item.submenu != NSApp.servicesMenu) {
                NSString *title = prefix == nil ? item.title
                    : path ? [NSString stringWithFormat:@"%@: %@", prefix, item.title] : prefix;
                const BOOL tagged = item.tag == MENU_TAG_PATH;
                collect(item.submenu, title, path || tagged || item.tag == MENU_TAG_TITLES, first,
                        all, tagged ? last : commands, last);
            }
            continue;
        }

        if (item.action == NULL || (!all && item.action == @selector(showCommandPalette:)))
            continue;

        /* (The menu enables its items for the key window) */
        id target;
        if (all)
            target = nil;
        else if (first != nil)
            target = target_from(first, item);
        else
            target = item.enabled ? [NSApp targetForAction:item.action to:item.target from:item] : nil;
        if (target == nil && !all)
            continue;

        FootCommand *command = [[FootCommand alloc] init];
        command.title = prefix != nil && ![item.title hasPrefix:prefix]
            ? [NSString stringWithFormat:@"%@: %@", prefix, item.title] : item.title;
        command.shortcut = palette_shortcut(item);
        command.checked = item.state == NSControlStateValueOn;
        command.item = item;
        command.target = target;
        [commands addObject:command];
    }
}

static NSTableCellView *
cell_view(NSTableView *table, NSString *identifier, NSTextAlignment alignment)
{
    NSTableCellView *cell = [table makeViewWithIdentifier:identifier owner:nil];
    if (cell != nil)
        return cell;

    cell = [[NSTableCellView alloc] init];
    cell.identifier = identifier;

    const BOOL right = (alignment == NSTextAlignmentRight);
    NSTextField *label = [NSTextField labelWithString:@""];
    label.alignment = alignment;
    label.font = right
        ? [NSFont monospacedDigitSystemFontOfSize:11.5 weight:NSFontWeightRegular]
        : [NSFont systemFontOfSize:13 weight:NSFontWeightRegular];
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [cell addSubview:label];
    cell.textField = label;

    [NSLayoutConstraint activateConstraints:@[
        [label.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:right ? 4 : 18],
        [label.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:right ? -18 : -8],
        [label.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
    ]];
    return cell;
}

static NSArray<FootCommand *> *
commands_of(NSResponder *first, BOOL all)
{
    NSMutableArray<FootCommand *> *commands = [NSMutableArray array];
    NSMutableArray<FootCommand *> *last = [NSMutableArray array];

    app_menus_for(first);
    for (NSMenuItem *item in NSApp.mainMenu.itemArray) {
        if (item.submenu != nil)
            collect(item.submenu, nil, NO, first, all, commands, last);
    }
    app_menus_for(nil);

    /* The settings: many, and below what one does more often */
    [commands addObjectsFromArray:last];
    return commands;
}

NSArray<FootCommand *> *
palette_commands(NSResponder *first)
{
    return commands_of(first, NO);
}

bool
palette_run_item(NSResponder *first, NSMenuItem *item)
{
    id target = first != nil ? target_from(first, item)
        : item.enabled ? [NSApp targetForAction:item.action to:item.target from:item] : nil;
    if (target == nil)
        return false;

    [NSApp sendAction:item.action to:target from:item];
    return true;
}

void
palette_run(FootCommand *command)
{
    /* The item's menu may be filled anew meanwhile: the item itself is the sender */
    [NSApp sendAction:command.item.action to:command.target from:command.item];
}

@interface FootThemeEntry : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *kindLabel;
@property (nonatomic, copy) NSString *searchKind;
@property (nonatomic) NSColor *bg;
@property (nonatomic) NSColor *fg;
@property (nonatomic) NSColor *accent1;
@property (nonatomic) NSColor *accent2;
@end

@implementation FootThemeEntry
@end

static NSColor *
theme_color_from_hex(NSString *hex, NSColor *fallback)
{
    if (hex.length != 6)
        return fallback;
    unsigned int rgb = 0;
    NSScanner *scanner = [NSScanner scannerWithString:hex];
    if (![scanner scanHexInt:&rgb])
        return fallback;
    return [NSColor colorWithSRGBRed:((rgb >> 16) & 0xff) / 255.0
                               green:((rgb >> 8) & 0xff) / 255.0
                                blue:(rgb & 0xff) / 255.0
                               alpha:1.0];
}

static BOOL
theme_color_is_light(NSColor *color)
{
    NSColor *srgb = [color colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    if (srgb == nil)
        return NO;
    return (0.299 * srgb.redComponent + 0.587 * srgb.greenComponent +
            0.114 * srgb.blueComponent) > 0.5;
}

@interface FootThemeSwatchPill : NSView
@property (nonatomic) NSColor *bg;
@property (nonatomic) NSArray<NSColor *> *dots;
@end

@implementation FootThemeSwatchPill

- (instancetype)initWithFrame:(NSRect)frame
{
    self = [super initWithFrame:frame];
    if (self == nil)
        return nil;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [self.widthAnchor constraintEqualToConstant:32.0],
        [self.heightAnchor constraintEqualToConstant:16.0],
    ]];
    return self;
}

- (void)setBg:(NSColor *)bg
{
    _bg = bg;
    self.needsDisplay = YES;
}

- (void)setDots:(NSArray<NSColor *> *)dots
{
    _dots = dots;
    self.needsDisplay = YES;
}

- (void)drawRect:(NSRect)dirtyRect
{
    (void)dirtyRect;
    NSRect bounds = NSInsetRect(self.bounds, 0.25, 0.25);
    NSBezierPath *pill = [NSBezierPath bezierPathWithRoundedRect:bounds xRadius:5.0 yRadius:5.0];
    NSColor *bg = self.bg != nil ? self.bg : NSColor.blackColor;
    [bg setFill];
    [pill fill];

    NSColor *rim = theme_color_is_light(bg)
        ? [NSColor.blackColor colorWithAlphaComponent:0.18]
        : [NSColor.whiteColor colorWithAlphaComponent:0.18];
    [rim setStroke];
    pill.lineWidth = 0.5;
    [pill stroke];

    const CGFloat dotSize = 4.0;
    const CGFloat gap = 2.5;
    const NSUInteger count = MIN(self.dots.count, (NSUInteger)3);
    if (count == 0)
        return;
    const CGFloat totalW = count * dotSize + (count - 1) * gap;
    CGFloat x = round((NSWidth(self.bounds) - totalW) * 0.5);
    const CGFloat y = round((NSHeight(self.bounds) - dotSize) * 0.5);

    for (NSUInteger i = 0; i < count; i++) {
        NSBezierPath *dot = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(x, y, dotSize, dotSize)];
        [self.dots[i] setFill];
        [dot fill];
        x += dotSize + gap;
    }
}

@end

@interface FootThemeRowCell : NSTableCellView
@property (nonatomic) FootThemeSwatchPill *swatch;
@property (nonatomic) NSTextField *check;
@end

@implementation FootThemeRowCell
@end

static int
theme_match_score(FootThemeEntry *entry, NSString *typed)
{
    if (typed.length == 0)
        return 1;

    const NSStringCompareOptions opts = NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch;
    NSCharacterSet *space = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    NSArray<NSString *> *words = [typed componentsSeparatedByCharactersInSet:space];

    BOOL allInName = YES;
    for (NSString *word in words) {
        if (word.length == 0)
            continue;
        const BOOL inName = [entry.name rangeOfString:word options:opts].location != NSNotFound;
        if (!inName) {
            if ([entry.searchKind rangeOfString:word options:opts].location == NSNotFound)
                return 0;
            allInName = NO;
        }
    }

    if ([entry.name rangeOfString:typed options:opts | NSAnchoredSearch].location == 0)
        return 400;
    const NSRange sub = [entry.name rangeOfString:typed options:opts];
    if (sub.location != NSNotFound)
        return 300 - (int)MIN(sub.location, 100);
    return allInName ? 200 : 150;
}

@interface FootPalette : NSObject <FootPickerDelegate>
@property (nonatomic) FootPicker *picker;
@property (nonatomic) NSArray<FootCommand *> *commands;
@property (nonatomic) NSArray<FootCommand *> *shown;    /* Those matching what's typed */

/* A command is chosen for something else than running it: all there are; and what the field says */
@property (nonatomic, copy) void (^pick)(FootCommand *command);
@property (nonatomic, copy) NSString *prompt;

/* Theme sub-list mode with live in-memory preview */
@property (nonatomic) BOOL themeMode;
@property (nonatomic) NSArray<FootThemeEntry *> *themeEntries;
@property (nonatomic) NSArray<FootThemeEntry *> *shownThemes;
@property (nonatomic, copy) NSSet<NSString *> *savedThemeNames;
@property (nonatomic, copy) NSString *savedThemeName;
@property (nonatomic, copy) NSString *previewedThemeName;
@property (nonatomic) BOOL previewModified;
@property (nonatomic) BOOL suppressInitialPreview;
@property (nonatomic) BOOL themeCommitted;
@end

@implementation FootPalette

- (instancetype)init
{
    self = [super init];
    if (self == nil)
        return nil;

    _picker = [[FootPicker alloc] initWithDelegate:self
                                        panelClass:[FootPalettePanel class]
                                             width:WIDTH
                                          minWidth:MIN_WIDTH
                                           maxRows:MAX_ROWS];
    _picker.accessibilityTitle = @"Command Palette";
    _picker.fieldAccessibilityLabel = @"Filter commands";
    _picker.placeholderString = @"Search commands…";
    return self;
}

- (void)picker:(FootPicker *)picker configureTable:(NSTableView *)table
{
    NSTableColumn *title = [[NSTableColumn alloc] initWithIdentifier:@"title"];
    title.resizingMask = NSTableColumnAutoresizingMask;
    [table addTableColumn:title];

    NSTableColumn *keys = [[NSTableColumn alloc] initWithIdentifier:@"shortcut"];
    keys.width = keys.minWidth = keys.maxWidth = 96;
    keys.resizingMask = NSTableColumnNoResizing;
    [table addTableColumn:keys];

    table.rowHeight = 30;
    table.intercellSpacing = NSZeroSize;
    table.columnAutoresizingStyle = NSTableViewFirstColumnOnlyAutoresizingStyle;
    table.accessibilityLabel = self.themeMode ? @"Themes" : @"Commands";
}

- (NSArray<FootThemeEntry *> *)loadThemeEntries
{
    if (_themeEntries != nil)
        return _themeEntries;

    NSMutableArray<FootThemeEntry *> *list = [NSMutableArray array];
    for (NSString *name in themes_all_names()) {
        NSDictionary<NSString *, NSString *> *colors = themes_read_colors(name);
        if (colors == nil)
            continue;

        const BOOL hasDark = [colors[@"_dark"] isEqualToString:@"1"];
        const BOOL hasLight = [colors[@"_light"] isEqualToString:@"1"];

        FootThemeEntry *entry = [[FootThemeEntry alloc] init];
        entry.name = name;
        if (hasDark && hasLight) {
            entry.kindLabel = @"Auto";
            entry.searchKind = @"auto both dark light";
        } else if (hasDark) {
            entry.kindLabel = @"Dark";
            entry.searchKind = @"dark";
        } else {
            entry.kindLabel = @"Light";
            entry.searchKind = @"light";
        }

        entry.bg = theme_color_from_hex(colors[@"background"], NSColor.blackColor);
        entry.fg = theme_color_from_hex(colors[@"foreground"], NSColor.whiteColor);
        entry.accent1 = theme_color_from_hex(colors[@"regular1"], entry.fg);
        entry.accent2 = theme_color_from_hex(
            colors[@"regular4"] != nil ? colors[@"regular4"] : colors[@"regular5"],
            entry.fg);
        [list addObject:entry];
    }

    _themeEntries = list;
    return _themeEntries;
}

- (void)enterThemeModeInPlace:(BOOL)inPlace overWindow:(NSWindow *)window
{
    NSArray<FootThemeEntry *> *entries = [self loadThemeEntries];
    themes_preview_begin();
    self.savedThemeNames = themes_selected_names();
    self.savedThemeName = themes_current_name();
    self.previewedThemeName = self.savedThemeName;
    self.previewModified = NO;
    self.suppressInitialPreview = (self.savedThemeName == nil);
    self.themeCommitted = NO;
    self.shownThemes = entries;
    self.themeMode = YES;

    self.picker.accessibilityTitle = @"Select Theme";
    self.picker.fieldAccessibilityLabel = @"Filter themes";
    self.picker.placeholderString = @"Select theme…";

    if (inPlace) {
        self.picker.table.accessibilityLabel = @"Themes";
        [self.picker clearQuery];
        [self picker:self.picker queryDidChange:@""];
        [self.picker scheduleAnnouncement];
    } else {
        [self.picker openOverWindow:window];
        self.picker.table.accessibilityLabel = @"Themes";
    }
}

/*
 * Those with all the words typed, in the menus' order; first those
 * starting with what's typed.
 */
- (void)picker:(FootPicker *)picker queryDidChange:(NSString *)typed
{
    if (self.themeMode) {
        NSArray<FootThemeEntry *> *all = [self loadThemeEntries];

        NSMutableArray<FootThemeEntry *> *matches = [NSMutableArray array];
        NSMutableArray<NSNumber *> *scores = [NSMutableArray array];
        for (FootThemeEntry *entry in all) {
            const int s = theme_match_score(entry, typed);
            if (s > 0) {
                [matches addObject:entry];
                [scores addObject:@(s)];
            }
        }

        if (typed.length > 0) {
            NSMutableArray<NSNumber *> *order = [NSMutableArray arrayWithCapacity:matches.count];
            for (NSUInteger i = 0; i < matches.count; i++)
                [order addObject:@(i)];
            [order sortUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
                const int sa = scores[a.unsignedIntegerValue].intValue;
                const int sb = scores[b.unsignedIntegerValue].intValue;
                if (sa != sb)
                    return sa > sb ? NSOrderedAscending : NSOrderedDescending;
                return a.unsignedIntegerValue < b.unsignedIntegerValue
                    ? NSOrderedAscending : NSOrderedDescending;
            }];
            NSMutableArray<FootThemeEntry *> *sorted = [NSMutableArray arrayWithCapacity:order.count];
            for (NSNumber *idx in order)
                [sorted addObject:matches[idx.unsignedIntegerValue]];
            self.shownThemes = sorted;
        } else {
            self.shownThemes = matches;
        }

        NSInteger target = 0;
        if (typed.length == 0 && self.savedThemeName != nil) {
            for (NSUInteger i = 0; i < self.shownThemes.count; i++) {
                if ([self.shownThemes[i].name isEqualToString:self.savedThemeName]) {
                    target = (NSInteger)i;
                    break;
                }
            }
        }

        [picker reloadSelectingRow:self.shownThemes.count > 0 ? target : -1];
        return;
    }

    const NSStringCompareOptions options = NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch;
    NSCharacterSet *space = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    NSArray<NSString *> *words = [typed componentsSeparatedByCharactersInSet:space];

    NSMutableArray<FootCommand *> *first = [NSMutableArray array];
    NSMutableArray<FootCommand *> *others = [NSMutableArray array];

    for (FootCommand *command in self.commands) {
        BOOL matches = YES;
        for (NSString *word in words) {
            if (word.length > 0 &&
                [command.title rangeOfString:word options:options].location == NSNotFound)
            {
                matches = NO;
                break;
            }
        }
        if (!matches)
            continue;

        const BOOL starts = typed.length > 0 &&
            [command.title rangeOfString:typed options:options | NSAnchoredSearch].location == 0;
        [(starts ? first : others) addObject:command];
    }

    [first addObjectsFromArray:others];
    self.shown = first;
    [picker reloadSelectingRow:first.count > 0 ? 0 : -1];
}

- (NSString *)picker:(FootPicker *)picker announcementWithCount:(BOOL)withCount
{
    if (self.themeMode) {
        const NSInteger row = picker.table.selectedRow;
        NSString *name = nil;
        if (row >= 0 && (NSUInteger)row < self.shownThemes.count) {
            FootThemeEntry *entry = self.shownThemes[(NSUInteger)row];
            name = [self.savedThemeNames containsObject:entry.name]
                ? [NSString stringWithFormat:@"%@, %@, checked", entry.name, entry.kindLabel]
                : [NSString stringWithFormat:@"%@, %@", entry.name, entry.kindLabel];
        }
        if (withCount) {
            if (self.shownThemes.count == 0)
                return @"No matching themes";
            NSString *countStr = self.shownThemes.count == 1 ? @"1 theme"
                : [NSString stringWithFormat:@"%lu themes", (unsigned long)self.shownThemes.count];
            return name != nil ? [NSString stringWithFormat:@"%@, %@", countStr, name] : countStr;
        }
        return name;
    }

    const NSUInteger count = self.shown.count;
    if (count == 0)
        return @"No matching commands";

    const NSInteger row = picker.table.selectedRow;
    if (row < 0 || (NSUInteger)row >= count)
        return nil;

    FootCommand *cmd = self.shown[(NSUInteger)row];
    NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithObject:cmd.title];
    if (cmd.shortcut.length > 0)
        [parts addObject:cmd.shortcut];
    else if (cmd.checked)
        [parts addObject:@"checked"];
    if (withCount) {
        [parts addObject:[NSString stringWithFormat:@"%lu %@",
                          (unsigned long)count, count == 1 ? @"match" : @"matches"]];
    }
    return [parts componentsJoinedByString:@", "];
}

- (void)show
{
    /* Close any other open picker before reading the key window's menu items */
    picker_close_active();

    self.themeMode = NO;
    NSWindow *window = NSApp.keyWindow != nil ? NSApp.keyWindow : NSApp.mainWindow;
    self.commands = commands_of(nil, self.pick != nil);

    NSString *prompt = self.pick != nil && self.prompt.length > 0 ? self.prompt : nil;
    self.picker.accessibilityTitle = prompt != nil ? prompt : @"Command Palette";
    self.picker.fieldAccessibilityLabel = prompt != nil ? prompt : @"Filter commands";
    self.picker.placeholderString = prompt != nil
        ? prompt : @"Search commands…";

    [self.picker openOverWindow:window];
    self.picker.table.accessibilityLabel = @"Commands";
}

- (void)close
{
    [self.picker close];
}

- (void)pickerDidClose:(FootPicker *)picker
{
    (void)picker;
    if (self.themeMode && !self.themeCommitted)
        themes_preview_cancel();
    self.themeMode = NO;
    self.themeCommitted = NO;
    self.savedThemeNames = nil;
    self.savedThemeName = nil;
    self.previewedThemeName = nil;
    self.previewModified = NO;
    self.suppressInitialPreview = NO;
    self.shownThemes = nil;
    self.pick = nil;
    self.commands = self.shown = nil;
}

- (void)picker:(FootPicker *)picker selectionDidChange:(NSInteger)row
{
    (void)picker;
    if (!self.themeMode)
        return;

    if (self.suppressInitialPreview) {
        self.suppressInitialPreview = NO;
        return;
    }

    if (row < 0 || (NSUInteger)row >= self.shownThemes.count) {
        if (self.previewModified) {
            themes_preview_restore();
            self.previewModified = NO;
        }
        self.previewedThemeName = nil;
        return;
    }

    FootThemeEntry *entry = self.shownThemes[(NSUInteger)row];
    if ([entry.name isEqualToString:self.previewedThemeName])
        return;

    self.previewedThemeName = entry.name;
    if (self.savedThemeName != nil && [entry.name isEqualToString:self.savedThemeName]) {
        if (self.previewModified) {
            themes_preview_restore();
            self.previewModified = NO;
        }
        return;
    }

    themes_preview_apply(entry.name);
    self.previewModified = YES;
}

- (void)picker:(FootPicker *)picker didConfirmRow:(NSInteger)row
{
    if (self.themeMode) {
        if (row < 0 || (NSUInteger)row >= self.shownThemes.count)
            return;
        NSString *name = self.shownThemes[(NSUInteger)row].name;
        if (themes_apply_name(name)) {
            self.themeCommitted = YES;
            themes_preview_discard();
        }
        [picker close];
        return;
    }

    if (row < 0 || (NSUInteger)row >= self.shown.count)
        return;

    FootCommand *command = self.shown[(NSUInteger)row];
    if (self.pick == nil && command.item.action == @selector(showThemePicker:)) {
        [self enterThemeModeInPlace:YES overWindow:nil];
        return;
    }

    void (^pick)(FootCommand *) = self.pick;
    [picker close];

    if (pick != nil)
        pick(command);
    else
        palette_run(command);
}

- (NSInteger)numberOfRowsInPicker:(FootPicker *)picker
{
    (void)picker;
    return self.themeMode ? (NSInteger)self.shownThemes.count : (NSInteger)self.shown.count;
}

- (NSView *)picker:(FootPicker *)picker
viewForTableColumn:(NSTableColumn *)column
               row:(NSInteger)row
{
    if (self.themeMode) {
        FootThemeEntry *entry = self.shownThemes[(NSUInteger)row];
        if ([column.identifier isEqualToString:@"shortcut"]) {
            NSTableCellView *cell = cell_view(picker.table, @"shortcut", NSTextAlignmentRight);
            cell.textField.stringValue = entry.kindLabel;
            cell.textField.textColor = NSColor.secondaryLabelColor;
            return cell;
        }

        FootThemeRowCell *cell = [picker.table makeViewWithIdentifier:@"theme" owner:nil];
        if (cell == nil) {
            cell = [[FootThemeRowCell alloc] init];
            cell.identifier = @"theme";

            FootThemeSwatchPill *pill = [[FootThemeSwatchPill alloc] initWithFrame:NSZeroRect];
            [cell addSubview:pill];
            cell.swatch = pill;

            NSTextField *label = [NSTextField labelWithString:@""];
            label.font = [NSFont systemFontOfSize:13 weight:NSFontWeightRegular];
            label.lineBreakMode = NSLineBreakByTruncatingTail;
            label.translatesAutoresizingMaskIntoConstraints = NO;
            [cell addSubview:label];
            cell.textField = label;

            NSTextField *check = [NSTextField labelWithString:@"✓"];
            check.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
            check.textColor = NSColor.secondaryLabelColor;
            check.translatesAutoresizingMaskIntoConstraints = NO;
            [cell addSubview:check];
            cell.check = check;

            [NSLayoutConstraint activateConstraints:@[
                [pill.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:18.0],
                [pill.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],

                [label.leadingAnchor constraintEqualToAnchor:pill.trailingAnchor constant:10.0],
                [label.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
                [label.trailingAnchor constraintLessThanOrEqualToAnchor:check.leadingAnchor constant:-6.0],

                [check.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-4.0],
                [check.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
            ]];
            [check setContentHuggingPriority:NSLayoutPriorityRequired
                              forOrientation:NSLayoutConstraintOrientationHorizontal];
        }

        cell.swatch.bg = entry.bg;
        cell.swatch.dots = @[entry.fg, entry.accent1, entry.accent2];
        cell.textField.stringValue = entry.name;
        cell.check.hidden = ![self.savedThemeNames containsObject:entry.name];
        return cell;
    }

    FootCommand *command = self.shown[(NSUInteger)row];

    if ([column.identifier isEqualToString:@"title"]) {
        NSTableCellView *cell = cell_view(picker.table, @"title", NSTextAlignmentNatural);
        cell.textField.stringValue = command.title;
        return cell;
    }

    NSTableCellView *cell = cell_view(picker.table, @"shortcut", NSTextAlignmentRight);
    cell.textField.stringValue = command.shortcut.length == 0 && command.checked
        ? @"✓" : command.shortcut;
    cell.textField.textColor = NSColor.secondaryLabelColor;
    return cell;
}

@end

static FootPalette *palette;

void
palette_warmup(void)
{
    if (palette == nil)
        palette = [[FootPalette alloc] init];
    [palette.picker warmUp];
}

void
palette_toggle(void)
{
    if (palette == nil)
        palette = [[FootPalette alloc] init];

    if (palette.picker.open)
        [palette close];
    else
        [palette show];
}

void
palette_show_themes(void)
{
    if (palette == nil)
        palette = [[FootPalette alloc] init];

    if (palette.picker.open && palette.themeMode) {
        [palette close];
        return;
    }

    NSWindow *window = NSApp.keyWindow != nil ? NSApp.keyWindow : NSApp.mainWindow;
    if ([window isKindOfClass:[FootPickerPanel class]])
        window = nil;
    picker_close_active();
    [palette enterThemeModeInPlace:NO overWindow:window];
}

void
palette_pick(NSString *prompt, void (^picked)(FootCommand *command))
{
    if (palette == nil)
        palette = [[FootPalette alloc] init];

    picker_close_active();
    palette.pick = picked;
    palette.prompt = prompt;
    [palette show];
}

void
palette_close(void)
{
    if (palette != nil && palette.picker.open)
        [palette close];
}

bool
palette_is_open(void)
{
    return palette != nil && palette.picker.open;
}
