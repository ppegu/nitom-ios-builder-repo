#import <Foundation/Foundation.h>

// Public AVPlayer HTTP transport. No AVAssetResourceLoader/custom scheme or private AVURLAsset options.
@interface NitomMediaCache : NSObject
+ (instancetype)shared;
// Deterministic native harness; production always uses the device Caches directory and ordinary HTTPS.
- (instancetype)initWithDirectory:(NSURL *)directory protocolClasses:(NSArray<Class> *)protocolClasses;
- (NSUInteger)registerOwner:(NSString *)owner;
- (NSUInteger)producerEpoch;
- (NSURL *)URLForSource:(NSDictionary *)source owner:(NSString *)owner;
- (void)revokeURL:(NSURL *)url;
// Synchronously fences all producers before deleting private transient bytes on the cache queue.
- (void)clearForSignOut;
@end
