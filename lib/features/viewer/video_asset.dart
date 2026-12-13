import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:video_player/video_player.dart';

import '../../app/app_controller.dart';
import '../../core/cloud/cloud_backend.dart';
import '../../core/ui/messages.dart';
import '../../models.dart';
import '../../shared/ui/media_tile.dart';
import '../phone/phone_source.dart';
import '../phone/phone_tile.dart';

const _skip = Duration(seconds: 10);
const _speeds = [0.5, 1.0, 1.5, 2.0];

enum PlaybackControl { replay, buffering, pause, play }

PlaybackControl playbackControl(VideoPlayerValue value) {
  // Seeking to the final frame can leave the native buffering flag set.
  // Completion may also arrive before the last position update.
  if (value.isCompleted ||
      (value.duration > Duration.zero && value.position >= value.duration)) {
    return PlaybackControl.replay;
  }
  if (!value.isPlaying) return PlaybackControl.play;
  return value.isBuffering ? PlaybackControl.buffering : PlaybackControl.pause;
}

String formatPlaybackTime(Duration value) {
  final h = value.inHours;
  final m = value.inMinutes.remainder(60).toString().padLeft(2, '0');
  final s = value.inSeconds.remainder(60).toString().padLeft(2, '0');
  return h > 0 ? '$h:$m:$s' : '$m:$s';
}

/// A video with a seek bar, skip by double-tapping either side, playback
/// speed and replay. Tapping shows or hides the controls through [onTap];
/// they stay visible while [controlsVisible] is set or the video is paused.
class VideoAsset extends StatefulWidget {
  const VideoAsset({
    super.key,
    required this.file,
    required this.controller,
    required this.active,
    required this.controlsVisible,
    required this.onTap,
  });

  final CloudFile file;
  final AppController controller;
  final bool active;
  final bool controlsVisible;
  final VoidCallback onTap;

  @override
  State<VideoAsset> createState() => _VideoAssetState();
}

class _VideoAssetState extends State<VideoAsset> with WidgetsBindingObserver {
  VideoPlayerController? _player;
  PhoneVideo? _phoneVideo;
  bool _foreground = true;
  bool _loading = false;
  bool _offline = false;
  bool _saving = false;
  String? _error;

