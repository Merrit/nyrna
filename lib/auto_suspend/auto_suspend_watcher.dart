import 'dart:async';

import 'package:flutter/foundation.dart';

import '../logs/logs.dart';
import '../native_platform/native_platform.dart';
import '../storage/storage_repository.dart';

/// Automatically suspends applications the user has marked for auto-suspend
/// once their window loses focus (minimized, alt-tabbed away from, etc.).
///
/// Suspended apps are resumed the usual way (clicking them in Nyrna or the
/// hotkey). Focusing a suspended window does not resume it: on Windows the
/// frozen window is replaced by a "ghost" window owned by another process, so
/// refocusing can't be detected reliably.
///
/// Applications are marked by executable name, the same way favorites are, so
/// the choice persists across restarts and applies to every instance.
///
/// Focus is detected by polling the active window every [pollInterval]. A
/// process is only suspended after its window has been out of focus for at
/// least [gracePeriod], so quickly cycling through windows with alt-tab does
/// not freeze everything that is passed over.
class AutoSuspendWatcher {
  /// Storage key holding the list of executables marked for auto-suspend.
  static const String storageKey = 'autoSuspend';

  static const Duration defaultPollInterval = Duration(seconds: 1);
  static const Duration defaultGracePeriod = Duration(seconds: 2);

  final NativePlatform _nativePlatform;
  final ProcessRepository _processRepository;
  final StorageRepository _storage;

  /// How often the active window is checked.
  final Duration pollInterval;

  /// How long a window must stay unfocused before its process is suspended.
  final Duration gracePeriod;

  /// Called after the watcher suspended or resumed a process, so the UI can
  /// refresh.
  final Future<void> Function()? onProcessStatusChanged;

  final DateTime Function() _now;

  AutoSuspendWatcher({
    required NativePlatform nativePlatform,
    required ProcessRepository processRepository,
    required StorageRepository storage,
    this.pollInterval = defaultPollInterval,
    this.gracePeriod = defaultGracePeriod,
    this.onProcessStatusChanged,
    @visibleForTesting DateTime Function()? now,
  }) : _nativePlatform = nativePlatform,
       _processRepository = processRepository,
       _storage = storage,
       _now = now ?? DateTime.now;

  final Set<String> _markedExecutables = {};

  /// Executables currently marked for auto-suspend.
  Set<String> get markedExecutables => Set.unmodifiable(_markedExecutables);

  /// Processes of marked executables that have been seen in focus, keyed by
  /// pid. These are the candidates for suspension once they lose focus.
  final Map<int, _TrackedProcess> _tracked = {};

  /// Processes that this watcher suspended (pid -> executable).
  ///
  /// These are resumed when their app is unmarked or Nyrna quits; a process
  /// the user suspended manually is left alone.
  final Map<int, String> _autoSuspended = {};

  /// Pids this watcher has suspended and not yet resumed.
  @visibleForTesting
  Set<int> get autoSuspendedPids => _autoSuspended.keys.toSet();

  Timer? _timer;
  bool _ticking = false;
  bool _lastCheckFailed = false;
  bool _disposed = false;

  /// Load the marked executables from storage and start watching if needed.
  Future<void> initialize() async {
    final stored = await _storage.getValue(storageKey);
    _markedExecutables.clear();
    if (stored is List) _markedExecutables.addAll(stored.whereType<String>());
    log.i('Auto-suspend enabled for: $_markedExecutables');
    _updateTimer();
  }

  bool isMarked(String executable) => _markedExecutables.contains(executable);

  /// Mark or unmark [executable] for auto-suspend.
  ///
  /// Unmarking resumes any of its processes that this watcher had suspended.
  Future<void> setMarked(String executable, bool marked) async {
    if (executable.isEmpty) return;

    if (marked) {
      _markedExecutables.add(executable);
    } else {
      _markedExecutables.remove(executable);
      await _release(executable);
    }

    await _storage.saveValue(
      key: storageKey,
      value: _markedExecutables.toList(),
    );
    _updateTimer();
  }

  /// Stop tracking [executable] and resume anything we suspended for it.
  Future<void> _release(String executable) async {
    _tracked.removeWhere((_, tracked) => tracked.executable == executable);

    final pids = _autoSuspended.entries
        .where((e) => e.value == executable)
        .map((e) => e.key)
        .toList();

    for (final pid in pids) {
      await _resume(pid);
    }

    if (pids.isNotEmpty) await _notifyChanged();
  }

