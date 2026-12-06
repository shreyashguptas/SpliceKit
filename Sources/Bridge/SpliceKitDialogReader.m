//
//  SpliceKitDialogReader.m
//  SpliceKit - finding and reading Final Cut Pro's pop-ups. See SpliceKitDialogReader.h.
//
//  Every walk here is iterative and every view read is wrapped in @try: a recursive
//  walker over a deep view tree is what crashed toggle_dialog_checkbox.
//

#import "SpliceKitDialogReader.h"
#import <objc/message.h>
#import <objc/runtime.h>

static const NSUInteger kSKDMaxNodes = 8192;
static const NSUInteger kSKDMaxTableRows = 100;
static const NSUInteger kSKDMaxTextLength = 20000;

#pragma mark - Small helpers

static NSArray *SKD_subviews(NSView *view) {
    if (!view) return nil;
    @try {
        NSArray *subs = [view subviews];
        return subs ? [subs copy] : nil;
    } @catch (NSException *e) {
        return nil;
    }
}

static NSString *SKD_string(id value) {
    if ([value isKindOfClass:[NSString class]]) return value;
    if ([value isKindOfClass:[NSAttributedString class]]) return [(NSAttributedString *)value string];
    if ([value isKindOfClass:[NSNumber class]]) return [(NSNumber *)value stringValue];
    return nil;
}

static NSString *SKD_trim(NSString *s) {
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
}

static NSString *SKD_clip(NSString *s, NSUInteger max) {
    if (s.length <= max) return s;
    return [[s substringToIndex:max] stringByAppendingString:@"…"];
}

// SwiftUI content (NSHostingView and its generic specialisations, mangled as
// _TtGC7SwiftUI13NSHostingView...). AppKit's own _NSCoreHostingView, which draws
// ordinary buttons, is not SwiftUI content and does not match.
static BOOL SKD_isSwiftUIHost(NSView *view) {
    for (Class cls = [view class]; cls && cls != [NSView class]; cls = class_getSuperclass(cls)) {
        NSString *name = NSStringFromClass(cls);
        if ([name containsString:@"SwiftUI"] && [name containsString:@"Hosting"]) return YES;
        if ([name isEqualToString:@"NSHostingView"]) return YES;
    }
    return NO;
}

#pragma mark - Alerts

NSAlert *SpliceKitDialog_alertForWindow(NSWindow *window) {
    if (!window) return nil;
    @try {
        id delegate = [window delegate];
        if ([delegate isKindOfClass:[NSAlert class]]) return delegate;
    } @catch (NSException *e) {}
    return nil;
}

#pragma mark - Checkboxes

