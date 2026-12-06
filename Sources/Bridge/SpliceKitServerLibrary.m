//
//  SpliceKitServerLibrary.m
//  SpliceKit - Share destinations, creating projects / events / libraries, opening a
//  project by name, and selecting the clip at the playhead in a given lane.
//

#import "SpliceKit.h"
#import "SpliceKitServerHandlers.h"
#import "SpliceKitServerInternal.h"

#pragma mark - Share/Export Handler

// The title of the item Final Cut Pro marks as the default share destination, e.g.
// "Export File (default)…". Main thread only.
static NSString *SpliceKit_defaultShareDestinationTitle(void) {
    @try {
        id app = ((id (*)(id, SEL))objc_msgSend)(
            objc_getClass("NSApplication"), @selector(sharedApplication));
        NSMenu *mainMenu = ((id (*)(id, SEL))objc_msgSend)(app, @selector(mainMenu));
        for (NSMenuItem *fileItem in mainMenu.itemArray) {
            if (![fileItem.title isEqualToString:@"File"] || !fileItem.hasSubmenu) continue;
            for (NSMenuItem *shareItem in fileItem.submenu.itemArray) {
                if (![shareItem.title isEqualToString:@"Share"] || !shareItem.hasSubmenu) continue;
                NSString *firstEnabled = nil;
                for (NSMenuItem *dest in shareItem.submenu.itemArray) {
                    if (dest.isSeparatorItem || dest.title.length == 0) continue;
                    if ([dest.title containsString:@"(default)"]) return dest.title;
                    if (!firstEnabled && dest.isEnabled &&
                        ![dest.title hasPrefix:@"Add Destination"]) {
                        firstEnabled = dest.title;
                    }
                }
                return firstEnabled;
            }
        }
    } @catch (NSException *e) {
        SpliceKit_log(@"[Share] could not read the Share menu: %@", e.reason);
    }
    return nil;
}

// Fire a File > Share destination without waiting for it.
//
// Every share destination opens the Export sheet and sits there until a person answers
// it. Going through SpliceKit_handleMenuExecute means that sheet opens inside the
// bridge's own main-thread dispatch, so the 20-second watchdog gives up and reports
// "main thread stayed busy" with the sheet still on screen — which is exactly what
// share_project did. The item is located on the main thread (cheap, no modal) and its
// action is fired on a later turn of the run loop, so the bridge answers immediately and
// says the sheet is open, the way create_project does.
static NSDictionary *SpliceKit_shareDestinationAsyncNoWait(NSString *destination) {
    __block NSMenuItem *target = nil;
    __block NSMutableArray *available = [NSMutableArray array];
    SpliceKit_executeOnMainThread(^{
        @try {
            id app = ((id (*)(id, SEL))objc_msgSend)(
                objc_getClass("NSApplication"), @selector(sharedApplication));
            NSMenu *mainMenu = ((id (*)(id, SEL))objc_msgSend)(app, @selector(mainMenu));
            for (NSMenuItem *fileItem in mainMenu.itemArray) {
                if (![fileItem.title isEqualToString:@"File"] || !fileItem.hasSubmenu) continue;
                for (NSMenuItem *shareItem in fileItem.submenu.itemArray) {
                    if (![shareItem.title isEqualToString:@"Share"] || !shareItem.hasSubmenu) continue;
                    for (NSMenuItem *dest in shareItem.submenu.itemArray) {
                        if (dest.isSeparatorItem || dest.title.length == 0) continue;
                        [available addObject:dest.title];
                        NSString *bare = [dest.title stringByReplacingOccurrencesOfString:@"…"
                                                                               withString:@""];
                        if ([dest.title caseInsensitiveCompare:destination] == NSOrderedSame ||
                            [bare caseInsensitiveCompare:destination] == NSOrderedSame) {
                            target = dest;
                        }
                    }
                }
            }
        } @catch (NSException *e) {
            SpliceKit_log(@"[Share] could not read the Share menu: %@", e.reason);
        }
    });

    if (!target) {
        return @{@"error": [NSString stringWithFormat:
            @"No share destination called '%@' in File > Share. Available: %@",
            destination, [available componentsJoinedByString:@", "]]};
    }
    if (!target.isEnabled) {
        return @{@"error": [NSString stringWithFormat:
            @"The share destination '%@' is disabled right now. A project has to be open "
            @"and, for Share Selection, a range selected.", target.title]};
    }

    NSString *title = target.title;
    SEL action = target.action;
    id actionTarget = target.target;
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
        @try {
            id app = ((id (*)(id, SEL))objc_msgSend)(
                objc_getClass("NSApplication"), @selector(sharedApplication));
            ((BOOL (*)(id, SEL, SEL, id, id))objc_msgSend)(
                app, @selector(sendAction:to:from:), action, actionTarget, target);
        } @catch (NSException *e) {
            SpliceKit_log(@"[Share] async %@ exception: %@", title, e.reason);
        }
    });
    CFRunLoopWakeUp(CFRunLoopGetMain());

    return @{
        @"status": @"ok",
        @"destination": title,
        @"dialogPending": @YES,
        @"message": [NSString stringWithFormat:
            @"Final Cut Pro is opening the Export sheet for '%@'. It has to be answered at "
            @"the machine — the bridge can read it with detect_dialog and cancel it with "
            @"dismiss_dialog(action=\"cancel\"), but it cannot confirm a save panel.", title]
    };
}

