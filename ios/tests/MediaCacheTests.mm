#import "../Nitom/NitomMediaCache.h"
#import "../Nitom/NitomMediaCachePolicy.h"
#import "../Nitom/NitomMediaCacheStore.h"
#import <stdio.h>
#import <stdlib.h>

static unsigned assertions = 0;
static void verify(BOOL condition, NSString *message)
{
  ++assertions; if (!condition) { fprintf(stderr, "FAIL cache: %s\n", message.UTF8String); exit(1); }
}
static NSDictionary<NSString *, NSData *> *entities;
static NSMutableArray<NSURL *> *upstreamRequests;
static BOOL upstreamOffline;

@interface NitomCacheFixtureProtocol : NSURLProtocol
@end
@implementation NitomCacheFixtureProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)request { return [request.URL.host hasSuffix:@"nitom.test"]; }
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request { return request; }
- (void)startLoading
{
  @synchronized(upstreamRequests) { [upstreamRequests addObject:self.request.URL]; }
  if (upstreamOffline) { [self.client URLProtocol:self didFailWithError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil]]; return; }
  NSData *body = entities[self.request.URL.path];
  NSInteger status = [self.request.URL.path hasSuffix:@"forbidden.m4s"] ? 403 : body ? 200 : 404;
  NSDictionary *headers = @{@"Content-Length": [NSString stringWithFormat:@"%lu", (unsigned long)body.length]};
  [self.client URLProtocol:self didReceiveResponse:[[NSHTTPURLResponse alloc] initWithURL:self.request.URL statusCode:status HTTPVersion:@"HTTP/1.1" headerFields:headers] cacheStoragePolicy:NSURLCacheStorageNotAllowed];
  if (body.length) { [self.client URLProtocol:self didLoadData:body]; }
  [self.client URLProtocolDidFinishLoading:self];
}
- (void)stopLoading {}
@end

static NSData *fetch(NSURL *url, NSString *method, NSString *range, NSInteger *status)
{
  verify(url != nil, @"request requires an admitted relay URL");
  NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url]; request.HTTPMethod = method;
  if (range) { [request setValue:range forHTTPHeaderField:@"Range"]; }
  dispatch_semaphore_t ready = dispatch_semaphore_create(0); __block NSData *result; __block NSInteger code;
  NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
  config.URLCache = nil;
  NSURLSession *session = [NSURLSession sessionWithConfiguration:config];
  [[session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
    result = data; code = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
    dispatch_semaphore_signal(ready);
  }] resume];
  verify(dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)) == 0, @"loopback request finishes within timeout");
  [session invalidateAndCancel]; if (status) { *status = code; } return result;
}
static NSString *withoutVerify(NSURL *remote)
{
  NSURLComponents *parts = [NSURLComponents componentsWithURL:remote resolvingAgainstBaseURL:NO];
  parts.query = nil; return parts.string;
}

