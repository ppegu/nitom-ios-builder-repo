#import "NitomMediaCache.h"
#import "NitomMediaCachePolicy.h"
#import "NitomMediaCacheStore.h"
#import "NitomPlaybackPolicy.h"
#import <arpa/inet.h>
#import <sys/socket.h>
#import <unistd.h>
#import <fcntl.h>
#import <poll.h>
#import <atomic>

static const NSUInteger NitomCacheMaximumObject = 32 * 1024 * 1024;
static const NSUInteger NitomCacheMaximumManifest = 1024 * 1024;
static const NSUInteger NitomCacheMaximumClients = 12;

@interface NitomCacheGrant : NSObject {
@public
  std::atomic_bool revoked;
}
@property(nonatomic, copy) NSDictionary *source;
@property(nonatomic, copy) NSString *owner;
@property(nonatomic, copy) NSString *identifier;
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSURL *> *resources;
@property(nonatomic) NSUInteger epoch;
@end
@implementation NitomCacheGrant
- (instancetype)init { if ((self = [super init])) { revoked = false; } return self; }
@end

@interface NitomCacheFetch : NSObject
@property(nonatomic, strong) NitomCacheGrant *grant;
@property(nonatomic, strong) NSURL *remote;
@property(nonatomic, strong) NSURL *temporary;
@property(nonatomic, copy) NSString *key;
@property(nonatomic, strong) NSURLSessionDataTask *task;
@property(nonatomic, strong) NSMutableData *manifest;
@property(nonatomic, strong) NSMutableArray *waiters;
@property(nonatomic) NSUInteger bytes;
@property(nonatomic) NSUInteger expected;
@property(nonatomic) NSInteger status;
@end
@implementation NitomCacheFetch
@end

@interface NitomMediaCache () <NSURLSessionDataDelegate, NSURLSessionTaskDelegate>
- (void)acceptClients;
- (void)serveSocket:(int)socket;
- (NSString *)resourceKey:(NSURL *)remote grant:(NitomCacheGrant *)grant;
- (BOOL)valid:(NitomCacheGrant *)grant;
- (void)finish:(NitomCacheFetch *)fetch status:(NSInteger)status;
- (void)startPending;
- (void)fetch:(NSURL *)remote grant:(NitomCacheGrant *)grant completion:(void (^)(NSInteger))completion;
- (void)cancelWaiter:(id)waiter remote:(NSURL *)remote grant:(NitomCacheGrant *)grant;
@end

