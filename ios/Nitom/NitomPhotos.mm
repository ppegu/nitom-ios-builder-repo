#import "NitomPhotos.h"

#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>
#import <PhotosUI/PhotosUI.h>
#import <UIKit/UIKit.h>
#import <math.h>

static const NSUInteger NitomPhotosMaximumSourceBytes = 20 * 1024 * 1024;
static const NSUInteger NitomPhotosMaximumJpegBytes = 2 * 1024 * 1024;
static const NSUInteger NitomPhotosMaximumFiles = 4;
static const NSTimeInterval NitomPhotosRetention = 60 * 60;

static BOOL NitomPhotosMatches(NSString *value, NSString *pattern)
{
  return [value isKindOfClass:NSString.class] &&
    [value rangeOfString:pattern options:NSRegularExpressionSearch].location != NSNotFound;
}
static BOOL NitomPhotosFileName(NSString *name)
{
  return NitomPhotosMatches(name, @"^photo-[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\\.jpg$");
}
static NSURL *NitomPhotosDirectory(void)
{
  NSURL *base = [NSFileManager.defaultManager URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject.URLByResolvingSymlinksInPath;
  return [base URLByAppendingPathComponent:@"nitom-photos" isDirectory:YES];
}
static BOOL NitomPhotosRegular(NSURL *url)
{
  NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:url.path error:nil];
  return [attributes[NSFileType] isEqual:NSFileTypeRegular];
}
static BOOL NitomPhotosDirectoryIsSafe(NSURL *directory)
{
  if (!directory || ![directory.URLByStandardizingPath.path isEqual:directory.URLByResolvingSymlinksInPath.path]) { return NO; }
  NSError *error = nil;
  NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:directory.path error:&error];
  if (!attributes) { return error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError; }
  return [attributes[NSFileType] isEqual:NSFileTypeDirectory];
}
static NSURL *NitomPhotosOwnedFile(NSString *uri)
{
  if (![uri isKindOfClass:NSString.class] || uri.length > 4096) { return nil; }
  NSURL *url = [NSURL URLWithString:uri];
  if (!url.isFileURL || url.host.length || url.query.length || url.fragment.length || !NitomPhotosFileName(url.lastPathComponent)) { return nil; }
  NSURL *directory = NitomPhotosDirectory().URLByStandardizingPath;
  if (!NitomPhotosDirectoryIsSafe(directory)) { return nil; }
  NSURL *standard = url.URLByStandardizingPath, *canonical = standard.URLByResolvingSymlinksInPath;
  if (![standard.path isEqual:canonical.path] || ![canonical.URLByDeletingLastPathComponent.path isEqual:directory.path]) { return nil; }
  return canonical;
}
static BOOL NitomPhotosRemove(NSURL *url)
{
  if (!NitomPhotosOwnedFile(url.absoluteString)) { return NO; }
  NSError *error = nil;
  NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:url.path error:&error];
  if (!attributes) { return error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError; }
  return [attributes[NSFileType] isEqual:NSFileTypeRegular] && [NSFileManager.defaultManager removeItemAtURL:url error:nil];
}
static NSArray<NSURL *> *NitomPhotosFiles(void)
{
  NSURL *directory = NitomPhotosDirectory();
  if (!NitomPhotosDirectoryIsSafe(directory)) { return nil; }
  if (![NSFileManager.defaultManager fileExistsAtPath:directory.path]) { return @[]; }
  NSError *error = nil;
  NSArray<NSURL *> *files = [NSFileManager.defaultManager contentsOfDirectoryAtURL:directory
    includingPropertiesForKeys:@[NSURLContentModificationDateKey, NSURLFileSizeKey] options:0 error:&error];
  if (error || !files) { return nil; }
  // This private directory has one purpose. Unknown files or links are never followed or silently ignored.
  for (NSURL *file in files) {
    if (!NitomPhotosOwnedFile(file.absoluteString) || !NitomPhotosRegular(file)) { return nil; }
  }
  return files;
}
static BOOL NitomPhotosPrune(void)
{
  NSArray<NSURL *> *files = NitomPhotosFiles();
  if (!files) { return NO; }
  NSDate *now = NSDate.date;
  for (NSURL *file in files) {
    NSDate *modified = nil;
    if (![file getResourceValue:&modified forKey:NSURLContentModificationDateKey error:nil] ||
        !modified || [now timeIntervalSinceDate:modified] < 0 || [now timeIntervalSinceDate:modified] >= NitomPhotosRetention) {
      if (!NitomPhotosRemove(file)) { return NO; }
    }
  }
  return YES;
}
static BOOL NitomPhotosCreateDirectory(void)
{
  NSURL *directory = NitomPhotosDirectory();
  if (!NitomPhotosDirectoryIsSafe(directory)) { return NO; }
  if ([NSFileManager.defaultManager fileExistsAtPath:directory.path]) { return YES; }
  return [NSFileManager.defaultManager createDirectoryAtURL:directory withIntermediateDirectories:YES
    attributes:@{NSFileProtectionKey: NSFileProtectionComplete} error:nil];
}
static BOOL NitomPhotosClearDirectory(void)
{
  NSURL *directory = NitomPhotosDirectory();
  if (!NitomPhotosDirectoryIsSafe(directory)) { return NO; }
  if (![NSFileManager.defaultManager fileExistsAtPath:directory.path]) { return YES; }
  NSError *error = nil;
  NSArray<NSURL *> *files = [NSFileManager.defaultManager contentsOfDirectoryAtURL:directory includingPropertiesForKeys:nil options:0 error:&error];
  if (error || !files) { return NO; }
  BOOL success = YES;
  for (NSURL *file in files) { if (!NitomPhotosRemove(file)) { success = NO; } }
  return success;
}
static NSDictionary *NitomPhotosCancelled(void)
{
  return @{ @"status": @"cancelled", @"uri": @"", @"width": @0, @"height": @0, @"bytes": @0, @"mime": @"" };
}

