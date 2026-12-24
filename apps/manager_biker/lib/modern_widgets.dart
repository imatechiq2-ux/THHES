import 'package:flutter/material.dart';

class DynamicIsland extends StatefulWidget {
  final int total, connected;
  final List<String> problems;
  const DynamicIsland({super.key, required this.total, required this.connected, this.problems = const []});
  @override
  State<DynamicIsland> createState() => _DynamicIslandState();
}
class _DynamicIslandState extends State<DynamicIsland> with SingleTickerProviderStateMixin {
  bool open = false;
  late final AnimationController pulse = AnimationController(vsync: this, duration: const Duration(milliseconds: 900))..repeat(reverse: true);
  @override
  void dispose() { pulse.dispose(); super.dispose(); }
  @override
  Widget build(BuildContext context) {
    final bad = widget.problems.isNotEmpty;
    final color = bad ? const Color(0xFFFF5252) : widget.connected > 0 ? const Color(0xFF34D399) : const Color(0xFF9CA3AF);
    final title = bad ? '${widget.problems.length} يحتاج انتباهك' : widget.connected > 0 ? '${widget.connected} متصل الآن' : 'لا يوجد سائق متصل';
    return Center(child: GestureDetector(
      onTap: () => setState(() => open = !open),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 350), curve: Curves.easeOutCubic,
        width: open ? MediaQuery.sizeOf(context).width - 24 : 240,
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
        decoration: BoxDecoration(color: const Color(0xFF0B0F19), borderRadius: BorderRadius.circular(30), boxShadow: [BoxShadow(color: color.withAlpha(90), blurRadius: 18, offset: const Offset(0, 6))]),
        child: AnimatedSize(duration: const Duration(milliseconds: 350), alignment: Alignment.topCenter,
          child: DefaultTextStyle.merge(style: const TextStyle(color: Colors.white), child: Column(children: [
            Row(children: [
              FadeTransition(opacity: Tween(begin: 0.3, end: 1.0).animate(pulse), child: Icon(Icons.circle, size: 12, color: color)),
              const SizedBox(width: 10), Expanded(child: Text(title, style: const TextStyle(fontWeight: FontWeight.bold))),
              Icon(open ? Icons.expand_less : Icons.expand_more, color: Colors.white70),
            ]),
            if (open) ...[
              const Divider(color: Colors.white24),
              Text('المتصلون ${widget.connected} من ${widget.total}'),
              for (final p in widget.problems) Text(p, style: TextStyle(color: color)),
            ],
          ])),
        ),
      ),
    ));
  }
}

class ColorStatCard extends StatelessWidget {
  final String label; final int value; final IconData icon; final Color color; final VoidCallback? onTap;
  const ColorStatCard({super.key, required this.label, required this.value, required this.icon, required this.color, this.onTap});
  @override
  Widget build(BuildContext context) {
    final surface = Theme.of(context).colorScheme.surface;
    return Material(color: Color.alphaBlend(color.withAlpha(28), surface), borderRadius: BorderRadius.circular(22),
      child: InkWell(borderRadius: BorderRadius.circular(22), onTap: onTap,
        child: Padding(padding: const EdgeInsets.all(12), child: Row(children: [
          Container(padding: const EdgeInsets.all(10), decoration: BoxDecoration(
            gradient: LinearGradient(colors: [color, Color.lerp(color, Colors.black, 0.25)!]),
            borderRadius: BorderRadius.circular(16)), child: Icon(icon, color: Colors.white)),
          const SizedBox(width: 12),
          Expanded(child: FittedBox(fit: BoxFit.scaleDown, alignment: AlignmentDirectional.centerStart,
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              TweenAnimationBuilder<double>(tween: Tween(end: value.toDouble()), duration: const Duration(milliseconds: 600),
                builder: (_, v, __) => Text('${v.round()}', style: const TextStyle(fontSize: 28, fontWeight: FontWeight.w800))),
              Text(label),
            ]))),
        ]))),
    );
  }
}

class ModernBottomBar extends StatelessWidget {
  final int index; final ValueChanged<int> onChanged;
  const ModernBottomBar({super.key, required this.index, required this.onChanged});
  static const items = [
    (Icons.home_rounded, 'الرئيسية', Color(0xFF3B82F6)),
    (Icons.notifications_rounded, 'التنبيهات', Color(0xFFF59E0B)),
    (Icons.schedule_rounded, 'الشفتات', Color(0xFF8B5CF6)),
    (Icons.chat_rounded, 'المحادثات', Color(0xFF10B981)),
  ];
  @override
  Widget build(BuildContext context) => SafeArea(child: Padding(
    padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
    child: ClipRRect(borderRadius: BorderRadius.circular(28), child: NavigationBar(
      selectedIndex: index, onDestinationSelected: onChanged,
      indicatorColor: items[index].$3.withAlpha(45),
      destinations: [for (final (icon, label, color) in items) NavigationDestination(icon: Icon(icon, color: color), label: label)],
    )),
  ));
}
