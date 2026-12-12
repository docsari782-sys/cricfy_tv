import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_vlc_player/flutter_vlc_player.dart';
import 'package:video_player/video_player.dart';

enum PlayerEngineKind { exoPlayer, libVlc }

enum PlayerEngineEventType {
  initialized,
  play,
  pause,
  bufferingStart,
  bufferingEnd,
  exception,
}

class PlayerEngineEvent {
  const PlayerEngineEvent(this.type, [this.error]);

  final PlayerEngineEventType type;
  final Object? error;

  @override
  String toString() => error == null ? type.name : '${type.name}: $error';
}

class PlayerDataSource {
  const PlayerDataSource(
    this.url, {
    this.headers = const <String, String>{},
    this.liveStream = false,
    this.resolutions = const <String, String>{},
  });

  final String url;
  final Map<String, String> headers;
  final bool liveStream;
  final Map<String, String> resolutions;
}

enum StreamProtocol { http, https, rtsp, rtmp, srt, udp, rtp, unsupported }

StreamProtocol classifyStreamProtocol(String rawUrl) {
  final uri = Uri.tryParse(rawUrl.trim());
  if (uri == null) return StreamProtocol.unsupported;
  switch (uri.scheme.toLowerCase()) {
    case 'http':
      return StreamProtocol.http;
    case 'https':
      return StreamProtocol.https;
    case 'rtsp':
      return StreamProtocol.rtsp;
    case 'rtmp':
    case 'rtmps':
      return StreamProtocol.rtmp;
    case 'srt':
      return StreamProtocol.srt;
    case 'udp':
      return StreamProtocol.udp;
    case 'rtp':
      return StreamProtocol.rtp;
    default:
      return StreamProtocol.unsupported;
  }
}


PlayerEngineKind engineForProtocol(StreamProtocol protocol) {
  switch (protocol) {
    case StreamProtocol.rtmp:
    case StreamProtocol.srt:
    case StreamProtocol.udp:
    case StreamProtocol.rtp:
      return PlayerEngineKind.libVlc;
    case StreamProtocol.http:
    case StreamProtocol.https:
    case StreamProtocol.rtsp:
      return PlayerEngineKind.exoPlayer;
    case StreamProtocol.unsupported:
      throw ArgumentError.value(protocol, 'protocol', 'Unsupported stream protocol');
  }
}

class _VlcValueAdapter {
  const _VlcValueAdapter(this._value);
  final VlcPlayerValue _value;

  bool get isPlaying => _value.isPlaying;
  bool get isBuffering => _value.isBuffering;
  bool get isInitialized => _value.isInitialized;
  bool get hasError => _value.hasError;
  String get errorDescription => _value.errorDescription;
  Duration get position => _value.position;
  Duration get duration => _value.duration;
  double get aspectRatio => _value.aspectRatio;
}

class _VlcControllerAdapter {
  const _VlcControllerAdapter(this.controller);
  final VlcPlayerController controller;
  _VlcValueAdapter get value => _VlcValueAdapter(controller.value);
}

/// One playback facade for the Viewer. Media3/ExoPlayer is the default engine;
/// LibVLC is selected only for protocols not handled by the stock Media3 plugin.
class PlayerEngineController extends ChangeNotifier {
  static const MethodChannel _pipChannel = MethodChannel('cricket_guru/pip');

  VideoPlayerController? _exoController;
  VlcPlayerController? _vlcController;
  PlayerEngineKind? _engineKind;
  final Set<void Function(PlayerEngineEvent)> _listeners =
      <void Function(PlayerEngineEvent)>{};

  bool _controlsEnabled = true;
  bool _lastPlaying = false;
  bool _lastBuffering = false;
  bool _initializedEventSent = false;
  bool _errorEventSent = false;
  bool _isTryingRtspFallback = false;
  bool _rtspFallbackAttempted = false;
  PlayerDataSource? _dataSource;

  PlayerEngineKind? get engineKind => _engineKind;
  bool get controlsEnabled => _controlsEnabled;
  PlayerDataSource? get dataSource => _dataSource;

  /// Kept as a small compatibility surface for the existing watchdog logic.
  dynamic get videoPlayerController {
    if (_exoController != null) return _exoController;
    final vlc = _vlcController;
    return vlc == null ? null : _VlcControllerAdapter(vlc);
  }

  bool isPlaying() {
    if (_exoController != null) return _exoController!.value.isPlaying;
    return _vlcController?.value.isPlaying ?? false;
  }

  void addEventsListener(void Function(PlayerEngineEvent) listener) {
    _listeners.add(listener);
  }

