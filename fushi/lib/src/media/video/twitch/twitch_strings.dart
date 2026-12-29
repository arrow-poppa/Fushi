/// User-visible text of the Twitch front end.
///
/// The whole front end exists only in builds with `FUSHI_TWITCH=true`
/// (`twitch_gate.dart`), so its text is kept in one place as plain English
/// constants, like the Stremio validation route. Move these to generated locale
/// keys (`dart fushi/tool/i18n_sync.dart`) before enabling the feature by
/// default.
///
/// Error text is **value-free**: it is chosen from the short error code of the
/// native core and never carries a URL, a token, a header or a response body.
library;

import 'package:fushi/src/media/video/twitch/twitch_endpoint_config.dart';
import 'package:fushi_twitch/fushi_twitch.dart' show TwitchException;

abstract final class TwitchText {
  // ── names ────────────────────────────────────────────────────────────────

  static const String name = 'Twitch';
  static const String settingsTitle = 'Twitch';
  static const String settingsRowSubtitle =
      'Account, playback source, live chat, filter and diagnostics';

  // ── hub status ───────────────────────────────────────────────────────────

  static const String statusUnavailable = 'Not available in this build';
  static const String statusDisabled = 'Turned off';
  static const String statusNeedsClientId = 'Client ID needed';
  static const String statusIdle = 'Ready to start';
  static const String statusStarting = 'Starting…';
  static const String statusReady = 'Connected';
  static const String statusFailed = 'Could not start';
  static const String statusCrashed = 'Worker stopped';

  // ── client ID and account ────────────────────────────────────────────────

  static const String accountSection = 'Account';
  static const String clientIdSection = 'Twitch application';
  static const String clientIdHelp =
      'Twitch signs accounts in only through a registered application. A build '
      'that bundles one fills this in already. Otherwise create one in the '
      'Twitch Developer Console and paste its public Client ID here. Nothing '
      'starts until there is one.';
  static const String clientIdLabel = 'Client ID';
  static const String clientIdSave = 'Save';
  static const String clientIdRemove = 'Remove';
  static const String clientIdInvalid =
      'This does not look like a Twitch Client ID.';
  static const String clientIdChangeNote =
      'Changing or removing the Client ID signs you out.';
  static const String clientIdSaved = 'Client ID saved';
  static const String clientIdRemoved = 'Client ID removed';
  static const String clientIdNone = 'No Client ID saved yet.';
  static const String clientIdReplace = 'Paste a new Client ID to replace it';

  static String clientIdStored(String shortened) =>
      'Saved Client ID: $shortened';

  static const String signedOut = 'Not signed in';
  static String signedInAs(String login) =>
      login.isEmpty ? 'Signed in' : 'Signed in as $login';
  static const String signIn = 'Sign in with Twitch';
  static const String signInHelp =
      'Twitch opens with your code already filled in. Tap Authorize there, '
      'then come back to Fushi.';
  static const String signInOpenPage = 'Open Twitch again';
  static const String signInWaiting = 'Waiting for you to authorize on Twitch…';
  static const String signInOtherDevice =
      'On another device, open twitch.tv/activate and enter this code.';
  static const String signInDenied = 'The sign-in was refused on Twitch.';
  static const String signInExpired = 'The code expired. Start again.';
  static const String signInCancel = 'Cancel';
  static const String signInSucceeded = 'Signed in to Twitch';
  static const String signInRedirectDenied = 'The Twitch sign-in was refused.';
  static const String signInRedirectInvalid =
      'The Twitch sign-in answer was not valid.';
  static const String signOut = 'Sign out';
  static const String needsSignIn =
      'Sign in to browse live channels. You can still open a channel by name.';
  static const String signInStarting = 'Asking Twitch for a code…';
  static const String signInCopyCode = 'Copy code';
  static const String signInCodeCopied = 'Code copied';
  static const String signInOpenFailed =
      'The page could not be opened in a browser.';
  static const String accountNotChecked = 'Not checked yet';
  static const String accountCheck = 'Check sign-in';

  /// Shown while the worker that restores the stored sign-in is starting: the
  /// account is neither signed in nor signed out until it has answered.
  static const String accountChecking = 'Checking your Twitch account…';
  // ── Twitch tab, before the catalog ──────────────────────────────────────

  static const String feedSignInTitle = 'Sign in to Twitch';
  static const String feedSignInIntro =
      'Use your Twitch account to see the channels you follow, browse live '
      'streams and chat.';
  static const String feedTurnedOff = 'Twitch is turned off.';
  static const String feedTurnOn = 'Turn on Twitch';
  static const String feedNoAppTitle = 'Sign-in is not set up in this build';
  static const String feedNoAppBody =
      'Twitch lets an app sign in to your account only through a registered '
      'Twitch application, and this build was made without one. You can still '
      'watch with your account in the Twitch app or website, or add a Client '
      'ID in Twitch settings.';
  static const String feedOpenTwitch = 'Open Twitch';
  static const String feedSettings = 'Twitch settings';

