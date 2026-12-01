/// 桌面应用外截屏识字的 Google Lens 识别器（反馈 Eemf0HOZhj：截屏识字的引擎设置选了
/// / 跟随到 Google Lens 时用它）。
///
/// 对外仍是 [SystemOcrPlatform]：冻结层、命中测试、查词那一整套不分引擎。上传同意
/// （`GoogleLensDisclosureScene.desktopScreens`）由宿主在截屏前问，这里不弹框。
///
/// Lens 一段（paragraph）一块、块文字是各显示行无分隔拼接（拉丁文行界补一个空格），
/// 字级框 [MokuroBlock.regions] 逐字给出——转成「一块一行 + 逐字词框」，点字按字框
/// 定位（`screenOcrHitTest` 的词框路径），跨显示行的段落也点得准。
library;

import 'dart:ui' show Rect;

import 'package:flutter/foundation.dart';
import 'package:fushi/src/media/manga/ocr/google_lens_ocr_service.dart';
import 'package:fushi/src/ocr/system_ocr_channel.dart';
import 'package:fushi_engine/media/manga/mokuro_payload.dart';

class GoogleLensScreenOcr implements SystemOcrPlatform {
  const GoogleLensScreenOcr({
    required GoogleLensMangaOcrRunner runner,
    required this.lensLanguage,
  }) : _runner = runner;

  final GoogleLensMangaOcrRunner _runner;

  /// Lens 识别语言（OCR 设置里的「Lens 语言」）。截屏识字的 `language` 参数是给系统
  /// OCR 挑识别器的，Lens 跟随用户在 OCR 设置里给 Lens 选的语言。
  final String lensLanguage;

  /// Lens 不用下载、不挑平台；联网失败在 [recognize] 里报。
  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<SystemOcrPageResult> recognize(
    Uint8List imageBytes, {
    required String language,
    List<Rect> tiles = const <Rect>[],
  }) async {
    final MokuroImage page = await _runner.recognizePageBytes(
      imageBytes,
      relativeUrl: 'screen',
      language: lensLanguage,
    );
    return systemOcrPageFromMokuro(page);
  }
}

/// Lens 的识别结果（Mokuro 形状）→ 冻结层要的行（截图像素）。
///
/// Fork: a Lens paragraph is split into its **visual lines** (as the fork's own
/// screen OCR did): each line gets the real bounding box of its characters and
/// its own per-character word boxes ([SystemOcrTextLine.segments]), instead of
/// one paragraph-sized box. Text blocks (`screen_ocr_text_block.dart`) group the
/// lines back by geometry, so lookups and sentences still cross the wraps.
///
/// 越界 / 无面积的字框丢掉；字框必须按行内顺序互不重叠，乱序的整块不带词框、整块
/// 当一行（退回按行等分），免得点字定位到错字。
@visibleForTesting
SystemOcrPageResult systemOcrPageFromMokuro(MokuroImage page) {
  final List<SystemOcrTextLine> lines = <SystemOcrTextLine>[];
  for (final MokuroBlock block in page.blocks) {
    final String text = block.lines.join();
    if (text.trim().isEmpty) continue;
    final MokuroRect box = block.rectangle;
    if (box.isEmpty) continue;
    final List<SystemOcrTextSegment> segments = _segmentsOf(
      block.regions,
      text.length,
    );
    if (segments.isEmpty) {
      lines.add(
        SystemOcrTextLine(
          text: text,
          rect: Rect.fromLTRB(box.left, box.top, box.right, box.bottom),
          isVertical: block.isVertical,
        ),
      );
      continue;
    }
    lines.addAll(_visualLinesOf(text, segments, vertical: block.isVertical));
  }
  return SystemOcrPageResult(
    lines: lines,
    imageWidth: page.size.width.round(),
    imageHeight: page.size.height.round(),
  );
}

/// Splits one paragraph's in-order character boxes into visual lines: a
/// character whose centre leaves the current line's cross-axis span (y for
/// horizontal text, x for vertical) starts the next line. Each line's text is
/// the paragraph text between its first and last character, its rect the union
/// of its character boxes, and its segments are re-based to the line.
List<SystemOcrTextLine> _visualLinesOf(
  String text,
  List<SystemOcrTextSegment> segments, {
  required bool vertical,
}) {
  final List<List<SystemOcrTextSegment>> groups =
      <List<SystemOcrTextSegment>>[];
  Rect? current;
  for (final SystemOcrTextSegment segment in segments) {
    final Rect r = segment.rect;
    final Rect? span = current;
    final bool wraps =
        span != null &&
        (vertical
            ? r.center.dx < span.left || r.center.dx > span.right
            : r.center.dy < span.top || r.center.dy > span.bottom);
    if (span == null || wraps) {
      groups.add(<SystemOcrTextSegment>[segment]);
      current = r;
    } else {
      groups.last.add(segment);
      current = span.expandToInclude(r);
    }
  }
  final List<SystemOcrTextLine> out = <SystemOcrTextLine>[];
  for (final List<SystemOcrTextSegment> group in groups) {
    final int start = group.first.start;
    final int end = group.last.start + group.last.length;
    Rect bounds = group.first.rect;
    for (final SystemOcrTextSegment segment in group.skip(1)) {
      bounds = bounds.expandToInclude(segment.rect);
    }
    out.add(
      SystemOcrTextLine(
        text: text.substring(start, end),
        rect: bounds,
        isVertical: vertical,
        segments: <SystemOcrTextSegment>[
          for (final SystemOcrTextSegment segment in group)
            SystemOcrTextSegment(
              start: segment.start - start,
              length: segment.length,
              rect: segment.rect,
            ),
        ],
      ),
    );
  }
  return out;
}

List<SystemOcrTextSegment> _segmentsOf(
  List<MangaOcrTextRegion>? regions,
  int textLength,
) {
  if (regions == null || regions.isEmpty) {
    return const <SystemOcrTextSegment>[];
  }
  final List<SystemOcrTextSegment> out = <SystemOcrTextSegment>[];
  int cursor = 0;
  for (final MangaOcrTextRegion region in regions) {
    final MokuroRect r = region.rectangle;
    if (r.isEmpty) continue;
    if (region.utf16Start < cursor ||
        region.utf16End <= region.utf16Start ||
        region.utf16End > textLength) {
      return const <SystemOcrTextSegment>[];
    }
    out.add(
      SystemOcrTextSegment(
        start: region.utf16Start,
        length: region.utf16End - region.utf16Start,
        rect: Rect.fromLTRB(r.left, r.top, r.right, r.bottom),
      ),
    );
    cursor = region.utf16End;
  }
  return out;
}
