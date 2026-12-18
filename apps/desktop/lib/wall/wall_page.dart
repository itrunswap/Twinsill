import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;

import '../connection/add_device_dialogs.dart';
import '../lan/session_window.dart';
import '../session/session_display_controller.dart';
import '../session/session_file_overlay.dart';
import '../ui/anchored_popover.dart';
import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';
import 'column_picker_popover.dart';
import 'focus_session_view.dart';
import 'screen_tile.dart';
import 'sync_popover.dart';
import 'wall_controller.dart';
import 'wall_session.dart';
import 'wall_session_actions.dart';

class WallPage extends StatelessWidget {
  const WallPage({
    super.key,
    required this.wall,
    required this.onConnect,
    this.onTransfer,
  });
  final WallController wall;
  final ValueChanged<AddDeviceEntry> onConnect;
  final void Function(WallSession?)? onTransfer;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: wall,
    builder: (context, _) => _workspace(context),
  );

  Widget _workspace(BuildContext context) {
    if (wall.focused case final session?) {
      return FocusSessionView(
        key: ValueKey(session.viewer),
        wall: wall,
        session: session,
      );
    }
    final tiles = wall.tiles;
    final windows = wall.windowSessions;
    return FocusTraversalGroup(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _WallHeader(
            wall: wall,
            onConnect: onConnect,
            onTransfer: onTransfer,
            windows: windows,
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                NdSpace.lg,
                0,
                NdSpace.lg,
                NdSpace.lg,
              ),
              child: tiles.isEmpty
                  ? NdEmptyState(
                      glyph: NdGlyph.wall,
                      title: '屏幕墙用于同时监看与群控多台设备',
                      actions: [
                        NdButton(
                          glyph: NdGlyph.list,
                          variant: NdButtonVariant.accent,
                          onPressed: wall.isFull
                              ? null
                              : () => onConnect(AddDeviceEntry.recent),
                          child: const Text('从近期连接添加'),
                        ),
                        NdButton(
                          glyph: NdGlyph.add,
                          onPressed: wall.isFull
                              ? null
                              : () => onConnect(AddDeviceEntry.id),
                          child: const Text('通过 ID / IP 添加'),
                        ),
                        if (windows.isNotEmpty)
                          _WindowSessionsButton(sessions: windows),
                      ],
                    )
                  : _WallGrid(wall: wall, tiles: tiles),
            ),
          ),
        ],
      ),
    );
  }
}

class _WallGrid extends StatelessWidget {
  const _WallGrid({required this.wall, required this.tiles});
  final WallController wall;
  final List<WallSession> tiles;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, space) {
      final columns = wall.columnsFor(space.maxWidth, tiles.length);
      Widget item(WallSession session) {
        final tile = ScreenTile(
          key: ValueKey(session.viewer),
          wall: wall,
          session: session,
          selected: wall.selected == session,
        );
        if (wall.onPopOut == null) return tile;
        return ListenableBuilder(
          key: ValueKey(session.viewer),
          listenable: session,
          builder: (context, child) => SessionFileArea(
            session: session,
            preview: session.native.preview,
            active:
                !session.handoff &&
                !session.canSendQuickFiles &&
                !session.info.canRequestQuickFiles &&
                ModalRoute.isCurrentOf(context) != false,
            acceptLegacyDrop: tiles.length == 1,
            child: child!,
          ),
          child: tile,
        );
      }

      if (wall.columns == 0 && tiles.length == 1) {
        return Padding(
          padding: const EdgeInsets.only(bottom: 1),
          child: item(tiles.single),
        );
      }
      final width = math.max(
        space.maxWidth,
        columns * 144.0 + (columns - 1) * NdSpace.lg,
      );
      final grid = SizedBox(
        width: width,
        child: GridView.builder(
          key: const PageStorageKey('session-grid'),
          scrollCacheExtent: const ScrollCacheExtent.pixels(0),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: columns,
            crossAxisSpacing: NdSpace.lg,
            mainAxisSpacing: NdSpace.lg,
            childAspectRatio: 16 / 10,
          ),
          findChildIndexCallback: (key) {
            final index = tiles.indexWhere(
              (session) => key == ValueKey(session.viewer),
            );
            return index == -1 ? null : index;
          },
          itemCount: tiles.length,
          itemBuilder: (_, index) => item(tiles[index]),
        ),
      );
      return width <= space.maxWidth
          ? grid
          : SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: grid,
            );
    },
  );
}

class _WallHeader extends StatelessWidget {
  const _WallHeader({
    required this.wall,
    required this.onConnect,
    required this.onTransfer,
    required this.windows,
  });

