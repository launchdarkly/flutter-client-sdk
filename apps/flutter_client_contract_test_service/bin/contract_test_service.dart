import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart' as widgets;
import 'package:connectivity_plus_platform_interface/connectivity_plus_platform_interface.dart';
import 'package:launchdarkly_dart_common/launchdarkly_dart_common.dart'
    as common;
import 'package:launchdarkly_flutter_client_sdk/launchdarkly_flutter_client_sdk.dart';
import 'package:openapi_base/openapi_base.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:test/scaffolding.dart';
import 'service_api.openapi.dart';

class TestApiImpl extends SdkTestApi {
  static const capabilities = [
    'client-side',
    'mobile',
    'strongly-typed',
    'context-type',
    'context-comparison',
    'service-endpoints',
    'tags',
    'client-independence',
    'context-comparison',
    'inline-context-all',
    'anonymous-redaction',
    'client-per-context-summaries',
    'client-prereq-events',
    'client-prereq-cycle-detection',
    'auto-env-attributes',
    'client-event-source-http-errors',
    'fdv1-fallback',
    'client-use-post',
    'evaluation-hooks',
    'track-hooks',
    'hook-environment-id',
    'polling-gzip',
    'diagnostic-events',
    'tls:verify-peer',
    'retry-conformance-fdv1-polling',
    'retry-conformance-fdv1-streaming',
    'retry-conformance-fdv2',
  ];

  static const clientUrlPrefix = '/client/';
  static const defaultWaitTimeMillis = 5000;

  final Map<int, LDClient> clientMap = {};
  var nextIdToGive = 0;

  // Shared by the test hooks of every client.
  final HttpClient hookHttpClient = HttpClient();

  StoppableProcessBase? process;

  @override
  // ignore: non_constant_identifier_names
  Future<GetResponse> Get() async {
    return GetResponse.response200(GetResponseBody200(
        name: 'flutter-client-sdk', capabilities: capabilities));
  }

  @override
  // ignore: non_constant_identifier_names
  Future<PostResponse> Post(PostSchema body) async {
    final startWaitTimeMillis =
        body.configuration?.startWaitTimeMs?.toInt() ?? defaultWaitTimeMillis;
    final mappedDataSystem = _mapDataSystem(
        body.configuration?.dataSystem?.toJson(),
        usePost: body.configuration?.clientSide?.usePost ?? false);
    final hookPostQueue = _HookPostQueue(hookHttpClient);
    final hooks = <Hook>[
      for (final hook in body.configuration?.hooks?.hooks ?? const [])
        if (hook.callbackUri case final callbackUri?)
          _TestHook(
              name: hook.name ?? '',
              callbackUri: Uri.parse(callbackUri),
              data: hook.data?.toJson() ?? const {},
              errors: hook.errors?.toJson() ?? const {},
              postQueue: hookPostQueue),
    ];
    final config = LDConfig(
      body.configuration?.credential ?? '',
      (body.configuration?.clientSide?.includeEnvironmentAttributes ?? false)
          ? AutoEnvAttributes.enabled
          : AutoEnvAttributes.disabled,
      applicationInfo: body.configuration?.tags?.applicationId != null
          ? ApplicationInfo(
              applicationId: body.configuration!.tags!.applicationId!,
              applicationVersion: body.configuration!.tags!.applicationVersion)
          : null,
      persistence: PersistenceConfig(maxCachedContexts: 0),
      serviceEndpoints: ServiceEndpoints.custom(
          polling: body.configuration?.polling?.baseUri ??
              body.configuration?.serviceEndpoints?.polling,
          streaming: body.configuration?.streaming?.baseUri ??
              body.configuration?.serviceEndpoints?.streaming,
          events: body.configuration?.events?.baseUri ??
              body.configuration?.serviceEndpoints?.events),
      dataSourceConfig: DataSourceConfig(
          initialConnectionMode: mappedDataSystem?.initialConnectionMode ??
              (body.configuration?.streaming != null
                  ? ConnectionMode.streaming
                  : ConnectionMode.polling),
          evaluationReasons: body.configuration?.clientSide?.evaluationReasons,
          useReport: body.configuration?.clientSide?.useReport),
      events: EventsConfig(
          eventCapacity: body.configuration?.events?.capacity?.toInt(),
          flushInterval: switch (body.configuration?.events?.flushIntervalMs) {
            final flushIntervalMs? =>
              Duration(milliseconds: flushIntervalMs.toInt()),
            null => null,
          },
          disabled: body.configuration?.events == null,
          diagnosticOptOut:
              !(body.configuration?.events?.enableDiagnostics ?? false)),
      allAttributesPrivate:
          body.configuration?.events?.allAttributesPrivate ?? false,
      globalPrivateAttributes:
          body.configuration?.events?.globalPrivateAttributes,
      dataSystem: mappedDataSystem?.config,
      hooks: hooks,
    );

    final configuration = body.configuration!;
    final clientSide = configuration.clientSide!;
    final initialContext = clientSide.initialContext!;
    final context = _flattenedListToContext(
        _serializedContextToFlattenedList(initialContext.toJson()));
    final client = LDClient(config, context);
    final started = client.start();
    try {
      await started.timeout(Duration(milliseconds: startWaitTimeMillis));
    } catch (error) {
      // ignore error
    }

    final clientId = nextIdToGive;
    nextIdToGive++;
    clientMap[clientId] = client;

    final Map<String, List<String>> headers = {};
    headers[HttpHeaders.locationHeader] = [
      clientUrlPrefix + clientId.toString()
    ];
    var response = PostResponse.response201();
    response.headers.addAll(headers);
    return response;
  }

