import 'package:material_ui/material_ui.dart';

import '../../models/call_record.dart';
import '../../models/pairing_config.dart';
import '../../services/app_controller.dart';
import '../../utils/phone_utils.dart';
import '../widgets/incoming_call_banner.dart';
import 'qr_scanner_screen.dart';
import 'sms_thread_screen.dart';

class IosHomeScreen extends StatefulWidget {
  final AppController controller;

  const IosHomeScreen({super.key, required this.controller});

  @override
  State<IosHomeScreen> createState() => _IosHomeScreenState();
}

class _IosHomeScreenState extends State<IosHomeScreen> {
  int _tabIndex = 0;
  String _smsQuery = '';
  String _dialBuffer = '';

  final TextEditingController _pairCodeCtrl = TextEditingController();
  final TextEditingController _iphoneNumCtrl = TextEditingController();
  final TextEditingController _lanIpCtrl = TextEditingController();
  final TextEditingController _lanPortCtrl = TextEditingController();
  final TextEditingController _mqttHostCtrl = TextEditingController();
  final TextEditingController _mqttPortCtrl = TextEditingController();
  bool _mqttTls = true;
  bool _enableLan = true;
  bool _enableBle = true;
  bool _enableMqtt = true;
  String? _lastConfigSignature;

  @override
  void dispose() {
    _pairCodeCtrl.dispose();
    _iphoneNumCtrl.dispose();
    _lanIpCtrl.dispose();
    _lanPortCtrl.dispose();
    _mqttHostCtrl.dispose();
    _mqttPortCtrl.dispose();
    super.dispose();
  }

