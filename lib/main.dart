import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import 'firebase_options.dart';

import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:web_socket_channel/web_socket_channel.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  if (Platform.isAndroid) {
    await Firebase.initializeApp(
      options: DefaultFirebaseOptions.currentPlatform,
    );
  }

  runApp(const SOSConnectApp());
}

class SOSConnectApp extends StatelessWidget {
  const SOSConnectApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'SOS Connect',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.red),
        useMaterial3: true,
      ),
      home: const SOSHomePage(),
    );
  }
}

class SOSHomePage extends StatefulWidget {
  const SOSHomePage({super.key});

  @override
  State<SOSHomePage> createState() => _SOSHomePageState();
}

class _SOSHomePageState extends State<SOSHomePage> {
static const String serverHost = '192.168.0.182';
static const String serverUrl = 'http://$serverHost:8000';
  static const FlutterSecureStorage secureStorage = FlutterSecureStorage(
    mOptions: MacOsOptions(usesDataProtectionKeychain: false),
  );
  String get deviceName {
    if (Platform.isAndroid) return 'Motorola Android';
    if (Platform.isWindows) return 'Windows Computer';
    return 'Mac Computer';
  }

  WebSocketChannel? channel;
  final FlutterLocalNotificationsPlugin localNotifications =
      FlutterLocalNotificationsPlugin();

  StreamSubscription<RemoteMessage>? foregroundMessageSubscription;
  StreamSubscription<String>? fcmTokenSubscription;

  StreamSubscription<dynamic>? subscription;
  Timer? reconnectTimer;

  List<Map<String, dynamic>> groups = [];
  Map<String, dynamic>? selectedGroup;

  String? deviceToken;
  String? deviceId;
  bool connected = false;
  bool sending = false;
  bool loadingGroups = true;
  bool reconnecting = false;
  bool pairing = false;

  String status = 'Preparing secure device identity...';
  String lastAlert = 'No alerts received yet';
  String acknowledgementStatus = 'No acknowledgements yet';

  @override
  void initState() {
    super.initState();
    initializeDevice();
  }

  Map<String, String> get authHeaders => {
    'Content-Type': 'application/json',
    if (deviceToken != null) 'Authorization': 'Bearer $deviceToken',
  };

  Future<void> initializeNotifications() async {
    if (!Platform.isAndroid) return;

    final messaging = FirebaseMessaging.instance;

    final settings = await messaging.requestPermission(
      alert: true,
      badge: true,
      sound: true,
    );

    if (settings.authorizationStatus == AuthorizationStatus.denied) {
      debugPrint('Notification permission denied');
      return;
    }

    const androidSettings = AndroidInitializationSettings(
      '@mipmap/ic_launcher',
    );

    const initializationSettings = InitializationSettings(
      android: androidSettings,
    );

    await localNotifications.initialize(settings: initializationSettings);

    final channel = AndroidNotificationChannel(
      'sos_alerts_v2',
      'SOS Emergency Alerts',
      description: 'High-priority emergency alerts with vibration',
      importance: Importance.max,
      playSound: true,
      enableVibration: true,
      vibrationPattern: Int64List.fromList([0, 500, 250, 500]),
    );
    await localNotifications
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >()
        ?.createNotificationChannel(channel);

    foregroundMessageSubscription ??= FirebaseMessaging.onMessage.listen((
      RemoteMessage message,
    ) async {
      final notification = message.notification;

      await localNotifications.show(
        id: message.hashCode,
        title: notification?.title ?? 'SOS EMERGENCY',
        body: notification?.body ?? 'An emergency alert has been received.',
        notificationDetails: NotificationDetails(
          android: AndroidNotificationDetails(
            'sos_alerts_v2',
            'SOS Emergency Alerts',
            channelDescription: 'High-priority emergency alerts with vibration',
            importance: Importance.max,
            priority: Priority.max,
            playSound: true,
            enableVibration: true,
            vibrationPattern: Int64List.fromList([0, 500, 250, 500]),
          ),
        ),
      );
    });

    await registerFcmToken();

    fcmTokenSubscription ??= messaging.onTokenRefresh.listen((newToken) {
      registerFcmToken(newToken);
    });
  }

  Future<void> initializeWindowsNotifications() async {
    const windowsSettings = WindowsInitializationSettings(
      appName: 'SOS Connect',
      appUserModelId: 'Pankaj.SOSConnect',
      guid: '2A05D612-CA7D-427F-8881-A4E8D306110C',
    );

    const initializationSettings = InitializationSettings(
      windows: windowsSettings,
    );

    await localNotifications.initialize(settings: initializationSettings);

    debugPrint('Windows notifications initialized');
  }