  /// Run the timer only while there is something to do.
  void _updateTimer() {
    final needed =
        !_disposed && (_markedExecutables.isNotEmpty || _autoSuspended.isNotEmpty);

    if (needed && _timer == null) {
      _timer = Timer.periodic(pollInterval, (_) => tick());
    } else if (!needed) {
      _timer?.cancel();
      _timer = null;
      _tracked.clear();
    }
  }

  /// Check the active window once and suspend processes as needed.
  @visibleForTesting
  Future<void> tick() async {
    if (_ticking || _disposed) return;
    _ticking = true;
    try {
      await _tick();
    } catch (e, st) {
      log.e('Auto-suspend check failed', error: e, stackTrace: st);
    } finally {
      _ticking = false;
    }
  }

  Future<void> _tick() async {
    final active = await _fetchActiveWindow();

    // A pid of 0 or less means nothing useful has focus (e.g. the last window
    // was minimized), which counts as every tracked window losing focus.
    final int? activePid = (active != null && active.process.pid > 0)
        ? active.process.pid
        : null;

    bool changed = false;

    if (active != null &&
        activePid != null &&
        _markedExecutables.contains(active.process.executable)) {
      // The marked window is in focus: track it and cancel any pending
      // suspend.
      _tracked[activePid] = _TrackedProcess(active.process.executable);
    }

    final now = _now();
    for (final entry in _tracked.entries.toList()) {
      final pid = entry.key;
      if (pid == activePid) continue;

      final tracked = entry.value;
      tracked.lostFocusAt ??= now;
      if (now.difference(tracked.lostFocusAt!) < gracePeriod) continue;

      _tracked.remove(pid);
      if (await _suspend(pid, tracked.executable)) changed = true;
    }

    if (changed) {
      _updateTimer();
      await _notifyChanged();
    }
  }

  /// Returns the currently focused window, or `null` if nothing has focus or
  /// it could not be determined.
  Future<Window?> _fetchActiveWindow() async {
    // On KDE Wayland the active window is pushed to us by a KWin script on
    // every focus change, so it is always current. Calling checkActiveWindow()
    // there would block for 2 seconds whenever nothing has focus.
    final session = _nativePlatform.sessionType;
    if (session != null &&
        session.displayProtocol == DisplayProtocol.wayland &&
        session.environment == DesktopEnvironment.kde) {
      return _nativePlatform.activeWindow;
    }

    try {
      await _nativePlatform.checkActiveWindow();
      _lastCheckFailed = false;
      return _nativePlatform.activeWindow;
    } catch (e) {
      // On X11 this throws when no window has focus, for example right after
      // the focused window was minimized. Treat that as "nothing focused".
      // Only log the first failure of a run so we don't spam the log.
      if (!_lastCheckFailed) log.t('Auto-suspend: no active window ($e)');
      _lastCheckFailed = true;
      return null;
    }
  }

  Future<bool> _suspend(int pid, String executable) async {
    final status = await _processRepository.getProcessStatus(pid);
    if (status != ProcessStatus.normal) {
      // Already suspended (probably by the user) or the process is gone.
      log.i('Not auto-suspending $executable (pid $pid), status: $status');
      return false;
    }

    log.i('Auto-suspending $executable (pid $pid) because it lost focus.');
    final successful = await _processRepository.suspend(pid);
    if (successful) {
      _autoSuspended[pid] = executable;
    } else {
      log.w('Failed to auto-suspend $executable (pid $pid).');
    }
    return successful;
  }

  Future<void> _resume(int pid) async {
    _autoSuspended.remove(pid);

    final status = await _processRepository.getProcessStatus(pid);
    if (status != ProcessStatus.suspended) return;

    final successful = await _processRepository.resume(pid);
    if (!successful) log.w('Failed to auto-resume pid $pid.');
  }

  Future<void> _notifyChanged() async {
    if (_disposed) return;
    await onProcessStatusChanged?.call();
  }

  /// Stop watching and resume every process this watcher suspended, so
  /// closing Nyrna never leaves auto-suspended apps frozen.
  Future<void> dispose() async {
    _disposed = true;
    _timer?.cancel();
    _timer = null;
    _tracked.clear();

    for (final pid in _autoSuspended.keys.toList()) {
      await _resume(pid);
    }
  }
}

class _TrackedProcess {
  final String executable;

  /// When the process's window lost focus, or `null` while it is focused.
  DateTime? lostFocusAt;

  _TrackedProcess(this.executable);
}