  @override
  // ignore: non_constant_identifier_names
  Future<DeleteResponse> Delete() async {
    process?.stop(0);
    return DeleteResponse.response200();
  }

  @override
  Future<ClientIdDeleteResponse> clientIdDelete({required int id}) async {
    var client = clientMap[id];
    if (client != null) {
      client.close();
      return ClientIdDeleteResponse.response200();
    } else {
      return ClientIdDeleteResponse.response404();
    }
  }

  @override
  Future<ClientIdPostResponse> clientIdPost(Request body,
      {required int id}) async {
    final client = clientMap[id];
    if (client == null) {
      return ClientIdPostResponse.response404();
    }

    Response response;
    switch (body.command) {
      case 'identifyEvent':
        response = await _handleIdentifyEvent(client, body);
      case 'evaluate':
        response = _handleEvaluate(client, body);
      case 'evaluateAll':
        response = _handleEvaluateAll(client);
      case 'customEvent':
        response = _handleCustomEvent(client, body);
      case 'flushEvents':
        response = _handleFlushEvents(client);
      case 'contextBuild':
        response = _handleContextBuild(body);
      case 'contextConvert':
        response = _handleContextConvert(body);
      case 'contextComparison':
        response = _handleContextComparison(body);
      default:
        throw UnimplementedError();
    }

    return ClientIdPostResponse.response200(response);
  }

  Future<Response> _handleIdentifyEvent(LDClient client, Request body) async {
    final context = _flattenedListToContext(_serializedContextToFlattenedList(
        body.identifyEvent!.context!.toJson()));
    await client.identify(context);
    return Response();
  }

