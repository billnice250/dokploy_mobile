import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

const defaultGatewayUrl = String.fromEnvironment(
  'DPLOYGO_GATEWAY_URL',
  defaultValue: 'https://notify-dploygo.billnice.it',
);

const criticalPushEvents = <String, String>{
  'deployment_failure': 'Deployment failed',
  'database_backup_failure': 'Database backup failed',
  'volume_backup_failure': 'Volume backup failed',
  'dokploy_backup_failure': 'Dokploy backup failed',
  'server_cpu_threshold': 'Server CPU threshold',
  'server_memory_threshold': 'Server memory threshold',
};

List<String> encodeCriticalEvents(Set<String> events) {
  if (!events.every(criticalPushEvents.containsKey)) {
    throw const PushSetupException('Unsupported critical event.');
  }
  return events.toList()..sort();
}

Set<String> decodeCriticalEvents(Object? raw) {
  if (raw is! List || raw.any((value) =>
      value is! String || !criticalPushEvents.containsKey(value))) {
    throw const PushSetupException('The gateway did not confirm the critical alert policy.');
  }
  return raw.cast<String>().toSet();
}

Uri securePushUrl(String value) {
  final uri = Uri.tryParse(value.trim());
  if (uri == null || uri.scheme != 'https' || uri.host.isEmpty ||
      uri.userInfo.isNotEmpty || uri.hasFragment || uri.hasQuery) {
    throw const PushSetupException('Enter an HTTPS URL without embedded credentials or query parameters.');
  }
  return uri;
}

class PushSetupException implements Exception {
  const PushSetupException(this.message, {this.statusCode});
  final String message;
  final int? statusCode;
  @override
  String toString() => message;
}

class StalePushToken extends PushSetupException {
  const StalePushToken() : super('Device token expired. Refreshing push registration.', statusCode: 422);
}

class GatewayDevice {
  const GatewayDevice(this.id, this.managementToken);
  final String id;
  final String managementToken;
  factory GatewayDevice.fromJson(Map<String, dynamic> json) =>
      GatewayDevice(_required(json, 'deviceId'), _required(json, 'managementToken'));
  Map<String, dynamic> toJson() => {'deviceId': id, 'managementToken': managementToken};
}

String _required(Map<String, dynamic> json, String key) {
  final value = json[key];
  if (value is! String || value.isEmpty) {
    throw const PushSetupException('The gateway returned an invalid response.');
  }
  return value;
}

class GatewaySubscription {
  const GatewaySubscription({
    required this.id,
    required this.deliveryToken,
    required this.webhookUrl,
    required this.pushUrl,
    this.installed = false,
    this.destination,
    this.channelName,
    this.eligibleCriticalEvents,
  });
  final String id;
  final String deliveryToken;
  final String webhookUrl;
  final String pushUrl;
  final bool installed;
  final String? destination;
  final String? channelName;
  final Set<String>? eligibleCriticalEvents;
  factory GatewaySubscription.fromJson(Map<String, dynamic> json) =>
      GatewaySubscription(
        id: _required(json, 'subscriptionId'),
        deliveryToken: _required(json, 'deliveryToken'),
        webhookUrl: securePushUrl(_required(json, 'webhookUrl')).toString(),
        pushUrl: securePushUrl(_required(json, 'pushUrl')).toString(),
        installed: json['installed'] == true,
        destination: json['destination'] as String?,
        channelName: json['channelName'] as String?,
        eligibleCriticalEvents: json['eligibleCriticalEvents'] == null
            ? null : decodeCriticalEvents(json['eligibleCriticalEvents']),
      );
  Map<String, dynamic> toJson() => {
    'subscriptionId': id,
    'deliveryToken': deliveryToken,
    'webhookUrl': webhookUrl,
    'pushUrl': pushUrl,
    'installed': installed,
    'destination': destination,
    'channelName': channelName,
    if (eligibleCriticalEvents != null)
      'eligibleCriticalEvents': encodeCriticalEvents(eligibleCriticalEvents!),
  };
  GatewaySubscription configured(String endpoint, String name, {bool installed = true, Set<String>? eligibleCriticalEvents}) => GatewaySubscription(
    id: id, deliveryToken: deliveryToken, webhookUrl: webhookUrl, pushUrl: pushUrl,
    installed: installed, destination: endpoint, channelName: name,
    eligibleCriticalEvents: eligibleCriticalEvents ?? this.eligibleCriticalEvents,
  );
}

class PushGateway {
  PushGateway({String base = defaultGatewayUrl, HttpClientAdapter? adapter})
      : base = securePushUrl(base),
        _dio = Dio(BaseOptions(connectTimeout: const Duration(seconds: 8),
          sendTimeout: const Duration(seconds: 8), receiveTimeout: const Duration(seconds: 8),
          followRedirects: false, headers: {'Accept': 'application/json'})) {
    if (adapter != null) _dio.httpClientAdapter = adapter;
  }
  final Uri base;
  final Dio _dio;
  String get storageScope => sha256.convert(utf8.encode(base.toString())).toString();
  String _segment(String value) => Uri.encodeComponent(value);
  String _device(GatewayDevice device) => '/v1/devices/${_segment(device.id)}';
  String _subscription(GatewayDevice device, GatewaySubscription sub) =>
      '${_device(device)}/subscriptions/${_segment(sub.id)}';

