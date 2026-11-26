import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../../models/pairing_config.dart';
import '../../services/app_controller.dart';

class OnboardingScreen extends StatelessWidget {
  final AppController controller;

  const OnboardingScreen({super.key, required this.controller});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isAndroid = Platform.isAndroid;

    return Scaffold(
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SizedBox(height: 16),
              Container(
                padding: const EdgeInsets.all(20),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [cs.primary, cs.tertiary],
                    begin: Alignment.topRight,
                    end: Alignment.bottomLeft,
                  ),
                  borderRadius: BorderRadius.circular(24),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(Icons.phonelink_ring_rounded, color: Colors.white, size: 42),
                    const SizedBox(height: 12),
                    Text(
                      'خوش آمدید به PhoneBridge',
                      style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                            color: Colors.white,
                            fontWeight: FontWeight.bold,
                          ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'پل ارتباطی امن و رمزنگاری‌شده بین گوشی اندروید و آیفون برای همگام‌سازی تماس‌ها و پیامک‌ها از طریق وای‌فای، بلوتوث و اینترنت.',
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                            color: Colors.white.withValues(alpha: 0.92),
                          ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 24),
              Text(
                'نقش این گوشی را انتخاب کنید:',
                style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 12),
              _RoleCard(
                title: 'گوشی اندروید (میزبان سیم‌کارت)',
                subtitle:
                    'سیم‌کارت اصلی در این گوشی است. تماس‌های ورودی و پیامک‌ها را رصد می‌کند، در پس‌زمینه فعال می‌ماند و به آیفون اطلاع می‌دهد.',
                icon: Icons.android_rounded,
                accent: Colors.green.shade600,
                recommended: isAndroid,
                enabled: isAndroid,
                disabledNote: isAndroid ? null : 'حالت میزبان سیم‌کارت فقط روی گوشی اندروید قابل اجراست.',
                onTap: () => controller.setRole(DeviceRole.androidGateway),
              ),
              const SizedBox(height: 14),
              _RoleCard(
                title: 'آیفون / گوشی دوم (گیرنده و کنترل)',
                subtitle:
                    'پیامک‌ها و تماس‌های اندروید را دریافت می‌کند، زنگ CallKit می‌زند، پیامک را از خط اندروید می‌فرستد و دایورت هوشمند را کنترل می‌کند.',
                icon: Icons.phone_iphone_rounded,
                accent: cs.primary,
                recommended: !isAndroid,
                enabled: true,
                onTap: () => controller.setRole(DeviceRole.iosRemote),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RoleCard extends StatelessWidget {
  final String title;
  final String subtitle;
  final IconData icon;
  final Color accent;
  final bool recommended;
  final bool enabled;
  final String? disabledNote;
  final VoidCallback onTap;

  const _RoleCard({
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.accent,
    required this.recommended,
    required this.enabled,
    this.disabledNote,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Opacity(
      opacity: enabled ? 1.0 : 0.55,
      child: Card(
        elevation: recommended ? 3 : 1,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(
            color: recommended ? accent : cs.outlineVariant,
            width: recommended ? 2 : 1,
          ),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(20),
          onTap: enabled ? onTap : null,
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    CircleAvatar(
                      radius: 24,
                      backgroundColor: accent.withValues(alpha: 0.14),
                      foregroundColor: accent,
                      child: Icon(icon, size: 28),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            title,
                            style: Theme.of(context).textTheme.titleMedium?.copyWith(
                                  fontWeight: FontWeight.bold,
                                ),
                          ),
                          if (recommended)
                            Container(
                              margin: const EdgeInsets.only(top: 4),
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                              decoration: BoxDecoration(
                                color: accent.withValues(alpha: 0.14),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Text(
                                'پیشنهاد شده برای این دستگاه',
                                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                                      color: accent,
                                      fontWeight: FontWeight.bold,
                                    ),
                              ),
                            ),
                        ],
                      ),
                    ),
                    const Icon(Icons.chevron_left_rounded),
                  ],
                ),
                const SizedBox(height: 12),
                Text(
                  subtitle,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                ),
                if (disabledNote != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    disabledNote!,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(color: cs.error),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
