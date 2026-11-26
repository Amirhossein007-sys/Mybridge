import 'package:material_ui/material_ui.dart';

import '../../models/call_record.dart';
import '../../services/app_controller.dart';
import '../../utils/phone_utils.dart';

class IncomingCallBanner extends StatelessWidget {
  final ActiveCallState call;
  final AppController controller;
  final bool isRemote;

  const IncomingCallBanner({
    super.key,
    required this.call,
    required this.controller,
    required this.isRemote,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 8),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [
            cs.primaryContainer,
            cs.secondaryContainer,
          ],
        ),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: cs.primary.withValues(alpha: 0.4), width: 1.5),
        boxShadow: [
          BoxShadow(
            color: cs.primary.withValues(alpha: 0.18),
            blurRadius: 14,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              CircleAvatar(
                backgroundColor: Colors.green.shade600,
                foregroundColor: Colors.white,
                child: const Icon(Icons.ring_volume_rounded),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      isRemote ? 'تماس ورودی روی گوشی اندروید' : 'تماس ورودی فعال',
                      style: Theme.of(context).textTheme.labelMedium?.copyWith(
                            color: cs.primary,
                            fontWeight: FontWeight.bold,
                          ),
                    ),
                    const SizedBox(height: 2),
                    Directionality(
                      textDirection: PhoneUtils.looksLikePhoneNumber(call.displayTitle)
                          ? TextDirection.ltr
                          : TextDirection.rtl,
                      child: Text(
                        call.displayTitle,
                        style: Theme.of(context).textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.bold,
                            ),
                      ),
                    ),
                    if (call.contactName.isNotEmpty)
                      Directionality(
                        textDirection: TextDirection.ltr,
                        child: Text(
                          call.number,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: Colors.red.shade600,
                  foregroundColor: Colors.white,
                ),
                onPressed: controller.rejectIncomingCall,
                icon: const Icon(Icons.call_end_rounded, size: 18),
                label: const Text('رد تماس'),
              ),
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: Colors.green.shade600,
                  foregroundColor: Colors.white,
                ),
                onPressed: controller.answerIncomingCallOnAndroid,
                icon: const Icon(Icons.call_rounded, size: 18),
                label: const Text('پاسخ روی اندروید'),
              ),
              if (isRemote)
                OutlinedButton.icon(
                  onPressed: () => _showQuickReplySheet(context),
                  icon: const Icon(Icons.sms_rounded, size: 18),
                  label: const Text('رد + پیامک'),
                ),
            ],
          ),
        ],
      ),
    );
  }

  void _showQuickReplySheet(BuildContext context) {
    final presets = [
      'سلام، الان نمی‌توانم پاسخ دهم. کمی بعد تماس می‌گیرم.',
      'در جلسه هستم، لطفاً پیام بگذارید.',
      'در حال رانندگی هستم، به محض توقف تماس می‌گیرم.',
    ];
    final customCtrl = TextEditingController();

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) {
        return Padding(
          padding: EdgeInsets.fromLTRB(
            16,
            16,
            16,
            MediaQuery.of(ctx).viewInsets.bottom + 20,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'رد تماس و ارسال پیامک با خط اندروید',
                style: Theme.of(ctx).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 12),
              for (final text in presets)
                ListTile(
                  leading: const Icon(Icons.send_rounded),
                  title: Text(text),
                  onTap: () {
                    Navigator.pop(ctx);
                    controller.autoReplyAndReject(text);
                  },
                ),
              const Divider(),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: customCtrl,
                      decoration: const InputDecoration(
                        hintText: 'متن پیامک دلخواه...',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: () {
                      final msg = customCtrl.text.trim();
                      if (msg.isNotEmpty) {
                        Navigator.pop(ctx);
                        controller.autoReplyAndReject(msg);
                      }
                    },
                    child: const Text('ارسال'),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}
