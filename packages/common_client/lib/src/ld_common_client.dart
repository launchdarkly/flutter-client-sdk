import 'dart:async';

import 'package:meta/meta.dart';
import 'package:launchdarkly_dart_common/launchdarkly_dart_common.dart';

import '../src/config/common_platform.dart';
import '../src/flag_manager/flag_updater.dart';
import 'config/data_source_config.dart';
import 'config/defaults/credential_type.dart';
import 'config/defaults/default_config.dart';
import 'connection_mode.dart';
import 'fdv2_connection_mode.dart';
import 'offline_detail.dart';
import 'resolved_connection_mode.dart';
import 'context_modifiers/anonymous_context_modifier.dart';
import 'context_modifiers/context_modifier.dart';
import 'context_modifiers/env_context_modifier.dart';
import 'hooks/hook.dart';
import 'hooks/hook_runner.dart';
import 'data_sources/data_manager.dart';
import 'data_sources/data_source.dart';
import 'data_sources/data_source_event_handler.dart';
import 'data_sources/fdv2/built_in_modes.dart';
import 'data_sources/fdv2/data_system.dart';
import 'data_sources/data_source_manager.dart';
import 'data_sources/data_source_status.dart';
import 'data_sources/data_source_status_manager.dart';
import 'data_sources/null_data_source.dart';
import 'data_sources/polling_data_source.dart';
import 'data_sources/streaming_data_source.dart';
import 'flag_manager/flag_manager.dart';
import 'ld_common_config.dart';
import 'persistence/persistence.dart';
import 'persistence/validating_persistence.dart';

/// Enumeration of method names used to identify the originating method of a
/// hook invocation.
enum VariationMethodNames {
  boolVariation('boolVariation'),
  boolVariationDetail('boolVariationDetail'),
  intVariation('intVariation'),
  intVariationDetail('intVariationDetail'),
  doubleVariation('doubleVariation'),
  doubleVariationDetail('doubleVariationDetail'),
  stringVariation('stringVariation'),
  stringVariationDetail('stringVariationDetail'),
  jsonVariation('jsonVariation'),
  jsonVariationDetail('jsonVariationDetail');

  final String _value;

  const VariationMethodNames(this._value);

  @override
  String toString() {
    return _value;
  }
}

const _invalidContextMessage =
    'LDClient was provided an invalid context. The context will be ignored. Existing flags will be used for evaluations until identify is called with a valid context.';

/// Base class used for all identify results. Using a sealed class allows for
/// exhaustive matching the the return from identify operations.
sealed class IdentifyResult {}

/// The identify has been completed. Either the identify completed with
/// cached data, or new data was fetched from LaunchDarkly. It is also the
/// result if a later identify ends the wait.
final class IdentifyComplete implements IdentifyResult {
  IdentifyComplete();
}

/// The identify has been superseded. Multiple identify calls were outstanding
/// and this one has been cancelled.
final class IdentifySuperseded implements IdentifyResult {}

/// The identify operation encountered an error and will not complete.
final class IdentifyError implements IdentifyResult {
  /// The error which prevented the identify from completing.
  final Object error;

  IdentifyError(this.error);
}

typedef DataSourceFactoriesFn = Map<ConnectionMode, DataSourceFactory> Function(
    LDCommonConfig config, LDLogger logger, HttpProperties httpProperties);

/// Builds the FDv1 streaming and polling data source factories from the
/// client configuration.
@visibleForTesting
Map<ConnectionMode, DataSourceFactory> defaultDataSourceFactories(
    LDCommonConfig config, LDLogger logger, HttpProperties httpProperties) {
  final useReport = config.dataSourceConfig.useReport;
  final withReasons = config.dataSourceConfig.evaluationReasons;

  final foregroundPollingConfig = PollingDataSourceConfig(
      useReport: useReport,
      withReasons: withReasons,
      pollingInterval: config.dataSourceConfig.polling.pollingInterval);

  DataSource streaming(LDContext context) {
    return StreamingDataSource(
        credential: config.sdkCredential,
        context: context,
        endpoints: config.serviceEndpoints,
        logger: logger,
        dataSourceConfig: StreamingDataSourceConfig(
            useReport: useReport, withReasons: withReasons),
        pollingDataSourceConfig: foregroundPollingConfig,
        httpProperties: httpProperties,
        eventSource: config.eventSource);
  }

  return {
    ConnectionMode.streaming: streaming,
    ConnectionMode.polling: (LDContext context) {
      return PollingDataSource(
          credential: config.sdkCredential,
          context: context,
          endpoints: config.serviceEndpoints,
          logger: logger,
          dataSourceConfig: foregroundPollingConfig,
          httpProperties: httpProperties);
    },
  };
}