  void removeEventsListener(void Function(PlayerEngineEvent) listener) {
    _listeners.remove(listener);
  }

  void _emit(PlayerEngineEventType type, [Object? error]) {
    final event = PlayerEngineEvent(type, error);
    for (final listener in List<void Function(PlayerEngineEvent)>.of(_listeners)) {
      listener(event);
    }
    notifyListeners();
  }

  void _onExoChanged() {
    final controller = _exoController;
    if (controller == null) return;
    final value = controller.value;
    if (value.hasError && !_errorEventSent) {
      if (_isTryingRtspFallback) return;
      _errorEventSent = true;
      _emit(PlayerEngineEventType.exception, value.errorDescription);
      return;
    }
    if (value.isInitialized && !_initializedEventSent) {
      _initializedEventSent = true;
      _emit(PlayerEngineEventType.initialized);
    }
    if (value.isBuffering != _lastBuffering) {
      _lastBuffering = value.isBuffering;
      _emit(value.isBuffering
          ? PlayerEngineEventType.bufferingStart
          : PlayerEngineEventType.bufferingEnd);
    }
    if (value.isPlaying != _lastPlaying) {
      _lastPlaying = value.isPlaying;
      _emit(value.isPlaying ? PlayerEngineEventType.play : PlayerEngineEventType.pause);
    }
  }

  void _onVlcChanged() {
    final controller = _vlcController;
    if (controller == null) return;
    final value = controller.value;
    if (value.hasError && !_errorEventSent) {
      _errorEventSent = true;
      _emit(PlayerEngineEventType.exception, value.errorDescription);
      return;
    }
    if (value.isInitialized && !_initializedEventSent) {
      _initializedEventSent = true;
      _emit(PlayerEngineEventType.initialized);
    }
    if (value.isBuffering != _lastBuffering) {
      _lastBuffering = value.isBuffering;
      _emit(value.isBuffering
          ? PlayerEngineEventType.bufferingStart
          : PlayerEngineEventType.bufferingEnd);
    }
    if (value.isPlaying != _lastPlaying) {
      _lastPlaying = value.isPlaying;
      _emit(value.isPlaying ? PlayerEngineEventType.play : PlayerEngineEventType.pause);
    }
  }

  Future<void> setupDataSource(PlayerDataSource source) async {
    final protocol = classifyStreamProtocol(source.url);
    if (protocol == StreamProtocol.unsupported) {
      throw FormatException('Unsupported stream protocol: ${Uri.tryParse(source.url)?.scheme ?? 'unknown'}');
    }

    final oldExo = _exoController;
    final oldVlc = _vlcController;
    _exoController = null;
    _vlcController = null;
    oldExo?.removeListener(_onExoChanged);
    oldVlc?.removeListener(_onVlcChanged);
    if (oldExo != null) await oldExo.dispose();
    if (oldVlc != null) await oldVlc.dispose();

    _dataSource = source;
    _lastPlaying = false;
    _lastBuffering = false;
    _initializedEventSent = false;
    _errorEventSent = false;
    _isTryingRtspFallback = protocol == StreamProtocol.rtsp && source.headers.isEmpty;
    _rtspFallbackAttempted = false;

    // Media3 ExoPlayer is primary for HTTP(S), HLS, DASH, files and RTSP.
    // LibVLC handles protocols outside Media3's supported network stack.
    final selectedEngine = engineForProtocol(protocol);
    _engineKind = selectedEngine;

    try {
      if (selectedEngine == PlayerEngineKind.libVlc) {
        await _initializeVlcSource(source);
      } else {
        final controller = VideoPlayerController.networkUrl(
          Uri.parse(source.url),
          httpHeaders: source.headers,
          videoPlayerOptions: VideoPlayerOptions(
            mixWithOthers: false,
            allowBackgroundPlayback: true,
          ),
        );
        _exoController = controller;
        controller.addListener(_onExoChanged);
        try {
          await controller.initialize();
          if (!controller.value.isInitialized) {
            final description = controller.value.errorDescription;
            throw StateError(description != null && description.isNotEmpty
                ? description
                : 'Media3 ExoPlayer did not initialize the stream.');
          }
          await controller.setLooping(false);
          await controller.setVolume(1);
          await controller.play();
          _isTryingRtspFallback = false;
        } catch (exoError) {
          if (protocol != StreamProtocol.rtsp || source.headers.isNotEmpty ||
              _rtspFallbackAttempted) {
            rethrow;
          }
          _rtspFallbackAttempted = true;
          _isTryingRtspFallback = false;
          controller.removeListener(_onExoChanged);
          _exoController = null;
          await controller.dispose();
          _engineKind = PlayerEngineKind.libVlc;
          _errorEventSent = false;
          try {
            await _initializeVlcSource(source);
          } catch (vlcError) {
            throw StateError(
              'RTSP failed on ExoPlayer ($exoError) and LibVLC fallback ($vlcError).',
            );
          }
        }
      }
      _isTryingRtspFallback = false;
      notifyListeners();
    } catch (error) {
      _isTryingRtspFallback = false;
      _emit(PlayerEngineEventType.exception, error);
      rethrow;
    }
  }