  Response _handleEvaluate(LDClient client, Request body) {
    final detailRequested = body.evaluate!.detail!;
    final flagKey = body.evaluate!.flagKey!;

    Response response;
    if (detailRequested) {
      switch (body.evaluate!.valueType) {
        case 'bool':
          final result = client.boolVariationDetail(
              flagKey, body.evaluate!['defaultValue'] as bool);
          response = _responseFromEvaluationDetail(LDEvaluationDetail(
              LDValue.ofBool(result.value),
              result.variationIndex,
              result.reason));
        case 'int':
          final result = client.intVariationDetail(
              flagKey, body.evaluate!['defaultValue'] as int);
          response = _responseFromEvaluationDetail(LDEvaluationDetail(
              LDValue.ofNum(result.value),
              result.variationIndex,
              result.reason));
        case 'double':
          final result = client.doubleVariationDetail(
              flagKey, body.evaluate!['defaultValue'] as double);
          response = _responseFromEvaluationDetail(LDEvaluationDetail(
              LDValue.ofNum(result.value),
              result.variationIndex,
              result.reason));
        case 'string':
          final result = client.stringVariationDetail(
              flagKey, body.evaluate!['defaultValue'] as String);
          response = _responseFromEvaluationDetail(LDEvaluationDetail(
              LDValue.ofString(result.value),
              result.variationIndex,
              result.reason));
        default:
          final evalDetail = client.jsonVariationDetail(
              flagKey,
              common.LDValueSerialization.fromJson(
                  body.evaluate!['defaultValue']));
          response = _responseFromEvaluationDetail(evalDetail);
      }
    } else {
      switch (body.evaluate!.valueType) {
        case 'bool':
          response = _responseFromEvaluation(LDValue.ofBool(client
              .boolVariation(flagKey, body.evaluate!['defaultValue'] as bool)));
        case 'int':
          response = _responseFromEvaluation(LDValue.ofNum(client.intVariation(
              flagKey, body.evaluate!['defaultValue'] as int)));
        case 'double':
          response = _responseFromEvaluation(LDValue.ofNum(
              client.doubleVariation(
                  flagKey, body.evaluate!['defaultValue'] as double)));
        case 'string':
          response = _responseFromEvaluation(LDValue.ofString(
              client.stringVariation(
                  flagKey, body.evaluate!['defaultValue'] as String)));
        default:
          response = _responseFromEvaluation(client.jsonVariation(
              flagKey,
              common.LDValueSerialization.fromJson(
                  body.evaluate!['defaultValue'])));
      }
    }

    return response;
  }

  Response _handleEvaluateAll(LDClient client) {
    return _responseFromEvaluateAll(client.allFlags());
  }

  Response _handleCustomEvent(LDClient client, Request body) {
    final eventKey = body.customEvent!.eventKey!;
    final data = common.LDValueSerialization.fromJson(
        body.customEvent!.toJson()['data']);
    final metric = body.customEvent!.metricValue;
    client.track(eventKey, data: data, metricValue: metric);
    return Response();
  }

  Response _handleFlushEvents(LDClient client) {
    client.flush();
    return Response();
  }

  Response _handleContextBuild(Request body) {
    LDContext context = _contextFromSingleOrMulti(body.contextBuild!);
    final response = Response();
    response['output'] = jsonEncode(
        common.LDContextSerialization.toJson(context, isEvent: false));
    return response;
  }

  Response _handleContextConvert(Request body) {
    final response = Response();
    dynamic decoded;
    try {
      decoded = jsonDecode(body.contextConvert!.input!);
      final context =
          _flattenedListToContext(_serializedContextToFlattenedList(decoded));
      if (context.valid) {
        response['output'] = jsonEncode(
            common.LDContextSerialization.toJson(context, isEvent: false));
      } else {
        response['error'] = 'Context was invalid.';
      }
    } catch (error) {
      response['error'] = error.toString();
    }
    return response;
  }

  Response _handleContextComparison(Request body) {
    final context1 =
        _buildContextForComparison(body.contextComparison!.context1!);
    final context2 =
        _buildContextForComparison(body.contextComparison!.context2!);
    final response = Response();

    response['equals'] = context1 == context2;
    return response;
  }

