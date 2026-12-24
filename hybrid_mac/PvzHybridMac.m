/*
 * libPvzHybridMac: in-process macOS helper for the Godot (.NET) build of 植物大战僵尸杂交重制版 (4.7 up to 0.34, 4.8 in 0.35).
 *
 * The bundle launcher (launcher.c) loads it into the game process with DYLD_INSERT_LIBRARIES. It never touches the
 * game's code, data or rendering; it only works on the AppKit side of Godot's main window. It does nothing in any
 * other process (it checks that the main executable lives in the same bundle as the library), and it never creates
 * NSApplication itself: everything waits until Godot has created its GodotApplication.
 *
 * 1. Window (PVZH_NO_ASPECT_LOCK=1 turns all of this off).
 *    The content of Godot's main window (GodotWindow with window_id 0) keeps the ratio of the 1080x600 base viewport,
 *    9:5 (PVZH_ASPECT=W:H overrides): any whole number of points high and that height times the ratio, rounded up,
 *    wide. Stretch mode canvas_items with aspect keep_height fills such a size without a bar; a width that is even a
 *    little too small would leave a black line.
 *    - live resizing: Godot's window delegate (GodotWindowDelegate) is wrapped at run time, so that the size follows
 *      the pointer point by point in that shape, within the visible area of the screen. NSWindow.contentAspectRatio
 *      is not used: with it AppKit itself now and then ignores a drag;
 *    - zoom (double-click on the title bar, Option-click on the green button, Godot's maximize): the standard frame is
 *      the largest such size inside AppKit's default zoomed frame, and unzooming returns to the last windowed frame;
 *    - other size changes (window tiling, other programs, display changes): once the size has been stable for 0.15 s
 *      with no mouse button down and no live resize, the window shrinks to the largest such size inside it. A size
 *      that keeps coming back is left alone after two attempts and retried after 1, 2, 4 ... 32 s, so the lock never
 *      fights another program;
 *    - fullscreen: nothing is locked, also not during the transitions. Godot's own handling is unchanged;
 *    - memory: size and position are stored in the app's preferences and put back at the next start, before the window
 *      is first shown (see "Window memory").
 *
 * 2. Test driver, completely inactive unless PVZH_TEST_SCRIPT is set (a script file, or inline commands separated
 *    by ';' or newlines). A background thread runs the script and posts real NSEvents to the game window on the main
 *    thread ([NSApp postEvent:atStart:], the same path as hardware events; no Accessibility permission needed).
 *    In test mode only, +[NSEvent mouseLocation] and +[NSEvent pressedMouseButtons] report the scripted pointer (Godot
 *    reads them for Viewport.get_mouse_position(), button masks and popup handling), and -[CAMetalLayer nextDrawable]
 *    calls are counted as a frame counter (the f= value in the log).
 *
 *    Script syntax, one command per line ('#' starts a comment line):
 *      ms N                    wait N milliseconds
 *      waitwin [SEC]           wait until the game window is visible (default 180 s), then log its geometry
 *      logwin                  log window frame, content size (points and pixels), backing scale, aspect state
 *      move X Y                pointer move (a drag while a button is down)
 *      click X Y               move, 50 ms, left down, 80 ms (PVZH_TEST_CLICK_MS), left up
 *      dclick X Y / rclick X Y double click / right click
 *      down X Y / up X Y       left button down / up
 *      drag X1 Y1 X2 Y2 MS     move, down, ~60 Hz drag steps for MS milliseconds, up
 *      wmove wclick wdclick wrclick wdown wup wdrag
 *                              the same with X/Y in window content points from the content's top-left corner
 *                              (values outside the content reach the window border, e.g. a resize corner)
 *      key KEYCODE             key down + up, macOS virtual key code (decimal or 0x..), e.g. 53 Escape, 36 Return
 *      char C                  key down + up typing character C (US key code)
 *      winsize W H             set the window content size in points (top-left corner kept)
 *      frame X Y W H           set the window frame in fractions of the screen's visible area (0 0 0.5 1: left half)
 *      zoom                    -[NSWindow zoom:]
 *      border EDGE DX DY MS    drag the window border there and back (EDGE: l r t b or a corner such as br), then log
 *                              the largest difference between the border's and the pointer's travel
 *      quitevent               send the quit event of a logout to this process and log the answer
 *      log TEXT                only log
 *      fsprobe                 windowed check of the fullscreen title bar and reveal pieces (presentation-option
 *                              mapping, reset after exit, minimize after exit, reveal inactive while windowed)
 *      quit                    -[NSApp terminate:], which Godot turns into the game's normal close request
 *    X/Y without the w prefix are logical coordinates of the 1080x600 base viewport (PVZH_TEST_BASE=WxH): for stretch
 *    mode canvas_items + keep_height, scale = content height / 600 and x counts from the left edge of the content
 *    (a window narrower than 9:5 is letterboxed: scale = width / 1080, centred vertically).
 *    Every command is logged to stderr as 'PVZH_TEST t=<seconds since load> f=<frames presented> <command>'.
 *    An inline script (the variable's value is not a readable file) separates commands with ';' as well.
 *    PVZH_TEST_TRACE=1 also logs every mouse/key event that reaches Godot's content view ('view mouseDown: ...').
 *    A test run never takes over the screen: fullscreen requests of the game window are refused and logged, unless
 *    PVZH_TEST_ALLOW_FULLSCREEN=1 is set (ask whoever is using the Mac first).
 *    Pointer events of the real mouse are dropped while a script runs (PVZH_TEST_ISOLATE=0 keeps them), so a user
 *    moving the mouse over the background test window cannot disturb the run.
 */
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#include <dlfcn.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <math.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#pragma mark - Common

static double gT0;					// CFAbsoluteTime when the library was loaded
static bool gLog;					// PVZH_LOG or PVZH_TEST_SCRIPT
static bool gTest;					// PVZH_TEST_SCRIPT
static atomic_long gFrames;			// -[CAMetalLayer nextDrawable] calls (test mode only)

static double Now(void)
{
	return CFAbsoluteTimeGetCurrent();
}

