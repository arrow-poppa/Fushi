import 'package:flutter/foundation.dart';
import 'package:fushi/src/models/subtab_domain.dart';

/// One-shot programmatic sub-tab switch request triggered by global deep links
/// or app shortcuts.
///
/// Unlike user taps inside a shell, applying a [SubtabNavigationRequest] must
/// NEVER mutate `defaultSubtab` or `lastSubtab` preferences.
class SubtabNavigationRequest {
  const SubtabNavigationRequest({
    required this.domain,
    required this.subtab,
    required this.seq,
  });

  final SubtabDomain domain;

  /// Domain token such as [kSubtabGroupLibrary], [kSubtabGroupStremio],
  /// [kSubtabGroupTwitch], [kSubtabGroupOnline], or [kSubtabWebBrowse].
  final String subtab;

  /// Monotonically increasing sequence number so repeated requests remain
  /// distinguishable.
  final int seq;
}

/// Global notifier listened to by mounted sub-tab shells.
final ValueNotifier<SubtabNavigationRequest?> externalSubtabRequest =
    ValueNotifier<SubtabNavigationRequest?>(null);

final Map<SubtabDomain, String> _pendingInitialSubtabOverrides =
    <SubtabDomain, String>{};

int _subtabRequestSeq = 0;

/// Requests a one-shot switch to [subtab] in [domain].
///
/// Stores the target in [_pendingInitialSubtabOverrides] for shells that have
/// not mounted yet (cold start) and fires [externalSubtabRequest] for shells
/// that are already mounted (warm switch).
void requestExternalSubtab(SubtabDomain domain, String subtab) {
  _pendingInitialSubtabOverrides[domain] = subtab;
  externalSubtabRequest.value = SubtabNavigationRequest(
    domain: domain,
    subtab: subtab,
    seq: ++_subtabRequestSeq,
  );
}

/// Consumes any pending cold-start sub-tab override for [domain].
String? consumePendingSubtabOverride(SubtabDomain domain) =>
    _pendingInitialSubtabOverrides.remove(domain);

/// Clears pending state between tests.
@visibleForTesting
void resetExternalSubtabRequestsForTesting() {
  _pendingInitialSubtabOverrides.clear();
  externalSubtabRequest.value = null;
}
