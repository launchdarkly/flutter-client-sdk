import 'entry_factories.dart';
import 'source.dart';

/// State of a synchronizer slot.
enum SynchronizerSlotState {
  /// Can be selected for use, unless it is parked.
  available,

  /// Cannot be selected. The FDv1 fallback slot is blocked until the server
  /// directs fallback, and the other slots are blocked while it is engaged.
  blocked,
}

/// A slot in the synchronizer list, wrapping a factory with state.
final class SynchronizerSlot {
  final SynchronizerFactory factory;

  /// True when this slot is the FDv1 fallback adapter. FDv1 slots start
  /// blocked and are only activated by a server fallback directive.
  final bool isFdv1Fallback;

  SynchronizerSlotState state;

  /// Unexpected failures since the synchronizer last met its reset threshold.
  int parkCount = 0;

  /// When the slot stops being parked, or null if it is not parked.
  DateTime? unparkTime;

  SynchronizerSlot({
    required this.factory,
    this.isFdv1Fallback = false,
    SynchronizerSlotState? initialState,
  }) : state = initialState ??
            (isFdv1Fallback
                ? SynchronizerSlotState.blocked
                : SynchronizerSlotState.available);

  /// True if the slot is available and not parked.
  bool get isEligible =>
      state == SynchronizerSlotState.available && unparkTime == null;

  /// Stops parking the slot if its unpark time has arrived.
  void unparkIfExpired(DateTime now) {
    if (unparkTime case final time? when !now.isBefore(time)) {
      unparkTime = null;
    }
  }
}

/// Manages the state of initializers and synchronizers, tracks which
/// source is active, and handles source transitions for the orchestrator.
///
/// The manager assumes a single, sequential driver and relies on these
/// contracts:
///
/// - At most one source is active at a time. Activating a source closes
///   the previously active one, exhausting the initializer list closes
///   the final initializer, and [close] closes whatever remains.
/// - The synchronizer scan cursor doubles as the active-slot pointer:
///   from an activation ([nextAvailableSynchronizer] or
///   [recreateCurrentSynchronizer]) until the next cursor mutation
///   ([resetSynchronizerIndex] or [endFdv1FallbackIfExpired]), the cursor
///   identifies the running synchronizer's slot. The members that act on
///   the current synchronizer, such as [isPrimarySynchronizer] and
///   [parkCurrentSynchronizer], read the cursor and are only meaningful
///   inside that window. After mutating the cursor, activate a new
///   synchronizer before consulting any of them.
/// - A synchronizer can be selected when its slot is available and not
///   parked. [unparkExpiredSynchronizers] ends each park whose unpark time
///   has passed.
final class SourceManager {
  final List<InitializerFactory> _initializerFactories;
  final List<SynchronizerSlot> _synchronizerSlots;
  final SelectorGetter _selectorGetter;
  final DateTime Function() _now;

  Initializer? _activeInitializer;
  Synchronizer? _activeSynchronizer;
  int _initializerIndex = -1;
  int _synchronizerIndex = -1;
  bool _shutdown = false;

  /// When the fallback to FDv1 ends, or null if it is not engaged.
  DateTime? _fdv1FallbackEndTime;

  SourceManager({
    required List<InitializerFactory> initializerFactories,
    required List<SynchronizerSlot> synchronizerSlots,
    required SelectorGetter selectorGetter,
    required DateTime Function() now,
  })  : _initializerFactories = initializerFactories,
        _synchronizerSlots = synchronizerSlots,
        _selectorGetter = selectorGetter,
        _now = now;

  bool get isShutdown => _shutdown;

  void _closeActiveSource() {
    _activeInitializer?.close();
    _activeInitializer = null;
    _activeSynchronizer?.close();
    _activeSynchronizer = null;
  }

  int _firstAvailableIndex() => _synchronizerSlots
      .indexWhere((slot) => slot.state == SynchronizerSlotState.available);

  /// Stops parking every synchronizer whose unpark time has arrived.
  void unparkExpiredSynchronizers() {
    final now = _now();
    for (final slot in _synchronizerSlots) {
      slot.unparkIfExpired(now);
    }
  }

  /// Get the next initializer and set it as the active source. Closes the
  /// previous active source. Returns null when all initializers are
  /// exhausted; exhaustion also closes the final initializer, so a
  /// terminal null leaves no source running.
  Initializer? nextInitializer() {
    if (_shutdown) return null;

    _initializerIndex += 1;
    if (_initializerIndex >= _initializerFactories.length) {
      _closeActiveSource();
      return null;
    }

    _closeActiveSource();
    final initializer =
        _initializerFactories[_initializerIndex].create(_selectorGetter);
    _activeInitializer = initializer;
    return initializer;
  }

  /// Get the next eligible synchronizer and set it as the active source,
  /// scanning forward from the current position and wrapping around. Closes
  /// the previous active source. Returns null when no synchronizer is
  /// eligible. If the factory throws, the cursor still identifies its slot,
  /// so the caller can park it.
  Synchronizer? nextAvailableSynchronizer() {
    if (_shutdown || _synchronizerSlots.isEmpty) return null;

    unparkExpiredSynchronizers();
    var visited = 0;
    while (visited < _synchronizerSlots.length) {
      _synchronizerIndex += 1;
      if (_synchronizerIndex >= _synchronizerSlots.length) {
        _synchronizerIndex = 0;
      }

      final candidate = _synchronizerSlots[_synchronizerIndex];
      if (candidate.isEligible) {
        _closeActiveSource();
        final synchronizer = candidate.factory.create(_selectorGetter);
        _activeSynchronizer = synchronizer;
        return synchronizer;
      }
      visited += 1;
    }

    return null;
  }

