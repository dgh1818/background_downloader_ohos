import 'dart:convert';

import 'package:background_downloader/background_downloader.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'OHOS upload channel preserves the batch and ordered mixed-number updates',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const native = MethodChannel('com.bbflight.background_downloader');
      const background = 'com.bbflight.background_downloader.background';
      const codec = StandardMethodCodec();
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(native, (call) async {
        calls.add(call);
        return switch (call.method) {
          'enqueueAll' => [true],
          'configSkipExistingFiles' => null,
          'popResumeData' || 'popStatusUpdates' || 'popProgressUpdates' => '{}',
          _ => throw MissingPluginException(call.method),
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(native, null));

      final downloader = FileDownloader(persistentStorage: _Storage());
      await downloader.ready;
      final updates = <TaskUpdate>[];
      downloader.registerCallbacks(
        group: 'backup',
        taskStatusCallback: updates.add,
        taskProgressCallback: updates.add,
      );
      for (final (value, expected) in <(Object, int)>[
        (false, -1),
        (Config.never, -1),
        (true, 0),
        (Config.always, 0),
        (2, 2),
      ]) {
        expect(
          await downloader.configure(
            globalConfig: (Config.skipExistingFiles, value),
          ),
          [(Config.skipExistingFiles, '')],
        );
        expect(calls.removeLast().arguments, expected);
      }
      final task = UploadTask(
        url: 'https://example.invalid/api/assets',
        filename: 'video.mp4',
        fileField: 'assetData',
        group: 'backup',
        requiresWiFi: true,
        updates: Updates.statusAndProgress,
      );
      expect(await downloader.enqueueAll([task]), [true]);
      final arguments = calls.single.arguments as List<Object?>;
      final encodedTasks = jsonDecode(arguments[0] as String) as List<dynamic>;
      expect(encodedTasks.single, containsPair('requiresWiFi', true));
      expect(encodedTasks.single, containsPair('fileField', 'assetData'));
      expect(jsonDecode(arguments[1] as String), hasLength(1));

      final json = jsonEncode(task.toJson());
      Future<void> send(String method, List<Object?> args) async {
        await messenger.handlePlatformMessage(
          background,
          codec.encodeMethodCall(MethodCall(method, [json, ...args])),
          (reply) => expect(codec.decodeEnvelope(reply!), isTrue),
        );
      }

      await Future.wait([
        send('statusUpdate', [
          TaskStatus.running.index,
          null,
          null,
          null,
          null,
          null,
        ]),
        send('progressUpdate', [0.5, 4294967296.0, 2, 750.0]),
        send('statusUpdate', [
          TaskStatus.canceled.index,
          null,
          null,
          null,
          null,
          null,
        ]),
      ]);
      expect(updates, hasLength(3));
      expect((updates[0] as TaskStatusUpdate).status, TaskStatus.running);
      final progress = updates[1] as TaskProgressUpdate;
      expect(progress.progress, 0.5);
      expect(progress.expectedFileSize, 4294967296);
      expect(progress.networkSpeed, 2.0);
      expect(progress.timeRemaining, const Duration(milliseconds: 750));
      expect((updates[2] as TaskStatusUpdate).status, TaskStatus.canceled);

      await downloader.resumeFromBackground();
      expect(calls.skip(1).map((call) => call.method), [
        'popResumeData',
        'popStatusUpdates',
        'popProgressUpdates',
      ]);
    },
  );
}

class _Storage implements PersistentStorage {
  @override
  Future<void> initialize() async {}

  @override
  Future<void> removeResumeData(String? taskId) async {}

  @override
  Future<void> removePausedTask(String? taskId) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
