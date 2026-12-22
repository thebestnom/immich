import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/extensions/platform_extensions.dart';
import 'package:immich_mobile/infrastructure/repositories/network.repository.dart';
import 'package:immich_mobile/providers/asset_viewer/asset_viewer.provider.dart';
import 'package:immich_mobile/providers/asset_viewer/video_player_provider.dart';
import 'package:immich_mobile/providers/cast.provider.dart';
import 'package:immich_mobile/providers/infrastructure/asset.provider.dart';
import 'package:immich_mobile/providers/infrastructure/settings.provider.dart';
import 'package:immich_mobile/providers/infrastructure/storage.provider.dart';
import 'package:immich_mobile/services/api.service.dart';
import 'package:logging/logging.dart';
import 'package:native_video_player/native_video_player.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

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
  Timer? _loadTimer;
  final Stopwatch _positionUpdateClock = Stopwatch()..start();
  Duration _lastPositionUpdate = Duration.zero;
  bool _isVideoReady = false;
  bool _showMotionVideo = false;
  bool _resetMotionVideoAfterFade = false;
  bool _isStoppingAtStillFrame = false;
  bool _waitingForMotionPreviewStart = false;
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
        unawaited(_notifier.pause());
      }
      return;
    }

    if (widget.asset.isMotionPhoto && widget.isCurrent && _controller?.videoSource != null) {
      _isStoppingAtStillFrame = false;
      // Keep the still photo visible while playback advances to the preview window.
      _showMotionVideo = false;
      _loadTimer?.cancel();
      _loadTimer = Timer(const Duration(milliseconds: 200), () => unawaited(_startMotionPreview()));
    }
  }

  @override
  void didUpdateWidget(NativeVideoViewer oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (widget.isCurrent == oldWidget.isCurrent) {
      return;
    }

    if (!widget.isCurrent) {
      _loadTimer?.cancel();
      if (_controller != null) {
        unawaited(_notifier.pause());
      }
      return;
    }

    if (widget.asset.isMotionPhoto) {
      _isStoppingAtStillFrame = false;
      _showMotionVideo = false;
    }

    if (_controller == null) {
      return;
    }

    // Motion photos replay the preview window whenever they become visible again.
    _loadTimer = Timer(const Duration(milliseconds: 200), () {
      if (widget.asset.isMotionPhoto && _controller?.videoSource != null) {
        unawaited(_startMotionPreview());
      } else {
        unawaited(_loadVideo());
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _loadTimer?.cancel();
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

    if (!widget.isCurrent || !_isRouteCurrent) {
      return;
    }

    if (ref.read(assetViewerProvider).showingDetails && !widget.asset.isMotionPhoto) {
      return;
    }

    final autoPlayVideo = ref.read(appConfigProvider).viewer.autoPlayVideo;
    if (widget.asset.isMotionPhoto) {
      await _notifier.setVolume(0);
      await _startMotionPreview();
    } else if (autoPlayVideo) {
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

    // Decode from the beginning behind the still image instead of doing an
    // expensive random-access seek to the frame 750 ms before the still.
    if (_waitingForMotionPreviewStart &&
        position >= previewStart &&
        (previewStart > Duration.zero || position > Duration.zero)) {
      _waitingForMotionPreviewStart = false;
      setState(() => _showMotionVideo = true);
    }

    if (!_isStoppingAtStillFrame && position >= stillTime) {
      _isStoppingAtStillFrame = true;
      unawaited(_finishMotionPreview(stillTime));
    }
  }

  void _onRenderedFirstFrame() {
    // Initial player rendering is not sufficient to reveal a Motion Photo:
    // each preview must wait for the frame associated with its own seek.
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

    // A preloaded neighbor may have a controller before ExoPlayer has
    // finished preparing it. Wait for onPlaybackReady rather than trying to
    // calculate a preview window from an unavailable duration.
    if (!_isVideoReady) {
      return;
    }

    final xmpStillTime = await (_motionPhotoStillTimeFuture ??= _readMotionPhotoStillTime());
    if (!mounted || !widget.isCurrent || !_isRouteCurrent) {
      return;
    }

    const previewLength = Duration(milliseconds: 750);
    final duration = ref.read(videoPlayerProvider(widget.asset.id)).duration;
    if (duration <= Duration.zero) {
      _log.warning('Motion Photo duration is unavailable for ${widget.asset.name}');
      setState(() => _showMotionVideo = false);
      return;
    }

    // XMP timestamps are not present in every Motion Photo (especially files
    // created by other camera apps). In that case choose a random valid point
    // in the clip and show the 750 ms leading up to it.
    final hasValidXmpTimestamp = xmpStillTime != null && xmpStillTime <= duration;
    final stillTime = hasValidXmpTimestamp ? xmpStillTime : _randomMotionPhotoTimestamp(duration, previewLength);
    if (!hasValidXmpTimestamp) {
      _log.info('Using a random Motion Photo preview timestamp for ${widget.asset.name}');
    }

    final previewStart = stillTime > previewLength ? stillTime - previewLength : Duration.zero;
    _motionPhotoStillTime = stillTime;
    _motionPreviewStart = previewStart;
    _isStoppingAtStillFrame = true;
    _waitingForMotionPreviewStart = false;
    _showMotionVideo = false;

    // Seek directly to the preview start and wait until ExoPlayer has
    // actually rendered that frame. Keeping the still photo over the player
    // prevents the seek from flashing an unrelated frame.
    try {
      await _notifier.seekToAndWaitForFrame(previewStart.inMilliseconds);
    } catch (error, stack) {
      // Never uncover the TextureView unless the requested frame was
      // confirmed rendered. A normal seek only confirms that the seek was
      // issued; it does not mean a frame is on screen.
      _isStoppingAtStillFrame = false;
      _log.warning('Motion Photo preview frame was not rendered; keeping the still image visible', error, stack);
      return;
    }
    _isStoppingAtStillFrame = false;
    if (!mounted || !widget.isCurrent || !_isRouteCurrent) {
      return;
    }
    setState(() => _showMotionVideo = true);
    await _notifier.play();
  }

  Duration _randomMotionPhotoTimestamp(Duration duration, Duration previewLength) {
    final minimum = duration < previewLength ? duration : previewLength;
    final availableMilliseconds = (duration - minimum).inMilliseconds;
    final offset = availableMilliseconds > 0 ? math.Random().nextInt(availableMilliseconds + 1) : 0;
    return minimum + Duration(milliseconds: offset);
  }

  Future<void> _finishMotionPreview(Duration stillTime) async {
    await _notifier.pause();
    try {
      await _notifier.seekToAndWaitForFrame(stillTime.inMilliseconds);
    } catch (error, stack) {
      _log.warning('Could not render Motion Photo still frame for ${widget.asset.name}', error, stack);
    }
    if (!mounted || !widget.isCurrent || !_isRouteCurrent) {
      return;
    }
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

      File? stillFile;
      if (localAsset != null) {
        stillFile = await storage.getFileForAsset(localAsset.id);
      }
      if (stillFile == null && asset is RemoteAsset) {
        stillFile = await _downloadOriginalStill(asset);
      }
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

  Future<File?> _downloadOriginalStill(RemoteAsset asset) async {
    final tempDirectory = await getTemporaryDirectory();
    final extension = p.extension(asset.name).isEmpty ? '.jpg' : p.extension(asset.name);
    final file = File(p.join(tempDirectory.path, 'immich-motion-${asset.id}$extension'));
    if (await file.exists() && await file.length() > 0) {
      return file;
    }

    final endpoint = Store.get(StoreKey.serverEndpoint);
    final uri = Uri.parse('$endpoint/assets/${asset.id}/original');
    final response = await NetworkRepository.client.send(http.Request('GET', uri));
    if (response.statusCode != HttpStatus.ok) {
      throw HttpException('Motion Photo still download failed: HTTP ${response.statusCode}', uri: uri);
    }

    final partialFile = File('${file.path}.part');
    await file.parent.create(recursive: true);
    if (await partialFile.exists()) {
      await partialFile.delete();
    }
    final sink = partialFile.openWrite();
    try {
      await response.stream.pipe(sink);
    } catch (_) {
      await sink.close();
      if (await partialFile.exists()) {
        await partialFile.delete();
      }
      rethrow;
    }

    if (!await partialFile.exists() || await partialFile.length() == 0) {
      return null;
    }
    if (await file.exists()) {
      await file.delete();
    }
    await partialFile.rename(file.path);
    return file;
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
    // Android TextureViews start transparent; Motion Photos stay hidden until
    // seekToAndWaitForFrame reattaches the output and confirms its first frame.
    if (CurrentPlatform.isAndroid) {
      unawaited(nc.setVideoOutputVisible(!widget.asset.isMotionPhoto));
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
                visible: _isVideoReady && (!widget.asset.isMotionPhoto || widget.isCurrent),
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
