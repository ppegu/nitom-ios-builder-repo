#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>

@interface NitomVideoView : UIView
@property(nonatomic, copy) NSString *itemId;
@property(nonatomic, copy) NSString *resizeMode;
@property(nonatomic, copy) NSString *surfaceRole;
@end

// All engine/view state is confined to the main queue, including AVPlayer callbacks.
@interface NitomPlaybackEngine : NSObject
+ (instancetype)shared;
- (void)load:(NSDictionary *)source autoplay:(BOOL)autoplay positionMs:(double)positionMs;
- (BOOL)setPreloads:(NSArray *)sources limit:(double)limit errorCode:(NSString **)errorCode;
- (void)play;
- (void)pause;
- (void)seekTo:(double)positionMs;
- (void)setMuted:(BOOL)muted;
- (void)setVideoEnabled:(BOOL)enabled;
- (void)setForeground:(BOOL)foreground;
- (BOOL)setSleepTimerMode:(NSString *)mode durationMs:(double)durationMs fadeOut:(BOOL)fadeOut;
- (void)setSleepTimerFade:(BOOL)enabled;
- (void)acknowledgeSleepTimerExpiration:(double)expectedExpiredRevision;
- (NSDictionary *)snapshot;
- (void)releasePlayback;
- (void)registerView:(NitomVideoView *)view;
- (void)unregisterView:(NitomVideoView *)view;
- (void)updateVideoViews;
@end
