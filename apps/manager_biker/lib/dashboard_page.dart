import 'dart:async';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import 'track_manager_updates.dart';
import 'modern_widgets.dart';

class LiveDriver {
  final Driver info;
  final String id;
  final String? avatarUrl;
  final double heading;
  final double? lat, lng;
  const LiveDriver({required this.info, required this.id, required this.lat, required this.lng, this.avatarUrl, this.heading = 0});

  bool get isStopped => info.status == DriverStatus.online && info.speed < 3;
  bool get needsAttention => info.status == DriverStatus.gpsOff || info.status == DriverStatus.offline;
  String get label => switch (info.status) {
    DriverStatus.online => isStopped ? 'متوقف' : 'يتحرك',
    DriverStatus.gpsOff => 'GPS متوقف',
    DriverStatus.offline => 'لا يوجد اتصال',
    DriverStatus.offShift => 'خارج الشفت',
  };
  Color get color => switch (info.status) {
    DriverStatus.online => isStopped ? Colors.orange : Colors.green,
    DriverStatus.offShift => Colors.grey,
    _ => Colors.red,
  };
}

double distanceKm(double lat1, double lng1, double lat2, double lng2) {
  double rad(double d) => d * pi / 180;
  final a = pow(sin(rad(lat2 - lat1) / 2), 2) +
      cos(rad(lat1)) * cos(rad(lat2)) * pow(sin(rad(lng2 - lng1) / 2), 2);
  return 6371 * 2 * asin(sqrt(a));
}

class DashboardPage extends StatefulWidget {
  final List<LiveDriver> drivers;
  final double? restaurantLat, restaurantLng;
  final int endShiftRequests, shifts;
  final Widget Function(List<LiveDriver>) mapBuilder;
  final Future<void> Function() onRefresh;
  final void Function(LiveDriver, String) onSendAlert;
  final void Function(LiveDriver) onHistory;
  final VoidCallback onEndShiftRequests, onShifts, onOpenTrackMaps;

  const DashboardPage({
    super.key, required this.drivers, required this.restaurantLat,
    required this.restaurantLng, required this.endShiftRequests,
    required this.shifts, required this.mapBuilder, required this.onRefresh,
    required this.onSendAlert, required this.onHistory,
    required this.onEndShiftRequests, required this.onShifts,
    required this.onOpenTrackMaps,
  });

  @override
  State<DashboardPage> createState() => _DashboardPageState();
}

class _DashboardPageState extends State<DashboardPage> {
  Timer? timer;
  String query = '';
  bool refreshing = false;
  final stoppedSince = <String, DateTime>{};

  @override
  void initState() {
    super.initState();
    trackStops();
    timer = Timer.periodic(const Duration(seconds: 15), (_) => refresh());
  }

  @override
  void didUpdateWidget(covariant DashboardPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    trackStops();
  }

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  void trackStops() {
    for (final d in widget.drivers) {
      if (d.isStopped) {
        stoppedSince.putIfAbsent(d.info.phone, DateTime.now);
      } else {
        stoppedSince.remove(d.info.phone);
      }
    }
  }