@interface NitomPhotoOperation : NSObject
@property(nonatomic) NSUInteger epoch;
@property(atomic) BOOL cancelled;
@property(atomic, strong) NSProgress *progress;
@property(nonatomic, copy) RCTPromiseResolveBlock resolve;
@property(nonatomic, copy) RCTPromiseRejectBlock reject;
@end
@implementation NitomPhotoOperation
@end

/** Reads only a chosen provider file or our own prepared file. No network URL or original-file copy is used. */
static NSData *NitomPhotosRead(NSURL *url, NSUInteger limit, NitomPhotoOperation *operation)
{
  if (!url.isFileURL || url.host.length || url.query.length || url.fragment.length || !NitomPhotosRegular(url)) { return nil; }
  NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:url.path error:nil];
  unsigned long long size = [attributes[NSFileSize] unsignedLongLongValue];
  if (!size || size > limit || operation.cancelled) { return nil; }
  NSInputStream *stream = [NSInputStream inputStreamWithURL:url];
  if (!stream) { return nil; }
  [stream open];
  NSMutableData *data = [NSMutableData dataWithCapacity:(NSUInteger)size];
  uint8_t buffer[64 * 1024]; BOOL success = YES;
  for (;;) {
    if (operation.cancelled) { success = NO; break; }
    NSInteger count = [stream read:buffer maxLength:sizeof(buffer)];
    if (count < 0) { success = NO; break; }
    if (!count) { break; }
    if ((NSUInteger)count > limit - data.length) { success = NO; break; }
    [data appendBytes:buffer length:(NSUInteger)count];
  }
  [stream close];
  return success && data.length == size ? data : nil;
}

