import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

sealed class NativeLaunchEvent {
  const NativeLaunchEvent();
}

class IncomingFileEvent extends NativeLaunchEvent {
  const IncomingFileEvent(this.path);
  final String path;
}

class UrlActionEvent extends NativeLaunchEvent {
  const UrlActionEvent(this.action, {this.bundleId});
  final String action;
  final String? bundleId;
}

abstract interface class NativeBridge {
  Stream<NativeLaunchEvent> get events;
  void setBackgroundRefreshHandler(Future<bool> Function(String kind)? handler);
  Future<void> scheduleBackgroundRefresh({
    required bool enabled,
    required int earliestSeconds,
  });
  Future<void> initializeAndConsumePending();
  Future<String?> getSelfBundlePath();
  Future<String?> pickFileFromFiles();
  Future<bool> exportFileToFiles(String sourcePath);
  void dispose();
}

class NativeBridgeService implements NativeBridge {
  static const _channel = MethodChannel('com.ndk.ipa_auto_sign/native');

  final _eventsController = StreamController<NativeLaunchEvent>.broadcast();
  Future<bool> Function(String kind)? _backgroundHandler;

  @override
  Stream<NativeLaunchEvent> get events => _eventsController.stream;

  @override
  void setBackgroundRefreshHandler(Future<bool> Function(String kind)? handler) {
    _backgroundHandler = handler;
  }

  @override
  Future<void> initializeAndConsumePending() async {
    if (!Platform.isIOS) return;
    _channel.setMethodCallHandler(_onMethodCall);
    try {
      final pending = await _channel.invokeMethod<List<dynamic>>(
        'consumePendingLaunchEvents',
      );
      if (pending != null) {
        for (final raw in pending) {
          if (raw is Map) {
            _emitNativePayload(Map<String, dynamic>.from(raw));
          }
        }
      }
    } on MissingPluginException {
      // Safe no-op in tests or unsupported platforms.
    }
  }

  @override
  Future<void> scheduleBackgroundRefresh({
    required bool enabled,
    required int earliestSeconds,
  }) async {
    if (!Platform.isIOS) return;
    try {
      await _channel.invokeMethod<bool>('scheduleBackgroundRefresh', {
        'enabled': enabled,
        'earliestSeconds': earliestSeconds,
      });
    } on MissingPluginException {
      // Safe no-op in tests or unsupported platforms.
    }
  }

  @override
  Future<String?> getSelfBundlePath() async {
    if (!Platform.isIOS) return null;
    try {
      final info = await _channel.invokeMapMethod<String, dynamic>('getSelfBundleInfo');
      return info?['bundlePath'] as String?;
    } on MissingPluginException {
      return null;
    }
  }

  @override
  Future<String?> pickFileFromFiles() async {
    if (!Platform.isIOS) return null;
    try {
      return await _channel.invokeMethod<String>('pickFileFromFiles');
    } on MissingPluginException {
      return null;
    }
  }

  @override
  Future<bool> exportFileToFiles(String sourcePath) async {
    if (!Platform.isIOS) return false;
    try {
      final res = await _channel.invokeMethod<bool>('exportFileToFiles', {
        'sourcePath': sourcePath,
      });
      return res ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<dynamic> _onMethodCall(MethodCall call) async {
    switch (call.method) {
      case 'onNativeEvent':
        if (call.arguments is Map) {
          _emitNativePayload(Map<String, dynamic>.from(call.arguments as Map));
        }
        return true;
      case 'onBackgroundRefreshTriggered':
        final args = call.arguments is Map
            ? Map<String, dynamic>.from(call.arguments as Map)
            : const <String, dynamic>{};
        final kind = (args['kind'] as String?) ?? 'refresh';
        if (_backgroundHandler == null) return false;
        return await _backgroundHandler!(kind);
      default:
        return null;
    }
  }

  void _emitNativePayload(Map<String, dynamic> map) {
    final type = map['type'] as String?;
    if (type == 'file') {
      final path = map['path'] as String?;
      if (path != null && path.isNotEmpty) {
        _eventsController.add(IncomingFileEvent(path));
      }
    } else if (type == 'url') {
      final action = map['action'] as String?;
      if (action != null && action.isNotEmpty) {
        _eventsController.add(
          UrlActionEvent(action, bundleId: map['bundleId'] as String?),
        );
      }
    }
  }

  @override
  void dispose() {
    _eventsController.close();
  }
}
