#import "NitomPlayback.h"
#import "NitomPlaybackEngine.h"
#import "NitomPlaybackPolicy.h"
#import "NitomPlaybackRecovery.h"
#import "NitomMediaCache.h"

#import <MediaPlayer/MediaPlayer.h>
#import <Network/Network.h>
#import <QuartzCore/QuartzCore.h>
#import <math.h>
#import <mach/mach_time.h>
#import <CoreImage/CoreImage.h>

static void *NitomItemStatusContext = &NitomItemStatusContext;
static void *NitomPlayerStatusContext = &NitomPlayerStatusContext;
static void *NitomPreparedPlayerStatusContext = &NitomPreparedPlayerStatusContext;

static double NitomSleepNowMs(void)
{
  static mach_timebase_info_data_t timebase;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ mach_timebase_info(&timebase); });
  // Includes device sleep; changing the wall clock cannot postpone a duration timer.
  return (double)mach_continuous_time() * ((double)timebase.numer / timebase.denom) / 1000000.0;
}

static BOOL NitomSamePlaybackMedia(NSDictionary *first, NSDictionary *second)
{
  if (!first || !second) { return NO; }
  // Metadata and reporting attempts may change without invalidating the prepared HLS pipeline.
  for (NSString *key in @[@"id", @"kind", @"url", @"tokenValue", @"scopePrefix", @"mediaOrigin", @"maxVideoHeight", @"loop"]) {
    if (![first[key] isEqual:second[key]]) { return NO; }
  }
  return YES;
}

@interface NitomPreparedPlayback : NSObject
@property(nonatomic, copy) NSDictionary *source;
@property(nonatomic, strong) AVPlayer *player;
@property(nonatomic) BOOL observing;
@property(nonatomic) BOOL priming;
@property(nonatomic, strong) NSURL *relayURL;
@property(nonatomic, strong) AVPlayerItemVideoOutput *shareOutput;
@property(nonatomic, strong) UIImage *shareFrame;
@property(nonatomic) CMTime shareFrameTime;
@end
@implementation NitomPreparedPlayback
@end

@interface NitomPlaybackEngine ()
- (void)startPathMonitor;
- (NitomPreparedPlayback *)prepare:(NSDictionary *)source URL:(NSURL *)url;
- (void)discard:(NitomPreparedPlayback *)slot;
- (void)trimPreloads:(NSUInteger)limit;
- (void)detachActive;
- (void)itemStatusChanged:(AVPlayerItem *)item;
- (void)playerStatusChanged;
- (BOOL)mayPlay;
- (void)playIfAllowed;
- (void)applyVideoPolicy;
- (void)applyForegroundPolicy;
- (void)deactivateAudio;
- (void)resetClock;
- (void)sampleClock;
- (NSInteger)HTTPStatus:(AVPlayerItem *)item;
- (void)failForItem:(AVPlayerItem *)item;
- (void)fail:(NSString *)errorCode httpStatus:(NSInteger)status;
- (void)installRemoteControls;
- (void)updateNowPlaying;
- (void)checkpoint;
- (void)installActiveObservers;
- (double)canonicalPosition;
- (void)cancelSwitch;
- (void)discardVisual;
- (void)maintainVisual;
- (void)prepareCover;
- (void)pendingReady;
- (void)commitSwitch:(NSUInteger)revision;
- (void)fadeSwitch:(NSUInteger)revision;
- (void)setVideoEnabled:(BOOL)enabled atPosition:(double)positionMs;
- (void)visualSwitchFailed:(NSString *)code httpStatus:(NSInteger)status;
- (void)waitForSwitchPlayback:(NSUInteger)revision alignments:(NSUInteger)alignments;
- (void)applyPlaybackVolumes;
- (void)updateSleepTimer;
- (void)expireSleepTimer;
- (void)scheduleSleepTimer;
- (void)acknowledgeSleepTimerFromTransport;
@end

static NitomPlaybackEngine *NitomExistingPlaybackEngine;

@implementation NitomPlaybackEngine {
  NitomPreparedPlayback *_active;
  NSMutableDictionary<NSString *, NitomPreparedPlayback *> *_preloads;
  NSArray<NSString *> *_preloadOrder;
  NSHashTable<NitomVideoView *> *_views;
  NSArray *_itemNotifications;
  NSMutableArray<NSDictionary *> *_remoteTargets;
  id _timeObserver;
  nw_path_monitor_t _pathMonitor;
  BOOL _cellular;
  BOOL _foreground;
  BOOL _requestedForeground;
  BOOL _wantsPlayback;
  BOOL _interrupted;
  BOOL _muted;
  BOOL _videoEnabled;
  BOOL _seeking;
  BOOL _endedAttempt;
  BOOL _initialPositionApplied;
  BOOL _lastPlaying;
  BOOL _audioActive;
  double _initialPositionMs;
  double _lastPosition;
  double _lastWall;
  double _playedMs;
  double _loadWall;
  double _startupMs;
  double _lastNowPlayingWall;
  double _lastCheckpointWall;
  NSDictionary *_reportingContext;
  NSUInteger _reportingRevision;
  NSUInteger _generation;
  NSUInteger _seekRevision;
  NSUInteger _networkRevision;
  NSString *_status;
  NSString *_errorCode;
  NSString *_cacheOwner;
  NSUInteger _cacheEpoch;
  NSDictionary *_logicalSource;
  NitomPreparedPlayback *_pendingMode;
  NitomPreparedPlayback *_visual;
  NSString *_visualKind;
  NSString *_videoErrorCode;
  BOOL _activeIsVideo;
  BOOL _transitioning;
  BOOL _pendingVideo;
  BOOL _fading;
  BOOL _visualSeeking;
  BOOL _initialVideoRequested;
  BOOL _coverAttempted;
  NSUInteger _switchRevision;
  double _fadeWall;
  double _modeSeekPosition;
  NSInteger _httpStatus;
  NitomSleepTimer *_sleepTimer;
  NSUInteger _sleepTimerScheduleRevision;
  BOOL _sleepExpiring;
}

+ (instancetype)shared
{
  static NitomPlaybackEngine *engine;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ engine = [NitomPlaybackEngine new]; NitomExistingPlaybackEngine = engine; });
  return engine;
}
+ (instancetype)existing { return NitomExistingPlaybackEngine; }

- (instancetype)init
{
  if ((self = [super init])) {
    _preloads = [NSMutableDictionary new];
    _preloadOrder = @[];
    _views = [NSHashTable weakObjectsHashTable];
    _remoteTargets = [NSMutableArray new];
    _cellular = YES; // Unknown connectivity receives the smaller preparation budget.
    _foreground = UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
    _requestedForeground = YES;
    _videoEnabled = YES;
    _status = @"idle";
    _errorCode = @"";
    _startupMs = -1;
    _sleepTimer = [NitomSleepTimer new];
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(interruption:) name:AVAudioSessionInterruptionNotification object:nil];
    [center addObserver:self selector:@selector(routeChanged:) name:AVAudioSessionRouteChangeNotification object:nil];
    [center addObserver:self selector:@selector(mediaServicesReset:) name:AVAudioSessionMediaServicesWereResetNotification object:nil];
    [center addObserver:self selector:@selector(background:) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [center addObserver:self selector:@selector(foreground:) name:UIApplicationDidBecomeActiveNotification object:nil];
    [center addObserver:self selector:@selector(memoryWarning:) name:UIApplicationDidReceiveMemoryWarningNotification object:nil];
  }
  return self;
}

- (void)startPathMonitor
{
  if (_pathMonitor) { return; }
  _pathMonitor = nw_path_monitor_create();
  NSUInteger revision = ++_networkRevision;
  __weak NitomPlaybackEngine *weakSelf = self;
  nw_path_monitor_set_update_handler(_pathMonitor, ^(nw_path_t path) {
    NitomPlaybackEngine *engine = weakSelf;
    if (!engine || engine->_networkRevision != revision) { return; }
    engine->_cellular = nw_path_get_status(path) != nw_path_status_satisfied ||
      !nw_path_uses_interface_type(path, nw_interface_type_wifi);
    [engine trimPreloads:engine->_cellular ? 1 : 2];
    if (engine->_cellular && [engine->_visualKind isEqual:@"cover"]) { [engine discardVisual]; }
    if (!engine->_cellular) { engine->_coverAttempted = NO; [engine prepareCover]; }
  });
  nw_path_monitor_set_queue(_pathMonitor, dispatch_get_main_queue());
  nw_path_monitor_start(_pathMonitor);
}

