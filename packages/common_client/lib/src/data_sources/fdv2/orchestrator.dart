import 'dart:async';
import 'dart:math' as math;

import 'package:launchdarkly_dart_common/launchdarkly_dart_common.dart'
    show LDLogger;

import '../data_source.dart';
import '../data_source_status.dart';
import '../data_source_status_manager.dart';
import 'entry_factories.dart';
import 'payload.dart';
import 'selector.dart';
import 'source.dart';
import 'source_manager.dart';
import 'source_result.dart';

/// Receives the selector from each applied payload so it can be carried
/// across data source instances (mode switches, reconnects).
typedef SelectorUpdater = void Function(Selector selector);

/// Default time a synchronizer may remain interrupted before the
/// orchestrator falls back to the next available synchronizer.
const Duration defaultFallbackTimeout = Duration(seconds: 120);

/// Default time a non-primary synchronizer runs before the orchestrator
/// attempts to recover back to the primary synchronizer.
const Duration defaultRecoveryTimeout = Duration(seconds: 300);

/// A clock that starts at the current time and then advances monotonically,
/// so changes to the device clock do not move it.
DateTime Function() _monotonicClock() {
  final start = DateTime.now();
  final stopwatch = Stopwatch()..start();
  return () => start.add(stopwatch.elapsed);
}

/// Outcome of running a single synchronizer instance, directing what the
/// synchronizer loop does next.
enum _SynchronizerOutcome {
  /// Move to the next available synchronizer.
  advance,

  /// Wait the failover delay, then move to the next available synchronizer.
  parked,

  /// Re-create the current synchronizer (goodbye or restart request).
  recycle,

  /// Move to the most-preferred available synchronizer (recovery).
  recover,

  /// Stop the orchestration loop entirely.
  stop,
}

/// How the orchestrator responds to server-directed actions.
enum _DirectiveAction {
  /// No directive present; carry on normally.
  none,

  /// An FDv1 fallback tier exists and was engaged; advance to it.
  engageFdv1Fallback,

  /// The directive was received but no FDv1 fallback tier is configured.
  /// The SDK stays interrupted and retries FDv2 after the directive's TTL
  /// rather than removing the source.
  deferRetry,
}

/// The FDv2 data source orchestrator.
///
/// Runs the initializer chain to bring the SDK to a usable state, then
/// drives the synchronizer tier with fallback and recovery transitions.
/// Implements the existing [DataSource] interface so the
/// DataSourceManager pipeline consumes it unchanged: change sets are
/// emitted as [PayloadEvent]s, and a [StatusEvent] with `shutdown: true`
/// is emitted only when the data system halts without having delivered
/// data. Transient interruptions are reported directly through the
/// [DataSourceStatusManager], matching the FDv1 streaming source's
/// behavior of not failing an in-flight identify for recoverable errors.
final class FDv2DataSourceOrchestrator implements DataSource {
  /// Base of the park delay that follows an unexpected failure.
  static const Duration _parkInitialDelay = Duration(minutes: 5);

  /// Maximum of the park delay.
  static const Duration _parkMaxDelay = Duration(hours: 1);

  /// Base of the failover delay that follows a park.
  static const Duration _failoverDelay = Duration(seconds: 1);

  late final SourceManager _sourceManager;
  final DateTime Function() _now;
  final math.Random _random;
  final List<InitializerFactory> _initializerFactories;
  final List<SynchronizerSlot> _synchronizerSlots;
  final SelectorUpdater _selectorUpdater;
  final DataSourceStatusManager _statusManager;
  final Duration _fallbackTimeout;
  final Duration _recoveryTimeout;
  final Duration _recycleDelay;
  final LDLogger _logger;

  final StreamController<DataSourceEvent> _controller =
      StreamController<DataSourceEvent>();

  bool _started = false;
  bool _closed = false;
  bool _emittedPayload = false;
  bool _initialized = false;

  /// Default wait before retrying FDv2 after a fallback directive arrives
  /// with no FDv1 fallback tier configured and no server-provided TTL.
  static const Duration _defaultFallbackRetryInterval = Duration(hours: 1);

  /// Overrides the next recycle delay when set (consumed once), used to
  /// honor a fallback directive's retry TTL.
  Duration? _pendingRetryDelay;

  /// Ends each wait in progress early. [stop] completes them.
  final Set<Completer<void>> _waitCompleters = {};

