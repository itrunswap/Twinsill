import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/nd_theme.dart';
import 'nd_icons.dart';
import 'nd_input.dart';
import 'nd_modal.dart';
import 'nd_tappable.dart';

@immutable
class NdCommand {
  const NdCommand({
    required this.id,
    required this.label,
    required this.run,
    this.icon,
    this.glyph,
    this.detail,
    this.keywords = const [],
    this.monoDetail = false,
  }) : assert(icon == null || glyph == null);

  final Object id;
  final String label;
  final String? detail;
  final IconData? icon;
  final NdGlyph? glyph;
  final List<String> keywords;
  final bool monoDetail;
  final VoidCallback run;

  bool matches(String query) {
    final text = [label, ?detail, ...keywords].join(' ').toLowerCase();
    return query.split(RegExp(r'\s+')).every(text.contains);
  }
}

class NdCommandPalette extends StatefulWidget {
  const NdCommandPalette({super.key, required this.commands, this.direct});

  final List<NdCommand> commands;
  final NdCommand? Function(String)? direct;

  @override
  State<NdCommandPalette> createState() => _NdCommandPaletteState();
}

class _NdCommandPaletteState extends State<NdCommandPalette> {
  static const _rowHeight = 40.0;
  final _query = TextEditingController();
  final _scroll = ScrollController();
  Object? _selected;
  bool _submitted = false;

  List<NdCommand> get _results {
    final query = _query.text.trim();
    final direct = query.isEmpty ? null : widget.direct?.call(query);
    return [
      ?direct,
      for (final command in widget.commands)
        if (command.id != direct?.id && command.matches(query.toLowerCase()))
          command,
    ];
  }

  int _index(List<NdCommand> items) =>
      items.indexWhere((item) => item.id == _selected).clamp(0, items.length);

  void _move(int offset) {
    final items = _results;
    if (items.isEmpty) return;
    final next = (_index(items) + offset) % items.length;
    setState(() => _selected = items[next].id);
    if (_scroll.hasClients) {
      final position = _scroll.position;
      final top = next * _rowHeight;
      final bottom = top + _rowHeight;
      if (top < position.pixels) {
        _scroll.jumpTo(top);
      } else if (bottom > position.pixels + position.viewportDimension) {
        _scroll.jumpTo(
          (bottom - position.viewportDimension).clamp(
            0,
            position.maxScrollExtent,
          ),
        );
      }
    }
  }

  void _submit() {
    if (_submitted) return;
    final items = _results;
    if (items.isNotEmpty) _dismiss(items[_index(items)]);
  }

  void _dismiss([NdCommand? command]) {
    if (_submitted || !mounted) return;
    _submitted = true;
    Navigator.pop(context, command);
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowDown:
        _move(1);
      case LogicalKeyboardKey.arrowUp:
        _move(-1);
      case LogicalKeyboardKey.enter || LogicalKeyboardKey.numpadEnter:
        if (event is KeyDownEvent) _submit();
      case LogicalKeyboardKey.escape:
        if (event is KeyDownEvent) _dismiss();
      default:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  @override
  void dispose() {
    _query.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Widget _row(NdCommand item, NexDeskPalette p, {required bool selected}) {
    final color = selected ? p.accentText : p.text;
    return MouseRegion(
      key: ValueKey(item.id),
      onEnter: (_) {
        if (!_submitted && _selected != item.id) {
          setState(() => _selected = item.id);
        }
      },
      child: NdTappable(
        selected: selected,
        focusable: false,
        onPressed: () => _dismiss(item),
        builder: (context, states) => Container(
          margin: const EdgeInsets.only(bottom: NdSpace.xs),
          padding: const EdgeInsets.symmetric(horizontal: NdSpace.md),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(NdRadius.md),
            color: !selected
                ? p.accentSoft.withValues(alpha: 0)
                : states.contains(WidgetState.hovered)
                ? Color.alphaBlend(p.bgHover, p.accentSoft)
                : p.accentSoft,
          ),
          child: Row(
            spacing: NdSpace.sm,
            children: [
              if (item.glyph case final glyph?)
                NdIcon(glyph, color: color, size: 16, filled: selected)
              else if (item.icon case final icon?)
                Icon(icon, color: color, size: 16),
              Expanded(
                child: Text(
                  item.label,
                  overflow: TextOverflow.ellipsis,
                  style: NdTextStyle.button.copyWith(color: color),
                ),
              ),
              if (item.detail case final detail?)
                Flexible(
                  child: Text(
                    detail,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.end,
                    style: NdTextStyle.caption
                        .merge(
                          item.monoDetail ? NdTextStyle.mono : NdTextStyle.tnum,
                        )
                        .copyWith(color: p.textSecondary),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = context.nd;
    final items = _results;
    final selected = _index(items);
    final viewport = (MediaQuery.sizeOf(context).height - 240)
        .clamp(40, 320)
        .toDouble();
    return NdModal(
      title: '命令面板',
      width: NdModal.lg,
      scrollable: false,
      child: Focus(
        canRequestFocus: false,
        onKeyEvent: _key,
        child: Padding(
          padding: const EdgeInsets.all(NdSpace.md),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: NdSpace.sm,
            children: [
              NdSearchInput(
                key: const ValueKey('nd-command-search'),
                controller: _query,
                autofocus: true,
                hint: '搜索设备、识别码、IP 或命令',
                onChanged: (_) {
                  if (_scroll.hasClients) _scroll.jumpTo(0);
                  setState(() => _selected = null);
                },
                onSubmitted: (_) => _submit(),
              ),
              if (items.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(NdSpace.md),
                  child: Text(
                    '没有匹配的命令或设备。',
                    style: NdTextStyle.body.copyWith(color: p.textSecondary),
                  ),
                )
              else
                Flexible(
                  child: SizedBox(
                    height: (items.length * _rowHeight)
                        .clamp(0, viewport)
                        .toDouble(),
                    child: ListView.builder(
                      controller: _scroll,
                      itemExtent: _rowHeight,
                      itemCount: items.length,
                      itemBuilder: (_, index) =>
                          _row(items[index], p, selected: index == selected),
                    ),
                  ),
                ),
              Text(
                '↑ ↓ 选择    Enter 执行    Esc 关闭',
                style: NdTextStyle.caption.copyWith(color: p.textSecondary),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
