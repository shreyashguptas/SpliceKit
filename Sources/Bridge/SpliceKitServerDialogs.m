//
//  SpliceKitServerDialogs.m
//  SpliceKit - Dialogs: auto-dismissing known blocking alerts, and detecting, clicking,
//  filling and dismissing dialogs, sheets and file panels (dialog.*).
//

#import "SpliceKit.h"
#import "SpliceKitServerHandlers.h"
#import "SpliceKitServerInternal.h"
#import "SpliceKitDialogReader.h"

#pragma mark - Auto-Dismiss Known Dialogs

// Check for and auto-dismiss known blocking dialogs (e.g. "video properties not recognized").
// Called at the start of every request to clear stale dialogs that block interaction.
void SpliceKit_autoDismissBlockingDialogs(void) {
    // Runs before every request. It is opportunistic, so it waits at most 2 s for the
    // main thread and is not counted as a timeout: with the full 20 s here, a main
    // thread stuck in a progress sheet made every request (detect_dialog included)
    // spend 20 s on this before its own work, and the MCP client gave up at 30 s.
    SpliceKit_executeOnMainThreadWithTimeout(^{
        @try {
            // Check for sheets on all windows
            for (NSWindow *window in [NSApp windows]) {
                NSWindow *sheet = [window attachedSheet];
                if (!sheet) continue;

                // Scan text labels in the sheet for known blocking messages
                NSMutableArray *labels = [NSMutableArray array];
                NSMutableArray *buttons = [NSMutableArray array];

                // Recursive BFS to find text fields and buttons
                NSMutableArray *queue = [NSMutableArray arrayWithObject:[sheet contentView]];
                while (queue.count > 0) {
                    NSView *view = queue.firstObject;
                    [queue removeObjectAtIndex:0];
                    if (!view) continue;

                    if ([view isKindOfClass:[NSTextField class]] && ![(NSTextField *)view isEditable]) {
                        NSString *val = [(NSTextField *)view stringValue];
                        if (val.length > 0) [labels addObject:val];
                    }
                    if ([view isKindOfClass:[NSButton class]]) {
                        [buttons addObject:(NSButton *)view];
                    }
                    NSArray *subs = [view subviews];
                    if (subs) [queue addObjectsFromArray:subs];
                }

                // Check for "video properties" dialog
                BOOL isVideoPropsDialog = NO;
                for (NSString *label in labels) {
                    if ([label localizedCaseInsensitiveContainsString:@"video properties"] &&
                        [label localizedCaseInsensitiveContainsString:@"not recognized"]) {
                        isVideoPropsDialog = YES;
                        break;
                    }
                }

                if (isVideoPropsDialog) {
                    // Click "Continue" or "OK" or the default button
                    for (NSButton *btn in buttons) {
                        NSString *title = [btn title] ?: @"";
                        if ([title localizedCaseInsensitiveContainsString:@"continue"] ||
                            [title localizedCaseInsensitiveContainsString:@"ok"] ||
                            [[btn keyEquivalent] isEqualToString:@"\r"]) {
                            [btn performClick:nil];
                            SpliceKit_log(@"Auto-dismissed 'video properties not recognized' dialog");
                            break;
                        }
                    }
                }
            }

            // Also check modal windows
            NSWindow *modalWindow = [NSApp modalWindow];
            if (modalWindow) {
                NSMutableArray *labels = [NSMutableArray array];
                NSMutableArray *queue = [NSMutableArray arrayWithObject:[modalWindow contentView]];
                while (queue.count > 0) {
                    NSView *view = queue.firstObject;
                    [queue removeObjectAtIndex:0];
                    if (!view) continue;
                    if ([view isKindOfClass:[NSTextField class]] && ![(NSTextField *)view isEditable]) {
                        NSString *val = [(NSTextField *)view stringValue];
                        if (val.length > 0) [labels addObject:val];
                    }
                    NSArray *subs = [view subviews];
                    if (subs) [queue addObjectsFromArray:subs];
                }

                for (NSString *label in labels) {
                    if ([label localizedCaseInsensitiveContainsString:@"video properties"] &&
                        [label localizedCaseInsensitiveContainsString:@"not recognized"]) {
                        // Try to end the modal session
                        [NSApp stopModal];
                        [modalWindow close];
                        SpliceKit_log(@"Auto-dismissed modal 'video properties' dialog");
                        break;
                    }
                }
            }
        } @catch (NSException *e) {
            // Silently ignore - auto-dismiss is best-effort
        }
    }, 2.0, NO);
}

#pragma mark - Dialog Detection & Interaction
//
// Final Cut Pro shows alerts, sheets and modal windows for many operations. These
// handlers find them, read them (text, buttons, fields, checkboxes, pop-up menus, text
// views, tables, a picture) and press what the caller chose -- so an MCP client can
// read a pop-up and answer it itself. Finding and reading is SpliceKitDialogReader.m:
// detect and every action handler see the same pop-ups (SpliceKitDialog_candidates) and
// number their buttons the same way (SpliceKitDialog_collect).
//

static NSDictionary *SpliceKit_dialogUndoSettleSnapshot(void);
static BOOL SpliceKit_dialogUndoSettleChanged(NSDictionary *before, NSDictionary *after);