  /// Translates the harness `dataSystem` configuration block into the
  /// SDK's [DataSystemConfig] and an initial connection mode.
  ///
  /// Two shapes are supported, mirroring the harness:
  /// - `connectionModeConfig` with a map of mode name to mode definition
  ///   plus `initialConnectionMode`. The SDK overrides built-in modes
  ///   only, so a definition is applied when its name matches a built-in
  ///   ([ConnectionModeId]); other names are ignored.
  /// - Top-level `initializers`/`synchronizers` lists, which override the
  ///   built-in streaming mode.
  ///
  /// [usePost] is the harness `clientSide.usePost` flag. Under FDv2 it
  /// selects POST requests with the context in the body.
  ({DataSystemConfig config, ConnectionMode initialConnectionMode})?
      _mapDataSystem(Map<String, dynamic>? raw, {required bool usePost}) {
    if (raw == null) {
      return null;
    }

    // The FDv1 fallback is configured at the data-system level (a polling
    // config); it applies to whichever modes are built below.
    Fdv1FallbackConfig? parseFdv1Fallback() {
      if (raw['fdv1Fallback'] case final Map<String, dynamic> fallback) {
        return Fdv1FallbackConfig(
          pollInterval: fallback['pollIntervalMs'] != null
              ? Duration(
                  milliseconds: (fallback['pollIntervalMs'] as num).toInt())
              : null,
          endpoints: fallback['baseUri'] != null
              ? EndpointConfig(
                  pollingBaseUri: Uri.parse(fallback['baseUri'] as String))
              : null,
        );
      }
      return null;
    }

    final fdv1Fallback = parseFdv1Fallback();

    ModeDefinition translateMode(Map<String, dynamic> modeJson) {
      final initializers = <InitializerEntry>[];
      for (final entry in (modeJson['initializers'] as List<dynamic>? ?? [])) {
        final initializer = entry as Map<String, dynamic>;
        if (initializer['polling'] case final Map<String, dynamic> polling) {
          initializers.add(PollingInitializer(
              endpoints: EndpointConfig(
                  pollingBaseUri: polling['baseUri'] != null
                      ? Uri.parse(polling['baseUri'] as String)
                      : null)));
        }
      }

      final synchronizers = <SynchronizerEntry>[];
      for (final entry in (modeJson['synchronizers'] as List<dynamic>? ?? [])) {
        final synchronizer = entry as Map<String, dynamic>;
        if (synchronizer['streaming']
            case final Map<String, dynamic> streaming) {
          synchronizers.add(StreamingSynchronizer(
              initialReconnectDelay: streaming['initialRetryDelayMs'] != null
                  ? Duration(
                      milliseconds:
                          (streaming['initialRetryDelayMs'] as num).toInt())
                  : null,
              endpoints: EndpointConfig(
                  streamingBaseUri: streaming['baseUri'] != null
                      ? Uri.parse(streaming['baseUri'] as String)
                      : null)));
        } else if (synchronizer['polling']
            case final Map<String, dynamic> polling) {
          synchronizers.add(PollingSynchronizer(
              pollInterval: polling['pollIntervalMs'] != null
                  ? Duration(
                      milliseconds: (polling['pollIntervalMs'] as num).toInt())
                  : null,
              endpoints: EndpointConfig(
                  pollingBaseUri: polling['baseUri'] != null
                      ? Uri.parse(polling['baseUri'] as String)
                      : null)));
        }
      }

      return ModeDefinition(
          initializers: initializers,
          synchronizers: synchronizers,
          fdv1Fallback: fdv1Fallback);
    }

    ConnectionMode parseInitialMode(String? name) {
      return switch (name) {
        'polling' => ConnectionMode.polling,
        'offline' => ConnectionMode.offline,
        _ => ConnectionMode.streaming,
      };
    }

    ConnectionModeId? builtInModeId(String name) {
      return switch (name) {
        'streaming' => ConnectionModeId.streaming,
        'polling' => ConnectionModeId.polling,
        'background' => ConnectionModeId.background,
        'offline' => ConnectionModeId.offline,
        _ => null,
      };
    }

    if (raw['connectionModeConfig'] case final Map<String, dynamic> connMode) {
      final overrides = <ConnectionModeId, ModeDefinition>{};
      if (connMode['customConnectionModes']
          case final Map<String, dynamic> modes) {
        for (final entry in modes.entries) {
          if (builtInModeId(entry.key) case final id?) {
            overrides[id] = translateMode(entry.value as Map<String, dynamic>);
          }
        }
      }
      final initialModeName = connMode['initialConnectionMode'] as String?;
      return (
        config: DataSystemConfig(
          connectionModes: overrides,
          // Under the FDv2 data system the initial mode must be carried on
          // the data system config; the FDv1 initialConnectionMode is inert.
          initialConnectionMode:
              initialModeName == null ? null : builtInModeId(initialModeName),
          usePost: usePost,
        ),
        initialConnectionMode: parseInitialMode(initialModeName),
      );
    }

    if (raw['initializers'] != null || raw['synchronizers'] != null) {
      // Top-level source lists override the built-in streaming mode.
      return (
        config: DataSystemConfig(
            connectionModes: {ConnectionModeId.streaming: translateMode(raw)},
            usePost: usePost),
        initialConnectionMode: ConnectionMode.streaming,
      );
    }

    // Present but empty (or useDefaultDataSystem): FDv2 with built-in
    // modes.
    return (
      config: DataSystemConfig(usePost: usePost),
      initialConnectionMode: ConnectionMode.streaming,
    );
  }