static void Log(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void Log(const char *fmt, ...)
{
	if (!gLog)
		return;
	char buf[1024];
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(buf, sizeof buf, fmt, ap);
	va_end(ap);
	fprintf(stderr, "PVZH t=%.3f %s\n", Now() - gT0, buf);
	fflush(stderr);
}

static void TLog(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void TLog(const char *fmt, ...)
{
	char buf[1024];
	va_list ap;
	va_start(ap, fmt);
	vsnprintf(buf, sizeof buf, fmt, ap);
	va_end(ap);
	fprintf(stderr, "PVZH_TEST t=%.3f f=%ld %s\n", Now() - gT0, atomic_load(&gFrames), buf);
	fflush(stderr);
}

// Godot's main window. Not retained (Godot owns it); cleared on NSWindowWillCloseNotification.
static __unsafe_unretained NSWindow *gWindow;
static bool gWindowGone;

static NSSize ContentSize(NSWindow *w)
{
	return [w contentRectForFrameRect:[w frame]].size;
}

#pragma mark - Aspect lock

typedef NSSize (*WillResizeFn)(id, SEL, NSWindow *, NSSize);
typedef NSRect (*StandardFrameFn)(id, SEL, NSWindow *, NSRect);
typedef BOOL (*ShouldZoomFn)(id, SEL, NSWindow *, NSRect);

static const double kSettleSeconds = 0.15;		// a programmatic / system size must be stable this long before a snap
static const int kMaxAttemptsPerSize = 2;		// snaps from one size within kAttemptWindowSeconds
static const double kAttemptWindowSeconds = 3.0;
static const double kFirstRetrySeconds = 1.0;	// a size left alone by the guard is tried again after this, doubling
static const int kMaxRetries = 6;				// 1 + 2 + ... + 32 s; then left alone until the size changes
static const double kTransitionTimeoutSeconds = 4.0;	// fullscreen animations take about one second
static const double kMinContentHeight = 300;	// smallest locked content height in points (half the 600 base)
static const double kGrabZone = 14;				// a border drag this near a corner is taken for a corner drag
static const double kTileMargin = 10;			// a tile may leave this much to the edges of the visible area

static bool gLockDisabled;			// PVZH_NO_ASPECT_LOCK=1
static bool gLockInstalled;
static id gObserver;
static NSTimer *gTimer;
static int gUW = 9, gUH = 5;		// the content ratio (PVZH_ASPECT=W:H)
static double gMinH = kMinContentHeight;
static bool gFullscreenTransition;
static double gTransitionStart;
static bool gGrabX, gGrabY;			// the live resize moves a side / the top or bottom edge (a corner: both)
static bool gPending;
static double gPendingSince;
static NSSize gAttemptFrom;			// the size the last snap started from
static int gAttempts;
static double gLastAttemptTime;
static double gRetryAt;
static double gRetryDelay = 1.0;
static int gRetries;
static NSRect gUserFrame;			// the last settled windowed frame of the right shape that was not zoomed
static WillResizeFn gOrigWillResize;
static StandardFrameFn gOrigStandardFrame;
static ShouldZoomFn gOrigShouldZoom;

static bool InFullscreenTransition(void)
{
	// A transition that failed posts no notification: give up waiting after a while.
	return gFullscreenTransition && Now() - gTransitionStart < kTransitionTimeoutSeconds;
}

static bool LockActive(NSWindow *w)
{
	if (w == nil || w != gWindow || !gLockInstalled || InFullscreenTransition())
		return false;
	const NSWindowStyleMask style = [w styleMask];
	return (style & NSWindowStyleMaskFullScreen) == 0 && (style & NSWindowStyleMaskResizable) != 0 &&
		(style & NSWindowStyleMaskTitled) != 0;
}

// The right shape: a whole number of points high, and as wide as the ratio asks, rounded up. The game itself fills the
// part of a point that is too much (aspect keep_height shows that much more), while a missing one would be black.
static NSSize SizeForHeight(double h)
{
	return NSMakeSize(ceil(h * gUW / gUH - 1e-6), h);
}

static bool IsExact(NSSize s)
{
	const NSSize e = SizeForHeight(round(s.height));
	return e.height >= 1 && fabs(s.width - e.width) < 1e-3 && fabs(s.height - e.height) < 1e-3;
}

// The height of the largest size of that shape inside s.
static double HeightInside(NSSize s)
{
	return floor(fmin(s.height, floor(s.width + 1e-6) * gUH / gUW) + 1e-6);
}

// The largest content height whose window (with its title bar) fits the visible area of the screen.
static double MaxHeight(NSWindow *w, NSScreen *screen)
{
	if (screen == nil)
		screen = [NSScreen mainScreen];
	if (screen == nil)
		return 1e5;
	const NSRect visible = [screen visibleFrame];
	return fmax(HeightInside([w contentRectForFrameRect:NSMakeRect(0, 0, visible.size.width, visible.size.height)].size),
		gMinH);
}

static double ClampHeight(double h, double maxHeight)
{
	return fmax(fmin(h, maxHeight), gMinH);
}

static NSSize FrameSizeForHeight(NSWindow *w, double h)
{
	const NSSize c = SizeForHeight(h);
	return [w frameRectForContentRect:NSMakeRect(0, 0, c.width, c.height)].size;
}

// The zoomed window: the largest one of the right shape inside bounds, at its top and centred horizontally.
static NSRect ZoomedFrame(NSWindow *w, NSRect bounds)
{
	const NSSize s = FrameSizeForHeight(w, fmax(HeightInside([w contentRectForFrameRect:bounds].size), gMinH));
	return NSMakeRect(round(NSMidX(bounds) - s.width / 2), NSMaxY(bounds) - s.height, s.width, s.height);
}

static void MarkPending(void)
{
	gPending = true;
	gPendingSince = Now();
}

static NSRect ClampToVisible(NSRect f, NSRect visible)
{
	if (NSMaxX(f) > NSMaxX(visible))
		f.origin.x = NSMaxX(visible) - f.size.width;
	if (f.origin.x < NSMinX(visible))
		f.origin.x = NSMinX(visible);
	if (NSMaxY(f) > NSMaxY(visible))
		f.origin.y = NSMaxY(visible) - f.size.height;
	if (f.origin.y < NSMinY(visible))
		f.origin.y = NSMinY(visible);
	return f;
}

static void RememberUserFrame(NSWindow *w)
{
	if (!LockActive(w) || [w inLiveResize] || [w isZoomed])
		return;
	const NSRect frame = [w frame];
	if (IsExact([w contentRectForFrameRect:frame].size))
		gUserFrame = frame;
}

// Live resize. AppKit proposes the size at the start of the drag plus the pointer's travel for the direction being dragged
// and the current size for the other one. A side sets the width, the top or bottom edge the height, and a corner goes to
// the point of the ratio's diagonal that is nearest to the pointer.
static NSSize PvzhWindowWillResize(id self, SEL _cmd, NSWindow *sender, NSSize frameSize)
{
	const NSSize size = gOrigWillResize != NULL ? gOrigWillResize(self, _cmd, sender, frameSize) : frameSize;
	if (!LockActive(sender))
		return size;
	const NSSize now = ContentSize(sender);
	const NSSize want = [sender contentRectForFrameRect:NSMakeRect(0, 0, size.width, size.height)].size;
	const double r = (double)gUW / gUH;
	double h;
	if (![sender inLiveResize])
		h = HeightInside(want);
	else
	{
		const bool dx = fabs(want.width - now.width) >= 0.5, dy = fabs(want.height - now.height) >= 0.5;
		if (dx && dy)
			gGrabX = gGrabY = true;
		const bool x = gGrabX || (!gGrabY && dx), y = gGrabY || (!gGrabX && dy);
		h = round(x && y ? (want.width * r + want.height) / (r * r + 1) : (x ? want.width / r : want.height));
	}
	return FrameSizeForHeight(sender, ClampHeight(h, MaxHeight(sender, [sender screen])));
}

static NSRect PvzhWindowWillUseStandardFrame(id self, SEL _cmd, NSWindow *sender, NSRect defaultFrame)
{
	NSRect frame = gOrigStandardFrame != NULL ? gOrigStandardFrame(self, _cmd, sender, defaultFrame) : defaultFrame;
	if (!LockActive(sender))
		return frame;
	NSRect result = ZoomedFrame(sender, frame);
	NSScreen *screen = [sender screen];
	if (screen != nil && NSContainsRect([screen visibleFrame], frame))
		result.origin.x = round(NSMidX([screen visibleFrame]) - result.size.width / 2);
	return result;
}

// Zoom in: remember where to come back to. Unzoom: return to the last windowed exact frame that was not zoomed.
static BOOL PvzhWindowShouldZoom(id self, SEL _cmd, NSWindow *sender, NSRect newFrame)
{
	const BOOL zoom = gOrigShouldZoom != NULL ? gOrigShouldZoom(self, _cmd, sender, newFrame) : YES;
	if (!zoom || !LockActive(sender))
		return zoom;
	if (![sender isZoomed])
	{
		RememberUserFrame(sender);
		return YES;
	}
	if (NSIsEmptyRect(gUserFrame))
		return YES;
	NSRect target = gUserFrame;
	NSScreen *screen = [sender screen];
	if (screen != nil)
	{
		const double h = [sender contentRectForFrameRect:target].size.height;
		const NSSize s = FrameSizeForHeight(sender, ClampHeight(h, MaxHeight(sender, screen)));
		target.origin.y = NSMaxY(target) - s.height;
		target.size = s;
		target = ClampToVisible(target, [screen visibleFrame]);
	}
	if (NSEqualRects(target, [sender frame]))
		return YES;
	[sender setFrame:target display:YES];
	Log("aspect unzoom to %gx%g", [sender contentRectForFrameRect:target].size.width,
		[sender contentRectForFrameRect:target].size.height);
	return NO;
}

static const char *DelegateMethodTypes(SEL sel, Method existing)
{
	if (existing != NULL)
		return method_getTypeEncoding(existing);
	struct objc_method_description d = protocol_getMethodDescription(@protocol(NSWindowDelegate), sel, NO, YES);
	return d.types;
}

static void InstallDelegateHooks(NSWindow *w)
{
	id delegate = [w delegate];
	if (delegate == nil)
	{
		Log("aspect: the window has no delegate; a live resize is corrected at its end");
		return;
	}
	Class cls = [delegate class];
	const SEL resizeSel = @selector(windowWillResize:toSize:);
	const SEL standardSel = @selector(windowWillUseStandardFrame:defaultFrame:);
	const SEL zoomSel = @selector(windowShouldZoom:toFrame:);
	// Only methods the class itself defines are wrapped; an inherited one (none for GodotWindowDelegate) is called
	// through the wrapper's original pointer as well.
	Method resize = class_getInstanceMethod(cls, resizeSel);
	Method standard = class_getInstanceMethod(cls, standardSel);
	Method zoom = class_getInstanceMethod(cls, zoomSel);
	const char *resizeTypes = DelegateMethodTypes(resizeSel, resize);
	const char *standardTypes = DelegateMethodTypes(standardSel, standard);
	const char *zoomTypes = DelegateMethodTypes(zoomSel, zoom);
	if (resizeTypes == NULL || standardTypes == NULL || zoomTypes == NULL)
	{
		Log("aspect: no NSWindowDelegate method types; a live resize is corrected at its end");
		return;
	}
	gOrigWillResize = resize != NULL ? (WillResizeFn)method_getImplementation(resize) : NULL;
	gOrigStandardFrame = standard != NULL ? (StandardFrameFn)method_getImplementation(standard) : NULL;
	gOrigShouldZoom = zoom != NULL ? (ShouldZoomFn)method_getImplementation(zoom) : NULL;
	class_replaceMethod(cls, resizeSel, (IMP)PvzhWindowWillResize, resizeTypes);
	class_replaceMethod(cls, standardSel, (IMP)PvzhWindowWillUseStandardFrame, standardTypes);
	class_replaceMethod(cls, zoomSel, (IMP)PvzhWindowShouldZoom, zoomTypes);
	// AppKit caches which optional delegate methods exist when the delegate is set.
	if (resize == NULL || standard == NULL || zoom == NULL)
	{
		[w setDelegate:nil];
		[w setDelegate:delegate];
	}
	Log("aspect: hooks on %s (windowWillResize:toSize: %s, windowWillUseStandardFrame:defaultFrame: %s, "
		"windowShouldZoom:toFrame: %s)", class_getName(cls), resize ? "wrapped" : "added",
		standard ? "wrapped" : "added", zoom ? "wrapped" : "added");
}

#pragma mark - Window memory

// Godot opens the window at 810x450 points in the middle of the screen every time. It comes back where it was left
// instead: the frame is put in place just before Godot orders the window front for the first time, so nothing is seen to
// move and the first picture already has the right size. Stored in the app's preferences as "left top height zoomed"
// (points; the content height). A fullscreen frame is never stored; for a zoomed window the frame to return to is.
static NSString *const kFrameKey = @"PvzhWindow";
static NSString *gStoredFrame;

// Test runs (PVZH_TEST_SCRIPT) neither read nor write the player's window: they have a store of their own, and use it
// only with PVZH_TEST_WINDOW_MEMORY=1.
static NSUserDefaults *Preferences(void)
{
	static NSUserDefaults *prefs;
	static bool done;
	if (!done)
	{
		done = true;
		if (!gTest)
			prefs = [NSUserDefaults standardUserDefaults];
		else if (getenv("PVZH_TEST_WINDOW_MEMORY") != NULL)
			prefs = [[NSUserDefaults alloc] initWithSuiteName:@"local.pvzmac.hybrid.test"];
	}
	return prefs;
}

static void StoreFrame(NSWindow *w)
{
	if (!LockActive(w) || [w inLiveResize])
		return;
	RememberUserFrame(w);
	if (NSIsEmptyRect(gUserFrame))
		return;
	NSString *s = [NSString stringWithFormat:@"%g %g %g %d", NSMinX(gUserFrame), NSMaxY(gUserFrame),
		[w contentRectForFrameRect:gUserFrame].size.height, [w isZoomed] ? 1 : 0];
	if ([s isEqualToString:gStoredFrame] || Preferences() == nil)
		return;
	gStoredFrame = s;
	[Preferences() setObject:s forKey:kFrameKey];
	[Preferences() synchronize];		// the game may end without closing its window (mac_system.gd)
	Log("window memory: stored '%s'", [s UTF8String]);
}

static void RestoreFrame(NSWindow *w)
{
	double left, top, height;
	int zoomed;
	NSString *s = [Preferences() stringForKey:kFrameKey];
	if (s == nil || sscanf([s UTF8String], "%lf %lf %lf %d", &left, &top, &height, &zoomed) != 4 || !(height >= 1))
		return;
	// The screen that has the middle of the title bar; if that one is gone, the main screen.
	const NSPoint handle = NSMakePoint(left + SizeForHeight(height).width / 2, top - 10);
	NSScreen *screen = [NSScreen mainScreen];
	for (NSScreen *q in [NSScreen screens])
		if (NSPointInRect(handle, [q frame]))
			screen = q;
	if (screen == nil)
		return;
	const NSRect visible = [screen visibleFrame];
	const NSSize size = FrameSizeForHeight(w, ClampHeight(round(height), MaxHeight(w, screen)));
	gUserFrame = ClampToVisible(NSMakeRect(left, top - size.height, size.width, size.height), visible);
	gStoredFrame = s;
	[w setFrame:zoomed ? ZoomedFrame(w, visible) : gUserFrame display:NO];
	Log("window memory: '%s' restored as %gx%g at %g,%g", [s UTF8String], [w frame].size.width, [w frame].size.height,
		[w frame].origin.x, [w frame].origin.y);
}

#pragma mark - Aspect lock, sizes set by others

// A window whose size settled at another shape (a tile, another program, another screen) shrinks to the largest size of
// the right shape inside it.
static bool Snap(void)
{
	NSWindow *w = gWindow;
	const NSRect frame = [w frame];
	const NSRect content = [w contentRectForFrameRect:frame];
	const double cw = content.size.width, ch = content.size.height;
	NSScreen *screen = [w screen];
	if (screen == nil)
		screen = [NSScreen mainScreen];

	if (IsExact(content.size))
	{
		// Left as it is (also when it is larger than the screen, e.g. Godot's initial window).
		StoreFrame(w);
		return false;
	}
	const double maxH = MaxHeight(w, screen);
	const double h = ClampHeight(HeightInside(content.size), maxH);

	// A frame at two or more edges of the visible area was placed there by window tiling.
	const NSRect visible = screen != nil ? [screen visibleFrame] : NSZeroRect;
	const bool atLeft = screen != nil && fabs(NSMinX(frame) - NSMinX(visible)) <= kTileMargin;
	const bool atRight = screen != nil && fabs(NSMaxX(frame) - NSMaxX(visible)) <= kTileMargin;
	const bool atBottom = screen != nil && fabs(NSMinY(frame) - NSMinY(visible)) <= kTileMargin;
	const bool atTop = screen != nil && fabs(NSMaxY(frame) - NSMaxY(visible)) <= kTileMargin;
	const bool tile = (int)atLeft + (int)atRight + (int)atBottom + (int)atTop >= 2;

	// Oscillation guard: something that puts the same size back after each snap wins after kMaxAttemptsPerSize snaps;
	// the size is tried again after a pause that doubles each time.
	const double t = Now();
	if (NSEqualSizes(content.size, gAttemptFrom) && t - gLastAttemptTime < kAttemptWindowSeconds)
	{
		if (gAttempts >= kMaxAttemptsPerSize)
		{
			if (gRetries < kMaxRetries)
			{
				gRetryAt = t + gRetryDelay;
				Log("aspect: %gx%g keeps coming back: left as it is, trying again in %gs", cw, ch, gRetryDelay);
				gRetryDelay *= 2;
				gRetries++;
			}
			else
				Log("aspect: %gx%g keeps coming back: left as it is until the size changes", cw, ch);
			return false;
		}
		gAttempts++;
	}
	else
	{
		if (t - gLastAttemptTime >= kAttemptWindowSeconds)
		{
			gRetries = 0;
			gRetryDelay = kFirstRetrySeconds;
		}
		gAttemptFrom = content.size;
		gAttempts = 1;
	}
	gLastAttemptTime = t;
	gRetryAt = 0;

	// Keep the top edge and the horizontal centre (in a tile: the tile's edges), inside the visible area.
	NSRect target;
	target.size = FrameSizeForHeight(w, h);
	target.origin.x = round(NSMidX(frame) - target.size.width / 2);
	target.origin.y = NSMaxY(frame) - target.size.height;
	if (tile)
	{
		if (atLeft && !atRight)
			target.origin.x = NSMinX(frame);
		else if (atRight && !atLeft)
			target.origin.x = NSMaxX(frame) - target.size.width;
		if (atBottom && !atTop)
			target.origin.y = NSMinY(frame);
	}
	if (screen != nil)
		target = ClampToVisible(target, visible);
	[w setFrame:target display:YES];
	const NSSize now = ContentSize(w);
	Log("aspect: snap %gx%g -> %gx%g (max height %g, %sattempt %d)", cw, ch, now.width, now.height, maxH,
		tile ? "tile, " : "", gAttempts);
	return true;
}

static void AspectUpdate(void)
{
	NSWindow *w = gWindow;
	if (w == nil || !gLockInstalled)
		return;
	if (gRetryAt > 0 && !gPending && Now() >= gRetryAt)
	{
		gRetryAt = 0;
		gAttempts = kMaxAttemptsPerSize - 1;
		gLastAttemptTime = Now();
		gPending = true;
		gPendingSince = gLastAttemptTime - kSettleSeconds;
	}
	if (!gPending)
		return;
	if (!LockActive(w) || [w inLiveResize] || [w isMiniaturized] || ![w isVisible])
		return;
	if ([NSEvent pressedMouseButtons] != 0)		// the user may still be moving the window (to a tile, a display)
		return;
	if (Now() - gPendingSince < kSettleSeconds)
		return;
	gPending = false;
	Snap();
}

@interface PvzhAspectObserver : NSObject
@end

@implementation PvzhAspectObserver
- (void)sizeChanged:(NSNotification *)n
{
	(void)n;
	MarkPending();
}
- (void)liveResizeBegins:(NSNotification *)n
{
	(void)n;
	const NSPoint p = [NSEvent mouseLocation];
	const NSRect f = [gWindow frame];
	gGrabX = p.x < NSMinX(f) + kGrabZone || p.x > NSMaxX(f) - kGrabZone;
	gGrabY = p.y < NSMinY(f) + kGrabZone || p.y > NSMaxY(f) - kGrabZone;
}
- (void)willEnterOrExitFullScreen:(NSNotification *)n
{
	(void)n;
	gFullscreenTransition = true;
	gTransitionStart = Now();
}
- (void)didEnterFullScreen:(NSNotification *)n
{
	(void)n;
	gFullscreenTransition = false;
	Log("aspect: fullscreen entered (content %gx%g)", ContentSize(gWindow).width, ContentSize(gWindow).height);
}
- (void)didExitFullScreen:(NSNotification *)n
{
	(void)n;
	gFullscreenTransition = false;
	MarkPending();
	Log("aspect: fullscreen exited (content %gx%g)", ContentSize(gWindow).width, ContentSize(gWindow).height);
}
- (void)windowWillClose:(NSNotification *)n
{
	(void)n;
	StoreFrame(gWindow);
	[Preferences() synchronize];
	[[NSNotificationCenter defaultCenter] removeObserver:self];
	[gTimer invalidate];
	gTimer = nil;
	gWindow = nil;
	gWindowGone = true;
	gPending = false;
}
@end

static void InstallLock(NSWindow *w)
{
	const NSSize c = ContentSize(w);
	const NSSize minSize = [w contentMinSize];
	gMinH = fmax(gMinH, ceil(fmax(minSize.height, minSize.width * gUH / gUW)));
	if (c.height < gMinH)
		gMinH = fmax(1, floor(c.height));

	if (gObserver == nil)
		gObserver = [[PvzhAspectObserver alloc] init];
	NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
	[nc addObserver:gObserver selector:@selector(sizeChanged:) name:NSWindowDidResizeNotification object:w];
	[nc addObserver:gObserver selector:@selector(liveResizeBegins:) name:NSWindowWillStartLiveResizeNotification object:w];
	[nc addObserver:gObserver selector:@selector(sizeChanged:) name:NSWindowDidEndLiveResizeNotification object:w];
	[nc addObserver:gObserver selector:@selector(sizeChanged:) name:NSWindowDidMoveNotification object:w];
	[nc addObserver:gObserver selector:@selector(sizeChanged:) name:NSWindowDidChangeScreenNotification object:w];
	[nc addObserver:gObserver selector:@selector(sizeChanged:) name:NSApplicationDidChangeScreenParametersNotification
		object:nil];
	[nc addObserver:gObserver selector:@selector(willEnterOrExitFullScreen:) name:NSWindowWillEnterFullScreenNotification
		object:w];
	[nc addObserver:gObserver selector:@selector(willEnterOrExitFullScreen:) name:NSWindowWillExitFullScreenNotification
		object:w];
	[nc addObserver:gObserver selector:@selector(didEnterFullScreen:) name:NSWindowDidEnterFullScreenNotification
		object:w];
	[nc addObserver:gObserver selector:@selector(didExitFullScreen:) name:NSWindowDidExitFullScreenNotification
		object:w];

	InstallDelegateHooks(w);
	gLockInstalled = true;
	gFullscreenTransition = false;
	if (!IsExact(c))
		MarkPending();
	Log("aspect: installed, content %gx%g, ratio %d:%d, height %g to %g", c.width, c.height, gUW, gUH, gMinH,
		MaxHeight(w, [w screen]));
}

#pragma mark - Main window discovery

static bool ReadWindowId(NSWindow *w, long *out)
{
	Ivar iv = class_getInstanceVariable(object_getClass(w), "window_id");
	if (iv == NULL)
		return false;
	const char *type = ivar_getTypeEncoding(iv);
	const char *base = (const char *)(__bridge void *)w + ivar_getOffset(iv);
	if (type == NULL)
		return false;
	switch (type[0])
	{
		case 'i': *out = *(const int *)base; return true;
		case 'I': *out = *(const unsigned int *)base; return true;
		case 'q': *out = (long)*(const long long *)base; return true;
		case 'l': *out = *(const long *)base; return true;
		default: return false;
	}
}

static NSWindow *FindMainWindow(void)
{
	Class godotWindow = objc_getClass("GodotWindow");
	NSWindow *fallback = nil;
	for (NSWindow *w in [NSApp windows])
	{
		if (godotWindow != Nil && ![w isKindOfClass:godotWindow])
			continue;
		if (![w isVisible])
			continue;
		long wid = -1;
		if (ReadWindowId(w, &wid))
		{
			if (wid == 0)
				return w;
			continue;
		}
		if (fallback == nil && ([w styleMask] & NSWindowStyleMaskTitled) != 0)
			fallback = w;
	}
	return fallback;
}

static void InstallViewTrace(NSView *view);
static bool gTraceOn;
static void InstallCursorKeeperSwizzle(void);
static void InstallCursorKeeperView(NSWindow *w);
static void KeepCursor(void);
static void InstallFullscreenBarWindow(NSWindow *w);
static void InstallQuitEvent(void);
static void InstallFullscreenMenuItem(void);

static void Tick(void)
{
	if (gWindow == nil)
	{
		if (gWindowGone)
			return;
		NSWindow *w = FindMainWindow();
		if (w == nil)
			return;
		gWindow = w;
		const NSRect f = [w frame];
		const NSSize c = ContentSize(w);
		Log("main window %s: frame %g,%g %gx%g, content %gx%g pt, backing scale %g, delegate %s", class_getName([w class]),
			f.origin.x, f.origin.y, f.size.width, f.size.height, c.width, c.height, [w backingScaleFactor],
			[w delegate] ? class_getName([[w delegate] class]) : "none");
		if (!gLockDisabled)
			InstallLock(w);
		else
		{
			// Still watch for the window closing so gWindow never dangles.
			if (gObserver == nil)
				gObserver = [[PvzhAspectObserver alloc] init];
			[[NSNotificationCenter defaultCenter] addObserver:gObserver selector:@selector(windowWillClose:)
				name:NSWindowWillCloseNotification object:w];
			Log("aspect lock disabled (PVZH_NO_ASPECT_LOCK)");
		}
		if (!gLockDisabled)
			[[NSNotificationCenter defaultCenter] addObserver:gObserver selector:@selector(windowWillClose:)
				name:NSWindowWillCloseNotification object:w];
		InstallCursorKeeperView(w);
		InstallFullscreenBarWindow(w);
		InstallQuitEvent();
		InstallFullscreenMenuItem();
		if (gTraceOn)
			InstallViewTrace([w contentView]);
		return;
	}
	AspectUpdate();
	KeepCursor();
}

static int gBootTries;
static void InstallIsolation(void);
static bool gIsolate;

static void Bootstrap(void)
{
	// Never create NSApplication here: Godot creates its own subclass (GodotApplication) during startup.
	if (NSApp == nil)
	{
		if (++gBootTries < 3000)
			dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
				Bootstrap();
			});
		return;
	}
	if (gTest && gIsolate)
		InstallIsolation();
	gTimer = [NSTimer timerWithTimeInterval:0.05 repeats:YES block:^(NSTimer *t) {
		(void)t;
		Tick();
	}];
	[[NSRunLoop mainRunLoop] addTimer:gTimer forMode:NSRunLoopCommonModes];
}