- (NitomPreparedPlayback *)prepare:(NSDictionary *)source URL:(NSURL *)url
{
  NSMutableDictionary *cacheSource = [source mutableCopy]; cacheSource[@"_cacheEpoch"] = @(_cacheEpoch);
  NSURL *relay = [NitomMediaCache.shared URLForSource:cacheSource owner:_cacheOwner];
  if (!relay) { return nil; }
  NitomPreparedPlayback *slot = [NitomPreparedPlayback new];
  slot.shareFrameTime = kCMTimeInvalid;
  slot.source = source;
  slot.relayURL = relay;
  AVURLAsset *asset = [AVURLAsset URLAssetWithURL:relay options:nil];
  AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:asset];
  // Separate pull output leaves AVPlayerLayer and playback accounting unchanged.
  slot.shareOutput = [[AVPlayerItemVideoOutput alloc] initWithPixelBufferAttributes:@{
    (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)}];
  [item addOutput:slot.shareOutput];
  item.preferredForwardBufferDuration = 6;
  double height = [source[@"maxVideoHeight"] doubleValue];
  if (isfinite(height) && height > 0) {
    if ([source[@"kind"] isEqual:@"reel"]) {
      // This legacy field names the short-side rung for portrait reels, rather than portrait pixel height.
      double longSide = height * 16.0 / 9.0;
      if (height == 240) { longSide = 426; }
      else if (height == 360) { longSide = 640; }
      else if (height == 480) { longSide = 854; }
      else if (height == 720) { longSide = 1280; }
      item.preferredMaximumResolution = CGSizeMake(height, longSide);
    } else { item.preferredMaximumResolution = CGSizeMake(height * 16.0 / 9.0, height); }
  }
  slot.player = [AVPlayer playerWithPlayerItem:item];
  slot.player.muted = YES;
  slot.player.automaticallyWaitsToMinimizeStalling = YES;
  slot.player.actionAtItemEnd = AVPlayerActionAtItemEndPause;
  // Never call play/rate=1 on a preparation slot. Preroll is requested only after readyToPlay.
  [item addObserver:self forKeyPath:@"status" options:NSKeyValueObservingOptionNew context:NitomItemStatusContext];
  [slot.player addObserver:self forKeyPath:@"status" options:NSKeyValueObservingOptionNew context:NitomPreparedPlayerStatusContext];
  slot.observing = YES;
  return slot;
}

- (void)discard:(NitomPreparedPlayback *)slot
{
  if (!slot) { return; }
  [slot.player pause];
  [slot.player cancelPendingPrerolls];
  [slot.player.currentItem cancelPendingSeeks];
  if (slot.observing) {
    [slot.player.currentItem removeObserver:self forKeyPath:@"status" context:NitomItemStatusContext];
    [slot.player removeObserver:self forKeyPath:@"status" context:NitomPreparedPlayerStatusContext];
    slot.observing = NO;
  }
  [(AVURLAsset *)slot.player.currentItem.asset cancelLoading];
  if (slot.shareOutput) { [slot.player.currentItem removeOutput:slot.shareOutput]; slot.shareOutput = nil; }
  slot.shareFrame = nil; slot.shareFrameTime = kCMTimeInvalid;
  [slot.player replaceCurrentItemWithPlayerItem:nil];
  [NitomMediaCache.shared revokeURL:slot.relayURL];
}

- (void)trimPreloads:(NSUInteger)limit
{
  while (_preloadOrder.count > limit) {
    NSString *itemId = _preloadOrder.lastObject;
    [self discard:_preloads[itemId]];
    [_preloads removeObjectForKey:itemId];
    _preloadOrder = [_preloadOrder subarrayWithRange:NSMakeRange(0, _preloadOrder.count - 1)];
  }
}

- (BOOL)setPreloads:(NSArray *)sources limit:(double)limit errorCode:(NSString **)errorCode
{
  NSAssert(NSThread.isMainThread, @"Playback state requires the main queue");
  NSUInteger maximum = _foreground && UIApplication.sharedApplication.applicationState == UIApplicationStateActive ?
    NitomPlaybackPreloadLimit(limit, _cellular) : 0;
  if (!_cacheOwner.length) { maximum = 0; }
  if (_visual || _pendingMode) { maximum = 0; }
  NSMutableArray<NSDictionary *> *admitted = [NSMutableArray new];
  NSMutableDictionary<NSString *, NSURL *> *urls = [NSMutableDictionary new];
  for (id proposed in sources) {
    if (admitted.count >= maximum) { break; }
    id source = proposed;
    if (![proposed[@"kind"] isEqual:@"reel"] && [proposed[@"audioOnlyUrl"] length]) {
      NSMutableDictionary *audio = [proposed mutableCopy]; audio[@"url"] = proposed[@"audioOnlyUrl"]; source = audio;
    }
    NSURL *url = NitomPlaybackURL(source, errorCode);
    if (!url) { return NO; }
    NSString *itemId = source[@"id"];
    if ([itemId isEqual:_active.source[@"id"]] || urls[itemId]) { continue; }
    urls[itemId] = url;
    [admitted addObject:source];
  }
  NSMutableDictionary<NSString *, NitomPreparedPlayback *> *next = [NSMutableDictionary new];
  NSMutableArray<NSString *> *order = [NSMutableArray new];
  for (NSDictionary *source in admitted) {
    NSString *itemId = source[@"id"];
    NitomPreparedPlayback *slot = _preloads[itemId];
    if (!NitomSamePlaybackMedia(slot.source, source) || slot.player.currentItem.status == AVPlayerItemStatusFailed) { slot = nil; }
    if (slot) { [_preloads removeObjectForKey:itemId]; }
    else { slot = [self prepare:source URL:urls[itemId]]; }
    if (!slot) { continue; }
    next[itemId] = slot;
    [order addObject:itemId];
  }
  for (NitomPreparedPlayback *slot in _preloads.allValues) { [self discard:slot]; }
  _preloads = next;
  _preloadOrder = order;
  if (maximum) { [self startPathMonitor]; }
  for (NitomPreparedPlayback *slot in _preloads.allValues) { [self itemStatusChanged:slot.player.currentItem]; }
  return YES;
}

- (void)detachActive
{
  if (!_active) { return; }
  [self sampleClock];
  [self checkpoint];
  [_active.player pause]; // Pause before another prepared player can be adopted/unmuted.
  [_active.player removeObserver:self forKeyPath:@"timeControlStatus" context:NitomPlayerStatusContext];
  if (_timeObserver) { [_active.player removeTimeObserver:_timeObserver]; _timeObserver = nil; }
  for (id observer in _itemNotifications) { [NSNotificationCenter.defaultCenter removeObserver:observer]; }
  _itemNotifications = nil;
  [self discard:_active];
  _active = nil;
  [self updateVideoViews];
}