// AppKit builds a checkbox as a plain NSButton whose cell both shows and highlights
// its state by its contents; a radio button has the same cell shape and is told apart
// by the image the cell draws. FCP additionally ships button subclasses with
// "Checkbox" in the class name. (-allowsMixedState is NO on an ordinary two-state
// checkbox, and FCP's Remove Attributes sheet is built from stock NSButtons.)
static BOOL SKD_buttonIsCheckboxLike(NSButton *btn, BOOL *outIsRadio) {
    if (outIsRadio) *outIsRadio = NO;
    if (!btn) return NO;
    @try {
        NSString *cls = [btn className] ?: @"";
        if ([cls rangeOfString:@"checkbox" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
        id cell = [btn cell];
        if (![cell isKindOfClass:[NSButtonCell class]]) return NO;
        NSButtonCell *bc = (NSButtonCell *)cell;
        if ([bc showsStateBy] != NSContentsCellMask) return NO;
        if ([bc highlightsBy] != NSContentsCellMask) return NO;
        NSString *imageName = [[bc image] name] ?: @"";
        if ([imageName isEqualToString:@"NSRadioButton"]) {
            if (outIsRadio) *outIsRadio = YES;
        }
        return YES;
    } @catch (NSException *e) {}
    return NO;
}

#pragma mark - The collector

NSDictionary<NSString *, NSArray *> *SpliceKitDialog_collect(NSWindow *window) {
    NSMutableArray *buttons = [NSMutableArray array];
    NSMutableArray *checkboxes = [NSMutableArray array];
    NSMutableArray *popups = [NSMutableArray array];
    NSMutableArray *fields = [NSMutableArray array];
    NSMutableArray *labels = [NSMutableArray array];
    NSMutableArray *textViews = [NSMutableArray array];
    NSMutableArray *tables = [NSMutableArray array];
    NSMutableArray *segmented = [NSMutableArray array];
    NSMutableArray *sliders = [NSMutableArray array];
    NSMutableArray *unreadable = [NSMutableArray array];

    NSView *root = nil;
    @try { root = [window contentView]; } @catch (NSException *e) {}

    // Depth-first, children in subview order: a stable order that follows the layout.
    NSMutableArray *stack = [NSMutableArray array];
    if (root) [stack addObject:root];
    NSUInteger visited = 0;
    while (stack.count > 0 && visited < kSKDMaxNodes) {
        NSView *view = stack.lastObject;
        [stack removeLastObject];
        visited++;
        BOOL descend = YES;
        @try {
            if ([view isHidden]) continue;
            if (SKD_isSwiftUIHost(view)) {
                [unreadable addObject:view];
                descend = NO;
            } else if ([view isKindOfClass:[NSPopUpButton class]]) {
                // Before NSButton: a pop-up button is an NSButton subclass.
                [popups addObject:view];
                descend = NO;
            } else if ([view isKindOfClass:[NSButton class]]) {
                NSButton *btn = (NSButton *)view;
                if (SKD_buttonIsCheckboxLike(btn, NULL)) {
                    [checkboxes addObject:btn];
                } else if ([btn title].length > 0) {
                    [buttons addObject:btn];
                }
                descend = NO;
            } else if ([view isKindOfClass:[NSTextField class]]) {
                NSTextField *tf = (NSTextField *)view;
                if ([tf isEditable]) {
                    [fields addObject:tf];
                } else if ([tf stringValue].length > 0) {
                    [labels addObject:tf];
                }
                descend = NO;
            } else if ([view isKindOfClass:[NSTextView class]]) {
                NSTextView *tv = (NSTextView *)view;
                if (![tv isFieldEditor]) [textViews addObject:tv];
                descend = NO;
            } else if ([view isKindOfClass:[NSTableView class]]) {
                [tables addObject:view];
                descend = NO;
            } else if ([view isKindOfClass:[NSSegmentedControl class]]) {
                [segmented addObject:view];
                descend = NO;
            } else if ([view isKindOfClass:[NSSlider class]]) {
                [sliders addObject:view];
                descend = NO;
            }
        } @catch (NSException *e) {
            descend = NO;
        }
        if (!descend) continue;
        NSArray *subs = SKD_subviews(view);
        for (NSView *sub in [subs reverseObjectEnumerator]) {
            if (sub) [stack addObject:sub];
        }
    }

    // An alert numbers its buttons the way NSAlert does: index 0 is the first button
    // added (NSAlertFirstButtonReturn, the default), whatever order the layout puts
    // them in on screen. Any other button (an accessory's) follows.
    NSAlert *alert = SpliceKitDialog_alertForWindow(window);
    if (alert) {
        NSMutableArray *ordered = [NSMutableArray array];
        @try {
            for (NSButton *b in [alert buttons]) {
                if (![b isHidden] && ![ordered containsObject:b]) [ordered addObject:b];
            }
        } @catch (NSException *e) {}
        for (NSButton *b in buttons) {
            if (![ordered containsObject:b]) [ordered addObject:b];
        }
        buttons = ordered;
    }

    return @{
        @"buttons": buttons, @"checkboxes": checkboxes, @"popups": popups, @"fields": fields,
        @"labels": labels, @"textViews": textViews, @"tables": tables, @"segmented": segmented,
        @"sliders": sliders, @"unreadable": unreadable,
    };
}

#pragma mark - Buttons

static BOOL SKD_buttonIsDefault(NSButton *b, NSWindow *window, NSAlert *alert, NSArray *buttonsWithKeys,
                                NSUInteger index) {
    @try {
        if ([[b keyEquivalent] isEqualToString:@"\r"]) return YES;
        NSButtonCell *defaultCell = [window defaultButtonCell];
        if (defaultCell && defaultCell == [b cell]) return YES;
        // An alert that has not been shown yet has no key equivalents; NSAlert makes its
        // first button the default (Return) when it lays out.
        if (alert && buttonsWithKeys.count == 0 && index == 0) return YES;
    } @catch (NSException *e) {}
    return NO;
}

static BOOL SKD_buttonIsCancel(NSButton *b) {
    @try {
        if ([[b keyEquivalent] isEqualToString:@"\033"]) return YES;
        NSString *title = SKD_trim([b title]);
        return [title caseInsensitiveCompare:@"Cancel"] == NSOrderedSame;
    } @catch (NSException *e) {}
    return NO;
}

NSButton *SpliceKitDialog_resolveButton(NSArray<NSButton *> *buttons, NSString *title,
                                         NSNumber *index, NSString **error) {
    NSMutableArray *names = [NSMutableArray array];
    for (NSUInteger i = 0; i < buttons.count; i++) {
        [names addObject:[NSString stringWithFormat:@"%lu \"%@\"", (unsigned long)i, [buttons[i] title] ?: @""]];
    }
    NSString *available = names.count ? [names componentsJoinedByString:@", "] : @"(none)";

    if (title.length > 0) {
        NSString *want = SKD_trim(title);
        NSMutableArray<NSButton *> *exact = [NSMutableArray array];
        for (NSButton *b in buttons) {
            if ([SKD_trim([b title]) caseInsensitiveCompare:want] == NSOrderedSame) [exact addObject:b];
        }
        if (exact.count == 1) return exact[0];
        if (exact.count > 1) {
            if (error) *error = [NSString stringWithFormat:
                @"%lu buttons are titled '%@'; pass index instead. Buttons: %@",
                (unsigned long)exact.count, title, available];
            return nil;
        }
        NSMutableArray<NSButton *> *partial = [NSMutableArray array];
        for (NSButton *b in buttons) {
            if ([[b title] localizedCaseInsensitiveContainsString:want]) [partial addObject:b];
        }
        if (partial.count == 1) return partial[0];
        if (partial.count > 1) {
            NSMutableArray *matched = [NSMutableArray array];
            for (NSButton *b in partial) {
                [matched addObject:[NSString stringWithFormat:@"%lu \"%@\"",
                                    (unsigned long)[buttons indexOfObject:b], [b title] ?: @""]];
            }
            if (error) *error = [NSString stringWithFormat:
                @"'%@' matches more than one button: %@. Pass the full title or index.",
                title, [matched componentsJoinedByString:@", "]];
            return nil;
        }
        if (error) *error = [NSString stringWithFormat:@"Button '%@' not found. Buttons: %@", title, available];
        return nil;
    }
    if (index) {
        NSInteger i = [index integerValue];
        if (i >= 0 && i < (NSInteger)buttons.count) return buttons[(NSUInteger)i];
        if (error) *error = [NSString stringWithFormat:@"No button at index %ld. Buttons: %@", (long)i, available];
        return nil;
    }
    if (error) *error = @"button (title) or index parameter required";
    return nil;
}

#pragma mark - Tables

static NSString *SKD_textInView(NSView *root) {
    NSMutableArray *parts = [NSMutableArray array];
    NSMutableArray *stack = [NSMutableArray arrayWithObject:root];
    NSUInteger visited = 0;
    while (stack.count > 0 && visited < 256) {
        NSView *v = stack.lastObject;
        [stack removeLastObject];
        visited++;
        @try {
            if ([v isHidden]) continue;
            if ([v isKindOfClass:[NSTextField class]]) {
                NSString *s = [(NSTextField *)v stringValue];
                if (s.length) [parts addObject:s];
                continue;
            }
            if ([v isKindOfClass:[NSButton class]] && ![v isKindOfClass:[NSPopUpButton class]]) {
                NSString *s = [(NSButton *)v title];
                if (s.length) [parts addObject:s];
                continue;
            }
        } @catch (NSException *e) { continue; }
        for (NSView *sub in [SKD_subviews(v) reverseObjectEnumerator]) [stack addObject:sub];
    }
    return [parts componentsJoinedByString:@" "];
}

static NSString *SKD_dataSourceValue(NSTableView *table, NSTableColumn *column, NSInteger row) {
    @try {
        id ds = [table dataSource];
        if ([table isKindOfClass:[NSOutlineView class]]) {
            NSOutlineView *ov = (NSOutlineView *)table;
            SEL sel = @selector(outlineView:objectValueForTableColumn:byItem:);
            if ([ds respondsToSelector:sel]) {
                id item = [ov itemAtRow:row];
                id value = ((id (*)(id, SEL, id, id, id))objc_msgSend)(ds, sel, ov, column, item);
                return SKD_string(value);
            }
        } else {
            SEL sel = @selector(tableView:objectValueForTableColumn:row:);
            if ([ds respondsToSelector:sel]) {
                id value = ((id (*)(id, SEL, id, id, NSInteger))objc_msgSend)(ds, sel, table, column, row);
                return SKD_string(value);
            }
        }
    } @catch (NSException *e) {}
    return nil;
}

static NSDictionary *SKD_readTable(NSTableView *table, NSUInteger tableIndex) {
    NSMutableDictionary *t = [NSMutableDictionary dictionary];
    t[@"index"] = @(tableIndex);
    t[@"kind"] = [table isKindOfClass:[NSOutlineView class]] ? @"outline" : @"table";
    @try {
        NSInteger rowCount = [table numberOfRows];
        t[@"rowCount"] = @(rowCount);
        NSArray<NSTableColumn *> *allColumns = [table tableColumns];
        NSMutableArray *columnIndexes = [NSMutableArray array];
        NSMutableArray *headers = [NSMutableArray array];
        for (NSUInteger c = 0; c < allColumns.count; c++) {
            NSTableColumn *col = allColumns[c];
            if ([col isHidden]) continue;
            [columnIndexes addObject:@(c)];
            [headers addObject:[col title] ?: @""];
        }
        BOOL anyHeader = NO;
        for (NSString *h in headers) if (h.length) { anyHeader = YES; break; }
        if (anyHeader) t[@"columns"] = headers;

        id delegate = [table delegate];
        BOOL viewBased = [delegate respondsToSelector:@selector(tableView:viewForTableColumn:row:)] ||
                         [delegate respondsToSelector:@selector(outlineView:viewForTableColumn:item:)];
        t[@"viewBased"] = @(viewBased);

        NSMutableArray *rows = [NSMutableArray array];
        NSUInteger unread = 0;
        NSInteger limit = MIN(rowCount, (NSInteger)kSKDMaxTableRows);
        for (NSInteger r = 0; r < limit; r++) {
            NSMutableArray *cells = [NSMutableArray array];
            BOOL anyText = NO;
            for (NSNumber *ci in columnIndexes) {
                NSInteger c = [ci integerValue];
                NSString *s = nil;
                @try {
                    if (viewBased) {
                        // Only rows that exist on screen have views; making one here would
                        // run the delegate, so rows off screen fall back to the data source.
                        NSView *cellView = [table viewAtColumn:c row:r makeIfNecessary:NO];
                        if (cellView) s = SKD_textInView(cellView);
                    } else {
                        // Cell-based tables have no text views to read; the prepared
                        // cell is the one AppKit draws.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                        NSCell *cell = [table preparedCellAtColumn:c row:r];
#pragma clang diagnostic pop
                        s = [cell stringValue];
                    }
                } @catch (NSException *e) { s = nil; }
                if (s.length == 0) s = SKD_dataSourceValue(table, allColumns[(NSUInteger)c], r);
                if (s.length) anyText = YES;
                [cells addObject:s ?: @""];
            }
            if (!anyText) unread++;
            NSString *line = [cells componentsJoinedByString:@"\t"];
            if ([table isKindOfClass:[NSOutlineView class]]) {
                NSInteger level = [(NSOutlineView *)table levelForRow:r];
                [rows addObject:@{@"text": line, @"level": @(level)}];
            } else {
                [rows addObject:line];
            }
        }
        t[@"rows"] = rows;
        if (rowCount > limit) t[@"truncated"] = @YES;
        if (unread > 0) {
            t[@"unreadRows"] = @(unread);
            t[@"note"] = @"Some rows gave no text (off screen in a view-based table, or image-only cells): "
                         @"detect_dialog(image=True) shows what is visible.";
        }
    } @catch (NSException *e) {
        t[@"error"] = e.reason ?: @"threw while being read";
    }
    return t;
}

#pragma mark - View tree dump

static NSArray *SKD_describeViewTree(NSView *root, NSUInteger maxNodes) {
    NSMutableArray *nodes = [NSMutableArray array];
    if (!root) return nodes;
    if (maxNodes == 0) maxNodes = 2048;

    NSMutableArray *stack = [NSMutableArray arrayWithObject:@[root, @0]];
    while (stack.count > 0 && nodes.count < maxNodes) {
        NSArray *entry = [stack lastObject];
        [stack removeLastObject];
        NSView *view = entry[0];
        NSInteger depth = [entry[1] integerValue];

        NSMutableDictionary *node = [NSMutableDictionary dictionary];
        node[@"depth"] = @(depth);
        node[@"class"] = NSStringFromClass([view class]);
        @try {
            node[@"frame"] = NSStringFromRect([view frame]);
            node[@"hidden"] = @([view isHidden]);
            NSString *ident = [view identifier];
            if (ident.length > 0) node[@"identifier"] = ident;
            if ([view isKindOfClass:[NSControl class]]) {
                NSControl *ctl = (NSControl *)view;
                node[@"enabled"] = @([ctl isEnabled]);
                NSString *sv = [ctl stringValue];
                if (sv.length > 0) node[@"stringValue"] = SKD_clip(sv, 500);
            }
            if ([view isKindOfClass:[NSTextView class]]) {
                node[@"string"] = SKD_clip([(NSTextView *)view string] ?: @"", 500);
            }
            if ([view isKindOfClass:[NSButton class]]) {
                NSButton *btn = (NSButton *)view;
                node[@"title"] = [btn title] ?: @"";
                node[@"state"] = @([btn state]);
                id cell = [btn cell];
                if ([cell isKindOfClass:[NSButtonCell class]]) {
                    NSButtonCell *bc = (NSButtonCell *)cell;
                    node[@"cellClass"] = NSStringFromClass([bc class]);
                    node[@"showsStateBy"] = @([bc showsStateBy]);
                    node[@"highlightsBy"] = @([bc highlightsBy]);
                    NSString *imageName = [[bc image] name];
                    if (imageName.length > 0) node[@"cellImage"] = imageName;
                }
            }
        } @catch (NSException *e) {
            node[@"error"] = e.reason ?: @"threw while being read";
        }
        [nodes addObject:node];

        for (NSView *sub in [SKD_subviews(view) reverseObjectEnumerator]) {
            if (sub) [stack addObject:@[sub, @(depth + 1)]];
        }
    }
    if (nodes.count >= maxNodes) {
        [nodes addObject:@{@"note": [NSString stringWithFormat:
            @"stopped at the %lu-node cap", (unsigned long)maxNodes]}];
    }
    return nodes;
}

#pragma mark - Describe

static void SKD_addFilePanelInfo(NSWindow *window, NSMutableDictionary *info) {
    if (![window isKindOfClass:[NSSavePanel class]]) return;
    BOOL isOpenPanel = [window isKindOfClass:[NSOpenPanel class]];
    info[@"isFilePanel"] = @YES;
    info[@"panelKind"] = isOpenPanel ? @"open" : @"save";
    info[@"panelDismiss"] = @"cancel: on the panel only (confirm/Save/Open not supported from bridge)";
    NSSavePanel *panel = (NSSavePanel *)window;
    @try {
        NSString *n = panel.nameFieldStringValue;
        info[@"nameField"] = [n isKindOfClass:[NSString class]] ? n : @"";
        NSURL *dir = panel.directoryURL;
        info[@"directoryURL"] = [dir isKindOfClass:[NSURL class]] ? (dir.absoluteString ?: @"") : @"";
        info[@"directoryPath"] = [dir isKindOfClass:[NSURL class]] ? (dir.path ?: @"") : @"";
    } @catch (NSException *e) {}
}

NSMutableDictionary *SpliceKitDialog_describe(NSWindow *window, BOOL includeViewTree) {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    if (!window) return info;
    @try {
        info[@"title"] = [window title] ?: @"";
        info[@"class"] = NSStringFromClass([window class]);
        info[@"visible"] = @([window isVisible]);
        info[@"isSheet"] = @([window isSheet]);
        info[@"isModal"] = @((BOOL)(window == [NSApp modalWindow]));
        info[@"frame"] = NSStringFromRect([window frame]);
        info[@"windowNumber"] = @([window windowNumber]);
    } @catch (NSException *e) {}

    NSDictionary *els = SpliceKitDialog_collect(window);
    NSAlert *alert = SpliceKitDialog_alertForWindow(window);
    NSMutableArray *allText = [NSMutableArray array];

    // Buttons, numbered as click_dialog_button(index=) takes them.
    NSArray<NSButton *> *buttonObjects = els[@"buttons"];
    NSMutableArray *buttonsWithKeys = [NSMutableArray array];
    for (NSButton *b in buttonObjects) {
        @try { if ([b keyEquivalent].length) [buttonsWithKeys addObject:b]; } @catch (NSException *e) {}
    }
    NSArray *alertButtons = nil;
    @try { alertButtons = alert ? [alert buttons] : nil; } @catch (NSException *e) {}
    NSMutableArray *buttons = [NSMutableArray array];
    for (NSUInteger i = 0; i < buttonObjects.count; i++) {
        NSButton *b = buttonObjects[i];
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        d[@"index"] = @(i);
        @try {
            d[@"title"] = [b title] ?: @"";
            d[@"enabled"] = @([b isEnabled]);
            d[@"isDefault"] = @(SKD_buttonIsDefault(b, window, alert, buttonsWithKeys, i));
            d[@"isCancel"] = @(SKD_buttonIsCancel(b));
            d[@"keyEquivalent"] = [b keyEquivalent] ?: @"";
            d[@"tag"] = @([b tag]);
            if (alertButtons && [alertButtons containsObject:b]) d[@"returnCode"] = @([b tag]);
        } @catch (NSException *e) {}
        [buttons addObject:d];
    }
    info[@"buttons"] = buttons;

    // Checkboxes and radio buttons.
    NSMutableArray *checkboxes = [NSMutableArray array];
    for (NSButton *btn in els[@"checkboxes"]) {
        @try {
            BOOL isRadio = NO;
            SKD_buttonIsCheckboxLike(btn, &isRadio);
            NSInteger state = [btn state];
            NSMutableDictionary *d = [@{
                @"index": @(checkboxes.count),
                @"title": [btn title] ?: @"",
                @"checked": @((BOOL)(state == NSControlStateValueOn)),
                @"state": state == NSControlStateValueMixed ? @"mixed"
                         : (state == NSControlStateValueOn ? @"on" : @"off"),
                @"kind": isRadio ? @"radio" : @"checkbox",
                @"enabled": @([btn isEnabled]),
                @"tag": @([btn tag]),
            } mutableCopy];
            @try {
                if (alert && [alert showsSuppressionButton] && [alert suppressionButton] == btn) {
                    d[@"isSuppressionButton"] = @YES;
                }
            } @catch (NSException *e) {}
            [checkboxes addObject:d];
        } @catch (NSException *e) {}
    }
    info[@"checkboxes"] = checkboxes;

    // Pop-up menus.
    NSMutableArray *popups = [NSMutableArray array];
    for (NSPopUpButton *popup in els[@"popups"]) {
        @try {
            NSMutableArray *items = [NSMutableArray array];
            for (NSMenuItem *item in [popup itemArray]) {
                if ([item isSeparatorItem] || [item isHidden]) continue;
                [items addObject:@{@"title": [item title] ?: @"", @"selected": @((BOOL)([popup selectedItem] == item))}];
            }
            [popups addObject:@{@"index": @(popups.count), @"selectedTitle": [popup titleOfSelectedItem] ?: @"",
                                @"items": items, @"enabled": @([popup isEnabled]), @"tag": @([popup tag])}];
        } @catch (NSException *e) {}
    }
    info[@"popups"] = popups;

    // Editable fields (a secure field's value is never read back).
    NSMutableArray *fields = [NSMutableArray array];
    for (NSTextField *tf in els[@"fields"]) {
        @try {
            BOOL secure = [tf isKindOfClass:[NSSecureTextField class]];
            NSMutableDictionary *d = [@{@"index": @(fields.count),
                                        @"value": secure ? @"" : ([tf stringValue] ?: @""),
                                        @"placeholder": [tf placeholderString] ?: @"",
                                        @"editable": @YES, @"tag": @([tf tag])} mutableCopy];
            if (secure) d[@"secure"] = @YES;
            [fields addObject:d];
        } @catch (NSException *e) {}
    }
    info[@"textFields"] = fields;

    // Labels, then the pseudo-labels for segmented controls and sliders.
    NSMutableArray *labels = [NSMutableArray array];
    for (NSTextField *tf in els[@"labels"]) {
        @try {
            NSString *text = [tf stringValue] ?: @"";
            [labels addObject:@{@"text": text, @"tag": @([tf tag])}];
            [allText addObject:text];
        } @catch (NSException *e) {}
    }
    for (NSSegmentedControl *seg in els[@"segmented"]) {
        @try {
            NSMutableArray *segments = [NSMutableArray array];
            for (NSInteger i = 0; i < seg.segmentCount; i++) {
                [segments addObject:@{@"label": [seg labelForSegment:i] ?: @"",
                                      @"selected": @((BOOL)(seg.selectedSegment == i)), @"index": @(i)}];
            }
            [labels addObject:@{@"text": @"[segmented control]", @"segments": segments}];
        } @catch (NSException *e) {}
    }
    for (NSSlider *slider in els[@"sliders"]) {
        @try {
            [labels addObject:@{@"text": @"[slider]", @"value": @([slider doubleValue]),
                                @"min": @([slider minValue]), @"max": @([slider maxValue])}];
        } @catch (NSException *e) {}
    }
    info[@"labels"] = labels;

    // Text views: long or scrolling messages.
    NSMutableArray *textViews = [NSMutableArray array];
    for (NSTextView *tv in els[@"textViews"]) {
        @try {
            NSString *s = [tv string] ?: @"";
            NSMutableDictionary *d = [@{@"index": @(textViews.count), @"text": SKD_clip(s, kSKDMaxTextLength),
                                        @"editable": @([tv isEditable])} mutableCopy];
            if (s.length > kSKDMaxTextLength) d[@"truncated"] = @YES;
            [textViews addObject:d];
            if (s.length) [allText addObject:SKD_clip(s, kSKDMaxTextLength)];
        } @catch (NSException *e) {}
    }
    if (textViews.count) info[@"textViews"] = textViews;

    // Tables and outline views: lists of files or effects.
    NSMutableArray *tables = [NSMutableArray array];
    for (NSTableView *table in els[@"tables"]) {
        NSDictionary *t = SKD_readTable(table, tables.count);
        [tables addObject:t];
        for (id row in t[@"rows"]) {
            NSString *line = [row isKindOfClass:[NSDictionary class]] ? row[@"text"] : row;
            if ([line isKindOfClass:[NSString class]] && SKD_trim(line).length) [allText addObject:line];
        }
    }
    if (tables.count) info[@"tables"] = tables;

    // SwiftUI content cannot be read through AppKit.
    NSMutableArray *unreadable = [NSMutableArray array];
    for (NSView *v in els[@"unreadable"]) {
        @try {
            [unreadable addObject:@{@"class": NSStringFromClass([v class]), @"frame": NSStringFromRect([v frame]),
                                    @"kind": @"SwiftUI"}];
        } @catch (NSException *e) {}
    }
    if (unreadable.count) {
        info[@"unreadable"] = unreadable;
        info[@"unreadableNote"] = @"Part of this pop-up is SwiftUI content, which SpliceKit cannot read as text. "
                                  @"detect_dialog(image=True) shows it.";
    }

    // The message: an alert's exact text, else the first label.
    if (alert) {
        NSMutableDictionary *a = [NSMutableDictionary dictionary];
        @try {
            a[@"messageText"] = [alert messageText] ?: @"";
            a[@"informativeText"] = [alert informativeText] ?: @"";
            a[@"alertStyle"] = [alert alertStyle] == NSAlertStyleCritical ? @"critical"
                             : ([alert alertStyle] == NSAlertStyleInformational ? @"informational" : @"warning");
            a[@"showsSuppressionButton"] = @([alert showsSuppressionButton]);
            if ([alert showsSuppressionButton]) {
                NSButton *s = [alert suppressionButton];
                a[@"suppressionTitle"] = [s title] ?: @"";
                a[@"suppressionChecked"] = @((BOOL)([s state] == NSControlStateValueOn));
            }
            NSView *accessory = [alert accessoryView];
            if (accessory) {
                NSString *accText = nil;
                if ([accessory isKindOfClass:[NSTextView class]]) accText = [(NSTextView *)accessory string];
                else if ([accessory isKindOfClass:[NSScrollView class]] &&
                         [[(NSScrollView *)accessory documentView] isKindOfClass:[NSTextView class]]) {
                    accText = [(NSTextView *)[(NSScrollView *)accessory documentView] string];
                } else {
                    accText = SKD_textInView(accessory);
                }
                a[@"accessoryText"] = SKD_clip(accText ?: @"", kSKDMaxTextLength);
            }
        } @catch (NSException *e) {}
        info[@"alert"] = a;
        info[@"message"] = a[@"messageText"] ?: @"";
        info[@"informativeText"] = a[@"informativeText"] ?: @"";
    } else {
        // The first line of text that is not a field's label ("Description:" heads a
        // field of the Export panel; it says nothing about what the window asks).
        NSString *first = @"";
        for (NSString *t in allText) {
            NSString *trimmed = SKD_trim(t);
            if (trimmed.length && ![trimmed hasSuffix:@":"]) { first = t; break; }
        }
        info[@"message"] = first;
    }
    info[@"text"] = [allText componentsJoinedByString:@"\n"];

    // A name for the dialog when its title is a placeholder (the Compound Clip Name
    // sheet is titled "Window"): the alert message, the labels of its fields, else its
    // buttons, else its class.
    NSString *title = info[@"title"] ?: @"";
    NSString *summary = title;
    if (title.length == 0 || [title isEqualToString:@"Window"] || [title isEqualToString:@"Untitled"]
        || [title isEqualToString:@"Panel"]) {
        NSMutableArray *texts = [NSMutableArray array];
        if (alert && [info[@"message"] length]) {
            summary = [NSString stringWithFormat:@"alert \"%@\"", info[@"message"]];
        } else {
            for (NSDictionary *label in labels) {
                NSString *t = label[@"text"];
                if (t.length > 0 && ![t hasPrefix:@"["] && [t hasSuffix:@":"]) [texts addObject:t];
                if (texts.count >= 3) break;
            }
            for (NSDictionary *label in labels) {
                if (texts.count >= 2) break;
                NSString *t = label[@"text"];
                if (t.length > 0 && ![t hasPrefix:@"["] && ![t hasSuffix:@":"]) [texts addObject:t];
            }
            if (texts.count > 0) {
                summary = [NSString stringWithFormat:@"fields %@", [texts componentsJoinedByString:@" / "]];
            } else {
                for (NSDictionary *button in buttons) {
                    NSString *t = button[@"title"];
                    if (t.length > 0) [texts addObject:t];
                    if (texts.count >= 3) break;
                }
                summary = texts.count > 0
                    ? [NSString stringWithFormat:@"buttons %@", [texts componentsJoinedByString:@" / "]]
                    : (info[@"class"] ?: @"");
            }
        }
    }
    info[@"summary"] = summary ?: @"";

    if (buttons.count == 0 && checkboxes.count == 0 && popups.count == 0 && fields.count == 0) {
        info[@"noControls"] = @YES;
    }
    if (includeViewTree) {
        @try { info[@"viewTree"] = SKD_describeViewTree([window contentView], 2048); }
        @catch (NSException *e) {}
    }
    SKD_addFilePanelInfo(window, info);
    return info;
}

#pragma mark - Candidates

static BOOL SKD_isOverlay(NSWindow *window) {
    @try {
        if (window == [NSApp modalWindow]) return NO;
        return [NSStringFromClass([window class]) containsString:@"Overlay"] || [window ignoresMouseEvents];
    } @catch (NSException *e) {}
    return NO;
}

NSArray<NSDictionary *> *SpliceKitDialog_candidates(BOOL blockingOnly, NSMutableArray *others) {
    NSMutableArray *out = [NSMutableArray array];
    NSMutableArray *seen = [NSMutableArray array];
    void (^add)(NSWindow *, NSString *, NSString *) = ^(NSWindow *w, NSString *type, NSString *parent) {
        if (!w || [seen indexOfObjectIdenticalTo:w] != NSNotFound) return;
        [seen addObject:w];
        NSMutableDictionary *c = [@{@"window": w, @"type": type} mutableCopy];
        if (parent) c[@"parentWindow"] = parent;
        [out addObject:c];
    };

    @try {
        NSWindow *modal = [NSApp modalWindow];
        if (modal && [modal isVisible]) {
            // A sheet on the modal window (the Save sheet Next… opens on the Export panel)
            // is what waits for an answer: the window under it takes none until it goes.
            // Deepest sheet first, then its parent, then the modal window.
            NSMutableArray<NSWindow *> *chain = [NSMutableArray array];
            NSWindow *sheet = [modal attachedSheet];
            for (int depth = 0; sheet && [sheet isVisible] && depth < 8; depth++) {
                [chain addObject:sheet];
                sheet = [sheet attachedSheet];
            }
            for (NSInteger k = (NSInteger)chain.count - 1; k >= 0; k--) {
                NSWindow *parent = k > 0 ? chain[(NSUInteger)k - 1] : modal;
                add(chain[(NSUInteger)k], @"sheet", [parent title] ?: @"");
            }
            add(modal, @"modal", nil);
        }

        // Front to back, then any window orderedWindows leaves out.
        NSMutableArray<NSWindow *> *windows = [[NSApp orderedWindows] mutableCopy] ?: [NSMutableArray array];
        for (NSWindow *w in [NSApp windows]) {
            if ([windows indexOfObjectIdenticalTo:w] == NSNotFound) [windows addObject:w];
        }

        // Sheets. A sheet on a sheet is the one waiting for an answer (the one under it
        // takes none until it goes), so the deepest of a chain comes first, as for the
        // modal window's sheets above.
        for (NSWindow *w in windows) {
            @try {
                if ([w isSheet]) continue;   // reached through its parent
                NSMutableArray<NSWindow *> *chain = [NSMutableArray array];
                NSWindow *sheet = [w attachedSheet];
                for (int depth = 0; sheet && depth < 8; depth++) {
                    [chain addObject:sheet];
                    sheet = [sheet attachedSheet];
                }
                for (NSInteger k = (NSInteger)chain.count - 1; k >= 0; k--) {
                    NSWindow *one = chain[(NSUInteger)k];
                    NSWindow *parent = k > 0 ? chain[(NSUInteger)k - 1] : w;
                    if ([one isVisible]) add(one, @"sheet", [parent title] ?: @"");
                }
            } @catch (NSException *e) {}
        }
        if (blockingOnly) return out;

        // Alerts that are neither modal nor sheets. Only an alert: Final Cut Pro's other
        // panels (the Keyword Editor, the Background Tasks window, HUDs, progress and
        // share windows that are not modal) are tool windows a person keeps open, not
        // pop-ups waiting for an answer. The dialog tools must never press or close them;
        // they are listed in `others` (with overlays) for detect_dialog to mention.
        for (NSWindow *window in windows) {
            @try {
                if (![window isVisible]) continue;
                if ([seen indexOfObjectIdenticalTo:window] != NSNotFound) continue;
                NSString *className = NSStringFromClass([window class]);
                BOOL isAlert = SpliceKitDialog_alertForWindow(window) != nil ||
                               [className containsString:@"AlertPanel"];
                if (isAlert && !SKD_isOverlay(window)) {
                    add(window, @"alert", nil);
                    continue;
                }
                if (!others) continue;
                BOOL isOverlay = SKD_isOverlay(window);
                BOOL isProgress = [className containsString:@"Progress"];
                BOOL isShare = [className containsString:@"Share"];
                BOOL isFCPPanel = [className hasPrefix:@"FF"] && (
                    [className containsString:@"Panel"] || [className containsString:@"Sheet"] ||
                    [className containsString:@"Alert"] || [className containsString:@"Dialog"] ||
                    [className containsString:@"Progress"] || [className containsString:@"Window"]);
                BOOL isPanel = [window isKindOfClass:[NSPanel class]];
                if (!(isOverlay || isProgress || isShare || isFCPPanel || isPanel)) continue;
                [others addObject:@{@"title": [window title] ?: @"", @"class": className,
                                    @"kind": isOverlay ? @"overlay"
                                             : (isProgress ? @"progress" : (isShare ? @"share" : @"panel")),
                                    @"frame": NSStringFromRect([window frame])}];
            } @catch (NSException *e) {}
        }
    } @catch (NSException *e) {}
    return out;
}

NSDictionary *SpliceKitDialog_candidateAtIndex(NSNumber *index, NSString **error) {
    NSArray *candidates = SpliceKitDialog_candidates(NO, nil);
    NSInteger i = (index && [index integerValue] >= 0) ? [index integerValue] : 0;
    if (candidates.count == 0) {
        if (error) *error = @"No dialog found: Final Cut Pro is not showing a pop-up";
        return nil;
    }
    if (i >= (NSInteger)candidates.count) {
        NSMutableArray *names = [NSMutableArray array];
        for (NSUInteger k = 0; k < candidates.count; k++) {
            NSWindow *w = candidates[k][@"window"];
            NSString *label = [w title].length ? [w title] : NSStringFromClass([w class]);
            NSAlert *alert = SpliceKitDialog_alertForWindow(w);
            if (alert.messageText.length) label = alert.messageText;
            [names addObject:[NSString stringWithFormat:@"%lu %@ \"%@\"", (unsigned long)k,
                              candidates[k][@"type"], label]];
        }
        if (error) *error = [NSString stringWithFormat:@"No dialog at dialog_index %ld; open: %@",
                             (long)i, [names componentsJoinedByString:@", "]];
        return nil;
    }
    return candidates[(NSUInteger)i];
}

#pragma mark - Summaries and messages

NSDictionary *SpliceKitDialog_shortSummary(NSDictionary *description) {
    NSMutableDictionary *s = [NSMutableDictionary dictionary];
    for (NSString *key in @[@"type", @"title", @"message", @"informativeText", @"dialogIndex", @"dialogCount",
                            @"isFilePanel", @"panelKind", @"nameField"]) {
        if (description[key]) s[key] = description[key];
    }
    NSMutableArray *titles = [NSMutableArray array];
    for (NSDictionary *b in description[@"buttons"]) {
        NSString *t = b[@"title"];
        if ([t isKindOfClass:[NSString class]]) [titles addObject:t];
    }
    s[@"buttons"] = titles;
    if (!s[@"message"] || [s[@"message"] length] == 0) s[@"message"] = description[@"summary"] ?: @"";
    return s;
}

NSString *SpliceKitDialog_oneLine(NSDictionary *d) {
    NSString *message = [d[@"message"] isKindOfClass:[NSString class]] ? SKD_trim(d[@"message"]) : @"";
    if (message.length == 0 && [d[@"summary"] isKindOfClass:[NSString class]]) message = d[@"summary"];
    if (message.length == 0 && [d[@"title"] isKindOfClass:[NSString class]]) message = d[@"title"];
    NSString *info = [d[@"informativeText"] isKindOfClass:[NSString class]] ? SKD_trim(d[@"informativeText"]) : @"";
    NSMutableArray *titles = [NSMutableArray array];
    for (id b in d[@"buttons"]) {
        NSString *t = [b isKindOfClass:[NSDictionary class]] ? b[@"title"] : b;
        if ([t isKindOfClass:[NSString class]]) [titles addObject:t];
    }
    NSMutableString *line = [NSMutableString stringWithFormat:@"\"%@\"", SKD_clip(message, 300)];
    if (info.length) {
        // One line: every run of spaces and line breaks becomes one space.
        NSMutableArray *words = [NSMutableArray array];
        for (NSString *w in [info componentsSeparatedByCharactersInSet:
                                 [NSCharacterSet whitespaceAndNewlineCharacterSet]]) {
            if (w.length) [words addObject:w];
        }
        [line appendFormat:@" (%@)", SKD_clip([words componentsJoinedByString:@" "], 300)];
    }
    if ([d[@"isFilePanel"] boolValue] && titles.count == 0) {
        // A Save or Open panel draws its controls in another process: nothing to press here.
        NSString *kind = [d[@"panelKind"] isKindOfClass:[NSString class]] ? d[@"panelKind"] : @"file";
        NSString *name = [d[@"nameField"] isKindOfClass:[NSString class]] ? d[@"nameField"] : @"";
        [line appendFormat:@" — a %@ panel%@: only cancelling it works from here "
                            @"(dismiss_dialog()); saving or opening needs a person at the Mac",
                           kind, name.length ? [NSString stringWithFormat:@" for \"%@\"", name] : @""];
        return line;
    }
    [line appendFormat:@" — buttons: %@", titles.count ? [titles componentsJoinedByString:@", "] : @"(none)"];
    return line;
}

NSString *SpliceKitDialog_blockingMessage(NSDictionary *description, NSString *method) {
    NSString *type = [description[@"type"] isKindOfClass:[NSString class]] ? description[@"type"] : @"dialog";
    return [NSString stringWithFormat:
        @"Final Cut Pro is showing a pop-up (%@): %@. '%@' cannot run until it is answered: "
        @"editing while a pop-up is open runs inside its modal loop and has crashed Final Cut Pro. "
        @"Read it (the dialog field here, or detect_dialog()), choose the answer, click it with "
        @"click_dialog_button(\"<title>\") or dismiss_dialog(), then retry.",
        type, SpliceKitDialog_oneLine(description), method ?: @"this call"];
}

#pragma mark - Capture

// The rep drawn over an opaque fill of the window's background colour (in the window's
// appearance), or nil when that cannot be done.
static NSBitmapImageRep *SKD_onWindowBackground(NSBitmapImageRep *rep, NSWindow *window) {
    CGImageRef image = [rep CGImage];
    if (!image) return nil;
    size_t width = CGImageGetWidth(image), height = CGImageGetHeight(image);
    if (width < 2 || height < 2) return nil;
    __block CGFloat red = 0.93, green = 0.93, blue = 0.93, alpha = 1.0;
    void (^resolve)(void) = ^{
        NSColor *bg = [[window backgroundColor] colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
        if (!bg || [bg alphaComponent] < 0.5)
            bg = [[NSColor windowBackgroundColor] colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
        if (bg) [bg getRed:&red green:&green blue:&blue alpha:&alpha];
    };
    NSAppearance *appearance = [window effectiveAppearance];
    if (appearance) [appearance performAsCurrentDrawingAppearance:resolve];
    else resolve();
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(NULL, width, height, 8, 0, space,
                                             (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space);
    if (!ctx) return nil;
    CGContextSetRGBFillColor(ctx, red, green, blue, 1.0);
    CGContextFillRect(ctx, CGRectMake(0, 0, width, height));
    CGContextDrawImage(ctx, CGRectMake(0, 0, width, height), image);
    CGImageRef flat = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if (!flat) return nil;
    NSBitmapImageRep *out = [[NSBitmapImageRep alloc] initWithCGImage:flat];
    CGImageRelease(flat);
    [out setSize:[rep size]];
    return out;
}

NSData *SpliceKitDialog_windowServerPNG(CGWindowID number) {
    if (number == 0) return nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CGImageRef image = CGWindowListCreateImage(CGRectNull, kCGWindowListOptionIncludingWindow, number,
                                               kCGWindowImageBoundsIgnoreFraming | kCGWindowImageBestResolution);
#pragma clang diagnostic pop
    if (!image) return nil;
    NSData *png = nil;
    if (CGImageGetWidth(image) >= 2 && CGImageGetHeight(image) >= 2) {
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:image];
        png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    }
    CGImageRelease(image);
    return png.length ? png : nil;
}

NSData *SpliceKitDialog_capturePNG(NSWindow *window, NSString **how) {
    if (!window) return nil;
    NSData *fromServer = nil;
    @try {
        NSInteger number = [window windowNumber];
        if (number > 0 && [window isVisible]) fromServer = SpliceKitDialog_windowServerPNG((CGWindowID)number);
    } @catch (NSException *e) { fromServer = nil; }
    if (fromServer) {
        if (how) *how = @"window server (CGWindowListCreateImage)";
        return fromServer;
    }
    // Not on screen, or the window server would not give it: draw the window's views.
    @try {
        NSView *view = [[window contentView] superview] ?: [window contentView];
        if (!view) return nil;
        NSRect bounds = [view bounds];
        if (bounds.size.width < 2 || bounds.size.height < 2) return nil;
        NSBitmapImageRep *rep = [view bitmapImageRepForCachingDisplayInRect:bounds];
        [view cacheDisplayInRect:bounds toBitmapImageRep:rep];
        // The drawing leaves out what the window server composites behind the views: an
        // alert's blurred backdrop comes out transparent, and in Dark Mode its white text
        // then vanishes on a white image viewer. Put it on the window's own background
        // colour, resolved in the window's appearance.
        NSBitmapImageRep *flat = SKD_onWindowBackground(rep, window);
        NSData *png = [(flat ?: rep) representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        if (png.length) {
            if (how) *how = @"view drawing (cacheDisplayInRect:)";
            return png;
        }
    } @catch (NSException *e) {}
    return nil;
}