  /// True when the only sources are cache initializers (no synchronizers).
  /// Such a system must still reach a usable state on a cache miss, so an
  /// empty payload is emitted when no data was produced.
  final bool _cacheOnlyDataSystem;

  /// Resolves the outcome of the active synchronizer run. Set while a
  /// synchronizer is running; [restart] and [stop] use it to interrupt
  /// the run.
  void Function(_SynchronizerOutcome outcome)? _resolveCurrentOutcome;

  FDv2DataSourceOrchestrator({
    required List<InitializerFactory> initializerFactories,
    required List<SynchronizerSlot> synchronizerSlots,
    required SelectorGetter selectorGetter,
    required SelectorUpdater selectorUpdater,
    required DataSourceStatusManager statusManager,
    required LDLogger logger,
    Duration fallbackTimeout = defaultFallbackTimeout,
    Duration recoveryTimeout = defaultRecoveryTimeout,
    Duration recycleDelay = const Duration(seconds: 1),
    DateTime Function()? now,
    math.Random? random,
  })  : _initializerFactories = initializerFactories,
        _synchronizerSlots = synchronizerSlots,
        _selectorUpdater = selectorUpdater,
        _statusManager = statusManager,
        _fallbackTimeout = fallbackTimeout,
        _recoveryTimeout = recoveryTimeout,
        _recycleDelay = recycleDelay,
        _logger = logger.subLogger('FDv2Orchestrator'),
        _cacheOnlyDataSystem = initializerFactories.isNotEmpty &&
            initializerFactories.every((f) => f.isCache) &&
            synchronizerSlots.isEmpty,
        _now = now ?? _monotonicClock(),
        _random = random ?? math.Random() {
    _sourceManager = SourceManager(
      initializerFactories: initializerFactories,
      synchronizerSlots: synchronizerSlots,
      selectorGetter: selectorGetter,
      now: _now,
    );
  }

  @override
  Stream<DataSourceEvent> get events => _controller.stream;

  @override
  void start() {
    if (_started || _closed) {
      return;
    }
    _started = true;
    unawaited(_run());
  }

  @override
  void stop() {
    if (_closed) return;
    _closed = true;
    _endWaits();
    _sourceManager.close();
    // Wake the active synchronizer run so it can observe the closed
    // state.
    _resolveCurrentOutcome?.call(_SynchronizerOutcome.stop);
    if (!_controller.isClosed) {
      _controller.close();
    }
  }

  @override
  void restart() {
    if (_closed) return;
    _logger.debug('Restart requested; recycling the active synchronizer.');
    if (_resolveCurrentOutcome case final resolve?) {
      resolve(_SynchronizerOutcome.recycle);
      // The run sees the outcome when its wait ends.
      _endWaits();
    }
  }

  /// Ends every wait in progress.
  void _endWaits() {
    for (final completer in _waitCompleters) {
      if (!completer.isCompleted) completer.complete();
    }
  }

  Future<void> _run() async {
    try {
      await _runInitializers();
      if (!_closed) {
        await _runSynchronizers();
      }
    } catch (err, stack) {
      _logger.error('Orchestration raised unexpectedly: ${err.runtimeType}');
      _logger.debug('Orchestration error stack:\n$stack');
      _halt('FDv2 data system encountered an unexpected error');
    }
  }

  void _emitPayload(ChangeSetResult result) {
    if (_closed || _controller.isClosed) return;
    // An intent of "none" means the SDK is already up to date; it carries
    // no selector and must not regress the one we hold. For any other
    // type the payload's selector is adopted verbatim, including an empty
    // one -- a selector-less full transfer (e.g. an FDv1 fallback payload,
    // whose state cannot drive FDv2 deltas) clears the held selector so the
    // next request asks for a full payload rather than a stale delta. Do
    // not gate this on a non-empty selector.
    if (result.changeSet.type != PayloadType.none) {
      _selectorUpdater(result.changeSet.selector);
    }
    _emittedPayload = true;
    _controller.add(
        PayloadEvent(result.changeSet, environmentId: result.environmentId));
  }

  void _reportTransientError(StatusResult result) {
    final message = result.message ?? 'FDv2 data source reported an error';
    if (result.statusCode case final statusCode?) {
      _statusManager.setErrorResponse(statusCode, message);
    } else {
      _statusManager.setErrorByKind(ErrorKind.networkError, message);
    }
  }

