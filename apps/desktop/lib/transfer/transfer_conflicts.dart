import 'package:flutter/material.dart';

import '../ui/components/nd_components.dart';
import '../ui/theme/nd_theme.dart';

const transferConflictChoices = {
  'keep_both': '保留两份',
  'replace': '替换同名文件，合并同名目录',
  'skip': '跳过',
};

Future<String?> chooseTransferConflict(
  BuildContext context, {
  required String title,
  required String destination,
  required List<String> matches,
  List<String>? clipboardItems,
  bool incomplete = false,
  bool allowReplace = true,
}) {
  var policy = 'keep_both';
  return NdModal.show<String>(
    context,
    builder: (context) => StatefulBuilder(
      builder: (context, update) => NdModal(
        title: title,
        actions: [
          NdButton(
            variant: NdButtonVariant.ghost,
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          NdButton(
            variant: policy == 'replace'
                ? NdButtonVariant.danger
                : NdButtonVariant.accent,
            onPressed: () => Navigator.pop(context, policy),
            child: Text(policy == 'replace' ? '确认替换并传输' : '开始传输'),
          ),
        ],
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          spacing: NdSpace.sm,
          children: [
            Text('目标目录  $destination'),
            if (clipboardItems != null) ...[
              Text(
                '从剪贴板上传 ${clipboardItems.length} 个项目',
                style: NdTextStyle.heading,
              ),
              Text(clipboardItems.join('\n')),
            ],
            if (incomplete) const Text('远端版本无法核对全部重名项目，遇到同名项目将保留两份。'),
            if (matches.isNotEmpty) ...[
              Text('有 ${matches.length} 个同名项目', style: NdTextStyle.heading),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 100),
                child: SingleChildScrollView(
                  child: Text(
                    matches.join('、'),
                    style: NdTextStyle.caption.copyWith(
                      color: context.nd.textSecondary,
                    ),
                  ),
                ),
              ),
              NdSelect<String>(
                value: policy,
                label: '遇到同名项目',
                options: {
                  for (final entry in transferConflictChoices.entries)
                    if (allowReplace || entry.key != 'replace')
                      entry.key: entry.value,
                },
                onChanged: (value) =>
                    update(() => policy = value ?? 'keep_both'),
              ),
              if (policy == 'replace')
                Text(
                  '将替换以上项目和合并目录中的同名文件，原内容无法恢复。其他新增冲突将保留两份。',
                  style: NdTextStyle.body.copyWith(
                    color: context.nd.dangerText,
                  ),
                ),
            ],
          ],
        ),
      ),
    ),
  );
}
