#import "NitomUploadFiles.h"
#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>
#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <atomic>
#import <fcntl.h>
#import <sys/stat.h>
#import <string.h>
#import <unistd.h>

static const uint64_t NUCacheLimit = 3ULL * 1024 * 1024 * 1024;
static const NSUInteger NUMaximumFiles = 16;
static BOOL NUMatches(NSString *s, NSString *pattern) {
  if (![s isKindOfClass:NSString.class]) return NO;
  NSRange range=[s rangeOfString:pattern options:NSRegularExpressionSearch];
  return range.location==0 && range.length==s.length;
}
static BOOL NUApplicationETag(NSString *value, NSString *application, NSString *attempt) {
  if (value.length>128 || !NUMatches(value,@"^\"apl_[0-9A-HJKMNP-TV-Z]{26}\\.[1-9][0-9]{0,15}\\.[1-9][0-9]{0,15}\"$")) return NO;
  NSArray<NSString *> *parts=[value componentsSeparatedByString:@"."];
  NSString *actualId=[parts[0] substringFromIndex:1], *actualAttempt=parts[1];
  NSString *revision=[parts[2] substringToIndex:parts[2].length-1];
  return actualAttempt.longLongValue<=9007199254740991LL && revision.longLongValue<=9007199254740991LL &&
    (!application || [actualId isEqual:application]) && (!attempt || [actualAttempt isEqual:attempt]);
}
static BOOL NUArtistETag(NSString *value, NSString *artist) {
  if (!NUMatches(value,@"^\"artist:art_[0-9A-HJKMNP-TV-Z]{26}:v[1-9][0-9]{0,15}\"$")) return NO;
  NSArray<NSString *> *parts=[value componentsSeparatedByString:@":"];
  NSString *version=[parts[2] substringWithRange:NSMakeRange(1,parts[2].length-2)];
  return [parts[1] isEqual:artist] && version.longLongValue<=9007199254740991LL;
}
static BOOL NUHandle(NSString *s) { return NUMatches(s, @"^uf-[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$"); }
static BOOL NUKyc(NSString *role) { return [role isEqual:@"kyc_id"] || [role isEqual:@"kyc_selfie"]; }
static BOOL NUImage(NSString *role) { return NUKyc(role) || [role isEqual:@"cover_image"] || [role isEqual:@"profile_banner"]; }
static uint64_t NULimit(NSString *role) {
  if ([role isEqual:@"music_video"]) return 2ULL * 1024 * 1024 * 1024;
  if ([role isEqual:@"audio"] || [role isEqual:@"reel_video"]) return 300ULL * 1024 * 1024;
  if ([role isEqual:@"cover_video"]) return 50ULL * 1024 * 1024;
  if ([role isEqual:@"cover_image"] || [role isEqual:@"profile_banner"]) return 20ULL * 1024 * 1024;
  return NUKyc(role) ? 10ULL * 1024 * 1024 : 0;
}
// Cloud ffprobe is authoritative. A supported container need not have a specific UTType or local decoder.
static NSString *NUMediaMIME(NSURL *file, NSString *role) {
  int input=open(file.fileSystemRepresentation,O_RDONLY|O_NOFOLLOW);
  if (input<0) return nil;
  uint8_t bytes[65536]; ssize_t count=read(input,bytes,sizeof(bytes)); close(input);
  if (count<12) return nil;
  BOOL audio=[role isEqual:@"audio"];
  if (audio) {
    if (!memcmp(bytes,"RIFF",4) && !memcmp(bytes+8,"WAVE",4)) return @"audio/wav";
    if (!memcmp(bytes,"FORM",4) && (!memcmp(bytes+8,"AIFF",4) || !memcmp(bytes+8,"AIFC",4))) return @"audio/aiff";
    if (!memcmp(bytes,"fLaC",4)) return @"audio/flac";
    if (!memcmp(bytes,"ID3",3) || (bytes[0]==255 && (bytes[1]&224)==224)) return @"audio/mpeg";
  }
  if (!memcmp(bytes+4,"ftyp",4)) {
    uint32_t size=((uint32_t)bytes[0]<<24)|((uint32_t)bytes[1]<<16)|((uint32_t)bytes[2]<<8)|bytes[3];
    if (size<16 || size>(uint32_t)count || size>sizeof(bytes) || size%4) return nil;
    BOOL mp4=NO, m4a=NO, quicktime=NO;
    for (uint32_t offset=8; offset+4<=size; offset+=4) {
      if (offset==12) continue;
      const uint8_t *brand=bytes+offset;
      if (!memcmp(brand,"qt  ",4)) quicktime=YES;
      if (!memcmp(brand,"isom",4) || !memcmp(brand,"mp41",4) || !memcmp(brand,"mp42",4)) mp4=YES,m4a=YES;
      if (!memcmp(brand,"iso2",4) || !memcmp(brand,"avc1",4)) mp4=YES;
      if (!memcmp(brand,"M4A ",4) || !memcmp(brand,"M4B ",4)) m4a=YES;
    }
    return audio ? (m4a ? @"audio/mp4" : nil) : (quicktime ? @"video/quicktime" : mp4 ? @"video/mp4" : nil);
  }
  if ([role isEqual:@"music_video"] && bytes[0]==26 && bytes[1]==69 && bytes[2]==223 && bytes[3]==163) return @"video/x-matroska";
  return nil;
}
static NSURL *NUDirectory(void) {
  NSURL *support = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject.URLByResolvingSymlinksInPath;
  return [support URLByAppendingPathComponent:@"NitomUploadFiles" isDirectory:YES];
}
static BOOL NUSafeDirectory(void) {
  NSURL *root = NUDirectory();
  if (![root.URLByStandardizingPath.path isEqual:root.URLByResolvingSymlinksInPath.path]) return NO;
  NSDictionary *a = [NSFileManager.defaultManager attributesOfItemAtPath:root.path error:nil];
  if (a && ![a[NSFileType] isEqual:NSFileTypeDirectory]) return NO;
  if (!a && ![NSFileManager.defaultManager createDirectoryAtURL:root withIntermediateDirectories:YES attributes:@{NSFileProtectionKey:NSFileProtectionCompleteUntilFirstUserAuthentication} error:nil]) return NO;
  return [root setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
}
static NSURL *NUFile(NSString *handle, NSString *extension) {
  return NUHandle(handle) ? [NUDirectory() URLByAppendingPathComponent:[handle stringByAppendingPathExtension:extension]] : nil;
}
static BOOL NURegular(NSURL *url) {
  if (!url || ![url.URLByStandardizingPath.path isEqual:url.URLByResolvingSymlinksInPath.path]) return NO;
  NSDictionary *a = [NSFileManager.defaultManager attributesOfItemAtPath:url.path error:nil];
  return [a[NSFileType] isEqual:NSFileTypeRegular];
}
static BOOL NUDelete(NSString *handle) {
  if (!NUHandle(handle) || !NUSafeDirectory()) return NO;
  BOOL ok = YES;
  for (NSString *extension in @[@"bin", @"json", @"jpg", @"part"]) {
    NSURL *file = NUFile(handle, extension);
    NSDictionary *a = [NSFileManager.defaultManager attributesOfItemAtPath:file.path error:nil];
    if (a && (![a[NSFileType] isEqual:NSFileTypeRegular] || ![NSFileManager.defaultManager removeItemAtURL:file error:nil])) ok = NO;
  }
  return ok;
}
static NSURL *NUClearMarker(void) { return [NUDirectory().URLByDeletingLastPathComponent URLByAppendingPathComponent:@"NitomUploadCleanup"]; }
static BOOL NUPurge(void) {
  if (!NUSafeDirectory()) return NO;
  NSArray<NSURL *> *files=[NSFileManager.defaultManager contentsOfDirectoryAtURL:NUDirectory() includingPropertiesForKeys:nil options:0 error:nil];
  if (!files) return NO;
  BOOL ok=YES;
  for (NSURL *file in files) {
    NSString *handle=file.lastPathComponent.stringByDeletingPathExtension;
    if (!NUHandle(handle) || ![@[@"bin",@"json",@"jpg",@"part"] containsObject:file.pathExtension] || !NUDelete(handle)) ok=NO;
  }
  if (ok && [NSFileManager.defaultManager fileExistsAtPath:NUClearMarker().path])
    ok=[NSFileManager.defaultManager removeItemAtURL:NUClearMarker() error:nil];
  return ok;
}
static NSDictionary *NUCancelled(void) {
  return @{ @"status":@"cancelled", @"handle":@"", @"name":@"", @"contentType":@"", @"sizeBytes":@0,
    @"width":@0, @"height":@0, @"durationMs":@0, @"previewUri":@"" };
}
static UIViewController *NUPresenter(void) {
  if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return nil;
  for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
    if (![scene isKindOfClass:UIWindowScene.class] || scene.activationState != UISceneActivationStateForegroundActive) continue;
    for (UIWindow *window in ((UIWindowScene *)scene).windows) if (window.isKeyWindow) {
      UIViewController *vc = window.rootViewController;
      while (vc.presentedViewController) vc = vc.presentedViewController;
      return vc.view.window ? vc : nil;
    }
  }
  return nil;
}

