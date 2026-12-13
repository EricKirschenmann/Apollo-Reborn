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

@interface ApolloShowHiddenListEntry : NSObject
@property (nonatomic, copy) NSArray *links;
@property (nonatomic, strong) NSDate *loadedAt;
@property (nonatomic, strong) NSMutableArray<ApolloShowHiddenLinksCompletion> *waiting;   // non-nil while loading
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

static void ApolloShowHiddenFinishLoad(NSString *key, NSArray *links) {
    ApolloShowHiddenListEntry *entry = ApolloShowHiddenLists()[key];
    NSArray<ApolloShowHiddenLinksCompletion> *waiting = [entry.waiting copy] ?: @[];
    entry.links = links;
    entry.loadedAt = [NSDate date];
    entry.waiting = nil;
    ApolloLog(@"[ShowHidden] hidden list for u/%@: %lu posts", key, (unsigned long)links.count);
    for (ApolloShowHiddenLinksCompletion completion in waiting) completion(links);
}

static void ApolloShowHiddenLoadPage(id client, NSString *username, NSString *key, NSString *after,
                                     NSUInteger pageIndex, NSMutableArray *collected) {
    SEL listing = @selector(listingTaskWithPath:parameters:pagination:completion:);
    id pagination = [ApolloClassRDKPagination respondsToSelector:@selector(paginationWithLimit:)]
        ? ((id (*)(id, SEL, unsigned long long))objc_msgSend)(ApolloClassRDKPagination, @selector(paginationWithLimit:), kApolloShowHiddenPageSize)
        : nil;
    if (!pagination || ![client respondsToSelector:listing]) {
        ApolloLog(@"[ShowHidden] hidden list for u/%@: can't page (pagination %d, listing %d)", key,
                  pagination != nil, [client respondsToSelector:listing]);
        ApolloShowHiddenFinishLoad(key, [collected copy]);
        return;
    }
    if (after.length > 0 && [pagination respondsToSelector:@selector(setAfter:)]) {
        ((void (*)(id, SEL, id))objc_msgSend)(pagination, @selector(setAfter:), after);
    }

    NSString *path = [NSString stringWithFormat:@"user/%@/hidden.json", username];
    ApolloShowHiddenListingCompletion completion = ^(NSArray *items, id nextPagination, NSError *error) {
        void (^handle)(void) = ^{
            if (error || ![items isKindOfClass:NSArray.class]) {
                ApolloLog(@"[ShowHidden] hidden list for u/%@: page %lu failed (%@ %ld)", key, (unsigned long)pageIndex + 1,
                          error.domain, (long)error.code);
                ApolloShowHiddenFinishLoad(key, [collected copy]);
                return;
            }
            for (id item in items) {
                if (!ApolloClassRDKLink || [item isKindOfClass:ApolloClassRDKLink]) [collected addObject:item];
            }
            NSString *next = ApolloShowHiddenString(nextPagination, @selector(after));
            if (next.length == 0 || items.count == 0 || pageIndex + 1 >= kApolloShowHiddenMaxPages) {
                ApolloShowHiddenFinishLoad(key, [collected copy]);
                return;
            }
            ApolloShowHiddenLoadPage(client, username, key, next, pageIndex + 1, collected);
        };
        if ([NSThread isMainThread]) handle(); else dispatch_async(dispatch_get_main_queue(), handle);
    };
    ((id (*)(id, SEL, id, id, id, id))objc_msgSend)(client, listing, path, @{}, pagination, completion);
}

void ApolloShowHiddenLoadHiddenLinks(id client, NSString *username, ApolloShowHiddenLinksCompletion completion) {
    NSString *key = username.lowercaseString;
    if (key.length == 0 || !client) {
        completion(@[]);
        return;
    }
    NSMutableDictionary<NSString *, ApolloShowHiddenListEntry *> *lists = ApolloShowHiddenLists();
    ApolloShowHiddenListEntry *entry = lists[key];
    if (entry.waiting) {
        [entry.waiting addObject:[completion copy]];
        return;
    }
    if (entry.loadedAt && -[entry.loadedAt timeIntervalSinceNow] < kApolloShowHiddenListLifetime) {
        completion(entry.links ?: @[]);
        return;
    }
    if (!entry) {
        entry = [ApolloShowHiddenListEntry new];
        lists[key] = entry;
    }
    entry.waiting = [NSMutableArray arrayWithObject:[completion copy]];
    ApolloLog(@"[ShowHidden] loading hidden list for u/%@", key);
    ApolloShowHiddenLoadPage(client, username, key, nil, 0, [NSMutableArray array]);
}

void ApolloShowHiddenForgetHiddenLinks(void) {
    for (ApolloShowHiddenListEntry *entry in ApolloShowHiddenLists().allValues) {
        // A load still running finishes for its callers; it just isn't reused.
        entry.loadedAt = nil;
    }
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
