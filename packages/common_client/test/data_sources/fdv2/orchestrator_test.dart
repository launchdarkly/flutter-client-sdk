import 'dart:async';
import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:launchdarkly_common_client/src/data_sources/data_source.dart';
import 'package:launchdarkly_common_client/src/data_sources/data_source_status_manager.dart';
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
}) {
  return ChangeSetResult(
    changeSet: ChangeSet(selector: selector, type: type, updates: const {}),
    persist: true,
    fdv1Fallback: fdv1Fallback,
  );
}

final class Harness {
  final List<DataSourceEvent> events = [];
  final List<Selector> selectorUpdates = [];
  final DataSourceStatusManager statusManager = DataSourceStatusManager();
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
      statusManager: statusManager,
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
      'an FDv1 fallback directive engages the fallback slot and blocks the '
      'FDv2 synchronizers', () async {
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

    expect(fdv1Tier, isEmpty, reason: 'the FDv1 slot starts blocked');

    fdv2Tier.single.controller.add(FDv2SourceResults.terminalError(
        message: 'fall back', fdv1Fallback: true));
    await harness.pump();

    expect(fdv1Tier, hasLength(1));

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

  test(
      'a directive with no fallback tier stays interrupted and retries FDv2 '
      'after the TTL', () async {
    final fdv2Tier = <FakeSynchronizer>[];
    final harness = Harness(
      initializerFactories: [],
      synchronizerSlots: [synchronizerSlot(fdv2Tier)],
    );

    harness.orchestrator.start();
    await harness.pump();

    fdv2Tier.first.controller.add(FDv2SourceResults.terminalError(
        message: 'fall back',
        fdv1Fallback: true,
        fdv1FallbackTtl: const Duration(milliseconds: 30)));
    await harness.pump();

    // No fallback tier exists, so the system is not halted; it has not yet
    // retried either (the TTL has not elapsed).
    expect(harness.events.whereType<StatusEvent>(), isEmpty,
        reason: 'the directive does not halt the data system');
    expect(fdv2Tier, hasLength(1));

    await Future<void>.delayed(const Duration(milliseconds: 60));
    await harness.pump();

    expect(fdv2Tier, hasLength(2),
        reason: 'the FDv2 synchronizer is retried once the TTL elapses');

    harness.orchestrator.stop();
  });

  test(
      'a directive with no fallback tier and no TTL does not reconnect '
      'promptly (defaults to a long retry interval)', () async {
    final fdv2Tier = <FakeSynchronizer>[];
    final harness = Harness(
      initializerFactories: [],
      synchronizerSlots: [synchronizerSlot(fdv2Tier)],
    );

    harness.orchestrator.start();
    await harness.pump();

    fdv2Tier.first.controller.add(FDv2SourceResults.terminalError(
        message: 'fall back', fdv1Fallback: true));
    await harness.pump();
    await Future<void>.delayed(const Duration(milliseconds: 80));
    await harness.pump();

    expect(harness.events.whereType<StatusEvent>(), isEmpty);
    expect(fdv2Tier, hasLength(1),
        reason: 'with no TTL the default retry interval is long, so no '
            'reconnect is observed in the test window');

    harness.orchestrator.stop();
  });

  test(
      'a directive with no fallback tier and a zero TTL pauses FDv2 with no '
      'retry', () async {
    final fdv2Tier = <FakeSynchronizer>[];
    final harness = Harness(
      initializerFactories: [],
      synchronizerSlots: [synchronizerSlot(fdv2Tier)],
    );

    harness.orchestrator.start();
    await harness.pump();

    fdv2Tier.first.controller.add(FDv2SourceResults.terminalError(
        message: 'fall back',
        fdv1Fallback: true,
        fdv1FallbackTtl: Duration.zero));
    await harness.pump();
    await Future<void>.delayed(const Duration(milliseconds: 60));
    await harness.pump();

    expect(harness.events.whereType<StatusEvent>(), isEmpty,
        reason: 'pausing is not a halt');
    expect(fdv2Tier, hasLength(1), reason: 'a zero TTL means no retry');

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
      statusManager: DataSourceStatusManager(),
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

    test(
        'a terminal error starts the next synchronizer after the failover '
        'delay', () {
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
        expect(harness.events.whereType<StatusEvent>(), isEmpty);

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
        // The failure is reported as an error.
        expect(harness.statusManager.status.lastError, isNotNull);
        // The data system did not shut down, so a pending identify waits.
        expect(harness.events.whereType<StatusEvent>(), isEmpty);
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

        // The failure is reported as an error.
        expect(harness.statusManager.status.lastError, isNotNull);
        // The data system did not shut down, so a pending identify waits.
        expect(harness.events.whereType<StatusEvent>(), isEmpty);
        // Wait out the longest failover delay.
        async.elapse(const Duration(seconds: 1));
        // The next synchronizer has started.
        expect(second, hasLength(1));

        harness.orchestrator.stop();
      });
    });

    test('while every synchronizer is parked, none starts until a park ends',
        () {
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

    test('a change set during an interruption restarts the fallback timeout',
        () {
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

    test(
        'a fallback with no other eligible synchronizer waits for one to '
        'unpark', () {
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
}

/// Starts an orchestrator on the fake clock of [async], with one slot for
/// each list of created synchronizers.
Harness startHarness(FakeAsync async, List<List<FakeSynchronizer>> slots,
    {Duration recoveryTimeout = const Duration(seconds: 300)}) {
  final harness = Harness(
    initializerFactories: [],
    synchronizerSlots: [for (final created in slots) synchronizerSlot(created)],
    recoveryTimeout: recoveryTimeout,
    now: () => DateTime(1).add(async.elapsed),
  );
  harness.orchestrator.start();
  async.flushMicrotasks();
  return harness;
}
