part of 'dual_pane_file_browser.dart';

extension _PaneTransfer on _DualPaneFileBrowserState {
  bool _canCopy(_Browser side) =>
      widget.visible &&
      !side.loading &&
      !side.virtualRoot &&
      side.issue == null &&
      side.selected.isNotEmpty &&
      (side.remote ? _canDownload : _canUpload && _localReady);

  bool _canPaste(_Browser side) =>
      widget.visible &&
      _remote.listed &&
      !side.loading &&
      !side.virtualRoot &&
      side.issue == null &&
      (side.remote ? _canUpload : _canDownload && _localReady);

  void _copy(_Browser source) {
    if (_confirming || !_canCopy(source)) return;
    // Keep viewer-relative names in this tab only. The system clipboard never
    // receives a text path or a reference to a remote file.
    final selection = _selection(source, source.selected);
    _copied = (
      selection: selection,
      sequence: LocalClipboardMedia.sequence().onError((error, _) {
        if (mounted && _copied?.selection == selection) {
          _copied = null;
          _notice('无法读取剪贴板状态，请重新复制后再试。');
        }
        return null;
      }),
    );
    source.tableFocus.requestFocus();
    _notice(
      '已复制 ${source.selected.length} 个项目，请在${source.remote ? '本机' : '远端'}目录粘贴。',
    );
  }

  Future<void> _paste(_Browser destination) async {
    if (_confirming || _readingClipboard || !_canPaste(destination)) return;
    destination.tableFocus.requestFocus();
    final epoch = _tabEpoch;
    final revision = destination.revision;
    var expected = _copied;
    bool current() =>
        mounted &&
        epoch == _tabEpoch &&
        revision == destination.revision &&
        expected == _copied &&
        ModalRoute.isCurrentOf(context) != false &&
        _canPaste(destination);

    final _Selection selection;
    int? systemSequence;
    _readingClipboard = true;
    try {
      if (expected case final copied?) {
        final sequence = await copied.sequence;
        if (!current()) return;
        final latest = await LocalClipboardMedia.sequence();
        if (!current()) return;
        if (sequence != latest) expected = _copied = null;
      }
      if (expected case final copied?) {
        selection = copied.selection;
        final source = selection.remote ? _remote : _local;
        if (source == destination) {
          _notice('请在另一侧的目录粘贴。');
          return;
        }
        if (source.revision != selection.revision) {
          _notice('源目录已更新，请重新复制。');
          return;
        }
      } else {
        if (!destination.remote) {
          _notice('请先在远端复制文件或文件夹。');
          return;
        }
        systemSequence = await LocalClipboardMedia.sequence();
        if (!current()) return;
        final files = await LocalClipboardMedia.readFiles();
        if (!current()) return;
        if (files.isEmpty) {
          _notice('剪贴板中没有可粘贴的文件或文件夹。');
          return;
        }
        selection = _Selection.files(files);
      }
    } on CollaborationIssue catch (error) {
      if (current()) _notice(error.message);
      return;
    } catch (_) {
      if (current()) _notice('无法读取剪贴板中的文件，请重新复制后再试。');
      return;
    } finally {
      _readingClipboard = false;
    }
    await _send(
      selection,
      destination,
      confirmPaste: selection.localFiles != null,
      systemSequence: systemSequence,
    );
  }

