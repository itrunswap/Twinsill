part of 'host_controller.dart';

extension DirectoryEnrollment on HostController {
  bool get needsEnrollment =>
      directoryStatus == 'enrollment_required' ||
      directoryStatus == 'enrollment_retry' ||
      directoryStatus == 'enrollment_invalid';

  // Keep the last ID visible during a temporary outage. Only an online
  // receiver can advertise it in an invitation or file transfer notice.
  String? get shareableDirectoryDevice =>
      directoryStatus == 'online' && !settings.idReceiveDisabled
      ? directoryDevice
      : null;

  String? get registrationIssue => switch (directoryStatus) {
    'enrollment_invalid' => '注册密钥错误，请重新输入。',
    'enrollment_retry' => '上次注册未完成，请核对服务地址并重新输入密钥。',
    'enrollment_interrupted' => '注册连接中断，正在确认结果，密钥不会自动重发。',
    'enrollment_limited' => '目录注册名额或请求次数已达上限，将自动重试。',
    'directory_unavailable' => '目录服务暂未就绪，将自动重试。',
    'incompatible' => '目录无法区分注册失败与撤销，请联系管理员检查授权并升级目录服务。',
    'revoked' => '设备已被撤销，请联系管理员。',
    _ => null,
  };

  bool get enrolling => _enrolling;

  bool get shouldPromptEnrollment =>
      !_disposed &&
      !loading &&
      !applying &&
      !_enrolling &&
      !_enrollmentDialog &&
      needsEnrollment &&
      directoryOrigin != null &&
      directoryOrigin != _dismissedEnrollment &&
      !permissionGuideVisible &&
      !shouldShowPermissionGuide &&
      request == null;

  bool get enrollmentDialogVisible => _enrollmentDialog;
  int? get enrollmentGeneration => _directoryGeneration;

  void setEnrollmentDialog(bool visible) {
    _enrollmentDialog = visible;
    if (visible) _dismissedEnrollment = directoryOrigin;
  }

  // Settings may have just switched directories. Never forward a key until
  // that exact receiver generation reports a pending registration challenge.
  Future<String?> enrollDirectory(String origin, String key) async {
    final receiver = _current;
    final generation = _directoryGeneration;
    bool current() =>
        !_disposed &&
        receiver == _current &&
        generation == _directoryGeneration &&
        directoryOrigin == origin;
    if (receiver == null || generation == null || !current() || _enrolling) {
      return '请确认此 ID 服务已启用后再输入注册密钥。';
    }
    if (key.trim().isEmpty) return '请输入注册密钥。';
    if (utf8.encode(key).length > 4096) return '注册密钥过长，请检查后重试。';
    _enrolling = true;
    final ready = Completer<void>();
    void check() {
      if (!ready.isCompleted &&
          (!current() || directoryStatus != 'connecting')) {
        ready.complete();
      }
    }

    addListener(check);
    _notify();
    try {
      await ready.future.timeout(const Duration(seconds: 12));
      if (!current()) return 'ID 服务已切换，请重新确认服务器地址。';
      if (directoryStatus == 'online') return null;
      if (!needsEnrollment) return registrationIssue ?? 'ID 服务暂不可用，请检查网络后重试。';
      final revision = _presenceRevision;
      final id = ++_nextRequest;
      final reply = await receiver.exchange(id, {
        'command': 'enroll_directory',
        'request': id,
        'origin': origin,
        'generation': generation,
        'key': key,
      });
      if (!current() || reply['ok'] != true) return '注册请求已失效，请重试。';
      // Consume the submitted challenge before notifying listeners, without
      // overwriting a newer result that arrived before the acknowledgement.
      if (revision == _presenceRevision) directoryStatus = 'connecting';
      return null;
    } on TimeoutException {
      return '注册请求超时，请重试。';
    } on StateError {
      return '接收程序已退出，请重试。';
    } on IOException {
      return '无法提交注册密钥，请重试。';
    } finally {
      removeListener(check);
      _enrolling = false;
      _notify();
    }
  }
}

extension _DirectoryPublication on HostController {
  void _setPresence(Map<String, Object?> event) {
    final origin = event['origin'];
    if (event['generation'] != _directoryGeneration ||
        origin != null && origin != directoryOrigin ||
        directoryStatus == 'revoked' ||
        directoryStatus == 'incompatible') {
      return;
    }
    _presenceRevision++;
    directoryStatus = event['status'] as String?;
    if (directoryStatus == 'online') {
      _dismissedEnrollment = null;
      directoryDevice = event['device'] as String?;
    } else if (directoryStatus == 'revoked' ||
        directoryStatus == 'incompatible' ||
        needsEnrollment) {
      directoryDevice = null;
    }
  }

  void _publishFilePeer() {
    if (_disposed || onFileTransfer == null) return;
    final code = shareableDirectoryDevice ?? '';
    if (code == _requestedFilePeerCode) return;
    _requestedFilePeerCode = code;
    _filePeerRetry?.cancel();
    if (!_publishingFilePeer) unawaited(_setFilePeer(code));
  }

  // The native peer is shared by every viewer. Serialize writes and coalesce
  // changes during a write so an old directory cannot replace a newer one.
  Future<void> _setFilePeer(String code, {int attempt = 0}) async {
    if (_disposed || code == _publishedFilePeerCode) return;
    _publishingFilePeer = true;
    var label = '';
    try {
      label = Platform.localHostname;
    } on OSError {
      // A missing hostname must not prevent clearing an obsolete device ID.
    }
    var unsupported = false;
    try {
      await native.local({
        'operation': 'set_file_transfer_peer',
        'label': label,
        'code': code,
      });
      _publishedFilePeerCode = code;
    } on StateError catch (error) {
      // A failed reply does not confirm what the native process now holds.
      _publishedFilePeerCode = null;
      unsupported =
          error is LocalSettingsIssue && error.code == 'invalid_request';
    } finally {
      _publishingFilePeer = false;
    }
    if (_disposed) return;
    final latest = _requestedFilePeerCode!;
    if (latest != code) {
      unawaited(_setFilePeer(latest));
    } else if (!unsupported && _publishedFilePeerCode == null) {
      if (attempt == 2) {
        // A future receiver event can start another bounded attempt.
        _requestedFilePeerCode = null;
        return;
      }
      _filePeerRetry = Timer(Duration(milliseconds: 250 << attempt), () {
        unawaited(_setFilePeer(code, attempt: attempt + 1));
      });
    }
  }
}