/// Background factory is SDK-managed; it always uses the built-in
/// reduced-frequency polling configuration. Customizing the background
/// factory is intentionally not exposed via [DataSourceFactoriesFn].
DataSourceFactory _backgroundFactory(
    LDCommonConfig config, LDLogger logger, HttpProperties httpProperties) {
  final backgroundPollingConfig = PollingDataSourceConfig(
      useReport: config.dataSourceConfig.useReport,
      withReasons: config.dataSourceConfig.evaluationReasons,
      pollingInterval: BuiltInModes.defaultBackgroundPollInterval);
  return (LDContext context) {
    return PollingDataSource(
        credential: config.sdkCredential,
        context: context,
        endpoints: config.serviceEndpoints,
        logger: logger,
        dataSourceConfig: backgroundPollingConfig,
        httpProperties: httpProperties);
  };
}

/// Translate the public, FDv1-keyed factory map (optionally with a custom
/// override via [DataSourceFactoriesFn]) into the FDv2-keyed map consumed by
/// [DataSourceManager], adding the SDK-managed background factory.
Map<FDv2ConnectionMode, DataSourceFactory> _composeFactoriesForManager({
  required Map<ConnectionMode, DataSourceFactory> fdv1Factories,
  required DataSourceFactory backgroundFactory,
}) {
  return {
    if (fdv1Factories[ConnectionMode.streaming] case final f?)
      const FDv2Streaming(): f,
    if (fdv1Factories[ConnectionMode.polling] case final f?)
      const FDv2Polling(): f,
    const FDv2Background(): backgroundFactory,
  };
}

typedef EventProcessorFactory = EventProcessor Function(
    {required LDLogger logger,
    required bool indexEvents,
    required int eventCapacity,
    required Duration flushInterval,
    required HttpClient client,
    required String analyticsEventsPath,
    required String diagnosticEventsPath,
    required ServiceEndpoints endpoints,
    required Duration diagnosticRecordingInterval,
    required bool allAttributesPrivate,
    required Set<AttributeReference> globalPrivateAttributes,
    DiagnosticsManager? diagnosticsManager});

EventProcessor _defaultEventProcessorFactory(
    {required LDLogger logger,
    required bool indexEvents,
    required int eventCapacity,
    required Duration flushInterval,
    required HttpClient client,
    required String analyticsEventsPath,
    required String diagnosticEventsPath,
    required ServiceEndpoints endpoints,
    required Duration diagnosticRecordingInterval,
    required bool allAttributesPrivate,
    required Set<AttributeReference> globalPrivateAttributes,
    DiagnosticsManager? diagnosticsManager}) {
  return DefaultEventProcessor(
      logger: logger,
      indexEvents: indexEvents,
      eventCapacity: eventCapacity,
      flushInterval: flushInterval,
      client: client,
      analyticsEventsPath: analyticsEventsPath,
      diagnosticEventsPath: diagnosticEventsPath,
      diagnosticsManager: diagnosticsManager,
      endpoints: endpoints,
      allAttributesPrivate: allAttributesPrivate,
      globalPrivateAttributes: globalPrivateAttributes,
      diagnosticRecordingInterval: diagnosticRecordingInterval);
}

final class LDCommonClient {
  final LDCommonConfig _config;
  final Persistence _persistence;
  final LDLogger _logger;
  final FlagManager _flagManager;
  final DataSourceStatusManager _dataSourceStatusManager;
  final LDContext _initialUndecoratedContext;
  final DiagnosticSdkData _sdkData;
  final CommonPlatform _platform;

  late final DataSourceManager _dataSourceManager;

  /// Owns the per-protocol identify strategy (cache load + resolution).
  /// Selected from [_config.dataSystem]: FDv2 when a data system is
  /// configured, otherwise FDv1.
  late final DataManager _dataManager;
  late final EnvironmentReport _envReport;
  late final AsyncSingleQueue<void> _identifyQueue = AsyncSingleQueue();
  late final DataSourceFactoriesFn _dataSourceFactories;

  // Modifications will happen in the order they are specified in this list.
  // If there are cross-dependent modifiers, then this must be considered.
  late final List<ContextModifier> _modifiers;

  final EventProcessorFactory _eventProcessorFactory;

  /// The event processor is not constructed during LDCommonClient construction
  /// because it requires the HTTP properties which must be determined
  /// asynchronously.
  ///
  /// We could consider changing the http client setup to a factory that
  /// can be set later. This would remove the conditional invocations
  /// required by making this optional.
  EventProcessor? _eventProcessor;

  // During startup the _context will be invalid until the identify process
  // is complete.
  LDContext _context = LDContextBuilder().build();

  late final HookRunner _hookRunner;

  bool _eventSendingEnabled = true;
  bool _networkAvailable = true;

  Completer<IdentifyResult>? _startCompleter;
  Future<IdentifyResult>? _startFuture;

  /// Completes to end the wait of the latest identify or start.
  Completer<void>? _identifyCancellation;

  Stream<DataSourceStatus> get dataSourceStatusChanges {
    return _dataSourceStatusManager.changes;
  }

