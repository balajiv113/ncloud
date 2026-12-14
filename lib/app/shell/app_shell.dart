import 'dart:async';
import 'dart:io';
import '../../features/backup/ui/backup_shortcut.dart';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../app_controller.dart';
import '../../features/account/login_screen.dart';
import '../../features/albums/album_entries.dart';
import '../../features/albums/album_editor.dart';
import '../browse_target.dart';
import '../../features/timeline/change_monitor.dart';
import 'library_view_state.dart';
import 'library_view.dart';
import '../../features/albums/albums_home.dart';
import '../../features/viewer/asset_viewer.dart';
import '../../discovery_models.dart';
import '../../features/settings/settings_screen.dart';
import '../../features/files/file_actions.dart';
import 'library_app_bar.dart';
import 'navigation_dock.dart';
import 'selection_bar.dart';
import 'view_options_sheet.dart';
import '../../features/files/trash_screen.dart';
import '../../shared/ui/folder_picker.dart';
import '../../models.dart';
import '../../features/map/photo_map_screen.dart';
import '../../core/ui/messages.dart';
import '../../features/albums/album_header.dart';
import '../../features/drive/add_files.dart';
import '../../features/drive/drive_view.dart';
import '../../features/timeline/timeline_overlays.dart';
import '../../features/timeline/timeline_view.dart';
import 'library_scope.dart';
import '../../features/timeline/timeline_sections.dart';

class AppShell extends StatefulWidget {
  const AppShell({super.key, required this.controller});
  final AppController controller;
  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  static const _destinationOrder = [
    Destination.timeline,
    Destination.albums,
    Destination.drive,
  ];
  final _search = TextEditingController();
  final _scroll = ScrollController();
  final Map<Destination, double> _destinationOffsets = {};
  double? _albumReturnOffset;
  late final AnimationController _destinationAnimation;
  late final CurvedAnimation _destinationCurve;
  late Destination _lastDestination;
  double _destinationDirection = 1;
  int _navigationRequest = 0;
  Offset? _navigationDragStart;
  Offset _navigationDrag = Offset.zero;
  final Map<int, Offset> _pointers = {};
  final _view = LibraryViewState();
  final _tracker = TimelineTracker();
  final Set<int> _wantedDays = {};
  bool _requestScheduled = false;
  int _pinchBase = 3;
  double _pinchStart = 0;
  int _prefetchBudget = 2;
  Object? _selectionRequest;
  List<CloudFile>? _completeSelection;
  AppController get c => widget.controller;
  bool get _album => c.destination == Destination.albums;
  bool get _drive => c.destination == Destination.drive;
  bool get _albumHome =>
      _album &&
      !c.smartAlbumOpen &&
      c.directory.isEmpty &&
      c.activeCloudAlbum == null &&
      c.activePerson == null &&
      c.activeMapBounds == null;
  bool get _collection => c.destination.isCollection;
  bool get _atNavigationRoot =>
      c.destination == Destination.timeline ||
      (_albumHome && !_view.albumsExpanded) ||
      (_drive && c.directory.isEmpty);
  bool get _canSwipeDestinations =>
      _atNavigationRoot &&
      !_view.selecting &&
      !_view.searching &&
      !c.busy &&
      !c.loading &&
      (ModalRoute.of(context)?.isCurrent ?? true);
  double get _span => _pointers.length == 2
      ? (_pointers.values.first - _pointers.values.last).distance
      : 0;

  ChangeMonitor? _changes;
  Account? _monitorAccount;
  AppController? _monitorController;
  bool _foreground = true;

