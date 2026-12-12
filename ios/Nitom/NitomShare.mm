#import "NitomShare.h"
#import "NitomPlaybackEngine.h"

#import <ImageIO/ImageIO.h>
#import <UIKit/UIKit.h>
#import <math.h>

static const NSUInteger NitomShareMaximumImageBytes = 8 * 1024 * 1024;
static const NSUInteger NitomShareMaximumCacheBytes = 64 * 1024 * 1024;
static const NSTimeInterval NitomShareRetention = 24 * 60 * 60;

static BOOL NitomShareString(NSString *value, NSUInteger maximum, BOOL empty)
{
  if (![value isKindOfClass:NSString.class] || (!empty && !value.length) || value.length > maximum * 2) { return NO; }
  __block NSUInteger count = 0;
  [value enumerateSubstringsInRange:NSMakeRange(0, value.length) options:NSStringEnumerationByComposedCharacterSequences
    usingBlock:^(NSString *substring, NSRange range, NSRange enclosingRange, BOOL *stop) { if (++count > maximum) { *stop = YES; } }];
  return count <= maximum;
}
static BOOL NitomShareMatches(NSString *value, NSString *pattern)
{
  return [value isKindOfClass:NSString.class] && [value rangeOfString:pattern options:NSRegularExpressionSearch].location != NSNotFound;
}
static NSURL *NitomShareHTTPS(NSString *value)
{
  if (!NitomShareString(value, 2048, NO) || [value rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) { return nil; }
  NSURL *url = [NSURL URLWithString:value];
  return [url.scheme.lowercaseString isEqual:@"https"] && url.host.length && !url.user.length && !url.password.length ? url : nil;
}
static NSURL *NitomShareCoverURL(NSString *value)
{
  NSURL *url = NitomShareHTTPS(value);
  NSString *host = url.host.lowercaseString;
  // Public catalogue images only. No cookie/keychain credentials or loopback/file destinations.
  if (!url || [host isEqual:@"localhost"] || [host hasSuffix:@".localhost"] || [host hasSuffix:@".local"] ||
      [host containsString:@":"] || NitomShareMatches(host, @"^[0-9.]+$")) { return nil; }
  return url;
}
static NSURL *NitomShareCacheURL(void)
{
  NSURL *base = [NSFileManager.defaultManager URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject.URLByResolvingSymlinksInPath;
  return [base URLByAppendingPathComponent:@"nitom-share" isDirectory:YES];
}
static BOOL NitomShareRegularFile(NSURL *url)
{
  NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:url.path error:nil];
  return [attributes[NSFileType] isEqual:NSFileTypeRegular];
}
static NSURL *NitomShareOwnedFile(NSString *uri)
{
  NSURL *url = [NSURL URLWithString:uri ?: @""];
  if (!url.isFileURL || url.host.length || url.query.length || url.fragment.length ||
      !NitomShareMatches(url.lastPathComponent, @"^story-[A-Za-z0-9_-]{1,100}\\.png$")) { return nil; }
  NSURL *directory = NitomShareCacheURL().URLByStandardizingPath;
  NSURL *canonicalDirectory = directory.URLByResolvingSymlinksInPath;
  NSURL *canonical = url.URLByStandardizingPath.URLByResolvingSymlinksInPath;
  if (![directory.path isEqual:canonicalDirectory.path] ||
      ![canonical.URLByDeletingLastPathComponent.path isEqual:canonicalDirectory.path] ||
      ![url.URLByStandardizingPath.path isEqual:canonical.path]) { return nil; }
  return canonical;
}
static BOOL NitomShareCreateCache(void)
{
  NSURL *url = NitomShareCacheURL();
  if (!url || ![url.URLByStandardizingPath.path isEqual:url.URLByResolvingSymlinksInPath.path]) { return NO; }
  BOOL directory = NO;
  if ([NSFileManager.defaultManager fileExistsAtPath:url.path isDirectory:&directory]) { return directory; }
  return [NSFileManager.defaultManager createDirectoryAtURL:url withIntermediateDirectories:YES
    attributes:@{NSFileProtectionKey: NSFileProtectionComplete} error:nil];
}
static NSArray<NSURL *> *NitomShareFiles(void)
{
  NSURL *directory = NitomShareCacheURL();
  if (!directory || ![directory.URLByStandardizingPath.path isEqual:directory.URLByResolvingSymlinksInPath.path]) { return @[]; }
  NSArray<NSURL *> *files = [NSFileManager.defaultManager contentsOfDirectoryAtURL:directory
    includingPropertiesForKeys:@[NSURLContentModificationDateKey, NSURLFileSizeKey] options:NSDirectoryEnumerationSkipsHiddenFiles error:nil];
  return [files filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSURL *url, NSDictionary *bindings) {
    return NitomShareOwnedFile(url.absoluteString) != nil && NitomShareRegularFile(url);
  }]] ?: @[];
}
static BOOL NitomShareRemove(NSURL *url)
{
  if (!NitomShareOwnedFile(url.absoluteString)) { return NO; }
  if (![NSFileManager.defaultManager fileExistsAtPath:url.path]) { return YES; }
  return NitomShareRegularFile(url) && [NSFileManager.defaultManager removeItemAtURL:url error:nil];
}
static BOOL NitomSharePrune(NSDictionary<NSString *, NSDate *> *retained, NSSet<NSString *> *fresh)
{
  NSArray<NSURL *> *files = [NitomShareFiles() sortedArrayUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
    NSDate *first, *second; [a getResourceValue:&first forKey:NSURLContentModificationDateKey error:nil]; [b getResourceValue:&second forKey:NSURLContentModificationDateKey error:nil];
    return [(first ?: NSDate.distantPast) compare:second ?: NSDate.distantPast];
  }];
  NSDate *now = NSDate.date;
  NSUInteger count = 0, bytes = 0;
  NSMutableArray<NSURL *> *evictable = [NSMutableArray new];
  for (NSURL *url in files) {
    NSDate *modified; NSNumber *size; [url getResourceValue:&modified forKey:NSURLContentModificationDateKey error:nil]; [url getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
    BOOL leased = [retained[url.path] compare:now] == NSOrderedDescending;
    if (!leased && (!modified || [now timeIntervalSinceDate:modified] > NitomShareRetention)) {
      if (!NitomShareRemove(url)) { return NO; } continue;
    }
    ++count; bytes += size.unsignedIntegerValue;
    if ([fresh containsObject:url.path] && !leased) { [evictable addObject:url]; }
  }
  for (NSURL *url in evictable) {
    if (count < 32 && bytes + NitomShareMaximumImageBytes <= NitomShareMaximumCacheBytes) { break; }
    NSNumber *size; [url getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
    if (!NitomShareRemove(url)) { return NO; } --count; bytes -= MIN(bytes, size.unsignedIntegerValue);
  }
  return count < 32 && bytes + NitomShareMaximumImageBytes <= NitomShareMaximumCacheBytes;
}
static BOOL NitomShareClearCache(void)
{
  NSURL *directory = NitomShareCacheURL(); BOOL isDirectory = NO;
  if (!directory) { return NO; }
  if (![NSFileManager.defaultManager fileExistsAtPath:directory.path isDirectory:&isDirectory]) { return YES; }
  if (!isDirectory || ![directory.URLByStandardizingPath.path isEqual:directory.URLByResolvingSymlinksInPath.path]) { return NO; }
  NSError *error = nil;
  NSArray<NSURL *> *files = [NSFileManager.defaultManager contentsOfDirectoryAtURL:directory includingPropertiesForKeys:nil options:0 error:&error];
  if (error || !files) { return NO; }
  BOOL success = YES;
  for (NSURL *file in files) {
    if (NitomShareMatches(file.lastPathComponent, @"^story-[A-Za-z0-9_-]{1,100}\\.png$")) {
      if (!NitomShareRemove(file)) { success = NO; }
    }
  }
  return success;
}

/** URLSession delegate delivery is serial, bounded before decoding, ephemeral and credential-free. */
@interface NitomShareImageLoad : NSObject <NSURLSessionDataDelegate, NSURLSessionTaskDelegate>
// Cancellation originates on the main queue while delegate completion releases this reference.
@property(atomic, strong) NSURLSession *session;
@property(nonatomic, strong) NSMutableData *data;
@property(nonatomic, copy) void (^completion)(NSData *, NSString *);
@property(nonatomic) NSUInteger redirects;
@property(nonatomic) BOOL finished;
- (void)start:(NSURL *)url completion:(void (^)(NSData *, NSString *))completion;
- (void)cancel;
@end
@implementation NitomShareImageLoad
- (void)start:(NSURL *)url completion:(void (^)(NSData *, NSString *))completion
{
  self.data = [NSMutableData new]; self.completion = completion;
  NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
  config.timeoutIntervalForRequest = 15; config.timeoutIntervalForResource = 15;
  config.URLCache = nil; config.URLCredentialStorage = nil; config.HTTPCookieStorage = nil; config.HTTPShouldSetCookies = NO;
  NSOperationQueue *queue = [NSOperationQueue new]; queue.maxConcurrentOperationCount = 1;
  self.session = [NSURLSession sessionWithConfiguration:config delegate:self delegateQueue:queue];
  NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:15];
  [request setValue:@"image/*" forHTTPHeaderField:@"Accept"];
  [[self.session dataTaskWithRequest:request] resume];
}
- (void)finish:(NSData *)data code:(NSString *)code
{
  if (self.finished) { return; } self.finished = YES;
  void (^completion)(NSData *, NSString *) = self.completion; self.completion = nil;
  [self.session invalidateAndCancel]; self.session = nil; self.data = nil;
  dispatch_async(dispatch_get_main_queue(), ^{ if (completion) { completion(data, code); } });
}
- (void)cancel { [self.session invalidateAndCancel]; }
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveResponse:(NSURLResponse *)response
 completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler
{
  NSHTTPURLResponse *http = [response isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)response : nil;
  BOOL valid = http.statusCode >= 200 && http.statusCode < 300 && [response.MIMEType.lowercaseString hasPrefix:@"image/"] &&
    (response.expectedContentLength == NSURLResponseUnknownLength || response.expectedContentLength <= NitomShareMaximumImageBytes);
  completionHandler(valid ? NSURLSessionResponseAllow : NSURLSessionResponseCancel);
  if (!valid) { [self finish:nil code:@"cover_unavailable"]; }
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data
{
  if (self.finished) { return; }
  if (data.length > NitomShareMaximumImageBytes - self.data.length) { [self finish:nil code:@"cover_too_large"]; return; }
  [self.data appendData:data];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error
{ if (!self.finished) { [self finish:error ? nil : [self.data copy] code:error ? @"cover_unavailable" : nil]; } }
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response
 newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest *))completionHandler
{
  BOOL valid = ++self.redirects <= 3 && NitomShareCoverURL(request.URL.absoluteString) != nil;
  completionHandler(valid ? request : nil);
  if (!valid) { [self finish:nil code:@"cover_unavailable"]; }
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
 completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))completionHandler
{
  completionHandler([challenge.protectionSpace.authenticationMethod isEqual:NSURLAuthenticationMethodServerTrust] ?
    NSURLSessionAuthChallengePerformDefaultHandling : NSURLSessionAuthChallengeCancelAuthenticationChallenge, nil);
}
@end