  LDContext _contextFromSingleOrMulti(SingleOrMultiBuildContext input) {
    if (input.single != null) {
      return _flattenedListToContext(
          [_buildContextToFlattenedMap(input.single!)]);
    } else if (input.multi != null) {
      return _flattenedListToContext(
          input.multi!.map((it) => _buildContextToFlattenedMap(it)).toList());
    } else {
      throw UnsupportedError(
          'Expected a single or multi context, but neither were provided.');
    }
  }

  LDContext _buildContextForComparison(SingleOrMultiBuildContext input) {
    if (input.single != null) {
      final single = input.single!.toJson();
      final kind = single['kind'];
      final key = single['key'];
      final builder = common.LDContextBuilder();
      final singleAttributesBuilder = builder.kind(kind, key);
      _buildSingleAttributes(singleAttributesBuilder, single);
      return builder.build();
    } else if (input.multi != null) {
      final multi = input.multi!.toList();
      final builder = common.LDContextBuilder();
      for (var single in multi) {
        final kind = single['kind'] as String;
        final key = single['key'] as String?;

        final singleAttributesBuilder = builder.kind(kind, key);
        _buildSingleAttributes(singleAttributesBuilder, single.toJson());
      }
      return builder.build();
    } else {
      throw UnsupportedError(
          'Expected a single or multi context, but neither were provided.');
    }
  }

  void _buildSingleAttributes(
      common.LDAttributesBuilder singleAttributesBuilder,
      Map<String, dynamic> single) {
    final attributes = single['attributes'] as List<dynamic>?;
    final privateAttributes = single['privateAttributes'] as List<dynamic>?;
    if (attributes != null) {
      for (var item in attributes) {
        singleAttributesBuilder.setValue(
            item['name'], LDValue.ofDynamic(item['value']));
      }
    }
    if (privateAttributes != null) {
      for (var item in privateAttributes) {
        // We don't directly accept literals, so we use a song and dance here
        // to get something that should be a valid reference.
        if (item['literal']) {
          singleAttributesBuilder.addPrivateAttributes([
            AttributeReference.fromComponents(
                    common.AttributeReference.fromLiteral(item['value'])
                        .components)
                .redactionName
          ]);
        } else {
          singleAttributesBuilder.addPrivateAttributes([item['value']]);
        }
      }
    }
  }

  Response _responseFromEvaluationDetail(LDEvaluationDetail<LDValue> detail) {
    return Response.fromJson(
        common.LDEvaluationDetailSerialization.toJson(detail));
  }

