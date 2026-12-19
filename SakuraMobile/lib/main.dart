import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

// Keep the Flutter SDK import for older stable toolchains.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'connection.dart';
import 'lora_recipe.dart';
import 'spring_slider.dart';
import 'studio_theme.dart';
import 'upscale_panel.dart';

const platform = MethodChannel('sakura/mobile');
final appearance = ValueNotifier(const StudioAppearance());

/// Matches an image's aspect ratio and resolution closely onto the 64px generation grid.
(int, int) matchCaptionResolution(int origW, int origH) {
  const minDim = 384;
  const maxDim = 1536;
  const maxPixels = 1638400;
  if (origW <= 0 || origH <= 0) return (896, 1152);
  final ratio = origW / origH;
  var tw = origW.toDouble();
  var th = origH.toDouble();
  if (tw * th > maxPixels) {
    final scale = math.sqrt(maxPixels / (tw * th));
    tw *= scale;
    th *= scale;
  }
  if (math.max(tw, th) > maxDim) {
    final scale = maxDim / math.max(tw, th);
    tw *= scale;
    th *= scale;
  }
  if (math.min(tw, th) < minDim) {
    final scale = minDim / math.min(tw, th);
    tw *= scale;
    th *= scale;
  }
  tw = math.min(tw, maxDim.toDouble());
  th = math.min(th, maxDim.toDouble());
  if (tw * th > maxPixels) {
    final scale = math.sqrt(maxPixels / (tw * th));
    tw *= scale;
    th *= scale;
  }
  final targetArea = math.max((minDim * minDim).toDouble(), tw * th);
  var best = (896, 1152);
  var bestScore = double.infinity;
  for (var cw = minDim; cw <= maxDim; cw += 64) {
    for (var ch = minDim; ch <= maxDim; ch += 64) {
      final area = cw * ch;
      if (area > maxPixels) continue;
      final aspectErr = math.log((cw / ch) / ratio).abs();
      final sizeErr = math.log(area / targetArea).abs();
      final score = aspectErr * 3.0 + sizeErr;
      if (score < bestScore - 1e-9) {
        bestScore = score;
        best = (cw, ch);
      }
    }
  }
  return best;
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  PaintingBinding.instance.imageCache
    ..maximumSize = 12
    ..maximumSizeBytes = 16 << 20;
  try {
    appearance.value = StudioAppearance.decode(
      await platform.invokeMethod<Map<dynamic, dynamic>>('loadAppearance'),
    );
  } on MissingPluginException {
    // The app can also render with default styling outside the Android runner.
  }
  runApp(
    ValueListenableBuilder(
      valueListenable: appearance,
      builder: (_, current, home) => MaterialApp(
        title: 'Sakura Mobile',
        debugShowCheckedModeBanner: false,
        theme: current.theme(Brightness.light),
        darkTheme: current.theme(Brightness.dark),
        themeMode: current.mode,
        home: home,
      ),
      child: const Studio(),
    ),
  );
}

class GalleryItem {
  const GalleryItem({
    required this.id,
    required this.previewPath,
    required this.displayPath,
    required this.imagePath,
    required this.filename,
    this.seed,
    this.prompt,
    this.negative,
    this.width,
    this.height,
    this.steps,
    this.cfg,
    this.sampler,
    this.useV5Prefix = false,
    this.loras = const [],
  });

  final String id;
  final String previewPath;
  final String displayPath;
  final String imagePath;
  final String filename;
  final int? seed;
  final String? prompt;
  final String? negative;
  final int? width;
  final int? height;
  final int? steps;
  final double? cfg;
  final String? sampler;
  final bool useV5Prefix;
  final List<LoraEntry> loras;

  factory GalleryItem.fromServer(Map<String, dynamic> map) {
    final id = map['id'] as String? ?? map['filename'] as String? ?? '';
    final rawLoras = map['loras'];
    final parsedLoras = rawLoras is List
        ? rawLoras.map(LoraEntry.fromJson).whereType<LoraEntry>().toList()
        : const <LoraEntry>[];
    return GalleryItem(
      id: id,
      previewPath: map['preview'] as String? ?? '/gallery/$id/preview',
      displayPath: map['display'] as String? ?? '/gallery/$id/display',
      imagePath: map['image'] as String? ?? '/gallery/$id/image',
      filename: map['filename'] as String? ?? id,
      seed: map['seed'] is int ? map['seed'] as int : null,
      prompt: map['prompt'] as String?,
      negative: map['negative'] as String?,
      width: map['width'] is int ? map['width'] as int : null,
      height: map['height'] is int ? map['height'] as int : null,
      steps: map['steps'] is int ? map['steps'] as int : null,
      cfg: map['cfg'] is num ? (map['cfg'] as num).toDouble() : null,
      sampler: map['sampler'] as String?,
      useV5Prefix: map['use_v5_prefix'] == true,
      loras: parsedLoras,
    );
  }
}

class Studio extends StatefulWidget {
  const Studio({super.key});
  @override
  State<Studio> createState() => _StudioState();
}

class _StudioState extends State<Studio> with WidgetsBindingObserver {
  final prompt = TextEditingController(
    text:
        'safe, still life, white ceramic mug, wildflowers, '
        'wooden windowsill, morning sunlight',
  );
  final negative = TextEditingController(
    text: 'text, watermark, signature, speech bubble',
  );
  final width = TextEditingController(text: '896');
  final height = TextEditingController(text: '1152');
  final seed = TextEditingController();
  final captionPositive = TextEditingController();
  final captionNegative = TextEditingController();
  final address = TextEditingController();
  final code = TextEditingController();
  final form = GlobalKey<FormState>();
  StudioConnection? connection;
  List<String> hosts = [];
  List<String> availableLoras = [];
  Map<String, LoraMeta> loraMeta = {};
  List<LoraPreset> remotePresets = [];
  List<LoraPreset> localPresets = [];
  String? activePresetId = kDefaultPresetId;
  bool serverSupportsLoraPresets = false,
      hasSyncedRemotePresets = false,
      savingPreset = false;
  List<GalleryItem> galleryItems = [];
  GalleryItem? _pendingJobMeta;
  String defaultLora = kDefaultV5Lora;
  String connectionProfile = 'lan';
  String savedLanAddress = '';
  String savedRemoteAddress = '';
  String workflow = 'quick', recipe = 'custom', sampler = 'er_sde';
  String? job, error, networkError, jobStage;
  String phase = 'queued';
  String jobKind = 'generate';
  double cfg = 1, steps = 12, wd14Threshold = 0.35;
  bool useV5Prefix = false, syncCaptionSize = true;
  bool serverSupportsDisplay = false,
      serverSupportsCancel = false,
      serverSupportsGallery = false,
      serverSupportsCaption = false,
      serverSupportsUpscale = false;
  List<String> availableCaptionEngines = ['toriigate', 'wd14'];
  String captionEngine = 'toriigate', captionType = 'long';
  String? captionImagePath;
  int? captionImageWidth, captionImageHeight, captionRecWidth, captionRecHeight;
  List<String> availableUpscaleEngines = ['upscale_sd', 'upscayl'];
  List<String> sdUpscaleModels = [];
  List<String> upscaylModels = [];
  String upscaleEngine = 'upscale_sd';
  String? selectedSdUpscaleModel, selectedUpscaylModel;
  double upscaleSdScale = 2.0,
      upscaleDenoise = 0.25,
      upscaleSteps = 10,
      upscaleCfg = 1.0;
  int upscaleTileSize = 1024, upscaylScale = 2;
  bool upscaylDouble = false, upscaleUseAssetRecipe = true;
  GalleryItem? upscaleGalleryItem;
  String? upscaleLocalPath;
  int? upscaleLocalWidth, upscaleLocalHeight;
  int? jobStep, jobTotalSteps;
  List<LoraEntry> loras = List<LoraEntry>.of(kDefaultLoraPresets.first.loras);
  List<LoraEntry> savedCustomLoras = List<LoraEntry>.of(
    kDefaultLoraPresets.first.loras,
  );
  int tab = 0, jobSeed = 0, syncMisses = 0, pollFailures = 0, galleryTotal = 0;
  bool connecting = false,
      discovering = false,
      loadingLoras = false,
      loadingGallery = false,
      hasMoreGallery = false,
      submitting = false,
      cancelling = false,
      saving = false;
  bool foreground = true, polling = false;
  Timer? timer;
  bool get busy => job != null || submitting;
  bool get pro => workflow == 'studio';
  bool get isCaptionWorkflow => workflow == 'caption';
  bool get isUpscaleWorkflow => workflow == 'upscale';
  List<LoraPreset> get allPresets {
    final basePresets = hasSyncedRemotePresets
        ? remotePresets
        : kDefaultLoraPresets;
    final baseNames = basePresets.map((p) => p.name).toSet();
    return [
      ...basePresets,
      ...localPresets.where((p) => !baseNames.contains(p.name)),
    ];
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(restore());
  }

  Future<void> restore() async {
    Map<dynamic, dynamic>? saved;
    try {
      saved = await platform.invokeMethod<Map<dynamic, dynamic>>('loadPairing');
    } on PlatformException {
      saved = null;
    } on MissingPluginException {
      saved = null;
    }
    if (!mounted) return;
    final legacyAddress = saved?['address'] as String? ?? '';
    savedLanAddress = saved?['lanAddress'] as String? ?? '';
    savedRemoteAddress = saved?['remoteAddress'] as String? ?? '';
    final savedProfile = saved?['profile'] as String?;
    if (legacyAddress.isNotEmpty) {
      try {
        final parsed = StudioEndpoint.parse(legacyAddress);
        if (parsed.isRemote) {
          if (savedRemoteAddress.isEmpty) savedRemoteAddress = parsed.display;
          connectionProfile = savedProfile ?? 'remote';
        } else {
          if (savedLanAddress.isEmpty) savedLanAddress = parsed.display;
          connectionProfile = savedProfile ?? 'lan';
        }
      } on FormatException {
        if (savedLanAddress.isEmpty) savedLanAddress = legacyAddress;
        connectionProfile = savedProfile ?? 'lan';
      }
    } else if (savedProfile == 'remote' || savedProfile == 'lan') {
      connectionProfile = savedProfile!;
    }
    address.text = legacyAddress.isNotEmpty
        ? legacyAddress
        : (connectionProfile == 'remote'
              ? savedRemoteAddress
              : savedLanAddress);
    code.text = saved?['code'] as String? ?? '';
    try {
      final rawPresets = await platform.invokeMethod<String>('loadLoraPresets');
      if (mounted) {
        setState(() => localPresets = LoraPreset.decodeList(rawPresets));
      }
    } on PlatformException {
      // Ignore storage error.
    } on MissingPluginException {
      // Ignore on non-Android runners.
    }
    if (!mounted) return;
    if (code.text.trim().isNotEmpty &&
        (savedLanAddress.isNotEmpty ||
            savedRemoteAddress.isNotEmpty ||
            address.text.trim().isNotEmpty)) {
      await autoConnect(silent: true);
    }
    if (mounted && connection == null && connectionProfile == 'lan') {
      await scan();
    }
  }

