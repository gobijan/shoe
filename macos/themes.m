#import "app.h"

#include <ctype.h>
#include <stdlib.h>
#include <string.h>

#include <tllist.h>

#define LOG_MODULE "themes"
#define LOG_ENABLE_DBG 0
#include "log.h"
#include "config.h"
#include "default-colors.h"
#include "terminal.h"
#include "windows.h"

/*
 * View > Theme: foot's color themes (themes/, bundled in foot.app).
 *
 * Selecting a theme rewrites the theme include= in foot.ini, and
 * leaves everything else in the file as it is. Then, all windows take
 * the colors of the re-loaded configuration (new windows load it
 * anyway).
 *
 * Theme includes are the include= of files in a directory named
 * 'themes' (like /usr/share/foot/themes/). A new theme goes after the
 * last of them. Without macos-follow-appearance, there is one theme:
 * the new one replaces all others. With it, there's a dark and a light
 * one: themes are removed once later ones cover all of their colors
 * (e.g. a dark and a light theme replace one with both). A theme that
 * isn't for the system's appearance as it is now turns
 * macos-follow-appearance off: what's chosen is what's seen.
 */

@interface FootTheme : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic) BOOL dark;   /* Has [colors-dark] */
@property (nonatomic) BOOL light;  /* Has [colors-light] */
@end

@implementation FootTheme
@end

/* foot.ini, line by line (settings.m), and what the menu needs to know about it */
@interface FootThemeSettings : NSObject
@property (nonatomic) FootIni *ini;
@property (nonatomic, readonly) NSMutableArray<NSString *> *lines;

/* In [main] */
@property (nonatomic) NSMutableIndexSet *theme_lines;
@property (nonatomic) NSMutableDictionary<NSNumber *, NSString *> *theme_paths;  /* By line */
@property (nonatomic) NSMutableSet<NSString *> *selected;  /* Theme names */
@property (nonatomic) NSInteger last_include;              /* Line, or -1 */
@property (nonatomic) NSInteger initial_theme_line;        /* Line, or -1 */
@property (nonatomic) NSInteger follow_line;               /* Line, or -1 */
@property (nonatomic) BOOL follow;
@end

@implementation FootThemeSettings
- (NSMutableArray<NSString *> *)lines
{
    return self.ini.lines;
}
@end

@interface FootThemesMenu : NSObject <NSMenuDelegate>
@end

/* The bundled themes; or, in the build directory, the bundle's */
static NSString *
themes_dir(void)
{
    NSBundle *bundle = [NSBundle mainBundle];
    NSFileManager *fm = [[NSFileManager alloc] init];
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    if (bundle.resourcePath != nil)
        [candidates addObject:[bundle.resourcePath stringByAppendingPathComponent:@"themes"]];
    NSString *exe_dir = bundle.executablePath.stringByDeletingLastPathComponent;
    if (exe_dir != nil) {
        [candidates addObject:
            [exe_dir stringByAppendingPathComponent:@"Shoe.app/Contents/Resources/themes"]];
    }

    for (NSString *dir in candidates) {
        BOOL is_dir = NO;
        if ([fm fileExistsAtPath:dir isDirectory:&is_dir] && is_dir)
            return dir;
    }

    return nil;
}

static NSString *
trim(NSString *s)
{
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

/* Which appearances a theme is for; NO if it can't be read */
static BOOL
theme_sections(NSString *path, BOOL *dark, BOOL *light)
{
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (text == nil)
        return NO;

    *dark = *light = NO;
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        NSString *l = trim(line);
        if ([l isEqualToString:@"[colors-dark]"])
            *dark = YES;
        else if ([l isEqualToString:@"[colors-light]"])
            *light = YES;
    }
    return YES;
}

static NSArray<FootTheme *> *
bundled_themes(void)
{
    static NSArray<FootTheme *> *themes = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *dir = themes_dir();
        NSFileManager *fm = [[NSFileManager alloc] init];
        NSArray<NSString *> *names = dir != nil
            ? [fm contentsOfDirectoryAtPath:dir error:nil]
            : nil;

        NSMutableArray<FootTheme *> *list = [NSMutableArray array];
        for (NSString *name in [names sortedArrayUsingSelector:@selector(localizedStandardCompare:)]) {
            BOOL dark, light;
            if ([name hasPrefix:@"."] ||
                !theme_sections([dir stringByAppendingPathComponent:name], &dark, &light) ||
                (!dark && !light))
            {
                continue;
            }

            FootTheme *theme = [[FootTheme alloc] init];
            theme.name = name;
            theme.dark = dark;
            theme.light = light;
            [list addObject:theme];
        }

        themes = list;
    });
    return themes;
}

