import 'dart:async';

import 'package:launchdarkly_common_client/src/data_sources/fdv2/entry_factories.dart';
import 'package:launchdarkly_common_client/src/data_sources/fdv2/selector.dart';
import 'package:launchdarkly_common_client/src/data_sources/fdv2/source.dart';
import 'package:launchdarkly_common_client/src/data_sources/fdv2/source_manager.dart';
import 'package:launchdarkly_common_client/src/data_sources/fdv2/source_result.dart';
import 'package:test/test.dart';

final class RecordingInitializer implements Initializer {
  bool closed = false;

  @override
  Future<FDv2SourceResult> run() async =>
      FDv2SourceResults.shutdown(message: 'unused');

  @override
  void close() {
    closed = true;
  }
}

final class RecordingSynchronizer implements Synchronizer {
  final int slotIndex;
  bool closed = false;

  RecordingSynchronizer(this.slotIndex);

  @override
  Stream<FDv2SourceResult> get results => const Stream.empty();

  @override
  void close() {
    closed = true;
  }
}

SynchronizerSlot _slot(int index, List<RecordingSynchronizer> created,
    {bool isFdv1Fallback = false}) {
  return SynchronizerSlot(
    isFdv1Fallback: isFdv1Fallback,
    factory: SynchronizerFactory(create: (_) {
      final synchronizer = RecordingSynchronizer(index);
      created.add(synchronizer);
      return synchronizer;
    }),
  );
}

SourceManager _manager(
    {List<InitializerFactory> initializers = const [],
    List<SynchronizerSlot> slots = const [],
    DateTime Function()? now}) {
  return SourceManager(
    initializerFactories: initializers,
    synchronizerSlots: slots,
    selectorGetter: () => Selector.empty,
    now: now ?? () => DateTime(1),
  );
}

