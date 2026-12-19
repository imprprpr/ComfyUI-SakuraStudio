import 'package:flutter/foundation.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

const _themes = {
  'fern': (label: '苔绿', accent: Color(0xffc9edac), neutral: Color(0xff66796b)),
  'ink': (label: '雾蓝', accent: Color(0xffa6c9ff), neutral: Color(0xff637188)),
  'rose': (label: '暮樱', accent: Color(0xffedb5c8), neutral: Color(0xff826774)),
  'amber': (label: '琥珀', accent: Color(0xffffcc80), neutral: Color(0xff82705a)),
};

class StudioAppearance {
  const StudioAppearance({
    this.palette = 'fern',
    this.mode = ThemeMode.dark,
    this.accent,
  });

  final String palette;
  final ThemeMode mode;
  final Color? accent;

  factory StudioAppearance.decode(Map<dynamic, dynamic>? data) {
    final saved = data?['palette'];
    final palette = saved is String && _themes.containsKey(saved)
        ? saved
        : 'fern';
    final mode = ThemeMode.values.firstWhere(
      (value) => value.name == data?['mode'],
      orElse: () => ThemeMode.dark,
    );
    final accent = data?['accent'];
    return StudioAppearance(
      palette: palette,
      mode: mode,
      accent: accent is int ? Color(0xff000000 | (accent & 0xffffff)) : null,
    );
  }

  Map<String, Object?> encode() => {
    'palette': palette,
    'mode': mode.name,
    'accent': accent?.toARGB32(),
  };

  ThemeData theme(Brightness brightness) {
    final preset = _themes[palette]!;
    final seed = accent ?? preset.accent;
    final scheme = ColorScheme.fromSeed(
      seedColor: seed,
      brightness: brightness,
      dynamicSchemeVariant: DynamicSchemeVariant.fidelity,
    );
    final dark = brightness == Brightness.dark;
    final surface = Color.alphaBlend(
      preset.neutral.withValues(alpha: dark ? 0.15 : 0.09),
      dark ? const Color(0xff101213) : const Color(0xfffdfcfa),
    );
    final panel = Color.alphaBlend(
      preset.neutral.withValues(alpha: dark ? 0.22 : 0.05),
      dark ? const Color(0xff1c2020) : Colors.white,
    );

    return ThemeData(
      brightness: brightness,
      splashFactory: InkSparkle.splashFactory,
      colorScheme: scheme.copyWith(
        surface: surface,
        surfaceContainerLow: panel,
        surfaceContainer: panel,
      ),
      scaffoldBackgroundColor: surface,
      appBarTheme: AppBarTheme(
        backgroundColor: surface,
        surfaceTintColor: Colors.transparent,
      ),
      navigationBarTheme: NavigationBarThemeData(backgroundColor: panel),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: surface,
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(14)),
      ),
    );
  }
}

class ThemePage extends StatelessWidget {
  const ThemePage({
    super.key,
    required this.appearance,
    required this.onChanged,
  });

  final ValueListenable<StudioAppearance> appearance;
  final ValueChanged<StudioAppearance> onChanged;

  Future<void> editAccent(
    BuildContext context,
    StudioAppearance current,
  ) async {
    var hex = _hex(current.accent ?? _themes[current.palette]!.accent);
    final result = await showDialog<Color>(
      context: context,
      builder: (context) {
        final form = GlobalKey<FormState>();
        return AlertDialog(
          title: const Text('自定义强调色'),
          content: Form(
            key: form,
            child: TextFormField(
              initialValue: hex,
              autofocus: true,
              autocorrect: false,
              maxLength: 7,
              decoration: const InputDecoration(
                labelText: 'HEX 色值',
                hintText: '#A6C9FF',
              ),
              onChanged: (value) => hex = value,
              validator: (value) =>
                  _parse(value ?? '') == null ? '请输入 6 位十六进制色值' : null,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () {
                if (form.currentState!.validate())
                  Navigator.pop(context, _parse(hex));
              },
              child: const Text('应用'),
            ),
          ],
        );
      },
    );
    if (result != null) {
      onChanged(
        StudioAppearance(
          palette: current.palette,
          mode: current.mode,
          accent: result,
        ),
      );
    }
  }

  static Color? _parse(String input) {
    final raw = input.trim().replaceFirst(RegExp(r'^#'), '');
    if (!RegExp(r'^[0-9a-fA-F]{6}$').hasMatch(raw)) return null;
    return Color(0xff000000 | int.parse(raw, radix: 16));
  }

  static String _hex(Color color) =>
      '#${(color.toARGB32() & 0xffffff).toRadixString(16).padLeft(6, '0').toUpperCase()}';

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder(
      valueListenable: appearance,
      builder: (context, current, _) {
        final colors = Theme.of(context).colorScheme;
        final accent = current.accent ?? _themes[current.palette]!.accent;
        return Scaffold(
          appBar: AppBar(title: const Text('外观')),
          body: ListView(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
            children: [
              Container(
                padding: const EdgeInsets.all(20),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(24),
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [colors.primaryContainer, colors.surfaceContainer],
                  ),
                  border: Border.all(color: colors.outlineVariant),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.auto_awesome, color: colors.onPrimaryContainer),
                    const SizedBox(height: 16),
                    Text(
                      'Sakura Studio',
                      style: Theme.of(context).textTheme.headlineSmall
                          ?.copyWith(
                            fontWeight: FontWeight.bold,
                            color: colors.onPrimaryContainer,
                          ),
                    ),
                    const SizedBox(height: 12),
                    DecoratedBox(
                      decoration: BoxDecoration(
                        color: colors.primary,
                        borderRadius: BorderRadius.circular(100),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          vertical: 9,
                          horizontal: 16,
                        ),
                        child: Text(
                          '生成图片',
                          style: TextStyle(color: colors.onPrimary),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 24),
              Text('显示模式', style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 10),
              SegmentedButton<ThemeMode>(
                segments: const [
                  ButtonSegment(value: ThemeMode.system, label: Text('跟随系统')),
                  ButtonSegment(value: ThemeMode.light, label: Text('浅色')),
                  ButtonSegment(value: ThemeMode.dark, label: Text('深色')),
                ],
                selected: {current.mode},
                onSelectionChanged: (value) => onChanged(
                  StudioAppearance(
                    palette: current.palette,
                    mode: value.single,
                    accent: current.accent,
                  ),
                ),
              ),
              const SizedBox(height: 24),
              Text('主题配色', style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 10),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                children: [
                  for (final style in _themes.entries)
                    ChoiceChip(
                      avatar: CircleAvatar(backgroundColor: style.value.accent),
                      label: Text(style.value.label),
                      selected: current.palette == style.key,
                      onSelected: (_) => onChanged(
                        StudioAppearance(
                          palette: style.key,
                          mode: current.mode,
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: () => editAccent(context, current),
                icon: const Icon(Icons.colorize_outlined),
                label: Text('强调色  ${_hex(accent)}'),
              ),
              if (current.accent != null)
                TextButton(
                  onPressed: () => onChanged(
                    StudioAppearance(
                      palette: current.palette,
                      mode: current.mode,
                    ),
                  ),
                  child: const Text('使用主题默认强调色'),
                ),
            ],
          ),
        );
      },
    );
  }
}