  /// Spoken label of the placeholder the tab shows while Twitch starts.
  static const String feedLoading = 'Loading Twitch…';
  static const String feedStartFailedTitle = 'Twitch could not start';
  static const String feedCrashedTitle = 'Twitch stopped unexpectedly';

  static const String accountNeedsSetup =
      'Turn Twitch on and add your Client ID to sign in.';
  static const String dismiss = 'Dismiss';

  // ── switch and worker ────────────────────────────────────────────────────

  static const String activeTitle = 'Use Twitch';
  static const String activeHint =
      'Off keeps Twitch out of the way and stops its background worker. Your '
      'settings and sign-in are kept.';
  static const String workerSection = 'Background worker';
  static const String restartWorker = 'Restart worker';
  static const String restartHint =
      'Starts a fresh native worker. Use it after a crash or after changing '
      'the event transport.';
  static const String restartNeeded = 'Restart the worker to apply this.';
  static const String working = 'Working…';
  static const String startWorker = 'Start Twitch';
  static const String startWorkerHint =
      'Twitch starts by itself the first time you use it. Start it now to '
      'check the sign-in and the live resolver.';
  static const String workerRunning = 'The background worker is running.';

  // ── settings page ────────────────────────────────────────────────────────

  static const String settingsNotAvailable =
      'Twitch is not available in this build.';
  static const String settingsLoading = 'Loading the Twitch settings…';
  static const String settingsNeedsClientId =
      'Add your Twitch Client ID to use Twitch.';

  // ── feed ─────────────────────────────────────────────────────────────────

  static const String feedSection = 'Feed';
  static const String startTabTitle = 'Opening tab';
  static const String startTabHint = 'Choose the first tab when Twitch starts.';
  static const String feedLanguagesTitle = 'Feed languages';
  static const String feedLanguagesHint =
      'Only show live streams in these languages. Leave empty to show all '
      'languages. Separate from the app and learning language.';
  static const String feedLanguagesAll = 'All languages';
  static const String feedLanguagesButton = 'Language';
  static const String feedLanguagesSheetTitle = 'Filter by language';
  static const String feedLanguagesSearchHint = 'Search languages';
  static const String feedLanguagesSelectedHeading = 'Selected';
  static const String feedLanguagesListHeading = 'Languages';
  static const String feedLanguagesNoMatch = 'No matching languages';
  static const String feedLanguagesClear = 'Clear';
  static const String feedLanguagesClearAll = 'Clear all';
  static const String feedLanguagesApply = 'Apply';
  static const String feedLanguagesClose = 'Close';

  static String feedLanguagesSelectedCount(int count) => '$count selected';
  static String feedLanguagesRemoveTooltip(String name) => 'Remove $name';
  static const String latencyTitle = 'Latency profile';
  static const String latencyHint = 'Applies to the next live stream you open.';
  static const String latencyStandard = 'Standard';
  static const String latencyLow = 'Low latency';
  static const String latencyLowBandwidth = 'Low bandwidth';

  static String latencyLabel(String profile) => switch (profile) {
    'low_latency' => latencyLow,
    'low_bandwidth' => latencyLowBandwidth,
    _ => latencyStandard,
  };

  // ── live tab and clips ───────────────────────────────────────────────────

  static const String liveNowHeading = 'Live Now';
  static const String clipsHeading = 'Clips';
  static const String feedToolsTooltip = 'Filters and discovery';
  static const String categoryAll = 'All';
  static const String retry = 'Retry';
  static const String loadMore = 'More';
  static const String moreOptions = 'More options';
  static const String liveEmpty = 'No live streams right now.';
  static const String followedCarouselTitle = 'From channels you follow';
  static const String followedCarouselError =
      'Could not load the channels you follow.';
  static const String offlineLabel = 'OFFLINE';

  // ── following tab ────────────────────────────────────────────────────────

  static const String continueWatchingTitle = 'Continue Watching';
  static const String followedChannelsTitle = 'Followed Channels';
  static const String followingEmpty = 'You do not follow any channels yet.';
  static const String channelOffline = 'Offline';
  static const String channelLive = 'Live';

  /// How long ago something was published: `10 hours ago`.
  static String timeAgo(Duration elapsed) {
    String ago(int count, String unit) =>
        '$count $unit${count == 1 ? '' : 's'} ago';
    if (elapsed.inHours < 1) {
      return ago(elapsed.inMinutes.clamp(1, 59), 'minute');
    }
    if (elapsed.inDays < 1) return ago(elapsed.inHours, 'hour');
    if (elapsed.inDays < 30) return ago(elapsed.inDays, 'day');
    if (elapsed.inDays < 365) return ago(elapsed.inDays ~/ 30, 'month');
    return ago(elapsed.inDays ~/ 365, 'year');
  }

  /// What a Continue Watching card reads out.
  static String playVideo(String title, String channel, String detail) => [
    'Play $title',
    if (channel.isNotEmpty) channel,
    if (detail.isNotEmpty) detail,
  ].join(', ');
  static String watchedShare(int percent) => '$percent% watched';

