/// Which player asked for a chat.
enum TwitchChatPlayer { native, official }

/// What happened to the last chat a player asked for, for the diagnostics.
/// Counts and states only: never a channel, user, message, token or address.
/// A code outside the known vocabularies is kept as `other`, since a Twitch
/// login is shaped like a code.
///
/// Each chat writes its own trace and the session hub keeps the newest, so that
/// it can be read in the settings after the page closes, and a late event of an
/// earlier chat cannot land in it.
final class TwitchChatTrace {
  TwitchChatTrace(this.player, {DateTime Function() clock = DateTime.now})
    : _clock = clock;

  final TwitchChatPlayer player;

  final DateTime Function() _clock;
  DateTime? _lastJoin;
  String? _state;
  String? _code;

  /// Whether a chat panel ever asked for messages. The first one joins.
  bool viewerAttached = false;
  int joinsStarted = 0;
  int joinsSucceeded = 0;
  int joinsFailed = 0;
  int messages = 0;
  int resyncs = 0;
  int sendFailures = 0;

  /// Messages and events of another session, which the chat ignored.
  int otherSessionMessages = 0;
  int otherSessionEvents = 0;

  /// The last state the chat was in, or null before any.
  String? get state => _state;

  /// Why, when a code came with [state].
  String? get code => _code;

  int? get secondsSinceLastJoin {
    final DateTime? at = _lastJoin;
    return at == null ? null : _clock().difference(at).inSeconds;
  }

  void joinStarted() {
    joinsStarted++;
    _lastJoin = _clock();
    _state = 'joining';
    _code = null;
  }

  /// How a join ended. Every one is counted, but only the [current] one says
  /// what the chat is doing: the result of an older one can arrive after a newer
  /// join has started, or after the chat was closed.
  void joined({required bool current}) {
    joinsSucceeded++;
    if (!current) return;
    _state = 'joined';
    _code = null;
  }

  /// See [joined].
  void joinFailed(String code, {required bool current}) {
    joinsFailed++;
    if (!current) return;
    _state = 'join failed';
    _code = _known(code);
  }

  /// No join was asked for, because nobody is signed in.
  void signedOut() {
    _state = 'not joined';
    _code = 'signed_out';
  }

  /// No join was asked for, because the sign-in lacks the chat scope.
  void scopeMissing() {
    _state = 'not joined';
    _code = 'scope_missing';
  }

  void sessionChanged(String state, String? code) {
    _state = _sessionStates.contains(state) ? state : 'other';
    _code = code == null ? null : _known(code);
  }

  static String _known(String code) =>
      _knownCodes.contains(code) ? code : 'other';
}

const Set<String> _sessionStates = <String>{
  'connecting',
  'connected',
  'reconnecting',
  'error',
  'closed',
};

/// The codes of the native core (`error::code`, and the reasons its event
/// connection gives) and of the package.
const Set<String> _knownCodes = <String>{
  'abi',
  'access_denied',
  'audit',
  'authorization_required',
  'bad_reconnect_url',
  'blocked_by_filter',
  'bridge',
  'busy',
  'cancelled',
  'circuit_open',
  'client_sent_inbound_traffic',
  'closed',
  'closed_by_server',
  'command',
  'conflict',
  'connect_failed',
  'connect_http_error',
  'connect_timeout',
  'connection_lost',
  'connection_unused',
  'device_code_expired',
  'direct_unavailable',
  'endpoint_failed',
  'fatal',
  'forbidden',
  'handoff_timeout',
  'http_status',
  'insecure_url',
  'integrity_required',
  'internal',
  'invalid_channel',
  'invalid_profile',
  'invalid_reconnect',
  'invalid_request',
  'keepalive',
  'keepalive_timeout',
  'left',
  'malformed',
  'native',
  'network',
  'network_error',
  'network_timeout',
  'no_endpoint',
  'no_pending_flow',
  'no_welcome',
  'not_configured',
  'not_found',
  'not_joined',
  'not_ready',
  'optional_subscriptions_missing',
  'ping_pong_failed',
  'playlist_invalid',
  'rate_limited',
  'reconnect_grace_expired',
  'reconnect_handoff',
  'redirect_blocked',
  'response_too_large',
  'server_error',
  'shutdown',
  'socket_error',
  'state_mismatch',
  'storage',
  'subscribe_failed',
  'subscribe_timeout',
  'switched',
  'timeout',
  'truncated',
  'unauthorized',
  'unsupported_by_helix_api',
  'unsupported_kind',
  'welcome_timeout',
  'worker_crashed',
};