  DataSourceStatus get dataSourceStatus => _dataSourceStatusManager.status;

  Stream<FlagsChangedEvent> get flagChanges {
    return _flagManager.changes;
  }

  LDCommonClient(LDCommonConfig commonConfig, CommonPlatform platform,
      LDContext context, DiagnosticSdkData sdkData,
      {DataSourceFactoriesFn? dataSourceFactories,
      EventProcessorFactory? eventProcessorFactory,
      List<Hook>? hooks})
      : _config = commonConfig,
        _platform = platform,
        _persistence = ValidatingPersistence(
            persistence: platform.persistence ?? InMemoryPersistence(),
            logger: commonConfig.logger),
        _logger = commonConfig.logger,
        _flagManager = FlagManager(
            sdkKey: commonConfig.sdkCredential,
            maxCachedContexts: commonConfig.persistence.maxCachedContexts,
            logger: commonConfig.logger,
            persistence: platform.persistence),
        _dataSourceStatusManager = DataSourceStatusManager(),
        _initialUndecoratedContext = context,
        // Data source factories is primarily a mechanism for testing.
        _dataSourceFactories =
            dataSourceFactories ?? defaultDataSourceFactories,
        _eventProcessorFactory =
            eventProcessorFactory ?? _defaultEventProcessorFactory,
        _sdkData = sdkData {
    _hookRunner = HookRunner(_logger, hooks ?? []);
    final dataSourceEventHandler = DataSourceEventHandler(
        flagManager: _flagManager,
        statusManager: _dataSourceStatusManager,
        logger: _logger);

    _dataSourceManager = DataSourceManager(
        startingMode: _config.offline
            ? ConnectionMode.offline
            // Under the FDv2 data system the connection mode is governed by
            // the data system configuration (and the connection manager),
            // not the FDv1 data source options; start in streaming and let
            // that machinery resolve the effective mode.
            : _config.dataSystem != null
                ? ConnectionMode.streaming
                : _config.dataSourceConfig.initialConnectionMode,
        statusManager: _dataSourceStatusManager,
        dataSourceEventHandler: dataSourceEventHandler,
        logger: _logger);

    if (_config.offline) {
      _dataSourceStatusManager.setOffline();
    }
  }

  Future<EnvironmentReport> _makeEnvironmentReport() async {
    final reporterBuilder = PrioritizedEnvReportBuilder();
    // The configured application info needs a valid application ID. Without
    // one, the configured info is not used, and the platform layer supplies
    // the application info if automatic attributes are on.
    var configuredApplicationInfo = _config.applicationInfo;
    if (configuredApplicationInfo != null &&
        configuredApplicationInfo.applicationId == null) {
      _logger.info('A valid applicationId was not provided, so the configured '
          'application info is not used.');
      configuredApplicationInfo = null;
    }
    reporterBuilder.setConfigLayer(ConcreteEnvReporter(
        applicationInfo: Future.value(configuredApplicationInfo),
        osInfo: Future.value(null),
        deviceInfo: Future.value(null),
        locale: Future.value(null)));
    if (_config.autoEnvAttributes == AutoEnvAttributes.enabled) {
      reporterBuilder.setPlatformLayer(_platform.platformEnvReporter);
    }
    return await reporterBuilder.build();
  }

  Future<HttpProperties> _makeHttpProperties() async {
    final appInfo = _envReport.applicationInfo;
    final additionalHeaders = <String, String>{};

    if (appInfo != null) {
      if (appInfo.applicationId == null) {
        // indicates ID was dropped at some point
        _logger.info('A valid applicationId was not provided.');
      }
      additionalHeaders.addAll(appInfo.asHeaderMap());
    }

    final userAgentString = '${_sdkData.name}/${_sdkData.version}';

    additionalHeaders.addAll(DefaultConfig.credentialConfig
        .baseHeaders(_config.sdkCredential, userAgentString));

    return _config.httpProperties.withHeaders(additionalHeaders);
  }

  Future<LDContext> _decorateContext(LDContext context) =>
      _modifiers.asyncReduce(
          (reducer, accumulator) async => await reducer.decorate(accumulator),
          context);

  /// This instructs the SDK to start connecting to LaunchDarkly. Ideally
  /// this is called before any other methods. Variation calls before the SDK
  /// has been started, or after starting but before initialization is complete,
  /// will return default values.
  ///
  /// If the return value is true, then the SDK has initialized, if false
  /// then the SDK has encountered an unrecoverable error.
  Future<bool> start({bool waitForNetworkResults = false}) {
    if (_startFuture != null) {
      return _startFuture!.then(_mapIdentifyStart);
    }
    _startCompleter = Completer<IdentifyResult>();
    _startFuture = _startCompleter!.future;

    Function(IdentifyResult)? afterIdentify;
    final cancellation = Completer<void>();
    _identifyCancellation = cancellation;

    // The setup of modifiers and other items must be done in the identify
    // queue to ensure that identifies cannot be done without those items
    // having been set resulting in a crash.
    _identifyQueue.execute(() async {
      await _startInternal();

      await _identifyInternal(_initialUndecoratedContext, (cb) {
        afterIdentify = cb;
      },
          waitForNetworkResults: waitForNetworkResults,
          cancelled: cancellation.future);
    }).then((res) {
      final identifyResult = _mapIdentifyResult(res);
      afterIdentify?.call(identifyResult);
      _startCompleter!.complete(identifyResult);
    });

    return _startFuture!.then(_mapIdentifyStart);
  }