static NSData *NitomPhotosRenderJpeg(UIImage *input, CGFloat width, CGFloat height, NSUInteger *side, NSString **failure)
{
  NSUInteger cropped = (NSUInteger)floor(MIN(width, height));
  if (!input || cropped < 640) { *failure = @"photo_too_small"; return nil; }
  *side = MIN((NSUInteger)1080, cropped);
  UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
  format.scale = 1; format.opaque = YES; format.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
  UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(*side, *side) format:format];
  CGFloat scale = (CGFloat)*side / cropped;
  CGFloat drawWidth = width * scale, drawHeight = height * scale;
  UIImage *output = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
    CGContextSetFillColorWithColor(context.CGContext, UIColor.whiteColor.CGColor);
    CGContextFillRect(context.CGContext, CGRectMake(0, 0, *side, *side));
    [input drawInRect:CGRectMake(((CGFloat)*side - drawWidth) / 2, ((CGFloat)*side - drawHeight) / 2, drawWidth, drawHeight)];
  }];
  for (NSNumber *quality in @[@0.9, @0.8, @0.68, @0.5]) {
    NSData *jpeg = UIImageJPEGRepresentation(output, quality.doubleValue);
    if (jpeg.length && jpeg.length <= NitomPhotosMaximumJpegBytes) { return jpeg; }
  }
  *failure = @"photo_too_large"; return nil;
}
/** Thumbnail transform applies EXIF orientation; drawing new opaque pixels excludes source metadata. */
static NSData *NitomPhotosJpeg(NSData *sourceData, NSUInteger *side, NSString **failure)
{
  CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)sourceData,
    (__bridge CFDictionaryRef)@{(id)kCGImageSourceShouldCache: @NO});
  if (!source) { *failure = @"photo_unsupported"; return nil; }
  NSString *type = (__bridge NSString *)CGImageSourceGetType(source);
  if (![@[@"public.jpeg", @"public.png", @"public.heic", @"public.heif", @"org.webmproject.webp"] containsObject:type ?: @""]) {
    CFRelease(source); *failure = @"photo_unsupported"; return nil;
  }
  NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
  double width = [properties[(id)kCGImagePropertyPixelWidth] doubleValue], height = [properties[(id)kCGImagePropertyPixelHeight] doubleValue];
  if (!isfinite(width) || !isfinite(height) || width < 640 || height < 640 ||
      width > 100000 || height > 100000 || width * height > 100000000) {
    CFRelease(source); *failure = width < 640 || height < 640 ? @"photo_too_small" : @"photo_too_large"; return nil;
  }
  // Most cameras become a ~1080-pixel short edge. Extremely wide/tall inputs remain capped at 16M decoded pixels.
  NSUInteger maximum = (NSUInteger)MIN(4096.0, ceil(MAX(width, height) * MIN(1.0, 1080.0 / MIN(width, height))));
  CGImageRef image = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)@{
    (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
    (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
    (id)kCGImageSourceShouldCacheImmediately: @YES,
    (id)kCGImageSourceThumbnailMaxPixelSize: @(maximum),
  });
  CFRelease(source);
  if (!image) { *failure = @"photo_unsupported"; return nil; }
  UIImage *input = [UIImage imageWithCGImage:image scale:1 orientation:UIImageOrientationUp];
  NSData *jpeg = NitomPhotosRenderJpeg(input, CGImageGetWidth(image), CGImageGetHeight(image), side, failure);
  CGImageRelease(image);
  return jpeg;
}

static UIViewController *NitomPhotosPresenter(void)
{
  if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) { return nil; }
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
  return controller.view.window && !controller.isBeingDismissed && !controller.isBeingPresented &&
    ![controller isKindOfClass:UIAlertController.class] ? controller : nil;
}

@interface NitomPhotos () <PHPickerViewControllerDelegate, UIImagePickerControllerDelegate, UINavigationControllerDelegate, UIAdaptivePresentationControllerDelegate>
- (void)clearPhotos:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject;
- (void)storeJpeg:(NSData *)jpeg side:(NSUInteger)side operation:(NitomPhotoOperation *)operation code:(NSString *)code;
- (void)startTimeout:(NitomPhotoOperation *)operation;
@end

