import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:brisk/browser_extension/browser_extension_server.dart';
import 'package:brisk/constants/download_type.dart';
import 'package:brisk/constants/file_type.dart';
import 'package:brisk/l10n/app_localizations.dart';
import 'package:brisk/model/isolate/isolate_args.dart';
import 'package:brisk/util/app_logger.dart';
import 'package:brisk/util/download_engine_util.dart';
import 'package:brisk/util/ffmpeg.dart';
import 'package:brisk/constants/automatic_download_capture_behaviour.dart';
import 'package:brisk/setting/settings_cache.dart';
import 'package:brisk/util/ui_util.dart';
import 'package:brisk/widget/base/info_dialog.dart';
import 'package:brisk/widget/download/download_info_dialog.dart';
import 'package:brisk/widget/download/download_progress_dialog.dart';
import 'package:brisk/widget/download/ffmpeg_not_found_dialog.dart';
import 'package:brisk/widget/download/multi_download_addition_dialog.dart';
import 'package:brisk_download_engine/brisk_download_engine.dart';
import 'package:dartx/dartx.dart';
import 'package:flutter/material.dart';
import 'package:loader_overlay/loader_overlay.dart';
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';
import 'package:brisk/constants/file_duplication_behaviour.dart';
import 'package:brisk/db/hive_util.dart';
import 'package:brisk/model/download_item.dart';
import 'package:brisk/model/file_metadata.dart';
import 'package:brisk/provider/download_request_provider.dart';
import 'package:brisk/widget/base/error_dialog.dart';
import 'package:brisk/widget/download/ask_duplication_action.dart';
import 'package:window_manager/window_manager.dart';
import 'package:window_to_front/window_to_front.dart';
import 'package:path/path.dart' as path;
import 'file_util.dart';
import 'http_util.dart';

class DownloadAdditionUiUtil {
  static Map<TextEditingController, TextEditingController>
      savedHeaderControllers = {};
  static Isolate? fileInfoExtractorIsolate;
  static bool _errorDialogVisible = false;

  static void cancelRequest(BuildContext context) {
    fileInfoExtractorIsolate?.kill();
    context.loaderOverlay.hide();
  }

  static Future<FileInfo> requestFileInfo(
    String url, {
    Map<String, String>? headers,
  }) async {
    final Completer<FileInfo> completer = Completer();
    var item = DownloadItem.fromUrl(url);
    if (headers != null) {
      item.requestHeaders = headers;
    }
    _spawnFileInfoRetrieverIsolate(item).then((rPort) {
      retrieveFileInfo(rPort).then((fileInfo) {
        completer.complete(fileInfo);
      }).onError(
        (e, s) {
          _cancelRequest(null);
          completer.completeError("Failed to get file information");
        },
      );
    });
    return completer.future;
  }

  static void handleDownloadAddition(
    BuildContext context,
    String url, {
    bool updateDialog = false,
    int? downloadId,
    additionalPop = false,
    Map<String, String> headers = const {},
  }) {
    final trimmedUrl = url.trim();
    final loc = AppLocalizations.of(context)!;
    windowManager.show().then((value) => WindowToFront.activate());
    if (trimmedUrl.contains('\n')) {
      _handleMultiUrl(trimmedUrl, context, loc);
      return;
    }
    if (!isUrlValid(trimmedUrl)) {
      showDialog(
        context: context,
        builder: (_) => ErrorDialog(
          width: 400,
          height: 210,
          textHeight: 15,
          title: loc.err_invalidUrl_title,
          description: loc.err_invalidUrl_description,
          descriptionHint: loc.err_invalidUrl_descriptionHint,
        ),
      );
      return;
    }
    final item = DownloadItem.fromUrl(trimmedUrl);
    item.requestHeaders = headers;
    _spawnFileInfoRetrieverIsolate(item).then((rPort) {
      context.loaderOverlay.show();
      retrieveFileInfo(rPort).then((fileInfo) {
        fileInfo.url = trimmedUrl;
        context.loaderOverlay.hide();
        if (updateDialog) {
          handleUpdateDownloadUrl(
            fileInfo,
            context,
            downloadId!,
            requestHeaders: item.requestHeaders,
          );
        } else {
          addDownload(item, fileInfo, context, additionalPop);
        }
      }).onError(
        (e, s) {
          final errorReason = _formatFileInfoError(e);
          Logger.log("Failed to retrieve file info for $trimmedUrl: $errorReason\n$s");
          _cancelRequest(context);
          showFileInfoErrorDialog(context, errorReason: errorReason);
        },
      );
    });
  }