  bool _mapIdentifyStart(IdentifyResult result) {
    switch (result) {
      case IdentifyComplete():
        return true;
      case IdentifySuperseded():
        // This case does not happen because of the queue configuration. First
        // item in the queue will always be the start identify and it will
        // always be executed.
        _logger.error(
            'Identify was superseded, this represents a logic error in the SDK '
            'implementation. Please file a bug report.');
        continue error; // Simulate fallthrough.
      error:
      case IdentifyError():
        return false;
    }
  }

  Future<void> _startInternal() async {
    // TODO: Do we start the process when we create the client, and provide
    // a way to know when it completes? Or do we not even start it as we
    // are doing here.
    _envReport = await _makeEnvironmentReport();

    // set up context modifiers, adding the auto env modifier if turned on
    _modifiers = [AnonymousContextModifier(_persistence, _logger)];
    if (_config.autoEnvAttributes == AutoEnvAttributes.enabled) {
      _modifiers.add(
          AutoEnvContextModifier(_envReport, _persistence, _config.logger));
    }

    final httpProperties = await _makeHttpProperties();

    if (!_config.events.disabled && !_config.offline) {
      final osInfo = _envReport.osInfo;
      DiagnosticsManager? diagnosticsManager = _makeDiagnosticsManager(osInfo);

      _eventProcessor = _eventProcessorFactory(
          logger: _logger,
          indexEvents: false,
          eventCapacity: _config.events.eventCapacity,
          flushInterval: _config.events.flushInterval,
          client: HttpClient(httpProperties: httpProperties),
          analyticsEventsPath: DefaultConfig.eventPaths
              .getAnalyticEventsPath(_config.sdkCredential),
          diagnosticEventsPath: DefaultConfig.eventPaths
              .getDiagnosticEventsPath(_config.sdkCredential),
          diagnosticsManager: diagnosticsManager,
          endpoints: _config.serviceEndpoints,
          allAttributesPrivate: _config.allAttributesPrivate,
          globalPrivateAttributes: _config.globalPrivateAttributes
              .map((item) => AttributeReference(item))
              .where((ref) => ref.valid)
              .toSet(),
          diagnosticRecordingInterval:
              _config.events.diagnosticRecordingInterval);
    }

    _updateEventSendingState();

    if (!_config.offline) {
      if (_config.dataSystem case final dataSystemConfig?) {
        final dataSystem = FDv2DataSystem(
          config: dataSystemConfig,
          credential: _config.sdkCredential,
          logger: _logger,
          httpProperties: httpProperties,
          serviceEndpoints: _config.serviceEndpoints,
          withReasons: _config.dataSourceConfig.evaluationReasons,
          defaultPollingInterval:
              _config.dataSourceConfig.polling.pollingInterval,
          statusManager: _dataSourceStatusManager,
          cachedFlagsReader: _flagManager.readCached,
          eventSource: _config.eventSource,
        );
        _dataSourceManager.setFactories(dataSystem.buildFactories());
        // FDv2 loads the cache through its pipeline and clears the held
        // selector on a context change.
        _dataManager =
            FDv2DataManager(_dataSourceManager, dataSystem.clearSelector);
      } else {
        _dataSourceManager.setFactories(_composeFactoriesForManager(
          fdv1Factories: _dataSourceFactories(_config, _logger, httpProperties),
          backgroundFactory:
              _backgroundFactory(_config, _logger, httpProperties),
        ));
        // FDv1 loads the cache imperatively at identify.
        _dataManager = FDv1DataManager(_dataSourceManager, _flagManager);
      }
    } else {
      DataSource nullSource(LDContext _) => NullDataSource();
      _dataSourceManager.setFactories({
        const FDv2Streaming(): nullSource,
        const FDv2Polling(): nullSource,
        const FDv2Background(): nullSource,
      });
      // Fully offline serves cached flags directly at identify; the data
      // manager is not exercised, but assign one so the field is set.
      _dataManager = FDv1DataManager(_dataSourceManager, _flagManager);
    }
  }