#pragma mark - Cursor keeper

// The game uses custom cursors (the white enlarged arrow from addons/awesome_custom_cursor, set through Godot's
// Input.set_custom_mouse_cursor -> -[NSCursor set] in DisplayServerMacOS). On macOS, AppKit's tracking-area and window
// cursor handling switches the displayed cursor back to the system arrow afterwards, while Godot only calls -set again
// when the shape changes, so the white arrow showed only as a brief flicker on shape changes (seed packets, almanac).
// The keeper remembers the cursor Godot itself last set (a -set called directly from the engine binary) and, while the
// pointer is inside the game window's content, substitutes it synchronously for any other cursor AppKit tries to set
// (inset, so AppKit's window-edge resize cursors are left alone; not while the window is inactive or being resized).
// PVZH_NO_CURSOR_KEEP=1 turns it off.
// Two more things defeat a plain -set (both seen in a diagnostic run with a sampler of the displayed cursor):
//  1. The window server shows the system arrow again on its own, without any NSCursor call in the app, for example
//     when the app finishes activating. AppKit still believes the game's cursor is current, so -set returns early and
//     the arrow stays until the cursor shape changes. The keeper therefore watches the window server's cursor seed
//     (CGSCurrentCursorSeed, bumped on every displayed-cursor change) and, when it moved without the keeper's own
//     cursor reaching the screen, re-sends the game's cursor with -forceSet.
//  2. Godot keeps one NSCursor per cursor shape, and the addon gives several shapes the same picture. Moving across
//     controls with different shapes switched the displayed cursor between identical-looking objects many times a
//     second. Engine cursors are folded onto one object per picture and hotspot, so those switches no longer reach the
//     window server.
// While AppKit shows a window-edge resize override cursor (+_setOverrideCursor:type: with a cursor) the keeper stays
// out of the way, so the resize cursors at the window border keep working.
//  3. While another program records the screen and watches the pointer (seen with an agent that operates the computer,
//     capturing through ScreenCaptureKit), the window server shows the system arrow again
//     after every pointer movement, again without any call in the game. The main-thread restore only runs between
//     Godot frames, so the arrow stayed up for a frame or more after each movement and the two cursors flickered. A
//     small guard thread watches the seed every 0.25 ms while the pointer moves and puts the game's cursor back
//     before the next display refresh in most cases. It acts only on changes that did not come from this process
//     (every NSCursor call here records the seed it produced, under the same lock the guard uses), only while the
//     pointer is in the game content with no other window above it there, and only in the state the main thread
//     confirmed within the last 0.1 s (active key window, no live resize, no AppKit override cursor), so a loading
//     or hung main thread and a just-deactivated app are left alone. PVZH_NO_CURSOR_GUARD=1 turns the thread off.
//     Even restored within ~1 ms, the arrow still reached the screen on some refreshes (measured: 539 arrow/white
//     switches in 6 s of movement during such a recording). So once the guard sees such resets in a row
//     (3 within 0.5 s), the soft cursor takes over: the hardware cursor is hidden while the pointer is over the game
//     content and the game's cursor picture is drawn in a transparent, click-through child window above the game,
//     moved by the guard thread (Core Animation, explicit transactions) as soon as the pointer moves. Whatever the
//     window server then does to the hidden hardware cursor is invisible. It ends, and the hardware cursor is shown
//     again, when the pointer leaves the content, the app is deactivated, a fullscreen transition or live resize
//     starts, or no reset has been seen for kSoftHold seconds. PVZH_NO_SOFT_CURSOR=1 turns this part off;
//     PVZH_SOFT_CURSOR_TEST=1 uses it whenever allowed, without resets (for testing it).
typedef void (*CursorSetFn)(id, SEL);
typedef void (*OverrideFn)(id, SEL, id, long);
typedef int (*CursorSeedFn)(void);
static CursorSetFn gOrigCursorSet, gOrigReallySet, gOrigForceSet;
static OverrideFn gOrigSetOverride;
static CursorSeedFn gCursorSeed;
static NSCursor *gWantedCursor;		// written and read with gCursorMutex held
static bool gCursorKeepOff;
static atomic_bool gOverrideActive;	// AppKit override cursor (edge resize, split-view divider) on screen (read by the guard)
static atomic_long gOverrideType;
static atomic_int gShownSeed = -1;	// window-server cursor seed right after the game's cursor last reached the screen
static atomic_int gOwnSetSeed = -1;	// seed right after any NSCursor set in this process returned
// Serialises AppKit's cursor state (the current-cursor global that -_reallySet retains and releases) between the main
// thread and the guard thread. Recursive: -forceSet calls -set, which calls -_reallySet.
static pthread_mutex_t gCursorMutex = PTHREAD_RECURSIVE_MUTEX_INITIALIZER;
static _Atomic double gLastPointerMove;	// CACurrentMediaTime of the last move/drag event the game view received
static long gRestores;
// Soft cursor (see 3. above). gSoftLayer is created once on the main thread before gSoftOn is first set and never
// released; the guard thread only moves it.
static const double kSoftHold = 60.0;	// seconds without a window-server reset before the hardware cursor returns
static bool gSoftOff;					// PVZH_NO_SOFT_CURSOR=1
static bool gSoftForce;					// PVZH_SOFT_CURSOR_TEST=1: soft cursor whenever allowed (tests only)
static NSWindow *gSoftWindow;
static CALayer *gSoftLayer;
static NSCursor *gSoftCursor;			// picture currently in gSoftLayer (main thread)
static atomic_bool gSoftOn;			// overlay shown and hardware cursor hidden
static atomic_long gSoftWid = -1;		// the overlay's window number (excluded from "window above the game" checks)
static _Atomic double gLastStorm;		// CACurrentMediaTime of the last burst of window-server resets
static CGPoint gSoftOrigin, gSoftHot;	// content top-left (window-list coordinates) and hotspot; under gGuardLock
static CGFloat gSoftHeight, gSoftImageHeight;	// content and picture heights in points; under gGuardLock
static atomic_int gHwHides;			// CGDisplayHideCursor calls not yet balanced by SoftShowHardware (any thread)
static atomic_bool gSoftTransition;		// a fullscreen enter/exit animation is running (own observers)
static CGFloat gSoftScale;				// backing scale of the picture in gSoftLayer (main thread)
static const void *gMainBase;
static NSMutableArray<NSCursor *> *gCanonical;	// one engine cursor per distinct picture + hotspot
static char gFingerprintKey;

static bool CalledFromEngine(void *returnAddress)
{
	Dl_info info;
	return gMainBase != NULL && dladdr(returnAddress, &info) && info.dli_fbase == gMainBase;
}

static bool PointerInGameContent(void)
{
	NSWindow *w = gWindow;
	if (w == nil || ![NSApp isActive] || ![w isKeyWindow] || [w inLiveResize])
		return false;
	if ([w isMiniaturized])
		return false;
	NSView *content = [w contentView];
	if (content == nil)
		return false;
	const NSPoint inWindow = [w mouseLocationOutsideOfEventStream];
	const NSPoint p = [content convertPoint:inWindow fromView:nil];
	// Windowed: leave a 6 pt border to AppKit's window-edge resize cursors. Fullscreen has no resize border, and an inset
	// would only leave a strip along the screen edges where the system arrow could stay.
	const CGFloat inset = ([w styleMask] & NSWindowStyleMaskFullScreen) != 0 ? 0.0 : 6.0;
	const NSRect inner = NSInsetRect([content bounds], inset, inset);
	if (!NSPointInRect(p, inner))
		return false;
	// Not when another window (a panel, notification or another app's window) is over the game at that point.
	const NSInteger at = [NSWindow windowNumberAtPoint:[NSEvent mouseLocation] belowWindowWithWindowNumber:0];
	return at == [w windowNumber] || (gSoftOn && at == gSoftWid);
}

static NSData *CursorFingerprint(NSCursor *c)
{
	NSData *fp = objc_getAssociatedObject(c, &gFingerprintKey);
	if (fp != nil)
		return fp;
	NSMutableData *d = [NSMutableData data];
	const NSPoint hot = [c hotSpot];
	const NSSize size = [[c image] size];
	const double head[4] = {hot.x, hot.y, size.width, size.height};
	[d appendBytes:head length:sizeof head];
	NSData *tiff = [[c image] TIFFRepresentation];
	if (tiff != nil)
		[d appendData:tiff];
	objc_setAssociatedObject(c, &gFingerprintKey, d, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	return d;
}

// The first engine cursor seen with this picture and hotspot (a custom cursor from Godot is only replaced by another
// object when its image changes, so the list stays a handful long).
static NSCursor *CanonicalCursor(NSCursor *c)
{
	if (gCanonical == nil)
		gCanonical = [NSMutableArray array];
	NSData *fp = CursorFingerprint(c);
	for (NSCursor *k in gCanonical)
		if (k == c || [CursorFingerprint(k) isEqualToData:fp])
			return k;
	if ([gCanonical count] >= 64)
		[gCanonical removeObjectAtIndex:0];
	[gCanonical addObject:c];
	return c;
}

static int CursorSeed(void)
{
	return gCursorSeed != NULL ? gCursorSeed() : -1;
}

// Called with gCursorMutex held, right after an original NSCursor method returned; before = the seed just before it.
// Only a call that actually changed what the window server shows is recorded: -set returns early when AppKit believes
// the cursor is already current, and recording the seed then would mark a window-server arrow as the game's cursor.
static void NoteShown(id cursor, int before)
{
	const int seed = CursorSeed();
	if (seed == before)
		return;
	gOwnSetSeed = seed;
	if (cursor == gWantedCursor)
		gShownSeed = seed;
}

// Re-send the game's cursor when the window server is showing something else (seed moved since the game's cursor last
// reached the screen) while the pointer is over the game.
// -forceSet is only [self set] on current AppKit, so the restore re-enters PvzhCursorSet (which calls KeepCursor), and
// while an AppKit override cursor is active -set only records the cursor without reaching the window server. Hence the
// re-entrancy guard and recording the seed before the restore: a restore AppKit suppresses is not repeated.
static void KeepCursor(void)
{
	static bool busy;
	if (busy || gCursorKeepOff || gWantedCursor == nil || gOrigForceSet == NULL || gCursorSeed == NULL || gOverrideActive)
		return;
	if (gCursorSeed() == gShownSeed || !PointerInGameContent())
		return;
	busy = true;
	pthread_mutex_lock(&gCursorMutex);
	gShownSeed = gCursorSeed();
	gOrigForceSet(gWantedCursor, NSSelectorFromString(@"forceSet"));
	gShownSeed = gOwnSetSeed = gCursorSeed();
	pthread_mutex_unlock(&gCursorMutex);
	busy = false;
	if (gLog && (++gRestores <= 20 || gRestores % 100 == 0))
		Log("cursor: window server showed another cursor over the game, restored (%ld)", gRestores);
}

static bool SubstituteCursor(id self)
{
	return !gCursorKeepOff && !gOverrideActive && gWantedCursor != nil && self != gWantedCursor &&
		PointerInGameContent();
}

// AppKit also changes the cursor below -set: cursor-rect and tracking-area code and +_clearOverrideCursorAndSetArrow call
// the private -_reallySet (and -forceSet) directly. Guard those too. The engine's own -set passes through here with
// self == gWantedCursor.
// Off the main thread (AppKit internals, never the guard, which calls the original directly) the hooks only pass
// through: the substitution checks use window state that belongs to the main thread.
static void PvzhCursorReallySet(id self, SEL _cmd)
{
	pthread_mutex_lock(&gCursorMutex);
	if (pthread_main_np() && SubstituteCursor(self))
		self = gWantedCursor;
	const int before = CursorSeed();
	gOrigReallySet(self, _cmd);
	NoteShown(self, before);
	pthread_mutex_unlock(&gCursorMutex);
}

static void PvzhCursorForceSet(id self, SEL _cmd)
{
	pthread_mutex_lock(&gCursorMutex);
	if (pthread_main_np() && SubstituteCursor(self))
		self = gWantedCursor;
	const int before = CursorSeed();
	gOrigForceSet(self, _cmd);
	NoteShown(self, before);
	pthread_mutex_unlock(&gCursorMutex);
}

// Mirrors AppKit's rule (+[NSCursor _setOverrideCursor:type:]): a cursor always installs the override; nil clears it only
// for type 0 or the type that installed it (edge resizing uses 1 on every mouse move, the split-view divider 2).
static void PvzhSetOverrideCursor(id self, SEL _cmd, id cursor, long type)
{
	if (cursor != nil)
	{
		gOverrideActive = true;
		gOverrideType = type;
	}
	else if (type == 0 || type == gOverrideType)
	{
		gOverrideActive = false;
		gOverrideType = 0;
	}
	gOrigSetOverride(self, _cmd, cursor, type);
	if (!gOverrideActive)
		KeepCursor();
}

static void PvzhCursorSet(id self, SEL _cmd)
{
	const bool fromEngine = CalledFromEngine(__builtin_return_address(0));
	if (!pthread_main_np())
	{
		pthread_mutex_lock(&gCursorMutex);
		const int before = CursorSeed();
		gOrigCursorSet(self, _cmd);
		NoteShown(self, before);
		pthread_mutex_unlock(&gCursorMutex);
		return;
	}
	pthread_mutex_lock(&gCursorMutex);
	if (fromEngine)
	{
		NSCursor *c = CanonicalCursor((NSCursor *)self);
		if (gWantedCursor != c)
		{
			gWantedCursor = c;
			if (gLog)
				Log("cursor: engine set %.0fx%.0f cursor", [[c image] size].width, [[c image] size].height);
		}
		self = c;
	}
	else if (gLog)
		Log("cursor: AppKit set %.0fx%.0f cursor", [[(NSCursor *)self image] size].width,
			[[(NSCursor *)self image] size].height);
	if (!fromEngine && SubstituteCursor(self))
	{
		// AppKit tries to reset the cursor (tracking areas / cursor rects on mouse moves, key-window changes) while the
		// pointer is over the game: show the game's cursor instead of letting the system arrow through for a frame.
		// Correcting it afterwards (the first version) made both cursors flicker while the mouse moved.
		self = gWantedCursor;
	}
	const int before = CursorSeed();
	gOrigCursorSet(self, _cmd);
	NoteShown(self, before);
	pthread_mutex_unlock(&gCursorMutex);
	KeepCursor();
}

typedef void (*ViewEventFn)(id, SEL, NSEvent *);
static ViewEventFn gOrigMoved, gOrigDragged, gOrigCursorUpdate, gOrigEntered;
static void PvzhViewMoved(id self, SEL _cmd, NSEvent *e)
{
	gLastPointerMove = CACurrentMediaTime();
	if (gOrigMoved)
		gOrigMoved(self, _cmd, e);
	KeepCursor();
}
static void PvzhViewDragged(id self, SEL _cmd, NSEvent *e)
{
	gLastPointerMove = CACurrentMediaTime();
	if (gOrigDragged)
		gOrigDragged(self, _cmd, e);
	KeepCursor();
}
static void PvzhViewCursorUpdate(id self, SEL _cmd, NSEvent *e) { if (gOrigCursorUpdate) gOrigCursorUpdate(self, _cmd, e); KeepCursor(); }
static void PvzhViewEntered(id self, SEL _cmd, NSEvent *e) { if (gOrigEntered) gOrigEntered(self, _cmd, e); KeepCursor(); }

static void HookViewSelector(Class cls, SEL sel, IMP replacement, ViewEventFn *orig)
{
	Method m = class_getInstanceMethod(cls, sel);
	if (m == NULL)
		return;
	*orig = (ViewEventFn)method_getImplementation(m);
	// Add on the concrete class (the method may be inherited); replace if the class defines it itself.
	if (!class_addMethod(cls, sel, replacement, method_getTypeEncoding(m)))
		*orig = (ViewEventFn)class_replaceMethod(cls, sel, replacement, method_getTypeEncoding(m));
}

static void InstallCursorKeeperSwizzle(void)
{
	const char *off = getenv("PVZH_NO_CURSOR_KEEP");
	gCursorKeepOff = off != NULL && atoi(off) != 0;
	if (gCursorKeepOff)
		return;
	// The engine image is the one MH_EXECUTE image (image index 0 is not reliable with DYLD_INSERT_LIBRARIES).
	for (uint32_t i = 0; i < _dyld_image_count(); i++)
	{
		const struct mach_header *h = _dyld_get_image_header(i);
		if (h != NULL && h->filetype == MH_EXECUTE)
		{
			gMainBase = h;
			break;
		}
	}
	Method m = class_getInstanceMethod([NSCursor class], @selector(set));
	if (m != NULL)
		gOrigCursorSet = (CursorSetFn)method_setImplementation(m, (IMP)PvzhCursorSet);
	m = class_getInstanceMethod([NSCursor class], NSSelectorFromString(@"_reallySet"));
	if (m != NULL)
		gOrigReallySet = (CursorSetFn)method_setImplementation(m, (IMP)PvzhCursorReallySet);
	m = class_getInstanceMethod([NSCursor class], NSSelectorFromString(@"forceSet"));
	if (m != NULL)
		gOrigForceSet = (CursorSetFn)method_setImplementation(m, (IMP)PvzhCursorForceSet);
	m = class_getClassMethod([NSCursor class], NSSelectorFromString(@"_setOverrideCursor:type:"));
	if (m != NULL)
		gOrigSetOverride = (OverrideFn)method_setImplementation(m, (IMP)PvzhSetOverrideCursor);
	gCursorSeed = (CursorSeedFn)dlsym(RTLD_DEFAULT, "CGSCurrentCursorSeed");
	if (gCursorSeed == NULL)
		Log("cursor: CGSCurrentCursorSeed not found, window-server resets are not repaired");
}

// What the guard thread may do until the main thread's next keeper tick (window-list coordinates: top-left origin).
typedef struct
{
	bool armed;
	CGRect content;			// game content (inset as in PointerInGameContent)
	CGRect screen;			// the window's screen
	CGWindowID window;
	double stamp;			// CACurrentMediaTime of the main-thread update; older than 0.1 s counts as not armed
} CursorGuardState;
static CursorGuardState gGuard;
static os_unfair_lock gGuardLock = OS_UNFAIR_LOCK_INIT;

static void UpdateCursorGuard(void)
{
	CursorGuardState s = {0};
	NSWindow *w = gWindowGone ? nil : gWindow;
	NSView *content = [w contentView];
	if (!gCursorKeepOff && gWantedCursor != nil && !gOverrideActive && content != nil && [NSApp isActive] &&
		[w isKeyWindow] && ![w inLiveResize] && ![w isMiniaturized] && [w screen] != nil)
	{
		const CGFloat inset = ([w styleMask] & NSWindowStyleMaskFullScreen) != 0 ? 0.0 : 6.0;
		const NSRect r = [w convertRectToScreen:[content convertRect:NSInsetRect([content bounds], inset, inset) toView:nil]];
		const NSRect sf = [[w screen] frame];
		const CGFloat flip = NSMaxY([[[NSScreen screens] firstObject] frame]);
		s.content = CGRectMake(NSMinX(r), flip - NSMaxY(r), NSWidth(r), NSHeight(r));
		s.screen = CGRectMake(NSMinX(sf), flip - NSMaxY(sf), NSWidth(sf), NSHeight(sf));
		s.window = (CGWindowID)[w windowNumber];
		s.stamp = CACurrentMediaTime();
		s.armed = true;
	}
	os_unfair_lock_lock(&gGuardLock);
	gGuard = s;
	os_unfair_lock_unlock(&gGuardLock);
}

// True when a window above the game (any process, including our own title bar and menus) contains q. Whole-display
// overlays (MenuBarAgent and the Dock keep one each), cursor-level and invisible windows are not obstacles.
static bool GuardWindowAbove(const CursorGuardState *s, CGPoint q)
{
	CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenAboveWindow, s->window);
	if (list == NULL)
		return true;
	const int cursorLevel = CGWindowLevelForKey(kCGCursorWindowLevelKey);
	bool above = false;
	for (NSDictionary *d in (__bridge NSArray *)list)
	{
		CGRect b;
		if ([d[(__bridge id)kCGWindowLayer] intValue] >= cursorLevel || [d[(__bridge id)kCGWindowAlpha] doubleValue] <= 0 ||
			!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)d[(__bridge id)kCGWindowBounds], &b) ||
			CGRectContainsRect(b, s->screen) || [d[(__bridge id)kCGWindowNumber] longValue] == gSoftWid)
			continue;
		if (CGRectContainsPoint(b, q))
		{
			above = true;
			break;
		}
	}
	CFRelease(list);
	return above;
}

