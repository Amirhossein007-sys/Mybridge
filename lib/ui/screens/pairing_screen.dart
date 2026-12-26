import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../../services/itell_controller.dart';

class PairingScreen extends StatefulWidget {
  final ItellController controller;

  const PairingScreen({super.key, required this.controller});

  @override
  State<PairingScreen> createState() => _PairingScreenState();
}

class _PairingScreenState extends State<PairingScreen> {
  final _codeCtrl = TextEditingController();
  bool _busy = false;
  bool _showScanner = false;
  String? _error;

  Future<void> _pairFromText(String text) async {
    final dev = ItellDevice.tryParse(text);
    if (dev == null) {
      setState(() => _error = 'کد جفت‌سازی معتبر نیست؛ کد کامل را از برنامه اندروید کپی کنید.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final ok = await widget.controller.pairWith(dev);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = ok ? null : (widget.controller.lastError ?? 'جفت‌سازی ناموفق بود.');
      if (ok) _showScanner = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(22),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [cs.primary, cs.tertiary],
                    begin: Alignment.topRight,
                    end: Alignment.bottomLeft,
                  ),
                  borderRadius: BorderRadius.circular(26),
                ),
                child: Column(
                  children: [
                    const Icon(Icons.link_rounded, color: Colors.white, size: 46),
                    const SizedBox(height: 10),
                    Text(
                      'iTell iOS',
                      style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                            color: Colors.white,
                            fontWeight: FontWeight.bold,
                          ),
                    ),
                    const SizedBox(height: 6),
                    const Text(
                      'گوشی اندرویدی که سیم‌کارت در آن است را با بلوتوث به این آیفون وصل کنید؛ '
                      'تماس‌ها و پیامک‌هایش همین‌جا می‌آیند.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.white),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 22),
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                ),
                onPressed: _busy ? null : () => setState(() => _showScanner = !_showScanner),
                icon: const Icon(Icons.qr_code_scanner_rounded),
                label: Text(_showScanner ? 'بستن دوربین' : 'اسکن QR کد روی اندروید'),
              ),
              if (_showScanner) ...[
                const SizedBox(height: 14),
                SizedBox(
                  height: 300,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(18),
                    child: MobileScanner(
                      onDetect: (capture) {
                        for (final barcode in capture.barcodes) {
                          final raw = barcode.rawValue;
                          if (raw == null || raw.isEmpty || _busy) continue;
                          _pairFromText(raw);
                          break;
                        }
                      },
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 18),
              Row(children: [Expanded(child: Divider(color: cs.outlineVariant)), Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: Text('یا', style: TextStyle(color: cs.onSurfaceVariant)),
              ), Expanded(child: Divider(color: cs.outlineVariant))]),
              const SizedBox(height: 18),
              TextField(
                controller: _codeCtrl,
                maxLines: 2,
                textDirection: TextDirection.ltr,
                decoration: const InputDecoration(
                  labelText: 'کد جفت‌سازی را وارد یا بچسبانید',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: _busy ? null : () => _pairFromText(_codeCtrl.text),
                icon: const Icon(Icons.key_rounded),
                label: const Text('اتصال با کد'),
              ),
              if (_error != null) ...[
                const SizedBox(height: 12),
                Card(
                  color: cs.errorContainer,
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Text(_error!, style: TextStyle(color: cs.error)),
                  ),
                ),
              ],
              const SizedBox(height: 18),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: const [
                      Text('مراحل روی گوشی اندروید:', style: TextStyle(fontWeight: FontWeight.bold)),
                      SizedBox(height: 8),
                      Text('۱. برنامه iTell Gateway را روی گوشی سیم‌کارت‌دار باز کنید، دسترسی‌ها را تأیید و «شروع سرویس» را بزنید'),
                      Text('۲. QR نمایش‌داده‌شده در همان صفحه را اسکن کنید (یا متن زیر آن را کپی کنید)'),
                      Text('۳. بلوتوث هر دو گوشی روشن باشد (برای صدای HD، وای‌فای/هات‌اسپات مشترک لازم است)'),
                      Text('۴. برای صدای مکالمه، گوشی اندروید باید روت باشد یا رام اجازه ضبط VOICE_DOWNLINK بدهد'),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