  DiagnosticsManager? _makeDiagnosticsManager(OsInfo? osInfo) {
    final diagnosticsManager = _config.events.diagnosticOptOut
        ? null
        : DiagnosticsManager(
            credential: _config.sdkCredential,
            sdkData: _sdkData,
            platformData: DiagnosticPlatformData(
              name: 'Dart',
              osName: osInfo?.name,
              osVersion: osInfo?.version,
            ),
            configData: DiagnosticConfigData(
                customBaseUri: _config.serviceEndpoints.polling !=
                    _config.serviceEndpoints.defaultPolling,
                customStreamUri: _config.serviceEndpoints.streaming !=
                    _config.serviceEndpoints.streaming,
                eventsCapacity: _config.events.eventCapacity,
                connectTimeoutMillis:
                    _config.httpProperties.connectTimeout.inMilliseconds,
                eventsFlushIntervalMillis:
                    _config.events.flushInterval.inMilliseconds,
                pollingIntervalMillis: _config
                    .dataSourceConfig.polling.pollingInterval.inMilliseconds,
                // TODO: If made dynamic, then needs implemented.
                reconnectTimeoutMillis: 1000,
                // For now disabled means polling is enabled. When dynamic
                // switching is added, then this can potentially just return
                // `false`.
                streamingDisabled:
                    _config.dataSourceConfig.initialConnectionMode ==
                        ConnectionMode.polling,
                offline: _config.offline,
                allAttributesPrivate: _config.allAttributesPrivate,
                diagnosticRecordingIntervalMillis:
                    _config.events.diagnosticRecordingInterval.inMilliseconds,
                useReport: _config.dataSourceConfig.useReport,
                evaluationReasonsRequested:
                    _config.dataSourceConfig.evaluationReasons));
    return diagnosticsManager;
  }

  /// Triggers immediate sending of pending events to LaunchDarkly.
  ///
  /// Note that the future completes after the native SDK is requested to perform a flush, not when the said flush completes.
  Future<void> flush() async {
    await _eventProcessor?.flush();
  }

  /// Changes the active context.
  ///
  /// When the context is changed, the SDK will load flag values for the context from a local cache if available, while
  /// initiating a connection to retrieve the most current flag values. An event will be queued to be sent to the service
  /// containing the public [LDContext] fields for indexing on the dashboard.
  Future<IdentifyResult> identify(LDContext context,
      {bool waitForNetworkResults = false}) async {
    if (_startFuture == null) {
      const message =
          'Identify called before SDK has been started. Start the SDK before '
          'attempting to identify additional contexts.';
      _logger.warn(message);
      return IdentifyError(Exception(message));
    }
    if (!context.valid) {
      _logger.warn(_invalidContextMessage);
      return IdentifyError(Exception(_invalidContextMessage));
    }
    // End the wait of the previous identify or start.
    _identifyCancellation?.complete();
    final cancellation = Completer<void>();
    _identifyCancellation = cancellation;
    Function(IdentifyResult)? afterRunner;
    final res = await _identifyQueue.execute(() async {
      await _identifyInternal(context, (cb) {
        afterRunner = cb;
      },
          waitForNetworkResults: waitForNetworkResults,
          cancelled: cancellation.future);
    });
    final identifyResult = _mapIdentifyResult(res);
    afterRunner?.call(identifyResult);
    return identifyResult;
  }

  IdentifyResult _mapIdentifyResult(TaskResult<void> res) {
    switch (res) {
      case TaskComplete<void>():
        return IdentifyComplete();
      case TaskShed<void>():
        return IdentifySuperseded();
      case TaskError<void>(error: var error):
        return IdentifyError(error);
    }
  }

  Future<void> _identifyInternal(
      LDContext context, Function(Function(IdentifyResult)) hookCallback,
      {bool waitForNetworkResults = false,
      required Future<void> cancelled}) async {
    if (!context.valid) {
      _logger.warn(_invalidContextMessage);
      throw Exception(_invalidContextMessage);
    }

    // Stop waiting for decoration if the identify is cancelled.
    final decorated = await Future.any([
      _decorateContext(context),
      cancelled.then((_) => null),
    ]);
    if (decorated == null) {
      return;
    }
    _context = decorated;
    final afterIdentify = _hookRunner.identify(_context);
    hookCallback(afterIdentify);

    _eventProcessor?.processIdentifyEvent(IdentifyEvent(context: _context));

    if (_config.offline) {
      // Fully offline: there is no data source to run, so load the cache
      // directly to serve flags. (Distinct from the offline connection
      // mode, whose pipeline loads the cache for the FDv2 data system.)
      await _flagManager.loadCached(_context, cancelled: cancelled);
      return;
    }

    return _dataManager.identify(_context,
        waitForNetworkResults: waitForNetworkResults, cancelled: cancelled);
  }

  /// Returns the value of flag [flagKey] for the current context as a bool.
  ///
  /// Will return the provided [defaultValue] if the flag is missing, not a bool, or if some error occurs.
  bool boolVariation(String flagKey, bool defaultValue) {
    return _hookRunner
        .withEvaluation(
          flagKey,
          _context,
          LDValue.ofBool(defaultValue),
          VariationMethodNames.boolVariation,
          () => _variationInternal(flagKey, LDValue.ofBool(defaultValue),
              isDetailed: false, type: LDValueType.boolean),
          environmentId: _flagManager.environmentId,
        )
        .value
        .booleanValue();
  }