void NitomRunMediaCacheTests(NSURL *directory, NSDictionary *original)
{
  NSMutableDictionary *source = [original mutableCopy]; source[@"tokenExpiresAt"] = @"2099-12-10T12:00:00Z";
  NSURL *root = [NSURL URLWithString:source[@"url"]];
  NSString *track = source[@"id"];
  NSString *gatewayPrefix = [NSString stringWithFormat:@"/_media/t/%@/v2/", track];
  NSString *cdnPrefix = [NSString stringWithFormat:@"/t/%@/v2/", track];
  NSString *mediaURL = [@"https://media.nitom.test" stringByAppendingString:cdnPrefix];
  NSString *gatewayURL = [@"https://api.nitom.test" stringByAppendingString:gatewayPrefix];
  NSURL *segment = NitomCacheRemoteURL(source, root, [mediaURL stringByAppendingString:@"a160/1.m4s?verify=old"]);
  verify(segment != nil && [segment.query hasSuffix:source[@"tokenValue"]], @"nested token replaced by current grant");
  for (NSString *bad in @[@"https://evil.test/segment.m4s", [mediaURL stringByAppendingString:@"../../other/1.m4s"],
      [mediaURL stringByAppendingString:@"a160/%2fsecret.m4s"], [mediaURL stringByAppendingString:@"a160/1.m4s?access_token=secret"],
      [mediaURL stringByAppendingString:@"a160/index.m3u8"], [gatewayURL stringByAppendingString:@"a160/1.m4s"]]) {
    verify(NitomCacheRemoteURL(source, root, bad) == nil, @"child URLs remain origin, transport and item confined");
  }
  NSString *playlist = [NSString stringWithFormat:@"#EXTM3U\n#EXT-X-MAP:URI=\"%@a160/init.mp4?verify=old\"\n#EXTINF:6,\n%@a160/1.m4s?verify=old\n#EXT-X-ENDLIST\n", mediaURL, mediaURL];
  NSString *sanitized = NitomCacheTransformPlaylist(playlist, source, root, ^NSString *(NSURL *remote) { return withoutVerify(remote); });
  verify(sanitized != nil && ![sanitized containsString:@"verify"] && ![sanitized containsString:source[@"tokenValue"]], @"manifest template contains no media token");
  verify(NitomCacheTransformPlaylist([playlist stringByReplacingOccurrencesOfString:@"media.nitom.test" withString:@"evil.test"], source, root, ^NSString *(NSURL *remote) { return withoutVerify(remote); }) == nil, @"off-origin map attribute rejects complete manifest");
  NSString *key = NitomCacheKey(@"owner", segment);
  verify([key isEqual:NitomCacheKey(@"owner", [NSURL URLWithString:[segment.absoluteString stringByReplacingOccurrencesOfString:source[@"tokenValue"] withString:@"rotated"]])], @"cache identity survives grant rotation");
  verify(![key isEqual:NitomCacheKey(@"another-owner", segment)], @"owner identities never share bytes");
  verify(NitomCacheGrantIsCurrent(source, NSDate.date), @"future grant permits cache replay");
  source[@"tokenExpiresAt"] = @"2020-01-01T00:00:00Z";
  verify(!NitomCacheGrantIsCurrent(source, NSDate.date), @"expired grant blocks replay"); source[@"tokenExpiresAt"] = @"2099-12-10T12:00:00Z";
  unsigned long long offset, length;
  verify(NitomCacheByteRange(@"bytes=2-5", 10, &offset, &length) && offset == 2 && length == 4, @"closed byte range is inclusive");
  verify(NitomCacheByteRange(@"bytes=-4", 10, &offset, &length) && offset == 6 && length == 4, @"suffix range");
  verify(NitomCacheByteRange(@"bytes=8-", 10, &offset, &length) && offset == 8 && length == 2, @"open range");
  for (NSString *bad in @[@"bytes=10-", @"bytes=5-2", @"bytes=0-1,3-4", @"bytes=-0", @"bytes=999999999999999999999999999-"]) {
    verify(!NitomCacheByteRange(bad, 10, &offset, &length), @"malformed or unsatisfied range rejected");
  }
  NSString *master = @"#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"a96\",URI=\"audio.m3u8\"\n#EXT-X-STREAM-INF:BANDWIDTH=1000,RESOLUTION=640x360,CODECS=\"avc1.4d401e,mp4a.40.2\",AUDIO=\"a96\"\nv360/index.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=2000,RESOLUTION=1280x720,CODECS=\"avc1.4d401f,mp4a.40.2\",AUDIO=\"a96\"\nv720/index.m3u8\n";
  source[@"_videoOnly"] = @YES; source[@"maxVideoHeight"] = @360;
  NSString *videoOnly = NitomCacheFilterVideoPlaylist(master, source);
  verify([videoOnly containsString:@"v360/index"] && ![videoOnly containsString:@"v720"] &&
    ![videoOnly containsString:@"AUDIO"] && ![videoOnly containsString:@"mp4a"] && ![videoOnly containsString:@"audio.m3u8"], @"visual-only master suppresses audio references/codecs and oversized video variants");
  [source removeObjectForKey:@"_videoOnly"]; source[@"maxVideoHeight"] = @0;

  NSURL *storeDirectory = [directory URLByAppendingPathComponent:@"lru"];
  NitomMediaCacheStore *store = [[NitomMediaCacheStore alloc] initWithDirectory:storeDirectory capacity:12];
  NSURL *temp = [store begin]; verify([store append:[@"12345678" dataUsingEncoding:NSUTF8StringEncoding] to:temp], @"stream partial bytes under quota");
  NSString *one = NitomCacheKey(@"one", segment), *two = NitomCacheKey(@"two", segment);
  verify([store commit:temp key:one] != nil, @"only complete entity is committed");
  verify([store pinFileForKey:one] != nil, @"stream pins cached entity against eviction");
  temp = [store begin]; verify([store append:[@"abcd" dataUsingEncoding:NSUTF8StringEncoding] to:temp], @"duplicate fetch temporary bytes fit remaining quota");
  NSURL *duplicate = [store commit:temp key:one];
  verify(store.bytes == 8 && [[NSString stringWithContentsOfURL:duplicate encoding:NSUTF8StringEncoding error:nil] isEqual:@"12345678"],
    @"duplicate immutable commit preserves pinned inode and counts all physical bytes");
  temp = [store begin]; verify(![store append:[@"12345678" dataUsingEncoding:NSUTF8StringEncoding] to:temp], @"in-flight bytes cannot exceed quota while old entity is pinned");
  [store unpin:one]; verify([store append:[@"abcdefgh" dataUsingEncoding:NSUTF8StringEncoding] to:temp], @"LRU evicts after stream unpins");
  verify([store commit:temp key:two] != nil && [store fileForKey:one] == nil && store.bytes == 8, @"LRU quota includes temporary bytes");
  store = [[NitomMediaCacheStore alloc] initWithDirectory:storeDirectory capacity:12];
  verify([store fileForKey:two] != nil && store.bytes == 8, @"cache survives process/store restart");
  verify([store pinFileForKey:two] != nil, @"pin stream before sign-out");
  [store purge]; verify(store.bytes == 8 && [store fileForKey:two] == nil, @"sign-out fences pinned file while retaining its physical bytes in quota");
  [store unpin:two]; verify(store.bytes == 0, @"last interrupted stream removes deferred purge inode");
  [store purge]; verify(store.bytes == 0 && [store fileForKey:two] == nil, @"sign-out removes committed bytes");

  upstreamRequests = [NSMutableArray new]; upstreamOffline = NO;
  NSString *playlistPath = [gatewayPrefix stringByAppendingString:@"a160/index.m3u8"];
  NSString *initPath = [cdnPrefix stringByAppendingString:@"a160/init.mp4"];
  NSString *segmentPath = [cdnPrefix stringByAppendingString:@"a160/1.m4s"];
  entities = @{playlistPath: [playlist dataUsingEncoding:NSUTF8StringEncoding],
    initPath: [@"INIT012345" dataUsingEncoding:NSUTF8StringEncoding], segmentPath: [@"SEGMENT0123456789" dataUsingEncoding:NSUTF8StringEncoding]};
  NSURL *relayDirectory = [directory URLByAppendingPathComponent:@"relay"];
  NitomMediaCache *relay = [[NitomMediaCache alloc] initWithDirectory:relayDirectory protocolClasses:@[NitomCacheFixtureProtocol.class]];
  NSUInteger epoch = [relay registerOwner:@"owner-a"]; source[@"_cacheEpoch"] = @(epoch);
  NSURL *local = [relay URLForSource:source owner:@"owner-a"];
  NSInteger status; NSData *body = fetch(local, @"GET", nil, &status);
  verify(status == 200, @"ordinary HTTP client reads authorized gateway manifest through loopback");
  NSString *rewritten = [[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding];
  verify([rewritten containsString:@"http://127.0.0.1:"] && ![rewritten containsString:@"verify"], @"AVPlayer sees only opaque loopback children");
  NSRegularExpression *urls = [NSRegularExpression regularExpressionWithPattern:@"http://127\\.0\\.0\\.1:[0-9]+/[A-Za-z0-9-]+/[a-f0-9]+/media\\.mp4" options:0 error:nil];
  NSArray<NSTextCheckingResult *> *matches = [urls matchesInString:rewritten options:0 range:NSMakeRange(0, rewritten.length)];
  verify(matches.count == 2, @"both initialization attribute and media segment are rewritten");
  NSURL *localInit = [NSURL URLWithString:[rewritten substringWithRange:matches[0].range]];
  NSURL *localSegment = [NSURL URLWithString:[rewritten substringWithRange:matches[1].range]];
  body = fetch(localInit, @"GET", @"bytes=2-5", &status);
  verify(status == 206 && [[[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding] isEqual:@"IT01"], @"range seeks return exact initialization bytes");
  body = fetch(localSegment, @"GET", nil, &status); verify(status == 200 && body.length == 17, @"complete segment persisted");
  fetch(localSegment, @"HEAD", nil, &status); verify(status == 200, @"HEAD resolves cached entity without a body");
  fetch(localSegment, @"GET", @"bytes=999-", &status); verify(status == 416, @"unsatisfied relay range returns 416");
  for (NSURL *request in upstreamRequests) { verify([request.query hasSuffix:source[@"tokenValue"]], @"every upstream HLS request carries the current token last"); }
  NSUInteger coldCount = upstreamRequests.count; upstreamOffline = YES;
  [relay revokeURL:local];
  relay = [[NitomMediaCache alloc] initWithDirectory:relayDirectory protocolClasses:@[NitomCacheFixtureProtocol.class]];
  source[@"tokenValue"] = @"new-grant-after-restart"; source[@"_cacheEpoch"] = @([relay registerOwner:@"owner-a"]);
  local = [relay URLForSource:source owner:@"owner-a"];
  body = fetch(local, @"GET", nil, &status); verify(status == 200, @"restart with network disabled replays sanitized HLS manifest");
  rewritten = [[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding]; matches = [urls matchesInString:rewritten options:0 range:NSMakeRange(0, rewritten.length)];
  for (NSTextCheckingResult *match in matches) { fetch([NSURL URLWithString:[rewritten substringWithRange:match.range]], @"GET", nil, &status); verify(status == 200, @"restart with network disabled replays init and first segment"); }
  verify(upstreamRequests.count == coldCount, @"warm start performs zero upstream requests");
  source[@"tokenExpiresAt"] = @"2020-01-01T00:00:00Z";
  verify([relay URLForSource:source owner:@"owner-a"] == nil, @"expired grant cannot issue a cache route");
  source[@"tokenExpiresAt"] = @"2099-12-10T12:00:00Z";
  [relay clearForSignOut];
  fetch(local, @"GET", nil, &status); verify(status == 403, @"sign-out revokes old route before private bytes can replay");
  verify([relay URLForSource:source owner:@"owner-a"] == nil, @"queued old load cannot recreate cache after sign-out");
  for (NSURL *file in [NSFileManager.defaultManager contentsOfDirectoryAtURL:relayDirectory includingPropertiesForKeys:nil options:0 error:nil]) {
    verify(![file.pathExtension isEqual:@"blob"], @"sign-out purges all owner files");
  }
  printf("Native media cache: %u assertions passed (%s).\n", assertions, DEBUG ? "Debug" : "Release");
}
