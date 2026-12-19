import 'dart:io';

// Keep the Flutter SDK import for older stable toolchains.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'lora_recipe.dart';
import 'spring_slider.dart';

/// Maps local Upscayl NCNN model filenames into readable Chinese labels.
String formatUpscaylModelName(String model) => switch (model) {
  'upscayl-standard-4x' => 'Upscayl 标准',
  'digital-art-4x' => '数字艺术 / 动漫',
  'ultrasharp-4x' => 'UltraSharp 锐化',
  'high-fidelity-4x' => '高保真',
  'remacri-4x' => 'Remacri 质感',
  'ultramix-balanced-4x' => 'UltraMix 均衡',
  'upscayl-lite-4x' => 'Upscayl 轻量',
  _ => model,
};

/// Modular workflow sections for super-resolution and 2nd-pass sampling.
class UpscaleWorkflowPanel<T> extends StatelessWidget {
  const UpscaleWorkflowPanel({
    super.key,
    required this.connected,
    required this.busy,
    required this.serverSupportsUpscale,
    required this.availableEngines,
    required this.engine,
    required this.sdModels,
    required this.upscaylModels,
    required this.selectedSdModel,
    required this.selectedUpscaylModel,
    required this.sdScale,
    required this.upscaylScale,
    required this.upscaylDouble,
    required this.denoise,
    required this.steps,
    required this.cfg,
    required this.tileSize,
    required this.useAssetRecipe,
    required this.galleryItems,
    required this.selectedGalleryItem,
    required this.localPath,
    required this.sourceWidth,
    required this.sourceHeight,
    required this.itemId,
    required this.itemPreviewPath,
    required this.itemDisplayPath,
    required this.itemLoraSummary,
    required this.itemPrompt,
    required this.editorLoraCount,
    required this.previewBuilder,
    required this.onSelectEngine,
    required this.onSelectSdModel,
    required this.onSelectUpscaylModel,
    required this.onSelectSdScale,
    required this.onSelectUpscaylScale,
    required this.onToggleDouble,
    required this.onChangeDenoise,
    required this.onChangeSteps,
    required this.onChangeCfg,
    required this.onSelectTileSize,
    required this.onToggleUseAssetRecipe,
    required this.onSelectGalleryItem,
    required this.onOpenGalleryPicker,
    required this.onPickLocalImage,
  });

  final bool connected;
  final bool busy;
  final bool serverSupportsUpscale;
  final List<String> availableEngines;
  final String engine;
  final List<String> sdModels;
  final List<String> upscaylModels;
  final String? selectedSdModel;
  final String? selectedUpscaylModel;
  final double sdScale;
  final int upscaylScale;
  final bool upscaylDouble;
  final double denoise;
  final double steps;
  final double cfg;
  final int tileSize;
  final bool useAssetRecipe;
  final List<T> galleryItems;
  final T? selectedGalleryItem;
  final String? localPath;
  final int? sourceWidth;
  final int? sourceHeight;
  final String Function(T item) itemId;
  final String Function(T item) itemPreviewPath;
  final String Function(T item) itemDisplayPath;
  final String Function(T item) itemLoraSummary;
  final String? Function(T item) itemPrompt;
  final int editorLoraCount;
  final Widget Function(String path, int maxLogicalWidth, {bool fullRes})
  previewBuilder;
  final ValueChanged<String> onSelectEngine;
  final ValueChanged<String?> onSelectSdModel;
  final ValueChanged<String?> onSelectUpscaylModel;
  final ValueChanged<double> onSelectSdScale;
  final ValueChanged<int> onSelectUpscaylScale;
  final ValueChanged<bool> onToggleDouble;
  final ValueChanged<double> onChangeDenoise;
  final ValueChanged<double> onChangeSteps;
  final ValueChanged<double> onChangeCfg;
  final ValueChanged<int> onSelectTileSize;
  final ValueChanged<bool> onToggleUseAssetRecipe;
  final ValueChanged<T> onSelectGalleryItem;
  final VoidCallback onOpenGalleryPicker;
  final VoidCallback onPickLocalImage;

  bool get _isSd => engine == 'upscale_sd';

  double get _effectiveFactor => _isSd
      ? sdScale
      : (upscaylDouble ? upscaylScale * upscaylScale : upscaylScale).toDouble();

  Widget _card(BuildContext context, String title, Widget child) => Container(
    margin: const EdgeInsets.only(bottom: 14),
    padding: const EdgeInsets.all(16),
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.surfaceContainerLow,
      borderRadius: BorderRadius.circular(20),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          title,
          style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 12),
        child,
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final selectedId = selectedGalleryItem == null
        ? null
        : itemId(selectedGalleryItem as T);
    final hasSource = selectedGalleryItem != null || localPath != null;
    final srcW = sourceWidth;
    final srcH = sourceHeight;
    final targetW = srcW != null ? (srcW * _effectiveFactor).round() : null;
    final targetH = srcH != null ? (srcH * _effectiveFactor).round() : null;
    final maxDim = _isSd ? 4096 : 6144;
    final exceedsLimit =
        targetW != null &&
        targetH != null &&
        (targetW > maxDim || targetH > maxDim);