  /// Halts the data system. Emits a shutdown status event so a pending
  /// identify fails and the status reflects that no further data will
  /// arrive.
  void _halt(String message) {
    if (_closed || _controller.isClosed) return;
    _logger.warn('FDv2 data system halted: $message');
    _controller
        .add(StatusEvent(ErrorKind.unknown, null, message, shutdown: true));
  }

  /// Signals that initialization is complete. Emitted at most once -- the
  /// manager resolves a wait-for-network identify on it.
  void _emitInitialized() {
    if (_initialized || _closed || _controller.isClosed) return;
    _initialized = true;
    _controller.add(InitializedEvent());
  }

  /// Classifies a server-directed FDv1 fallback and, for
  /// [_DirectiveAction.engageFdv1Fallback], makes the source manager switch
  /// tiers. The directive is ignored ([_DirectiveAction.none]) when the
  /// FDv1 fallback synchronizer is already the active source, so it cannot
  /// loop (the fallback source also never re-asserts the directive). When
  /// there is no FDv1 fallback tier we defer retrying FDv2
  /// ([_DirectiveAction.deferRetry]).
  _DirectiveAction _processDirective(FDv2SourceResult result) {
    if (!result.fdv1Fallback ||
        _sourceManager.isCurrentSynchronizerFdv1Fallback) {
      return _DirectiveAction.none;
    }
    if (_sourceManager.hasFdv1FallbackConfigured) {
      _logger.warn('Server directed fallback to FDv1; engaging the FDv1 '
          'fallback synchronizer.');
      _sourceManager.engageFdv1Fallback();
      return _DirectiveAction.engageFdv1Fallback;
    }
    return _DirectiveAction.deferRetry;
  }

  /// Honors a fallback directive that has no FDv1 tier to engage: the SDK
  /// stays interrupted and schedules an FDv2 retry after the directive's
  /// TTL. A TTL of zero means remain indefinitely (no retry); an absent
  /// TTL uses [_defaultFallbackRetryInterval].
  void _scheduleFallbackRetry(
      Duration? ttl, void Function(_SynchronizerOutcome) resolve) {
    if (ttl == Duration.zero) {
      _logger.warn('Server directed FDv1 fallback with no fallback tier '
          'configured and an indefinite TTL; FDv2 updates are paused.');
      resolve(_SynchronizerOutcome.stop);
      return;
    }
    final delay = ttl ?? _defaultFallbackRetryInterval;
    _logger.warn('Server directed FDv1 fallback but no fallback tier is '
        'configured; staying interrupted and retrying FDv2 in '
        '${delay.inSeconds}s.');
    _pendingRetryDelay = delay;
    resolve(_SynchronizerOutcome.recycle);
  }

  /// Waits [d], or until [stop] is called.
  Future<void> _delay(Duration d) async {
    final completer = Completer<void>();
    _waitCompleters.add(completer);
    final timer = Timer(d, completer.complete);
    await completer.future;
    timer.cancel();
    _waitCompleters.remove(completer);
  }

  /// Waits for [future] to complete, until [time], or until [stop] is called.
  /// Returns true if [future] completed. A null [time] never ends the wait.
  Future<bool> _awaitUntil(Future<Object?> future, DateTime? time) async {
    final completer = Completer<void>();
    _waitCompleters.add(completer);
    final timer = time == null
        ? null
        : Timer(time.difference(_now()), completer.complete);
    final completed = await Future.any([
      // The caller reads an error from the future itself.
      future.then((_) => true, onError: (Object _) => true),
      completer.future.then((_) => false),
    ]);
    timer?.cancel();
    _waitCompleters.remove(completer);
    return completed;
  }

  /// Subtracts a random jitter of up to half of [delay].
  Duration _jittered(Duration delay) {
    final half = delay.inMilliseconds ~/ 2;
    return Duration(
        milliseconds: half + _random.nextInt(delay.inMilliseconds - half));
  }

  /// The park delay after [parkCount] unexpected failures, including this one.
  Duration _parkDelay(int parkCount) {
    // The cap is reached long before 2^10, and a larger exponent can overflow.
    final exponent = math.min(parkCount - 1, 10);
    final delay = _parkInitialDelay * (1 << exponent);
    return _jittered(delay < _parkMaxDelay ? delay : _parkMaxDelay);
  }