@interface NUSelection : NSObject { @public std::atomic_bool cancelled; }
@property(nonatomic) uint64_t epoch;
@property(nonatomic, copy) NSString *requestId;
@property(nonatomic, copy) NSString *role;
@property(nonatomic, copy) NSString *owner;
@property(nonatomic, strong) UIViewController *controller;
@property(nonatomic, copy) RCTPromiseResolveBlock resolve;
@property(nonatomic, copy) RCTPromiseRejectBlock reject;
@end
@implementation NUSelection
- (instancetype)init { if ((self = [super init])) cancelled = false; return self; }
@end
@interface NUTransfer : NSObject { @public std::atomic_bool cancelled; }
@property(nonatomic) uint64_t epoch;
@property(nonatomic, copy) NSString *requestId;
@property(nonatomic, copy) NSString *handle;
@property(nonatomic) NSInteger part;
@property(nonatomic) int64_t total;
@property(nonatomic) NSInteger status;
@property(nonatomic) BOOL kyc;
@property(nonatomic) BOOL photo;
@property(nonatomic) BOOL overflow;
@property(nonatomic) NSUInteger responseBytes;
@property(nonatomic, copy) NSString *etag;
@property(nonatomic, copy) NSString *applicationId;
@property(nonatomic, copy) NSString *applicationAttempt;
@property(nonatomic, copy) NSString *artistId;
@property(nonatomic, strong) NSMutableData *body;
@property(nonatomic, strong) NSURLSessionUploadTask *task;
@property(nonatomic, copy) RCTPromiseResolveBlock resolve;
@property(nonatomic, copy) RCTPromiseRejectBlock reject;
@end
@implementation NUTransfer
- (instancetype)init { if ((self = [super init])) cancelled=false; return self; }
@end