  /// The position under the handle while it is being dragged.
  double? _dragging;
  bool _resumeAfterDrag = false;
  double _speed = 1;
  Offset _doubleTap = Offset.zero;
  int _skipDirection = 0;
  Timer? _skipHint;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _autoplay();
  }

  void _autoplay() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (mounted && widget.active && _player == null && !_loading) _play();
  });

  @override
  void didUpdateWidget(VideoAsset oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.active) {
      if (oldWidget.active) _remember();
      _player?.pause();
    } else if (!oldWidget.active) {
      _autoplay();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (state != AppLifecycleState.resumed) {
      _remember();
      _player?.pause();
    }
  }

  void _remember() {
    final value = _player?.value;
    if (value != null && value.isInitialized) {
      widget.controller.preferences.remember(
        widget.file,
        value.position,
        value.duration,
      );
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _skipHint?.cancel();
    _remember();
    unawaited(_release(_player, _phoneVideo));
    super.dispose();
  }

  Future<void> _release(
    VideoPlayerController? player,
    PhoneVideo? video,
  ) async {
    try {
      await player?.dispose();
    } finally {
      await video?.release();
    }
  }

  /// Prefer playing in place. Scoped storage and edited or iCloud-backed
  /// videos may instead need an exported, correctly named local file.
  Future<(VideoPlayerController, PhoneVideo)> _openLocal(
    String id, {
    required bool copy,
  }) async {
    final name = widget.file.name;
    final source = await widget.controller.phone.video(id, copy: copy);
    final media = await source.named(name);
    final player = VideoPlayerController.file(media.file);
    try {
      await player.initialize().timeout(const Duration(seconds: 45));
      return (player, media);
    } on Object {
      await _release(player, media);
      rethrow;
    }
  }

  Future<void> _play({bool preferStream = false}) async {
    if (_loading || !widget.active) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    VideoPlayerController? player;
    PhoneVideo? local;
    final id = widget.file.onPhone?.id;
    try {
      if (id != null) {
        try {
          (player, local) = await _openLocal(
            id,
            copy: _player?.value.hasError == true,
          );
        } on Object {
          if (!mounted) return;
          (player, local) = await _openLocal(id, copy: true);
        }
      } else {
        final playback = await widget.controller.preparePlayback(
          widget.file,
          preferStream: preferStream,
        );
        final copy = playback.offline;
        final source = playback.source;
        if (!mounted) return;
        if (copy != null) {
          player = VideoPlayerController.file(copy);
        } else if (source != null) {
          player = VideoPlayerController.networkUrl(
            source.uri,
            httpHeaders: source.headers,
          );
        } else {
          throw const CloudException('Reconnect to stream this video.');
        }
        await player.initialize().timeout(const Duration(seconds: 45));
        _offline = copy != null;
      }
      if (!mounted) {
        await _release(player, local);
        return;
      }
      final resume = widget.controller.preferences.position(widget.file);
      if (resume > Duration.zero && resume < player.value.duration) {
        await player.seekTo(resume);
      }
      await player.setLooping(false);
      await player.setPlaybackSpeed(_speed);
      if (!mounted) {
        await _release(player, local);
        return;
      }
      final previous = _player;
      final oldCopy = _phoneVideo;
      _player = player;
      _phoneVideo = local;
      unawaited(_release(previous, oldCopy));
      if (widget.active && _foreground) await player.play();
    } catch (e) {
      if (identical(_player, player)) {
        _player = null;
        _phoneVideo = null;
      }
      await _release(player, local);
      if (mounted) {
        _error = id != null
            ? 'Could not play this video. Check photo access and whether the original is available.'
            : e is CloudException
            ? e.message
            : 'This video could not be streamed. The format may be unsupported '
                  'on this device — save it offline or open it in another app.';
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _saveOffline() async {
    setState(() => _saving = true);
    try {
      await widget.controller.saveOffline(widget.file);
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Saved for offline replay')));
      final resume = _player?.value.position;
      await _play();
      if (resume != null) await _player?.seekTo(resume);
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _togglePlay(VideoPlayerController player) async {
    final value = player.value;
    if (playbackControl(value) == PlaybackControl.replay) {
      await player.seekTo(Duration.zero);
      if (!mounted || !widget.active || !_foreground || player != _player) {
        return;
      }
    } else if (value.isPlaying) {
      return player.pause();
    }
    await player.play();
  }

  Future<void> _skipBy(VideoPlayerController player, int direction) async {
    final value = player.value;
    final target = value.position + _skip * direction;
    await player.seekTo(
      target < Duration.zero
          ? Duration.zero
          : target > value.duration
          ? value.duration
          : target,
    );
    if (!mounted || !widget.active) return;
    _skipHint?.cancel();
    setState(() => _skipDirection = direction);
    _skipHint = Timer(const Duration(milliseconds: 700), () {
      if (mounted) setState(() => _skipDirection = 0);
    });
  }

  void _onDoubleTap(VideoPlayerController player, double width) {
    if (!widget.active) return;
    final third = width / 3;
    if (_doubleTap.dx < third) {
      _skipBy(player, -1);
    } else if (_doubleTap.dx > width - third) {
      _skipBy(player, 1);
    } else {
      _togglePlay(player);
    }
  }

  void _seekStarted(VideoPlayerController player) {
    _resumeAfterDrag = player.value.isPlaying;
    if (_resumeAfterDrag) player.pause();
  }

  Future<void> _seekEnded(VideoPlayerController player, double value) async {
    await player.seekTo(Duration(milliseconds: value.round()));
    if (!mounted) return;
    setState(() => _dragging = null);
    if (_resumeAfterDrag && widget.active && _foreground) await player.play();
  }

  @override
  Widget build(BuildContext context) {
    final player = _player;
    if (player == null || !player.value.isInitialized) return _poster();
    return ValueListenableBuilder<VideoPlayerValue>(
      valueListenable: player,
      builder: (context, value, _) {
        if (value.hasError) return _poster();
        final control = playbackControl(value);
        final showControls =
            widget.controlsVisible ||
            !value.isPlaying ||
            control == PlaybackControl.replay ||
            _dragging != null;
        return LayoutBuilder(
          builder: (context, box) => Stack(
            alignment: Alignment.center,
            children: [
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: widget.onTap,
                  onDoubleTapDown: (d) => _doubleTap = d.localPosition,
                  onDoubleTap: () => _onDoubleTap(player, box.maxWidth),
                  child: Center(
                    child: AspectRatio(
                      aspectRatio: value.aspectRatio,
                      child: VideoPlayer(player),
                    ),
                  ),
                ),
              ),
              if (_skipDirection != 0) _skipIndicator(),
              if (control == PlaybackControl.buffering)
                const IgnorePointer(
                  child: CircularProgressIndicator(
                    color: Colors.white,
                    semanticsLabel: 'Buffering video',
                  ),
                )
              else if (showControls)
                _centerButton(player, control),
              if (showControls) _controlBar(player, value),
            ],
          ),
        );
      },
    );
  }

  Widget _centerButton(VideoPlayerController player, PlaybackControl control) {
    final ended = control == PlaybackControl.replay;
    return IconButton.filled(
      key: const ValueKey('video-toggle'),
      iconSize: 44,
      style: IconButton.styleFrom(
        backgroundColor: Colors.black54,
        foregroundColor: Colors.white,
      ),
      tooltip: ended
          ? 'Replay video'
          : control == PlaybackControl.pause
          ? 'Pause video'
          : 'Play video',
      onPressed: widget.active ? () => _togglePlay(player) : null,
      icon: Icon(
        ended
            ? Icons.replay_rounded
            : control == PlaybackControl.pause
            ? Icons.pause_rounded
            : Icons.play_arrow_rounded,
      ),
    );
  }

  Widget _skipIndicator() => Positioned(
    left: _skipDirection < 0 ? 32 : null,
    right: _skipDirection > 0 ? 32 : null,
    child: IgnorePointer(
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: const BoxDecoration(
          color: Colors.black54,
          shape: BoxShape.circle,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              _skipDirection < 0
                  ? Icons.fast_rewind_rounded
                  : Icons.fast_forward_rounded,
              color: Colors.white,
            ),
            const Text(
              '10 s',
              style: TextStyle(color: Colors.white, fontSize: 12),
            ),
          ],
        ),
      ),
    ),
  );

  Widget _controlBar(VideoPlayerController player, VideoPlayerValue value) {
    final total = value.duration.inMilliseconds.toDouble();
    final position = (_dragging ?? value.position.inMilliseconds.toDouble())
        .clamp(0, total > 0 ? total : 1)
        .toDouble();
    const style = TextStyle(color: Colors.white, fontSize: 12);
    return Positioned(
      left: 8,
      right: 8,
      bottom:
          (widget.controlsVisible
              ? 82 + MediaQuery.textScalerOf(context).scale(12) * 1.6
              : 12) +
          MediaQuery.paddingOf(context).bottom,
      child: Material(
        color: Colors.black54,
        borderRadius: BorderRadius.circular(20),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
          child: Row(
            children: [
              Text(
                formatPlaybackTime(Duration(milliseconds: position.round())),
                style: style,
              ),
              Expanded(
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 3,
                    thumbShape: const RoundSliderThumbShape(
                      enabledThumbRadius: 7,
                    ),
                    overlayShape: const RoundSliderOverlayShape(
                      overlayRadius: 18,
                    ),
                    activeTrackColor: Colors.white,
                    inactiveTrackColor: Colors.white24,
                    thumbColor: Colors.white,
                  ),
                  child: Slider(
                    key: const ValueKey('video-seek'),
                    value: position,
                    secondaryTrackValue: value.buffered.isEmpty
                        ? null
                        : value.buffered.last.end.inMilliseconds
                              .toDouble()
                              .clamp(0.0, total),
                    secondaryActiveColor: Colors.white54,
                    max: total > 0 ? total : 1,
                    semanticFormatterCallback: (v) =>
                        formatPlaybackTime(Duration(milliseconds: v.round())),
                    onChangeStart: widget.active && total > 0
                        ? (_) => _seekStarted(player)
                        : null,
                    onChanged: widget.active && total > 0
                        ? (v) => setState(() => _dragging = v)
                        : null,
                    onChangeEnd: widget.active && total > 0
                        ? (v) => _seekEnded(player, v)
                        : null,
                  ),
                ),
              ),
              Text(formatPlaybackTime(value.duration), style: style),
              PopupMenuButton<double>(
                tooltip: 'Playback speed',
                initialValue: _speed,
                onSelected: (speed) {
                  setState(() => _speed = speed);
                  player.setPlaybackSpeed(speed);
                },
                itemBuilder: (_) => [
                  for (final speed in _speeds)
                    PopupMenuItem(value: speed, child: Text('$speed×')),
                ],
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  child: Text('$_speed×', style: style),
                ),
              ),
              IconButton(
                key: const ValueKey('video-volume'),
                tooltip: value.volume == 0 ? 'Unmute' : 'Mute',
                color: Colors.white,
                onPressed: () => player.setVolume(value.volume == 0 ? 1 : 0),
                icon: Icon(
                  value.volume == 0
                      ? Icons.volume_off_rounded
                      : Icons.volume_up_rounded,
                ),
              ),
              if (widget.file.onPhone != null)
                const Padding(
                  padding: EdgeInsets.all(8),
                  child: Icon(
                    Icons.phone_android_outlined,
                    size: 20,
                    semanticLabel: 'Playing from this phone',
                  ),
                )
              else if (_offline)
                const Padding(
                  padding: EdgeInsets.all(8),
                  child: Tooltip(
                    message: 'Playing offline copy',
                    child: Icon(
                      Icons.offline_pin_rounded,
                      color: Colors.white,
                      size: 20,
                    ),
                  ),
                )
              else if (_saving)
                const Padding(
                  padding: EdgeInsets.all(10),
                  child: SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  ),
                )
              else
                IconButton(
                  tooltip: 'Save offline',
                  color: Colors.white,
                  onPressed: widget.controller.busy ? null : _saveOffline,
                  icon: const Icon(Icons.download_for_offline_outlined),
                ),
            ],
          ),
        ),
      ),
    );
  }

  /// What shows before the video is ready: its preview, with a play button,
  /// a spinner, or why it could not start.
  Widget _poster() => Stack(
    alignment: Alignment.center,
    children: [
      Positioned.fill(
        child: widget.file.onPhone != null
            ? PhoneTile(
                file: widget.file,
                thumbnails: widget.controller.phone.thumbnails!,
                size: 1280,
                fit: BoxFit.contain,
              )
            : MediaTile(
                file: widget.file,
                controller: widget.controller,
                previewSize: 1280,
              ),
      ),
      Positioned.fill(child: Container(color: Colors.black38)),
      Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_loading)
              const CircularProgressIndicator(color: Colors.white)
            else
              IconButton.filled(
                iconSize: 48,
                tooltip: 'Play video',
                onPressed: widget.active ? _play : null,
                icon: const Icon(Icons.play_arrow_rounded),
              ),
            if (_error case final error?) ...[
              const SizedBox(height: 16),
              Text(
                error,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white),
              ),
              const SizedBox(height: 12),
              if (widget.file.onPhone == null)
                FilledButton.tonalIcon(
                  onPressed: _saving || widget.controller.busy
                      ? null
                      : _saveOffline,
                  icon: const Icon(Icons.download_for_offline_outlined),
                  label: Text(_saving ? 'Saving…' : 'Save offline & play'),
                ),
            ],
          ],
        ),
      ),
    ],
  );
}
