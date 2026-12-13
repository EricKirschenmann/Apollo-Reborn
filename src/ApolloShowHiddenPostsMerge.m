#import "ApolloShowHiddenPostsMerge.h"

#import <objc/message.h>

#import "ApolloClasses.h"
#import "ApolloCommon.h"

// See the header. The list is loaded with RedditKit's own listing call, so the
// request is signed for `client`'s account like any other listing Apollo loads.

static NSUInteger const kApolloShowHiddenPageSize = 100;
static NSUInteger const kApolloShowHiddenMaxPages = 10;          // Reddit stops at ~1000
static NSTimeInterval const kApolloShowHiddenListLifetime = 10 * 60;

typedef void (^ApolloShowHiddenListingCompletion)(NSArray *items, id nextPagination, NSError *error);

@interface ApolloShowHiddenWaiter : NSObject
@property (nonatomic, strong) NSDate *cutoff;                    // nil: wants the whole list
@property (nonatomic, copy) ApolloShowHiddenLinksCompletion completion;
@end

@implementation ApolloShowHiddenWaiter
@end

// One account's Hidden list, loaded a page at a time as far as callers need.
@interface ApolloShowHiddenListEntry : NSObject
@property (nonatomic, strong) NSMutableArray *links;
@property (nonatomic, copy) NSString *after;                     // cursor for the next page
@property (nonatomic) NSUInteger pages;
@property (nonatomic) BOOL complete;                             // no more pages, or a page failed
@property (nonatomic) BOOL loading;
@property (nonatomic, strong) NSDate *newestOnLastPage;          // newest post created on the last page loaded
@property (nonatomic, strong) NSDate *startedAt;
@property (nonatomic, strong) NSMutableArray<ApolloShowHiddenWaiter *> *waiters;
@property (nonatomic, weak) id client;
@property (nonatomic, copy) NSString *username;
@end

@implementation ApolloShowHiddenListEntry
@end

static NSMutableDictionary<NSString *, ApolloShowHiddenListEntry *> *ApolloShowHiddenLists(void) {
    static NSMutableDictionary *lists;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lists = [NSMutableDictionary dictionary]; });
    return lists;
}

static id ApolloShowHiddenSend(id object, SEL selector) {
    return [object respondsToSelector:selector] ? ((id (*)(id, SEL))objc_msgSend)(object, selector) : nil;
}

static BOOL ApolloShowHiddenSendBool(id object, SEL selector) {
    return [object respondsToSelector:selector] ? ((BOOL (*)(id, SEL))objc_msgSend)(object, selector) : NO;
}

static NSString *ApolloShowHiddenString(id object, SEL selector) {
    id value = ApolloShowHiddenSend(object, selector);
    return [value isKindOfClass:NSString.class] ? value : nil;
}

static NSDate *ApolloShowHiddenCreated(id link) {
    id value = ApolloShowHiddenSend(link, @selector(createdUTC));
    return [value isKindOfClass:NSDate.class] ? value : nil;
}

static BOOL ApolloShowHiddenIsPinned(id link) {
    return ApolloShowHiddenSendBool(link, @selector(stickied)) || ApolloShowHiddenSendBool(link, @selector(isStickied));
}

// The list is in hide order, newest hide first, and a post is hidden after it
// is made. Hide order isn't post order, but for someone who hides what they
// read the two stay close, so once a whole page was made before `cutoff`, the
// pages after it are taken to hold nothing newer. A post made long ago and
// hidden recently, beyond that page, is missed.
static BOOL ApolloShowHiddenEntryCovers(ApolloShowHiddenListEntry *entry, NSDate *cutoff) {
    if (entry.complete) return YES;
    if (!cutoff || !entry.newestOnLastPage) return NO;
    return [entry.newestOnLastPage compare:cutoff] == NSOrderedAscending;
}

static void ApolloShowHiddenLoadNextPage(ApolloShowHiddenListEntry *entry);