  /// Parks the current synchronizer after an unexpected failure.
  void _parkCurrentSynchronizer(String? error) {
    final delay =
        _parkDelay(_sourceManager.incrementCurrentSynchronizerParkCount());
    _sourceManager.parkCurrentSynchronizer(_now().add(delay));
    _logger.warn('A synchronizer is backing off for ${delay.inSeconds}s after '
        'an unexpected error (${error ?? 'unknown error'}); it will be '
        'retried.');
  }

  Future<void> _runInitializers() async {
    var errorDuringInit = false;
    var dataReceived = false;

    while (!_closed) {
      final initializer = _sourceManager.nextInitializer();
      if (initializer == null) {
        break;
      }

      final result = await initializer.run();
      if (_closed) return;

      switch (result) {
        case ChangeSetResult():
          if (result.changeSet.type != PayloadType.none) {
            _emitPayload(result);
            dataReceived = true;

            switch (_processDirective(result)) {
              case _DirectiveAction.engageFdv1Fallback:
                // Data received but the server directed FDv1 fallback;
                // move on to synchronizers where the fallback tier runs
                // and its first change set completes initialization.
                return;
              case _DirectiveAction.deferRetry:
                // An initializer is one-shot and cannot retry itself;
                // let the chain exhaust and leave retry timing to the
                // synchronizer tier.
                break;
              case _DirectiveAction.none:
                if (result.changeSet.selector.isNotEmpty) {
                  // A selector means a complete, server-versioned payload:
                  // initialization is done. A selector-less payload (e.g.
                  // cache) is applied, but we keep initializing toward
                  // network data.
                  _emitInitialized();
                  return;
                }
            }
          }
        case StatusResult():
          switch (result.state) {
            case SourceState.interrupted:
            case SourceState.terminalError:
              _logger.warn('Initializer failed: '
                  '${result.message ?? 'unknown error'}');
              _reportTransientError(result);
              errorDuringInit = true;
            case SourceState.shutdown:
              return;
            case SourceState.goodbye:
              break;
          }
          if (_processDirective(result) ==
              _DirectiveAction.engageFdv1Fallback) {
            return;
          }
      }
    }

    if (_closed) return;

    // All initializers exhausted. A cache-only system (no synchronizer to
    // produce data on its own) must still surface something on a cache
    // miss, so a cached identify has a payload to resolve on; emit an empty
    // payload unless an error was already reported.
    if (_cacheOnlyDataSystem && !_emittedPayload && !errorDuringInit) {
      _emitPayload(const ChangeSetResult(
        changeSet: ChangeSet(type: PayloadType.none, updates: {}),
        persist: false,
      ));
    }

    // Initialization completes at exhaustion when there is no synchronizer
    // to wait on (cache-only), or when an initializer already delivered data
    // without a selector. Otherwise the first synchronizer completes it.
    if (_cacheOnlyDataSystem || dataReceived) {
      _emitInitialized();
    }
  }

  Future<void> _runSynchronizers() async {
    // A data system with no sources at all has nothing to do; complete
    // initialization so a pending identify resolves.
    if (_initializerFactories.isEmpty && _synchronizerSlots.isEmpty) {
      _emitPayload(const ChangeSetResult(
        changeSet: ChangeSet(type: PayloadType.none, updates: {}),
        persist: false,
      ));
      _emitInitialized();
      return;
    }

    Synchronizer? synchronizer;
    var recycleCurrent = false;

    while (!_closed) {
      if (recycleCurrent) {
        recycleCurrent = false;
        final delay = _pendingRetryDelay ?? _recycleDelay;
        _pendingRetryDelay = null;
        if (delay > Duration.zero) {
          await _delay(delay);
          if (_closed) return;
        }
        try {
          synchronizer = _sourceManager.recreateCurrentSynchronizer();
        } catch (err) {
          _parkSynchronizerThatFailedToBuild(err);
          await _delay(_jittered(_failoverDelay));
          synchronizer = await _startNextSynchronizer();
        }
      } else {
        synchronizer = await _startNextSynchronizer();
      }

      if (synchronizer == null) {
        if (_closed) return;
        if (!_emittedPayload) {
          _halt('All FDv2 data sources exhausted without receiving data');
        } else if (_synchronizerSlots.isNotEmpty) {
          _logger.warn('No available FDv2 synchronizer remains; the SDK '
              'will not receive further updates.');
        }
        return;
      }

      final outcome = await _runSynchronizer(synchronizer);
      switch (outcome) {
        case _SynchronizerOutcome.advance:
          break;
        case _SynchronizerOutcome.parked:
          await _delay(_jittered(_failoverDelay));
        case _SynchronizerOutcome.recycle:
          recycleCurrent = true;
        case _SynchronizerOutcome.recover:
          _sourceManager.resetSynchronizerIndex();
        case _SynchronizerOutcome.stop:
          return;
      }
    }
  }

