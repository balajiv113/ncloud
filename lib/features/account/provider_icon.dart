import 'package:material_ui/material_ui.dart';

import '../../app/provider_factory.dart';

/// The adjacent text names the service for screen readers.
class ProviderIcon extends StatelessWidget {
  const ProviderIcon(this.service, {super.key, this.size = 34});
  final CloudService service;
  final double size;
  @override
  Widget build(BuildContext context) => ClipRRect(
    borderRadius: BorderRadius.circular(size * .24),
    child: Image.asset(
      'assets/${service.id}.png',
      width: size,
      height: size,
      filterQuality: FilterQuality.high,
      excludeFromSemantics: true,
    ),
  );
}
