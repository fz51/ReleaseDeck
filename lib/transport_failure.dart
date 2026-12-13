/// 给界面展示的错误消息，不向上透传 SSH 库的原始诊断信息。
class TransportFailure implements Exception {
  const TransportFailure(this.message);

  final String message;

  @override
  String toString() => message;
}
