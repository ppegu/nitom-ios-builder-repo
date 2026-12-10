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
static BOOL armSleep(NitomSleepTimer *timer, NSString *mode, double duration, double now, double position, NSString *attempt)
{
  return [timer configureMode:mode durationMs:duration fadeOut:YES nowMs:now epochMs:1700000000000
    attemptId:attempt canonicalDurationMs:100000 positionMs:position];
}
static void sleepTimerTests(void)
{
  NitomSleepTimer *timer = [NitomSleepTimer new];
  check([timer.mode isEqual:@"off"] && timer.fadeOut && !timer.blocked && timer.expiredRevision == 0, @"sleep defaults off with fade");
  check(![timer dueAt:1000 positionMs:100000], @"off never expires");
  for (NSNumber *duration in @[@900000, @1800000, @2700000, @3600000]) {
    check(armSleep(timer, @"duration", duration.doubleValue, 1000, 10000, @"a") && timer.durationMs == duration.doubleValue &&
      timer.deadlineEpochMs == 1700000000000 + duration.doubleValue, @"approved sleep duration preset and display deadline");
  }
  armSleep(timer, @"duration", 900000, 1000, 10000, @"a");
  for (NSNumber *invalid in @[@(NAN), @(INFINITY), @(-1), @0, @1, @900000.5]) {
    check(!armSleep(timer, @"duration", invalid.doubleValue, 1000, 10000, @"a") && timer.durationMs == 900000, @"invalid timer cannot partially replace state");
  }
  check(!armSleep(timer, @"unknown", 0, 1000, 10000, @"a"), @"unknown mode rejected");
  check(!armSleep(timer, @"end_of_song", 0, 1000, 10000, @""), @"end requires current attempt");
  check(![timer configureMode:@"end_of_song" durationMs:0 fadeOut:YES nowMs:1000 epochMs:0 attemptId:@"a" canonicalDurationMs:0 positionMs:0], @"end requires canonical duration");
  check([timer remainingAt:61000 positionMs:10000] == 840000, @"paused and buffered media cannot postpone elapsed deadline");
  [timer onAttempt:@"b"];
  check([timer remainingAt:61000 positionMs:0] == 840000, @"duration survives track/attempt change");
  check(![timer dueAt:900999 positionMs:0] && [timer dueAt:901000 positionMs:0], @"exact monotonic deadline");
  check([timer gainAt:871000 positionMs:0] == 1 && [timer gainAt:886000 positionMs:0] == 0.5, @"last thirty seconds fade linearly");
  double deadline = timer.deadlineEpochMs; [timer setFadeOut:NO];
  check([timer gainAt:886000 positionMs:0] == 1 && timer.deadlineEpochMs == deadline, @"fade off preserves timer");
  [timer setFadeOut:YES]; [timer acknowledgeExpiration:0];
  check(timer.deadlineEpochMs == deadline && timer.durationMs == 900000 && [timer gainAt:886000 positionMs:0] == 0.5, @"fade on and unexpired acknowledgement preserve deadline");
  double gain = [timer gainAt:886000 positionMs:0];
  check(0.5 * gain == 0.25 && (0.5 + 0.5) * gain == 0.5 && 0 * gain == 0, @"sleep gain composes with both crossfade channels and mute");
  check([timer nextDelayAt:1000 positionMs:0] == 870000 && [timer nextDelayAt:886000 positionMs:0] == 100, @"native timer wakes at fade window then bounded steps");
  [timer setFadeOut:NO];
  check([timer nextDelayAt:886000 positionMs:0] == 15000, @"no fade wakes at deadline");
  armSleep(timer, @"end_of_song", 0, 1000, 10000, @"a"); [timer onAttempt:@"a"];
  check([timer endsAttempt:@"a"] && [timer remainingAt:9000000 positionMs:10000] == 90000, @"end survives token renewal and paused wall time");
  check(fabs([timer gainAt:1000 positionMs:80000] - 2.0 / 3) < 0.00001 && [timer gainAt:1000 positionMs:20000] == 1, @"end uses canonical seek position");
  check([timer dueAt:1000 positionMs:100000], @"end expires at canonical end before repeat");
  [timer onAttempt:@"same-song-new-occurrence"];
  check([timer.mode isEqual:@"off"] && !timer.blocked, @"new occurrence cancels end timer");
  armSleep(timer, @"end_of_song", 0, 1000, 90000, @"a");
  check([timer gainAt:1000 positionMs:90000] == 1 && [timer gainAt:1000 positionMs:95000] == 0.5, @"short tail starts at full gain");
  [timer expire];
  check(timer.blocked && timer.expiredRevision == 1 && [timer.mode isEqual:@"off"], @"expiry latches after renderer stop");
  [timer onAttempt:@"late-automatic-load"];
  check(timer.blocked, @"automatic load cannot acknowledge expiry");
  armSleep(timer, @"duration", 900000, 2000000, 0, @"b");
  check(timer.blocked, @"arming a new timer does not resume expired playback");
  [timer acknowledgeExpiration:1];
  check(!timer.blocked && timer.expiredRevision == 1 && [timer remainingAt:2000000 positionMs:0] == 900000, @"explicit ack clears latch only");
  NSUInteger revision = timer.revision; armSleep(timer, @"off", 0, 1000, 0, @"a");
  check(timer.revision > revision && ![timer dueAt:9000000 positionMs:100000], @"off invalidates prior callbacks");
  [timer expire]; check(timer.expiredRevision == 1, @"off cannot publish another expiry");
  armSleep(timer, @"duration", 900000, 1000, 0, @"a"); [timer expire]; [timer clear];
  check(!timer.blocked && [timer.mode isEqual:@"off"] && timer.expiredRevision == 2 && timer.fadeOut, @"clear cancels mode/latch and preserves monotonic expiry counter");

  timer = [NitomSleepTimer new]; armSleep(timer, @"duration", 900000, 1000, 0, @"a");
  NSUInteger intentRevision = timer.expiredRevision;
  // Match the engine order when a queued JS command discovers a newly due deadline.
  if ([timer dueAt:901000 positionMs:0]) { [timer expire]; }
  [timer acknowledgeExpiration:intentRevision];
  check(timer.blocked && timer.expiredRevision == 1, @"pre-deadline intent cannot acknowledge expiry discovered inside command");
  [timer acknowledgeExpiration:2];
  check(timer.blocked, @"future revision cannot acknowledge current expiry");
  [timer acknowledgeExpiration:1];
  check(!timer.blocked && timer.expiredRevision == 1, @"matching revision acknowledges current expiry");
  armSleep(timer, @"duration", 900000, 1000, 0, @"a"); [timer expire]; [timer acknowledgeExpiration:1];
  check(timer.blocked && timer.expiredRevision == 2, @"older expiry acknowledgement cannot clear a newer latch");
  armSleep(timer, @"duration", 900000, 2000000, 0, @"b"); [timer acknowledgeExpiration:2];
  check(!timer.blocked && [timer remainingAt:2000000 positionMs:0] == 900000, @"matching ack preserves separately armed future deadline");
  [timer acknowledgeExpiration:2];
  check([timer.mode isEqual:@"duration"] && [timer remainingAt:2000000 positionMs:0] == 900000, @"unblocked acknowledgement remains no-op");
}
int main(int argc, const char *argv[])
{
  @autoreleasepool {
    sleepTimerTests();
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
