import 'dart:convert';
import 'dart:io';

import 'package:flutter/painting.dart';
import 'package:flutter/services.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fushi/src/utils/net/app_http_image.dart';
import 'package:http/http.dart' as http;

/// BUG-2450：磁盘缓存图片的文件服务层对 5xx / 连接错误退避重试。走真实 loopback HttpServer（`HttpOverrides` 置空，与
/// app_http_image_proxy_test 同款装配）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const String png =
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==';
  final HttpOverrides? originalOverrides = HttpOverrides.current;
  late Directory temp;
  late HttpServer server;
  final List<int> statuses = <int>[];
  int requests = 0;

  setUpAll(() async {
    HttpOverrides.global = null;
    temp = await Directory.systemTemp.createTemp('fushi-image-retry-test-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (MethodCall call) async => temp.path,
        );
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((HttpRequest request) async {
      requests++;
      final int status = statuses.isEmpty ? 200 : statuses.removeAt(0);
      request.response.statusCode = status;
      request.response.headers.set('content-type', 'image/png');
      request.response.headers.set('cache-control', 'no-store');
      if (status == 200) {
        final Uint8List bytes = base64Decode(png);
        // Otherwise the length is only known once the body has arrived.
        if (request.uri.path.contains('sized')) {
          request.response.contentLength = bytes.length;
        }
        request.response.add(bytes);
        await request.response.flush();
      }
      await request.response.close();
    });
  });

  tearDownAll(() async {
    // 与 app_http_image_proxy_test 同款收尾：先让单例缓存管理器放开它打开的
    // 缓存文件，否则 Windows 上临时目录删不掉（errno 32）。
    await AppImageCacheManager().emptyCache();
    await AppImageCacheManager().dispose();
    await AppImageCacheManager.chatEmotes().emptyCache();
    await AppImageCacheManager.chatEmotes().dispose();
    await server.close(force: true);
    HttpOverrides.global = originalOverrides;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
    try {
      if (await temp.exists()) await temp.delete(recursive: true);
    } on FileSystemException {
      // 缓存文件句柄晚释放时留一个临时目录，不算测试失败。
    }
  });

  setUp(() {
    requests = 0;
    statuses.clear();
    PaintingBinding.instance.imageCache.clear();
  });

  String url(String name) =>
      'http://${server.address.host}:${server.port}/$name.png';

  test('文件服务层：503 后按退避重试，第二次 200 成功', () async {
    final List<Duration> waits = <Duration>[];
    final AppImageFileService service = AppImageFileService(
      retryBackoff: const <Duration>[Duration(milliseconds: 5)],
      retryWait: (Duration delay) async => waits.add(delay),
    );
    statuses.addAll(<int>[503, 200]);
    final FileServiceResponse response = await service.get(url('flaky'));
    expect(response.statusCode, 200);
    expect(await response.content.toList(), isNotEmpty);
    expect(requests, 2);
    expect(waits, <Duration>[const Duration(milliseconds: 5)]);
  });

  test('文件服务层：梯度耗尽后以 CacheManager 同款状态码异常抛出', () async {
    final AppImageFileService service = AppImageFileService(
      retryBackoff: const <Duration>[Duration(milliseconds: 5)],
      retryWait: (Duration delay) async {},
    );
    statuses.addAll(<int>[503, 503]);
    await expectLater(
      service.get(url('down')),
      throwsA(
        isA<HttpExceptionWithStatus>().having(
          (HttpExceptionWithStatus e) => e.statusCode,
          'status',
          503,
        ),
      ),
    );
    expect(requests, 2);
  });

  test('文件服务层：404 不重试，照旧把响应交给 CacheManager', () async {
    final AppImageFileService service = AppImageFileService(
      retryBackoff: const <Duration>[Duration(milliseconds: 5)],
      retryWait: (Duration delay) async => fail('404 不该退避'),
    );
    statuses.add(404);
    final FileServiceResponse response = await service.get(url('missing'));
    expect(response.statusCode, 404);
    expect(requests, 1);
  });

  test(
    'a body over the limit fails, whether or not its length is announced',
    () async {
      final int length = base64Decode(png).length;
      Future<int> load(String name, int? maxBytes) async {
        final FileServiceResponse response = await AppImageFileService(
          retryBackoff: const <Duration>[],
          maxBytes: maxBytes,
        ).get(url(name));
        return response.content.fold<int>(
          0,
          (int sum, List<int> chunk) => sum + chunk.length,
        );
      }

      for (final String name in <String>['sized', 'streamed']) {
        expect(await load(name, null), length, reason: name);
        expect(await load(name, length), length, reason: name);
        await expectLater(
          load(name, length - 1),
          throwsA(isA<http.ClientException>()),
          reason: name,
        );
      }
    },
  );

  test(
    'chat emotes have a store of their own and are asked for once',
    () async {
      final AppImageCacheManager emotes = AppImageCacheManager.chatEmotes();
      expect(emotes, same(AppImageCacheManager.chatEmotes()));
      expect(emotes, isNot(same(AppImageCacheManager())));
      expect(
        emotes.store.storeKey,
        isNot(AppImageCacheManager().store.storeKey),
      );
      final String address = url('emote');
      expect(await emotes.getFileFromCache(address), isNull);
      final FileInfo file = await emotes.downloadFile(address);
      expect(await file.file.readAsBytes(), base64Decode(png));
      expect(await emotes.getFileFromCache(address), isNotNull);
      expect(await AppImageCacheManager().getFileFromCache(address), isNull);

      // A failure is the last word: no second try holds the line.
      statuses.addAll(<int>[503, 200]);
      await expectLater(
        emotes.downloadFile(url('down')),
        throwsA(isA<HttpExceptionWithStatus>()),
      );
      expect(requests, 2);
    },
  );
}