  Future<void> _initializeVlcSource(PlayerDataSource source) async {
    if (source.headers.isNotEmpty) {
      throw UnsupportedError(
        'Custom HTTP headers are not available for this LibVLC protocol route.',
      );
    }
    final controller = VlcPlayerController.network(
      source.url,
      autoInitialize: false,
      allowBackgroundPlayback: true,
      autoPlay: true,
      hwAcc: HwAcc.auto,
      options: VlcPlayerOptions(),
    );
    _vlcController = controller;
    controller.addListener(_onVlcChanged);
    // LibVLC requires the native platform view to exist before initialize()
    // can use its view ID. Publish the controller first so VlcPlayer mounts.
    notifyListeners();
    await WidgetsBinding.instance.endOfFrame;
    await controller.initialize();
    if (!controller.value.isInitialized) {
      throw StateError(controller.value.errorDescription.isNotEmpty
          ? controller.value.errorDescription
          : 'LibVLC did not initialize the stream.');
    }
    await controller.play();
  }

  Future<void> play() async {
    if (_exoController != null) {
      await _exoController!.play();
    } else if (_vlcController != null) {
      await _vlcController!.play();
    }
  }

  Future<void> pause() async {
    if (_exoController != null) {
      await _exoController!.pause();
    } else if (_vlcController != null) {
      await _vlcController!.pause();
    }
  }

  Future<void> seekTo(Duration position) async {
    if (_exoController != null) {
      await _exoController!.seekTo(position);
    } else if (_vlcController != null) {
      await _vlcController!.seekTo(position);
    }
  }

  Future<List<VideoTrack>> getVideoTracks() async {
    final controller = _exoController;
    if (controller == null || !controller.value.isInitialized ||
        !controller.isVideoTrackSupportAvailable()) {
      return <VideoTrack>[];
    }
    try {
      return await controller.getVideoTracks();
    } catch (_) {
      return <VideoTrack>[];
    }
  }

  Future<List<VideoAudioTrack>> getAudioTracks() async {
    final controller = _exoController;
    if (controller == null || !controller.value.isInitialized ||
        !controller.isAudioTrackSupportAvailable()) {
      return <VideoAudioTrack>[];
    }
    try {
      return await controller.getAudioTracks();
    } catch (_) {
      return <VideoAudioTrack>[];
    }
  }

  Future<void> selectVideoTrack(VideoTrack? track) async {
    final controller = _exoController;
    if (controller == null || !controller.value.isInitialized ||
        !controller.isVideoTrackSupportAvailable()) return;
    await controller.selectVideoTrack(track);
  }

  Future<void> selectAudioTrack(String trackId) async {
    final controller = _exoController;
    if (controller == null || !controller.value.isInitialized ||
        !controller.isAudioTrackSupportAvailable()) return;
    await controller.selectAudioTrack(trackId);
  }

  void setControlsEnabled(bool enabled) {
    if (_controlsEnabled == enabled) return;
    _controlsEnabled = enabled;
    notifyListeners();
  }

