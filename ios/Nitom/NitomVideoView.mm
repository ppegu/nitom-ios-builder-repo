#import "NitomPlaybackEngine.h"
#import <React/RCTViewManager.h>

@implementation NitomVideoView
+ (Class)layerClass { return AVPlayerLayer.class; }
- (instancetype)initWithFrame:(CGRect)frame
{
  if ((self = [super initWithFrame:frame])) {
    self.backgroundColor = UIColor.clearColor; // Keep the shared poster visible until AVPlayer produces a frame.
    self.clipsToBounds = YES;
    self.userInteractionEnabled = NO;
    self.isAccessibilityElement = NO; // The shared accessible page/controls describe this surface.
    _itemId = @"";
    _resizeMode = @"cover";
    _surfaceRole = @"main";
    ((AVPlayerLayer *)self.layer).videoGravity = AVLayerVideoGravityResizeAspectFill;
  }
  return self;
}
- (void)setItemId:(NSString *)itemId
{
  _itemId = [itemId copy] ?: @"";
  [[NitomPlaybackEngine shared] updateVideoViews];
}
- (void)setResizeMode:(NSString *)resizeMode
{
  _resizeMode = [resizeMode copy] ?: @"cover";
  ((AVPlayerLayer *)self.layer).videoGravity = [_resizeMode isEqual:@"contain"] ?
    AVLayerVideoGravityResizeAspect : AVLayerVideoGravityResizeAspectFill;
}
- (void)setSurfaceRole:(NSString *)surfaceRole
{
  _surfaceRole = [surfaceRole isEqual:@"cover"] ? @"cover" : @"main";
  [[NitomPlaybackEngine shared] updateVideoViews];
}
- (void)didMoveToWindow
{
  [super didMoveToWindow];
  if (self.window) { [[NitomPlaybackEngine shared] registerView:self]; }
  else {
    ((AVPlayerLayer *)self.layer).player = nil;
    [[NitomPlaybackEngine shared] unregisterView:self];
  }
}
- (void)layoutSubviews
{
  [super layoutSubviews];
  [[NitomPlaybackEngine shared] updateVideoViews];
}
@end

// React Native 0.85's supported legacy-view interop mounts this layer under Fabric.
@interface NitomVideoManager : RCTViewManager
@end
@implementation NitomVideoManager
RCT_EXPORT_MODULE(NitomVideo)
+ (BOOL)requiresMainQueueSetup { return YES; }
- (UIView *)view { return [[NitomVideoView alloc] initWithFrame:CGRectZero]; }
RCT_EXPORT_VIEW_PROPERTY(itemId, NSString)
RCT_EXPORT_VIEW_PROPERTY(resizeMode, NSString)
RCT_EXPORT_VIEW_PROPERTY(surfaceRole, NSString)
@end