@implementation NitomMediaCache {
  dispatch_queue_t _queue;
  dispatch_source_t _accept;
  NSURLSession *_session;
  NitomMediaCacheStore *_store;
  NSMutableDictionary<NSString *, NitomCacheGrant *> *_grants;
  NSMutableDictionary<NSString *, NitomCacheFetch *> *_fetches;
  NSMutableDictionary<NSNumber *, NitomCacheFetch *> *_tasks;
  NSMutableArray<NitomCacheFetch *> *_pending;
  NSMutableSet<NSNumber *> *_sockets;
  NSString *_owner;
  int _listener;
  uint16_t _port;
  std::atomic<NSUInteger> _epoch;
  std::atomic<NSUInteger> _clients;
}
+ (instancetype)shared
{
  static NitomMediaCache *cache; static dispatch_once_t once;
  dispatch_once(&once, ^{ cache = [NitomMediaCache new]; }); return cache;
}
- (instancetype)init
{
  NSURL *caches = [NSFileManager.defaultManager URLForDirectory:NSCachesDirectory inDomain:NSUserDomainMask
                                          appropriateForURL:nil create:YES error:nil];
  return [self initWithDirectory:[caches URLByAppendingPathComponent:@"NitomMediaCache"] protocolClasses:nil];
}
- (instancetype)initWithDirectory:(NSURL *)directory protocolClasses:(NSArray<Class> *)protocolClasses
{
  if ((self = [super init])) {
    _epoch = 1; _clients = 0; _listener = -1;
    _queue = dispatch_queue_create("app.nitom.mobile.media-cache", DISPATCH_QUEUE_SERIAL);
    _grants = [NSMutableDictionary new]; _fetches = [NSMutableDictionary new]; _tasks = [NSMutableDictionary new];
    _pending = [NSMutableArray new]; _sockets = [NSMutableSet new];
    _store = [[NitomMediaCacheStore alloc] initWithDirectory:directory capacity:256ULL * 1024 * 1024];
    NSURLSessionConfiguration *configuration = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    configuration.URLCache = nil; configuration.HTTPCookieStorage = nil; configuration.URLCredentialStorage = nil;
    configuration.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    configuration.timeoutIntervalForRequest = 15; configuration.timeoutIntervalForResource = 30;
    configuration.HTTPMaximumConnectionsPerHost = 4;
    if (protocolClasses) { configuration.protocolClasses = protocolClasses; }
    NSOperationQueue *delegate = [NSOperationQueue new]; delegate.maxConcurrentOperationCount = 1; delegate.underlyingQueue = _queue;
    _session = [NSURLSession sessionWithConfiguration:configuration delegate:self delegateQueue:delegate];
    // Bind synchronously to an OS-chosen port on loopback only; no startup semaphore/main-queue wait.
    _listener = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in address = {}; address.sin_len = sizeof(address); address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK); address.sin_port = 0;
    if (_listener < 0 || bind(_listener, (struct sockaddr *)&address, sizeof(address)) != 0 || listen(_listener, 12) != 0) {
      if (_listener >= 0) { close(_listener); } _listener = -1; return self;
    }
    socklen_t length = sizeof(address); getsockname(_listener, (struct sockaddr *)&address, &length); _port = ntohs(address.sin_port);
    fcntl(_listener, F_SETFL, fcntl(_listener, F_GETFL) | O_NONBLOCK);
    _accept = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)_listener, 0, _queue);
    __weak NitomMediaCache *weakSelf = self;
    dispatch_source_set_event_handler(_accept, ^{ [weakSelf acceptClients]; }); dispatch_resume(_accept);
  }
  return self;
}
- (void)invalidateGrants
{
  ++_epoch;
  for (NitomCacheFetch *fetch in _fetches.allValues) {
    [fetch.task cancel]; [_store discard:fetch.temporary];
    for (void (^waiter)(NSInteger) in fetch.waiters) { waiter(403); }
  }
  for (NitomCacheGrant *grant in _grants.allValues) { grant->revoked = true; }
  [_fetches removeAllObjects]; [_pending removeAllObjects]; [_tasks removeAllObjects]; [_grants removeAllObjects];
  // Interrupt blocked readers/writers; worker owns close(), avoiding file-descriptor reuse races.
  for (NSNumber *socket in _sockets) { shutdown(socket.intValue, SHUT_RDWR); }
}
- (NSURL *)localURL:(NSURL *)remote grant:(NitomCacheGrant *)grant
{
  NSString *key = [self resourceKey:remote grant:grant];
  if (!grant.resources[key] && grant.resources.count >= 2048) { return nil; }
  grant.resources[key] = remote;
  return [NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%hu/%@/%@/%@", _port,
      grant.identifier, key, [remote.path hasSuffix:@".m3u8"] ? @"playlist.m3u8" : @"media.mp4"]];
}
- (NSString *)resourceKey:(NSURL *)remote grant:(NitomCacheGrant *)grant
{
  NSString *space = [NSString stringWithFormat:@"%@/%@/%@/%@", grant.owner,
      [grant.source[@"_videoOnly"] boolValue] ? @"video-only" : @"full", grant.source[@"kind"], grant.source[@"maxVideoHeight"]];
  return NitomCacheKey(space, remote);
}
- (NSUInteger)producerEpoch { return _epoch.load(); }
- (NSUInteger)registerOwner:(NSString *)owner
{
  if (!owner.length || owner.length > 128) { return 0; }
  __block NSUInteger result;
  dispatch_sync(_queue, ^{
    if (self->_owner && ![self->_owner isEqual:owner]) { [self invalidateGrants]; [self->_store purge]; }
    self->_owner = [owner copy]; result = self->_epoch.load();
  });
  return result;
}
- (NSURL *)URLForSource:(NSDictionary *)source owner:(NSString *)owner
{
  if (_listener < 0 || !owner.length || owner.length > 128 || !NitomCacheGrantIsCurrent(source, NSDate.date)) { return nil; }
  __block NSURL *result;
  dispatch_sync(_queue, ^{
    if (![self->_owner isEqual:owner] || [source[@"_cacheEpoch"] unsignedIntegerValue] != self->_epoch.load()) { return; }
    NitomCacheGrant *grant = [NitomCacheGrant new];
    grant.source = [source copy]; grant.owner = [owner copy]; grant.identifier = NSUUID.UUID.UUIDString;
    grant.resources = [NSMutableDictionary new]; grant.epoch = self->_epoch.load();
    NSURL *root = NitomPlaybackURL(source, NULL);
    NSURL *remote = source[@"_resourceUrl"] ? NitomCacheRemoteURL(source, root, source[@"_resourceUrl"]) : root;
    if (!remote) { return; }
    result = [self localURL:remote grant:grant];
    if (result) { self->_grants[grant.identifier] = grant; }
  });
  return result;
}
- (void)revokeURL:(NSURL *)url
{
  NSString *identifier = url.pathComponents.count > 1 ? url.pathComponents[1] : nil; if (!identifier) { return; }
  dispatch_sync(_queue, ^{
    NitomCacheGrant *grant = self->_grants[identifier]; if (grant) { grant->revoked = true; }
    [self->_grants removeObjectForKey:identifier];
    for (NSString *key in self->_fetches.allKeys) {
      NitomCacheFetch *fetch = self->_fetches[key];
      if (![fetch.grant.identifier isEqual:identifier]) { continue; }
      [fetch.task cancel]; [self finish:fetch status:410];
    }
  });
}
- (void)clearForSignOut
{
  dispatch_sync(_queue, ^{ [self invalidateGrants]; [self->_store purge]; self->_owner = nil; });
}
- (BOOL)valid:(NitomCacheGrant *)grant
{
  return grant && grant.epoch == _epoch.load() && _grants[grant.identifier] == grant &&
    !grant->revoked.load() &&
    NitomCacheGrantIsCurrent(grant.source, NSDate.date);
}
- (void)acceptClients
{
  while (YES) {
    int client = accept(_listener, NULL, NULL); if (client < 0) { return; }
    if (_clients.load() >= NitomCacheMaximumClients) { close(client); continue; }
    ++_clients; [_sockets addObject:@(client)];
    fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK);
    int noSignal = 1; setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, sizeof(noSignal));
    struct timeval timeout = {5, 0}; setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    timeout.tv_sec = 15; setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      @autoreleasepool { [self serveSocket:client]; }
      dispatch_sync(self->_queue, ^{ [self->_sockets removeObject:@(client)]; close(client); --self->_clients; });
    });
  }
}
static BOOL NitomCacheWrite(int socket, NSData *data)
{
  const char *bytes = (const char *)data.bytes; NSUInteger remaining = data.length;
  while (remaining) {
    ssize_t sent = send(socket, bytes, remaining, 0); if (sent <= 0) { return NO; }
    bytes += sent; remaining -= (NSUInteger)sent;
  }
  return YES;
}
- (void)respond:(int)socket status:(NSInteger)status headers:(NSString *)headers
{
  NSString *text = [NSString stringWithFormat:@"HTTP/1.1 %ld %@\r\nConnection: close\r\nCache-Control: no-store\r\n%@\r\n", (long)status,
      status == 200 ? @"OK" : status == 206 ? @"Partial Content" : @"Unavailable", headers ?: @"Content-Length: 0\r\n"];
  NitomCacheWrite(socket, [text dataUsingEncoding:NSUTF8StringEncoding]);
}
- (void)serveSocket:(int)socket
{
  NSMutableData *request = [NSMutableData new]; NSString *header = nil; char buffer[2048];
  while (request.length < 16384) {
    ssize_t count = recv(socket, buffer, MIN(sizeof(buffer), 16384 - request.length), 0); if (count <= 0) { return; }
    [request appendBytes:buffer length:(NSUInteger)count];
    header = [[NSString alloc] initWithData:request encoding:NSASCIIStringEncoding];
    if ([header containsString:@"\r\n\r\n"]) { break; }
  }
  if (![header containsString:@"\r\n\r\n"]) { [self respond:socket status:400 headers:nil]; return; }
  NSArray<NSString *> *lines = [header componentsSeparatedByString:@"\r\n"];
  NSArray<NSString *> *first = [lines[0] componentsSeparatedByString:@" "];
  if (first.count != 3 || ![@[@"GET", @"HEAD"] containsObject:first[0]] || ![first[2] isEqual:@"HTTP/1.1"] ||
      [first[1] containsString:@"?"] || [first[1] containsString:@"%"] || [first[1] containsString:@"\\"]) {
    [self respond:socket status:400 headers:nil]; return;
  }
  NSMutableDictionary<NSString *, NSString *> *fields = [NSMutableDictionary new];
  for (NSUInteger i = 1; i < lines.count && lines[i].length; ++i) {
    NSRange colon = [lines[i] rangeOfString:@":"];
    if (colon.location == NSNotFound) { [self respond:socket status:400 headers:nil]; return; }
    NSString *name = [[lines[i] substringToIndex:colon.location] lowercaseString];
    if (fields[name]) { [self respond:socket status:400 headers:nil]; return; }
    fields[name] = [[lines[i] substringFromIndex:colon.location + 1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
  }
  if (![fields[@"host"] isEqual:[NSString stringWithFormat:@"127.0.0.1:%hu", _port]] || fields[@"transfer-encoding"] ||
      (fields[@"content-length"] && ![fields[@"content-length"] isEqual:@"0"])) {
    [self respond:socket status:400 headers:nil]; return;
  }
  NSArray<NSString *> *parts = [first[1] componentsSeparatedByString:@"/"];
  if (parts.count != 4 || !parts[1].length || !parts[2].length ||
      ![@[@"playlist.m3u8", @"media.mp4"] containsObject:parts[3]]) { [self respond:socket status:404 headers:nil]; return; }
  __block NitomCacheGrant *grant; __block NSURL *remote; __block NSString *key; __block NSURL *file;
  dispatch_sync(_queue, ^{
    grant = self->_grants[parts[1]]; remote = grant.resources[parts[2]];
    if (![self valid:grant] || !remote) { remote = nil; return; }
    key = [self resourceKey:remote grant:grant]; file = [self->_store pinFileForKey:key];
  });
  if (!remote) { [self respond:socket status:403 headers:nil]; return; }
  if (!file) {
    dispatch_semaphore_t ready = dispatch_semaphore_create(0); __block NSInteger fetchStatus = 503;
    void (^waiter)(NSInteger) = ^(NSInteger status) { fetchStatus = status; dispatch_semaphore_signal(ready); };
    dispatch_sync(_queue, ^{
      [self fetch:remote grant:grant completion:waiter];
    });
    BOOL timedOut = YES; BOOL disconnected = NO;
    for (NSUInteger second = 0; second < 35; ++second) {
      if (dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0) { timedOut = NO; break; }
      struct pollfd state = {socket, POLLIN, 0}; poll(&state, 1, 0);
      char peek; ssize_t peeked = (state.revents & POLLIN) ? recv(socket, &peek, 1, MSG_PEEK | MSG_DONTWAIT) : -1;
      if ((state.revents & (POLLHUP | POLLERR | POLLNVAL)) || peeked == 0) { disconnected = YES; break; }
    }
    if (timedOut || disconnected) {
      dispatch_sync(_queue, ^{ [self cancelWaiter:waiter remote:remote grant:grant]; });
      if (disconnected) { return; }
    }
    if (timedOut || fetchStatus != 200) { [self respond:socket status:timedOut ? 504 : fetchStatus headers:nil]; return; }
    dispatch_sync(_queue, ^{ if ([self valid:grant]) { file = [self->_store pinFileForKey:key]; } });
  }
  if (!file) { [self respond:socket status:503 headers:nil]; return; }
  @try {
    if (grant.epoch != _epoch.load() || grant->revoked.load()) { [self respond:socket status:403 headers:nil]; return; }
    if ([remote.path hasSuffix:@".m3u8"]) {
      NSString *templateText = [NSString stringWithContentsOfURL:file encoding:NSUTF8StringEncoding error:nil];
      __block NSString *playlist;
      dispatch_sync(_queue, ^{
        if ([self valid:grant]) {
          playlist = NitomCacheTransformPlaylist(templateText, grant.source, remote, ^NSString *(NSURL *child) {
            return [self localURL:child grant:grant].absoluteString;
          });
        }
      });
      NSData *body = [playlist dataUsingEncoding:NSUTF8StringEncoding];
      if (!body) { [self respond:socket status:502 headers:nil]; return; }
      [self respond:socket status:200 headers:[NSString stringWithFormat:@"Content-Type: application/vnd.apple.mpegurl\r\nContent-Length: %lu\r\n", (unsigned long)body.length]];
      if ([first[0] isEqual:@"GET"] && grant.epoch == _epoch.load() && !grant->revoked.load()) { NitomCacheWrite(socket, body); } return;
    }
    NSFileHandle *reader = [NSFileHandle fileHandleForReadingFromURL:file error:nil];
    unsigned long long size = [[NSFileManager.defaultManager attributesOfItemAtPath:file.path error:nil][NSFileSize] unsignedLongLongValue];
    unsigned long long start = 0, count = 0;
    if (!reader || !NitomCacheByteRange(fields[@"range"], size, &start, &count)) {
      [reader closeAndReturnError:nil]; [self respond:socket status:416 headers:[NSString stringWithFormat:@"Content-Range: bytes */%llu\r\nContent-Length: 0\r\n", size]]; return;
    }
    NSString *range = fields[@"range"] ? [NSString stringWithFormat:@"Content-Range: bytes %llu-%llu/%llu\r\n", start, start + count - 1, size] : @"";
    NSString *type = [remote.path hasSuffix:@".ts"] ? @"video/mp2t" : [remote.path hasSuffix:@".aac"] ? @"audio/aac" : @"video/mp4";
    [self respond:socket status:fields[@"range"] ? 206 : 200 headers:[NSString stringWithFormat:@"Content-Type: %@\r\nAccept-Ranges: bytes\r\nContent-Length: %llu\r\n%@", type, count, range]];
    if ([first[0] isEqual:@"GET"]) {
      if (![reader seekToOffset:start error:nil]) { [reader closeAndReturnError:nil]; return; }
      while (count && grant.epoch == _epoch.load() && !grant->revoked.load()) {
        @autoreleasepool {
          NSData *data = [reader readDataUpToLength:(NSUInteger)MIN(count, 64ULL * 1024) error:nil];
          if (!data.length || !NitomCacheWrite(socket, data)) { break; } count -= data.length;
        }
      }
    }
    [reader closeAndReturnError:nil];
  } @finally { dispatch_sync(_queue, ^{ [self->_store unpin:key]; }); }
}
- (NSString *)fetchIdentifier:(NitomCacheFetch *)fetch { return [NSString stringWithFormat:@"%@/%@", fetch.grant.identifier, fetch.key]; }
- (void)cancelWaiter:(id)waiter remote:(NSURL *)remote grant:(NitomCacheGrant *)grant
{
  NSString *identifier = [NSString stringWithFormat:@"%@/%@", grant.identifier, [self resourceKey:remote grant:grant]];
  NitomCacheFetch *fetch = _fetches[identifier]; [fetch.waiters removeObjectIdenticalTo:waiter];
  if (fetch && fetch.waiters.count == 0) { [fetch.task cancel]; [self finish:fetch status:410]; }
}
- (void)fetch:(NSURL *)remote grant:(NitomCacheGrant *)grant completion:(void (^)(NSInteger))completion
{
  if (![self valid:grant]) { completion(403); return; }
  NSString *key = [self resourceKey:remote grant:grant];
  NSString *identifier = [NSString stringWithFormat:@"%@/%@", grant.identifier, key];
  NitomCacheFetch *fetch = _fetches[identifier];
  if (fetch) { [fetch.waiters addObject:[completion copy]]; return; }
  if (_fetches.count >= NitomCacheMaximumClients) { completion(503); return; }
  fetch = [NitomCacheFetch new]; fetch.grant = grant; fetch.remote = remote; fetch.key = key;
  fetch.waiters = [NSMutableArray arrayWithObject:[completion copy]]; fetch.status = 502;
  if ([remote.path hasSuffix:@".m3u8"]) { fetch.manifest = [NSMutableData new]; }
  else { fetch.temporary = [_store begin]; if (!fetch.temporary) { completion(507); return; } }
  _fetches[identifier] = fetch; [_pending addObject:fetch]; [self startPending];
}
- (void)startPending
{
  while (_tasks.count < 4 && _pending.count) {
    NitomCacheFetch *fetch = _pending.firstObject; [_pending removeObjectAtIndex:0];
    if (![self valid:fetch.grant]) { [self finish:fetch status:403]; continue; }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:fetch.remote];
    [request setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
    [request setValue:@"Nitom/1 AVPlayerCache" forHTTPHeaderField:@"User-Agent"];
    fetch.task = [_session dataTaskWithRequest:request]; _tasks[@(fetch.task.taskIdentifier)] = fetch; [fetch.task resume];
  }
}
- (void)finish:(NitomCacheFetch *)fetch status:(NSInteger)status
{
  NSString *identifier = [self fetchIdentifier:fetch];
  if (_fetches[identifier] != fetch) { return; }
  [_fetches removeObjectForKey:identifier]; [_pending removeObject:fetch];
  [_tasks removeObjectForKey:@(fetch.task.taskIdentifier)];
  [_store discard:fetch.temporary];
  for (void (^waiter)(NSInteger) in fetch.waiters) { waiter(status); }
  [fetch.waiters removeAllObjects]; [self startPending];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response
        newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest *))completionHandler
{
  // Reject before a signed URL could be sent to a redirect target, including same-host alternate scope.
  completionHandler(nil);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveResponse:(NSURLResponse *)response
 completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler
{
  NitomCacheFetch *fetch = _tasks[@(task.taskIdentifier)];
  NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 502;
  NSUInteger maximum = fetch.manifest ? NitomCacheMaximumManifest : NitomCacheMaximumObject;
  if (!fetch || ![self valid:fetch.grant] || status != 200 || response.expectedContentLength > (long long)maximum) {
    completionHandler(NSURLSessionResponseCancel);
    if (fetch) { [self finish:fetch status:status == 401 || status == 403 || status == 404 || status == 410 ? status : 502]; } return;
  }
  fetch.status = 200; fetch.expected = response.expectedContentLength > 0 ? (NSUInteger)response.expectedContentLength : 0;
  completionHandler(NSURLSessionResponseAllow);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data
{
  NitomCacheFetch *fetch = _tasks[@(task.taskIdentifier)]; if (!fetch) { return; }
  NSUInteger maximum = fetch.manifest ? NitomCacheMaximumManifest : NitomCacheMaximumObject;
  if (![self valid:fetch.grant] || data.length > maximum - MIN(fetch.bytes, maximum)) {
    [task cancel]; [self finish:fetch status:502]; return;
  }
  fetch.bytes += data.length;
  if (fetch.manifest) { [fetch.manifest appendData:data]; }
  else if (![_store append:data to:fetch.temporary]) { [task cancel]; [self finish:fetch status:507]; }
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error
{
  NitomCacheFetch *fetch = _tasks[@(task.taskIdentifier)]; if (!fetch) { return; }
  if (error || ![self valid:fetch.grant] || !fetch.bytes || (fetch.expected && fetch.expected != fetch.bytes)) {
    [self finish:fetch status:502]; return;
  }
  if (fetch.manifest) {
    NSString *text = [[NSString alloc] initWithData:fetch.manifest encoding:NSUTF8StringEncoding];
    text = NitomCacheFilterVideoPlaylist(text, fetch.grant.source);
    NSString *sanitized = NitomCacheTransformPlaylist(text, fetch.grant.source, fetch.remote, ^NSString *(NSURL *remote) {
      NSURLComponents *parts = [NSURLComponents componentsWithURL:remote resolvingAgainstBaseURL:NO];
      NSMutableArray *query = [NSMutableArray new];
      for (NSURLQueryItem *item in parts.queryItems) { if (![item.name isEqual:@"verify"]) { [query addObject:item]; } }
      parts.queryItems = query.count ? query : nil; return parts.string;
    });
    if ([sanitized containsString:@"verify="] || [sanitized containsString:fetch.grant.source[@"tokenValue"]]) { sanitized = nil; }
    fetch.temporary = [_store begin];
    if (!sanitized || !fetch.temporary || ![_store append:[sanitized dataUsingEncoding:NSUTF8StringEncoding] to:fetch.temporary]) {
      [self finish:fetch status:502]; return;
    }
  }
  NSURL *file = [_store commit:fetch.temporary key:fetch.key]; fetch.temporary = nil;
  [self finish:fetch status:file ? 200 : 507];
}
@end
