#import "NitomPlaybackPolicy.h"
#import <math.h>

static BOOL NitomMatches(NSString *value, NSString *pattern)
{
  return [value isKindOfClass:NSString.class] &&
    [value rangeOfString:pattern options:NSRegularExpressionSearch].location != NSNotFound;
}

static BOOL NitomSafeOrigin(NSURLComponents *url)
{
  if (!url.host.length || url.user != nil || url.password != nil || url.fragment != nil) { return NO; }
  if ([url.scheme.lowercaseString isEqual:@"https"]) { return YES; }
#if DEBUG
  NSString *host = url.host.lowercaseString;
  return [url.scheme.lowercaseString isEqual:@"http"] &&
    ([host isEqual:@"localhost"] || [host isEqual:@"127.0.0.1"] || [host isEqual:@"::1"] || [host isEqual:@"[::1]"]);
#else
  return NO;
#endif
}

NSURL *NitomPlaybackURL(NSDictionary *source, NSString **errorCode)
{
  if (errorCode) { *errorCode = @"invalid_source"; }
  if (![source isKindOfClass:NSDictionary.class]) { return nil; }
  for (NSString *key in @[@"id", @"kind", @"url", @"title", @"artist", @"artworkUrl", @"tokenValue", @"tokenExpiresAt", @"scopePrefix", @"mediaOrigin", @"reportingContext", @"audioOnlyUrl", @"videoUrl", @"videoSwitchMode", @"coverLoopUrl"]) {
    if (![source[key] isKindOfClass:NSString.class]) { return nil; }
  }
  if (![source[@"maxVideoHeight"] isKindOfClass:NSNumber.class] || ![source[@"loop"] isKindOfClass:NSNumber.class] ||
      !isfinite([source[@"maxVideoHeight"] doubleValue]) || [source[@"maxVideoHeight"] doubleValue] < 0 ||
      [source[@"maxVideoHeight"] doubleValue] > 4096 || [source[@"url"] length] > 4096) { return nil; }
  if (![source[@"durationMs"] isKindOfClass:NSNumber.class] || ![source[@"videoOffsetMs"] isKindOfClass:NSNumber.class] ||
      ![source[@"videoEnabled"] isKindOfClass:NSNumber.class] || !isfinite([source[@"durationMs"] doubleValue]) ||
      [source[@"durationMs"] doubleValue] <= 0 || [source[@"durationMs"] doubleValue] > 86400000 ||
      !isfinite([source[@"videoOffsetMs"] doubleValue]) || fabs([source[@"videoOffsetMs"] doubleValue]) > 86400000 ||
      floor([source[@"videoOffsetMs"] doubleValue]) != [source[@"videoOffsetMs"] doubleValue] ||
      ![@[@"none", @"seamless", @"crossfade"] containsObject:source[@"videoSwitchMode"]] ||
      ([source[@"videoSwitchMode"] isEqual:@"seamless"] && [source[@"videoOffsetMs"] doubleValue] != 0)) { return nil; }
  NSString *itemId = source[@"id"];
  NSString *kind = source[@"kind"];
  if (!NitomMatches(itemId, @"^(trk|rel)_[A-Za-z0-9]{26}$") ||
      ![@[@"track", @"music_video", @"reel"] containsObject:kind]) { return nil; }
  BOOL reel = [kind isEqual:@"reel"];
  if (reel != [itemId hasPrefix:@"rel_"]) { return nil; }
  NSString *scope = [NSString stringWithFormat:@"/%@/%@/", reel ? @"r" : @"t", itemId];
  NSString *providedScope = source[@"scopePrefix"];
  if (![providedScope isEqual:scope]) {
#if DEBUG
    if (![providedScope isEqual:[@"/_local/media" stringByAppendingString:scope]]) { return nil; }
#else
    return nil;
#endif
  }
  if (![source[@"url"] isKindOfClass:NSString.class] ||
      ![source[@"mediaOrigin"] isKindOfClass:NSString.class]) { return nil; }
  NSURLComponents *url = [NSURLComponents componentsWithString:source[@"url"]];
  NSURLComponents *media = [NSURLComponents componentsWithString:source[@"mediaOrigin"]];
  if (!NitomSafeOrigin(url) || !NitomSafeOrigin(media) || media.query != nil ||
      (media.path.length && ![media.path isEqual:@"/"])) { return nil; }
  // A direct CDN master cannot propagate a query to relative HLS children. Require the signed gateway.
  NSString *gatewayScope = [@"/_media" stringByAppendingString:scope];
  if (![url.path hasPrefix:gatewayScope]) {
    if (errorCode) { *errorCode = @"playlist_gateway_required"; }
    return nil;
  }
  // The admitted canonical spelling has no encoded separators, traversal, backslashes or alternate scope.
  if (![url.percentEncodedPath isEqual:url.path] || [url.path containsString:@"\\"] || [url.path containsString:@"//"] ||
      !NitomMatches([url.path substringFromIndex:gatewayScope.length], @"^v[1-9][0-9]*/[A-Za-z0-9_./-]+\\.m3u8$")) {
    return nil;
  }
  for (NSString *part in [url.path componentsSeparatedByString:@"/"]) {
    if ([part isEqual:@"."] || [part isEqual:@".."]) { return nil; }
  }
  NSString *token = source[@"tokenValue"];
  if (!NitomMatches(token, @"^[A-Za-z0-9_-]{1,256}$")) { return nil; }
  // Replace an earlier/duplicated verify without dropping the gateway's other query parameters.
  NSMutableArray<NSURLQueryItem *> *query = [NSMutableArray new];
  for (NSURLQueryItem *item in url.queryItems) {
    if (![item.name isEqual:@"verify"]) { [query addObject:item]; }
  }
  [query addObject:[NSURLQueryItem queryItemWithName:@"verify" value:token]];
  url.queryItems = query;
  if (!url.URL) { return nil; }
  if (errorCode) { *errorCode = nil; }
  return url.URL;
}

