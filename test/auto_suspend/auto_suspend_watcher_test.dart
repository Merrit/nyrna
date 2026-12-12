import 'package:mockito/annotations.dart';
import 'package:mockito/mockito.dart';
import 'package:nyrna/auto_suspend/auto_suspend_watcher.dart';
import 'package:nyrna/logs/logs.dart';
import 'package:nyrna/native_platform/native_platform.dart';
import 'package:nyrna/storage/storage_repository.dart';
import 'package:test/test.dart';

@GenerateNiceMocks(<MockSpec>[
  MockSpec<NativePlatform>(),
  MockSpec<ProcessRepository>(),
  MockSpec<StorageRepository>(),
])
import 'auto_suspend_watcher_test.mocks.dart';

const gameWindow = Window(
  id: '1001',
  process: Process(executable: 'game', pid: 5000, status: ProcessStatus.unknown),
  title: 'Some Game',
);

const browserWindow = Window(
  id: '2002',
  process: Process(
    executable: 'firefox-bin',
    pid: 6000,
    status: ProcessStatus.unknown,
  ),
  title: 'Firefox',
);

final nativePlatform = MockNativePlatform();
final processRepository = MockProcessRepository();
final storage = MockStorageRepository();

/// Simulated process states, keyed by pid.
final Map<int, ProcessStatus> statuses = {};

/// The window the fake platform reports as focused.
Window? focused;

late DateTime now;
late int notifications;

AutoSuspendWatcher buildWatcher({Duration gracePeriod = Duration.zero}) {
  return AutoSuspendWatcher(
    nativePlatform: nativePlatform,
    processRepository: processRepository,
    storage: storage,
    // Long interval so the real timer never fires during a test; we drive
    // the watcher by calling tick() directly.
    pollInterval: const Duration(hours: 1),
    gracePeriod: gracePeriod,
    now: () => now,
    onProcessStatusChanged: () async => notifications++,
  );
}