typedef int (*MainConnectionFn)(void);
typedef CGError (*CursorLocationFn)(int, CGPoint *);
static MainConnectionFn gMainConnection;
static CursorLocationFn gCursorLocation;

// The pointer in window-list coordinates (top-left origin), from any thread.
static CGPoint PointerLocation(void)
{
	CGPoint p;
	if (gCursorLocation != NULL && gMainConnection != NULL && gCursorLocation(gMainConnection(), &p) == kCGErrorSuccess)
		return p;
	CGEventRef e = CGEventCreate(NULL);
	p = e != NULL ? CGEventGetLocation(e) : CGPointZero;
	if (e != NULL)
		CFRelease(e);
	return p;
}

static void SoftShowHardware(void);

// Any thread: put the soft cursor's hotspot on p.
static void SoftPlace(CGPoint p)
{
	os_unfair_lock_lock(&gGuardLock);
	const CGPoint o = gSoftOrigin, h = gSoftHot;
	const CGFloat height = gSoftHeight, imageHeight = gSoftImageHeight;
	os_unfair_lock_unlock(&gGuardLock);
	[CATransaction begin];
	[CATransaction setDisableActions:YES];
	// The view's layer has its origin at the bottom left (AppKit manages its geometryFlipped); anchorPoint is (0, 0),
	// so position is the picture's bottom-left corner.
	gSoftLayer.position = CGPointMake(p.x - o.x - h.x, height - (p.y - o.y - h.y) - imageHeight);
	[CATransaction commit];
}

static void *CursorGuardThread(void *unused)
{
	(void)unused;
	pthread_setname_np("PvzhCursorGuard");
	const SEL reallySet = NSSelectorFromString(@"_reallySet");
	int lastSeen = gCursorSeed();
	long restores = 0;
	double prevRestore[2] = {0, 0};
	CGPoint lastSoft = CGPointMake(-1e9, -1e9);
	double lastSoftMove = 0;
	for (;;)
	{
		@autoreleasepool
		{
			os_unfair_lock_lock(&gGuardLock);
			const CursorGuardState s = gGuard;
			os_unfair_lock_unlock(&gGuardLock);
			const double now = CACurrentMediaTime();
			// A main thread that has not confirmed the state for 0.1 s is loading or hung (the window server may show
			// the busy cursor) or the app was just deactivated: stay out of the way until it updates again.
			const bool armed = s.armed && now - s.stamp < 0.1;
			if (gSoftOn && atomic_load(&gHwHides) > 0)
			{
				const CGPoint p = PointerLocation();
				if (!armed || !CGRectContainsPoint(s.content, p))
				{
					// The pointer left the game, or the main thread is stalled: show the hardware cursor now rather
					// than at the next Godot frame (the main thread then removes the overlay).
					[CATransaction begin];
					[CATransaction setDisableActions:YES];
					gSoftLayer.hidden = YES;
					[CATransaction commit];
					SoftShowHardware();
				}
				else if (!CGPointEqualToPoint(p, lastSoft))
				{
					lastSoft = p;
					lastSoftMove = now;
					SoftPlace(p);
				}
			}
			else
				lastSoft = CGPointMake(-1e9, -1e9);
			const int seed = gCursorSeed();
			if (!armed || seed == lastSeen || seed == gOwnSetSeed || seed == gShownSeed)
			{
				lastSeen = seed;
				// Fast only while the pointer moves over the active game; otherwise 4 ms (the main thread's 8 ms keeper
				// still runs as before).
				// The soft cursor follows the pointer from here, so it is polled fast while shown.
				const bool moving = now - gLastPointerMove < 0.3 || now - lastSoftMove < 0.3;
				usleep(gSoftOn ? (moving ? 250 : 2000) : !armed ? 20000 : moving ? 250 : 4000);
				continue;
			}
			lastSeen = seed;
			const CGPoint p = PointerLocation();
			if (!CGRectContainsPoint(s.content, p) || GuardWindowAbove(&s, p))
				continue;
			bool restored = false;
			int after = -1;
			pthread_mutex_lock(&gCursorMutex);
			// Re-check under the lock: a main-thread set that just returned has recorded its seed by now.
			const int current = gCursorSeed();
			NSCursor *c = gWantedCursor;
			if (c != nil && !gOverrideActive && current != gOwnSetSeed && current != gShownSeed)
			{
				gOrigReallySet(c, reallySet);
				gShownSeed = gOwnSetSeed = after = gCursorSeed();
				restored = true;
			}
			pthread_mutex_unlock(&gCursorMutex);
			// Not a fresh read: a reset landing right after the restore must still be seen as a change.
			lastSeen = restored ? after : current;
			if (restored)
			{
				// The third reset within 0.5 s hands over to the soft cursor; while it is shown, every further reset of
				// the hidden hardware cursor keeps it.
				if (now - prevRestore[0] < 0.5 || gSoftOn)
					gLastStorm = now;
				prevRestore[0] = prevRestore[1];
				prevRestore[1] = now;
				if (gLog && (++restores <= 20 || restores % 500 == 0))
					Log("cursor guard: window server showed another cursor over the game, restored off the main thread (%ld)",
						restores);
			}
		}
	}
	return NULL;
}

// Any thread: show the hardware cursor again (balances every hide of the soft cursor).
static void SoftShowHardware(void)
{
	for (int n = atomic_exchange(&gHwHides, 0); n > 0; n--)
		CGDisplayShowCursor(kCGNullDirectDisplay);
}

// Main thread, every keeper tick: decide whether the soft cursor is shown, and keep its picture, frame and the hidden
// hardware cursor up to date.
static void UpdateSoftCursor(void)
{
	NSWindow *w = gWindowGone ? nil : gWindow;
	NSView *content = [w contentView];
	const bool want = !gSoftOff && !gCursorKeepOff && content != nil && gWantedCursor != nil && !gOverrideActive &&
		(gSoftForce || CACurrentMediaTime() - gLastStorm < kSoftHold) && [NSApp isActive] && [w isKeyWindow] && ![w inLiveResize] &&
		![w isMiniaturized] && !InFullscreenTransition() && !gSoftTransition && PointerInGameContent();
	// The guard thread showed the hardware cursor (pointer left, main thread stalled): finish leaving here; it is
	// entered again on the next tick if still wanted.
	if (!want || (gSoftOn && atomic_load(&gHwHides) == 0))
	{
		if (gSoftOn)
		{
			gSoftOn = false;
			gSoftLayer.hidden = YES;
			if ([gSoftWindow parentWindow] != nil)
				[[gSoftWindow parentWindow] removeChildWindow:gSoftWindow];
			[gSoftWindow orderOut:nil];
			SoftShowHardware();
			gShownSeed = -1;			// let the keeper put the game's hardware cursor back
			KeepCursor();
			Log("cursor: soft cursor off, hardware cursor shown");
		}
		return;
	}
	const NSRect frame = [w convertRectToScreen:[content convertRect:[content bounds] toView:nil]];
	if (gSoftWindow == nil)
	{
		gSoftWindow = [[NSWindow alloc] initWithContentRect:frame styleMask:NSWindowStyleMaskBorderless
			backing:NSBackingStoreBuffered defer:NO];
		[gSoftWindow setReleasedWhenClosed:NO];
		[gSoftWindow setOpaque:NO];
		[gSoftWindow setBackgroundColor:[NSColor clearColor]];
		[gSoftWindow setHasShadow:NO];
		[gSoftWindow setIgnoresMouseEvents:YES];
		// Keep it out of other programs' screenshots and recordings (a screen-reading agent should not see a second
		// pointer); the test switch leaves it visible to screenshots so tests can check it.
		if (!gSoftForce)
			[gSoftWindow setSharingType:NSWindowSharingNone];
		[gSoftWindow setAnimationBehavior:NSWindowAnimationBehaviorNone];
		[gSoftWindow setCollectionBehavior:NSWindowCollectionBehaviorFullScreenAuxiliary |
			NSWindowCollectionBehaviorIgnoresCycle | NSWindowCollectionBehaviorTransient];
		NSView *v = [gSoftWindow contentView];
		[v setWantsLayer:YES];
		gSoftLayer = [CALayer layer];
		gSoftLayer.anchorPoint = CGPointZero;
		gSoftLayer.hidden = YES;
		[[v layer] addSublayer:gSoftLayer];
	}
	if (!NSEqualRects([gSoftWindow frame], frame))
		[gSoftWindow setFrame:frame display:NO];
	const CGFloat flip = NSMaxY([[[NSScreen screens] firstObject] frame]);
	NSCursor *c = gWantedCursor;
	const CGFloat scale = [w backingScaleFactor];
	bool moved = !NSEqualPoints(NSMakePoint(gSoftOrigin.x, gSoftOrigin.y), NSMakePoint(NSMinX(frame), flip - NSMaxY(frame))) ||
		gSoftHeight != NSHeight(frame);
	if (gSoftCursor != c || gSoftScale != scale)
	{
		NSImage *im = [c image];
		NSRect r = NSMakeRect(0, 0, [im size].width, [im size].height);
		NSAffineTransform *t = [NSAffineTransform transform];
		[t scaleBy:scale];
		CGImageRef cg = r.size.width > 0 && r.size.height > 0 ?
			[im CGImageForProposedRect:&r context:nil hints:@{NSImageHintCTM: t}] : NULL;
		if (cg == NULL)
		{
			// No picture to draw: never hide the hardware cursor for an empty overlay.
			if (gSoftOn)
				SoftShowHardware();
			return;
		}
		gSoftCursor = c;
		gSoftScale = scale;
		moved = true;
		[CATransaction begin];
		[CATransaction setDisableActions:YES];
		gSoftLayer.bounds = CGRectMake(0, 0, [im size].width, [im size].height);
		gSoftLayer.contentsScale = scale;
		gSoftLayer.contents = (__bridge id)cg;
		[CATransaction commit];
	}
	os_unfair_lock_lock(&gGuardLock);
	gSoftOrigin = CGPointMake(NSMinX(frame), flip - NSMaxY(frame));
	gSoftHot = NSPointToCGPoint([c hotSpot]);
	gSoftHeight = NSHeight(frame);
	gSoftImageHeight = [[c image] size].height;
	os_unfair_lock_unlock(&gGuardLock);
	if (gSoftOn && moved)
		SoftPlace(PointerLocation());		// a new picture, hotspot or frame while the pointer rests
	if (!gSoftOn)
	{
		if ([gSoftWindow parentWindow] != w)
			[w addChildWindow:gSoftWindow ordered:NSWindowAbove];
		[gSoftWindow orderFront:nil];
		gSoftWid = [gSoftWindow windowNumber];
		SoftPlace(PointerLocation());
		[CATransaction begin];
		[CATransaction setDisableActions:YES];
		gSoftLayer.hidden = NO;
		[CATransaction commit];
		CGDisplayHideCursor(kCGNullDirectDisplay);
		atomic_fetch_add(&gHwHides, 1);
		gSoftOn = true;
		Log("cursor: window-server resets in a row, soft cursor on (hardware cursor hidden over the game)");
	}
}

