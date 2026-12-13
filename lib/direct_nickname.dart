import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'direct_transfer.dart';

/// 仅保存用户明确设置的本机昵称。不读取操作系统设备名，不记录对端、地址或文件。
class DirectNickname {
  static const _key = 'releaseDeck.direct.nickname.v1';

  static Future<String> load() async {
    final value = (await SharedPreferences.getInstance()).get(_key);
    return value is String && directNicknameError(value) == null ? value : '';
  }

  static Future<void> save(String name) async {
    final error = directNicknameError(name);
    if (error != null) throw TransferFailure(error);
    final prefs = await SharedPreferences.getInstance();
    try {
      final ok = name.isEmpty
          ? await prefs.remove(_key)
          : await prefs.setString(_key, name);
      if (!ok) throw const TransferFailure('未能保存本机昵称');
    } catch (_) {
      // SharedPreferences 会先更新内存缓存；失败时从本机持久层重新读取。
      await prefs.reload();
      rethrow;
    }
  }
}

Future<String?> editDirectNickname(BuildContext context, String current) {
  final form = GlobalKey<FormState>();
  var value = current;
  return showDialog<String>(
      context: context,
      builder: (context) {
        void save() {
          if (form.currentState!.validate()) Navigator.pop(context, value);
        }

        return AlertDialog(
          title: const Text('本机昵称'),
          scrollable: true,
          content: Form(
              key: form,
              child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('仅在你开启「附近可见」时向同一局域网公开。请避免填写姓名或敏感信息。留空可恢复匿名。'),
                    const SizedBox(height: 14),
                    TextFormField(
                      key: const ValueKey('direct.nickname'),
                      autofocus: true,
                      initialValue: current,
                      autocorrect: false,
                      enableSuggestions: false,
                      maxLength: directNicknameLimit,
                      maxLengthEnforcement: MaxLengthEnforcement.none,
                      inputFormatters: [LengthLimitingTextInputFormatter(64)],
                      decoration: const InputDecoration(
                          labelText: '昵称',
                          hintText: '例如 书房电脑',
                          errorMaxLines: 4),
                      validator: (name) => directNicknameError(name ?? ''),
                      autovalidateMode: AutovalidateMode.onUserInteraction,
                      onChanged: (text) => value = text,
                      onFieldSubmitted: (_) => save(),
                    ),
                  ])),
          actions: [
            if (current.isNotEmpty)
              TextButton(
                  key: const ValueKey('direct.anonymous'),
                  onPressed: () => Navigator.pop(context, ''),
                  child: const Text('恢复匿名')),
            TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('取消')),
            FilledButton(
                key: const ValueKey('direct.saveNickname'),
                onPressed: save,
                child: const Text('保存')),
          ],
        );
      });
}