void main() {
  test('initializers are produced once each, in order, and exhaust', () {
    final created = <RecordingInitializer>[];
    InitializerFactory factory() => InitializerFactory(create: (_) {
          final initializer = RecordingInitializer();
          created.add(initializer);
          return initializer;
        });

    final manager = _manager(initializers: [factory(), factory()]);

    expect(manager.nextInitializer(), isNotNull);
    expect(manager.nextInitializer(), isNotNull);
    expect(manager.nextInitializer(), isNull);
    expect(created, hasLength(2));
    expect(created.first.closed, isTrue,
        reason: 'starting the second source closes the first');
  });

  test('initializer exhaustion closes the final initializer', () {
    final created = <RecordingInitializer>[];
    final factory = InitializerFactory(create: (_) {
      final initializer = RecordingInitializer();
      created.add(initializer);
      return initializer;
    });

    final manager = _manager(initializers: [factory]);

    expect(manager.nextInitializer(), isNotNull);
    expect(created.single.closed, isFalse);
    expect(manager.nextInitializer(), isNull);
    expect(created.single.closed, isTrue,
        reason: 'a terminal null must leave no source running');
  });

  test('synchronizers cycle through available slots and wrap around', () {
    final created = <RecordingSynchronizer>[];
    final manager = _manager(slots: [_slot(0, created), _slot(1, created)]);

    expect(manager.nextAvailableSynchronizer(), isNotNull);
    expect(created.last.slotIndex, 0);
    expect(manager.isPrimarySynchronizer, isTrue);

    expect(manager.nextAvailableSynchronizer(), isNotNull);
    expect(created.last.slotIndex, 1);
    expect(manager.isPrimarySynchronizer, isFalse);

    expect(manager.nextAvailableSynchronizer(), isNotNull);
    expect(created.last.slotIndex, 0, reason: 'cycling wraps to the start');
  });

  test('a parked slot is skipped until its unpark time', () {
    var now = DateTime(1);
    final created = <RecordingSynchronizer>[];
    final manager =
        _manager(slots: [_slot(0, created), _slot(1, created)], now: () => now);

    manager.nextAvailableSynchronizer();
    // Park the first slot for one minute.
    manager.parkCurrentSynchronizer(now.add(const Duration(minutes: 1)));
    manager.nextAvailableSynchronizer();
    manager.nextAvailableSynchronizer();
    // Only the second slot is selected while the first is parked.
    expect(created.map((s) => s.slotIndex), equals([0, 1, 1]));

    // The unpark time arrives.
    now = now.add(const Duration(minutes: 1));
    manager.nextAvailableSynchronizer();
    // The first slot is selected again.
    expect(created.last.slotIndex, 0);
  });

  test('no slot is selected while every slot is parked', () {
    final now = DateTime(1);
    final created = <RecordingSynchronizer>[];
    final manager =
        _manager(slots: [_slot(0, created), _slot(1, created)], now: () => now);

    manager.nextAvailableSynchronizer();
    // Park the first slot for two minutes.
    manager.parkCurrentSynchronizer(now.add(const Duration(minutes: 2)));
    manager.nextAvailableSynchronizer();
    // Park the second slot for one minute.
    manager.parkCurrentSynchronizer(now.add(const Duration(minutes: 1)));

    // No slot can be selected.
    expect(manager.nextAvailableSynchronizer(), isNull);
    // The second slot unparks first.
    expect(manager.earliestUnparkTime, now.add(const Duration(minutes: 1)));
  });

  test('each slot keeps its own park count until it is reset', () {
    final created = <RecordingSynchronizer>[];
    final manager = _manager(slots: [_slot(0, created), _slot(1, created)]);

    manager.nextAvailableSynchronizer();
    // The count of the first slot grows with each failure.
    expect(manager.incrementCurrentSynchronizerParkCount(), 1);
    expect(manager.incrementCurrentSynchronizerParkCount(), 2);
    manager.nextAvailableSynchronizer();
    // The second slot has its own count.
    expect(manager.incrementCurrentSynchronizerParkCount(), 1);
    manager.nextAvailableSynchronizer();
    // The first slot keeps its count in a new instance.
    expect(manager.incrementCurrentSynchronizerParkCount(), 3);
    manager.resetCurrentSynchronizerParkCount();
    // After a reset, the count starts over.
    expect(manager.incrementCurrentSynchronizerParkCount(), 1);
  });

  test('a parked slot is not a more-preferred synchronizer', () {
    final created = <RecordingSynchronizer>[];
    final manager = _manager(slots: [_slot(0, created), _slot(1, created)]);

    manager.nextAvailableSynchronizer();
    manager.nextAvailableSynchronizer();
    // The first slot is eligible while the second runs.
    expect(manager.hasMorePreferredAvailableSynchronizer, isTrue);

    manager.nextAvailableSynchronizer();
    // Park the first slot past the end of the test.
    manager.parkCurrentSynchronizer(DateTime(2));
    manager.nextAvailableSynchronizer();
    // The first slot is parked while the second runs.
    expect(manager.hasMorePreferredAvailableSynchronizer, isFalse);
  });

  test('a parked slot is not another synchronizer to switch to', () {
    final created = <RecordingSynchronizer>[];
    final manager = _manager(slots: [_slot(0, created), _slot(1, created)]);

    manager.nextAvailableSynchronizer();
    // The second slot is eligible while the first runs.
    expect(manager.hasOtherAvailableSynchronizer, isTrue);

    manager.nextAvailableSynchronizer();
    // Park the second slot past the end of the test.
    manager.parkCurrentSynchronizer(DateTime(2));
    manager.nextAvailableSynchronizer();
    // The second slot is parked while the first runs.
    expect(manager.hasOtherAvailableSynchronizer, isFalse);
  });

  test('a slot whose factory throws stays current so it can be parked', () {
    final created = <RecordingSynchronizer>[];
    final manager = _manager(slots: [
      SynchronizerSlot(
          factory: SynchronizerFactory(
              create: (_) => throw StateError('cannot build'))),
      _slot(1, created),
    ]);

    // The first factory throws.
    expect(manager.nextAvailableSynchronizer, throwsStateError);
    // Park the slot that failed to build.
    manager.parkCurrentSynchronizer(DateTime(2));
    manager.nextAvailableSynchronizer();
    // The next selection skips the parked slot.
    expect(created.single.slotIndex, 1);
  });

  test('resetSynchronizerIndex returns rotation to the first slot', () {
    final created = <RecordingSynchronizer>[];
    final manager = _manager(slots: [_slot(0, created), _slot(1, created)]);

    manager.nextAvailableSynchronizer();
    manager.nextAvailableSynchronizer();
    manager.resetSynchronizerIndex();
    manager.nextAvailableSynchronizer();
    expect(created.last.slotIndex, 0);
  });

  test(
      'recreateCurrentSynchronizer produces a fresh instance of the same '
      'slot', () {
    final created = <RecordingSynchronizer>[];
    final manager = _manager(slots: [_slot(0, created), _slot(1, created)]);

    manager.nextAvailableSynchronizer();
    final recreated = manager.recreateCurrentSynchronizer();
    expect(recreated, isNotNull);
    expect(created, hasLength(2));
    expect(created.last.slotIndex, 0);
    expect(created.first.closed, isTrue);
    expect(manager.isPrimarySynchronizer, isTrue);
  });

  test('FDv1 fallback slots start blocked and engage on fallback', () {
    final fdv2Created = <RecordingSynchronizer>[];
    final fdv1Created = <RecordingSynchronizer>[];
    final manager = _manager(slots: [
      _slot(0, fdv2Created),
      _slot(1, fdv1Created, isFdv1Fallback: true),
    ]);

    expect(manager.hasFdv1FallbackConfigured, isTrue);
    expect(manager.availableSynchronizerCount, 1);

    manager.nextAvailableSynchronizer();
    expect(fdv2Created, hasLength(1));

    manager.startFdv1Fallback(DateTime(2));
    expect(manager.availableSynchronizerCount, 1);

    manager.nextAvailableSynchronizer();
    expect(fdv1Created, hasLength(1));
    expect(fdv2Created, hasLength(1),
        reason: 'the FDv2 tier is disabled after fallback');
  });

  test('with no FDv1 slot, the FDv1 fallback blocks every slot', () {
    final created = <RecordingSynchronizer>[];
    final manager = _manager(slots: [_slot(0, created), _slot(1, created)]);

    manager.startFdv1Fallback(DateTime(2));

    // No slot can be selected until the fallback ends.
    expect(manager.availableSynchronizerCount, 0);
    expect(manager.nextAvailableSynchronizer(), isNull);
  });

  test('the FDv1 fallback ends at its end time', () {
    var now = DateTime(1);
    final fdv2Created = <RecordingSynchronizer>[];
    final fdv1Created = <RecordingSynchronizer>[];
    final manager = _manager(slots: [
      _slot(0, fdv2Created),
      _slot(1, fdv1Created, isFdv1Fallback: true),
    ], now: () => now);

    // Fall back to FDv1 for one minute.
    manager.startFdv1Fallback(now.add(const Duration(minutes: 1)));
    manager.nextAvailableSynchronizer();
    // The fallback has not ended before its end time.
    expect(manager.endFdv1FallbackIfExpired(), isFalse);

    // The end time arrives.
    now = now.add(const Duration(minutes: 1));
    // The fallback ends.
    expect(manager.endFdv1FallbackIfExpired(), isTrue);
    expect(manager.fdv1FallbackEndTime, isNull);
    manager.nextAvailableSynchronizer();
    // The FDv2 slot is selected again, and the FDv1 slot is blocked again.
    expect(fdv2Created, hasLength(1));
    expect(fdv1Created, hasLength(1));
  });

  test('close prevents further source creation', () {
    final created = <RecordingSynchronizer>[];
    final manager = _manager(slots: [_slot(0, created)]);

    manager.nextAvailableSynchronizer();
    manager.close();
    expect(manager.isShutdown, isTrue);
    expect(created.single.closed, isTrue);
    expect(manager.nextAvailableSynchronizer(), isNull);
    expect(manager.recreateCurrentSynchronizer(), isNull);
  });
}
