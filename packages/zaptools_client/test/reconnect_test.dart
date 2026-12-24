import 'dart:async';

import 'package:test/test.dart';
import 'package:zaptools_client/src/client/reconnect.dart';

void main() {
  group('ReconnectPolicy', () {
    test('delayForAttempt grows exponentially and caps at maxDelay', () {
      const policy = ReconnectPolicy(
        initialDelay: Duration(seconds: 1),
        maxDelay: Duration(seconds: 5),
        backoffFactor: 2,
      );

      expect(policy.delayForAttempt(0), const Duration(seconds: 1));
      expect(policy.delayForAttempt(1), const Duration(seconds: 2));
      expect(policy.delayForAttempt(2), const Duration(seconds: 4));
      expect(policy.delayForAttempt(3), const Duration(seconds: 5));
      expect(policy.delayForAttempt(20), const Duration(seconds: 5));
    });

    test('delayForAttempt handles negative attempts and zero delays', () {
      const policy = ReconnectPolicy(
        initialDelay: Duration(milliseconds: 250),
        maxDelay: Duration(seconds: 1),
        backoffFactor: 2,
      );

      expect(policy.delayForAttempt(-1), const Duration(milliseconds: 250));

      const zeroPolicy = ReconnectPolicy(
        initialDelay: Duration.zero,
        maxDelay: Duration(seconds: 1),
      );
      expect(zeroPolicy.delayForAttempt(2), Duration.zero);
    });
  });

  group('ReconnectRunner', () {
    test('retries failed attempts up to maxAttempts and then stops', () async {
      var calls = 0;
      final runner = ReconnectRunner(
        connect: ({Iterable<String>? protocols}) async {
          calls++;
          throw StateError('offline');
        },
      );

      runner.enable(
        policy: const ReconnectPolicy(
          initialDelay: Duration(milliseconds: 5),
          maxDelay: Duration(milliseconds: 15),
          backoffFactor: 2,
          maxAttempts: 3,
        ),
      );
      runner.sessionLost();

      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(calls, 3);

      // No more attempts after maxAttempts was reached.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(calls, 3);
    });

    test('does not schedule when disabled', () async {
      var calls = 0;
      final runner = ReconnectRunner(
        connect: ({Iterable<String>? protocols}) async {
          calls++;
        },
      );

      runner.sessionLost();
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(calls, 0);

      runner.enable(
        policy: const ReconnectPolicy(
          initialDelay: Duration(milliseconds: 10),
          maxDelay: Duration(milliseconds: 20),
        ),
      );
      runner.disable();
      runner.sessionLost();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(calls, 0);
    });

    test('cancelPending prevents a scheduled attempt', () async {
      var calls = 0;
      final runner = ReconnectRunner(
        connect: ({Iterable<String>? protocols}) async {
          calls++;
        },
      );

      runner.enable(
        policy: const ReconnectPolicy(
          initialDelay: Duration(milliseconds: 30),
        ),
      );
      runner.sessionLost();
      runner.cancelPending();
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(calls, 0);
    });

    test('tryReConnect performs a single attempt and reports the result',
        () async {
      var calls = 0;
      Iterable<String>? seenProtocols;
      var shouldFail = true;
      final runner = ReconnectRunner(
        connect: ({Iterable<String>? protocols}) async {
          calls++;
          seenProtocols = protocols;
          if (shouldFail) throw StateError('offline');
        },
      );

      runner.rememberProtocols(['chat']);
      expect(
        await runner.tryReConnect(const Duration(milliseconds: 1)),
        ReconnectOutcome.failed,
      );
      expect(calls, 1);
      expect(seenProtocols, ['chat']);

      shouldFail = false;
      expect(
        await runner.tryReConnect(
          const Duration(milliseconds: 1),
          protocols: ['other'],
        ),
        ReconnectOutcome.connected,
      );
      expect(calls, 2);
      expect(seenProtocols, ['other']);
    });

    test('tryReConnect cancels a pending automatic timer', () async {
      var calls = 0;
      final runner = ReconnectRunner(
        connect: ({Iterable<String>? protocols}) async {
          calls++;
        },
      );

      runner.enable(
        policy: const ReconnectPolicy(
          initialDelay: Duration(milliseconds: 60),
          maxDelay: Duration(milliseconds: 60),
        ),
      );
      runner.sessionLost();
      expect(
        await runner.tryReConnect(const Duration(milliseconds: 5)),
        ReconnectOutcome.connected,
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(calls, 1);
    });

    test('cancelPending invalidates an in-flight automatic attempt', () async {
      var calls = 0;
      final started = Completer<void>();
      final release = Completer<void>();
      final runner = ReconnectRunner(
        connect: ({Iterable<String>? protocols}) async {
          calls++;
          if (calls == 1) {
            started.complete();
            await release.future;
          }
        },
      );

      runner.enable(
        policy: const ReconnectPolicy(
          initialDelay: Duration(milliseconds: 5),
          maxDelay: Duration(milliseconds: 5),
        ),
      );
      runner.sessionLost();
      await started.future.timeout(const Duration(seconds: 2));
      expect(runner.isAttemptInFlight, isTrue);

      runner.cancelPending();
      release.complete();
      await Future<void>.delayed(const Duration(milliseconds: 40));

      expect(calls, 1);
      expect(runner.isAttemptInFlight, isFalse);
    });

    test('generation change prevents a failed attempt from rescheduling',
        () async {
      var calls = 0;
      final started = Completer<void>();
      final release = Completer<void>();
      final runner = ReconnectRunner(
        connect: ({Iterable<String>? protocols}) async {
          calls++;
          if (calls == 1) {
            started.complete();
            await release.future;
          }
          throw StateError('late failure');
        },
      );

      runner.enable(
        policy: const ReconnectPolicy(
          initialDelay: Duration(milliseconds: 5),
          maxDelay: Duration(milliseconds: 5),
        ),
      );
      runner.sessionLost();
      await started.future.timeout(const Duration(seconds: 2));
      runner.cancelPending();
      release.complete();
      await Future<void>.delayed(const Duration(milliseconds: 40));

      expect(calls, 1);
      expect(runner.isAttemptInFlight, isFalse);
    });

    test('tryReConnect reports cancelled when superseded by another attempt',
        () async {
      final runner = ReconnectRunner(
        connect: ({Iterable<String>? protocols}) async {},
      );
      addTearDown(runner.disable);

      final first = runner.tryReConnect(const Duration(milliseconds: 200));
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final second = runner.tryReConnect(const Duration(milliseconds: 1));

      expect(await second, ReconnectOutcome.connected);
      expect(await first, ReconnectOutcome.cancelled);
    });

    test('failed tryReConnect reschedules automatic reconnection when enabled',
        () async {
      var calls = 0;
      final runner = ReconnectRunner(
        connect: ({Iterable<String>? protocols}) async {
          calls++;
          throw StateError('offline');
        },
      );
      addTearDown(runner.disable);

      runner.enable(
        policy: const ReconnectPolicy(
          initialDelay: Duration(milliseconds: 5),
          maxDelay: Duration(milliseconds: 5),
          maxAttempts: 3,
        ),
      );

      final outcome =
          await runner.tryReConnect(const Duration(milliseconds: 1));
      expect(outcome, ReconnectOutcome.failed);
      expect(calls, 1);

      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(calls, 4);
    });

    test('sessionLost is ignored while tryReConnect waits for its delay',
        () async {
      var calls = 0;
      final runner = ReconnectRunner(
        connect: ({Iterable<String>? protocols}) async {
          calls++;
        },
      );
      addTearDown(runner.disable);

      runner.enable(
        policy: const ReconnectPolicy(
          initialDelay: Duration(milliseconds: 10),
          maxDelay: Duration(milliseconds: 10),
        ),
      );

      final manual = runner.tryReConnect(const Duration(milliseconds: 80));
      await Future<void>.delayed(const Duration(milliseconds: 5));
      runner.sessionLost();

      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(calls, 0);

      expect(await manual, ReconnectOutcome.connected);
      expect(calls, 1);

      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(calls, 1);
    });

    test('sessionLost is ignored while a manual connect is in flight',
        () async {
      var calls = 0;
      final started = Completer<void>();
      final release = Completer<void>();
      final runner = ReconnectRunner(
        connect: ({Iterable<String>? protocols}) async {
          calls++;
          if (!started.isCompleted) started.complete();
          await release.future;
        },
      );
      addTearDown(runner.disable);

      runner.enable(
        policy: const ReconnectPolicy(
          initialDelay: Duration(milliseconds: 10),
          maxDelay: Duration(milliseconds: 10),
        ),
      );

      final manual = runner.tryReConnect(const Duration(milliseconds: 1));
      await started.future.timeout(const Duration(seconds: 2));
      runner.sessionLost();
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(calls, 1);

      release.complete();
      expect(await manual, ReconnectOutcome.connected);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(calls, 1);
    });

    test('tryReConnect keeps a live session when isConnected is true',
        () async {
      var calls = 0;
      var connected = false;
      final runner = ReconnectRunner(
        connect: ({Iterable<String>? protocols}) async {
          calls++;
        },
        isConnected: () => connected,
      );
      addTearDown(runner.disable);

      final pending = runner.tryReConnect(const Duration(milliseconds: 30));
      connected = true;
      expect(await pending, ReconnectOutcome.connected);
      expect(calls, 0);

      // When the callback reports no live session, the connect callback runs.
      connected = false;
      expect(
        await runner.tryReConnect(const Duration(milliseconds: 1)),
        ReconnectOutcome.connected,
      );
      expect(calls, 1);
    });

    test(
        'failed tryReConnect after a loss during its delay retries automatically',
        () async {
      var calls = 0;
      final retried = Completer<void>();
      final runner = ReconnectRunner(
        connect: ({Iterable<String>? protocols}) async {
          calls++;
          if (calls == 1) throw StateError('manual failed');
          if (!retried.isCompleted) retried.complete();
        },
      );
      addTearDown(runner.disable);

      runner.enable(
        policy: const ReconnectPolicy(
          initialDelay: Duration(milliseconds: 10),
          maxDelay: Duration(milliseconds: 10),
        ),
      );

      final manual = runner.tryReConnect(const Duration(milliseconds: 30));
      await Future<void>.delayed(const Duration(milliseconds: 5));
      runner.sessionLost();

      expect(await manual, ReconnectOutcome.failed);
      expect(calls, 1);

      await retried.future.timeout(const Duration(seconds: 2));
      expect(calls, 2);
    });

    test('a superseded tryReConnect does not keep absorbing session losses',
        () async {
      var calls = 0;
      final runner = ReconnectRunner(
        connect: ({Iterable<String>? protocols}) async {
          calls++;
        },
      );
      addTearDown(runner.disable);

      runner.enable(
        policy: const ReconnectPolicy(
          initialDelay: Duration(milliseconds: 10),
          maxDelay: Duration(milliseconds: 10),
        ),
      );

      final slow = runner.tryReConnect(const Duration(milliseconds: 80));
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final fast = runner.tryReConnect(const Duration(milliseconds: 1));
      expect(await fast, ReconnectOutcome.connected);
      expect(calls, 1);

      // The cancelled slow attempt is still waiting its delay, but it must not
      // keep blocking automatic reconnection.
      runner.sessionLost();
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(calls, 2);

      expect(await slow, ReconnectOutcome.cancelled);
    });

    test('enable during a failing in-flight automatic attempt reschedules',
        () async {
      var calls = 0;
      final started = Completer<void>();
      final release = Completer<void>();
      final secondStarted = Completer<void>();
      final runner = ReconnectRunner(
        connect: ({Iterable<String>? protocols}) async {
          calls++;
          if (calls == 1) {
            started.complete();
            await release.future;
            throw StateError('first attempt failed');
          }
          if (!secondStarted.isCompleted) secondStarted.complete();
          throw StateError('offline');
        },
      );
      addTearDown(runner.disable);

      runner.enable(
        policy: const ReconnectPolicy(
          initialDelay: Duration(milliseconds: 60),
          maxDelay: Duration(milliseconds: 60),
        ),
      );
      runner.sessionLost();
      await started.future.timeout(const Duration(seconds: 2));
      expect(runner.isAttemptInFlight, isTrue);

      runner.enable(
        policy: const ReconnectPolicy(
          initialDelay: Duration(milliseconds: 5),
          maxDelay: Duration(milliseconds: 5),
        ),
      );
      release.complete();

      await secondStarted.future.timeout(const Duration(seconds: 2));
      expect(calls, 2);
      runner.disable();
    });

    test('enable reschedules a pending automatic timer with the new policy',
        () async {
      var calls = 0;
      final called = Completer<void>();
      final runner = ReconnectRunner(
        connect: ({Iterable<String>? protocols}) async {
          calls++;
          if (!called.isCompleted) called.complete();
        },
      );
      addTearDown(runner.disable);

      runner.enable(
        policy: const ReconnectPolicy(
          initialDelay: Duration(seconds: 5),
          maxDelay: Duration(seconds: 5),
        ),
      );
      runner.sessionLost();

      runner.enable(
        policy: const ReconnectPolicy(
          initialDelay: Duration(milliseconds: 10),
          maxDelay: Duration(milliseconds: 10),
        ),
      );

      await called.future.timeout(const Duration(milliseconds: 500));
      expect(calls, 1);
    });

    test('resumeIfEnabled reschedules after cancelling an in-flight attempt',
        () async {
      var calls = 0;
      final started = Completer<void>();
      final release = Completer<void>();
      final retried = Completer<void>();
      final runner = ReconnectRunner(
        connect: ({Iterable<String>? protocols}) async {
          calls++;
          if (calls == 1) {
            started.complete();
            await release.future;
            throw StateError('stale attempt');
          }
          if (!retried.isCompleted) retried.complete();
          throw StateError('retry failed');
        },
      );
      addTearDown(runner.disable);

      runner.enable(
        policy: const ReconnectPolicy(
          initialDelay: Duration(milliseconds: 5),
          maxDelay: Duration(milliseconds: 5),
        ),
      );
      runner.sessionLost();
      await started.future.timeout(const Duration(seconds: 2));

      runner.cancelPending();
      runner.resumeIfEnabled();
      release.complete();

      await retried.future.timeout(const Duration(seconds: 2));
      expect(calls, 2);
    });

    test('resumeIfEnabled does nothing when automatic reconnect is disabled',
        () async {
      var calls = 0;
      final runner = ReconnectRunner(
        connect: ({Iterable<String>? protocols}) async {
          calls++;
        },
      );

      runner.cancelPending();
      runner.resumeIfEnabled();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(calls, 0);
    });

    test('enable does not invalidate a manual tryReConnect waiting its delay',
        () async {
      var calls = 0;
      final runner = ReconnectRunner(
        connect: ({Iterable<String>? protocols}) async {
          calls++;
        },
      );
      addTearDown(runner.disable);

      final attempt = runner.tryReConnect(const Duration(milliseconds: 40));
      runner.enable(
        policy: const ReconnectPolicy(
          initialDelay: Duration(milliseconds: 10),
          maxDelay: Duration(milliseconds: 10),
        ),
      );

      expect(await attempt, ReconnectOutcome.connected);
      expect(calls, 1);
    });
  });
}
