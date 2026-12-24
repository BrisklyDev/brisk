import 'dart:async';
import 'dart:convert';

import 'package:brisk/constants/setting_options.dart';
import 'package:brisk/model/download_item.dart';
import 'package:brisk/util/lang_utils.dart';
import 'package:brisk_download_engine/brisk_download_engine.dart';
import 'package:dartx/dartx.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';

import '../constants/setting_type.dart';
import '../db/hive_util.dart';
import '../model/file_metadata.dart';
import '../model/setting.dart';

// Removed usage because of status 400 in google drive. also it doesn't seem necessary anyway
const Map<String, String> contentType_MultiPartByteRanges = {
  'content-type': 'multipart/byteranges;'
};

const Map<String, String> userAgentHeader = {
  "User-Agent":
      "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/150.0.0.0 Safari/537.36",
};

bool checkDownloadPauseSupport(Map<String, String> headers) {
  final acceptsRanges = headers['Accept-Ranges'] ?? headers['accept-ranges'];
  final contentRange = headers['content-range'] ?? headers['Content-Range'];
  return (acceptsRanges != null && acceptsRanges == 'bytes') ||
      contentRange.isNotNullOrBlank;
}

String _safeDecodeComponent(String value) {
  try {
    return Uri.decodeComponent(value);
  } on ArgumentError {
    return value;
  }
}

String? extractFilenameFromHeaders(Map<String, String> headers) {
  final contentDisposition =
      headers['content-disposition'] ?? headers['Content-Disposition'];
  if (contentDisposition == null) return null;
  final tokens = contentDisposition.split(';');
  String? filename;
  for (final rawToken in tokens) {
    final token = rawToken.trim();
    final lowerToken = token.toLowerCase();
    if (lowerToken.startsWith('filename*=')) {
      var value = token.substring('filename*='.length).trim();
      final encodingPrefixEnd = value.indexOf("''");
      if (encodingPrefixEnd != -1) {
        value = value.substring(encodingPrefixEnd + 2);
      }
      filename = _safeDecodeComponent(value.replaceAll('"', '').trim());
      break;
    }
    if (lowerToken.startsWith('filename=')) {
      var value = token.substring('filename='.length).trim();
      if (value.startsWith('"') && value.endsWith('"') && value.length >= 2) {
        value = value.substring(1, value.length - 1);
      }
      filename = _safeDecodeComponent(value);
    }
  }
  return (filename != null && filename.isNotEmpty) ? filename : null;
}

String extractFileNameFromUrl(String url) {
  final trimmed = url.trim();
  final uri = Uri.tryParse(trimmed);
  if (uri != null) {
    if (uri.pathSegments.isNotEmpty) {
      final lastSegment = uri.pathSegments.lastWhere(
        (s) => s.isNotEmpty,
        orElse: () => '',
      );
      if (lastSegment.isNotEmpty) {
        return _safeDecodeComponent(lastSegment);
      }
    }
    return 'download';
  }
  final queryIndex = trimmed.indexOf('?');
  final pathPart = queryIndex == -1 ? trimmed : trimmed.substring(0, queryIndex);
  final slashIndex = pathPart.lastIndexOf('/');
  if (slashIndex != -1 && slashIndex + 1 < pathPart.length) {
    final candidate = pathPart.substring(slashIndex + 1);
    if (candidate.isNotEmpty) {
      return _safeDecodeComponent(candidate);
    }
  }
  return 'download';
}

bool isUrlValid(String url) {
  final trimmed = url.trim();
  if (trimmed.isEmpty) return false;
  final uri = Uri.tryParse(trimmed);
  return uri != null &&
      (uri.scheme == 'http' || uri.scheme == 'https') &&
      uri.host.isNotEmpty;
}

int? _parseContentLengthFromHeaders(
  Map<String, String> headers,
  int statusCode,
) {
  if (statusCode == 206) {
    final contentRange = headers['content-range'] ?? headers['Content-Range'];
    if (contentRange != null) {
      final slashIndex = contentRange.lastIndexOf('/');
      if (slashIndex != -1 && slashIndex + 1 < contentRange.length) {
        final totalStr = contentRange.substring(slashIndex + 1).trim();
        final parsedTotal = int.tryParse(totalStr);
        if (parsedTotal != null) {
          return parsedTotal;
        }
      }
    }
  }
  final contentLengthHeader =
      headers['content-length'] ?? headers['Content-Length'];
  if (contentLengthHeader == null) return null;
  return int.tryParse(contentLengthHeader.trim());
}

