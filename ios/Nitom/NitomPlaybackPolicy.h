#import <Foundation/Foundation.h>

// Validates only the entry playlist. The gateway must sign and confine every child URI.
FOUNDATION_EXPORT NSURL *NitomPlaybackURL(NSDictionary *source, NSString **errorCode);
FOUNDATION_EXPORT NSUInteger NitomPlaybackPreloadLimit(double requested, BOOL cellular);

// Conservative playback accounting: samples during seeks/buffering never earn listening time.
FOUNDATION_EXPORT double NitomPlaybackElapsed(double previousPosition, double position,
                                            double elapsedWall, BOOL continuouslyPlaying);

// Deterministic native sleep state. The engine supplies a continuous clock and canonical song position.
@interface NitomSleepTimer : NSObject
@property(nonatomic, readonly, copy) NSString *mode;
@property(nonatomic, readonly) BOOL fadeOut;
@property(nonatomic, readonly) BOOL blocked;
@property(nonatomic, readonly) double deadlineEpochMs;
@property(nonatomic, readonly) double durationMs;
@property(nonatomic, readonly) NSUInteger expiredRevision;
@property(nonatomic, readonly) NSUInteger revision;
- (BOOL)configureMode:(NSString *)mode durationMs:(double)durationMs fadeOut:(BOOL)fadeOut
               nowMs:(double)nowMs epochMs:(double)epochMs attemptId:(NSString *)attemptId
  canonicalDurationMs:(double)canonicalDurationMs positionMs:(double)positionMs;
- (void)setFadeOut:(BOOL)fadeOut;
- (void)onAttempt:(NSString *)attemptId;
- (BOOL)endsAttempt:(NSString *)attemptId;
- (double)remainingAt:(double)nowMs positionMs:(double)positionMs;
- (BOOL)dueAt:(double)nowMs positionMs:(double)positionMs;
- (double)gainAt:(double)nowMs positionMs:(double)positionMs;
- (double)nextDelayAt:(double)nowMs positionMs:(double)positionMs;
// Called only after the engine has checkpointed and stopped all audible renderers.
- (void)expire;
- (void)acknowledgeExpiration:(NSUInteger)expectedRevision;
- (void)clear;
@end