- (void)load:(NSDictionary *)source autoplay:(BOOL)autoplay positionMs:(double)positionMs
{
  NSAssert(NSThread.isMainThread, @"Playback state requires the main queue");
  [self updateSleepTimer];
  [self cancelSwitch]; [self discardVisual];
  [self detachActive];
  _logicalSource = [source copy];
  _activeIsVideo = NO;
  _videoEnabled = [source[@"kind"] isEqual:@"reel"];
  _initialVideoRequested = [source[@"videoEnabled"] boolValue] && !_videoEnabled;
  _videoErrorCode = @"";
  _coverAttempted = NO;
  _modeSeekPosition = NAN;
  if (![source[@"kind"] isEqual:@"reel"] && [source[@"audioOnlyUrl"] length]) {
    NSMutableDictionary *audio = [source mutableCopy]; audio[@"url"] = source[@"audioOnlyUrl"]; source = audio;
  }
  ++_generation;
  ++_seekRevision;
  _wantsPlayback = autoplay;
  _endedAttempt = NO;
  _seeking = NO;
  _lastPlaying = NO;
  _playedMs = 0;
  _lastPosition = 0;
  _lastWall = CACurrentMediaTime();
  _loadWall = _lastWall;
  _lastCheckpointWall = _lastWall;
  _reportingContext = NitomPlaybackReportingContext(source[@"reportingContext"], source[@"id"], source[@"kind"]);
  [_sleepTimer onAttempt:_reportingContext[@"attemptId"] ?: @""];
  // A late queued/autorenewed load adopts the source paused; only an explicit user action acknowledges expiry.
  _wantsPlayback = autoplay && !_sleepTimer.blocked;
  NSString *owner = _reportingContext[@"owner"];
  if (![_cacheOwner isEqual:owner]) { [self trimPreloads:0]; _cacheOwner = [owner copy]; }
  _cacheEpoch = [source[@"_cacheEpoch"] unsignedIntegerValue];
  _reportingRevision = [source[@"_recoveryRevision"] unsignedIntegerValue];
  _startupMs = -1;
  _httpStatus = 0;
  _errorCode = @"";
  _status = @"loading";
  _initialPositionApplied = NO;
  _initialPositionMs = isfinite(positionMs) ? fmax(positionMs, 0) : 0;
  NSString *errorCode = nil;
  NSURL *url = NitomPlaybackURL(source, &errorCode);
  if (!url) { [self fail:errorCode ?: @"invalid_source" httpStatus:0]; return; }
  NitomPreparedPlayback *slot = _preloads[source[@"id"]];
  if (slot && (!NitomSamePlaybackMedia(slot.source, source) || slot.player.currentItem.status == AVPlayerItemStatusFailed)) {
    [self discard:slot];
    [_preloads removeObjectForKey:source[@"id"]];
    NSMutableArray *order = [_preloadOrder mutableCopy];
    [order removeObject:source[@"id"]];
    _preloadOrder = order;
    slot = nil;
  }
  if (slot) {
    [_preloads removeObjectForKey:source[@"id"]];
    NSMutableArray *order = [_preloadOrder mutableCopy];
    [order removeObject:source[@"id"]];
    _preloadOrder = order;
    [slot.player cancelPendingPrerolls];
  } else { slot = [self prepare:source URL:url]; }
  if (!slot) { [self fail:@"cache_unavailable" httpStatus:0]; return; }
  slot.source = source;
  _active = slot;
  slot.player.muted = _muted;
  [self applyPlaybackVolumes];
  [self installActiveObservers];
  if (!_initialVideoRequested) { [self prepareCover]; }
  [self scheduleSleepTimer];
}

- (void)installActiveObservers
{
  NitomPreparedPlayback *slot = _active;
  [slot.player addObserver:self forKeyPath:@"timeControlStatus" options:NSKeyValueObservingOptionNew context:NitomPlayerStatusContext];
  __weak NitomPlaybackEngine *weakSelf = self;
  AVPlayerItem *item = slot.player.currentItem;
  NSUInteger observerGeneration = _generation;
  NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
  id end = [center addObserverForName:AVPlayerItemDidPlayToEndTimeNotification object:item queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
    NitomPlaybackEngine *engine = weakSelf;
    if (!engine || engine->_active.player.currentItem != note.object) { return; }
    [engine sampleClock];
    [engine updateSleepTimer];
    if (engine->_activeIsVideo && !engine->_endedAttempt && [engine canonicalPosition] * 1000 >= [engine->_logicalSource[@"durationMs"] doubleValue]) {
      [engine->_active.player pause]; [engine cancelSwitch]; engine->_wantsPlayback = NO;
      engine->_endedAttempt = YES; engine->_status = @"ended"; [engine checkpoint]; [engine deactivateAudio];
    }
    [engine checkpoint];
    if (engine->_activeIsVideo && engine->_logicalSource && [engine canonicalPosition] * 1000 < [engine->_logicalSource[@"durationMs"] doubleValue] - 250) {
      engine->_status = @"buffering";
      [engine setVideoEnabled:NO]; return;
    }
    if ([engine->_sleepTimer endsAttempt:engine->_reportingContext[@"attemptId"]]) { [engine expireSleepTimer]; }
    if ([engine->_active.source[@"loop"] boolValue] && engine->_wantsPlayback) { [engine seekTo:0]; }
    else {
      [engine cancelSwitch];
      engine->_endedAttempt = engine->_endedAttempt || ![engine->_active.source[@"loop"] boolValue];
      engine->_wantsPlayback = NO;
      engine->_status = @"ended";
      ++engine->_seekRevision;
      [engine deactivateAudio];
      [engine updateNowPlaying];
    }
  }];
  id failed = [center addObserverForName:AVPlayerItemFailedToPlayToEndTimeNotification object:item queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
    NitomPlaybackEngine *engine = weakSelf;
    if (engine && engine->_active.player.currentItem == note.object) { [engine failForItem:note.object]; }
  }];
  id errorLog = [center addObserverForName:AVPlayerItemNewErrorLogEntryNotification object:item queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
    NitomPlaybackEngine *engine = weakSelf;
    if (!engine || engine->_active.player.currentItem != note.object) { return; }
    NSInteger status = [engine HTTPStatus:note.object];
    if (status == 401 || status == 403) { [engine fail:@"http" httpStatus:status]; }
  }];
  _itemNotifications = @[end, failed, errorLog];
  _timeObserver = [slot.player addPeriodicTimeObserverForInterval:CMTimeMake(1, 10) queue:dispatch_get_main_queue() usingBlock:^(CMTime time) {
    NitomPlaybackEngine *engine = weakSelf;
    if (!engine || engine->_generation != observerGeneration || engine->_active.player.currentItem != item) { return; }
    [engine sampleClock];
    [engine updateSleepTimer];
    if (engine->_activeIsVideo && !engine->_endedAttempt && [engine canonicalPosition] * 1000 >= [engine->_logicalSource[@"durationMs"] doubleValue]) {
      [engine->_active.player pause]; [engine cancelSwitch]; engine->_wantsPlayback = NO;
      engine->_endedAttempt = YES; engine->_status = @"ended"; [engine checkpoint]; [engine deactivateAudio];
    }
    [engine maintainVisual];
    if (CACurrentMediaTime() - engine->_lastCheckpointWall >= 5) { [engine checkpoint]; }
    if (CACurrentMediaTime() - engine->_lastNowPlayingWall >= 1) { [engine updateNowPlaying]; }
  }];
  [self installRemoteControls];
  [self startPathMonitor];
  [self itemStatusChanged:item];
  [self updateVideoViews];
  [self updateNowPlaying];
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context
{
  if (context != NitomItemStatusContext && context != NitomPlayerStatusContext && context != NitomPreparedPlayerStatusContext) {
    [super observeValueForKeyPath:keyPath ofObject:object change:change context:context]; return;
  }
  dispatch_async(dispatch_get_main_queue(), ^{
    if (context == NitomItemStatusContext) { [self itemStatusChanged:object]; }
    else if (context == NitomPreparedPlayerStatusContext) { [self itemStatusChanged:((AVPlayer *)object).currentItem]; }
    else if (object == self->_active.player) { [self playerStatusChanged]; }
  });
}

- (void)itemStatusChanged:(AVPlayerItem *)item
{
  if (!item) { return; }
  if (item == _pendingMode.player.currentItem) {
    if (item.status == AVPlayerItemStatusFailed) {
      NSInteger status = [self HTTPStatus:item];
      [self visualSwitchFailed:status == 403 ? @"video_forbidden" : @"video_unavailable" httpStatus:status];
    } else { [self pendingReady]; }
    return;
  }
  if (item == _visual.player.currentItem) {
    for (AVPlayerItemTrack *track in item.tracks) { if ([track.assetTrack.mediaType isEqual:AVMediaTypeAudio]) { track.enabled = NO; } }
    if (item.status == AVPlayerItemStatusFailed) {
      if ([_visualKind isEqual:@"seamless"]) {
        _videoErrorCode = [self HTTPStatus:item] == 403 ? @"video_forbidden" : @"video_unavailable"; _videoEnabled = NO;
      }
      [self discardVisual];
    } else { [self maintainVisual]; }
    return;
  }
  if (item == _active.player.currentItem) {
    if ([_status isEqual:@"error"]) { return; }
    if (item.status == AVPlayerItemStatusFailed) { [self failForItem:item]; return; }
    if (item.status == AVPlayerItemStatusReadyToPlay && !_initialPositionApplied) {
      _initialPositionApplied = YES;
      _status = @"ready";
      [self applyVideoPolicy];
      if (_initialPositionMs > 0) { [self seekTo:_initialPositionMs]; }
      else {
        [self resetClock]; [self playIfAllowed];
        if (_initialVideoRequested && !_sleepTimer.blocked) { _initialVideoRequested = NO; [self setVideoEnabled:YES]; }
      }
    }
    return;
  }
  for (NitomPreparedPlayback *slot in _preloads.allValues) {
    if (slot.player.currentItem != item || item.status != AVPlayerItemStatusReadyToPlay ||
        slot.player.status != AVPlayerStatusReadyToPlay || slot.priming) { continue; }
    slot.priming = YES;
    [slot.player prerollAtRate:1 completionHandler:^(BOOL finished) {
      // Preroll primes a paused decoding pipeline; it never sets rate or unmutes a preparation player.
    }];
  }
}