  Future<void> refresh() async {
    if (refreshing) return;
    refreshing = true;
    try {
      await widget.onRefresh();
    } catch (_) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('تعذر التحديث، تحقق من الاتصال')),
      );
    } finally {
      refreshing = false;
      if (mounted) setState(trackStops);
    }
  }

  double? toRestaurant(LiveDriver d) {
    final lat = widget.restaurantLat, lng = widget.restaurantLng;
    if (lat == null || lng == null || d.lat == null || d.lng == null) return null;
    return distanceKm(lat, lng, d.lat!, d.lng!);
  }

  Widget driverCard(LiveDriver d, bool nearest) {
    final since = stoppedSince[d.info.phone];
    final minutes = since == null ? 0 : DateTime.now().difference(since).inMinutes;
    final distance = toRestaurant(d);
    final last = d.info.lastUpdate;
    final status = d.isStopped && minutes > 0 ? 'متوقف منذ $minutes د' : d.label;
    return Card(child: Column(children: [
      ListTile(
        leading: Icon(Icons.delivery_dining, color: d.color),
        title: Text(nearest ? '${d.info.name} (الأقرب)' : d.info.name),
        subtitle: Text(
          '$status · ${distance == null ? 'المسافة غير متاحة' : '${distance.toStringAsFixed(1)} كم عن المطعم'}\n'
          '${last == null ? 'لا يوجد تحديث' : 'آخر تحديث ${timeAgo(last)}'}',
          style: TextStyle(color: d.needsAttention ? Colors.red : null),
        ),
        isThreeLine: true,
      ),
      OverflowBar(alignment: MainAxisAlignment.end, children: [
        IconButton(tooltip: 'اتصال', icon: const Icon(Icons.call),
          onPressed: () => launchUrl(Uri(scheme: 'tel', path: d.info.phone))),
        IconButton(tooltip: 'السجل', icon: const Icon(Icons.history), onPressed: () => widget.onHistory(d)),
        PopupMenuButton<String>(
          tooltip: 'إرسال تنبيه',
          icon: const Icon(Icons.notifications_active),
          onSelected: (m) => widget.onSendAlert(d, m),
          itemBuilder: (_) => const [
            PopupMenuItem(value: 'تأخرت', child: Text('تأخرت')),
            PopupMenuItem(value: 'تحرك', child: Text('تحرك')),
            PopupMenuItem(value: 'ارجع للمطعم', child: Text('ارجع للمطعم')),
          ],
        ),
      ]),
    ]));
  }

  @override
  Widget build(BuildContext context) {
    final all = widget.drivers;
    final problems = all.where((d) => d.needsAttention).toList();
    final connected = connectedCount([for (final d in all) d.info]);
    final available = all.where((d) => d.info.status == DriverStatus.online).toList()
      ..sort((a, b) => (toRestaurant(a) ?? double.infinity).compareTo(toRestaurant(b) ?? double.infinity));
    final shown = all.where((d) => d.info.name.toLowerCase().contains(query.trim().toLowerCase())).toList()
      ..sort((a, b) => (b.needsAttention ? 1 : 0) - (a.needsAttention ? 1 : 0));
    return RefreshIndicator(
      onRefresh: refresh,
      child: ListView(padding: const EdgeInsets.all(12), children: [
        DynamicIsland(
          total: all.length,
          connected: connected,
          problems: [for (final d in problems) '${d.info.name}: ${d.label}'],
        ),
        const SizedBox(height: 16),
        GridView.count(
          crossAxisCount: 2, childAspectRatio: 1.8, crossAxisSpacing: 10, mainAxisSpacing: 10,
          shrinkWrap: true, physics: const NeverScrollableScrollPhysics(),
          children: [
            ColorStatCard(label: 'سائقون', value: all.length, icon: Icons.delivery_dining_rounded, color: const Color(0xFF3B82F6)),
            ColorStatCard(label: 'متصلون', value: connected, icon: Icons.wifi_rounded, color: const Color(0xFF10B981)),
            ColorStatCard(label: 'طلبات إنهاء', value: widget.endShiftRequests, icon: Icons.assignment_turned_in_rounded, color: const Color(0xFFF59E0B), onTap: widget.onEndShiftRequests),
            ColorStatCard(label: 'الشفتات', value: widget.shifts, icon: Icons.schedule_rounded, color: const Color(0xFF8B5CF6), onTap: widget.onShifts),
          ],
        ),
        const SizedBox(height: 14),
        ClipRRect(
          borderRadius: BorderRadius.circular(24),
          child: all.isEmpty && (widget.restaurantLat == null || widget.restaurantLng == null)
              ? Container(
                  height: 320,
                  color: Theme.of(context).colorScheme.surfaceContainerHighest,
                  alignment: Alignment.center,
                  padding: const EdgeInsets.all(24),
                  child: const Text('لا يوجد سائقون، ولم يتم حفظ موقع المطعم بعد.', textAlign: TextAlign.center),
                )
              : SizedBox(height: 320, child: widget.mapBuilder(all)),
        ),
        Wrap(alignment: WrapAlignment.spaceBetween, children: [
          TextButton.icon(
            icon: const Icon(Icons.fullscreen), label: const Text('ملء الشاشة'),
            onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => Scaffold(
              appBar: AppBar(title: const Text('التتبع المباشر')), body: widget.mapBuilder(all),
            ))),
          ),
          TextButton.icon(icon: const Icon(Icons.explore), label: const Text('Track Maps'), onPressed: widget.onOpenTrackMaps),
        ]),
        TextField(
          decoration: const InputDecoration(prefixIcon: Icon(Icons.search), hintText: 'ابحث عن سائق'),
          onChanged: (v) => setState(() => query = v),
        ),
        for (final d in shown) driverCard(d, available.isNotEmpty && d == available.first),
        if (shown.isEmpty) const Padding(padding: EdgeInsets.all(24), child: Center(child: Text('لا يوجد سائقون'))),
      ]),
    );
  }
}