  Future<Map<String, dynamic>> _request(String method, String path,
      {GatewayDevice? device, Map<String, dynamic>? body, String? enrollmentToken}) async {
    try {
      final result = await _dio.request<dynamic>(
        '${base.toString().replaceFirst(RegExp(r'/+$'), '')}$path',
        data: body,
        options: Options(method: method, followRedirects: false,
          headers: {if (device != null) 'Authorization': 'Bearer ${device.managementToken}', if (enrollmentToken != null && enrollmentToken.isNotEmpty) 'X-Enrollment-Token': enrollmentToken}),
      );
      if (result.data == null || result.data == '') return {};
      if (result.data is! Map) {
        throw const PushSetupException('Invalid response from the notification gateway.');
      }
      return Map<String, dynamic>.from(result.data as Map);
    } on DioException catch (error) {
      final code = error.response?.statusCode;
      final data = error.response?.data;
      if (code == 422 && data is Map && data['error'] == 'stale_push_token') {
        throw const StalePushToken();
      }
      throw PushSetupException(code == 409
          ? 'This device is already registered. Ask the gateway administrator to revoke the old registration.'
          : code == 401 || code == 403
          ? 'Gateway authorization failed. Check your enrollment.'
          : code == 404 || code == 410
          ? 'Registration no longer exists. Re-pair after revoking the old device.'
          : 'Notification gateway unavailable. Polling still works.', statusCode: code);
    }
  }

  Future<GatewayDevice> register(String token, String platform, {String? enrollmentToken}) async =>
      GatewayDevice.fromJson(await _request('POST', '/v1/devices/register',
        body: {'pushToken': token, 'platform': platform}, enrollmentToken: enrollmentToken));
  Future<void> refresh(GatewayDevice device, String pushToken,
      {bool appleCritical = false}) async {
    final result = await _request('PATCH', _device(device), device: device, body: {
      'pushToken': pushToken,
      if (appleCritical) 'appleCritical': true,
    });
    if (appleCritical && result['status'] != 'updated') {
      throw const PushSetupException('Update the gateway to support Apple Critical Alerts.');
    }
  }
  void validateSubscription(GatewaySubscription sub) {
    final prefix = base.path.replaceFirst(RegExp(r'/+$'), '');
    if (securePushUrl(sub.webhookUrl).origin != base.origin ||
        securePushUrl(sub.pushUrl).origin != base.origin ||
        securePushUrl(sub.webhookUrl).path != '$prefix/v1/hooks/dokploy/${_segment(sub.id)}' ||
        securePushUrl(sub.pushUrl).path != '$prefix/v1/push/${_segment(sub.id)}') {
      throw const PushSetupException('Unexpected delivery endpoints returned by the gateway.');
    }
  }

  Future<GatewaySubscription> create(GatewayDevice device, String name,
      {Set<String> criticalEvents = const {}}) async {
    final sub = GatewaySubscription.fromJson(await _request('POST', '${_device(device)}/subscriptions',
      device: device, body: {'name': name,
          if (criticalEvents.isNotEmpty) 'criticalEvents': encodeCriticalEvents(criticalEvents)}));
    validateSubscription(sub);
    return sub;
  }
  Future<Map<String, dynamic>> status(GatewayDevice device, GatewaySubscription sub) =>
      _request('GET', _subscription(device, sub), device: device);
  Future<Map<String, dynamic>> updateCriticalEvents(
      GatewayDevice device, GatewaySubscription sub, Set<String> events) async {
    final result = await _request('PATCH', _subscription(device, sub),
        device: device, body: {'criticalEvents': encodeCriticalEvents(events)});
    final confirmed = decodeCriticalEvents(result['criticalEvents']);
    if (confirmed.length != events.length || !confirmed.containsAll(events)) {
      throw const PushSetupException('The gateway did not confirm the requested critical alert policy.');
    }
    return result;
  }

  Future<void> test(GatewayDevice device, GatewaySubscription sub) async {
    await _request('POST', '${_subscription(device, sub)}/test', device: device, body: {});
  }
  Future<void> revoke(GatewayDevice device, GatewaySubscription sub) async {
    await _request('DELETE', _subscription(device, sub), device: device);
  }
  Future<void> revokeDevice(GatewayDevice device) async {
    await _request('DELETE', _device(device), device: device);
  }
}

class PushRegistrationStore {
  const PushRegistrationStore({FlutterSecureStorage secure = const FlutterSecureStorage()}) : _secure = secure;
  final FlutterSecureStorage _secure;
  String _deviceKey(PushGateway gateway) => 'push.device.${gateway.storageScope}';
  String _key(PushGateway gateway, String instanceId) =>
      'push.subscription.${gateway.storageScope}.${sha256.convert(utf8.encode(instanceId))}';
  Future<GatewayDevice?> device(PushGateway gateway) async {
    final raw = await _secure.read(key: _deviceKey(gateway));
    return raw == null ? null : GatewayDevice.fromJson(Map<String, dynamic>.from(jsonDecode(raw) as Map));
  }
  Future<void> saveDevice(PushGateway gateway, GatewayDevice device) =>
      _secure.write(key: _deviceKey(gateway), value: jsonEncode(device.toJson()));
  Future<GatewaySubscription?> subscription(PushGateway gateway, String instanceId) async {
    final raw = await _secure.read(key: _key(gateway, instanceId));
    return raw == null ? null : GatewaySubscription.fromJson(Map<String, dynamic>.from(jsonDecode(raw) as Map));
  }
  Future<void> saveSubscription(PushGateway gateway, String instanceId, GatewaySubscription sub) =>
      _secure.write(key: _key(gateway, instanceId), value: jsonEncode(sub.toJson()));
  Future<void> forgetDevice(PushGateway gateway) async {
    final keys = (await _secure.readAll()).keys.where((key) => key.startsWith('push.subscription.${gateway.storageScope}.')).toList();
    for (final key in keys) { await _secure.delete(key: key); }
    await _secure.delete(key: _deviceKey(gateway));
  }
  Future<void> forgetSubscription(PushGateway gateway, String instanceId) =>
      _secure.delete(key: _key(gateway, instanceId));
}