  /// The second line of an offline channel's card: `OFFLINE | <stream title>`.
  static String offlineTitle(String title) =>
      title.isEmpty ? offlineLabel : '$offlineLabel | $title';

  /// How long ago a channel last streamed, in the largest whole unit.
  static String streamedAgo(Duration elapsed) {
    if (elapsed.inMinutes < 60) {
      return 'Streamed ${elapsed.inMinutes.clamp(1, 59)}m ago';
    }
    if (elapsed.inHours < 24) return 'Streamed ${elapsed.inHours}h ago';
    if (elapsed.inDays < 30) return 'Streamed ${elapsed.inDays}d ago';
    return 'Streamed ${(elapsed.inDays ~/ 30).clamp(1, 12)}mo ago';
  }

  static String viewers(String count) => '$count viewers';
  static const String liveStats = 'Video stats';
  static const String resizeVideo = 'Drag to resize the video';
  static String watchChannel(String name, String count) =>
      'Watch $name, $count viewers';
  static String openChannel(String name) => 'Open $name channel';
  static const String previewMute = 'Mute preview';
  static const String previewUnmute = 'Unmute preview';
  static const String pillPaidPromotion = 'Includes Paid Promotion';
  static const String pillCertainAudiences = 'Intended for certain audiences';
  static const String menuWatchStream = 'Watch stream';
  static const String menuShareStream = 'Share stream';
  static String menuGoToChannel(String name) => 'Go to $name’s channel';
  static const String clipsEmpty = 'No clips available.';
  static const String clipMute = 'Mute clip';
  static const String clipUnmute = 'Unmute clip';
  static const String clipShare = 'Share clip';
  static const String clipExpand = 'Expand clip';
  static String clipViews(String count) => '$count views';

  // ── channel page ─────────────────────────────────────────────────────────
  /// The follow button's two states. It opens the channel on Twitch, where the
  /// following is done, and the label says so.
  static const String followOnTwitch = 'Follow on Twitch';
  static const String followingOnTwitch = 'Following on Twitch';

  // ── playback source ──────────────────────────────────────────────────────

  static const String playbackSection = 'Playback';
  static const String playbackSourceTitle = 'Video source';
  static const String playbackSourceTwitch = 'Twitch';
  static const String playbackSourceProxy = 'Proxy';
  static const String playbackSourceCustom = 'Custom';
  static const String playbackSourceOfficial = 'Official';
  static const String playbackSourceTwitchHint =
      'Plays live streams, videos and clips in Fushi’s player, straight from '
      'Twitch, with Twitch’s own ads. It uses an interface Twitch does not '
      'officially offer to other apps, so it can stop working; the official '
      'Twitch player then takes over.';
  static const String playbackSourceProxyHint =
      'Live streams ask the server you pick, then Twitch itself, then the '
      'official Twitch player. Videos and clips come straight from Twitch.';
  static const String playbackSourceCustomHint =
      'Live streams ask your own HTTPS endpoints, then Twitch itself, then the '
      'official Twitch player. Videos and clips come straight from Twitch.';
  static const String playbackSourceOfficialHint =
      'Everything plays in Twitch’s official embedded player. Fushi asks '
      'Twitch for no stream itself and contacts no proxy.';
  static const String officialPlayerCardTitle = 'Official Twitch player';
  static const String officialPlayerCardBody =
      'Streams open in Twitch’s official embedded player. No third-party '
      'proxy is contacted, and your Twitch sign-in stays separate.';
  static const String proxyPresetTitle = 'Proxy server';
  static const String proxyThirdPartyTag = 'Third-party';
  static const String proxyPresetAutoTitle = 'Automatic (try in order)';
  static const String proxyPresetAutoSubtitle =
      'Asks the built-in servers one after another and remembers the last one '
      'that worked.';
  static String proxyPresetAutoLastWorking(String label) =>
      'Remembers last working: $label';
  static const String proxyPresetHint =
      'Run by third parties, which only receive the channel name — never your '
      'Twitch sign-in or cookies. Only the server you pick is contacted; '
      'Automatic asks several in turn.';
  static String proxyBrowsingNotice(String activeSource) =>
      '$activeSource stays the video source until you pick a server.';

  static String proxySelectedSummary(String label, String host) =>
      '$label ($host) · the only proxy asked, then Twitch itself';
  static const String proxyAutoSummary =
      'Automatic order · tries built-in proxies until one responds';
  static String proxyAutoLastWorkingSummary(String label) =>
      'Automatic order · last working: $label';

  // ── web session (direct playback as the user) ────────────────────────────

