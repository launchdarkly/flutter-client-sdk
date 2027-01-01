import 'dart:async';

import 'package:http/http.dart' as http;

import 'error_utils.dart';
import 'errors.dart';
import 'http_consts.dart';
import 'state_backoff.dart';
import 'state_connected.dart';
import 'state_idle.dart';
import 'state_value_object.dart';

/// This is the active state while we are sending the connection request to the
/// server and waiting for the response that confirms we are successful.
class StateConnecting {
  static const lastEventIdHeader = 'Last-Event-ID';

  // Runs the state with an instance of a real http client.
  static Future run(StateValues svo) async {
    // record transition to this state for testing/logging
    svo.transitionSink.add(StateConnecting);
    svo.logger.debug('Transitioned to StateConnecting.');

    final client = svo.clientFactory();

    // transition away from this state when we get connected, fail to connect,
    // or we no longer desire to be connected.
    final transition = await Future.any([
      _tryGetConnected(svo, client),
      _monitorConnectionNoLongerDesired(svo, client)
    ]);
    transition();
  }

  /// This future will complete when we have failed to connect or have succeeded
  /// to connect.  The returned function will run the next state.
  static Future<Function> _tryGetConnected(
      StateValues svo, http.Client client) async {
    final request = http.Request(svo.httpMethod, svo.connectUri);
    request.headers.addAll(svo.headers);
    if (svo.body != null) {
      request.body = svo.body!;
    }

    // special behavior of the SSE spec is to connect with an Id if we have one
    // to facilitate session resumption.
    if (svo.lastId.isNotEmpty) {
      request.headers.addAll({
        lastEventIdHeader: svo.lastId,
      });
    }

    try {
      svo.logger.debug('Sending HTTP request to ${request.url}');
      final response = await client.send(request).timeout(svo.connectTimeout);

      // anything besides OK is bad, but some may be recoverable with a retry.
      if (response.statusCode != HttpStatusCodes.okStatus) {
        svo.logger.info(
            'HTTP connection error occurred with status code ${response.statusCode}');
        // Report every error response with its status and headers (which
        // may carry a service directive). The recoverable flag tells the
        // consumer whether a retry is likely to help.
        final recoverable =
            ErrorUtils.isHttpStatusCodeRecoverable(response.statusCode);
        final error = SseHttpError(response.statusCode, response.headers,
            recoverable: recoverable);
        // Whether we retry or not, this connection attempt is over: release
        // the unread response body and the client (a retry uses a new one).
        _release(response, client);
        if (!svo.autoReconnect) {
          return () => StateIdle.run(svo, errorCause: error);
        }
        if (!recoverable) {
          // Not retried: report the error and go idle until something
          // changes.
          return () => StateIdle.run(svo, errorCause: error);
        }
        // Retried: report the error, then back off and try again. The
        // consumer may react (e.g. close the client) before the retry runs.
        return () {
          svo.logger.info(
              'Recoverable HTTP status code ${response.statusCode}, will retry');
          svo.eventSink.addError(error);
          StateBackoff.run(svo);
        };
      }

      final isEventStream = response.headers.entries.any((e) =>
          e.key.toLowerCase() == HttpHeaders.contentTypeHeader &&
          e.value.toLowerCase().contains(MimeTypes.textEventStream));
      if (!isEventStream) {
        _release(response, client);
        if (!svo.autoReconnect) {
          return () => StateIdle.run(svo,
              errorCause: const SseConnectionError('wrong content type'));
        }
        // non event-stream content types are considered recoverable since it may be a service issue.
        return () {
          svo.logger.info(
              'Connection received non-event-stream content type, will retry with backoff.');
          StateBackoff.run(svo);
        };
      }

      svo.connectHeaders = response.headers;

      return () => StateConnected.run(svo, client, response.stream);
    } on TimeoutException {
      // didn't connect in a timely manner, so backoff then we'll try again

      client.close();
      if (!svo.autoReconnect) {
        return () => StateIdle.run(svo,
            errorCause: const SseConnectionError('connect timeout'));
      }
      return () {
        svo.logger.info(
            'Connection TimeoutException occurred, will retry with backoff.');
        StateBackoff.run(svo);
      };
    } catch (err) {
      client.close();
      if (!svo.autoReconnect) {
        return () => StateIdle.run(svo,
            errorCause: const SseConnectionError('transport error'));
      }
      if (!ErrorUtils.isConnectionErrorRecoverable(err)) {
        // go to idle relaying the error that caused us to go idle.
        return () => StateIdle.run(svo, errorCause: err);
      }

      // we err on the side of caution and say that errors are recoverable.  The worst
      // thing that happens is we retry wastefully.  The alternative of assuming
      // errors are NOT recoverable is far worse!
      return () => StateBackoff.run(svo);
    }
  }

  /// Releases the unread response body and closes the client.
  static void _release(http.StreamedResponse response, http.Client client) {
    response.stream.listen(null).cancel().ignore();
    client.close();
  }

  /// This future will complete when we no longer desire to be connected.  The
  /// returned function will run the next state.
  static Future<Function> _monitorConnectionNoLongerDesired(
      StateValues svo, http.Client client) async {
    try {
      await svo.connectionDesired.where((desired) => !desired).first;
    } catch (err) {
      // error indicates control stream has terminated, so we want to cleanup
    }

    return () {
      client.close();
      StateIdle.run(svo);
    };
  }
}