  Response _responseFromEvaluation(LDValue value) {
    final response = Response();
    // A null evaluation result is omitted rather than set: the response
    // map rejects null values, and an absent key deserializes the same
    // as an explicit null on the harness side.
    if (common.LDValueSerialization.toJson(value) case final Object json) {
      response['value'] = json;
    }
    return response;
  }

  Response _responseFromEvaluateAll(Map<String, LDValue> allFlagsResult) {
    final response = Response();
    response['state'] = allFlagsResult.map((key, value) =>
        MapEntry(key, common.LDValueSerialization.toJson(value)));
    return response;
  }

  // Creates a map representing a single context from the ContextBuild command structure
  Map<String, dynamic> _buildContextToFlattenedMap(BuildContext input) {
    Map<String, dynamic> retMap = {};
    retMap['kind'] = input['kind'];
    retMap['key'] = input['key'];
    retMap['name'] = input['name'];
    retMap['anonymous'] = input['anonymous'];
    if (input['private'] != null) {
      retMap['_meta'] = {'privateAttributes': input['private']};
    }
    retMap.addAll(input['custom'] as Map<String, dynamic>? ?? {});
    return retMap;
  }

  // Creates a flat list of context map representations from the serialized JSON
  List<Map<String, dynamic>> _serializedContextToFlattenedList(
      Map<String, dynamic> json) {
    final retList = <Map<String, dynamic>>[];
    if (json['kind'] == 'multi') {
      for (final entry in json.entries) {
        if (entry.key == 'kind')
          continue; // ignore kind since it was multi and no longer useful

        final single = Map.of(entry.value as Map<String, dynamic>);
        single['kind'] = entry.key;
        retList.add(single);
      }
    } else {
      final single = Map.of(json);
      retList.add(single);
    }

    return retList;
  }

  // Creates a context from a flat list of single context maps.
  LDContext _flattenedListToContext(List<Map<String, dynamic>> flattened) {
    final builder = LDContextBuilder();

    for (final attributes in flattened) {
      final attrsBuilder =
          builder.kind(attributes['kind'] ?? 'user', attributes['key']);
      for (final a in attributes.entries) {
        if (a.key == 'kind' || a.key == 'key') continue;
        attrsBuilder.setValue(
            a.key, common.LDValueSerialization.fromJson(a.value));
      }
      final Map<String, dynamic> meta = attributes['_meta'] ?? {};
      final List<String> privateAttrs =
          ((meta['privateAttributes'] ?? []) as List<dynamic>)
              .map((e) => e as String)
              .toList();
      attrsBuilder.addPrivateAttributes(privateAttrs);
    }

    return builder.build();
  }
}

/// Sends hook payloads to the test harness one at a time, in the order the
/// stages ran. The harness numbers callbacks in the order they arrive, so
/// concurrent posts could break its ordering checks.
final class _HookPostQueue {
  final HttpClient _httpClient;
  Future<void> _last = Future.value();

  _HookPostQueue(this._httpClient);

  void enqueue(Uri uri, Map<String, dynamic> payload) {
    _last = _last.then((_) => _post(uri, payload));
  }

  Future<void> _post(Uri uri, Map<String, dynamic> payload) async {
    try {
      final request = await _httpClient.postUrl(uri);
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(payload));
      final response = await request.close();
      await response.drain<void>();
    } catch (error) {
      // The test can finish before a post is sent, so failures are ignored.
    }
  }
}

/// A hook configured by the test harness. Each stage posts its inputs to the
/// harness callback URI, adds the configured data for that stage, or throws
/// the configured error for that stage instead.
final class _TestHook extends Hook {
  final HookMetadata _metadata;
  final Uri _callbackUri;
  final Map<String, dynamic> _data;
  final Map<String, dynamic> _errors;
  final _HookPostQueue _postQueue;

  _TestHook(
      {required String name,
      required Uri callbackUri,
      required Map<String, dynamic> data,
      required Map<String, dynamic> errors,
      required _HookPostQueue postQueue})
      : _metadata = HookMetadata(name: name),
        _callbackUri = callbackUri,
        _data = data,
        _errors = errors,
        _postQueue = postQueue;