@implementation NitomPhotos {
  NSUInteger _epoch;
  NSUInteger _cleanupCount;
  BOOL _invalidated;
  dispatch_queue_t _work;
  NitomPhotoOperation *_operation;
  PHPickerViewController *_picker;
  UIImagePickerController *_camera;
}
RCT_EXPORT_MODULE(NitomPhotos)
+ (BOOL)requiresMainQueueSetup { return NO; }
- (instancetype)init
{
  if ((self = [super init])) {
    _work = dispatch_queue_create("app.nitom.mobile.photos", DISPATCH_QUEUE_SERIAL);
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(didBackground:) name:UIApplicationDidEnterBackgroundNotification object:nil];
  }
  return self;
}
- (void)dealloc { [NSNotificationCenter.defaultCenter removeObserver:self]; }
- (void)finish:(NitomPhotoOperation *)operation value:(NSDictionary *)value code:(NSString *)code
{
  if (_operation != operation) { return; }
  _operation = nil; operation.cancelled = YES; [operation.progress cancel]; operation.progress = nil;
  RCTPromiseResolveBlock resolve = operation.resolve; RCTPromiseRejectBlock reject = operation.reject;
  operation.resolve = nil; operation.reject = nil;
  if (code) { if (reject) { reject(code, @"Couldn’t prepare this photo. Try another photo.", nil); } }
  else if (resolve) { resolve(value); }
}
- (void)cancelActive
{
  NitomPhotoOperation *operation = _operation;
  PHPickerViewController *picker = _picker; _picker = nil;
  UIImagePickerController *camera = _camera; _camera = nil;
  if (picker.presentingViewController) { [picker dismissViewControllerAnimated:NO completion:nil]; }
  if (camera.presentingViewController) { [camera dismissViewControllerAnimated:NO completion:nil]; }
  if (operation) { [self finish:operation value:nil code:@"photo_cancelled"]; }
}
- (void)didBackground:(NSNotification *)notification
{
  void (^cancel)(void) = ^{ ++self->_epoch; [self cancelActive]; };
  if (NSThread.isMainThread) { cancel(); } else { dispatch_async(dispatch_get_main_queue(), cancel); }
}
- (void)chooseSquare:(NSString *)requestId resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  dispatch_async(dispatch_get_main_queue(), ^{
    if (self->_invalidated || self->_cleanupCount) { reject(@"photo_cancelled", @"Photo selection is being cleared.", nil); return; }
    if (!NitomPhotosMatches(requestId, @"^[A-Za-z0-9_-]{1,100}$")) { reject(@"photo_invalid_request", @"The photo request is invalid.", nil); return; }
    if (self->_operation) { reject(@"photo_busy", @"Finish selecting the current photo first.", nil); return; }
    UIViewController *presenter = NitomPhotosPresenter();
    if (!presenter) { reject(@"photo_unavailable", @"Photo selection is not available right now.", nil); return; }
    NitomPhotoOperation *operation = [NitomPhotoOperation new]; operation.epoch = self->_epoch; operation.resolve = resolve; operation.reject = reject;
    self->_operation = operation;
    PHPickerConfiguration *configuration = [[PHPickerConfiguration alloc] init];
    configuration.filter = PHPickerFilter.imagesFilter; configuration.selectionLimit = 1;
    configuration.preferredAssetRepresentationMode = PHPickerConfigurationAssetRepresentationModeCurrent;
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:configuration];
    self->_picker = picker; picker.delegate = self; picker.modalPresentationStyle = UIModalPresentationPageSheet;
    picker.presentationController.delegate = self;
    [presenter presentViewController:picker animated:YES completion:^{
      picker.presentationController.delegate = self;
      if (self->_operation == operation && !picker.presentingViewController) {
        self->_picker = nil; [self finish:operation value:nil code:@"photo_unavailable"];
      }
    }];
  });
}
- (void)presentationControllerDidDismiss:(UIPresentationController *)presentationController
{
  if (_picker && presentationController.presentedViewController == _picker) {
    NitomPhotoOperation *operation = _operation; _picker = nil;
    if (operation) { [self finish:operation value:NitomPhotosCancelled() code:nil]; }
  }
  if (_camera && presentationController.presentedViewController == _camera) {
    NitomPhotoOperation *operation = _operation; _camera = nil;
    if (operation) { [self finish:operation value:NitomPhotosCancelled() code:nil]; }
  }
}
- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results
{
  if (picker != _picker || !_operation) { return; }
  NitomPhotoOperation *operation = _operation; _picker = nil;
  NSItemProvider *provider = results.firstObject.itemProvider;
  [picker dismissViewControllerAnimated:YES completion:^{
    if (self->_operation != operation || operation.cancelled || operation.epoch != self->_epoch) { return; }
    if (!provider) { [self finish:operation value:NitomPhotosCancelled() code:nil]; return; }
    if (![provider hasItemConformingToTypeIdentifier:@"public.image"]) { [self finish:operation value:nil code:@"photo_unsupported"]; return; }
    __weak NitomPhotos *weakSelf = self;
    operation.progress = [provider loadFileRepresentationForTypeIdentifier:@"public.image" completionHandler:^(NSURL *url, NSError *error) {
      @autoreleasepool {
        if (operation.cancelled) { return; }
        // The system-owned URL is valid only within this callback; bounded bytes are consumed before returning.
        NSData *source = error ? nil : NitomPhotosRead(url, NitomPhotosMaximumSourceBytes, operation);
        NitomPhotos *owner = weakSelf;
        if (!owner || operation.cancelled) { return; }
        dispatch_async(owner->_work, ^{
          @autoreleasepool {
            if (operation.cancelled) { return; }
            NSString *failure = source ? nil : @"photo_unavailable"; NSUInteger side = 0;
            NSData *jpeg = source ? NitomPhotosJpeg(source, &side, &failure) : nil;
            [owner storeJpeg:jpeg side:side operation:operation code:failure];
          }
        });
      }
    }];
    [self startTimeout:operation];
  }];
}
- (void)startTimeout:(NitomPhotoOperation *)operation
{
  __weak NitomPhotos *weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
    NitomPhotos *owner = weakSelf;
    if (owner && owner->_operation == operation) { [owner finish:operation value:nil code:@"photo_unavailable"]; }
  });
}
/** Runs only on the serial file queue; clear fences late work before its next write or JS answer. */
- (void)storeJpeg:(NSData *)jpeg side:(NSUInteger)side operation:(NitomPhotoOperation *)operation code:(NSString *)code
{
  if (operation.cancelled) { return; }
  NSString *failure = code; NSURL *file = nil;
  if (jpeg.length && jpeg.length <= NitomPhotosMaximumJpegBytes && side >= 640 && side <= 1080) {
    if (!NitomPhotosCreateDirectory() || !NitomPhotosPrune()) { failure = @"photo_storage_failed"; }
    else {
      NSArray<NSURL *> *files = NitomPhotosFiles();
      if (!files) { failure = @"photo_storage_failed"; }
      else if (files.count >= NitomPhotosMaximumFiles) { failure = @"photo_cache_full"; }
      else {
        file = [NitomPhotosDirectory() URLByAppendingPathComponent:[NSString stringWithFormat:@"photo-%@.jpg", NSUUID.UUID.UUIDString.lowercaseString]];
        if (!NitomPhotosOwnedFile(file.absoluteString) || operation.cancelled ||
            ![jpeg writeToURL:file options:NSDataWritingFileProtectionComplete error:nil]) {
          NitomPhotosRemove(file); failure = @"photo_storage_failed";
        } else { [file setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil]; }
      }
    }
  } else if (!failure) { failure = @"photo_unavailable"; }
  dispatch_async(dispatch_get_main_queue(), ^{
    if (self->_operation != operation || operation.cancelled || operation.epoch != self->_epoch) {
      if (file) { dispatch_async(self->_work, ^{ NitomPhotosRemove(file); }); }
      return;
    }
    NSString *completionFailure = failure;
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) { completionFailure = @"photo_cancelled"; }
    if (completionFailure) {
      if (file) { dispatch_async(self->_work, ^{ NitomPhotosRemove(file); }); }
      [self finish:operation value:nil code:completionFailure]; return;
    }
    [self finish:operation value:@{ @"status": @"selected", @"uri": file.absoluteString, @"width": @(side), @"height": @(side), @"bytes": @(jpeg.length), @"mime": @"image/jpeg" } code:nil];
  });
}
- (void)presentCamera:(NitomPhotoOperation *)operation
{
  if (_operation != operation || operation.cancelled || operation.epoch != _epoch) { return; }
  UIViewController *presenter = NitomPhotosPresenter();
  if (!presenter || ![UIImagePickerController isSourceTypeAvailable:UIImagePickerControllerSourceTypeCamera]) {
    [self finish:operation value:nil code:@"photo_camera_unavailable"]; return;
  }
  UIImagePickerController *camera = [UIImagePickerController new];
  camera.sourceType = UIImagePickerControllerSourceTypeCamera; camera.cameraCaptureMode = UIImagePickerControllerCameraCaptureModePhoto;
  camera.mediaTypes = @[@"public.image"]; camera.allowsEditing = NO; camera.delegate = self;
  camera.modalPresentationStyle = UIModalPresentationFullScreen; _camera = camera;
  [presenter presentViewController:camera animated:YES completion:^{
    if (self->_operation == operation && !camera.presentingViewController) {
      self->_camera = nil; [self finish:operation value:nil code:@"photo_camera_unavailable"];
    }
  }];
}
- (void)presentCameraAfterPermission:(NitomPhotoOperation *)operation attempts:(NSUInteger)attempts
{
  if (_operation != operation || operation.cancelled || operation.epoch != _epoch) { return; }
  // AVFoundation can answer before the system permission alert has returned the scene to active.
  // Give that owned transition a bounded settle; background/account cleanup still cancels every retry.
  if (NitomPhotosPresenter()) { [self presentCamera:operation]; return; }
  if (!attempts) { [self finish:operation value:nil code:@"photo_camera_unavailable"]; return; }
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
    [self presentCameraAfterPermission:operation attempts:attempts - 1];
  });
}
- (void)takeSquare:(NSString *)requestId resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  dispatch_async(dispatch_get_main_queue(), ^{
    if (self->_invalidated || self->_cleanupCount) { reject(@"photo_cancelled", @"Photo selection is being cleared.", nil); return; }
    if (!NitomPhotosMatches(requestId, @"^[A-Za-z0-9_-]{1,100}$")) { reject(@"photo_invalid_request", @"The photo request is invalid.", nil); return; }
    if (self->_operation) { reject(@"photo_busy", @"Finish selecting the current photo first.", nil); return; }
    if (![UIImagePickerController isSourceTypeAvailable:UIImagePickerControllerSourceTypeCamera]) {
      reject(@"photo_camera_unavailable", @"This device has no available camera.", nil); return;
    }
    if (!NitomPhotosPresenter()) { reject(@"photo_camera_unavailable", @"The camera is unavailable right now.", nil); return; }
    NitomPhotoOperation *operation = [NitomPhotoOperation new]; operation.epoch = self->_epoch; operation.resolve = resolve; operation.reject = reject;
    self->_operation = operation;
    AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    if (status == AVAuthorizationStatusAuthorized) { [self presentCamera:operation]; }
    else if (status == AVAuthorizationStatusNotDetermined) {
      [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL granted) {
        dispatch_async(dispatch_get_main_queue(), ^{
          if (self->_operation != operation || operation.cancelled || operation.epoch != self->_epoch) { return; }
          if (granted) { [self presentCameraAfterPermission:operation attempts:40]; }
          else { [self finish:operation value:nil code:@"photo_camera_denied"]; }
        });
      }];
    } else { [self finish:operation value:nil code:@"photo_camera_denied"]; }
  });
}
- (void)imagePickerControllerDidCancel:(UIImagePickerController *)picker
{
  if (picker != _camera || !_operation) { return; }
  NitomPhotoOperation *operation = _operation; _camera = nil;
  [picker dismissViewControllerAnimated:YES completion:^{
    if (self->_operation == operation) { [self finish:operation value:NitomPhotosCancelled() code:nil]; }
  }];
}
- (void)imagePickerController:(UIImagePickerController *)picker didFinishPickingMediaWithInfo:(NSDictionary<UIImagePickerControllerInfoKey,id> *)info
{
  if (picker != _camera || !_operation) { return; }
  NitomPhotoOperation *operation = _operation; _camera = nil;
  UIImage *image = info[UIImagePickerControllerOriginalImage];
  [picker dismissViewControllerAnimated:YES completion:^{
    if (self->_operation != operation || operation.cancelled || operation.epoch != self->_epoch) { return; }
    [self startTimeout:operation];
    dispatch_async(self->_work, ^{
      @autoreleasepool {
        if (operation.cancelled) { return; }
        CGImageRef pixels = image.CGImage; NSUInteger side = 0;
        CGFloat width = pixels ? CGImageGetWidth(pixels) : 0, height = pixels ? CGImageGetHeight(pixels) : 0;
        NSString *failure = nil; NSData *jpeg = nil;
        // UIImagePicker's camera UIImage is used only in memory; no camera original is saved or added to Photos.
        if (!pixels || width < 640 || height < 640) { failure = @"photo_too_small"; }
        else if (width * height > 16000000) { failure = @"photo_too_large"; }
        else {
          UIImageOrientation orientation = image.imageOrientation;
          if (orientation == UIImageOrientationLeft || orientation == UIImageOrientationRight ||
              orientation == UIImageOrientationLeftMirrored || orientation == UIImageOrientationRightMirrored) {
            CGFloat oldWidth = width; width = height; height = oldWidth;
          }
          jpeg = NitomPhotosRenderJpeg(image, width, height, &side, &failure);
        }
        [self storeJpeg:jpeg side:side operation:operation code:failure];
      }
    });
  }];
}
- (void)readBase64:(NSString *)uri resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  dispatch_async(dispatch_get_main_queue(), ^{
    if (self->_invalidated || self->_cleanupCount || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
      reject(@"photo_cancelled", @"Photo selection is unavailable right now.", nil); return;
    }
    NSUInteger epoch = self->_epoch;
    dispatch_async(self->_work, ^{
      @autoreleasepool {
        NSURL *file = NitomPhotosOwnedFile(uri); NSData *data = nil;
        if (file && NitomPhotosPrune() && NitomPhotosRegular(file)) { data = NitomPhotosRead(file, NitomPhotosMaximumJpegBytes, nil); }
        NSString *encoded = data.length ? [data base64EncodedStringWithOptions:0] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
          if (self->_invalidated || self->_cleanupCount || epoch != self->_epoch ||
              UIApplication.sharedApplication.applicationState != UIApplicationStateActive) { reject(@"photo_cancelled", @"Photo selection changed.", nil); }
          else if (!encoded) { reject(@"photo_unavailable", @"Choose this photo again before uploading.", nil); }
          else { resolve(encoded); }
        });
      }
    });
  });
}
- (void)discardPhoto:(NSString *)uri resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  dispatch_async(self->_work, ^{
    NSURL *file = NitomPhotosOwnedFile(uri); BOOL success = file && NitomPhotosRemove(file);
    if (success) { resolve(nil); } else { reject(@"photo_cleanup_failed", @"The temporary photo could not be removed.", nil); }
  });
}
- (void)clear:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  dispatch_async(dispatch_get_main_queue(), ^{ [self clearPhotos:resolve reject:reject]; });
}
- (void)clearPhotos:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  ++_epoch; ++_cleanupCount; [self cancelActive];
  dispatch_async(_work, ^{
    BOOL success = NitomPhotosClearDirectory();
    dispatch_async(dispatch_get_main_queue(), ^{
      --self->_cleanupCount;
      if (!success && reject) { reject(@"photo_cleanup_failed", @"The temporary photos could not all be removed.", nil); }
      else if (resolve) { resolve(nil); }
    });
  });
}
- (void)invalidate
{
  [NSNotificationCenter.defaultCenter removeObserver:self];
  dispatch_async(dispatch_get_main_queue(), ^{ self->_invalidated = YES; [self clearPhotos:nil reject:nil]; });
}
- (std::shared_ptr<facebook::react::TurboModule>)getTurboModule:(const facebook::react::ObjCTurboModule::InitParams &)params
{ return std::make_shared<facebook::react::NativePhotosSpecJSI>(params); }
@end
