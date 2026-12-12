import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:releasedeck/deck.dart';
import 'package:releasedeck/main.dart';
import 'package:releasedeck/transport.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'widget_test.dart' show TestTransport, project, dev, prod, setup, tap;

class RefuseReceipt extends DeckStore {
  RefuseReceipt(super.prefs);
  @override
  Future<void> save(Deck deck) async {
    if (deck.receipts.isNotEmpty) throw StateError('simulated disk full');
    return super.save(deck);
  }
}

void main() {
  test('移除后新建或读取旧配置时，生产和灰度仍需确认环境名', () {
    for (final label in ['生产', '灰度']) {
      final raw = {'name': label, 'protected': false, 'services': []};
      expect(Stage.fromJson(raw).protected, isTrue);
      expect(Stage(label).withServices([dev]).protected, isTrue);
    }
    expect(const Stage('测试').protected, isFalse);
    expect(const Stage('验收', protected: true).protected, isTrue);
  });

  const size = Size(1280, 800);
  final t = Target(project, project.stages.first, dev);
  final base = const Deck(projects: [project]).withPin(dev.pinKey, 'test-key');

  test('兼容旧版配置，只在原目标、目录、端点和指纹匹配时恢复编号', () {
    final json = base.toJson();
    expect(json.containsKey('receipts'), isFalse);
    final id = requestId();
    final saved =
        Deck.parse(jsonEncode(Deck.parse(jsonEncode(json)).withReceipt(t, id)));
    expect(saved.receiptFor(t), id);
    expect(
        saved.receiptFor(Target(project, project.stages.last, prod)), isNull);
    expect(saved.withPin(dev.pinKey, null).receipts, isEmpty);
    expect(saved.withPin(dev.pinKey, 'changed').receipts, isEmpty);
    expect(saved.withProjects([]).receipts, isEmpty);
    for (final field in ['user', 'root', 'host', 'port']) {
      final changed = Service.fromJson(
          {...dev.toJson(), field: field == 'port' ? 2222 : 'elsewhere'});
      expect(saved.receiptFor(Target(project, t.stage, changed)), isNull);
    }
    expect(
        () => Deck.parse(jsonEncode({
              ...json,
              'receipts': {'test': 'malformed'}
            })),
        throwsFormatException);
  });

  Future<void> connect(WidgetTester tester) async {
    await tap(tester, '连接并查看');
    await tester.enterText(find.byType(TextField), 'test-only-not-persisted');
    await tap(tester, '连接');
  }

  testWidgets('断线时重启仍核对原请求，查不到时锁定变更，确认结果后才解锁', (tester) async {
    final ssh = TestTransport();
    final store = await setup(tester, size, base, ssh);
    await connect(tester);
    ssh.respond = (req) {
      expect(store.load().receiptFor(t), req['requestId']);
      throw const TransportFailure('模拟响应已丢失');
    };
    await tap(tester, '回退');
    await tap(tester, '确认回退');
    final id = ssh.calls.last['requestId'] as String;
    expect(store.load().receiptFor(t), id);
    expect(
        jsonEncode(store.load()), isNot(contains('test-only-not-persisted')));
    await tester.pumpWidget(const SizedBox.shrink());
    final after = TestTransport();
    await tester.pumpWidget(
        ReleaseDeck(store: store, initial: store.load(), transport: after));
    await tester.pumpAndSettle();
    expect(find.textContaining(id, findRichText: true), findsOneWidget);
    expect(after.calls, isEmpty);
    await connect(tester);
    expect(after.calls.single['lookupRequestId'], id);
    expect(find.text('发布新版本'), findsNothing);
    expect(find.text('回退'), findsNothing);
    expect(find.text('人工核对'), findsOneWidget);
    await tap(tester, '清除会话');
    expect(store.load().receiptFor(t), id);
    after.respond = (_) => {
          'ok': true,
          'current': 'v1',
          'previous': 'v2',
          'revision': id,
          'history': [],
          'queriedChange': {
            'requestId': id,
            'action': 'rollback',
            'version': 'v1',
            'ok': true
          }
        };
    await connect(tester);
    expect(after.calls.last['lookupRequestId'], id);
    expect(store.load().receipts, isEmpty);
    expect(after.calls.every((r) => r['action'] == 'status'), isTrue);
    expect(find.text('发布新版本'), findsOneWidget);
  });

  testWidgets('移除配置或更换共用指纹前提示受影响的待核对请求，取消保留原记录', (tester) async {
    final id = requestId();
    final initial = base.withReceipt(t, id);
    final store = await setup(tester, size, initial, TestTransport());
    await store.save(initial);
    expect(store.load().receiptFor(t), id);
    for (final item in [('移除当前服务', '从本机移除'), ('移除主机指纹', '移除指纹')]) {
      await tester.tap(find.byTooltip('管理配置'));
      await tester.pumpAndSettle();
      await tap(tester, item.$1);
      await tap(tester, item.$2);
      expect(find.text('仍有请求待核对'), findsOneWidget);
      expect(
          find.descendant(
              of: find.byType(AlertDialog), matching: find.textContaining(id)),
          findsOneWidget);
      await tap(tester, '取消');
      expect(store.load().receiptFor(t), id);
      expect(store.load().pins, base.pins);
    }
  });

  testWidgets('保存请求编号失败时不得向远端发送变更', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final ssh = TestTransport();
    await tester.pumpWidget(ReleaseDeck(
        store: RefuseReceipt(await SharedPreferences.getInstance()),
        initial: base,
        transport: ssh));
    await tester.pumpAndSettle();
    await connect(tester);
    await tap(tester, '回退');
    await tap(tester, '确认回退');
    expect(ssh.calls.map((e) => e['action']), ['status']);
    expect(find.textContaining('操作未提交', findRichText: true), findsOneWidget);
    expect(find.text('发布新版本'), findsNothing);
  });

  testWidgets('异常运行态不伪装为发布失败，历史可展开，请求或日志不串环境', (tester) async {
    final id = requestId();
    final ssh = TestTransport()
      ..respond = (req) => {
            'ok': true,
            'current': 'v2',
            'previous': 'v1',
            'revision': id,
            if (req['action'] == 'status') 'runtime': 'unhealthy',
            if (req['action'] == 'logs') 'logs': 'alpha\nbeta',
            'history': [
              {
                'requestId': id,
                'ok': true,
                'action': 'deploy',
                'from': 'v1',
                'version': 'v2',
                'verified': 'http',
                'sha256': 'a' * 64
              }
            ]
          };
    await setup(tester, size, base, ssh);
    await connect(tester);
    expect(find.text('检查未通过'), findsOneWidget);
    expect(find.text('发布成功'), findsWidgets);
    await tap(tester, 'v1  →  v2');
    expect(find.textContaining(id, findRichText: true), findsOneWidget);
    await tap(tester, '查看日志');
    await tester.enterText(find.byType(TextField), 'beta');
    await tester.pumpAndSettle();
    expect(find.textContaining('alpha', findRichText: true), findsNothing);
    expect(find.text('检查未通过'), findsOneWidget);
    await tap(tester, '生产');
    expect(find.textContaining('beta', findRichText: true), findsNothing);
    expect(find.text('检查未通过'), findsNothing);
  });
}
