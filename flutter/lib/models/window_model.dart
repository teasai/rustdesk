import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';

import 'model.dart';
import 'platform_model.dart';

class RemoteWindowInfo {
  // The controlled side sends hwnd as a string to avoid precision issues.
  final String hwnd;
  final String title;
  final String exe;
  final int x;
  final int y;
  final int width;
  final int height;

  const RemoteWindowInfo({
    required this.hwnd,
    required this.title,
    required this.exe,
    required this.x,
    required this.y,
    required this.width,
    required this.height,
  });

  factory RemoteWindowInfo.fromJson(Map<String, dynamic> json) {
    return RemoteWindowInfo(
      hwnd: json['hwnd']?.toString() ?? '',
      title: json['title']?.toString() ?? '',
      exe: json['exe']?.toString() ?? '',
      x: int.tryParse(json['x']?.toString() ?? '') ?? 0,
      y: int.tryParse(json['y']?.toString() ?? '') ?? 0,
      width: int.tryParse(json['width']?.toString() ?? '') ?? 0,
      height: int.tryParse(json['height']?.toString() ?? '') ?? 0,
    );
  }
}

/// Window-level capture target selection.
class WindowModel with ChangeNotifier {
  final WeakReference<FFI> parent;

  List<RemoteWindowInfo> _windows = [];
  bool _configured = false;
  String _error = '';
  bool _loading = false;
  String _selectedHwnd = '';
  bool _initialSelectionPending = false;

  List<RemoteWindowInfo> get windows => _windows;
  bool get configured => _configured;
  String get error => _error;
  bool get loading => _loading;
  String get selectedHwnd => _selectedHwnd;
  bool get initialSelectionPending => _initialSelectionPending;

  void startInitialSelection() {
    _initialSelectionPending = true;
    notifyListeners();
  }

  void endInitialSelection() {
    if (!_initialSelectionPending) return;
    _initialSelectionPending = false;
    notifyListeners();
  }

  WindowModel(this.parent);

  /// Ask the controlled side for configured capturable windows.
  /// The result arrives through the `window_list` event.
  Future<void> requestWindowList() async {
    final sessionId = parent.target?.sessionId;
    if (sessionId == null) return;
    _loading = true;
    _error = '';
    notifyListeners();
    await bind.sessionRequestWindowList(sessionId: sessionId);
  }

  void onWindowList(Map<String, dynamic> evt) {
    final dynamic raw = evt['data'];
    if (raw is String) {
      try {
        final dynamic decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          _apply(decoded);
          return;
        }
      } catch (_) {
        _error = 'invalid window list response';
      }
    } else if (raw is Map<String, dynamic>) {
      _apply(raw);
      return;
    }
    _loading = false;
    notifyListeners();
  }

  void _apply(Map<String, dynamic> data) {
    _configured = data['configured'] == true;
    _error = data['error']?.toString() ?? '';
    final dynamic rawWindows = data['windows'];
    _windows = [];
    if (rawWindows is List) {
      for (final item in rawWindows) {
        if (item is Map<String, dynamic>) {
          _windows.add(RemoteWindowInfo.fromJson(item));
        }
      }
    }
    _loading = false;
    notifyListeners();
  }

  Future<void> selectWholeSystem() async {
    final sessionId = parent.target?.sessionId;
    if (sessionId == null) return;
    _selectedHwnd = '';
    _initialSelectionPending = false;
    notifyListeners();
    await bind.sessionSelectWindow(sessionId: sessionId, target: 0, hwnd: 0);
  }

  Future<void> selectWindow(RemoteWindowInfo window) async {
    final sessionId = parent.target?.sessionId;
    if (sessionId == null) return;
    final hwnd = int.tryParse(window.hwnd) ?? 0;
    if (hwnd == 0) return;
    _selectedHwnd = window.hwnd;
    _initialSelectionPending = false;
    notifyListeners();
    await bind.sessionSelectWindow(
        sessionId: sessionId, target: 1, hwnd: hwnd);
  }
}