@interface NitomShareOperation : NSObject
@property(nonatomic, copy) NSString *requestId;
@property(nonatomic) NSUInteger epoch;
@property(atomic) BOOL cancelled;
@property(nonatomic, copy) RCTPromiseResolveBlock resolve;
@property(nonatomic, copy) RCTPromiseRejectBlock reject;
@property(nonatomic, strong) NitomShareImageLoad *download;
@end
@implementation NitomShareOperation
@end

static UIFont *NitomShareFont(NSString *name, CGFloat size)
{ return [UIFont fontWithName:name size:size] ?: [UIFont systemFontOfSize:size weight:UIFontWeightBold]; }
static UIImage *NitomShareDecodedImage(NSData *data)
{
  if (!data.length || data.length > NitomShareMaximumImageBytes) { return nil; }
  CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
  if (!source) { return nil; }
  NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
  double width = [properties[(__bridge NSString *)kCGImagePropertyPixelWidth] doubleValue], height = [properties[(__bridge NSString *)kCGImagePropertyPixelHeight] doubleValue];
  if (!isfinite(width) || !isfinite(height) || width < 1 || height < 1 || width * height > 40000000) { CFRelease(source); return nil; }
  CGImageRef image = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)@{
    (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
    (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @2160,
    (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES});
  CFRelease(source);
  UIImage *result = image ? [UIImage imageWithCGImage:image] : nil;
  if (image) { CGImageRelease(image); } return result;
}
static void NitomShareAspectFill(UIImage *image, CGRect bounds)
{
  if (!image || image.size.width <= 0 || image.size.height <= 0) { return; }
  CGFloat ratio = MAX(bounds.size.width / image.size.width, bounds.size.height / image.size.height);
  CGSize size = CGSizeMake(image.size.width * ratio, image.size.height * ratio);
  CGContextRef context = UIGraphicsGetCurrentContext(); CGContextSaveGState(context); CGContextClipToRect(context, bounds);
  [image drawInRect:CGRectMake(CGRectGetMidX(bounds) - size.width / 2, CGRectGetMidY(bounds) - size.height / 2, size.width, size.height)];
  CGContextRestoreGState(context);
}
static NSArray<NSString *> *NitomShareWrapped(NSString *text, UIFont *font, CGFloat width)
{
  NSMutableArray<NSString *> *lines = [NSMutableArray new]; NSMutableString *line = [NSMutableString new];
  [text enumerateSubstringsInRange:NSMakeRange(0, text.length) options:NSStringEnumerationByComposedCharacterSequences
    usingBlock:^(NSString *substring, NSRange range, NSRange enclosingRange, BOOL *stop) {
      NSString *candidate = [line stringByAppendingString:substring];
      if ([substring isEqual:@"\n"] || ([candidate sizeWithAttributes:@{NSFontAttributeName: font}].width > width && line.length)) {
        [lines addObject:[line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]]; [line setString:@""];
      }
      if (![substring isEqual:@"\n"]) { [line appendString:substring]; }
    }];
  if (line.length) { [lines addObject:[line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]]; }
  return lines;
}
static void NitomShareTwinNote(CGContextRef context)
{
  CGContextFillRect(context, CGRectMake(30, 18, 10, 79));
  CGContextSaveGState(context); CGContextTranslateCTM(context, 27.87, 97); CGContextRotateCTM(context, -24 * M_PI / 180);
  CGContextFillEllipseInRect(context, CGRectMake(-12.6, -9.4, 25.2, 18.8)); CGContextRestoreGState(context);
  CGMutablePathRef flag = CGPathCreateMutable(); CGPathMoveToPoint(flag, NULL, 30, 18);
  CGFloat length = hypot(50, 82), nx = 82 / length, ny = -50 / length;
  CGPathAddQuadCurveToPoint(flag, NULL, 47.5 + nx * 5.5, 42.6 + ny * 5.5, 65, 67.2);
  CGPathAddQuadCurveToPoint(flag, NULL, 52.5 + nx * 3, 56.1 + ny * 3, 40, 45); CGPathAddLineToPoint(flag, NULL, 40, 18); CGPathCloseSubpath(flag);
  CGContextAddPath(context, flag); CGContextFillPath(context); CGPathRelease(flag);
}
static UIImage *NitomShareDraw(NSDictionary *input, UIImage *art)
{
  UIGraphicsImageRendererFormat *format = UIGraphicsImageRendererFormat.defaultFormat; format.scale = 1; format.opaque = YES;
  format.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
  UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(1080, 1920) format:format];
  return [renderer imageWithActions:^(UIGraphicsImageRendererContext *render) {
    CGContextRef context = render.CGContext; [UIColor.blackColor setFill]; UIRectFill(CGRectMake(0, 0, 1080, 1920));
    if ([input[@"style"] isEqual:@"monochrome"]) {
      CGContextSetFillColorWithColor(context, UIColor.whiteColor.CGColor); CGContextBeginPath(context);
      CGContextMoveToPoint(context, 0, 0); CGContextAddLineToPoint(context, 1080, 0); CGContextAddLineToPoint(context, 1080, 1576); CGContextClosePath(context); CGContextFillPath(context);
    } else { NitomShareAspectFill(art, CGRectMake(0, 0, 1080, 1576)); }
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB(); CGFloat colors[] = {0, 0, 0, 0, 0, 0, 0, 0.92, 0, 0, 0, 1}; CGFloat stops[] = {0, 0.82, 1};
    CGGradientRef gradient = CGGradientCreateWithColorComponents(space, colors, stops, 3);
    CGContextDrawLinearGradient(context, gradient, CGPointMake(0, 590), CGPointMake(0, 1576), 0); CGGradientRelease(gradient); CGColorSpaceRelease(space);
    NSString *words = [input[@"lyric"] length] ? input[@"lyric"] : input[@"title"];
    CGFloat fontSize = 96; UIFont *font = NitomShareFont(@"Inter-ExtraBold", fontSize);
    NSArray<NSString *> *lines = NitomShareWrapped(words, font, 908);
    while (lines.count > 8 && fontSize > 32) { fontSize -= 4; font = NitomShareFont(@"Inter-ExtraBold", fontSize); lines = NitomShareWrapped(words, font, 908); }
    CGFloat lineHeight = ceil(font.lineHeight) + 36, bottom = 1470;
    NSUInteger count = MIN(lines.count, 8); CGFloat y = bottom - count * (lineHeight + 12);
    CGContextSaveGState(context); CGContextTranslateCTM(context, 68, y); CGContextRotateCTM(context, -2 * M_PI / 180);
    for (NSUInteger i = 0; i < count; ++i) {
      NSString *line = lines[i]; if (i == 7 && lines.count > 8) { line = [line stringByAppendingString:@"…"]; }
      CGFloat width = MIN(944, ceil([line sizeWithAttributes:@{NSFontAttributeName: font}].width) + 48);
      UIBezierPath *box = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, i * (lineHeight + 12), width, lineHeight) cornerRadius:18];
      [UIColor.whiteColor setFill]; [box fill]; [UIColor.blackColor setStroke]; box.lineWidth = 1; [box stroke];
      [line drawInRect:CGRectMake(24, i * (lineHeight + 12) + 14, width - 48, lineHeight - 20)
        withAttributes:@{NSFontAttributeName: font, NSForegroundColorAttributeName: UIColor.blackColor}];
    }
    CGContextRestoreGState(context);
    [UIColor.blackColor setFill]; UIRectFill(CGRectMake(0, 1576, 1080, 344));
    CGContextSetStrokeColorWithColor(context, [UIColor colorWithWhite:1 alpha:0.2].CGColor); CGContextSetLineWidth(context, 1);
    CGContextMoveToPoint(context, 0, 1576); CGContextAddLineToPoint(context, 1080, 1576); CGContextStrokePath(context);
    CGContextSaveGState(context); CGContextTranslateCTM(context, 72, 1668); CGContextScaleCTM(context, 1.3, 1.3);
    CGContextSetFillColorWithColor(context, UIColor.whiteColor.CGColor); NitomShareTwinNote(context);
    CGContextTranslateCTM(context, 120, 118); CGContextRotateCTM(context, M_PI); NitomShareTwinNote(context); CGContextRestoreGState(context);
    NSMutableParagraphStyle *paragraph = [NSMutableParagraphStyle new]; paragraph.lineBreakMode = NSLineBreakByTruncatingTail;
    [input[@"title"] drawInRect:CGRectMake(268, 1652, 740, 100) withAttributes:@{NSFontAttributeName: NitomShareFont(@"Unbounded-Bold", 62), NSForegroundColorAttributeName: UIColor.whiteColor, NSParagraphStyleAttributeName: paragraph}];
    [input[@"artist"] drawInRect:CGRectMake(268, 1764, 740, 84) withAttributes:@{NSFontAttributeName: NitomShareFont(@"Inter-Medium", 62), NSForegroundColorAttributeName: [UIColor colorWithWhite:1 alpha:0.7], NSParagraphStyleAttributeName: paragraph}];
  }];
}
static UIViewController *NitomSharePresenter(void)
{
  UIWindow *window = nil;
  for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
    if (scene.activationState != UISceneActivationStateForegroundActive || ![scene isKindOfClass:UIWindowScene.class]) { continue; }
    for (UIWindow *candidate in ((UIWindowScene *)scene).windows) { if (candidate.isKeyWindow) { window = candidate; break; } }
    if (window) { break; }
  }
  UIViewController *controller = window.rootViewController;
  while (controller) {
    if (controller.presentedViewController && !controller.presentedViewController.isBeingDismissed) { controller = controller.presentedViewController; }
    else if ([controller isKindOfClass:UINavigationController.class]) { controller = ((UINavigationController *)controller).visibleViewController; }
    else if ([controller isKindOfClass:UITabBarController.class]) { controller = ((UITabBarController *)controller).selectedViewController; }
    else { break; }
  }
  return controller.view.window && !controller.isBeingDismissed && ![controller isKindOfClass:UIAlertController.class] ? controller : nil;
}