  static const String webSessionTitle = 'Watch with my Twitch account';
  static const String webSessionOn = 'On';
  static const String webSessionOff = 'Off';
  static String webSessionLinkedAs(String login) => login.isEmpty
      ? 'Signed in on twitch.tv.'
      : 'Signed in on twitch.tv as $login.';
  static const String webSessionAbout =
      'Optional, and off until you sign in here. Fushi then asks Twitch for '
      'streams, videos and clips as your account, so that channels you '
      'subscribe to, or all of them with Turbo, may play without ads. Twitch '
      'decides that, and it is not confirmed to work yet.';
  static const String webSessionRisk =
      'This is the same access as signing in to twitch.tv in a browser. Twitch '
      'does not offer it to other apps, so it can stop working at any time. '
      'The session stays in this device’s secure storage and is sent only to '
      'Twitch, never to a proxy or to your own endpoints.';
  static const String webSessionBrowserNote =
      'Signing in here ends any twitch.tv sign-in in Fushi’s built-in browser: '
      'its twitch.tv cookies are deleted before and after.';
  static const String webSessionProxyNote =
      'While a proxy or your own endpoints are the video source, a live stream '
      'uses it only when Twitch itself has to take over.';
  static const String webSessionOfficialNote =
      'The official Twitch player cannot use it. Choose another video source '
      'to sign in here.';
  static const String webSessionOfficialLinkedNote =
      'The official Twitch player is the video source and does not use it.';
  static const String webSessionNeedsAccount =
      'Sign in to your Twitch account in Fushi first, under Account.';
  static const String webSessionNeedsTwitch =
      'Turn Twitch on and add its Client ID first, above.';
  static const String webSessionChecking = 'Checking for a saved web session…';
  static const String webSessionUnknown =
      'Not known yet: Twitch has to start before Fushi can tell whether a web '
      'session is saved.';
  static const String webSessionCheck = 'Check web session';
  static const String webSessionSignIn = 'Sign in on twitch.tv';
  static const String webSessionRemove = 'Remove web session';
  static const String webSessionRemoveSaved = 'Remove any saved session';
  static const String webSessionRemoveNote =
      'Removing it deletes it from this device. It does not sign you out on '
      'Twitch’s side.';

  /// Also after removing a session nobody could tell was there.
  static const String webSessionRemoved =
      'No web session is saved on this device any more.';
  static const String webSessionRefused =
      'Twitch refused your web session, so Fushi removed it. Streams play '
      'without it. Sign in again to keep using it.';

  static const String webSessionConfirmTitle = 'Sign in on twitch.tv?';
  static const String webSessionConfirmBody =
      'Twitch’s own sign-in page opens in Fushi’s built-in browser.\n\n'
      'Any twitch.tv sign-in already in that browser ends: its twitch.tv '
      'cookies are deleted now, and again after you sign in.\n\n'
      'Fushi sends the new session only to Twitch: to check that it is your '
      'account, and to ask for streams, videos and clips. You can remove it at '
      'any time.';
  static const String webSessionConfirm = 'Continue';
  static const String webSessionConfirmCancel = 'Not now';

  static const String webSignInLinked =
      'Signed in. Fushi now asks Twitch for streams as your account.';

  /// The sign-in may still be in the browser. The next start of the app tries
  /// again, which is only so for the clean-up after the page.
  static const String webSignInNotCleared =
      'Fushi could not confirm that the twitch.tv sign-in was deleted from its '
      'built-in browser, so the session was not used. The next time Fushi '
      'starts, it tries to delete it again.';

  /// The clean-up before the page failed, so there was no page.
  static const String webSignInNotOpened =
      'Fushi could not delete the twitch.tv cookies that were already in its '
      'built-in browser, so the sign-in page was not opened.';

  static String webSignInCookiesLeft(int count) => count == 1
      ? 'One twitch.tv cookie that is not the sign-in could not be deleted '
            'from the browser.'
      : '$count twitch.tv cookies that are not the sign-in could not be '
            'deleted from the browser.';

  /// Which step stopped and why, for a report.
  static String webSignInWhere(String step, String code) => '($step: $code)';

  /// Why signing in on twitch.tv added nothing. Some codes mean something else
  /// here than in [errorFor], which explains the rest.
  static String webSignInFailure(String code) => switch (code) {
    'official_player' =>
      'The official Twitch player is the video source, which cannot use a web '
          'session. Choose another one first.',
    'signed_out' => 'Sign in to your Twitch account in Fushi first.',
    // Another sign-in, or a worker that is still closing.
    'busy' =>
      'Another twitch.tv sign-in is open, or Twitch is still restarting in '
          'Fushi. Try again in a moment.',
    'browser_unavailable' =>
      'Fushi’s built-in browser is not available on this device.',
    'cancelled' => 'Sign-in cancelled. Nothing was added.',
    'cancelled_before_load' =>
      'The page was closed before it had loaded. Nothing was added.',
    'page_load_failed' =>
      'Twitch’s sign-in page did not load. Nothing was added.',
    'page_crashed' =>
      'The built-in browser stopped while the page was open. Nothing was '
          'added.',
    'page_failed' =>
      'The sign-in page could not be used in the built-in browser. Nothing was '
          'added.',
    'token_missing' =>
      'The page closed, but it left no twitch.tv sign-in to use.',
    'token_unusable' =>
      'The twitch.tv sign-in has a form Fushi does not know, so it was not '
          'used.',
    'account_mismatch' =>
      'You signed in on twitch.tv with another account than the one in Fushi. '
          'Nothing was added.',
    'authorization_required' =>
      'Your Twitch sign-in in Fushi or the video source changed meanwhile. '
          'Nothing was added.',
    'unauthorized' =>
      'Twitch did not accept the new web session. Nothing was added.',
    'worker_crashed' =>
      'Twitch stopped in Fushi before the session was saved. Nothing was '
          'added.',
    'storage' =>
      'This device’s secure storage did not take the session, so it was not '
          'kept.',
    'internal' => 'The sign-in could not be finished. Nothing was added.',
    _ => errorFor(code),
  };