- (void)playerStatusChanged
{
  [self sampleClock];
  [self updateSleepTimer];
  if (_sleepTimer.blocked) { [_active.player pause]; return; }
  if ([_status isEqual:@"error"] || [_status isEqual:@"ended"] || !_active) { return; }
  if (_active.player.timeControlStatus == AVPlayerTimeControlStatusPlaying) {
    _status = @"playing";
    if (_startupMs < 0) { _startupMs = (CACurrentMediaTime() - _loadWall) * 1000; }
  } else if (_wantsPlayback && _active.player.timeControlStatus == AVPlayerTimeControlStatusWaitingToPlayAtSpecifiedRate) {
    _status = @"buffering";
  } else if (_active.player.currentItem.status == AVPlayerItemStatusReadyToPlay) {
    _status = @"paused";
  }
  [self resetClock];
  if (_active.player.timeControlStatus != AVPlayerTimeControlStatusPlaying) { [self checkpoint]; }
  [self updateNowPlaying];
}

- (BOOL)mayPlay
{
  // Reels and visible video stop in the background. An audio-only music video may continue like a song.
  return _foreground || (![_active.source[@"kind"] isEqual:@"reel"] && !_videoEnabled);
}

- (void)playIfAllowed
{
  [self updateSleepTimer];
  if (_sleepExpiring || _sleepTimer.blocked || _endedAttempt || !_wantsPlayback || _interrupted || _seeking || ![self mayPlay] ||
      _active.player.currentItem.status != AVPlayerItemStatusReadyToPlay || [_status isEqual:@"error"]) { return; }
  NSError *error = nil;
  AVAudioSession *audio = AVAudioSession.sharedInstance;
  if (![audio setCategory:AVAudioSessionCategoryPlayback mode:AVAudioSessionModeDefault options:0 error:&error] ||
      ![audio setActive:YES error:&error]) { [self fail:@"audio_session" httpStatus:0]; return; }
  _audioActive = YES;
  [self resetClock];
  [self applyPlaybackVolumes];
  [_active.player play];
  [self maintainVisual];
  if (_initialVideoRequested && _initialPositionApplied) { _initialVideoRequested = NO; [self setVideoEnabled:YES]; }
}

- (void)play
{
  [self updateSleepTimer];
  if (_sleepExpiring || _sleepTimer.blocked || !_active || _endedAttempt || [_status isEqual:@"error"]) { return; }
  _wantsPlayback = YES;
  _coverAttempted = NO;
  if ([_status isEqual:@"ended"] && [_active.source[@"loop"] boolValue]) { [self seekTo:0]; }
  else { [self playIfAllowed]; }
}

- (void)pause
{
  [self sampleClock];
  _wantsPlayback = NO;
  [_active.player pause];
  [_visual.player pause];
  [self cancelSwitch];
  if ([_visualKind isEqual:@"cover"]) { [self discardVisual]; }
  if (_active && ![_status isEqual:@"error"] && ![_status isEqual:@"ended"]) { _status = @"paused"; }
  [self resetClock];
  [self deactivateAudio];
  [self checkpoint];
  [self updateNowPlaying];
}

- (void)seekTo:(double)positionMs
{
  [self updateSleepTimer];
  // Seeking a blocked source is safe: its completion still passes through playIfAllowed's latch guard.
  if (_sleepExpiring || !_active || _endedAttempt || !isfinite(positionMs) || [_status isEqual:@"error"]) { return; }
  if (_activeIsVideo && positionMs + [_logicalSource[@"videoOffsetMs"] doubleValue] < 0) {
    [self setVideoEnabled:NO atPosition:fmax(positionMs, 0)]; return;
  }
  if (_active.player.currentItem.status != AVPlayerItemStatusReadyToPlay) {
    _initialPositionMs = fmax(positionMs, 0); return;
  }
  [self sampleClock];
  [self cancelSwitch];
  _seeking = YES;
  [_active.player pause];
  [_active.player.currentItem cancelPendingSeeks];
  NSUInteger revision = ++_seekRevision;
  NSUInteger generation = _generation;
  double duration = CMTimeGetSeconds(_active.player.currentItem.duration);
  double songTarget = fmin(fmax(positionMs, 0), [_logicalSource[@"durationMs"] doubleValue]) / 1000.0;
  double target = fmax(songTarget + (_activeIsVideo ? [_logicalSource[@"videoOffsetMs"] doubleValue] / 1000.0 : 0), 0);
  if (isfinite(duration) && duration > 0) { target = fmin(target, duration); }
  __weak NitomPlaybackEngine *weakSelf = self;
  [_active.player seekToTime:CMTimeMakeWithSeconds(target, 1000) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(BOOL finished) {
    dispatch_async(dispatch_get_main_queue(), ^{
      NitomPlaybackEngine *engine = weakSelf;
      if (!engine || engine->_generation != generation || engine->_seekRevision != revision) { return; }
      engine->_seeking = NO;
      [engine resetClock];
      if (finished) {
        engine->_status = @"paused";
        [engine playIfAllowed];
        [engine updateNowPlaying];
        if (engine->_initialVideoRequested && !engine->_sleepTimer.blocked) { engine->_initialVideoRequested = NO; [engine setVideoEnabled:YES]; }
      }
    });
  }];
}

- (void)setMuted:(BOOL)muted
{ _muted = muted; _active.player.muted = muted; _pendingMode.player.muted = muted; [self updateSleepTimer]; }

- (void)applyPlaybackVolumes
{
  double gain = _sleepExpiring ? 0 : [_sleepTimer gainAt:NitomSleepNowMs() positionMs:[self canonicalPosition] * 1000];
  double amount = _fading ? fmin(fmax((CACurrentMediaTime() - _fadeWall) / 0.24, 0), 1) : 0;
  _active.player.volume = (1 - amount) * gain;
  _pendingMode.player.volume = amount * gain;
}
- (void)updateSleepTimer
{
  if (_sleepExpiring) { return; }
  if ([_sleepTimer dueAt:NitomSleepNowMs() positionMs:[self canonicalPosition] * 1000]) { [self expireSleepTimer]; }
  else { [self applyPlaybackVolumes]; }
}
- (void)expireSleepTimer
{
  if (_sleepExpiring || [_sleepTimer.mode isEqual:@"off"]) { return; }
  BOOL endOfSong = [_sleepTimer.mode isEqual:@"end_of_song"];
  _sleepExpiring = YES;
  [self sampleClock]; [self checkpoint];
  _wantsPlayback = NO;
  [_pendingMode.player pause]; [self cancelSwitch];
  [_active.player pause]; [_visual.player pause]; [self discardVisual];
  [self resetClock]; [self deactivateAudio];
  if (endOfSong) { _endedAttempt = YES; if (![_status isEqual:@"error"]) { _status = @"ended"; } }
  else if (_active && ![_status isEqual:@"error"] && ![_status isEqual:@"ended"]) { _status = @"paused"; }
  // The JS-visible latch/revision is published only after accounting and stopping all renderers.
  [_sleepTimer expire]; ++_sleepTimerScheduleRevision;
  _sleepExpiring = NO;
  [self applyPlaybackVolumes]; [self updateNowPlaying];
}
- (void)scheduleSleepTimer
{
  NSUInteger revision = ++_sleepTimerScheduleRevision;
  if ([_sleepTimer.mode isEqual:@"off"]) { return; }
  double delay = [_sleepTimer nextDelayAt:NitomSleepNowMs() positionMs:[self canonicalPosition] * 1000];
  __weak NitomPlaybackEngine *weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(fmax(delay, 1) * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
    NitomPlaybackEngine *engine = weakSelf;
    if (!engine || engine->_sleepTimerScheduleRevision != revision) { return; }
    [engine updateSleepTimer]; [engine scheduleSleepTimer];
  });
}
- (BOOL)setSleepTimerMode:(NSString *)mode durationMs:(double)durationMs fadeOut:(BOOL)fadeOut
{
  [self updateSleepTimer];
  NSString *attempt = ![_logicalSource[@"kind"] isEqual:@"reel"] ? _reportingContext[@"attemptId"] : nil;
  if (![_sleepTimer configureMode:mode durationMs:durationMs fadeOut:fadeOut nowMs:NitomSleepNowMs()
      epochMs:NSDate.date.timeIntervalSince1970 * 1000 attemptId:attempt ?: @""
      canonicalDurationMs:[_logicalSource[@"durationMs"] doubleValue] positionMs:[self canonicalPosition] * 1000]) { return NO; }
  [self updateSleepTimer]; [self scheduleSleepTimer]; return YES;
}
- (void)setSleepTimerFade:(BOOL)enabled
{ [self updateSleepTimer]; [_sleepTimer setFadeOut:enabled]; [self updateSleepTimer]; [self scheduleSleepTimer]; }
- (void)acknowledgeSleepTimerExpiration:(double)expectedExpiredRevision
{
  [self updateSleepTimer];
  if (!isfinite(expectedExpiredRevision) || expectedExpiredRevision < 0 ||
      expectedExpiredRevision > 9007199254740991.0 || floor(expectedExpiredRevision) != expectedExpiredRevision) { return; }
  // A queued JS intent cannot acknowledge an expiry that happened after that intent.
  [_sleepTimer acknowledgeExpiration:(NSUInteger)expectedExpiredRevision];
  [self applyPlaybackVolumes];
}
- (void)acknowledgeSleepTimerFromTransport
{
  [self updateSleepTimer];
  // Native transport Play originates after processing any deadline due now.
  [_sleepTimer acknowledgeExpiration:_sleepTimer.expiredRevision];
  [self applyPlaybackVolumes];
}

