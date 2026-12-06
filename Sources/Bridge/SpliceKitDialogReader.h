//
//  SpliceKitDialogReader.h
//  SpliceKit - finding and reading the pop-ups Final Cut Pro shows (alerts, sheets,
//  modal windows), shared by every dialog.* handler and by the request dispatcher.
//
//  AppKit only, no Final Cut Pro or SpliceKit dependency, so tests/objc/dialog_reader_test.m
//  builds it against real NSAlerts and windows offline. Call everything on the main thread.
//
//  One collector numbers the buttons for both reading and clicking: the index
//  detect_dialog shows next to a button is the index click_dialog_button(index=) presses.
//

#import <AppKit/AppKit.h>

// The pop-ups on screen -- windows waiting for an answer -- in a fixed order, front first:
//   1. the app-modal window's sheets, deepest first, then the app-modal window itself
//      ([NSApp modalWindow], e.g. -[NSAlert runModal]),
//   2. sheets, front window first, the deepest sheet of a chain before its parents,
//   3. (unless blockingOnly) alerts that are neither: windows whose delegate is an NSAlert,
//      or whose class name contains "AlertPanel".
// Each entry is @{@"window": NSWindow, @"type": modal|sheet|alert,
// @"parentWindow": title (sheets)}. Final Cut Pro's other panels (the Keyword Editor,
// Background Tasks, HUDs, non-modal progress or share windows) and overlays such as
// FFOSCOverlayWindow are tool windows, not pop-ups: no dialog tool presses or closes them.
// When `others` is non-NULL they are added to it as {title, class, kind, frame}.
// blockingOnly = the modal window and sheets: what holds Final Cut Pro in a modal loop.
NSArray<NSDictionary *> *SpliceKitDialog_candidates(BOOL blockingOnly, NSMutableArray *others);

// The candidate at `index` (nil/negative = 0, the front one), or nil with *error set.
NSDictionary *SpliceKitDialog_candidateAtIndex(NSNumber *index, NSString **error);

// The NSAlert that owns `window` (an NSAlert's panel has the alert as its delegate and
// its buttons target the alert), or nil.
NSAlert *SpliceKitDialog_alertForWindow(NSWindow *window);

// Every element of a dialog, collected in one iterative walk of its content view.
// Keys (each an NSArray of live objects): buttons (push buttons with a title, numbered
// as detect_dialog lists them; for an NSAlert, its buttons in the alert's own order --
// index 0 is NSAlertFirstButtonReturn -- then any other button), checkboxes (checkboxes
// and radio buttons), popups (NSPopUpButton), fields (editable NSTextField), labels
// (non-editable NSTextField with text), textViews (NSTextView, field editors excluded),
// tables (NSTableView / NSOutlineView), segmented, sliders, unreadable (SwiftUI-hosted
// views, whose content AppKit cannot read).
NSDictionary<NSString *, NSArray *> *SpliceKitDialog_collect(NSWindow *window);

// The full description detect_dialog returns for one window: title, class, frame,
// message / informativeText (an alert's exact text, else the first label), text (all
// readable text), buttons with index / isDefault / isCancel / returnCode, checkboxes,
// popups, textFields, labels, textViews, tables (visible rows), unreadable, summary,
// alert (for an NSAlert), and viewTree when asked for.
NSMutableDictionary *SpliceKitDialog_describe(NSWindow *window, BOOL includeViewTree);

// The button a click names. Title: an exact match (case-insensitive) first; else a
// partial match, refused with the list when more than one button matches. Index: the
// index from SpliceKitDialog_collect / detect_dialog. nil with *error on a miss.
NSButton *SpliceKitDialog_resolveButton(NSArray<NSButton *> *buttons, NSString *title,
                                         NSNumber *index, NSString **error);

// A short form of a description for responses that only need to say a pop-up is up:
// {type, title, message (else the summary), informativeText, buttons: [titles],
// dialogIndex, dialogCount; for a Save/Open panel isFilePanel, panelKind, nameField}.
NSDictionary *SpliceKitDialog_shortSummary(NSDictionary *description);

// One line naming a pop-up by its text and buttons:
//   "\"<message>\" (<informative>) — buttons: Cancel, Continue"
NSString *SpliceKitDialog_oneLine(NSDictionary *descriptionOrSummary);

// The refusal sent when `method` cannot run because the pop-up `description` is open.
NSString *SpliceKitDialog_blockingMessage(NSDictionary *description, NSString *method);

// A PNG of the window as it looks on screen (CGWindowListCreateImage by window number;
// alerts and sheets are not Metal, so cacheDisplayInRect: stands in when that returns
// nothing). *how says which was used. nil when neither works.
NSData *SpliceKitDialog_capturePNG(NSWindow *window, NSString **how);

// A PNG of window `number` from the window server alone, or nil. Needs nothing from the
// main thread: detect_dialog uses it while Final Cut Pro's main thread is busy.
NSData *SpliceKitDialog_windowServerPNG(CGWindowID number);