  // ── emote picker ─────────────────────────────────────────────────────────

  static const String emotes = 'Emotes';
  static const String emotesKeyboard = 'Keyboard';
  static const String emotesNone = 'No emotes here';
  static const String emotesNoMatches = 'No emotes found';
  static const String emotesYours = 'Your emotes';
  static const String emotesChannel = 'This channel';
  static const String emotesChannelLocked = 'This channel, not unlocked';
  static const String emotesGlobal = 'Global';
  static const String emotesFailed = 'Not all Twitch emotes could be loaded.';

  /// The sign-in is from before Fushi asked for `user:read:emotes`. The settings
  /// offer signing in only to someone who is signed out.
  static const String emotesNeedSignIn =
      'To see the emotes you have from subscriptions, sign out of Twitch and '
      'sign in again.';
  static const String emotesSignIn = 'Twitch settings';

  // ── official embedded player & fallback ──────────────────────────────────

  static const String embedToggleChat = 'Toggle live chat';
  static const String embedReload = 'Reload player';
  static const String embedOpenExternal = 'Open on Twitch';
  static const String embedRetry = 'Retry';
  static const String embedInvalidChannel = 'This channel name is not valid.';

  /// Shown over the player when the chosen proxy or endpoints did not answer and
  /// Twitch itself is playing instead.
  static String takeoverNotice({required bool customEndpoint}) => customEndpoint
      ? 'Your endpoints did not answer — playing straight from Twitch.'
      : 'The proxy did not answer — playing straight from Twitch.';

  /// Shown over the player when Twitch refused the user's web session.
  static const String webSessionRejectedNotice =
      'Twitch refused your web session, so it was removed. Playing without it; '
      'sign in again in Twitch settings.';

  /// Shown over the player when the request with the web session failed and the
  /// one without it did not. The session is kept.
  static const String webSessionIntegrityNotice =
      'Twitch asked for an integrity check — playing without your web session '
      'this time.';
  static const String webSessionFailedNotice =
      'Your web session did not work this time — playing without it.';

  /// The notice shown with the official player after a source failed.
  /// [fromTwitch] names Twitch's own stream as what failed, instead of the
  /// proxy or custom endpoint.
  static String fallbackNotice({
    required bool customEndpoint,
    String? errorCode,
    int? httpStatus,
    bool fromTwitch = false,
    bool recording = false,
  }) {
    final String target = customEndpoint ? 'custom endpoint' : 'proxy';
    // The failing source as the sentence's subject and as its object.
    final String subject = fromTwitch
        ? 'Twitch’s direct stream'
        : 'The $target';
    final String object = fromTwitch ? 'Twitch’s direct stream' : 'the $target';
    return switch (errorCode) {
      'integrity_required' =>
        'Twitch asked for an integrity check — using the official Twitch '
            'player.',
      'direct_unavailable' =>
        'Twitch’s direct stream did not answer as expected — using the '
            'official Twitch player.',
      'authorization_required' =>
        'Playing straight from Twitch is switched off — using the official '
            'Twitch player.',
      'forbidden' =>
        '$subject blocked this request (HTTP ${httpStatus ?? 403} — '
            '${recording ? 'it may be for subscribers only, or ' : 'may be '}'
            'blocked in your region) — using the official Twitch player.',
      'timeout' => '$subject timed out — using the official Twitch player.',
      'network' =>
        'Network error reaching $object — using the official Twitch player.',
      'playlist_invalid' || 'malformed' =>
        '$subject returned an invalid playlist — using the official Twitch '
            'player.',
      'server_error' =>
        httpStatus != null
            ? '$subject returned a server error (HTTP $httpStatus) — using '
                  'the official Twitch player.'
            : '$subject returned a server error — using the official Twitch '
                  'player.',
      'http_status' =>
        httpStatus != null
            ? '$subject returned HTTP $httpStatus — using the official '
                  'Twitch player.'
            : '$subject rejected the request — using the official Twitch '
                  'player.',
      'rate_limited' =>
        '$subject rate-limited this request — using the official Twitch '
            'player.',
      'response_too_large' =>
        '$subject returned an oversized response — using the official '
            'Twitch player.',
      'redirect_blocked' || 'insecure_url' =>
        '$subject redirected to an unsafe address — using the official '
            'Twitch player.',
      'circuit_open' =>
        '$subject is cooling down after failures — using the official '
            'Twitch player.',
      'blocked_by_filter' =>
        'The request filter blocked $object — using the official Twitch '
            'player.',
      'not_found' =>
        '$subject could not find this '
            '${recording ? 'video or clip' : 'channel'} — using the official '
            'Twitch player.',
      'no_endpoint' =>
        'No $target is configured — using the official Twitch player.',
      'invalid_source' =>
        '$subject returned an unusable stream — using the official Twitch '
            'player.',
      'configuration_required' =>
        'The Twitch settings could not be applied — using the official Twitch '
            'player.',
      _ => '$subject is unavailable — using the official Twitch player.',
    };
  }