  /// Returns the value of flag [flagKey] for the current context as a bool, along with information about the resultant value.
  ///
  /// See [LDEvaluationDetail] for more information on the returned value. Note that [DataSourceConfig.evaluationReasons]
  /// must have been set to `true` to request the additional evaluation information from the backend.
  LDEvaluationDetail<bool> boolVariationDetail(
      String flagKey, bool defaultValue) {
    final ldValueVariation = _hookRunner.withEvaluation(
      flagKey,
      _context,
      LDValue.ofBool(defaultValue),
      VariationMethodNames.boolVariationDetail,
      () => _variationInternal(flagKey, LDValue.ofBool(defaultValue),
          isDetailed: true, type: LDValueType.boolean),
      environmentId: _flagManager.environmentId,
    );

    return LDEvaluationDetail(ldValueVariation.value.booleanValue(),
        ldValueVariation.variationIndex, ldValueVariation.reason);
  }

  /// Returns the value of flag [flagKey] for the current context as an int.
  ///
  /// Will return the provided [defaultValue] if the flag is missing, not a number, or if some error occurs.
  int intVariation(String flagKey, int defaultValue) {
    return _hookRunner
        .withEvaluation(
          flagKey,
          _context,
          LDValue.ofNum(defaultValue),
          VariationMethodNames.intVariation,
          () => _variationInternal(flagKey, LDValue.ofNum(defaultValue),
              isDetailed: false, type: LDValueType.number),
          environmentId: _flagManager.environmentId,
        )
        .value
        .intValue();
  }

  /// Returns the value of flag [flagKey] for the current context as an int, along with information about the resultant value.
  ///
  /// See [LDEvaluationDetail] for more information on the returned value. Note that [DataSourceConfig.evaluationReasons]
  /// must have been set to `true` to request the additional evaluation information from the backend.
  LDEvaluationDetail<int> intVariationDetail(String flagKey, int defaultValue) {
    final ldValueVariation = _hookRunner.withEvaluation(
      flagKey,
      _context,
      LDValue.ofNum(defaultValue),
      VariationMethodNames.intVariationDetail,
      () => _variationInternal(flagKey, LDValue.ofNum(defaultValue),
          isDetailed: true, type: LDValueType.number),
      environmentId: _flagManager.environmentId,
    );

    return LDEvaluationDetail(ldValueVariation.value.intValue(),
        ldValueVariation.variationIndex, ldValueVariation.reason);
  }

  /// Returns the value of flag [flagKey] for the current context as a double.
  ///
  /// Will return the provided [defaultValue] if the flag is missing, not a number, or if some error occurs.
  double doubleVariation(String flagKey, double defaultValue) {
    return _hookRunner
        .withEvaluation(
          flagKey,
          _context,
          LDValue.ofNum(defaultValue),
          VariationMethodNames.doubleVariation,
          () => _variationInternal(flagKey, LDValue.ofNum(defaultValue),
              isDetailed: false, type: LDValueType.number),
          environmentId: _flagManager.environmentId,
        )
        .value
        .doubleValue();
  }

  /// Returns the value of flag [flagKey] for the current context as a double, along with information about the resultant value.
  ///
  /// See [LDEvaluationDetail] for more information on the returned value. Note that [DataSourceConfig.evaluationReasons]
  /// must have been set to `true` to request the additional evaluation information from the backend.
  LDEvaluationDetail<double> doubleVariationDetail(
      String flagKey, double defaultValue) {
    final ldValueVariation = _hookRunner.withEvaluation(
      flagKey,
      _context,
      LDValue.ofNum(defaultValue),
      VariationMethodNames.doubleVariationDetail,
      () => _variationInternal(flagKey, LDValue.ofNum(defaultValue),
          isDetailed: true, type: LDValueType.number),
      environmentId: _flagManager.environmentId,
    );

    return LDEvaluationDetail(ldValueVariation.value.doubleValue(),
        ldValueVariation.variationIndex, ldValueVariation.reason);
  }

  /// Returns the value of flag [flagKey] for the current context as a string.
  ///
  /// Will return the provided [defaultValue] if the flag is missing, not a string, or if some error occurs.
  String stringVariation(String flagKey, String defaultValue) {
    return _hookRunner
        .withEvaluation(
          flagKey,
          _context,
          LDValue.ofString(defaultValue),
          VariationMethodNames.stringVariation,
          () => _variationInternal(flagKey, LDValue.ofString(defaultValue),
              isDetailed: false, type: LDValueType.string),
          environmentId: _flagManager.environmentId,
        )
        .value
        .stringValue();
  }

