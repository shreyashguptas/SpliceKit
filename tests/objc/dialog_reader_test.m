//
//  dialog_reader_test.m
//  Offline checks for Sources/Bridge/SpliceKitDialogReader.m, built and run by
//  tests/test_dialog_reader.py (no Final Cut Pro needed). Builds real NSAlerts and
//  windows (never shown) and checks what detect_dialog would report and what
//  click_dialog_button would press:
//
//    - one numbering: describe's button indexes are the collector's order, which is the
//      order resolveButton (click_dialog_button) uses; an alert's buttons in NSAlert's
//      order (index 0 = NSAlertFirstButtonReturn = default), Cancel marked isCancel;
//    - the alert's exact message, informative text, suppression checkbox and accessory
//      text view; text views, tables (cell-based and view-based), pop-up menus listed
//      as pop-ups (not buttons), hidden buttons left out, SwiftUI content reported as
//      unreadable;
//    - title matching: exact first, an ambiguous partial match refused with the list;
//    - the one-line summary and the blocking message carry the pop-up's text;
//    - a picture of a window that is not on screen (the cacheDisplayInRect: fallback).
//
//  dialog_reader_test check    run the assertions; exit 1 on any failure
//

#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#import "SpliceKitDialogReader.h"

static int sFailures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { sFailures++; \
    fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); } } while (0)

static BOOL Has(NSString *haystack, NSString *needle) {
    return [haystack isKindOfClass:[NSString class]] && [haystack containsString:needle];
}

@interface ReaderTableSource : NSObject <NSTableViewDataSource, NSTableViewDelegate>
@property (nonatomic, strong) NSArray<NSString *> *rows;
@property (nonatomic) BOOL viewBased;
@end

@implementation ReaderTableSource
- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView { return (NSInteger)self.rows.count; }
- (id)tableView:(NSTableView *)tableView objectValueForTableColumn:(NSTableColumn *)column row:(NSInteger)row {
    return self.rows[(NSUInteger)row];
}
- (NSView *)tableView:(NSTableView *)tableView viewForTableColumn:(NSTableColumn *)column row:(NSInteger)row {
    NSTextField *tf = [NSTextField labelWithString:self.rows[(NSUInteger)row]];
    return tf;
}
- (BOOL)respondsToSelector:(SEL)sel {
    if (sel == @selector(tableView:viewForTableColumn:row:)) return self.viewBased;
    return [super respondsToSelector:sel];
}
@end

static NSArray *Titles(NSArray<NSButton *> *buttons) {
    NSMutableArray *t = [NSMutableArray array];
    for (NSButton *b in buttons) [t addObject:b.title ?: @""];
    return t;
}

