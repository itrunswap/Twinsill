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
            variant: NdButtonVariant.accent,
            onPressed: () => Navigator.pop(context, policy),
            child: const Text('开始传输'),
          ),
        ],
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          spacing: NdSpace.sm,
          children: [
            Text(
              '目标目录  $destination',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            Text('有 ${matches.length} 个同名项目', style: NdTextStyle.heading),
            Text(
              matches.take(3).join('、'),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: NdTextStyle.caption.copyWith(
                color: context.nd.textSecondary,
              ),
            ),
            NdSelect<String>(
              value: policy,
              label: '遇到同名项目',
              options: transferConflictChoices,
              onChanged: (value) => update(() => policy = value ?? 'keep_both'),
            ),
          ],
        ),
      ),
    ),
  );
}