@interface NitomShare ()
- (void)clearUserImages:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject;
- (void)pruneMemory;
@end

@implementation NitomShare {
  NSUInteger _epoch;
  NSMutableDictionary<NSString *, NitomShareOperation *> *_operations;
  NSMutableDictionary<NSString *, NSDate *> *_retained;
  NSMutableSet<NSString *> *_fresh;
  dispatch_queue_t _work;
  NSObject *_filesLock;
  NSUInteger _cleanupCount;
  BOOL _invalidated;
  NSObject *_shareToken;
  RCTPromiseResolveBlock _shareResolve;
  __weak UIActivityViewController *_shareController;
}
RCT_EXPORT_MODULE(NitomShare)
+ (BOOL)requiresMainQueueSetup { return NO; }
- (instancetype)init
{
  if ((self = [super init])) { _operations = [NSMutableDictionary new]; _retained = [NSMutableDictionary new]; _fresh = [NSMutableSet new]; _filesLock = [NSObject new]; _work = dispatch_queue_create("app.nitom.mobile.share", DISPATCH_QUEUE_SERIAL); }
  return self;
}
- (void)pruneMemory
{
  @synchronized (_filesLock) {
    NSMutableSet<NSString *> *paths = [NSMutableSet new];
    for (NSURL *file in NitomShareFiles()) { [paths addObject:file.path]; }
    [_fresh intersectSet:paths];
    for (NSString *path in _retained.allKeys) {
      if (![paths containsObject:path] || [_retained[path] compare:NSDate.date] != NSOrderedDescending) { [_retained removeObjectForKey:path]; }
    }
  }
}
- (void)fail:(NitomShareOperation *)operation code:(NSString *)code
{
  if (_operations[operation.requestId] != operation) { return; }
  [_operations removeObjectForKey:operation.requestId]; operation.download = nil;
  operation.reject(code, @"Couldn’t prepare sharing. Try again.", nil);
}
- (void)render:(NSDictionary *)input image:(UIImage *)image operation:(NitomShareOperation *)operation
{
  dispatch_async(_work, ^{
    @autoreleasepool {
      if (operation.cancelled) { return; }
      NSString *code = nil; NSURL *file = nil;
      // Consult live leases while holding the same lock as chooser admission. A queued renderer
      // must never evict a preview that became shared after render was requested.
      @synchronized (self->_filesLock) {
        if (!NitomShareCreateCache() || !NitomSharePrune(self->_retained, self->_fresh)) { code = @"share_cache_full"; }
      }
      UIImage *story = code ? nil : NitomShareDraw(input, image);
      NSData *data = story ? UIImagePNGRepresentation(story) : nil;
      if (!code && (!data.length || data.length > NitomShareMaximumImageBytes)) { code = @"story_unavailable"; }
      if (!code && !operation.cancelled) {
        file = [NitomShareCacheURL() URLByAppendingPathComponent:[NSString stringWithFormat:@"story-%@.png", NSUUID.UUID.UUIDString]];
        // The URI is not published until the write finishes. A partial write still has an owned filename,
        // so logout/startup cleanup can remove it rather than leaving an opaque atomic-write temporary file.
        if (!NitomShareOwnedFile(file.absoluteString) || ![data writeToURL:file options:NSDataWritingFileProtectionComplete error:nil]) { NitomShareRemove(file); code = @"share_storage_failed"; }
        else { [file setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil]; }
      }
      dispatch_async(dispatch_get_main_queue(), ^{
        if (operation.cancelled || self->_epoch != operation.epoch || self->_operations[operation.requestId] != operation) {
          if (file) { dispatch_async(self->_work, ^{ NitomShareRemove(file); }); } return;
        }
        if (code) { [self fail:operation code:code]; return; }
        [self->_operations removeObjectForKey:operation.requestId]; operation.download = nil;
        @synchronized (self->_filesLock) { [self->_fresh addObject:file.path]; }
        operation.resolve(@{@"uri": file.absoluteString, @"width": @1080, @"height": @1920});
      });
    }
  });
}
- (void)prepareStory:(JS::NativeShare::NativeStoryInput &)input resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  NSDictionary *value = @{@"requestId": input.requestId() ?: @"", @"itemId": input.itemId() ?: @"", @"mediaVersion": @(input.mediaVersion()),
    @"generation": @(input.generation()), @"title": input.title() ?: @"", @"artist": input.artist() ?: @"", @"coverUrl": input.coverUrl() ?: @"",
    @"lyric": input.lyric() ?: @"", @"style": input.style() ?: @"", @"shareUrl": input.shareUrl() ?: @""};
  dispatch_async(dispatch_get_main_queue(), ^{
    if (self->_invalidated || self->_cleanupCount) { reject(@"share_cancelled", @"Sharing is being cleared.", nil); return; }
    [self pruneMemory];
    NSString *requestId = value[@"requestId"], *style = value[@"style"];
    double version = [value[@"mediaVersion"] doubleValue], generation = [value[@"generation"] doubleValue];
    if (!NitomShareMatches(requestId, @"^[A-Za-z0-9_-]{1,100}$") || !NitomShareMatches(value[@"itemId"], @"^trk_[0-9A-HJKMNP-TV-Z]{26}$") ||
        !NitomShareString(value[@"title"], 120, NO) || !NitomShareString(value[@"artist"], 100, NO) || !NitomShareString(value[@"lyric"], 300, YES) ||
        ![@[@"cover", @"frame", @"monochrome"] containsObject:style] || !NitomShareHTTPS(value[@"shareUrl"]) ||
        !isfinite(version) || version < 1 || version > 9007199254740991 || floor(version) != version ||
        !isfinite(generation) || generation < -1 || generation > 9007199254740991 || floor(generation) != generation) {
      reject(@"invalid_share_input", @"The share request is invalid.", nil); return;
    }
    if (self->_operations.count >= 3 || self->_operations[requestId]) { reject(@"share_busy", @"Sharing is busy. Try again.", nil); return; }
    NitomShareOperation *operation = [NitomShareOperation new]; operation.requestId = requestId; operation.epoch = self->_epoch; operation.resolve = resolve; operation.reject = reject;
    self->_operations[requestId] = operation;
    if ([style isEqual:@"frame"]) {
      UIImage *frame = [[NitomPlaybackEngine existing] shareFrameForItem:value[@"itemId"] mediaVersion:version generation:generation];
      if (!frame) { [self fail:operation code:@"frame_unavailable"]; return; }
      [self render:value image:frame operation:operation];
    } else if ([style isEqual:@"monochrome"]) { [self render:value image:nil operation:operation]; }
    else {
      NSURL *url = NitomShareCoverURL(value[@"coverUrl"]);
      if (!url) { [self fail:operation code:@"cover_unavailable"]; return; }
      operation.download = [NitomShareImageLoad new];
      [operation.download start:url completion:^(NSData *data, NSString *code) {
        if (operation.cancelled || self->_epoch != operation.epoch || self->_operations[requestId] != operation) { return; }
        if (code) { [self fail:operation code:code]; return; }
        dispatch_async(self->_work, ^{
          UIImage *image = operation.cancelled ? nil : NitomShareDecodedImage(data);
          dispatch_async(dispatch_get_main_queue(), ^{
            if (operation.cancelled || self->_epoch != operation.epoch || self->_operations[requestId] != operation) { return; }
            if (!image) { [self fail:operation code:@"cover_unavailable"]; return; }
            [self render:value image:image operation:operation];
          });
        });
      }];
    }
  });
}
- (void)shareContent:(NSString *)requestId message:(NSString *)message url:(NSString *)url imageUri:(NSString *)imageUri
 resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  dispatch_async(dispatch_get_main_queue(), ^{
    if (self->_invalidated || self->_cleanupCount) { reject(@"share_cancelled", @"Sharing is being cleared.", nil); return; }
    NSURL *link = NitomShareHTTPS(url), *image = imageUri.length ? NitomShareOwnedFile(imageUri) : nil;
    if (!NitomShareMatches(requestId, @"^[A-Za-z0-9_-]{1,100}$") || !NitomShareString(message, 4096, YES) || !link ||
        (imageUri.length && !image)) { reject(@"invalid_share_input", @"The share request is invalid.", nil); return; }
    UIViewController *presenter = NitomSharePresenter();
    if (self->_shareToken || !presenter || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) { reject(@"share_busy", @"Sharing is unavailable right now.", nil); return; }
    NSDate *previousLease = nil, *previousModification = nil;
    if (image) {
      @synchronized (self->_filesLock) {
        NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:image.path error:nil];
        NSUInteger length = [attributes[NSFileSize] unsignedIntegerValue];
        if (!NitomShareRegularFile(image) || !length || length > NitomShareMaximumImageBytes ||
            ![NSFileManager.defaultManager setAttributes:@{NSFileModificationDate: NSDate.date} ofItemAtPath:image.path error:nil]) {
          reject(@"invalid_share_input", @"The share image is unavailable.", nil); return;
        }
        previousModification = attributes[NSFileModificationDate]; previousLease = self->_retained[image.path];
        // Persist the latest receiver lease across process restarts, while live pruning reads the
        // same lease under this lock. Creation time cannot represent a later share request.
        self->_retained[image.path] = [NSDate dateWithTimeIntervalSinceNow:NitomShareRetention];
      }
    }
    NSObject *token = [NSObject new]; self->_shareToken = token; self->_shareResolve = resolve;
    NSMutableArray *items = [NSMutableArray new]; if (image) { [items addObject:image]; }
    if (message.length) { [items addObject:message]; } [items addObject:link];
    UIActivityViewController *controller = [[UIActivityViewController alloc] initWithActivityItems:items applicationActivities:nil];
    self->_shareController = controller;
    controller.popoverPresentationController.sourceView = presenter.view;
    controller.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(presenter.view.bounds), CGRectGetMaxY(presenter.view.bounds), 1, 1);
    controller.popoverPresentationController.permittedArrowDirections = 0;
    __weak NitomShare *weakSelf = self;
    controller.completionWithItemsHandler = ^(UIActivityType activityType, BOOL completed, NSArray *returnedItems, NSError *error) {
      dispatch_async(dispatch_get_main_queue(), ^{
        NitomShare *module = weakSelf; if (!module || module->_shareToken != token) { return; }
        RCTPromiseResolveBlock finish = module->_shareResolve; module->_shareToken = nil; module->_shareResolve = nil; module->_shareController = nil;
        if (image && !completed && !error) {
          @synchronized (module->_filesLock) {
            if (previousLease) { module->_retained[image.path] = previousLease; } else { [module->_retained removeObjectForKey:image.path]; }
            if (previousModification) { [NSFileManager.defaultManager setAttributes:@{NSFileModificationDate: previousModification} ofItemAtPath:image.path error:nil]; }
          }
        }
        // OS completion/selection only: never claim delivery to a recipient or upload to another service.
        finish(@{@"outcome": error ? @"unknown" : completed ? @"selected" : @"dismissed"});
      });
    };
    [presenter presentViewController:controller animated:YES completion:nil];
    dispatch_async(dispatch_get_main_queue(), ^{
      if (self->_shareToken == token && !controller.presentingViewController && presenter.presentedViewController != controller) {
        self->_shareToken = nil; self->_shareResolve = nil; self->_shareController = nil;
        if (image) {
          @synchronized (self->_filesLock) {
            if (previousLease) { self->_retained[image.path] = previousLease; } else { [self->_retained removeObjectForKey:image.path]; }
            if (previousModification) { [NSFileManager.defaultManager setAttributes:@{NSFileModificationDate: previousModification} ofItemAtPath:image.path error:nil]; }
          }
        }
        resolve(@{@"outcome": @"unknown"});
      }
    });
  });
}
- (void)copyLink:(NSString *)url resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  dispatch_async(dispatch_get_main_queue(), ^{
    if (self->_invalidated || self->_cleanupCount) { reject(@"share_cancelled", @"Sharing is being cleared.", nil); return; }
    if (!NitomShareHTTPS(url)) { reject(@"invalid_share_input", @"The link is invalid.", nil); return; }
    UIPasteboard.generalPasteboard.string = url; resolve(nil);
  });
}
- (void)discardStory:(NSString *)uri resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  dispatch_async(dispatch_get_main_queue(), ^{
    if (self->_invalidated || self->_cleanupCount) { reject(@"share_cancelled", @"Sharing is being cleared.", nil); return; }
    NSURL *url = NitomShareOwnedFile(uri);
    if (!url) { reject(@"invalid_share_input", @"The share image is invalid.", nil); return; }
    dispatch_async(self->_work, ^{
      BOOL success = YES;
      @synchronized (self->_filesLock) {
        // A chooser may have retained the preview while discard was waiting in the work queue.
        NSDate *modified = [NSFileManager.defaultManager attributesOfItemAtPath:url.path error:nil][NSFileModificationDate];
        BOOL persistedLease = ![self->_fresh containsObject:url.path] && modified && [NSDate.date timeIntervalSinceDate:modified] < NitomShareRetention;
        if ([self->_retained[url.path] compare:NSDate.date] != NSOrderedDescending && !persistedLease) {
          success = NitomShareRemove(url);
          if (success) { [self->_fresh removeObject:url.path]; [self->_retained removeObjectForKey:url.path]; }
        }
      }
      dispatch_async(dispatch_get_main_queue(), ^{
        if (success) { resolve(nil); } else { reject(@"share_cleanup_failed", @"The generated image could not be removed.", nil); }
      });
    });
  });
}
- (void)clear:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  dispatch_async(dispatch_get_main_queue(), ^{ [self clearUserImages:resolve reject:reject]; });
}
- (void)clearUserImages:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  ++_epoch; ++_cleanupCount;
  for (NitomShareOperation *operation in _operations.allValues) {
    operation.cancelled = YES; [operation.download cancel]; operation.reject(@"share_cancelled", @"Sharing was cancelled.", nil);
  }
  [_operations removeAllObjects];
  @synchronized (_filesLock) { [_fresh removeAllObjects]; [_retained removeAllObjects]; }
  RCTPromiseResolveBlock finish = _shareResolve; _shareResolve = nil; _shareToken = nil;
  UIActivityViewController *controller = _shareController; _shareController = nil;
  if (controller.presentingViewController) { [controller dismissViewControllerAnimated:NO completion:nil]; }
  if (finish) { finish(@{@"outcome": @"unknown"}); }
  dispatch_async(_work, ^{
    BOOL success;
    @synchronized (self->_filesLock) { success = NitomShareClearCache(); }
    dispatch_async(dispatch_get_main_queue(), ^{
      --self->_cleanupCount;
      if (!success && reject) { reject(@"share_cleanup_failed", @"The generated images could not all be removed.", nil); }
      else if (resolve) { resolve(nil); }
    });
  });
}
- (void)invalidate { dispatch_async(dispatch_get_main_queue(), ^{ self->_invalidated = YES; [self clearUserImages:nil reject:nil]; }); }
- (std::shared_ptr<facebook::react::TurboModule>)getTurboModule:(const facebook::react::ObjCTurboModule::InitParams &)params
{ return std::make_shared<facebook::react::NativeShareSpecJSI>(params); }
@end