  // ── custom endpoints ─────────────────────────────────────────────────────

  static const String resolverSection = 'Custom endpoints';
  static const String resolverHint =
      'Optional HTTPS servers you provide. Only the channel name is sent — '
      'never your Twitch sign-in or cookies.';
  static const String endpointsEmpty = 'No endpoint profiles yet.';
  static const String endpointAdd = 'Add profile';
  static const String endpointEdit = 'Edit';
  static const String endpointDelete = 'Delete';
  static const String endpointSave = 'Save profile';
  static const String endpointCancel = 'Cancel';
  static const String endpointNeedsAttention =
      'Needs attention: not applied until fixed.';
  static const String endpointDisabledTag = 'Off';
  static const String endpointSaveFailed =
      'The profile could not be saved to the secure storage.';
  static const String endpointStorageUnreadable =
      'The secure storage could not be read, so profiles cannot be edited.';
  static const String endpointUrlHelp =
      r'A base address such as https://host, or a template that contains '
      r'$channelName (or {channelName}) where the channel goes. Only https '
      r'is accepted. The address is stored in the secure storage and never '
      r'shown in full.';
  static const String endpointSaved = 'Profile saved';
  static const String endpointDeleted = 'Profile deleted';
  static const String endpointDeleteConfirm = 'Delete it';
  static const String endpointKeep = 'Keep it';
  static const String endpointLimit = 'Profile limit reached';
  static const String endpointNumberInvalid = 'Enter a whole number.';
  static const String endpointHeadersInvalid =
      'Write each header on its own line as Name: value.';
  static const String endpointUrlHint = 'https://…';
  static const String endpointInsertPlaceholder = 'Insert the channel:';
  static const String endpointRemoveHealth = 'Remove the health address';
  static const String endpointKeepHealth = 'Keep the health address';
  static const String placeholderDollar = r'$channelName';
  static const String placeholderBrace = '{channelName}';

  /// The hint of the address field while editing: the saved address is never
  /// shown again, only its host.
  static String endpointKeepAddress(String host) => host.isEmpty
      ? 'Leave empty to keep the saved address'
      : 'Leave empty to keep the saved address ($host)';

  /// The second line of a profile card (the host, never the full address).
  static String profileSummary(String where, int priority) =>
      '$where · priority $priority';
  static const String fieldId = 'Identifier';
  static const String fieldName = 'Name (optional)';
  static const String fieldUrl = 'Address';
  static const String fieldPriority = 'Priority (lower first)';
  static const String fieldTimeout = 'Connect timeout (ms)';
  static const String fieldHealthUrl = 'Health check address (optional)';
  static const String fieldHeaders =
      'Headers (optional, one Name: value per line)';
  static const String fieldHeadersHint =
      'Allowed: User-Agent, Referer, Origin, Accept-Language.';
  static const String fieldEnabled = 'Enabled';

  // ── routing ──────────────────────────────────────────────────────────────

  static const String policySection = 'Routing';
  static const String policySelected = 'Preferred profile';
  static const String policyByPriority = 'By priority';
  static const String policyAutoFailover = 'Fail over automatically';
  static const String policyAutoFailoverHint =
      'Try the next profile when the preferred one fails.';
  static const String policyRetries = 'Retries per profile';
  static const String policyFailureThreshold = 'Failures before cooling down';
  static const String policyCooldown = 'Cool-down';
  static const String policyHealthInterval = 'Periodic health check';
  static const String policyHealthIntervalHint =
      'Off checks only when you ask; otherwise every 5 seconds to 1 hour.';
  static const String policySaved = 'Routing saved';
  static const String policyApply = 'Apply routing';
  static const String policyReset = 'Reset';
  static const String policyDirty =
      'These changes are not applied yet. Apply routing to use them.';

  /// A duration in the largest whole unit: `30 s`, `5 min`.
  static String durationLabel(int ms) {
    if (ms <= 0) return '0 s';
    if (ms < 1000) return '$ms ms';
    if (ms % 60000 == 0) return '${ms ~/ 60000} min';
    if (ms % 1000 == 0) return '${ms ~/ 1000} s';
    return '${(ms / 1000).toStringAsFixed(1)} s';
  }

  /// The periodic health check interval; 0 is off.
  static String healthIntervalLabel(int ms) =>
      ms <= 0 ? 'Off' : durationLabel(ms);