  final WallController wall;
  final ValueChanged<AddDeviceEntry> onConnect;
  final void Function(WallSession?)? onTransfer;
  final List<WallSession> windows;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(
      horizontal: NdSpace.lg,
      vertical: NdSpace.sm,
    ),
    child: LayoutBuilder(
      builder: (context, box) {
        final compact = box.maxWidth < 920;
        final foldActions = box.maxWidth < 420;
        final actions = _WallActions(
          wall: wall,
          selected: wall.selected,
          onConnect: onConnect,
          onTransfer: onTransfer,
          compact: compact,
          wrap: foldActions,
        );
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: NdSpace.xs,
          children: [
            Row(
              key: const ValueKey('wall-toolbar'),
              spacing: NdSpace.sm,
              children: [
                if (wall.onPopOut == null) ...[
                  if (box.maxWidth >= 172)
                    Text('屏幕墙', style: NdTextStyle.title),
                  NdBadge(
                    '已开 ${wall.wallCount}',
                    tone: NdBadgeTone.blue,
                    mono: true,
                  ),
                ],
                Expanded(child: _WallTabs(wall: wall)),
                if (foldActions)
                  AnchoredPopover(
                    width: 204,
                    anchor: (_, menu) => NdIconButton(
                      glyph: NdGlyph.adjustments,
                      tooltip: '屏幕墙操作',
                      onPressed: () => menu.isOpen ? menu.close() : menu.open(),
                    ),
                    panel: (_, _) => actions,
                  )
                else
                  actions,
              ],
            ),
            if (wall.wallCount > 0 && windows.isNotEmpty)
              Align(
                alignment: AlignmentDirectional.centerEnd,
                child: _WindowSessionsButton(sessions: windows),
              ),
          ],
        );
      },
    ),
  );
}

class _WindowSessionsButton extends StatelessWidget {
  const _WindowSessionsButton({required this.sessions});

  final List<WallSession> sessions;

  @override
  Widget build(BuildContext context) => NdButton(
    glyph: NdGlyph.external,
    size: NdButtonSize.sm,
    onPressed: () async {
      if (!await SessionWindow.focus(sessions.last.viewer) && context.mounted) {
        NdToastOverlay.show(context, '无法聚焦独立远控窗口。');
      }
    },
    child: Text('独立窗运行中 (${sessions.length})'),
  );
}

class _WallTabs extends StatelessWidget {
  const _WallTabs({required this.wall});
  final WallController wall;
  static const _minTabWidth = 140.0;
  static const _maxTabWidth = 184.0;
  static const _gap = NdSpace.xs;

  @override
  Widget build(BuildContext context) {
    final sessions = wall.tiles;
    if (sessions.isEmpty) return const SizedBox.shrink();
    return LayoutBuilder(
      builder: (context, box) {
        final totalWidth = sessions.length * (_minTabWidth + _gap) - _gap;
        final fitsAll = totalWidth <= box.maxWidth;
        final availableWidth = fitsAll
            ? box.maxWidth
            : box.maxWidth - NdButtonSize.sm.height - _gap;
        final capacity = fitsAll
            ? sessions.length
            : ((availableWidth + _gap) / (_minTabWidth + _gap)).floor().clamp(
                0,
                sessions.length,
              );
        final tabWidth = capacity == 0
            ? 0.0
            : ((availableWidth - (capacity - 1) * _gap) / capacity).clamp(
                _minTabWidth,
                _maxTabWidth,
              );
        final hidden = sessions.skip(capacity).toList(growable: false);
        return Row(
          spacing: _gap,
          children: [
            for (final session in sessions.take(capacity))
              SizedBox(
                width: tabWidth,
                child: _SessionTab(wall: wall, session: session),
              ),
            if (hidden.isNotEmpty)
              AnchoredPopover(
                width: 300,
                anchor: (_, menu) => NdIconButton(
                  key: const ValueKey('wall-tab-overflow'),
                  tooltip: '更多会话（${hidden.length}）',
                  glyph: NdGlyph.more,
                  size: NdButtonSize.sm,
                  active: hidden.contains(wall.selected),
                  onPressed: () => menu.isOpen ? menu.close() : menu.open(),
                ),
                panel: (_, menu) => Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: NdSpace.xs,
                  children: [
                    for (final session in hidden)
                      _SessionTab(
                        wall: wall,
                        session: session,
                        onChoose: menu.close,
                      ),
                  ],
                ),
              ),
          ],
        );
      },
    );
  }
}

class _SessionTab extends StatelessWidget {
  const _SessionTab({required this.wall, required this.session, this.onChoose});
  final WallController wall;
  final WallSession session;
  final VoidCallback? onChoose;

  void _open() {
    onChoose?.call();
    wall.focus(session);
  }