  KeyEventResult _fileShortcut(_Browser side, KeyEvent event) {
    final keys = HardwareKeyboard.instance;
    if (event is! KeyDownEvent ||
        event.synthesized ||
        keys.isAltPressed ||
        keys.isShiftPressed ||
        keys.isControlPressed == keys.isMetaPressed) {
      return KeyEventResult.ignored;
    }
    switch (event.logicalKey) {
      case LogicalKeyboardKey.keyC:
        _copy(side);
      case LogicalKeyboardKey.keyV:
        unawaited(_paste(side));
      default:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  Future<Set<String>?> _detectConflict(
    _Browser destination,
    List<String> names,
  ) async {
    if (destination.cursor == null) {
      final existing = destination.entries.map((item) => item.name).toSet();
      return names.where(existing.contains).toSet();
    }
    final response = await widget.native.request(_viewer, {
      'operation': 'target_conflicts',
      'remote': destination.remote,
      'path': destination.path,
      'items': names,
    });
    final indices = response['ok'];
    if (indices == null) return null; // Older peers cannot stat a selection.
    if (indices is! List ||
        indices.any((i) => i is! int || i < 0 || i >= names.length)) {
      throw const CollaborationIssue('invalid');
    }
    return {for (final index in indices.cast<int>()) names[index]};
  }

  bool _hasTransferAccess(_Browser source, _Browser destination) =>
      _root != null &&
      _remote.listed &&
      source.issue == null &&
      destination.issue == null &&
      !source.virtualRoot &&
      !destination.virtualRoot &&
      (source.remote ? _canDownload : _canUpload);

  bool _canSend(_Browser source, _Browser destination) =>
      _hasTransferAccess(source, destination) &&
      _rootChange == null &&
      !source.loading &&
      !destination.loading;

  Future<void> _send(
    _Selection selected,
    _Browser destination, {
    bool confirmPaste = false,
    int? systemSequence,
  }) async {
    final source = selected.remote ? _remote : _local;
    final epoch = _tabEpoch;
    final revision = destination.revision;
    final files = selected.localFiles;
    bool allowed() =>
        mounted &&
        widget.visible &&
        epoch == _tabEpoch &&
        revision == destination.revision &&
        selected.remote != destination.remote &&
        (files == null
            ? source.revision == selected.revision &&
                  _canSend(source, destination)
            : _canPaste(destination));
    if (_confirming || selected.items.isEmpty || !allowed()) return;
    final maxItems = files == null
        ? TransferCenter.maxSelection
        : TransferCenter.maxFiles;
    if (selected.items.length > maxItems) {
      _notice('一次最多传输 $maxItems 项，请分批选择。');
      return;
    }
    _confirming = true;
    final path = List<String>.of(destination.path);
    try {
      final collisions = await _detectConflict(destination, selected.items);
      if (!mounted || !allowed() || ModalRoute.isCurrentOf(context) == false) {
        return;
      }
      final label = _pathText(destination);
      final policy = !confirmPaste && collisions != null && collisions.isEmpty
          ? 'keep_both'
          : await chooseTransferConflict(
              context,
              title: selected.remote ? '下载到主控端' : '上传到被控端',
              destination:
                  '${_identity(destination)} · ${label.isEmpty ? '共享目录' : label}',
              allowReplace:
                  !destination.remote || canChangeFiles(widget.capabilities),
              matches: collisions?.toList() ?? const [],
              incomplete: collisions == null,
              clipboardItems: confirmPaste ? selected.items : null,
            );
      if (policy == null || !allowed()) return;
      if (files != null) {
        if (confirmPaste) {
          final latest = await LocalClipboardMedia.sequence();
          if (!allowed()) return;
          if (latest != systemSequence) {
            _notice('剪贴板已变化，请重新粘贴。');
            return;
          }
        }
        widget.transfers.uploadPaths(
          files,
          [widget.target],
          destination: path,
          conflict: policy,
          replaceNames: collisions ?? const {},
        );
        return;
      }
      final start = selected.remote
          ? widget.transfers.downloadSelection
          : widget.transfers.uploadSelection;
      await start(
        widget.target,
        source: selected.path,
        destination: path,
        items: selected.items,
        conflict: policy,
        replaceNames: collisions ?? const {},
      );
    } on CollaborationIssue catch (error) {
      if (mounted && allowed()) {
        _notice(
          error.code == 'limit' ? '文件名、路径或项目总量超出限制，请分批选择。' : error.message,
        );
      }
    } finally {
      _confirming = false;
    }
  }

  _Selection _selection(_Browser side, Iterable<String> names) => _Selection(
    side.remote,
    side.revision,
    List.of(side.path),
    List.of(names),
  );
}