void main() {
  setUpAll(() async {
    await LoggingManager.initialize(verbose: false);
  });

  late AutoSuspendWatcher watcher;

  setUp(() async {
    reset(nativePlatform);
    reset(processRepository);
    reset(storage);

    statuses
      ..clear()
      ..[gameWindow.process.pid] = ProcessStatus.normal
      ..[browserWindow.process.pid] = ProcessStatus.normal;
    focused = null;
    now = DateTime(2026);
    notifications = 0;

    when(nativePlatform.checkActiveWindow()).thenAnswer((_) async {});
    when(nativePlatform.activeWindow).thenAnswer((_) => focused);

    when(processRepository.getProcessStatus(any)).thenAnswer(
      (inv) async =>
          statuses[inv.positionalArguments.first as int] ?? ProcessStatus.unknown,
    );
    when(processRepository.suspend(any)).thenAnswer((inv) async {
      statuses[inv.positionalArguments.first as int] = ProcessStatus.suspended;
      return true;
    });
    when(processRepository.resume(any)).thenAnswer((inv) async {
      statuses[inv.positionalArguments.first as int] = ProcessStatus.normal;
      return true;
    });

    when(
      storage.getValue(AutoSuspendWatcher.storageKey),
    ).thenAnswer((_) async => <String>['game']);

    watcher = buildWatcher();
    await watcher.initialize();
  });

  tearDown(() async {
    await watcher.dispose();
  });

  test('loads marked executables from storage', () {
    expect(watcher.markedExecutables, {'game'});
    expect(watcher.isMarked('game'), isTrue);
    expect(watcher.isMarked('firefox-bin'), isFalse);
  });

  test('suspends a marked app when focus moves to another window', () async {
    focused = gameWindow;
    await watcher.tick();
    verifyNever(processRepository.suspend(any));

    focused = browserWindow;
    await watcher.tick();

    verify(processRepository.suspend(gameWindow.process.pid)).called(1);
    expect(watcher.autoSuspendedPids, {gameWindow.process.pid});
    expect(notifications, 1);
  });

  test('suspends a marked app when nothing has focus (minimized)', () async {
    focused = gameWindow;
    await watcher.tick();

    // X11 throws when no window is focused.
    when(nativePlatform.checkActiveWindow()).thenThrow(Exception('No window'));
    await watcher.tick();

    verify(processRepository.suspend(gameWindow.process.pid)).called(1);
  });

  test('treats a pid of 0 as nothing focused', () async {
    focused = gameWindow;
    await watcher.tick();

    focused = const Window(
      id: '0',
      process: Process(executable: '', pid: 0, status: ProcessStatus.unknown),
      title: '',
    );
    await watcher.tick();

    verify(processRepository.suspend(gameWindow.process.pid)).called(1);
    verifyNever(processRepository.suspend(0));
  });

  test('does not resume the app when its window regains focus', () async {
    focused = gameWindow;
    await watcher.tick();
    focused = browserWindow;
    await watcher.tick();
    expect(statuses[gameWindow.process.pid], ProcessStatus.suspended);

    focused = gameWindow;
    await watcher.tick();

    verifyNever(processRepository.resume(any));
    expect(statuses[gameWindow.process.pid], ProcessStatus.suspended);
    expect(watcher.autoSuspendedPids, {gameWindow.process.pid});
  });

  test('re-suspends after the user resumes it and leaves again', () async {
    focused = gameWindow;
    await watcher.tick();
    focused = browserWindow;
    await watcher.tick();

    // User resumes it manually (Nyrna tile / hotkey), uses it, then leaves.
    statuses[gameWindow.process.pid] = ProcessStatus.normal;
    focused = gameWindow;
    await watcher.tick();
    focused = browserWindow;
    await watcher.tick();

    verify(processRepository.suspend(gameWindow.process.pid)).called(2);
  });

  test('waits for the grace period before suspending', () async {
    await watcher.dispose();
    watcher = buildWatcher(gracePeriod: const Duration(seconds: 2));
    await watcher.initialize();

    focused = gameWindow;
    await watcher.tick();

    focused = browserWindow;
    await watcher.tick();
    now = now.add(const Duration(seconds: 1));
    await watcher.tick();
    verifyNever(processRepository.suspend(any));

    now = now.add(const Duration(seconds: 1));
    await watcher.tick();
    verify(processRepository.suspend(gameWindow.process.pid)).called(1);
  });

  test('returning within the grace period cancels the suspend', () async {
    await watcher.dispose();
    watcher = buildWatcher(gracePeriod: const Duration(seconds: 2));
    await watcher.initialize();

    focused = gameWindow;
    await watcher.tick();
    focused = browserWindow;
    await watcher.tick();
    now = now.add(const Duration(seconds: 1));

    focused = gameWindow;
    await watcher.tick();
    now = now.add(const Duration(seconds: 5));
    await watcher.tick();

    verifyNever(processRepository.suspend(any));
  });

  test('does not touch apps that are not marked', () async {
    focused = browserWindow;
    await watcher.tick();
    focused = gameWindow;
    await watcher.tick();

    verifyNever(processRepository.suspend(browserWindow.process.pid));
  });

  test('does not claim a process the user already suspended', () async {
    focused = gameWindow;
    await watcher.tick();

    statuses[gameWindow.process.pid] = ProcessStatus.suspended;
    focused = browserWindow;
    await watcher.tick();

    verifyNever(processRepository.suspend(any));
    expect(watcher.autoSuspendedPids, isEmpty);

    // Unmarking must not resume something the user suspended.
    await watcher.setMarked('game', false);
    verifyNever(processRepository.resume(any));
  });

  test('setMarked persists to storage', () async {
    await watcher.setMarked('firefox-bin', true);

    verify(
      storage.saveValue(
        key: AutoSuspendWatcher.storageKey,
        value: argThat(unorderedEquals(['game', 'firefox-bin']), named: 'value'),
      ),
    ).called(1);
    expect(watcher.isMarked('firefox-bin'), isTrue);
  });

  test('unmarking resumes processes it auto-suspended', () async {
    focused = gameWindow;
    await watcher.tick();
    focused = browserWindow;
    await watcher.tick();
    expect(statuses[gameWindow.process.pid], ProcessStatus.suspended);

    await watcher.setMarked('game', false);

    verify(processRepository.resume(gameWindow.process.pid)).called(1);
    expect(watcher.isMarked('game'), isFalse);
    expect(watcher.autoSuspendedPids, isEmpty);
  });

  test('dispose resumes everything it auto-suspended', () async {
    focused = gameWindow;
    await watcher.tick();
    focused = browserWindow;
    await watcher.tick();

    await watcher.dispose();

    verify(processRepository.resume(gameWindow.process.pid)).called(1);
    expect(statuses[gameWindow.process.pid], ProcessStatus.normal);
  });
}
