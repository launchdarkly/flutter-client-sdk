import 'dart:async';
import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:launchdarkly_common_client/src/data_sources/data_source.dart';
import 'package:launchdarkly_common_client/src/data_sources/fdv2/entry_factories.dart';
import 'package:launchdarkly_common_client/src/data_sources/fdv2/flag_eval_mapper.dart';
import 'package:launchdarkly_common_client/src/data_sources/fdv2/orchestrator.dart';
import 'package:launchdarkly_common_client/src/data_sources/fdv2/payload.dart';
import 'package:launchdarkly_common_client/src/data_sources/fdv2/protocol_handler.dart';
import 'package:launchdarkly_common_client/src/data_sources/fdv2/protocol_types.dart';
import 'package:launchdarkly_common_client/src/data_sources/fdv2/selector.dart';
import 'package:launchdarkly_common_client/src/data_sources/fdv2/source.dart';
import 'package:launchdarkly_common_client/src/data_sources/fdv2/source_manager.dart';
import 'package:launchdarkly_common_client/src/data_sources/fdv2/source_result.dart';
import 'package:launchdarkly_dart_common/launchdarkly_dart_common.dart';
import 'package:test/test.dart';

final class FakeInitializer implements Initializer {
  final FDv2SourceResult result;
  bool closed = false;
  int runCount = 0;

  FakeInitializer(this.result);

  @override
  Future<FDv2SourceResult> run() async {
    runCount += 1;
    return result;
  }

  @override
  void close() {
    closed = true;
  }
}

final class FakeSynchronizer implements Synchronizer {
  final StreamController<FDv2SourceResult> controller =
      StreamController<FDv2SourceResult>();
  bool closed = false;

  @override
  Stream<FDv2SourceResult> get results => controller.stream;

  @override
  void close() {
    closed = true;
    if (!controller.isClosed) {
      controller.close();
    }
  }
}

InitializerFactory initializerFactory(FDv2SourceResult result,
    {bool isCache = false, List<FakeInitializer>? created}) {
  return InitializerFactory(
    isCache: isCache,
    create: (_) {
      final initializer = FakeInitializer(result);
      created?.add(initializer);
      return initializer;
    },
  );
}

SynchronizerSlot synchronizerSlot(List<FakeSynchronizer> created,
    {bool isFdv1Fallback = false}) {
  return SynchronizerSlot(
    isFdv1Fallback: isFdv1Fallback,
    factory: SynchronizerFactory(create: (_) {
      final synchronizer = FakeSynchronizer();
      created.add(synchronizer);
      return synchronizer;
    }),
  );
}

ChangeSetResult changeSet({
  Selector selector = Selector.empty,
  PayloadType type = PayloadType.full,
  bool fdv1Fallback = false,
  Duration? fdv1FallbackTtl,
}) {
  return ChangeSetResult(
    changeSet: ChangeSet(selector: selector, type: type, updates: const {}),
    persist: true,
    fdv1Fallback: fdv1Fallback,
    fdv1FallbackTtl: fdv1FallbackTtl,
  );
}

final class Harness {
  final List<DataSourceEvent> events = [];
  final List<Selector> selectorUpdates = [];
  Selector selector = Selector.empty;
  late final FDv2DataSourceOrchestrator orchestrator;
  late final StreamSubscription<DataSourceEvent> subscription;

  Harness({
    required List<InitializerFactory> initializerFactories,
    required List<SynchronizerSlot> synchronizerSlots,
    Duration fallbackTimeout = const Duration(seconds: 120),
    Duration recoveryTimeout = const Duration(seconds: 300),
    DateTime Function()? now,
  }) {
    orchestrator = FDv2DataSourceOrchestrator(
      initializerFactories: initializerFactories,
      synchronizerSlots: synchronizerSlots,
      selectorGetter: () => selector,
      selectorUpdater: (updated) {
        selector = updated;
        selectorUpdates.add(updated);
      },
      logger: LDLogger(level: LDLogLevel.none),
      fallbackTimeout: fallbackTimeout,
      recoveryTimeout: recoveryTimeout,
      recycleDelay: Duration.zero,
      now: now,
    );
    subscription = orchestrator.events.listen(events.add);
  }