/* The include= path of a theme include, or nil */
static NSString *
theme_include(NSString *key, NSString *value)
{
    if (![key isEqualToString:@"include"])
        return nil;

    if ([value hasPrefix:@"-"])
        value = [value substringFromIndex:1];

    NSString *path = value.stringByExpandingTildeInPath;
    return [path.stringByDeletingLastPathComponent.lastPathComponent isEqualToString:@"themes"]
        ? path : nil;
}

static BOOL
str_to_bool(NSString *value)
{
    for (NSString *yes in @[@"on", @"true", @"yes", @"1"]) {
        if ([value caseInsensitiveCompare:yes] == NSOrderedSame)
            return YES;
    }
    return NO;
}

/* 'create': create foot.ini (from the documented defaults) if it doesn't exist */
static FootThemeSettings *
load_settings(BOOL create)
{
    FootIni *ini = [FootIni load:create];
    if (ini == nil)
        return nil;

    FootThemeSettings *s = [[FootThemeSettings alloc] init];
    s.ini = ini;
    s.theme_lines = [NSMutableIndexSet indexSet];
    s.theme_paths = [NSMutableDictionary dictionary];
    s.selected = [NSMutableSet set];
    s.last_include = s.initial_theme_line = s.follow_line = -1;
    s.follow = YES;  /* The default */

    /* As parse_config_file() */
    BOOL in_main = YES;
    for (NSUInteger i = 0; i < s.lines.count; i++) {
        NSString *line = trim(s.lines[i]);
        if (line.length == 0 || [line hasPrefix:@"#"])
            continue;

        if ([line hasPrefix:@"["]) {
            in_main = [line isEqualToString:@"[main]"];
            continue;
        }

        if (!in_main)
            continue;

        /* A trailing comment is separated by a blank */
        NSRange comment = [line rangeOfString:@"[ \t]#" options:NSRegularExpressionSearch];
        if (comment.location != NSNotFound)
            line = [line substringToIndex:comment.location];

        NSRange eq = [line rangeOfString:@"="];
        if (eq.location == NSNotFound)
            continue;

        NSString *key = trim([line substringToIndex:eq.location]);
        NSString *value = trim([line substringFromIndex:NSMaxRange(eq)]);

        if ([key isEqualToString:@"include"])
            s.last_include = i;

        NSString *theme = theme_include(key, value);
        if (theme != nil) {
            [s.theme_lines addIndex:i];
            s.theme_paths[@(i)] = theme;
            [s.selected addObject:theme.lastPathComponent];
        } else if ([key isEqualToString:@"initial-color-theme"])
            s.initial_theme_line = i;
        else if ([key isEqualToString:@"macos-follow-appearance"]) {
            s.follow_line = i;
            s.follow = str_to_bool(value);
        }
    }

    return s;
}

static BOOL
save_settings(FootThemeSettings *s)
{
    if (![s.ini save])
        return NO;

    LOG_INFO("%s: updated the color theme", s.ini.path.UTF8String);
    return YES;
}

/* All windows take the colors of the (re-loaded) configuration */
static void
apply_settings(void)
{
    struct config conf;
    if (!windows_load_config(&conf)) {
        config_free(&conf);
        return;
    }

    if (themes_preview_active()) {
        themes_preview_discard();
        palette_close();
    }

    tll_foreach(app_wayland()->terms, it) {
        struct terminal *term = it->item;

        /* Not const objects (see app_apply_color_theme()) */
        struct config *term_conf = (struct config *)term->conf;
        term_conf->colors_dark = conf.colors_dark;
        term_conf->colors_light = conf.colors_light;
        term_conf->initial_color_theme = conf.initial_color_theme;
        term_conf->macos.follow_appearance = conf.macos.follow_appearance;

        if (term->window != NULL && term->window->quake)
            quake_theme_changed();

        app_apply_color_theme(term, true);
    }

    config_free(&conf);
    app_run_hooks();
}

