import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app_state.dart';
import '../constants.dart';

/// 更新案内まわりの定数（文言・URL・開発用スイッチ）をここに集約する。
class UpdateNoticeConfig {
  /// 最新バージョンを書いたファイル。形式: {"latest": "1.0.0"}
  /// 将来、強制更新を足すときは "min" を追加する（UpdateInfo.min が受け口）。
  static const String versionJsonUrl =
      'https://app.webtailor.work/money-memo/version.json';

  static const String appStoreUrl = 'https://apps.apple.com/jp/app/id6767521020';
  static const String playStoreUrl =
      'https://play.google.com/store/apps/details?id=work.webtailor.moneymemo';

  static const Duration timeout = Duration(seconds: 3);

  /// 起動してから確認を始めるまでの待ち時間（画面が落ち着くのを待つ）
  static const Duration startDelay = Duration(milliseconds: 1500);

  // ---- 文言（仮。あとで差し替える） ----
  static const Map<String, Map<String, String>> texts = {
    'ja': {
      'title': '新しいバージョンがあります',
      'body': 'おかねメモの新しいバージョンが公開されました。',
      'later': 'あとで',
      'update': '更新する',
    },
    'en': {
      'title': 'A new version is available',
      'body': 'A new version of the app has been released.',
      'later': 'Later',
      'update': 'Update',
    },
  };

  static String text(String key) {
    final lang = languageNotifier.value == 'en' ? 'en' : 'ja';
    return texts[lang]![key]!;
  }

  // ---- 開発用スイッチ（kDebugMode のときだけ有効。リリース版では無効） ----
  /// true: 1日1回の制限と版の比較を無視して、必ず案内を出す（Windowsでも動く）
  static const bool debugForceShow = false;

  /// 空でなければ、今のバージョンをこの値だと偽る（例: '0.0.1'）
  static const String debugFakeCurrentVersion = '';
}

/// version.json の中身。将来の強制更新用に min も読めるようにしてある（今は使わない）。
class UpdateInfo {
  final String latest;
  final String? min;
  const UpdateInfo({required this.latest, this.min});

  static UpdateInfo? tryParse(String body) {
    final json = jsonDecode(body);
    if (json is! Map) return null;
    final latest = json['latest'];
    if (latest is! String) return null;
    final min = json['min'];
    return UpdateInfo(latest: latest, min: min is String ? min : null);
  }
}

class UpdateNotice {
  /// 「1.0.10」と「1.0.9」を数字で比べる。
  /// a が b より新しければ正、同じなら 0、古ければ負。読めない形式なら null。
  /// 「+ビルド番号」や「-プレリリース」は無視する。
  static int? compareVersions(String a, String b) {
    List<int>? parse(String v) {
      final core = v.trim().split(RegExp(r'[+-]')).first;
      if (core.isEmpty) return null;
      final parts = <int>[];
      for (final p in core.split('.')) {
        final n = int.tryParse(p);
        if (n == null || n < 0) return null;
        parts.add(n);
      }
      return parts;
    }

    final pa = parse(a);
    final pb = parse(b);
    if (pa == null || pb == null) return null;
    final len = pa.length > pb.length ? pa.length : pb.length;
    for (var i = 0; i < len; i++) {
      final x = i < pa.length ? pa[i] : 0;
      final y = i < pb.length ? pb[i] : 0;
      if (x != y) return x.compareTo(y);
    }
    return 0;
  }

  static bool get _debugForce => kDebugMode && UpdateNoticeConfig.debugForceShow;

  static bool get _isSupportedPlatform {
    if (kIsWeb) return false;
    return Platform.isAndroid || Platform.isIOS;
  }

  static String _today() {
    final n = DateTime.now();
    return '${n.year.toString().padLeft(4, '0')}-'
        '${n.month.toString().padLeft(2, '0')}-'
        '${n.day.toString().padLeft(2, '0')}';
  }

  /// 起動時に呼ぶ入口。更新案内を出す処理はこの1つの関数にまとめてある。
  /// 何があっても例外は外に出さない。
  static Future<void> checkAndShow(GlobalKey<NavigatorState> navigatorKey) async {
    try {
      if (!_isSupportedPlatform && !_debugForce) return;

      await Future.delayed(UpdateNoticeConfig.startDelay);

      final box = Hive.box(HiveConstants.settingsBoxName);
      if (!_debugForce &&
          box.get(HiveConstants.keyLastUpdateCheckDate) == _today()) {
        return; // 今日はもう確認した
      }

      final fake = UpdateNoticeConfig.debugFakeCurrentVersion;
      final current = (kDebugMode && fake.isNotEmpty)
          ? fake
          : (await PackageInfo.fromPlatform()).version;

      final response = await http
          .get(Uri.parse(UpdateNoticeConfig.versionJsonUrl))
          .timeout(UpdateNoticeConfig.timeout);
      if (response.statusCode != 200) return;
      final info = UpdateInfo.tryParse(utf8.decode(response.bodyBytes));
      if (info == null) return;

      final cmp = compareVersions(info.latest, current);
      if (!_debugForce && (cmp == null || cmp <= 0)) {
        // 最新だった場合は、確認済みとして今日はもう確認しない
        if (cmp != null) {
          await box.put(HiveConstants.keyLastUpdateCheckDate, _today());
        }
        return;
      }

      // 画面が落ち着いているときだけ出す（ダイアログ・アニメーション・別画面の表示中は出さない）。
      // 出せなかった日は「確認済み」にせず、次の起動でもう一度試す。
      final nav = navigatorKey.currentState;
      if (nav == null || !nav.mounted || nav.canPop()) return;

      if (!_debugForce) {
        await box.put(HiveConstants.keyLastUpdateCheckDate, _today());
      }

      final dialogContext = navigatorKey.currentState?.overlay?.context;
      if (dialogContext == null || !dialogContext.mounted) return;

      final wantsUpdate = await showDialog<bool>(
        context: dialogContext,
        builder: (context) => AlertDialog(
          title: Text(UpdateNoticeConfig.text('title')),
          content: Text(UpdateNoticeConfig.text('body')),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(UpdateNoticeConfig.text('later')),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(UpdateNoticeConfig.text('update')),
            ),
          ],
        ),
      );

      if (wantsUpdate == true) {
        await _openStore();
      }
    } catch (e) {
      debugPrint('Update notice skipped: $e');
    }
  }

  static Future<void> _openStore() async {
    final url = (!kIsWeb && Platform.isIOS)
        ? UpdateNoticeConfig.appStoreUrl
        : UpdateNoticeConfig.playStoreUrl;
    await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
  }
}
