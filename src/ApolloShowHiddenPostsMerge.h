#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

// Show Hidden Posts, second half. Reddit no longer honors show=all for hidden
// posts (it only returns a post for the few minutes after it was hidden), so a
// subreddit feed gets them from the account's own Hidden listing instead:
// /user/<name>/hidden, newest hide first, which Reddit caps at about 1000 posts.

typedef void (^ApolloShowHiddenLinksCompletion)(NSArray *links);

// Every post `username` has hidden (RDKLink objects), loaded through `client`
// 100 at a time, at most 10 pages. Kept for 10 minutes per account; callers
// that ask while a load runs wait for it. `completion` runs on the main queue,
// with an empty array when nothing could be loaded. Main thread only.
void ApolloShowHiddenLoadHiddenLinks(id client, NSString *username, ApolloShowHiddenLinksCompletion completion);

// Forgets the loaded list for every account, so the next page loads it again
// (after a hide or unhide). Main thread only.
void ApolloShowHiddenForgetHiddenLinks(void);

// `items` (one page of `subreddit`'s listing) with the hidden posts from
// `hiddenLinks` that belong to it. A page covers the posts created between
// the oldest unpinned post on it and `newerThanOrNil` (the previous page's
// oldest; nil for a first page, which takes everything newer). The last page
// (`lastPage`) also takes everything older. Each added post goes in front of
// the first unpinned post created before it. Posts already on the page are
// left out. `oldestOut` gets this page's oldest unpinned post date, for the
// next page. Main thread only.
NSArray *ApolloShowHiddenMergePage(NSArray *items, NSArray *hiddenLinks, NSString *subreddit,
                                   NSDate *_Nullable newerThanOrNil, BOOL lastPage,
                                   NSDate *_Nullable *_Nullable oldestOut, NSUInteger *_Nullable addedOut);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