  @override
  void initState() {
    super.initState();
    _lastDestination = c.destination;
    _view.density = c.preferences.density;
    c.preferences.addListener(_applyPreferences);
    _destinationAnimation = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 280),
      value: 1,
    );
    _destinationCurve = CurvedAnimation(
      parent: _destinationAnimation,
      curve: Curves.easeOutCubic,
    );
    _scroll.addListener(_prefetch);
    _scroll.addListener(_activity);
    WidgetsBinding.instance.addObserver(this);
    _updateChangeMonitor();
  }

  @override
  void dispose() {
    c.preferences.removeListener(_applyPreferences);
    WidgetsBinding.instance.removeObserver(this);
    _changes?.dispose();
    _search.dispose();
    _scroll.dispose();
    _destinationCurve.dispose();
    _destinationAnimation.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant AppShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != c) {
      oldWidget.controller.preferences.removeListener(_applyPreferences);
      c.preferences.addListener(_applyPreferences);
      _view.density = c.preferences.density;
    }
    _transitionTo(c.destination);
    _updateChangeMonitor(deferStart: true);
  }

  void _updateChangeMonitor({bool deferStart = false}) {
    if (identical(_monitorController, c) &&
        identical(_monitorAccount, c.account)) {
      return;
    }
    _changes?.dispose();
    _monitorController = c;
    _monitorAccount = c.account;
    final monitor = _changes = c.createChangeMonitor(_checkForChanges);
    void start() {
      if (mounted && _foreground && identical(_changes, monitor)) {
        monitor?.activity();
      }
    }

    if (deferStart) {
      WidgetsBinding.instance.addPostFrameCallback((_) => start());
    } else {
      start();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _destinationAnimation.value = 1;
    }
  }

  void _transitionTo(Destination destination) {
    if (destination == _lastDestination) return;
    int index(Destination value) => _destinationOrder.indexOf(value.section);
    _destinationDirection = index(destination) >= index(_lastDestination)
        ? 1
        : -1;
    _lastDestination = destination;
    if (MediaQuery.disableAnimationsOf(context)) {
      _destinationAnimation.value = 1;
    } else {
      _destinationAnimation.forward(from: 0);
    }
  }

  void _startNavigationDrag(DragStartDetails details) {
    _navigationDrag = Offset.zero;
    _navigationDragStart = _canSwipeDestinations && _pointers.length == 1
        ? details.globalPosition
        : null;
  }

  void _updateNavigationDrag(DragUpdateDetails details) {
    if (_navigationDragStart case final start?) {
      _navigationDrag = details.globalPosition - start;
    }
  }

  void _endNavigationDrag(DragEndDetails details) {
    final delta = _navigationDrag;
    final allowed = _navigationDragStart != null && _canSwipeDestinations;
    _navigationDragStart = null;
    if (!allowed ||
        delta.dx.abs() < 72 ||
        delta.dx.abs() < delta.dy.abs() * 1.5) {
      return;
    }
    final forward = Directionality.of(context) == TextDirection.ltr
        ? delta.dx < 0
        : delta.dx > 0;
    final order = [
      for (final d in _destinationOrder)
        if (d != Destination.drive || c.capabilities.files) d,
    ];
    final next = order.indexOf(c.destination) + (forward ? 1 : -1);
    if (next >= 0 && next < order.length) {
      _navigate(order[next]);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _changes?.setForeground(_foreground);
  }

  void _activity() => _changes?.activity();

  Future<bool> _checkForChanges(Set<String>? ids, bool pushed) async {
    if (!_foreground || _view.selecting || _selectionRequest != null) {
      return false;
    }
    final changed = await c.checkForChanges(changedFileIds: ids, force: pushed);
    if (!mounted) return changed;
    if (changed &&
        c.destination == Destination.timeline &&
        (!_scroll.hasClients || _scroll.offset < 120)) {
      c.applyChanges();
    }
    return changed;
  }

  void _showChanges() {
    c.applyChanges();
    if (_scroll.hasClients) {
      _scroll.animateTo(
        0,
        duration: const Duration(milliseconds: 450),
        curve: Curves.easeOutCubic,
      );
    }
  }

  /// Queues indexed days whose placeholders became visible; the controller
  /// loads the most recently requested first.
  void _wantDays(Iterable<int> days) {
    _wantedDays.addAll(days);
    if (_requestScheduled) return;
    _requestScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _requestScheduled = false;
      if (!mounted || _wantedDays.isEmpty) return;
      final days = _wantedDays.toList();
      _wantedDays.clear();
      c.ensureDays(days);
    });
  }

  void _prefetch() {
    if (!_scroll.hasClients ||
        _albumHome ||
        _drive ||
        _selectionRequest != null ||
        _view.query.isNotEmpty ||
        _prefetchBudget <= 0 ||
        c.loading ||
        c.loadingMore ||
        !c.hasMore ||
        c.error != null) {
      return;
    }
    if (_scroll.position.extentAfter < 600) {
      _prefetchBudget--;
      c.loadNextPage();
    }
  }

  /// Leaves search, selection and filters behind and returns to the top.
  void _resetView({bool keepAlbumSection = false}) {
    if (keepAlbumSection && _albumHome && _scroll.hasClients) {
      _albumReturnOffset = _scroll.offset;
    }
    setState(() => _reset(keepAlbumSection: keepAlbumSection));
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  void _reset({bool keepAlbumSection = false}) {
    if (!keepAlbumSection) _albumReturnOffset = null;
    _completeSelection = null;
    _selectionRequest = null;
    _search.clear();
    _view.reset(keepAlbumSection: keepAlbumSection);
    _prefetchBudget = 2;
    _wantedDays.clear();
    _tracker.clear();
  }

  Future<void> _navigate(Destination destination) async {
    _activity();
    final previous = c.destination;
    if (previous != destination && _atNavigationRoot && _scroll.hasClients) {
      _destinationOffsets[previous] = _scroll.offset;
    }
    final request = ++_navigationRequest;
    _resetView();
    _transitionTo(destination);
    await c.select(destination);
    if (!mounted || previous == destination) return;
    final offset = _destinationOffsets[destination];
    if (offset == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          request != _navigationRequest ||
          c.destination != destination ||
          !_atNavigationRoot ||
          !_scroll.hasClients) {
        return;
      }
      _scroll.jumpTo(offset.clamp(0, _scroll.position.maxScrollExtent));
    });
  }

  void _back() {
    if (_view.selecting) {
      setState(() => _view.selected.clear());
    } else if (_albumHome && _view.albumsExpanded) {
      _resetView();
    } else if ((_album && !_albumHome) ||
        c.destination == Destination.sharedFolder) {
      final offset = _albumReturnOffset ?? 0;
      _albumReturnOffset = null;
      setState(() => _reset(keepAlbumSection: true));
      c.select(Destination.albums);
      _restoreScroll(c.target, offset);
    } else if (_collection) {
      _navigate(Destination.albums);
    } else {
      _resetView();
      c.goTo(c.directory.sublist(0, c.directory.length - 1));
    }
  }

  bool get _serverMatches =>
      c.mediaLibrary &&
      c.target is TimelineTarget &&
      _view.query.trim().isNotEmpty &&
      _view.query.trim() == c.serverSearchText;

  List<CloudFile> get _visible => _serverMatches
      ? filterAndSortFiles(
          c.serverSearchResults,
          query: '',
          filter: _view.filter,
          sort: _view.sort,
          drive: false,
          collection: false,
        )
      : _view.visibleFiles(
          _view.query.isEmpty
              ? c.timelineItems
              : _withServerResults(c.timelineItems),
          drive: _drive,
          driveSort: c.preferences.driveSort,
          collection: _collection,
        );

  List<CloudFile> _withServerResults(List<CloudFile> items) {
    if (_album || c.destination == Destination.sharedFolder) return items;
    final root = c.target is TimelineTarget ? c.account?.photoRoot : null;
    final keys = {for (final f in items) f.key};
    return [
      ...items,
      for (final f in c.serverSearchResults)
        if ((root == null || pathStartsWith(f.path, root)) && keys.add(f.key))
          f,
    ];
  }

  void _toggle(CloudFile file) {
    if (c.busy || file.readOnly) return;
    HapticFeedback.selectionClick();
    setState(() => _view.toggle(file));
  }

  void _restoreScroll(
    BrowseTarget target,
    double offset, {
    String? key,
    double? rowY,
  }) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !identical(c.target, target) || !_scroll.hasClients) {
        return;
      }
      final row = key == null ? null : _tracker.offsetOf(key);
      final desired = row != null && rowY != null ? row - rowY : offset;
      final position = _scroll.position;
      final next = desired.clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      );
      if ((position.pixels - next).abs() > .5) _scroll.jumpTo(next);
    });
  }

  Future<void> _open(CloudFile file, List<CloudFile> visible) async {
    if (_view.selecting) {
      _toggle(file);
    } else if (file.isDirectory) {
      _resetView();
      c.openFolder(file);
    } else if (file.isMedia) {
      final media = visible.where((f) => f.isMedia).toList();
      final target = c.target;
      final offset = _scroll.hasClients ? _scroll.offset : 0.0;
      final row = _drive ? null : _tracker.offsetOf(file.key);
      final rowY = row == null ? null : row - offset;
      await Navigator.push(
        context,
        PageRouteBuilder<void>(
          transitionDuration: MediaQuery.disableAnimationsOf(context)
              ? Duration.zero
              : const Duration(milliseconds: 180),
          reverseTransitionDuration: MediaQuery.disableAnimationsOf(context)
              ? Duration.zero
              : const Duration(milliseconds: 150),
          pageBuilder: (_, _, _) => AssetViewer(
            files: media,
            initialIndex: media.indexWhere((f) => f.key == file.key),
            controller: c,
          ),
          transitionsBuilder: (_, animation, _, child) => FadeTransition(
            opacity: animation.drive(CurveTween(curve: Curves.easeOut)),
            child: child,
          ),
        ),
      );
      if (mounted && identical(c.target, target)) {
        _restoreScroll(target, offset, key: file.key, rowY: rowY);
      }
    } else {
      fileActions(context, c, file);
    }
  }

  void _applyPreferences() {
    if (!mounted) return;
    if (c.preferences.density != _view.density) {
      _changeDensity(c.preferences.density);
    } else {
      setState(() {});
    }
  }

  void _changeDensity(int value) {
    if (value == _view.density) return;
    final anchor = _scroll.hasClients
        ? _tracker.anchorAt(_scroll.offset)
        : null;
    setState(() => _view.density = value);
    if (c.preferences.density != value) c.preferences.update(density: value);
    if (anchor != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_scroll.hasClients) return;
        if (_tracker.offsetOf(anchor) case final offset?) {
          _scroll.jumpTo(offset.clamp(0, _scroll.position.maxScrollExtent));
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _prefetch();
    });
    if (!_view.selecting) _completeSelection = null;
    final files = _albumHome ? <CloudFile>[] : _visible;
    // Search can also show results outside the open folder. Never include
    // those in a folder-wide action, even when the names match.
    final folder = c.directory;
    final selectable = files.where(
      (f) =>
          !f.readOnly &&
          (!_drive ||
              (f.path.length == folder.length + 1 &&
                  pathStartsWith(f.path, folder))),
    );
    final allSelected =
        _view.selecting &&
        (_serverMatches ||
            !c.hasMore ||
            _completeSelection != null &&
                _completeSelection!.every(
                  (f) => _view.selected.containsKey(f.key),
                )) &&
        selectable.every((f) => _view.selected.containsKey(f.key));
    final theme = Theme.of(context);
    final detail =
        (_albumHome && _view.albumsExpanded) ||
        (!_albumHome && (_album || _collection));
    final title =
        (c.activeMapBounds == null ? null : 'Photos in this area') ??
        c.activePerson?.label ??
        c.activeCloudAlbum?.name ??
        (_collection
            ? switch (c.destination) {
                Destination.favorites => 'Favorites',
                Destination.sharedFolder => c.directory.last,
                _ => 'Offline',
              }
            : _album
            ? (_albumHome
                  ? (_view.albumsExpanded
                        ? (_view.showPeople
                              ? 'People'
                              : _view.showPhoneAlbums
                              ? 'On this device'
                              : 'Albums')
                        : 'Albums')
                  : c.directory.lastOrNull ?? 'Photos')
            : _drive
            ? (c.directory.lastOrNull ?? 'Drive')
            : _view.filter == MediaFilter.videos
            ? 'Videos'
            : 'Photos');
    return PopScope(
      canPop:
          _selectionRequest == null &&
          !_view.selecting &&
          !detail &&
          c.directory.isEmpty &&
          !c.busy,
      onPopInvokedWithResult: (didPop, _) {
        if (_selectionRequest != null) {
          setState(() => _selectionRequest = null);
          return;
        }
        if (!didPop && !c.busy) _back();
      },
      child: Scaffold(
        extendBody: true,
        body: SafeArea(
          bottom: false,
          child: GestureDetector(
            key: const ValueKey('destination-gestures'),
            behavior: HitTestBehavior.translucent,
            onHorizontalDragStart: _startNavigationDrag,
            onHorizontalDragUpdate: _updateNavigationDrag,
            onHorizontalDragEnd: _endNavigationDrag,
            onHorizontalDragCancel: () => _navigationDragStart = null,
            child: FadeTransition(
              key: const ValueKey('destination-fade'),
              opacity: Tween<double>(
                begin: .6,
                end: 1,
              ).animate(_destinationCurve),
              child: SlideTransition(
                key: const ValueKey('destination-slide'),
                textDirection: Directionality.of(context),
                position: Tween<Offset>(
                  begin: Offset(.045 * _destinationDirection, 0),
                  end: Offset.zero,
                ).animate(_destinationCurve),
                // Keep one live scroll tree: outgoing copies would share the
                // controller and continue requesting timeline pages.
                child: Stack(
                  children: [
                    RefreshIndicator(
                      onRefresh: () async {
                        if (c.busy) return;
                        setState(() {
                          _view.selected.clear();
                          _prefetchBudget = 2;
                        });
                        await c.load();
                      },
                      child: Listener(
                        onPointerDown: (event) {
                          _activity();
                          _pointers[event.pointer] = event.position;
                          if (_pointers.length == 2) {
                            _navigationDragStart = null;
                            _pinchBase = _view.density;
                            _pinchStart = _span;
                          }
                        },
                        onPointerMove: (event) {
                          if (!_pointers.containsKey(event.pointer)) return;
                          _pointers[event.pointer] = event.position;
                          if (_pointers.length != 2 ||
                              _drive ||
                              _albumHome ||
                              _pinchStart <= 0) {
                            return;
                          }
                          final scale = _span / _pinchStart;
                          final next = scale > 1.3
                              ? (_pinchBase - 1).clamp(2, 6)
                              : scale < .75
                              ? (_pinchBase + 1).clamp(2, 6)
                              : _view.density;
                          _changeDensity(next);
                        },
                        onPointerUp: (event) => _pointers.remove(event.pointer),
                        onPointerCancel: (event) =>
                            _pointers.remove(event.pointer),
                        child: NotificationListener<ScrollNotification>(
                          onNotification: (notification) {
                            if ((notification is ScrollUpdateNotification &&
                                    notification.dragDetails != null) ||
                                (notification is OverscrollNotification &&
                                    notification.dragDetails != null)) {
                              _prefetchBudget = 2;
                              _prefetch();
                            }
                            return false;
                          },
                          child: CustomScrollView(
                            controller: _scroll,
                            physics: const AlwaysScrollableScrollPhysics(),
                            // Builds and fetches roughly a screen ahead so tiles
                            // are painted before they scroll into view.
                            scrollCacheExtent: const ScrollCacheExtent.pixels(
                              1200,
                            ),
                            slivers: [
                              LibraryAppBar(
                                allSelected: allSelected,
                                onSelectAll:
                                    _albumHome ||
                                        c.loading ||
                                        (selectable.isEmpty && !c.hasMore)
                                    ? null
                                    : () => _selectAll(selectable, allSelected),
                                backup:
                                    c.destination == Destination.timeline &&
                                        (Platform.isAndroid || Platform.isIOS)
                                    ? BackupShortcut(
                                        controller: c,
                                        compact: true,
                                      )
                                    : null,
                                title: _view.selecting
                                    ? '${_view.selected.length} selected'
                                    : title,
                                showBack:
                                    _view.selecting ||
                                    detail ||
                                    c.directory.isNotEmpty,
                                selecting: _view.selecting,
                                busy: c.busy,
                                searching: _view.searching,
                                searchController: _search,
                                initial:
                                    (c
                                                .account
                                                ?.displayName
                                                .characters
                                                .firstOrNull ??
                                            'N')
                                        .toUpperCase(),
                                showSettings: !detail,
                                onBack: _back,
                                onQueryChanged: (value) =>
                                    setState(() => _view.query = value),
                                onQuerySubmitted: (value) =>
                                    unawaited(c.searchServer(value)),
                                onToggleSearch: () => setState(() {
                                  _view.toggleSearch();
                                  if (!_view.searching) _search.clear();
                                }),
                                onViewOptions: _viewOptions,
                                onSettings: () => Navigator.push(
                                  context,
                                  MaterialPageRoute<void>(
                                    builder: (_) =>
                                        SettingsScreen(controller: c),
                                  ),
                                ),
                              ),
                              SliverToBoxAdapter(
                                child: SizedBox(
                                  height: 2,
                                  child:
                                      c.busy ||
                                          (!_scope.indexedLayout &&
                                              (c.refreshing || c.loadingMore))
                                      ? LinearProgressIndicator(
                                          minHeight: 2,
                                          value: c.uploading != null
                                              ? c.uploadProgress
                                              : c.busy && c.total > 0
                                              ? c.completed / c.total
                                              : null,
                                        )
                                      : null,
                                ),
                              ),
                              if (c.uploading case final name?)
                                SliverToBoxAdapter(
                                  child: ListTile(
                                    title: Text(
                                      name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                    subtitle: Text(
                                      'Uploading ${c.completed + 1} of ${c.total} · ${(c.uploadProgress * 100).floor()}%',
                                    ),
                                    trailing: c.total > 1
                                        ? TextButton(
                                            onPressed: c.stoppingUploads
                                                ? null
                                                : c.stopUploads,
                                            child: Text(
                                              c.stoppingUploads
                                                  ? 'Stopping…'
                                                  : 'Stop after file',
                                            ),
                                          )
                                        : null,
                                  ),
                                ),
                              if (c.destination == Destination.timeline &&
                                  !_view.selecting &&
                                  !_view.searching &&
                                  (Platform.isAndroid || Platform.isIOS))
                                SliverToBoxAdapter(
                                  child: BackupShortcut(controller: c),
                                ),
                              if (c.offline)
                                SliverToBoxAdapter(
                                  child: ListTile(
                                    leading: const Icon(
                                      Icons.cloud_off_outlined,
                                    ),
                                    title: Text('${c.serviceName} unavailable'),
                                    subtitle: Text(
                                      c.items.isEmpty
                                          ? 'Retrying automatically.'
                                          : 'Showing saved content. Retrying automatically.',
                                    ),
                                    trailing: IconButton(
                                      tooltip: 'Retry connection',
                                      onPressed: c.busy ? null : c.load,
                                      icon: const Icon(Icons.refresh),
                                    ),
                                    onTap: c.busy
                                        ? null
                                        : () => _navigate(Destination.offline),
                                  ),
                                )
                              else if ((c.error ??
                                      (_albumHome ? c.catalogueError : null))
                                  case final error?)
                                SliverToBoxAdapter(
                                  child: Padding(
                                    padding: const EdgeInsets.all(16),
                                    child: MessageCard(
                                      message: error,
                                      isError: true,
                                      onRetry:
                                          c.loading || c.loadingMore || c.busy
                                          ? null
                                          : c.load,
                                    ),
                                  ),
                                ),
                              if (c.needsReconnect)
                                SliverToBoxAdapter(
                                  child: Center(
                                    child: FilledButton(
                                      onPressed: () => reconnect(context, c),
                                      child: Text('Reconnect ${c.serviceName}'),
                                    ),
                                  ),
                                ),
                              if (c.notice case final notice?)
                                SliverToBoxAdapter(
                                  child: Padding(
                                    padding: const EdgeInsets.fromLTRB(
                                      16,
                                      8,
                                      16,
                                      4,
                                    ),
                                    child: Text(
                                      notice,
                                      style: TextStyle(
                                        color: theme.colorScheme.primary,
                                      ),
                                    ),
                                  ),
                                ),
                              if ((_album ||
                                      c.destination ==
                                          Destination.sharedFolder) &&
                                  !_albumHome &&
                                  c.activeCloudAlbum == null &&
                                  c.activePerson == null &&
                                  c.activeMapBounds == null)
                                SliverToBoxAdapter(
                                  child: AlbumHeader(scope: _scope),
                                ),
                              if (c.loading &&
                                  c.items.isEmpty &&
                                  !_scope.indexedLayout &&
                                  !_albumHome)
                                const SliverFillRemaining(
                                  hasScrollBody: false,
                                  child: Center(
                                    child: CircularProgressIndicator(),
                                  ),
                                )
                              else if (_albumHome)
                                AlbumHomeSlivers(
                                  controller: c,
                                  query: _view.query,
                                  sort: c.preferences.albumSort,
                                  expanded: _view.albumsExpanded,
                                  showPeople: _view.showPeople,
                                  showPhoneAlbums: _view.showPhoneAlbums,
                                  actions: _albumActions,
                                )
                              else if (_drive)
                                DriveView(scope: _scope, files: files)
                              else
                                TimelineView(
                                  scope: _scope,
                                  files: files,
                                  tracker: _tracker,
                                ),
                              if (c.loadingMore && !_scope.indexedLayout)
                                const SliverToBoxAdapter(
                                  child: Padding(
                                    padding: EdgeInsets.all(16),
                                    child: Center(
                                      child: SizedBox(
                                        width: 20,
                                        height: 20,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              const SliverToBoxAdapter(
                                child: SizedBox(height: 130),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    if (!_albumHome && !_drive)
                      ...timelineOverlays(
                        context,
                        controller: c,
                        scroll: _scroll,
                        tracker: _tracker,
                        selecting: _view.selecting,
                        showChanges: _showChanges,
                      ),
                    if (_selectionRequest != null) ...[
                      const ModalBarrier(
                        dismissible: false,
                        color: Colors.black38,
                      ),
                      Center(
                        child: AlertDialog(
                          title: const Text('Selecting photos and videos'),
                          content: const LinearProgressIndicator(),
                          actions: [
                            TextButton(
                              onPressed: () =>
                                  setState(() => _selectionRequest = null),
                              child: const Text('Cancel'),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
        floatingActionButton:
            (_drive || (c.mediaLibrary && c.target is TimelineTarget)) &&
                !_view.selecting &&
                !c.offline
            ? FloatingActionButton(
                tooltip: c.mediaLibrary
                    ? 'Upload photos and videos'
                    : 'Add files',
                onPressed: c.busy ? null : () => showAddFiles(context, c),
                child: const Icon(Icons.add),
              )
            : null,
        bottomNavigationBar: _selectionRequest != null
            ? null
            : c.deleting
            ? SafeArea(
                top: false,
                child: Material(
                  color: theme.colorScheme.surfaceContainer,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      LinearProgressIndicator(
                        value: c.refreshingDeletes || c.completed == 0
                            ? null
                            : c.completed / c.total,
                      ),
                      ListTile(
                        title: Text('${c.completed} of ${c.total} deleted'),
                        subtitle: Text(
                          c.refreshingDeletes
                              ? 'Refreshing files…'
                              : c.stoppingDeletes
                              ? 'Finishing requests already sent…'
                              : 'Deleting from server…',
                        ),
                        trailing: TextButton(
                          onPressed: c.stoppingDeletes || c.refreshingDeletes
                              ? null
                              : c.stopDeletes,
                          child: const Text('Stop'),
                        ),
                      ),
                    ],
                  ),
                ),
              )
            : _view.selecting
            ? SelectionBar(
                allowFolders: c.capabilities.files,
                allowAlbum:
                    c.canEditAlbums &&
                    _view.selected.values.every(
                      (file) => file.isMedia && !file.readOnly,
                    ),
                busy: c.busy,
                onAction: _bulk,
                onDone: () => setState(() => _view.selected.clear()),
              )
            : NavigationDock(
                showDrive: c.capabilities.files,
                active: _drive
                    ? Destination.drive
                    : _album || _collection
                    ? Destination.albums
                    : Destination.timeline,
                busy: c.busy,
                onSelect: _navigate,
              ),
      ),
    );
  }

  Future<void> _chooseSource() async {
    final account = c.account;
    final path = await chooseFolder(
      context,
      loadFolders: c.folderContents,
      sources: const [],
    );
    if (path != null && mounted && identical(account, c.account)) {
      setState(_reset);
      await c.setPhotoRoot(path);
    }
  }

  void _openTrash() => Navigator.push(
    context,
    MaterialPageRoute<void>(builder: (_) => TrashScreen(controller: c)),
  );

  void _openPerson(RecognizedPerson person) {
    _resetView(keepAlbumSection: true);
    c.openPerson(person);
  }

  late final _scope = LibraryScope(
    controller: c,
    view: _view,
    open: _open,
    toggle: _toggle,
    toggleSection: _toggleSection,
    wantDays: _wantDays,
    reset: _resetView,
    selectSubfolder: (path) => setState(() {
      _view.selected.clear();
      _completeSelection = null;
      _view.subfolder = path;
    }),
  );

  late final _albumActions = AlbumHomeActions(
    openAlbum: (album) {
      _resetView(keepAlbumSection: true);
      switch (album.kind) {
        case AlbumKind.smart:
          c.openSmartAlbum(album.path);
        case AlbumKind.shared:
          c.openSharedAlbum(album.path);
        case AlbumKind.server:
          c.openCloudAlbum(album.server!);
        case AlbumKind.phone:
          c.openPhoneAlbum(album.name);
      }
    },
    openPerson: _openPerson,
    expandAlbums: () => _expandSection(),
    expandPhoneAlbums: () => _expandSection(phone: true),
    expandPeople: () => _expandSection(people: true),
    openMap: _openMap,
    openCollection: _navigate,
    openTrash: _openTrash,
  );

  void _openMap() {
    Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (mapContext) => PhotoMapScreen(
          controller: c,
          onOpenArea: (bounds) {
            Navigator.pop(mapContext);
            _resetView(keepAlbumSection: true);
            c.openMapArea(bounds);
          },
        ),
      ),
    );
  }

  void _expandSection({bool people = false, bool phone = false}) {
    setState(() {
      _reset();
      _view.albumsExpanded = true;
      _view.showPeople = people;
      _view.showPhoneAlbums = phone;
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  /// Selects every selectable file of a section, or clears them when all are
  /// already selected.
  void _toggleSection(
    List<CloudFile> files,
    bool all,
    DateTime? date,
    List<int> pending,
  ) {
    if (date != null &&
        c.hasMore &&
        (!_scope.indexedLayout || pending.isNotEmpty)) {
      unawaited(_selectAll(files, all, section: date, pending: pending));
      return;
    }
    setState(() => _view.toggleAll(files, all));
  }

  Future<void> _selectAll(
    Iterable<CloudFile> visible,
    bool all, {
    DateTime? section,
    List<int> pending = const [],
  }) async {
    if (all && section == null) {
      setState(() {
        _completeSelection = null;
        _view.selected.clear();
      });
      return;
    }
    if (_drive || !c.hasMore || _serverMatches) {
      setState(() => _view.toggleAll(visible, all));
      return;
    }
    final target = c.target;
    final account = c.account;
    final request = Object();
    setState(() => _selectionRequest = request);
    bool cancelled() =>
        !mounted ||
        _selectionRequest != request ||
        !identical(target, c.target) ||
        !identical(account, c.account);
    try {
      final files = await c.filesForSelection(
        cancelled,
        days: pending.isEmpty ? null : pending.toSet(),
      );
      if (!mounted || cancelled()) return;
      if (files == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'The library changed while selecting. Please try again.',
            ),
          ),
        );
        return;
      }
      final matches =
          filteredFiles(
            files,
            query: _view.query,
            subfolder: _view.subfolder,
            filter: _view.filter,
            drive: false,
            collection: _collection,
          ).where((file) {
            if (file.readOnly) return false;
            if (section == null) return true;
            final date = file.timelineDate?.toLocal();
            return date != null &&
                date.year == section.year &&
                date.month == section.month &&
                (_view.density >= 5 || date.day == section.day);
          }).toList();
      if (matches.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('No selectable cloud files in this view.'),
          ),
        );
        return;
      }
      if (section == null) _completeSelection = matches;
      _view.toggleAll(
        matches,
        section != null &&
            matches.every((file) => _view.selected.containsKey(file.key)),
      );
    } catch (error) {
      if (mounted && !cancelled()) showError(context, error);
    } finally {
      if (mounted && _selectionRequest == request) {
        setState(() => _selectionRequest = null);
      }
    }
  }

  Future<void> _viewOptions() => showViewOptions(
    context,
    options: (
      filter: _view.filter,
      sort: _drive
          ? c.preferences.driveSort
          : _albumHome
          ? c.preferences.albumSort
          : _view.sort,
      density: _view.density,
    ),
    driveGrid: c.preferences.driveGrid,
    onDriveGrid: (grid) => c.preferences.update(driveGrid: grid),
    onChanged: (options) {
      if (_albumHome) {
        c.preferences.update(albumSort: options.sort);
        return;
      }
      if (_drive) {
        c.preferences.update(driveSort: options.sort);
        return;
      }
      setState(() {
        _view.filter = options.filter;
        _view.sort = options.sort;
      });
      _changeDensity(options.density);
    },
    drive: _drive,
    albumHome: _albumHome,
    showPeople: _view.showPeople,
    captureDates: c.timelineIndexAvailable == true,
    timeline: c.target is TimelineTarget && c.capabilities.files,
    allowSource: c.capabilities.files,
    photoRoot: c.target is TimelineTarget
        ? c.account?.photoRoot ?? const []
        : c.photoRoot,
    onChooseSource: _chooseSource,
  );

  Future<void> _bulk(String operation) async {
    final account = c.account;
    bool hasParent(String key, Set<String> parents) {
      if (parents.isEmpty) return false;
      while (key.contains('/')) {
        key = key.substring(0, key.lastIndexOf('/'));
        if (parents.contains(key)) return true;
      }
      return false;
    }

    final directories = {
      for (final f in _view.selected.values)
        if (f.isDirectory) f.key,
    };
    final files = _view.selected.values
        .where((file) => !hasParent(file.key, directories))
        .toList();
    List<String>? destination;
    if (operation == 'album') {
      if (await editAlbum(context, c, files) && mounted) {
        setState(() => _view.selected.clear());
      }
      return;
    }
    if (operation == 'move' || operation == 'copy') {
      destination = await chooseFolder(
        context,
        loadFolders: c.folderContents,
        sources: files,
      );
      if (destination == null) return;
    }
    if (!mounted) return;
    if (operation == 'move' && files.any((f) => f.canMove == false)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Your server does not allow moving some of these files.',
          ),
        ),
      );
      return;
    }
    if (operation == 'delete') {
      final allowed = files.where((f) => f.canDelete != false).toList();
      if (allowed.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Your server does not allow deleting these items.'),
          ),
        );
        return;
      }
      if (!await confirmDelete(
            context,
            allowed,
            skipped: files.length - allowed.length,
          ) ||
          !mounted ||
          !identical(account, c.account)) {
        return;
      }
      final deleted = <String>{};
      final removedFolders = <String>{};
      await c.organize(
        allowed,
        operation,
        onDeleted: (file) {
          deleted.add(file.key);
          if (file.isDirectory) removedFolders.add(file.key);
        },
      );
      if (mounted && identical(account, c.account)) {
        // Don't leave a ghost selection when another client removed a file.
        // A changed replacement must be reviewed and selected again.
        final fresh = _drive && _view.query.isEmpty && !c.offline
            ? {for (final item in c.items) item.key: item}
            : null;
        setState(
          () => _view.selected.removeWhere((key, file) {
            if (deleted.contains(key) || hasParent(key, removedFolders)) {
              return true;
            }
            if (fresh == null) return false;
            final current = fresh[key];
            return current == null ||
                current.id != file.id ||
                current.etag != file.etag;
          }),
        );
      }
      return;
    }
    await c.organize(files, operation, destination: destination);
    if (mounted) setState(() => _view.selected.clear());
  }
}
