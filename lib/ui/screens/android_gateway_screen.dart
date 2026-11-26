import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../models/pairing_config.dart';
import '../../services/app_controller.dart';
import '../../utils/phone_utils.dart';
import '../widgets/incoming_call_banner.dart';
import 'sms_thread_screen.dart';

class AndroidGatewayScreen extends StatefulWidget {
  final AppController controller;

  const AndroidGatewayScreen({super.key, required this.controller});

  @override
  State<AndroidGatewayScreen> createState() => _AndroidGatewayScreenState();
}

class _AndroidGatewayScreenState extends State<AndroidGatewayScreen> {
  int _tabIndex = 0;
  final Map<String, bool> _permStatus = {};
  final TextEditingController _iphoneNumCtrl = TextEditingController();
  final TextEditingController _mqttHostCtrl = TextEditingController();
  final TextEditingController _mqttPortCtrl = TextEditingController();
  final TextEditingController _lanPortCtrl = TextEditingController();
  bool _mqttTls = true;
  bool _configPopulated = false;

  @override
  void initState() {
    super.initState();
    _checkPermissions();
    _syncConfigControllers();
  }

  @override
  void dispose() {
    _iphoneNumCtrl.dispose();
    _mqttHostCtrl.dispose();
    _mqttPortCtrl.dispose();
    _lanPortCtrl.dispose();
    super.dispose();
  }

  void _syncConfigControllers() {
    final cfg = widget.controller.pairingConfig;
    if (cfg != null && !_configPopulated) {
      _iphoneNumCtrl.text = cfg.iphoneNumber;
      _mqttHostCtrl.text = cfg.mqttHost;
      _mqttPortCtrl.text = '${cfg.mqttPort}';
      _lanPortCtrl.text = '${cfg.lanPort}';
      _mqttTls = cfg.mqttUseTls;
      _configPopulated = true;
    }
  }

  Future<void> _checkPermissions() async {
    final map = <String, bool>{
      'sms': await Permission.sms.isGranted,
      'phone': await Permission.phone.isGranted,
      'contacts': await Permission.contacts.isGranted,
      'notification': await Permission.notification.isGranted,
      'bleConnect': await Permission.bluetoothConnect.isGranted,
      'bleAdvertise': await Permission.bluetoothAdvertise.isGranted,
    };
    if (!mounted) return;
    setState(() {
      _permStatus
        ..clear()
        ..addAll(map);
    });
  }