NSDictionary *SpliceKit_handleShareExport(NSDictionary *params) {
    NSString *destination = params[@"destination"]; // optional: specific share destination

    if (destination) {
        return SpliceKit_shareDestinationAsyncNoWait(destination);
    }

    // No destination: use whichever one Final Cut Pro marks as the default.
    //
    // This used to send -shareDefaultDestination: down the responder chain. Nothing on
    // FCP 12.3 answers it, so share_project() with no argument always failed with "No
    // responder handled shareDefaultDestination:". The default destination is an ordinary
    // item in File > Share, titled "… (default)", so it is read from the menu and invoked
    // the same way a named destination is.
    __block NSString *title = nil;
    SpliceKit_executeOnMainThread(^{ title = SpliceKit_defaultShareDestinationTitle(); });
    if (title.length == 0) {
        return @{@"error": @"No share destination found in File > Share. Add one in Final "
                           @"Cut Pro's Settings > Destinations, or pass `destination` with "
                           @"the exact menu title."};
    }
    NSDictionary *r = SpliceKit_shareDestinationAsyncNoWait(title);
    if (![r isKindOfClass:[NSDictionary class]] || r[@"error"]) return r;
    NSMutableDictionary *out = [r mutableCopy];
    out[@"usedDefault"] = @YES;
    return out;
}

#pragma mark - Library/Project Management

NSDictionary *SpliceKit_handleProjectCreate(NSDictionary *params) {
    return SpliceKit_sendAppActionAsyncNoWait(@"newProject:");
}

NSDictionary *SpliceKit_handleEventCreate(NSDictionary *params) {
    return SpliceKit_sendAppActionAsyncNoWait(@"newEvent:");
}

NSDictionary *SpliceKit_handleLibraryCreate(NSDictionary *params) {
    return SpliceKit_sendAppActionAsyncNoWait(@"newLibrary:");
}

#pragma mark - Open Project by Name

