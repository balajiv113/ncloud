import 'package:flutter_test/flutter_test.dart';
import 'package:ncloud/features/viewer/video_asset.dart';
import 'package:video_player/video_player.dart';

void main() {
  const duration = Duration(seconds: 12);
  const buffering = VideoPlayerValue(
    duration: duration,
    position: Duration(milliseconds: 11950),
    isInitialized: true,
    isPlaying: true,
    isBuffering: true,
  );

  test('replay wins over buffering regardless of final event order', () {
    expect(playbackControl(buffering), PlaybackControl.buffering);
    expect(
      playbackControl(buffering.copyWith(isCompleted: true)),
      PlaybackControl.replay,
    );
    expect(
      playbackControl(buffering.copyWith(position: duration)),
      PlaybackControl.replay,
    );
    expect(
      playbackControl(buffering.copyWith(position: duration, isPlaying: false)),
      PlaybackControl.replay,
    );
  });

  test('a paused video can resume even when buffering has not cleared', () {
    expect(
      playbackControl(buffering.copyWith(isPlaying: false)),
      PlaybackControl.play,
    );
    expect(
      playbackControl(
        buffering.copyWith(position: Duration.zero, isBuffering: false),
      ),
      PlaybackControl.pause,
    );
  });
}