static void InstallCursorKeeperView(NSWindow *w)
{
	static bool installed;
	if (installed || gCursorKeepOff || w == nil || [w contentView] == nil)
		return;
	installed = true;
	Class cls = [[w contentView] class];
	HookViewSelector(cls, @selector(mouseMoved:), (IMP)PvzhViewMoved, &gOrigMoved);
	HookViewSelector(cls, @selector(mouseDragged:), (IMP)PvzhViewDragged, &gOrigDragged);
	HookViewSelector(cls, @selector(cursorUpdate:), (IMP)PvzhViewCursorUpdate, &gOrigCursorUpdate);
	HookViewSelector(cls, @selector(mouseEntered:), (IMP)PvzhViewEntered, &gOrigEntered);
	// The 50 ms Tick is too slow to hide a window-server reset while the pointer rests; check the seed every 8 ms
	// (one shared-memory read when nothing changed).
	NSTimer *t = [NSTimer timerWithTimeInterval:0.008 repeats:YES block:^(NSTimer *timer) {
		(void)timer;
		KeepCursor();
		UpdateCursorGuard();
		UpdateSoftCursor();
	}];
	[[NSRunLoop mainRunLoop] addTimer:t forMode:NSRunLoopCommonModes];
	NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
	for (NSString *name in @[NSWindowWillEnterFullScreenNotification, NSWindowWillExitFullScreenNotification])
		[nc addObserverForName:name object:w queue:nil usingBlock:^(NSNotification *n) {
			(void)n;
			gSoftTransition = true;
			UpdateSoftCursor();		// leave the soft cursor before the Space animation
		}];
	for (NSString *name in @[NSWindowDidEnterFullScreenNotification, NSWindowDidExitFullScreenNotification,
			@"NSWindowDidFailToEnterFullScreenNotification", @"NSWindowDidFailToExitFullScreenNotification"])
		[nc addObserverForName:name object:w queue:nil usingBlock:^(NSNotification *n) {
			(void)n;
			gSoftTransition = false;
		}];
	const char *noSoft = getenv("PVZH_NO_SOFT_CURSOR");
	gSoftOff = noSoft != NULL && atoi(noSoft) != 0;
	const char *forceSoft = getenv("PVZH_SOFT_CURSOR_TEST");
	gSoftForce = forceSoft != NULL && atoi(forceSoft) != 0;
	gMainConnection = (MainConnectionFn)dlsym(RTLD_DEFAULT, "CGSMainConnectionID");
	gCursorLocation = (CursorLocationFn)dlsym(RTLD_DEFAULT, "CGSGetCurrentCursorLocation");
	const char *noGuard = getenv("PVZH_NO_CURSOR_GUARD");
	bool guard = gCursorSeed != NULL && gOrigReallySet != NULL && !(noGuard != NULL && atoi(noGuard) != 0);
	if (guard)
	{
		pthread_attr_t attr;
		pthread_attr_init(&attr);
		pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INTERACTIVE, 0);
		pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
		pthread_t thread;
		guard = pthread_create(&thread, &attr, CursorGuardThread, NULL) == 0;
		pthread_attr_destroy(&attr);
	}
	if (!guard)
		gSoftOff = true;		// the soft cursor is started and moved by the guard thread
	Log("cursor keeper on (%s; guard thread %s, soft cursor %s)", class_getName(cls), guard ? "on" : "off",
		gSoftOff ? "off" : "on");
}

#pragma mark - Fullscreen title bar

// The game switches to fullscreen with Godot's WINDOW_MODE_FULLSCREEN (0.34: native fullscreen with an auto-hiding menu
// bar and Dock). In WINDOW_MODE_EXCLUSIVE_FULLSCREEN Godot sets [NSApp setPresentationOptions:HideDock | HideMenuBar]:
// moving the pointer to the top of the screen reveals nothing then, and the only way back is the game's own settings.
// Like in browsers and most Mac apps, the hidden menu bar and the window's title bar (close, minimize, leave fullscreen)
// should slide in when the pointer reaches the top edge:
//  - the "hide menu bar" presentation option becomes "auto-hide menu bar" (the menu bar and title bar appear on demand;
//    the Dock stays hidden so it cannot slide over the game at the bottom edge);
//  - after leaving fullscreen through the title bar (or a failed attempt to enter it), the options are reset to the
//    default. Godot only resets them when
//    the game itself leaves fullscreen (its update_presentation_mode() returns early while the window still counts as
//    exclusive), so without this the Dock and menu bar would stay hidden in windowed mode;
//  - AppKit disables the minimize button in fullscreen. It is enabled on the game window, and minimizing from
//    fullscreen first leaves fullscreen, then minimizes the window to the Dock (restoring gives the windowed game).
// The game's own fullscreen setting follows the window (hybrid_mac/mac_system.gd). PVZH_NO_FULLSCREEN_TITLEBAR=1 turns all
// of this off.
typedef void (*SetPresentationFn)(id, SEL, NSApplicationPresentationOptions);
typedef BOOL (*CanMiniaturizeFn)(id, SEL, BOOL, BOOL);
typedef void (*SenderFn)(id, SEL, id);
static SetPresentationFn gOrigSetPresentation;
static CanMiniaturizeFn gOrigCanMiniaturize;
static BOOL (*gOrigItemDisabled)(id, SEL, id);
static SenderFn gOrigMiniaturize, gOrigPerformMiniaturize;
static bool gFsBarOff;
static bool gMiniaturizeAfterExit;
static double gMiniaturizeRequestedAt;
static id gFsBarObserver;

static NSApplicationPresentationOptions AutoHideOptions(NSApplicationPresentationOptions o)
{
	if (o & NSApplicationPresentationHideMenuBar)
		o = (o & ~NSApplicationPresentationHideMenuBar) | NSApplicationPresentationAutoHideMenuBar;
	// AppKit requires an auto-hiding menu bar to come with a hidden or auto-hiding Dock.
	if ((o & NSApplicationPresentationAutoHideMenuBar) &&
		!(o & (NSApplicationPresentationHideDock | NSApplicationPresentationAutoHideDock)))
		o |= NSApplicationPresentationAutoHideDock;
	return o;
}

static void PvzhSetPresentationOptions(id self, SEL _cmd, NSApplicationPresentationOptions o)
{
	const NSApplicationPresentationOptions mapped = gFsBarOff ? o : AutoHideOptions(o);
	if (mapped != o)
		Log("fullscreen: presentation options 0x%lx -> 0x%lx (menu bar and title bar on demand)", (unsigned long)o,
			(unsigned long)mapped);
	gOrigSetPresentation(self, _cmd, mapped);
}

static bool IsFullscreen(NSWindow *w)
{
	return w != nil && ([w styleMask] & NSWindowStyleMaskFullScreen) != 0;
}

static BOOL PvzhCanMiniaturize(id self, SEL _cmd, BOOL checkMask, BOOL forButton)
{
	if (self == gWindow && IsFullscreen(self))
		return YES;
	return gOrigCanMiniaturize(self, _cmd, checkMask, forButton);
}

// macOS 27 asks once more, for the button itself.
static BOOL PvzhItemDisabled(id self, SEL _cmd, id item)
{
	if (self == gWindow && IsFullscreen(self) && [item respondsToSelector:@selector(action)] &&
		([item action] == @selector(miniaturize:) || [item action] == @selector(performMiniaturize:)))
		return NO;
	return gOrigItemDisabled(self, _cmd, item);
}

static bool MinimizeFromFullscreen(NSWindow *w)
{
	// A request older than a transition takes was dropped by AppKit (toggleFullScreen: is ignored while a fullscreen
	// transition runs, and then no exit notification arrives): forget it.
	if (gMiniaturizeAfterExit && Now() - gMiniaturizeRequestedAt > kTransitionTimeoutSeconds)
		gMiniaturizeAfterExit = false;
	if (w != gWindow || !IsFullscreen(w) || gMiniaturizeAfterExit)
		return false;
	Log("fullscreen: minimize requested, leaving fullscreen first");
	gMiniaturizeAfterExit = true;
	gMiniaturizeRequestedAt = Now();
	[w toggleFullScreen:nil];
	return true;
}

static void PvzhMiniaturize(id self, SEL _cmd, id sender)
{
	if (!MinimizeFromFullscreen(self))
		gOrigMiniaturize(self, _cmd, sender);
}

static void PvzhPerformMiniaturize(id self, SEL _cmd, id sender)
{
	if (!MinimizeFromFullscreen(self))
		gOrigPerformMiniaturize(self, _cmd, sender);
}

// After a window left fullscreen (any path) or failed to enter it, once AppKit and Godot have handled the notification.
static void AfterFullscreenExit(void)
{
	if (gMiniaturizeAfterExit && Now() - gMiniaturizeRequestedAt > kTransitionTimeoutSeconds)
		gMiniaturizeAfterExit = false;
	bool anyFullscreen = false;
	for (NSWindow *w in [NSApp windows])
		anyFullscreen = anyFullscreen || IsFullscreen(w);
	if (!anyFullscreen && [NSApp presentationOptions] != NSApplicationPresentationDefault)
	{
		Log("fullscreen: left fullscreen, presentation options 0x%lx -> default",
			(unsigned long)[NSApp presentationOptions]);
		[NSApp setPresentationOptions:NSApplicationPresentationDefault];
	}
	if (gMiniaturizeAfterExit)
	{
		gMiniaturizeAfterExit = false;
		NSWindow *w = gWindow;
		// Give the exit animation and Godot's resize handling a moment, then minimize the windowed game.
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
			if (w != nil && w == gWindow && !IsFullscreen(w) && ![w isMiniaturized])
			{
				Log("fullscreen: minimizing after leaving fullscreen");
				[w miniaturize:nil];
			}
		});
	}
}

@interface PvzhFullscreenBarObserver : NSObject
@end
@implementation PvzhFullscreenBarObserver
- (void)didExit:(NSNotification *)n
{
	(void)n;
	dispatch_async(dispatch_get_main_queue(), ^{
		AfterFullscreenExit();
	});
}
- (void)cancelMinimize:(NSNotification *)n
{
	(void)n;
	gMiniaturizeAfterExit = false;		// an exit that failed, or a request dropped during the enter animation
}
- (void)failedToEnter:(NSNotification *)n
{
	(void)n;
	dispatch_async(dispatch_get_main_queue(), ^{
		gMiniaturizeAfterExit = false;
		AfterFullscreenExit();
	});
}
@end

static void HookWindowClassSelector(Class cls, SEL sel, IMP replacement, IMP *orig)
{
	Method m = class_getInstanceMethod(cls, sel);
	if (m == NULL)
		return;
	IMP inherited = method_getImplementation(m);
	if (class_addMethod(cls, sel, replacement, method_getTypeEncoding(m)))
		*orig = inherited;		// the window class inherited it: only the game window class changes
	else
		*orig = method_setImplementation(m, replacement);
}

// Reveal on demand, quickly and in one step.
// With HideDock | AutoHideMenuBar, macOS 26+ leaves the decision to show the fullscreen menu bar to MenuBarAgent (a
// separate process). It shows it only after the pointer has rested ~90 ms in the band above the game, restarts that
// wait on every movement inside the band, and sometimes misses an arrival completely, so players had to "hold" the
// pointer at the top. AppKit then slides the title bar in with an animation that only advances between Godot frames.
//  - Once the pointer has been in the band above the game for kRevealDwell (any movement), the agent is asked to
//    show the menu bar now, exactly what AppKit's own reveal gesture does. If we showed it, we ask for it to be
//    hidden once the pointer is well below the title bar (the agent sometimes stops tracking and leaves it up), never
//    while a menu is open. Nothing happens until the pointer has moved after entering fullscreen or reactivation.
//  - The title bar appears and disappears in one frame instead of a stuttering slide.
// Both use private AppKit methods checked by name and type encoding; anything missing turns that part off and the
// system behaviour (the agent's own rule) remains. PVZH_NO_FULLSCREEN_REVEAL=1 turns off only this part.
typedef BOOL (*RequestMenuBarFn)(id, SEL, BOOL, BOOL, BOOL *, id);
typedef void (*RevealTargetFn)(id, SEL, double, double, double);
typedef bool (*FeatureEnabledFn)(const char *, const char *);
static const double kRevealDwell = 0.10;			// seconds in the band before asking (0 = on entry)
static const double kRevealRetry = 0.10;			// a refused request (Space animation) is retried this often
static const CGFloat kRevealTitlebarAndMargin = 32 + 24;
static RevealTargetFn gOrigRevealTarget;
static SEL gRevealRequestSel;						// NULL: menu bar requests are off
static CFRunLoopObserverRef gRevealObserver;
static int gRevealMenusOpen;
static bool gRevealSettled, gRevealLive, gRevealArmed;
static bool gRevealOurs;		// we showed the menu bar and it is still up (cleared when AppKit hides it)
static bool gRevealAsked;		// a show request went out during this visit to the band
static NSPoint gRevealAnchor;
static double gRevealBandSince, gRevealLastTry;

static bool RevealRequest(BOOL visible, BOOL *already)
{
	*already = NO;
	@try
	{
		return ((RequestMenuBarFn)objc_msgSend)([NSMenu class], gRevealRequestSel, visible, NO, already, nil);
	}
	@catch (NSException *e)
	{
		Log("fullscreen reveal: request failed (%s), turning it off", [[e reason] UTF8String]);
		gRevealRequestSel = NULL;
		return false;
	}
}

// True when the menu bar must stay: a window above the game window (a menu, a status item's panel, a notification,
// from any process) lies under the pointer, another process has a menu or panel open that hangs from the top of this
// screen (a status item's menu stays open when the pointer leaves it; our own menus are counted by gRevealMenusOpen),
// or the window list cannot be read. Windows covering the whole display are transparent overlays.
static bool RevealBlockedByOtherWindow(NSWindow *w, NSPoint p, CGFloat topInset)
{
	CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenAboveWindow, (CGWindowID)[w windowNumber]);
	if (list == NULL)
		return true;
	const CGFloat flip = NSMaxY([[[NSScreen screens] firstObject] frame]);		// Cocoa -> window-list coordinates
	const CGPoint q = CGPointMake(p.x, flip - p.y);
	const NSRect sf = [[w screen] frame];
	const CGRect screenRect = CGRectMake(NSMinX(sf), flip - NSMaxY(sf), NSWidth(sf), NSHeight(sf));
	const int cursorLevel = CGWindowLevelForKey(kCGCursorWindowLevelKey);
	const int popUpLevel = CGWindowLevelForKey(kCGPopUpMenuWindowLevelKey);
	const int ownPid = getpid();
	bool blocked = false;
	for (NSDictionary *d in (__bridge NSArray *)list)
	{
		CGRect b;
		const int layer = [d[(__bridge id)kCGWindowLayer] intValue];
		if (layer >= cursorLevel || [d[(__bridge id)kCGWindowAlpha] doubleValue] <= 0 ||
			!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)d[(__bridge id)kCGWindowBounds], &b) ||
			CGRectContainsRect(b, screenRect) ||		// whole-display overlays (MenuBarAgent keeps one at layer 26)
			[d[(__bridge id)kCGWindowNumber] longValue] == gSoftWid)		// our soft cursor
			continue;
		const bool hangsFromTop = CGRectIntersectsRect(b, screenRect) && CGRectGetMinY(b) <= CGRectGetMinY(screenRect) + topInset + 8;
		if (CGRectContainsPoint(b, q) ||
			(layer >= popUpLevel && hangsFromTop && [d[(__bridge id)kCGWindowOwnerPID] intValue] != ownPid))
		{
			blocked = true;
			break;
		}
	}
	CFRelease(list);
	return blocked;
}