List<int> calculateByteStartAndByteEnd(
    int totalSegments, int segmentNumber, contentLength) {
  final isLastSegment = totalSegments == segmentNumber;
  final segmentLength = (contentLength / totalSegments).floor();
  final byteStart = ((segmentNumber - 1) * segmentLength).toInt();
  final byteEnd = isLastSegment ? contentLength : byteStart + segmentLength - 1;
  return [byteStart, byteEnd];
}

Future<List<FileInfo>?> requestFileInfoBatch(
  List<DownloadItem> downloadItems,
  HttpClientSettings? clientSettings,
) async {
  List<FileInfo> fileInfos = [];
  for (final item in downloadItems) {
    final fileInfo = await requestFileInfo(
      item,
      clientSettings,
      ignoreException: true,
    ).onError((error, stackTrace) => null);
    if (fileInfo == null) continue;
    fileInfo.url = item.downloadUrl;
    fileInfos.add(fileInfo);
  }
  return fileInfos;
}

Future<FileInfo?> requestFileInfo(
  DownloadItem downloadItem,
  HttpClientSettings? clientSettings, {
  ignoreException = false,
}) async {
  return await sendFileInfoRequest(
    downloadItem,
    clientSettings: clientSettings,
    ignoreException: ignoreException,
    headers: downloadItem.requestHeaders,
  ).catchError((e) async {
    final fileInfo = await sendFileInfoRequest(
      downloadItem,
      ignoreException: ignoreException,
      clientSettings: clientSettings,
      headers: downloadItem.requestHeaders,
      useGet: true,
    );
    return fileInfo;
  });
}

Future<String> fetchStringContent(
  String url, {
  HttpClientSettings? clientSettings,
  Map<String, String>? headers,
}) async {
  final client = await HttpClientBuilder.buildClient(clientSettings);
  final request = http.Request('GET', Uri.parse(url));
  request.headers.addAll(userAgentHeader);
  request.headers.addAll(headers ?? {});
  final response = await client.get(Uri.parse(url), headers: headers);
  if (response.statusCode == 200) {
    return response.body;
  } else {
    throw Exception('Failed to fetch m3u8!');
  }
}

/// Sends a HEAD request to the url given in the [downloadItem] object.
/// Determines pause/resume functionality support by the server,
/// total file size and the content-type of the request.
/// TODO handle status codes other than 200
Future<FileInfo?> sendFileInfoRequest(
  DownloadItem downloadItem, {
  HttpClientSettings? clientSettings = null,
  bool ignoreException = false,
  bool useGet = false,
  Map<String, String> headers = const {},
}) async {
  final completer = Completer<FileInfo?>();
  final request = http.Request(
    useGet ? "GET" : "HEAD",
    Uri.parse(downloadItem.downloadUrl.trim()),
  );
  if (!headers.containsKeyIgnoreCase("User-Agent")) {
    request.headers.addAll(userAgentHeader);
  }
  if (!headers.containsKeyIgnoreCase("Accept-Encoding")) {
    request.headers['Accept-Encoding'] = 'identity';
  }
  if (useGet && !headers.containsKeyIgnoreCase("Range")) {
    request.headers['Range'] = 'bytes=0-0';
  }
  if (headers.isNotEmpty) {
    request.headers.addAll(headers);
  }
  final client = await HttpClientBuilder.buildClient(clientSettings);
  try {
    client
        .send(request)
        .asStream()
        .timeout(const Duration(seconds: 10))
        .listen((streamedResponse) async {
      try {
        final responseHeaders = streamedResponse.headers;
        final filename = extractFilenameFromHeaders(responseHeaders);
        if (filename != null) {
          downloadItem.fileName = filename;
        }
        final statusCode = streamedResponse.statusCode;
        final contentLength =
            _parseContentLengthFromHeaders(responseHeaders, statusCode);
        if (contentLength == null || !statusCode.toString().startsWith("2")) {
          if (ignoreException) {
            if (!completer.isCompleted) completer.complete(null);
            return;
          }
          final reason = !statusCode.toString().startsWith("2")
              ? "Server returned HTTP $statusCode"
              : "Server did not return Content-Length (HTTP $statusCode)";
          if (!completer.isCompleted) {
            completer.completeError(Exception(reason));
          }
          return;
        }
        downloadItem.contentLength = contentLength;
        downloadItem.fileName = _safeDecodeComponent(downloadItem.fileName);
        final supportsPause =
            statusCode == 206 || checkDownloadPauseSupport(responseHeaders);
        final data = FileInfo(
          supportsPause,
          downloadItem.fileName,
          downloadItem.contentLength,
        );
        if (!completer.isCompleted) completer.complete(data);
      } catch (e) {
        if (!completer.isCompleted) {
          completer.completeError(e);
        }
      } finally {
        try {
          await streamedResponse.stream.drain();
        } catch (_) {}
        client.close();
      }
    }, onError: (e) {
      client.close();
      if (!completer.isCompleted) {
        completer.completeError(
          Exception("Could not retrieve result from the given URL: $e"),
        );
      }
    });
  } catch (e) {
    client.close();
    if (!completer.isCompleted) {
      completer.completeError(e);
    }
  }
  return completer.future;
}

