import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tts_flow_flutter_example/reader/mimo_reader_engine.dart';

void main() {
  test(
    'prepare sends no HTTP bytes, hands off the connection only once',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final peers = <Socket>[];
      final closed = Completer<void>();
      final released = Completer<void>();
      final received = <int>[];
      server.listen((peer) {
        peers.add(peer);
        peer.listen(
          received.addAll,
          onDone: () {
            if (!closed.isCompleted) {
              closed.complete();
            } else {
              released.complete();
            }
          },
        );
      });
      addTearDown(() async {
        for (final socket in peers) {
          socket.destroy();
        }
        await server.close();
      });
      final target = Uri.parse('https://localhost:${server.port}/speech');
      var count = 0;
      final pool = ReaderConnections(
        target,
        dial: (host, port) {
          count++;
          return Socket.startConnect(InternetAddress.loopbackIPv4, port);
        },
      );
      pool.prepare();
      pool.prepare();
      expect(count, 1);
      final task = await pool.open(target, null, null);
      final socket = await task.socket;
      expect(count, 1);
      pool.discard();
      socket.add([42]);
      await socket.flush();
      await socket.close();
      await closed.future.timeout(const Duration(seconds: 2));
      expect(received, [42]);
      socket.destroy();
      final ready = Completer<void>();
      pool.onStage = (stage) {
        if (stage == 'connected') ready.complete();
      };
      pool.prepare();
      await ready.future.timeout(const Duration(seconds: 2));
      expect(count, 2);
      pool.discard();
      await released.future.timeout(const Duration(seconds: 2));
      expect(received, [42]);
    },
  );

  testWidgets('expiry cancels an unfinished dial and never hands it off', (
    tester,
  ) async {
    final target = Uri.parse('https://localhost/speech');
    final pending = Completer<Socket>();
    var canceled = 0;
    var attempts = 0;
    final pool = ReaderConnections(
      target,
      dial: (_, _) async {
        if (++attempts > 1) throw const SocketException('fresh attempt');
        return ConnectionTask.fromSocket(pending.future, () {
          canceled++;
          pending.completeError(const SocketException('expired'));
        });
      },
    );
    pool.prepare();
    await tester.pump(const Duration(seconds: 5));
    expect(canceled, 1);
    await expectLater(
      pool.open(target, null, null),
      throwsA(isA<SocketException>()),
    );
    expect(attempts, 2);
  });

  test('failed prepare does not poison the following request', () async {
    final target = Uri.parse('https://localhost/speech');
    var attempts = 0;
    final pool = ReaderConnections(
      target,
      dial: (_, _) async {
        attempts++;
        throw const SocketException('unavailable');
      },
    );
    pool.prepare();
    await Future<void>.delayed(Duration.zero);
    await expectLater(
      pool.open(target, null, null),
      throwsA(isA<SocketException>()),
    );
    expect(attempts, 2);
  });
}