  Future<void> showWindowsSOSNotification(Map<String, dynamic> alert) async {
    try {
      final sender = alert['sender']?.toString() ?? 'Unknown';
      final message =
          alert['message']?.toString() ?? 'Emergency alert received';
      final group = alert['group']?.toString() ?? 'Unknown';

      await localNotifications.show(
        id: alert['id']?.toString().hashCode ?? alert.hashCode,
        title: 'SOS EMERGENCY - $sender',
        body: '$message | Group: $group',
        notificationDetails: const NotificationDetails(
          windows: WindowsNotificationDetails(
            duration: WindowsNotificationDuration.long,
          ),
        ),
      );
    } catch (error) {
      debugPrint('Windows SOS notification failed: $error');
    }
  }

  Future<void> registerFcmToken([String? refreshedToken]) async {
    if (!Platform.isAndroid || deviceToken == null) return;

    try {
      final pushToken =
          refreshedToken ?? await FirebaseMessaging.instance.getToken();

      if (pushToken == null || pushToken.isEmpty) return;

      final response = await http
          .post(
            Uri.parse('$serverUrl/devices/push-token'),
            headers: authHeaders,
            body: jsonEncode({'token': pushToken, 'platform': 'android'}),
          )
          .timeout(const Duration(seconds: 20));

      if (response.statusCode != 200) {
        debugPrint('FCM registration failed: ${response.statusCode}');
      } else {
        debugPrint('FCM token registered successfully');
      }
    } catch (error) {
      debugPrint('FCM registration error: $error');
    }
  }

  Future<void> initializeDevice() async {
    try {
      var token = await secureStorage.read(key: 'sos_device_token');
      var savedId = await secureStorage.read(key: 'sos_device_id');

      if (token == null || token.isEmpty) {
        if (mounted)
          setState(() => status = 'Creating this device identity...');
        final response = await http
            .post(
              Uri.parse('$serverUrl/devices/register'),
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode({'device_name': deviceName}),
            )
            .timeout(const Duration(seconds: 20));

        final result = jsonDecode(response.body) as Map<String, dynamic>;
        if (response.statusCode != 200 || result['success'] != true) {
          throw Exception(result['detail'] ?? 'Device setup failed');
        }

        token = result['access_token']?.toString();
        savedId = (result['device'] as Map?)?['id']?.toString();
        if (token == null || token.isEmpty || savedId == null) {
          throw Exception('Server returned an incomplete device identity');
        }

        // Persist the secret before making any other authenticated requests.
        await secureStorage.write(key: 'sos_device_token', value: token);
        await secureStorage.write(key: 'sos_device_id', value: savedId);
      } else {
        // Validate saved credentials. A revoked credential must not be silently replaced.
        final response = await http
            .get(
              Uri.parse('$serverUrl/devices/me'),
              headers: {'Authorization': 'Bearer $token'},
            )
            .timeout(const Duration(seconds: 20));

        if (response.statusCode == 401) {
          throw Exception(
            'This device credential is no longer valid. '
            'Contact your group administrator to pair this device again.',
          );
        }
        if (response.statusCode != 200) {
          throw Exception(
            'Could not verify saved device (${response.statusCode})',
          );
        }
        final data = jsonDecode(response.body) as Map<String, dynamic>;
        savedId = (data['device'] as Map?)?['id']?.toString() ?? savedId;
      }

      if (!mounted) return;
      setState(() {
        deviceToken = token;
        deviceId = savedId;
        status = 'Device ready. Loading your groups...';
      });

      if (Platform.isAndroid) {
        try {
          await initializeNotifications();
        } catch (error) {
          debugPrint('Notification initialization failed: $error');
        }
      }

      if (Platform.isWindows) {
        try {
          await initializeWindowsNotifications();
        } catch (error) {
          debugPrint('Windows notification initialization failed: $error');
        }
      }

      await loadGroups();
    } catch (error) {
      if (!mounted) return;
      setState(() {
        loadingGroups = false;
        status = 'Device setup error: $error';
      });
    }
  }

