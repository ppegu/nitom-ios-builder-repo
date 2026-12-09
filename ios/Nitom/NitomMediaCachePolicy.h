#import <Foundation/Foundation.h>

// All playlist children are re-admitted before either a network request or a disk-cache read.
FOUNDATION_EXPORT NSURL *NitomCacheRemoteURL(NSDictionary *source, NSURL *parent, NSString *reference);
FOUNDATION_EXPORT NSString *NitomCacheKey(NSString *owner, NSURL *url);
FOUNDATION_EXPORT BOOL NitomCacheGrantIsCurrent(NSDictionary *source, NSDate *now);
FOUNDATION_EXPORT NSString *NitomCacheTransformPlaylist(NSString *text, NSDictionary *source, NSURL *parent,
                                                       NSString *(^transform)(NSURL *remote));
FOUNDATION_EXPORT NSString *NitomCacheFilterVideoPlaylist(NSString *text, NSDictionary *source);
// Valid single byte range, inclusive. No Range means the entire entity. Empty entities are not cached.
FOUNDATION_EXPORT BOOL NitomCacheByteRange(NSString *range, unsigned long long size,
                                         unsigned long long *offset, unsigned long long *length);
