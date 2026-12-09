#import "NitomPlayback.h"
#import "NitomPlaybackEngine.h"
#import "NitomPlaybackPolicy.h"
#import "NitomPlaybackRecovery.h"

#import <MediaPlayer/MediaPlayer.h>
#import <Network/Network.h>
#import <QuartzCore/QuartzCore.h>
#import <math.h>

static void *NitomItemStatusContext = &NitomItemStatusContext;
static void *NitomPlayerStatusContext = &NitomPlayerStatusContext;
static void *NitomPreparedPlayerStatusContext = &NitomPreparedPlayerStatusContext;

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
@end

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
  NSInteger _httpStatus;
}

+ (instancetype)shared
{
  static NitomPlaybackEngine *engine;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ engine = [NitomPlaybackEngine new]; });
  return engine;
}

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
  });
  nw_path_monitor_set_queue(_pathMonitor, dispatch_get_main_queue());
  nw_path_monitor_start(_pathMonitor);
}

- (NitomPreparedPlayback *)prepare:(NSDictionary *)source URL:(NSURL *)url
{
  NitomPreparedPlayback *slot = [NitomPreparedPlayback new];
  slot.source = source;
  AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
  AVPlayerItem *item = [AVPlayerItem playerItemWithAsset:asset];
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
  [slot.player replaceCurrentItemWithPlayerItem:nil];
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
  NSMutableArray<NSDictionary *> *admitted = [NSMutableArray new];
  NSMutableDictionary<NSString *, NSURL *> *urls = [NSMutableDictionary new];
  for (id source in sources) {
    if (admitted.count >= maximum) { break; }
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
  [self detachActive];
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
  slot.source = source;
  _active = slot;
  slot.player.muted = _muted;
  [slot.player addObserver:self forKeyPath:@"timeControlStatus" options:NSKeyValueObservingOptionNew context:NitomPlayerStatusContext];
  __weak NitomPlaybackEngine *weakSelf = self;
  AVPlayerItem *item = slot.player.currentItem;
  NSUInteger observerGeneration = _generation;
  NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
  id end = [center addObserverForName:AVPlayerItemDidPlayToEndTimeNotification object:item queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
    NitomPlaybackEngine *engine = weakSelf;
    if (!engine || engine->_active.player.currentItem != note.object) { return; }
    [engine sampleClock];
    [engine checkpoint];
    if ([engine->_active.source[@"loop"] boolValue] && engine->_wantsPlayback) { [engine seekTo:0]; }
    else {
      engine->_endedAttempt = ![engine->_active.source[@"loop"] boolValue];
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
  if (item == _active.player.currentItem) {
    if ([_status isEqual:@"error"]) { return; }
    if (item.status == AVPlayerItemStatusFailed) { [self failForItem:item]; return; }
    if (item.status == AVPlayerItemStatusReadyToPlay && !_initialPositionApplied) {
      _initialPositionApplied = YES;
      _status = @"ready";
      [self applyVideoPolicy];
      if (_initialPositionMs > 0) { [self seekTo:_initialPositionMs]; }
      else { [self resetClock]; [self playIfAllowed]; }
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
  return _foreground || [_active.source[@"kind"] isEqual:@"track"] ||
    ([_active.source[@"kind"] isEqual:@"music_video"] && !_videoEnabled);
}

- (void)playIfAllowed
{
  if (_endedAttempt || !_wantsPlayback || _interrupted || _seeking || ![self mayPlay] ||
      _active.player.currentItem.status != AVPlayerItemStatusReadyToPlay || [_status isEqual:@"error"]) { return; }
  NSError *error = nil;
  AVAudioSession *audio = AVAudioSession.sharedInstance;
  if (![audio setCategory:AVAudioSessionCategoryPlayback mode:AVAudioSessionModeDefault options:0 error:&error] ||
      ![audio setActive:YES error:&error]) { [self fail:@"audio_session" httpStatus:0]; return; }
  _audioActive = YES;
  [self resetClock];
  [_active.player play];
}

- (void)play
{
  if (!_active || _endedAttempt || [_status isEqual:@"error"]) { return; }
  _wantsPlayback = YES;
  if ([_status isEqual:@"ended"] && [_active.source[@"loop"] boolValue]) { [self seekTo:0]; }
  else { [self playIfAllowed]; }
}

- (void)pause
{
  [self sampleClock];
  _wantsPlayback = NO;
  [_active.player pause];
  if (_active && ![_status isEqual:@"error"] && ![_status isEqual:@"ended"]) { _status = @"paused"; }
  [self resetClock];
  [self deactivateAudio];
  [self checkpoint];
  [self updateNowPlaying];
}

- (void)seekTo:(double)positionMs
{
  if (!_active || _endedAttempt || !isfinite(positionMs) || [_status isEqual:@"error"]) { return; }
  if (_active.player.currentItem.status != AVPlayerItemStatusReadyToPlay) {
    _initialPositionMs = fmax(positionMs, 0); return;
  }
  [self sampleClock];
  _seeking = YES;
  [_active.player pause];
  [_active.player.currentItem cancelPendingSeeks];
  NSUInteger revision = ++_seekRevision;
  NSUInteger generation = _generation;
  double duration = CMTimeGetSeconds(_active.player.currentItem.duration);
  double target = fmax(positionMs / 1000.0, 0);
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
      }
    });
  }];
}

- (void)setMuted:(BOOL)muted { _muted = muted; _active.player.muted = muted; }

- (void)applyVideoPolicy
{
  for (AVPlayerItemTrack *track in _active.player.currentItem.tracks) {
    if ([track.assetTrack.mediaType isEqual:AVMediaTypeVideo]) { track.enabled = _videoEnabled && _foreground; }
  }
  [self updateVideoViews];
}

