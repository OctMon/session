import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:session/session.dart';
import 'package:flutter_test/flutter_test.dart';

const _deadline = Duration(seconds: 2);

class _PendingRequest {
  final RequestOptions options;
  final response = Completer<ResponseBody>();

  _PendingRequest(this.options);

  void complete([int statusCode = 200]) {
    response.complete(ResponseBody.fromString('{}', statusCode, headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType]
    }));
  }
}

class _ControlledAdapter implements HttpClientAdapter {
  final requests = StreamController<_PendingRequest>();

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future? cancelFuture) {
    final request = _PendingRequest(options);
    requests.add(request);
    return request.response.future;
  }

  @override
  void close({bool force = false}) {
    requests.close();
  }
}

void main() {
  setUp(() {
    Config.logEnable = false;
    Config.catchLogEnable = false;
  });

  group('DioInterceptor', () {
    late Dio dio;
    late StreamIterator<_PendingRequest> requests;

    setUp(() {
      final adapter = _ControlledAdapter();
      requests = StreamIterator(adapter.requests.stream);
      dio = Dio(BaseOptions(baseUrl: 'http://localhost'))
        ..httpClientAdapter = adapter
        ..interceptors.add(DioInterceptor());
    });

    tearDown(() async {
      await requests.cancel();
      dio.close(force: true);
    });

    Future<_PendingRequest> nextRequest() async {
      expect(await requests.moveNext().timeout(_deadline), isTrue);
      return requests.current;
    }

    final isCancelled = isA<DioException>()
        .having((error) => error.type, 'type', DioExceptionType.cancel);

    test('duplicates finish without releasing the original request', () async {
      final first = dio.get('/duplicates');
      final pending = await nextRequest();

      // A second duplicate must also be rejected while the original is pending.
      for (var i = 0; i < 2; i++) {
        await expectLater(
            dio.get('/duplicates').timeout(_deadline), throwsA(isCancelled));
      }

      pending.complete();
      expect((await first.timeout(_deadline)).statusCode, 200);

      final retry = dio.get('/duplicates');
      (await nextRequest()).complete();
      expect((await retry.timeout(_deadline)).statusCode, 200);
    });

    test('HTTP errors release the request for retry', () async {
      final first = dio.get('/failure');
      final failed = expectLater(
          first.timeout(_deadline),
          throwsA(isA<DioException>().having(
              (error) => error.type, 'type', DioExceptionType.badResponse)));
      (await nextRequest()).complete(500);
      await failed;

      final retry = dio.get('/failure');
      (await nextRequest()).complete();
      await retry.timeout(_deadline);
    });

    test('caller cancellation releases the request for retry', () async {
      final token = CancelToken();
      final first = dio.get('/cancel', cancelToken: token);
      final cancelled =
          expectLater(first.timeout(_deadline), throwsA(isCancelled));
      final pending = await nextRequest();
      expect(pending.options.cancelToken, same(token));
      token.cancel('user cancelled');
      await cancelled;

      final retry = dio.get('/cancel');
      final retryPending = await nextRequest();
      // A late completion of the cancelled transport cannot release the retry.
      pending.complete();
      await expectLater(
          dio.get('/cancel').timeout(_deadline), throwsA(isCancelled));
      retryPending.complete();
      await retry.timeout(_deadline);
    });

    test('different query parameters can run concurrently', () async {
      final first = dio.get('/query', queryParameters: {'page': 1});
      final firstPending = await nextRequest();
      final second = dio.get('/query', queryParameters: {'page': 2});
      final secondPending = await nextRequest();
      firstPending.complete();
      secondPending.complete();
      await Future.wait([first, second]).timeout(_deadline);
    });
  });

  test('business keys reject blank strings', () {
    expect(() => DuplicatePolicy.byKey('  '), throwsArgumentError);
  });

  group('per-request duplicate policies', () {
    late HttpServer server;
    late StreamIterator<HttpRequest> requests;
    late Config config;

    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      requests = StreamIterator(server);
      config = Config(
          baseUrl: 'http://127.0.0.1:${server.port}',
          globalDuplicateInterceptor: true);
    });

    tearDown(() async {
      await requests.cancel();
      await server.close(force: true);
    });

    Future<HttpRequest> nextRequest() async {
      expect(await requests.moveNext().timeout(_deadline), isTrue);
      return requests.current;
    }

    Future<void> respond(HttpRequest request, {int statusCode = 200}) async {
      await request.drain<void>();
      request.response
        ..statusCode = statusCode
        ..headers.contentType = ContentType.json
        ..write('{"code":"0","data":{}}');
      await request.response.close();
    }

    test('same business key is rejected across sessions and timestamps',
        () async {
      final policy = DuplicatePolicy.byKey('account1:7days');
      Future<Result> fetch(int timestamp) => Session(config: config).post(
            '/statistics',
            data: {'days': 7, 'requestTimestamp': timestamp},
            duplicatePolicy: policy,
          );

      final first = fetch(1);
      final pending = await nextRequest();
      for (final timestamp in [2, 3]) {
        final duplicate = await fetch(timestamp).timeout(_deadline);
        expect(duplicate.isDuplicateRequest, isTrue);
        expect(duplicate.error?.type, DioExceptionType.cancel);
        expect(duplicate.message, config.errorCancel);
      }
      await respond(pending);
      expect((await first.timeout(_deadline)).valid, isTrue);
      final retry = fetch(4);
      await respond(await nextRequest());
      expect((await retry.timeout(_deadline)).valid, isTrue);
    });

    test('different dates, accounts, methods and URIs can overlap', () async {
      final session = Session(config: config);
      const path = '/statistics';
      final policy = DuplicatePolicy.byKey('account1:7days');
      final first = session.post(path,
          data: {'days': 7, 'requestTimestamp': 1}, duplicatePolicy: policy);
      final pending = await nextRequest();
      final otherDates = session.post(path,
          data: {'days': 14, 'requestTimestamp': 1},
          duplicatePolicy: DuplicatePolicy.byKey('account1:14days'));
      await respond(await nextRequest());
      final otherAccount = session.post(path,
          duplicatePolicy: DuplicatePolicy.byKey('account2:7days'));
      await respond(await nextRequest());
      final otherMethod = session.get(path, duplicatePolicy: policy);
      await respond(await nextRequest());
      final otherUri = session.post('/other', duplicatePolicy: policy);
      await respond(await nextRequest());
      await respond(pending);
      final results = await Future.wait(
          [first, otherDates, otherAccount, otherMethod, otherUri]);
      expect(results.map((result) => result.valid), everyElement(isTrue));
    });

    test('explicit bypass overrides both legacy switches', () async {
      final session = Session(config: config);
      final first = session.get('/bypass');
      final pending = await nextRequest();
      final bypass = session.get('/bypass',
          duplicateInterceptor: true,
          duplicatePolicy: const DuplicatePolicy.disabled());
      await respond(await nextRequest());
      expect((await bypass.timeout(_deadline)).valid, isTrue);
      expect((await session.get('/bypass')).isDuplicateRequest, isTrue);
      await respond(pending);
      expect((await first.timeout(_deadline)).valid, isTrue);
    });

    test('uses final URI and keeps legacy and business registrations separate',
        () async {
      final session = Session(
          config: config, onRequest: (options) => options..path = '/rewritten');
      final policy = DuplicatePolicy.byKey('account1:7days');
      final first = session.get('/original', duplicatePolicy: policy);
      final pending = await nextRequest();
      final other = Session(config: config);
      final duplicate = await other.get('/rewritten', duplicatePolicy: policy);
      expect(duplicate.isDuplicateRequest, isTrue);
      final legacy = other.get('/rewritten');
      await respond(await nextRequest());
      await respond(pending);
      expect((await legacy.timeout(_deadline)).valid, isTrue);
      expect((await first.timeout(_deadline)).valid, isTrue);
    });

    test('onRequest can set a policy and an explicit request can override it',
        () async {
      const path = '/global-policy';
      final session = Session(
        config: Config(baseUrl: config.baseUrl),
        onRequest: (RequestOptions options) {
          DuplicatePolicy.byKey('account1').applyToRequest(options);
          expect(options.extra, isEmpty);
          return options;
        },
      );
      final first = session.get(path);
      final pending = await nextRequest();
      final duplicate = await session.get(path).timeout(_deadline);
      expect(duplicate.isDuplicateRequest, isTrue);

      final bypass =
          session.get(path, duplicatePolicy: const DuplicatePolicy.disabled());
      await respond(await nextRequest());
      expect((await bypass.timeout(_deadline)).valid, isTrue);
      await respond(pending);
      expect((await first.timeout(_deadline)).valid, isTrue);
    });

    test('HTTP errors, timeouts and caller cancellation release business keys',
        () async {
      final session = Session(config: config);
      final policy = DuplicatePolicy.byKey('account1:7days');
      Future<Result> fetch([CancelToken? token]) => session.request('/release',
          duplicatePolicy: policy, cancelToken: token);

      final badResponse = fetch();
      await respond(await nextRequest(), statusCode: 500);
      expect((await badResponse).error?.type, DioExceptionType.badResponse);

      final timeoutSession = Session(
          config: Config(
              baseUrl: config.baseUrl,
              receiveTimeout: const Duration(milliseconds: 200)));
      final timedOut =
          timeoutSession.request('/release', duplicatePolicy: policy);
      await nextRequest();
      expect((await timedOut).error?.type, DioExceptionType.receiveTimeout);

      final token = CancelToken();
      final cancelled = fetch(token);
      await nextRequest();
      token.cancel('duplicate requests');
      final result = await cancelled;
      expect(result.error?.type, DioExceptionType.cancel);
      expect(result.isDuplicateRequest, isFalse);

      final retry = fetch();
      await respond(await nextRequest());
      expect((await retry.timeout(_deadline)).valid, isTrue);
    });
  });

  for (final global in [true, false]) {
    test('Session returns a cancelled Result (global=$global)', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final requests = StreamIterator(server);
      addTearDown(() async {
        await requests.cancel();
        await server.close(force: true);
      });
      var resultCount = 0;
      final config = Config(
          baseUrl: 'http://127.0.0.1:${server.port}',
          globalDuplicateInterceptor: global);
      Session newSession() => Session(
          config: config,
          onResult: (result) {
            resultCount++;
            return result;
          });

      final first = newSession().get('/session', duplicateInterceptor: !global);
      expect(await requests.moveNext().timeout(_deadline), isTrue);
      final original = requests.current;
      try {
        for (var i = 0; i < 2; i++) {
          final duplicate = await newSession()
              .get('/session', duplicateInterceptor: !global)
              .timeout(_deadline);
          expect(duplicate.valid, isFalse);
          expect(duplicate.error?.type, DioExceptionType.cancel);
          expect(duplicate.isDuplicateRequest, isTrue);
          expect(duplicate.message, config.errorCancel);
        }
      } finally {
        original.response.headers.contentType = ContentType.json;
        original.response.write('{"code":"0","data":{}}');
        await original.response.close();
      }
      expect((await first.timeout(_deadline)).valid, isTrue);
      expect(resultCount, 3);

      final retry = newSession().get('/session', duplicateInterceptor: !global);
      expect(await requests.moveNext().timeout(_deadline), isTrue);
      requests.current.response.headers.contentType = ContentType.json;
      requests.current.response.write('{"code":"0","data":{}}');
      await requests.current.response.close();
      expect((await retry.timeout(_deadline)).valid, isTrue);
      expect(resultCount, 4);
    });
  }
}