  static _handleMultiUrl(
    String url,
    BuildContext context,
    AppLocalizations loc,
  ) {
    final urls = extractUrls(url);
    final downloadUrls = urls.toSet().toList()
      ..removeWhere((url) => !isUrlValid(url));
    if (downloadUrls.isEmpty) {
      showDialog(
        context: context,
        builder: (_) => ErrorDialog(
          width: 400,
          height: 210,
          textHeight: 15,
          title: loc.err_invalidUrl_title,
          description: loc.err_invalidUrl_description,
          descriptionHint: loc.err_invalidUrl_descriptionHint,
        ),
      );
      return;
    }
    final downloadItems =
        downloadUrls.map((e) => DownloadItem.fromUrl(e)).toList();
    _spawnBatchFileInfoRetrieverIsolate(downloadItems).then((rPort) {
      context.loaderOverlay.show();
      retrieveFileInfoBatch(rPort).then((fileInfos) {
        context.loaderOverlay.hide();
        showDialog(
          context: context,
          barrierDismissible: false,
          builder: (_) => MultiDownloadAdditionDialog(fileInfos),
        );
        return;
      }).onError(
        (e, s) {
          final errorReason = _formatFileInfoError(e);
          Logger.log("Failed to retrieve batch file info: $errorReason\n$s");
          _cancelRequest(context);
          showFileInfoErrorDialog(context, errorReason: errorReason);
        },
      );
    });
  }

  static String? _formatFileInfoError(Object? error) {
    if (error == null) return null;
    String raw;
    if (error is List && error.isNotEmpty) {
      raw = error.first.toString();
    } else {
      raw = error.toString();
    }
    const prefix = 'Exception: ';
    if (raw.startsWith(prefix)) {
      raw = raw.substring(prefix.length);
    }
    return raw.trim().isEmpty ? null : raw.trim();
  }

  static void showFileInfoErrorDialog(
    BuildContext context, {
    String? errorReason,
  }) {
    final loc = AppLocalizations.of(context)!;
    if (_errorDialogVisible) return;
    _errorDialogVisible = true;
    final description = errorReason != null
        ? '${loc.err_failedToRetrieveFileInfo_description}\n\nReason: $errorReason'
        : loc.err_failedToRetrieveFileInfo_description;
    showDialog(
      context: context,
      builder: (_) => ErrorDialog(
        textHeight: 0,
        height: errorReason != null ? 240 : 200,
        width: 380,
        title: loc.err_failedToRetrieveFileInfo_title,
        description: description,
        descriptionHint: loc.err_failedToRetrieveFileInfo_descriptionHint,
      ),
    ).then(
      (_) {
        _errorDialogVisible = false;
      },
    );
  }

  static onFileInfoRetrievalError(context) {
    safePop(context);
    showFileInfoErrorDialog(context);
  }

  static List<String> extractUrls(String input) {
    final urlPattern = RegExp(
      r'(https?://[^\s]+)',
      caseSensitive: false,
    );
    final lines = input.split('\n');
    final urls = <String>[];
    for (var line in lines) {
      final match = urlPattern.firstMatch(line);
      if (match != null) {
        urls.add(match.group(0)!);
      }
    }
    return urls;
  }

