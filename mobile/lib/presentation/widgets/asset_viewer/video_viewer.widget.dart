import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/extensions/platform_extensions.dart';
import 'package:immich_mobile/providers/asset_viewer/asset_viewer.provider.dart';
import 'package:immich_mobile/providers/asset_viewer/video_player_provider.dart';
import 'package:immich_mobile/providers/cast.provider.dart';
import 'package:immich_mobile/providers/infrastructure/asset.provider.dart';
import 'package:immich_mobile/providers/infrastructure/settings.provider.dart';
import 'package:immich_mobile/providers/infrastructure/storage.provider.dart';
import 'package:immich_mobile/services/api.service.dart';
import 'package:logging/logging.dart';
import 'package:native_video_player/native_video_player.dart';

class NativeVideoViewer extends ConsumerStatefulWidget {
  final BaseAsset asset;
  final String? localFilePath;
  final bool isCurrent;
  final Widget image;

  /// Overrides the user's configured loop video setting
  final bool? loopOverride;

  const NativeVideoViewer({
    super.key,
    required this.asset,
    this.localFilePath,
    required this.image,
    this.isCurrent = false,
    this.loopOverride,
  });

  @override
  ConsumerState<NativeVideoViewer> createState() => NativeVideoViewerState();
}

class NativeVideoViewerState extends ConsumerState<NativeVideoViewer> with WidgetsBindingObserver {
  static final _log = Logger('NativeVideoViewer');

  NativeVideoPlayerController? _controller;
  @visibleForTesting
  late final Future<VideoSource?> videoSource;
  final Stopwatch _positionUpdateClock = Stopwatch()..start();
  Duration _lastPositionUpdate = Duration.zero;
  bool _isVideoReady = false;
  bool _showMotionVideo = false;
  bool _resetMotionVideoAfterFade = false;
  bool _isStoppingAtStillFrame = false;
  bool _waitingForMotionPreviewStart = false;
  bool _hasRenderedFirstFrame = false;
  bool _isStartingMotionPreview = false;
  bool _hasPreparedMotionPreviewFrame = false;
  bool _needsMotionPreviewRestart = false;
  Future<void>? _motionPreviewPreparation;
  Completer<void>? _firstFrameWaiter;
  Duration? _motionPhotoStillTime;
  Duration? _motionPreviewStart;
  Future<Duration?>? _motionPhotoStillTimeFuture;
  bool _shouldPlayOnForeground = true;
  bool _isRouteCurrent = true;

  VideoPlayerNotifier get _notifier => ref.read(videoPlayerProvider(widget.asset.id).notifier);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    videoSource = _createSource();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final routeCurrent = ModalRoute.of(context)?.isCurrent ?? true;
    if (_isRouteCurrent == routeCurrent) {
      return;
    }

    _isRouteCurrent = routeCurrent;
    if (!routeCurrent) {
      if (widget.asset.isMotionPhoto && _controller != null) {
        _needsMotionPreviewRestart = true;
        unawaited(_notifier.pause());
      }
      return;
    }