NSUInteger NitomPlaybackPreloadLimit(double requested, BOOL cellular)
{
  if (!isfinite(requested) || requested <= 0) { return 0; }
  return (NSUInteger)fmin(floor(requested), cellular ? 1 : 2);
}

double NitomPlaybackElapsed(double previousPosition, double position, double elapsedWall, BOOL continuouslyPlaying)
{
  if (!continuouslyPlaying || !isfinite(position) || !isfinite(previousPosition) ||
      !isfinite(elapsedWall) || elapsedWall <= 0) { return 0; }
  double advanced = position - previousPosition;
  if (advanced <= 0 || advanced > elapsedWall * 1.5 + 0.1) { return 0; }
  return fmin(advanced, elapsedWall);
}

@interface NitomSleepTimer ()
- (void)resetMode;
@end

@implementation NitomSleepTimer {
  NSString *_mode;
  NSString *_endAttempt;
  BOOL _fadeOut;
  BOOL _blocked;
  double _deadlineMs;
  double _deadlineEpochMs;
  double _durationMs;
  double _endDurationMs;
  double _fadeWindowMs;
  NSUInteger _expiredRevision;
  NSUInteger _revision;
}
- (instancetype)init
{
  if ((self = [super init])) { _fadeOut = YES; [self resetMode]; }
  return self;
}
- (NSString *)mode { return _mode; }
- (BOOL)fadeOut { return _fadeOut; }
- (BOOL)blocked { return _blocked; }
- (double)deadlineEpochMs { return _deadlineEpochMs; }
- (double)durationMs { return _durationMs; }
- (NSUInteger)expiredRevision { return _expiredRevision; }
- (NSUInteger)revision { return _revision; }
- (void)resetMode
{
  _mode = @"off"; _deadlineMs = 0; _deadlineEpochMs = 0; _durationMs = 0;
  _endAttempt = @""; _endDurationMs = 0; _fadeWindowMs = 30000;
}
- (BOOL)configureMode:(NSString *)mode durationMs:(double)durationMs fadeOut:(BOOL)fadeOut
               nowMs:(double)nowMs epochMs:(double)epochMs attemptId:(NSString *)attemptId
  canonicalDurationMs:(double)canonicalDurationMs positionMs:(double)positionMs
{
  if (![@[@"off", @"duration", @"end_of_song"] containsObject:mode] || !isfinite(durationMs) ||
      !isfinite(nowMs) || !isfinite(epochMs) || !isfinite(canonicalDurationMs) || !isfinite(positionMs)) { return NO; }
  if ([mode isEqual:@"duration"] ? !(durationMs == 900000 || durationMs == 1800000 || durationMs == 2700000 || durationMs == 3600000) : durationMs != 0) { return NO; }
  if ([mode isEqual:@"end_of_song"] && (!attemptId.length || canonicalDurationMs <= 0)) { return NO; }
  [self resetMode]; _mode = [mode copy]; _fadeOut = fadeOut;
  if ([mode isEqual:@"duration"]) {
    _durationMs = durationMs; _deadlineMs = nowMs + durationMs; _deadlineEpochMs = epochMs + durationMs;
  } else if ([mode isEqual:@"end_of_song"]) {
    _endAttempt = [attemptId copy]; _endDurationMs = canonicalDurationMs;
    _fadeWindowMs = fmin(30000, fmax(canonicalDurationMs - positionMs, 1));
  }
  ++_revision; return YES;
}
- (void)setFadeOut:(BOOL)fadeOut { _fadeOut = fadeOut; ++_revision; }
- (void)onAttempt:(NSString *)attemptId
{
  if ([_mode isEqual:@"end_of_song"] && ![_endAttempt isEqual:attemptId]) { [self resetMode]; ++_revision; }
}
- (BOOL)endsAttempt:(NSString *)attemptId { return [_mode isEqual:@"end_of_song"] && [_endAttempt isEqual:attemptId]; }
- (double)remainingAt:(double)nowMs positionMs:(double)positionMs
{
  if ([_mode isEqual:@"duration"]) { return fmax(_deadlineMs - nowMs, 0); }
  if ([_mode isEqual:@"end_of_song"]) { return fmax(_endDurationMs - fmax(positionMs, 0), 0); }
  return 0;
}
- (BOOL)dueAt:(double)nowMs positionMs:(double)positionMs
{ return ![_mode isEqual:@"off"] && [self remainingAt:nowMs positionMs:positionMs] == 0; }
- (double)gainAt:(double)nowMs positionMs:(double)positionMs
{
  if (!_fadeOut || [_mode isEqual:@"off"]) { return 1; }
  return fmin(fmax([self remainingAt:nowMs positionMs:positionMs] / _fadeWindowMs, 0), 1);
}
- (double)nextDelayAt:(double)nowMs positionMs:(double)positionMs
{
  double remaining = [self remainingAt:nowMs positionMs:positionMs];
  if ([_mode isEqual:@"end_of_song"]) { return 100; }
  if (!_fadeOut) { return fmax(remaining, 1); }
  return remaining > 30000 ? remaining - 30000 : fmin(fmax(remaining, 1), 100);
}
- (void)expire
{
  if ([_mode isEqual:@"off"]) { return; }
  [self resetMode]; _blocked = YES; ++_expiredRevision; ++_revision;
}
- (void)acknowledgeExpiration:(NSUInteger)expectedRevision
{ if (_blocked && _expiredRevision == expectedRevision) { _blocked = NO; } }
- (void)clear { [self resetMode]; _fadeOut = YES; _blocked = NO; ++_revision; }
@end