@interface NitomUploadFiles () <UIDocumentPickerDelegate,UINavigationControllerDelegate,UIImagePickerControllerDelegate,NSURLSessionDataDelegate,NSURLSessionTaskDelegate>
- (void)cancelCurrent:(NSString *)code;
- (BOOL)prune;
- (void)importURL:(NSURL *)url selection:(NUSelection *)selection;
- (void)finishSelection:(NUSelection *)selection value:(NSDictionary *)value code:(NSString *)code;
- (void)beginSelection:(NSString *)requestId role:(NSString *)role camera:(BOOL)camera resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject;
- (void)presentCamera:(NUSelection *)selection attempts:(NSUInteger)attempts;
- (NSDictionary *)prepareImage:(UIImage *)image handle:(NSString *)handle selection:(NUSelection *)selection;
- (void)commitSelection:(NUSelection *)selection handle:(NSString *)handle prepared:(NSDictionary *)prepared name:(NSString *)name contentType:(NSString *)contentType duration:(double)duration;
- (NSURL *)partURL:(NSString *)raw part:(NSInteger)part;
- (void)startTransfer:(NSString *)requestId handle:(NSString *)handle target:(NSURL *)target part:(NSInteger)part partSize:(NSUInteger)partSize token:(NSString *)token headers:(NSDictionary *)headers resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject;
@end
@implementation NitomUploadFiles {
  dispatch_queue_t _queue, _io;
  std::atomic<uint64_t> _epoch;
  std::atomic_bool _blocked, _invalidated;
  std::atomic_uint _clearCount;
  std::atomic_bool _cleanupFailed;
  NSString *_owner, *_binding;
  BOOL _firstBinding;
  NSMutableDictionary<NSString *, NSDictionary *> *_records;
  NSMutableDictionary<NSNumber *, NUTransfer *> *_tasks;
  NSMutableDictionary<NSString *, NUTransfer *> *_preparing;
  NSMutableDictionary<NSString *, NSDictionary *> *_history;
  NSMutableArray<NSString *> *_historyOrder;
  NUSelection *_selection;
  NSURLSession *_session;
}
RCT_EXPORT_MODULE(NitomUploadFiles)
+ (BOOL)requiresMainQueueSetup { return NO; }
- (instancetype)init {
  if ((self = [super init])) {
    _queue = dispatch_queue_create("app.nitom.mobile.upload-state", DISPATCH_QUEUE_SERIAL);
    _io = dispatch_queue_create("app.nitom.mobile.upload-files", DISPATCH_QUEUE_SERIAL);
    _epoch = 1; _blocked = false; _invalidated = false; _clearCount=0; _cleanupFailed=false; _firstBinding=YES;
    _records = [NSMutableDictionary new]; _tasks = [NSMutableDictionary new]; _preparing = [NSMutableDictionary new];
    _history = [NSMutableDictionary new]; _historyOrder = [NSMutableArray new];
    NSURLSessionConfiguration *configuration = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    configuration.URLCache = nil; configuration.HTTPCookieStorage = nil; configuration.URLCredentialStorage = nil;
    configuration.HTTPShouldSetCookies = NO;
    configuration.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    configuration.timeoutIntervalForRequest = 60; configuration.timeoutIntervalForResource = 180;
    configuration.HTTPMaximumConnectionsPerHost = 2;
    NSOperationQueue *delegate = [NSOperationQueue new]; delegate.maxConcurrentOperationCount = 1; delegate.underlyingQueue = _queue;
    _session = [NSURLSession sessionWithConfiguration:configuration delegate:self delegateQueue:delegate];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(background:) name:UIApplicationDidEnterBackgroundNotification object:nil];
  }
  return self;
}
- (void)background:(NSNotification *)notification { ++_epoch; dispatch_async(_queue, ^{ [self cancelCurrent:@"upload_paused"]; }); }
- (void)cancelCurrent:(NSString *)code {
  NUSelection *selection = _selection; _selection = nil;
  if (selection) {
    selection->cancelled = true;
    dispatch_async(dispatch_get_main_queue(), ^{ [selection.controller dismissViewControllerAnimated:NO completion:nil]; });
    selection.reject(code, @"The file operation was cancelled.", nil);
  }
  for (NUTransfer *operation in _tasks.allValues) {
    operation->cancelled=true; [operation.task cancel]; operation.reject(code, @"The upload was paused or cancelled.", nil);
  }
  for (NUTransfer *operation in _preparing.allValues) { operation->cancelled=true; operation.reject(code,@"The upload was paused or cancelled.",nil); }
  [_preparing removeAllObjects];
  [_tasks removeAllObjects]; [_history removeAllObjects]; [_historyOrder removeAllObjects];
}
- (BOOL)prune {
  if (!NUSafeDirectory()) return NO;
  // A logout interrupted by process death must finish its wipe before even the same account can bind again.
  if ([NSFileManager.defaultManager fileExistsAtPath:NUClearMarker().path] && !NUPurge()) return NO;
  NSArray<NSURL *> *files = [NSFileManager.defaultManager contentsOfDirectoryAtURL:NUDirectory() includingPropertiesForKeys:nil options:0 error:nil];
  if (!files || files.count > NUMaximumFiles * 4 + 4) return NO;
  NSTimeInterval now = NSDate.date.timeIntervalSince1970;
  uint64_t total = 0; NSMutableDictionary *records = [NSMutableDictionary new];
  for (NSURL *file in files) {
    NSString *handle = file.lastPathComponent.stringByDeletingPathExtension;
    if (!NUHandle(handle) || !NURegular(file) || ![@[@"bin",@"json",@"jpg",@"part"] containsObject:file.pathExtension]) return NO;
    if (![file.pathExtension isEqual:@"json"]) continue;
    if ([[NSFileManager.defaultManager attributesOfItemAtPath:file.path error:nil][NSFileSize] unsignedLongLongValue]>4096) return NO;
    NSData *bytes = [NSData dataWithContentsOfURL:file options:0 error:nil];
    if (!bytes || bytes.length > 4096) return NO;
    NSDictionary *entry = [NSJSONSerialization JSONObjectWithData:bytes options:0 error:nil];
    if (![entry isKindOfClass:NSDictionary.class] || ![entry[@"owner"] isKindOfClass:NSString.class] ||
        ![entry[@"role"] isKindOfClass:NSString.class] || !NULimit(entry[@"role"]) ||
        ![entry[@"createdAt"] isKindOfClass:NSNumber.class] || !isfinite([entry[@"createdAt"] doubleValue]) ||
        ![entry[@"sizeBytes"] isKindOfClass:NSNumber.class] || ![entry[@"name"] isKindOfClass:NSString.class] ||
        [entry[@"name"] length]>120 || ![entry[@"contentType"] isKindOfClass:NSString.class] || [entry[@"contentType"] length]>100 ||
        ![entry[@"width"] isKindOfClass:NSNumber.class] || ![entry[@"height"] isKindOfClass:NSNumber.class] ||
        ![entry[@"durationMs"] isKindOfClass:NSNumber.class]) return NO;
    BOOL kyc = NUKyc(entry[@"role"]);
    double age = now - [entry[@"createdAt"] doubleValue];
    NSURL *blob = NUFile(handle,@"bin");
    uint64_t size = [[NSFileManager.defaultManager attributesOfItemAtPath:blob.path error:nil][NSFileSize] unsignedLongLongValue];
    if (![entry[@"owner"] isEqual:_owner] || (kyc && _firstBinding) || age < 0 || age > (kyc ? 3600 : 48 * 3600) ||
        !NURegular(blob) || !size || size != [entry[@"sizeBytes"] unsignedLongLongValue]) {
      if (!NUDelete(handle)) return NO;
      continue;
    }
    total += size;
    records[handle] = entry;
  }
  // Incomplete imports are never resumed or exposed after process death.
  for (NSURL *file in files) {
    NSString *handle = file.lastPathComponent.stringByDeletingPathExtension;
    if (!records[handle] && [NSFileManager.defaultManager fileExistsAtPath:file.path] && !NUDelete(handle)) return NO;
  }
  if (total > NUCacheLimit || records.count > NUMaximumFiles) return NO;
  _records = records; _firstBinding=NO; return YES;
}
- (void)bindOwner:(NSString *)ownerId epoch:(NSString *)epoch resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
  dispatch_async(_queue, ^{
    if (self->_invalidated || self->_blocked || !NUMatches(ownerId,@"^usr_[0-9A-F]{2}[0-9A-HJKMNP-TV-Z]{26}$") || !NUMatches(epoch,@"^[A-Za-z0-9_-]{1,128}$")) {
      reject(@"upload_owner_invalid",@"The upload session is unavailable.",nil); return;
    }
    if ([self->_owner isEqual:ownerId] && [self->_binding isEqual:epoch]) { resolve(nil); return; }
    if (![self->_owner isEqual:ownerId] || ![self->_binding isEqual:epoch]) {
      ++self->_epoch; [self cancelCurrent:@"upload_cancelled"]; self->_owner = [ownerId copy]; self->_binding = [epoch copy];
    }
    // Serialize behind any cancelled import before scanning its files.
    self->_blocked = true;
    dispatch_async(self->_io, ^{ dispatch_async(self->_queue, ^{
      if (self->_clearCount>0 || ![self->_owner isEqual:ownerId] || ![self->_binding isEqual:epoch]) {
        reject(@"upload_cancelled",@"The upload owner changed.",nil); return;
      }
      BOOL ok = [self prune]; self->_blocked = !ok || self->_cleanupFailed;
      if (!self->_blocked) resolve(nil); else reject(@"upload_cleanup_failed",@"Previous upload files could not be cleared.",nil);
    }); });
  });
}
- (void)finishSelection:(NUSelection *)selection value:(NSDictionary *)value code:(NSString *)code {
  if (_selection != selection) return;
  _selection = nil;
  if (selection->cancelled || selection.epoch != _epoch || _invalidated || _blocked) code = @"upload_cancelled";
  if (code) selection.reject(code,@"Choose the file again before uploading.",nil); else selection.resolve(value);
}
- (void)choose:(NSString *)requestId role:(NSString *)role resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
  [self beginSelection:requestId role:role camera:NO resolve:resolve reject:reject];
}
- (void)captureImage:(NSString *)requestId role:(NSString *)role resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
  [self beginSelection:requestId role:role camera:YES resolve:resolve reject:reject];
}
- (void)beginSelection:(NSString *)requestId role:(NSString *)role camera:(BOOL)camera resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
  dispatch_async(_queue, ^{
    if (self->_invalidated || self->_blocked || !self->_owner || self->_selection || self->_tasks.count ||
        !NUMatches(requestId,@"^[A-Za-z0-9_-]{1,100}$") || !NULimit(role) || (camera && !NUImage(role)) ||
        self->_preparing.count) { reject(@"upload_unavailable",@"Finish the current file operation first.",nil); return; }
    if (![self prune]) { reject(@"upload_cleanup_failed",@"Previous staged files could not be cleared.",nil); return; }
    if (self->_records.count>=NUMaximumFiles) { reject(@"upload_storage_full",@"Remove a staged upload before selecting another file.",nil); return; }
    NUSelection *selection = [NUSelection new]; selection.epoch = self->_epoch.load(); selection.requestId = requestId;
    selection.role = role; selection.owner = self->_owner; selection.resolve = resolve; selection.reject = reject; self->_selection = selection;
    dispatch_async(dispatch_get_main_queue(), ^{
      UIViewController *presenter = NUPresenter();
      if (!presenter || selection.epoch != self->_epoch || selection->cancelled) {
        dispatch_async(self->_queue, ^{ [self finishSelection:selection value:nil code:@"upload_paused"]; }); return;
      }
      if (camera) {
        if (![UIImagePickerController isSourceTypeAvailable:UIImagePickerControllerSourceTypeCamera]) {
          dispatch_async(self->_queue, ^{ [self finishSelection:selection value:nil code:@"upload_camera_unavailable"]; }); return;
        }
        AVAuthorizationStatus authorization = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
        if (authorization == AVAuthorizationStatusNotDetermined) {
          [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL granted) {
            dispatch_async(dispatch_get_main_queue(), ^{
              if (granted) [self presentCamera:selection attempts:40];
              else dispatch_async(self->_queue, ^{ [self finishSelection:selection value:nil code:@"upload_camera_denied"]; });
            });
          }];
        } else if (authorization == AVAuthorizationStatusAuthorized) [self presentCamera:selection attempts:0];
        else dispatch_async(self->_queue, ^{ [self finishSelection:selection value:nil code:@"upload_camera_denied"]; });
      } else {
        NSArray<UTType *> *types = NUImage(role) ? @[UTTypeImage] : ([role isEqual:@"audio"] ? @[UTTypeAudio,UTTypeData] : @[UTTypeMovie,UTTypeVideo,UTTypeData]);
        UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types asCopy:NO];
        picker.allowsMultipleSelection = NO; picker.delegate = self; selection.controller = picker;
        [presenter presentViewController:picker animated:YES completion:nil];
      }
    });
  });
}
- (void)presentCamera:(NUSelection *)selection attempts:(NSUInteger)attempts {
  if (selection.epoch != _epoch || selection->cancelled || _invalidated) return;
  UIViewController *presenter = NUPresenter();
  if (!presenter && attempts) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,50 * NSEC_PER_MSEC),dispatch_get_main_queue(),^{ [self presentCamera:selection attempts:attempts-1]; }); return;
  }
  if (!presenter) { dispatch_async(_queue,^{ [self finishSelection:selection value:nil code:@"upload_camera_unavailable"]; }); return; }
  UIImagePickerController *picker = [UIImagePickerController new]; picker.sourceType = UIImagePickerControllerSourceTypeCamera;
  picker.mediaTypes = @[UTTypeImage.identifier]; picker.delegate = self; selection.controller = picker;
  [presenter presentViewController:picker animated:YES completion:nil];
}
- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
  dispatch_async(_queue,^{ if (self->_selection.controller == controller) [self finishSelection:self->_selection value:NUCancelled() code:nil]; });
}
- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
  dispatch_async(_queue,^{
    NUSelection *selection = self->_selection;
    if (!selection || selection.controller != controller) return;
    if (urls.count != 1 || !urls.firstObject.isFileURL) { [self finishSelection:selection value:nil code:@"upload_file_invalid"]; return; }
    [self importURL:urls.firstObject selection:selection];
  });
}
- (void)imagePickerControllerDidCancel:(UIImagePickerController *)controller {
  [controller dismissViewControllerAnimated:YES completion:^{
    dispatch_async(self->_queue,^{ if (self->_selection.controller == controller) [self finishSelection:self->_selection value:NUCancelled() code:nil]; });
  }];
}
- (void)imagePickerController:(UIImagePickerController *)controller didFinishPickingMediaWithInfo:(NSDictionary<UIImagePickerControllerInfoKey,id> *)info {
  UIImage *image = info[UIImagePickerControllerOriginalImage];
  [controller dismissViewControllerAnimated:YES completion:^{ dispatch_async(self->_queue,^{
    NUSelection *selection = self->_selection; if (!selection || selection.controller != controller) return;
    dispatch_async(self->_io,^{ @autoreleasepool {
      NSString *handle = [@"uf-" stringByAppendingString:NSUUID.UUID.UUIDString.lowercaseString];
      NSDictionary *prepared = [self prepareImage:image handle:handle selection:selection];
      dispatch_async(self->_queue,^{ [self commitSelection:selection handle:handle prepared:prepared name:@"" contentType:@"image/jpeg" duration:0]; });
    }});
  }); }];
}
- (NSDictionary *)prepareImage:(UIImage *)image handle:(NSString *)handle selection:(NUSelection *)selection {
  if (!image.CGImage || selection->cancelled || selection.epoch != _epoch || !NUSafeDirectory()) return nil;
  CGFloat width = CGImageGetWidth(image.CGImage), height = CGImageGetHeight(image.CGImage);
  if (width < 1 || height < 1 || width * height > 64000000) return nil;
  if (image.imageOrientation == UIImageOrientationLeft || image.imageOrientation == UIImageOrientationRight ||
      image.imageOrientation == UIImageOrientationLeftMirrored || image.imageOrientation == UIImageOrientationRightMirrored) { CGFloat swap=width; width=height; height=swap; }
  BOOL square = [selection.role isEqual:@"cover_image"];
  BOOL banner = [selection.role isEqual:@"profile_banner"];
  if (square && MIN(width,height) < 640) return nil;
  CGFloat cropWidth=banner ? floor(MIN(width,height*3)/3)*3 : square ? MIN(width,height) : width;
  CGFloat cropHeight=banner ? cropWidth/3 : square ? cropWidth : height;
  if (banner && (cropWidth<1080 || cropHeight<360)) return nil;
  CGFloat scale = MIN(1,(square || banner ? 1080 : 4096) / MAX(cropWidth,cropHeight));
  CGSize size=CGSizeMake(floor(cropWidth*scale),floor(cropHeight*scale));
  if (banner) size=CGSizeMake(floor(size.width/3)*3,floor(size.width/3));
  UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat]; format.scale=1; format.opaque=YES;
  UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
  UIImage *fresh = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
    [UIColor.whiteColor setFill]; UIRectFill(CGRectMake(0,0,size.width,size.height));
    [image drawInRect:CGRectMake((size.width-width*scale)/2,(size.height-height*scale)/2,width*scale,height*scale)];
  }];
  NSData *jpeg = UIImageJPEGRepresentation(fresh,0.88);
  NSUInteger limit = square || banner ? 20*1024*1024 : 10*1024*1024;
  if (!jpeg.length || jpeg.length > limit || selection->cancelled || selection.epoch != _epoch) return nil;
  if (![jpeg writeToURL:NUFile(handle,@"bin") options:NSDataWritingAtomic|NSDataWritingFileProtectionComplete error:nil]) { NUDelete(handle); return nil; }
  return @{ @"width":@(size.width), @"height":@(size.height), @"sizeBytes":@(jpeg.length) };
}
- (void)importURL:(NSURL *)source selection:(NUSelection *)selection {
  uint64_t cached = 0; for (NSDictionary *record in _records.allValues) cached += [record[@"sizeBytes"] unsignedLongLongValue];
  dispatch_async(_io,^{ @autoreleasepool {
    NSString *handle = [@"uf-" stringByAppendingString:NSUUID.UUID.UUIDString.lowercaseString];
    __block NSDictionary *prepared = nil; __block NSString *mime = nil; __block double duration = 0;
    BOOL scope = [source startAccessingSecurityScopedResource];
    NSFileCoordinator *coordinator = [[NSFileCoordinator alloc] initWithFilePresenter:nil];
    [coordinator coordinateReadingItemAtURL:source options:0 error:nil byAccessor:^(NSURL *url) {
      if (selection->cancelled || selection.epoch != self->_epoch || !url.isFileURL || !NUSafeDirectory()) return;
      int input = open(url.fileSystemRepresentation,O_RDONLY|O_NOFOLLOW); struct stat info = {};
      if (input < 0) return;
      if (fstat(input,&info) != 0 || !S_ISREG(info.st_mode) || info.st_size <= 0 || (uint64_t)info.st_size > NULimit(selection.role) || cached+(uint64_t)info.st_size > NUCacheLimit) { close(input); return; }
      NSURL *blob = NUFile(handle,@"bin"); int output = open(blob.fileSystemRepresentation,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0600);
      if (output < 0) { close(input); return; }
      uint8_t buffer[65536]; uint64_t copied=0; BOOL ok=YES;
      while (ok && copied<(uint64_t)info.st_size) {
        if (selection->cancelled || selection.epoch != self->_epoch) { ok=NO; break; }
        ssize_t count=read(input,buffer,MIN(sizeof(buffer),(uint64_t)info.st_size-copied));
        if (count<=0) { ok=NO; break; }
        ssize_t sent=0; while (sent<count) { ssize_t n=write(output,buffer+sent,count-sent); if (n<=0) { ok=NO; break; } sent+=n; }
        copied+=count;
      }
      struct stat finalInfo = {}; if (fstat(input,&finalInfo)!=0 || finalInfo.st_size!=info.st_size || finalInfo.st_mtimespec.tv_sec!=info.st_mtimespec.tv_sec || finalInfo.st_mtimespec.tv_nsec!=info.st_mtimespec.tv_nsec) ok=NO;
      close(input); if (fsync(output)!=0) ok=NO; close(output);
      if (!ok) { NUDelete(handle); return; }
      [NSFileManager.defaultManager setAttributes:@{NSFileProtectionKey:NSFileProtectionComplete} ofItemAtPath:blob.path error:nil];
      UTType *type = [UTType typeWithFilenameExtension:url.pathExtension]; mime=type.preferredMIMEType ?: @"application/octet-stream";
      if (NUImage(selection.role)) {
        CGImageSourceRef imageSource = CGImageSourceCreateWithURL((__bridge CFURLRef)blob,NULL);
        CGImageRef pixels = imageSource ? CGImageSourceCreateThumbnailAtIndex(imageSource,0,(__bridge CFDictionaryRef)@{
          (NSString *)kCGImageSourceCreateThumbnailFromImageAlways:@YES,(NSString *)kCGImageSourceCreateThumbnailWithTransform:@YES,(NSString *)kCGImageSourceThumbnailMaxPixelSize:@4096}) : nil;
        if (imageSource) CFRelease(imageSource);
        UIImage *image = pixels ? [UIImage imageWithCGImage:pixels] : nil; if (pixels) CGImageRelease(pixels);
        prepared = [self prepareImage:image handle:handle selection:selection]; mime=@"image/jpeg";
      } else {
        mime=NUMediaMIME(blob,selection.role);
        if (!mime) { NUDelete(handle); return; }
        AVURLAsset *asset=[AVURLAsset URLAssetWithURL:blob options:@{AVURLAssetPreferPreciseDurationAndTimingKey:@NO}];
        double seconds=CMTimeGetSeconds(asset.duration); duration=isfinite(seconds)&&seconds>0 ? round(seconds*1000) : 0;
        if ([selection.role isEqual:@"cover_video"] && (duration<3000 || duration>10000)) { NUDelete(handle); return; }
        prepared=@{@"sizeBytes":@(copied),@"width":@0,@"height":@0};
      }
    }];
    if (scope) [source stopAccessingSecurityScopedResource];
    dispatch_async(self->_queue,^{ [self commitSelection:selection handle:handle prepared:prepared name:source.lastPathComponent contentType:mime duration:duration]; });
  }});
}
- (void)commitSelection:(NUSelection *)selection handle:(NSString *)handle prepared:(NSDictionary *)prepared name:(NSString *)name contentType:(NSString *)contentType duration:(double)duration {
  if (!prepared || _selection!=selection || selection->cancelled || selection.epoch!=_epoch || _blocked || _invalidated) {
    dispatch_async(_io,^{ NUDelete(handle); }); [self finishSelection:selection value:nil code:@"upload_file_unavailable"]; return;
  }
  uint64_t total=[prepared[@"sizeBytes"] unsignedLongLongValue], kycTotal=NUKyc(selection.role) ? total : 0;
  for (NSDictionary *existing in _records.allValues) {
    uint64_t size=[existing[@"sizeBytes"] unsignedLongLongValue]; total+=size;
    if (NUKyc(existing[@"role"])) kycTotal+=size;
  }
  if (total>NUCacheLimit || kycTotal>40ULL*1024*1024 || _records.count>=NUMaximumFiles) {
    dispatch_async(_io,^{ NUDelete(handle); }); [self finishSelection:selection value:nil code:@"upload_storage_full"]; return;
  }
  if (NUKyc(selection.role)) name=[selection.role isEqual:@"kyc_selfie"] ? @"selfie.jpg" : @"identity.jpg";
  else if ([selection.role isEqual:@"cover_image"]) name=@"cover.jpg";
  else {
    name=[[name componentsSeparatedByCharactersInSet:NSCharacterSet.controlCharacterSet] componentsJoinedByString:@""];
    name=[[name stringByReplacingOccurrencesOfString:@"\\" withString:@""] stringByReplacingOccurrencesOfString:@"/" withString:@""];
    name=[name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (name.length>120) name=[name substringToIndex:120]; if (!name.length) name=@"media";
  }
  NSDictionary *entry=@{ @"owner":selection.owner,@"role":selection.role,@"name":name,@"contentType":contentType ?: @"application/octet-stream",
    @"createdAt":@(NSDate.date.timeIntervalSince1970),@"sizeBytes":prepared[@"sizeBytes"],@"width":prepared[@"width"],@"height":prepared[@"height"],@"durationMs":@(duration) };
  NSData *metadata=[NSJSONSerialization dataWithJSONObject:entry options:0 error:nil];
  if (!metadata || ![metadata writeToURL:NUFile(handle,@"json") options:NSDataWritingAtomic|NSDataWritingFileProtectionComplete error:nil]) {
    dispatch_async(_io,^{ NUDelete(handle); }); [self finishSelection:selection value:nil code:@"upload_storage_failed"]; return;
  }
  _records[handle]=entry;
  [self finishSelection:selection value:@{ @"status":@"selected",@"handle":handle,@"name":name,@"contentType":entry[@"contentType"],
    @"sizeBytes":entry[@"sizeBytes"],@"width":entry[@"width"],@"height":entry[@"height"],@"durationMs":entry[@"durationMs"],
    @"previewUri":NUImage(selection.role) ? NUFile(handle,@"bin").absoluteString : @"" } code:nil];
}
- (NSURL *)partURL:(NSString *)raw part:(NSInteger)part {
  if (![raw isKindOfClass:NSString.class] || raw.length>8192) return nil;
  NSURLComponents *url=[NSURLComponents componentsWithString:raw];
  if (![url.scheme.lowercaseString isEqual:@"https"] || url.user || url.password || url.fragment ||
      (url.port && url.port.integerValue!=443) ||
      !NUMatches(url.host.lowercaseString,@"^[a-f0-9]{32}(\\.(eu|fedramp))?\\.r2\\.cloudflarestorage\\.com$") ||
      !NUMatches(url.percentEncodedPath,@"^/[A-Za-z0-9][A-Za-z0-9.-]{1,62}/(song|mv|image|reel)/upl_[0-9A-HJKMNP-TV-Z]{26}/(audio|music_video|cover_image|cover_video|reel_video)/r[0-9]+$")) return nil;
  NSMutableDictionary *query=[NSMutableDictionary new];
  for (NSURLQueryItem *item in url.queryItems) { if (!item.name.length || !item.value.length || query[item.name]) return nil; query[item.name]=item.value; }
  if (![query[@"partNumber"] isEqual:[NSString stringWithFormat:@"%ld",(long)part]] || ![query[@"uploadId"] length] ||
      ![query[@"X-Amz-Algorithm"] isEqual:@"AWS4-HMAC-SHA256"] || !NUMatches(query[@"X-Amz-Signature"],@"^[a-fA-F0-9]{64}$") ||
      [query[@"X-Amz-Expires"] integerValue]<1 || [query[@"X-Amz-Expires"] integerValue]>3600) return nil;
  return url.URL;
}
- (void)putPart:(NSString *)requestId handle:(NSString *)handle partNumber:(double)part partSizeBytes:(double)partSize url:(NSString *)url expiresAtMs:(double)expires resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
  NSURL *target=(isfinite(part)&&part==floor(part)&&part>=1&&part<=10000) ? [self partURL:url part:(NSInteger)part] : nil;
  double now=NSDate.date.timeIntervalSince1970*1000;
  if (!target || !isfinite(partSize) || (partSize!=5242880 && partSize!=8388608) || !isfinite(expires) || expires<=now || expires>now+3660000) {
    reject(@"upload_part_invalid",@"Refresh the upload part before trying again.",nil); return;
  }
  [self startTransfer:requestId handle:handle target:target part:(NSInteger)part partSize:(NSUInteger)partSize token:nil headers:@{} resolve:resolve reject:reject];
}
- (void)putKycDocument:(NSString *)requestId handle:(NSString *)handle apiOrigin:(NSString *)apiOrigin side:(NSString *)side accessToken:(NSString *)token clientHeaders:(NSString *)clientHeaders resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
  NSData *encoded=[clientHeaders isKindOfClass:NSString.class] && clientHeaders.length<=4096 ? [clientHeaders dataUsingEncoding:NSUTF8StringEncoding] : nil;
  NSDictionary *input=encoded ? [NSJSONSerialization JSONObjectWithData:encoded options:0 error:nil] : nil;
  if (![input isKindOfClass:NSDictionary.class] || input.count>20) { reject(@"upload_document_invalid",@"The request metadata is invalid.",nil); return; }
  NSSet *allowed=[NSSet setWithArray:@[@"x-device-id",@"x-app-version",@"x-app-platform",@"accept-language",@"x-timezone",@"x-request-id",@"x-network-type",@"x-application-id",@"x-application-attempt",@"if-match"]];
  NSMutableDictionary *headers=[NSMutableDictionary new];
  for (NSString *key in input) {
    if (![key isKindOfClass:NSString.class]) { reject(@"upload_document_invalid",@"The request metadata is invalid.",nil); return; }
    NSString *lower=key.lowercaseString; if (![allowed containsObject:lower]) continue;
    NSString *value=input[key];
    if (![value isKindOfClass:NSString.class] || value.length>512 || !NUMatches(value,@"^[\\x20-\\x7e]*$") || headers[lower]) {
      reject(@"upload_document_invalid",@"The request metadata is invalid.",nil); return;
    }
    headers[lower]=value;
  }
  NSURLComponents *base=[NSURLComponents componentsWithString:apiOrigin];
  NSString *configured=[NSBundle.mainBundle objectForInfoDictionaryKey:@"NITOM_API_BASE_URL"];
  NSURLComponents *expected=[configured isKindOfClass:NSString.class] ? [NSURLComponents componentsWithString:configured] : nil;
  NSString *path=[base.path stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"/"]];
  NSString *expectedPath=[expected.path stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"/"]];
  if (![base.scheme.lowercaseString isEqual:@"https"] || ![expected.scheme.lowercaseString isEqual:@"https"] ||
      !base.host.length || ![base.host.lowercaseString isEqual:expected.host.lowercaseString] ||
      ![(base.port ?: @443) isEqual:(expected.port ?: @443)] || base.user || base.password || base.query || base.fragment ||
      ![path isEqual:expectedPath] || ![path isEqual:@"v1"] || ![@[@"id_front",@"id_back",@"selfie"] containsObject:side] ||
      !NUMatches(token,@"^[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+$") || token.length>4096) {
    reject(@"upload_document_invalid",@"The verification upload is unavailable.",nil); return;
  }
  NSString *application=headers[@"x-application-id"], *attempt=headers[@"x-application-attempt"];
  if (!application.length || !attempt.length || !NUApplicationETag(headers[@"if-match"],application,attempt)) {
    reject(@"upload_document_invalid",@"Reload the application before uploading this photo.",nil); return;
  }
  base.path=[NSString stringWithFormat:@"/v1/artist-application/documents/%@",side];
  if (!headers[@"x-app-version"] || !headers[@"x-device-id"]) { reject(@"upload_document_invalid",@"The request metadata is incomplete.",nil); return; }
  [self startTransfer:requestId handle:handle target:base.URL part:0 partSize:0 token:token headers:headers resolve:resolve reject:reject];
}
- (void)putArtistPhoto:(NSString *)requestId handle:(NSString *)handle apiOrigin:(NSString *)apiOrigin kind:(NSString *)kind accessToken:(NSString *)token clientHeaders:(NSString *)clientHeaders resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
  NSData *encoded=[clientHeaders isKindOfClass:NSString.class] && clientHeaders.length<=4096 ? [clientHeaders dataUsingEncoding:NSUTF8StringEncoding] : nil;
  NSDictionary *input=encoded ? [NSJSONSerialization JSONObjectWithData:encoded options:0 error:nil] : nil;
  NSSet *allowed=[NSSet setWithArray:@[@"x-device-id",@"x-app-version",@"x-app-platform",@"accept-language",@"x-timezone",@"x-request-id",@"x-network-type",@"x-artist-id",@"if-match",@"idempotency-key"]];
  if (![input isKindOfClass:NSDictionary.class] || input.count>allowed.count) { reject(@"upload_document_invalid",@"The photo request metadata is invalid.",nil); return; }
  NSMutableDictionary *headers=[NSMutableDictionary new];
  for (NSString *key in input) {
    if (![key isKindOfClass:NSString.class]) { reject(@"upload_document_invalid",@"The photo request metadata is invalid.",nil); return; }
    NSString *lower=key.lowercaseString, *value=input[key];
    if (![allowed containsObject:lower] || headers[lower] || ![value isKindOfClass:NSString.class] || !value.length || value.length>512 || !NUMatches(value,@"^[\\x20-\\x7e]+$")) {
      reject(@"upload_document_invalid",@"The photo request metadata is invalid.",nil); return;
    }
    headers[lower]=value;
  }
  NSURLComponents *base=[apiOrigin isKindOfClass:NSString.class] && apiOrigin.length<=2048 ? [NSURLComponents componentsWithString:apiOrigin] : nil;
  NSString *configured=[NSBundle.mainBundle objectForInfoDictionaryKey:@"NITOM_API_BASE_URL"];
  NSURLComponents *expected=[configured isKindOfClass:NSString.class] ? [NSURLComponents componentsWithString:configured] : nil;
  if (![base.scheme.lowercaseString isEqual:@"https"] || ![expected.scheme.lowercaseString isEqual:@"https"] ||
      !base.host.length || ![base.host.lowercaseString isEqual:expected.host.lowercaseString] ||
      ![(base.port ?: @443) isEqual:@443] || ![(base.port ?: @443) isEqual:(expected.port ?: @443)] ||
      base.user || base.password || base.query || base.fragment ||
      ![@[@"/v1",@"/v1/"] containsObject:base.percentEncodedPath] || ![@[@"/v1",@"/v1/"] containsObject:expected.percentEncodedPath] ||
      ![@[@"avatar",@"banner"] containsObject:kind] || !NUMatches(token,@"^[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+$") || token.length>16384 ||
      !NUArtistETag(headers[@"if-match"],headers[@"x-artist-id"]) || !NUMatches(headers[@"idempotency-key"],@"^[0-9A-HJKMNP-TV-Z]{26}$") ||
      ![headers[@"x-request-id"] isEqual:requestId] || !NUMatches(requestId,@"^req_[0-9A-HJKMNP-TV-Z]{26}$") ||
      !NUMatches(headers[@"x-device-id"],@"^dev_[0-9A-HJKMNP-TV-Z]{26}$") || ![headers[@"x-app-platform"] isEqual:@"ios"] || ![headers[@"x-app-version"] length]) {
    reject(@"upload_document_invalid",@"Reload the artist profile before uploading this photo.",nil); return;
  }
  base.path=[NSString stringWithFormat:@"/v1/studio/profile/%@",kind];
  [self startTransfer:requestId handle:handle target:base.URL part:0 partSize:0 token:token headers:headers resolve:resolve reject:reject];
}
- (void)startTransfer:(NSString *)requestId handle:(NSString *)handle target:(NSURL *)target part:(NSInteger)part partSize:(NSUInteger)partSize token:(NSString *)token headers:(NSDictionary *)headers resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
  dispatch_async(dispatch_get_main_queue(),^{
    if (UIApplication.sharedApplication.applicationState!=UIApplicationStateActive) { reject(@"upload_paused",@"Keep the app open to upload.",nil); return; }
    dispatch_async(self->_queue,^{
      NSDictionary *record=self->_records[handle];
      BOOL busy=NO; for (NUTransfer *existing in self->_tasks.allValues) if ([existing.requestId isEqual:requestId]) busy=YES;
      double age=NSDate.date.timeIntervalSince1970-[record[@"createdAt"] doubleValue];
      uint64_t size=[record[@"sizeBytes"] unsignedLongLongValue], offset=part ? (uint64_t)(part-1)*partSize : 0;
      BOOL api=token!=nil, photo=api && [target.path hasPrefix:@"/v1/studio/profile/"], kyc=api && !photo;
      if (self->_invalidated || self->_blocked || !self->_owner || !NUHandle(handle) || !record ||
          ![record[@"owner"] isEqual:self->_owner] || !NUMatches(requestId,@"^[A-Za-z0-9_-]{1,100}$") || busy || self->_preparing[requestId] ||
          self->_tasks.count+self->_preparing.count>=2 || self->_selection || offset>=size || age<0 || age>(kyc?3600:48*3600) ||
          kyc!=NUKyc(record[@"role"]) || (kyc && size>10485760)) {
        reject(@"upload_file_unavailable",@"The selected file is unavailable or an upload is already running.",nil); return;
      }
      NSString *photoRole=[target.lastPathComponent isEqual:@"avatar"] ? @"cover_image" : @"profile_banner";
      if (photo && (![record[@"role"] isEqual:photoRole] || ![record[@"contentType"] isEqual:@"image/jpeg"] || size>20*1024*1024)) {
        reject(@"upload_document_invalid",@"Choose the matching artist photo.",nil); return;
      }
      if (kyc && ([target.lastPathComponent isEqual:@"selfie"] != [record[@"role"] isEqual:@"kyc_selfie"])) {
        reject(@"upload_document_invalid",@"Choose the matching verification photo.",nil); return;
      }
      if (!api && ![target.URLByDeletingLastPathComponent.lastPathComponent isEqual:record[@"role"]]) {
        reject(@"upload_part_invalid",@"Choose the matching file for this upload part.",nil); return;
      }
      NUTransfer *operation=[NUTransfer new]; operation.epoch=self->_epoch.load(); operation.requestId=requestId;
      operation.handle=handle; operation.part=part; operation.kyc=kyc; operation.photo=photo; operation.total=part ? MIN((uint64_t)partSize,size-offset) : size;
      operation.resolve=resolve; operation.reject=reject; operation.body=[NSMutableData new];
      if (kyc) { operation.applicationId=headers[@"x-application-id"]; operation.applicationAttempt=headers[@"x-application-attempt"]; }
      if (photo) operation.artistId=headers[@"x-artist-id"];
      self->_preparing[requestId]=operation;
      [self->_history removeObjectForKey:requestId]; [self->_historyOrder removeObject:requestId];
      dispatch_async(self->_io,^{ @autoreleasepool {
        NSMutableData *bytes=nil; NSURL *file=NUFile(handle,@"bin");
        if (!operation->cancelled && operation.epoch==self->_epoch && NURegular(file)) {
          int input=open(file.fileSystemRepresentation,O_RDONLY|O_NOFOLLOW); struct stat info={};
          if (input>=0 && fstat(input,&info)==0 && S_ISREG(info.st_mode) && (uint64_t)info.st_size==size && lseek(input,(off_t)offset,SEEK_SET)>=0) {
            bytes=[NSMutableData dataWithLength:(NSUInteger)operation.total]; NSUInteger readBytes=0;
            while (readBytes<(NSUInteger)operation.total && !operation->cancelled && operation.epoch==self->_epoch) {
              ssize_t n=read(input,(uint8_t *)bytes.mutableBytes+readBytes,MIN((NSUInteger)65536,(NSUInteger)operation.total-readBytes));
              if (n<=0) break; readBytes+=n;
            }
            if (readBytes!=(NSUInteger)operation.total) bytes=nil;
          }
          if (input>=0) close(input);
        }
        dispatch_async(self->_queue,^{
          if (self->_preparing[requestId]!=operation) return;
          [self->_preparing removeObjectForKey:requestId];
          if (!bytes || operation->cancelled || operation.epoch!=self->_epoch || self->_blocked || self->_invalidated || self->_records[handle]!=record) {
            reject(@"upload_cancelled",@"The file operation changed before upload.",nil); return;
          }
          NSMutableURLRequest *request=[NSMutableURLRequest requestWithURL:target cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:60];
          request.HTTPMethod=@"PUT"; [request setValue:@"no-store" forHTTPHeaderField:@"Cache-Control"];
          [request setValue:@"application/octet-stream" forHTTPHeaderField:@"Content-Type"];
          if (api) {
            for (NSString *key in headers) [request setValue:headers[key] forHTTPHeaderField:key];
            [request setValue:requestId forHTTPHeaderField:@"X-Request-Id"];
            [request setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
            [request setValue:@"image/jpeg" forHTTPHeaderField:@"Content-Type"];
          }
          // No API credentials, cookies or redirect propagation are ever applied to R2 requests.
          operation.task=[self->_session uploadTaskWithRequest:request fromData:bytes];
          self->_tasks[@(operation.task.taskIdentifier)]=operation; [operation.task resume];
        });
      }});
    });
  });
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest *))completionHandler { completionHandler(nil); }
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition,NSURLCredential *))completionHandler {
  // Normal platform TLS validation; no client credentials or HTTP authentication retries.
  completionHandler([challenge.protectionSpace.authenticationMethod isEqual:NSURLAuthenticationMethodServerTrust] ? NSURLSessionAuthChallengePerformDefaultHandling : NSURLSessionAuthChallengeCancelAuthenticationChallenge,nil);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
  NUTransfer *operation=_tasks[@(task.taskIdentifier)];
  if (!operation || operation->cancelled || operation.epoch!=_epoch || ![response isKindOfClass:NSHTTPURLResponse.class]) { completionHandler(NSURLSessionResponseCancel); return; }
  NSHTTPURLResponse *http=(NSHTTPURLResponse *)response; operation.status=http.statusCode;
  operation.etag=[http valueForHTTPHeaderField:@"ETag"] ?: @"";
  if ((operation.kyc || operation.photo) && !([response.MIMEType isEqual:@"application/json"] || [response.MIMEType isEqual:@"application/problem+json"])) operation.overflow=YES;
  completionHandler(operation.overflow ? NSURLSessionResponseCancel : NSURLSessionResponseAllow);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
  NUTransfer *operation=_tasks[@(task.taskIdentifier)]; if (!operation) return;
  operation.responseBytes+=data.length;
  if (operation.responseBytes>(operation.photo ? 128*1024 : 16384) || operation.epoch!=_epoch || operation->cancelled) { operation.overflow=YES; [task cancel]; return; }
  if (operation.kyc || operation.photo) [operation.body appendData:data];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
  NUTransfer *operation=_tasks[@(task.taskIdentifier)]; if (!operation) return; [_tasks removeObjectForKey:@(task.taskIdentifier)];
  if (operation->cancelled || operation.epoch!=_epoch || _invalidated || _blocked) { operation.reject(@"upload_cancelled",@"The upload session changed.",nil); return; }
  BOOL success=operation.kyc || operation.photo ? operation.status>=200 && operation.status<300 : operation.status==200;
  if (operation.overflow) { operation.reject(@"upload_response_invalid",@"The upload response was invalid.",nil); return; }
  if (error) { operation.reject(@"upload_network",@"The connection changed. Retry this part.",nil); return; }
  if (operation.kyc && success && !NUApplicationETag(operation.etag,operation.applicationId,operation.applicationAttempt)) {
    operation.reject(@"upload_response_invalid",@"The application version was missing. Reload its status.",nil); return;
  }
  if (operation.photo && success && !NUArtistETag(operation.etag,operation.artistId)) {
    operation.reject(@"upload_response_invalid",@"The artist profile version was missing. Reload its status.",nil); return;
  }
  if (!operation.kyc && !operation.photo && success && (!operation.etag.length || operation.etag.length>80 || !NUMatches(operation.etag,@"^[\\x21-\\x7e]+$"))) {
    operation.reject(@"upload_response_invalid",@"The part receipt was missing. Retry this part.",nil); return;
  }
  NSDictionary *progress=@{@"status":success?@"uploaded":@"http_error",@"sentBytes":@(MAX(0,task.countOfBytesSent)),@"totalBytes":@(operation.total)};
  _history[operation.requestId]=progress; [_historyOrder addObject:operation.requestId];
  while (_historyOrder.count>16) { [_history removeObjectForKey:_historyOrder.firstObject]; [_historyOrder removeObjectAtIndex:0]; }
  if (operation.kyc || operation.photo) {
    NSString *body=[[NSString alloc] initWithData:operation.body encoding:NSUTF8StringEncoding];
    if (!body) { operation.reject(@"upload_response_invalid",@"The document response was invalid.",nil); return; }
    operation.resolve(@{@"status":success?@"uploaded":@"http_error",@"httpStatus":@(operation.status),@"body":body,@"etag":success?operation.etag:@"",@"bytes":@(success?operation.total:0)});
  } else operation.resolve(@{@"status":success?@"uploaded":@"http_error",@"httpStatus":@(operation.status),@"partNumber":@(operation.part),@"etag":success?operation.etag:@"",@"bytes":@(success?operation.total:0)});
}
- (void)progress:(NSString *)requestId resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
  dispatch_async(_queue,^{
    NUTransfer *operation=self->_preparing[requestId];
    for (NUTransfer *candidate in self->_tasks.allValues) if ([candidate.requestId isEqual:requestId]) operation=candidate;
    if (operation) resolve(@{@"status":@"uploading",@"sentBytes":@(MAX(0,operation.task.countOfBytesSent)),@"totalBytes":@(operation.total)});
    else resolve(self->_history[requestId] ?: @{@"status":@"idle",@"sentBytes":@0,@"totalBytes":@0});
  });
}
- (void)cancel:(NSString *)requestId resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
  dispatch_async(_queue,^{
    if ([self->_selection.requestId isEqual:requestId]) { NUSelection *s=self->_selection; self->_selection=nil; s->cancelled=true; dispatch_async(dispatch_get_main_queue(),^{ [s.controller dismissViewControllerAnimated:NO completion:nil]; }); s.resolve(NUCancelled()); }
    NUTransfer *preparing=self->_preparing[requestId];
    if (preparing) { preparing->cancelled=true; [self->_preparing removeObjectForKey:requestId]; preparing.reject(@"upload_cancelled",@"The upload was cancelled.",nil); }
    for (NSNumber *key in self->_tasks.allKeys) {
      NUTransfer *operation=self->_tasks[key]; if (![operation.requestId isEqual:requestId]) continue;
      operation->cancelled=true; [operation.task cancel]; [self->_tasks removeObjectForKey:key]; operation.reject(@"upload_cancelled",@"The upload was cancelled.",nil);
    }
    resolve(nil);
  });
}
- (void)discard:(NSString *)handle resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
  dispatch_async(_queue,^{
    if (!NUHandle(handle)) { reject(@"upload_file_invalid",@"The file reference is invalid.",nil); return; }
    NSDictionary *record=self->_records[handle];
    if (!record && ![NSFileManager.defaultManager fileExistsAtPath:NUFile(handle,@"bin").path] &&
        ![NSFileManager.defaultManager fileExistsAtPath:NUFile(handle,@"json").path] &&
        ![NSFileManager.defaultManager fileExistsAtPath:NUFile(handle,@"jpg").path] &&
        ![NSFileManager.defaultManager fileExistsAtPath:NUFile(handle,@"part").path]) { resolve(nil); return; }
    if (self->_blocked || self->_invalidated || !self->_owner || ![record[@"owner"] isEqual:self->_owner]) {
      reject(@"upload_cancelled",@"The upload owner changed.",nil); return;
    }
    for (NUTransfer *operation in self->_tasks.allValues) if ([operation.handle isEqual:handle]) { reject(@"upload_busy",@"Cancel this upload before discarding its file.",nil); return; }
    for (NUTransfer *operation in self->_preparing.allValues) if ([operation.handle isEqual:handle]) { reject(@"upload_busy",@"Cancel this upload before discarding its file.",nil); return; }
    dispatch_async(self->_io,^{ BOOL ok=NUDelete(handle); dispatch_async(self->_queue,^{
      if (ok) {
        if (self->_records[handle]==record) [self->_records removeObjectForKey:handle];
        resolve(nil);
      } else reject(@"upload_cleanup_failed",@"The staged file could not be removed.",nil);
    }); });
  });
}
- (void)clear:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject {
  if (_clearCount.fetch_add(1)==0) _cleanupFailed=false;
  _blocked=true; ++_epoch;
  // Persist the tiny cleanup intent before dispatching: process death must not leave resumable logout files.
  BOOL marked=NUSafeDirectory() && [[@"pending" dataUsingEncoding:NSUTF8StringEncoding] writeToURL:NUClearMarker() options:NSDataWritingAtomic|NSDataWritingFileProtectionCompleteUntilFirstUserAuthentication error:nil];
  if (marked) marked=[NUClearMarker() setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
  if (!marked) _cleanupFailed=true;
  dispatch_async(_queue,^{
    [self cancelCurrent:@"upload_cancelled"]; [self->_records removeAllObjects]; self->_owner=nil; self->_binding=nil;
    dispatch_async(self->_io,^{
      BOOL ok=NUPurge() && marked;
      dispatch_async(self->_queue,^{
        if (!ok) self->_cleanupFailed=true;
        unsigned int left=self->_clearCount.fetch_sub(1)-1; self->_blocked=left>0 || self->_cleanupFailed;
        if (ok) resolve(nil); else reject(@"upload_cleanup_failed",@"Staged upload files could not be cleared.",nil);
      });
    });
  });
}
- (void)invalidate {
  _invalidated=true; [NSNotificationCenter.defaultCenter removeObserver:self];
  [self clear:^(id value){} reject:^(NSString *code,NSString *message,NSError *error){}];
  [_session invalidateAndCancel];
}
- (std::shared_ptr<facebook::react::TurboModule>)getTurboModule:(const facebook::react::ObjCTurboModule::InitParams &)params {
  return std::make_shared<facebook::react::NativeUploadFilesSpecJSI>(params);
}
@end