  Future<void> loadGroups() async {
    if (deviceToken == null) return;
    try {
      final response = await http
          .get(Uri.parse('$serverUrl/groups'), headers: authHeaders)
          .timeout(const Duration(seconds: 20));

      if (response.statusCode == 401) {
        throw Exception('Device authorization expired or revoked');
      }
      if (response.statusCode != 200) {
        throw Exception('Could not load groups (${response.statusCode})');
      }

      final data = jsonDecode(response.body) as List<dynamic>;
      final loaded = data
          .map((item) => Map<String, dynamic>.from(item as Map))
          .toList();

      if (!mounted) return;
      setState(() {
        groups = loaded;
        loadingGroups = false;
        if (selectedGroup != null) {
          final oldId = selectedGroup!['id']?.toString();
          selectedGroup = groups.cast<Map<String, dynamic>?>().firstWhere(
            (g) => g?['id']?.toString() == oldId,
            orElse: () => null,
          );
        }
        selectedGroup ??= groups.isNotEmpty ? groups.first : null;
        status = groups.isEmpty
            ? 'Device ready. Join a group to start.'
            : 'Device paired. Your groups are restored.';
      });

      if (selectedGroup != null) {
        await connectToGroup();
      } else {
        await closeSocket();
      }
    } catch (error) {
      if (!mounted) return;
      setState(() {
        loadingGroups = false;
        status = 'Server error: $error';
      });
    }
  }

  Future<void> closeSocket() async {
    await subscription?.cancel();
    subscription = null;
    await channel?.sink.close();
    channel = null;
    if (mounted) setState(() => connected = false);
  }

  void scheduleReconnect() {
    if (!mounted ||
        reconnectTimer?.isActive == true ||
        selectedGroup == null ||
        deviceToken == null) {
      return;
    }
    reconnectTimer = Timer(const Duration(seconds: 5), () {
      reconnectTimer = null;
      if (mounted && !connected) connectToGroup();
    });
  }

  Future<void> connectToGroup() async {
    if (reconnecting || selectedGroup == null || deviceToken == null) return;
    reconnecting = true;
    await subscription?.cancel();
    await channel?.sink.close();

    final groupName = selectedGroup!['name']?.toString() ?? 'group';
    if (mounted) {
      setState(() {
        connected = false;
        status = 'Connecting to $groupName...';
      });
    }

    try {
      final groupId = Uri.encodeComponent(selectedGroup!['id'].toString());
final uri = Uri(
  scheme: 'ws',
  host: serverHost,
  port: 8000,
  path: '/ws/$groupId',
  queryParameters: {'token': deviceToken!},
);

      final newChannel = WebSocketChannel.connect(uri);
      channel = newChannel;
      await newChannel.ready.timeout(const Duration(seconds: 15));

      subscription = newChannel.stream.listen(
        (dynamic rawData) {
          try {
            final event = jsonDecode(rawData as String) as Map<String, dynamic>;
            if (!mounted) return;
            if (event['type'] == 'alert') {
              final alert = Map<String, dynamic>.from(event['data'] as Map);
              setState(() {
                lastAlert = alert['message']?.toString() ?? 'SOS received';
                acknowledgementStatus = 'Waiting for acknowledgement';
              });
              markAlertDelivered(alert['id'].toString());
              if (Platform.isWindows) {
                showWindowsSOSNotification(alert);
              }

              showSOSDialog(alert);
            } else if (event['type'] == 'acknowledgement') {
              final who = event['device_name']?.toString() ?? 'A member';
              setState(() => acknowledgementStatus = '$who acknowledged');
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text('$who acknowledged the alert')),
              );
            }
          } catch (error) {
            debugPrint('Event parsing error: $error');
          }
        },
        onError: (error) {
          if (!mounted) return;
          setState(() {
            connected = false;
            status = 'Connection error: $error';
          });
          scheduleReconnect();
        },
        onDone: () {
          if (!mounted) return;
          setState(() {
            connected = false;
            status = 'Disconnected from server';
          });
          scheduleReconnect();
        },
      );