  // ── health ───────────────────────────────────────────────────────────────

  static const String healthSection = 'Health';
  static const String healthCheck = 'Check now';
  static const String healthNone = 'No endpoint has been checked yet.';
  static const String healthNoEndpoints =
      'Pick a proxy server or a custom endpoint as the video source to check '
      'its health.';
  static const String healthOfficialActive =
      'Using the official Twitch player. Switch video source to a proxy or '
      'custom endpoint to check endpoint health.';
  static const String healthNotChecked =
      'Not checked yet. Check now asks every profile that has a health '
      'address.';
  static const String healthChecking = 'Checking…';

  static String cooldownRemaining(int seconds) =>
      'Cooling down for $seconds more seconds';

  static String healthState(String state) => switch (state) {
    'healthy' => 'Healthy',
    'degraded' => 'Degraded',
    'cooling_down' || 'open' => 'Cooling down',
    'disabled' => 'Off',
    'unknown' => 'Not checked',
    _ => state.isEmpty ? 'Not checked' : state,
  };

  static String healthDetail({
    required int successes,
    required int failures,
    int? latencyMs,
    String? lastError,
  }) {
    final List<String> parts = <String>[
      '$successes ok / $failures failed',
      if (latencyMs != null) '$latencyMs ms',
      if (lastError != null && lastError.isNotEmpty) errorFor(lastError),
    ];
    return parts.join(' · ');
  }

  // ── request filter ───────────────────────────────────────────────────────

  static const String filterSection = 'Request filter';
  static const String filterHint =
      'Optional. Checks every address the Twitch worker is about to request '
      'against your rules and refuses the ones that match.';
  static const String filterEnable = 'Enable the request filter';
  static const String filterBuiltin = 'Include the built-in domain list';
  static const String filterBlock = 'Block rules (one per line)';
  static const String filterAllow = 'Allow rules (one per line, always win)';
  static const String filterApply = 'Apply rules';
  static const String filterApplied = 'Rules applied';
  static const String filterRefreshStats = 'Refresh statistics';
  static const String filterRulesHelp =
      'A domain (example.com), ||example.com^, *.example.com, or any text '
      'with a "/" to match inside the address. Lines starting with # or ! '
      'are comments.';
  static const String filterStatsNone = 'Start the worker to see statistics.';

  static String filterStats({
    required int blocked,
    required int allowed,
    required int domainRules,
    required int urlRules,
    required int allowRules,
    required int builtinRules,
  }) =>
      '$blocked blocked · $allowed allowed · $domainRules domain, '
      '$urlRules URL, $allowRules allow, $builtinRules built-in rules';

  // ── diagnostics ──────────────────────────────────────────────────────────

  static const String diagnosticsSection = 'Diagnostics';
  static const String transportTitle = 'Event transport';
  static const String transportHint =
      'How chat and health events travel from the native core. Auto uses the '
      'binary lane when the library has it. Applies after restarting the '
      'worker.';
  static const String transportAuto = 'Auto';
  static const String transportBinary = 'Binary only';
  static const String transportJson = 'JSON poll';
  static const String diagnosticsEmpty =
      'Start the worker to see its diagnostics.';
  static const String diagnosticsRefresh = 'Refresh';
  static const String diagnosticsCopy = 'Copy diagnostics';
  static const String diagnosticsCopied = 'Diagnostics copied';

  static String transportLabel(String transport) => switch (transport) {
    'binary' => transportBinary,
    'json' => transportJson,
    _ => transportAuto,
  };

  // ── errors ───────────────────────────────────────────────────────────────

  static const String unexpected = 'unexpected';

