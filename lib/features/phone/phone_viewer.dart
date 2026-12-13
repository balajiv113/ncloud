import 'dart:async';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../../models.dart';
import '../viewer/zoom_asset.dart';
import 'phone_timeline.dart';

/// Only image loading differs from the cloud. Paging, zoom, controls, and
/// video playback belong to the shared viewer.
class PhonePhotoPage extends StatefulWidget {
  const PhonePhotoPage({
    super.key,
    required this.file,
    required this.phone,
    required this.active,
    required this.onZoomChanged,
    required this.onTap,
  });
  final CloudFile file;
  final PhoneTimeline phone;
  final bool active;
  final ValueChanged<bool> onZoomChanged;
  final VoidCallback onTap;

  @override
  State<PhonePhotoPage> createState() => _PhonePhotoPageState();
}

class _PhonePhotoPageState extends State<PhonePhotoPage> {
  late final Future<Uint8List?> _picture = widget.phone.thumbnails!.of(
    widget.file.onPhone!.id,
    2048,
  );
  ImageProvider? _full;
  Timer? _load;

  @override
  void initState() {
    super.initState();
    _schedule();
  }

  @override
  void didUpdateWidget(PhonePhotoPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active) _schedule();
  }

  void _schedule() {
    _load?.cancel();
    if (!widget.active || _full != null) return;
    _load = Timer(const Duration(milliseconds: 250), () async {
      try {
        final image = await widget.phone.image(widget.file.onPhone!.id);
        if (mounted && widget.active && image != null) {
          setState(() => _full = image);
        }
      } on Object {
        // Keep the preview if Photos cannot provide the original.
      }
    });
  }

  @override
  void dispose() {
    _load?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ZoomView(
    onTap: widget.onTap,
    onZoomChanged: widget.onZoomChanged,
    child: Stack(
      fit: StackFit.expand,
      children: [
        FutureBuilder<Uint8List?>(
          future: _picture,
          builder: (context, snapshot) {
            if (snapshot.data case final bytes?) {
              return Image.memory(
                bytes,
                fit: BoxFit.contain,
                gaplessPlayback: true,
              );
            }
            if (_full != null) return const SizedBox.shrink();
            return Center(
              child: snapshot.connectionState == ConnectionState.done
                  ? const Icon(
                      Icons.broken_image_outlined,
                      color: Colors.white54,
                      size: 48,
                    )
                  : const CircularProgressIndicator(),
            );
          },
        ),
        if (_full case final full?)
          Image(
            image: ResizeImage(
              full,
              width: 4096,
              height: 4096,
              policy: ResizeImagePolicy.fit,
            ),
            fit: BoxFit.contain,
            gaplessPlayback: true,
            errorBuilder: (_, _, _) => const SizedBox.shrink(),
          ),
      ],
    ),
  );
}