NSDictionary *SpliceKit_describeWindow(NSWindow *window) {
    return SpliceKitDialog_describe(window, NO);
}

// dialogIndex: which pop-up an action is for (detect_dialog's `index`); nil = the front one.
static NSNumber *SpliceKit_dialogIndexParam(id value) {
    return [value isKindOfClass:[NSNumber class]] ? value : nil;
}

// The pop-ups that hold Final Cut Pro in a modal loop (an app-modal window and sheets),
// short form, for the dispatcher: the refusal of an edit and the pendingDialog note.
// The first entry is described in full under "front". Main thread only.
NSDictionary *SpliceKit_blockingDialogsOnMain(void) {
    NSArray *blocking = SpliceKitDialog_candidates(YES, nil);
    if (blocking.count == 0) return nil;
    NSMutableDictionary *front = SpliceKitDialog_describe(blocking[0][@"window"], NO);
    front[@"type"] = blocking[0][@"type"];
    front[@"dialogIndex"] = @0;
    front[@"dialogCount"] = @(blocking.count);
    if (blocking[0][@"parentWindow"]) front[@"parentWindow"] = blocking[0][@"parentWindow"];
    return @{@"front": front, @"count": @(blocking.count)};
}

#pragma mark File panels

static BOOL SpliceKit_windowIsSaveOrOpenPanel(NSWindow *window) {
    if (!window) return NO;
    Class savePanelClass = [NSSavePanel class];
    return savePanelClass && [window isKindOfClass:savePanelClass];
}

static NSDictionary *SpliceKit_filePanelConfirmUnsupportedError(NSWindow *window) {
    NSDictionary *panelInfo = SpliceKitDialog_describe(window, NO);
    NSString *nameField = [panelInfo[@"nameField"] isKindOfClass:[NSString class]]
        ? panelInfo[@"nameField"] : @"";
    NSString *directory = [panelInfo[@"directoryPath"] isKindOfClass:[NSString class]]
        ? panelInfo[@"directoryPath"] : @"";
    if (directory.length == 0 &&
        [panelInfo[@"directoryURL"] isKindOfClass:[NSString class]]) {
        directory = panelInfo[@"directoryURL"];
    }
    if (directory.length == 0) directory = @"(unknown)";
    return @{@"error": [NSString stringWithFormat:
        @"A save/open panel cannot be confirmed programmatically from the bridge on this Final Cut Pro build; "
        @"only cancelling is supported (dismiss_dialog with action cancel, or click_dialog_button Cancel). "
        @"A human must complete the panel, or cancel it and use a tool that takes an explicit path instead. "
        @"Panel name field: \"%@\"; directory: %@.",
        nameField, directory]};
}

static BOOL SpliceKit_dispatchFilePanelCancel(NSWindow *window) {
    if (!SpliceKit_windowIsSaveOrOpenPanel(window)) return NO;
    SEL sel = @selector(cancel:);
    if (![window respondsToSelector:sel]) return NO;
    ((void (*)(id, SEL, id))objc_msgSend)(window, sel, nil);
    return YES;
}

