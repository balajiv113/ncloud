import 'package:material_ui/material_ui.dart';

import '../browse_target.dart';

class NavigationDock extends StatelessWidget {
  const NavigationDock({
    super.key,
    required this.active,
    required this.showDrive,
    required this.busy,
    required this.onSelect,
  });

  final Destination active;
  final bool showDrive;
  final bool busy;
  final ValueChanged<Destination> onSelect;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final destinations = [
      (Destination.timeline, 'Photos', Icons.photo_library_outlined),
      (Destination.albums, 'Albums', Icons.collections_bookmark_outlined),
      (Destination.explore, 'Explore', Icons.explore_outlined),
      if (showDrive) (Destination.drive, 'Drive', Icons.folder_outlined),
    ];
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 180);
    return Material(
      color: colors.surface,
      child: SafeArea(
        top: false,
        child: Align(
          heightFactor: 1,
          child: AnimatedContainer(
            key: const ValueKey('navigation-dock'),
            duration: duration,
            constraints: const BoxConstraints(maxWidth: 560),
            padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                for (final (destination, label, icon) in destinations)
                  Expanded(
                    child: Semantics(
                      selected: active == destination,
                      button: true,
                      enabled: !busy,
                      child: Tooltip(
                        message: label,
                        child: InkWell(
                          key: ValueKey('navigate-${destination.name}'),
                          borderRadius: BorderRadius.circular(18),
                          onTap: busy ? null : () => onSelect(destination),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 4),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                AnimatedContainer(
                                  duration: duration,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 16,
                                    vertical: 4,
                                  ),
                                  decoration: BoxDecoration(
                                    color: active == destination
                                        ? colors.primaryContainer
                                        : Colors.transparent,
                                    borderRadius: BorderRadius.circular(18),
                                  ),
                                  child: Icon(
                                    icon,
                                    size: 22,
                                    color: active == destination
                                        ? colors.onPrimaryContainer
                                        : colors.onSurfaceVariant,
                                  ),
                                ),
                                const SizedBox(height: 3),
                                ExcludeSemantics(
                                  child: Text(
                                    label,
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: active == destination
                                          ? FontWeight.w700
                                          : FontWeight.w500,
                                      color: active == destination
                                          ? colors.primary
                                          : colors.onSurfaceVariant,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