// The project `nameFilter` names (case-insensitive contains; an exact name wins over a
// longer one that merely contains it), optionally only in events whose name contains
// `eventFilter`, across every open library. Fills *info with project / event / library
// (and the event object under "eventObject") or, when nothing matches, with an error that
// lists every project. Main thread only.
static id SpliceKit_findProjectByName(NSString *nameFilter, NSString *eventFilter, NSMutableDictionary *info) {
    Class libDocClass = objc_getClass("FFLibraryDocument");
    SEL copyLibsSel = NSSelectorFromString(@"copyActiveLibraries");
    if (!libDocClass || ![libDocClass respondsToSelector:copyLibsSel]) {
        info[@"error"] = @"FFLibraryDocument copyActiveLibraries is not available";
        return nil;
    }
    id libs = ((id (*)(id, SEL))objc_msgSend)((id)libDocClass, copyLibsSel);
    if (!libs || ![libs isKindOfClass:[NSArray class]] || [(NSArray *)libs count] == 0) {
        info[@"error"] = @"No active libraries found";
        return nil;
    }

    id foundSequence = nil, foundEventObject = nil;
    BOOL foundExact = NO;
    NSString *foundName = nil, *foundEvent = nil, *foundLibrary = nil;
    NSMutableArray *allSequences = [NSMutableArray array];

    // Walk each library's events, not -_deepLoadedSequences.
    //
    // Two things were wrong with the old walk. _deepLoadedSequences only answers
    // sequences Final Cut Pro has already loaded, so a project that has not been
    // opened yet in this session could not be opened by name at all. And the
    // event name came from -[FFAnchoredSequence event], which FCP 12.3 does not
    // answer: every entry reported event="" and so `event=` never matched
    // anything, including the name it was looking at. The event is the object
    // holding the sequence, which this walk has in hand.
    SEL dnSel = @selector(displayName);
    SEL eventsSel = NSSelectorFromString(@"events");
    SEL hasItemsSel = NSSelectorFromString(@"hasContainedItems");
    for (id lib in (NSArray *)libs) {
        NSString *libName = [lib respondsToSelector:dnSel]
            ? (((id (*)(id, SEL))objc_msgSend)(lib, dnSel) ?: @"") : @"";
        if (![lib respondsToSelector:eventsSel]) continue;
        id events = ((id (*)(id, SEL))objc_msgSend)(lib, eventsSel);
        if (![events isKindOfClass:[NSArray class]]) continue;

        for (id event in (NSArray *)events) {
            NSString *seqEvent = [event respondsToSelector:dnSel]
                ? (((id (*)(id, SEL))objc_msgSend)(event, dnSel) ?: @"") : @"";

            for (id seq in SpliceKit_browserClipsOfEvent(event)) {
                if (!SpliceKit_browserItemIsProject(seq)) continue;

                NSString *seqName = [seq respondsToSelector:dnSel]
                    ? (((id (*)(id, SEL))objc_msgSend)(seq, dnSel) ?: @"") : @"";
                BOOL hasContent = [seq respondsToSelector:hasItemsSel]
                    && ((BOOL (*)(id, SEL))objc_msgSend)(seq, hasItemsSel);
                [allSequences addObject:@{
                    @"name": seqName,
                    @"event": seqEvent,
                    @"library": libName,
                    @"hasContent": @(hasContent),
                }];

                // Final Cut Pro hands out "QA Timeline 1" when "QA Timeline" is taken,
                // and asking for "QA Timeline" used to open whichever of the two the walk
                // reached first: an exact name wins.
                BOOL nameMatch = [seqName localizedCaseInsensitiveContainsString:nameFilter];
                BOOL eventMatch = eventFilter.length == 0 ||
                    [seqEvent localizedCaseInsensitiveContainsString:eventFilter];
                BOOL exact = [seqName caseInsensitiveCompare:nameFilter] == NSOrderedSame;
                if (nameMatch && eventMatch && (!foundSequence || (exact && !foundExact))) {
                    foundSequence = seq;
                    foundEventObject = event;
                    foundName = seqName;
                    foundEvent = seqEvent;
                    foundLibrary = libName;
                    foundExact = exact;
                }
            }
        }
    }

    if (!foundSequence) {
        info[@"error"] = [NSString stringWithFormat:@"No project matching name='%@'%@ found. Available: %@",
            nameFilter,
            eventFilter.length ? [NSString stringWithFormat:@" event='%@'", eventFilter] : @"",
            allSequences];
        return nil;
    }
    info[@"project"] = foundName ?: @"";
    info[@"event"] = foundEvent ?: @"";
    info[@"library"] = foundLibrary ?: @"";
    if (foundEventObject) info[@"eventObject"] = foundEventObject;
    return foundSequence;
}

