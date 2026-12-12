import 'package:freezed_annotation/freezed_annotation.dart';

part 'process.freezed.dart';

/// Current status of a process.
enum ProcessStatus {
  /// The process is running normally.
  // @JsonValue('normal')
  normal,

  /// The process is suspended.
  // @JsonValue('suspended')
  suspended,

  /// The process status is unknown.
  // @JsonValue('unknown')
  unknown,
}

/// Represents a running process on the host system.
@freezed
abstract class Process with _$Process {
  const factory Process({
    /// Name of the executable, for example 'firefox' or 'firefox-bin'.
    required String executable,

    /// Whether the application has been marked as a favorite.
    @Default(false) //
    bool isFavorite,

    /// Whether the application has been marked to be suspended automatically
    /// when its window loses focus (minimized, alt-tabbed away from, etc.).
    @Default(false) //
    bool isAutoSuspend,

    /// The Process ID (PID) of the given process.
    required int pid,

    /// Status will be one of [ProcessStatus.normal],
    /// [ProcessStatus.suspended] or [ProcessStatus.unknown].
    required ProcessStatus status,
  }) = _Process;
}
