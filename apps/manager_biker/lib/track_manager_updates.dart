import 'package:flutter/material.dart';

enum DriverStatus { online, gpsOff, offline, offShift }

class Driver {
  final String name, phone;
  final DateTime? lastUpdate;
  final bool gpsEnabled, onShift;
  final double speed;

  const Driver({
    required this.name,
    required this.phone,
    required this.lastUpdate,
    required this.gpsEnabled,
    required this.onShift,
    this.speed = 0,
  });

  factory Driver.fromServer({
    required Map<String, dynamic> biker,
    Map<String, dynamic>? location,
    required bool onShift,
    required bool gpsEnabled,
  }) {
    final rawTime = location?['recorded_at']?.toString();
    final rawSpeed = location?['speed_kmh'] ?? location?['speedKmh'];
    final parsedSpeed = rawSpeed is num ? rawSpeed.toDouble() : double.tryParse(rawSpeed?.toString() ?? '');
    return Driver(
      name: (biker['full_name'] ?? biker['name'] ?? 'سائق').toString(),
      phone: (biker['phone'] ?? biker['phone_number'] ?? biker['mobile'] ?? '').toString(),
      lastUpdate: rawTime == null || rawTime.isEmpty ? null : DateTime.parse(rawTime),
      gpsEnabled: gpsEnabled,
      onShift: onShift,
      speed: parsedSpeed ?? 0,
    );
  }

  DriverStatus get status {
    if (!onShift) return DriverStatus.offShift;
    final last = lastUpdate;
    if (last == null || DateTime.now().difference(last.toLocal()) > const Duration(minutes: 2)) {
      return DriverStatus.offline;
    }
    return gpsEnabled ? DriverStatus.online : DriverStatus.gpsOff;
  }
}

int connectedCount(List<Driver> drivers) =>
    drivers.where((driver) => driver.status == DriverStatus.online).length;

enum AlertType { connection, message }

class AppAlert {
  final String driverName, text;
  final AlertType type;
  final DateTime time;
  final bool read;

  const AppAlert({
    required this.driverName,
    required this.text,
    required this.type,
    required this.time,
    this.read = false,
  });

  factory AppAlert.fromServer(Map<String, dynamic> data, {required bool connection}) {
    final rawTime = (data['detected_at'] ?? data['created_at'] ?? data['updated_at'])?.toString();
    return AppAlert(
      driverName: (data['biker_name'] ?? data['full_name'] ?? data['driver_name'] ?? 'سائق').toString(),
      text: (data['message'] ?? data['body'] ?? data['title'] ?? 'تنبيه').toString(),
      type: connection ? AlertType.connection : AlertType.message,
      time: rawTime == null || rawTime.isEmpty ? DateTime.now() : DateTime.parse(rawTime),
      read: data['acknowledged_at'] != null || data['read_at'] != null,
    );
  }

  Map<String, dynamic> toMap() => {
    'biker_name': driverName,
    'message': text,
    'title': text,
    'state': type == AlertType.connection ? 'connection' : 'message',
    'detected_at': time.toIso8601String(),
    'read': read,
  };
}

String timeAgo(DateTime time) {
  final d = DateTime.now().difference(time.toLocal());
  if (d.inMinutes < 1) return 'الآن';
  if (d.inMinutes < 60) return 'منذ ${d.inMinutes} د';
  if (d.inHours < 24) return 'منذ ${d.inHours} س';
  return time.toLocal().toString().substring(0, 16);
}

class AlertsPage extends StatefulWidget {
  final List<AppAlert> alerts;
  const AlertsPage({super.key, required this.alerts});
  @override
  State<AlertsPage> createState() => _AlertsPageState();
}

class _AlertsPageState extends State<AlertsPage> {
  String filter = 'الكل';

  @override
  Widget build(BuildContext context) {
    final filtered = widget.alerts.where((a) => switch (filter) {
      'اتصال وGPS' => a.type == AlertType.connection,
      'رسائل الإدارة' => a.type == AlertType.message,
      'غير المقروءة' => !a.read,
      _ => true,
    }).toList()..sort((a, b) => b.time.compareTo(a.time));
    return Column(children: [
      SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.all(8),
        child: Row(children: [
          for (final f in ['الكل', 'اتصال وGPS', 'رسائل الإدارة', 'غير المقروءة'])
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: ChoiceChip(label: Text(f), selected: filter == f, onSelected: (_) => setState(() => filter = f)),
            ),
        ]),
      ),
      Expanded(
        child: filtered.isEmpty
            ? const Center(child: Text('لا توجد تنبيهات'))
            : ListView.builder(
                itemCount: filtered.length,
                itemBuilder: (_, i) {
                  final a = filtered[i];
                  return ListTile(
                    leading: Icon(a.type == AlertType.connection ? Icons.wifi_off : Icons.notifications),
                    title: Text('${a.driverName}: ${a.text}'),
                    subtitle: Text(timeAgo(a.time)),
                    trailing: a.read ? const Icon(Icons.done, color: Colors.green) : null,
                  );
                },
              ),
      ),
    ]);
  }
}

class ManagerShell extends StatefulWidget {
  final List<Widget> pages;
  final Widget drawer;
  final List<Widget> actions;
  const ManagerShell({
    super.key,
    required this.pages,
    required this.drawer,
    this.actions = const [],
  }) : assert(pages.length == 4);

  @override
  State<ManagerShell> createState() => ManagerShellState();
}

class ManagerShellState extends State<ManagerShell> {
  int index = 0;
  static const titles = ['لوحة التحكم', 'التنبيهات', 'الشفتات', 'المحادثات'];
  void goToPage(int value) {
    if (value < 0 || value >= widget.pages.length) return;
    setState(() => index = value);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(titles[index]), actions: index == 0 ? widget.actions : const []),
    drawer: widget.drawer,
    body: IndexedStack(index: index, children: widget.pages),
    bottomNavigationBar: NavigationBar(
      selectedIndex: index,
      onDestinationSelected: goToPage,
      destinations: const [
        NavigationDestination(icon: Icon(Icons.home_rounded), label: 'الرئيسية'),
        NavigationDestination(icon: Icon(Icons.notifications_rounded), label: 'التنبيهات'),
        NavigationDestination(icon: Icon(Icons.schedule_rounded), label: 'الشفتات'),
        NavigationDestination(icon: Icon(Icons.chat_rounded), label: 'المحادثات'),
      ],
    ),
  );
}
