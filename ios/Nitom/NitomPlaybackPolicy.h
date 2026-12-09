#import <Foundation/Foundation.h>

// Validates only the entry playlist. The gateway must sign and confine every child URI.
FOUNDATION_EXPORT NSURL *NitomPlaybackURL(NSDictionary *source, NSString **errorCode);
FOUNDATION_EXPORT NSUInteger NitomPlaybackPreloadLimit(double requested, BOOL cellular);

// Conservative playback accounting: samples during seeks/buffering never earn listening time.
FOUNDATION_EXPORT double NitomPlaybackElapsed(double previousPosition, double position,
                                            double elapsedWall, BOOL continuouslyPlaying);
