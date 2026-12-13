import 'package:material_ui/material_ui.dart';

import '../../app/app_controller.dart';
import '../../models.dart';
import '../../shared/ui/media_tile.dart';

/// A photo from the cloud that can be pinched, panned and double-tapped to zoom.
class ZoomAsset extends StatelessWidget {
  const ZoomAsset({
    super.key,
    required this.file,
    required this.controller,
    required this.onTap,
    this.onZoomChanged,
  });

  final CloudFile file;
  final AppController controller;
  final VoidCallback onTap;
  final ValueChanged<bool>? onZoomChanged;

  static const maxScale = ZoomView.maxScale;
  static const doubleTapScale = ZoomView.doubleTapScale;

  @override
  Widget build(BuildContext context) => ZoomView(
    onTap: onTap,
    onZoomChanged: onZoomChanged,
    child: SizedBox.expand(
      child: MediaTile(
        file: file,
        controller: controller,
        fit: BoxFit.contain,
        previewSize: 1280,
      ),
    ),
  );
}

/// Anything that can be pinched, panned and double-tapped to zoom: the cloud's
/// photos and the phone's use the same one, so they behave the same.
///
/// [onZoomChanged] reports when the content leaves or returns to its fitted
/// size, so the page view around it can stop swiping while it is zoomed.
class ZoomView extends StatefulWidget {
  const ZoomView({
    super.key,
    required this.child,
    required this.onTap,
    this.onZoomChanged,
  });

  final Widget child;
  final VoidCallback onTap;
  final ValueChanged<bool>? onZoomChanged;

  static const maxScale = 6.0;
  static const doubleTapScale = 2.5;

  @override
  State<ZoomView> createState() => _ZoomViewState();
}

class _ZoomViewState extends State<ZoomView>
    with SingleTickerProviderStateMixin {
  final _transform = TransformationController();
  late final AnimationController _animation;
  Offset _tap = Offset.zero;
  bool _zoomed = false;
  final _points = <int, Offset>{};
  double? _span;
  double _startScale = 1;
  Offset _anchor = Offset.zero;
  Matrix4Tween? _tween;

  @override
  void initState() {
    super.initState();
    _animation =
        AnimationController(
          vsync: this,
          duration: const Duration(milliseconds: 220),
        )..addListener(() {
          if (_tween case final tween?) {
            _transform.value = tween.evaluate(_animation);
          }
        });
    _transform.addListener(_scaleChanged);
  }

  @override
  void dispose() {
    _animation.dispose();
    _transform
      ..removeListener(_scaleChanged)
      ..dispose();
    super.dispose();
  }

  void _scaleChanged() {
    final zoomed = _transform.value.getMaxScaleOnAxis() > 1.01;
    if (zoomed == _zoomed) return;
    setState(() => _zoomed = zoomed);
    if (_span == null) widget.onZoomChanged?.call(zoomed);
  }

  // PageView and InteractiveViewer compete for the first horizontal movement.
  // Lock paging on second contact, before either drag passes its threshold.
  void _down(PointerDownEvent event) {
    _animation.stop();
    _points[event.pointer] = event.localPosition;
    if (_points.length != 2) return;
    final a = _points.values.first, b = _points.values.last;
    _startScale = _transform.value.getMaxScaleOnAxis();
    _anchor = _transform.toScene((a + b) / 2);
    setState(() => _span = (a - b).distance.clamp(1.0, double.infinity));
    widget.onZoomChanged?.call(true);
  }

  void _move(PointerMoveEvent event) {
    if (!_points.containsKey(event.pointer)) return;
    _points[event.pointer] = event.localPosition;
    final span = _span;
    if (span == null || _points.length != 2) return;
    final a = _points.values.first, b = _points.values.last;
    final scale = (_startScale * (a - b).distance / span).clamp(
      1.0,
      ZoomView.maxScale,
    );
    final offset = (a + b) / 2 - _anchor * scale;
    final size = context.size!;
    _transform.value = Matrix4.translationValues(
      offset.dx.clamp(size.width * (1 - scale), 0.0),
      offset.dy.clamp(size.height * (1 - scale), 0.0),
      0,
    )..scaleByDouble(scale, scale, 1, 1);
  }

  void _up(PointerEvent event) {
    _points.remove(event.pointer);
    if (_span == null || _points.length >= 2) return;
    if (!_zoomed) _transform.value = Matrix4.identity();
    setState(() => _span = null);
    widget.onZoomChanged?.call(_zoomed);
  }

  void _toggleZoom() {
    final from = _transform.value;
    final to = _zoomed
        ? Matrix4.identity()
        : (Matrix4.translationValues(
            -_tap.dx * (ZoomView.doubleTapScale - 1),
            -_tap.dy * (ZoomView.doubleTapScale - 1),
            0,
          )..scaleByDouble(
            ZoomView.doubleTapScale,
            ZoomView.doubleTapScale,
            1,
            1,
          ));
    if (MediaQuery.disableAnimationsOf(context)) {
      _transform.value = to;
      return;
    }
    _tween = Matrix4Tween(begin: from, end: to);
    _animation.forward(from: 0);
  }

  @override
  Widget build(BuildContext context) => Listener(
    onPointerDown: _down,
    onPointerMove: _move,
    onPointerUp: _up,
    onPointerCancel: _up,
    child: GestureDetector(
      onTap: widget.onTap,
      onDoubleTapDown: (details) => _tap = details.localPosition,
      onDoubleTap: _toggleZoom,
      child: InteractiveViewer(
        transformationController: _transform,
        panEnabled: _zoomed && _span == null,
        scaleEnabled: _span == null,
        maxScale: ZoomView.maxScale,
        child: widget.child,
      ),
    ),
  );
}