static BOOL
apply_theme(FootTheme *theme)
{
    FootThemeSettings *s = load_settings(YES);
    if (s == nil)
        return NO;

    /*
     * A dark theme while the system is light (or the other way round)
     * wouldn't be seen, as if nothing had been chosen: it's the one
     * theme then, and the appearance is no longer followed
     */
    const BOOL unseen = s.follow && theme.dark != theme.light &&
        theme.dark != app_appearance_is_dark();
    if (unseen) {
        s.follow = NO;
        if (s.follow_line >= 0)
            s.lines[s.follow_line] = @"macos-follow-appearance=no";
    }

    /* With one theme (not following the appearance), it decides
     * whether the dark or the light colors are used */
    if (!s.follow && theme.dark != theme.light && s.initial_theme_line >= 0) {
        s.lines[s.initial_theme_line] = theme.dark
            ? @"initial-color-theme=dark" : @"initial-color-theme=light";
    }

    /* The themes covered by later ones (the new one included) */
    NSMutableIndexSet *remove = [NSMutableIndexSet indexSet];
    __block BOOL covered_dark = theme.dark, covered_light = theme.light;

    [s.theme_lines enumerateIndexesWithOptions:NSEnumerationReverse
                                    usingBlock:^(NSUInteger i, BOOL *stop) {
        BOOL dark = NO, light = NO;
        theme_sections(s.theme_paths[@(i)], &dark, &light);  /* Unreadable: removed */

        if (!s.follow || ((!dark || covered_dark) && (!light || covered_light)))
            [remove addIndex:i];

        covered_dark |= dark;
        covered_light |= light;
    }];

    NSUInteger at = s.theme_lines.count > 0 ? s.theme_lines.lastIndex + 1
                  : s.last_include >= 0 ? (NSUInteger)s.last_include + 1
                  : [s.ini top];

    NSString *path = [themes_dir() stringByAppendingPathComponent:theme.name];
    [s.lines insertObject:[@"include=" stringByAppendingString:path] atIndex:at];

    /* All before the inserted line */
    [s.lines removeObjectsAtIndexes:remove];

    if (unseen && s.follow_line < 0)
        [s.lines insertObject:@"macos-follow-appearance=no" atIndex:[s.ini top]];

    if (!save_settings(s))
        return NO;
    apply_settings();
    return YES;
}

@implementation FootThemesMenu

- (void)selectTheme:(NSMenuItem *)item
{
    apply_theme(item.representedObject);
}

- (void)defaultColors:(NSMenuItem *)item
{
    FootThemeSettings *s = load_settings(YES);
    if (s == nil || s.theme_lines.count == 0)
        return;

    [s.lines removeObjectsAtIndexes:s.theme_lines];

    if (save_settings(s))
        apply_settings();
}

- (void)followAppearance:(NSMenuItem *)item
{
    FootThemeSettings *s = load_settings(YES);
    if (s == nil)
        return;

    NSString *line = s.follow
        ? @"macos-follow-appearance=no" : @"macos-follow-appearance=yes";

    if (s.follow_line >= 0)
        s.lines[s.follow_line] = line;
    else
        [s.lines insertObject:line atIndex:[s.ini top]];

    if (save_settings(s))
        apply_settings();
}

static NSMenuItem *
submenu_item(NSString *title, NSMenu *submenu)
{
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:nil keyEquivalent:@""];
    item.submenu = submenu;

    for (NSMenuItem *it in submenu.itemArray) {
        if (it.state == NSControlStateValueOn)
            item.state = NSControlStateValueOn;
    }
    return item;
}

