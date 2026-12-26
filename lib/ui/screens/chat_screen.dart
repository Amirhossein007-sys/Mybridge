import 'package:flutter/material.dart';

import '../../services/itell_controller.dart';

class ChatScreen extends StatefulWidget {
  final ItellController controller;
  final ItellThread thread;

  const ChatScreen({super.key, required this.controller, required this.thread});

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final _msgCtrl = TextEditingController();
  final _scrollCtrl = ScrollController();

  @override
  void dispose() {
    _msgCtrl.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _scrollDown() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollCtrl.hasClients) {
        _scrollCtrl.jumpTo(_scrollCtrl.position.maxScrollExtent);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = widget.thread;
    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            CircleAvatar(
              backgroundColor: cs.primaryContainer,
              child: Text(t.title.isNotEmpty ? t.title[0] : '?'),
            ),
            const SizedBox(width: 10),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(t.title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                Text(t.address,
                    textDirection: TextDirection.ltr,
                    style: const TextStyle(fontSize: 11)),
              ],
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: 'تماس با خط اندروید',
            icon: const Icon(Icons.call_rounded),
            onPressed: () async {
              final ok = await widget.controller.dial(t.address, talkOnIphone: true);
              if (!context.mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(ok
                      ? 'شماره‌گیری از خط اندروید آغاز شد'
                      : (widget.controller.lastError ?? 'ارسال دستور تماس ناموفق بود')),
                ),
              );
            },
          ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: ListenableBuilder(
              listenable: widget.controller,
              builder: (context, _) {
                _scrollDown();
                return t.messages.isEmpty
                    ? const Center(child: Text('پیامی در این گفتگو نیست.'))
                    : ListView.builder(
                        controller: _scrollCtrl,
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
                        itemCount: t.messages.length,
                        itemBuilder: (ctx, i) {
                          final m = t.messages[i];
                          final out = m['out'] == true;
                          final status = (m['status'] ?? '').toString();
                          return Align(
                            alignment: out ? Alignment.centerLeft : Alignment.centerRight,
                            child: Column(
                              crossAxisAlignment:
                                  out ? CrossAxisAlignment.start : CrossAxisAlignment.end,
                              children: [
                                Container(
                                  margin: const EdgeInsets.only(bottom: 2),
                                  padding:
                                      const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                                  constraints: BoxConstraints(
                                    maxWidth: MediaQuery.of(ctx).size.width * 0.78,
                                  ),
                                  decoration: BoxDecoration(
                                    color: out ? cs.primaryContainer : cs.surfaceContainerHighest,
                                    borderRadius: BorderRadius.only(
                                      topLeft: const Radius.circular(16),
                                      topRight: const Radius.circular(16),
                                      bottomLeft: Radius.circular(out ? 16 : 4),
                                      bottomRight: Radius.circular(out ? 4 : 16),
                                    ),
                                  ),
                                  child: Text((m['body'] ?? '').toString()),
                                ),
                                if (out)
                                  Padding(
                                    padding: const EdgeInsets.only(bottom: 8),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          status == 'failed'
                                              ? Icons.error_outline_rounded
                                              : status == 'sent'
                                                  ? Icons.done_all_rounded
                                                  : Icons.schedule_rounded,
                                          size: 13,
                                          color: status == 'failed'
                                              ? cs.error
                                              : cs.onSurfaceVariant,
                                        ),
                                        const SizedBox(width: 4),
                                        Text(
                                          status == 'failed'
                                              ? 'ارسال نشد'
                                              : status == 'sent'
                                                  ? 'ارسال شد'
                                                  : 'در حال ارسال…',
                                          style: TextStyle(
                                            fontSize: 10,
                                            color: status == 'failed'
                                                ? cs.error
                                                : cs.onSurfaceVariant,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                              ],
                            ),
                          );
                        },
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
                      decoration: InputDecoration(
                        hintText: 'پیام از خط اندروید…',
                        filled: true,
                        fillColor: cs.surfaceContainerHighest.withValues(alpha: 0.6),
                        contentPadding:
                            const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(22),
                          borderSide: BorderSide.none,
                        ),
                      ),
                      onSubmitted: (_) => _send(),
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

  Future<void> _send() async {
    final text = _msgCtrl.text.trim();
    if (text.isEmpty) return;
    _msgCtrl.clear();
    final ok = await widget.controller.sendSms(widget.thread.address, text);
    _scrollDown();
    if (!ok && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(widget.controller.lastError ?? 'ارسال پیامک ناموفق بود')),
      );
    }
  }
}