static BOOL SpliceKit_filePanelButtonTitleIsConfirm(NSString *title) {
    NSString *t = [[title lowercaseString] stringByTrimmingCharactersInSet:
                     [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return [t isEqualToString:@"ok"] || [t isEqualToString:@"save"] || [t isEqualToString:@"open"];
}

static BOOL SpliceKit_filePanelButtonTitleIsCancel(NSString *title) {
    NSString *t = [[title lowercaseString] stringByTrimmingCharactersInSet:
                     [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return [t isEqualToString:@"cancel"];
}

#pragma mark Window capture off the main thread

// A PNG of window `number` from the window server, for detect_dialog while the main
// thread is busy (CGWindowListCreateImage needs nothing from it).
static NSData *SpliceKit_captureWindowNumberPNG(CGWindowID number) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CGImageRef image = CGWindowListCreateImage(CGRectNull, kCGWindowListOptionIncludingWindow, number,
                                               kCGWindowImageBoundsIgnoreFraming | kCGWindowImageBestResolution);
#pragma clang diagnostic pop
    if (!image) return nil;
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:image];
    CGImageRelease(image);
    return [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
}

// The PNG for pop-up `index`. The window-server answer (main thread busy) uses its own
// names: the main-thread read it gave up waiting for still runs later, and must not
// overwrite the pictures that answer already returned.
static NSString *SpliceKit_dialogImagePathNamed(NSString *prefix, NSUInteger index) {
    return [@"/tmp" stringByAppendingPathComponent:
            [NSString stringWithFormat:@"%@_%lu.png", prefix, (unsigned long)index]];
}
static NSString *SpliceKit_dialogImagePath(NSUInteger index) {
    return SpliceKit_dialogImagePathNamed(@"splicekit_dialog", index);
}

static void SpliceKit_attachImage(NSMutableDictionary *d, NSData *png, NSString *how, NSString *path) {
    if (png.length == 0) {
        d[@"imageError"] = @"Could not capture this window (not on screen, and its views drew nothing).";
        return;
    }
    if (![png writeToFile:path atomically:YES]) {
        d[@"imageError"] = [NSString stringWithFormat:@"Could not write %@", path];
        return;
    }
    d[@"imagePath"] = path;
    d[@"imageBytes"] = @(png.length);
    if (how) d[@"imageMethod"] = how;
    NSBitmapImageRep *rep = [NSBitmapImageRep imageRepWithData:png];
    if (rep) {
        d[@"imageWidth"] = @(rep.pixelsWide);
        d[@"imageHeight"] = @(rep.pixelsHigh);
    }
}

#pragma mark detect

NSDictionary *SpliceKit_handleDialogDetect(NSDictionary *params) {
    // view_tree dumps each dialog's raw view hierarchy, for a pop-up built from views
    // the reader does not know. image saves a PNG of each pop-up.
    BOOL includeViewTree = [params[@"viewTree"] boolValue] || [params[@"view_tree"] boolValue];
    BOOL wantImage = [params[@"image"] boolValue];
    __block NSDictionary *result = nil;
    BOOL answered = SpliceKit_executeOnMainThreadWithTimeout(^{
        @try {
            NSMutableArray *others = [NSMutableArray array];
            NSArray *candidates = SpliceKitDialog_candidates(NO, others);
            NSMutableArray *dialogs = [NSMutableArray array];
            NSUInteger blockingCount = 0;
            for (NSUInteger i = 0; i < candidates.count; i++) {
                NSDictionary *c = candidates[i];
                NSWindow *w = c[@"window"];
                NSMutableDictionary *d = SpliceKitDialog_describe(w, includeViewTree);
                d[@"index"] = @(i);
                d[@"type"] = c[@"type"];
                if (c[@"parentWindow"]) d[@"parentWindow"] = c[@"parentWindow"];
                BOOL blocking = [c[@"type"] isEqualToString:@"modal"] || [c[@"type"] isEqualToString:@"sheet"];
                d[@"blocksEdits"] = @(blocking);
                if (blocking) blockingCount++;
                if (wantImage && i < 6) {
                    NSString *how = nil;
                    NSData *png = SpliceKitDialog_capturePNG(w, &how);
                    SpliceKit_attachImage(d, png, how, SpliceKit_dialogImagePath(i));
                }
                [dialogs addObject:d];
            }
            NSMutableDictionary *r = [@{
                @"hasDialog": @((BOOL)(dialogs.count > 0)),
                @"dialogCount": @(dialogs.count),
                @"blockingCount": @(blockingCount),
                @"dialogs": dialogs,
            } mutableCopy];
            if (dialogs.count > 0) {
                r[@"howToAnswer"] = @"Buttons are numbered per dialog: click_dialog_button(index=N) or "
                                    @"click_dialog_button(\"<title>\") presses one; dialog_index picks a pop-up "
                                    @"other than the front one (index 0). isDefault = Return, isCancel = Escape.";
            }
            // Open tool windows (Keyword Editor, Background Tasks, overlays): named so a
            // reader knows they are there, never answered or closed by the dialog tools.
            if (others.count > 0) r[@"otherWindows"] = others;
            result = r;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    }, 3.0, NO);
    if (!answered) {
        // The main thread is inside something long (an import's progress sheet, a
        // modal the bridge cannot see from here). Answer from the window server
        // instead of timing out: titles and sizes of FCP's on-screen windows.
        NSArray *windows = SpliceKit_windowSnapshotOffMain();
        NSMutableArray *likelyDialogs = [NSMutableArray array];
        for (NSDictionary *w in windows) {
            NSString *title = w[@"title"];
            NSRect frame = NSRectFromString(w[@"bounds"]);
            int layer = [w[@"layer"] intValue];
            // By window level: a modal panel or alert sits at the modal-panel level (8);
            // a sheet at the document level (0) and much smaller than the document
            // window. Utility panels (SpliceKit's Transcript Editor, Lua REPL, Log,
            // Mixer; FCP's HUDs) float at level 3 and are not dialogs, nor are menus,
            // popups and overlays at higher levels.
            BOOL modalLevel = (layer == kCGModalPanelWindowLevel);
            BOOL sheetLike = (layer == kCGNormalWindowLevel && frame.size.width < 900 && frame.size.height < 700);
            if ((modalLevel || sheetLike) && ![title containsString:@"Overlay"]) {
                NSMutableDictionary *d = [w mutableCopy];
                if (wantImage && likelyDialogs.count < 6) {
                    NSData *png = SpliceKit_captureWindowNumberPNG((CGWindowID)[w[@"windowNumber"] unsignedIntValue]);
                    SpliceKit_attachImage(d, png, @"window server (CGWindowListCreateImage)",
                                          SpliceKit_dialogImagePathNamed(@"splicekit_dialog_busy",
                                                                         likelyDialogs.count));
                }
                [likelyDialogs addObject:d];
            }
        }
        return @{
            @"mainThreadBusy": @YES,
            @"hasDialog": @((BOOL)(likelyDialogs.count > 0)),
            @"dialogCount": @(likelyDialogs.count),
            @"dialogs": likelyDialogs,
            @"windows": windows,
            @"note": @"Final Cut Pro's main thread did not answer within 3 s, so this is read from the "
                     @"window server: window titles, sizes and levels only, no buttons or fields (image=True "
                     @"still gives a picture of each); dialogs are guessed from the window level (modal panels) "
                     @"and size (sheets). A window named like \"Import XML\" is a progress sheet; wait for it "
                     @"rather than retrying the operation.",
        };
    }
    return result ?: @{@"error": @"Dialog detect failed"};
}

#pragma mark Settling after a click

static BOOL SpliceKit_dialogButtonIsCancelLike(NSButton *btn) {
    @try {
        NSString *keyEq = [btn keyEquivalent] ?: @"";
        NSString *title = [btn title] ?: @"";
        return [keyEq isEqualToString:@"\033"] ||
               [title caseInsensitiveCompare:@"Cancel"] == NSOrderedSame ||
               [title caseInsensitiveCompare:@"Don't Save"] == NSOrderedSame ||
               [title caseInsensitiveCompare:@"Don’t Save"] == NSOrderedSame;
    } @catch (NSException *e) { return NO; }
}

// Presses a pop-up's button on the main thread's next run-loop pass, in the common modes
// so it runs inside a modal loop too, and not inside the block that found it. A button
// whose action opens another modal window (New… opens a Save panel, Next… an export
// panel) would otherwise run that window's whole modal loop inside the bridge's
// main-thread call, which then never returns while the window is up.
// Returns a token the settle reads (did the press run?) and uses to call the press off
// once it stops waiting, so a press never lands after the answer said it did not.
static NSMutableDictionary *SpliceKit_dialogPressSoon(NSButton *target, BOOL callerOnMain) {
    NSMutableDictionary *token = [@{@"pressed": @NO, @"cancelled": @NO, @"gone": @NO} mutableCopy];
    if (!target) return token;
    // Called from the main thread itself (Lua, an in-process caller): nothing is waiting on
    // a main-thread hop, and the settle cannot watch from outside, so press it now.
    if (callerOnMain) {
        token[@"pressed"] = @YES;
        [target performClick:nil];
        return token;
    }
    NSWindow *window = [target window];   // on the main thread here
    CFRunLoopRef main = CFRunLoopGetMain();
    CFRunLoopPerformBlock(main, kCFRunLoopCommonModes, ^{
        @try {
            // The pop-up may have gone meanwhile (answered at the Mac, or auto-dismissed).
            // Pressing a button of an alert that is no longer up still runs NSAlert's
            // handler, which can end whichever modal session is current.
            BOOL stillUp = window && [window isVisible] && [target window] == window;
            @synchronized (token) {
                if ([token[@"cancelled"] boolValue]) return;
                if (!stillUp) { token[@"gone"] = @YES; return; }
                token[@"pressed"] = @YES;
            }
            [target performClick:nil];
        } @catch (NSException *e) {
            SpliceKit_log(@"[Dialog] Pressing '%@' raised %@: %@", [target title], e.name, e.reason);
        }
    });
    CFRunLoopWakeUp(main);
    return token;
}

// After a click: wait (at most 2 s) for the pop-up's window to close and, when
// waitForUndo, for the document's undo state to change, then report each on its own:
// dialogClosed and documentChanged. Continue on an export alert closes the alert and
// changes nothing in the document, and that is a success.
//
// The waiting happens here, on the bridge thread, with short main-thread checks in
// between. Spinning the run loop inside the click's own main-thread block (the old
// way) could never see an app-modal alert close: -[NSAlert runModal] only returns,
// and orders its window out, once that block has returned.
static void SpliceKit_dialogSettle(NSMutableDictionary *answer, NSInteger windowNumber,
                                   NSDictionary *undoBefore, BOOL waitForUndo,
                                   NSMutableDictionary *pressToken) {
    if (!answer || answer[@"error"]) return;
    // By window number, not by NSWindow: no window object crosses threads.
    BOOL (^isClosedNow)(void) = ^BOOL {
        NSWindow *w = windowNumber > 0 ? [NSApp windowWithWindowNumber:windowNumber] : nil;
        return !w || ![w isVisible];
    };
    if ([NSThread isMainThread]) {
        answer[@"dialogClosed"] = @(isClosedNow());
        return;
    }
    NSDate *start = [NSDate date];
    NSDate *closedAt = nil;
    BOOL closed = NO, changed = NO;
    while ([[NSDate date] timeIntervalSinceDate:start] < 2.0) {
        __block BOOL isClosed = NO, isChanged = NO;
        BOOL ran = SpliceKit_executeOnMainThreadWithTimeout(^{
            @try {
                isClosed = isClosedNow();
                if (waitForUndo) {
                    isChanged = SpliceKit_dialogUndoSettleChanged(undoBefore, SpliceKit_dialogUndoSettleSnapshot());
                }
            } @catch (NSException *e) {}
        }, 0.5, NO);
        if (ran) { closed = isClosed; changed = isChanged; }
        if (closed && (!waitForUndo || changed)) break;
        // Closed with no edit yet: the edit a button makes lands right after its pop-up
        // goes, so give it a moment, not the whole two seconds (a Continue or Cancel that
        // edits nothing would otherwise always take them).
        if (closed && !closedAt) closedAt = [NSDate date];
        if (closedAt && [[NSDate date] timeIntervalSinceDate:closedAt] > 0.6) break;
        usleep(40000);
    }
    if (pressToken) {
        BOOL pressed, gone;
        @synchronized (pressToken) {
            pressed = [pressToken[@"pressed"] boolValue];
            gone = [pressToken[@"gone"] boolValue];
            if (!pressed && !gone) pressToken[@"cancelled"] = @YES;   // too late: never press
        }
        if (!pressed) {
            answer[@"pressed"] = @NO;
            answer[@"error"] = gone
                ? @"The pop-up closed before the button was pressed, so nothing was pressed. "
                  @"detect_dialog() shows what is open now."
                : @"Final Cut Pro's main thread did not get to the press within 2 s, so it was "
                  @"called off and nothing was pressed. detect_dialog(), then try again.";
            return;
        }
    }
    answer[@"dialogClosed"] = @(closed);
    if (waitForUndo) answer[@"documentChanged"] = @(changed);
    answer[@"settleMs"] = @((NSInteger)([[NSDate date] timeIntervalSinceDate:start] * 1000.0 + 0.5));
    if (!closed) {
        answer[@"note"] = @"The pop-up is still open after the click (it may be validating, or the button "
                          @"opened something on top of it). detect_dialog() shows what is up now.";
    }
}

static NSDictionary *SpliceKit_dialogUndoSettleSnapshot(void) {
    id um = SpliceKit_getUndoManager();
    if (!um) return @{@"canUndo": @NO, @"undoActionName": @""};
    BOOL canUndo = ((BOOL (*)(id, SEL))objc_msgSend)(um, @selector(canUndo));
    id undoName = canUndo ? ((id (*)(id, SEL))objc_msgSend)(um, @selector(undoActionName)) : nil;
    NSString *name = [undoName isKindOfClass:[NSString class]] ? undoName : @"";
    return @{@"canUndo": @(canUndo), @"undoActionName": name};
}

static BOOL SpliceKit_dialogUndoSettleChanged(NSDictionary *before, NSDictionary *after) {
    if (!before || !after) return NO;
    if ([before[@"canUndo"] boolValue] != [after[@"canUndo"] boolValue]) return YES;
    return ![[before[@"undoActionName"] description] isEqualToString:[after[@"undoActionName"] description]];
}

// What a response says about the pop-up an action was taken on.
static NSString *SpliceKit_dialogLabel(NSWindow *window) {
    NSAlert *alert = SpliceKitDialog_alertForWindow(window);
    if (alert.messageText.length) return alert.messageText;
    NSString *title = [window title];
    if (title.length && ![title isEqualToString:@"Window"]) return title;
    NSDictionary *d = SpliceKitDialog_describe(window, NO);
    return d[@"summary"] ?: NSStringFromClass([window class]);
}

#pragma mark click

NSDictionary *SpliceKit_handleDialogClick(NSDictionary *params) {
    BOOL callerOnMain = [NSThread isMainThread];
    NSString *buttonTitle = [params[@"button"] isKindOfClass:[NSString class]] ? params[@"button"] : nil;
    NSNumber *buttonIndex = [params[@"index"] isKindOfClass:[NSNumber class]] ? params[@"index"] : nil;
    if (buttonTitle.length == 0) buttonTitle = nil;
    if (buttonIndex && [buttonIndex integerValue] < 0) buttonIndex = nil;
    if (!buttonTitle && !buttonIndex) {
        return @{@"error": @"button (title) or index parameter required"};
    }
    NSNumber *dialogIndex = SpliceKit_dialogIndexParam(params[@"dialogIndex"]);

    __block NSMutableDictionary *answer = nil;
    __block NSDictionary *failure = nil;
    __block NSInteger clickedWindow = 0;
    __block NSDictionary *undoBefore = nil;
    __block BOOL waitForUndo = NO;
    __block NSMutableDictionary *pressToken = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSString *error = nil;
            NSDictionary *candidate = SpliceKitDialog_candidateAtIndex(dialogIndex, &error);
            if (!candidate) { failure = @{@"error": error ?: @"No dialog found"}; return; }
            NSWindow *dialogWindow = candidate[@"window"];

            NSDictionary *els = SpliceKitDialog_collect(dialogWindow);
            NSArray<NSButton *> *buttons = els[@"buttons"];
            NSString *resolveError = nil;
            NSButton *target = SpliceKitDialog_resolveButton(buttons, buttonTitle, buttonIndex, &resolveError);
            NSString *kind = @"button";

            if (!target && buttonTitle && SpliceKit_windowIsSaveOrOpenPanel(dialogWindow)) {
                if (SpliceKit_filePanelButtonTitleIsConfirm(buttonTitle)) {
                    failure = SpliceKit_filePanelConfirmUnsupportedError(dialogWindow);
                    return;
                }
                if (SpliceKit_filePanelButtonTitleIsCancel(buttonTitle) &&
                    SpliceKit_dispatchFilePanelCancel(dialogWindow)) {
                    answer = [@{@"status": @"ok", @"clicked": buttonTitle, @"dispatch": @"panelAction",
                                @"panelAction": @"cancel:", @"dialog": [dialogWindow title] ?: @""} mutableCopy];
                    clickedWindow = [dialogWindow windowNumber];
                    return;
                }
            }

            // A checkbox or radio button named exactly by its title can be clicked here too.
            if (!target && buttonTitle) {
                NSMutableArray *matches = [NSMutableArray array];
                for (NSButton *cb in els[@"checkboxes"]) {
                    if ([[[cb title] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]
                            caseInsensitiveCompare:buttonTitle] == NSOrderedSame) [matches addObject:cb];
                }
                if (matches.count == 1) { target = matches[0]; kind = @"checkbox"; }
            }

            if (!target) {
                if (SpliceKit_windowIsSaveOrOpenPanel(dialogWindow)) {
                    failure = SpliceKit_filePanelConfirmUnsupportedError(dialogWindow);
                } else {
                    NSMutableDictionary *f = [@{@"error": resolveError ?: @"Button not found"} mutableCopy];
                    f[@"dialog"] = SpliceKitDialog_shortSummary(SpliceKitDialog_describe(dialogWindow, NO));
                    failure = f;
                }
                return;
            }
            if (![target isEnabled]) {
                failure = @{@"error": [NSString stringWithFormat:@"Button '%@' is disabled", [target title]]};
                return;
            }
            if (SpliceKit_windowIsSaveOrOpenPanel(dialogWindow) &&
                SpliceKit_filePanelButtonTitleIsConfirm([target title])) {
                failure = SpliceKit_filePanelConfirmUnsupportedError(dialogWindow);
                return;
            }

            NSString *label = SpliceKit_dialogLabel(dialogWindow);
            NSUInteger targetIndex = [buttons indexOfObjectIdenticalTo:target];
            NSAlert *alert = SpliceKitDialog_alertForWindow(dialogWindow);
            BOOL isAlertButton = alert && [[alert buttons] indexOfObjectIdenticalTo:target] != NSNotFound;

            waitForUndo = [kind isEqualToString:@"button"] && !SpliceKit_dialogButtonIsCancelLike(target);
            undoBefore = waitForUndo ? SpliceKit_dialogUndoSettleSnapshot() : nil;
            if ([kind isEqualToString:@"button"]) pressToken = SpliceKit_dialogPressSoon(target, callerOnMain);
            else [target performClick:nil];

            answer = [@{@"status": @"ok", @"clicked": [target title] ?: @"", @"kind": kind,
                        @"dialog": label ?: @"", @"dialogType": candidate[@"type"] ?: @""} mutableCopy];
            if (targetIndex != NSNotFound) answer[@"index"] = @(targetIndex);
            if (isAlertButton) answer[@"returnCode"] = @([target tag]);
            clickedWindow = [kind isEqualToString:@"button"] ? [dialogWindow windowNumber] : 0;
        } @catch (NSException *e) {
            failure = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    if (failure) return failure;
    if (!answer) return @{@"error": @"Dialog click failed"};
    if (clickedWindow) SpliceKit_dialogSettle(answer, clickedWindow, undoBefore, waitForUndo, pressToken);
    if (answer[@"error"]) return @{@"error": answer[@"error"], @"pressed": @NO};
    return answer;
}

#pragma mark fill / checkbox / popup

NSDictionary *SpliceKit_handleDialogFill(NSDictionary *params) {
    NSString *value = params[@"value"];
    NSNumber *fieldIndex = [params[@"index"] isKindOfClass:[NSNumber class]] ? params[@"index"] : @(0);
    if (![value isKindOfClass:[NSString class]]) return @{@"error": @"value parameter required"};
    NSNumber *dialogIndex = SpliceKit_dialogIndexParam(params[@"dialogIndex"]);

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSString *error = nil;
            NSDictionary *candidate = SpliceKitDialog_candidateAtIndex(dialogIndex, &error);
            if (!candidate) { result = @{@"error": error ?: @"No dialog found"}; return; }
            NSWindow *dialogWindow = candidate[@"window"];
            NSArray<NSTextField *> *fields = SpliceKitDialog_collect(dialogWindow)[@"fields"];
            NSInteger idx = [fieldIndex integerValue];
            if (idx < 0 || idx >= (NSInteger)fields.count) {
                result = @{@"error": [NSString stringWithFormat:@"Field index %ld not found (have %lu fields)",
                            (long)idx, (unsigned long)fields.count]};
                return;
            }
            NSTextField *field = fields[(NSUInteger)idx];
            @try {
                [field setStringValue:value];
                result = @{@"status": @"ok", @"field": @(idx), @"value": value,
                           @"dialog": SpliceKit_dialogLabel(dialogWindow) ?: @""};
            } @catch (NSException *e) {
                result = @{@"error": [NSString stringWithFormat:@"Cannot set field: %@", e.reason]};
            }
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Dialog fill failed"};
}

NSDictionary *SpliceKit_handleDialogCheckbox(NSDictionary *params) {
    NSString *checkboxTitle = [params[@"checkbox"] isKindOfClass:[NSString class]] ? params[@"checkbox"] : nil;
    NSNumber *indexParam = [params[@"index"] isKindOfClass:[NSNumber class]] ? params[@"index"] : nil;
    NSNumber *checked = params[@"checked"]; // YES/NO; absent = toggle
    if (checkboxTitle.length == 0 && !indexParam) {
        return @{@"error": @"checkbox (title) or index parameter required"};
    }
    NSNumber *dialogIndex = SpliceKit_dialogIndexParam(params[@"dialogIndex"]);

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSString *error = nil;
            NSDictionary *candidate = SpliceKitDialog_candidateAtIndex(dialogIndex, &error);
            if (!candidate) { result = @{@"error": error ?: @"No dialog found"}; return; }
            NSWindow *dialogWindow = candidate[@"window"];
            NSArray<NSButton *> *found = SpliceKitDialog_collect(dialogWindow)[@"checkboxes"];

            NSButton *targetCB = nil;
            NSString *ambiguity = nil;
            if (checkboxTitle.length > 0) {
                NSMutableArray *exact = [NSMutableArray array], *partial = [NSMutableArray array];
                for (NSButton *btn in found) {
                    NSString *t = [btn title] ?: @"";
                    if ([t caseInsensitiveCompare:checkboxTitle] == NSOrderedSame) [exact addObject:btn];
                    else if ([t localizedCaseInsensitiveContainsString:checkboxTitle]) [partial addObject:btn];
                }
                NSArray *pool = exact.count ? exact : partial;
                if (pool.count == 1) targetCB = pool[0];
                else if (pool.count > 1) {
                    NSMutableArray *names = [NSMutableArray array];
                    for (NSButton *b in pool) {
                        [names addObject:[NSString stringWithFormat:@"%lu \"%@\"",
                                          (unsigned long)[found indexOfObjectIdenticalTo:b], [b title] ?: @""]];
                    }
                    ambiguity = [NSString stringWithFormat:@"'%@' matches more than one checkbox: %@. Pass index.",
                                 checkboxTitle, [names componentsJoinedByString:@", "]];
                }
            } else {
                NSInteger idx = [indexParam integerValue];
                if (idx >= 0 && idx < (NSInteger)found.count) targetCB = found[(NSUInteger)idx];
            }

            if (!targetCB) {
                NSMutableArray *available = [NSMutableArray array];
                for (NSButton *btn in found) [available addObject:[btn title] ?: @""];
                result = @{
                    @"error": ambiguity ?: (checkboxTitle.length > 0
                        ? [NSString stringWithFormat:@"Checkbox '%@' not found", checkboxTitle]
                        : [NSString stringWithFormat:@"No checkbox at index %@", indexParam]),
                    @"available": available,
                    @"dialog": SpliceKit_dialogLabel(dialogWindow) ?: @"",
                };
                return;
            }

            if (checked) {
                [targetCB setState:[checked boolValue] ? NSControlStateValueOn : NSControlStateValueOff];
                // setState: alone updates the control but does not run its action, so
                // a sheet that enables its OK button from the action never sees it.
                @try {
                    SEL action = [targetCB action];
                    id target = [targetCB target];
                    if (action && target) {
                        ((void (*)(id, SEL, id))objc_msgSend)(target, action, targetCB);
                    }
                } @catch (NSException *e) {}
            } else {
                [targetCB performClick:nil];
            }
            result = @{@"status": @"ok", @"checkbox": [targetCB title] ?: @"",
                       @"checked": @((BOOL)([targetCB state] == NSControlStateValueOn)),
                       @"checkboxCount": @(found.count)};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Checkbox toggle failed"};
}

NSDictionary *SpliceKit_handleDialogPopup(NSDictionary *params) {
    NSString *selection = params[@"select"]; // item title to select
    NSNumber *popupIndex = [params[@"popupIndex"] isKindOfClass:[NSNumber class]] ? params[@"popupIndex"] : @(0);
    if (![selection isKindOfClass:[NSString class]]) return @{@"error": @"select parameter required"};
    NSNumber *dialogIndex = SpliceKit_dialogIndexParam(params[@"dialogIndex"]);

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSString *error = nil;
            NSDictionary *candidate = SpliceKitDialog_candidateAtIndex(dialogIndex, &error);
            if (!candidate) { result = @{@"error": error ?: @"No dialog found"}; return; }
            NSArray<NSPopUpButton *> *popups = SpliceKitDialog_collect(candidate[@"window"])[@"popups"];

            NSInteger idx = [popupIndex integerValue];
            if (idx < 0 || idx >= (NSInteger)popups.count) {
                result = @{@"error": [NSString stringWithFormat:@"Popup index %ld not found (have %lu)",
                            (long)idx, (unsigned long)popups.count]};
                return;
            }
            NSPopUpButton *popup = popups[(NSUInteger)idx];
            NSMenuItem *before = [popup selectedItem];
            NSMenuItem *item = [popup itemWithTitle:selection];
            if (!item) {
                for (NSMenuItem *candidateItem in [popup itemArray]) {
                    if ([[candidateItem title] caseInsensitiveCompare:selection] == NSOrderedSame) {
                        item = candidateItem; break;
                    }
                }
            }
            if (!item || [item isSeparatorItem]) {
                NSMutableArray *available = [NSMutableArray array];
                for (NSMenuItem *i in [popup itemArray]) {
                    if (![i isSeparatorItem]) [available addObject:[i title]];
                }
                result = @{@"error": [NSString stringWithFormat:@"Item '%@' not found. Available: %@",
                            selection, [available componentsJoinedByString:@", "]]};
                return;
            }
            [popup selectItem:item];
            // Run the action the way a user's choice would.
            if ([popup action]) {
                [NSApp sendAction:[popup action] to:[popup target] from:popup];
            }
            result = @{@"status": @"ok", @"selected": [item title] ?: selection, @"popupIndex": @(idx),
                       @"changed": @((BOOL)(before != item))};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result ?: @{@"error": @"Popup select failed"};
}

#pragma mark dismiss

NSDictionary *SpliceKit_handleDialogDismiss(NSDictionary *params) {
    BOOL callerOnMain = [NSThread isMainThread];
    NSString *action = [params[@"action"] isKindOfClass:[NSString class]] ? params[@"action"] : @"cancel";
    NSNumber *dialogIndex = SpliceKit_dialogIndexParam(params[@"dialogIndex"]);

    __block NSMutableDictionary *answer = nil;
    __block NSDictionary *failure = nil;
    __block NSInteger clickedWindow = 0;
    __block NSDictionary *undoBefore = nil;
    __block BOOL waitForUndo = NO;
    __block NSMutableDictionary *pressToken = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSString *error = nil;
            NSDictionary *candidate = SpliceKitDialog_candidateAtIndex(dialogIndex, &error);
            if (!candidate) { failure = @{@"error": error ?: @"No dialog to dismiss"}; return; }
            NSWindow *dialogWindow = candidate[@"window"];

            if (SpliceKit_windowIsSaveOrOpenPanel(dialogWindow)) {
                if (![action isEqualToString:@"cancel"]) {
                    failure = SpliceKit_filePanelConfirmUnsupportedError(dialogWindow);
                    return;
                }
                if (SpliceKit_dispatchFilePanelCancel(dialogWindow)) {
                    answer = [@{@"status": @"ok", @"action": @"cancel", @"dispatch": @"panelAction",
                                @"panelAction": @"cancel:"} mutableCopy];
                    clickedWindow = [dialogWindow windowNumber];
                    return;
                }
                failure = @{@"error": @"Save/open panel did not respond to cancel:"};
                return;
            }

            NSDictionary *description = SpliceKitDialog_describe(dialogWindow, NO);
            NSArray<NSButton *> *buttons = SpliceKitDialog_collect(dialogWindow)[@"buttons"];
            NSArray *buttonInfo = description[@"buttons"];
            NSString *label = SpliceKit_dialogLabel(dialogWindow);
            NSButton *target = nil;

            if ([action isEqualToString:@"cancel"]) {
                // Only a real Cancel: the button marked isCancel (Escape, or titled Cancel).
                // "Don't Save" is not a cancel -- it discards changes.
                for (NSUInteger i = 0; i < buttons.count && i < buttonInfo.count; i++) {
                    if ([buttonInfo[i][@"isCancel"] boolValue]) { target = buttons[i]; break; }
                }
                if (!target) {
                    // Never fall back to the default button: it says yes to whatever the
                    // pop-up asks, and nobody chose that. Nor to closing the window: a modal
                    // window closed with -performClose: leaves its modal session running,
                    // with nothing on screen to answer.
                    failure = @{@"error": [NSString stringWithFormat:
                        @"This pop-up has no Cancel button, so dismiss_dialog did not press anything: %@. "
                        @"Choose one and press it with click_dialog_button.",
                        SpliceKitDialog_oneLine(description)],
                        @"dialog": SpliceKitDialog_shortSummary(description)};
                    return;
                }
            } else {
                for (NSUInteger i = 0; i < buttons.count && i < buttonInfo.count; i++) {
                    if ([buttonInfo[i][@"isDefault"] boolValue] && [buttons[i] isEnabled]) { target = buttons[i]; break; }
                }
                if (!target) {
                    for (NSButton *btn in buttons) {
                        NSString *title = [btn title] ?: @"";
                        if (([title caseInsensitiveCompare:@"OK"] == NSOrderedSame ||
                             [title caseInsensitiveCompare:@"Done"] == NSOrderedSame ||
                             [title caseInsensitiveCompare:@"Share"] == NSOrderedSame) && [btn isEnabled]) {
                            target = btn; break;
                        }
                    }
                }
                if (!target) {
                    failure = @{@"error": [NSString stringWithFormat:
                        @"No default/OK button found: %@. Press one with click_dialog_button.",
                        SpliceKitDialog_oneLine(description)]};
                    return;
                }
            }

            waitForUndo = !SpliceKit_dialogButtonIsCancelLike(target);
            undoBefore = waitForUndo ? SpliceKit_dialogUndoSettleSnapshot() : nil;
            pressToken = SpliceKit_dialogPressSoon(target, callerOnMain);
            answer = [@{@"status": @"ok", @"action": action, @"clicked": [target title] ?: @"",
                        @"dialog": label ?: @""} mutableCopy];
            NSUInteger idx = [buttons indexOfObjectIdenticalTo:target];
            if (idx != NSNotFound) answer[@"index"] = @(idx);
            clickedWindow = [dialogWindow windowNumber];
        } @catch (NSException *e) {
            failure = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    if (failure) return failure;
    if (!answer) return @{@"error": @"Dismiss failed"};
    if (clickedWindow) SpliceKit_dialogSettle(answer, clickedWindow, undoBefore, waitForUndo, pressToken);
    if (answer[@"error"]) return @{@"error": answer[@"error"], @"pressed": @NO};
    return answer;
}