- (void)applyVideoPolicy
{
  for (AVPlayerItemTrack *track in _active.player.currentItem.tracks) {
    if ([track.assetTrack.mediaType isEqual:AVMediaTypeVideo]) { track.enabled = _videoEnabled && _foreground; }
  }
  [self updateVideoViews];
}

- (void)setVideoEnabled:(BOOL)enabled
{
  [self setVideoEnabled:enabled atPosition:NAN];
}
- (void)setVideoEnabled:(BOOL)enabled atPosition:(double)positionMs
{
  [self updateSleepTimer];
  if (_sleepTimer.blocked) { return; }
  if (!_active || _endedAttempt || [_logicalSource[@"kind"] isEqual:@"reel"]) { return; }
  [self cancelSwitch];
  _modeSeekPosition = positionMs;
  _initialVideoRequested = NO;
  _videoErrorCode = @"";
  if (enabled == _videoEnabled) { if (!enabled) { [self prepareCover]; } return; }
  if (enabled && (!_foreground || ![_logicalSource[@"videoUrl"] length] ||
      ![@[@"seamless", @"crossfade"] containsObject:_logicalSource[@"videoSwitchMode"]])) {
    _videoErrorCode = @"video_unavailable"; return;
  }
  [self discardVisual];
  if (!enabled && !_activeIsVideo) { _videoEnabled = NO; [self updateVideoViews]; [self prepareCover]; return; }
  [self trimPreloads:0];
  NSMutableDictionary *source = [_logicalSource mutableCopy];
  source[@"url"] = enabled ? source[@"videoUrl"] : source[@"audioOnlyUrl"];
  if (enabled && [source[@"videoSwitchMode"] isEqual:@"seamless"]) { source[@"_videoOnly"] = @YES; }
  _pendingVideo = enabled; _transitioning = YES;
  _pendingMode = [self prepare:source URL:nil];
  if (!_pendingMode) { [self visualSwitchFailed:@"video_unavailable" httpStatus:0]; return; }
  NSUInteger revision = ++_switchRevision;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
    if (self->_switchRevision == revision && self->_transitioning) { [self visualSwitchFailed:@"video_timeout" httpStatus:0]; }
  });
  [self pendingReady];
}

- (double)canonicalPosition
{
  double position = _active ? CMTimeGetSeconds(_active.player.currentTime) : 0;
  if (_activeIsVideo) { position -= [_logicalSource[@"videoOffsetMs"] doubleValue] / 1000.0; }
  return isfinite(position) ? fmax(position, 0) : 0;
}

- (void)cancelSwitch
{
  if (_transitioning && !_videoErrorCode.length) { _videoErrorCode = @"video_switch_interrupted"; }
  ++_switchRevision;
  [self discard:_pendingMode]; _pendingMode = nil; _transitioning = NO; _fading = NO;
  [self applyPlaybackVolumes];
}
- (void)visualSwitchFailed:(NSString *)code httpStatus:(NSInteger)status
{
  BOOL requiredFallback = _activeIsVideo && !_pendingVideo && _wantsPlayback &&
    CMTimeGetSeconds(_active.player.currentTime) >= CMTimeGetSeconds(_active.player.currentItem.duration) - 0.1;
  _videoErrorCode = code; [self cancelSwitch];
  if (requiredFallback) { [self fail:status == 403 ? @"http" : @"video_unavailable" httpStatus:status]; }
}

- (void)discardVisual
{
  [self discard:_visual]; _visual = nil; _visualKind = nil; _visualSeeking = NO;
  [self updateVideoViews];
}

- (void)prepareCover
{
  if (!_active || _visual || _pendingMode || _coverAttempted || !_foreground || _cellular ||
      !_wantsPlayback || _videoEnabled || _endedAttempt || ![_logicalSource[@"coverLoopUrl"] length]) { return; }
  _coverAttempted = YES;
  [self trimPreloads:0];
  NSMutableDictionary *source = [_logicalSource mutableCopy]; source[@"_resourceUrl"] = source[@"coverLoopUrl"];
  _visual = [self prepare:source URL:nil]; _visualKind = _visual ? @"cover" : nil;
  _visual.player.muted = YES;
  for (AVPlayerItemTrack *track in _visual.player.currentItem.tracks) {
    if ([track.assetTrack.mediaType isEqual:AVMediaTypeAudio]) { track.enabled = NO; }
  }
  [self maintainVisual];
}

- (void)maintainVisual
{
  if (!_visual) { [self prepareCover]; return; }
  if (!_foreground || !_wantsPlayback || _interrupted || _seeking ||
      _active.player.timeControlStatus != AVPlayerTimeControlStatusPlaying) { [_visual.player pause]; return; }
  if (_visual.player.currentItem.status != AVPlayerItemStatusReadyToPlay || _visual.player.status != AVPlayerStatusReadyToPlay) { return; }
  _visual.player.muted = YES;
  for (AVPlayerItemTrack *track in _visual.player.currentItem.tracks) {
    if ([track.assetTrack.mediaType isEqual:AVMediaTypeAudio]) { track.enabled = NO; }
  }
  double position = CMTimeGetSeconds(_visual.player.currentTime);
  double duration = CMTimeGetSeconds(_visual.player.currentItem.duration);
  double target = [_visualKind isEqual:@"seamless"] ? [self canonicalPosition] + [_logicalSource[@"videoOffsetMs"] doubleValue] / 1000.0 : 0;
  BOOL needsSeek = [_visualKind isEqual:@"cover"] ? isfinite(duration) && position >= duration - 0.08 : fabs(position - target) > 0.15;
  if ([_visualKind isEqual:@"seamless"] && isfinite(duration) && target >= duration) {
    _videoErrorCode = @"video_unavailable"; _videoEnabled = NO; [self discardVisual]; return;
  }
  if (needsSeek && !_visualSeeking) {
    _visualSeeking = YES; NitomPreparedPlayback *slot = _visual;
    [slot.player seekToTime:CMTimeMakeWithSeconds(fmax(target, 0), 1000) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(BOOL finished) {
      dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_visual != slot) { return; } self->_visualSeeking = NO;
        if (finished && self->_foreground && self->_wantsPlayback && !self->_interrupted) { [slot.player play]; }
      });
    }];
  } else if (!_visualSeeking) { [_visual.player play]; }
}