Future<dynamic> getJson(String url) async {
  Completer<dynamic> completer = Completer();
  final response = http.Client().get(Uri.parse(url));
  response.asStream().listen((event) {
    final json = jsonDecode(String.fromCharCodes(event.bodyBytes));
    completer.complete(json);
    return;
  });
  return completer.future;
}

Future<String?> getBrowserExtensionDownloadLink(String browser) async {
  if (browser == 'brave') {
    browser = 'chrome';
  }
  final json = await getJson(
    "https://api.github.com/repos/BrisklyDev/brisk-browser-extension/releases/latest",
  );
  if (json['message'].toString().contains("rate limit")) {
    return null;
  }
  final assets = json['assets'] as List<dynamic>;
  for (final asset in assets) {
    final name = asset['name'] as String;
    final url = asset['browser_download_url'] as String;
    if (name.contains(browser.toLowerCase())) {
      return url;
    }
  }
  return null;
}

Future<Pair<bool, String>> isNewBriskVersionAvailable({
  bool ignoreLastUpdateCheck = false,
}) async {
  var lastUpdateCheck = HiveUtil.getSetting(SettingOptions.lastUpdateCheck);
  if (lastUpdateCheck == null) {
    lastUpdateCheck = Setting(
      name: "lastUpdateCheck",
      value: "0",
      settingType: SettingType.system.name,
    );
    await HiveUtil.instance.settingBox.add(lastUpdateCheck);
  }
  if (!ignoreLastUpdateCheck &&
      int.parse(lastUpdateCheck.value) + 86400000 >
          DateTime.now().millisecondsSinceEpoch) return Pair(false, "");

  lastUpdateCheck = HiveUtil.getSetting(SettingOptions.lastUpdateCheck)!;
  lastUpdateCheck.value = DateTime.now().millisecondsSinceEpoch.toString();
  await lastUpdateCheck.save();

  final json = await getJson(
    "https://api.github.com/repos/AminBhst/brisk/releases/latest",
  );
  if (json["message"].toString().contains("rate limit")) {
    throw Exception("GitHub API rate limit exceeded. Please try again later.");
  }
  if (json == null || json['tag_name'] == null) return Pair(false, "");

  String tagName = json['tag_name'];
  tagName = tagName.replaceAll(".", "").replaceAll("v", "");
  String latestVersion = (json['tag_name'] as String).replaceAll("v", "");
  final packageInfo = await PackageInfo.fromPlatform();
  return Pair(
    isNewVersionAvailable(latestVersion, packageInfo.version),
    latestVersion,
  );
}

bool isNewVersionAvailable(String latestVersion, String targetVersion) {
  final latestSplit = latestVersion.split(".");
  final currentSplit = targetVersion.split(".");
  for (int i = 0; i < latestSplit.length; i++) {
    final splitVersion = int.parse(latestSplit[i]);
    final splitCurrent = int.parse(currentSplit[i]);
    if (splitVersion > splitCurrent) {
      return true;
    }
    if (i == latestSplit.length - 1) {
      return false;
    }
  }
  return false;
}
