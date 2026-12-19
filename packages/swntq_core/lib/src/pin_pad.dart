import 'package:material_ui/material_ui.dart';

/// A 6-digit PIN pad. Digits never appear on screen and are not kept after [onComplete].
class PinPad extends StatefulWidget {
  const PinPad({super.key, required this.title, required this.onComplete, this.busy = false});
  final String title;
  final Future<void> Function(String pin) onComplete;
  final bool busy;

  @override
  State<PinPad> createState() => _PinPadState();
}

class _PinPadState extends State<PinPad> {
  String _pin = '';

  Future<void> _tap(String d) async {
    if (widget.busy || _pin.length >= 6) return;
    setState(() => _pin += d);
    if (_pin.length == 6) {
      final pin = _pin;
      await widget.onComplete(pin);
      if (mounted) setState(() => _pin = '');
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    Widget key(String label, {VoidCallback? onTap, IconData? icon}) => Expanded(
          child: Padding(
            padding: const EdgeInsets.all(6),
            child: SizedBox(
              height: 60,
              child: TextButton(
                onPressed: onTap,
                child: icon != null
                    ? Icon(icon)
                    : Text(label, style: Theme.of(context).textTheme.headlineSmall),
              ),
            ),
          ),
        );
    Widget row(List<String> ds) => Row(children: [for (final d in ds) key(d, onTap: () => _tap(d))]);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(widget.title, style: Theme.of(context).textTheme.titleMedium, textAlign: TextAlign.center),
        const SizedBox(height: 16),
        Directionality(
          textDirection: TextDirection.ltr,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              for (var i = 0; i < 6; i++)
                Container(
                  margin: const EdgeInsets.all(6),
                  width: 14,
                  height: 14,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: i < _pin.length ? cs.primary : cs.outlineVariant,
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        if (widget.busy) const LinearProgressIndicator(),
        Directionality(
          textDirection: TextDirection.ltr,
          child: Column(children: [
            row(['1', '2', '3']),
            row(['4', '5', '6']),
            row(['7', '8', '9']),
            Row(children: [
              key(''),
              key('0', onTap: () => _tap('0')),
              key('', icon: Icons.backspace_outlined, onTap: () {
                if (_pin.isNotEmpty) setState(() => _pin = _pin.substring(0, _pin.length - 1));
              }),
            ]),
          ]),
        ),
      ],
    );
  }
}