  static void handleM3u8Addition(
    M3U8 m3u8,
    BuildContext context,
    List<Map<String, String>> subtitles,
  ) async {
    if (m3u8.encryptionDetails.encryptionMethod ==
        M3U8EncryptionMethod.sampleAes) {
      showDialog(
        context: context,
        builder: (context) => ErrorDialog(
          height: 100,
          width: 380,
          title: "Unsupported Encryption",
          description: "SAMPLE-AES encryption is not supported!",
        ),
      );
      return;
    }
    final extension = m3u8.isFragmentedMp4 ? ".mp4" : ".ts";
    final dotIndex = m3u8.fileName.lastIndexOf(".");
    final fileName =
        (dotIndex == -1 ? m3u8.fileName : m3u8.fileName.substring(0, dotIndex)) +
            extension;
    final downloadItem = DownloadItem(
      uid: const Uuid().v4(),
      fileName: fileName,
      downloadUrl: m3u8.url,
      startDate: DateTime.now(),
      progress: 0,
      contentLength: -1,
      filePath: FileUtil.getFilePath(
        fileName,
        useTypeBasedSubDirs: SettingsCache.automaticFileSavePathCategorization,
      ),
      downloadType: DownloadType.M3U8.name,
      fileType: DLFileType.video.name,
      supportsPause: true,
      extraInfo: {
        "duration": m3u8.totalDuration,
        "m3u8Content": m3u8.stringContent,
        "refererHeader": m3u8.refererHeader,
      },
      subtitles: _removeDuplicateSubtitles(subtitles),
    );
    showDialog(
      context: context,
      builder: (context) => DownloadInfoDialog(
        downloadItem,
        isM3u8: true,
        newDownload: true,
      ),
      barrierDismissible: false,
    );
    if (subtitles.isNotEmpty &&
        !(await FFmpeg.isInstalled()) &&
        !FFmpeg.ignoreWarning) {
      showDialog(
        context: context,
        barrierDismissible: false,
        builder: (context) => FFmpegNotFoundDialog(),
      );
    }
  }

  static List<Map<String, String>> _removeDuplicateSubtitles(
      List<Map<String, String>> input) {
    final seenUrls = <String>{};
    final result = <Map<String, String>>[];

    for (final item in input) {
      final url = item['url'];
      if (url != null && seenUrls.add(url)) {
        result.add(item);
      }
    }

    return result;
  }

  static void addDownload(
    DownloadItem item,
    FileInfo fileInfo,
    BuildContext context,
    bool additionalPop,
  ) {
    item
      ..supportsPause = fileInfo.supportsPause
      ..contentLength = fileInfo.contentLength
      ..fileName = fileInfo.fileName
      ..fileType = FileUtil.detectFileType(fileInfo.fileName).name;
    final dlDuplication = checkDownloadDuplication(item.fileName);
    if (dlDuplication) {
      final behaviour = SettingsCache.fileDuplicationBehaviour;
      switch (behaviour) {
        case FileDuplicationBehaviour.ask:
          showAskDuplicationActionDialog(
              context, item, additionalPop, fileInfo);
          break;
        case FileDuplicationBehaviour.skip:
          _skipDownload(context, additionalPop);
          break;
        case FileDuplicationBehaviour.add:
          showDownloadInfoDialog(context, item, additionalPop);
          break;
        case FileDuplicationBehaviour.updateUrl:
          _onUpdateUrlPressed(false, context, fileInfo,
              showUpdatedSnackbar: true);
          break;
      }
    } else {
      showDownloadInfoDialog(context, item, additionalPop);
    }
  }

  static void _skipDownload(BuildContext context, bool additionalPop) {
    if (additionalPop) {
      safePop(context);
    }
    _showSnackBar(context, "Download already exists!");
  }

  static void handleUpdateDownloadUrl(
    FileInfo fileInfo,
    BuildContext context,
    int downloadId, {
    Map<String, String>? requestHeaders,
  }) {
    final dl = HiveUtil.instance.downloadItemsBox.get(downloadId)!;
    if (dl.contentLength != fileInfo.contentLength) {
      showDialog(
        context: context,
        builder: (context) => ErrorDialog(
          width: 450,
          height: 100,
          title: AppLocalizations.of(context)!.urlUpdateError_title,
          description: AppLocalizations.of(context)!.urlUpdateError_description,
        ),
      );
    } else {
      updateUrl(
        context,
        fileInfo.url,
        dl,
        downloadId,
        requestHeaders: requestHeaders,
      );
      BrowserExtensionServer.awaitingUpdateUrlItem = null;
    }
  }

  static void updateUrl(
    BuildContext context,
    String url,
    DownloadItem dl,
    int downloadId, {
    Map<String, String>? requestHeaders,
  }) {
    final downloadProgress =
        Provider.of<DownloadRequestProvider>(context, listen: false)
            .downloads[downloadId];
    downloadProgress?.downloadItem.downloadUrl = url;
    if (requestHeaders != null) {
      downloadProgress?.downloadItem.requestHeaders = requestHeaders;
      dl.requestHeaders = requestHeaders;
    }
    dl.downloadUrl = url;
    HiveUtil.instance.downloadItemsBox.put(dl.key, dl);
    safePop(context);
    showDialog(
      context: context,
      builder: (context) => InfoDialog(
        titleText: AppLocalizations.of(context)!.urlUpdateSuccess,
        titleIcon: Icon(Icons.done),
        titleIconBackgroundColor: Colors.lightGreen,
      ),
    );
  }