  void _syncSettingFields(PairingConfig? cfg) {
    if (cfg == null) return;
    final sig =
        '${cfg.bridgeId}|${cfg.iphoneNumber}|${cfg.lanIps.join(",")}|${cfg.lanPort}|${cfg.mqttHost}|${cfg.mqttPort}|${cfg.enableLan}|${cfg.enableBle}|${cfg.enableMqtt}';
    if (_lastConfigSignature == sig) return;
    _lastConfigSignature = sig;
    _iphoneNumCtrl.text = cfg.iphoneNumber;
    _lanIpCtrl.text = cfg.primaryLanIp ?? '';
    _lanPortCtrl.text = '${cfg.lanPort}';
    _mqttHostCtrl.text = cfg.mqttHost;
    _mqttPortCtrl.text = '${cfg.mqttPort}';
    _mqttTls = cfg.mqttUseTls;
    _enableLan = cfg.enableLan;
    _enableBle = cfg.enableBle;
    _enableMqtt = cfg.enableMqtt;
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    _syncSettingFields(c.pairingConfig);

    final unreadTotal = c.threads.fold<int>(0, (sum, t) => sum + t.unreadCount);

    return Scaffold(
      appBar: AppBar(
        title: const Text('PhoneBridge • کنترل آیفون'),
        actions: [
          if (c.syncing)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 12),
              child: Center(
                child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
              ),
            )
          else
            IconButton(
              tooltip: 'همگام‌سازی با اندروید',
              icon: const Icon(Icons.sync_rounded),
              onPressed: c.pairingConfig == null ? null : c.requestRemoteSync,
            ),
          PopupMenuButton<String>(
            onSelected: (v) {
              if (v == 'switch') c.setRole(DeviceRole.unset);
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'switch', child: Text('تغییر نقش دستگاه')),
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
              isRemote: true,
            ),
          if (c.statusFeedback != null)
            Container(
              width: double.infinity,
              margin: const EdgeInsets.fromLTRB(12, 6, 12, 0),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.secondaryContainer,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                children: [
                  const Icon(Icons.info_outline_rounded, size: 18),
                  const SizedBox(width: 8),
                  Expanded(child: Text(c.statusFeedback!, style: const TextStyle(fontSize: 13))),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.close_rounded, size: 18),
                    onPressed: c.clearStatusFeedback,
                  ),
                ],
              ),
            ),
          Expanded(
            child: IndexedStack(
              index: _tabIndex,
              children: [
                _buildDashboardTab(context, c),
                _buildSmsTab(context, c),
                _buildCallsTab(context, c),
                _buildSettingsTab(context, c),
              ],
            ),
          ),
        ],
      ),
      floatingActionButton: _tabIndex == 1
          ? FloatingActionButton.extended(
              onPressed: () => _showComposeSmsDialog(context, c),
              icon: const Icon(Icons.edit_rounded),
              label: const Text('پیامک جدید'),
            )
          : null,
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tabIndex,
        onDestinationSelected: (i) => setState(() => _tabIndex = i),
        destinations: [
          const NavigationDestination(
            icon: Icon(Icons.dashboard_outlined),
            selectedIcon: Icon(Icons.dashboard_rounded),
            label: 'داشبورد',
          ),
          NavigationDestination(
            icon: Badge(
              isLabelVisible: unreadTotal > 0,
              label: Text('$unreadTotal'),
              child: const Icon(Icons.sms_outlined),
            ),
            selectedIcon: Badge(
              isLabelVisible: unreadTotal > 0,
              label: Text('$unreadTotal'),
              child: const Icon(Icons.sms_rounded),
            ),
            label: 'پیامک‌ها',
          ),
          const NavigationDestination(
            icon: Icon(Icons.call_outlined),
            selectedIcon: Icon(Icons.call_rounded),
            label: 'تماس‌ها',
          ),
          const NavigationDestination(
            icon: Icon(Icons.qr_code_scanner_outlined),
            selectedIcon: Icon(Icons.qr_code_scanner_rounded),
            label: 'اتصال و تنظیمات',
          ),
        ],
      ),
    );
  }

  Widget _buildDashboardTab(BuildContext context, AppController c) {
    final cs = Theme.of(context).colorScheme;
    final st = c.remoteState;
    final paired = c.pairingConfig != null && c.pairingConfig!.isValid;

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        if (!paired)
          Card(
            color: cs.errorContainer,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    'هنوز به گوشی اندروید متصل نشده‌اید',
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 6),
                  const Text('برای همگام‌سازی تماس‌ها و پیامک‌ها، QR کد گوشی اندروید را اسکن یا کد اتصال را وارد کنید.'),
                  const SizedBox(height: 12),
                  FilledButton.icon(
                    onPressed: () => setState(() => _tabIndex = 3),
                    icon: const Icon(Icons.qr_code_scanner_rounded),
                    label: const Text('جفت‌سازی با گوشی اندروید'),
                  ),
                ],
              ),
            ),
          )
        else ...[
          Row(
            children: [
              Expanded(
                child: _StatusTile(
                  icon: Icons.wifi_rounded,
                  title: 'Wi-Fi LAN',
                  connected: st.lanConnected,
                  detail: st.lanConnected ? (st.lanEndpoint ?? 'متصل') : 'آفلاین',
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _StatusTile(
                  icon: Icons.bluetooth_connected_rounded,
                  title: 'Bluetooth',
                  connected: st.bleConnected,
                  detail: st.bleConnected ? 'متصل' : (st.bleScanning ? 'در حال جستجو' : 'خاموش'),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _StatusTile(
                  icon: Icons.cloud_done_rounded,
                  title: 'Cloud TLS',
                  connected: st.mqttConnected,
                  detail: st.mqttConnected ? 'آنلاین' : 'قطع',
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Card(
            color: c.forwardingActive ? cs.primaryContainer : cs.surfaceContainerHighest,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      CircleAvatar(
                        backgroundColor: c.forwardingActive ? Colors.green.shade600 : cs.outline,
                        foregroundColor: Colors.white,
                        child: const Icon(Icons.phone_forwarded_rounded),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'انتقال تماس به آیفون (دایورت هوشمند)',
                              style: Theme.of(context).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.bold),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              c.forwardingActive
                                  ? 'فعال — تماس‌های خط اندروید مستقیماً روی آیفون زنگ می‌خورند'
                                  : 'غیرفعال — با زدن دکمه زیر، تماس‌های اندروید را به آیفون منتقل کنید',
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: st.anyConnected
                              ? () => c.toggleSmartForwarding(!c.forwardingActive)
                              : null,
                          icon: Icon(c.forwardingActive ? Icons.call_end_rounded : Icons.phone_forwarded_rounded),
                          label: Text(c.forwardingActive ? 'لغو دایورت (##21#)' : 'فعال‌سازی دایورت روی آیفون'),
                        ),
                      ),
                    ],
                  ),
                  if ((c.pairingConfig?.iphoneNumber ?? '').isEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                        'توجه: شماره آیفون را در تب «اتصال و تنظیمات» وارد کنید.',
                        style: TextStyle(fontSize: 11, color: cs.error),
                      ),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () => _showComposeSmsDialog(context, c),
                  icon: const Icon(Icons.sms_rounded),
                  label: const Text('ارسال پیامک جدید'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () => setState(() => _tabIndex = 2),
                  icon: const Icon(Icons.dialpad_rounded),
                  label: const Text('شماره‌گیر تماس'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text('آخرین رویدادها', style: Theme.of(context).textTheme.titleSmall),
              TextButton(
                onPressed: c.remoteTransport.reconnectNow,
                child: const Text('تلاش مجدد اتصال'),
              ),
            ],
          ),
          if (c.logs.isEmpty)
            const Card(
              child: Padding(
                padding: EdgeInsets.all(14),
                child: Text('آماده دریافت تماس و پیامک از اندروید...'),
              ),
            )
          else
            ...c.logs.take(12).map(
                  (log) => ListTile(
                    dense: true,
                    leading: const Icon(Icons.notifications_active_outlined, size: 18),
                    title: Text(log.text),
                    subtitle: Text(PhoneUtils.formatJalaliTime(log.timestamp)),
                    trailing: log.via.isNotEmpty
                        ? Chip(label: Text(log.via.toUpperCase(), style: const TextStyle(fontSize: 10)))
                        : null,
                  ),
                ),
        ],
      ],
    );
  }

  Widget _buildSmsTab(BuildContext context, AppController c) {
    final filtered = _smsQuery.isEmpty
        ? c.threads
        : c.threads.where((t) {
            final q = _smsQuery.toLowerCase();
            return t.title.toLowerCase().contains(q) ||
                t.displayAddress.toLowerCase().contains(q) ||
                t.latestBody.toLowerCase().contains(q);
          }).toList();

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
          child: TextField(
            decoration: InputDecoration(
              hintText: 'جستجو در پیامک‌ها یا شماره‌ها...',
              prefixIcon: const Icon(Icons.search_rounded),
              isDense: true,
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(14)),
            ),
            onChanged: (v) => setState(() => _smsQuery = v.trim()),
          ),
        ),
        Expanded(
          child: filtered.isEmpty
              ? const Center(child: Text('پیامکی برای نمایش وجود ندارد.'))
              : ListView.separated(
                  itemCount: filtered.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (ctx, i) {
                    final t = filtered[i];
                    return ListTile(
                      leading: CircleAvatar(
                        child: Text(t.title.isNotEmpty ? t.title[0] : '?'),
                      ),
                      title: Row(
                        children: [
                          Expanded(
                            child: Directionality(
                              textDirection: PhoneUtils.looksLikePhoneNumber(t.title)
                                  ? TextDirection.ltr
                                  : TextDirection.rtl,
                              child: Text(
                                t.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                textAlign: TextAlign.right,
                                style: TextStyle(
                                  fontWeight: t.unreadCount > 0 ? FontWeight.bold : FontWeight.w500,
                                ),
                              ),
                            ),
                          ),
                          Text(
                            PhoneUtils.formatJalaliTime(t.latestTimestamp),
                            style: Theme.of(ctx).textTheme.labelSmall,
                          ),
                        ],
                      ),
                      subtitle: Row(
                        children: [
                          Expanded(
                            child: Text(
                              t.latestBody,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          if (t.unreadCount > 0)
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                              decoration: BoxDecoration(
                                color: Theme.of(ctx).colorScheme.primary,
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: Text(
                                '${t.unreadCount}',
                                style: const TextStyle(color: Colors.white, fontSize: 11),
                              ),
                            ),
                        ],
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

  Widget _buildCallsTab(BuildContext context, AppController c) {
    return ListView(
      padding: const EdgeInsets.all(14),
      children: [
        Card(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              children: [
                Directionality(
                  textDirection: TextDirection.ltr,
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          _dialBuffer.isEmpty ? 'شماره را وارد کنید...' : _dialBuffer,
                          textAlign: TextAlign.center,
                          style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                                color: _dialBuffer.isEmpty
                                    ? Theme.of(context).colorScheme.onSurfaceVariant
                                    : null,
                              ),
                        ),
                      ),
                      if (_dialBuffer.isNotEmpty)
                        IconButton(
                          icon: const Icon(Icons.backspace_outlined),
                          onPressed: () {
                            setState(() {
                              _dialBuffer = _dialBuffer.substring(0, _dialBuffer.length - 1);
                            });
                          },
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                Directionality(
                  textDirection: TextDirection.ltr,
                  child: GridView.count(
                    crossAxisCount: 3,
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    childAspectRatio: 2.1,
                    mainAxisSpacing: 6,
                    crossAxisSpacing: 6,
                    children: ['1', '2', '3', '4', '5', '6', '7', '8', '9', '*', '0', '#']
                        .map(
                          (k) => FilledButton.tonal(
                            onPressed: () => setState(() => _dialBuffer += k),
                            child: Text(k, style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
                          ),
                        )
                        .toList(),
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: _dialBuffer.isEmpty
                            ? null
                            : () {
                                c.dialOnAndroid(_dialBuffer);
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(content: Text('شماره‌گیری روی گوشی اندروید آغاز شد.')),
                                );
                              },
                        icon: const Icon(Icons.android_rounded, size: 18),
                        label: const Text('تماس با اندروید'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: _dialBuffer.isEmpty ? null : () => c.dialOnCurrentDeviceSim(_dialBuffer),
                        icon: const Icon(Icons.phone_iphone_rounded, size: 18),
                        label: const Text('تماس با آیفون'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 14),
        Text(
          'تاریخچه تماس‌های اندروید',
          style: Theme.of(context).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        if (c.callLogs.isEmpty)
          const Card(
            child: Padding(
              padding: EdgeInsets.all(14),
              child: Text('هنوز تماسی همگام‌سازی نشده است.'),
            ),
          )
        else
          ...c.callLogs.map((call) => _buildCallTile(context, c, call)),
      ],
    );
  }

  Widget _buildCallTile(BuildContext context, AppController c, CallRecord call) {
    final (icon, color) = switch (call.callType) {
      'incoming' => (Icons.call_received_rounded, Colors.green),
      'outgoing' => (Icons.call_made_rounded, Colors.blue),
      'missed' => (Icons.call_missed_rounded, Colors.red),
      'rejected' => (Icons.call_end_rounded, Colors.orange),
      _ => (Icons.call_rounded, Colors.grey),
    };

    return ListTile(
      leading: CircleAvatar(
        backgroundColor: color.withValues(alpha: 0.14),
        foregroundColor: color,
        child: Icon(icon, size: 20),
      ),
      title: Directionality(
        textDirection: PhoneUtils.looksLikePhoneNumber(call.displayTitle)
            ? TextDirection.ltr
            : TextDirection.rtl,
        child: Text(call.displayTitle, textAlign: TextAlign.right),
      ),
      subtitle: Text(
        '${PhoneUtils.formatJalaliTime(call.timestamp)} • ${PhoneUtils.formatDuration(call.durationSec)}',
        style: const TextStyle(fontSize: 12),
      ),
      trailing: IconButton(
        icon: const Icon(Icons.call_outlined),
        onPressed: () {
          showModalBottomSheet<void>(
            context: context,
            builder: (ctx) => SafeArea(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ListTile(
                    leading: const Icon(Icons.android_rounded),
                    title: Text('شماره‌گیری ${call.number} روی گوشی اندروید'),
                    onTap: () {
                      Navigator.pop(ctx);
                      c.dialOnAndroid(call.number);
                    },
                  ),
                  ListTile(
                    leading: const Icon(Icons.phone_iphone_rounded),
                    title: Text('تماس با ${call.number} از سیم‌کارت آیفون'),
                    onTap: () {
                      Navigator.pop(ctx);
                      c.dialOnCurrentDeviceSim(call.number);
                    },
                  ),
                  ListTile(
                    leading: const Icon(Icons.sms_rounded),
                    title: const Text('ارسال پیامک از خط اندروید'),
                    onTap: () {
                      Navigator.pop(ctx);
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => SmsThreadScreen(
                            controller: c,
                            normalizedAddress: call.normalizedNumber,
                            displayAddress: call.number,
                            contactName: call.contactName,
                          ),
                        ),
                      );
                    },
                  ),
                ],
              ),
            ),
          );
        },
      ),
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
                  'جفت‌سازی با گوشی اندروید',
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 12),
                FilledButton.icon(
                  onPressed: () async {
                    final parsed = await Navigator.of(context).push<PairingConfig>(
                      MaterialPageRoute(builder: (_) => const QrScannerScreen()),
                    );
                    if (parsed != null) {
                      await c.saveRemotePairingConfig(parsed);
                      if (!context.mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('گوشی اندروید با موفقیت جفت شد!')),
                      );
                    }
                  },
                  icon: const Icon(Icons.qr_code_scanner_rounded),
                  label: const Text('اسکن QR کد روی گوشی اندروید'),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _pairCodeCtrl,
                  maxLines: 2,
                  textDirection: TextDirection.ltr,
                  decoration: const InputDecoration(
                    labelText: 'یا کد اتصال (PB1:...) را اینجا بچسبانید',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 8),
                OutlinedButton(
                  onPressed: () async {
                    final parsed = PairingConfig.tryParse(_pairCodeCtrl.text);
                    if (parsed == null) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('کد اتصال نامعتبر است.')),
                      );
                      return;
                    }
                    await c.saveRemotePairingConfig(parsed);
                    _pairCodeCtrl.clear();
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('کد اتصال با موفقیت اعمال شد!')),
                    );
                  },
                  child: const Text('اتصال با کد متنی'),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        if (c.pairingConfig != null)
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
                      labelText: 'شماره سیم‌کارت آیفون (جهت دایورت)',
                      hintText: '09123456789',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        flex: 2,
                        child: TextField(
                          controller: _lanIpCtrl,
                          textDirection: TextDirection.ltr,
                          decoration: const InputDecoration(
                            labelText: 'IP محلی اندروید',
                            border: OutlineInputBorder(),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: TextField(
                          controller: _lanPortCtrl,
                          keyboardType: TextInputType.number,
                          textDirection: TextDirection.ltr,
                          decoration: const InputDecoration(
                            labelText: 'پورت LAN',
                            border: OutlineInputBorder(),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _mqttHostCtrl,
                    textDirection: TextDirection.ltr,
                    decoration: const InputDecoration(
                      labelText: 'سرور MQTT ابری',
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
                          title: const Text('TLS'),
                          value: _mqttTls,
                          onChanged: (v) => setState(() => _mqttTls = v),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  const Divider(),
                  Text(
                    'کانال‌های ارتباطی و بهینه‌سازی باتری',
                    style: Theme.of(context).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 4),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('وای‌فای محلی (LAN)'),
                    subtitle: const Text('اتصال پرسرعت روی یک مودم مشترک (کم‌مصرف)'),
                    value: _enableLan,
                    onChanged: (v) => setState(() => _enableLan = v),
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('بلوتوث کم‌مصرف (BLE)'),
                    subtitle: const Text('هشدار پس‌زمینه نزدیک گوشی (برای صرفه‌جویی در باتری آیفون هنگام دوری، می‌توانید خاموش کنید)'),
                    value: _enableBle,
                    onChanged: (v) => setState(() => _enableBle = v),
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('سرویس ابری (MQTT TLS)'),
                    subtitle: const Text('همگام‌سازی از طریق اینترنت در بیرون از خانه'),
                    value: _enableMqtt,
                    onChanged: (v) => setState(() => _enableMqtt = v),
                  ),
                  const SizedBox(height: 12),
                  FilledButton.icon(
                    onPressed: () async {
                      final ip = _lanIpCtrl.text.trim();
                      final updated = c.pairingConfig!.copyWith(
                        iphoneNumber: _iphoneNumCtrl.text.trim(),
                        lanIps: ip.isNotEmpty ? [ip] : c.pairingConfig!.lanIps,
                        lanPort: int.tryParse(_lanPortCtrl.text.trim()) ?? 8765,
                        mqttHost: _mqttHostCtrl.text.trim(),
                        mqttPort: int.tryParse(_mqttPortCtrl.text.trim()) ?? 8883,
                        mqttUseTls: _mqttTls,
                        enableLan: _enableLan,
                        enableBle: _enableBle,
                        enableMqtt: _enableMqtt,
                      );
                      await c.saveRemotePairingConfig(updated);
                      if (!context.mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('تنظیمات ذخیره و ارتباط برقرار شد.')),
                      );
                    },
                    icon: const Icon(Icons.save_rounded),
                    label: const Text('ذخیره و اتصال مجدد'),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  Future<void> _showComposeSmsDialog(BuildContext context, AppController c) async {
    final toCtrl = TextEditingController();
    final bodyCtrl = TextEditingController();

    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('ارسال پیامک از خط اندروید'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: toCtrl,
              keyboardType: TextInputType.phone,
              textDirection: TextDirection.ltr,
              decoration: const InputDecoration(
                labelText: 'شماره گیرنده',
                hintText: '09123456789',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: bodyCtrl,
              maxLines: 3,
              decoration: const InputDecoration(
                labelText: 'متن پیامک',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('انصراف'),
          ),
          FilledButton.icon(
            onPressed: () {
              final to = toCtrl.text.trim();
              final body = bodyCtrl.text.trim();
              if (to.isNotEmpty && body.isNotEmpty) {
                Navigator.pop(ctx);
                c.sendSms(to, body);
              }
            },
            icon: const Icon(Icons.send_rounded),
            label: const Text('ارسال'),
          ),
        ],
      ),
    );
    toCtrl.dispose();
    bodyCtrl.dispose();
  }
}

class _StatusTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final bool connected;
  final String detail;

  const _StatusTile({
    required this.icon,
    required this.title,
    required this.connected,
    required this.detail,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final color = connected ? Colors.green.shade600 : cs.onSurfaceVariant;
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: connected ? Colors.green.withValues(alpha: 0.1) : cs.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: connected ? Colors.green.withValues(alpha: 0.4) : cs.outlineVariant,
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
          Text(
            detail,
            style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: color),
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ),
    );
  }
}