static void CheckAlert(void) {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"\"_stab test v3\" has background tasks that are not yet complete.";
    alert.informativeText = @"If you continue, these effects may be missing or have reduced quality: \n\nStabilization";
    [alert addButtonWithTitle:@"Continue"];
    [alert addButtonWithTitle:@"Cancel"];
    alert.showsSuppressionButton = YES;
    NSTextView *accessory = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 240, 60)];
    accessory.string = @"Clip A.mov\nClip B.mov";
    alert.accessoryView = accessory;
    [alert layout];
    NSWindow *window = alert.window;

    CHECK(SpliceKitDialog_alertForWindow(window) == alert, "the alert is found from its window");

    NSDictionary *d = SpliceKitDialog_describe(window, NO);
    CHECK([d[@"message"] isEqualToString:alert.messageText], "message is the alert's messageText: %s",
          [[d[@"message"] description] UTF8String]);
    CHECK([d[@"informativeText"] isEqualToString:alert.informativeText], "informativeText is exact");
    NSArray *buttons = d[@"buttons"];
    CHECK(buttons.count == 2, "two buttons, got %lu", (unsigned long)buttons.count);
    if (buttons.count == 2) {
        CHECK([buttons[0][@"title"] isEqualToString:@"Continue"] && [buttons[0][@"index"] integerValue] == 0,
              "index 0 is Continue (the first button added)");
        CHECK([buttons[0][@"returnCode"] integerValue] == NSAlertFirstButtonReturn, "Continue returns 1000");
        CHECK([buttons[0][@"isDefault"] boolValue], "Continue is the default button");
        CHECK(![buttons[0][@"isCancel"] boolValue], "Continue is not cancel");
        CHECK([buttons[1][@"title"] isEqualToString:@"Cancel"] && [buttons[1][@"isCancel"] boolValue],
              "index 1 is Cancel, marked isCancel");
        CHECK([buttons[1][@"returnCode"] integerValue] == NSAlertSecondButtonReturn, "Cancel returns 1001");
        CHECK(![buttons[1][@"isDefault"] boolValue], "Cancel is not default");
    }
    NSArray *checkboxes = d[@"checkboxes"];
    CHECK(checkboxes.count == 1 && [checkboxes[0][@"isSuppressionButton"] boolValue],
          "the suppression checkbox is listed as a checkbox, not a button");
    CHECK([d[@"alert"][@"showsSuppressionButton"] boolValue], "alert.showsSuppressionButton");
    CHECK([d[@"alert"][@"accessoryText"] isEqualToString:@"Clip A.mov\nClip B.mov"], "accessory text is read");
    CHECK([d[@"textViews"] count] == 1 && Has(d[@"textViews"][0][@"text"], @"Clip B.mov"), "the text view is read");
    CHECK(Has(d[@"text"], @"Stabilization") && Has(d[@"text"], @"background tasks"), "text has every line");

    // Click numbering = read numbering.
    NSArray<NSButton *> *collected = SpliceKitDialog_collect(window)[@"buttons"];
    CHECK([Titles(collected) isEqualToArray:(@[@"Continue", @"Cancel"])], "collector order matches describe");
    NSString *err = nil;
    CHECK(SpliceKitDialog_resolveButton(collected, nil, @1, &err) == alert.buttons[1], "index 1 presses Cancel");
    CHECK(SpliceKitDialog_resolveButton(collected, @"cancel", nil, &err) == alert.buttons[1], "title is case-insensitive");
    CHECK(SpliceKitDialog_resolveButton(collected, @"Cont", nil, &err) == alert.buttons[0], "a unique partial match");
    err = nil;
    CHECK(SpliceKitDialog_resolveButton(collected, nil, @5, &err) == nil && Has(err, @"0 \"Continue\""),
          "an index out of range lists the buttons: %s", err.UTF8String);

    // The summaries carry the text.
    NSMutableDictionary *withType = [d mutableCopy];
    withType[@"type"] = @"modal";
    NSString *line = SpliceKitDialog_oneLine(withType);
    CHECK(!Has(line, @"  "), "one line has no runs of spaces: %s", line.UTF8String);
    CHECK(Has(line, @"has background tasks") && Has(line, @"Stabilization") && Has(line, @"buttons: Continue, Cancel"),
          "one line names text and buttons: %s", line.UTF8String);
    NSDictionary *summary = SpliceKitDialog_shortSummary(withType);
    CHECK([summary[@"buttons"] isEqualToArray:(@[@"Continue", @"Cancel"])], "short summary lists button titles");
    CHECK([summary[@"message"] isEqualToString:alert.messageText], "short summary has the message");
    NSString *blocked = SpliceKitDialog_blockingMessage(withType, @"timeline.action");
    CHECK(Has(blocked, @"has background tasks") && Has(blocked, @"timeline.action") &&
          Has(blocked, @"Continue, Cancel") && Has(blocked, @"modal"),
          "the blocking message carries the pop-up's text: %s", blocked.UTF8String);
    CHECK(!Has(blocked, @"NSPanel") && !Has(blocked, @"_NSAlertPanel"), "not named by its window class");

    // A picture, though the alert was never shown.
    NSString *how = nil;
    NSData *png = SpliceKitDialog_capturePNG(window, &how);
    CHECK(png.length > 100, "an image of an off-screen alert");
    CHECK(Has(how, @"cacheDisplayInRect"), "drawn from its views when the window server has none: %s", how.UTF8String);
    // The drawing has no backdrop; the picture must be opaque so light text shows.
    NSBitmapImageRep *rep = [NSBitmapImageRep imageRepWithData:png];
    if (rep) {
        NSColor *corner = [rep colorAtX:2 y:2], *middle = [rep colorAtX:rep.pixelsWide / 2 y:rep.pixelsHigh / 2];
        CHECK(corner.alphaComponent > 0.99 && middle.alphaComponent > 0.99,
              "the picture is opaque (corner alpha %.2f)", corner.alphaComponent);
    }
    // Flags are JSON booleans, not 0/1.
    NSData *json = [NSJSONSerialization dataWithJSONObject:SpliceKitDialog_describe(window, NO) options:0 error:nil];
    NSString *jsonText = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
    CHECK(Has(jsonText, @"\"isModal\":false") && Has(jsonText, @"\"checked\":false") &&
          Has(jsonText, @"\"isDefault\":true"), "booleans serialize as true/false");
}