  static Future<ReceivePort> _spawnFileInfoRetrieverIsolate(
    DownloadItem item,
  ) async {
    final ReceivePort receivePort = ReceivePort();
    fileInfoExtractorIsolate =
        await Isolate.spawn<IsolateArgsPair<DownloadItem, HttpClientSettings>>(
      requestFileInfoIsolate,
      IsolateArgsPair(receivePort.sendPort, item, SettingsCache.clientSettings),
      paused: true,
    );
    fileInfoExtractorIsolate?.addErrorListener(receivePort.sendPort);
    fileInfoExtractorIsolate
        ?.resume(fileInfoExtractorIsolate!.pauseCapability!);
    return receivePort;
  }

  static Future<ReceivePort> _spawnBatchFileInfoRetrieverIsolate(
    List<DownloadItem> items,
  ) async {
    final ReceivePort receivePort = ReceivePort();
    fileInfoExtractorIsolate = await Isolate.spawn<
        IsolateArgsPair<List<DownloadItem>, HttpClientSettings>>(
      requestFileInfoBatchIsolate,
      IsolateArgsPair(
          receivePort.sendPort, items, SettingsCache.clientSettings),
      paused: true,
    );
    fileInfoExtractorIsolate?.addErrorListener(receivePort.sendPort);
    fileInfoExtractorIsolate
        ?.resume(fileInfoExtractorIsolate!.pauseCapability!);
    return receivePort;
  }

  static void _cancelRequest(BuildContext? context) {
    fileInfoExtractorIsolate?.kill();
    if (context != null) {
      context.loaderOverlay.hide();
    }
  }

  static void showAskDuplicationActionDialog(BuildContext context,
      DownloadItem item, bool additionalPop, FileInfo fileInfo) {
    showDialog(
      context: context,
      builder: (context) => AskDuplicationAction(
        fileDuplication: false,
        onCreateNewPressed: () {
          safePop(context);
          showDownloadInfoDialog(context, item, additionalPop);
        },
        onSkipPressed: () => _onSkipPressed(context, additionalPop),
        onUpdateUrlPressed: () => _onUpdateUrlPressed(true, context, fileInfo),
      ),
      barrierDismissible: true,
    );
  }

  static void _onUpdateUrlPressed(bool pop, context, FileInfo fileInfo,
      {bool showUpdatedSnackbar = false}) async {
    if (pop) {
      safePop(context);
    }
    final downloadItem_boxValue = HiveUtil.instance.downloadItemsBox.values
        .where((item) =>
            item.fileName == fileInfo.fileName &&
            item.contentLength == fileInfo.contentLength &&
            item.status != DownloadStatus.assembleComplete)
        .first;
    downloadItem_boxValue.downloadUrl = fileInfo.url;
    await downloadItem_boxValue.save();
    if (!showUpdatedSnackbar) return;
    _showSnackBar(context, "Updated Download URL");
  }

