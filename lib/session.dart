library session;

import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:dio/src/adapters/io_adapter.dart';

typedef SessionExceptionType = DioExceptionType;

bool _debugFlag = false;

/// is app run a debug mode.
bool _isDebug() {
  /// Assert statements have no effect in production code;
  /// they’re for development only. Flutter enables asserts in debug mode.
  assert(() {
    _debugFlag = true;
    return _debugFlag;
  }());
  return _debugFlag;
}

/// Controls how a single request participates in duplicate detection.
class DuplicatePolicy {
  static final _policies = Expando<DuplicatePolicy>();
  final String? _key;

  const DuplicatePolicy.disabled() : _key = null;

  /// Rejects concurrent requests with the same method, URI and business key.
  /// Include the account or tenant in [key] when the endpoint needs isolation.
  DuplicatePolicy.byKey(String key) : _key = key {
    if (key.trim().isEmpty) {
      throw ArgumentError('The duplicate request key must not be blank.');
    }
  }

  /// Sets the policy for a request inside [Session.onRequest].
  void applyToRequest(RequestOptions options) {
    _policies[options] = this;
  }
}

class Config {
  static bool logEnable = _isDebug();
  static bool catchLogEnable = _isDebug();

  /// Request base url,
  ///
  /// it can contain sub path, like: "https://www.google.com/api/".
  final String baseUrl;

  /// duplicate repeat request interceptor
  final bool globalDuplicateInterceptor;

  /// createHttpClient: () {
  ///   // Don't trust any certificate just because their root cert is trusted.
  ///   final client =
  ///       HttpClient(context: SecurityContext(withTrustedRoots: false));
  ///   // You can test the intermediate / root cert here. We just ignore it.
  ///   client.badCertificateCallback = (cert, host, port) => true;
  ///   // Config the client.
  ///   client.findProxy = (uri) {
  ///     // Forward all request to proxy "localhost:8888".
  ///     // Be aware, the proxy should went through you running device,
  ///     // not the host platform.
  ///     return "PROXY localhost:8888";
  ///   };
  ///   return client;
  /// },
  CreateHttpClient? createHttpClient;

  /// Sets a callback that will decide whether to accept a secure connection
  /// with a server certificate that cannot be authenticated by any of our
  /// trusted root certificates.
  /// badCertificateCallback: (cert, String host, int port) {
  ///   return true;
  /// },
  final ValidateCertificate? badCertificateCallback;

  /// second
  final Duration connectTimeout;

  /// second
  final Duration receiveTimeout;

  final String code;
  final String data;
  final String list;
  final String message;

  final String validCode;

  /// Caused by timeout
  final String? errorTimeout;

  /// Caused for example by a `xhr.onError` or SocketExceptions.
  /// or Caused by an incorrect certificate as configured by [ValidateCertificate].
  final String? errorConnection;

  /// The [DioException] was caused by an incorrect status code as configured by
  /// [ValidateStatus].
  final String? errorBadResponse;

  ///  When the request is cancelled, dio will throw a error with this type.
  final String? errorCancel;

  /// Default error type, Some other [Error]. In this case, you can use the
  /// [DioException.error] if it is not null.
  final String? errorUnknown;

  Config(
      {this.baseUrl = '',
      this.globalDuplicateInterceptor = false,
      this.createHttpClient,
      this.badCertificateCallback,
      this.connectTimeout = const Duration(seconds: 30),
      this.receiveTimeout = const Duration(seconds: 30),
      this.code = 'code',
      this.data = 'data',
      this.list = 'data/list',
      this.message = 'message',
      this.validCode = '0',
      this.errorTimeout = '网络请求超时',
      this.errorConnection = '网络连接出错，请检查网络连接',
      this.errorBadResponse = '服务器错误，请稍后重试',
      this.errorCancel = '请求被取消了',
      this.errorUnknown = '网络连接不稳定，请检查网络连接'});
}

/// A Result.
class Result {
  final RequestOptions? requestOptions;
  final Response? response;
  final Map body;
  final String code;
  final String message;
  final Map data;
  final List list;
  final bool valid;
  final DioException? error;

  /// Whether the request was rejected because the same key was in flight.
  bool get isDuplicateRequest => error?.error is _DuplicateRequest;

  dynamic _model;
  List _models = [];

  Result(
      {this.requestOptions,
      this.response,
      this.body = const {},
      this.code = '',
      this.message = '',
      this.data = const {},
      this.list = const [],
      this.error,
      this.valid = false});

  merge(Result other) {
    Result result = Result(
      requestOptions: other.requestOptions ?? requestOptions,
      response: other.response ?? response,
      body: other.body.isNotEmpty ? other.body : body,
      code: other.code.isNotEmpty ? other.code : code,
      message: other.message.isNotEmpty ? other.message : message,
      data: other.data.isNotEmpty ? other.data : data,
      list: other.list.isNotEmpty ? other.list : list,
      error: other.error ?? error,
      valid: other.valid ? other.valid : valid,
    );
    result.fill(_model);
    result.fillList(_models);
    return result;
  }

