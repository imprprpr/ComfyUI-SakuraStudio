// Keep the Flutter SDK import for older stable toolchains.
// ignore: deprecated_member_use
import 'dart:convert';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'spring_slider.dart';

const kDefaultV5Lora = 'imprstyle_V5_20261213_142420_r16.safetensors';
const kDefaultPresetId = 'pc:01_通用主力';
const kMaxRecipeLoras = 8;
const kMinLoraStrength = -2.0;
const kMaxLoraStrength = 2.0;

/// Formats a ComfyUI LoRA path into a readable label for mobile dropdowns.
String formatLoraDisplayName(String raw) {
  final normalized = raw.replaceAll('\\', '/');
  final stripped = normalized.replaceFirst(
    RegExp(r'\.(safetensors|ckpt|pt|bin)$', caseSensitive: false),
    '',
  );
  return stripped.split('/').where((part) => part.isNotEmpty).join(' / ');
}

/// Clamps and rounds a LoRA weight to two decimal places.
double clampLoraStrength(double value) {
  final clamped = value.clamp(kMinLoraStrength, kMaxLoraStrength);
  final rounded = (clamped * 100).round() / 100;
  return rounded == 0 ? 0.0 : rounded;
}

/// A single LoRA entry inside a recipe, with its filename, weight, and toggle.
class LoraEntry {
  const LoraEntry({
    required this.name,
    this.strength = 1.0,
    this.enabled = true,
  });

  final String name;
  final double strength;
  final bool enabled;

  LoraEntry copyWith({String? name, double? strength, bool? enabled}) =>
      LoraEntry(
        name: name ?? this.name,
        strength: strength ?? this.strength,
        enabled: enabled ?? this.enabled,
      );

  Map<String, Object?> toJson() => {
    'name': name,
    'strength': strength,
    'enabled': enabled,
  };

  static LoraEntry? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final name = raw['name'];
    if (name is! String || name.trim().isEmpty) return null;
    final rawStrength = raw['strength'];
    final strength = rawStrength is num
        ? clampLoraStrength(rawStrength.toDouble())
        : 1.0;
    final enabled = raw['enabled'] is bool ? raw['enabled'] as bool : true;
    return LoraEntry(name: name, strength: strength, enabled: enabled);
  }
}

/// Extracted local metadata for a LoRA (trigger words, recommended weight, notes).
class LoraMeta {
  const LoraMeta({this.triggers = const [], this.strength, this.notes = ''});

  final List<String> triggers;
  final double? strength;
  final String notes;

  static Map<String, LoraMeta> decodeMap(Object? raw) {
    if (raw is! Map) return const {};
    final out = <String, LoraMeta>{};
    for (final entry in raw.entries) {
      if (entry.key is! String || entry.value is! Map) continue;
      final val = entry.value as Map;
      final triggers = <String>[];
      final rawTriggers = val['triggers'];
      if (rawTriggers is List) {
        for (final t in rawTriggers) {
          if (t is String && t.trim().isNotEmpty) triggers.add(t.trim());
        }
      }
      final rawStrength = val['strength'];
      final strength = rawStrength is num
          ? clampLoraStrength(rawStrength.toDouble())
          : null;
      final notes = val['notes'] is String
          ? (val['notes'] as String).trim()
          : '';
      if (triggers.isNotEmpty || strength != null || notes.isNotEmpty) {
        out[entry.key as String] = LoraMeta(
          triggers: triggers,
          strength: strength,
          notes: notes,
        );
      }
    }
    return out;
  }
}

/// A saved multi-LoRA recipe preset synced with PC or stored on device.
class LoraPreset {
  const LoraPreset({
    required this.id,
    required this.name,
    required this.loras,
    required this.useV5Prefix,
    this.isRemote = false,
  });

