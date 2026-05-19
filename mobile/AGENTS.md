# Flutter app

This is a Flutter project (Dart). The previous Expo/React Native version is preserved on the `expo-archive` branch.

- Entry point: `lib/main.dart`
- Deps: `web_socket_channel`, `shared_preferences`
- Run: `flutter run` (with an iOS simulator, Android emulator, or attached device)
- Static check: `flutter analyze`

LAN cleartext WebSocket is enabled:
- Android: `android:usesCleartextTraffic="true"` + `INTERNET` permission in `android/app/src/main/AndroidManifest.xml`
- iOS: `NSAllowsLocalNetworking` + `NSLocalNetworkUsageDescription` in `ios/Runner/Info.plist`
