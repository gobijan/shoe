#pragma once

/*
 * Program & agent icons shared between Window > Switch Terminal (Cmd+P)
 * and window/tab titles (tabs.m, window.m).
 */

#import <AppKit/AppKit.h>

struct terminal;

typedef NS_ENUM(NSInteger, FootProgramIconKind) {
    FootProgramIconShell = 0,
    FootProgramIconClaude,
    FootProgramIconAntigravity,
    FootProgramIconGemini,
    FootProgramIconCodex,
    FootProgramIconAgent,
    FootProgramIconEditor,
    FootProgramIconGit,
    FootProgramIconDocker,
    FootProgramIconK8s,
    FootProgramIconMonitor,
    FootProgramIconBuild,
    FootProgramIconRemote,
    FootProgramIconGrok,
    FootProgramIconCount,
};

@interface FootProcInfo : NSObject
@property (nonatomic, copy) NSString *procName;
@property (nonatomic, copy) NSString *program;
@property (nonatomic) FootProgramIconKind icon;
@property (nonatomic) BOOL matched;
@end

/*
 * Detect the foreground program name (local terminals only) and icon kind for
 * 'term'. Priority: OSC 7501 app -> local foreground process (with procargs
 * inspection for node/python/versioned wrappers) -> title leading token ->
 * remote/shell fallback.
 *
 * 'proc_cache' may be NULL (falls back to a bounded internal cache for tabs).
 */
FootProgramIconKind program_icon_resolve(
    const struct terminal *term,
    bool is_remote,
    NSString *display_title,
    NSString *status_app,
    NSMutableDictionary<NSNumber *, FootProcInfo *> *proc_cache,
    NSString **out_program);

/* Convenience wrapper for live tab/titlebar icons (zero polling, cached by PID) */
FootProgramIconKind program_icon_for_terminal(const struct terminal *term);

/* Draw a crisp rounded-rect vector icon into 'rect' (in a flipped CGContext) */
void program_icon_draw(CGContextRef ctx, CGRect rect, FootProgramIconKind kind,
                       BOOL dark, BOOL emphasized, CGFloat alpha);

/* Dynamic 14x14 Retina-crisp NSImage for tab/titlebar NSTextAttachment */
NSImage *program_icon_tab_image(FootProgramIconKind kind, BOOL active);