  final String id;
  final String name;
  final List<LoraEntry> loras;
  final bool useV5Prefix;
  final bool isRemote;

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'loras': loras.map((e) => e.toJson()).toList(),
    'useV5Prefix': useV5Prefix,
  };

  static List<LoraPreset> decodeServerList(Object? raw) {
    if (raw is! List) return const [];
    final out = <LoraPreset>[];
    final seenNames = <String>{};
    for (final item in raw) {
      if (item is! Map) continue;
      final rawName = item['name'];
      if (rawName is! String || rawName.trim().isEmpty) continue;
      final name = rawName.trim();
      if (!seenNames.add(name)) continue;
      final rawLoras = item['loras'];
      final entries = rawLoras is List
          ? rawLoras.map(LoraEntry.fromJson).whereType<LoraEntry>().toList()
          : const <LoraEntry>[];
      out.add(
        LoraPreset(
          id: 'pc:$name',
          name: name,
          loras: entries,
          useV5Prefix: item['use_v5_prefix'] == true,
          isRemote: true,
        ),
      );
    }
    return out;
  }

  static List<LoraPreset> decodeList(String? raw) {
    if (raw == null || raw.trim().isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      final out = <LoraPreset>[];
      for (final item in decoded) {
        if (item is! Map) continue;
        final id = item['id'];
        final name = item['name'];
        final rawLoras = item['loras'];
        if (id is! String ||
            id.isEmpty ||
            name is! String ||
            name.trim().isEmpty ||
            rawLoras is! List) {
          continue;
        }
        final entries = rawLoras
            .map(LoraEntry.fromJson)
            .whereType<LoraEntry>()
            .toList();
        if (entries.isEmpty) continue;
        out.add(
          LoraPreset(
            id: id,
            name: name.trim(),
            loras: entries,
            useV5Prefix: item['useV5Prefix'] is bool
                ? item['useV5Prefix'] as bool
                : false,
          ),
        );
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  static String encodeList(List<LoraPreset> items) =>
      jsonEncode(items.map((e) => e.toJson()).toList());
}

/// Built-in presets mirrored from ComfyUI `LoRA加载器 (Lora管理器)` (`lora_presets.json`).
const List<LoraPreset> kDefaultLoraPresets = [
  LoraPreset(
    id: 'pc:01_通用主力',
    name: '01_通用主力',
    loras: [
      LoraEntry(name: 'ANIFR_CpL.safetensors', strength: 0.65),
      LoraEntry(name: 'anima_context_detailer_base10.safetensors', strength: 0.5),
      LoraEntry(name: 'Anima_colorfix_v1_by_Volnovik.safetensors', strength: 0.45),
      LoraEntry(name: 'anima-rl-v0.1.safetensors', strength: 0.45),
    ],
    useV5Prefix: false,
    isRemote: true,
  ),
  LoraPreset(
    id: 'pc:02_电影感摄影',
    name: '02_电影感摄影',
    loras: [
      LoraEntry(name: 'ANIFR_CpL.safetensors', strength: 0.8),
      LoraEntry(name: 'anima-base-1-photo-background-v4.safetensors', strength: 0.65),
      LoraEntry(name: 'anima-base-1-light-concepts-v31.safetensors', strength: 0.5),
    ],
    useV5Prefix: false,
    isRemote: true,
  ),
  LoraPreset(
    id: 'pc:03_华丽精绘 (@NJSW33T)',
    name: '03_华丽精绘 (@NJSW33T)',
    loras: [
      LoraEntry(name: 'Anima_NIJI_SWEET_SPOT_v5.safetensors', strength: 0.75),
      LoraEntry(name: 'anima_context_detailer_base10.safetensors', strength: 0.6),
      LoraEntry(name: 'Anima_colorfix_v1_by_Volnovik.safetensors', strength: 0.5),
    ],
    useV5Prefix: false,
    isRemote: true,
  ),
  LoraPreset(
    id: 'pc:04_番剧平涂',
    name: '04_番剧平涂',
    loras: [
      LoraEntry(name: 'MeMaAni V2 C.safetensors', strength: 0.85),
      LoraEntry(name: 'anima_context_detailer_base10.safetensors', strength: -0.7),
    ],
    useV5Prefix: false,
    isRemote: true,
  ),
  LoraPreset(
    id: 'pc:05_碧蓝档案画风',
    name: '05_碧蓝档案画风',
    loras: [
      LoraEntry(name: 'BlueArchiveStyleB1.safetensors', strength: 0.8),
      LoraEntry(name: 'ANIFR_CpL.safetensors', strength: 0.5),
      LoraEntry(name: 'Anima_colorfix_v1_by_Volnovik.safetensors', strength: 0.4),
    ],
    useV5Prefix: false,
    isRemote: true,
  ),
  LoraPreset(
    id: 'pc:06_NSFW细节增强',
    name: '06_NSFW细节增强',
    loras: [
      LoraEntry(name: 'zoda_v3_anima.safetensors', strength: 0.7),
      LoraEntry(name: 'age_slider000200.safetensors', strength: 0.8),
      LoraEntry(name: 'anima-rl-v0.1.safetensors', strength: 0.5),
    ],
    useV5Prefix: false,
    isRemote: true,
  ),
  LoraPreset(
    id: 'pc:07_清空LoRA',
    name: '07_清空LoRA',
    loras: [],
    useV5Prefix: false,
    isRemote: true,
  ),
  LoraPreset(
    id: 'pc:08_冷暖电影光影与胶片质感',
    name: '08_冷暖电影光影与胶片质感',
    loras: [
      LoraEntry(name: 'ANIFR_CpL.safetensors', strength: 0.65),
      LoraEntry(name: 'anima-base-1-light-concepts-v31.safetensors', strength: 0.6),
      LoraEntry(name: 'Anima_colorfix_v1_by_Volnovik.safetensors', strength: 0.35),
    ],
    useV5Prefix: false,
    isRemote: true,
  ),
  LoraPreset(
    id: 'pc:09_V5原画风格 (imprstyle)',
    name: '09_V5原画风格 (imprstyle)',
    loras: [
      LoraEntry(name: 'imprstyle_V5_20261213_142420_r16.safetensors', strength: 1.42),
    ],
    useV5Prefix: true,
    isRemote: true,
  ),
  LoraPreset(
    id: 'pc:10_V5均衡画风 (imprstyle)',
    name: '10_V5均衡画风 (imprstyle)',
    loras: [
      LoraEntry(name: 'imprstyle_V5_20261213_142420_r16.safetensors', strength: 1.1),
    ],
    useV5Prefix: true,
    isRemote: true,
  ),
  LoraPreset(
    id: 'pc:11_犬魔人画风 (Anima)',
    name: '11_犬魔人画风 (Anima)',
    loras: [
      LoraEntry(name: '犬魔人_Anima_V1.safetensors', strength: 1.1),
      LoraEntry(name: 'Anima_colorfix_v1_by_Volnovik.safetensors', strength: 0.35),
    ],
    useV5Prefix: false,
    isRemote: true,
  ),
  LoraPreset(
    id: 'pc:12_高清美学抽卡',
    name: '12_高清美学抽卡',
    loras: [
      LoraEntry(name: 'anima-base-1-masterpiece-v51.safetensors', strength: 0.75),
      LoraEntry(name: 'anima-highres-aesthetic-boost.safetensors', strength: 0.75),
      LoraEntry(name: 'Anima_colorfix_v1_by_Volnovik.safetensors', strength: 0.35),
    ],
    useV5Prefix: false,
    isRemote: true,
  ),
  LoraPreset(
    id: 'pc:13_SKP高精细节 (2048)',
    name: '13_SKP高精细节 (2048)',
    loras: [
      LoraEntry(name: 'SKP_D_v2-2048.safetensors', strength: 0.8),
      LoraEntry(name: 'anima-base-1-masterpiece-v51.safetensors', strength: 0.5),
      LoraEntry(name: 'Anima_colorfix_v1_by_Volnovik.safetensors', strength: 0.35),
    ],
    useV5Prefix: false,
    isRemote: true,
  ),
  LoraPreset(
    id: 'pc:14_V5原画+光影细化',
    name: '14_V5原画+光影细化',
    loras: [
      LoraEntry(name: 'imprstyle_V5_20261213_142420_r16.safetensors', strength: 1.25),
      LoraEntry(name: 'anima-base-1-light-concepts-v31.safetensors', strength: 0.45),
      LoraEntry(name: 'anima_context_detailer_base10.safetensors', strength: 0.4),
    ],
    useV5Prefix: true,
    isRemote: true,
  ),
];

/// Card widget for selecting preset or custom local LoRA recipes and tuning weights.
class LoraRecipeCard extends StatelessWidget {
  const LoraRecipeCard({
    super.key,
    required this.connected,
    required this.loadingLoras,
    required this.recipe,
    required this.entries,
    required this.availableLoras,
    required this.loraMeta,
    required this.savedPresets,
    required this.activePresetId,
    this.savingPreset = false,
    required this.useV5Prefix,
    required this.onSelectRecipe,
    required this.onUpdateEntry,
    required this.onAddLora,
    required this.onRemoveEntry,
    required this.onInsertTrigger,
    required this.onSavePreset,
    required this.onApplyPreset,
    required this.onDeletePreset,
    required this.onToggleV5Prefix,
    required this.onRefreshLoras,
    required this.onOpenConnection,
  });

  final bool connected;
  final bool loadingLoras;
  final String recipe;
  final List<LoraEntry> entries;
  final List<String> availableLoras;
  final Map<String, LoraMeta> loraMeta;
  final List<LoraPreset> savedPresets;
  final String? activePresetId;
  final bool savingPreset;
  final bool useV5Prefix;
  final ValueChanged<String> onSelectRecipe;
  final void Function(int index, LoraEntry updated) onUpdateEntry;
  final ValueChanged<String> onAddLora;
  final ValueChanged<int> onRemoveEntry;
  final ValueChanged<String> onInsertTrigger;
  final VoidCallback onSavePreset;
  final ValueChanged<LoraPreset> onApplyPreset;
  final ValueChanged<LoraPreset> onDeletePreset;
  final ValueChanged<bool> onToggleV5Prefix;
  final VoidCallback onRefreshLoras;
  final VoidCallback onOpenConnection;

  static const _presets = {
    'signature': 'V5 原画 1.42',
    'balanced': 'V5 均衡 1.10',
    'custom': '自定义',
    'none': '关闭',
  };

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final activeCount = entries
        .where((e) => e.enabled && e.strength.abs() >= 0.005)
        .length;
    final selectedNames = entries.map((e) => e.name).toSet();
    final remaining = availableLoras
        .where((name) => !selectedNames.contains(name))
        .toList();
    final uniquePresets = <LoraPreset>[];
    final seenPresetIds = <String>{};
    for (final preset in savedPresets) {
      if (seenPresetIds.add(preset.id)) {
        uniquePresets.add(preset);
      }
    }
    LoraPreset? activePreset;
    for (final preset in uniquePresets) {
      if (preset.id == activePresetId) {
        activePreset = preset;
        break;
      }
    }
    final validActiveId = activePreset?.id;

    return Container(
      margin: const EdgeInsets.only(bottom: 14),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(20),
      ),
      child: AnimatedSize(
        duration: reduceMotion
            ? Duration.zero
            : const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
        alignment: Alignment.topCenter,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
          Row(
            children: [
              const Text(
                'LoRA 配方',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
              ),
              const SizedBox(width: 8),
              if (recipe != 'none' && activeCount > 0)
                Expanded(
                  child: Text(
                    '已启用 $activeCount 个',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: colors.onSurfaceVariant,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                )
              else
                const Spacer(),
              if (connected)
                IconButton(
                  tooltip: '刷新本地 LoRA 与预设',
                  onPressed: loadingLoras ? null : onRefreshLoras,
                  icon: loadingLoras
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.refresh, size: 20),
                ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: DropdownButtonFormField<String>(
                  key: ValueKey(
                    'preset-${validActiveId ?? ''}-${uniquePresets.map((e) => e.id).join('|')}',
                  ),
                  initialValue: validActiveId,
                  isExpanded: true,
                  decoration: const InputDecoration(
                    isDense: true,
                    contentPadding: EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                  ),
                  items: [
                    const DropdownMenuItem<String>(
                      value: null,
                      child: Text(
                        '— 选择 LoRA 预设 —',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    for (final item in uniquePresets)
                      DropdownMenuItem<String>(
                        value: item.id,
                        child: Text(
                          item.isRemote ? item.name : '${item.name}（本机）',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: savingPreset
                      ? null
                      : (pickedId) {
                          if (pickedId == null) return;
                          for (final item in uniquePresets) {
                            if (item.id == pickedId) {
                              HapticFeedback.selectionClick();
                              onApplyPreset(item);
                              break;
                            }
                          }
                        },
                ),
              ),
              const SizedBox(width: 6),
              FilledButton.tonal(
                onPressed: savingPreset ? null : onSavePreset,
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  minimumSize: const Size(0, 40),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: savingPreset
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Text('保存'),
              ),
              const SizedBox(width: 6),
              FilledButton.tonal(
                onPressed: activePreset != null && !savingPreset
                    ? () {
                        HapticFeedback.selectionClick();
                        onDeletePreset(activePreset!);
                      }
                    : null,
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  minimumSize: const Size(0, 40),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  backgroundColor: colors.errorContainer.withValues(alpha: 0.85),
                  foregroundColor: colors.onErrorContainer,
                  disabledBackgroundColor: colors.surfaceContainerHighest,
                ),
                child: const Text('删'),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              for (final preset in _presets.entries)
                ChoiceChip(
                  label: Text(preset.value),
                  selected: recipe == preset.key && validActiveId == null,
                  onSelected: (_) {
                    HapticFeedback.selectionClick();
                    onSelectRecipe(preset.key);
                  },
                ),
            ],
          ),
          const SizedBox(height: 12),
          if (recipe == 'none')
            Text(
              '使用 Anima Turbo 底模（不加载 LoRA）',
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            )
          else ...[
            if (!connected && recipe == 'custom' && entries.isEmpty) ...[
              Text(
                '连接电脑后将自动读取本地 LoRA 加载器，可自由下拉组合并微调权重。',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton.icon(
                  onPressed: onOpenConnection,
                  icon: const Icon(Icons.link, size: 18),
                  label: const Text('去连接电脑'),
                ),
              ),
            ] else ...[
              for (var i = 0; i < entries.length; i++)
                _LoraSlotTile(
                  key: ValueKey('slot-$i-${entries[i].name}'),
                  index: i,
                  entry: entries[i],
                  meta: loraMeta[entries[i].name],
                  connected: connected,
                  availableLoras: availableLoras,
                  otherSelected: {
                    for (var j = 0; j < entries.length; j++)
                      if (j != i) entries[j].name,
                  },
                  canRemove: entries.length > 1 || recipe == 'custom',
                  onUpdate: (updated) => onUpdateEntry(i, updated),
                  onRemove: () => onRemoveEntry(i),
                  onInsertTrigger: onInsertTrigger,
                ),
              if (connected) ...[
                if (availableLoras.isEmpty)
                  Text(
                    '电脑本地 LoRA 目录为空，放入模型后点右上角刷新。',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: colors.onSurfaceVariant,
                    ),
                  )
                else if (entries.length < kMaxRecipeLoras && remaining.isNotEmpty)
                  DropdownButtonFormField<String>(
                    key: ValueKey(
                      'add-${entries.length}-${availableLoras.length}-${remaining.length}',
                    ),
                    initialValue: null,
                    isExpanded: true,
                    decoration: InputDecoration(
                      labelText:
                          '添加本地 LoRA（共 ${availableLoras.length} 个 · ${entries.length}/$kMaxRecipeLoras）',
                      prefixIcon: const Icon(Icons.add_circle_outline),
                    ),
                    items: remaining
                        .map(
                          (name) => DropdownMenuItem(
                            value: name,
                            child: Text(
                              formatLoraDisplayName(name),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        )
                        .toList(),
                    onChanged: (picked) {
                      if (picked != null) onAddLora(picked);
                    },
                  )
                else if (entries.length >= kMaxRecipeLoras)
                  Text(
                    '最多支持叠加 $kMaxRecipeLoras 个 LoRA',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: colors.onSurfaceVariant,
                    ),
                  ),
              ] else
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '连接电脑后可下拉选择本地全部 LoRA 并组合权重',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                    TextButton(
                      onPressed: onOpenConnection,
                      child: const Text('去连接'),
                    ),
                  ],
                ),
            ],
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        '自动添加 V5 画风前缀',
                        style: TextStyle(fontWeight: FontWeight.w500),
                      ),
                      Text(
                        useV5Prefix
                            ? 'imprstyle, thin sepia lineart...'
                            : '仅使用下方正向提示词',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                Switch(value: useV5Prefix, onChanged: onToggleV5Prefix),
              ],
            ),
          ],
        ],
      ),
      ),
    );
  }
}