  @override
  Widget build(BuildContext context) {
    final selected = wall.selected == session;
    final p = context.nd;
    return ListenableBuilder(
      listenable: session,
      builder: (context, _) => Container(
        constraints: const BoxConstraints(minHeight: 30),
        padding: const EdgeInsetsDirectional.only(start: NdSpace.xs),
        decoration: BoxDecoration(
          color: selected ? Color.alphaBlend(p.accentSoft, p.bgCard) : p.bgCard,
          border: Border.all(color: selected ? p.borderFocus : p.border),
          borderRadius: BorderRadius.circular(NdRadius.sm),
        ),
        child: Row(
          spacing: NdSpace.xs,
          children: [
            NdStatusDot(color: session.ready ? p.green : p.textMuted),
            Expanded(
              child: GestureDetector(
                onDoubleTap: session.handoff ? null : _open,
                child: Tooltip(
                  message: session.launch.tabTooltip,
                  child: NdButton(
                    variant: NdButtonVariant.ghost,
                    size: NdButtonSize.sm,
                    alignment: AlignmentDirectional.centerStart,
                    padding: EdgeInsets.zero,
                    onPressed: session.handoff
                        ? null
                        : () {
                            onChoose?.call();
                            wall.select(session);
                          },
                    child: Text(
                      session.launch.tabLabel(wall.showDeviceCode(session)),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              ),
            ),
            NdIconButton(
              size: NdButtonSize.sm,
              glyph: NdGlyph.fullscreen,
              tooltip: '专注 ${session.label}',
              onPressed: session.handoff ? null : _open,
            ),
            NdIconButton(
              size: NdButtonSize.sm,
              glyph: NdGlyph.close,
              tooltip: '断开 ${session.label}',
              onPressed: session.handoff
                  ? null
                  : () {
                      onChoose?.call();
                      wall.disconnect(session);
                    },
            ),
          ],
        ),
      ),
    );
  }
}

class _WallActions extends StatelessWidget {
  const _WallActions({
    required this.wall,
    required this.selected,
    required this.onConnect,
    required this.onTransfer,
    required this.compact,
    required this.wrap,
  });
  final WallController wall;
  final WallSession? selected;
  final bool compact, wrap;
  final ValueChanged<AddDeviceEntry> onConnect;
  final void Function(WallSession?)? onTransfer;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: selected ?? wall,
    builder: (context, _) {
      final session = selected;
      final current = session != null && !session.inWindow && !session.handoff;
      final transfer = onTransfer != null
          ? () => onTransfer!(
              current && session.canOpenFileManager ? session : null,
            )
          : current && session.canOpenFileManager
          ? () => requestSessionFiles(context, session)
          : null;
      final actions = [
        AddDeviceDropdown(
          onSelected: onConnect,
          disabled: wall.isFull,
          compact: compact && !wrap && wall.onPopOut == null,
        ),
        ColumnPickerPopover(wall: wall, compact: compact && !wrap),
        SyncPopover(wall: wall, compact: compact && !wrap),
        _action(NdGlyph.upload, '传文件', transfer),
        wallIconButton(
          glyph: NdGlyph.external,
          label: '弹出独立窗口',
          onPressed: current && session.ready
              ? () => popOutWallSession(context, wall, session)
              : null,
        ),
        wallIconButton(
          glyph: NdGlyph.power,
          label: '断开屏幕墙内所有会话',
          onPressed: wall.tiles.isNotEmpty
              ? () => _disconnectAll(context)
              : null,
        ),
      ];
      return wrap
          ? Wrap(spacing: NdSpace.xs, runSpacing: NdSpace.xs, children: actions)
          : Row(
              mainAxisSize: MainAxisSize.min,
              spacing: NdSpace.xs,
              children: actions,
            );
    },
  );

  Widget _action(NdGlyph glyph, String label, VoidCallback? onPressed) {
    const variant = NdButtonVariant.secondary;
    return compact && !wrap
        ? NdIconButton(
            glyph: glyph,
            tooltip: label,
            onPressed: onPressed,
            variant: variant,
          )
        : NdButton(
            glyph: glyph,
            onPressed: onPressed,
            variant: variant,
            child: Text(label),
          );
  }

  Future<void> _disconnectAll(BuildContext context) async {
    final confirmed = await NdModal.show<bool>(
      context,
      builder: (context) => NdModal(
        title: '断开屏幕墙内所有会话？',
        actions: [
          NdButton(
            variant: NdButtonVariant.ghost,
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          NdButton(
            variant: NdButtonVariant.danger,
            onPressed: () => Navigator.pop(context, true),
            child: const Text('全部断开'),
          ),
        ],
        child: const Text('当前嵌入的远程桌面会话将结束。'),
      ),
    );
    if (context.mounted && confirmed == true) wall.disconnectAll();
  }
}