static void CheckCustomSheet(void) {
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 600, 500)
                                                   styleMask:NSWindowStyleMaskTitled
                                                     backing:NSBackingStoreBuffered defer:NO];
    window.title = @"Window";
    NSView *content = window.contentView;

    NSView *group = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 600, 100)];
    [content addSubview:group];
    NSTextField *label = [NSTextField labelWithString:@"Delete generated files for 3 events?"];
    [group addSubview:label];
    NSButton *deleteRender = [NSButton buttonWithTitle:@"Delete Render Files" target:nil action:nil];
    NSButton *deleteAll = [NSButton buttonWithTitle:@"Delete All" target:nil action:nil];
    [group addSubview:deleteRender];
    NSView *nested = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 300, 50)];
    [group addSubview:nested];
    [nested addSubview:deleteAll];
    NSButton *hidden = [NSButton buttonWithTitle:@"Hidden Button" target:nil action:nil];
    hidden.hidden = YES;
    [content addSubview:hidden];
    NSButton *cancel = [NSButton buttonWithTitle:@"Cancel" target:nil action:nil];
    cancel.keyEquivalent = @"\033";
    NSButton *ok = [NSButton buttonWithTitle:@"OK" target:nil action:nil];
    ok.keyEquivalent = @"\r";
    [content addSubview:cancel];
    [content addSubview:ok];
    NSButton *checkbox = [NSButton checkboxWithTitle:@"Include used clips only" target:nil action:nil];
    [content addSubview:checkbox];
    NSPopUpButton *popup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 120, 24) pullsDown:NO];
    [popup addItemsWithTitles:@[@"H.264", @"HEVC", @"ProRes 422"]];
    [content addSubview:popup];
    NSTextField *field = [NSTextField textFieldWithString:@"Untitled Compound"];
    [content addSubview:field];

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 200, 300, 120)];
    NSTableView *cellTable = [[NSTableView alloc] initWithFrame:scroll.bounds];
    NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:@"name"];
    col.title = @"Effect";
    [cellTable addTableColumn:col];
    ReaderTableSource *cellSource = [ReaderTableSource new];
    cellSource.rows = @[@"Stabilization", @"Optical Flow"];
    cellTable.dataSource = cellSource;
    scroll.documentView = cellTable;
    [content addSubview:scroll];
    [cellTable reloadData];

    NSScrollView *scroll2 = [[NSScrollView alloc] initWithFrame:NSMakeRect(300, 200, 300, 120)];
    NSTableView *viewTable = [[NSTableView alloc] initWithFrame:scroll2.bounds];
    [viewTable addTableColumn:[[NSTableColumn alloc] initWithIdentifier:@"file"]];
    ReaderTableSource *viewSource = [ReaderTableSource new];
    viewSource.viewBased = YES;
    viewSource.rows = @[@"Clip A.mov", @"Clip B.mov", @"Clip C.mov"];
    viewTable.dataSource = viewSource;
    viewTable.delegate = viewSource;
    scroll2.documentView = viewTable;
    [content addSubview:scroll2];
    [viewTable reloadData];

    // A stand-in for SwiftUI content: a class named the way SwiftUI's NSHostingView is.
    Class hostClass = objc_allocateClassPair([NSView class], "_TtGC7SwiftUI13NSHostingViewV4Test5Probe_", 0);
    objc_registerClassPair(hostClass);
    NSView *host = [[hostClass alloc] initWithFrame:NSMakeRect(0, 400, 200, 50)];
    [host addSubview:[NSTextField labelWithString:@"inside SwiftUI"]];
    [content addSubview:host];

    NSDictionary *els = SpliceKitDialog_collect(window);
    NSArray *titles = Titles(els[@"buttons"]);
    CHECK([titles isEqualToArray:(@[@"Delete Render Files", @"Delete All", @"Cancel", @"OK"])],
          "buttons in layout order, hidden and pop-up and checkbox left out: %s", [[titles description] UTF8String]);
    CHECK([els[@"popups"] count] == 1 && [els[@"popups"][0] isKindOfClass:[NSPopUpButton class]],
          "the pop-up menu is a pop-up, not a button");
    CHECK([els[@"checkboxes"] count] == 1, "one checkbox");
    CHECK([els[@"fields"] count] == 1, "one editable field");

    NSDictionary *d = SpliceKitDialog_describe(window, NO);
    NSArray *buttons = d[@"buttons"];
    for (NSUInteger i = 0; i < buttons.count && i < titles.count; i++) {
        CHECK([buttons[i][@"index"] integerValue] == (NSInteger)i && [buttons[i][@"title"] isEqualToString:titles[i]],
              "describe numbers button %lu as the collector does", (unsigned long)i);
    }
    CHECK([buttons[2][@"isCancel"] boolValue] && [buttons[3][@"isDefault"] boolValue], "Escape = cancel, Return = default");
    CHECK([d[@"popups"] count] == 1 && [d[@"popups"][0][@"selectedTitle"] isEqualToString:@"H.264"] &&
          [d[@"popups"][0][@"items"] count] == 3, "the pop-up's items are read");
    CHECK([d[@"message"] isEqualToString:@"Delete generated files for 3 events?"], "message is the first label: %s",
          [[d[@"message"] description] UTF8String]);
    CHECK(!Has(d[@"text"], @"inside SwiftUI"), "SwiftUI content is not walked");
    CHECK([d[@"unreadable"] count] == 1 && [d[@"unreadable"][0][@"kind"] isEqualToString:@"SwiftUI"],
          "SwiftUI content is reported as unreadable");
    CHECK(Has(d[@"unreadableNote"], @"image=True"), "the note points at the picture");

    NSArray *tables = d[@"tables"];
    CHECK(tables.count == 2, "two tables, got %lu", (unsigned long)tables.count);
    if (tables.count == 2) {
        CHECK([tables[0][@"rows"] isEqualToArray:(@[@"Stabilization", @"Optical Flow"])], "cell-based rows: %s",
              [[tables[0][@"rows"] description] UTF8String]);
        CHECK([tables[0][@"columns"] isEqualToArray:(@[@"Effect"])], "column header");
        CHECK([tables[1][@"rows"] isEqualToArray:(@[@"Clip A.mov", @"Clip B.mov", @"Clip C.mov"])] &&
              [tables[1][@"viewBased"] boolValue], "view-based rows: %s", [[tables[1][@"rows"] description] UTF8String]);
    }
    CHECK(Has(d[@"text"], @"Optical Flow") && Has(d[@"text"], @"Clip C.mov"), "table rows are in text");

    // Title matching.
    NSString *err = nil;
    NSArray<NSButton *> *collected = els[@"buttons"];
    CHECK(SpliceKitDialog_resolveButton(collected, @"Delete", nil, &err) == nil &&
          Has(err, @"Delete Render Files") && Has(err, @"Delete All"),
          "an ambiguous partial title is refused with both: %s", err.UTF8String);
    err = nil;
    CHECK(SpliceKitDialog_resolveButton(collected, @"delete all", nil, &err) == deleteAll, "exact title wins");
    CHECK(SpliceKitDialog_resolveButton(collected, @"OK", nil, &err) == ok, "OK");
    err = nil;
    CHECK(SpliceKitDialog_resolveButton(collected, @"Replace", nil, &err) == nil && Has(err, @"3 \"OK\""),
          "a miss lists the numbered buttons: %s", err.UTF8String);
    CHECK(SpliceKitDialog_resolveButton(collected, nil, @1, &err) == deleteAll, "index 1 = second listed");

    // A placeholder title gives way to the text.
    CHECK(Has(d[@"summary"], @"Delete generated files"), "summary from the labels: %s", [[d[@"summary"] description] UTF8String]);
    NSString *line = SpliceKitDialog_oneLine(d);
    CHECK(Has(line, @"Delete generated files") && Has(line, @"Delete Render Files, Delete All, Cancel, OK"),
          "one line: %s", line.UTF8String);
}