  static void _showSnackBar(BuildContext context, String message) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      showCloseIcon: true,
      closeIconColor: Colors.white,
      content: Text(
        message,
        textAlign: TextAlign.center,
      ),
    ));
  }

  static void _onSkipPressed(BuildContext context, bool additionalPop) {
    safePop(context);
    if (additionalPop) {
      safePop(context);
    }
  }

  static void showDownloadInfoDialog(
      BuildContext context, DownloadItem item, bool additionalPop) {
    if (additionalPop) {
      safePop(context);
    }
    final rule = SettingsCache.fileSavePathRules.firstOrNullWhere(
      (rule) => rule.isSatisfiedByDownloadItem(item),
    );
    item.filePath = rule == null
        ? FileUtil.getFilePath(
            item.fileName,
            useTypeBasedSubDirs:
                SettingsCache.automaticFileSavePathCategorization,
          )
        : FileUtil.getFilePath(
            item.fileName,
            baseSaveDir: Directory(rule.savePath),
            useTypeBasedSubDirs: false,
          );
    switch (SettingsCache.automaticDownloadCaptureBehaviour) {
      case AutomaticDownloadCaptureBehaviour.askForConfirmation:
        showDialog(
          context: context,
          builder: (_) => DownloadInfoDialog(item, newDownload: true),
          barrierDismissible: false,
        );
        break;
      case AutomaticDownloadCaptureBehaviour.addDownloadItem:
        _addDownloadItemAutomatically(context, item);
        break;
      case AutomaticDownloadCaptureBehaviour.startDownload:
        _startDownloadAutomatically(context, item);
        break;
    }
  }

  static void _addDownloadItemAutomatically(
    BuildContext context,
    DownloadItem item,
  ) async {
    item.fileName = path.basename(item.filePath);
    await HiveUtil.instance.addDownloadItem(item);
    if (!context.mounted) return;
    Provider.of<DownloadRequestProvider>(context, listen: false).insertRows(
      [DownloadProgressMessage(downloadItem: buildFromDownloadItem(item))],
    );
  }

  static void _startDownloadAutomatically(
    BuildContext context,
    DownloadItem item,
  ) async {
    item.fileName = path.basename(item.filePath);
    await HiveUtil.instance.addDownloadItem(item);
    if (!context.mounted) return;
    final provider =
        Provider.of<DownloadRequestProvider>(context, listen: false);
    provider.addRequest(item);
    if (SettingsCache.openDownloadProgressWindow) {
      showDialog(
        context: context,
        builder: (_) => DownloadProgressDialog(item.key),
        barrierDismissible: false,
      );
    }
    provider.startDownload(item.key);
  }

  static Future<FileInfo> retrieveFileInfo(ReceivePort receivePort) async {
    final Completer<FileInfo> completer = Completer();
    receivePort.listen((message) {
      if (message is FileInfo) {
        completer.complete(message);
      } else {
        completer.completeError(message);
      }
    });
    return completer.future;
  }

  static Future<List<FileInfo>> retrieveFileInfoBatch(
    ReceivePort receivePort,
  ) async {
    final Completer<List<FileInfo>> completer = Completer();
    receivePort.listen((message) {
      if (message is List<FileInfo>) {
        completer.complete(message);
      } else {
        completer.completeError(message);
      }
    });
    return completer.future;
  }

  static bool checkDownloadDuplication(String fileName) {
    return HiveUtil.instance.downloadItemsBox.values
        .where((dl) => dl.fileName == fileName)
        .isNotEmpty;
  }
}

Future<void> requestFileInfoIsolate(IsolateArgsPair args) async {
  final result = await requestFileInfo(args.firstObject, args.secondObject);
  args.sendPort.send(result);
}

Future<void> requestFileInfoBatchIsolate(IsolateArgsPair args) async {
  final result =
      await requestFileInfoBatch(args.firstObject, args.secondObject);
  args.sendPort.send(result);
}

Future<void> _fetchUrlsIsolate(SendPort initialSendPort) async {
  final port = ReceivePort();
  initialSendPort.send(port.sendPort);
  HttpClientSettings? clientSettings;
  await for (final message in port) {
    if (message is HttpClientSettings?) {
      clientSettings = message;
      continue;
    }
    if (message is List<Map<String, String>>) {
      List<Pair<String, String>> results = [];
      for (final urlMap in message) {
        try {
          final client = await HttpClientBuilder.buildClient(clientSettings);
          final response = await client.get(
            Uri.parse(urlMap['url']!),
            headers: {'referer': urlMap['referer'] ?? ''}
              ..addAll(userAgentHeader),
          );
          if (response.statusCode == 200) {
            results.add(Pair(urlMap['url']!, response.body));
          }
        } catch (e) {
          print(e);
        }
      }
      initialSendPort.send(results);
      break;
    }
  }
}

Future<List<Pair<String, String>>> fetchSubtitlesIsolate(
  List<Map<String, String>> urls,
  HttpClientSettings? clientSettings,
) async {
  final receivePort = ReceivePort();
  await Isolate.spawn(_fetchUrlsIsolate, receivePort.sendPort);
  final completer = Completer<List<Pair<String, String>>>();
  late SendPort isolateSendPort;
  receivePort.listen((message) {
    if (message is SendPort) {
      isolateSendPort = message;
      isolateSendPort.send(clientSettings);
      isolateSendPort.send(urls);
    } else if (message is List<Pair<String, String>>) {
      completer.complete(message);
      receivePort.close();
    }
  });
  return completer.future;
}