/* Re-built whenever it's opened, from foot.ini */
- (void)menuNeedsUpdate:(NSMenu *)menu
{
    [menu removeAllItems];

    NSArray<FootTheme *> *themes = bundled_themes();
    if (themes.count == 0) {
        [menu addItemWithTitle:@"No Themes Found" action:nil keyEquivalent:@""];
        return;
    }

    FootThemeSettings *s = load_settings(NO);

    NSMenuItem *browse = [[NSMenuItem alloc]
        initWithTitle:@"Select Theme…" action:@selector(showThemePicker:) keyEquivalent:@""];
    [menu addItem:browse];
    [menu addItem:[NSMenuItem separatorItem]];

    NSMenu *dark = [[NSMenu alloc] initWithTitle:@"Dark"];
    NSMenu *light = [[NSMenu alloc] initWithTitle:@"Light"];
    NSMenu *both = [[NSMenu alloc] initWithTitle:@"Dark and Light"];

    for (FootTheme *theme in themes) {
        NSMenuItem *item = [[NSMenuItem alloc]
            initWithTitle:theme.name action:@selector(selectTheme:) keyEquivalent:@""];
        item.target = self;
        item.representedObject = theme;
        item.state = [s.selected containsObject:theme.name]
            ? NSControlStateValueOn : NSControlStateValueOff;

        [(theme.dark && theme.light ? both : theme.dark ? dark : light) addItem:item];
    }

    [menu addItem:submenu_item(@"Dark", dark)];
    [menu addItem:submenu_item(@"Light", light)];
    [menu addItem:submenu_item(@"Dark and Light", both)];
    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *follow = [[NSMenuItem alloc]
        initWithTitle:@"Follow System Appearance" action:@selector(followAppearance:) keyEquivalent:@""];
    follow.target = self;
    follow.state = s.follow ? NSControlStateValueOn : NSControlStateValueOff;
    [menu addItem:follow];

    NSMenuItem *none = [[NSMenuItem alloc]
        initWithTitle:@"Default Colors" action:@selector(defaultColors:) keyEquivalent:@""];
    none.target = self;
    none.state = s != nil && s.theme_lines.count == 0
        ? NSControlStateValueOn : NSControlStateValueOff;
    [menu addItem:none];

    shortcuts_menu_filled(menu);
}

/* Only those foot.ini gave one ([macos-shortcuts]); the menu isn't re-built on every key press */
- (BOOL)menuHasKeyEquivalent:(NSMenu *)menu forEvent:(NSEvent *)event
                      target:(id *)target action:(SEL *)action
{
    return shortcuts_menu_key(menu, event, target, action);
}

@end

NSMenuItem *
themes_menu_item(void)
{
    /* NSMenu's delegate is a weak reference */
    static FootThemesMenu *delegate = nil;
    delegate = [[FootThemesMenu alloc] init];

    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Theme"];
    menu.delegate = delegate;

    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:@"Theme" action:nil keyEquivalent:@""];
    item.submenu = menu;
    item.tag = MENU_TAG_TITLES;  /* The palette says which are dark ("Theme: Dark: nord") */
    return item;
}

void
themes_warmup(void)
{
    (void)bundled_themes();
}

BOOL
themes_apply_name(NSString *name)
{
    for (FootTheme *theme in bundled_themes()) {
        if ([theme.name isEqualToString:name])
            return apply_theme(theme);
    }
    return NO;
}

BOOL
themes_set_appearance_mode(NSString *mode)
{
    FootIni *ini = [FootIni load:YES];
    if (ini == nil)
        return NO;

    if ([mode isEqualToString:@"auto"]) {
        [ini set:@"macos-follow-appearance" in:@"main" to:@"yes"];
    } else if ([mode isEqualToString:@"dark"]) {
        [ini set:@"macos-follow-appearance" in:@"main" to:@"no"];
        [ini set:@"initial-color-theme" in:@"main" to:@"dark"];
    } else if ([mode isEqualToString:@"light"]) {
        [ini set:@"macos-follow-appearance" in:@"main" to:@"no"];
        [ini set:@"initial-color-theme" in:@"main" to:@"light"];
    } else {
        return NO;
    }

    if (![ini save])
        return NO;
    apply_settings();
    return YES;
}

NSString *
themes_current_name(void)
{
    FootThemeSettings *s = load_settings(NO);
    if (s == nil || s.theme_lines.count == 0)
        return nil;

    bool want_dark = app_appearance_is_dark();
    struct wayland *wayl = app_wayland();
    if (wayl != NULL && tll_length(wayl->terms) > 0) {
        struct terminal *term = tll_front(wayl->terms);
        want_dark = term->colors.active_theme == COLOR_THEME_DARK;
    }

    __block NSString *matched = nil;
    [s.theme_lines enumerateIndexesWithOptions:NSEnumerationReverse
                                    usingBlock:^(NSUInteger i, BOOL *stop) {
        NSString *path = s.theme_paths[@(i)];
        BOOL dark = NO, light = NO;
        if (theme_sections(path, &dark, &light) && (want_dark ? dark : light)) {
            matched = path.lastPathComponent;
            *stop = YES;
        }
    }];

    if (matched != nil)
        return matched;
    return s.theme_paths[@(s.theme_lines.lastIndex)].lastPathComponent;
}

