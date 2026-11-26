import 'package:material_ui/material_ui.dart';

import '../../models/sms_message.dart';
import '../../services/app_controller.dart';
import '../../utils/phone_utils.dart';

class SmsThreadScreen extends StatefulWidget {
  final AppController controller;
  final String normalizedAddress;
  final String displayAddress;
  final String contactName;

  const SmsThreadScreen({
    super.key,
    required this.controller,
    required this.normalizedAddress,
    required this.displayAddress,
    required this.contactName,
  });

  @override
  State<SmsThreadScreen> createState() => _SmsThreadScreenState();
}

class _SmsThreadScreenState extends State<SmsThreadScreen> {
  final TextEditingController _msgCtrl = TextEditingController();
  final ScrollController _scrollCtrl = ScrollController();
  List<SmsRecord> _messages = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onControllerChanged);
    widget.controller.markThreadRead(widget.normalizedAddress);
    _loadMessages();
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    _msgCtrl.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _onControllerChanged() {
    if (mounted) {
      _loadMessages();
    }
  }

  Future<void> _loadMessages() async {
    final msgs = await widget.controller.readThreadMessages(widget.normalizedAddress);
    if (!mounted) return;
    setState(() {
      _messages = msgs;
      _loading = false;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollCtrl.hasClients) {
        _scrollCtrl.jumpTo(_scrollCtrl.position.maxScrollExtent);
      }
    });
  }

  Future<void> _send() async {
    final text = _msgCtrl.text.trim();
    if (text.isEmpty) return;
    _msgCtrl.clear();
    await widget.controller.sendSms(widget.displayAddress, text);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final title = widget.contactName.isNotEmpty ? widget.contactName : widget.displayAddress;

    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
            if (widget.contactName.isNotEmpty)
              Directionality(
                textDirection: TextDirection.ltr,
                child: Text(widget.displayAddress, style: const TextStyle(fontSize: 12)),
              ),
          ],
        ),
        actions: [
          PopupMenuButton<String>(
            icon: const Icon(Icons.call_rounded),
            onSelected: (choice) {
              if (choice == 'android') {
                widget.controller.dialOnAndroid(widget.displayAddress);
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('درخواست شماره‌گیری به گوشی اندروید ارسال شد.')),
                );
              } else {
                widget.controller.dialOnCurrentDeviceSim(widget.displayAddress);
              }
            },
            itemBuilder: (_) => const [
              PopupMenuItem(
                value: 'android',
                child: Row(
                  children: [
                    Icon(Icons.android_rounded, size: 20),
                    SizedBox(width: 8),
                    Text('تماس از خط اندروید'),
                  ],
                ),
              ),
              PopupMenuItem(
                value: 'local',
                child: Row(
                  children: [
                    Icon(Icons.phone_iphone_rounded, size: 20),
                    SizedBox(width: 8),
                    Text('تماس مستقیم با همین گوشی'),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _messages.isEmpty
                    ? const Center(child: Text('هنوز پیامی در این گفتگو وجود ندارد.'))
                    : ListView.builder(
                        controller: _scrollCtrl,
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 16),
                        itemCount: _messages.length,
                        itemBuilder: (ctx, i) {
                          final m = _messages[i];
                          final isMe = !m.isIncoming;
                          return Align(
                            alignment: isMe ? Alignment.centerRight : Alignment.centerLeft,
                            child: Container(
                              constraints: BoxConstraints(
                                maxWidth: MediaQuery.of(ctx).size.width * 0.78,
                              ),
                              margin: const EdgeInsets.only(bottom: 10),
                              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                              decoration: BoxDecoration(
                                color: isMe ? cs.primaryContainer : cs.surfaceContainerHighest,
                                borderRadius: BorderRadius.only(
                                  topLeft: const Radius.circular(16),
                                  topRight: const Radius.circular(16),
                                  bottomLeft: Radius.circular(isMe ? 16 : 4),
                                  bottomRight: Radius.circular(isMe ? 4 : 16),
                                ),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  SelectableText(
                                    m.body,
                                    style: Theme.of(ctx).textTheme.bodyMedium,
                                  ),
                                  const SizedBox(height: 6),
                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        PhoneUtils.formatJalaliTime(m.timestamp),
                                        style: Theme.of(ctx).textTheme.labelSmall?.copyWith(
                                              color: cs.onSurfaceVariant,
                                              fontSize: 10,
                                            ),
                                      ),
                                      if (isMe) ...[
                                        const SizedBox(width: 6),
                                        _buildStatusIcon(m.status, cs),
                                      ],
                                    ],
                                  ),
                                  if (m.status == 'failed' && m.statusDetail.isNotEmpty)
                                    Padding(
                                      padding: const EdgeInsets.only(top: 4),
                                      child: Text(
                                        m.statusDetail,
                                        style: Theme.of(ctx).textTheme.labelSmall?.copyWith(
                                              color: cs.error,
                                            ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
          ),
          SafeArea(
            top: false,
            child: Container(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
              decoration: BoxDecoration(
                color: cs.surface,
                border: Border(top: BorderSide(color: cs.outlineVariant)),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _msgCtrl,
                      minLines: 1,
                      maxLines: 4,
                      textInputAction: TextInputAction.send,
                      onSubmitted: (_) => _send(),
                      decoration: InputDecoration(
                        hintText: 'ارسال پیامک از خط اندروید...',
                        filled: true,
                        fillColor: cs.surfaceContainerHighest.withValues(alpha: 0.6),
                        contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(22),
                          borderSide: BorderSide.none,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FloatingActionButton.small(
                    onPressed: _send,
                    child: const Icon(Icons.send_rounded),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStatusIcon(String status, ColorScheme cs) {
    switch (status) {
      case 'sending':
        return Icon(Icons.schedule_rounded, size: 14, color: cs.onSurfaceVariant);
      case 'sent':
        return Icon(Icons.done_rounded, size: 14, color: cs.primary);
      case 'delivered':
        return Icon(Icons.done_all_rounded, size: 14, color: Colors.green.shade600);
      case 'failed':
        return Icon(Icons.error_outline_rounded, size: 14, color: cs.error);
      default:
        return Icon(Icons.done_rounded, size: 14, color: cs.onSurfaceVariant);
    }
  }
}