static void RevealCheck(void)
{
	NSWindow *w = gWindowGone ? nil : gWindow;
	if (gRevealRequestSel == NULL || !IsFullscreen(w))
	{
		gRevealLive = gRevealOurs = gRevealAsked = false;		// the fullscreen Space and its menu bar state are gone
		gRevealMenusOpen = 0;
		return;
	}
	NSScreen *screen = [w screen];
	// Not during the enter/exit animations (the window frame is not final, and the agent refuses requests anyway).
	if (!gRevealSettled || ![NSApp isActive] || ![w isOnActiveSpace] || screen == nil)
	{
		gRevealLive = false;					// keep gRevealOurs: hide it when we are back and the pointer is low
		return;
	}
	const NSPoint p = [NSEvent mouseLocation];
	const double t = CACurrentMediaTime();		// monotonic: a wall-clock step must not stall the timers
	if (!gRevealLive)
	{
		gRevealLive = true;
		gRevealAsked = false;
		gRevealArmed = false;
		gRevealAnchor = p;
		gRevealBandSince = 0;
	}
	const NSRect sf = [screen frame];
	const bool onScreen = p.x >= NSMinX(sf) && p.x < NSMaxX(sf) && p.y >= NSMinY(sf) && p.y <= NSMaxY(sf);
	// The black band above the game (notch displays), else the top 2 pt.
	const CGFloat bandBottom = MIN(NSMaxY([w frame]), NSMaxY(sf) - 2);
	// x limited to the game window: in a Split View tile the other half belongs to another app.
	const bool inBand = onScreen && p.y >= bandBottom && p.x >= NSMinX([w frame]) && p.x < NSMaxX([w frame]);
	if (!gRevealArmed)		// like the agent: no reveal for a pointer that was already up there and has not moved
		gRevealArmed = !inBand || fabs(p.x - gRevealAnchor.x) + fabs(p.y - gRevealAnchor.y) > 2;
	gRevealBandSince = inBand ? (gRevealBandSince > 0 ? gRevealBandSince : t) : 0;
	if (!inBand)
		gRevealAsked = false;
	if (t - gRevealLastTry < kRevealRetry)
		return;
	BOOL already = NO;
	// Once per visit to the band (a refused request, e.g. during a Space animation, is retried).
	if (inBand && gRevealArmed && !gRevealAsked && t - gRevealBandSince >= kRevealDwell &&
		[NSEvent pressedMouseButtons] == 0 && gRevealMenusOpen == 0)
	{
		gRevealLastTry = t;
		gRevealAsked = RevealRequest(YES, &already);
		if (gRevealAsked && !already)		// already: visible (the agent was faster, or the menu bar never hides)
		{
			gRevealOurs = true;
			Log("fullscreen reveal: menu bar requested");
		}
		return;
	}
	CGFloat topInset = MAX(NSMaxY(sf) - NSMaxY([w frame]), 24);
	if (@available(macOS 12.0, *))
		topInset = MAX(topInset, [screen safeAreaInsets].top);
	// Hide only over the game itself: not while any menu, panel or banner (ours or another app's, such as a status
	// item's menu) is under the pointer, nor while it is on another display.
	if (gRevealOurs && gRevealMenusOpen == 0 && onScreen && p.y < NSMaxY(sf) - topInset - kRevealTitlebarAndMargin)
	{
		gRevealLastTry = t;		// the window list is read at most every kRevealRetry
		if (!RevealBlockedByOtherWindow(w, p, topInset) && RevealRequest(NO, &already))
		{
			gRevealOurs = false;
			Log("fullscreen reveal: menu bar hide %s", already ? "not needed" : "requested");
		}
	}
}

static void InstallFullscreenReveal(void)
{
	const char *off = getenv("PVZH_NO_FULLSCREEN_REVEAL");
	if (off != NULL && atoi(off) != 0)
	{
		Log("fullscreen reveal off (PVZH_NO_FULLSCREEN_REVEAL)");
		return;
	}
	// Instant title bar.
	Class c = NSClassFromString(@"_NSFullScreenMenuBarCompanionController");
	SEL s = NSSelectorFromString(@"setMenuBarRevealTarget:toolbarRevealTarget:duration:");
	Method m = c ? class_getInstanceMethod(c, s) : NULL;
	Method inherited = c ? class_getInstanceMethod(class_getSuperclass(c), s) : NULL;
	if (m != NULL && m != inherited && strcmp(method_getTypeEncoding(m), "v40@0:8d16d24d32") == 0)
	{
		gOrigRevealTarget = (RevealTargetFn)method_getImplementation(m);
		method_setImplementation(m, imp_implementationWithBlock(^(id self, double menuBar, double toolbar, double d) {
			(void)d;
			if (menuBar <= 0.0)
				gRevealOurs = false;		// hidden (by the agent, a Space change or our request): nothing left to hide
			gOrigRevealTarget(self, s, menuBar, toolbar, 0.0);
		}));
	}
	// Menu bar requests: only where MenuBarAgent decides (the same feature flags AppKit's _NSMenuBarHasLiveActivities
	// checks). Elsewhere AppKit's in-process auto-show (4 pt edge, 50 ms) is used and the request would take an
	// untested legacy path.
	SEL r = NSSelectorFromString(@"_requestMenuBarVisibility:lock:alreadyInState:completionBlock:");
	Method rm = class_getClassMethod([NSMenu class], r);
	FeatureEnabledFn feature = (FeatureEnabledFn)dlsym(RTLD_DEFAULT, "_os_feature_enabled_impl");
	const bool agent = feature != NULL && (feature("MenuBar", "MenuBarQFA") || feature("MenuBar", "LiveActivitiesQFA"));
	if (agent && rm != NULL && strcmp(method_getTypeEncoding(rm), "B40@0:8B16B20^B24@?32") == 0)
		gRevealRequestSel = r;
	Log("fullscreen reveal: instant title bar %s, menu bar on band entry %s", gOrigRevealTarget ? "on" : "unavailable",
		gRevealRequestSel ? "on" : (agent ? "unavailable" : "not needed (no MenuBarAgent)"));
}

static void InstallFullscreenRevealWindow(NSWindow *w)
{
	if (gRevealRequestSel == NULL || gRevealObserver != NULL || w == nil)
		return;
	NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
	gRevealSettled = IsFullscreen(w);
	for (NSString *name in @[NSWindowWillEnterFullScreenNotification, NSWindowWillExitFullScreenNotification])
		[nc addObserverForName:name object:w queue:nil usingBlock:^(NSNotification *n) {
			(void)n;
			gRevealSettled = false;
		}];
	for (NSString *name in @[NSWindowDidEnterFullScreenNotification, @"NSWindowDidFailToExitFullScreenNotification"])
		[nc addObserverForName:name object:w queue:nil usingBlock:^(NSNotification *n) {
			(void)n;
			gRevealSettled = true;
			gRevealLive = false;			// start over: the pointer must move before a reveal
		}];
	// Any menu: the menu bar's, a status item's, a context menu. Never hide the menu bar under an open menu.
	[nc addObserverForName:NSMenuDidBeginTrackingNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
		(void)n;
		gRevealMenusOpen++;
	}];
	[nc addObserverForName:NSMenuDidEndTrackingNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
		(void)n;
		if (gRevealMenusOpen > 0)
			gRevealMenusOpen--;
	}];
	// After every main run-loop pass (Godot wakes the loop each frame; menu tracking runs in a common mode too).
	gRevealObserver = CFRunLoopObserverCreateWithHandler(NULL, kCFRunLoopBeforeWaiting, true, 1,
		^(CFRunLoopObserverRef o, CFRunLoopActivity a) {
			(void)o;
			(void)a;
			RevealCheck();
		});
	CFRunLoopAddObserver(CFRunLoopGetMain(), gRevealObserver, kCFRunLoopCommonModes);
}

static void InstallFullscreenBarSwizzle(void)
{
	const char *off = getenv("PVZH_NO_FULLSCREEN_TITLEBAR");
	gFsBarOff = off != NULL && atoi(off) != 0;
	if (gFsBarOff)
		return;
	Method m = class_getInstanceMethod([NSApplication class], @selector(setPresentationOptions:));
	if (m != NULL)
		gOrigSetPresentation = (SetPresentationFn)method_setImplementation(m, (IMP)PvzhSetPresentationOptions);
	InstallFullscreenReveal();
}

static void InstallFullscreenBarWindow(NSWindow *w)
{
	static bool installed;
	if (installed || gFsBarOff || w == nil)
		return;
	installed = true;
	// [w class], not object_getClass(w): the latter can be a KVO subclass that AppKit may swap out.
	Class cls = [w class];
	HookWindowClassSelector(cls, NSSelectorFromString(@"_canMiniaturizeCheckingMask:forButtonEnabledState:"),
		(IMP)PvzhCanMiniaturize, (IMP *)&gOrigCanMiniaturize);
	SEL disabled = NSSelectorFromString(@"_userInterfaceItemIsTemporarilyDisabled:");
	Method dm = class_getInstanceMethod(cls, disabled);
	if (dm != NULL && strcmp(method_getTypeEncoding(dm), "B24@0:8@16") == 0)
		HookWindowClassSelector(cls, disabled, (IMP)PvzhItemDisabled, (IMP *)&gOrigItemDisabled);
	HookWindowClassSelector(cls, @selector(miniaturize:), (IMP)PvzhMiniaturize, (IMP *)&gOrigMiniaturize);
	HookWindowClassSelector(cls, @selector(performMiniaturize:), (IMP)PvzhPerformMiniaturize,
		(IMP *)&gOrigPerformMiniaturize);
	gFsBarObserver = [[PvzhFullscreenBarObserver alloc] init];
	NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
	[nc addObserver:gFsBarObserver selector:@selector(didExit:) name:NSWindowDidExitFullScreenNotification object:w];
	[nc addObserver:gFsBarObserver selector:@selector(cancelMinimize:) name:@"NSWindowDidFailToExitFullScreenNotification"
		object:w];
	[nc addObserver:gFsBarObserver selector:@selector(cancelMinimize:) name:NSWindowDidEnterFullScreenNotification
		object:w];
	[nc addObserver:gFsBarObserver selector:@selector(failedToEnter:) name:@"NSWindowDidFailToEnterFullScreenNotification"
		object:w];
	Log("fullscreen title bar on (%s; minimize button %s)", class_getName(cls),
		gOrigCanMiniaturize != NULL ? "enabled in fullscreen" : "left to AppKit");
	InstallFullscreenRevealWindow(w);
}

#pragma mark - Menu item, quit event, first show

// Godot's menus have no fullscreen item, so Control-Command-F did nothing. AppKit changes the title in fullscreen.
static void InstallFullscreenMenuItem(void)
{
	NSMenu *menu = [NSApp windowsMenu];
	if (menu == nil || [menu indexOfItemWithTarget:nil andAction:@selector(toggleFullScreen:)] >= 0)
		return;
	NSMenuItem *item = [[NSMenuItem alloc]
		initWithTitle:[[NSBundle mainBundle] localizedStringForKey:@"Enter Full Screen" value:nil table:nil]
		action:@selector(toggleFullScreen:) keyEquivalent:@"f"];
	[item setKeyEquivalentModifierMask:NSEventModifierFlagControl | NSEventModifierFlagCommand];
	const NSInteger zoom = [menu indexOfItemWithTarget:nil andAction:@selector(performZoom:)];
	[menu insertItem:item atIndex:zoom >= 0 ? zoom + 1 : 0];
}

// Logging out, restarting and shutting down send the app a quit event. Godot refuses every termination and closes the
// game its own way instead (which saves); AppKit answers the event with "cancelled by the user", and macOS gives the
// logout up. So the event is handled here: the same request, but without that answer. macOS then waits for the process
// to end, which it does as soon as the game has saved.
@interface PvzhQuitEvent : NSObject
@end

@implementation PvzhQuitEvent
- (void)handle:(NSAppleEventDescriptor *)event withReply:(NSAppleEventDescriptor *)reply
{
	(void)event;
	(void)reply;
	Log("quit event");
	[NSApp terminate:nil];
}
@end

static void InstallQuitEvent(void)
{
	static PvzhQuitEvent *handler;
	handler = [[PvzhQuitEvent alloc] init];
	[[NSAppleEventManager sharedAppleEventManager] setEventHandler:handler andSelector:@selector(handle:withReply:)
		forEventClass:kCoreEventClass andEventID:kAEQuitApplication];
}

// Godot shows its main window for the first time: the moment to put it where it was left.
static SenderFn gOrigMakeKeyAndOrderFront;

static void PvzhMakeKeyAndOrderFront(id self, SEL _cmd, id sender)
{
	static bool done;
	long wid = -1;
	if (!done && ReadWindowId(self, &wid) && wid == 0)
	{
		done = true;
		RestoreFrame(self);
	}
	gOrigMakeKeyAndOrderFront(self, _cmd, sender);
}

static SenderFn gOrigToggleFullScreen;

static void PvzhRefuseFullScreen(id self, SEL _cmd, id sender)
{
	(void)self;
	(void)_cmd;
	(void)sender;
	TLog("  fullscreen refused (test run)");
}

static void InstallWindowClassHooks(void)
{
	Class cls = objc_getClass("GodotWindow");
	if (cls == Nil)
		return;
	if (!gLockDisabled)
		HookWindowClassSelector(cls, @selector(makeKeyAndOrderFront:), (IMP)PvzhMakeKeyAndOrderFront,
			(IMP *)&gOrigMakeKeyAndOrderFront);
	if (gTest && getenv("PVZH_TEST_ALLOW_FULLSCREEN") == NULL)
		HookWindowClassSelector(cls, @selector(toggleFullScreen:), (IMP)PvzhRefuseFullScreen,
			(IMP *)&gOrigToggleFullScreen);
}

#pragma mark - Test driver (PVZH_TEST_SCRIPT only)

typedef NSPoint (*MouseLocationFn)(id, SEL);
typedef NSUInteger (*PressedButtonsFn)(id, SEL);
typedef id (*NextDrawableFn)(id, SEL);

static MouseLocationFn gOrigMouseLocation;
static PressedButtonsFn gOrigPressedButtons;
static NextDrawableFn gOrigNextDrawable;
static volatile bool gVMouseValid;
static volatile double gVMouseX, gVMouseY;		// scripted pointer, screen coordinates (points, bottom-left origin)
static volatile NSUInteger gVButtons;			// scripted buttons (bit 0 left, bit 1 right)
static __unsafe_unretained NSWindow *gVOver;	// game window whose content holds the scripted pointer
// Scripted pointer events carry two device-dependent modifier bits that no device sets (0x0800 and 0x4000; AppKit
// re-creates posted events and keeps only 16 bits of the event number, but keeps the flags). Godot reads only the
// device-independent shift/control/option/command bits of mouse events.
static const NSEventModifierFlags kSyntheticFlags = 0x4800;
static NSInteger gEventNumber;
static char *gScript;
static bool gScriptFromFile;
static double gBaseW = 1080, gBaseH = 600;		// base viewport (PVZH_TEST_BASE=WxH)
static int gHoldMs = 80;						// click hold time (PVZH_TEST_CLICK_MS)

static NSPoint PvzhMouseLocation(id self, SEL _cmd)
{
	if (gVMouseValid)
		return NSMakePoint(gVMouseX, gVMouseY);
	return gOrigMouseLocation(self, _cmd);
}