  Future<void> scan() async {
    if (discovering) return;
    setState(() => discovering = true);
    try {
      final found = await StudioConnection.discover();
      if (!mounted) return;
      setState(() {
        hosts = found;
        if (found.length == 1) address.text = found.single;
        networkError = found.isEmpty ? '未发现电脑，可手动填写电脑端显示的 IP。' : null;
      });
    } catch (_) {
      if (mounted) setState(() => networkError = '自动发现不可用，请手动填写 IP。');
    } finally {
      if (mounted) setState(() => discovering = false);
    }
  }

  Future<bool> _connectTo(
    String rawAddress,
    String pairingCode, {
    Duration? probeTimeout,
    bool switchToEditor = true,
  }) async {
    StudioConnection? candidate;
    try {
      final endpoint = StudioEndpoint.parse(rawAddress);
      candidate = StudioConnection(endpoint, pairingCode);
      final info = await candidate.json('/info', timeout: probeTimeout);
      if (info['service'] != 'sakura-mobile') throw StateError('电脑端服务不匹配');
      if (!mounted) return false;
      final changed =
          connection?.address != candidate.address ||
          connection?.code != candidate.code;
      final remoteLoras = _parseLoraList(info['loras']);
      final remoteMeta = LoraMeta.decodeMap(info['lora_meta']);
      final hasPresetField = info.containsKey('lora_presets');
      final parsedRemotePresets = LoraPreset.decodeServerList(
        info['lora_presets'],
      );
      final supportsPresets =
          info['lora_presets_supported'] == true ||
          parsedRemotePresets.isNotEmpty;
      final remoteDefault = info['default_lora'];
      final nextDefault = remoteDefault is String && remoteDefault.isNotEmpty
          ? remoteDefault
          : defaultLora;
      connection?.close();
      connection = candidate;
      candidate = null;
      address.text = endpoint.display;
      final nextProfile = endpoint.isRemote ? 'remote' : 'lan';
      if (endpoint.isRemote) {
        savedRemoteAddress = endpoint.display;
      } else {
        savedLanAddress = endpoint.display;
      }
      if (changed) {
        PaintingBinding.instance.imageCache.clearLiveImages();
        PaintingBinding.instance.imageCache.clear();
      }
      final supportsGallery = info['gallery_supported'] == true;
      final engines = _parseLoraList(info['caption_engines']);
      final supportsCaption =
          info['caption_supported'] == true || engines.isNotEmpty;
      final upEngines = _parseLoraList(info['upscale_engines']);
      final remoteSdUpModels = _parseLoraList(info['sd_upscale_models']);
      final remoteUpscaylModels = _parseLoraList(info['upscayl_models']);
      final supportsUpscale =
          info['upscale_supported'] == true || upEngines.isNotEmpty;
      setState(() {
        if (changed) {
          galleryItems.clear();
          galleryTotal = 0;
          hasMoreGallery = false;
        }
        connectionProfile = nextProfile;
        availableLoras = remoteLoras;
        loraMeta = remoteMeta;
        if (hasPresetField && supportsPresets) {
          remotePresets = parsedRemotePresets;
          hasSyncedRemotePresets = true;
        }
        serverSupportsLoraPresets = supportsPresets;
        defaultLora = nextDefault;
        serverSupportsDisplay = info['display_preview'] == true;
        serverSupportsCancel = info['cancel_supported'] == true;
        serverSupportsGallery = supportsGallery;
        serverSupportsCaption = supportsCaption;
        if (engines.isNotEmpty) {
          availableCaptionEngines = engines;
          if (!engines.contains(captionEngine)) {
            captionEngine = engines.first;
          }
        }
        serverSupportsUpscale = supportsUpscale;
        if (upEngines.isNotEmpty) {
          availableUpscaleEngines = upEngines;
          if (!upEngines.contains(upscaleEngine)) {
            upscaleEngine = upEngines.first;
          }
        }
        sdUpscaleModels = remoteSdUpModels;
        if (remoteSdUpModels.isNotEmpty &&
            (selectedSdUpscaleModel == null ||
                !remoteSdUpModels.contains(selectedSdUpscaleModel))) {
          selectedSdUpscaleModel = remoteSdUpModels.first;
        }
        upscaylModels = remoteUpscaylModels;
        if (remoteUpscaylModels.isNotEmpty &&
            (selectedUpscaylModel == null ||
                !remoteUpscaylModels.contains(selectedUpscaylModel))) {
          selectedUpscaylModel = remoteUpscaylModels.first;
        }
        error = null;
        networkError = null;
        if ((recipe == 'signature' || recipe == 'balanced') &&
            loras.length == 1) {
          loras = [loras[0].copyWith(name: nextDefault)];
        }
        if (switchToEditor) tab = 0;
      });
      if (supportsGallery) {
        unawaited(loadGallery(reset: true));
      }
      try {
        await platform.invokeMethod<void>('storePairing', {
          'address': connection!.address,
          'code': connection!.code,
          'lanAddress': savedLanAddress,
          'remoteAddress': savedRemoteAddress,
          'profile': connectionProfile,
        });
      } on MissingPluginException {
        // Desktop / test runners do not register the Android MethodChannel.
      }
      return true;
    } catch (e) {
      if (probeTimeout == null && mounted) {
        setState(() => networkError = readable(e));
      }
      return false;
    } finally {
      candidate?.close();
    }
  }

  Future<void> autoConnect({bool silent = false}) async {
    if (connecting || busy) return;
    final pairingCode = code.text.trim();
    if (pairingCode.isEmpty) {
      if (!silent && mounted) {
        setState(() => networkError = '请输入电脑上显示的配对码');
      }
      return;
    }
    setState(() {
      connecting = true;
      networkError = null;
    });
    try {
      final hasBoth =
          savedLanAddress.isNotEmpty && savedRemoteAddress.isNotEmpty;
      if (hasBoth) {
        if (await _connectTo(
          savedLanAddress,
          pairingCode,
          probeTimeout: const Duration(milliseconds: 1500),
        )) {
          return;
        }
        if (await _connectTo(savedRemoteAddress, pairingCode)) return;
        if (mounted && !silent) {
          setState(() => networkError = '局域网和远程地址均未响应，请检查电脑服务状态。');
        }
        return;
      }
      final fallbackTarget = address.text.trim().isNotEmpty
          ? address.text.trim()
          : (savedLanAddress.isNotEmpty ? savedLanAddress : savedRemoteAddress);
      if (fallbackTarget.isNotEmpty) {
        await _connectTo(fallbackTarget, pairingCode);
      }
    } finally {
      if (mounted) setState(() => connecting = false);
    }
  }

  Future<void> connect() async {
    if (connecting || busy) return;
    setState(() {
      connecting = true;
      networkError = null;
    });
    try {
      final pairingCode = code.text.trim();
      if (pairingCode.isEmpty) throw const FormatException('请输入电脑上显示的配对码');
      await _connectTo(address.text, pairingCode);
    } catch (e) {
      if (mounted) setState(() => networkError = readable(e));
    } finally {
      if (mounted) setState(() => connecting = false);
    }
  }

  Future<void> switchToAlternateEndpoint() async {
    if (connecting || busy) return;
    final currentRemote =
        connection?.isRemote ?? (connectionProfile == 'remote');
    final alt = currentRemote ? savedLanAddress : savedRemoteAddress;
    if (alt.isEmpty || code.text.trim().isEmpty) return;
    setState(() {
      connecting = true;
      networkError = null;
    });
    try {
      final ok = await _connectTo(alt, code.text.trim(), switchToEditor: false);
      if (ok && mounted) {
        toast('已切换至${connection!.mode.label}');
      }
    } finally {
      if (mounted) setState(() => connecting = false);
    }
  }

  List<String> _parseLoraList(Object? raw) {
    if (raw is! List) return const [];
    final seen = <String>{};
    final items = <String>[];
    for (final entry in raw) {
      if (entry is String && entry.isNotEmpty && seen.add(entry)) {
        items.add(entry);
      }
    }
    return items;
  }

  Future<void> refreshLoras() async {
    final server = connection;
    if (server == null || loadingLoras) return;
    setState(() => loadingLoras = true);
    try {
      final reply = await server.json('/loras');
      if (!mounted) return;
      final remoteLoras = _parseLoraList(reply['loras']);
      final remoteMeta = LoraMeta.decodeMap(reply['lora_meta']);
      final parsedRemotePresets = LoraPreset.decodeServerList(
        reply['lora_presets'],
      );
      final hasPresetField = reply.containsKey('lora_presets');
      final supportsPresets =
          reply['lora_presets_supported'] == true ||
          parsedRemotePresets.isNotEmpty;
      final remoteDefault = reply['default_lora'];
      final nextDefault = remoteDefault is String && remoteDefault.isNotEmpty
          ? remoteDefault
          : defaultLora;
      setState(() {
        availableLoras = remoteLoras;
        loraMeta = remoteMeta;
        if (hasPresetField && supportsPresets) {
          remotePresets = parsedRemotePresets;
          hasSyncedRemotePresets = true;
        }
        serverSupportsLoraPresets = supportsPresets;
        defaultLora = nextDefault;
        if ((recipe == 'signature' || recipe == 'balanced') &&
            loras.length == 1) {
          loras = [loras[0].copyWith(name: nextDefault)];
        }
      });
      final presetCount =
          (hasSyncedRemotePresets ? remotePresets : kDefaultLoraPresets).length;
      toast('已加载 ${remoteLoras.length} 个本地 LoRA · $presetCount 个预设');
    } catch (e) {
      if (mounted) toast(readable(e));
    } finally {
      if (mounted) setState(() => loadingLoras = false);
    }
  }

