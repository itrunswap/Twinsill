part of 'host_controller.dart';

extension DirectoryEnrollment on HostController {
  bool get needsEnrollment =>
      directoryStatus == 'enrollment_required' ||
      directoryStatus == 'enrollment_invalid';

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
      if (directoryStatus == 'revoked') return '设备已被撤销，请联系管理员。';
      if (!needsEnrollment) return 'ID 服务暂不可用，请检查网络后重试。';
      final id = ++_nextRequest;
      final reply = await receiver.exchange(id, {
        'command': 'enroll_directory',
        'request': id,
        'origin': origin,
        'generation': generation,
        'key': key,
      });
      if (!current() || reply['ok'] != true) return '注册请求已失效，请重试。';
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