- (void)pendingReady
{
  NitomPreparedPlayback *slot = _pendingMode;
  if (!slot || slot.priming || slot.player.currentItem.status != AVPlayerItemStatusReadyToPlay || slot.player.status != AVPlayerStatusReadyToPlay) { return; }
  slot.priming = YES;
  NSUInteger revision = _switchRevision;
  double canonical = isfinite(_modeSeekPosition) ? _modeSeekPosition / 1000.0 : [self canonicalPosition];
  double target = canonical + (_pendingVideo ? [_logicalSource[@"videoOffsetMs"] doubleValue] / 1000.0 : 0);
  double duration = CMTimeGetSeconds(slot.player.currentItem.duration);
  if (target < 0 || (isfinite(duration) && target >= duration)) {
    [self visualSwitchFailed:@"video_unavailable_at_position" httpStatus:0]; return;
  }
  [slot.player seekToTime:CMTimeMakeWithSeconds(fmax(target, 0), 1000) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(BOOL finished) {
    dispatch_async(dispatch_get_main_queue(), ^{
      if (self->_switchRevision != revision || self->_pendingMode != slot) { return; }
      if (!finished) { [self visualSwitchFailed:@"video_unavailable" httpStatus:0]; return; }
      if (self->_pendingVideo && [self->_logicalSource[@"videoSwitchMode"] isEqual:@"seamless"]) {
        self->_visual = slot; self->_visualKind = @"seamless"; self->_pendingMode = nil;
        self->_transitioning = NO; self->_videoEnabled = YES; slot.player.muted = YES;
        [self maintainVisual]; [self updateVideoViews]; return;
      }
      slot.player.volume = 0; slot.player.muted = self->_muted;
      if (!self->_wantsPlayback) { [self commitSwitch:revision]; return; }
      if ([self mayPlay] && !self->_interrupted) { [slot.player play]; }
      [self waitForSwitchPlayback:revision alignments:0];
    });
  }];
}

- (void)waitForSwitchPlayback:(NSUInteger)revision alignments:(NSUInteger)alignments
{
  if (_switchRevision != revision || !_pendingMode || !_transitioning) { return; }
  if (_pendingMode.player.timeControlStatus != AVPlayerTimeControlStatusPlaying) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 16 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
      [self waitForSwitchPlayback:revision alignments:alignments];
    }); return;
  }
  double target = (isfinite(_modeSeekPosition) ? _modeSeekPosition / 1000.0 : [self canonicalPosition]) +
    (_pendingVideo ? [_logicalSource[@"videoOffsetMs"] doubleValue] / 1000.0 : 0);
  if (fabs(CMTimeGetSeconds(_pendingMode.player.currentTime) - target) > 0.15) {
    if (alignments >= 2) { [self visualSwitchFailed:@"video_alignment" httpStatus:0]; return; }
    NitomPreparedPlayback *slot = _pendingMode; [slot.player pause];
    [slot.player seekToTime:CMTimeMakeWithSeconds(fmax(target, 0), 1000) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(BOOL finished) {
      dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_switchRevision != revision || self->_pendingMode != slot) { return; }
        if (!finished) { [self visualSwitchFailed:@"video_unavailable" httpStatus:0]; return; }
        [slot.player play]; [self waitForSwitchPlayback:revision alignments:alignments + 1];
      });
    }]; return;
  }
  _fading = YES; _fadeWall = CACurrentMediaTime(); [self fadeSwitch:revision];
}

- (void)fadeSwitch:(NSUInteger)revision
{
  [self updateSleepTimer];
  if (_switchRevision != revision || !_pendingMode || !_fading) { return; }
  if (_wantsPlayback && _pendingMode.player.timeControlStatus != AVPlayerTimeControlStatusPlaying) {
    [self visualSwitchFailed:@"video_buffering" httpStatus:0]; return;
  }
  double amount = fmin((CACurrentMediaTime() - _fadeWall) / 0.24, 1);
  [self applyPlaybackVolumes];
  if (amount >= 1) { [self commitSwitch:revision]; return; }
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 16 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [self fadeSwitch:revision]; });
}

- (void)commitSwitch:(NSUInteger)revision
{
  [self updateSleepTimer];
  if (_switchRevision != revision || !_pendingMode) { return; }
  NitomPreparedPlayback *next = _pendingMode; BOOL video = _pendingVideo;
  _pendingMode = nil; _transitioning = NO; _fading = NO;
  [self detachActive];
  _active = next; _activeIsVideo = video; _videoEnabled = video; _initialPositionApplied = YES;
  ++_seekRevision; next.player.muted = _muted; [self applyPlaybackVolumes];
  _status = @"ready";
  [self resetClock]; [self installActiveObservers]; [self playIfAllowed];
  if (!video) { _coverAttempted = NO; [self prepareCover]; }
  [self updateVideoViews]; [self updateNowPlaying];
}

- (void)setForeground:(BOOL)foreground
{
  _requestedForeground = foreground;
  [self applyForegroundPolicy];
}

- (void)applyForegroundPolicy
{
  [self updateSleepTimer];
  // A delayed JS foreground=true must never override the actual native background state.
  _foreground = _requestedForeground && UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
  if (!_foreground) { [self cancelSwitch]; if ([_visualKind isEqual:@"cover"]) { [self discardVisual]; } }
  [self checkpoint];
  [self applyVideoPolicy];
  if (![self mayPlay]) { [self sampleClock]; [_active.player pause]; [self resetClock]; [self deactivateAudio]; }
  else { [self playIfAllowed]; }
  [self maintainVisual];
}

- (void)deactivateAudio
{
  if (!_audioActive) { return; }
  [AVAudioSession.sharedInstance setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:nil];
  _audioActive = NO;
}

- (void)checkpoint
{
  if (!_active || !_reportingContext) { return; }
  [self sampleClock];
  [NitomPlaybackRecovery.shared writeContext:_reportingContext playedMs:_playedMs revision:_reportingRevision];
  _lastCheckpointWall = CACurrentMediaTime();
}

- (void)resetClock
{
  _lastWall = CACurrentMediaTime();
  _lastPosition = _active ? CMTimeGetSeconds(_active.player.currentTime) : 0;
  _lastPlaying = _active && !_seeking && _active.player.rate > 0 &&
    _active.player.timeControlStatus == AVPlayerTimeControlStatusPlaying;
}

- (void)sampleClock
{
  double wall = CACurrentMediaTime();
  double position = _active ? CMTimeGetSeconds(_active.player.currentTime) : 0;
  BOOL playing = _active && !_seeking && _active.player.rate > 0 &&
    _active.player.timeControlStatus == AVPlayerTimeControlStatusPlaying;
  _playedMs += NitomPlaybackElapsed(_lastPosition, position, wall - _lastWall, _lastPlaying && playing) * 1000;
  _lastWall = wall;
  _lastPosition = position;
  _lastPlaying = playing;
}

- (NSInteger)HTTPStatus:(AVPlayerItem *)item
{
  for (AVPlayerItemErrorLogEvent *event in item.errorLog.events.reverseObjectEnumerator) {
    if (event.errorStatusCode >= 400 && event.errorStatusCode <= 599) { return event.errorStatusCode; }
  }
  return 0;
}

- (void)failForItem:(AVPlayerItem *)item
{
  NSInteger status = [self HTTPStatus:item];
  [self fail:status ? @"http" : @"playback" httpStatus:status];
}

- (void)fail:(NSString *)errorCode httpStatus:(NSInteger)status
{
  [self sampleClock];
  [self cancelSwitch]; [_visual.player pause];
  _wantsPlayback = NO;
  [_active.player pause];
  _status = @"error";
  _errorCode = errorCode;
  _httpStatus = status;
  [self resetClock];
  [self deactivateAudio];
  [self checkpoint];
  [self updateNowPlaying];
}

- (NSDictionary *)snapshot
{
  [self updateSleepTimer];
  [self sampleClock];
  double position = [self canonicalPosition];
  double duration = [_logicalSource[@"durationMs"] doubleValue] / 1000.0;
  double buffered = 0;
  for (NSValue *value in _active.player.currentItem.loadedTimeRanges) {
    CMTimeRange range = value.CMTimeRangeValue;
    double start = CMTimeGetSeconds(range.start) - (_activeIsVideo ? [_logicalSource[@"videoOffsetMs"] doubleValue] / 1000.0 : 0);
    double end = start + CMTimeGetSeconds(range.duration);
    if (isfinite(position) && start <= position + 0.1 && end >= position) { buffered = fmax(buffered, end); }
  }
  BOOL coverVisible = NO;
  for (NitomVideoView *view in _views) {
    AVPlayerLayer *layer = (AVPlayerLayer *)view.layer;
    if ([_visualKind isEqual:@"cover"] && layer.player == _visual.player && layer.readyForDisplay) { coverVisible = YES; }
  }
  NSString *status = _active && _sleepTimer.blocked && !_endedAttempt && ![_status isEqual:@"error"] ? @"paused" : _status;
  return @{@"id": _active.source[@"id"] ?: @"", @"status": status,
           @"positionMs": @(isfinite(position) ? fmax(position * 1000, 0) : 0),
           @"durationMs": @(isfinite(duration) ? fmax(duration * 1000, 0) : 0),
           @"bufferedMs": @(buffered * 1000), @"playedMs": @(_playedMs), @"muted": @(_muted),
           @"errorCode": _errorCode, @"httpStatus": @(_httpStatus), @"startupMs": @(_startupMs),
           @"generation": @(_generation), @"videoEnabled": @(_videoEnabled), @"transitioning": @(_transitioning),
           @"coverVisible": @(coverVisible && _foreground && _wantsPlayback), @"videoErrorCode": _videoErrorCode ?: @"",
           @"sleepMode": _sleepTimer.mode, @"sleepRemainingMs": @([_sleepTimer remainingAt:NitomSleepNowMs() positionMs:position * 1000]),
           @"sleepDeadlineEpochMs": @(_sleepTimer.deadlineEpochMs), @"sleepDurationMs": @(_sleepTimer.durationMs),
           @"sleepFadeOut": @(_sleepTimer.fadeOut), @"sleepExpired": @(_sleepTimer.blocked), @"sleepExpiredRevision": @(_sleepTimer.expiredRevision)};
}