NSDictionary *SpliceKit_handleProjectOpen(NSDictionary *params) {
    NSString *nameFilter = params[@"name"];
    NSString *eventFilter = params[@"event"];
    if (!nameFilter) return @{@"error": @"name parameter required"};

    __block NSDictionary *result = nil;

    SpliceKit_executeOnMainThread(^{
        @try {
            NSMutableDictionary *found = [NSMutableDictionary dictionary];
            id foundSequence = SpliceKit_findProjectByName(nameFilter, eventFilter, found);
            if (!foundSequence) {
                result = @{@"error": found[@"error"] ?: @"No project found"};
                return;
            }

            // Step 3: Load the sequence into the editor
            id app = ((id (*)(id, SEL))objc_msgSend)(
                objc_getClass("NSApplication"), @selector(sharedApplication));
            id delegate = ((id (*)(id, SEL))objc_msgSend)(app, @selector(delegate));
            if (!delegate) {
                result = @{@"error": @"No app delegate"};
                return;
            }

            SEL aecSel = @selector(activeEditorContainer);
            if (![delegate respondsToSelector:aecSel]) {
                result = @{@"error": @"No activeEditorContainer"};
                return;
            }
            // The focused timeline when the Dual Timeline is open (the one the
            // bridge's timeline commands then act on).
            id editorContainer = SpliceKit_getEditorContainer();
            if (!editorContainer) {
                result = @{@"error": @"Editor container is nil"};
                return;
            }

            SEL loadSel = NSSelectorFromString(@"loadEditorForSequence:");
            if (![editorContainer respondsToSelector:loadSel]) {
                result = @{@"error": @"loadEditorForSequence: not available on editor container"};
                return;
            }

            ((void (*)(id, SEL, id))objc_msgSend)(editorContainer, loadSel, foundSequence);

            result = @{
                @"status": @"ok",
                @"project": found[@"project"] ?: @"",
                @"event": found[@"event"] ?: @"",
                @"library": found[@"library"] ?: @"",
            };
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });

    return result;
}

#pragma mark - Rename a project or clip

// Sets an item's name the way renaming it in Final Cut Pro does: one undo step
// ("Rename <what>"), FCP's own actionBegin / actionEnd around -setDisplayName:.
// Main thread only. nil on success, else the error.
static NSString *SpliceKit_renameModelObject(id object, NSString *newName, NSString *actionName) {
    SEL beginSel = NSSelectorFromString(@"actionBegin:animationHint:deferUpdates:");
    SEL endSel = NSSelectorFromString(@"actionEnd:save:error:");
    SEL setSel = @selector(setDisplayName:);
    if (![object respondsToSelector:setSel]) {
        return [NSString stringWithFormat:@"a %@ has no name to change", NSStringFromClass([object class])];
    }
    BOOL inAction = [object respondsToSelector:beginSel] && [object respondsToSelector:endSel];
    if (!inAction) {
        return [NSString stringWithFormat:@"a %@ cannot be renamed as an undoable step", NSStringFromClass([object class])];
    }
    ((void (*)(id, SEL, id, id, BOOL))objc_msgSend)(object, beginSel, actionName, nil, YES);
    NSError *error = nil;
    BOOL saved = NO;
    @try {
        ((void (*)(id, SEL, id))objc_msgSend)(object, setSel, newName);
    } @finally {
        saved = ((BOOL (*)(id, SEL, id, BOOL, NSError **))objc_msgSend)(object, endSel, actionName, YES, &error);
    }
    if (!saved) return error.localizedDescription ?: @"Final Cut Pro did not save the rename";
    return nil;
}

static NSString *SpliceKit_trimmedNewName(id raw, NSString **error) {
    NSString *name = [raw isKindOfClass:[NSString class]]
        ? [(NSString *)raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : nil;
    if (name.length == 0) { *error = @"newName is required and cannot be blank"; return nil; }
    if ([name rangeOfString:@"/"].location != NSNotFound || [name rangeOfString:@":"].location != NSNotFound) {
        *error = @"newName cannot contain / or : (Final Cut Pro refuses them in names)";
        return nil;
    }
    return name;
}

NSDictionary *SpliceKit_handleProjectRename(NSDictionary *params) {
    NSString *nameFilter = [params[@"name"] isKindOfClass:[NSString class]] ? params[@"name"] : nil;
    NSString *eventFilter = [params[@"event"] isKindOfClass:[NSString class]] ? params[@"event"] : nil;
    if (nameFilter.length == 0) return @{@"error": @"name parameter required (the project's current name)"};
    NSString *nameError = nil;
    NSString *newName = SpliceKit_trimmedNewName(params[@"newName"], &nameError);
    if (!newName) return @{@"error": nameError};

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            NSMutableDictionary *found = [NSMutableDictionary dictionary];
            id project = SpliceKit_findProjectByName(nameFilter, eventFilter, found);
            if (!project) { result = @{@"error": found[@"error"] ?: @"No project found"}; return; }
            NSString *oldName = found[@"project"] ?: @"";
            if (![oldName isEqualToString:newName]) {
                // Two projects with one name in an event make open_project ambiguous; FCP's
                // own rename refuses it too.
                for (id other in SpliceKit_browserClipsOfEvent(found[@"eventObject"])) {
                    if (other == project || !SpliceKit_browserItemIsProject(other)) continue;
                    NSString *otherName = ((id (*)(id, SEL))objc_msgSend)(other, @selector(displayName));
                    if ([otherName caseInsensitiveCompare:newName] == NSOrderedSame) {
                        result = @{@"error": [NSString stringWithFormat:
                            @"Event '%@' already has a project named '%@'; pick another name.",
                            found[@"event"], otherName]};
                        return;
                    }
                }
                NSString *failure = SpliceKit_renameModelObject(project, newName, @"Rename Project");
                if (failure) { result = @{@"error": [@"Rename failed: " stringByAppendingString:failure]}; return; }
            }
            NSString *now = ((id (*)(id, SEL))objc_msgSend)(project, @selector(displayName)) ?: @"";
            result = @{@"status": @"ok", @"oldName": oldName, @"name": now,
                       @"event": found[@"event"] ?: @"", @"library": found[@"library"] ?: @"",
                       @"changed": @((BOOL)![oldName isEqualToString:now])};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result;
}

// A timeline clip or a browser clip, by the handle get_timeline_clips / browser_list_clips
// gave. Projects go through project.rename (it checks the name is free in the event).
NSDictionary *SpliceKit_handleClipRename(NSDictionary *params) {
    NSString *handle = [params[@"handle"] isKindOfClass:[NSString class]] ? params[@"handle"] : nil;
    if (handle.length == 0) return @{@"error": @"handle parameter required (from get_timeline_clips or browser_list_clips)"};
    NSString *nameError = nil;
    NSString *newName = SpliceKit_trimmedNewName(params[@"newName"], &nameError);
    if (!newName) return @{@"error": nameError};

    __block NSDictionary *result = nil;
    SpliceKit_executeOnMainThread(^{
        @try {
            id clip = SpliceKit_resolveHandle(handle);
            if (!clip) { result = @{@"error": [NSString stringWithFormat:@"Handle not found: %@", handle]}; return; }
            if (SpliceKit_browserItemIsProject(clip)) {
                result = @{@"error": @"That handle is a project: rename it with rename_project(name, new_name)."};
                return;
            }
            NSString *oldName = [clip respondsToSelector:@selector(displayName)]
                ? (((id (*)(id, SEL))objc_msgSend)(clip, @selector(displayName)) ?: @"") : @"";
            if (![oldName isEqualToString:newName]) {
                NSString *failure = SpliceKit_renameModelObject(clip, newName, @"Rename Clip");
                if (failure) { result = @{@"error": [@"Rename failed: " stringByAppendingString:failure]}; return; }
            }
            NSString *now = ((id (*)(id, SEL))objc_msgSend)(clip, @selector(displayName)) ?: @"";
            result = @{@"status": @"ok", @"handle": handle, @"oldName": oldName, @"name": now,
                       @"changed": @((BOOL)![oldName isEqualToString:now])};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });
    return result;
}

#pragma mark - Select Clip at Playhead with Lane

// The timeline item whose pointer key (object identity, as getDetailedState reports
// it with include_pointer_keys) is `key`: the spine's containedItems, every item's
// anchoredItems and every container's containedItems, to a bounded depth. Independent
// of the handle table, which a long walk can clear (SPLICEKIT_MAX_HANDLES).
static id SpliceKit_findTimelineItemByPointerKey(id container, NSString *key, NSInteger depth) {
    if (!container || key.length == 0 || depth > 8) return nil;
    for (NSString *selName in @[@"containedItems", @"anchoredItems"]) {
        SEL sel = NSSelectorFromString(selName);
        if (![container respondsToSelector:sel]) continue;
        NSArray *children = nil;
        @try {
            children = SpliceKit_mixerArrayFromContainer(((id (*)(id, SEL))objc_msgSend)(container, sel));
        } @catch (NSException *e) { children = nil; }
        for (id child in children) {
            if ([SpliceKit_handlePointerKey(child) isEqualToString:key]) return child;
        }
        for (id child in children) {
            id found = SpliceKit_findTimelineItemByPointerKey(child, key, depth + 1);
            if (found) return found;
        }
    }
    return nil;
}

NSDictionary *SpliceKit_handleSelectClipAtPlayheadLane(NSDictionary *params) {
    NSNumber *laneParam = params[@"lane"];
    if (!laneParam) return @{@"error": @"lane parameter required"};
    long long targetLane = [laneParam longLongValue];

    __block NSDictionary *result = nil;

    SpliceKit_executeOnMainThread(^{
        @try {
            id timeline = SpliceKit_getActiveTimelineModule();
            if (!timeline) {
                result = @{@"error": @"No active timeline module"};
                return;
            }

            id sequence = nil;
            if ([timeline respondsToSelector:@selector(sequence)]) {
                sequence = ((id (*)(id, SEL))objc_msgSend)(timeline, @selector(sequence));
            }
            if (!sequence) {
                result = @{@"error": @"No sequence in timeline"};
                return;
            }

            // Get playhead time
            CMTime playhead = ((CMTime (*)(id, SEL))STRET_MSG)(
                timeline, @selector(playheadTime));

            // Get all items including connected clips (anchoredItems)
            id primaryObj = nil;
            if ([sequence respondsToSelector:@selector(primaryObject)]) {
                primaryObj = ((id (*)(id, SEL))objc_msgSend)(sequence, @selector(primaryObject));
            }
            if (!primaryObj) {
                result = @{@"error": @"No primary object on sequence"};
                return;
            }

            // Candidates come from the same walk get_timeline_clips reports (spine items on
            // lane 0; connected clips, nested ones included, with their lane relative to the
            // primary storyline and their absolute range), so this tool and that one agree
            // about the same timeline. The earlier direct scan read anchoredItems as an
            // NSArray, which FCP does not hand back for every clip, and found nothing.
            double playheadSec = SpliceKit_secondsFromTime(playhead);
            NSDictionary *state = SpliceKit_handleTimelineGetDetailedState(@{@"limit": @100000,
                                                                             @"connected_limit": @100000,
                                                                             @"include_markers": @NO,
                                                                             @"include_nested": @NO,
                                                                             @"include_connected": @(targetLane != 0),
                                                                             @"include_pointer_keys": @YES});
            if (![state isKindOfClass:[NSDictionary class]] || state[@"error"]) {
                result = @{@"error": [NSString stringWithFormat:@"could not read the timeline: %@",
                                      state[@"error"] ?: @"no state"]};
                return;
            }
            id listAny = targetLane == 0 ? state[@"items"] : state[@"connectedItems"];
            NSArray *list = [listAny isKindOfClass:[NSArray class]] ? listAny : @[];
            NSUInteger candidateCount = 0;
            NSDictionary *bestEntry = nil;          // first clip under the playhead in that lane
            NSDictionary *containerEntry = nil;     // a connected storyline container there
            for (id entryAny in list) {
                if (![entryAny isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *entry = entryAny;
                if (targetLane != 0) {
                    id laneNum = entry[@"effectiveLane"] ?: entry[@"lane"];
                    if (![laneNum respondsToSelector:@selector(longLongValue)] ||
                        [laneNum longLongValue] != targetLane) continue;
                }
                candidateCount++;          // every clip in the lane, matched or not
                if (bestEntry) continue;
                double startSec = SpliceKit_browserEntrySeconds(entry, @"startTime");
                double endSec = SpliceKit_browserEntrySeconds(entry, @"endTime");
                if (isnan(startSec) || isnan(endSec)) continue;
                if (playheadSec < startSec - 0.001 || playheadSec > endSec + 0.001) continue;
                // A connected storyline is a container; the clip inside it (listed with the
                // same lane) is what a click there selects, so prefer that.
                if ([entry[@"isConnectedStoryline"] boolValue]) {
                    if (!containerEntry) containerEntry = entry;
                    continue;
                }
                bestEntry = entry;
            }
            if (!bestEntry) bestEntry = containerEntry;
            id bestMatch = nil;
            if (bestEntry) {
                // The walk stores a handle per item, and on a very long timeline the handle
                // table can be cleared before the walk ends; the object identity the walk
                // also reports (pointerKey) is what the match is checked and, if need be,
                // found by.
                NSString *wantKey = [bestEntry[@"pointerKey"] isKindOfClass:[NSString class]] ? bestEntry[@"pointerKey"] : nil;
                NSString *bestHandle = [bestEntry[@"handle"] isKindOfClass:[NSString class]] ? bestEntry[@"handle"] : nil;
                bestMatch = bestHandle.length > 0 ? SpliceKit_resolveHandle(bestHandle) : nil;
                if (bestMatch && wantKey.length > 0 && ![SpliceKit_handlePointerKey(bestMatch) isEqualToString:wantKey]) {
                    bestMatch = nil;
                }
                if (!bestMatch && wantKey.length > 0) {
                    bestMatch = SpliceKit_findTimelineItemByPointerKey(primaryObj, wantKey, 0);
                }
            }

            if (!bestMatch) {
                if (bestEntry) {
                    result = @{@"error": [NSString stringWithFormat:
                        @"The clip at the playhead (%.3fs) in lane %lld, \"%@\", could not be resolved to its object (its handle expired and it was not found by identity); call get_timeline_clips and try again.",
                        playheadSec, targetLane,
                        [bestEntry[@"name"] isKindOfClass:[NSString class]] ? bestEntry[@"name"] : @""]};
                    return;
                }
                result = @{@"error": [NSString stringWithFormat:
                    @"No clip found at playhead (%.3fs) in lane %lld. %lu clip%@ in that lane (get_timeline_clips lists them with their times).",
                    playheadSec, targetLane, (unsigned long)candidateCount, candidateCount == 1 ? @"" : @"s"]};
                return;
            }

            // Select through the same path select_clips uses (setSelectedItems: and its
            // fallbacks), and read the selection back.
            NSString *usedSelector = nil;
            if (!SpliceKit_handleSelectionApply(timeline, @[bestMatch], &usedSelector)) {
                result = @{@"error": @"Timeline module responds to none of setSelectedItems:, _setSelectedItems:, selectItems:"};
                return;
            }
            NSArray *readback = SpliceKit_handleSelectionCurrentItems(timeline);
            BOOL selectedNow = NO;
            for (id sel in readback) { if (sel == bestMatch) { selectedNow = YES; break; } }

            NSString *clipName = SpliceKit_displayNameForItem(bestMatch) ?: @"";
            NSString *handle = SpliceKit_storeHandle(bestMatch);

            NSMutableDictionary *out = [NSMutableDictionary dictionaryWithDictionary:@{
                @"status": @"ok",
                @"lane": @(targetLane),
                @"clip": clipName,
                @"class": NSStringFromClass([bestMatch class]),
                @"handle": handle,
                @"playheadSeconds": @(playheadSec),
                @"selected": @(selectedNow),
                @"selector": usedSelector ?: @"",
                @"candidatesInLane": @(candidateCount),
            }];
            double bs = SpliceKit_browserEntrySeconds(bestEntry, @"startTime");
            double be = SpliceKit_browserEntrySeconds(bestEntry, @"endTime");
            if (!isnan(bs)) out[@"startSeconds"] = @(bs);
            if (!isnan(be)) out[@"endSeconds"] = @(be);
            if ([bestEntry[@"isConnectedStoryline"] boolValue]) out[@"isConnectedStoryline"] = @YES;
            result = out;
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"Exception: %@", e.reason]};
        }
    });

    return result;
}