static void CheckDuplicateExactTitles(void) {
    NSButton *a = [NSButton buttonWithTitle:@"Replace" target:nil action:nil];
    NSButton *b = [NSButton buttonWithTitle:@"Replace" target:nil action:nil];
    NSString *err = nil;
    CHECK(SpliceKitDialog_resolveButton(@[a, b], @"Replace", nil, &err) == nil && Has(err, @"index"),
          "two buttons with the same title need an index: %s", err.UTF8String);
}

// A sheet on the modal window (the Save sheet on the Export panel) is the pop-up that
// waits for an answer, so it comes before the window under it.
static void CheckSheetOnModalComesFirst(void) {
    NSPanel *modal = [[NSPanel alloc] initWithContentRect:NSMakeRect(200, 200, 500, 300)
                                                styleMask:NSWindowStyleMaskTitled
                                                  backing:NSBackingStoreBuffered defer:NO];
    modal.title = @"Export File";
    NSWindow *sheet = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 300, 150)
                                                  styleMask:NSWindowStyleMaskTitled
                                                    backing:NSBackingStoreBuffered defer:NO];
    sheet.title = @"Save";
    NSModalSession session = [NSApp beginModalSessionForWindow:modal];
    [modal beginSheet:sheet completionHandler:nil];
    for (int i = 0; i < 20 && ![sheet isVisible]; i++) {
        [NSApp runModalSession:session];
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    }
    if ([NSApp modalWindow] == modal && [sheet isVisible]) {
        NSArray *c = SpliceKitDialog_candidates(YES, nil);
        CHECK(c.count >= 2 && c[0][@"window"] == sheet && [c[0][@"type"] isEqualToString:@"sheet"] &&
              c[1][@"window"] == modal && [c[1][@"type"] isEqualToString:@"modal"],
              "the modal's sheet is dialog 0, the modal dialog 1 (got %lu)", (unsigned long)c.count);
        CHECK([c[0][@"parentWindow"] isEqualToString:@"Export File"], "the sheet names its parent");
    } else {
        printf("note: no modal session with a sheet here; order check skipped\n");
    }
    [modal endSheet:sheet];
    [NSApp endModalSession:session];
    [modal orderOut:nil];
}