NSSet<NSString *> *
themes_selected_names(void)
{
    FootThemeSettings *s = load_settings(NO);
    if (s == nil || s.selected.count == 0)
        return [NSSet set];
    return [s.selected copy];
}

NSDictionary<NSString *, NSString *> *
themes_read_colors(NSString *name)
{
    NSString *dir = themes_dir();
    if (dir == nil || name.length == 0)
        return nil;

    NSString *path = [dir stringByAppendingPathComponent:name];
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (text == nil)
        return nil;

    NSMutableDictionary<NSString *, NSString *> *colors = [NSMutableDictionary dictionary];
    NSString *section = @"";
    BOOL hasDark = NO, hasLight = NO;

    for (NSString *raw in [text componentsSeparatedByString:@"\n"]) {
        NSString *line = trim(raw);
        if (line.length == 0 || [line hasPrefix:@"#"])
            continue;
        if ([line hasPrefix:@"["]) {
            section = line;
            if ([section isEqualToString:@"[colors-dark]"])
                hasDark = YES;
            else if ([section isEqualToString:@"[colors-light]"])
                hasLight = YES;
            continue;
        }
        if (![section isEqualToString:@"[colors-dark]"] &&
            ![section isEqualToString:@"[colors-light]"] &&
            ![section isEqualToString:@"[colors]"])
            continue;

        const NSRange eq = [line rangeOfString:@"="];
        if (eq.location == NSNotFound)
            continue;
        NSString *key = trim([line substringToIndex:eq.location]);
        NSString *val = trim([line substringFromIndex:eq.location + 1]);
        const NSRange hash = [val rangeOfString:@"#"];
        if (hash.location != NSNotFound)
            val = trim([val substringToIndex:hash.location]);
        if (val.length == 6 && colors[key] == nil)
            colors[key] = val;
    }

    if (colors[@"background"] == nil || colors[@"foreground"] == nil)
        return nil;
    colors[@"_dark"] = hasDark ? @"1" : @"0";
    colors[@"_light"] = hasLight ? @"1" : @"0";
    return colors;
}

/*
 * In-memory live theme preview (zero disk writes while browsing themes)
 */

@interface FootParsedTheme : NSObject {
@public
    BOOL has_dark;
    BOOL has_light;
    struct color_theme dark;
    struct color_theme light;
}
@end

@implementation FootParsedTheme
@end

@interface FootThemeSnapshot : NSObject {
@public
    struct terminal *term;
    struct color_theme colors_dark;
    struct color_theme colors_light;
    enum which_color_theme initial_color_theme;
    bool follow_appearance;
    enum which_color_theme active_theme;
}
@end

@implementation FootThemeSnapshot
@end

static void
init_color_theme(struct color_theme *t, bool is_dark)
{
    static const uint8_t cube[6] = {0x00, 0x5f, 0x87, 0xaf, 0xd7, 0xff};
    memset(t, 0, sizeof(*t));

    t->fg = is_dark ? 0xffffff : 0x000000;
    t->bg = is_dark ? 0x000000 : 0xffffff;
    t->flash = 0x7f7f00;
    t->flash_alpha = 0x7fff;
    t->alpha = 0xffff;
    t->alpha_mode = ALPHA_MODE_DEFAULT;
    t->dim_blend_towards = is_dark ? DIM_BLEND_TOWARDS_BLACK : DIM_BLEND_TOWARDS_WHITE;
    t->selection_fg = 0x80000000;
    t->selection_bg = 0x80000000;

    static const uint32_t ansi16[16] = {
        0x242424, 0xf62b5a, 0x47b413, 0xe3c401,
        0x24acd4, 0xf2affd, 0x13c299, 0xe6e6e6,
        0x616161, 0xff4d51, 0x35d450, 0xe9e836,
        0x5dc5f8, 0xfeabf2, 0x24dfc4, 0xffffff,
    };
    memcpy(t->table, ansi16, sizeof(ansi16));

    for (size_t r = 0; r < 6; r++) {
        for (size_t g = 0; g < 6; g++) {
            for (size_t b = 0; b < 6; b++) {
                t->table[16 + r * 36 + g * 6 + b] =
                    ((uint32_t)cube[r] << 16) | ((uint32_t)cube[g] << 8) | cube[b];
            }
        }
    }
    for (size_t i = 0; i < 24; i++) {
        const uint32_t v = (uint32_t)(i * 10 + 8);
        t->table[232 + i] = (v << 16) | (v << 8) | v;
    }
}

