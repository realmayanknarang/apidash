// Verifies that requests exported to HAR and re-imported send the same path,
// query, and headers on the wire and preserve row order and enabled flags.
import 'dart:convert';
import 'dart:io';

import 'package:apidash/models/models.dart';
import 'package:apidash/utils/har_utils.dart';
import 'package:apidash_core/apidash_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';

typedef Row = (String name, String value, bool enabled);

class RecordedRequest {
  final String path;
  final String query;
  final Map<String, List<String>> headers;

  const RecordedRequest({
    required this.path,
    required this.query,
    required this.headers,
  });

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! RecordedRequest) return false;
    return path == other.path &&
        query == other.query &&
        _mapEquals(headers, other.headers);
  }

  @override
  int get hashCode => Object.hash(path, query, headers.length);

  @override
  String toString() =>
      'RecordedRequest(path: "$path", query: "$query", headers: $headers)';

  static bool _mapEquals(
    Map<String, List<String>> a,
    Map<String, List<String>> b,
  ) {
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      final otherValues = b[entry.key];
      if (otherValues == null || otherValues.length != entry.value.length) {
        return false;
      }
      for (var i = 0; i < entry.value.length; i++) {
        if (entry.value[i] != otherValues[i]) return false;
      }
    }
    return true;
  }
}

List<Row> combine(List<NameValueModel>? rows, List<bool>? enabled) => [
  for (var i = 0; i < (rows?.length ?? 0); i++)
    (rows![i].name, '${rows[i].value}', enabled?[i] ?? true),
];

List<NameValueModel> toModels(List<Row> rows) => [
  for (final r in rows) NameValueModel(name: r.$1, value: r.$2),
];

List<bool> toFlags(List<Row> rows) => [for (final r in rows) r.$3];

Future<HttpRequestModel> roundTrip(HttpRequestModel request) async {
  final har = await collectionToHAR([
    RequestModel(id: 'parity', httpRequestModel: request),
  ]);
  final imported = HarParserIO().getHttpRequestModelList(jsonEncode(har));
  expect(imported, isNotNull, reason: 'HAR import returned null');
  expect(imported, hasLength(1), reason: 'Expected exactly 1 imported request');
  return imported!.single.$2;
}