static void CheckFilePanelLine(void) {
    NSString *line = SpliceKitDialog_oneLine(@{@"message": @"Save", @"buttons": @[], @"isFilePanel": @YES,
                                               @"panelKind": @"save", @"nameField": @"out.mov"});
    CHECK(Has(line, @"a save panel for \"out.mov\"") && Has(line, @"dismiss_dialog()") &&
          !Has(line, @"(none)"), "a file panel's line says only cancel works: %s", line.UTF8String);
}

// With no app-modal window, a sheet on a sheet is the one waiting for an answer, so it
// is dialog 0; an FCP tool panel (the Keyword Editor) is not a pop-up at all.
static void CheckSheetChainAndToolPanels(void) {
    NSWindow *doc = [[NSWindow alloc] initWithContentRect:NSMakeRect(100, 100, 700, 500)
                                                styleMask:NSWindowStyleMaskTitled
                                                  backing:NSBackingStoreBuffered defer:NO];
    doc.title = @"Project";
    [doc orderFront:nil];
    NSWindow *outer = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 400, 300)
                                                  styleMask:NSWindowStyleMaskTitled
                                                    backing:NSBackingStoreBuffered defer:NO];
    outer.title = @"Export File";
    NSWindow *inner = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 300, 150)
                                                  styleMask:NSWindowStyleMaskTitled
                                                    backing:NSBackingStoreBuffered defer:NO];
    inner.title = @"Save";
    [doc beginSheet:outer completionHandler:nil];
    [outer beginSheet:inner completionHandler:nil];
    Class toolClass = objc_allocateClassPair([NSPanel class], "FFKeywordEditorTestPanel", 0);
    if (toolClass) objc_registerClassPair(toolClass);
    toolClass = NSClassFromString(@"FFKeywordEditorTestPanel");
    NSPanel *tool = [[toolClass alloc] initWithContentRect:NSMakeRect(50, 50, 300, 200)
                                                 styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                                   backing:NSBackingStoreBuffered defer:NO];
    tool.title = @"Keywords for Project";
    [tool orderFront:nil];
    for (int i = 0; i < 20 && !([outer isVisible] && [inner isVisible]); i++) {
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    }
    if ([outer isVisible] && [inner isVisible] && [tool isVisible]) {
        NSMutableArray *others = [NSMutableArray array];
        NSArray *c = SpliceKitDialog_candidates(NO, others);
        CHECK(c.count == 2 && c[0][@"window"] == inner && c[1][@"window"] == outer,
              "the inner sheet is dialog 0, the outer one dialog 1 (got %lu)", (unsigned long)c.count);
        if (c.count == 2) {
            CHECK([c[0][@"parentWindow"] isEqualToString:@"Export File"] &&
                  [c[1][@"parentWindow"] isEqualToString:@"Project"], "each sheet names its own parent");
        }
        BOOL toolListed = NO;
        for (NSDictionary *o in others) if ([o[@"title"] isEqualToString:@"Keywords for Project"]) toolListed = YES;
        CHECK(toolListed, "the tool panel is listed among the other windows");
        for (NSDictionary *one in c) CHECK(one[@"window"] != tool, "the tool panel is not a pop-up");
    } else {
        printf("note: sheets did not come up here; sheet-chain check skipped\n");
    }
    [outer endSheet:inner];
    [doc endSheet:outer];
    [tool orderOut:nil];
    [doc orderOut:nil];
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 2 || strcmp(argv[1], "check") != 0) {
            fprintf(stderr, "usage: dialog_reader_test check\n");
            return 2;
        }
        [NSApplication sharedApplication];
        CheckAlert();
        CheckCustomSheet();
        CheckDuplicateExactTitles();
        CheckSheetOnModalComesFirst();
        CheckFilePanelLine();
        CheckSheetChainAndToolPanels();
        if (sFailures) {
            fprintf(stderr, "%d check(s) failed\n", sFailures);
            return 1;
        }
        printf("ok\n");
        return 0;
    }
}