  /// Starts the next eligible synchronizer. While every synchronizer is
  /// parked, waits for the earliest unpark time. Returns null if the
  /// orchestrator stops, or if no synchronizer can start.
  Future<Synchronizer?> _startNextSynchronizer() async {
    while (!_closed) {
      final Synchronizer? synchronizer;
      try {
        synchronizer = _sourceManager.nextAvailableSynchronizer();
      } catch (err) {
        _parkSynchronizerThatFailedToBuild(err);
        await _delay(_jittered(_failoverDelay));
        continue;
      }
      if (synchronizer != null) return synchronizer;

      final unparkTime = _sourceManager.earliestUnparkTime;
      // Nothing is parked, so no synchronizer can start again.
      if (unparkTime == null) return null;
      final wait = unparkTime.difference(_now());
      _logger.warn('All synchronizers are backing off; the next attempt is '
          'in ${wait.inSeconds}s.');
      await _delay(wait);
      // Start the most-preferred synchronizer that is no longer parked.
      _sourceManager.resetSynchronizerIndex();
    }
    return null;
  }

  /// Reports and parks the synchronizer that failed to build.
  void _parkSynchronizerThatFailedToBuild(Object err) {
    _logger.error('Failed to build a synchronizer: ${err.runtimeType}');
    _statusManager.setErrorByKind(
        ErrorKind.unknown, 'Failed to build a synchronizer');
    _parkCurrentSynchronizer(err.runtimeType.toString());
  }