- (void)setVideoEnabled:(BOOL)enabled
{
  _videoEnabled = enabled;
  [self applyVideoPolicy];
  if (![self mayPlay]) { [self sampleClock]; [self checkpoint]; [_active.player pause]; [self resetClock]; [self deactivateAudio]; }
  else { [self playIfAllowed]; }
}

- (void)setForeground:(BOOL)foreground
{
  _requestedForeground = foreground;
  [self applyForegroundPolicy];
}

- (void)applyForegroundPolicy
{
  // A delayed JS foreground=true must never override the actual native background state.
  _foreground = _requestedForeground && UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
  [self checkpoint];
  [self applyVideoPolicy];
  if (![self mayPlay]) { [self sampleClock]; [_active.player pause]; [self resetClock]; [self deactivateAudio]; }
  else { [self playIfAllowed]; }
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
  [self sampleClock];
  double position = _active ? CMTimeGetSeconds(_active.player.currentTime) : 0;
  double duration = _active ? CMTimeGetSeconds(_active.player.currentItem.duration) : 0;
  double buffered = 0;
  for (NSValue *value in _active.player.currentItem.loadedTimeRanges) {
    CMTimeRange range = value.CMTimeRangeValue;
    double start = CMTimeGetSeconds(range.start);
    double end = start + CMTimeGetSeconds(range.duration);
    if (isfinite(position) && start <= position + 0.1 && end >= position) { buffered = fmax(buffered, end); }
  }
  return @{@"id": _active.source[@"id"] ?: @"", @"status": _status,
           @"positionMs": @(isfinite(position) ? fmax(position * 1000, 0) : 0),
           @"durationMs": @(isfinite(duration) ? fmax(duration * 1000, 0) : 0),
           @"bufferedMs": @(buffered * 1000), @"playedMs": @(_playedMs), @"muted": @(_muted),
           @"errorCode": _errorCode, @"httpStatus": @(_httpStatus), @"startupMs": @(_startupMs),
           @"generation": @(_generation)};
}

- (void)registerView:(NitomVideoView *)view { [_views addObject:view]; [self updateVideoViews]; }
- (void)unregisterView:(NitomVideoView *)view { [_views removeObject:view]; [self updateVideoViews]; }
- (void)updateVideoViews
{
  NitomVideoView *chosen = nil;
  for (NitomVideoView *view in _views) {
    if (_videoEnabled && _foreground && view.window && !view.hidden && view.alpha > 0 &&
        [view.itemId isEqual:_active.source[@"id"]] &&
        CGRectIntersectsRect([view convertRect:view.bounds toView:view.window], view.window.bounds)) { chosen = view; }
  }
  for (NitomVideoView *view in _views) {
    if (view != chosen && ((AVPlayerLayer *)view.layer).player) { ((AVPlayerLayer *)view.layer).player = nil; }
  }
  if (((AVPlayerLayer *)chosen.layer).player != _active.player) { ((AVPlayerLayer *)chosen.layer).player = _active.player; }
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
        if (command == center.playCommand) { [engine play]; }
        else if (command == center.pauseCommand) { [engine pause]; }
        else if (command == center.togglePlayPauseCommand) {
          if (engine->_wantsPlayback) { [engine pause]; } else { [engine play]; }
        } else if ([event isKindOfClass:MPChangePlaybackPositionCommandEvent.class]) {
          [engine seekTo:((MPChangePlaybackPositionCommandEvent *)event).positionTime * 1000];
        } else if ([event isKindOfClass:MPSkipIntervalCommandEvent.class]) {
          double direction = command == center.skipForwardCommand ? 1 : -1;
          [engine seekTo:(CMTimeGetSeconds(engine->_active.player.currentTime) + direction * ((MPSkipIntervalCommandEvent *)event).interval) * 1000];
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
  double duration = CMTimeGetSeconds(_active.player.currentItem.duration);
  double position = CMTimeGetSeconds(_active.player.currentTime);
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
      [self sampleClock]; [self checkpoint]; self->_interrupted = YES; self->_audioActive = NO; [self->_active.player pause]; [self resetClock];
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
  [self detachActive];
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
    @"maxVideoHeight": @(source.maxVideoHeight()), @"loop": @(source.loop()), @"reportingContext": source.reportingContext()} mutableCopy];
  if (NitomPlaybackURL(value, NULL)) {
    NSDictionary *context = NitomPlaybackReportingContext(value[@"reportingContext"], value[@"id"], value[@"kind"]);
    value[@"_recoveryRevision"] = @([NitomPlaybackRecovery.shared registerContext:context]);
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
- (void)getSnapshot:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{ dispatch_async(dispatch_get_main_queue(), ^{ resolve([NitomPlaybackEngine.shared snapshot]); }); }
- (void)release:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{ dispatch_async(dispatch_get_main_queue(), ^{ [NitomPlaybackEngine.shared releasePlayback]; resolve(nil); }); }
- (NSString *)getRecoveryCheckpoint { return [NitomPlaybackRecovery.shared checkpoint]; }
- (void)clearRecoveryCheckpoint:(NSString *)attemptId { [NitomPlaybackRecovery.shared clear:attemptId]; }
- (void)invalidate
{ dispatch_async(dispatch_get_main_queue(), ^{ [NitomPlaybackEngine.shared releasePlayback]; }); }
- (std::shared_ptr<facebook::react::TurboModule>)getTurboModule:(const facebook::react::ObjCTurboModule::InitParams &)params
{ return std::make_shared<facebook::react::NativePlaybackSpecJSI>(params); }
@end
