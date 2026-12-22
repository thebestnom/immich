import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/infrastructure/repositories/network.repository.dart';
import 'package:immich_mobile/presentation/widgets/asset_viewer/video_viewer.widget.dart';
import 'package:immich_mobile/providers/infrastructure/asset.provider.dart';
import 'package:immich_mobile/providers/infrastructure/storage.provider.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

class IosLivePhotoViewer extends ConsumerStatefulWidget {
  final BaseAsset asset;
  final bool isCurrent;
  final String? localFilePath;
  final Widget image;

  const IosLivePhotoViewer({
    super.key,
    required this.asset,
    required this.isCurrent,
    this.localFilePath,
    required this.image,
  });

  @override
  ConsumerState<IosLivePhotoViewer> createState() => _IosLivePhotoViewerState();
}

class _IosLivePhotoViewerState extends ConsumerState<IosLivePhotoViewer> with WidgetsBindingObserver {
  static final _log = Logger('IosLivePhotoViewer');

  _LivePhotoFiles? _files;
  bool _loading = false;
  bool _useVideoFallback = false;
  bool _appActive = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.isCurrent) {
      unawaited(_prepare());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final active = state == AppLifecycleState.resumed;
    if (_appActive != active && mounted) {
      setState(() => _appActive = active);
    }
  }

  @override
  void didUpdateWidget(IosLivePhotoViewer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.isCurrent && widget.isCurrent && _files == null && !_loading) {
      _useVideoFallback = false;
      unawaited(_prepare());
    }
  }

  Future<void> _prepare() async {
    if (_loading) {
      return;
    }

    _loading = true;
    try {
      final files = await _resolveFiles();
      if (!mounted) {
        return;
      }
      setState(() {
        _files = files;
        _useVideoFallback = files == null;
      });
    } catch (error, stack) {
      _log.warning('Could not prepare Live Photo resources for ${widget.asset.id}', error, stack);
      if (mounted) {
        setState(() => _useVideoFallback = true);
      }
    } finally {
      _loading = false;
    }
  }

  Future<_LivePhotoFiles?> _resolveFiles() async {
    final assetService = ref.read(assetServiceProvider);
    final storage = ref.read(storageRepositoryProvider);
    final asset = await assetService.getAsset(widget.asset) ?? widget.asset;

    LocalAsset? localAsset;
    if (asset is LocalAsset) {
      localAsset = asset;
    } else if (asset is RemoteAsset && asset.localId != null) {
      localAsset = await assetService.getLocalAsset(asset.localId!);
    }

    if (localAsset != null && localAsset.isMotionPhoto) {
      final imageFile = await storage.getFileForAsset(localAsset.id);
      final videoFile = await storage.getMotionFileForAsset(localAsset);
      if (imageFile != null && videoFile != null) {
        return _LivePhotoFiles(imageFile.path, videoFile.path);
      }
    }

    if (asset is! RemoteAsset || asset.livePhotoVideoId == null) {
      return null;
    }

    final tempDirectory = await getTemporaryDirectory();
    final cacheDirectory = Directory(p.join(tempDirectory.path, 'immich-live-photos'));
    await cacheDirectory.create(recursive: true);

    final imageExtension = p.extension(asset.name).isEmpty ? '.jpg' : p.extension(asset.name);
    final imageFile = File(p.join(cacheDirectory.path, '${asset.id}$imageExtension'));
    final videoFile = File(p.join(cacheDirectory.path, '${asset.livePhotoVideoId}.mov'));

    await _downloadOriginal(asset.id, imageFile);
    await _downloadOriginal(asset.livePhotoVideoId!, videoFile);

    return _LivePhotoFiles(imageFile.path, videoFile.path);
  }

  Future<void> _downloadOriginal(String assetId, File destination) async {
    if (await destination.exists() && await destination.length() > 0) {
      return;
    }

    final endpoint = Store.get(StoreKey.serverEndpoint);
    final uri = Uri.parse('$endpoint/assets/$assetId/original');
    final request = http.Request('GET', uri);
    final response = await NetworkRepository.client.send(request);
    if (response.statusCode != HttpStatus.ok) {
      throw HttpException('Live Photo download failed: HTTP ${response.statusCode}', uri: uri);
    }

    final partialFile = File('${destination.path}.part');
    await destination.parent.create(recursive: true);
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
      throw HttpException('Live Photo download returned an empty file', uri: uri);
    }
    if (await destination.exists()) {
      await destination.delete();
    }
    await partialFile.rename(destination.path);
  }

  @override
  Widget build(BuildContext context) {
    final isRouteCurrent = ModalRoute.of(context)?.isCurrent ?? true;
    if (!widget.isCurrent || !_appActive || !isRouteCurrent) {
      return widget.image;
    }

    final files = _files;
    if (files != null) {
      return Stack(
        fit: StackFit.expand,
        children: [
          widget.image,
          UiKitView(
            viewType: 'immich/live-photo',
            creationParams: {
              'imagePath': files.imagePath,
              'videoPath': files.videoPath,
            },
            creationParamsCodec: const StandardMessageCodec(),
          ),
        ],
      );
    }

    if (_useVideoFallback) {
      return NativeVideoViewer(
        asset: widget.asset,
        localFilePath: widget.localFilePath,
        isCurrent: true,
        image: widget.image,
      );
    }

    return widget.image;
  }
}

class _LivePhotoFiles {
  final String imagePath;
  final String videoPath;

  const _LivePhotoFiles(this.imagePath, this.videoPath);
}
