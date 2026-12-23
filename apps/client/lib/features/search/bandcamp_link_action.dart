import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

Future<void> openBandcampPage(BuildContext context, Uri uri) async {
  try {
    final mode = await supportsLaunchMode(LaunchMode.inAppBrowserView)
        ? LaunchMode.inAppBrowserView
        : LaunchMode.externalApplication;
    if (!context.mounted) return;
    if (await launchUrl(uri, mode: mode)) return;
  } on Exception {
    // The app may have no browser handler or the platform request may fail.
  }
  if (context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Could not open Bandcamp. Try again.')),
    );
  }
}
