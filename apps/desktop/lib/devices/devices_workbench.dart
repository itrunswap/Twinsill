part of 'devices_page.dart';

/// The full-width view owns its selection independently of the split pane.
class _DeviceWorkbench extends StatefulWidget {
  const _DeviceWorkbench({
    required this.entries,
    required this.onAdd,
    required this.localBanner,
    required this.filters,
    required this.search,
    required this.itemBuilder,
    required this.detailBuilder,
  });

  final List<_DeviceEntry> entries;
  final VoidCallback? onAdd;
  final Widget? localBanner;
  final List<Widget> filters;
  final NdSearchInput search;
  final Widget Function(
    _DeviceEntry, {
    required bool listView,
    required bool selected,
    required VoidCallback open,
  })
  itemBuilder;
  final Widget Function(_DeviceEntry) detailBuilder;

  @override
  State<_DeviceWorkbench> createState() => _DeviceWorkbenchState();
}

class _DeviceWorkbenchState extends State<_DeviceWorkbench> {
  bool _listView = false;
  _DeviceEntry? _active;

  @override
  void didUpdateWidget(_DeviceWorkbench oldWidget) {
    super.didUpdateWidget(oldWidget);
    final previous = _active;
    if (previous == null) return;
    // Rebind edits by target. Removing a saved record must also dismiss its
    // actions if discovery still advertises the same endpoint.
    _active = widget.entries
        .where(
          (entry) =>
              entry.target == previous.target &&
              (!previous.recorded || entry.recorded),
        )
        .firstOrNull;
  }

  @override
  Widget build(BuildContext context) {
    final active = _active;
    return Stack(
      fit: StackFit.expand,
      children: [
        ExcludeFocus(
          excluding: active != null,
          child: LayoutBuilder(builder: _content),
        ),
        if (active != null)
          _DeviceDetailDrawer(
            onClose: () => setState(() => _active = null),
            child: widget.detailBuilder(active),
          ),
      ],
    );
  }

  Widget _content(BuildContext context, BoxConstraints bounds) {
    final width = bounds.maxWidth;
    final inset = width >= 640
        ? NdSpace.xxl
        : width >= 420
        ? NdSpace.lg
        : NdSpace.sm;
    final nested =
        width < 440 || bounds.maxHeight < 340 * _buttonScale(context);
    final empty = NdEmptyState(
      glyph: widget.search.controller.text.isEmpty
          ? NdGlyph.desktop
          : NdGlyph.search,
      title: '没有匹配的设备。',
    );
    final collection = NdDeviceCollection(
      listView: _listView,
      itemCount: widget.entries.length,
      nested: nested,
      empty: nested
          ? empty
          : Center(child: SingleChildScrollView(child: empty)),
      itemBuilder: (context, index, listView) {
        final entry = widget.entries[index];
        return widget.itemBuilder(
          entry,
          listView: listView,
          selected: _active?.target == entry.target,
          open: () => setState(() => _active = entry),
        );
      },
    );
    final body = Padding(
      padding: EdgeInsets.fromLTRB(inset, NdSpace.xl, inset, NdSpace.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: NdSpace.md,
        children: [
          Row(
            spacing: NdSpace.sm,
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Expanded(
                child: Semantics(
                  header: true,
                  child: const Text('设备', style: NdTextStyle.title),
                ),
              ),
              Flexible(
                child: NdButton(
                  key: const ValueKey('devices-add'),
                  variant: NdButtonVariant.accent,
                  glyph: NdGlyph.add,
                  onPressed: widget.onAdd,
                  child: const Text('添加设备'),
                ),
              ),
            ],
          ),
          ?widget.localBanner,
          NdDeviceCollectionToolbar(
            key: const ValueKey('devices-toolbar'),
            filters: widget.filters,
            search: widget.search,
            viewMode: NdViewModeToggle(
              keyPrefix: 'devices-view',
              listView: _listView,
              onChanged: (list) => setState(() => _listView = list),
            ),
          ),
          if (nested) collection else Expanded(child: collection),
        ],
      ),
    );
    return nested ? SingleChildScrollView(child: body) : body;
  }
}

class _DeviceDetailDrawer extends StatefulWidget {
  const _DeviceDetailDrawer({required this.child, required this.onClose});

  final Widget child;
  final VoidCallback onClose;

  @override
  State<_DeviceDetailDrawer> createState() => _DeviceDetailDrawerState();
}

class _DeviceDetailDrawerState extends State<_DeviceDetailDrawer>
    with SingleTickerProviderStateMixin {
  final _scope = FocusScopeNode(
    traversalEdgeBehavior: TraversalEdgeBehavior.closedLoop,
  );
  late final _controller = AnimationController(
    vsync: this,
    duration: NdMotion.toggle,
  )..forward();
  late final _slide = _controller
      .drive(CurveTween(curve: NdMotion.slide))
      .drive(Tween(begin: const Offset(1, 0), end: Offset.zero));

  @override
  void initState() {
    super.initState();
    // A mouse click can leave keyboard focus on the workspace sidebar.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && ModalRoute.isCurrentOf(context) == true) {
        _scope.requestFocus();
      }
    });
  }

  @override
  void dispose() {
    _scope.dispose();
    _controller.dispose();
    super.dispose();
  }

  void _close() {
    if (_controller.status == AnimationStatus.reverse) return;
    _controller.reverse().then((_) {
      if (mounted) widget.onClose();
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    return FocusScope(
      node: _scope,
      onKeyEvent: (_, event) {
        if (event is KeyDownEvent &&
            event.logicalKey == LogicalKeyboardKey.escape &&
            ModalRoute.isCurrentOf(context) == true) {
          _close();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: LayoutBuilder(
        builder: (context, bounds) => Stack(
          fit: StackFit.expand,
          children: [
            AnimatedModalBarrier(
              key: const ValueKey('devices-drawer-barrier'),
              color: _controller.drive(
                ColorTween(
                  begin: NexDeskPalette.clear,
                  end: NexDeskPalette.glassBase.withValues(
                    alpha: p.isDark ? .46 : .24,
                  ),
                ),
              ),
              semanticsLabel: '关闭设备详情',
              onDismiss: _close,
            ),
            Positioned(
              right: 0,
              top: 0,
              bottom: 0,
              width: math.min(396.0, bounds.maxWidth * .92),
              child: SlideTransition(
                position: _slide,
                child: Container(
                  key: const ValueKey('devices-detail-drawer'),
                  decoration: BoxDecoration(
                    color: p.bgSurface,
                    border: Border(left: BorderSide(color: p.borderStrong)),
                    boxShadow: p.elevation,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: NdSpace.lg,
                          vertical: NdSpace.sm,
                        ),
                        child: Row(
                          children: [
                            const Expanded(
                              child: Text('设备详情', style: NdTextStyle.heading),
                            ),
                            NdIconButton(
                              glyph: NdGlyph.close,
                              tooltip: '关闭设备详情',
                              onPressed: _close,
                            ),
                          ],
                        ),
                      ),
                      Divider(height: 1, thickness: 1, color: p.border),
                      Expanded(child: widget.child),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