  Future<void> pump([int times = 8]) async {
    for (var i = 0; i < times; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }
}

ChangeSetResult wireFullPayload(String key, {String state = ''}) {
  final handler = FDv2ProtocolHandler(
    objProcessors: {'flag-eval': processFlagEval},
    logger: LDLogger(level: LDLogLevel.none),
  );
  final version = state.isEmpty ? 0 : 1;
  handler.processEvent(FDv2Event(event: FDv2EventTypes.serverIntent, data: {
    'payloads': [
      {
        'id': state,
        'target': version,
        'intentCode': 'xfer-full',
        'reason': 'test'
      }
    ]
  }));
  handler.processEvent(FDv2Event(event: FDv2EventTypes.putObject, data: {
    'kind': 'flag-eval',
    'key': key,
    'version': 1,
    'object': {'value': true, 'variation': 0, 'flagVersion': 1},
  }));
  final action = handler.processEvent(FDv2Event(
      event: FDv2EventTypes.payloadTransferred,
      data: {'state': state, 'version': version}));
  return ChangeSetResult(
      changeSet: translatePayload((action as ActionPayload).payload),
      persist: true);
}

void main() {
  test('wire selectorless initializers continue and initialize at exhaustion',
      () async {
    final synchronizers = <FakeSynchronizer>[];
    final secondCreated = <FakeInitializer>[];
    final harness = Harness(initializerFactories: [
      initializerFactory(wireFullPayload('first')),
      initializerFactory(wireFullPayload('second'), created: secondCreated),
    ], synchronizerSlots: [
      synchronizerSlot(synchronizers)
    ]);

    harness.orchestrator.start();
    await harness.pump();

    expect(secondCreated.single.runCount, 1);
    final payloads = harness.events.whereType<PayloadEvent>().toList();
    expect(payloads, hasLength(2));
    expect(payloads[0].changeSet.updates, contains('first'));
    expect(payloads[1].changeSet.updates, contains('second'));
    expect(harness.events[2], isA<InitializedEvent>());
    expect(harness.events.whereType<InitializedEvent>(), hasLength(1));
    expect(harness.selector.isEmpty, isTrue);

    harness.orchestrator.stop();
  });

  test(
      'wire selectorless synchronizer full initializes and clears held selector',
      () async {
    final synchronizers = <FakeSynchronizer>[];
    final harness = Harness(
        initializerFactories: [],
        synchronizerSlots: [synchronizerSlot(synchronizers)]);
    harness.orchestrator.start();
    await harness.pump();
    expect(harness.events.whereType<InitializedEvent>(), isEmpty);

    synchronizers.single.controller.add(wireFullPayload('first'));
    await harness.pump();
    expect(harness.events.whereType<InitializedEvent>(), hasLength(1));
    expect(harness.selector.isEmpty, isTrue);

    synchronizers.single.controller
        .add(wireFullPayload('basis', state: 'initial'));
    await harness.pump();
    expect(harness.selector.state, 'initial');
    synchronizers.single.controller.add(wireFullPayload('replacement'));
    await harness.pump();
    expect(harness.selector.isEmpty, isTrue);
    expect(harness.events.whereType<PayloadEvent>().last.changeSet.updates,
        contains('replacement'));
    expect(harness.events.whereType<InitializedEvent>(), hasLength(1));

    harness.orchestrator.stop();
  });

  test('runs initializers in order until one returns data with a selector',
      () async {
    final firstCreated = <FakeInitializer>[];
    final secondCreated = <FakeInitializer>[];
    final thirdCreated = <FakeInitializer>[];
    final synchronizers = <FakeSynchronizer>[];

    final harness = Harness(initializerFactories: [
      initializerFactory(FDv2SourceResults.interrupted(message: 'down'),
          created: firstCreated),
      initializerFactory(
          changeSet(selector: const Selector(state: 'state-1', version: 1)),
          created: secondCreated),
      initializerFactory(changeSet(), created: thirdCreated),
    ], synchronizerSlots: [
      synchronizerSlot(synchronizers),
    ]);

    harness.orchestrator.start();
    await harness.pump();

    expect(firstCreated.single.runCount, 1);
    expect(secondCreated.single.runCount, 1);
    expect(thirdCreated, isEmpty,
        reason: 'a payload with a selector completes initialization');
    expect(harness.events.whereType<PayloadEvent>(), hasLength(1));
    expect(harness.selector.state, 'state-1');
    expect(synchronizers, hasLength(1),
        reason: 'the synchronizer tier starts after initialization');

    harness.orchestrator.stop();
  });

  test('skips data-less results from initializers and keeps going', () async {
    final synchronizers = <FakeSynchronizer>[];
    final harness = Harness(initializerFactories: [
      initializerFactory(changeSet(type: PayloadType.none), isCache: true),
      initializerFactory(
          changeSet(selector: const Selector(state: 'state-1', version: 1))),
    ], synchronizerSlots: [
      synchronizerSlot(synchronizers),
    ]);

    harness.orchestrator.start();
    await harness.pump();

    final payloads = harness.events.whereType<PayloadEvent>().toList();
    expect(payloads, hasLength(1),
        reason: 'the cache miss payload is not emitted');
    expect(payloads.single.changeSet.selector.state, 'state-1');

    harness.orchestrator.stop();
  });

  test(
      'cache-only data system emits an empty payload on a miss so the SDK '
      'reaches a usable state', () async {
    final harness = Harness(initializerFactories: [
      initializerFactory(changeSet(type: PayloadType.none), isCache: true),
    ], synchronizerSlots: []);

    harness.orchestrator.start();
    await harness.pump();

    final payloads = harness.events.whereType<PayloadEvent>().toList();
    expect(payloads, hasLength(1));
    expect(payloads.single.changeSet.type, PayloadType.none);

    harness.orchestrator.stop();
  });

  test('a cache hit is applied but initialization continues to network data',
      () async {
    final synchronizers = <FakeSynchronizer>[];
    final harness = Harness(initializerFactories: [
      // A cache hit: full data with no selector.
      initializerFactory(changeSet(type: PayloadType.full), isCache: true),
    ], synchronizerSlots: [
      synchronizerSlot(synchronizers),
    ]);

    harness.orchestrator.start();
    await harness.pump();

    final afterCache = harness.events.whereType<PayloadEvent>().toList();
    expect(afterCache, hasLength(1));
    expect(afterCache.single.changeSet.selector.isEmpty, isTrue,
        reason: 'cache data carries no selector');
    expect(synchronizers, hasLength(1),
        reason: 'a selector-less payload does not complete initialization, '
            'so the synchronizer tier still starts');

    synchronizers.single.controller
        .add(changeSet(selector: const Selector(state: 'state-1', version: 1)));
    await harness.pump();

    expect(harness.selector.state, 'state-1',
        reason: 'network data carries the selector forward');

    harness.orchestrator.stop();
  });

  test('a selector-less full payload clears the held selector', () async {
    final synchronizers = <FakeSynchronizer>[];
    final harness = Harness(
        initializerFactories: [],
        synchronizerSlots: [synchronizerSlot(synchronizers)]);

    harness.orchestrator.start();
    await harness.pump();

    synchronizers.single.controller
        .add(changeSet(selector: const Selector(state: 'state-1', version: 1)));
    await harness.pump();
    expect(harness.selector.state, 'state-1');

    // A full transfer with no selector (e.g. an FDv1 fallback) clears it, so
    // the next reconnect asks for a full payload rather than a stale delta.
    synchronizers.single.controller.add(changeSet(type: PayloadType.full));
    await harness.pump();
    expect(harness.selector.isEmpty, isTrue);

    harness.orchestrator.stop();
  });

  test('emits InitializedEvent when an initializer returns a selector',
      () async {
    final synchronizers = <FakeSynchronizer>[];
    final harness = Harness(initializerFactories: [
      initializerFactory(
          changeSet(selector: const Selector(state: 'state-1', version: 1))),
    ], synchronizerSlots: [
      synchronizerSlot(synchronizers),
    ]);

    harness.orchestrator.start();
    await harness.pump();

    expect(harness.events.whereType<InitializedEvent>(), hasLength(1));

    harness.orchestrator.stop();
  });

  test(
      'emits InitializedEvent on the first synchronizer change set, even '
      'a no-change one with no selector', () async {
    final synchronizers = <FakeSynchronizer>[];
    final harness = Harness(
        initializerFactories: [],
        synchronizerSlots: [synchronizerSlot(synchronizers)]);

    harness.orchestrator.start();
    await harness.pump();
    expect(harness.events.whereType<InitializedEvent>(), isEmpty,
        reason: 'no data has arrived yet');

    synchronizers.single.controller.add(changeSet(type: PayloadType.none));
    await harness.pump();
    expect(harness.events.whereType<InitializedEvent>(), hasLength(1),
        reason: 'the first synchronizer result completes initialization');

    synchronizers.single.controller
        .add(changeSet(selector: const Selector(state: 's', version: 1)));
    await harness.pump();
    expect(harness.events.whereType<InitializedEvent>(), hasLength(1),
        reason: 'it is emitted at most once');

    harness.orchestrator.stop();
  });

  test('a cache-only system emits InitializedEvent at exhaustion', () async {
    final harness = Harness(initializerFactories: [
      initializerFactory(changeSet(type: PayloadType.none), isCache: true),
    ], synchronizerSlots: []);

    harness.orchestrator.start();
    await harness.pump();

    expect(harness.events.whereType<InitializedEvent>(), hasLength(1));

    harness.orchestrator.stop();
  });

  test('synchronizer change sets are emitted and update the selector',
      () async {
    final synchronizers = <FakeSynchronizer>[];
    final harness = Harness(
      initializerFactories: [],
      synchronizerSlots: [synchronizerSlot(synchronizers)],
    );

    harness.orchestrator.start();
    await harness.pump();

    synchronizers.single.controller
        .add(changeSet(selector: const Selector(state: 'state-2', version: 2)));
    await harness.pump();

    expect(harness.events.whereType<PayloadEvent>(), hasLength(1));
    expect(harness.selector.state, 'state-2');

    harness.orchestrator.stop();
  });

  test('a payload of type none does not regress the held selector', () async {
    final synchronizers = <FakeSynchronizer>[];
    final harness = Harness(
      initializerFactories: [],
      synchronizerSlots: [synchronizerSlot(synchronizers)],
    );
    harness.selector = const Selector(state: 'held', version: 7);

    harness.orchestrator.start();
    await harness.pump();
    synchronizers.single.controller.add(changeSet(type: PayloadType.none));
    await harness.pump();

    expect(harness.selector.state, 'held');
    expect(harness.events.whereType<PayloadEvent>(), hasLength(1),
        reason: 'the up-to-date payload still flows through the pipeline');

    harness.orchestrator.stop();
  });

  test(
      'a synchronizer stuck on interrupted falls back after the timeout '
      'instead of retrying the same source forever', () async {
    final firstTier = <FakeSynchronizer>[];
    final secondTier = <FakeSynchronizer>[];
    final harness = Harness(
      initializerFactories: [],
      synchronizerSlots: [
        synchronizerSlot(firstTier),
        synchronizerSlot(secondTier),
      ],
      fallbackTimeout: const Duration(milliseconds: 50),
    );

    harness.orchestrator.start();
    await harness.pump();

    // The source reports interrupted -- the shape a payload that fails to
    // translate now takes. The run stays on this source while the
    // fallback timer counts down; it must not switch immediately.
    firstTier.single.controller
        .add(FDv2SourceResults.interrupted(message: 'invalid flag data'));
    await harness.pump();
    expect(secondTier, isEmpty,
        reason: 'fallback waits out the timeout, it does not switch at once');

    // Let the fallback timer elapse. A source that never recovers must not
    // pin the SDK to it.
    await Future<void>.delayed(const Duration(milliseconds: 120));
    await harness.pump();

    expect(secondTier, hasLength(1),
        reason: 'sustained interruption falls back to the next synchronizer');

    secondTier.single.controller
        .add(changeSet(selector: const Selector(state: 's', version: 1)));
    await harness.pump();
    expect(harness.events.whereType<PayloadEvent>(), hasLength(1));

    harness.orchestrator.stop();
  });

  test('goodbye re-establishes the same synchronizer', () async {
    final synchronizers = <FakeSynchronizer>[];
    final harness = Harness(
      initializerFactories: [],
      synchronizerSlots: [synchronizerSlot(synchronizers)],
    );

    harness.orchestrator.start();
    await harness.pump();

    synchronizers.single.controller
        .add(FDv2SourceResults.goodbyeResult(message: 'bye'));
    await harness.pump();

    expect(synchronizers, hasLength(2),
        reason: 'a fresh instance of the same slot is created');
    expect(synchronizers.first.closed, isTrue);

    harness.orchestrator.stop();
  });

  test('restart re-establishes the active synchronizer', () async {
    final synchronizers = <FakeSynchronizer>[];
    final harness = Harness(
      initializerFactories: [],
      synchronizerSlots: [synchronizerSlot(synchronizers)],
    );

    harness.orchestrator.start();
    await harness.pump();

    harness.orchestrator.restart();
    await harness.pump();

    expect(synchronizers, hasLength(2));
    expect(synchronizers.first.closed, isTrue);

    harness.orchestrator.stop();
  });

  test(
      'a change set carrying the directive is applied before the fallback '
      'tier engages', () async {
    final fdv2Tier = <FakeSynchronizer>[];
    final fdv1Tier = <FakeSynchronizer>[];
    final harness = Harness(
      initializerFactories: [],
      synchronizerSlots: [
        synchronizerSlot(fdv2Tier),
        synchronizerSlot(fdv1Tier, isFdv1Fallback: true),
      ],
    );

    harness.orchestrator.start();
    await harness.pump();

    // A successful connection delivered its basis and carried the directive
    // on the same change set.
    fdv2Tier.single.controller.add(changeSet(
        selector: const Selector(state: 'from-stream', version: 1),
        fdv1Fallback: true));
    await harness.pump();

    // The payload was applied (emitted + selector adopted) before the
    // fallback tier was engaged.
    expect(harness.events.whereType<PayloadEvent>(), hasLength(1));
    expect(harness.selector.state, 'from-stream');
    expect(fdv1Tier, hasLength(1), reason: 'the fallback tier then engages');

    harness.orchestrator.stop();
  });

  test('recovery condition returns to the primary synchronizer', () async {
    final primary = <FakeSynchronizer>[];
    final secondary = <FakeSynchronizer>[];
    final harness = Harness(
      initializerFactories: [],
      synchronizerSlots: [
        synchronizerSlot(primary),
        synchronizerSlot(secondary),
      ],
      fallbackTimeout: const Duration(milliseconds: 40),
      recoveryTimeout: const Duration(milliseconds: 40),
    );

    harness.orchestrator.start();
    await harness.pump();

    // Fall back off the primary (without blocking it) so the secondary,
    // which carries the recovery condition, runs.
    primary.single.controller
        .add(FDv2SourceResults.interrupted(message: 'down'));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await harness.pump();
    expect(secondary, hasLength(1),
        reason: 'the fallback timer moved off the primary');

    // The recovery timer on the non-primary fires and returns to the
    // primary slot, which is still available.
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await harness.pump();
    expect(primary, hasLength(2),
        reason: 'recovery re-establishes the primary synchronizer');

    harness.orchestrator.stop();
  });

  test('an initializer error suppresses the cache-only empty payload',
      () async {
    final harness = Harness(
      initializerFactories: [
        initializerFactory(
            FDv2SourceResults.interrupted(message: 'cache read failed'),
            isCache: true),
      ],
      synchronizerSlots: [],
    );

    harness.orchestrator.start();
    await harness.pump();

    expect(harness.events.whereType<PayloadEvent>(), isEmpty,
        reason: 'an errored initialization is not papered over with an empty '
            'payload, unlike a clean cache miss');
    expect(harness.events.whereType<StatusEvent>().where((e) => e.shutdown),
        hasLength(1),
        reason: 'with no data and no synchronizer tier, the system halts');

    harness.orchestrator.stop();
  });

  test('stop closes the active synchronizer and ends the loop', () async {
    final synchronizers = <FakeSynchronizer>[];
    final harness = Harness(
      initializerFactories: [],
      synchronizerSlots: [synchronizerSlot(synchronizers)],
    );

    harness.orchestrator.start();
    await harness.pump();

    harness.orchestrator.stop();
    await harness.pump();

    expect(synchronizers.single.closed, isTrue);
    expect(synchronizers, hasLength(1),
        reason: 'no replacement source is created after stop');
  });

  test('memory stays bounded while a healthy synchronizer streams results',
      () async {
    // A healthy primary that streams change sets indefinitely is the
    // steady state of a stable connection. Consumption must not attach
    // anything per-result to long-lived futures or streams: listeners
    // on a never-completing future cannot be removed, so a per-result
    // attachment grows for the synchronizer's entire tenure
    // (measured at roughly 3 KB per result before consumption became
    // subscription-driven, roughly 100 MB over this soak).
    Future<int> soak(FakeSynchronizer synchronizer, int results) async {
      const healthyResult = ChangeSetResult(
          changeSet: ChangeSet(type: PayloadType.partial, updates: {}),
          persist: true);
      final baseline = ProcessInfo.currentRss;
      for (var i = 0; i < results; i++) {
        synchronizer.controller.add(healthyResult);
        await Future<void>.delayed(Duration.zero);
      }
      return ProcessInfo.currentRss - baseline;
    }

    // Two slots so the primary carries a fallback condition; this is
    // the configuration with the most per-result machinery. The
    // orchestrator is constructed directly so the emitted payload
    // events can be discarded instead of retained.
    final synchronizers = <FakeSynchronizer>[];
    final orchestrator = FDv2DataSourceOrchestrator(
      initializerFactories: const [],
      synchronizerSlots: [
        synchronizerSlot(synchronizers),
        synchronizerSlot(synchronizers),
      ],
      selectorGetter: () => Selector.empty,
      selectorUpdater: (_) {},
      logger: LDLogger(level: LDLogLevel.none),
    );
    final subscription = orchestrator.events.listen((_) {});
    orchestrator.start();
    await Future<void>.delayed(Duration.zero);

    // Warm up allocators before measuring.
    await soak(synchronizers.single, 2000);
    final growth = await soak(synchronizers.single, 30000);

    expect(growth, lessThan(25 * 1024 * 1024),
        reason: 'memory grew ${(growth / 1024 / 1024).toStringAsFixed(1)} MB '
            'over 30000 results; per-result state is accumulating');

    orchestrator.stop();
    await subscription.cancel();
  });

  group('synchronizer parking', () {
    final terminalError = FDv2SourceResults.terminalError(message: 'denied');

    test('a terminal error starts the next synchronizer after a delay', () {
      fakeAsync((async) {
        final first = <FakeSynchronizer>[];
        final second = <FakeSynchronizer>[];
        final harness = startHarness(async, [first, second]);

        first.single.controller.add(terminalError);
        // Wait for just under the shortest failover delay.
        async.elapse(const Duration(milliseconds: 499));
        // The next synchronizer has not started yet.
        expect(second, isEmpty);
        // Wait out the longest failover delay.
        async.elapse(const Duration(milliseconds: 501));
        // The next synchronizer has started.
        expect(second, hasLength(1));

        harness.orchestrator.stop();
      });
    });

    test('a parked synchronizer starts again when its park ends', () {
      fakeAsync((async) {
        final synchronizers = <FakeSynchronizer>[];
        final harness = startHarness(async, [synchronizers]);

        synchronizers.single.controller.add(terminalError);
        // Wait for just under the shortest park delay.
        async.elapse(const Duration(milliseconds: 149999));
        // The synchronizer has not started again.
        expect(synchronizers, hasLength(1));
        // Wait out the longest park delay.
        async.elapse(const Duration(milliseconds: 150001));
        // The synchronizer has started again.
        expect(synchronizers, hasLength(2));
        // The data system did not shut down, so a pending identify waits.
        expect(harness.events.whereType<StatusEvent>().where((e) => e.shutdown),
            isEmpty);

        harness.orchestrator.stop();
      });
    });

    test('the park delay doubles with each failure, up to one hour', () {
      fakeAsync((async) {
        final synchronizers = <FakeSynchronizer>[];
        final harness = startHarness(async, [synchronizers]);

        // The longest park delay after each consecutive failure.
        for (final minutes in const [5, 10, 20, 40, 60, 60]) {
          final longest = Duration(minutes: minutes);
          final shortest = longest ~/ 2;
          final count = synchronizers.length;
          synchronizers.last.controller.add(terminalError);
          async.elapse(shortest - const Duration(milliseconds: 1));
          // The synchronizer has not started again before the shortest delay.
          expect(synchronizers, hasLength(count));
          async.elapse(longest - shortest + const Duration(milliseconds: 1));
          // The synchronizer has started again by the longest delay.
          expect(synchronizers, hasLength(count + 1));
        }

        harness.orchestrator.stop();
      });
    });

    test('meeting the reset threshold returns the park delay to its base', () {
      fakeAsync((async) {
        final synchronizers = <FakeSynchronizer>[];
        final harness = startHarness(async, [synchronizers]);

        synchronizers.last.controller.add(terminalError);
        // Wait out the first park, which is at most 5 minutes.
        async.elapse(const Duration(minutes: 5));
        synchronizers.last.controller.add(terminalError);
        // Wait out the second park, which is at most 10 minutes.
        async.elapse(const Duration(minutes: 10));
        // The third instance meets its reset threshold.
        synchronizers.last.controller
            .add(changeSet().copyWith(resetThresholdMet: true));
        synchronizers.last.controller.add(terminalError);
        // Without the reset, this park would last at least 10 minutes.
        async.elapse(const Duration(minutes: 5));

        // The park after the reset lasted at most the base delay.
        expect(synchronizers, hasLength(4));

        harness.orchestrator.stop();
      });
    });

    test('a synchronizer that shuts down by itself is parked', () {
      fakeAsync((async) {
        final synchronizers = <FakeSynchronizer>[];
        final harness = startHarness(async, [synchronizers]);

        synchronizers.single.controller
            .add(FDv2SourceResults.shutdown(message: 'gone'));
        async.flushMicrotasks();
        // The failure is reported as an error status.
        final status = harness.events.whereType<StatusEvent>().single;
        // The data system did not shut down, so a pending identify waits.
        expect(status.shutdown, isFalse);
        // Wait out the longest park delay.
        async.elapse(const Duration(minutes: 5));
        // The synchronizer has started again.
        expect(synchronizers, hasLength(2));

        harness.orchestrator.stop();
      });
    });

    test('a synchronizer whose stream ends by itself is parked', () {
      fakeAsync((async) {
        final synchronizers = <FakeSynchronizer>[];
        final harness = startHarness(async, [synchronizers]);

        unawaited(synchronizers.single.controller.close());
        // Wait for just under the shortest park delay.
        async.elapse(const Duration(milliseconds: 149999));
        // The synchronizer has not started again.
        expect(synchronizers, hasLength(1));
        // Wait out the longest park delay.
        async.elapse(const Duration(milliseconds: 150001));
        // The synchronizer has started again.
        expect(synchronizers, hasLength(2));

        harness.orchestrator.stop();
      });
    });

    test('a synchronizer that fails to build is parked', () {
      fakeAsync((async) {
        final second = <FakeSynchronizer>[];
        final harness = Harness(
          initializerFactories: [],
          synchronizerSlots: [
            SynchronizerSlot(
                factory: SynchronizerFactory(
                    create: (_) => throw StateError('cannot build'))),
            synchronizerSlot(second),
          ],
          now: () => DateTime(1).add(async.elapsed),
        );
        harness.orchestrator.start();
        async.flushMicrotasks();

        // The failure is reported as an error status.
        final status = harness.events.whereType<StatusEvent>().single;
        // The data system did not shut down, so a pending identify waits.
        expect(status.shutdown, isFalse);
        // Wait out the longest failover delay.
        async.elapse(const Duration(seconds: 1));
        // The next synchronizer has started.
        expect(second, hasLength(1));

        harness.orchestrator.stop();
      });
    });

    test('an error after a change set is reported after the change set', () {
      fakeAsync((async) {
        final synchronizers = <FakeSynchronizer>[];
        final harness = startHarness(async, [synchronizers]);

        synchronizers.single.controller.add(changeSet());
        synchronizers.single.controller.add(terminalError);
        async.flushMicrotasks();

        final payload = harness.events.indexWhere((e) => e is PayloadEvent);
        final status = harness.events.indexWhere((e) => e is StatusEvent);
        // The error follows the payload, so the payload cannot overwrite it.
        expect(status, greaterThan(payload));

        harness.orchestrator.stop();
      });
    });

    test('with every synchronizer parked, none starts until a park ends', () {
      fakeAsync((async) {
        final first = <FakeSynchronizer>[];
        final second = <FakeSynchronizer>[];
        final harness = startHarness(async, [first, second]);

        first.single.controller.add(terminalError);
        // Wait out the longest failover delay.
        async.elapse(const Duration(seconds: 1));
        second.single.controller.add(terminalError);
        // Wait for just under the shortest park delay of the first one.
        async.elapse(const Duration(milliseconds: 148999));
        // Neither synchronizer has started again.
        expect(first.length + second.length, 2);
        // Wait out the longest park delay of the second one.
        async.elapse(const Duration(milliseconds: 152001));
        // One synchronizer has started again.
        expect(first.length + second.length, 3);

        harness.orchestrator.stop();
      });
    });

    test('after a park, the synchronizer after the parked one starts', () {
      fakeAsync((async) {
        final first = <FakeSynchronizer>[];
        final second = <FakeSynchronizer>[];
        final third = <FakeSynchronizer>[];
        final harness = startHarness(async, [first, second, third]);

        first.single.controller
            .add(FDv2SourceResults.interrupted(message: 'down'));
        // Wait out the fallback timeout.
        async.elapse(const Duration(seconds: 120));
        // The fallback moved to the second synchronizer.
        expect(second, hasLength(1));
        second.single.controller.add(terminalError);
        // Wait out the longest failover delay.
        async.elapse(const Duration(seconds: 1));
        // The third synchronizer started, not the first.
        expect(third, hasLength(1));
        expect(first, hasLength(1));

        harness.orchestrator.stop();
      });
    });

    test('stopping ends the wait while every synchronizer is parked', () {
      fakeAsync((async) {
        final synchronizers = <FakeSynchronizer>[];
        final harness = startHarness(async, [synchronizers]);

        synchronizers.single.controller.add(terminalError);
        // Wait out the longest failover delay.
        async.elapse(const Duration(seconds: 1));
        harness.orchestrator.stop();
        // Wait out the longest park delay.
        async.elapse(const Duration(minutes: 5));

        // No synchronizer starts after the stop.
        expect(synchronizers, hasLength(1));
      });
    });
  });

  group('fallback and recovery', () {
    final interrupted = FDv2SourceResults.interrupted(message: 'down');
    final terminalError = FDv2SourceResults.terminalError(message: 'denied');

    test('a change set restarts the fallback timeout', () {
      fakeAsync((async) {
        final first = <FakeSynchronizer>[];
        final second = <FakeSynchronizer>[];
        final harness = startHarness(async, [first, second]);

        first.single.controller.add(interrupted);
        async.elapse(const Duration(seconds: 100));
        first.single.controller.add(changeSet());
        first.single.controller.add(interrupted);
        async.elapse(const Duration(seconds: 100));
        // The fallback timeout runs from the second interruption.
        expect(second, isEmpty);
        async.elapse(const Duration(seconds: 20));
        // The fallback timeout has passed since the second interruption.
        expect(second, hasLength(1));

        harness.orchestrator.stop();
      });
    });

    test('a repeated interruption does not extend the fallback timeout', () {
      fakeAsync((async) {
        final first = <FakeSynchronizer>[];
        final second = <FakeSynchronizer>[];
        final harness = startHarness(async, [first, second]);

        first.single.controller.add(interrupted);
        async.elapse(const Duration(seconds: 60));
        first.single.controller.add(interrupted);
        async.elapse(const Duration(seconds: 60));

        // The fallback timeout runs from the first interruption.
        expect(second, hasLength(1));

        harness.orchestrator.stop();
      });
    });

    test('the primary synchronizer does not recover', () {
      fakeAsync((async) {
        final first = <FakeSynchronizer>[];
        final second = <FakeSynchronizer>[];
        final harness = startHarness(async, [first, second]);

        first.single.controller.add(changeSet());
        // Run past the recovery timeout.
        async.elapse(const Duration(minutes: 10));

        // The first instance of the primary synchronizer is still running.
        expect(first, hasLength(1));
        expect(first.single.closed, isFalse);

        harness.orchestrator.stop();
      });
    });

    test('a fallback with nowhere to go waits for an unpark', () {
      fakeAsync((async) {
        final first = <FakeSynchronizer>[];
        final second = <FakeSynchronizer>[];
        final harness = startHarness(async, [first, second],
            recoveryTimeout: const Duration(hours: 1));

        first.single.controller.add(terminalError);
        // Wait out the longest failover delay.
        async.elapse(const Duration(seconds: 1));
        second.single.controller.add(interrupted);
        // Wait past the fallback timeout, while the first is still parked.
        async.elapse(const Duration(seconds: 148));
        // The second synchronizer keeps running.
        expect(second, hasLength(1));
        expect(second.single.closed, isFalse);
        // Wait out the longest park delay of the first synchronizer.
        async.elapse(const Duration(seconds: 151));
        // The fallback moved to the first synchronizer when its park ended.
        expect(first, hasLength(2));

        harness.orchestrator.stop();
      });
    });

    test('a change set after the fallback timeout cancels the fallback', () {
      fakeAsync((async) {
        final first = <FakeSynchronizer>[];
        final second = <FakeSynchronizer>[];
        final harness = startHarness(async, [first, second],
            recoveryTimeout: const Duration(hours: 1));

        first.single.controller.add(terminalError);
        // Wait out the longest failover delay.
        async.elapse(const Duration(seconds: 1));
        second.single.controller.add(interrupted);
        // Wait past the fallback timeout, while the first is still parked.
        async.elapse(const Duration(seconds: 148));
        second.single.controller.add(changeSet());
        // Wait out the longest park delay of the first synchronizer.
        async.elapse(const Duration(seconds: 151));

        // The healthy second synchronizer keeps running.
        expect(second.single.closed, isFalse);
        expect(first, hasLength(1));

        harness.orchestrator.stop();
      });
    });

    test('recovery waits for the preferred synchronizer to unpark', () {
      fakeAsync((async) {
        final first = <FakeSynchronizer>[];
        final second = <FakeSynchronizer>[];
        final harness = startHarness(async, [first, second],
            recoveryTimeout: const Duration(minutes: 1));

        first.single.controller.add(terminalError);
        // Wait out the longest failover delay.
        async.elapse(const Duration(seconds: 1));
        second.single.controller.add(changeSet());
        // Wait past the recovery timeout, while the first is still parked.
        async.elapse(const Duration(seconds: 148));
        // The second synchronizer keeps running.
        expect(second.single.closed, isFalse);
        expect(first, hasLength(1));
        // Wait out the longest park delay of the first synchronizer.
        async.elapse(const Duration(seconds: 151));
        // Recovery moved to the first synchronizer when its park ended.
        expect(first, hasLength(2));

        harness.orchestrator.stop();
      });
    });

    test('an unpark does not stop a healthy synchronizer', () {
      fakeAsync((async) {
        final first = <FakeSynchronizer>[];
        final second = <FakeSynchronizer>[];
        final harness = startHarness(async, [first, second],
            recoveryTimeout: const Duration(hours: 1));

        first.single.controller.add(terminalError);
        // Wait out the longest failover delay.
        async.elapse(const Duration(seconds: 1));
        second.single.controller.add(changeSet());
        // Wait out the longest park delay of the first synchronizer.
        async.elapse(const Duration(minutes: 5));

        // The second synchronizer keeps running.
        expect(second.single.closed, isFalse);
        expect(first, hasLength(1));

        harness.orchestrator.stop();
      });
    });
  });

  group('directed fallback to FDv1', () {
    const ttl = Duration(seconds: 60);
    final directive = FDv2SourceResults.interrupted(
        message: 'fall back', fdv1Fallback: true, fdv1FallbackTtl: ttl);

    test('the FDv1 fallback ends after the TTL and FDv2 starts again', () {
      fakeAsync((async) {
        final fdv2 = <FakeSynchronizer>[];
        final fdv1 = <FakeSynchronizer>[];
        final harness = startHarness(async, [fdv2], fdv1: fdv1);

        fdv2.single.controller.add(directive);
        async.flushMicrotasks();
        // The FDv1 fallback synchronizer runs in place of FDv2.
        expect(fdv1, hasLength(1));
        async.elapse(ttl - const Duration(milliseconds: 1));
        // FDv2 has not started again before the TTL ends.
        expect(fdv2, hasLength(1));
        async.elapse(const Duration(milliseconds: 1));
        // FDv2 starts again when the TTL ends, and FDv1 stops.
        expect(fdv2, hasLength(2));
        expect(fdv1.single.closed, isTrue);

        harness.orchestrator.stop();
      });
    });

    test('an invalid or missing TTL uses the default TTL', () {
      const badTtls = <Duration?>[
        null,
        Duration.zero,
        Duration(seconds: -5),
        Duration(hours: 2),
      ];
      for (final badTtl in badTtls) {
        fakeAsync((async) {
          final fdv2 = <FakeSynchronizer>[];
          final fdv1 = <FakeSynchronizer>[];
          final harness = startHarness(async, [fdv2], fdv1: fdv1);

          fdv2.single.controller.add(FDv2SourceResults.interrupted(
              message: 'fall back',
              fdv1Fallback: true,
              fdv1FallbackTtl: badTtl));
          // Wait for just under the shortest default TTL.
          async.elapse(const Duration(milliseconds: 1799999));
          // FDv2 has not started again.
          expect(fdv2, hasLength(1), reason: 'TTL $badTtl');
          // Wait out the longest default TTL.
          async.elapse(const Duration(milliseconds: 1800001));
          // FDv2 has started again.
          expect(fdv2, hasLength(2), reason: 'TTL $badTtl');

          harness.orchestrator.stop();
        });
      }
    });

    test('a directive during the FDv1 fallback replaces its TTL', () {
      fakeAsync((async) {
        final fdv2 = <FakeSynchronizer>[];
        final fdv1 = <FakeSynchronizer>[];
        final harness = startHarness(async, [fdv2], fdv1: fdv1);

        fdv2.single.controller.add(directive);
        async.elapse(const Duration(seconds: 30));
        // FDv1 sends the directive again, halfway through the TTL.
        fdv1.single.controller
            .add(changeSet(fdv1Fallback: true, fdv1FallbackTtl: ttl));
        async.elapse(const Duration(seconds: 59));
        // FDv2 has not started again before the new TTL ends.
        expect(fdv2, hasLength(1));
        // FDv1 kept running through the directive.
        expect(fdv1, hasLength(1));
        async.elapse(const Duration(seconds: 1));
        // FDv2 starts again when the new TTL ends.
        expect(fdv2, hasLength(2));

        harness.orchestrator.stop();
      });
    });

    test('a directive after the fallback ends falls back again', () {
      fakeAsync((async) {
        final fdv2 = <FakeSynchronizer>[];
        final fdv1 = <FakeSynchronizer>[];
        final harness = startHarness(async, [fdv2], fdv1: fdv1);

        fdv2.single.controller.add(directive);
        async.elapse(ttl);
        // FDv2 sends the directive again after it starts again.
        fdv2.last.controller.add(directive);
        async.flushMicrotasks();

        // The FDv1 fallback synchronizer runs again.
        expect(fdv1, hasLength(2));

        harness.orchestrator.stop();
      });
    });

    test('with no FDv1 tier, a directive stops FDv2 until the TTL ends', () {
      fakeAsync((async) {
        final fdv2 = <FakeSynchronizer>[];
        final harness = startHarness(async, [fdv2]);

        fdv2.single.controller
            .add(changeSet(fdv1Fallback: true, fdv1FallbackTtl: ttl));
        async.flushMicrotasks();
        // The change set that carried the directive was applied.
        expect(harness.events.whereType<PayloadEvent>(), hasLength(1));
        // No synchronizer runs.
        expect(fdv2.single.closed, isTrue);
        // An interrupted status follows the payload, so it is applied last.
        expect(harness.events.last,
            isA<StatusEvent>().having((e) => e.shutdown, 'shutdown', false));
        async.elapse(ttl);
        // FDv2 starts again when the TTL ends.
        expect(fdv2, hasLength(2));

        harness.orchestrator.stop();
      });
    });

    test('the fallback ends on time while FDv1 is parked', () {
      fakeAsync((async) {
        final fdv2 = <FakeSynchronizer>[];
        final fdv1 = <FakeSynchronizer>[];
        final harness = startHarness(async, [fdv2], fdv1: fdv1);

        fdv2.single.controller.add(directive);
        async.elapse(const Duration(seconds: 1));
        fdv1.single.controller
            .add(FDv2SourceResults.terminalError(message: 'denied'));
        async.elapse(const Duration(seconds: 59));

        // FDv2 starts again when the TTL ends, though FDv1 is parked.
        expect(fdv2, hasLength(2));
        expect(fdv1, hasLength(1));

        harness.orchestrator.stop();
      });
    });

    test('FDv2 still parked when the fallback ends waits for its park', () {
      fakeAsync((async) {
        final fdv2 = <FakeSynchronizer>[];
        final fdv1 = <FakeSynchronizer>[];
        final harness = startHarness(async, [fdv2], fdv1: fdv1);

        // A 401 that carries the directive also parks FDv2.
        fdv2.single.controller.add(FDv2SourceResults.terminalError(
            message: 'denied',
            statusCode: 401,
            fdv1Fallback: true,
            fdv1FallbackTtl: ttl));
        async.elapse(ttl);
        // The fallback ended, so FDv1 stopped.
        expect(fdv1.single.closed, isTrue);
        // FDv2 is still parked, so it has not started again.
        expect(fdv2, hasLength(1));
        // Wait out the longest park delay.
        async.elapse(const Duration(minutes: 5) - ttl);
        // FDv2 starts again when its park ends.
        expect(fdv2, hasLength(2));

        harness.orchestrator.stop();
      });
    });

    test('a goodbye with a directive does not park FDv2', () {
      fakeAsync((async) {
        final fdv2 = <FakeSynchronizer>[];
        final fdv1 = <FakeSynchronizer>[];
        final harness = startHarness(async, [fdv2], fdv1: fdv1);

        fdv2.single.controller.add(FDv2SourceResults.goodbyeResult(
            message: 'fall back', fdv1Fallback: true, fdv1FallbackTtl: ttl));
        async.elapse(ttl);

        // FDv2 starts again as soon as the TTL ends.
        expect(fdv2, hasLength(2));

        harness.orchestrator.stop();
      });
    });

    test('the FDv1 synchronizer starts again when its park ends', () {
      fakeAsync((async) {
        final fdv2 = <FakeSynchronizer>[];
        final fdv1 = <FakeSynchronizer>[];
        final harness = startHarness(async, [fdv2], fdv1: fdv1);

        // With no TTL, the fallback lasts at least 30 minutes.
        fdv2.single.controller.add(FDv2SourceResults.interrupted(
            message: 'fall back', fdv1Fallback: true));
        async.flushMicrotasks();
        fdv1.single.controller
            .add(FDv2SourceResults.terminalError(message: 'denied'));
        // Wait out the longest park delay.
        async.elapse(const Duration(minutes: 5));

        // FDv1 starts again, and FDv2 stays stopped.
        expect(fdv1, hasLength(2));
        expect(fdv2, hasLength(1));

        harness.orchestrator.stop();
      });
    });

    test('an initializer directive with a selector signals ready', () {
      fakeAsync((async) {
        final fdv2 = <FakeSynchronizer>[];
        final fdv1 = <FakeSynchronizer>[];
        final harness = startHarness(async, [fdv2],
            fdv1: fdv1,
            initializers: [
              initializerFactory(changeSet(
                  selector: const Selector(state: 's', version: 1),
                  fdv1Fallback: true)),
            ]);

        // The payload was applied and signaled ready.
        expect(harness.events.whereType<PayloadEvent>(), hasLength(1));
        expect(harness.events.whereType<InitializedEvent>(), hasLength(1));
        // The FDv1 fallback synchronizer runs in place of FDv2.
        expect(fdv1, hasLength(1));
        expect(fdv2, isEmpty);

        harness.orchestrator.stop();
      });
    });

    test('an initializer directive with no selector waits for FDv1 data', () {
      fakeAsync((async) {
        final fdv2 = <FakeSynchronizer>[];
        final fdv1 = <FakeSynchronizer>[];
        final harness = startHarness(async, [fdv2],
            fdv1: fdv1,
            initializers: [
              initializerFactory(changeSet(fdv1Fallback: true)),
            ]);

        // The payload has no selector, so it does not signal ready.
        expect(harness.events.whereType<PayloadEvent>(), hasLength(1));
        expect(harness.events.whereType<InitializedEvent>(), isEmpty);
        fdv1.single.controller.add(changeSet());
        async.flushMicrotasks();
        // The first FDv1 change set signals ready.
        expect(harness.events.whereType<InitializedEvent>(), hasLength(1));

        harness.orchestrator.stop();
      });
    });

    test('with no FDv1 tier, an initializer directive delays FDv2', () {
      fakeAsync((async) {
        final fdv2 = <FakeSynchronizer>[];
        final harness = startHarness(async, [
          fdv2
        ], initializers: [
          initializerFactory(changeSet(
              selector: const Selector(state: 's', version: 1),
              fdv1Fallback: true,
              fdv1FallbackTtl: ttl)),
        ]);

        // No synchronizer runs during the fallback.
        expect(fdv2, isEmpty);
        async.elapse(ttl);
        // FDv2 starts when the TTL ends.
        expect(fdv2, hasLength(1));

        harness.orchestrator.stop();
      });
    });

    test(
        'with no FDv2 synchronizer, an initializer payload directive is '
        'ignored', () {
      fakeAsync((async) {
        final fdv1 = <FakeSynchronizer>[];
        final harness = startHarness(async, [],
            fdv1: fdv1,
            initializers: [
              initializerFactory(changeSet(
                  selector: const Selector(state: 's', version: 1),
                  fdv1Fallback: true,
                  fdv1FallbackTtl: ttl)),
            ]);
        // Run well past the end of any fallback.
        async.elapse(const Duration(hours: 2));

        // The payload was applied and signaled ready.
        expect(harness.events.whereType<PayloadEvent>(), hasLength(1));
        expect(harness.events.whereType<InitializedEvent>(), hasLength(1));
        // The FDv1 fallback synchronizer never starts.
        expect(fdv1, isEmpty);
        // No status reports the data source as interrupted or shut down.
        expect(harness.events.whereType<StatusEvent>(), isEmpty);

        harness.orchestrator.stop();
      });
    });

    test(
        'with no FDv2 synchronizer, an initializer error directive is '
        'ignored', () {
      fakeAsync((async) {
        final fdv1 = <FakeSynchronizer>[];
        final harness = startHarness(async, [],
            fdv1: fdv1,
            initializers: [
              initializerFactory(FDv2SourceResults.interrupted(
                  message: 'server error',
                  statusCode: 500,
                  fdv1Fallback: true,
                  fdv1FallbackTtl: ttl)),
              initializerFactory(
                  changeSet(selector: const Selector(state: 's', version: 1))),
            ]);
        async.elapse(const Duration(hours: 2));

        // The error is reported, and the next initializer runs.
        expect(
            harness.events.first,
            isA<StatusEvent>()
                .having((e) => e.statusCode, 'statusCode', 500)
                .having((e) => e.shutdown, 'shutdown', false));
        expect(harness.events.whereType<PayloadEvent>(), hasLength(1));
        expect(harness.events.whereType<InitializedEvent>(), hasLength(1));
        // The FDv1 fallback synchronizer never starts.
        expect(fdv1, isEmpty);

        harness.orchestrator.stop();
      });
    });
  });
}

/// Starts an orchestrator on the fake clock of [async], with one slot for
/// each list of created synchronizers, and an FDv1 fallback slot for [fdv1].
Harness startHarness(FakeAsync async, List<List<FakeSynchronizer>> slots,
    {List<FakeSynchronizer>? fdv1,
    List<InitializerFactory> initializers = const [],
    Duration recoveryTimeout = const Duration(seconds: 300)}) {
  final harness = Harness(
    initializerFactories: initializers,
    synchronizerSlots: [
      for (final created in slots) synchronizerSlot(created),
      if (fdv1 != null) synchronizerSlot(fdv1, isFdv1Fallback: true),
    ],
    recoveryTimeout: recoveryTimeout,
    now: () => DateTime(1).add(async.elapsed),
  );
  harness.orchestrator.start();
  async.flushMicrotasks();
  return harness;
}
