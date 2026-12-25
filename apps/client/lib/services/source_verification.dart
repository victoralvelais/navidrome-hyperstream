import 'music_provider.dart';

/// A callback is useful only alongside a still-pending native challenge.
/// Never persist or log these short-lived values.
class SourceVerification {
  factory SourceVerification(Object? pending, {required String providerId}) {
    const invalid = SourceException(
      'This provider returned an invalid verification page.',
    );
    if (pending is! Map) throw invalid;
    final sharedOwner = pending['verification_owner'];
    final owner = sharedOwner ?? pending['extension_id'];
    final authUrl = pending['auth_url'];
    final callbackUrl = pending['callback_url'];
    if (owner is! String ||
        owner.isEmpty ||
        (sharedOwner == null && owner != providerId) ||
        authUrl is! String ||
        callbackUrl is! String) {
      throw invalid;
    }
    final auth = Uri.tryParse(authUrl);
    final callback = Uri.tryParse(callbackUrl);
    if (auth == null ||
        callback == null ||
        auth.scheme != 'https' ||
        auth.host.isEmpty ||
        auth.userInfo.isNotEmpty ||
        !isCallback(callback)) {
      throw invalid;
    }
    try {
      final states = callback.queryParametersAll['state'];
      if (states == null || states.length != 1 || states.single.isEmpty) {
        throw invalid;
      }
      return SourceVerification._(owner, auth, callback, states.single);
    } on FormatException {
      throw invalid;
    }
  }

  const SourceVerification._(this.owner, this.auth, this.callback, this.state);

  final String owner, state;
  final Uri auth, callback;

  static bool isCallback(Uri uri) =>
      const ['mornye', 'hyperstream'].contains(uri.scheme) &&
      uri.host == 'session-grant' &&
      uri.userInfo.isEmpty &&
      !uri.hasPort &&
      !uri.hasFragment &&
      (uri.path.isEmpty || uri.path == '/');

  String grant(String input, {required bool manual}) {
    const invalid = SourceException(
      'Paste the verification link or code copied from the verification page.',
    );
    final text = input.trim();
    if (text.isEmpty || text.length > 8192) throw invalid;
    try {
      final uri = Uri.parse(text);
      final Map<String, List<String>> fields;
      if (uri.hasScheme) {
        if (!isCallback(uri) || uri.scheme != callback.scheme) throw invalid;
        fields = uri.queryParametersAll;
      } else if (manual) {
        final query = text.startsWith('?') ? text.substring(1) : text;
        fields = Uri.parse('?$query').queryParametersAll;
      } else {
        throw invalid;
      }
      // Only the gateway's bare field fallback may omit state. A full callback
      // must identify its own attempt, including when pasted manually.
      return _grant(fields, manual: manual && !uri.hasScheme);
    } on FormatException {
      throw invalid;
    }
  }

  String _grant(Map<String, List<String>> fields, {required bool manual}) {
    if (fields.values.any((values) => values.length != 1) ||
        (fields.containsKey('grant') && fields.containsKey('code'))) {
      throw const SourceException(
        'This verification link is invalid. Copy it again.',
      );
    }
    final receivedState = fields['state']?.single;
    if ((!manual && receivedState == null) ||
        (receivedState != null && receivedState != state)) {
      throw const SourceException(
        'This code belongs to a different verification attempt. Open Verify again for this source.',
      );
    }
    final value = fields['grant']?.single ?? fields['code']?.single;
    if (value == null ||
        value.isEmpty ||
        RegExp(r'[\s\x00-\x1f\x7f]').hasMatch(value)) {
      throw const SourceException(
        'Paste the verification link or code copied from the verification page.',
      );
    }
    return value;
  }
}
