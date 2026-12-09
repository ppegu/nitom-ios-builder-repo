#import <Foundation/Foundation.h>

// Serial-queue confined. All committed entities and temporary streamed bytes share one quota.
@interface NitomMediaCacheStore : NSObject
- (instancetype)initWithDirectory:(NSURL *)directory capacity:(unsigned long long)capacity;
- (NSURL *)fileForKey:(NSString *)key;
- (NSURL *)pinFileForKey:(NSString *)key;
- (void)unpin:(NSString *)key;
- (NSURL *)begin;
- (BOOL)append:(NSData *)data to:(NSURL *)temporary;
- (NSURL *)commit:(NSURL *)temporary key:(NSString *)key;
- (void)discard:(NSURL *)temporary;
- (void)purge;
- (unsigned long long)bytes;
@end