static BOOL
parse_hex_color(const char *s, uint32_t *out)
{
    if (s[0] == '#')
        s++;
    if (strlen(s) != 6)
        return NO;
    for (int i = 0; i < 6; i++) {
        if (!isxdigit((unsigned char)s[i]))
            return NO;
    }
    char *end = NULL;
    unsigned long v = strtoul(s, &end, 16);
    if (end == NULL || *end != '\0')
        return NO;
    *out = (uint32_t)v;
    return YES;
}

static BOOL
parse_two_hex_colors(NSString *val, uint32_t *a, uint32_t *b)
{
    NSArray<NSString *> *parts =
        [val componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    NSMutableArray<NSString *> *nonempty = [NSMutableArray array];
    for (NSString *p in parts) {
        if (p.length > 0)
            [nonempty addObject:p];
    }
    if (nonempty.count < 2)
        return NO;
    return parse_hex_color(nonempty[0].UTF8String, a) &&
           parse_hex_color(nonempty[1].UTF8String, b);
}

static void
apply_theme_kv(struct color_theme *t, NSString *key, NSString *val)
{
    const char *k = key.UTF8String;
    if (k == NULL)
        return;

    uint32_t c1 = 0, c2 = 0;
    if (strcmp(k, "foreground") == 0) {
        if (parse_hex_color(val.UTF8String, &c1)) t->fg = c1;
    } else if (strcmp(k, "background") == 0) {
        if (parse_hex_color(val.UTF8String, &c1)) t->bg = c1;
    } else if (strcmp(k, "selection-foreground") == 0) {
        if (parse_hex_color(val.UTF8String, &c1)) t->selection_fg = c1;
    } else if (strcmp(k, "selection-background") == 0) {
        if (parse_hex_color(val.UTF8String, &c1)) t->selection_bg = c1;
    } else if (strcmp(k, "flash") == 0) {
        if (parse_hex_color(val.UTF8String, &c1)) t->flash = c1;
    } else if (strcmp(k, "urls") == 0) {
        if (parse_hex_color(val.UTF8String, &c1)) {
            t->url = c1;
            t->use_custom.url = true;
        }
    } else if (strcmp(k, "cursor") == 0) {
        if (parse_two_hex_colors(val, &c1, &c2)) {
            t->cursor.text = c1;
            t->cursor.cursor = c2;
            t->use_custom.cursor = true;
        }
    } else if (strcmp(k, "jump-labels") == 0) {
        if (parse_two_hex_colors(val, &c1, &c2)) {
            t->jump_label.fg = c1;
            t->jump_label.bg = c2;
            t->use_custom.jump_label = true;
        }
    } else if (strcmp(k, "scrollback-indicator") == 0) {
        if (parse_two_hex_colors(val, &c1, &c2)) {
            t->scrollback_indicator.fg = c1;
            t->scrollback_indicator.bg = c2;
            t->use_custom.scrollback_indicator = true;
        }
    } else if (strcmp(k, "search-box-match") == 0) {
        if (parse_two_hex_colors(val, &c1, &c2)) {
            t->search_box.match.fg = c1;
            t->search_box.match.bg = c2;
            t->use_custom.search_box_match = true;
        }
    } else if (strcmp(k, "search-box-no-match") == 0) {
        if (parse_two_hex_colors(val, &c1, &c2)) {
            t->search_box.no_match.fg = c1;
            t->search_box.no_match.bg = c2;
            t->use_custom.search_box_no_match = true;
        }
    } else if (strncmp(k, "regular", 7) == 0 && k[7] >= '0' && k[7] <= '7' && k[8] == '\0') {
        if (parse_hex_color(val.UTF8String, &c1)) t->table[k[7] - '0'] = c1;
    } else if (strncmp(k, "bright", 6) == 0 && k[6] >= '0' && k[6] <= '7' && k[7] == '\0') {
        if (parse_hex_color(val.UTF8String, &c1)) t->table[8 + (k[6] - '0')] = c1;
    } else if (strncmp(k, "dim", 3) == 0 && k[3] >= '0' && k[3] <= '7' && k[4] == '\0') {
        if (parse_hex_color(val.UTF8String, &c1)) {
            const int idx = k[3] - '0';
            t->dim[idx] = c1;
            t->use_custom.dim |= (uint8_t)(1u << idx);
        }
    } else if (strncmp(k, "sixel", 5) == 0 && isdigit((unsigned char)k[5])) {
        char *end = NULL;
        unsigned long idx = strtoul(k + 5, &end, 10);
        if (end != NULL && *end == '\0' && idx < 16) {
            if (parse_hex_color(val.UTF8String, &c1)) t->sixel[idx] = c1;
        }
    } else if (isdigit((unsigned char)k[0])) {
        char *end = NULL;
        unsigned long idx = strtoul(k, &end, 10);
        if (end != NULL && *end == '\0' && idx < 256) {
            if (parse_hex_color(val.UTF8String, &c1)) t->table[idx] = c1;
        }
    }
}

static FootParsedTheme *
parsed_theme(NSString *name)
{
    static NSMutableDictionary<NSString *, FootParsedTheme *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSMutableDictionary dictionary];
    });

    if (name.length == 0)
        return nil;

    FootParsedTheme *cached = cache[name];
    if (cached != nil)
        return cached;

    NSString *dir = themes_dir();
    if (dir == nil)
        return nil;

    NSString *path = [dir stringByAppendingPathComponent:name];
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (text == nil)
        return nil;

    FootParsedTheme *parsed = [[FootParsedTheme alloc] init];
    init_color_theme(&parsed->dark, true);
    init_color_theme(&parsed->light, false);
    default_colors(&parsed->dark, &parsed->light);

    struct color_theme *cur = NULL;
    for (NSString *raw in [text componentsSeparatedByString:@"\n"]) {
        NSString *line = [raw stringByReplacingOccurrencesOfString:@"\r" withString:@""];
        line = trim(line);
        if (line.length == 0 || [line hasPrefix:@"#"])
            continue;
        if ([line hasPrefix:@"["]) {
            if ([line isEqualToString:@"[colors-dark]"]) {
                parsed->has_dark = YES;
                cur = &parsed->dark;
            } else if ([line isEqualToString:@"[colors-light]"]) {
                parsed->has_light = YES;
                cur = &parsed->light;
            } else {
                cur = NULL;
            }
            continue;
        }
        if (cur == NULL)
            continue;

        const NSRange comment = [line rangeOfString:@"[ \t]#" options:NSRegularExpressionSearch];
        if (comment.location != NSNotFound)
            line = trim([line substringToIndex:comment.location]);

        const NSRange eq = [line rangeOfString:@"="];
        if (eq.location == NSNotFound)
            continue;
        NSString *key = trim([line substringToIndex:eq.location]);
        NSString *val = trim([line substringFromIndex:NSMaxRange(eq)]);
        if (val.length > 0 && ![val hasPrefix:@"#"]) {
            const NSRange hash = [val rangeOfString:@"#"];
            if (hash.location != NSNotFound)
                val = trim([val substringToIndex:hash.location]);
        }
        if (key.length > 0 && val.length > 0)
            apply_theme_kv(cur, key, val);
    }

    default_colors_loaded(&parsed->dark, &parsed->light);

    if (!parsed->has_dark && !parsed->has_light)
        return nil;

    cache[name] = parsed;
    return parsed;
}