  //
  /// Returns the value of flag [flagKey] for the current context as a string, along with information about the resultant value.
  ///
  /// See [LDEvaluationDetail] for more information on the returned value. Note that [DataSourceConfig.evaluationReasons]
  /// must have been set to `true` to request the additional evaluation information from the backend.
  LDEvaluationDetail<String> stringVariationDetail(
      String flagKey, String defaultValue) {
    final ldValueVariation = _hookRunner.withEvaluation(
      flagKey,
      _context,
      LDValue.ofString(defaultValue),
      VariationMethodNames.stringVariationDetail,
      () => _variationInternal(flagKey, LDValue.ofString(defaultValue),
          isDetailed: true, type: LDValueType.string),
      environmentId: _flagManager.environmentId,
    );

    return LDEvaluationDetail(ldValueVariation.value.stringValue(),
        ldValueVariation.variationIndex, ldValueVariation.reason);
  }

  /// Returns the value of flag [flagKey] for the current context as an [LDValue].
  ///
  /// Will return the provided [defaultValue] if the flag is missing, has no value, or if some error occurs.
  LDValue jsonVariation(String flagKey, LDValue defaultValue) {
    return _hookRunner
        .withEvaluation(
          flagKey,
          _context,
          defaultValue,
          VariationMethodNames.jsonVariation,
          () => _variationInternal(flagKey, defaultValue, isDetailed: false),
          environmentId: _flagManager.environmentId,
        )
        .value;
  }

  /// Returns the value of flag [flagKey] for the current context as an [LDValue], along with information about the resultant value.
  ///
  /// See [LDEvaluationDetail] for more information on the returned value. Note that [DataSourceConfig.evaluationReasons]
  /// must have been set to `true` to request the additional evaluation information from the backend.
  LDEvaluationDetail<LDValue> jsonVariationDetail(
      String flagKey, LDValue defaultValue) {
    return _hookRunner.withEvaluation(
      flagKey,
      _context,
      defaultValue,
      VariationMethodNames.jsonVariationDetail,
      () => _variationInternal(flagKey, defaultValue, isDetailed: true),
      environmentId: _flagManager.environmentId,
    );
  }

  LDEvaluationDetail<LDValue> _variationInternal(
      String flagKey, LDValue defaultValue,
      {required bool isDetailed, LDValueType? type, Set<String>? visited}) {
    final evalResult = _flagManager.get(flagKey);

    LDEvaluationDetail<LDValue> detail;

    if (evalResult != null && evalResult.flag != null) {
      final prerequisites = evalResult.flag!.prerequisites;
      if (prerequisites != null && prerequisites.isNotEmpty) {
        // Recurse on prerequisites to emulate prereq evaluations occurring with
        // desirable side effects such as events for prereqs.
        //
        // `visited` tracks the chain of prerequisite dependencies from the
        // top-level evaluation to (but not including) the current flag. It is
        // allocated lazily: variation calls on prereq-less flags allocate no
        // set. Once created it is shared for the rest of the walk via
        // add-before-recurse / remove-after-recurse in a finally block.
        final ancestors = visited ?? <String>{};
        ancestors.add(flagKey);
        try {
          for (final prereq in prerequisites) {
            if (ancestors.contains(prereq)) {
              // Cyclic edge: skip descent, continue with remaining
              // prerequisites at this level. The requested flag's value and
              // reason are unaffected.
              continue;
            }
            _variationInternal(prereq, LDValue.ofNull(),
                isDetailed: isDetailed, visited: ancestors);
          }
        } finally {
          ancestors.remove(flagKey);
        }
      }

      if (type == null || type == evalResult.flag!.detail.value.type) {
        detail = evalResult.flag!.detail;
      } else {
        detail = LDEvaluationDetail(defaultValue, null,
            LDEvaluationReason.error(errorKind: LDErrorKind.wrongType));
      }
    } else {
      detail = LDEvaluationDetail(
          defaultValue, null, LDEvaluationReason.flagNotFound());
    }

    _eventProcessor?.processEvalEvent(EvalEvent(
        flagKey: flagKey,
        defaultValue: defaultValue,
        evaluationDetail: detail,
        context: _context,
        // Include the reason when available if this is a detailed evaluation.
        withReason: isDetailed || (evalResult?.flag?.trackReason ?? false),
        trackEvent: evalResult?.flag?.trackEvents ?? false,
        debugEventsUntilDate: evalResult?.flag?.debugEventsUntilDate != null
            ? DateTime.fromMillisecondsSinceEpoch(
                evalResult!.flag!.debugEventsUntilDate!)
            : null,
        version: evalResult?.flag?.flagVersion ?? evalResult?.version));

    // When the flag has no value, the application gets the default value.
    // The evaluation event keeps the value of the flag.
    if (detail.value.type == LDValueType.nullType) {
      return LDEvaluationDetail(
          defaultValue, detail.variationIndex, detail.reason);
    }
    return detail;
  }