- (void)registerView:(NitomVideoView *)view { [_views addObject:view]; [self updateVideoViews]; }
- (UIImage *)shareFrameForItem:(NSString *)itemId mediaVersion:(double)mediaVersion generation:(double)generation
{
  NSAssert(NSThread.isMainThread, @"Playback state requires the main queue");
  if (!isfinite(generation) || generation < 0 || floor(generation) != generation || generation != _generation ||
      !isfinite(mediaVersion) || mediaVersion < 1 || floor(mediaVersion) != mediaVersion ||
      !_foreground || UIApplication.sharedApplication.applicationState != UIApplicationStateActive ||
      !_videoEnabled || _transitioning || _seeking || _endedAttempt ||
      ![_logicalSource[@"id"] isEqual:itemId] || !_active || [_status isEqual:@"error"]) { return nil; }
  NSString *versionPath = [NSString stringWithFormat:@"/%@/v%.0f/", itemId, mediaVersion];
  BOOL sameVersion = NO;
  for (NSString *key in @[@"url", @"audioOnlyUrl", @"videoUrl"]) {
    NSURL *url = [NSURL URLWithString:_logicalSource[key] ?: @""];
    if ([url.path containsString:versionPath]) { sameVersion = YES; break; }
  }
  if (!sameVersion) { return nil; }
  NitomPreparedPlayback *slot = [_visualKind isEqual:@"seamless"] ? _visual : (_activeIsVideo ? _active : nil);
  if (!slot || slot.player.currentItem.status != AVPlayerItemStatusReadyToPlay) { return nil; }
  BOOL visible = NO;
  for (NitomVideoView *view in _views) {
    AVPlayerLayer *layer = (AVPlayerLayer *)view.layer;
    if ([view.surfaceRole isEqual:@"main"] && [view.itemId isEqual:itemId] && view.window &&
        !view.hidden && view.alpha > 0 && layer.player == slot.player && layer.readyForDisplay &&
        CGRectIntersectsRect([view convertRect:view.bounds toView:view.window], view.window.bounds)) { visible = YES; break; }
  }
  if (!visible || !slot.shareOutput) { return nil; }
  CMTime time = slot.player.currentTime;
  if (!CMTIME_IS_NUMERIC(time)) { return nil; }
  if (slot.shareFrame && CMTIME_IS_NUMERIC(slot.shareFrameTime) &&
      fabs(CMTimeGetSeconds(CMTimeSubtract(time, slot.shareFrameTime))) < 0.001) { return slot.shareFrame; }
  CVPixelBufferRef pixels = [slot.shareOutput copyPixelBufferForItemTime:time itemTimeForDisplay:NULL];
  if (!pixels) { return nil; }
  size_t width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels);
  if (!width || !height || width > 8192 || height > 8192 || width * height > 16777216) { CVPixelBufferRelease(pixels); return nil; }
  CIImage *image = [CIImage imageWithCVPixelBuffer:pixels];
  AVAssetTrack *track = [slot.player.currentItem.asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
  if (track) { image = [image imageByApplyingTransform:track.preferredTransform]; }
  CIContext *context = [CIContext contextWithOptions:nil];
  CGImageRef frame = [context createCGImage:image fromRect:image.extent];
  UIImage *result = frame ? [UIImage imageWithCGImage:frame] : nil;
  if (frame) { CGImageRelease(frame); }
  CVPixelBufferRelease(pixels);
  slot.shareFrame = result; slot.shareFrameTime = result ? time : kCMTimeInvalid;
  return result;
}
- (void)unregisterView:(NitomVideoView *)view { [_views removeObject:view]; [self updateVideoViews]; }
- (void)updateVideoViews
{
  NitomVideoView *chosen = nil; NitomVideoView *cover = nil;
  AVPlayer *mainPlayer = [_visualKind isEqual:@"seamless"] ? _visual.player : _active.player;
  for (NitomVideoView *view in _views) {
    if (_foreground && view.window && !view.hidden &&
        [view.itemId isEqual:_active.source[@"id"]] &&
        CGRectIntersectsRect([view convertRect:view.bounds toView:view.window], view.window.bounds)) {
      if ([view.surfaceRole isEqual:@"cover"] && [_visualKind isEqual:@"cover"]) { cover = view; }
      else if (_videoEnabled && [view.surfaceRole isEqual:@"main"] && view.alpha > 0) { chosen = view; }
    }
  }
  for (NitomVideoView *view in _views) {
    AVPlayer *expected = view == chosen ? mainPlayer : view == cover ? _visual.player : nil;
    if (((AVPlayerLayer *)view.layer).player != expected) { ((AVPlayerLayer *)view.layer).player = expected; }
  }
}

- (void)installRemoteControls
{
  if (_remoteTargets.count) { return; }
  MPRemoteCommandCenter *center = MPRemoteCommandCenter.sharedCommandCenter;
  center.nextTrackCommand.enabled = NO;
  center.previousTrackCommand.enabled = NO;
  __weak NitomPlaybackEngine *weakSelf = self;
  NSArray<MPRemoteCommand *> *commands = @[center.playCommand, center.pauseCommand, center.togglePlayPauseCommand,
                                         center.changePlaybackPositionCommand, center.skipForwardCommand, center.skipBackwardCommand];
  center.skipForwardCommand.preferredIntervals = @[@15];
  center.skipBackwardCommand.preferredIntervals = @[@15];
  for (MPRemoteCommand *command in commands) {
    command.enabled = YES;
    id token = [command addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
      dispatch_async(dispatch_get_main_queue(), ^{
        NitomPlaybackEngine *engine = weakSelf;
        if (!engine || !engine->_active) { return; }
        if (command == center.playCommand) { [engine acknowledgeSleepTimerFromTransport]; [engine play]; }
        else if (command == center.pauseCommand) { [engine pause]; }
        else if (command == center.togglePlayPauseCommand) {
          if (engine->_wantsPlayback) { [engine pause]; } else { [engine acknowledgeSleepTimerFromTransport]; [engine play]; }
        } else if ([event isKindOfClass:MPChangePlaybackPositionCommandEvent.class]) {
          [engine seekTo:((MPChangePlaybackPositionCommandEvent *)event).positionTime * 1000];
        } else if ([event isKindOfClass:MPSkipIntervalCommandEvent.class]) {
          double direction = command == center.skipForwardCommand ? 1 : -1;
          [engine seekTo:([engine canonicalPosition] + direction * ((MPSkipIntervalCommandEvent *)event).interval) * 1000];
        }
      });
      return MPRemoteCommandHandlerStatusSuccess;
    }];
    [_remoteTargets addObject:@{@"command": command, @"token": token}];
  }
}

- (void)updateNowPlaying
{
  _lastNowPlayingWall = CACurrentMediaTime();
  if (!_active || [_status isEqual:@"error"]) { MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo = nil; return; }
  double duration = [_logicalSource[@"durationMs"] doubleValue] / 1000.0;
  double position = [self canonicalPosition];
  MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo = @{
    MPMediaItemPropertyTitle: _active.source[@"title"] ?: @"",
    MPMediaItemPropertyArtist: _active.source[@"artist"] ?: @"",
    MPMediaItemPropertyPlaybackDuration: @(isfinite(duration) ? fmax(duration, 0) : 0),
    MPNowPlayingInfoPropertyElapsedPlaybackTime: @(isfinite(position) ? fmax(position, 0) : 0),
    MPNowPlayingInfoPropertyPlaybackRate: @(_active.player.rate), MPNowPlayingInfoPropertyIsLiveStream: @NO,
  };
}