static void
copy_user_theme_fields(struct color_theme *dst, const struct color_theme *src)
{
    dst->alpha = src->alpha;
    dst->alpha_mode = src->alpha_mode;
    dst->blur = src->blur;
    dst->flash_alpha = src->flash_alpha;
    dst->dim_blend_towards = src->dim_blend_towards;
    memcpy(dst->sixel, src->sixel, sizeof(dst->sixel));
    if (!dst->use_custom.scrollback_indicator && src->use_custom.scrollback_indicator) {
        dst->scrollback_indicator = src->scrollback_indicator;
        dst->use_custom.scrollback_indicator = true;
    }
}

static NSMutableArray<FootThemeSnapshot *> *preview_snapshots;

static FootThemeSnapshot *
snapshot_for_term(const struct terminal *term)
{
    for (FootThemeSnapshot *snap in preview_snapshots) {
        if (snap->term == term)
            return snap;
    }
    return nil;
}

NSArray<NSString *> *
themes_all_names(void)
{
    NSArray<FootTheme *> *themes = bundled_themes();
    NSMutableArray<NSString *> *names = [NSMutableArray arrayWithCapacity:themes.count];
    for (FootTheme *t in themes)
        [names addObject:t.name];
    return names;
}

void
themes_preview_begin(void)
{
    if (preview_snapshots != nil)
        return;

    struct wayland *wayl = app_wayland();
    if (wayl == NULL)
        return;

    preview_snapshots = [NSMutableArray array];
    tll_foreach(wayl->terms, it) {
        struct terminal *term = it->item;
        FootThemeSnapshot *snap = [[FootThemeSnapshot alloc] init];
        snap->term = term;
        snap->colors_dark = term->conf->colors_dark;
        snap->colors_light = term->conf->colors_light;
        snap->initial_color_theme = term->conf->initial_color_theme;
        snap->follow_appearance = term->conf->macos.follow_appearance;
        snap->active_theme = term->colors.active_theme;
        [preview_snapshots addObject:snap];
    }
}