  /// Returns a map of all feature flags for the current context, without sending evaluation events to LaunchDarkly.
  ///
  /// The resultant map contains an entry for each known flag, the key being the flag's key and the value being its
  /// value as an [LDValue].
  Map<String, LDValue> allFlags() {
    final res = <String, LDValue>{};

    final allEvalResults = _flagManager.getAll();

    for (var MapEntry(key: flagKey, value: evalResult)
        in allEvalResults.entries) {
      if (evalResult.flag != null) {
        res[flagKey] = evalResult.flag!.detail.value;
      }
    }

    return res;
  }

  /// Set the connection mode the SDK should use.
  void setMode(ConnectionMode mode) {
    _dataSourceManager.setMode(switch (mode) {
      ConnectionMode.streaming => const ResolvedStreaming(),
      ConnectionMode.polling => const ResolvedPolling(),
      ConnectionMode.offline => const ResolvedOffline(OfflineSetOffline()),
    });
  }

  /// Set a resolved FDv2 connection mode the SDK should use.
  ///
  /// This method is not stable, and not subject to any backwards compatibility
  /// guarantees or semantic versioning. It is in early access. If you want
  /// access to this feature please join the EAP.
  /// https://launchdarkly.com/docs/sdk/features/data-saving-mode
  void setResolvedMode(ResolvedConnectionMode mode) {
    _dataSourceManager.setMode(mode);
  }

  void setNetworkAvailability(bool available) {
    if (_networkAvailable == available) {
      _logger.debug(
          'Network availability already in desired state. No changes made.');
      return;
    }
    _networkAvailable = available;
    _updateEventSendingState();
  }

  /// Enable or disable event sending. When disabling event sending it may
  /// be desirable to flush pending events. For instance in a mobile app
  /// on transition to the background. This flush attempt will only be made
  /// if the network is available.
  void setEventSendingEnabled(bool enabled, {bool flush = true}) {
    // The mode is not changing, so no action is required.
    if (_eventSendingEnabled == enabled) {
      _logger.debug('Event sending already in desired state. No changes made.');
      return;
    }

    if (!enabled && flush && _networkAvailable) {
      // The event processor will asynchronously start this and it will
      // not be interrupted by stopping the processor. Stopping it will just
      // stop all the timers, not any outstanding requests.
      _logger.debug('Flushing events on event disable transition.');
      _eventProcessor?.flush();
    }
    _eventSendingEnabled = enabled;
    _updateEventSendingState();
  }

  void _updateEventSendingState() {
    if (_eventProcessor == null) {
      // The event processor has not been created for the state to be set.
      return;
    }
    if (_eventSendingEnabled && _networkAvailable) {
      _logger.debug('Enabling event sending.');
      _eventProcessor?.start();
    } else {
      _logger.debug('Disabling event sending.');
      _eventProcessor?.stop();
    }
  }

  bool get offline =>
      _dataSourceStatusManager.status.state == DataSourceState.setOffline;

  /// Get the logger for the client. This is primarily intended for SDK wrappers
  /// and LaunchDarkly provided modules. It is not recommended that this
  /// instance is used for general purpose logging.
  LDLogger get logger => _logger;

  /// Add a hook to SDK instance.
  ///
  /// Hooks allow for the addition of SDK observability at specific points
  /// of execution.
  void addHook(Hook hook) {
    _hookRunner.addHook(hook);
  }

  /// Track custom events associated with the current context for data export or experimentation.
  ///
  /// The [eventName] is the key associated with the event or experiment. [data] is an optional parameter for additional
  /// data to include in the event for data export. [metricValue] can be used to record numeric metric for experimentation.
  /// If [metricValue] is NaN or infinite, then the event is not recorded.
  void track(String eventName, {LDValue? data, num? metricValue}) async {
    // NaN and infinity cannot be encoded as JSON, so such an event would cause
    // the whole event payload it is part of to be dropped.
    if (metricValue != null && !metricValue.isFinite) {
      _logger.warn('track called with a non-finite metric value for event '
          '"$eventName"; the event was not recorded');
      return;
    }

    _eventProcessor?.processCustomEvent(CustomEvent(
        key: eventName,
        context: _context,
        metricValue: metricValue,
        data: data));

    final trackContext = TrackSeriesContext.internal(
      key: eventName,
      context: _context,
      data: data,
      numericValue: metricValue,
    );
    _hookRunner.afterTrack(trackContext);
  }

  /// Permanently shuts down the client.
  ///
  /// It's not normally necessary to explicitly shut down the client.
  Future<void> close() async {
    await _eventProcessor?.flush();
    _eventProcessor?.stop();
    _dataSourceManager.stop();
    _dataSourceStatusManager.stop();
  }

  /// Check if the initialization process is complete.
  bool get initialized => _startCompleter?.isCompleted ?? false;

  /// Get the type of credential the SDK uses.
  CredentialType get credentialType =>
      DefaultConfig.credentialConfig.credentialType;
}