  Future<bool> isPictureInPictureSupported() async {
    if (defaultTargetPlatform != TargetPlatform.android) return false;
    try {
      return await _pipChannel.invokeMethod<bool>(
            'isPictureInPictureSupported',
          ) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<void> enablePictureInPicture(GlobalKey key) async {
    await _pipChannel.invokeMethod<void>('enterPictureInPicture');
  }

  Widget buildPlayer({Key? key}) =>
      PlayerEngineSurface(key: key, controller: this);

  Widget _buildVideoSurface() {
    final exo = _exoController;
    if (exo != null) {
      if (!exo.value.isInitialized) {
        return const Center(child: CircularProgressIndicator(color: Colors.orange));
      }
      return Center(
        child: AspectRatio(
          aspectRatio: exo.value.aspectRatio > 0 ? exo.value.aspectRatio : 16 / 9,
          child: VideoPlayer(exo),
        ),
      );
    }
    final vlc = _vlcController;
    if (vlc != null) {
      // Keep VlcPlayer mounted while initializing: its platform-view callback
      // supplies the view ID required by VlcPlayerController.initialize().
      return VlcPlayer(
        controller: vlc,
        aspectRatio: vlc.value.aspectRatio > 0 ? vlc.value.aspectRatio : 16 / 9,
        placeholder: const Center(child: CircularProgressIndicator(color: Colors.orange)),
      );
    }
    return const Center(child: CircularProgressIndicator(color: Colors.orange));
  }

  Future<void> disposePlayer() async {
    final exo = _exoController;
    final vlc = _vlcController;
    _exoController = null;
    _vlcController = null;
    exo?.removeListener(_onExoChanged);
    vlc?.removeListener(_onVlcChanged);
    _listeners.clear();
    if (exo != null) await exo.dispose();
    if (vlc != null) await vlc.dispose();
  }

  @override
  void dispose() {
    // ChangeNotifier.dispose is synchronous; production callers retain the
    // existing API while tests and controlled teardown can await native cleanup.
    unawaited(disposePlayer());
    super.dispose();
  }
}

class PlayerEngineSurface extends StatefulWidget {
  const PlayerEngineSurface({
    super.key,
    required this.controller,
  });

  final PlayerEngineController controller;

  @override
  State<PlayerEngineSurface> createState() => _PlayerEngineSurfaceState();
}


class _PlayerEngineSurfaceState extends State<PlayerEngineSurface> {
  bool _showControls = true;
  List<VideoTrack> _videoTracks = <VideoTrack>[];
  List<VideoAudioTrack> _audioTracks = <VideoAudioTrack>[];
  String? _tracksLoadedForUrl;
  bool _loadingTracks = false;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_refresh);
    unawaited(_loadTracks());
  }