  void selectRecipe(String next) {
    setState(() {
      if (recipe == 'custom') {
        savedCustomLoras = List.of(loras);
      }
      recipe = next;
      activePresetId = null;
      switch (next) {
        case 'signature':
          loras = [LoraEntry(name: defaultLora, strength: 1.42)];
          useV5Prefix = true;
        case 'balanced':
          loras = [LoraEntry(name: defaultLora, strength: 1.1)];
          useV5Prefix = true;
        case 'none':
          loras = [];
          useV5Prefix = false;
        case 'custom':
          if (savedCustomLoras.isNotEmpty) {
            loras = List.of(savedCustomLoras);
          } else if (loras.isEmpty && availableLoras.isNotEmpty) {
            final fallback = availableLoras.contains(defaultLora)
                ? defaultLora
                : availableLoras.first;
            loras = [LoraEntry(name: fallback, strength: 1.0)];
          }
          useV5Prefix = loras.any((e) => e.enabled && e.name == defaultLora);
      }
    });
  }

  void updateLoraEntry(int index, LoraEntry updated) {
    setState(() {
      final previous = loras[index];
      final next = List.of(loras);
      next[index] = updated;
      loras = next;
      activePresetId = null;
      if (previous.name != updated.name) {
        recipe = 'custom';
        savedCustomLoras = List.of(next);
        useV5Prefix = next.any((e) => e.enabled && e.name == defaultLora);
      } else if (recipe == 'custom') {
        savedCustomLoras = List.of(next);
      }
    });
  }

  void addLora(String name) {
    setState(() {
      if (loras.length >= kMaxRecipeLoras ||
          loras.any((entry) => entry.name == name)) {
        return;
      }
      final suggested = loraMeta[name]?.strength ?? 1.0;
      final next = [
        ...loras,
        LoraEntry(name: name, strength: clampLoraStrength(suggested)),
      ];
      loras = next;
      recipe = 'custom';
      activePresetId = null;
      savedCustomLoras = List.of(next);
    });
  }

  void removeLoraEntry(int index) {
    setState(() {
      final next = List.of(loras)..removeAt(index);
      loras = next;
      recipe = 'custom';
      activePresetId = null;
      savedCustomLoras = List.of(next);
      if (!next.any((e) => e.enabled && e.name == defaultLora)) {
        useV5Prefix = false;
      }
    });
  }

  Future<void> _persistPresets() async {
    try {
      await platform.invokeMethod<void>('storeLoraPresets', {
        'json': LoraPreset.encodeList(localPresets),
      });
    } on MissingPluginException {
      // Desktop / test runners ignore Android persistence.
    }
  }

  Future<void> saveCurrentPreset() async {
    final active = recipe == 'none'
        ? const <LoraEntry>[]
        : loras.where((e) => e.enabled && e.strength.abs() >= 0.005).toList();
    if (active.isEmpty) {
      toast('请先添加至少一个 LoRA 再保存预设');
      return;
    }
    var currentName = '';
    for (final item in allPresets) {
      if (item.id == activePresetId) {
        currentName = item.name;
        break;
      }
    }
    var nameInput = currentName;
    final saveToPc = connection != null && serverSupportsLoraPresets;
    final picked = await showDialog<String>(
      context: context,
      builder: (context) {
        final formKey = GlobalKey<FormState>();
        return AlertDialog(
          title: const Text('保存 LoRA 预设'),
          content: Form(
            key: formKey,
            child: TextFormField(
              initialValue: currentName,
              autofocus: true,
              maxLength: 48,
              decoration: InputDecoration(
                labelText: saveToPc ? '保存到电脑共享预设（同名覆盖）' : '保存到本机预设（同名覆盖）',
                hintText: '例如：15_清透日系 / 夜景光影',
              ),
              onChanged: (v) => nameInput = v,
              validator: (v) =>
                  v == null || v.trim().isEmpty ? '请输入预设名称' : null,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () {
                if (formKey.currentState!.validate()) {
                  Navigator.pop(context, nameInput.trim());
                }
              },
              child: const Text('保存'),
            ),
          ],
        );
      },
    );
    if (picked == null || !mounted) return;
    if (saveToPc) {
      final server = connection!;
      setState(() => savingPreset = true);
      try {
        final reply = await server.json(
          '/lora_presets',
          data: {
            'name': picked,
            'loras': active.map((e) => e.toJson()).toList(),
          },
        );
        if (!mounted) return;
        final updated = LoraPreset.decodeServerList(reply['presets']);
        setState(() {
          remotePresets = updated;
          hasSyncedRemotePresets = true;
          activePresetId = 'pc:$picked';
        });
        toast('已保存预设「$picked」并同步到电脑');
      } catch (e) {
        if (mounted) toast(readable(e));
      } finally {
        if (mounted) setState(() => savingPreset = false);
      }
      return;
    }
    final id = 'p_${DateTime.now().millisecondsSinceEpoch}';
    final preset = LoraPreset(
      id: id,
      name: picked,
      loras: List.of(active),
      useV5Prefix: useV5Prefix,
    );
    setState(() {
      localPresets = [
        preset,
        ...localPresets.where((p) => p.name != picked),
      ].take(16).toList();
      activePresetId = id;
    });
    await _persistPresets();
    if (mounted) toast('已保存本机预设「$picked」');
  }

  void applySavedPreset(LoraPreset preset) {
    setState(() {
      activePresetId = preset.id;
      if (preset.loras.isEmpty) {
        recipe = 'none';
        loras = [];
        useV5Prefix = false;
      } else {
        recipe = 'custom';
        loras = List.of(preset.loras);
        savedCustomLoras = List.of(preset.loras);
        useV5Prefix = preset.useV5Prefix;
      }
    });
  }

  Future<void> deleteSavedPreset(LoraPreset preset) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除 LoRA 预设'),
        content: Text(
          preset.isRemote
              ? '确定要删除电脑共享预设「${preset.name}」吗？'
              : '确定要删除本机预设「${preset.name}」吗？',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    if (preset.isRemote) {
      if (connection == null || !serverSupportsLoraPresets) {
        toast('请先连接电脑（并重启手机桥接服务）后再删除电脑预设');
        return;
      }
      final server = connection!;
      setState(() => savingPreset = true);
      try {
        final reply = await server.json(
          '/lora_presets/delete',
          data: {'name': preset.name},
        );
        if (!mounted) return;
        final updated = LoraPreset.decodeServerList(reply['presets']);
        setState(() {
          remotePresets = updated;
          hasSyncedRemotePresets = true;
          if (activePresetId == preset.id) activePresetId = null;
        });
        toast('已删除预设「${preset.name}」');
      } catch (e) {
        if (mounted) toast(readable(e));
      } finally {
        if (mounted) setState(() => savingPreset = false);
      }
      return;
    }
    setState(() {
      localPresets = localPresets.where((p) => p.id != preset.id).toList();
      if (activePresetId == preset.id) activePresetId = null;
    });
    await _persistPresets();
    if (mounted) toast('已删除本机预设「${preset.name}」');
  }

  void insertTrigger(String trigger) {
    final clean = trigger.trim();
    if (clean.isEmpty) return;
    final current = prompt.text.trim();
    final tokens = current
        .split(',')
        .map((e) => e.trim().toLowerCase())
        .toSet();
    if (tokens.contains(clean.toLowerCase())) {
      toast('提示词中已包含：$clean');
      return;
    }
    final nextText = current.isEmpty ? clean : '$current, $clean';
    prompt.text = nextText;
    prompt.selection = TextSelection.collapsed(offset: nextText.length);
    toast('已添加触发词：$clean');
  }

  Future<void> loadGallery({bool reset = false}) async {
    final server = connection;
    if (server == null || !serverSupportsGallery || loadingGallery) return;
    setState(() => loadingGallery = true);
    final offset = reset ? 0 : galleryItems.length;
    try {
      final reply = await server.json('/gallery?offset=$offset&limit=24');
      if (!mounted) return;
      final rawItems = reply['items'];
      final parsed = rawItems is List
          ? rawItems
                .whereType<Map<String, dynamic>>()
                .map(GalleryItem.fromServer)
                .toList()
          : const <GalleryItem>[];
      setState(() {
        if (reset) {
          galleryItems = parsed;
        } else {
          final existing = galleryItems.map((e) => e.id).toSet();
          galleryItems = [
            ...galleryItems,
            ...parsed.where((e) => !existing.contains(e.id)),
          ];
        }
        galleryTotal = reply['total'] is int
            ? reply['total'] as int
            : galleryItems.length;
        hasMoreGallery = reply['has_more'] == true;
      });
    } catch (_) {
      // Keep existing gallery items silently on transient error.
    } finally {
      if (mounted) setState(() => loadingGallery = false);
    }
  }

  String readable(Object e) {
    if (e is SocketException || e is TimeoutException)
      return '电脑未响应。请检查 Wi-Fi 和电脑端服务。';
    if (e is PlatformException) return e.message ?? '手机操作失败';
    if (e is StateError) return e.message;
    if (e is FormatException) return e.message;
    return '操作失败，请重试。';
  }

  Future<void> generate() async {
    final server = connection;
    if (server == null || busy || !form.currentState!.validate()) return;
    FocusScope.of(context).unfocus();
    final w = int.tryParse(width.text), h = int.tryParse(height.text);
    final chosenSeed = int.tryParse(seed.text.trim());
    if (w == null ||
        h == null ||
        w < 384 ||
        h < 384 ||
        w > 1536 ||
        h > 1536 ||
        w % 64 != 0 ||
        h % 64 != 0 ||
        w * h > 1638400) {
      setState(() => error = '宽高须为 384～1536 之间的 64 倍数，总像素不超过 164 万。');
      return;
    }
    if (pro &&
        seed.text.trim().isNotEmpty &&
        (chosenSeed == null || chosenSeed < 0 || chosenSeed > 2147483647)) {
      setState(() => error = '种子须为 0～2147483647 的整数，留空可随机出图。');
      return;
    }
    setState(() {
      submitting = true;
      error = null;
    });
    final activeLoras = recipe == 'none'
        ? const <LoraEntry>[]
        : loras.where((e) => e.enabled && e.strength.abs() >= 0.005).toList();
    if (availableLoras.isNotEmpty) {
      for (final item in activeLoras) {
        if (!availableLoras.contains(item.name)) {
          setState(() {
            submitting = false;
            error = '电脑端未找到 LoRA：${formatLoraDisplayName(item.name)}，请更换或移除。';
          });
          return;
        }
      }
    }
    final effectiveRecipe = activeLoras.isEmpty
        ? 'none'
        : (recipe == 'signature' || recipe == 'balanced' ? recipe : 'custom');
    try {
      final answer = await server.json(
        '/jobs',
        data: {
          'workflow': workflow,
          'recipe': effectiveRecipe,
          'loras': activeLoras.map((e) => e.toJson()).toList(),
          'use_v5_prefix': useV5Prefix,
          'strength': activeLoras.length == 1
              ? activeLoras.first.strength
              : 0.0,
          'prompt': prompt.text,
          'negative': negative.text,
          'width': w,
          'height': h,
          if (pro) ...{
            'cfg': cfg,
            'steps': steps.round(),
            'sampler': sampler,
            if (chosenSeed != null) 'seed': chosenSeed,
          },
        },
      );
      if (!mounted) return;
      final newJob = answer['job'] as String;
      final newSeed = answer['seed'] as int;
      _pendingJobMeta = GalleryItem(
        id: newJob,
        previewPath: '/jobs/$newJob/preview',
        displayPath: serverSupportsDisplay
            ? '/jobs/$newJob/display'
            : '/jobs/$newJob/image',
        imagePath: '/jobs/$newJob/image',
        filename: '$newJob.png',
        seed: newSeed,
        prompt: prompt.text.trim(),
        negative: negative.text,
        width: w,
        height: h,
        steps: pro ? steps.round() : 12,
        cfg: pro ? cfg : 1.0,
        sampler: pro ? sampler : 'er_sde',
        useV5Prefix: useV5Prefix,
        loras: List.of(activeLoras),
      );
      setState(() {
        job = newJob;
        jobKind = 'generate';
        jobSeed = newSeed;
        phase = 'queued';
        jobStep = null;
        jobTotalSteps = null;
        jobStage = 'queued';
        syncMisses = pollFailures = 0;
      });
      schedule(Duration.zero);
    } catch (e) {
      if (mounted) setState(() => error = readable(e));
    } finally {
      if (mounted) setState(() => submitting = false);
    }
  }