- (void)interruption:(NSNotification *)note
{
  NSDictionary *info = note.userInfo;
  dispatch_async(dispatch_get_main_queue(), ^{
    if ([info[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue] == AVAudioSessionInterruptionTypeBegan) {
      [self sampleClock]; [self checkpoint]; self->_interrupted = YES; self->_audioActive = NO;
      [self cancelSwitch]; [self->_visual.player pause]; [self->_active.player pause]; [self resetClock];
    } else {
      self->_interrupted = NO;
      if (([info[AVAudioSessionInterruptionOptionKey] unsignedIntegerValue] & AVAudioSessionInterruptionOptionShouldResume) == 0) {
        self->_wantsPlayback = NO;
      }
      [self playIfAllowed];
    }
    [self updateNowPlaying];
  });
}
- (void)routeChanged:(NSNotification *)note
{
  if ([note.userInfo[AVAudioSessionRouteChangeReasonKey] unsignedIntegerValue] == AVAudioSessionRouteChangeReasonOldDeviceUnavailable) {
    dispatch_async(dispatch_get_main_queue(), ^{ [self pause]; });
  }
}
- (void)mediaServicesReset:(NSNotification *)note
{
  dispatch_async(dispatch_get_main_queue(), ^{ if (self->_active) { [self fail:@"media_services_reset" httpStatus:0]; } });
}
- (void)background:(NSNotification *)note { [self applyForegroundPolicy]; [self trimPreloads:0]; }
- (void)foreground:(NSNotification *)note { [self applyForegroundPolicy]; }
- (void)memoryWarning:(NSNotification *)note { [self trimPreloads:0]; }

- (void)releasePlayback
{
  _wantsPlayback = NO;
  [self cancelSwitch]; [self discardVisual];
  [self detachActive];
  [_sleepTimer clear]; ++_sleepTimerScheduleRevision;
  [self trimPreloads:0];
  if (_pathMonitor) { nw_path_monitor_cancel(_pathMonitor); _pathMonitor = nil; }
  ++_networkRevision;
  for (NSDictionary *entry in _remoteTargets) {
    MPRemoteCommand *command = entry[@"command"];
    [command removeTarget:entry[@"token"]]; command.enabled = NO;
  }
  [_remoteTargets removeAllObjects];
  MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo = nil;
  [self deactivateAudio];
  ++_generation;
  ++_seekRevision;
  _wantsPlayback = NO;
  _interrupted = NO;
  _playedMs = 0;
  _reportingContext = nil;
  _startupMs = -1;
  _status = @"idle";
  _errorCode = @"";
  _httpStatus = 0;
  _logicalSource = nil; _cacheOwner = nil; _videoEnabled = NO; _videoErrorCode = @"";
  [self resetClock];
}
@end

@implementation NitomPlayback
RCT_EXPORT_MODULE(NitomPlayback)
+ (BOOL)requiresMainQueueSetup { return NO; }

- (void)load:(JS::NativePlayback::NativePlaybackSource &)source autoplay:(BOOL)autoplay positionMs:(double)positionMs
     resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  // Copy codegen's transient struct before crossing queues.
  NSMutableDictionary *value = [@{@"id": source.id_(), @"kind": source.kind(), @"url": source.url(),
    @"title": source.title(), @"artist": source.artist(), @"artworkUrl": source.artworkUrl(),
    @"tokenValue": source.tokenValue(), @"tokenExpiresAt": source.tokenExpiresAt(),
    @"scopePrefix": source.scopePrefix(), @"mediaOrigin": source.mediaOrigin(),
    @"maxVideoHeight": @(source.maxVideoHeight()), @"loop": @(source.loop()), @"reportingContext": source.reportingContext(),
    @"audioOnlyUrl": source.audioOnlyUrl(), @"videoUrl": source.videoUrl(), @"videoSwitchMode": source.videoSwitchMode(),
    @"videoOffsetMs": @(source.videoOffsetMs()), @"videoEnabled": @(source.videoEnabled()),
    @"coverLoopUrl": source.coverLoopUrl(), @"durationMs": @(source.durationMs())} mutableCopy];
  if (NitomPlaybackURL(value, NULL)) {
    NSDictionary *context = NitomPlaybackReportingContext(value[@"reportingContext"], value[@"id"], value[@"kind"]);
    value[@"_recoveryRevision"] = @([NitomPlaybackRecovery.shared registerContext:context]);
    value[@"_cacheEpoch"] = @([NitomMediaCache.shared registerOwner:context[@"owner"]]);
  }
  dispatch_async(dispatch_get_main_queue(), ^{
    NitomPlaybackEngine *engine = NitomPlaybackEngine.shared;
    [engine load:value autoplay:autoplay positionMs:positionMs];
    NSDictionary *snapshot = [engine snapshot];
    if ([snapshot[@"status"] isEqual:@"error"]) { reject(snapshot[@"errorCode"], @"The media source could not be prepared", nil); }
    else { resolve(nil); }
  });
}
- (void)setPreloads:(NSArray *)sources limit:(double)limit resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  dispatch_async(dispatch_get_main_queue(), ^{
    NSString *code = nil;
    if (![NitomPlaybackEngine.shared setPreloads:sources limit:limit errorCode:&code]) {
      reject(code ?: @"invalid_source", @"A preparation source was invalid", nil);
    } else { resolve(nil); }
  });
}
- (void)play:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{ dispatch_async(dispatch_get_main_queue(), ^{ [NitomPlaybackEngine.shared play]; resolve(nil); }); }
- (void)pause:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{ dispatch_async(dispatch_get_main_queue(), ^{ [NitomPlaybackEngine.shared pause]; resolve(nil); }); }
- (void)seekTo:(double)positionMs resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{ dispatch_async(dispatch_get_main_queue(), ^{ [NitomPlaybackEngine.shared seekTo:positionMs]; resolve(nil); }); }
- (void)setMuted:(BOOL)muted resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{ dispatch_async(dispatch_get_main_queue(), ^{ [NitomPlaybackEngine.shared setMuted:muted]; resolve(nil); }); }
- (void)setVideoEnabled:(BOOL)enabled resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{ dispatch_async(dispatch_get_main_queue(), ^{ [NitomPlaybackEngine.shared setVideoEnabled:enabled]; resolve(nil); }); }
- (void)setForeground:(BOOL)foreground resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{ dispatch_async(dispatch_get_main_queue(), ^{ [NitomPlaybackEngine.shared setForeground:foreground]; resolve(nil); }); }
- (void)setSleepTimer:(NSString *)mode durationMs:(double)durationMs fadeOut:(BOOL)fadeOut resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  dispatch_async(dispatch_get_main_queue(), ^{
    if ([NitomPlaybackEngine.shared setSleepTimerMode:mode durationMs:durationMs fadeOut:fadeOut]) { resolve(nil); }
    else { reject(@"invalid_sleep_timer", @"The sleep timer request is invalid", nil); }
  });
}
- (void)setSleepTimerFade:(BOOL)enabled resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{ dispatch_async(dispatch_get_main_queue(), ^{ [NitomPlaybackEngine.shared setSleepTimerFade:enabled]; resolve(nil); }); }
- (void)acknowledgeSleepTimerExpiration:(double)expectedExpiredRevision resolve:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{ dispatch_async(dispatch_get_main_queue(), ^{ [NitomPlaybackEngine.shared acknowledgeSleepTimerExpiration:expectedExpiredRevision]; resolve(nil); }); }
- (void)getSnapshot:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{ dispatch_async(dispatch_get_main_queue(), ^{ resolve([NitomPlaybackEngine.shared snapshot]); }); }
- (void)release:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{ dispatch_async(dispatch_get_main_queue(), ^{ [NitomPlaybackEngine.shared releasePlayback]; resolve(nil); }); }
- (NSString *)getRecoveryCheckpoint { return [NitomPlaybackRecovery.shared checkpoint]; }
- (void)clearRecoveryCheckpoint:(NSString *)attemptId
{
  [NitomPlaybackRecovery.shared clear:attemptId];
  if (!attemptId.length) { [NitomMediaCache.shared clearForSignOut]; }
}
- (void)invalidate
{ dispatch_async(dispatch_get_main_queue(), ^{ [NitomPlaybackEngine.shared releasePlayback]; }); }
- (std::shared_ptr<facebook::react::TurboModule>)getTurboModule:(const facebook::react::ObjCTurboModule::InitParams &)params
{ return std::make_shared<facebook::react::NativePlaybackSpecJSI>(params); }
@end