static NSUInteger PvzhPressedMouseButtons(id self, SEL _cmd)
{
	return gOrigPressedButtons(self, _cmd) | gVButtons;
}

static id PvzhNextDrawable(id self, SEL _cmd)
{
	atomic_fetch_add(&gFrames, 1);
	return gOrigNextDrawable(self, _cmd);
}

static void InstallTestSwizzles(void)
{
	Class eventMeta = objc_getMetaClass("NSEvent");
	Method m = class_getInstanceMethod(eventMeta, @selector(mouseLocation));
	if (m != NULL)
		gOrigMouseLocation = (MouseLocationFn)method_setImplementation(m, (IMP)PvzhMouseLocation);
	m = class_getInstanceMethod(eventMeta, @selector(pressedMouseButtons));
	if (m != NULL)
		gOrigPressedButtons = (PressedButtonsFn)method_setImplementation(m, (IMP)PvzhPressedMouseButtons);
	Class metalLayer = objc_getClass("CAMetalLayer");
	m = metalLayer != Nil ? class_getInstanceMethod(metalLayer, @selector(nextDrawable)) : NULL;
	if (m != NULL)
		gOrigNextDrawable = (NextDrawableFn)method_setImplementation(m, (IMP)PvzhNextDrawable);
}

// PVZH_TEST_TRACE=1 (test mode only): log every mouse and key event Godot's content view receives.
typedef void (*ViewEventFn)(id, SEL, NSEvent *);
static struct
{
	SEL sel;
	ViewEventFn orig;
} gTrace[16];
static int gTraceCount;

static void PvzhTraceViewEvent(id self, SEL _cmd, NSEvent *e)
{
	ViewEventFn orig = NULL;
	for (int i = 0; i < gTraceCount; i++)
		if (gTrace[i].sel == _cmd)
			orig = gTrace[i].orig;
	const NSPoint p = [e locationInWindow];
	TLog("  view %s at window point %.1f,%.1f (buttons %lu)", sel_getName(_cmd), p.x, p.y,
		(unsigned long)[NSEvent pressedMouseButtons]);
	if (orig != NULL)
		orig(self, _cmd, e);
}

static void InstallViewTrace(NSView *view)
{
	static bool done;
	if (done || view == nil)
		return;
	done = true;
	Class cls = object_getClass(view);
	const char *names[] = { "mouseDown:", "mouseUp:", "mouseMoved:", "mouseDragged:", "rightMouseDown:",
		"rightMouseUp:", "mouseEntered:", "mouseExited:", "keyDown:", "keyUp:" };
	for (size_t i = 0; i < sizeof names / sizeof names[0] && gTraceCount < 16; i++)
	{
		const SEL sel = sel_registerName(names[i]);
		Method m = class_getInstanceMethod(cls, sel);
		if (m == NULL)
			continue;
		IMP inherited = method_getImplementation(m);
		ViewEventFn orig;
		if (class_addMethod(cls, sel, (IMP)PvzhTraceViewEvent, method_getTypeEncoding(m)))
			orig = (ViewEventFn)inherited;		// inherited from NSView: wrap it on this class only
		else
			orig = (ViewEventFn)method_setImplementation(m, (IMP)PvzhTraceViewEvent);
		gTrace[gTraceCount].sel = sel;
		gTrace[gTraceCount].orig = orig;
		gTraceCount++;
	}
	TLog("  tracing %d event methods of %s", gTraceCount, class_getName(cls));
}

// Test isolation (on by default in test mode, PVZH_TEST_ISOLATE=0 turns it off): pointer events from the real mouse
// never reach the game while a script runs. The game window runs in the background, and a user moving the real
// pointer across its visible part would otherwise send real enter/move/exit events between the scripted ones (Godot
// then believes the pointer left the window and stops hovering and clicking controls).
typedef void (*SendEventFn)(id, SEL, NSEvent *);
static SendEventFn gOrigSendEvent;
static long gDropped;

static void PvzhSendEvent(id self, SEL _cmd, NSEvent *e)
{
	if (gIsolate)
	{
		switch ([e type])
		{
			case NSEventTypeLeftMouseDown: case NSEventTypeLeftMouseUp: case NSEventTypeRightMouseDown:
			case NSEventTypeRightMouseUp: case NSEventTypeOtherMouseDown: case NSEventTypeOtherMouseUp:
			case NSEventTypeMouseMoved: case NSEventTypeLeftMouseDragged: case NSEventTypeRightMouseDragged:
			case NSEventTypeOtherMouseDragged:
				if (([e modifierFlags] & kSyntheticFlags) == kSyntheticFlags)
					break;
				// fall through: a real pointer event
			case NSEventTypeMouseEntered: case NSEventTypeMouseExited: case NSEventTypeScrollWheel:
			case NSEventTypeCursorUpdate:
				if (++gDropped <= 3 || gTraceOn)
					TLog("  dropped a real pointer event (type %ld)%s", (long)[e type],
						gDropped == 3 && !gTraceOn ? "; further drops are not logged" : "");
				return;
			default:
				break;
		}
	}
	gOrigSendEvent(self, _cmd, e);
}

static void InstallIsolation(void)
{
	Method m = class_getInstanceMethod(object_getClass(NSApp), @selector(sendEvent:));
	if (m == NULL)
		return;
	IMP inherited = method_getImplementation(m);
	if (class_addMethod(object_getClass(NSApp), @selector(sendEvent:), (IMP)PvzhSendEvent, method_getTypeEncoding(m)))
		gOrigSendEvent = (SendEventFn)inherited;
	else
		gOrigSendEvent = (SendEventFn)method_setImplementation(m, (IMP)PvzhSendEvent);
}

static void RunOnMain(void (^block)(void))
{
	dispatch_sync(dispatch_get_main_queue(), block);
}

static void SleepMs(double ms)
{
	if (ms > 0)
		usleep((useconds_t)(ms * 1000));
}

// Logical (base viewport) coordinates -> content points from the top-left of the window content, for stretch mode
// canvas_items with aspect keep_height: a wider window shows more width (scale from the height, x from the left
// edge), a narrower one is letterboxed (scale from the width, centred vertically).
static NSPoint LogicalToContent(NSWindow *w, double x, double y)
{
	const NSSize c = ContentSize(w);
	if (c.width / c.height >= gBaseW / gBaseH)
	{
		const double s = c.height / gBaseH;
		return NSMakePoint(x * s, y * s);
	}
	const double s = c.width / gBaseW;
	return NSMakePoint(x * s, (c.height - gBaseH * s) / 2 + y * s);
}

static NSWindow *OurWindowAt(NSPoint screen)
{
	for (NSWindow *w in [NSApp orderedWindows])
		if ([w isVisible] && ![w ignoresMouseEvents] && NSPointInRect(screen, [w frame]))
			return w;
	return nil;
}

static void SendEnterExit(NSWindow *w, NSPoint screen, bool entered)
{
	NSView *view = [w contentView];
	NSEvent *e = [NSEvent enterExitEventWithType:entered ? NSEventTypeMouseEntered : NSEventTypeMouseExited
		location:NSMakePoint(screen.x - NSMinX([w frame]), screen.y - NSMinY([w frame])) modifierFlags:0
		timestamp:[[NSProcessInfo processInfo] systemUptime] windowNumber:[w windowNumber] context:nil
		eventNumber:++gEventNumber trackingNumber:0 userData:NULL];
	if (entered && [view respondsToSelector:@selector(mouseEntered:)])
		[view mouseEntered:e];
	else if (!entered && [view respondsToSelector:@selector(mouseExited:)])
		[view mouseExited:e];
}

// The real pointer is somewhere else, so AppKit's tracking areas never report the scripted pointer entering or
// leaving a window, and Godot only hovers controls of a window it believes the pointer is in: send the content view
// of the game window (main window or a non-embedded popup) under the scripted pointer its enter/exit messages.
static void UpdateEnterExit(NSWindow *target, NSPoint screen)
{
	NSWindow *over = nil;
	if (target != nil && NSPointInRect(screen, [target contentRectForFrameRect:[target frame]]))
		over = target;
	if (over == gVOver)
		return;
	if (gVOver != nil && [[NSApp windows] containsObject:gVOver])
		SendEnterExit(gVOver, screen, false);
	gVOver = over;
	if (over != nil)
		SendEnterExit(over, screen, true);
}

enum { OpMove, OpLDown, OpLUp, OpRDown, OpRUp };

// Must run on the main thread. (cx, cy): content points from the top-left of the main window's content.
static void PostMouse(int op, double cx, double cy, NSInteger clicks)
{
	NSWindow *mainWindow = gWindow;
	if (mainWindow == nil)
	{
		TLog("  error: no game window");
		return;
	}
	const NSRect content = [mainWindow contentRectForFrameRect:[mainWindow frame]];
	const NSPoint screen = NSMakePoint(NSMinX(content) + cx, NSMaxY(content) - cy);
	NSWindow *target = OurWindowAt(screen);
	gVMouseX = screen.x;
	gVMouseY = screen.y;
	gVMouseValid = true;
	UpdateEnterExit(target, screen);
	if (target == nil)
		target = mainWindow;		// outside every game window (e.g. a resize border): address the main window

	NSEventType type;
	float pressure = 0;
	switch (op)
	{
		case OpLDown: gVButtons |= 1; type = NSEventTypeLeftMouseDown; pressure = 1; break;
		case OpLUp: gVButtons &= ~(NSUInteger)1; type = NSEventTypeLeftMouseUp; break;
		case OpRDown: gVButtons |= 2; type = NSEventTypeRightMouseDown; pressure = 1; break;
		case OpRUp: gVButtons &= ~(NSUInteger)2; type = NSEventTypeRightMouseUp; break;
		default:
			if (gVButtons & 1) { type = NSEventTypeLeftMouseDragged; pressure = 1; }
			else if (gVButtons & 2) { type = NSEventTypeRightMouseDragged; pressure = 1; }
			else type = NSEventTypeMouseMoved;
			break;
	}
	const NSPoint loc = NSMakePoint(screen.x - NSMinX([target frame]), screen.y - NSMinY([target frame]));
	NSEvent *e = [NSEvent mouseEventWithType:type location:loc modifierFlags:kSyntheticFlags
		timestamp:[[NSProcessInfo processInfo] systemUptime] windowNumber:[target windowNumber] context:nil
		eventNumber:++gEventNumber clickCount:op == OpMove ? 0 : clicks pressure:pressure];
	[NSApp postEvent:e atStart:NO];
}

static void MouseAt(bool logical, int op, double x, double y, NSInteger clicks)
{
	RunOnMain(^{
		NSWindow *w = gWindow;
		NSPoint p = NSMakePoint(x, y);
		if (logical && w != nil)
			p = LogicalToContent(w, x, y);
		PostMouse(op, p.x, p.y, clicks);
	});
}

static void Click(bool logical, bool right, double x, double y, int count)
{
	MouseAt(logical, OpMove, x, y, 0);
	SleepMs(50);
	for (int i = 1; i <= count; i++)
	{
		MouseAt(logical, right ? OpRDown : OpLDown, x, y, i);
		SleepMs(gHoldMs);
		MouseAt(logical, right ? OpRUp : OpLUp, x, y, i);
		if (i < count)
			SleepMs(60);
	}
}

static void Drag(bool logical, double x1, double y1, double x2, double y2, double ms)
{
	MouseAt(logical, OpMove, x1, y1, 0);
	SleepMs(50);
	MouseAt(logical, OpLDown, x1, y1, 1);
	SleepMs(50);
	const int steps = ms > 16 ? (int)(ms / 16) : 1;
	for (int i = 1; i <= steps; i++)
	{
		const double t = (double)i / steps;
		MouseAt(logical, OpMove, x1 + (x2 - x1) * t, y1 + (y2 - y1) * t, 0);
		SleepMs(ms / steps);
	}
	SleepMs(50);
	MouseAt(logical, OpLUp, x2, y2, 1);
}

// US ANSI virtual key codes for printable characters.
static const struct { char c; unsigned short code; } kKeyTable[] = {
	{ 'a', 0 }, { 's', 1 }, { 'd', 2 }, { 'f', 3 }, { 'h', 4 }, { 'g', 5 }, { 'z', 6 }, { 'x', 7 }, { 'c', 8 },
	{ 'v', 9 }, { 'b', 11 }, { 'q', 12 }, { 'w', 13 }, { 'e', 14 }, { 'r', 15 }, { 'y', 16 }, { 't', 17 },
	{ '1', 18 }, { '2', 19 }, { '3', 20 }, { '4', 21 }, { '6', 22 }, { '5', 23 }, { '=', 24 }, { '9', 25 },
	{ '7', 26 }, { '-', 27 }, { '8', 28 }, { '0', 29 }, { ']', 30 }, { 'o', 31 }, { 'u', 32 }, { '[', 33 },
	{ 'i', 34 }, { 'p', 35 }, { 'l', 37 }, { 'j', 38 }, { '\'', 39 }, { 'k', 40 }, { ';', 41 }, { '\\', 42 },
	{ ',', 43 }, { '/', 44 }, { 'n', 45 }, { 'm', 46 }, { '.', 47 }, { ' ', 49 }, { '`', 50 },
};

static NSString *CharactersForKeyCode(unsigned short code)
{
	unichar u = 0;
	switch (code)
	{
		case 36: u = '\r'; break;
		case 48: u = '\t'; break;
		case 51: u = 0x7f; break;
		case 53: u = 0x1b; break;
		case 76: u = 0x03; break;
		case 117: u = NSDeleteFunctionKey; break;
		case 123: u = NSLeftArrowFunctionKey; break;
		case 124: u = NSRightArrowFunctionKey; break;
		case 125: u = NSDownArrowFunctionKey; break;
		case 126: u = NSUpArrowFunctionKey; break;
		case 122: u = NSF1FunctionKey; break;
		case 120: u = NSF2FunctionKey; break;
		case 99: u = NSF3FunctionKey; break;
		case 118: u = NSF4FunctionKey; break;
		case 96: u = NSF5FunctionKey; break;
		case 97: u = NSF6FunctionKey; break;
		case 98: u = NSF7FunctionKey; break;
		case 100: u = NSF8FunctionKey; break;
		case 101: u = NSF9FunctionKey; break;
		case 109: u = NSF10FunctionKey; break;
		case 103: u = NSF11FunctionKey; break;
		case 111: u = NSF12FunctionKey; break;
		default:
			for (size_t i = 0; i < sizeof kKeyTable / sizeof kKeyTable[0]; i++)
				if (kKeyTable[i].code == code)
					u = (unichar)kKeyTable[i].c;
			break;
	}
	return u != 0 ? [NSString stringWithCharacters:&u length:1] : @"";
}

static void Key(unsigned short code, NSString *chars)
{
	for (int down = 1; down >= 0; down--)
	{
		RunOnMain(^{
			NSWindow *w = gWindow;
			if (w == nil)
			{
				TLog("  error: no game window");
				return;
			}
			NSEvent *e = [NSEvent keyEventWithType:down ? NSEventTypeKeyDown : NSEventTypeKeyUp location:NSZeroPoint
				modifierFlags:0 timestamp:[[NSProcessInfo processInfo] systemUptime] windowNumber:[w windowNumber]
				context:nil characters:chars charactersIgnoringModifiers:chars isARepeat:NO keyCode:code];
			// Key events go to the key window; a background test window gets them directly.
			if ([w isKeyWindow])
				[NSApp postEvent:e atStart:NO];
			else
				[w sendEvent:e];
		});
		if (down)
			SleepMs(60);
	}
}

static void LogWindow(const char *what)
{
	char line[512] = "no game window";
	char *out = line;
	RunOnMain(^{
		NSWindow *w = gWindow;
		if (w == nil)
			return;
		const NSRect f = [w frame];
		const NSSize c = ContentSize(w);
		snprintf(out, 512,
			"%s: frame %g,%g %gx%g pt, content %gx%g pt (%gx%g px), backing scale %g, ratio %.5f (%d:%d), "
			"lock %s, key %d, fullscreen %d, zoomed %d",
			what, f.origin.x, f.origin.y, f.size.width, f.size.height, c.width, c.height,
			c.width * [w backingScaleFactor], c.height * [w backingScaleFactor], [w backingScaleFactor],
			c.width / c.height, gUW, gUH, LockActive(w) ? "on" : "off", [w isKeyWindow] ? 1 : 0,
			([w styleMask] & NSWindowStyleMaskFullScreen) ? 1 : 0, [w isZoomed] ? 1 : 0);
	});
	TLog("  %s", line);
}