  Future<void> pickCaptionImage() async {
    try {
      final picked = await platform.invokeMethod<Map<dynamic, dynamic>>(
        'pickImage',
      );
      if (!mounted || picked == null) return;
      final path = picked['path'] as String?;
      if (path == null || path.isEmpty) return;
      final w = picked['width'] as int?;
      final h = picked['height'] as int?;
      final matched = (w != null && h != null && w > 0 && h > 0)
          ? matchCaptionResolution(w, h)
          : null;
      PaintingBinding.instance.imageCache.clearLiveImages();
      setState(() {
        captionImagePath = path;
        captionImageWidth = w;
        captionImageHeight = h;
        captionRecWidth = matched?.$1;
        captionRecHeight = matched?.$2;
        error = null;
      });
    } on MissingPluginException {
      if (mounted) toast('当前平台不支持系统相册选图');
    } catch (e) {
      if (mounted) toast(readable(e));
    }
  }

  Future<void> startCaption() async {
    final server = connection;
    final imgPath = captionImagePath;
    if (server == null || busy) return;
    if (imgPath == null) {
      setState(() => error = '请先选择一张需要反推的参考图片');
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      submitting = true;
      error = null;
    });
    try {
      final bytes = await File(imgPath).readAsBytes();
      final answer = await server.json(
        '/caption',
        data: {
          'image_base64': base64Encode(bytes),
          'engine': captionEngine,
          'caption_type': captionType,
          'threshold': wd14Threshold,
          if (captionImageWidth != null) 'original_width': captionImageWidth,
          if (captionImageHeight != null) 'original_height': captionImageHeight,
        },
        timeout: const Duration(seconds: 45),
      );
      if (!mounted) return;
      setState(() {
        job = answer['job'] as String;
        jobKind = 'caption';
        phase = 'queued';
        jobStep = null;
        jobTotalSteps = null;
        jobStage = 'captioning';
        captionRecWidth = answer['recommended_width'] as int?;
        captionRecHeight = answer['recommended_height'] as int?;
        syncMisses = pollFailures = 0;
      });
      schedule(Duration.zero);
    } catch (e) {
      if (mounted) setState(() => error = readable(e));
    } finally {
      if (mounted) setState(() => submitting = false);
    }
  }

  void handoverToPro() {
    final pos = captionPositive.text.trim();
    if (pos.isEmpty) {
      toast('请先执行图片反推或输入正向提示词');
      return;
    }
    var targetW = captionRecWidth;
    var targetH = captionRecHeight;
    if ((targetW == null || targetH == null) &&
        captionImageWidth != null &&
        captionImageHeight != null) {
      final matched = matchCaptionResolution(
        captionImageWidth!,
        captionImageHeight!,
      );
      targetW = matched.$1;
      targetH = matched.$2;
    }
    HapticFeedback.mediumImpact();
    setState(() {
      prompt.text = pos;
      negative.text = captionNegative.text.trim();
      captionRecWidth = targetW;
      captionRecHeight = targetH;
      if (syncCaptionSize && targetW != null && targetH != null) {
        width.text = targetW.toString();
        height.text = targetH.toString();
      }
      workflow = 'studio';
      error = null;
    });
    toast(
      syncCaptionSize && targetW != null && targetH != null
          ? '已将提示词与分辨率 $targetW×$targetH 转交至专业工作流'
          : '已将正/反向提示词转交至专业工作流',
    );
  }

  void sendToUpscale(GalleryItem item) {
    setState(() {
      upscaleGalleryItem = item;
      upscaleLocalPath = null;
      upscaleLocalWidth = null;
      upscaleLocalHeight = null;
      workflow = 'upscale';
      tab = 0;
      error = null;
    });
    toast('已将素材送入超分工作流');
  }

  Future<void> pickUpscaleLocalImage() async {
    try {
      final picked = await platform.invokeMethod<Map<dynamic, dynamic>>(
        'pickImage',
      );
      if (!mounted || picked == null) return;
      final path = picked['path'] as String?;
      if (path == null || path.isEmpty) return;
      PaintingBinding.instance.imageCache.clearLiveImages();
      setState(() {
        upscaleGalleryItem = null;
        upscaleLocalPath = path;
        upscaleLocalWidth = picked['width'] as int?;
        upscaleLocalHeight = picked['height'] as int?;
        error = null;
      });
    } on MissingPluginException {
      if (mounted) toast('当前平台不支持系统相册选图');
    } catch (e) {
      if (mounted) toast(readable(e));
    }
  }

  Future<void> openUpscaleGalleryPicker() async {
    if (connection == null) return;
    if (galleryItems.isEmpty && serverSupportsGallery && !loadingGallery) {
      await loadGallery(reset: true);
    }
    if (!mounted) return;
    final picked = await showModalBottomSheet<GalleryItem>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: FractionallySizedBox(
          heightFactor: .84,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text(
                  '从简易 / 专业作品库选择素材',
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 12),
                Expanded(
                  child: galleryItems.isEmpty
                      ? const Center(child: Text('暂无作品素材，先在简易或专业工作流生成图片吧'))
                      : GridView.builder(
                          gridDelegate:
                              const SliverGridDelegateWithMaxCrossAxisExtent(
                                maxCrossAxisExtent: 180,
                                childAspectRatio: 0.78,
                                crossAxisSpacing: 10,
                                mainAxisSpacing: 10,
                              ),
                          itemCount: galleryItems.length,
                          itemBuilder: (context, index) {
                            final item = galleryItems[index];
                            final selected = upscaleGalleryItem?.id == item.id;
                            return Material(
                              color: Theme.of(
                                context,
                              ).colorScheme.surfaceContainerLow,
                              clipBehavior: Clip.antiAlias,
                              borderRadius: BorderRadius.circular(14),
                              child: InkWell(
                                onTap: () => Navigator.pop(context, item),
                                child: Stack(
                                  fit: StackFit.expand,
                                  children: [
                                    previewPath(item.previewPath, 240),
                                    if (item.width != null &&
                                        item.height != null)
                                      Positioned(
                                        left: 6,
                                        bottom: 6,
                                        child: Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 6,
                                            vertical: 2,
                                          ),
                                          decoration: BoxDecoration(
                                            color: Colors.black.withValues(
                                              alpha: 0.6,
                                            ),
                                            borderRadius: BorderRadius.circular(
                                              6,
                                            ),
                                          ),
                                          child: Text(
                                            '${item.width}×${item.height}',
                                            style: const TextStyle(
                                              color: Colors.white,
                                              fontSize: 11,
                                            ),
                                          ),
                                        ),
                                      ),
                                    if (selected)
                                      Positioned(
                                        right: 6,
                                        top: 6,
                                        child: CircleAvatar(
                                          radius: 12,
                                          backgroundColor: Theme.of(
                                            context,
                                          ).colorScheme.primary,
                                          child: const Icon(
                                            Icons.check,
                                            size: 14,
                                            color: Colors.white,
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
              ],
            ),
          ),
        ),
      ),
    );
    if (picked != null && mounted) {
      setState(() {
        upscaleGalleryItem = picked;
        upscaleLocalPath = null;
        upscaleLocalWidth = null;
        upscaleLocalHeight = null;
        error = null;
      });
    }
  }

  Future<void> startUpscale() async {
    final server = connection;
    final selectedGallery = upscaleGalleryItem;
    final localImg = upscaleLocalPath;
    if (server == null || busy) return;
    if (selectedGallery == null && localImg == null) {
      setState(() => error = '请先从作品库挑选或相册选择一张待超分图片');
      return;
    }
    final isSd = upscaleEngine == 'upscale_sd';
    final srcW = selectedGallery?.width ?? upscaleLocalWidth;
    final srcH = selectedGallery?.height ?? upscaleLocalHeight;
    final factor = isSd
        ? upscaleSdScale
        : (upscaylDouble ? upscaylScale * upscaylScale : upscaylScale)
              .toDouble();
    final maxDim = isSd ? 4096 : 6144;
    if (srcW != null && srcH != null) {
      final tw = (srcW * factor).round();
      final th = (srcH * factor).round();
      if (tw > maxDim || th > maxDim) {
        setState(() => error = '目标分辨率 $tw×$th 超出上限 ${maxDim}px，请降低倍率。');
        return;
      }
    }
    FocusScope.of(context).unfocus();
    setState(() {
      submitting = true;
      error = null;
    });
    try {
      String? b64Payload;
      String? galleryId;
      if (selectedGallery != null) {
        if (selectedGallery.id.toLowerCase().endsWith('.png')) {
          galleryId = selectedGallery.id;
        } else {
          final temp = await Directory.systemTemp.createTemp('sakura-up-');
          try {
            final file = File('${temp.path}/src.png');
            await server.downloadPath(selectedGallery.imagePath, file);
            b64Payload = base64Encode(await file.readAsBytes());
          } finally {
            await temp.delete(recursive: true);
          }
        }
      } else if (localImg != null) {
        b64Payload = base64Encode(await File(localImg).readAsBytes());
      }

      final activeEditorLoras = recipe == 'none'
          ? const <LoraEntry>[]
          : loras.where((e) => e.enabled && e.strength.abs() >= 0.005).toList();
      final body = <String, Object?>{
        'engine': upscaleEngine,
        if (galleryId != null) 'gallery_id': galleryId,
        if (b64Payload != null) 'image_base64': b64Payload,
      };
      if (isSd) {
        body.addAll({
          'scale': upscaleSdScale,
          'denoise': upscaleDenoise,
          'steps': upscaleSteps.round(),
          'cfg': upscaleCfg,
          'sampler': sampler,
          'tile_size': upscaleTileSize,
          if (selectedSdUpscaleModel != null)
            'upscale_model': selectedSdUpscaleModel,
          if (galleryId != null && upscaleUseAssetRecipe)
            'use_asset_recipe': true
          else ...{
            'use_asset_recipe': false,
            'prompt': prompt.text,
            'negative': negative.text,
            'loras': activeEditorLoras.map((e) => e.toJson()).toList(),
            'use_v5_prefix': useV5Prefix,
          },
        });
      } else {
        body.addAll({
          if (selectedUpscaylModel != null) 'model': selectedUpscaylModel,
          'scale': upscaylScale,
          'double_upscale': upscaylDouble,
        });
      }

      final answer = await server.json(
        '/upscale',
        data: body,
        timeout: const Duration(seconds: 45),
      );
      if (!mounted) return;
      final newJob = answer['job'] as String;
      final newSeed = answer['seed'] is int ? answer['seed'] as int : 0;
      final targetW = answer['target_width'] is int
          ? answer['target_width'] as int
          : null;
      final targetH = answer['target_height'] is int
          ? answer['target_height'] as int
          : null;
      final inheritedPrompt = (galleryId != null && upscaleUseAssetRecipe)
          ? selectedGallery?.prompt
          : prompt.text.trim();
      final inheritedLoras = (galleryId != null && upscaleUseAssetRecipe)
          ? (selectedGallery?.loras ?? const <LoraEntry>[])
          : List.of(activeEditorLoras);
      _pendingJobMeta = GalleryItem(
        id: newJob,
        previewPath: '/jobs/$newJob/preview',
        displayPath: serverSupportsDisplay
            ? '/jobs/$newJob/display'
            : '/jobs/$newJob/image',
        imagePath: '/jobs/$newJob/image',
        filename: '$newJob.png',
        seed: newSeed > 0 ? newSeed : null,
        prompt: inheritedPrompt,
        negative: negative.text,
        width: targetW,
        height: targetH,
        steps: isSd ? upscaleSteps.round() : null,
        cfg: isSd ? upscaleCfg : null,
        sampler: isSd
            ? sampler
            : formatUpscaylModelName(selectedUpscaylModel ?? ''),
        useV5Prefix: (galleryId != null && upscaleUseAssetRecipe)
            ? (selectedGallery?.useV5Prefix ?? false)
            : useV5Prefix,
        loras: isSd ? inheritedLoras : const <LoraEntry>[],
      );
      setState(() {
        job = newJob;
        jobKind = 'generate';
        jobSeed = newSeed;
        phase = 'queued';
        jobStep = null;
        jobTotalSteps = null;
        jobStage = 'upscaling';
        syncMisses = pollFailures = 0;
      });
      schedule(Duration.zero);
    } catch (e) {
      if (mounted) setState(() => error = readable(e));
    } finally {
      if (mounted) setState(() => submitting = false);
    }
  }

  Future<void> cancelJob() async {
    final active = job;
    final server = connection;
    if (active == null || server == null || cancelling) return;
    HapticFeedback.lightImpact();
    setState(() => cancelling = true);
    try {
      final result = await server.json('/jobs/$active/cancel', data: const {});
      if (result['cancelled'] != true) {
        throw StateError('电脑未确认取消，任务仍可继续查看');
      }
      if (!mounted || job != active) return;
      timer?.cancel();
      setState(() {
        job = null;
        jobStep = null;
        jobTotalSteps = null;
        jobStage = null;
        error = null;
      });
      toast('已取消生成');
    } catch (e) {
      if (mounted) toast(readable(e));
    } finally {
      if (mounted) setState(() => cancelling = false);
    }
  }

  void schedule(Duration delay) {
    timer?.cancel();
    if (foreground && job != null) timer = Timer(delay, poll);
  }

  Future<void> poll() async {
    final active = job;
    if (active == null || polling || !foreground) return;
    polling = true;
    try {
      final answer = await connection!.json('/jobs/$active');
      if (!mounted || job != active) return;
      final stepNum = answer['step'];
      final totalNum = answer['total_steps'];
      final stageVal = answer['stage'];
      setState(() {
        pollFailures = 0;
        phase = answer['state'] as String;
        if (stepNum is int && totalNum is int && totalNum > 0) {
          jobStep = stepNum;
          jobTotalSteps = totalNum;
        }
        if (stageVal is String && stageVal.isNotEmpty) {
          jobStage = stageVal;
        }
        if (phase == 'syncing') {
          syncMisses++;
          if (syncMisses >= 8) {
            job = null;
            jobStep = null;
            jobTotalSteps = null;
            jobStage = null;
            error = '电脑队列中已找不到该任务。';
          }
        } else {
          syncMisses = 0;
        }
        if (phase == 'ready') {
          if (answer['kind'] == 'caption' || jobKind == 'caption') {
            final pos = (answer['positive'] as String? ?? '').trim();
            final neg = (answer['negative'] as String? ?? '').trim();
            final recW = answer['recommended_width'];
            final recH = answer['recommended_height'];
            captionPositive.text = pos;
            captionNegative.text = neg;
            if (recW is int && recH is int) {
              captionRecWidth = recW;
              captionRecHeight = recH;
            } else if ((captionRecWidth == null || captionRecHeight == null) &&
                captionImageWidth != null &&
                captionImageHeight != null) {
              final matched = matchCaptionResolution(
                captionImageWidth!,
                captionImageHeight!,
              );
              captionRecWidth = matched.$1;
              captionRecHeight = matched.$2;
            }
            if (syncCaptionSize &&
                captionRecWidth != null &&
                captionRecHeight != null) {
              width.text = captionRecWidth.toString();
              height.text = captionRecHeight.toString();
            }
            job = null;
            jobKind = 'generate';
            jobStep = null;
            jobTotalSteps = null;
            jobStage = null;
            error = null;
            HapticFeedback.lightImpact();
            toast('反推完成，可编辑后一键转交专业工作流');
          } else {
            final created =
                _pendingJobMeta ??
                GalleryItem(
                  id: active,
                  previewPath: '/jobs/$active/preview',
                  displayPath: serverSupportsDisplay
                      ? '/jobs/$active/display'
                      : '/jobs/$active/image',
                  imagePath: '/jobs/$active/image',
                  filename: '$active.png',
                  seed: jobSeed,
                );
            _pendingJobMeta = null;
            galleryItems = [
              created,
              ...galleryItems.where((e) => e.id != created.id),
            ];
            job = null;
            jobStep = null;
            jobTotalSteps = null;
            jobStage = null;
            error = null;
            if (tab == 0) tab = 1;
            if (serverSupportsGallery) {
              unawaited(loadGallery(reset: true));
            }
          }
        } else if (phase == 'failed') {
          _pendingJobMeta = null;
          job = null;
          jobKind = 'generate';
          jobStep = null;
          jobTotalSteps = null;
          jobStage = null;
          error = answer['error'] as String?;
        }
      });
    } catch (e) {
      if (!mounted || job != active) return;
      setState(() {
        pollFailures++;
        phase = 'retrying';
        if (pollFailures >= 12) {
          error = '暂时无法读取任务。恢复联网后可点「继续跟踪」。';
        }
      });
    } finally {
      polling = false;
      if (mounted && pollFailures < 12) {
        final baseMs = (connection?.isRemote ?? false) ? 1500 : 900;
        schedule(Duration(milliseconds: pollFailures == 0 ? baseMs : 3000));
      }
    }
  }

  @override
  void didHaveMemoryPressure() {
    PaintingBinding.instance.imageCache.clearLiveImages();
    PaintingBinding.instance.imageCache.clear();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    foreground = state == AppLifecycleState.resumed;
    if (foreground && pollFailures < 12) {
      schedule(Duration.zero);
    } else {
      timer?.cancel();
      if (state == AppLifecycleState.paused ||
          state == AppLifecycleState.hidden) {
        PaintingBinding.instance.imageCache.clearLiveImages();
        PaintingBinding.instance.imageCache.clear();
      }
    }
  }

  Future<void> saveItem(GalleryItem item) async {
    if (saving) return;
    setState(() => saving = true);
    Directory? temp;
    try {
      temp = await Directory.systemTemp.createTemp('sakura-');
      final file = File('${temp.path}/original.png');
      await connection!.downloadPath(item.imagePath, file);
      await platform.invokeMethod<void>('saveImage', {
        'path': file.path,
        'name': 'Sakura-${DateTime.now().millisecondsSinceEpoch}.png',
      });
      if (mounted) toast('已保存到相册的 Sakura 文件夹');
    } catch (e) {
      if (mounted) toast(readable(e));
    } finally {
      if (temp != null) await temp.delete(recursive: true);
      if (mounted) setState(() => saving = false);
    }
  }

  void applyGalleryItem(GalleryItem item) {
    setState(() {
      if (item.prompt != null && item.prompt!.isNotEmpty) {
        prompt.text = item.prompt!;
      }
      if (item.negative != null) {
        negative.text = item.negative!;
      }
      if (item.width != null && item.height != null) {
        width.text = item.width.toString();
        height.text = item.height.toString();
      }
      if (item.seed != null) {
        seed.text = item.seed.toString();
      }
      if (item.steps != null) {
        steps = item.steps!.toDouble().clamp(4, 32);
      }
      if (item.cfg != null) {
        cfg = item.cfg!.clamp(1, 5);
      }
      if (item.sampler != null &&
          const ['er_sde', 'euler', 'dpmpp_2m'].contains(item.sampler)) {
        sampler = item.sampler!;
      }
      workflow = 'studio';
      activePresetId = null;
      if (item.loras.isEmpty) {
        recipe = 'none';
        loras = [];
        useV5Prefix = false;
      } else {
        recipe = 'custom';
        loras = List.of(item.loras);
        savedCustomLoras = List.of(item.loras);
        useV5Prefix = item.useV5Prefix;
      }
      tab = 0;
    });
    toast('已复用该图参数与 LoRA 配方');
  }

  void toast(String message) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        duration: const Duration(milliseconds: 1600),
        margin: EdgeInsets.fromLTRB(16, 0, 16, tab == 0 ? 78 : 16),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        content: Text(message, maxLines: 2, overflow: TextOverflow.ellipsis),
      ),
    );

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    timer?.cancel();
    connection?.close();
    for (final c in [
      prompt,
      negative,
      width,
      height,
      seed,
      captionPositive,
      captionNegative,
      address,
      code,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  String get status {
    if (phase == 'retrying') return '连接中断，等待恢复';
    if (phase == 'syncing') return '正在同步结果';
    if (jobStep != null && jobTotalSteps != null && jobTotalSteps! > 0) {
      final pct = ((jobStep! / jobTotalSteps!) * 100).round().clamp(0, 100);
      return '正在生成 · $jobStep/$jobTotalSteps 步 ($pct%)';
    }
    if (phase == 'running') {
      return switch (jobStage) {
        'captioning' => '正在反推图片提示词',
        'upscaling' => '正在执行高清超分',
        'loading' => '正在加载模型与 LoRA',
        'encoding' => '正在编码提示词',
        'decoding' => '正在解码图像',
        'saving' => '正在保存成图',
        'finalizing' => '正在收尾处理',
        _ => '电脑正在生成',
      };
    }
    return switch (jobStage) {
      'captioning' => '等待反推队列',
      'upscaling' => '等待超分队列',
      _ => '等待电脑队列',
    };
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Sakura Studio',
          style: TextStyle(fontWeight: FontWeight.w700),
        ),
        actions: [
          IconButton(
            tooltip: '外观',
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => ThemePage(
                  appearance: appearance,
                  onChanged: (value) {
                    appearance.value = value;
                    unawaited(
                      platform
                          .invokeMethod<void>('storeAppearance', value.encode())
                          .catchError(
                            (_) {},
                            test: (e) => e is MissingPluginException,
                          ),
                    );
                  },
                ),
              ),
            ),
            icon: const Icon(Icons.palette_outlined),
          ),
          TextButton.icon(
            onPressed: () => setState(() => tab = 2),
            icon: Icon(switch (connection?.mode) {
              ConnectionMode.lan => Icons.wifi,
              ConnectionMode.tailnet => Icons.hub_outlined,
              ConnectionMode.https => Icons.lock_outline,
              null => Icons.link_off,
            }),
            label: Text(connection?.mode.label ?? '连接电脑'),
          ),
        ],
      ),
      body: Column(
        children: [
          if (busy)
            RepaintBoundary(
              child: Column(
                children: [
                  if (jobStep != null &&
                      jobTotalSteps != null &&
                      jobTotalSteps! > 0)
                    TweenAnimationBuilder<double>(
                      tween: Tween<double>(
                        end: (jobStep! / jobTotalSteps!).clamp(0.0, 1.0),
                      ),
                      duration: MediaQuery.disableAnimationsOf(context)
                          ? Duration.zero
                          : const Duration(milliseconds: 240),
                      curve: Curves.easeOutCubic,
                      builder: (_, value, _) =>
                          LinearProgressIndicator(value: value),
                    )
                  else
                    const LinearProgressIndicator(),
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 18,
                      vertical: 8,
                    ),
                    child: Row(
                      children: [
                        Expanded(child: Text(submitting ? '正在提交' : status)),
                        if (job != null &&
                            serverSupportsCancel &&
                            pollFailures < 12)
                          TextButton(
                            onPressed: cancelling ? null : cancelJob,
                            child: Text(cancelling ? '取消中' : '取消'),
                          ),
                        if (pollFailures >= 12) ...[
                          TextButton(
                            onPressed: () {
                              setState(() {
                                pollFailures = 0;
                                error = null;
                              });
                              schedule(Duration.zero);
                            },
                            child: const Text('继续跟踪'),
                          ),
                          TextButton(
                            onPressed: () => setState(() {
                              job = null;
                              jobStep = null;
                              jobTotalSteps = null;
                              jobStage = null;
                              error = null;
                            }),
                            child: const Text('停止跟踪'),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
          Expanded(
            child: AnimatedSwitcher(
              duration: MediaQuery.disableAnimationsOf(context)
                  ? Duration.zero
                  : const Duration(milliseconds: 190),
              switchInCurve: Curves.easeOutCubic,
              switchOutCurve: Curves.easeInCubic,
              transitionBuilder: (child, animation) => FadeTransition(
                opacity: animation,
                child: SlideTransition(
                  position: Tween<Offset>(
                    begin: const Offset(0, 0.015),
                    end: Offset.zero,
                  ).animate(animation),
                  child: child,
                ),
              ),
              child: KeyedSubtree(
                key: ValueKey(tab),
                child: switch (tab) {
                  1 => gallery(),
                  2 => pairing(),
                  _ => editor(),
                },
              ),
            ),
          ),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: tab,
        onDestinationSelected: (i) => setState(() => tab = i),
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.auto_awesome_outlined),
            label: '创作',
          ),
          NavigationDestination(
            icon: Icon(Icons.photo_library_outlined),
            label: '成图',
          ),
          NavigationDestination(
            icon: Icon(Icons.computer_outlined),
            label: '连接',
          ),
        ],
      ),
    );
  }

  Widget _workflowSelector() {
    final colors = Theme.of(context).colorScheme;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    const items = [
      ('quick', '简易', Icons.bolt_outlined),
      ('studio', '专业', Icons.tune),
      ('caption', '反推', Icons.image_search_outlined),
      ('upscale', '超分', Icons.hd_outlined),
    ];
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Row(
        children: [
          for (var i = 0; i < items.length; i++) ...[
            if (i > 0) const SizedBox(width: 4),
            Expanded(
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: () {
                    final key = items[i].$1;
                    if (workflow == key) return;
                    HapticFeedback.selectionClick();
                    setState(() {
                      workflow = key;
                      error = null;
                    });
                  },
                  child: AnimatedContainer(
                    duration: reduceMotion
                        ? Duration.zero
                        : const Duration(milliseconds: 180),
                    curve: Curves.easeOutCubic,
                    padding: const EdgeInsets.symmetric(
                      vertical: 8,
                      horizontal: 4,
                    ),
                    decoration: BoxDecoration(
                      color: workflow == items[i].$1
                          ? colors.secondaryContainer
                          : Colors.transparent,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          items[i].$3,
                          size: 18,
                          color: workflow == items[i].$1
                              ? colors.onSecondaryContainer
                              : colors.onSurfaceVariant,
                        ),
                        const SizedBox(height: 3),
                        Text(
                          items[i].$2,
                          maxLines: 1,
                          softWrap: false,
                          overflow: TextOverflow.fade,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: workflow == items[i].$1
                                ? FontWeight.w600
                                : FontWeight.w500,
                            color: workflow == items[i].$1
                                ? colors.onSecondaryContainer
                                : colors.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget section(String title, Widget child) => Container(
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

  Widget editor() => Column(
    children: [
      Expanded(
        child: Form(
          key: form,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
            children: [
              Text(
                isCaptionWorkflow
                    ? '从图片反推提示词'
                    : (isUpscaleWorkflow ? '高清超分与二采' : '从提示词到成图'),
                style: Theme.of(context).textTheme.headlineSmall,
              ),
              const SizedBox(height: 14),
              section('工作流', _workflowSelector()),
              if (isCaptionWorkflow)
                ...captionWorkflowSections()
              else if (isUpscaleWorkflow)
                UpscaleWorkflowPanel<GalleryItem>(
                  connected: connection != null,
                  busy: busy,
                  serverSupportsUpscale: serverSupportsUpscale,
                  availableEngines: availableUpscaleEngines,
                  engine: upscaleEngine,
                  sdModels: sdUpscaleModels,
                  upscaylModels: upscaylModels,
                  selectedSdModel: selectedSdUpscaleModel,
                  selectedUpscaylModel: selectedUpscaylModel,
                  sdScale: upscaleSdScale,
                  upscaylScale: upscaylScale,
                  upscaylDouble: upscaylDouble,
                  denoise: upscaleDenoise,
                  steps: upscaleSteps,
                  cfg: upscaleCfg,
                  tileSize: upscaleTileSize,
                  useAssetRecipe: upscaleUseAssetRecipe,
                  galleryItems: galleryItems,
                  selectedGalleryItem: upscaleGalleryItem,
                  localPath: upscaleLocalPath,
                  sourceWidth: upscaleGalleryItem?.width ?? upscaleLocalWidth,
                  sourceHeight:
                      upscaleGalleryItem?.height ?? upscaleLocalHeight,
                  itemId: (item) => item.id,
                  itemPreviewPath: (item) => item.previewPath,
                  itemDisplayPath: (item) => item.displayPath,
                  itemLoraSummary: (item) => item.loras.isEmpty
                      ? '底模直出'
                      : item.loras
                            .map((e) => formatLoraDisplayName(e.name))
                            .join(' + '),
                  itemPrompt: (item) => item.prompt,
                  editorLoraCount: recipe == 'none'
                      ? 0
                      : loras
                            .where(
                              (e) => e.enabled && e.strength.abs() >= 0.005,
                            )
                            .length,
                  previewBuilder: previewPath,
                  onSelectEngine: (next) =>
                      setState(() => upscaleEngine = next),
                  onSelectSdModel: (v) =>
                      setState(() => selectedSdUpscaleModel = v),
                  onSelectUpscaylModel: (v) =>
                      setState(() => selectedUpscaylModel = v),
                  onSelectSdScale: (v) => setState(() => upscaleSdScale = v),
                  onSelectUpscaylScale: (v) => setState(() => upscaylScale = v),
                  onToggleDouble: (v) => setState(() => upscaylDouble = v),
                  onChangeDenoise: (v) => setState(() => upscaleDenoise = v),
                  onChangeSteps: (v) => setState(() => upscaleSteps = v),
                  onChangeCfg: (v) => setState(() => upscaleCfg = v),
                  onSelectTileSize: (v) => setState(() => upscaleTileSize = v),
                  onToggleUseAssetRecipe: (v) =>
                      setState(() => upscaleUseAssetRecipe = v),
                  onSelectGalleryItem: (item) => setState(() {
                    upscaleGalleryItem = item;
                    upscaleLocalPath = null;
                    upscaleLocalWidth = null;
                    upscaleLocalHeight = null;
                    error = null;
                  }),
                  onOpenGalleryPicker: () =>
                      unawaited(openUpscaleGalleryPicker()),
                  onPickLocalImage: () => unawaited(pickUpscaleLocalImage()),
                )
              else ...[
                LoraRecipeCard(
                  connected: connection != null,
                  loadingLoras: loadingLoras,
                  recipe: recipe,
                  entries: loras,
                  availableLoras: availableLoras,
                  loraMeta: loraMeta,
                  savedPresets: allPresets,
                  activePresetId: activePresetId,
                  savingPreset: savingPreset,
                  useV5Prefix: useV5Prefix,
                  onSelectRecipe: selectRecipe,
                  onUpdateEntry: updateLoraEntry,
                  onAddLora: addLora,
                  onRemoveEntry: removeLoraEntry,
                  onInsertTrigger: insertTrigger,
                  onSavePreset: () => unawaited(saveCurrentPreset()),
                  onApplyPreset: applySavedPreset,
                  onDeletePreset: (p) => unawaited(deleteSavedPreset(p)),
                  onToggleV5Prefix: (v) => setState(() {
                    useV5Prefix = v;
                    activePresetId = null;
                  }),
                  onRefreshLoras: () => unawaited(refreshLoras()),
                  onOpenConnection: () => setState(() => tab = 2),
                ),
                section(
                  '提示词',
                  Column(
                    children: [
                      TextFormField(
                        controller: prompt,
                        minLines: 3,
                        maxLines: 7,
                        maxLength: 6000,
                        decoration: const InputDecoration(
                          labelText: '正向提示词',
                          alignLabelWithHint: true,
                          hintText: '人物、动作、环境、镜头',
                        ),
                        validator: (v) =>
                            v == null || v.trim().isEmpty ? '请输入场景描述' : null,
                      ),
                      TextField(
                        controller: negative,
                        minLines: 1,
                        maxLines: 4,
                        maxLength: 6000,
                        decoration: const InputDecoration(labelText: '负向提示词'),
                      ),
                      if (!pro || cfg == 1)
                        const Text('Turbo 的 CFG 为 1 时，负向词通常不影响结果。'),
                    ],
                  ),
                ),
                section(
                  '画幅',
                  Column(
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          for (final item in [
                            (896, 1152, '竖图'),
                            (896, 896, '方图'),
                            (1152, 896, '横图'),
                          ])
                            ActionChip(
                              label: Text(item.$3),
                              onPressed: () => setState(() {
                                width.text = item.$1.toString();
                                height.text = item.$2.toString();
                              }),
                            ),
                          if (captionRecWidth != null &&
                              captionRecHeight != null)
                            ActionChip(
                              avatar: const Icon(
                                Icons.image_search_outlined,
                                size: 16,
                              ),
                              label: Text(
                                '反推图 ${captionRecWidth!}×${captionRecHeight!}',
                              ),
                              onPressed: () => setState(() {
                                width.text = captionRecWidth.toString();
                                height.text = captionRecHeight.toString();
                              }),
                            ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(child: numeric(width, '宽度')),
                          const SizedBox(width: 12),
                          Expanded(child: numeric(height, '高度')),
                        ],
                      ),
                    ],
                  ),
                ),
                AnimatedSize(
                  duration: MediaQuery.disableAnimationsOf(context)
                      ? Duration.zero
                      : const Duration(milliseconds: 220),
                  curve: Curves.easeOutCubic,
                  alignment: Alignment.topCenter,
                  child: pro
                      ? section(
                          '采样',
                          Column(
                            children: [
                              slider(
                                '步数',
                                steps,
                                4,
                                32,
                                1,
                                (v) => setState(() => steps = v),
                              ),
                              const SizedBox(height: 6),
                              slider(
                                'CFG',
                                cfg,
                                1,
                                5,
                                0.1,
                                (v) => setState(() => cfg = v),
                              ),
                              const SizedBox(height: 8),
                              DropdownButtonFormField<String>(
                                initialValue: sampler,
                                decoration: const InputDecoration(
                                  labelText: '采样器 · Simple 调度',
                                ),
                                items: const ['er_sde', 'euler', 'dpmpp_2m']
                                    .map(
                                      (v) => DropdownMenuItem(
                                        value: v,
                                        child: Text(v),
                                      ),
                                    )
                                    .toList(),
                                onChanged: (v) => setState(() => sampler = v!),
                              ),
                              const SizedBox(height: 12),
                              numeric(seed, '种子（留空随机）'),
                              const SizedBox(height: 10),
                              const Text(
                                'Anima Turbo v1.2 · Qwen 0.6B · Qwen Image VAE',
                              ),
                            ],
                          ),
                        )
                      : const SizedBox.shrink(),
                ),
              ],
            ],
          ),
        ),
      ),
      SafeArea(
        top: false,
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 6, 16, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (error != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          error!,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (connection != null &&
                          ((connection!.isRemote &&
                                  savedLanAddress.isNotEmpty) ||
                              (!connection!.isRemote &&
                                  savedRemoteAddress.isNotEmpty)))
                        TextButton(
                          onPressed: connecting
                              ? null
                              : switchToAlternateEndpoint,
                          child: Text(connection!.isRemote ? '切回局域网' : '切到远程'),
                        ),
                    ],
                  ),
                ),
              FilledButton.icon(
                onPressed: busy
                    ? null
                    : (connection == null
                          ? () => setState(() => tab = 2)
                          : (isCaptionWorkflow
                                ? (captionImagePath == null
                                      ? pickCaptionImage
                                      : startCaption)
                                : (isUpscaleWorkflow
                                      ? (upscaleGalleryItem == null &&
                                                upscaleLocalPath == null
                                            ? openUpscaleGalleryPicker
                                            : startUpscale)
                                      : generate))),
                icon: Icon(
                  connection == null
                      ? Icons.link
                      : (isCaptionWorkflow
                            ? (captionImagePath == null
                                  ? Icons.add_photo_alternate_outlined
                                  : Icons.image_search)
                            : (isUpscaleWorkflow
                                  ? (upscaleGalleryItem == null &&
                                            upscaleLocalPath == null
                                        ? Icons.photo_library_outlined
                                        : Icons.hd)
                                  : Icons.auto_awesome)),
                ),
                label: Text(
                  connection == null
                      ? '先连接电脑'
                      : (isCaptionWorkflow
                            ? (captionImagePath == null ? '选择图片并反推' : '开始反推提示词')
                            : (isUpscaleWorkflow
                                  ? (upscaleGalleryItem == null &&
                                            upscaleLocalPath == null
                                        ? '选择素材进行超分'
                                        : (upscaleEngine == 'upscale_sd'
                                              ? '开始 AI 二采超分'
                                              : '开始阿普升图'))
                                  : '生成图片')),
                ),
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(52),
                ),
              ),
            ],
          ),
        ),
      ),
    ],
  );

  List<Widget> captionWorkflowSections() {
    final colors = Theme.of(context).colorScheme;
    final hasImage = captionImagePath != null;
    final hasResult =
        captionPositive.text.isNotEmpty || captionNegative.text.isNotEmpty;
    return [
      section(
        '参考图片',
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (hasImage)
              ClipRRect(
                borderRadius: BorderRadius.circular(14),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 260),
                  child: Image(
                    image: ResizeImage(
                      FileImage(File(captionImagePath!)),
                      width: 720,
                    ),
                    fit: BoxFit.contain,
                  ),
                ),
              )
            else
              Container(
                height: 150,
                decoration: BoxDecoration(
                  color: colors.surface,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: colors.outlineVariant),
                ),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(
                      Icons.add_photo_alternate_outlined,
                      size: 36,
                      color: colors.primary,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '从手机相册选择一张参考图',
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: busy ? null : pickCaptionImage,
                    icon: const Icon(Icons.photo_library_outlined, size: 18),
                    label: Text(hasImage ? '更换图片' : '选择相册图片'),
                  ),
                ),
                if (captionImageWidth != null &&
                    captionImageHeight != null) ...[
                  const SizedBox(width: 10),
                  Flexible(
                    child: Text(
                      captionRecWidth != null && captionRecHeight != null
                          ? (captionImageWidth == captionRecWidth &&
                                    captionImageHeight == captionRecHeight
                                ? '原图 ${captionImageWidth!}×${captionImageHeight!}（精确匹配）'
                                : '原图 ${captionImageWidth!}×${captionImageHeight!} → 匹配 ${captionRecWidth!}×${captionRecHeight!}')
                          : '${captionImageWidth!}×${captionImageHeight!}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
      section(
        '反推引擎',
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (connection != null && !serverSupportsCaption)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Text(
                  '电脑端未检测到 ToriiGate 或 WD14 反推节点，请确认已启用或更新服务。',
                  style: TextStyle(color: colors.error),
                ),
              ),
            SegmentedButton<String>(
              segments: [
                ButtonSegment(
                  value: 'toriigate',
                  label: const Text('ToriiGate 0.5'),
                  icon: const Icon(Icons.auto_stories_outlined),
                  enabled: availableCaptionEngines.contains('toriigate'),
                ),
                ButtonSegment(
                  value: 'wd14',
                  label: const Text('WD14 标签'),
                  icon: const Icon(Icons.label_outline),
                  enabled: availableCaptionEngines.contains('wd14'),
                ),
              ],
              selected: {captionEngine},
              onSelectionChanged: (value) =>
                  setState(() => captionEngine = value.single),
            ),
            const SizedBox(height: 12),
            if (captionEngine == 'toriigate')
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final item in const {
                    'long': '详细描述',
                    'short': '精简描述',
                    'chroma-style': '画风色彩',
                  }.entries)
                    ChoiceChip(
                      label: Text(item.value),
                      selected: captionType == item.key,
                      onSelected: (_) {
                        HapticFeedback.selectionClick();
                        setState(() => captionType = item.key);
                      },
                    ),
                ],
              )
            else
              slider(
                '标签置信度阈值',
                wd14Threshold,
                0.15,
                0.80,
                0.05,
                (v) => setState(() => wd14Threshold = v),
              ),
          ],
        ),
      ),
      AnimatedSize(
        duration: MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
        alignment: Alignment.topCenter,
        child: hasResult
            ? section(
                '反推结果',
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    TextField(
                      controller: captionPositive,
                      minLines: 3,
                      maxLines: 7,
                      maxLength: 6000,
                      decoration: InputDecoration(
                        labelText: '正向提示词',
                        alignLabelWithHint: true,
                        suffixIcon: IconButton(
                          tooltip: '复制正向提示词',
                          onPressed: () {
                            Clipboard.setData(
                              ClipboardData(text: captionPositive.text),
                            );
                            toast('已复制正向提示词');
                          },
                          icon: const Icon(Icons.copy, size: 18),
                        ),
                      ),
                    ),
                    const SizedBox(height: 6),
                    TextField(
                      controller: captionNegative,
                      minLines: 2,
                      maxLines: 4,
                      maxLength: 6000,
                      decoration: InputDecoration(
                        labelText: '反向提示词（自动补全）',
                        alignLabelWithHint: true,
                        suffixIcon: IconButton(
                          tooltip: '复制反向提示词',
                          onPressed: () {
                            Clipboard.setData(
                              ClipboardData(text: captionNegative.text),
                            );
                            toast('已复制反向提示词');
                          },
                          icon: const Icon(Icons.copy, size: 18),
                        ),
                      ),
                    ),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            captionRecWidth != null && captionRecHeight != null
                                ? '同步匹配分辨率（${captionRecWidth!}×${captionRecHeight!}）'
                                : '同步匹配分辨率',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ),
                        Switch(
                          value: syncCaptionSize,
                          onChanged: (v) => setState(() => syncCaptionSize = v),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    FilledButton.tonalIcon(
                      onPressed: handoverToPro,
                      icon: const Icon(Icons.send_rounded),
                      label: const Text('转交到专业工作流'),
                      style: FilledButton.styleFrom(
                        minimumSize: const Size.fromHeight(46),
                      ),
                    ),
                  ],
                ),
              )
            : const SizedBox.shrink(),
      ),
    ];
  }

  Widget numeric(TextEditingController controller, String label) => TextField(
    controller: controller,
    decoration: InputDecoration(labelText: label),
    keyboardType: TextInputType.number,
    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
  );

  Widget slider(
    String label,
    double value,
    double min,
    double max,
    double step,
    ValueChanged<double> change,
  ) {
    final isInt = step >= 1;
    final formatted = isInt
        ? value.round().toString()
        : value.toStringAsFixed(1);
    return Column(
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
          onChanged: change,
        ),
      ],
    );
  }

  Widget pairing() {
    final isRemoteProfile = connectionProfile == 'remote';
    final colors = Theme.of(context).colorScheme;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        section(
          '连接电脑',
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SegmentedButton<String>(
                segments: const [
                  ButtonSegment(
                    value: 'lan',
                    label: Text('局域网'),
                    icon: Icon(Icons.wifi),
                  ),
                  ButtonSegment(
                    value: 'remote',
                    label: Text('远程 / 穿透'),
                    icon: Icon(Icons.public),
                  ),
                ],
                selected: {connectionProfile},
                onSelectionChanged: (value) {
                  final next = value.single;
                  if (next == connectionProfile) return;
                  setState(() {
                    if (connectionProfile == 'lan') {
                      savedLanAddress = address.text.trim();
                    } else {
                      savedRemoteAddress = address.text.trim();
                    }
                    connectionProfile = next;
                    address.text = next == 'lan'
                        ? savedLanAddress
                        : savedRemoteAddress;
                    networkError = null;
                  });
                },
              ),
              const SizedBox(height: 12),
              if (!isRemoteProfile) ...[
                const Text('电脑启动 Start-SakuraMobile.cmd 后，手机和电脑连接同一个路由器。'),
                const SizedBox(height: 12),
                OutlinedButton.icon(
                  onPressed: discovering ? null : scan,
                  icon: const Icon(Icons.wifi_find),
                  label: Text(discovering ? '正在搜索' : '搜索局域网电脑'),
                ),
                if (hosts.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    children: [
                      for (final host in hosts)
                        ActionChip(
                          label: Text(host),
                          onPressed: () => setState(() {
                            address.text = host;
                            savedLanAddress = host;
                          }),
                        ),
                    ],
                  ),
                ],
              ] else
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: colors.surface,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: colors.outlineVariant),
                  ),
                  child: Text(
                    '支持两套远程方案：\n'
                    '• Tailscale / 组网隧道：电脑和手机登录同一组网，直接填 100.x.x.x:8766\n'
                    '• Cloudflare Tunnel 穿透：电脑启动 Start-SakuraMobile-Remote.cmd，手机填 https://你的子域名（公网强制 HTTPS 加密）',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: colors.onSurfaceVariant,
                      height: 1.45,
                    ),
                  ),
                ),
              const SizedBox(height: 12),
              TextField(
                controller: address,
                autocorrect: false,
                keyboardType: TextInputType.url,
                decoration: InputDecoration(
                  labelText: isRemoteProfile
                      ? '远程域名（HTTPS）或 Tailscale IP'
                      : '电脑 IP 和端口',
                  hintText: isRemoteProfile
                      ? 'https://sakura.example.com 或 100.x.x.x:8766'
                      : '192.168.1.20:8766',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: code,
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                decoration: const InputDecoration(labelText: '电脑端配对码'),
              ),
              if (networkError != null)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  child: Text(
                    networkError!,
                    style: TextStyle(color: colors.error),
                  ),
                ),
              const SizedBox(height: 12),
              FilledButton(
                onPressed: connecting || busy ? null : connect,
                child: Text(connecting ? '正在连接' : '配对并连接'),
              ),
              if (savedLanAddress.isNotEmpty &&
                  savedRemoteAddress.isNotEmpty) ...[
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  onPressed: connecting || busy ? null : () => autoConnect(),
                  icon: const Icon(Icons.auto_mode),
                  label: const Text('自动优选连接（先局域网后远程）'),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget previewPath(String path, int maxLogicalWidth, {bool fullRes = false}) {
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final decodeWidth = (maxLogicalWidth * dpr).round().clamp(
      240,
      fullRes ? 1400 : 540,
    );
    return StudioPreview(
      connection: connection!,
      path: path,
      decodeWidth: decodeWidth,
      fit: fullRes ? BoxFit.contain : BoxFit.cover,
    );
  }

  Widget gallery() {
    if (galleryItems.isEmpty) {
      if (loadingGallery) {
        return const Center(child: CircularProgressIndicator());
      }
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(busy ? status : '成图会显示在这里'),
            if (connection != null && serverSupportsGallery && !busy) ...[
              const SizedBox(height: 10),
              OutlinedButton.icon(
                onPressed: () => loadGallery(reset: true),
                icon: const Icon(Icons.refresh),
                label: const Text('读取电脑历史作品'),
              ),
            ],
          ],
        ),
      );
    }
    return RefreshIndicator(
      onRefresh: () => loadGallery(reset: true),
      child: CustomScrollView(
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
            sliver: SliverGrid(
              gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                maxCrossAxisExtent: 320,
                childAspectRatio: 0.78,
                crossAxisSpacing: 12,
                mainAxisSpacing: 12,
              ),
              delegate: SliverChildBuilderDelegate((context, index) {
                final item = galleryItems[index];
                return RepaintBoundary(
                  child: Material(
                    color: Theme.of(context).colorScheme.surfaceContainerLow,
                    clipBehavior: Clip.antiAlias,
                    borderRadius: BorderRadius.circular(16),
                    child: InkWell(
                      onTap: () => view(item),
                      child: Hero(
                        tag: 'sakura-img-${item.id}',
                        child: previewPath(item.previewPath, 300),
                      ),
                    ),
                  ),
                );
              }, childCount: galleryItems.length),
            ),
          ),
          if (hasMoreGallery)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
                child: OutlinedButton(
                  onPressed: loadingGallery ? null : () => loadGallery(),
                  child: Text(
                    loadingGallery
                        ? '正在加载...'
                        : '加载更多（${galleryItems.length}/$galleryTotal）',
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Future<void> view(GalleryItem item) async {
    final colors = Theme.of(context).colorScheme;
    final action = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: FractionallySizedBox(
          heightFactor: .92,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: InteractiveViewer(
                    child: Center(
                      child: Hero(
                        tag: 'sakura-img-${item.id}',
                        child: previewPath(
                          item.displayPath,
                          720,
                          fullRes: true,
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: colors.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        [
                          if (item.seed != null) '种子 ${item.seed}',
                          if (item.width != null && item.height != null)
                            '${item.width}×${item.height}',
                          if (item.steps != null) '${item.steps}步',
                          if (item.sampler != null) item.sampler!,
                        ].join(' · '),
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if (item.loras.isNotEmpty) ...[
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          children: [
                            for (final l in item.loras)
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: colors.surface,
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Text(
                                  '${formatLoraDisplayName(l.name)} ${l.strength.toStringAsFixed(2)}',
                                  style: Theme.of(context).textTheme.labelSmall,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                          ],
                        ),
                      ],
                      if (item.prompt != null && item.prompt!.isNotEmpty) ...[
                        const SizedBox(height: 6),
                        Text(
                          item.prompt!,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(color: colors.onSurfaceVariant),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    if (item.prompt != null || item.loras.isNotEmpty) ...[
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: () => Navigator.pop(context, 'reuse'),
                          icon: const Icon(Icons.replay, size: 18),
                          label: const Text('复用参数'),
                        ),
                      ),
                      const SizedBox(width: 8),
                    ],
                    Expanded(
                      child: FilledButton.tonalIcon(
                        onPressed: () => Navigator.pop(context, 'upscale'),
                        icon: const Icon(Icons.hd_outlined, size: 18),
                        label: const Text('超分'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: saving
                            ? null
                            : () => Navigator.pop(context, 'save'),
                        icon: const Icon(Icons.download, size: 18),
                        label: const Text('保存原图'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (!mounted) return;
    if (action == 'reuse') {
      applyGalleryItem(item);
    } else if (action == 'upscale') {
      sendToUpscale(item);
    } else if (action == 'save') {
      await saveItem(item);
    }
  }
}

class StudioPreview extends StatefulWidget {
  const StudioPreview({
    super.key,
    required this.connection,
    required this.path,
    required this.decodeWidth,
    required this.fit,
  });

  final StudioConnection connection;
  final String path;
  final int decodeWidth;
  final BoxFit fit;

  @override
  State<StudioPreview> createState() => _StudioPreviewState();
}

class _StudioPreviewState extends State<StudioPreview> {
  late var image = widget.connection.preview(widget.path);

  @override
  void didUpdateWidget(StudioPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.connection != widget.connection ||
        oldWidget.path != widget.path) {
      image = widget.connection.preview(widget.path);
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: image,
    builder: (context, snapshot) {
      if (snapshot.connectionState != ConnectionState.done) {
        return const Center(child: CircularProgressIndicator());
      }
      final bytes = snapshot.data;
      if (bytes == null)
        return const Center(child: Icon(Icons.broken_image_outlined));
      return Image.memory(
        bytes,
        cacheWidth: widget.decodeWidth,
        fit: widget.fit,
        errorBuilder: (_, _, _) =>
            const Center(child: Icon(Icons.broken_image_outlined)),
      );
    },
  );
}