static void ApolloShowHiddenPump(ApolloShowHiddenListEntry *entry) {
    NSArray *links = [entry.links copy];
    NSMutableArray<ApolloShowHiddenWaiter *> *ready = [NSMutableArray array];
    for (ApolloShowHiddenWaiter *waiter in entry.waiters) {
        if (ApolloShowHiddenEntryCovers(entry, waiter.cutoff)) [ready addObject:waiter];
    }
    [entry.waiters removeObjectsInArray:ready];
    for (ApolloShowHiddenWaiter *waiter in ready) waiter.completion(links);
    if (entry.waiters.count > 0 && !entry.loading) ApolloShowHiddenLoadNextPage(entry);
}

static void ApolloShowHiddenFinishAll(ApolloShowHiddenListEntry *entry, NSString *why) {
    entry.complete = YES;
    ApolloLog(@"[ShowHidden] hidden list for u/%@: %lu posts in %lu page(s), done (%@)", entry.username,
              (unsigned long)entry.links.count, (unsigned long)entry.pages, why);
    ApolloShowHiddenPump(entry);
}

static void ApolloShowHiddenLoadNextPage(ApolloShowHiddenListEntry *entry) {
    SEL listing = @selector(listingTaskWithPath:parameters:pagination:completion:);
    id client = entry.client;
    id pagination = [ApolloClassRDKPagination respondsToSelector:@selector(paginationWithLimit:)]
        ? ((id (*)(id, SEL, unsigned long long))objc_msgSend)(ApolloClassRDKPagination, @selector(paginationWithLimit:), kApolloShowHiddenPageSize)
        : nil;
    if (!pagination || ![client respondsToSelector:listing]) {
        ApolloShowHiddenFinishAll(entry, @"can't load a page");
        return;
    }
    if (entry.after.length > 0 && [pagination respondsToSelector:@selector(setAfter:)]) {
        ((void (*)(id, SEL, id))objc_msgSend)(pagination, @selector(setAfter:), entry.after);
    }

    entry.loading = YES;
    NSString *path = [NSString stringWithFormat:@"user/%@/hidden.json", entry.username];
    ApolloShowHiddenListingCompletion completion = ^(NSArray *items, id nextPagination, NSError *error) {
        void (^handle)(void) = ^{
            entry.loading = NO;
            entry.pages++;
            if (error || ![items isKindOfClass:NSArray.class]) {
                ApolloShowHiddenFinishAll(entry, [NSString stringWithFormat:@"page %lu failed: %@ %ld",
                                                  (unsigned long)entry.pages, error.domain, (long)error.code]);
                return;
            }
            NSDate *newest = nil;
            for (id item in items) {
                if (ApolloClassRDKLink && ![item isKindOfClass:ApolloClassRDKLink]) continue;
                [entry.links addObject:item];
                NSDate *created = ApolloShowHiddenCreated(item);
                if (created && (!newest || [created compare:newest] == NSOrderedDescending)) newest = created;
            }
            entry.newestOnLastPage = newest;
            entry.after = ApolloShowHiddenString(nextPagination, @selector(after));
            ApolloLog(@"[ShowHidden] hidden list for u/%@: page %lu, %lu posts, newest made %@", entry.username,
                      (unsigned long)entry.pages, (unsigned long)items.count, newest);
            if (entry.after.length == 0 || items.count == 0) {
                ApolloShowHiddenFinishAll(entry, @"end of list");
            } else if (entry.pages >= kApolloShowHiddenMaxPages) {
                ApolloShowHiddenFinishAll(entry, @"page limit");
            } else {
                ApolloShowHiddenPump(entry);
            }
        };
        if ([NSThread isMainThread]) handle(); else dispatch_async(dispatch_get_main_queue(), handle);
    };
    ((id (*)(id, SEL, id, id, id, id))objc_msgSend)(client, listing, path, @{}, pagination, completion);
}

void ApolloShowHiddenLoadHiddenLinks(id client, NSString *username, NSDate *cutoff, ApolloShowHiddenLinksCompletion completion) {
    NSString *key = username.lowercaseString;
    if (key.length == 0 || !client) {
        completion(@[]);
        return;
    }
    NSMutableDictionary<NSString *, ApolloShowHiddenListEntry *> *lists = ApolloShowHiddenLists();
    ApolloShowHiddenListEntry *entry = lists[key];
    BOOL stale = entry.startedAt && -[entry.startedAt timeIntervalSinceNow] >= kApolloShowHiddenListLifetime;
    if (!entry || (stale && !entry.loading)) {
        entry = [ApolloShowHiddenListEntry new];
        entry.links = [NSMutableArray array];
        entry.waiters = [NSMutableArray array];
        entry.username = username;
        entry.startedAt = [NSDate date];
        lists[key] = entry;
        ApolloLog(@"[ShowHidden] starting hidden list for u/%@", key);
    }
    entry.client = client;
    ApolloShowHiddenWaiter *waiter = [ApolloShowHiddenWaiter new];
    waiter.cutoff = cutoff;
    waiter.completion = completion;
    [entry.waiters addObject:waiter];
    ApolloShowHiddenPump(entry);
}

