#import "NitomPlaybackRecovery.h"
#import <CoreFoundation/CoreFoundation.h>
#import <math.h>

static BOOL NitomRecoveryMatches(id value, NSString *pattern)
{
  return [value isKindOfClass:NSString.class] &&
    [value rangeOfString:pattern options:NSRegularExpressionSearch].location != NSNotFound;
}
static BOOL NitomRecoveryNumber(id value)
{
  return [value isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID() &&
    isfinite([value doubleValue]) && [value doubleValue] >= 0 && [value doubleValue] <= 86400000;
}
static BOOL NitomSameRecoveryIdentity(NSDictionary *first, NSDictionary *second)
{
  if (!first || !second) { return NO; }
  for (NSString *key in @[@"attemptId", @"owner", @"itemId", @"kind"]) {
    if (![first[key] isEqual:second[key]]) { return NO; }
  }
  return YES;
}
static BOOL NitomRecoveryValid(NSDictionary *value)
{
  if (![value isKindOfClass:NSDictionary.class] ||
      !NitomRecoveryMatches(value[@"attemptId"], @"^req_[0-9A-HJKMNP-TV-Z]{26}$") ||
      !NitomRecoveryMatches(value[@"owner"], @"^usr_[0-9A-F]{2}[0-9A-HJKMNP-TV-Z]{26}$") ||
      !NitomRecoveryMatches(value[@"itemId"], @"^(trk|rel)_[0-9A-HJKMNP-TV-Z]{26}$") ||
      ![@[@"track", @"music_video", @"reel"] containsObject:value[@"kind"]] ||
      ([value[@"kind"] isEqual:@"reel"] != [value[@"itemId"] hasPrefix:@"rel_"]) ||
      !NitomRecoveryNumber(value[@"durationMs"]) || !NitomRecoveryNumber(value[@"heardMsBase"]) ||
      ![value[@"history"] isKindOfClass:NSNumber.class] ||
      CFGetTypeID((__bridge CFTypeRef)value[@"history"]) != CFBooleanGetTypeID() ||
      !NitomRecoveryMatches(value[@"at"], @"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]{1,9})?Z$")) { return NO; }
  NSISO8601DateFormatter *dates = [NSISO8601DateFormatter new];
  dates.formatOptions = NSISO8601DateFormatWithInternetDateTime;
  if (![dates dateFromString:value[@"at"]]) {
    dates.formatOptions |= NSISO8601DateFormatWithFractionalSeconds;
    if (![dates dateFromString:value[@"at"]]) { return NO; }
  }
  return YES;
}

@interface NitomPlaybackRecovery ()
- (NSDictionary *)readState;
- (void)persist;
@end

NSDictionary *NitomPlaybackReportingContext(NSString *json, NSString *itemId, NSString *kind)
{
  if (![json isKindOfClass:NSString.class] || !json.length || [json lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 8192) { return nil; }
  NSData *data = [json dataUsingEncoding:NSUTF8StringEncoding];
  if (!data) { return nil; }
  id value = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  if (!NitomRecoveryValid(value) || ![value[@"itemId"] isEqual:itemId] || ![value[@"kind"] isEqual:kind]) { return nil; }
  return value;
}

@implementation NitomPlaybackRecovery {
  NSLock *_lock;
  NSURL *_directory;
  NSURL *_file;
  NSMutableDictionary *_state;
  NSUInteger _revision;
}
+ (instancetype)shared
{
  static NitomPlaybackRecovery *store;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ store = [NitomPlaybackRecovery new]; });
  return store;
}
- (instancetype)init
{
  NSURL *caches = [NSFileManager.defaultManager URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
  return [self initWithDirectory:[caches URLByAppendingPathComponent:@"NitomPlayback" isDirectory:YES]];
}
- (instancetype)initWithDirectory:(NSURL *)directory
{
  if ((self = [super init])) {
    _lock = [NSLock new];
    _directory = directory;
    _file = [_directory URLByAppendingPathComponent:@"recovery.json"];
    _state = [[self readState] mutableCopy] ?: [@{@"version": @1, @"currentAttemptId": @"", @"acknowledgedAttemptId": @""} mutableCopy];
  }
  return self;
}
- (NSDictionary *)readState
{
  NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:_file.path error:nil];
  if (!attributes || [attributes[NSFileSize] unsignedLongLongValue] > 32768) { return nil; }
  NSData *data = [NSData dataWithContentsOfURL:_file options:0 error:nil];
  id state = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
  if (![state isKindOfClass:NSDictionary.class] || ![state[@"version"] isEqual:@1] ||
      ![state[@"currentAttemptId"] isKindOfClass:NSString.class] || ![state[@"acknowledgedAttemptId"] isKindOfClass:NSString.class]) { return nil; }
  for (NSString *key in @[@"currentAttemptId", @"acknowledgedAttemptId"]) {
    if ([state[key] length] && !NitomRecoveryMatches(state[key], @"^req_[0-9A-HJKMNP-TV-Z]{26}$")) { return nil; }
  }
  id checkpoint = state[@"checkpoint"];
  if (checkpoint && (!NitomRecoveryValid(checkpoint) || !NitomRecoveryNumber(checkpoint[@"heardMs"]))) { return nil; }
  return state;
}
- (void)persist
{
  // Called only with the lock held. Caches are install-bound and the directory/file explicitly exclude backup.
  NSFileManager *files = NSFileManager.defaultManager;
  if (![files createDirectoryAtURL:_directory withIntermediateDirectories:YES attributes:@{NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication} error:nil]) { return; }
  [_directory setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
  NSData *data = [NSJSONSerialization dataWithJSONObject:_state options:0 error:nil];
  if (data.length > 32768 || !data) { return; }
  if ([data writeToURL:_file options:NSDataWritingAtomic | NSDataWritingFileProtectionCompleteUntilFirstUserAuthentication error:nil]) {
    [_file setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
  }
}
- (NSUInteger)registerContext:(NSDictionary *)context
{
  if (context && !NitomRecoveryValid(context)) { context = nil; }
  [_lock lock];
  NSUInteger revision = ++_revision;
  NSString *attempt = context[@"attemptId"] ?: @"";
  _state[@"currentAttemptId"] = attempt;
  if (attempt.length && ![attempt isEqual:_state[@"acknowledgedAttemptId"]]) {
    _state[@"acknowledgedAttemptId"] = @"";
    NSMutableDictionary *checkpoint = [context mutableCopy];
    double heard = [context[@"heardMsBase"] doubleValue];
    NSDictionary *previous = _state[@"checkpoint"];
    if (NitomSameRecoveryIdentity(previous, context)) { heard = fmax(heard, [previous[@"heardMs"] doubleValue]); }
    checkpoint[@"heardMs"] = @(heard);
    _state[@"checkpoint"] = checkpoint;
  }
  [self persist];
  [_lock unlock];
  return revision;
}
- (void)writeContext:(NSDictionary *)context playedMs:(double)playedMs revision:(NSUInteger)revision
{
  if (!NitomRecoveryValid(context) || !isfinite(playedMs) || playedMs < 0) { return; }
  [_lock lock];
  NSString *attempt = context[@"attemptId"];
  if (revision == _revision && [attempt isEqual:_state[@"currentAttemptId"]] &&
      ![attempt isEqual:_state[@"acknowledgedAttemptId"]]) {
    NSMutableDictionary *checkpoint = [context mutableCopy];
    double heard = fmin(86400000, [context[@"heardMsBase"] doubleValue] + playedMs);
    NSDictionary *previous = _state[@"checkpoint"];
    if (NitomSameRecoveryIdentity(previous, context)) { heard = fmax(heard, [previous[@"heardMs"] doubleValue]); }
    checkpoint[@"heardMs"] = @(heard);
    _state[@"checkpoint"] = checkpoint;
    [self persist];
  }
  [_lock unlock];
}
- (NSString *)checkpoint
{
  [_lock lock];
  // Never synthesize an uncommitted engine snapshot. Read a complete atomic on-disk checkpoint only.
  NSDictionary *checkpoint = [self readState][@"checkpoint"];
  NSString *result = @"";
  if (checkpoint && ![checkpoint[@"attemptId"] isEqual:_state[@"acknowledgedAttemptId"]]) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:checkpoint options:0 error:nil];
    if (data.length <= 16384) { result = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @""; }
  }
  [_lock unlock];
  return result;
}
- (void)clear:(NSString *)attemptId
{
  if (![attemptId isKindOfClass:NSString.class]) { return; }
  if (attemptId.length && !NitomRecoveryMatches(attemptId, @"^req_[0-9A-HJKMNP-TV-Z]{26}$")) { return; }
  [_lock lock];
  BOOL all = attemptId.length == 0;
  NSString *attempt = all ? _state[@"currentAttemptId"] : attemptId;
  if (all || [attempt isEqual:_state[@"currentAttemptId"]]) {
    _state[@"acknowledgedAttemptId"] = attempt;
    ++_revision; // Also suppress a producer already queued before this synchronous acknowledgement.
  }
  if (all || [attempt isEqual:_state[@"checkpoint"][@"attemptId"]]) { [_state removeObjectForKey:@"checkpoint"]; }
  [self persist];
  [_lock unlock];
}
@end