// Drag a border or corner of the window there and back, and compare its travel with the pointer's.
static void DragBorder(const char *edge, double dx, double dy, double ms)
{
	const int ex = strchr(edge, 'r') ? 1 : (strchr(edge, 'l') ? -1 : 0);
	const int ey = strchr(edge, 't') ? 1 : (strchr(edge, 'b') ? -1 : 0);
	__block NSRect f0;
	__block NSSize c0;
	__block NSPoint p0;
	RunOnMain(^{
		f0 = [gWindow frame];
		c0 = ContentSize(gWindow);
		p0 = NSMakePoint(ex > 0 ? NSMaxX(f0) - 1 : (ex < 0 ? NSMinX(f0) + 1 : NSMidX(f0) + 37),
			ey > 0 ? NSMaxY(f0) - 1 : (ey < 0 ? NSMinY(f0) + 1 : NSMidY(f0) + 21));
	});
	void (^at)(int, double) = ^(int op, double t) {
		RunOnMain(^{
			const NSRect c = [gWindow contentRectForFrameRect:[gWindow frame]];
			PostMouse(op, p0.x + dx * t - NSMinX(c), NSMaxY(c) - (p0.y + dy * t), 1);
		});
	};
	at(OpMove, 0);
	SleepMs(60);
	at(OpLDown, 0);
	SleepMs(120);
	const int n = ms > 16 ? (int)(ms / 16) : 1;
	__block double worst = 0, widest = 0;
	__block int changes = 0;
	__block NSSize last = c0;
	for (int i = 1; i <= 2 * n; i++)
	{
		const double t = i <= n ? (double)i / n : 2 - (double)i / n;
		at(OpMove, t);
		SleepMs(16);
		RunOnMain(^{
			const NSSize c = ContentSize(gWindow);
			const double r = (double)gUW / gUH, w = ex * dx * t, h = ey * dy * t;
			const double grow = ex && ey ? (w * r + h) / (r * r + 1) * r : (ex ? w : h * r);
			worst = fmax(worst, fabs(c.width - c0.width - grow));
			widest = fmax(widest, fabs(c.width - c0.width));
			changes += !NSEqualSizes(c, last);
			last = c;
		});
	}
	SleepMs(100);
	at(OpLUp, 0);
	SleepMs(300);
	TLog("  border %s: up to %.1f pt from the pointer (one 16 ms step is %.1f pt), %d sizes, width changed by up to %g pt",
		edge, worst, hypot(dx, dy) / n, changes, widest);
	LogWindow("after the drag");
}

static void SendQuitEvent(void)
{
	NSAppleEventDescriptor *e = [NSAppleEventDescriptor appleEventWithEventClass:kCoreEventClass
		eventID:kAEQuitApplication targetDescriptor:[NSAppleEventDescriptor descriptorWithProcessIdentifier:getpid()]
		returnID:kAutoGenerateReturnID transactionID:kAnyTransactionID];
	[e setAttributeDescriptor:[NSAppleEventDescriptor descriptorWithEnumCode:kAEReallyLogOut] forKeyword:kAEQuitReason];
	NSError *error = nil;
	NSAppleEventDescriptor *reply = [e sendEventWithOptions:NSAppleEventSendWaitForReply timeout:10 error:&error];
	NSAppleEventDescriptor *code = [reply paramDescriptorForKeyword:keyErrorNumber];
	TLog("  quit event: %s, answer %d", error != nil ? [[error description] UTF8String] : "sent", [code int32Value]);
}

static void SetWindowSize(double width, double height)
{
	RunOnMain(^{
		NSWindow *w = gWindow;
		if (w == nil)
			return;
		const NSRect f = [w frame];
		NSRect target = [w frameRectForContentRect:NSMakeRect(0, 0, width, height)];
		target.origin.x = f.origin.x;
		target.origin.y = NSMaxY(f) - target.size.height;		// keep the top-left corner
		[w setFrame:target display:YES];
	});
}

static char *Trim(char *s)
{
	while (*s == ' ' || *s == '\t' || *s == '\r')
		s++;
	size_t n = strlen(s);
	while (n > 0 && (s[n - 1] == ' ' || s[n - 1] == '\t' || s[n - 1] == '\r'))
		s[--n] = '\0';
	return s;
}

static bool RunCommand(char *line)
{
	char cmd[32] = "", word[8] = "";
	double a = 0, b = 0, c = 0, d = 0, e = 0;
	if (sscanf(line, "%31s", cmd) != 1)
		return true;
	const char *rest = line + strlen(cmd);
	while (*rest == ' ' || *rest == '\t')
		rest++;
	TLog("%s", line);

	bool logical = true;
	const char *op = cmd;
	if (cmd[0] == 'w' && (strcmp(cmd, "waitwin") != 0 && strcmp(cmd, "winsize") != 0))
	{
		logical = false;		// wmove, wclick, wrclick, wdclick, wdown, wup, wdrag: window content points
		op = cmd + 1;
	}

	if (strcmp(cmd, "ms") == 0)
		SleepMs(atof(rest));
	else if (strcmp(cmd, "log") == 0)
		;
	else if (strcmp(cmd, "waitwin") == 0)
	{
		const double timeout = *rest ? atof(rest) : 180;
		const double start = Now();
		__block bool found = false;
		while (!found && Now() - start < timeout)
		{
			RunOnMain(^{
				found = gWindow != nil && [gWindow isVisible];
			});
			if (!found)
				SleepMs(50);
		}
		if (found)
			LogWindow("window");
		else
			TLog("  error: no game window after %gs", timeout);
	}
	else if (strcmp(cmd, "logwin") == 0)
		LogWindow("window");
	else if (strcmp(cmd, "winsize") == 0 && sscanf(rest, "%lf %lf", &a, &b) == 2)
	{
		SetWindowSize(a, b);
		LogWindow("after winsize");
	}
	else if (strcmp(op, "move") == 0 && sscanf(rest, "%lf %lf", &a, &b) == 2)
		MouseAt(logical, OpMove, a, b, 0);
	else if (strcmp(op, "click") == 0 && sscanf(rest, "%lf %lf", &a, &b) == 2)
		Click(logical, false, a, b, 1);
	else if (strcmp(op, "dclick") == 0 && sscanf(rest, "%lf %lf", &a, &b) == 2)
		Click(logical, false, a, b, 2);
	else if (strcmp(op, "rclick") == 0 && sscanf(rest, "%lf %lf", &a, &b) == 2)
		Click(logical, true, a, b, 1);
	else if (strcmp(op, "down") == 0 && sscanf(rest, "%lf %lf", &a, &b) == 2)
		MouseAt(logical, OpLDown, a, b, 1);
	else if (strcmp(op, "up") == 0 && sscanf(rest, "%lf %lf", &a, &b) == 2)
		MouseAt(logical, OpLUp, a, b, 1);
	else if (strcmp(op, "drag") == 0 && sscanf(rest, "%lf %lf %lf %lf %lf", &a, &b, &c, &d, &e) == 5)
		Drag(logical, a, b, c, d, e);
	else if (strcmp(cmd, "key") == 0 && *rest)
	{
		const unsigned short code = (unsigned short)strtoul(rest, NULL, 0);
		Key(code, CharactersForKeyCode(code));
	}
	else if (strcmp(cmd, "char") == 0 && *rest)
	{
		NSString *s = [NSString stringWithUTF8String:rest];
		if (s.length == 0)
			s = @" ";
		s = [s substringToIndex:1];
		unsigned short code = 0x7f;
		const unichar u = [[s lowercaseString] characterAtIndex:0];
		for (size_t i = 0; i < sizeof kKeyTable / sizeof kKeyTable[0]; i++)
			if ((unichar)kKeyTable[i].c == u)
				code = kKeyTable[i].code;
		Key(code, s);
	}
	else if (strcmp(cmd, "fsprobe") == 0)
	{
		// Exercises the fullscreen title-bar pieces without entering real fullscreen (tests stay windowed).
		RunOnMain(^{
			TLog("  reveal: title bar swizzle %d, menu bar request %d, observer %d", gOrigRevealTarget != NULL,
				gRevealRequestSel != NULL, gRevealObserver != NULL);
			RevealCheck();
			TLog("  reveal while windowed: live %d ours %d (want 0 0)", (int)gRevealLive, (int)gRevealOurs);
			if (gRevealRequestSel != NULL)
			{
				const NSRect f = [gWindow frame];
				TLog("  hide blocked by another window over the windowed game: %d (want 0)",
					(int)RevealBlockedByOtherWindow(gWindow, NSMakePoint(NSMidX(f), NSMidY(f)), 24));
			}
			TLog("  presentation before 0x%lx", (unsigned long)[NSApp presentationOptions]);
			[NSApp setPresentationOptions:NSApplicationPresentationHideDock | NSApplicationPresentationHideMenuBar];
			TLog("  after Godot's exclusive options 0x%lx (want auto-hide 0x%lx)",
				(unsigned long)[NSApp presentationOptions],
				(unsigned long)(NSApplicationPresentationHideDock | NSApplicationPresentationAutoHideMenuBar));
			AfterFullscreenExit();
			TLog("  after a fullscreen exit 0x%lx (want 0)", (unsigned long)[NSApp presentationOptions]);
			if (gOrigCanMiniaturize != NULL)
				TLog("  windowed minimize allowed: %d", (int)PvzhCanMiniaturize(gWindow,
					NSSelectorFromString(@"_canMiniaturizeCheckingMask:forButtonEnabledState:"), YES, YES));
			gMiniaturizeAfterExit = true;
			gMiniaturizeRequestedAt = Now();
			AfterFullscreenExit();
		});
		SleepMs(1500);
		RunOnMain(^{
			TLog("  minimized after exit: %d", (int)[gWindow isMiniaturized]);
			[gWindow deminiaturize:nil];
		});
		SleepMs(800);
		RunOnMain(^{
			TLog("  restored: %d", (int)![gWindow isMiniaturized]);
		});
	}
	else if (strcmp(cmd, "frame") == 0 && sscanf(rest, "%lf %lf %lf %lf", &a, &b, &c, &d) == 4)
	{
		RunOnMain(^{
			const NSRect v = [[gWindow screen] visibleFrame];
			[gWindow setFrame:NSMakeRect(NSMinX(v) + a * v.size.width, NSMinY(v) + b * v.size.height, c * v.size.width,
				d * v.size.height) display:YES];
		});
		LogWindow("frame set");
		SleepMs(700);
		LogWindow("frame settled");
	}
	else if (strcmp(cmd, "zoom") == 0)
	{
		RunOnMain(^{
			[gWindow zoom:nil];
		});
		SleepMs(900);
		LogWindow("after zoom");
	}
	else if (strcmp(cmd, "border") == 0 && sscanf(rest, "%7s %lf %lf %lf", word, &a, &b, &c) == 4)
		DragBorder(word, a, b, c);
	else if (strcmp(cmd, "quitevent") == 0)
	{
		SendQuitEvent();
		return false;
	}
	else if (strcmp(cmd, "quit") == 0)
	{
		// Godot answers -terminate: with a close request to its main window (the game's normal quit path).
		dispatch_async(dispatch_get_main_queue(), ^{
			[NSApp terminate:nil];
		});
		return false;
	}
	else
		TLog("  error: unknown or malformed command");
	return true;
}

static void *TestRunner(void *arg)
{
	(void)arg;
	@autoreleasepool
	{
		pthread_setname_np("PvzhTestDriver");
		char *script = gScript;
		// Inline scripts may separate commands with ';'; a script file is line based.
		const char *separators = gScriptFromFile ? "\n" : ";\n";
		char *save = NULL;
		for (char *tok = strtok_r(script, separators, &save); tok != NULL; tok = strtok_r(NULL, separators, &save))
		{
			char *line = Trim(tok);
			if (*line == '\0' || *line == '#')
				continue;
			if (!RunCommand(line))
				break;
		}
		TLog("end of script");
	}
	return NULL;
}

static void StartTestDriver(const char *value)
{
	FILE *f = fopen(value, "r");
	if (f != NULL)
	{
		fseek(f, 0, SEEK_END);
		const long n = ftell(f);
		fseek(f, 0, SEEK_SET);
		gScript = calloc((size_t)(n > 0 ? n : 0) + 1, 1);
		if (gScript != NULL && n > 0)
			gScript[fread(gScript, 1, (size_t)n, f)] = '\0';
		fclose(f);
		gScriptFromFile = true;
	}
	else
		gScript = strdup(value);
	if (gScript == NULL)
		return;
	const char *base = getenv("PVZH_TEST_BASE");
	double bw = 0, bh = 0;
	if (base != NULL && sscanf(base, "%lfx%lf", &bw, &bh) == 2 && bw > 0 && bh > 0)
	{
		gBaseW = bw;
		gBaseH = bh;
	}
	const char *hold = getenv("PVZH_TEST_CLICK_MS");
	if (hold != NULL && atoi(hold) > 0)
		gHoldMs = atoi(hold);
	InstallTestSwizzles();
	const char *isolate = getenv("PVZH_TEST_ISOLATE");
	gIsolate = isolate == NULL || atoi(isolate) != 0;
	const char *trace = getenv("PVZH_TEST_TRACE");
	gTraceOn = trace != NULL && atoi(trace) != 0;
	pthread_t thread;
	pthread_attr_t attr;
	pthread_attr_init(&attr);
	pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
	pthread_create(&thread, &attr, TestRunner, NULL);
	pthread_attr_destroy(&attr);
}

#pragma mark - Entry

// True when the main executable lives in Contents/MacOS of the bundle that contains this library.
static bool IsGameProcess(void)
{
	Dl_info info;
	if (!dladdr((const void *)&IsGameProcess, &info) || info.dli_fname == NULL)
		return false;
	char lib[PATH_MAX], exe[PATH_MAX], exeReal[PATH_MAX];
	if (realpath(info.dli_fname, lib) == NULL)
		return false;
	uint32_t size = sizeof exe;
	if (_NSGetExecutablePath(exe, &size) != 0 || realpath(exe, exeReal) == NULL)
		return false;
	char *p = strrchr(lib, '/');
	if (p == NULL)
		return false;
	*p = '\0';
	p = strrchr(lib, '/');
	if (p == NULL || strcmp(p, "/Frameworks") != 0)
		return false;
	*p = '\0';				// lib = <bundle>/Contents
	const size_t n = strlen(lib);
	return strncmp(exeReal, lib, n) == 0 && strncmp(exeReal + n, "/MacOS/", 7) == 0;
}

__attribute__((constructor)) static void PvzhInit(void)
{
	gT0 = Now();
	if (!IsGameProcess())
		return;
	const char *script = getenv("PVZH_TEST_SCRIPT");
	gTest = script != NULL && script[0] != '\0';
	gLog = gTest || getenv("PVZH_LOG") != NULL;
	const char *noLock = getenv("PVZH_NO_ASPECT_LOCK");
	gLockDisabled = noLock != NULL && atoi(noLock) != 0;
	Log("libPvzHybridMac loaded (pid %d, test driver %s, aspect lock %s)", getpid(), gTest ? "on" : "off",
		gLockDisabled ? "off" : "on");
	int uw = 0, uh = 0;
	const char *ratio = getenv("PVZH_ASPECT");
	if (ratio != NULL && sscanf(ratio, "%d:%d", &uw, &uh) == 2 && uw > 0 && uh > 0)
	{
		gUW = uw;
		gUH = uh;
	}
	InstallWindowClassHooks();
	InstallCursorKeeperSwizzle();
	InstallFullscreenBarSwizzle();
	dispatch_async(dispatch_get_main_queue(), ^{
		Bootstrap();
	});
	if (gTest)
		StartTestDriver(script);
}