  @override
  HookMetadata get metadata => _metadata;

  @override
  UnmodifiableMapView<String, dynamic> beforeEvaluation(
      EvaluationSeriesContext hookContext,
      UnmodifiableMapView<String, dynamic> data) {
    const stage = 'beforeEvaluation';
    _throwIfConfigured(stage);
    _postQueue.enqueue(_callbackUri, {
      'evaluationSeriesContext': _evaluationSeriesContextToJson(hookContext),
      'evaluationSeriesData': data,
      'stage': stage,
    });
    return _addStageData(stage, data);
  }

  @override
  UnmodifiableMapView<String, dynamic> afterEvaluation(
      EvaluationSeriesContext hookContext,
      UnmodifiableMapView<String, dynamic> data,
      LDEvaluationDetail<LDValue> detail) {
    const stage = 'afterEvaluation';
    _throwIfConfigured(stage);
    _postQueue.enqueue(_callbackUri, {
      'evaluationSeriesContext': _evaluationSeriesContextToJson(hookContext),
      'evaluationSeriesData': data,
      'evaluationDetail': common.LDEvaluationDetailSerialization.toJson(detail),
      'stage': stage,
    });
    return _addStageData(stage, data);
  }

  @override
  void afterTrack(TrackSeriesContext hookContext) {
    const stage = 'afterTrack';
    _throwIfConfigured(stage);
    _postQueue.enqueue(_callbackUri, {
      'trackSeriesContext': {
        'key': hookContext.key,
        'context': common.LDContextSerialization.toJson(hookContext.context,
            isEvent: false),
        if (hookContext.data case final data?)
          'data': common.LDValueSerialization.toJson(data),
        if (hookContext.numericValue case final metricValue?)
          'metricValue': metricValue,
      },
      'stage': stage,
    });
  }

  void _throwIfConfigured(String stage) {
    if (_errors[stage] case final String message) {
      throw Exception(message);
    }
  }

  UnmodifiableMapView<String, dynamic> _addStageData(
      String stage, UnmodifiableMapView<String, dynamic> data) {
    if (_data[stage] case final Map<String, dynamic> stageData) {
      return UnmodifiableMapView({...data, ...stageData});
    }
    return data;
  }

  Map<String, dynamic> _evaluationSeriesContextToJson(
      EvaluationSeriesContext hookContext) {
    return {
      'flagKey': hookContext.flagKey,
      if (hookContext.context case final context?)
        'context':
            common.LDContextSerialization.toJson(context, isEvent: false),
      'defaultValue':
          common.LDValueSerialization.toJson(hookContext.defaultValue),
      'method': hookContext.method,
      if (hookContext.environmentId case final environmentId?)
        'environmentId': environmentId,
    };
  }
}

final class _WifiConnected extends ConnectivityPlatform {
  StreamController<ConnectivityResult> _controller = StreamController();
  Stream<ConnectivityResult>? _stream;

  @override
  Future<ConnectivityResult> checkConnectivity() async {
    return ConnectivityResult.wifi;
  }

  @override
  Stream<ConnectivityResult> get onConnectivityChanged {
    if (_stream == null) {
      _stream = _controller.stream.asBroadcastStream();
    }
    return _stream!;
  }
}

void main() async {
  test(timeout: Timeout.none, 'Run contract tests', () async {
    ConnectivityPlatform.instance = _WifiConnected();
    widgets.WidgetsFlutterBinding.ensureInitialized(); // needed before mocking
    // ignore: invalid_use_of_visible_for_testing_member
    SharedPreferences.setMockInitialValues({}); // required to mock persistence
    final port = 8080;
    final api = TestApiImpl();
    final server = OpenApiShelfServer(
      SdkTestApiRouter(ApiEndpointProvider.static(api)),
    );
    print('Server listening on port $port');
    final process = await server.startServer(port: port);
    api.process = process;

    await process.exitCode;
  });
}