    if (widget.asset.isMotionPhoto && widget.isCurrent && _controller?.videoSource != null) {
      _isStoppingAtStillFrame = false;
      // Preserve a frame that was already prepared before this route became
      // current. Re-covering it here causes a visible still-photo flash when
      // returning to an already-warmed Motion Photo.
      _showMotionVideo = _hasPreparedMotionPreviewFrame;
      unawaited(_startMotionPreview());
    }
  }

  @override
  void didUpdateWidget(NativeVideoViewer oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (widget.isCurrent == oldWidget.isCurrent) {
      return;
    }

    if (!widget.isCurrent) {
      if (_controller != null) {
        if (widget.asset.isMotionPhoto && _hasPreparedMotionPreviewFrame) {
          _needsMotionPreviewRestart = true;
        }
        unawaited(_notifier.pause());
      }
      return;
    }

    if (widget.asset.isMotionPhoto) {
      _isStoppingAtStillFrame = false;
      // A neighboring page may already have decoded the exact preview frame.
      // Promote that frame immediately instead of briefly restoring the cover.
      _showMotionVideo = _hasPreparedMotionPreviewFrame && !_needsMotionPreviewRestart;
    }

    if (_controller == null) {
      return;
    }

    // Start the preview immediately when this page becomes current.
    if (widget.asset.isMotionPhoto && _controller?.videoSource != null) {
      unawaited(_startMotionPreview());
    } else {
      unawaited(_loadVideo());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _removeListeners();
    super.dispose();
  }

  @override
  Future<void> didChangeAppLifecycleState(AppLifecycleState state) async {
    switch (state) {
      case AppLifecycleState.resumed:
        if (_shouldPlayOnForeground && widget.isCurrent && _isRouteCurrent) {
          await _notifier.play();
        }
      case AppLifecycleState.paused:
        _shouldPlayOnForeground = await _controller?.isPlaying() ?? true;
        if (_shouldPlayOnForeground && mounted) {
          await _notifier.pause();
        }
      default:
    }
  }

  Future<VideoSource?> _createSource() async {
    if (!mounted) {
      return null;
    }

    final videoAsset = await ref.read(assetServiceProvider).getAsset(widget.asset) ?? widget.asset;
    if (!mounted) {
      return null;
    }

    try {
      final storageRepository = ref.read(storageRepositoryProvider);
      final localFilePath = widget.localFilePath;
      if (localFilePath != null) {
        final file = File(localFilePath);
        // ignore: avoid_slow_async_io
        if (!await file.exists()) {
          throw Exception('No file found for the video');
        }

        return await VideoSource.init(
          path: CurrentPlatform.isAndroid ? file.uri.toString() : file.path,
          type: VideoSourceType.file,
        );
      }

      // Attempt to retrieve LocalAsset, falling back to remote if it cannot be found
      final localAsset = await _localPlaybackAsset(videoAsset);

      if (localAsset != null) {
        final file = localAsset.isMotionPhoto
            ? await storageRepository.getMotionFileForAsset(localAsset)
            : await storageRepository.getFileForAsset(localAsset.id);

        if (!mounted) {
          return null;
        }

        // Pass a file:// URI so Android's Uri.parse doesn't
        // interpret characters like '#' as fragment identifiers.
        if (file != null) {
          return await VideoSource.init(
            path: CurrentPlatform.isAndroid ? file.uri.toString() : file.path,
            type: VideoSourceType.file,
          );
        }

        if (videoAsset is! RemoteAsset) {
          throw Exception('No file found for the video');
        }
        _log.warning('Local file missing for ${videoAsset.name} (${videoAsset.localId}), playing the remote copy');
      }

      final remoteAsset = videoAsset as RemoteAsset;

      final serverEndpoint = Store.get(StoreKey.serverEndpoint);
      if (!context.mounted) {
        return null;
      }

      final isOriginalVideo = remoteAsset.isMotionPhoto || ref.read(appConfigProvider).viewer.loadOriginalVideo;
      final String postfixUrl = isOriginalVideo ? 'original' : 'video/playback';
      final String assetId = remoteAsset.livePhotoVideoId ?? remoteAsset.id;
      final String videoUrl = '$serverEndpoint/assets/$assetId/$postfixUrl';

      return await VideoSource.init(
        path: videoUrl,
        type: VideoSourceType.network,
        headers: ApiService.getRequestHeaders(),
      );
    } catch (error) {
      _log.severe('Error creating video source for asset ${videoAsset.name}: $error');
      return null;
    }
  }

  Future<LocalAsset?> _localPlaybackAsset(BaseAsset baseAsset) async {
    if (!baseAsset.hasLocal) {
      return null;
    }

    LocalAsset? localAsset;

    if (baseAsset is LocalAsset) {
      localAsset = baseAsset;
    } else {
      final localId = (baseAsset as RemoteAsset).localId;
      localAsset = localId != null ? await ref.read(assetServiceProvider).getLocalAsset(localId) : null;
    }

    if (localAsset == null) {
      _log.severe(
        'Invariant violation: asset ${baseAsset.name} (${baseAsset.localId}) is marked `hasLocal` but local asset could not be retrieved',
      );

      return null;
    }

    // Clients (local) may not correctly recognize a given asset as a motion photo. This allows for a scenario where both remote and local
    // have the same asset (hash), but only the remote properly recognizes it as a motion asset
    // If this scenario occurs, fall back to using the remote asset
    if (baseAsset.isMotionPhoto && !localAsset.isMotionPhoto) {
      // Platform mismatch for motion photo, use remote instead
      _log.warning(
        'Mismatched local and remote motion states on ${baseAsset.name} (${baseAsset.localId}), local = ${localAsset.isMotionPhoto}, remote = ${baseAsset.isMotionPhoto}',
      );

      return null;
    }

    return localAsset;
  }

  Future<void> _onPlaybackReady() async {
    if (!mounted) {
      return;
    }

    _notifier.onNativePlaybackReady();

    // onPlaybackReady may be called multiple times, usually when more data
    // loads. If this is not the first time that the player has become ready, we
    // should not autoplay.
    if (_isVideoReady) {
      return;
    }

    setState(() => _isVideoReady = true);

    if (widget.asset.isMotionPhoto) {
      await _notifier.setVolume(0);
      if (!mounted) {
        return;
      }

      // Opening the viewer on its first page must not autoplay a Motion
      // Photo. Prepare its frame silently; playback is promoted only when
      // the user swipes to this page from a neighboring page.
      unawaited(
        _prepareMotionPreviewFrame().catchError((Object error, StackTrace stack) {
          _log.warning('Could not prewarm Motion Photo ${widget.asset.name}', error, stack);
        }),
      );
      return;
    }

    if (!widget.isCurrent || !_isRouteCurrent ||
        ref.read(assetViewerProvider).showingDetails) {
      return;
    }

    if (ref.read(appConfigProvider).viewer.autoPlayVideo) {
      await _notifier.play();
    }
  }

  void _onPlaybackEnded() {
    if (!mounted) {
      return;
    }

    _notifier.onNativePlaybackEnded();

    if (_controller?.playbackInfo?.status == PlaybackStatus.stopped &&
        widget.asset.isMotionPhoto &&
        widget.isCurrent) {
      _waitingForMotionPreviewStart = false;
      _needsMotionPreviewRestart = true;
      _resetMotionVideoAfterFade = true;
      setState(() => _showMotionVideo = false);
    }
  }

  void _onPlaybackPositionChanged() {
    if (!mounted) {
      return;
    }

    // The native plugin currently polls at 8 ms. Updating Riverpod more often
    // than the display can render only creates redundant rebuilds; 16 ms is
    // sufficient for frame-smooth UI and for the preview end boundary.
    final elapsed = _positionUpdateClock.elapsed;
    if (elapsed - _lastPositionUpdate < const Duration(milliseconds: 16)) {
      return;
    }
    _lastPositionUpdate = elapsed;
    _notifier.onNativePositionChanged();

    final stillTime = _motionPhotoStillTime;
    final previewStart = _motionPreviewStart;
    if (!widget.asset.isMotionPhoto || !widget.isCurrent || !_isRouteCurrent || stillTime == null || previewStart == null) {
      return;
    }

    final position = ref.read(videoPlayerProvider(widget.asset.id)).position;

    // The current page has already sought to the preview start and waits
    // for a confirmed rendered frame before revealing the video.
    if (_waitingForMotionPreviewStart &&
        _hasRenderedFirstFrame &&
        position >= previewStart &&
        (previewStart > Duration.zero || position > Duration.zero)) {
      _waitingForMotionPreviewStart = false;
      setState(() => _showMotionVideo = true);
    }

    if (!_isStoppingAtStillFrame && position >= stillTime) {
      _isStoppingAtStillFrame = true;
      unawaited(_finishMotionPreview());
    }
  }

  void _onRenderedFirstFrame() {
    _hasRenderedFirstFrame = true;
    final waiter = _firstFrameWaiter;
    if (waiter != null && !waiter.isCompleted) {
      waiter.complete();
    }
    _firstFrameWaiter = null;

    // Adjacent pages prepare their actual preview frame behind the still
    // image, then remain paused until promoted.
    if (widget.asset.isMotionPhoto && !widget.isCurrent) {
      unawaited(_notifier.pause());
    }
  }

  void _onPlaybackStatusChanged() {
    if (!mounted) {
      return;
    }
    _notifier.onNativeStatusChanged();
  }

  void _removeListeners() {
    _controller?.onPlaybackPositionChanged.removeListener(_onPlaybackPositionChanged);
    _controller?.onPlaybackStatusChanged.removeListener(_onPlaybackStatusChanged);
    _controller?.onPlaybackReady.removeListener(_onPlaybackReady);
    _controller?.onRenderedFirstFrame.removeListener(_onRenderedFirstFrame);
    _controller?.onPlaybackEnded.removeListener(_onPlaybackEnded);
  }

  Future<void> _startMotionPreview() async {
    if (!CurrentPlatform.isAndroid) {
      await _notifier.play();
      return;
    }

    if (!_isVideoReady || _isStartingMotionPreview || !widget.isCurrent || !_isRouteCurrent) {
      return;
    }

    _isStartingMotionPreview = true;
    _isStoppingAtStillFrame = false;

    // If an adjacent page has already prepared the exact preview frame, keep
    // it visible throughout promotion. Only use the still cover on a cold path.
    if (_hasPreparedMotionPreviewFrame && !_needsMotionPreviewRestart) {
      _showMotionVideo = true;
    } else {
      _showMotionVideo = false;
    }

    try {
      // Adjacent pages prepare this exact frame in advance. If this page was
      // left while its preview was playing (or reached its still boundary),
      // restore the preview start before revealing it again. Otherwise a fast
      // swipe away/back can expose the decoder's end frame.
      await _prepareMotionPreviewFrame();
      if (_needsMotionPreviewRestart && _motionPreviewStart != null) {
        // Ignore the old end-position while the decoder is being rewound.
        _isStoppingAtStillFrame = true;
        await _notifier.pause();
        await _notifier.seekToAndWaitForFrame(_motionPreviewStart!.inMilliseconds);
        await _notifier.pause();
        if (!mounted || !widget.isCurrent || !_isRouteCurrent) {
          return;
        }
        _needsMotionPreviewRestart = false;
        _isStoppingAtStillFrame = false;
      }
      if (!mounted || !widget.isCurrent || !_isRouteCurrent || !_hasPreparedMotionPreviewFrame) {
        return;
      }

      _waitingForMotionPreviewStart = false;
      if (!_showMotionVideo) {
        setState(() => _showMotionVideo = true);
      }
      await _notifier.play();
    } catch (error, stack) {
      _log.warning('Could not start Motion Photo preview for ${widget.asset.name}', error, stack);
      _waitingForMotionPreviewStart = false;
      _isStoppingAtStillFrame = false;
      if (mounted) {
        setState(() => _showMotionVideo = false);
      }
    } finally {
      _isStartingMotionPreview = false;
    }
  }

  Future<void> _prepareMotionPreviewFrame() async {
    if (_hasPreparedMotionPreviewFrame) {
      return;
    }

    final existing = _motionPreviewPreparation;
    if (existing != null) {
      await existing;
      return;
    }

    final completer = Completer<void>();
    _motionPreviewPreparation = completer.future;

    try {
      // Resolve the XMP boundary before touching playback. This work happens
      // while the adjacent page is off-screen, so it is not on swipe latency.
      final xmpStillTime = await (_motionPhotoStillTimeFuture ??= _readMotionPhotoStillTime());
      if (!mounted) {
        completer.complete();
        return;
      }

      const previewLength = Duration(milliseconds: 750);
      final duration = ref.read(videoPlayerProvider(widget.asset.id)).duration;
      if (duration <= Duration.zero) {
        _log.warning('Motion Photo duration is unavailable for ${widget.asset.name}');
        completer.complete();
        return;
      }

      final hasValidXmpTimestamp =
          xmpStillTime != null && xmpStillTime > Duration.zero && xmpStillTime <= duration;
      final stillTime = hasValidXmpTimestamp
          ? xmpStillTime
          : _randomMotionPhotoTimestamp(duration, previewLength);
      final previewStart = stillTime > previewLength
          ? stillTime - previewLength
          : Duration.zero;

      _motionPhotoStillTime = stillTime;
      _motionPreviewStart = previewStart;
      _isStoppingAtStillFrame = false;
      _waitingForMotionPreviewStart = false;

      // Seek while paused and the still image is opaque. A seek to zero may
      // not emit a discontinuity when already at zero, so use first-frame
      // notification for that special case.
      if (previewStart == Duration.zero) {
        if (!_hasRenderedFirstFrame) {
          final firstFrame = Completer<void>();
          _firstFrameWaiter = firstFrame;
          await _notifier.play();
          await firstFrame.future.timeout(const Duration(seconds: 3));
          await _notifier.pause();
        }
      } else {
        await _notifier.pause();
        await _notifier.seekToAndWaitForFrame(previewStart.inMilliseconds);
        await _notifier.pause();
      }

      if (mounted) {
        _hasRenderedFirstFrame = true;
        _hasPreparedMotionPreviewFrame = true;
      }
      completer.complete();
    } catch (error, stack) {
      _firstFrameWaiter = null;
      _motionPreviewPreparation = null;
      completer.completeError(error, stack);
      rethrow;
    }
  }

  Duration _randomMotionPhotoTimestamp(
    Duration duration,
    Duration previewLength, {
    Duration after = Duration.zero,
  }) {
    final earliestEnd = after + previewLength;
    final minimum = earliestEnd > duration ? duration : earliestEnd;
    final availableMilliseconds = (duration - minimum).inMilliseconds;
    final offset = availableMilliseconds > 0 ? math.Random().nextInt(availableMilliseconds + 1) : 0;
    return minimum + Duration(milliseconds: offset);
  }

  Future<void> _finishMotionPreview() async {
    // Playback has reached the still-image boundary. Pause in place; the
    // cover fades over the current frame and resets playback only after it is
    // fully opaque.
    await _notifier.pause();
    if (!mounted || !widget.isCurrent || !_isRouteCurrent) {
      return;
    }
    _waitingForMotionPreviewStart = false;
    _needsMotionPreviewRestart = true;
    _resetMotionVideoAfterFade = true;
    setState(() => _showMotionVideo = false);
  }

  Future<Duration?> _readMotionPhotoStillTime() async {
    if (!widget.asset.isMotionPhoto || !CurrentPlatform.isAndroid) {
      return null;
    }

    try {
      final assetService = ref.read(assetServiceProvider);
      final storage = ref.read(storageRepositoryProvider);
      final asset = await assetService.getAsset(widget.asset) ?? widget.asset;

      LocalAsset? localAsset;
      if (asset is LocalAsset) {
        localAsset = asset;
      } else if (asset is RemoteAsset && asset.localId != null) {
        localAsset = await assetService.getLocalAsset(asset.localId!);
      }

      // Parse the still locally when available. Do not download an entire
      // server-managed original just to read XMP: remote-only assets use the
      // random preview fallback while their video source streams normally.
      if (localAsset == null) {
        return null;
      }
      final stillFile = await storage.getFileForAsset(localAsset.id);
      if (stillFile == null) {
        return null;
      }
      final xmp = latin1.decode(await stillFile.readAsBytes(), allowInvalid: true);
      final timestamp = _parseMotionPhotoTimestamp(xmp);
      if (timestamp == null || timestamp < 0) {
        _log.warning('No Motion Photo still-image timestamp found for ${asset.name}');
        return null;
      }

      return Duration(microseconds: timestamp);
    } catch (error, stack) {
      _log.warning('Could not read Motion Photo still-image timestamp for ${widget.asset.name}', error, stack);
      return null;
    }
  }

  int? _parseMotionPhotoTimestamp(String xmp) {
    const tag = r'(?:[A-Za-z0-9_-]+:)?(?:MicroVideoPresentationTimestampUs|MotionPhotoPresentationTimestampUs)';
    final patterns = [
      RegExp('''$tag\\s*=\\s*["'](-?\\d+)["']'''),
      RegExp('''<$tag[^>]*>\\s*(-?\\d+)\\s*</'''),
    ];

    for (final pattern in patterns) {
      for (final match in pattern.allMatches(xmp)) {
        final value = int.tryParse(match.group(1) ?? '');
        if (value != null && value >= 0) {
          return value;
        }
      }
    }
    return null;
  }

  Future<void> _loadVideo() async {
    final nc = _controller;
    if (nc == null || nc.videoSource != null || !mounted) {
      return;
    }

    final source = await videoSource;
    if (source == null || !mounted) {
      return;
    }

    // Grab refs to prevent reading after dispose
    final loopVideo = widget.loopOverride ?? ref.read(appConfigProvider).viewer.loopVideo;
    final localNotifier = _notifier;

    await localNotifier.setVolume(widget.asset.isMotionPhoto ? 0 : 1);
    await localNotifier.setLoop(!widget.asset.isMotionPhoto && loopVideo);
    await localNotifier.load(source);
  }

  void _initController(NativeVideoPlayerController nc) {
    if (_controller != null || !mounted) {
      return;
    }

    _notifier.attachController(nc);
    // Keep the native output attached and visible for the platform view's
    // lifetime. The opaque Flutter cover gates visibility for Motion Photos;
    // hiding the TextureView itself can delay first-frame delivery on Android.
    if (CurrentPlatform.isAndroid) {
      unawaited(nc.setVideoOutputVisible(true));
    }

    nc.onPlaybackPositionChanged.addListener(_onPlaybackPositionChanged);
    nc.onPlaybackStatusChanged.addListener(_onPlaybackStatusChanged);
    nc.onPlaybackReady.addListener(_onPlaybackReady);
    nc.onRenderedFirstFrame.addListener(_onRenderedFirstFrame);
    nc.onPlaybackEnded.addListener(_onPlaybackEnded);

    _controller = nc;

    // PageView keeps the adjacent pages alive. Prepare Motion Photo
    // players as soon as their native views are created so swiping to one
    // doesn't have to wait for the video source to load.
    if (widget.isCurrent || widget.asset.isMotionPhoto) {
      unawaited(_loadVideo());
    }
  }

  @override
  Widget build(BuildContext context) {
    final isCasting = ref.watch(castProvider.select((c) => c.isCasting));
    final status = ref.watch(videoPlayerProvider(widget.asset.id).select((v) => v.status));
    // https://github.com/flutter/flutter/issues/97499: iOS platform views are only disposed in frames containing platform views, or on
    // the first frame after a platform view disappears. Animating this view away uses those disappearing frames. Instead, forcibly remove
    // the view from the tree when we start a route transition, which has the side effect of properly ordering the `dispose`
    final isRouteActive = ModalRoute.of(context)?.isActive ?? true;
    final showPlayer = !isCasting && isRouteActive;

    return IgnorePointer(
      child: Stack(
        children: [
          if (!_isVideoReady || (widget.asset.isMotionPhoto && !widget.isCurrent) || !showPlayer)
            Positioned.fill(child: widget.image),
          if (showPlayer) ...[
            if (!widget.asset.isMotionPhoto || widget.isCurrent || _controller != null || showPlayer)
              Visibility.maintain(
                // Keep adjacent Motion Photo surfaces alive and renderable.
                // Their still-image layer remains opaque until they become current.
                visible: _isVideoReady && (!widget.asset.isMotionPhoto || widget.isCurrent || showPlayer),
                child: NativeVideoPlayerView(onViewReady: _initController),
              ),
            if (widget.asset.isMotionPhoto)
              Positioned.fill(
                child: AnimatedOpacity(
                  opacity: _showMotionVideo ? 0.0 : 1.0,
                  // The still must cover the video immediately on initial load
                  // and whenever this page is revisited. Fade it in only at the
                  // end of a preview, after _finishMotionPreview sets this flag.
                  duration: _resetMotionVideoAfterFade ? const Duration(milliseconds: 300) : Duration.zero,
                  onEnd: () {
                    if (_showMotionVideo || !_resetMotionVideoAfterFade || !mounted) {
                      return;
                    }
                    _resetMotionVideoAfterFade = false;
                    // The still image is fully opaque, so reset without a
                    // visible jump before this page is visited again.
                    _notifier.seekTo(Duration.zero);
                  },
                  child: widget.image,
                ),
              ),
            Center(
              child: AnimatedOpacity(
                opacity: status == VideoPlaybackStatus.buffering ? 1.0 : 0.0,
                duration: const Duration(milliseconds: 400),
                child: const CircularProgressIndicator(),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