  Future<void> _requestAllPermissions() async {
    await [
      Permission.sms,
      Permission.phone,
      Permission.contacts,
      Permission.notification,
      Permission.bluetoothConnect,
      Permission.bluetoothAdvertise,
      Permission.bluetoothScan,
    ].request();
    await _checkPermissions();
    await widget.controller.syncAndroidSystemHistory();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    _syncConfigControllers();

    return Scaffold(
      appBar: AppBar(
        title: const Text('میزبان اندروید (Gateway)'),
        actions: [
          IconButton(
            tooltip: 'به‌روزرسانی وضعیت',
            icon: const Icon(Icons.refresh_rounded),
            onPressed: () async {
              await c.refreshAndroidStatus();
              await _checkPermissions();
              await c.syncAndroidSystemHistory();
            },
          ),
          PopupMenuButton<String>(
            onSelected: (v) {
              if (v == 'switch') {
                c.setRole(DeviceRole.unset);
              }
            },
            itemBuilder: (_) => const [
              PopupMenuItem(
                value: 'switch',
                child: Text('تغییر نقش دستگاه'),
              ),
            ],
          ),
        ],
      ),
      body: Column(
        children: [
          if (c.activeCall != null)
            IncomingCallBanner(
              call: c.activeCall!,
              controller: c,
              isRemote: false,
            ),
          Expanded(
            child: IndexedStack(
              index: _tabIndex,
              children: [
                _buildStatusTab(context, c),
                _buildPairingTab(context, c),
                _buildInboxTab(context, c),
                _buildSettingsTab(context, c),
              ],
            ),
          ),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tabIndex,
        onDestinationSelected: (i) => setState(() => _tabIndex = i),
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.hub_outlined),
            selectedIcon: Icon(Icons.hub_rounded),
            label: 'وضعیت پل',
          ),
          NavigationDestination(
            icon: Icon(Icons.qr_code_2_outlined),
            selectedIcon: Icon(Icons.qr_code_2_rounded),
            label: 'جفت‌سازی',
          ),
          NavigationDestination(
            icon: Icon(Icons.sms_outlined),
            selectedIcon: Icon(Icons.sms_rounded),
            label: 'پیامک‌ها',
          ),
          NavigationDestination(
            icon: Icon(Icons.tune_outlined),
            selectedIcon: Icon(Icons.tune_rounded),
            label: 'تنظیمات',
          ),
        ],
      ),
    );
  }

  Widget _buildStatusTab(BuildContext context, AppController c) {
    final cs = Theme.of(context).colorScheme;
    final allPermsOk = (_permStatus['sms'] ?? false) &&
        (_permStatus['phone'] ?? false) &&
        (_permStatus['notification'] ?? false);

    return RefreshIndicator(
      onRefresh: () async {
        await c.refreshAndroidStatus();
        await _checkPermissions();
      },
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            color: c.androidServiceRunning ? cs.primaryContainer : cs.surfaceContainerHighest,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            child: Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Icon(
                        c.androidServiceRunning ? Icons.check_circle_rounded : Icons.pause_circle_outline_rounded,
                        size: 36,
                        color: c.androidServiceRunning ? Colors.green.shade700 : cs.onSurfaceVariant,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              c.androidServiceRunning ? 'سرویس پل تماس فعال است' : 'سرویس غیرفعال است',
                              style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              c.androidServiceRunning
                                  ? 'حتی با قفل بودن صفحه، تماس‌ها و پیامک‌ها به آیفون ارسال می‌شوند.'
                                  : 'برای شروع همگام‌سازی، سرویس را فعال کنید.',
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: c.androidServiceRunning ? Colors.red.shade600 : Colors.green.shade600,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(vertical: 12),
                    ),
                    onPressed: () async {
                      if (c.androidServiceRunning) {
                        await c.stopAndroidGateway();
                      } else {
                        await _requestAllPermissions();
                        await c.startAndroidGateway();
                      }
                    },
                    icon: Icon(c.androidServiceRunning ? Icons.stop_rounded : Icons.play_arrow_rounded),
                    label: Text(c.androidServiceRunning ? 'توقف سرویس' : 'راه‌اندازی سرویس ۲۴ ساعته'),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Text('کانال‌های انتقال فعال', style: Theme.of(context).textTheme.titleSmall),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: _MetricChip(
                  icon: Icons.wifi_rounded,
                  title: 'Wi-Fi LAN',
                  value: '${c.androidLanClients} متصل',
                  active: c.androidLanClients > 0,
                  sub: c.androidIps.isNotEmpty ? c.androidIps.first : 'بدون IP',
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _MetricChip(
                  icon: Icons.bluetooth_connected_rounded,
                  title: 'Bluetooth',
                  value: '${c.androidBleClients} متصل',
                  active: c.androidBleClients > 0,
                  sub: c.androidServiceRunning ? 'آماده جفت' : 'خاموش',
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _MetricChip(
                  icon: Icons.cloud_done_rounded,
                  title: 'Cloud TLS',
                  value: c.androidMqttConnected ? 'متصل' : 'آفلاین',
                  active: c.androidMqttConnected,
                  sub: c.pairingConfig?.mqttHost ?? 'emqx',
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Card(
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Icon(
                        allPermsOk ? Icons.verified_user_rounded : Icons.security_rounded,
                        color: allPermsOk ? Colors.green : Colors.orange,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'مجوزهای حیاتی سیستم',
                          style: Theme.of(context).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.bold),
                        ),
                      ),
                      TextButton(
                        onPressed: _requestAllPermissions,
                        child: const Text('درخواست همه'),
                      ),
                    ],
                  ),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      _PermBadge('پیامک (SMS)', _permStatus['sms'] ?? false),
                      _PermBadge('تماس و CallLog', _permStatus['phone'] ?? false),
                      _PermBadge('مخاطبین', _permStatus['contacts'] ?? false),
                      _PermBadge('اعلان‌ها', _permStatus['notification'] ?? false),
                      _PermBadge('بلوتوث', (_permStatus['bleConnect'] ?? false) && (_permStatus['bleAdvertise'] ?? false)),
                      _PermBadge('معافیت باتری', c.batteryOptIgnored),
                    ],
                  ),
                  if (!c.batteryOptIgnored) ...[
                    const SizedBox(height: 10),
                    OutlinedButton.icon(
                      onPressed: () async {
                        await c.androidBridge.requestIgnoreBatteryOptimization();
                        await Future.delayed(const Duration(seconds: 1));
                        await c.refreshAndroidStatus();
                      },
                      icon: const Icon(Icons.battery_saver_rounded),
                      label: const Text('غیرفعال کردن بهینه‌سازی باتری (پیشنهادی)'),
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          Text('گزارش رویدادها', style: Theme.of(context).textTheme.titleSmall),
          const SizedBox(height: 8),
          if (c.logs.isEmpty)
            const Card(
              child: Padding(
                padding: EdgeInsets.all(16),
                child: Text('هنوز رویدادی ثبت نشده است.'),
              ),
            )
          else
            ...c.logs.take(15).map(
                  (log) => ListTile(
                    dense: true,
                    leading: const Icon(Icons.bolt_rounded, size: 18),
                    title: Text(log.text),
                    subtitle: Text(PhoneUtils.formatJalaliTime(log.timestamp)),
                    trailing: log.via.isNotEmpty
                        ? Chip(label: Text(log.via.toUpperCase(), style: const TextStyle(fontSize: 10)))
                        : null,
                  ),
                ),
        ],
      ),
    );
  }

  Widget _buildPairingTab(BuildContext context, AppController c) {
    final cfg = c.pairingConfig;
    if (cfg == null) {
      return const Center(child: CircularProgressIndicator());
    }
    final code = cfg.toPairingCode();

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Card(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              children: [
                Text(
                  'اسکن کد با آیفون',
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 6),
                const Text(
                  'در برنامه PhoneBridge روی آیفون، به تب «تنظیمات و اتصال» بروید و این QR کد را اسکن کنید:',
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 18),
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(18),
                  ),
                  child: QrImageView(
                    data: code,
                    size: 220,
                    backgroundColor: Colors.white,
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  'شناسه پل: ${cfg.bridgeId}',
                  style: Theme.of(context).textTheme.labelMedium,
                ),
                if (cfg.lanIps.isNotEmpty)
                  Text(
                    'آدرس وای‌فای: ${cfg.lanIps.join(" , ")}:${cfg.lanPort}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: () {
                          Clipboard.setData(ClipboardData(text: code));
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(content: Text('کد جفت‌سازی رمزنگاری‌شده کپی شد.')),
                          );
                        },
                        icon: const Icon(Icons.copy_rounded),
                        label: const Text('کپی کد اتصال'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      onPressed: () async {
                        final confirm = await showDialog<bool>(
                          context: context,
                          builder: (ctx) => AlertDialog(
                            title: const Text('تولید کلید امنیتی جدید؟'),
                            content: const Text(
                              'با تغییر کلید، باید آیفون را دوباره جفت کنید.',
                            ),
                            actions: [
                              TextButton(
                                onPressed: () => Navigator.pop(ctx, false),
                                child: const Text('انصراف'),
                              ),
                              FilledButton(
                                onPressed: () => Navigator.pop(ctx, true),
                                child: const Text('تایید'),
                              ),
                            ],
                          ),
                        );
                        if (confirm == true) {
                          await c.regeneratePairingKey();
                        }
                      },
                      icon: const Icon(Icons.key_rounded),
                      label: const Text('کلید جدید'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildInboxTab(BuildContext context, AppController c) {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 6),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  'پیامک‌های همگام‌سازی شده (${PhoneUtils.toPersianDigits("${c.threads.length}")})',
                  style: Theme.of(context).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.bold),
                ),
              ),
              TextButton.icon(
                onPressed: c.syncing ? null : c.syncAndroidSystemHistory,
                icon: const Icon(Icons.sync_rounded, size: 18),
                label: const Text('خواندن از گوشی'),
              ),
            ],
          ),
        ),
        Expanded(
          child: c.threads.isEmpty
              ? const Center(child: Text('پیامکی یافت نشد. مجوز SMS را بررسی و همگام‌سازی کنید.'))
              : ListView.separated(
                  itemCount: c.threads.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (ctx, idx) {
                    final t = c.threads[idx];
                    return ListTile(
                      leading: CircleAvatar(
                        child: Text(t.title.isNotEmpty ? t.title[0] : '?'),
                      ),
                      title: Directionality(
                        textDirection: PhoneUtils.looksLikePhoneNumber(t.title)
                            ? TextDirection.ltr
                            : TextDirection.rtl,
                        child: Text(
                          t.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.right,
                        ),
                      ),
                      subtitle: Text(t.latestBody, maxLines: 1, overflow: TextOverflow.ellipsis),
                      trailing: Text(
                        PhoneUtils.formatJalaliTime(t.latestTimestamp),
                        style: Theme.of(ctx).textTheme.labelSmall,
                      ),
                      onTap: () {
                        Navigator.of(ctx).push(
                          MaterialPageRoute(
                            builder: (_) => SmsThreadScreen(
                              controller: c,
                              normalizedAddress: t.normalizedAddress,
                              displayAddress: t.displayAddress,
                              contactName: t.contactName,
                            ),
                          ),
                        );
                      },
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildSettingsTab(BuildContext context, AppController c) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Card(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'تنظیمات دایورت و شبکه',
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _iphoneNumCtrl,
                  keyboardType: TextInputType.phone,
                  textDirection: TextDirection.ltr,
                  decoration: const InputDecoration(
                    labelText: 'شماره سیم‌کارت آیفون (برای دایورت هوشمند)',
                    hintText: '09123456789',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _lanPortCtrl,
                  keyboardType: TextInputType.number,
                  textDirection: TextDirection.ltr,
                  decoration: const InputDecoration(
                    labelText: 'پورت شبکه محلی (LAN WebSocket)',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _mqttHostCtrl,
                  textDirection: TextDirection.ltr,
                  decoration: const InputDecoration(
                    labelText: 'سرور MQTT ابری',
                    hintText: 'broker.emqx.io',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _mqttPortCtrl,
                        keyboardType: TextInputType.number,
                        textDirection: TextDirection.ltr,
                        decoration: const InputDecoration(
                          labelText: 'پورت MQTT',
                          border: OutlineInputBorder(),
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: SwitchListTile(
                        title: const Text('رمزنگاری TLS'),
                        value: _mqttTls,
                        onChanged: (v) => setState(() => _mqttTls = v),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                FilledButton.icon(
                  onPressed: () async {
                    await c.updateGatewaySettings(
                      iphoneNumber: _iphoneNumCtrl.text.trim(),
                      lanPort: int.tryParse(_lanPortCtrl.text.trim()) ?? 8765,
                      mqttHost: _mqttHostCtrl.text.trim(),
                      mqttPort: int.tryParse(_mqttPortCtrl.text.trim()) ?? 8883,
                      mqttUseTls: _mqttTls,
                    );
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('تنظیمات ذخیره و سرویس‌ها مجدد متصل شدند.')),
                    );
                  },
                  icon: const Icon(Icons.save_rounded),
                  label: const Text('ذخیره تنظیمات'),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _MetricChip extends StatelessWidget {
  final IconData icon;
  final String title;
  final String value;
  final String sub;
  final bool active;

  const _MetricChip({
    required this.icon,
    required this.title,
    required this.value,
    required this.sub,
    required this.active,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final color = active ? Colors.green.shade600 : cs.onSurfaceVariant;
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: active ? Colors.green.withValues(alpha: 0.1) : cs.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: active ? Colors.green.withValues(alpha: 0.4) : cs.outlineVariant,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 16, color: color),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  title,
                  style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(value, style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: color)),
          const SizedBox(height: 2),
          Text(sub, style: const TextStyle(fontSize: 10), overflow: TextOverflow.ellipsis),
        ],
      ),
    );
  }
}

class _PermBadge extends StatelessWidget {
  final String label;
  final bool granted;

  const _PermBadge(this.label, this.granted);

  @override
  Widget build(BuildContext context) {
    return Chip(
      avatar: Icon(
        granted ? Icons.check_circle_rounded : Icons.cancel_rounded,
        size: 16,
        color: granted ? Colors.green : Colors.red,
      ),
      label: Text(label, style: const TextStyle(fontSize: 11)),
      visualDensity: VisualDensity.compact,
    );
  }
}