    final activeModels = _isSd ? sdModels : upscaylModels;
    final currentModel = _isSd ? selectedSdModel : selectedUpscaylModel;
    final validModel =
        currentModel != null && activeModels.contains(currentModel)
        ? currentModel
        : (activeModels.isNotEmpty ? activeModels.first : null);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _card(
          context,
          '选择超分素材',
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (hasSource)
                ClipRRect(
                  borderRadius: BorderRadius.circular(14),
                  child: Container(
                    color: colors.surface,
                    constraints: const BoxConstraints(maxHeight: 240),
                    child: selectedGalleryItem != null && connected
                        ? previewBuilder(
                            itemDisplayPath(selectedGalleryItem as T),
                            720,
                            fullRes: true,
                          )
                        : (localPath != null
                              ? Image(
                                  image: ResizeImage(
                                    FileImage(File(localPath!)),
                                    width: 720,
                                  ),
                                  fit: BoxFit.contain,
                                )
                              : const SizedBox(
                                  height: 140,
                                  child: Center(
                                    child: Icon(Icons.image_outlined),
                                  ),
                                )),
                  ),
                )
              else
                Container(
                  height: 136,
                  decoration: BoxDecoration(
                    color: colors.surface,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: colors.outlineVariant),
                  ),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        Icons.hd_outlined,
                        size: 36,
                        color: colors.primary,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        '从简易/专业成图或手机相册挑选素材进行超分二采',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              if (srcW != null && srcH != null && targetW != null && targetH != null) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    Icon(
                      exceedsLimit
                          ? Icons.warning_amber_rounded
                          : Icons.aspect_ratio_outlined,
                      size: 16,
                      color: exceedsLimit ? colors.error : colors.primary,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        exceedsLimit
                            ? '原图 $srcW×$srcH → 目标 $targetW×$targetH（超出上限 ${maxDim}px，请降低倍率）'
                            : '原图 $srcW×$srcH → 超分目标 $targetW×$targetH',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: exceedsLimit
                              ? colors.error
                              : colors.onSurfaceVariant,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
              if (galleryItems.isNotEmpty && connected) ...[
                const SizedBox(height: 10),
                Text(
                  '最近生成的作品素材',
                  style: Theme.of(context).textTheme.labelMedium?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 6),
                SizedBox(
                  height: 84,
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    itemCount: galleryItems.take(12).length,
                    separatorBuilder: (_, _) => const SizedBox(width: 8),
                    itemBuilder: (context, index) {
                      final item = galleryItems[index];
                      final isSelected = selectedId == itemId(item);
                      return InkWell(
                        borderRadius: BorderRadius.circular(12),
                        onTap: busy
                            ? null
                            : () {
                                HapticFeedback.selectionClick();
                                onSelectGalleryItem(item);
                              },
                        child: Container(
                          width: 68,
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: isSelected
                                  ? colors.primary
                                  : colors.outlineVariant,
                              width: isSelected ? 2.5 : 1,
                            ),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: previewBuilder(
                            itemPreviewPath(item),
                            180,
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: FilledButton.tonalIcon(
                      onPressed: busy || !connected ? null : onOpenGalleryPicker,
                      icon: const Icon(Icons.photo_library_outlined, size: 18),
                      label: const Text('从作品库挑选'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: busy ? null : onPickLocalImage,
                      icon: const Icon(
                        Icons.add_photo_alternate_outlined,
                        size: 18,
                      ),
                      label: const Text('相册选图'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        _card(
          context,
          '超分引擎与倍率',
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (connected && !serverSupportsUpscale)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Text(
                    '未检测到超分引擎，请重启电脑端手机桥接服务或确认阿普升图/UltimateSDUpscale 已就绪。',
                    style: TextStyle(color: colors.error),
                  ),
                ),
              SegmentedButton<String>(
                showSelectedIcon: false,
                segments: [
                  ButtonSegment(
                    value: 'upscale_sd',
                    label: const Text('AI 扩散二采'),
                    icon: const Icon(Icons.auto_fix_high, size: 18),
                    enabled:
                        !connected || availableEngines.contains('upscale_sd'),
                  ),
                  ButtonSegment(
                    value: 'upscayl',
                    label: const Text('阿普升图'),
                    icon: const Icon(Icons.hd_outlined, size: 18),
                    enabled:
                        !connected || availableEngines.contains('upscayl'),
                  ),
                ],
                selected: {engine},
                onSelectionChanged: (v) {
                  HapticFeedback.selectionClick();
                  onSelectEngine(v.single);
                },
              ),
              const SizedBox(height: 12),
              if (activeModels.isNotEmpty)
                DropdownButtonFormField<String>(
                  key: ValueKey('upscale-model-$engine-$validModel-${activeModels.length}'),
                  initialValue: validModel,
                  isExpanded: true,
                  decoration: InputDecoration(
                    labelText: _isSd ? '二采放大模型' : '阿普升图 AI 模型',
                    isDense: true,
                  ),
                  items: [
                    for (final m in activeModels)
                      DropdownMenuItem(
                        value: m,
                        child: Text(
                          _isSd
                              ? formatLoraDisplayName(m)
                              : formatUpscaylModelName(m),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: busy
                      ? null
                      : (_isSd ? onSelectSdModel : onSelectUpscaylModel),
                )
              else
                Text(
                  connected
                      ? (_isSd ? '电脑未加载 UltimateSDUpscale 模型' : '电脑未检测到阿普升图模型')
                      : '连接电脑后自动加载本地超分模型列表',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
              const SizedBox(height: 12),
              Text(
                _isSd ? '放大倍率' : '增强比例',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 6),
              if (_isSd)
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    for (final s in const [1.5, 2.0, 2.5, 3.0])
                      ChoiceChip(
                        label: Text('${s.toStringAsFixed(1)}x'),
                        selected: (sdScale - s).abs() < 0.01,
                        onSelected: busy
                            ? null
                            : (_) {
                                HapticFeedback.selectionClick();
                                onSelectSdScale(s);
                              },
                      ),
                  ],
                )
              else ...[
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    for (final s in const [2, 3, 4])
                      ChoiceChip(
                        label: Text('${s}x'),
                        selected: upscaylScale == s,
                        onSelected: busy
                            ? null
                            : (_) {
                                HapticFeedback.selectionClick();
                                onSelectUpscaylScale(s);
                              },
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            '双重升图（连续放大两遍）',
                            style: TextStyle(fontWeight: FontWeight.w500),
                          ),
                          Text(
                            upscaylDouble
                                ? '将执行 ${upscaylScale}x × ${upscaylScale}x（适合小分辨率素材）'
                                : '单次 ${upscaylScale}x 极速升图，适合常规高清放大',
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(color: colors.onSurfaceVariant),
                          ),
                        ],
                      ),
                    ),
                    Switch(
                      value: upscaylDouble,
                      onChanged: busy ? null : onToggleDouble,
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
        if (_isSd)
          _card(
            context,
            '二采参数',
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _sliderRow(
                  context,
                  '重绘幅度 (Denoise)',
                  denoise,
                  0.10,
                  0.60,
                  0.05,
                  denoise.toStringAsFixed(2),
                  onChangeDenoise,
                ),
                const SizedBox(height: 6),
                _sliderRow(
                  context,
                  '二采步数',
                  steps,
                  6,
                  24,
                  1,
                  steps.round().toString(),
                  onChangeSteps,
                ),
                const SizedBox(height: 6),
                _sliderRow(
                  context,
                  'CFG',
                  cfg,
                  1.0,
                  4.0,
                  0.5,
                  cfg.toStringAsFixed(1),
                  onChangeCfg,
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    const Text(
                      '分块尺寸',
                      style: TextStyle(fontWeight: FontWeight.w500),
                    ),
                    const Spacer(),
                    Wrap(
                      spacing: 8,
                      children: [
                        for (final tile in const [768, 1024])
                          ChoiceChip(
                            label: Text('$tile'),
                            selected: tileSize == tile,
                            onSelected: busy
                                ? null
                                : (_) {
                                    HapticFeedback.selectionClick();
                                    onSelectTileSize(tile);
                                  },
                          ),
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            '沿用素材原提示词与 LoRA',
                            style: TextStyle(fontWeight: FontWeight.w500),
                          ),
                          Text(
                            selectedGalleryItem != null
                                ? (useAssetRecipe
                                      ? '继承素材配方：${itemLoraSummary(selectedGalleryItem as T)}'
                                      : '改用当前编辑器提示词与 $editorLoraCount 个 LoRA')
                                : '当前将使用编辑器中的提示词与 $editorLoraCount 个 LoRA',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(color: colors.onSurfaceVariant),
                          ),
                        ],
                      ),
                    ),
                    if (selectedGalleryItem != null)
                      Switch(
                        value: useAssetRecipe,
                        onChanged: busy ? null : onToggleUseAssetRecipe,
                      ),
                  ],
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _sliderRow(
    BuildContext context,
    String label,
    double value,
    double min,
    double max,
    double step,
    String formatted,
    ValueChanged<double> onChanged,
  ) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Row(
        children: [
          Text(label, style: const TextStyle(fontWeight: FontWeight.w500)),
          const Spacer(),
          Text(
            formatted,
            style: TextStyle(
              fontWeight: FontWeight.w600,
              color: Theme.of(context).colorScheme.primary,
            ),
          ),
        ],
      ),
      const SizedBox(height: 4),
      SpringPillSlider(
        value: value,
        min: min,
        max: max,
        step: step,
        semanticLabel: label,
        formatValue: (_) => formatted,
        onChanged: onChanged,
      ),
    ],
  );
}