  @override
  void didUpdateWidget(covariant PlayerEngineSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_refresh);
      widget.controller.addListener(_refresh);
      _tracksLoadedForUrl = null;
      _videoTracks = <VideoTrack>[];
      _audioTracks = <VideoAudioTrack>[];
      unawaited(_loadTracks());
    }
  }

  void _refresh() {
    if (!mounted) return;
    setState(() {});
    final sourceUrl = widget.controller.dataSource?.url;
    if (sourceUrl != null && sourceUrl != _tracksLoadedForUrl && !_loadingTracks) {
      unawaited(_loadTracks());
    }
  }

  Future<void> _loadTracks() async {
    final controller = widget.controller;
    final source = controller.dataSource;
    if (_loadingTracks || source == null) return;
    if (controller.engineKind != PlayerEngineKind.exoPlayer) {
      if (mounted) {
        setState(() {
          _videoTracks = <VideoTrack>[];
          _audioTracks = <VideoAudioTrack>[];
          _tracksLoadedForUrl = source.url;
        });
      }
      return;
    }
    final dynamic raw = controller.videoPlayerController?.value;
    if (raw == null || raw.isInitialized != true) return;
    _loadingTracks = true;
    try {
      final videoTracks = await controller.getVideoTracks();
      final audioTracks = await controller.getAudioTracks();
      if (!mounted || controller.dataSource?.url != source.url) return;
      setState(() {
        _videoTracks = videoTracks;
        _audioTracks = audioTracks;
        _tracksLoadedForUrl = source.url;
      });
    } finally {
      _loadingTracks = false;
    }
  }

  String _videoTrackLabel(VideoTrack track) {
    final label = track.label?.trim();
    if (label != null && label.isNotEmpty) return label;
    if (track.height != null) return '${track.height}p';
    if (track.bitrate != null) return '${(track.bitrate! / 1000).round()} kbps';
    return 'Video';
  }

  String _audioTrackLabel(VideoAudioTrack track) {
    final parts = <String>[];
    final label = track.label?.trim();
    final language = track.language?.trim();
    if (label != null && label.isNotEmpty) parts.add(label);
    if (language != null && language.isNotEmpty && language != 'und' && language != label) {
      parts.add(language.toUpperCase());
    }
    if (parts.isEmpty && track.codec != null) parts.add(track.codec!.toUpperCase());
    return parts.isEmpty ? 'Audio track' : parts.join(' · ');
  }

  Widget _buildTrackMenus(PlayerEngineController controller) {
    if (controller.engineKind != PlayerEngineKind.exoPlayer ||
        (_videoTracks.isEmpty && _audioTracks.isEmpty)) {
      return const SizedBox.shrink();
    }
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_videoTracks.length > 1)
          PopupMenuButton<String>(
            tooltip: 'Video quality',
            icon: const Icon(Icons.hd, color: Colors.white),
            onSelected: (value) {
              final matches = _videoTracks.where((item) => item.id == value).toList();
              final track = value == 'auto' || matches.isEmpty ? null : matches.first;
              unawaited(controller.selectVideoTrack(track));
            },
            itemBuilder: (context) => [
              const PopupMenuItem<String>(value: 'auto', child: Text('Auto')),
              ..._videoTracks.map((track) => PopupMenuItem<String>(
                    value: track.id,
                    child: Row(
                      children: [
                        if (track.isSelected) const Icon(Icons.check, size: 16),
                        if (track.isSelected) const SizedBox(width: 8),
                        Text(_videoTrackLabel(track)),
                      ],
                    ),
                  )),
            ],
          ),
        if (_audioTracks.length > 1)
          PopupMenuButton<String>(
            tooltip: 'Audio track',
            icon: const Icon(Icons.audiotrack, color: Colors.white),
            onSelected: (value) => unawaited(controller.selectAudioTrack(value)),
            itemBuilder: (context) => _audioTracks.map((track) => PopupMenuItem<String>(
                  value: track.id,
                  child: Row(
                    children: [
                      if (track.isSelected) const Icon(Icons.check, size: 16),
                      if (track.isSelected) const SizedBox(width: 8),
                      Text(_audioTrackLabel(track)),
                    ],
                  ),
                )).toList(),
          ),
      ],
    );
  }

  String _formatTime(Duration value) {
    final seconds = value.inSeconds;
    final hours = seconds ~/ 3600;
    final minutes = (seconds % 3600) ~/ 60;
    final remainder = seconds % 60;
    if (hours > 0) {
      return '${hours.toString().padLeft(2, '0')}:${minutes.toString().padLeft(2, '0')}:${remainder.toString().padLeft(2, '0')}';
    }
    return '${minutes.toString().padLeft(2, '0')}:${remainder.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final value = controller.videoPlayerController?.value;
    final initialized = value?.isInitialized == true;
    final isPlaying = value?.isPlaying == true;
    final duration = value?.duration is Duration ? value.duration as Duration : Duration.zero;
    final position = value?.position is Duration ? value.position as Duration : Duration.zero;
    final canSeek = initialized &&
        duration > Duration.zero &&
        controller.dataSource?.liveStream != true &&
        controller.engineKind != PlayerEngineKind.libVlc;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => setState(() => _showControls = !_showControls),
      child: Stack(
        fit: StackFit.expand,
        children: [
          ColoredBox(color: Colors.black, child: controller._buildVideoSurface()),
          if (controller.controlsEnabled && _showControls)
            Positioned.fill(
              child: DecoratedBox(
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Colors.black38, Colors.transparent, Colors.black54],
                    stops: [0, 0.45, 1],
                  ),
                ),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    Align(
                      alignment: Alignment.centerRight,
                      child: _buildTrackMenus(controller),
                    ),
                    IconButton(
                      onPressed: initialized
                          ? () => isPlaying
                              ? unawaited(controller.pause())
                              : unawaited(controller.play())
                          : null,
                      iconSize: 46,
                      color: Colors.white,
                      icon: Icon(isPlaying ? Icons.pause_circle_filled : Icons.play_circle_fill),
                    ),
                    if (canSeek)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
                        child: Row(
                          children: [
                            Text(_formatTime(position),
                                style: const TextStyle(color: Colors.white, fontSize: 11)),
                            Expanded(
                              child: Slider(
                                min: 0,
                                max: duration.inMilliseconds.toDouble().clamp(1, double.infinity).toDouble(),
                                value: position.inMilliseconds
                                    .toDouble()
                                    .clamp(0, duration.inMilliseconds.toDouble())
                                    .toDouble(),
                                onChanged: (milliseconds) => unawaited(
                                  controller.seekTo(Duration(milliseconds: milliseconds.round())),
                                ),
                              ),
                            ),
                            Text(_formatTime(duration),
                                style: const TextStyle(color: Colors.white, fontSize: 11)),
                          ],
                        ),
                      )
                    else
                      const Padding(
                        padding: EdgeInsets.only(bottom: 12),
                        child: Text('LIVE', style: TextStyle(
                          color: Colors.redAccent,
                          fontWeight: FontWeight.bold,
                        )),
                      ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    widget.controller.removeListener(_refresh);
    super.dispose();
  }
}
