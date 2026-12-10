// Foundation-only regression harness. Compiles against the actual native policy on a Mac, without Pods.
#import "../Nitom/NitomPlaybackPolicy.h"
#import "../Nitom/NitomPlaybackRecovery.h"
#import <math.h>
#import <stdio.h>
#import <stdlib.h>
extern void NitomRunMediaCacheTests(NSURL *directory, NSDictionary *source);

static unsigned assertions = 0;
static void check(BOOL condition, NSString *message)
{
  ++assertions;
  if (!condition) { fprintf(stderr, "FAIL: %s\n", message.UTF8String); exit(1); }
}
static NSMutableDictionary *source(void)
{
  NSString *item = @"trk_01J00000000000000000000000";
  return [@{@"id": item, @"kind": @"track", @"title": @"Song", @"artist": @"Artist", @"artworkUrl": @"",
    @"url": [NSString stringWithFormat:@"https://api.nitom.test/_media/t/%@/v2/a160/index.m3u8?quality=high&verify=old&x=one%%2Btwo&verify=older", item],
    @"tokenValue": @"1733700000_9-signature", @"tokenExpiresAt": @"2026-12-10T12:00:00Z",
    @"scopePrefix": [NSString stringWithFormat:@"/t/%@/", item], @"mediaOrigin": @"https://media.nitom.test",
    @"maxVideoHeight": @0, @"loop": @NO, @"reportingContext": @"", @"durationMs": @100000,
    @"audioOnlyUrl": @"", @"videoUrl": @"", @"videoSwitchMode": @"none", @"videoOffsetMs": @0,
    @"videoEnabled": @NO, @"coverLoopUrl": @""} mutableCopy];
}
static void rejects(NSDictionary *candidate, NSString *reason)
{
  NSString *code = nil;
  check(NitomPlaybackURL(candidate, &code) == nil && code.length > 0, reason);
}
static NSDictionary *reportingContext(NSString *attempt)
{
  return @{@"attemptId": attempt, @"owner": @"usr_0001J00000000000000000000000", @"itemId": source()[@"id"],
    @"kind": @"track", @"durationMs": @100000, @"at": @"2026-12-09T04:00:00.000Z", @"history": @YES, @"heardMsBase": @100,
    @"context": @{@"type": @"playlist", @"id": @"pls_0001J00000000000000000000000"}};
}
static NSString *json(NSDictionary *value)
{
  return [[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:value options:0 error:nil] encoding:NSUTF8StringEncoding];
}
static double recoveredHeard(NitomPlaybackRecovery *store)
{
  NSData *data = [[store checkpoint] dataUsingEncoding:NSUTF8StringEncoding];
  NSDictionary *value = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  return [value[@"heardMs"] doubleValue];
}
int main(int argc, const char *argv[])
{
  @autoreleasepool {
    NSString *code = nil;
    NSURL *signedURL = NitomPlaybackURL(source(), &code);
    check(signedURL != nil && code == nil, @"admit scoped gateway root");
    NSURLComponents *parsed = [NSURLComponents componentsWithURL:signedURL resolvingAgainstBaseURL:NO];
    check(parsed.queryItems.count == 3, @"deduplicate only verify query items");
    check([parsed.queryItems[0].name isEqual:@"quality"] && [parsed.queryItems[0].value isEqual:@"high"], @"keep gateway query");
    check([parsed.queryItems[1].value isEqual:@"one+two"], @"keep encoded query semantics");
    check([parsed.queryItems.lastObject.name isEqual:@"verify"] &&
          [parsed.queryItems.lastObject.value isEqual:source()[@"tokenValue"]], @"verify must be last");
    NSMutableDictionary *test = source();
    NSString *valid = test[@"url"];
    NSArray<NSString *> *badURLs = @[
      [valid stringByReplacingOccurrencesOfString:@"/_media/" withString:@"/"],
      [valid stringByReplacingOccurrencesOfString:@"/_media/" withString:@"/other/_media/"],
      [valid stringByReplacingOccurrencesOfString:@"/a160/" withString:@"/../a160/"],
      [valid stringByReplacingOccurrencesOfString:@"/a160/" withString:@"/%2e%2e/a160/"],
      [valid stringByReplacingOccurrencesOfString:@"/a160/" withString:@"/%2Fother/a160/"],
      [valid stringByReplacingOccurrencesOfString:@"/a160/" withString:@"//a160/"],
      [valid stringByReplacingOccurrencesOfString:@"/a160/" withString:@"/a160\\other/"],
      [valid stringByReplacingOccurrencesOfString:@"https://" withString:@"http://"],
      [valid stringByReplacingOccurrencesOfString:@"https://" withString:@"https://user:password@"],
      [valid stringByAppendingString:@"#fragment"],
      [valid stringByReplacingOccurrencesOfString:@".m3u8" withString:@".m4s"],
      [valid stringByReplacingOccurrencesOfString:@"/v2/" withString:@"/v0/"],
    ];
    for (NSString *url in badURLs) { test[@"url"] = url; rejects(test, @"reject noncanonical/unsafe/root outside gateway"); }
    for (NSDictionary *changes in @[@{@"scopePrefix": @"/t/trk_OTHER/"}, @{@"kind": @"reel"},
      @{@"tokenValue": @"value&other=token"}, @{@"tokenValue": @""}, @{@"mediaOrigin": @"https://media.nitom.test/path"},
      @{@"mediaOrigin": @"https://media.nitom.test?query=1"}, @{@"mediaOrigin": @"http://media.nitom.test"},
      @{@"maxVideoHeight": @(NAN)}, @{@"maxVideoHeight": @(-1)}, @{@"title": NSNull.null},
      @{@"durationMs": @0}, @{@"videoOffsetMs": @(NAN)}, @{@"videoOffsetMs": @0.5},
      @{@"videoSwitchMode": @"seamless", @"videoOffsetMs": @1}]) {
      test = source(); [test addEntriesFromDictionary:changes]; rejects(test, @"reject malformed or mismatched source");
    }
    test = source();
    test[@"id"] = @"rel_01J00000000000000000000000"; test[@"kind"] = @"reel";
    test[@"scopePrefix"] = [NSString stringWithFormat:@"/r/%@/", test[@"id"]];
    test[@"url"] = [NSString stringWithFormat:@"https://api.nitom.test/_media/r/%@/v1/master.m3u8", test[@"id"]];
    check(NitomPlaybackURL(test, &code) != nil, @"admit reel master");
    test = source();
    test[@"url"] = [test[@"url"] stringByReplacingOccurrencesOfString:@"https://api.nitom.test" withString:@"http://127.0.0.1:8787"];
    test[@"mediaOrigin"] = @"http://127.0.0.1:8787";
    test[@"scopePrefix"] = [@"/_local/media" stringByAppendingString:test[@"scopePrefix"]];
#if DEBUG
    check(NitomPlaybackURL(test, &code) != nil, @"Debug admits local gateway with original local scope");
#else
    rejects(test, @"Release refuses loopback HTTP/local scope");
#endif
    check(NitomPlaybackPreloadLimit(200, NO) == 2, @"WiFi maximum two");
    check(NitomPlaybackPreloadLimit(2, YES) == 1, @"cellular maximum one");
    check(NitomPlaybackPreloadLimit(1.9, NO) == 1, @"fractional budget rounds down");
    check(NitomPlaybackPreloadLimit(NAN, NO) == 0 && NitomPlaybackPreloadLimit(-1, NO) == 0, @"invalid budgets disabled");
    check(fabs(NitomPlaybackElapsed(1, 1.1, 0.1, YES) - 0.1) < 0.00001, @"count actual normal advancement");
    check(NitomPlaybackElapsed(1, 10, 0.1, YES) == 0, @"forward seek does not earn play time");
    check(NitomPlaybackElapsed(10, 1, 0.1, YES) == 0, @"backward seek/loop does not earn play time");
    check(NitomPlaybackElapsed(1, 1.1, 0.1, NO) == 0, @"pause/buffer interval does not earn play time");
    check(NitomPlaybackElapsed(1, 1, 5, YES) == 0, @"frozen media does not earn wall time");
    check(NitomPlaybackElapsed(NAN, 1, 0.1, YES) == 0, @"invalid media time does not earn play time");
    NSString *attempt = @"req_01J00000000000000000000000";
    NSDictionary *context = reportingContext(attempt);
    check(NitomPlaybackReportingContext(json(context), source()[@"id"], @"track") != nil, @"validate report context");
    check([NitomPlaybackReportingContext(json(context), source()[@"id"], @"track")[@"context"] isEqual:context[@"context"]], @"keep optional collection origin through source parsing");
    NSMutableDictionary *legacy = [context mutableCopy]; [legacy removeObjectForKey:@"context"];
    check(NitomPlaybackReportingContext(json(legacy), source()[@"id"], @"track") != nil, @"legacy reporting contexts remain valid");
    check(NitomPlaybackReportingContext(json(context), source()[@"id"], @"reel") == nil, @"report kind must match active source");
    check(NitomPlaybackReportingContext(json(context), @"trk_01J11111111111111111111111", @"track") == nil, @"report item must match active source");
    check(NitomPlaybackReportingContext(@"", source()[@"id"], @"track") == nil, @"preload context never reports");
    for (NSDictionary *change in @[@{@"owner": @"other-owner"}, @{@"attemptId": @"other-attempt"},
      @{@"durationMs": @(-1)}, @{@"heardMsBase": @86400001}, @{@"history": @1}, @{@"at": @"not-a-timestamp"}]) {
      NSMutableDictionary *invalid = [context mutableCopy]; [invalid addEntriesFromDictionary:change];
      check(NitomPlaybackReportingContext(json(invalid), source()[@"id"], @"track") == nil, @"reject malformed report metadata");
    }
    NSMutableDictionary *oversized = [context mutableCopy];
    oversized[@"extra"] = [@"x" stringByPaddingToLength:8200 withString:@"x" startingAtIndex:0];
    check(NitomPlaybackReportingContext(json(oversized), source()[@"id"], @"track") == nil, @"context bounded at 8 KiB");
    check(argc == 2, @"explicit test cache path required");
    NSString *directory = [[NSString stringWithUTF8String:argv[1]] stringByStandardizingPath];
    NSString *cachePrefix = [NSProcessInfo.processInfo.environment[@"NITOM_CACHE"] stringByAppendingString:@"/"];
    check(cachePrefix.length > 1 && [directory hasPrefix:cachePrefix], @"test state stays in workspace cache");
    NSURL *url = [NSURL fileURLWithPath:directory isDirectory:YES];
    [NSFileManager.defaultManager removeItemAtURL:url error:nil];
    NitomPlaybackRecovery *store = [[NitomPlaybackRecovery alloc] initWithDirectory:url];
    NSUInteger revision = [store registerContext:context];
    [store writeContext:context playedMs:500 revision:revision];
    check(recoveredHeard(store) == 600, @"checkpoint adds native play time to base");
    NSDictionary *recovered = [NSJSONSerialization JSONObjectWithData:[[store checkpoint] dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    check([recovered[@"context"] isEqual:context[@"context"]], @"keep collection origin in the persisted checkpoint");
    NitomPlaybackRecovery *reopened = [[NitomPlaybackRecovery alloc] initWithDirectory:url];
    recovered = [NSJSONSerialization JSONObjectWithData:[[reopened checkpoint] dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    check([recovered[@"context"] isEqual:context[@"context"]], @"collection origin survives a new recovery store/process");
    [store writeContext:context playedMs:200 revision:revision];
    check(recoveredHeard(store) == 600, @"checkpoint never moves backwards");
    NSMutableDictionary *renewed = [context mutableCopy]; renewed[@"heardMsBase"] = @600;
    NSUInteger nextRevision = [store registerContext:renewed];
    [store writeContext:context playedMs:9000 revision:revision];
    [store writeContext:renewed playedMs:10 revision:nextRevision];
    check(recoveredHeard(store) == 610, @"older same-attempt producer cannot overwrite renewed load");
    [store clear:attempt];
    [store writeContext:renewed playedMs:2000 revision:nextRevision];
    check([store checkpoint].length == 0, @"acknowledged producer cannot recreate checkpoint");
    store = [[NitomPlaybackRecovery alloc] initWithDirectory:url];
    revision = [store registerContext:context]; [store writeContext:context playedMs:500 revision:revision];
    check([store checkpoint].length == 0, @"acknowledgement tombstone survives a new store/process");
    NSDictionary *other = reportingContext(@"req_01J11111111111111111111111");
    revision = [store registerContext:other]; [store writeContext:other playedMs:300 revision:revision];
    check(recoveredHeard(store) == 400, @"new attempt can report after prior acknowledgement");
    [store clear:attempt];
    check(recoveredHeard(store) == 400, @"acknowledging old attempt preserves newer checkpoint");
    [store clear:@""]; [store writeContext:other playedMs:9000 revision:revision];
    check([store checkpoint].length == 0, @"signout wipe suppresses a still-active old producer");
    printf("Native playback policy: %u assertions passed (%s).\n", assertions, DEBUG ? "Debug" : "Release");
    NitomRunMediaCacheTests([url URLByAppendingPathComponent:@"media"], source());
  }
  return 0;
}
