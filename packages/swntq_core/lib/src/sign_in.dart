import 'package:material_ui/material_ui.dart';

import 'api.dart';
import 'pin_pad.dart';
import 'strings.dart';
import 'theme.dart';

/// Phone number -> SMS code -> name -> PIN. Shared by both apps; calls [onDone] when the user can proceed.
class SignInFlow extends StatefulWidget {
  const SignInFlow({super.key, required this.api, required this.onDone, required this.title});
  final ApiClient api;
  final VoidCallback onDone;
  final String title;

  @override
  State<SignInFlow> createState() => _SignInFlowState();
}

enum _Step { phone, code, name, pin, confirmPin }

class _SignInFlowState extends State<SignInFlow> {
  final _phone = TextEditingController();
  final _code = TextEditingController();
  final _name = TextEditingController();
  _Step _step = _Step.phone;
  bool _busy = false;
  String? _devCode;
  String? _firstPin;

  Future<void> _run(Future<void> Function() fn) async {
    setState(() => _busy = true);
    try {
      await fn();
    } catch (e) {
      if (mounted) showError(context, e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(widget.title)),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            const Center(child: SwntqLogo(height: 88)),
            const SizedBox(height: 28),
            if (_step == _Step.phone) ...[
              Text(s.t('signin.title'), style: Theme.of(context).textTheme.headlineSmall),
              const SizedBox(height: 24),
              TextField(
                controller: _phone,
                keyboardType: TextInputType.phone,
                textDirection: TextDirection.ltr,
                decoration: InputDecoration(labelText: s.t('signin.phone'), hintText: '01X XXXX XXXX'),
              ),
              const SizedBox(height: 24),
              FilledButton(
                onPressed: _busy
                    ? null
                    : () => _run(() async {
                          _devCode = await widget.api.requestOtp(_phone.text);
                          setState(() => _step = _Step.code);
                        }),
                child: Text(s.t('signin.send')),
              ),
            ],
            if (_step == _Step.code) ...[
              TextField(
                controller: _code,
                keyboardType: TextInputType.number,
                maxLength: 6,
                textDirection: TextDirection.ltr,
                decoration: InputDecoration(labelText: s.t('signin.code')),
              ),
              if (_devCode != null) Text('${s.t('signin.devcode')}: $_devCode'),
              const SizedBox(height: 24),
              FilledButton(
                onPressed: _busy
                    ? null
                    : () => _run(() async {
                          await widget.api.verifyOtp(_phone.text, _code.text.trim());
                          if (widget.api.hasPin) {
                            widget.onDone();
                          } else {
                            final me = await widget.api.me();
                            setState(() => _step = me['fullName'] == null ? _Step.name : _Step.pin);
                          }
                        }),
                child: Text(s.t('signin.verify')),
              ),
            ],
            if (_step == _Step.name) ...[
              TextField(controller: _name, decoration: InputDecoration(labelText: s.t('profile.name'))),
              const SizedBox(height: 24),
              FilledButton(
                onPressed: _busy
                    ? null
                    : () => _run(() async {
                          await widget.api.setName(_name.text);
                          setState(() => _step = _Step.pin);
                        }),
                child: Text(s.t('common.continue')),
              ),
            ],
            if (_step == _Step.pin)
              PinPad(
                title: s.t('pin.create'),
                busy: _busy,
                onComplete: (pin) async => setState(() {
                  _firstPin = pin;
                  _step = _Step.confirmPin;
                }),
              ),
            if (_step == _Step.confirmPin)
              PinPad(
                key: const ValueKey('confirm'),
                title: s.t('pin.confirm'),
                busy: _busy,
                onComplete: (pin) async {
                  if (pin != _firstPin) {
                    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s.t('pin.mismatch'))));
                    setState(() => _step = _Step.pin);
                    return;
                  }
                  await _run(() async {
                    await widget.api.setPin(pin);
                    widget.onDone();
                  });
                  if (mounted && !widget.api.hasPin) setState(() => _step = _Step.pin);
                },
              ),
          ],
        ),
      ),
    );
  }
}
