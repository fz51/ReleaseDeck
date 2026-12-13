import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'deck.dart';

/// 仅将展示信息交给标签栏。连接、认证状态和终端缓冲由各自的页面持有。
class ServerTab {
  final int id;
  final Service? initial;
  final Target? source;
  final GlobalKey labelKey = GlobalKey();
  String name = '', endpoint = '';
  bool askingForAuth = false,
      connecting = false,
      connected = false,
      transferring = false,
      disconnected = false,
      remembered = false,
      retired = false;
  int? terminalGeneration;
  // 工作区在下一帧更新前冻结旧端，不持有认证材料或 SSH 对象。
  VoidCallback? suspendInput;
  ServerTab(this.id, this.initial, {this.source});
  bool get live => connecting || connected || transferring;
  String get caption {
    final host = name.isEmpty ? '会话 $id' : name;
    final target = source;
    // 同一账号可能承载多个环境。将环境、现场放在前面，长标签截断时仍能核对。
    return target == null ? host : '${target.stage.displayName} · $host';
  }
}

class ServerTabScope extends InheritedWidget {
  final ServerTab tab;
  final bool active, tiled;
  final VoidCallback onUpdate;
  final VoidCallback? activate;
  const ServerTabScope(
      {super.key,
      required super.child,
      required this.tab,
      required this.active,
      this.tiled = false,
      this.activate,
      required this.onUpdate});
  static ServerTabScope? maybeOf(BuildContext c) =>
      c.dependOnInheritedWidgetOfExactType<ServerTabScope>();
  @override
  bool updateShouldNotify(ServerTabScope oldWidget) =>
      oldWidget.tiled != tiled ||
      oldWidget.active != active ||
      oldWidget.tab != tab;

  void report(String name, String endpoint, bool connecting, bool connected,
      bool transferring,
      {bool disconnected = false,
      bool askingForAuth = false,
      bool remembered = false,
      bool retired = false,
      int? terminalGeneration,
      VoidCallback? suspendInput}) {
    tab.suspendInput = suspendInput;
    if (name == tab.name &&
        endpoint == tab.endpoint &&
        connecting == tab.connecting &&
        remembered == tab.remembered &&
        retired == tab.retired &&
        askingForAuth == tab.askingForAuth &&
        connected == tab.connected &&
        transferring == tab.transferring &&
        disconnected == tab.disconnected &&
        terminalGeneration == tab.terminalGeneration) return;
    tab.terminalGeneration = terminalGeneration;
    tab.name = name;
    tab.endpoint = endpoint;
    tab.connecting = connecting;
    tab.askingForAuth = askingForAuth;
    tab.remembered = remembered;
    tab.retired = retired;
    tab.connected = connected;
    tab.transferring = transferring;
    tab.disconnected = disconnected;
    WidgetsBinding.instance.addPostFrameCallback((_) => onUpdate());
  }
}

enum SessionKey { add, close, previous, next }

class SessionIntent extends Intent {
  const SessionIntent(this.action);
  final SessionKey action;
}

// 终端处于焦点时也将工作区快捷键留在本机，不作为 shell 控制键发给远端。
const sessionKeys = <ShortcutActivator, Intent>{
  SingleActivator(LogicalKeyboardKey.keyT, control: true, shift: true):
      SessionIntent(SessionKey.add),
  SingleActivator(LogicalKeyboardKey.keyW, control: true, shift: true):
      SessionIntent(SessionKey.close),
  SingleActivator(LogicalKeyboardKey.tab, control: true):
      SessionIntent(SessionKey.next),
  SingleActivator(LogicalKeyboardKey.tab, control: true, shift: true):
      SessionIntent(SessionKey.previous),
};
