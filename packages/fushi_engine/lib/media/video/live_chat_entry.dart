import 'package:meta/meta.dart';

/// 一条聊天回放消息。[offsetMs] 是它在视频时间轴上的位置（`videoOffsetTimeMsec`）。
@immutable
class LiveChatEntry {
  const LiveChatEntry({
    required this.id,
    required this.offsetMs,
    required this.author,
    required this.text,
    this.paidAmount,
  });

  /// 在同一份聊天里唯一：聊天栏按它认行，来源负责去重。
  final String id;
  final int offsetMs;
  final String author;

  /// 正文：文字段原样拼接；Unicode 表情是字符本身；频道自定义表情用它的短码
  /// （`:_shukkin:`，与 YouTube 图片的替代文本一致）。
  final String text;

  /// Super Chat 金额（`¥1,000`）；普通消息为 null。
  final String? paidAmount;

  @override
  bool operator ==(Object other) =>
      other is LiveChatEntry &&
      other.id == id &&
      other.offsetMs == offsetMs &&
      other.author == author &&
      other.text == text &&
      other.paidAmount == paidAmount;

  @override
  int get hashCode => Object.hash(id, offsetMs, author, text, paidAmount);

  @override
  String toString() => 'LiveChatEntry($offsetMs, $author: $text)';
}

enum LiveChatStatus {
  /// 还没取过（或刚跳转，旧窗口已清）且没有请求在途。
  idle,

  /// 有请求在途。
  loading,

  /// 已有一段连续窗口，可接着往后取。
  ready,

  /// 窗口已到聊天回放末尾（再往后没有消息）。
  ended,

  /// 最近一次请求失败；retry 之前不再自动请求。
  failed,
}

int liveChatVisibleCount(List<LiveChatEntry> messages, int positionMs) {
  int lo = 0;
  int hi = messages.length;
  while (lo < hi) {
    final int mid = (lo + hi) >> 1;
    if (messages[mid].offsetMs <= positionMs) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  return lo;
}
