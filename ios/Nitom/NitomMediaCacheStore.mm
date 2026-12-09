#import "NitomMediaCacheStore.h"
#import <TargetConditionals.h>

@interface NitomMediaCacheStore ()
- (BOOL)makeRoom:(unsigned long long)additional;
@end

@implementation NitomMediaCacheStore {
  NSURL *_directory;
  unsigned long long _capacity;
  unsigned long long _bytes;
  NSMutableDictionary<NSString *, NSDictionary *> *_entries;
  NSMutableDictionary<NSString *, NSNumber *> *_temporary;
  NSMutableDictionary<NSString *, NSNumber *> *_pins;
}
- (instancetype)initWithDirectory:(NSURL *)directory capacity:(unsigned long long)capacity
{
  if ((self = [super init])) {
    _directory = directory; _capacity = capacity;
    _entries = [NSMutableDictionary new]; _temporary = [NSMutableDictionary new]; _pins = [NSMutableDictionary new];
    NSFileManager *files = NSFileManager.defaultManager;
    if (![files createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:nil error:nil]) { return self; }
    [directory setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
#if TARGET_OS_IPHONE
    [files setAttributes:@{NSFileProtectionKey: NSFileProtectionCompleteUntilFirstUserAuthentication} ofItemAtPath:directory.path error:nil];
#endif
    for (NSURL *file in [files contentsOfDirectoryAtURL:directory includingPropertiesForKeys:nil options:0 error:nil]) {
      NSDictionary *attributes = [files attributesOfItemAtPath:file.path error:nil];
      if ([file.lastPathComponent rangeOfString:@"^[a-f0-9]{64}\\.blob$" options:NSRegularExpressionSearch].location == NSNotFound ||
          ![attributes[NSFileType] isEqual:NSFileTypeRegular] || [attributes[NSFileSize] unsignedLongLongValue] == 0) {
        [files removeItemAtURL:file error:nil]; continue;
      }
      unsigned long long size = [attributes[NSFileSize] unsignedLongLongValue];
      _entries[file.lastPathComponent] = @{@"size": @(size), @"date": attributes[NSFileModificationDate] ?: NSDate.distantPast};
      _bytes += size;
    }
    [self makeRoom:0];
  }
  return self;
}
- (BOOL)makeRoom:(unsigned long long)additional
{
  if (additional > _capacity) { return NO; }
  while (_bytes > _capacity - additional) {
    NSString *oldest = nil; NSDate *date = nil;
    for (NSString *name in _entries) {
      if ([_pins[name] unsignedIntegerValue] > 0 || [_entries[name][@"purge"] boolValue]) { continue; }
      if (!oldest || [_entries[name][@"date"] compare:date] == NSOrderedAscending) { oldest = name; date = _entries[name][@"date"]; }
    }
    if (!oldest) { return NO; }
    if (![NSFileManager.defaultManager removeItemAtURL:[_directory URLByAppendingPathComponent:oldest] error:nil]) { return NO; }
    _bytes -= [_entries[oldest][@"size"] unsignedLongLongValue]; [_entries removeObjectForKey:oldest];
  }
  return YES;
}
- (NSURL *)fileForKey:(NSString *)key
{
  if ([key rangeOfString:@"^[a-f0-9]{64}$" options:NSRegularExpressionSearch].location == NSNotFound) { return nil; }
  NSString *name = [key stringByAppendingString:@".blob"];
  NSDictionary *entry = _entries[name]; if (!entry || [entry[@"purge"] boolValue]) { return nil; }
  NSURL *file = [_directory URLByAppendingPathComponent:name];
  if (![NSFileManager.defaultManager fileExistsAtPath:file.path]) {
    _bytes -= [entry[@"size"] unsignedLongLongValue]; [_entries removeObjectForKey:name]; return nil;
  }
  NSDate *now = NSDate.date;
  _entries[name] = @{@"size": entry[@"size"], @"date": now};
  [NSFileManager.defaultManager setAttributes:@{NSFileModificationDate: now} ofItemAtPath:file.path error:nil];
  return file;
}
- (NSURL *)pinFileForKey:(NSString *)key
{
  NSURL *file = [self fileForKey:key];
  if (file) { NSString *name = file.lastPathComponent; _pins[name] = @([_pins[name] unsignedIntegerValue] + 1); }
  return file;
}
- (void)unpin:(NSString *)key
{
  NSString *name = [key stringByAppendingString:@".blob"];
  NSUInteger count = [_pins[name] unsignedIntegerValue];
  if (count <= 1) {
    [_pins removeObjectForKey:name];
    NSDictionary *entry = _entries[name];
    if ([entry[@"purge"] boolValue]) {
      NSURL *file = [_directory URLByAppendingPathComponent:[name stringByAppendingString:@".purge"]];
      if ([NSFileManager.defaultManager removeItemAtURL:file error:nil] || ![NSFileManager.defaultManager fileExistsAtPath:file.path]) {
        _bytes -= [entry[@"size"] unsignedLongLongValue]; [_entries removeObjectForKey:name];
      }
    }
  } else { _pins[name] = @(count - 1); }
}
- (NSURL *)begin
{
  NSURL *file = [_directory URLByAppendingPathComponent:[NSUUID.UUID.UUIDString stringByAppendingString:@".tmp"]];
  if (![NSFileManager.defaultManager createFileAtPath:file.path contents:nil attributes:nil]) { return nil; }
  _temporary[file.path] = @0; return file;
}
- (BOOL)append:(NSData *)data to:(NSURL *)temporary
{
  NSNumber *size = _temporary[temporary.path];
  if (!size || ![self makeRoom:data.length]) { return NO; }
  NSError *error = nil;
  NSFileHandle *writer = [NSFileHandle fileHandleForWritingToURL:temporary error:&error];
  if (!writer || ![writer seekToEndReturningOffset:nil error:&error] || ![writer writeData:data error:&error]) {
    [writer closeAndReturnError:nil]; [self discard:temporary]; return NO;
  }
  [writer closeAndReturnError:nil];
  _bytes += data.length; _temporary[temporary.path] = @(size.unsignedLongLongValue + data.length); return YES;
}
- (NSURL *)commit:(NSURL *)temporary key:(NSString *)key
{
  NSNumber *size = _temporary[temporary.path];
  if (!size || size.unsignedLongLongValue == 0 ||
      [key rangeOfString:@"^[a-f0-9]{64}$" options:NSRegularExpressionSearch].location == NSNotFound) {
    [self discard:temporary]; return nil;
  }
  NSString *name = [key stringByAppendingString:@".blob"];
  NSURL *file = [_directory URLByAppendingPathComponent:name];
  if (_entries[name]) {
    // Versioned objects are immutable. Never unlink a file held by a pinned stream merely to replace it
    // with a concurrent fetch of the same entity; that would hide still-open inode bytes from the quota.
    [self discard:temporary]; return [self fileForKey:key];
  }
  if (![NSFileManager.defaultManager moveItemAtURL:temporary toURL:file error:nil]) { [self discard:temporary]; return nil; }
  [_temporary removeObjectForKey:temporary.path];
  _entries[name] = @{@"size": size, @"date": NSDate.date}; return file;
}
- (void)discard:(NSURL *)temporary
{
  if (!temporary) { return; }
  NSNumber *size = _temporary[temporary.path]; if (!size) { return; }
  if ([NSFileManager.defaultManager removeItemAtURL:temporary error:nil] || ![NSFileManager.defaultManager fileExistsAtPath:temporary.path]) {
    _bytes -= size.unsignedLongLongValue; [_temporary removeObjectForKey:temporary.path];
  }
}
- (void)purge
{
  for (NSString *name in _entries.allKeys) {
    if ([_pins[name] unsignedIntegerValue] > 0) {
      if (![_entries[name][@"purge"] boolValue] &&
          [NSFileManager.defaultManager moveItemAtURL:[_directory URLByAppendingPathComponent:name]
                                              toURL:[_directory URLByAppendingPathComponent:[name stringByAppendingString:@".purge"]] error:nil]) {
        NSMutableDictionary *entry = [_entries[name] mutableCopy]; entry[@"purge"] = @YES; _entries[name] = entry;
      }
      // Keep still-open inode bytes in the quota until its interrupted stream closes. The .purge name
      // cannot be a cache hit and startup removes it if the process dies before unpin completes.
      continue;
    }
    if ([NSFileManager.defaultManager removeItemAtURL:[_directory URLByAppendingPathComponent:name] error:nil]) {
      _bytes -= [_entries[name][@"size"] unsignedLongLongValue]; [_entries removeObjectForKey:name];
    }
  }
  for (NSString *path in _temporary.allKeys) { [self discard:[NSURL fileURLWithPath:path]]; }
}
- (unsigned long long)bytes { return _bytes; }
@end
