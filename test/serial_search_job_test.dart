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
      'stalled $phase ends UI wait but keeps ownership until late cleanup',
      () async {
        final commands = ReceivePort();
        addTearDown(commands.close);
        final cancelled = Completer<void>();
        commands.listen((_) {
          if (!cancelled.isCompleted) cancelled.complete();
        });
        late SendPort worker;
        final job = SerialSearchJob(
          probeBudget: const Duration(milliseconds: 30),
          cancelGrace: const Duration(milliseconds: 20),
        );
        final result = job.run((messages) async {
          worker = messages;
          messages.send(commands.sendPort);
          messages.send({'probe': 'COM-test'});
          messages.send({'phase': 'COM-test：$phase'});
        });
        await expectLater(
          result.timeout(const Duration(seconds: 2)),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'phase',
              contains(phase),
            ),
          ),
        );
        await cancelled.future;
        expect(job.released, false);
        await expectLater(job.cancel(), throwsStateError);
        // A driver can return after the caller timed out. Its cleanup must still
        // release the reservation; its late identity must not start a connection.
        worker.send({
          'done': true,
          'port': 'COM-test',
          'info': {'SerialNum': 'late'},
        });
        await job.whenReleased.timeout(const Duration(seconds: 1));
        expect(job.released, true);
        await job.cancel();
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
      cancelGrace: const Duration(milliseconds: 15),
    );
    late SendPort worker;
    Timer? chatter;
    final result = job.run((messages) async {
      worker = messages;
      messages.send({'probe': 'COM-test'});
      chatter = Timer.periodic(const Duration(milliseconds: 5), (_) {
        messages.send({'phase': 'still waiting'});
      });
    });
    try {
      await expectLater(
        result.timeout(const Duration(seconds: 1)),
        throwsStateError,
      );
    } finally {
      chatter?.cancel();
      worker.send({'done': true});
      await job.whenReleased;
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