  fill(model) => this._model = model;

  fillList(models) => this._models = models;

  fillModel<T>(T Function(Map json) onModel) {
    try {
      _model = onModel(data);
    } catch (e) {
      _printCatchLog(e);
    }
  }

  fillModels<T>(T Function(Map json) onModels) {
    try {
      if (list.length > 0) {
        _models = list.map((v) => onModels(v)).toList();
      }
    } catch (e) {
      _printCatchLog(e);
    }
  }

  fillMap<T>(T Function(Map json) onMap, {dynamic map}) {
    try {
      if (map != null) {
        if (map is List) {
          _models = map.map((v) => onMap(v)).toList();
        } else if (map is Map) {
          _model = onMap(map);
        }
      } else if (list.length > 0) {
        _models = list.map((v) => onMap(v)).toList();
      } else if (data.isNotEmpty == true) {
        _model = onMap(data);
      } else {
        _model = onMap(body);
      }
    } catch (e) {
      _printCatchLog(e);
    }
  }

  dynamic get model {
    return _model;
  }

  List get models {
    return _models;
  }

  bool validWith(String code) {
    return this.code == code;
  }
}

typedef SessionInterceptorSendHandler = dynamic Function(
    RequestOptions options);
typedef SessionInterceptorSuccessHandler = dynamic Function(Result result);

class Session {
  final Config config;
  final SessionInterceptorSendHandler? onRequest;
  final SessionInterceptorSuccessHandler? onResult;

  Session({required this.config, this.onRequest, this.onResult});

  Future<Result> request(
    String path, {
    data,
    Map<String, dynamic>? queryParameters,
    CancelToken? cancelToken,
    Options? options,
    Duration? connectTimeout,
    bool duplicateInterceptor = false,
    DuplicatePolicy? duplicatePolicy,
    ProgressCallback? onSendProgress,
    ProgressCallback? onReceiveProgress,
  }) async {
    final _options = BaseOptions(
      baseUrl: config.baseUrl,
      connectTimeout:
          connectTimeout != null ? connectTimeout : config.connectTimeout,
      receiveTimeout: config.receiveTimeout,
    );
    final Dio _dio = Dio(
      _options,
    )..interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) async {
            // if (options.data is FormData) {
            //   return handler.next(options);
            // }
            return handler
                .next(onRequest != null ? await onRequest!(options) : options);
          },
        ),
      );
    final useLegacy = config.globalDuplicateInterceptor || duplicateInterceptor;
    if (duplicatePolicy != null || useLegacy || onRequest != null) {
      _dio.interceptors
          .add(DioInterceptor._forRequest(duplicatePolicy, useLegacy));
    }
    if (Config.logEnable) {
      _dio.interceptors.add(
        LogInterceptor(
          requestBody: true,
          responseBody: true,
        ),
      );
    }
    const bool kIsWeb = bool.fromEnvironment('dart.library.js_util');
    try {
      if (kIsWeb) {
        // _dio.httpClientAdapter = BrowserHttpClientAdapter();
      } else {
        _dio.httpClientAdapter = IOHttpClientAdapter(
          createHttpClient: config.createHttpClient,
          validateCertificate: config.badCertificateCallback,
        );
      }
    } catch (e) {
      _printCatchLog(e);
    }

    Response? response;
    Result result = Result(
        requestOptions: null,
        response: response,
        body: {},
        data: {},
        list: [],
        message: config.errorUnknown ?? '',
        error: null);
    try {
      response = await _dio.request(path,
          data: data,
          queryParameters: queryParameters,
          cancelToken: cancelToken,
          options: options,
          onSendProgress: onSendProgress,
          onReceiveProgress: onReceiveProgress);
    } on DioException catch (error) {
      var message = "${error.message ?? error.error}";
      _printCatchLog(message);
      if (config.errorUnknown != null) {
        message = config.errorUnknown! + "($message)";
      }
      switch (error.type) {
        case DioExceptionType.connectionError:
        case DioExceptionType.badCertificate:
          if (config.errorConnection != null) {
            message = config.errorConnection!;
          }
          break;
        case DioExceptionType.badResponse:
          if (config.errorBadResponse != null) {
            message = config.errorBadResponse!;
          }
          break;
        case DioExceptionType.cancel:
          if (config.errorCancel != null) {
            message = config.errorCancel!;
          }
          break;
        case DioExceptionType.connectionTimeout:
        case DioExceptionType.sendTimeout:
        case DioExceptionType.receiveTimeout:
          if (config.errorTimeout != null) {
            message = config.errorTimeout!;
          }
          break;
        case DioExceptionType.unknown:
          break;
      }

      result = Result(
        requestOptions: error.requestOptions,
        response: error.response,
        body: (error.response?.data is Map) ? error.response?.data : {},
        code: '',
        data: {},
        list: [],
        message: message,
        error: error,
      );
    } catch (e) {
      _printCatchLog(e);
    }
    if (result.error == null) {
      dynamic body = {};
      if (response?.data is Map) {
        body = response?.data ?? {};
      } else if (response?.data is String && response?.data != "") {
        try {
          body = json.decode(response?.data);
        } catch (e) {
          _printCatchLog(e);
        }
      }
      if (body is Map) {
        var code = '';
        var data = {};
        var list = [];
        var message = '';
        try {
          code = _getMap(body, config.code).toString();
        } catch (e) {
          _printCatchLog(e);
        }
        try {
          final _data = _getMap(body, config.data);
          data = _data is Map ? _data : {};
        } catch (e) {
          _printCatchLog(e);
        }
        try {
          final _list = _getMap(body, config.list);
          list = _list is List ? _list : [];
        } catch (e) {
          _printCatchLog(e);
        }
        try {
          message = _getMap(body, config.message) ?? '';
        } catch (e) {
          _printCatchLog(e);
        }
        result = Result(
            requestOptions: response?.requestOptions,
            response: response,
            body: body,
            code: code,
            data: data,
            list: list,
            message: message,
            valid: code == config.validCode);
      } else if (response?.data is Result) {
        result = response?.data;
      }
    }

    if (onResult != null) {
      return onResult!(result);
    }
    return result;
  }

  Future<Result> get(
    String path, {
    Map? data,
    Map<String, dynamic>? queryParameters,
    bool duplicateInterceptor = false,
    DuplicatePolicy? duplicatePolicy,
  }) async {
    return request(path,
        data: data,
        queryParameters: queryParameters,
        duplicateInterceptor: duplicateInterceptor,
        duplicatePolicy: duplicatePolicy,
        options: Options(method: 'get'));
  }

  Future<Result> post(
    String path, {
    Map? data,
    bool duplicateInterceptor = false,
    DuplicatePolicy? duplicatePolicy,
  }) async {
    return request(path,
        data: data,
        duplicateInterceptor: duplicateInterceptor,
        duplicatePolicy: duplicatePolicy,
        options: Options(method: 'post'));
  }

  dynamic _getMap(dynamic map, String key) {
    List keys = key.split('/');
    while (keys.length > 1) {
      var _map = map[keys.first];
      keys.removeAt(0);
      return _getMap(_map, keys.join('/'));
    }
    if (map is Map) {
      if (map.containsKey(keys.first)) {
        return map[keys.first];
      }
    }
    if (map is List) {
      return map;
    }
    return null;
  }
}