      if (mounted) {
        setState(() {
          connected = true;
          status = 'Connected to $groupName';
        });
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          connected = false;
          status = 'Unable to connect: $error';
        });
        scheduleReconnect();
      }
    } finally {
      reconnecting = false;
    }
  }

  Future<void> refreshGroups({String? selectId}) async {
    final response = await http.get(
      Uri.parse('$serverUrl/groups'),
      headers: authHeaders,
    );
    if (response.statusCode != 200) {
      throw Exception('Could not refresh groups (${response.statusCode})');
    }
    final data = jsonDecode(response.body) as List<dynamic>;
    final loaded = data
        .map((item) => Map<String, dynamic>.from(item as Map))
        .toList();

    if (!mounted) return;
    setState(() {
      groups = loaded;
      if (selectId != null) {
        selectedGroup = groups.firstWhere(
          (g) => g['id'].toString() == selectId,
        );
      } else if (selectedGroup != null) {
        final oldId = selectedGroup!['id'].toString();
        selectedGroup = groups.cast<Map<String, dynamic>?>().firstWhere(
          (g) => g?['id']?.toString() == oldId,
          orElse: () => groups.isNotEmpty ? groups.first : null,
        );
      }
    });
    if (selectedGroup != null) {
      await connectToGroup();
    } else {
      await closeSocket();
    }
  }

  Future<void> createGroup() async {
    String? name;
    try {
      name = await showDialog<String>(
        context: context,
        builder: (dialogContext) {
          final controller = TextEditingController();
          return AlertDialog(
            title: const Text('Create a group'),
            content: TextField(
              controller: controller,
              autofocus: true,
              maxLength: 40,
              decoration: const InputDecoration(
                labelText: 'Group name',
                hintText: 'e.g. Office Security',
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () =>
                    Navigator.pop(dialogContext, controller.text.trim()),
                child: const Text('Create'),
              ),
            ],
          );
        },
      );
      if (name == null || name.trim().length < 2) return;

      final response = await http.post(
        Uri.parse('$serverUrl/groups'),
        headers: authHeaders,
        body: jsonEncode({'name': name.trim()}),
      );
      final result = jsonDecode(response.body) as Map<String, dynamic>;
      if (response.statusCode != 200 || result['success'] != true) {
        throw Exception(result['detail'] ?? 'Group creation failed');
      }
      final group = Map<String, dynamic>.from(result['group'] as Map);
      if (!mounted) return;
      await refreshGroups(selectId: group['id'].toString());
      if (mounted) showInviteCode(group);
    } catch (error) {
      if (mounted) showMessage('Could not create group: $error');
    }
  }

  Future<void> joinGroup() async {
    String? code;
    try {
      code = await showDialog<String>(
        context: context,
        builder: (dialogContext) {
          final controller = TextEditingController();
          return AlertDialog(
            title: const Text('Join a group'),
            content: TextField(
              controller: controller,
              autofocus: true,
              textCapitalization: TextCapitalization.characters,
              decoration: const InputDecoration(
                labelText: 'Invitation code',
                hintText: 'Enter group code',
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () =>
                    Navigator.pop(dialogContext, controller.text.trim()),
                child: const Text('Join'),
              ),
            ],
          );
        },
      );
      if (code == null || code.trim().isEmpty) return;

      final response = await http.post(
        Uri.parse('$serverUrl/groups/join'),
        headers: authHeaders,
        body: jsonEncode({'invite_code': code.trim()}),
      );
      final result = jsonDecode(response.body) as Map<String, dynamic>;
      if (response.statusCode != 200 || result['success'] != true) {
        throw Exception(result['detail'] ?? 'Could not join group');
      }
      if (!mounted) return;
      await refreshGroups(selectId: result['group']['id'].toString());
      if (mounted)
        showMessage(
          'Successfully joined. This device will remember the group.',
        );
    } catch (error) {
      if (mounted) showMessage('Could not join group: $error');
    }
  }

  Future<void> generateRecoveryCode() async {
    final group = selectedGroup;
    if (group == null || group['my_role'] != 'admin') {
      showMessage('Only a group admin can generate a recovery code.');
      return;
    }

    try {
      final response = await http
          .post(
            Uri.parse(
              '$serverUrl/groups/${Uri.encodeComponent(group['id'].toString())}/recovery-codes',
            ),
            headers: authHeaders,
          )
          .timeout(const Duration(seconds: 20));

      final result = jsonDecode(response.body) as Map<String, dynamic>;
      if (response.statusCode != 200 || result['success'] != true) {
        throw Exception(result['detail'] ?? 'Could not generate recovery code');
      }

      final code = result['code'].toString();
      final expires = result['expires_at']?.toString() ?? '';

      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Device recovery code'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                'Share this one-time code only with the device you want to recover.',
              ),
              const SizedBox(height: 16),
              SelectableText(
                code,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.bold,
                  letterSpacing: 1.2,
                ),
              ),
              const SizedBox(height: 12),
              Text('Expires: $expires', textAlign: TextAlign.center),
              const SizedBox(height: 8),
              const Text(
                'The code can be used once. Keep it private.',
                textAlign: TextAlign.center,
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: code));
                if (dialogContext.mounted) {
                  Navigator.pop(dialogContext);
                }
                if (mounted) showMessage('Recovery code copied.');
              },
              child: const Text('Copy code'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Done'),
            ),
          ],
        ),
      );
    } catch (error) {
      if (mounted) showMessage('Recovery code error: $error');
    }
  }

  Future<void> requestDeviceRecovery() async {
    final controller = TextEditingController();

    final code = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Recover an existing group'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: 'One-time recovery code',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.pop(dialogContext, controller.text.trim()),
            child: const Text('Submit request'),
          ),
        ],
      ),
    );

    controller.dispose();
    if (code == null || code.trim().isEmpty) return;

    try {
      final response = await http
          .post(
            Uri.parse('$serverUrl/devices/recovery/request'),
            headers: authHeaders,
            body: jsonEncode({'code': code.trim()}),
          )
          .timeout(const Duration(seconds: 20));

      final result = jsonDecode(response.body) as Map<String, dynamic>;
      if (response.statusCode != 200 || result['success'] != true) {
        throw Exception(result['detail'] ?? 'Recovery request failed');
      }

      final requestId = result['request_id'].toString();
      if (mounted) {
        await showRecoveryStatusDialog(requestId);
      }
    } catch (error) {
      if (mounted) showMessage('Recovery request error: $error');
    }
  }

  Future<Map<String, dynamic>> fetchRecoveryStatus(String requestId) async {
    final response = await http
        .get(
          Uri.parse(
            '$serverUrl/devices/recovery/status/${Uri.encodeComponent(requestId)}',
          ),
          headers: authHeaders,
        )
        .timeout(const Duration(seconds: 20));

    final result = jsonDecode(response.body) as Map<String, dynamic>;
    if (response.statusCode != 200 || result['success'] != true) {
      throw Exception(result['detail'] ?? 'Could not check recovery status');
    }
    return result;
  }

  Future<void> showRecoveryStatusDialog(String requestId) async {
    String currentStatus =
        'Request submitted. Waiting for group admin approval.';
    bool checking = false;

    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, updateDialog) => AlertDialog(
          title: const Text('Recovery request'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.security, size: 42),
              const SizedBox(height: 12),
              Text(currentStatus, textAlign: TextAlign.center),
              const SizedBox(height: 8),
              const Text(
                'You can check again after the group admin reviews your request.',
                textAlign: TextAlign.center,
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: checking
                  ? null
                  : () async {
                      updateDialog(() => checking = true);
                      try {
                        final result = await fetchRecoveryStatus(requestId);
                        final state = result['status']?.toString() ?? 'unknown';

                        if (state == 'approved' && result['approved'] == true) {
                          final groupId = result['group_id']?.toString();
                          if (groupId != null && mounted) {
                            await refreshGroups(selectId: groupId);
                          }
                          currentStatus = 'Approved! Your existing group has been restored on this device.';
                        } else if (state == 'pending') {
                          currentStatus = 'Still waiting for admin approval.';
                        } else if (state == 'rejected') {
                          currentStatus =
                              'The group admin rejected this request.';
                        } else if (state == 'expired') {
                          currentStatus = 'This recovery request has expired. Ask the admin for a new code.';
                        } else {
                          currentStatus = 'Current request status: $state';
                        }
                      } catch (error) {
                        currentStatus = 'Could not check status: $error';
                      } finally {
                        updateDialog(() => checking = false);
                      }
                    },
              child: checking
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('Check status'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Close'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> manageRecoveryRequests() async {
    final group = selectedGroup;
    if (group == null || group['my_role'] != 'admin') {
      showMessage('Only a group admin can manage recovery requests.');
      return;
    }

    final groupId = group['id'].toString();
    List<Map<String, dynamic>> requests = [];
    bool loading = true;
    bool initialLoadStarted = false;
    String? loadError;

    Future<void> loadRequests(
      void Function(void Function()) updateDialog,
    ) async {
      updateDialog(() {
        loading = true;
        loadError = null;
      });

      try {
        final response = await http
            .get(
              Uri.parse(
                '$serverUrl/groups/${Uri.encodeComponent(groupId)}/recovery-requests',
              ),
              headers: authHeaders,
            )
            .timeout(const Duration(seconds: 20));

        final result = jsonDecode(response.body) as Map<String, dynamic>;
        if (response.statusCode != 200 || result['success'] != true) {
          throw Exception(result['detail'] ?? 'Could not load requests');
        }

        final items = (result['requests'] as List<dynamic>? ?? [])
            .map((item) => Map<String, dynamic>.from(item as Map))
            .toList();

        updateDialog(() {
          requests = items;
          loading = false;
        });
      } catch (error) {
        updateDialog(() {
          loading = false;
          loadError = error.toString();
        });
      }
    }

    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, updateDialog) {
          if (!initialLoadStarted) {
            initialLoadStarted = true;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (dialogContext.mounted) {
                loadRequests(updateDialog);
              }
            });
          }

          return AlertDialog(
            title: const Text('Device recovery requests'),
            content: SizedBox(
              width: 460,
              child: loading && requests.isEmpty
                  ? const Center(child: CircularProgressIndicator())
                  : loadError != null
                  ? Text(loadError!)
                  : requests.isEmpty
                  ? const Text('No pending recovery requests.')
                  : ListView.separated(
                      shrinkWrap: true,
                      itemCount: requests.length,
                      separatorBuilder: (_, __) => const Divider(),
                      itemBuilder: (context, index) {
                        final item = requests[index];
                        final requestId = item['id'].toString();

                        return ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: const Icon(Icons.devices),
                          title: Text(
                            item['device_name']?.toString() ?? 'Unknown device',
                          ),
                          subtitle: Text(
                            'Requested: ${item['requested_at'] ?? ''}',
                          ),
                          trailing: Wrap(
                            spacing: 4,
                            children: [
                              IconButton(
                                tooltip: 'Approve device',
                                icon: const Icon(
                                  Icons.check_circle,
                                  color: Colors.green,
                                ),
                                onPressed: () async {
                                  try {
                                    final response = await http
                                        .post(
                                          Uri.parse(
                                            '$serverUrl/recovery-requests/$requestId/approve',
                                          ),
                                          headers: authHeaders,
                                        )
                                        .timeout(const Duration(seconds: 20));

                                    final result = jsonDecode(
                                      response.body,
                                    ) as Map<String, dynamic>;
                                    if (response.statusCode != 200 ||
                                        result['success'] != true) {
                                      throw Exception(
                                        result['detail'] ?? 'Approval failed',
                                      );
                                    }

                                    await loadRequests(updateDialog);
                                    if (mounted) {
                                      showMessage('Device recovery approved.');
                                    }
                                  } catch (error) {
                                    if (mounted) {
                                      showMessage('Approval error: $error');
                                    }
                                  }
                                },
                              ),
                              IconButton(
                                tooltip: 'Reject device',
                                icon: const Icon(
                                  Icons.cancel,
                                  color: Colors.red,
                                ),
                                onPressed: () async {
                                  try {
                                    final response = await http
                                        .post(
                                          Uri.parse(
                                            '$serverUrl/recovery-requests/$requestId/reject',
                                          ),
                                          headers: authHeaders,
                                        )
                                        .timeout(const Duration(seconds: 20));

                                    final result = jsonDecode(
                                      response.body,
                                    ) as Map<String, dynamic>;
                                    if (response.statusCode != 200 ||
                                        result['success'] != true) {
                                      throw Exception(
                                        result['detail'] ?? 'Rejection failed',
                                      );
                                    }

                                    await loadRequests(updateDialog);
                                    if (mounted) {
                                      showMessage('Recovery request rejected.');
                                    }
                                  } catch (error) {
                                    if (mounted) {
                                      showMessage('Rejection error: $error');
                                    }
                                  }
                                },
                              ),
                            ],
                          ),
                        );
                      },
                    ),
            ),
            actions: [
              TextButton(
                onPressed: () => loadRequests(updateDialog),
                child: const Text('Refresh'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('Close'),
              ),
            ],
          );
        },
      ),
    );

    // The dialog's Refresh button loads requests on demand.
  }

  Future<void> leaveSelectedGroup() async {
    final group = selectedGroup;
    if (group == null) return;
    final confirm = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Leave this group?'),
        content: Text(
          'This device will stop receiving alerts from ${group['name']}.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Leave group'),
          ),
        ],
      ),
    );
    if (confirm != true) return;
    try {
      final response = await http.post(
        Uri.parse('$serverUrl/groups/leave'),
        headers: authHeaders,
        body: jsonEncode({'group_id': group['id']}),
      );
      if (response.statusCode != 200) {
        final result = jsonDecode(response.body);
        throw Exception(result['detail'] ?? 'Could not leave group');
      }
      await refreshGroups();
      if (mounted) showMessage('You left the group on this device.');
    } catch (error) {
      if (mounted) showMessage('Could not leave group: $error');
    }
  }

  void showInviteCode(Map<String, dynamic> group) {
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('${group['name']} created'),
        content: SelectableText(
          'Share this invitation code with your members:\n\n${group['invite_code']}',
          textAlign: TextAlign.center,
          style: const TextStyle(
            fontSize: 22,
            fontWeight: FontWeight.bold,
            letterSpacing: 2,
          ),
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Done'),
          ),
        ],
      ),
    );
  }

  void showMessage(String message) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> composeAndSendSOS() async {
    if (selectedGroup == null) {
      showMessage('Join or create a group first');
      return;
    }
    final controller = TextEditingController();
    final message = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Describe the emergency'),
        content: TextField(
          controller: controller,
          autofocus: true,
          minLines: 3,
          maxLines: 6,
          maxLength: 1000,
          decoration: const InputDecoration(
            hintText: 'Describe the emergency and your location...',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () =>
                Navigator.pop(dialogContext, controller.text.trim()),
            child: const Text('Send SOS'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (message == null || message.trim().isEmpty) {
      if (message != null) showMessage('Please enter an emergency message');
      return;
    }
    await sendSOS(message);
  }

  Future<void> sendSOS(String message) async {
    if (sending || selectedGroup == null) return;
    setState(() => sending = true);
    try {
      final response = await http.post(
        Uri.parse('$serverUrl/alert'),
        headers: authHeaders,
        body: jsonEncode({
          'group_id': selectedGroup!['id'],
          'message': message,
        }),
      );
      final result = jsonDecode(response.body) as Map<String, dynamic>;
      if (response.statusCode != 200 || result['success'] != true) {
        throw Exception(result['detail'] ?? 'Server rejected the alert');
      }
      if (!mounted) return;
      setState(() {
        lastAlert = message;
        acknowledgementStatus = 'Waiting for group acknowledgement';
      });
      showMessage('SOS message sent to ${selectedGroup!['name']}');
    } catch (error) {
      if (mounted) showMessage('Failed to send SOS: $error');
    } finally {
      if (mounted) setState(() => sending = false);
    }
  }

  Future<void> markAlertDelivered(String alertId) async {
    try {
      await http.post(
        Uri.parse('$serverUrl/alerts/$alertId/delivery'),
        headers: authHeaders,
        body: jsonEncode({'device_name': deviceName}),
      );
    } catch (error) {
      debugPrint('Could not record delivery: $error');
    }
  }

  Future<void> loadAlertHistory() async {
    final groupId = selectedGroup?['id']?.toString();
    if (groupId == null) {
      showMessage('Join or create a group first');
      return;
    }
    try {
      final uri = Uri.parse('$serverUrl/alerts')
          .replace(queryParameters: {'group_id': groupId, 'limit': '100'});
      final response = await http.get(uri, headers: authHeaders);
      if (response.statusCode != 200) {
        throw Exception(
          'Could not load alert history (${response.statusCode})',
        );
      }
      final rows = (jsonDecode(response.body) as List<dynamic>)
          .map((item) => Map<String, dynamic>.from(item as Map))
          .toList();
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text('Alert history — ${selectedGroup?['name'] ?? ''}'),
          content: SizedBox(
            width: 520,
            child: rows.isEmpty
                ? const Text('No alerts recorded for this group yet.')
                : ListView.separated(
                    shrinkWrap: true,
                    itemCount: rows.length,
                    separatorBuilder: (_, __) => const Divider(),
                    itemBuilder: (context, index) {
                      final item = rows[index];
                      final acks =
                          (item['acknowledgements'] as List? ?? []).length;
                      final deliveries =
                          (item['deliveries'] as List? ?? []).length;
                      return ListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(item['message']?.toString() ?? ''),
                        subtitle: Text(
                          'From: ${item['sender']}\n'
                          'Time: ${item['time']}\n'
                          'Status: ${item['status']} · Delivered: $deliveries · Acknowledged: $acks',
                        ),
                        isThreeLine: true,
                      );
                    },
                  ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Close'),
            ),
          ],
        ),
      );
    } catch (error) {
      if (mounted) showMessage('History error: $error');
    }
  }

  Future<void> acknowledgeAlert(Map<String, dynamic> alert) async {
    try {
      final response = await http.post(
        Uri.parse('$serverUrl/ack/${alert['id']}'),
        headers: authHeaders,
        body: jsonEncode({'device_name': deviceName}),
      );
      final result = jsonDecode(response.body) as Map<String, dynamic>;
      if (response.statusCode != 200 || result['success'] != true) {
        throw Exception(result['detail'] ?? 'Acknowledgement failed');
      }
      if (mounted) showMessage('Acknowledgement sent');
    } catch (error) {
      if (mounted) showMessage('Acknowledgement error: $error');
    }
  }

  void showSOSDialog(Map<String, dynamic> alert) {
    if (!mounted) return;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        icon: const Icon(Icons.sos, color: Colors.red, size: 58),
        title: const Text('SOS ALERT', textAlign: TextAlign.center),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'From: ${alert['sender'] ?? 'Unknown'}',
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 10),
            Text(
              alert['message']?.toString() ?? 'Emergency!',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 10),
            Text(
              'Group: ${alert['group'] ?? 'Unknown'}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
        actions: [
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              style: FilledButton.styleFrom(backgroundColor: Colors.red),
              onPressed: () {
                Navigator.pop(dialogContext);
                acknowledgeAlert(alert);
              },
              child: const Text('ACKNOWLEDGE ALERT'),
            ),
          ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    reconnectTimer?.cancel();
    subscription?.cancel();
    foregroundMessageSubscription?.cancel();
    fcmTokenSubscription?.cancel();
    channel?.sink.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final selectedId = selectedGroup?['id']?.toString();
    return Scaffold(
      appBar: AppBar(
        title: const Text('SOS Connect'),
        centerTitle: true,
        actions: [
          IconButton(
            tooltip: 'Alert history',
            onPressed: loadAlertHistory,
            icon: const Icon(Icons.history),
          ),
          IconButton(
            tooltip: 'Refresh groups',
            onPressed: loadGroups,
            icon: const Icon(Icons.refresh),
          ),
          if (selectedGroup != null)
            IconButton(
              tooltip: 'Leave selected group',
              onPressed: leaveSelectedGroup,
              icon: const Icon(Icons.logout),
            ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 600),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(22),
              child: Column(
                children: [
                  Icon(
                    connected ? Icons.cloud_done : Icons.cloud_off,
                    color: connected ? Colors.green : Colors.orange,
                    size: 42,
                  ),
                  const SizedBox(height: 8),
                  Text(status, textAlign: TextAlign.center),
                  const SizedBox(height: 22),
                  if (loadingGroups || pairing)
                    const Padding(
                      padding: EdgeInsets.all(12),
                      child: CircularProgressIndicator(),
                    ),
                  DropdownButtonFormField<String>(
                    value: groups.any((g) => g['id'].toString() == selectedId)
                        ? selectedId
                        : null,
                    decoration: const InputDecoration(
                      labelText: 'Active group',
                      border: OutlineInputBorder(),
                    ),
                    items: groups.map((group) {
                      return DropdownMenuItem<String>(
                        value: group['id'].toString(),
                        child: Text(group['name'].toString()),
                      );
                    }).toList(),
                    onChanged: (id) async {
                      if (id == null) return;
                      setState(() {
                        selectedGroup = groups.firstWhere(
                          (g) => g['id'].toString() == id,
                        );
                      });
                      await connectToGroup();
                    },
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    alignment: WrapAlignment.center,
                    children: [
                      OutlinedButton.icon(
                        onPressed: createGroup,
                        icon: const Icon(Icons.group_add),
                        label: const Text('Create group'),
                      ),
                      OutlinedButton.icon(
                        onPressed: joinGroup,
                        icon: const Icon(Icons.login),
                        label: const Text('Join with code'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    alignment: WrapAlignment.center,
                    children: [
                      OutlinedButton.icon(
                        onPressed: requestDeviceRecovery,
                        icon: const Icon(Icons.restore),
                        label: const Text('Recover existing group'),
                      ),
                      if (selectedGroup?['my_role'] == 'admin')
                        OutlinedButton.icon(
                          onPressed: generateRecoveryCode,
                          icon: const Icon(Icons.key),
                          label: const Text('Generate recovery code'),
                        ),
                      if (selectedGroup?['my_role'] == 'admin')
                        OutlinedButton.icon(
                          onPressed: manageRecoveryRequests,
                          icon: const Icon(Icons.verified_user),
                          label: const Text('Manage requests'),
                        ),
                    ],
                  ),
                  const SizedBox(height: 28),
                  GestureDetector(
                    onTap: sending || selectedGroup == null
                        ? null
                        : composeAndSendSOS,
                    child: Container(
                      width: 210,
                      height: 210,
                      decoration: BoxDecoration(
                        color: selectedGroup == null ? Colors.grey : Colors.red,
                        shape: BoxShape.circle,
                        boxShadow: [
                          BoxShadow(
                            color: Colors.red.withValues(alpha: 0.22),
                            blurRadius: 24,
                            spreadRadius: 5,
                          ),
                        ],
                      ),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          const Icon(Icons.sos, color: Colors.white, size: 72),
                          Text(
                            sending ? 'SENDING...' : 'SEND SOS',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 24,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          const SizedBox(height: 4),
                          const Text(
                            'Add emergency details',
                            style: TextStyle(color: Colors.white, fontSize: 11),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 24),
                  Text('Last message: $lastAlert', textAlign: TextAlign.center),
                  const SizedBox(height: 10),
                  Text(
                    acknowledgementStatus,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: Colors.green,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 18),
                  if (selectedGroup != null &&
                      selectedGroup!['invite_code'] != null)
                    SelectableText(
                      'Group invite code: ${selectedGroup!['invite_code']}',
                      textAlign: TextAlign.center,
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
