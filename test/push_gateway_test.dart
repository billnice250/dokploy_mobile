import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dokploy_mobile/data/push_gateway.dart';
import 'package:dokploy_mobile/data/dokploy_api.dart';
import 'package:dokploy_mobile/domain/failures.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dokploy_mobile/core/providers.dart';
import 'package:dokploy_mobile/screens/push_setup.dart';
import 'package:flutter_test/flutter_test.dart';

class _Adapter implements HttpClientAdapter {
  _Adapter(this.response, {this.status = 200});
  String response;
  int status;
  RequestOptions? request;
  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? stream,
      Future<void>? cancelFuture) async {
    request = options;
    return ResponseBody.fromString(response, status, headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    });
  }
  @override
  void close({bool force = false}) {}
}

void main() {
  testWidgets('unconfigured demo setup renders safely without Firebase', (tester) async {
    await tester.pumpWidget(ProviderScope(child: MaterialApp(
      home: Scaffold(body: ListView(children: [
        PushSetupCard(instance: demoInstance),
      ])),
    )));
    expect(find.text('Reliable push'), findsOneWidget);
    expect(find.text('Push is not configured in this build. Local alerts remain available.'), findsOneWidget);
    expect(find.text('Enable and test push'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  test('gateway accepts HTTPS base path, no redirects and scoped management', () async {
    final fake = _Adapter('{"deviceId":"device","managementToken":"private-token"}');
    final gateway = PushGateway(base: 'https://gateway.example/notify/', adapter: fake);
    final device = await gateway.register('fcm-token', 'android');
    expect(fake.request!.uri.toString(), 'https://gateway.example/notify/v1/devices/register');
    expect(fake.request!.headers['Authorization'], isNull);
    expect(fake.request!.followRedirects, false);
    fake.response = '{"subscriptionId":"sub","deliveryToken":"delivery-token","webhookUrl":"https://gateway.example/notify/v1/hooks/dokploy/sub","pushUrl":"https://gateway.example/notify/v1/push/sub"}';
    final subscription = await gateway.create(device, 'Dokploy alerts');
    expect(fake.request!.headers['Authorization'], 'Bearer private-token');
    expect(subscription.deliveryToken, 'delivery-token');
    expect(fake.request!.data, {'name':'Dokploy alerts'});
    fake.response = '{"status":"active"}';
    await gateway.status(device, subscription);
    expect(fake.request!.uri.path, '/notify/v1/devices/device/subscriptions/sub');
  });

  test('unexpected endpoint or unsafe base is rejected', () async {
    final fake = _Adapter('{"subscriptionId":"sub","deliveryToken":"delivery-token","webhookUrl":"https://malicious.example/v1/hooks/dokploy/sub","pushUrl":"https://gateway.example/v1/push/sub"}');
    final gateway = PushGateway(base: 'https://gateway.example', adapter: fake);
    await expectLater(gateway.create(const GatewayDevice('id','token'), 'alerts'),
      throwsA(isA<PushSetupException>()));
    expect(() => securePushUrl('http://gateway.example'), throwsA(isA<PushSetupException>()));
    expect(() => securePushUrl('https://user:password@gateway.example'), throwsA(isA<PushSetupException>()));
  });

  test('gateway failure gives safe messages and never includes response secrets', () async {
    final fake = _Adapter('{"error":"secret-token"}', status: 503);
    final gateway = PushGateway(adapter: fake);
    await expectLater(gateway.register('sensitive-fcm-token','ios'),
      throwsA(isA<PushSetupException>().having((e) => e.message, 'message', isNot(contains('secret-token')))));
  });

  test('Dokploy webhook credentials are not logged and redirects disabled', () async {
    final logs = <String>[];
    final previous = debugPrint;
    debugPrint = (message, {wrapWidth}) { if (message != null) logs.add(message); };
    addTearDown(() => debugPrint = previous);
    final fake = _Adapter('{"endpoint":"hidden-address","secret":"delivery-token"}', status: 403);
    final api = DokployApi(baseUrl: 'https://dokploy.example', apiKey: 'key', adapter: fake);
    await expectLater(api.notificationRequest('notification.createCustom', {
      'endpoint': 'https://hidden-address', 'headers': {'Authorization':'Bearer delivery-token'}
    }), throwsA(isA<DokployFailure>()));
    expect(fake.request!.followRedirects, false);
    expect(logs.join(), isNot(contains('hidden-address')));
    expect(logs.join(), isNot(contains('delivery-token')));
  });
}