  /// Runs a single synchronizer instance until something decides its
  /// outcome.
  ///
  /// Each pass waits for the next result or the next deadline, whichever
  /// comes first. Every wait uses new futures, so nothing builds up on a
  /// long-lived future while a healthy synchronizer streams change sets.
  Future<_SynchronizerOutcome> _runSynchronizer(
      Synchronizer synchronizer) async {
    // Fallback and recovery apply only if another synchronizer can run.
    final canFallBack = _sourceManager.availableSynchronizerCount > 1;
    final canRecover = canFallBack && !_sourceManager.isPrimarySynchronizer;
    final recoveryTime = canRecover ? _now().add(_recoveryTimeout) : null;
    DateTime? fallbackTime;
    // True once the run has seen the deadline pass.
    var recoveryMet = false;
    var fallbackMet = false;

    final outcome = Completer<_SynchronizerOutcome>();
    void resolve(_SynchronizerOutcome decision) {
      if (!outcome.isCompleted) {
        outcome.complete(decision);
      }
    }

    _resolveCurrentOutcome = resolve;

    final results = StreamIterator(synchronizer.results);
    // The next result, or null if the run has not asked for one.
    Future<bool>? next;
    try {
      while (!outcome.isCompleted) {
        next ??= results.moveNext();
        // Wait for a result or for the next deadline not yet passed.
        final wakeTime = _earliest([
          if (!recoveryMet) recoveryTime,
          if (!fallbackMet) fallbackTime,
          _sourceManager.earliestUnparkTime,
        ]);
        if (await _awaitUntil(next, wakeTime)) {
          final hasResult = await next;
          // The pending result has arrived.
          next = null;
          if (outcome.isCompleted) break;
          if (!hasResult) {
            // The stream ended by itself, so park the synchronizer.
            const message = 'Synchronizer stream ended unexpectedly';
            _statusManager.setErrorByKind(ErrorKind.unknown, message);
            _parkCurrentSynchronizer(message);
            return _SynchronizerOutcome.parked;
          }
          final result = results.current;

          switch (result) {
            case ChangeSetResult():
              if (result.resetThresholdMet) {
                _sourceManager.resetCurrentSynchronizerParkCount();
              }
              // The synchronizer is healthy, so it need not fall back.
              fallbackTime = null;
              fallbackMet = false;
              _emitPayload(result);
              // The first synchronizer change set -- of any type, with or
              // without a selector -- completes initialization.
              _emitInitialized();
            case StatusResult():
              switch (result.state) {
                case SourceState.interrupted:
                  _logger.warn('Synchronizer interrupted: '
                      '${result.message ?? 'unknown error'}');
                  // The fallback timeout runs from the first interruption.
                  if (canFallBack) {
                    fallbackTime ??= _now().add(_fallbackTimeout);
                  }
                  _reportTransientError(result);
                case SourceState.terminalError:
                  _logger.warn('Synchronizer terminal error: '
                      '${result.message ?? 'unknown error'}');
                  _reportTransientError(result);
                  switch (_processDirective(result)) {
                    case _DirectiveAction.engageFdv1Fallback:
                      return _SynchronizerOutcome.advance;
                    case _DirectiveAction.deferRetry:
                      _scheduleFallbackRetry(result.fdv1FallbackTtl, resolve);
                      continue;
                    case _DirectiveAction.none:
                      _parkCurrentSynchronizer(result.message);
                      return _SynchronizerOutcome.parked;
                  }
                case SourceState.shutdown:
                  // The synchronizer shut down by itself, so park it.
                  final message =
                      result.message ?? 'Synchronizer shut down unexpectedly';
                  _statusManager.setErrorByKind(ErrorKind.unknown, message);
                  _parkCurrentSynchronizer(message);
                  return _SynchronizerOutcome.parked;
                case SourceState.goodbye:
                  _logger.info('Server requested disconnect (goodbye); '
                      're-establishing the synchronizer.');
                  return _SynchronizerOutcome.recycle;
              }
          }

          switch (_processDirective(result)) {
            case _DirectiveAction.engageFdv1Fallback:
              // The change set that carried the directive was applied above.
              return _SynchronizerOutcome.advance;
            case _DirectiveAction.deferRetry:
              _scheduleFallbackRetry(result.fdv1FallbackTtl, resolve);
              continue;
            case _DirectiveAction.none:
              break;
          }
        }
        if (outcome.isCompleted) break;

        // Check every deadline against the current time.
        final now = _now();
        _sourceManager.unparkExpiredSynchronizers();
        final recoveryJustMet =
            !recoveryMet && recoveryTime != null && !now.isBefore(recoveryTime);
        final fallbackJustMet =
            !fallbackMet && fallbackTime != null && !now.isBefore(fallbackTime);
        recoveryMet = recoveryMet || recoveryJustMet;
        fallbackMet = fallbackMet || fallbackJustMet;

        // Recovery takes precedence over fallback.
        if (recoveryMet &&
            _sourceManager.hasMorePreferredAvailableSynchronizer) {
          _logger.info('Recovery condition fired; returning to the primary '
              'synchronizer.');
          return _SynchronizerOutcome.recover;
        }
        if (fallbackMet && _sourceManager.hasOtherAvailableSynchronizer) {
          _logger.warn('Fallback condition fired; moving to the next '
              'synchronizer.');
          return _SynchronizerOutcome.advance;
        }

        // Keep running this synchronizer.
        if (fallbackJustMet) {
          _logger.info('Fallback condition met, but no other synchronizer is '
              'available; continuing with this one.');
        }
        if (recoveryJustMet) {
          _logger.info('Recovery condition met, but no more-preferred '
              'synchronizer is available; continuing with this one.');
        }
      }
      final decision = await outcome.future;
      return _closed ? _SynchronizerOutcome.stop : decision;
    } catch (err) {
      if (_closed) return _SynchronizerOutcome.stop;
      // An error while running the synchronizer parks it.
      _logger.error('Error running a synchronizer: ${err.runtimeType}');
      _statusManager.setErrorByKind(
          ErrorKind.unknown, 'Error running a synchronizer');
      _parkCurrentSynchronizer(err.runtimeType.toString());
      return _SynchronizerOutcome.parked;
    } finally {
      _resolveCurrentOutcome = null;
      unawaited(results.cancel());
      synchronizer.close();
    }
  }

  /// The earliest of [times] that is not null, or null if every one is null.
  static DateTime? _earliest(Iterable<DateTime?> times) {
    DateTime? earliest;
    for (final time in times) {
      if (time != null && (earliest == null || time.isBefore(earliest))) {
        earliest = time;
      }
    }
    return earliest;
  }
}
