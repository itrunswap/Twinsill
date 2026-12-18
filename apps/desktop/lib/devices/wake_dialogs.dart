part of 'devices_page.dart';

Future<String?> editDeviceMac(BuildContext context, String? current) =>
    NdModal.show<String>(context, builder: (_) => _MacDialog(current));

class _MacDialog extends StatefulWidget {
  const _MacDialog(this.current);
  final String? current;

  @override
  State<_MacDialog> createState() => _MacDialogState();
}

class _MacDialogState extends State<_MacDialog> {
  late final _text = TextEditingController(text: widget.current);
  String? _error;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _save() {
    final value = _text.text.trim().toUpperCase();
    if (value.isNotEmpty &&
        (!RegExp(r'^[0-9A-F]{2}([:-])[0-9A-F]{2}(?:\1[0-9A-F]{2}){4}$')
                .hasMatch(value) ||
            int.parse(value.substring(0, 2), radix: 16).isOdd ||
            value.replaceAll(RegExp('[:-]'), '') == '000000000000')) {
      setState(() => _error = '请填写有效的单播 MAC 地址');
      return;
    }
    Navigator.pop(context, value.replaceAll('-', ':'));
  }

  @override
  Widget build(BuildContext context) => NdModal(
    title: '编辑 MAC 地址',
    actions: [
      NdButton(
        variant: NdButtonVariant.ghost,
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      NdButton(
        variant: NdButtonVariant.accent,
        onPressed: _save,
        child: const Text('保存'),
      ),
    ],
    child: NdInput(
      controller: _text,
      autofocus: true,
      mono: true,
      hint: 'AA:BB:CC:DD:EE:FF',
      label: '唤醒网卡地址，留空清除并停止自动记录',
      errorText: _error,
      onSubmitted: (_) => _save(),
    ),
  );
}

Future<int?> showWakeDialog(
  BuildContext context,
  RecentDevice device,
  Map<int, String> relays,
) {
  var route = 0;
  return NdModal.show<int>(
    context,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) => NdModal(
        title: '唤醒设备',
        actions: [
          NdButton(
            variant: NdButtonVariant.ghost,
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          NdButton(
            variant: NdButtonVariant.accent,
            onPressed: () => Navigator.pop(context, route),
            child: const Text('发送唤醒包'),
          ),
        ],
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: NdSpace.md,
          children: [
            Text([device.label, device.macAddress!].join(' · ')),
            NdSelect<int>(
              label: '发送方式',
              value: route,
              options: {
                0: '本机局域网直发',
                for (final relay in relays.entries)
                  relay.key: '通过 ${relay.value} 转发',
              },
              onChanged: (v) {
                if (v != null) setState(() => route = v);
              },
            ),
            Text(
              relays.isEmpty
                  ? '跨网唤醒时，请先远控一台与目标设备同网段且支持唤醒转发的在线设备。'
                  : '跨网时请选择与目标设备在同一局域网的跳板。设备需已开启网络唤醒。',
            ),
          ],
        ),
      ),
    ),
  );
}
