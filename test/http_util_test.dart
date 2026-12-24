import 'dart:io';

import 'package:brisk/model/download_item.dart';
import 'package:brisk/setting/settings_cache.dart';
import 'package:brisk/util/file_extensions.dart';
import 'package:brisk/util/http_util.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUpAll(() {
    SettingsCache.documentFormats = FileExtensions.document;
    SettingsCache.compressedFormats = FileExtensions.compressed;
    SettingsCache.musicFormats = FileExtensions.music;
    SettingsCache.videoFormats = FileExtensions.video;
    SettingsCache.programFormats = FileExtensions.program;
  });
  group('isUrlValid', () {
    test('accepts valid http and https URLs including root and whitespace', () {
      expect(isUrlValid('https://example.com/file.zip'), isTrue);
      expect(isUrlValid('http://example.com/path/video.mp4?token=1'), isTrue);
      expect(isUrlValid('https://example.com'), isTrue);
      expect(isUrlValid('  https://example.com/file.zip  '), isTrue);
    });

    test('rejects invalid, relative, or non-http(s) URLs', () {
      expect(isUrlValid(''), isFalse);
      expect(isUrlValid('   '), isFalse);
      expect(isUrlValid('/relative/path/file.zip'), isFalse);
      expect(isUrlValid('ftp://example.com/file.zip'), isFalse);
      expect(isUrlValid('not a url'), isFalse);
      expect(isUrlValid('https://'), isFalse);
    });
  });

  group('extractFileNameFromUrl', () {
    test('extracts filename from standard and query URLs', () {
      expect(
        extractFileNameFromUrl('https://example.com/path/to/video.mp4'),
        'video.mp4',
      );
      expect(
        extractFileNameFromUrl('https://example.com/file.zip?token=abc&v=1'),
        'file.zip',
      );
    });

    test('handles URLs without dots or filenames without throwing', () {
      expect(extractFileNameFromUrl('https://example.com/download'), 'download');
      expect(extractFileNameFromUrl('https://example.com/'), 'download');
      expect(extractFileNameFromUrl('https://example.com'), 'download');
    });

    test('decodes valid percent-encoding and tolerates malformed %', () {
      expect(
        extractFileNameFromUrl('https://example.com/my%20file.mp4'),
        'my file.mp4',
      );
      expect(
        extractFileNameFromUrl('https://example.com/100%done.zip'),
        '100%done.zip',
      );
    });
  });

  group('extractFilenameFromHeaders', () {
    test('extracts quoted, unquoted, and RFC 5987 filenames', () {
      expect(
        extractFilenameFromHeaders({
          'content-disposition': 'attachment; filename="test file.zip"',
        }),
        'test file.zip',
      );
      expect(
        extractFilenameFromHeaders({
          'content-disposition': 'attachment; filename=plain.zip',
        }),
        'plain.zip',
      );
      expect(
        extractFilenameFromHeaders({
          'content-disposition': "attachment; filename*=UTF-8''my%20file.zip",
        }),
        'my file.zip',
      );
    });
  });

  group('requestFileInfo', () {
    late HttpServer server;

    tearDown(() async {
      await server.close(force: true);
    });

    test('retrieves file info via HEAD when Content-Length is present', () async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.set(HttpHeaders.contentLengthHeader, '1024');
        req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        await req.response.close();
      });

      final url = 'http://127.0.0.1:${server.port}/test.bin';
      final item = DownloadItem.fromUrl(url);
      final info = await requestFileInfo(item, null);

      expect(info, isNotNull);
      expect(info!.contentLength, 1024);
      expect(info.supportsPause, isTrue);
      expect(info.fileName, 'test.bin');
    });

    test('falls back to ranged GET and parses Content-Range when HEAD returns 405', () async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        if (req.method == 'HEAD') {
          req.response.statusCode = HttpStatus.methodNotAllowed;
          await req.response.close();
          return;
        }
        expect(req.headers.value(HttpHeaders.rangeHeader), 'bytes=0-0');
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set(HttpHeaders.contentLengthHeader, '1');
        req.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes 0-0/4096');
        req.response.add([0]);
        await req.response.close();
      });

      final url = 'http://127.0.0.1:${server.port}/video.mp4';
      final item = DownloadItem.fromUrl(url);
      final info = await requestFileInfo(item, null);

      expect(info, isNotNull);
      expect(info!.contentLength, 4096);
      expect(info.supportsPause, isTrue);
    });

    test('falls back to GET when HEAD omits Content-Length', () async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        if (req.method == 'HEAD') {
          req.response.statusCode = HttpStatus.ok;
          await req.response.close();
          return;
        }
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set(HttpHeaders.contentLengthHeader, '1');
        req.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes 0-0/2048');
        req.response.add([0]);
        await req.response.close();
      });

      final url = 'http://127.0.0.1:${server.port}/archive.zip';
      final item = DownloadItem.fromUrl(url);
      final info = await requestFileInfo(item, null);

      expect(info, isNotNull);
      expect(info!.contentLength, 2048);
      expect(info.supportsPause, isTrue);
    });

    test('includes HTTP status code in error when server returns 403', () async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        req.response.statusCode = HttpStatus.forbidden;
        await req.response.close();
      });

      final url = 'http://127.0.0.1:${server.port}/secret.zip';
      final item = DownloadItem.fromUrl(url);

      await expectLater(
        requestFileInfo(item, null),
        throwsA(
          isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('403'),
          ),
        ),
      );
    });
  });
}