  static String errorFor(String code) => switch (code) {
    // Package and library.
    'native' => 'The Twitch native library could not be loaded on this device.',
    'abi' => 'The Twitch native library does not match this version of Fushi.',
    'bridge' => 'The Twitch worker stopped responding.',
    'busy' =>
      'Twitch is still shutting down an earlier worker. Try again in a moment.',
    'storage' => 'The secure storage could not be read or written.',
    'closed' => 'Twitch was closed.',
    'cancelled' => 'The request was cancelled.',
    'not_ready' => 'Twitch is not ready yet.',
    // Network and service.
    'network' => 'Could not reach Twitch. Check your connection.',
    'timeout' => 'Twitch took too long to answer.',
    'unauthorized' => 'Your Twitch session expired. Sign in again.',
    'forbidden' => 'Twitch refused this request for your account.',
    'not_found' => 'Twitch has no such channel or item.',
    'rate_limited' => 'Twitch is limiting requests. Wait a little and retry.',
    'server_error' ||
    'http_status' => 'Twitch had a problem answering. Try again later.',
    'malformed' ||
    'response_too_large' => 'Twitch sent an answer Fushi could not read.',
    'insecure_url' || 'redirect_blocked' =>
      'A request was blocked because its address is unsafe.',
    // Sign-in.
    'not_configured' => 'Add your Twitch Client ID in the Twitch settings.',
    'no_pending_flow' => 'No sign-in is in progress. Start again.',
    'state_mismatch' => 'The sign-in answer did not match the request.',
    'access_denied' => 'The sign-in was refused.',
    'device_code_expired' => 'The sign-in code expired. Start again.',
    'unsupported_by_helix_api' => 'Twitch does not offer this action to apps.',
    // Playback.
    'authorization_required' =>
      'Direct playback is off while the official Twitch player is the video '
          'source.',
    'direct_unavailable' =>
      'Twitch’s direct stream did not answer as expected. Use a proxy or the '
          'official Twitch player.',
    'integrity_required' =>
      'Twitch asked for an integrity check, which Fushi cannot pass. Use a '
          'proxy or the official Twitch player.',
    'invalid_channel' => 'That is not a valid Twitch channel name.',
    'invalid_profile' =>
      'An endpoint profile is not valid. Check it in the Twitch settings.',
    'too_many_profiles' =>
      'At most $kTwitchMaxEndpointProfiles profiles can be kept.',
    'no_endpoint' =>
      'No custom endpoint is enabled. Add one in Twitch settings or use the '
          'official player.',
    'circuit_open' =>
      'Every live resolver is cooling down after failures. Try again soon.',
    'endpoint_failed' => 'The live resolver did not return a stream.',
    'unsupported_kind' ||
    'playlist_invalid' => 'The resolver returned something Fushi cannot play.',
    'configuration_required' =>
      'Check the Twitch settings and restart the provider.',
    'invalid_source' => 'The resolver returned a source that is not allowed.',
    'blocked_by_filter' => 'The request filter blocked this address.',
    'not_joined' => 'Chat is not connected.',
    // Hub.
    'unavailable' => 'Twitch is not available in this build.',
    'disabled' => 'Twitch is turned off in the settings.',
    'client_id_missing' => 'Add your Twitch Client ID in the Twitch settings.',
    'not_attached' => 'Twitch is not set up yet.',
    'crashed' =>
      'The Twitch worker stopped. Restart it from the Twitch settings.',
    _ => 'Something went wrong with Twitch.',
  };

  // ── endpoint validation ──────────────────────────────────────────────────

  static String endpointIssue(TwitchEndpointIssue issue) => switch (issue) {
    TwitchEndpointIssue.idEmpty => 'Give the profile an identifier.',
    TwitchEndpointIssue.idInvalid =>
      'The identifier may only use letters, digits, "_", "." and "-" '
          '(up to $kTwitchEndpointIdMaxLength characters).',
    TwitchEndpointIssue.idDuplicate =>
      'Another profile already uses this identifier.',
    TwitchEndpointIssue.nameTooLong =>
      'The name is too long or has control characters.',
    TwitchEndpointIssue.urlEmpty => 'Enter the resolver address.',
    TwitchEndpointIssue.urlTooLong => 'The address is too long.',
    TwitchEndpointIssue.urlInvalid => 'This is not a valid address.',
    TwitchEndpointIssue.urlNotHttps => 'Only https:// addresses are accepted.',
    TwitchEndpointIssue.urlHasCredentials =>
      'Do not put a user name or password in the address.',
    TwitchEndpointIssue.urlHasFragment => 'Remove the part after "#".',
    TwitchEndpointIssue.urlQueryWithoutTemplate =>
      r'A base address cannot have a query. Use a template with $channelName '
          'instead.',
    TwitchEndpointIssue.urlTemplateInHost =>
      'The channel placeholder cannot be part of the host name.',
    TwitchEndpointIssue.healthUrlInvalid =>
      'The health check address must be a plain https:// address.',
    TwitchEndpointIssue.timeoutOutOfRange =>
      'The timeout must be between $kTwitchEndpointMinTimeoutMs and '
          '$kTwitchEndpointMaxTimeoutMs ms.',
    TwitchEndpointIssue.priorityOutOfRange =>
      'The priority must be between -$kTwitchEndpointPriorityLimit and '
          '$kTwitchEndpointPriorityLimit.',
    TwitchEndpointIssue.headerNotAllowed =>
      'Only User-Agent, Referer, Origin and Accept-Language headers are '
          'allowed.',
    TwitchEndpointIssue.headerValueInvalid =>
      'A header value is empty, too long or has control characters.',
    TwitchEndpointIssue.tooManyProfiles =>
      'At most $kTwitchMaxEndpointProfiles profiles can be kept.',
  };
}

/// Text for [error] that carries no value: the short error code mapped to an
/// actionable sentence. Never includes a message, URL or token.
String describeTwitchError(Object error) {
  if (error is TwitchHubFailure) return TwitchText.errorFor(error.displayCode);
  if (error is TwitchException) return TwitchText.errorFor(error.code);
  return TwitchText.errorFor(TwitchText.unexpected);
}

/// Anything with a short code the UI can show (implemented by the hub's
/// exception, so this file does not import the hub).
abstract interface class TwitchHubFailure {
  /// The code whose text explains the failure best: the underlying native code
  /// when there is one, else the hub's own.
  String get displayCode;
}