BOOL
themes_preview_apply(NSString *name)
{
    if (preview_snapshots == nil)
        return NO;

    FootParsedTheme *parsed = parsed_theme(name);
    if (parsed == nil)
        return NO;

    struct wayland *wayl = app_wayland();
    if (wayl == NULL)
        return NO;

    tll_foreach(wayl->terms, it) {
        struct terminal *term = it->item;
        FootThemeSnapshot *snap = snapshot_for_term(term);
        if (snap == nil)
            continue;

        struct config *term_conf = (struct config *)term->conf;
        if (parsed->has_dark && !parsed->has_light) {
            struct color_theme next = parsed->dark;
            copy_user_theme_fields(&next, &snap->colors_dark);
            term_conf->colors_dark = next;
            term_conf->colors_light = snap->colors_light;
            term_conf->macos.follow_appearance = false;
            term_conf->initial_color_theme = COLOR_THEME_DARK;
        } else if (parsed->has_light && !parsed->has_dark) {
            struct color_theme next = parsed->light;
            copy_user_theme_fields(&next, &snap->colors_light);
            term_conf->colors_dark = snap->colors_dark;
            term_conf->colors_light = next;
            term_conf->macos.follow_appearance = false;
            term_conf->initial_color_theme = COLOR_THEME_LIGHT;
        } else {
            struct color_theme next_dark = parsed->dark;
            struct color_theme next_light = parsed->light;
            copy_user_theme_fields(&next_dark, &snap->colors_dark);
            copy_user_theme_fields(&next_light, &snap->colors_light);
            term_conf->colors_dark = next_dark;
            term_conf->colors_light = next_light;
            term_conf->macos.follow_appearance = snap->follow_appearance;
            term_conf->initial_color_theme = snap->initial_color_theme;
        }

        app_apply_color_theme(term, true);
    }
    return YES;
}

void
themes_preview_restore(void)
{
    if (preview_snapshots == nil)
        return;

    struct wayland *wayl = app_wayland();
    if (wayl == NULL)
        return;

    tll_foreach(wayl->terms, it) {
        struct terminal *term = it->item;
        FootThemeSnapshot *snap = snapshot_for_term(term);
        if (snap == nil)
            continue;

        struct config *term_conf = (struct config *)term->conf;
        term_conf->colors_dark = snap->colors_dark;
        term_conf->colors_light = snap->colors_light;
        term_conf->initial_color_theme = snap->initial_color_theme;
        term_conf->macos.follow_appearance = snap->follow_appearance;

        if (snap->follow_appearance) {
            app_apply_color_theme(term, true);
        } else if (!term->shutdown.in_progress && term->window != NULL && term->window->is_configured) {
            const bool dark = snap->active_theme == COLOR_THEME_DARK;
            term->colors.active_theme = dark ? COLOR_THEME_LIGHT : COLOR_THEME_DARK;
            if (dark)
                term_theme_switch_to_dark(term);
            else
                term_theme_switch_to_light(term);
        }
    }
}

bool
themes_preview_active(void)
{
    return preview_snapshots != nil;
}

void
themes_preview_cancel(void)
{
    themes_preview_restore();
    preview_snapshots = nil;
}

void
themes_preview_discard(void)
{
    preview_snapshots = nil;
}

void
themes_preview_forget_term(const struct terminal *term)
{
    if (preview_snapshots == nil || term == NULL)
        return;
    for (NSUInteger i = preview_snapshots.count; i > 0; i--) {
        if (preview_snapshots[i - 1]->term == term)
            [preview_snapshots removeObjectAtIndex:i - 1];
    }
}
