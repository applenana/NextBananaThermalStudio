import 'dart:async';
import 'dart:isolate';

import 'package:banana_thermal/serial/serial_search_job.dart';
import 'package:flutter_test/flutter_test.dart';

void successfulWorker(SendPort parent) {
  parent.send({'probe': 'COM-test'});
  parent.send({'phase': 'COM-test：停止接收并释放端口'});
  parent.send({
    'done': true,
    'port': 'COM-test',
    'info': {'SerialNum': 'test'},
  });
}

void main() {
  test('worker result is returned only after explicit port release', () async {
    final phases = <String>[];
    final ports = <String>[];
    final job = SerialSearchJob(
      probeBudget: const Duration(seconds: 2),
      onProbe: ports.add,
      onLog: phases.add,
    );
    final result = await job.run((messages) async {
      await Isolate.spawn(
        successfulWorker,
        messages,
        onExit: messages,
        onError: messages,
      );
    });
    expect(result.port, 'COM-test');
    expect(result.info?['SerialNum'], 'test');
    expect(job.released, true);
    expect(ports, ['COM-test']);
    expect(phases.single, contains('释放端口'));
  });

  for (final phase in ['打开端口并启动接收', '等待设备身份应答', '停止接收并释放端口']) {
    test(
      'stalled $phase is skipped while the scan continues to another port',
      () async {
        final commands = ReceivePort();
        addTearDown(commands.close);
        final quarantined = <String>{};
        late SendPort worker;
        final job = SerialSearchJob(
          probeBudget: const Duration(milliseconds: 30),
          cancelGrace: const Duration(milliseconds: 100),
          onPortAbandoned: quarantined.add,
          onPortReleased: quarantined.remove,
        );
        final result = job.run((messages) async {
          worker = messages;
          commands.listen((command) {
            if (command is Map && command['skip'] == 1) {
              worker.send({'portAbandoned': 'COM-test'});
              worker.send({'probe': 'COM-next', 'attempt': 2});
              worker.send({
                'scanDone': true,
                'port': 'COM-next',
                'info': {'SerialNum': 'ok'},
              });
              // Simulate the original handle finally being cleaned after the
              // successful scan result has already been returned.
              worker.send({'portReleased': 'COM-test'});
              worker.send({
                'done': true,
                'port': 'COM-next',
                'info': {'SerialNum': 'ok'},
              });
            }
          });
          messages.send(commands.sendPort);
          messages.send({'probe': 'COM-test'});
          messages.send({'phase': 'COM-test：$phase'});
        });
        final found = await result.timeout(const Duration(seconds: 2));
        expect(found.port, 'COM-next');
        expect(found.info?['SerialNum'], 'ok');
        expect(quarantined, {'COM-test'});
        expect(job.released, false);
        await job.whenReleased.timeout(const Duration(seconds: 1));
        expect(job.released, true);
        expect(quarantined, isEmpty);
      },
    );
  }

  test(
    'cooperative cancellation waits for cleanup and discards found identity',
    () async {
      final commands = ReceivePort();
      addTearDown(commands.close);
      final cleanup = Completer<void>();
      final ready = Completer<void>();
      late SendPort worker;
      commands.listen((_) async {
        await cleanup.future;
        worker.send({
          'done': true,
          'port': 'COM-test',
          'info': {'SerialNum': 'late'},
        });
      });
      final job = SerialSearchJob(probeBudget: const Duration(seconds: 1));
      final result = job.run((messages) async {
        worker = messages;
        messages.send(commands.sendPort);
        ready.complete();
      });
      await ready.future;
      final cancel = job.cancel();
      expect(job.released, false);
      cleanup.complete();
      await cancel;
      expect((await result).port, isNull);
      expect(job.released, true);
    },
  );

  test('progress cannot extend total port deadline', () async {
    final job = SerialSearchJob(
      probeBudget: const Duration(milliseconds: 35),
      cancelGrace: const Duration(milliseconds: 100),
    );
    final commands = ReceivePort();
    addTearDown(commands.close);
    late SendPort worker;
    Timer? chatter;
    commands.listen((message) {
      if (message is Map && message['skip'] == 1) {
        chatter?.cancel();
        worker.send({'probe': 'COM-next', 'attempt': 2});
        worker.send({'scanDone': true});
        worker.send({'done': true});
      }
    });
    final result = job.run((messages) async {
      worker = messages;
      messages.send(commands.sendPort);
      messages.send({'probe': 'COM-test'});
      chatter = Timer.periodic(const Duration(milliseconds: 5), (_) {
        messages.send({'phase': 'still waiting'});
      });
    });
    try {
      expect((await result.timeout(const Duration(seconds: 1))).port, isNull);
      await job.whenReleased;
    } finally {
      chatter?.cancel();
    }
  });

  test('spawn failure releases job and is not retried on UI isolate', () async {
    final job = SerialSearchJob(probeBudget: const Duration(seconds: 1));
    await expectLater(
      job.run((_) async => throw StateError('spawn failed')),
      throwsStateError,
    );
    expect(job.released, true);
  });

  test(
    'cancellation before worker startup is delivered when commands arrive',
    () async {
      final commands = ReceivePort();
      addTearDown(commands.close);
      late SendPort worker;
      commands.listen((_) => worker.send({'done': true}));
      final job = SerialSearchJob(probeBudget: const Duration(seconds: 1));
      final result = job.run((messages) async {
        worker = messages;
        await Future<void>.delayed(const Duration(milliseconds: 15));
        messages.send(commands.sendPort);
      });
      await job.cancel();
      expect((await result).port, isNull);
      expect(job.released, true);
    },
  );

  test(
    'unexpected worker exit does not falsely claim native port release',
    () async {
      final job = SerialSearchJob(
        probeBudget: const Duration(seconds: 1),
        cancelGrace: const Duration(milliseconds: 10),
      );
      late SendPort worker;
      await expectLater(
        job.run((messages) async {
          worker = messages;
          messages.send(null);
        }),
        throwsStateError,
      );
      expect(job.released, false);
      worker.send({'done': true});
      await job.whenReleased;
    },
  );
}