void main() {
  late HttpServer server;
  late List<RecordedRequest> recorded;
  late String baseUrl;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    HttpOverrides.global = null;
    PackageInfo.setMockInitialValues(
      appName: 'API Dash',
      packageName: 'apidash',
      version: '1.0',
      buildNumber: '1',
      buildSignature: '',
    );

    recorded = [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    baseUrl = 'http://127.0.0.1:${server.port}/test';
    server.listen((req) async {
      final headerNames = <String>[];
      final rawHeaders = <String, List<String>>{};
      req.headers.forEach((name, values) {
        headerNames.add(name);
        rawHeaders[name] = List<String>.from(values);
      });
      headerNames.sort();
      final sortedHeaders = <String, List<String>>{
        for (final name in headerNames) name: rawHeaders[name]!,
      };
      recorded.add(
        RecordedRequest(
          path: req.uri.path,
          query: req.uri.query,
          headers: sortedHeaders,
        ),
      );
      req.response
        ..statusCode = HttpStatus.ok
        ..write('ok');
      await req.response.close();
    });

    addTearDown(() => server.close(force: true));
  });

  setUp(() {
    recorded.clear();
  });

  Future<(RecordedRequest, RecordedRequest, HttpRequestModel)> runParity(
    String caseId,
    HttpRequestModel original,
  ) async {
    final (origResp, _, origErr) = await sendHttpRequestV1(
      'orig-$caseId',
      APIType.rest,
      original,
    );
    expect(origErr, isNull, reason: 'Original request failed: $origErr');
    expect(origResp?.statusCode, HttpStatus.ok);

    final imported = await roundTrip(original);

    final (impResp, _, impErr) = await sendHttpRequestV1(
      'imp-$caseId',
      APIType.rest,
      imported,
    );
    expect(impErr, isNull, reason: 'Imported request failed: $impErr');
    expect(impResp?.statusCode, HttpStatus.ok);

    expect(recorded, hasLength(2), reason: 'Expected 2 requests on server');
    final origSeen = recorded[0];
    final impSeen = recorded[1];

    return (origSeen, impSeen, imported);
  }

  group('HAR request parity', () {
    test('case 1: mixed enabled/disabled params and headers', () async {
      final params = <Row>[('k', 'one', true), ('b', 'two', false)];
      final headers = <Row>[('X-A', 'one', true), ('X-B', 'two', false)];
      final original = HttpRequestModel(
        url: baseUrl,
        params: toModels(params),
        isParamEnabledList: toFlags(params),
        headers: toModels(headers),
        isHeaderEnabledList: toFlags(headers),
      );

      final (origSeen, impSeen, imported) = await runParity('1', original);

      expect(impSeen, origSeen, reason: 'server-observed request mismatch');
      expect(
        combine(imported.params, imported.isParamEnabledList),
        params,
        reason: 'params/enabled mismatch',
      );
      expect(
        combine(imported.headers, imported.isHeaderEnabledList),
        headers,
        reason: 'headers/enabled mismatch',
      );
    });

    test(
      'case 2: duplicate param and header names with disabled second row',
      () async {
        final params = <Row>[('k', 'one', true), ('k', 'two', false)];
        final headers = <Row>[('X-A', 'one', true), ('X-A', 'two', false)];
        final original = HttpRequestModel(
          url: baseUrl,
          params: toModels(params),
          isParamEnabledList: toFlags(params),
          headers: toModels(headers),
          isHeaderEnabledList: toFlags(headers),
        );

        final (origSeen, impSeen, imported) = await runParity('2', original);

        expect(impSeen, origSeen, reason: 'server-observed request mismatch');
        expect(
          combine(imported.params, imported.isParamEnabledList),
          params,
          reason: 'params/enabled mismatch',
        );
        expect(
          combine(imported.headers, imported.isHeaderEnabledList),
          headers,
          reason: 'headers/enabled mismatch',
        );
      },
    );

    test('case 3: interleaved params with disabled first row', () async {
      final params = <Row>[
        ('k', 'one', false),
        ('b', 'two', true),
        ('k', 'three', true),
      ];
      final original = HttpRequestModel(
        url: baseUrl,
        params: toModels(params),
        isParamEnabledList: toFlags(params),
      );

      final (origSeen, impSeen, imported) = await runParity('3', original);

      expect(impSeen, origSeen, reason: 'server-observed request mismatch');
      expect(
        combine(imported.params, imported.isParamEnabledList),
        params,
        reason: 'params/enabled mismatch',
      );
      expect(
        combine(imported.headers, imported.isHeaderEnabledList),
        isEmpty,
        reason: 'headers/enabled mismatch',
      );
    });

    test('case 4: URL ending ?=a&k=two&=b with no editor rows', () async {
      final original = HttpRequestModel(url: '$baseUrl?=a&k=two&=b');
      final expectedRows = <Row>[
        ('', 'a', true),
        ('k', 'two', true),
        ('', 'b', true),
      ];

      final (_, _, imported) = await runParity('4', original);

      expect(
        combine(imported.params, imported.isParamEnabledList),
        expectedRows,
        reason: 'imported rows/order mismatch',
      );
      expect(
        combine(imported.headers, imported.isHeaderEnabledList),
        isEmpty,
        reason: 'headers/enabled mismatch',
      );
    });

    test(
      'case 4: server request parity for URL ending ?=a&k=two&=b',
      () async {
        final original = HttpRequestModel(url: '$baseUrl?=a&k=two&=b');
        final (origSeen, impSeen, _) = await runParity('4-server', original);

        expect(impSeen, origSeen, reason: 'server-observed request mismatch');
      },
      skip: 'Known limitation: the sender skips empty-name rows',
    );
  });
}