void _printCatchLog(e) {
  if (Config.catchLogEnable) {
    print("💣💣💣💣💣💣");
    print(e);
    if (e is Error) {
      print(e.stackTrace);
    }
    print("💣💣💣💣💣");
  }
}

class _DuplicateRequest {
  const _DuplicateRequest();

  @override
  String toString() => 'duplicate requests';
}

class DioInterceptor extends Interceptor {
  static final Map<String, RequestOptions> _activeRequests = {};
  final DuplicatePolicy? _policy;
  final bool _useLegacy;
  final Expando<String> _registeredKeys = Expando<String>();

  DioInterceptor() : this._forRequest(null, true);

  DioInterceptor._forRequest(this._policy, this._useLegacy);

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    final policy = _policy ?? DuplicatePolicy._policies[options];
    final businessKey = policy?._key;
    if (businessKey == null && (policy != null || !_useLegacy)) {
      super.onRequest(options, handler);
      return;
    }
    final uri = options.uri.toString();
    final key = businessKey == null
        ? jsonEncode([uri])
        : jsonEncode([options.method.toUpperCase(), uri, businessKey]);
    if (_activeRequests.containsKey(key)) {
      if (Config.catchLogEnable) {
        print("duplicate requests: $uri");
      }
      // Complete the interceptor chain so callers can finish awaiting the request.
      handler.reject(DioException.requestCancelled(
          requestOptions: options, reason: const _DuplicateRequest()));
      return;
    }
    // Keep the caller's CancelToken intact.
    _activeRequests[key] = options;
    _registeredKeys[options] = key;
    super.onRequest(options, handler);
  }

  @override
  void onResponse(Response response, ResponseInterceptorHandler handler) {
    _release(response.requestOptions);
    super.onResponse(response, handler);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    _release(err.requestOptions);
    super.onError(err, handler);
  }

  void _release(RequestOptions options) {
    final key = _registeredKeys[options];
    // A rejected duplicate must not release the request that is still running.
    if (identical(_activeRequests[key], options)) {
      _activeRequests.remove(key);
      _registeredKeys[options] = null;
    }
  }
}