void ApolloShowHiddenForgetHiddenLinks(void) {
    NSMutableDictionary<NSString *, ApolloShowHiddenListEntry *> *lists = ApolloShowHiddenLists();
    for (NSString *key in lists.allKeys) {
        // A load still running finishes for the pages that wait on it.
        if (!lists[key].loading) [lists removeObjectForKey:key];
        else lists[key].startedAt = [NSDate distantPast];
    }
}

NSDate *ApolloShowHiddenOldestUnpinned(NSArray *items) {
    NSDate *oldest = nil;
    if (![items isKindOfClass:NSArray.class]) return nil;
    for (id item in items) {
        if (ApolloShowHiddenIsPinned(item)) continue;
        NSDate *created = ApolloShowHiddenCreated(item);
        if (created && (!oldest || [created compare:oldest] == NSOrderedAscending)) oldest = created;
    }
    return oldest;
}

NSArray *ApolloShowHiddenMergePage(NSArray *items, NSArray *hiddenLinks, NSString *subreddit,
                                   NSDate *newerThanOrNil, BOOL lastPage, NSDate **oldestOut, NSUInteger *addedOut) {
    if (addedOut) *addedOut = 0;
    if (oldestOut) *oldestOut = nil;
    if (![items isKindOfClass:NSArray.class] || hiddenLinks.count == 0 || subreddit.length == 0) return items;

    NSMutableSet<NSString *> *onPage = [NSMutableSet set];
    NSDate *oldest = nil;
    for (id item in items) {
        NSString *name = ApolloShowHiddenString(item, @selector(fullName));
        if (name) [onPage addObject:name];
        if (ApolloShowHiddenIsPinned(item)) continue;
        NSDate *created = ApolloShowHiddenCreated(item);
        if (created && (!oldest || [created compare:oldest] == NSOrderedAscending)) oldest = created;
    }
    if (oldestOut) *oldestOut = oldest;
    // A page of pinned posts only, or one RedditKit gave no dates: nothing to
    // place hidden posts against.
    if (!oldest && !lastPage) return items;

    NSMutableArray *candidates = [NSMutableArray array];
    for (id link in hiddenLinks) {
        NSString *linkSubreddit = ApolloShowHiddenString(link, @selector(subreddit));
        if (!linkSubreddit || [linkSubreddit caseInsensitiveCompare:subreddit] != NSOrderedSame) continue;
        NSString *name = ApolloShowHiddenString(link, @selector(fullName));
        if (!name || [onPage containsObject:name]) continue;
        NSDate *created = ApolloShowHiddenCreated(link);
        if (!created) continue;
        if (newerThanOrNil && [created compare:newerThanOrNil] != NSOrderedAscending) continue;   // an earlier page's
        if (!lastPage && oldest && [created compare:oldest] == NSOrderedAscending) continue;      // a later page's
        [candidates addObject:link];
    }
    if (candidates.count == 0) return items;

    NSMutableArray *merged = [items mutableCopy];
    for (id link in candidates) {
        NSDate *created = ApolloShowHiddenCreated(link);
        NSUInteger index = merged.count;
        for (NSUInteger i = 0; i < merged.count; i++) {
            id item = merged[i];
            if (ApolloShowHiddenIsPinned(item)) continue;
            NSDate *itemCreated = ApolloShowHiddenCreated(item);
            if (itemCreated && [itemCreated compare:created] == NSOrderedAscending) {
                index = i;
                break;
            }
        }
        [merged insertObject:link atIndex:index];
    }
    if (addedOut) *addedOut = candidates.count;
    return [merged copy];
}