class _LoraSlotTile extends StatelessWidget {
  const _LoraSlotTile({
    super.key,
    required this.index,
    required this.entry,
    required this.meta,
    required this.connected,
    required this.availableLoras,
    required this.otherSelected,
    required this.canRemove,
    required this.onUpdate,
    required this.onRemove,
    required this.onInsertTrigger,
  });

  final int index;
  final LoraEntry entry;
  final LoraMeta? meta;
  final bool connected;
  final List<String> availableLoras;
  final Set<String> otherSelected;
  final bool canRemove;
  final ValueChanged<LoraEntry> onUpdate;
  final VoidCallback onRemove;
  final ValueChanged<String> onInsertTrigger;

  Future<void> _editStrength(BuildContext context) async {
    var raw = entry.strength.toStringAsFixed(2);
    final result = await showDialog<double>(
      context: context,
      builder: (context) {
        final form = GlobalKey<FormState>();
        return AlertDialog(
          title: const Text('微调 LoRA 权重'),
          content: Form(
            key: form,
            child: TextFormField(
              initialValue: raw,
              autofocus: true,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
                signed: true,
              ),
              inputFormatters: [
                FilteringTextInputFormatter.allow(RegExp(r'^-?\d*\.?\d*$')),
              ],
              decoration: const InputDecoration(
                labelText: '权重范围 -2.00 ～ 2.00',
                hintText: '1.00',
              ),
              onChanged: (value) => raw = value,
              validator: (value) {
                final parsed = double.tryParse((value ?? '').trim());
                if (parsed == null ||
                    parsed < kMinLoraStrength ||
                    parsed > kMaxLoraStrength) {
                  return '请输入 -2.00 到 2.00 之间的数字';
                }
                return null;
              },
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () {
                if (form.currentState!.validate()) {
                  Navigator.pop(
                    context,
                    clampLoraStrength(double.parse(raw.trim())),
                  );
                }
              },
              child: const Text('确定'),
            ),
          ],
        );
      },
    );
    if (result != null) {
      onUpdate(entry.copyWith(strength: result));
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final hasRemoteList = connected && availableLoras.isNotEmpty;
    final missingOnPc =
        hasRemoteList && !availableLoras.contains(entry.name);
    final options = <String>[
      if (missingOnPc) entry.name,
      for (final name in availableLoras)
        if (!otherSelected.contains(name) || name == entry.name) name,
    ];

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(8, 10, 8, 8),
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: AnimatedOpacity(
        opacity: entry.enabled ? 1.0 : 0.55,
        duration: MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : const Duration(milliseconds: 160),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
          Row(
            children: [
              Checkbox(
                value: entry.enabled,
                visualDensity: VisualDensity.compact,
                onChanged: (v) => onUpdate(entry.copyWith(enabled: v ?? true)),
              ),
              Expanded(
                child: hasRemoteList
                    ? DropdownButtonFormField<String>(
                        key: ValueKey(
                          'lora-$index-${entry.name}-${availableLoras.length}',
                        ),
                        initialValue: entry.name,
                        isExpanded: true,
                        decoration: const InputDecoration(
                          isDense: true,
                          contentPadding: EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 10,
                          ),
                        ),
                        items: options
                            .map(
                              (name) => DropdownMenuItem(
                                value: name,
                                child: Text(
                                  name == entry.name && missingOnPc
                                      ? '${formatLoraDisplayName(name)}（电脑缺失）'
                                      : formatLoraDisplayName(name),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: name == entry.name && missingOnPc
                                      ? TextStyle(color: colors.error)
                                      : null,
                                ),
                              ),
                            )
                            .toList(),
                        onChanged: (picked) {
                          if (picked != null && picked != entry.name) {
                            onUpdate(entry.copyWith(name: picked));
                          }
                        },
                      )
                    : Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        child: Text(
                          formatLoraDisplayName(entry.name),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontWeight: FontWeight.w500),
                        ),
                      ),
              ),
              if (canRemove)
                IconButton(
                  tooltip: '移除该 LoRA',
                  visualDensity: VisualDensity.compact,
                  onPressed: onRemove,
                  icon: const Icon(Icons.close, size: 18),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Row(
              children: [
                Text(
                  '权重',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: 8),
                InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: entry.enabled ? () => _editStrength(context) : null,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: colors.surfaceContainerLow,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: colors.outlineVariant),
                    ),
                    child: Text(
                      entry.strength.toStringAsFixed(2),
                      style: TextStyle(
                        fontWeight: FontWeight.w600,
                        color: entry.enabled
                            ? colors.primary
                            : colors.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
                const Spacer(),
                IconButton(
                  tooltip: '权重 -0.01',
                  visualDensity: VisualDensity.compact,
                  onPressed:
                      entry.enabled && entry.strength > kMinLoraStrength
                      ? () {
                          HapticFeedback.selectionClick();
                          onUpdate(
                            entry.copyWith(
                              strength: clampLoraStrength(entry.strength - 0.01),
                            ),
                          );
                        }
                      : null,
                  icon: const Icon(Icons.remove_circle_outline, size: 20),
                ),
                IconButton(
                  tooltip: '权重 +0.01',
                  visualDensity: VisualDensity.compact,
                  onPressed:
                      entry.enabled && entry.strength < kMaxLoraStrength
                      ? () {
                          HapticFeedback.selectionClick();
                          onUpdate(
                            entry.copyWith(
                              strength: clampLoraStrength(entry.strength + 0.01),
                            ),
                          );
                        }
                      : null,
                  icon: const Icon(Icons.add_circle_outline, size: 20),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: SpringPillSlider(
              value: entry.strength,
              min: kMinLoraStrength,
              max: kMaxLoraStrength,
              step: 0.05,
              anchor: 0.0,
              enabled: entry.enabled,
              semanticLabel: '${formatLoraDisplayName(entry.name)} 权重',
              onChanged: (v) =>
                  onUpdate(entry.copyWith(strength: clampLoraStrength(v))),
            ),
          ),
          if (meta != null &&
              (meta!.triggers.isNotEmpty || meta!.notes.isNotEmpty))
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 2, 8, 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (meta!.triggers.isNotEmpty)
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        for (final tag in meta!.triggers.take(6))
                          ActionChip(
                            label: Text('+ $tag'),
                            labelStyle: Theme.of(context).textTheme.labelSmall,
                            visualDensity: VisualDensity.compact,
                            materialTapTargetSize:
                                MaterialTapTargetSize.shrinkWrap,
                            padding: const EdgeInsets.symmetric(horizontal: 4),
                            onPressed: () {
                              HapticFeedback.selectionClick();
                              onInsertTrigger(tag);
                            },
                          ),
                      ],
                    ),
                  if (meta!.notes.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      meta!.notes,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
        ],
      ),
      ),
    );
  }
}