  /// Close the active synchronizer and create a fresh instance from the
  /// current slot, without advancing the scan position. Used when a
  /// source must drop its connection and re-establish it (goodbye,
  /// invalid data). Returns null if the current slot is not available
  /// or no synchronizer has been started yet.
  Synchronizer? recreateCurrentSynchronizer() {
    if (_shutdown ||
        _synchronizerIndex < 0 ||
        _synchronizerIndex >= _synchronizerSlots.length) {
      return null;
    }
    final slot = _synchronizerSlots[_synchronizerIndex];
    if (slot.state != SynchronizerSlotState.available) {
      return null;
    }
    _closeActiveSource();
    final synchronizer = slot.factory.create(_selectorGetter);
    _activeSynchronizer = synchronizer;
    return synchronizer;
  }

  SynchronizerSlot get _currentSlot => _synchronizerSlots[_synchronizerIndex];

  /// Counts an unexpected failure of the current synchronizer, and returns
  /// its park count including this failure.
  int incrementCurrentSynchronizerParkCount() => ++_currentSlot.parkCount;

  void resetCurrentSynchronizerParkCount() {
    _currentSlot.parkCount = 0;
  }

  void parkCurrentSynchronizer(DateTime unparkTime) {
    _currentSlot.unparkTime = unparkTime;
  }

  /// Reset the synchronizer scan cursor so the next call to
  /// [nextAvailableSynchronizer] starts from the beginning. After a
  /// reset the cursor no longer identifies the active slot; activate a
  /// new synchronizer before consulting [isPrimarySynchronizer] or
  /// [parkCurrentSynchronizer].
  void resetSynchronizerIndex() {
    _synchronizerIndex = -1;
  }

  /// Block all non-FDv1 synchronizers and unblock the FDv1 fallback, until
  /// [endTime]. The active source keeps running until the next activation
  /// closes it, and the cursor still identifies it, so calling this again
  /// during the fallback only replaces the end time.
  void startFdv1Fallback(DateTime endTime) {
    _fdv1FallbackEndTime = endTime;
    for (final slot in _synchronizerSlots) {
      slot.state = slot.isFdv1Fallback
          ? SynchronizerSlotState.available
          : SynchronizerSlotState.blocked;
    }
  }

  /// When the fallback to FDv1 ends, or null if it is not engaged.
  DateTime? get fdv1FallbackEndTime => _fdv1FallbackEndTime;

  /// Ends the fallback to FDv1 if its end time has arrived. This unblocks
  /// the FDv2 synchronizers, blocks the FDv1 fallback, and starts the
  /// search for the next synchronizer from the most-preferred one. Returns
  /// true if the fallback ended.
  bool endFdv1FallbackIfExpired() {
    final endTime = _fdv1FallbackEndTime;
    if (endTime == null || _now().isBefore(endTime)) {
      return false;
    }
    _fdv1FallbackEndTime = null;
    for (final slot in _synchronizerSlots) {
      slot.state = slot.isFdv1Fallback
          ? SynchronizerSlotState.blocked
          : SynchronizerSlotState.available;
    }
    _synchronizerIndex = -1;
    return true;
  }

  /// True if the active synchronizer occupies the first available slot
  /// (the primary). Reads the scan cursor, so it is only meaningful
  /// while the cursor identifies the active slot (see the class
  /// contract).
  bool get isPrimarySynchronizer =>
      _synchronizerIndex == _firstAvailableIndex();

  /// Count of synchronizers in the available state.
  int get availableSynchronizerCount => _synchronizerSlots
      .where((slot) => slot.state == SynchronizerSlotState.available)
      .length;

  /// The earliest unpark time of an available slot, or null if none is parked.
  DateTime? get earliestUnparkTime {
    DateTime? earliest;
    for (final slot in _synchronizerSlots) {
      if (slot.unparkTime case final time?
          when slot.state == SynchronizerSlotState.available &&
              (earliest == null || time.isBefore(earliest))) {
        earliest = time;
      }
    }
    return earliest;
  }

  /// True if a synchronizer other than the current one is eligible.
  bool get hasOtherAvailableSynchronizer {
    for (var i = 0; i < _synchronizerSlots.length; i++) {
      if (i != _synchronizerIndex && _synchronizerSlots[i].isEligible) {
        return true;
      }
    }
    return false;
  }

  /// True if a synchronizer earlier than the current one is eligible.
  bool get hasMorePreferredAvailableSynchronizer {
    for (var i = 0; i < _synchronizerIndex; i++) {
      if (_synchronizerSlots[i].isEligible) {
        return true;
      }
    }
    return false;
  }

  /// True if any synchronizer slot is the FDv1 fallback, whether or not
  /// it has been engaged.
  bool get hasFdv1FallbackConfigured =>
      _synchronizerSlots.any((slot) => slot.isFdv1Fallback);

  /// True if any synchronizer slot is not the FDv1 fallback.
  bool get hasFdv2Synchronizers =>
      _synchronizerSlots.any((slot) => !slot.isFdv1Fallback);

  /// True when the active synchronizer is the FDv1 fallback. Reads the scan
  /// cursor, so it is only meaningful while the cursor identifies the active
  /// slot (see the class contract). Used to ignore a repeat fallback
  /// directive once the SDK is already on FDv1.
  bool get isCurrentSynchronizerFdv1Fallback =>
      _synchronizerIndex >= 0 &&
      _synchronizerIndex < _synchronizerSlots.length &&
      _synchronizerSlots[_synchronizerIndex].isFdv1Fallback;

  /// Close the active source and mark the manager as shut down.
  void close() {
    _shutdown = true;
    _closeActiveSource();
  }
}
