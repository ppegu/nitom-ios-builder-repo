#import <Foundation/Foundation.h>

FOUNDATION_EXPORT NSDictionary *NitomPlaybackReportingContext(NSString *json, NSString *itemId, NSString *kind);

// Thread-safe, independent of AVPlayer/UIKit. Sync TurboModule recovery methods never wait for the main queue.
@interface NitomPlaybackRecovery : NSObject
+ (instancetype)shared;
// Explicit directory permits native regression tests to stay inside the workspace cache.
- (instancetype)initWithDirectory:(NSURL *)directory;
- (NSUInteger)registerContext:(NSDictionary *)context;
- (void)writeContext:(NSDictionary *)context playedMs:(double)playedMs revision:(NSUInteger)revision;
- (NSString *)checkpoint;
- (void)clear:(NSString *)attemptId;
@end
