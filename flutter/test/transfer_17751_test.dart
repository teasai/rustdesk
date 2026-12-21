import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/models/file_model.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:uuid/uuid.dart';

class Session extends Fake implements FFI {
  @override
  final id = '127.0.0.1:21118';
  @override
  final sessionId = Uuid().v4obj();
  @override
  late final ffiModel = FfiModel(WeakReference(this));
}

Future<void> waitFor(bool Function() ready, String detail) async {
  for (var i = 0; i < 300; i++) {
    if (ready()) return;
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  fail('Timed out waiting for $detail');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('direct folder transfer with the 1.5.5 Linux peer', () async {
    final env = Platform.environment;
    final before = env['TRANSFER_BUILD'] == 'before';
    final password = env['TRANSFER_PASSWORD']!;
    platformFFI.setBindingForTesting(
        RustdeskImpl(DynamicLibrary.open(env['TRANSFER_LIB']!)));
    await bind.mainInit(appDir: '', customClientConfig: '');
    final session = Session();
    final model = FileModel(WeakReference(session));
    final jobs = model.jobController;
    final sid = session.sessionId;
    final connected = Completer<void>();
    final tmp = await Directory.systemTemp.createTemp('folder-copy-');
    final names = [
      'README.md',
      'src/main.rs',
      'src/.keep',
      '.env',
      '.gitignore',
      '.git/HEAD',
      '.git/config',
      '.vscode/settings.json'
    ];
    final origin = '${tmp.path}/source';
    for (final name in names) {
      final file = File('$origin/proj/$name');
      file.createSync(recursive: true);
      file.writeAsStringSync('synthetic file $name');
    }
    Directory('$origin/proj/.empty').createSync();
    Directory('$origin/proj/src/.nested/empty').createSync(recursive: true);
    Directory('$origin/proj/ordinary-empty').createSync();
    Directory('$origin/proj/link-only').createSync();
    Link('$origin/proj/link-only/.readme').createSync('../README.md');
    expect(
        bind.sessionAddSync(
            sessionId: sid,
            id: session.id,
            isFileTransfer: true,
            isViewCamera: false,
            isPortForward: false,
            isRdp: false,
            isTerminal: false,
            switchUuid: '',
            forceRelay: false,
            password: password,
            isSharedPassword: false,
            loginMethod: ''),
        isEmpty);
    final events =
        bind.sessionStart(sessionId: sid, id: session.id).listen((msg) {
      if (msg is! EventToUI_Event || msg.field0 == 'close') return;
      final e = jsonDecode(msg.field0) as Map<String, dynamic>;
      switch (e['name']) {
        case 'peer_info':
          session.ffiModel.pi.version = e['version'];
          if (!connected.isCompleted) connected.complete();
          break;
        case 'file_dir':
          model.receiveFileDir(e);
          break;
        case 'empty_dirs':
          model.receiveEmptyDirs(e);
          break;
        case 'update_folder_files':
          jobs.updateFolderFiles(e);
          break;
        case 'job_error':
          model.handleJobError(e);
          fail('Transfer error ${e["err"]}');
        case 'job_done':
          unawaited(jobs.jobDone(e));
          break;
        case 'msgbox':
          final detail = '${e["title"]} ${e["text"]}'
              .replaceAll(RegExp(r'[0-9]{4,}'), '...');
          print('Peer status ${e["type"]} $detail');
          if (e['type'] == 'error' && !connected.isCompleted) {
            connected.completeError(StateError(detail));
          }
          if (e['type'] == 'input-password') {
            unawaited(bind.sessionLogin(
                sessionId: sid,
                osUsername: '',
                osPassword: '',
                password: password,
                remember: false));
          }
          break;
      }
    });
    try {
      await connected.future.timeout(const Duration(seconds: 20));
      expect(session.ffiModel.pi.version, startsWith('1.5.5'));
      print('Connected to Linux ${session.ffiModel.pi.version}');
      final from = model.remoteController;
      final to = model.localController;
      const direction = 'Download';
      for (final showSource in [false, true]) {
        for (final showTarget in [false, true]) {
          final dest = '${tmp.path}/$direction-$showSource-$showTarget';
          Directory(dest).createSync();
          from.options.value.showHidden = showSource;
          to.options.value.showHidden = showTarget;
          expect(await from.openDirectory('$origin/proj'), isTrue);
          expect(from.directory.value.entries.any((f) => f.name == '.env'),
              showSource);
          expect(await from.openDirectory(origin), isTrue);
          expect(await to.openDirectory(dest), isTrue);
          from.selectedItems.add(from.directory.value.entries
              .singleWhere((f) => f.name == 'proj'));
          await from.sendFiles(from.selectedItems, to.directoryData());
          from.selectedItems.clear();
          final job = jobs.jobTable.last;
          await waitFor(() => job.state == JobState.done, direction);
          final expected = names;
          expect(job.fileCount, expected.length);
          final out = Directory('$dest/proj');
          final actual = out
              .listSync(recursive: true)
              .whereType<File>()
              .map((f) => f.path.substring(out.path.length + 1))
              .toList();
          expect(actual, unorderedEquals(expected));
          for (final name in expected) {
            expect(File('${out.path}/$name').readAsStringSync(),
                'synthetic file $name');
          }
          for (final subdir in [
            '.empty',
            'src/.nested/empty',
            'ordinary-empty'
          ]) {
            final dir = Directory('${out.path}/$subdir');
            await waitFor(dir.existsSync, subdir);
          }
          final linkOnly = Directory('${out.path}/link-only');
          if (!before) {
            await waitFor(linkOnly.existsSync, 'link-only');
            expect(linkOnly.listSync(), isEmpty);
          } else {
            expect(linkOnly.existsSync(), isFalse);
          }
          print(
              'RESULT ${env["TRANSFER_BUILD"]} $direction source=$showSource target=$showTarget files=${actual.length}/8 empty=3/3 link-only=${linkOnly.existsSync()}');
        }
      }
    } finally {
      await bind
          .sessionClose(sessionId: sid)
          .timeout(const Duration(seconds: 8));
      unawaited(events.cancel());
      session.ffiModel.dispose();
      await tmp.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}
