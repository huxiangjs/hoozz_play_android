///
/// Created on 2026/11/23
///
/// Author: Hoozz (huxiangjs@foxmail.com)
///

import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:flutter/services.dart';
import 'package:hoozz_play/core/tcp_crypto.dart';
import 'package:hoozz_play/l10n/app_localizations.dart';
import 'package:hoozz_play/themes/theme.dart';
import 'package:record/record.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _logName = 'va_page';
const String _linkLogName = 'va_link';

// ---------------------------------------------------------------- settings

///
/// Voice Assistant PC-link settings (persisted with shared_preferences).
///
/// [key] is the shared 16-byte AES key of the encrypted link: a 16-ASCII
/// character string, also used verbatim by the PC side (see the server
/// README). The key bytes are its code units — the same convention as the
/// OTA tunnel key (core/ota_update.dart). An empty key means the
/// all-zero default key ([keyBytes]), which the server also uses when
/// started without a config file.
///
class VaSettings extends ChangeNotifier {
  VaSettings({
    this.host = '',
    this.port = 8888,
    this.key = '',
    this.vadEnabled = false,
    this.aecEnabled = true,
    this.sampleRate = 16000,
  });

  static const String _hostKey = 'va_server_host';
  static const String _portKey = 'va_server_port';
  static const String _keyKey = 'va_server_key';
  static const String _vadKey = 'va_vad_enabled';
  static const String _aecKey = 'va_aec_enabled';
  static const String _rateKey = 'va_sample_rate';

  /// The sample rates the UI offers (and the server accepts). Both sides
  /// negotiate one of these via the RATE command.
  static const List<int> rateOptions = <int>[
    8000, 11025, 12000, 16000, 22050, 24000, 32000, 44100, 48000,
  ];

  /// The default capture/playback rate (what every release before the
  /// rate setting used).
  static const int defaultRate = 16000;

  /// The AES key length in bytes (== the number of key characters).
  static const int keyLength = 16;

  String host;
  int port;
  String key;

  /// When enabled the uplink carries speech segments only (VAD type);
  /// when disabled it carries the raw mic stream (at the sample rate).
  bool vadEnabled;

  /// When enabled the mic captures via the platform voice-communication
  /// pre-processor (VOICE_COMMUNICATION source + AEC/NS/AGC effects);
  /// when disabled it falls back to the plain mic source (raw capture).
  /// The native capture config is fixed at stream start, so toggling this
  /// restarts the mic session (see _restartMicSession).
  bool aecEnabled;

  /// Capture/playback sample rate in Hz (one of [rateOptions]). Negotiated
  /// with the server via the RATE command once the key check passes; the
  /// mic, the player and the server's WAV recording all use it. The native
  /// capture config is fixed at stream start, so changing this restarts the
  /// mic session and re-inits the player.
  int sampleRate;

  /// A server is reachable in principle once the host is set (an empty
  /// key is fine — it means the all-zero default).
  bool get isConfigured =>
      host.trim().isNotEmpty &&
      (key.isEmpty || key.length == keyLength);

  /// The 16-byte AES key of the link: the key's code units, or 16 zero
  /// bytes when the key is left empty (the default).
  Uint8List get keyBytes => key.isEmpty
      ? Uint8List(keyLength)
      : Uint8List.fromList(key.codeUnits);

  static Future<VaSettings> load() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final int? savedRate = prefs.getInt(_rateKey);
    return VaSettings(
      host: prefs.getString(_hostKey) ?? '',
      port: prefs.getInt(_portKey) ?? 8888,
      key: prefs.getString(_keyKey) ?? '',
      vadEnabled: prefs.getBool(_vadKey) ?? false,
      aecEnabled: prefs.getBool(_aecKey) ?? true,
      // Fall back to the default for a missing or out-of-range stored rate
      // (keeps the settings dropdown's value always among its items).
      sampleRate: rateOptions.contains(savedRate) ? savedRate! : defaultRate,
    );
  }

  Future<void> save() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setString(_hostKey, host);
    await prefs.setInt(_portKey, port);
    await prefs.setString(_keyKey, key);
    await prefs.setBool(_vadKey, vadEnabled);
    await prefs.setBool(_aecKey, aecEnabled);
    await prefs.setInt(_rateKey, sampleRate);
  }

  /// Notifies listeners that the settings changed. A public wrapper
  /// (ChangeNotifier's notifyListeners is "protected" to the framework).
  void commit() => notifyListeners();
}

// --------------------------------------------------------------- protocol

///
/// The 4-byte visible-character headers that open every plaintext frame of
/// the Voice Assistant link. The direction is no longer part of the
/// protocol: both sides speak the same message types.
///
abstract final class VaHeader {
  /// "CMD" zero-padded to 4 bytes: a command (see [VaCmd]).
  static final Uint8List cmd = Uint8List.fromList([0x43, 0x4D, 0x44, 0x00]);

  /// "DATA": a data payload (see [VaDataType]).
  static final Uint8List data = Uint8List.fromList([0x44, 0x41, 0x54, 0x41]);
}

///
/// Command types (CMD frames, direction-agnostic).
///
abstract final class VaCmd {
  /// Key check: the peer answers with the same TEST. A reply proves the
  /// shared key (no reply => the keys differ and the frames were dropped).
  static const int test = 0x00;

  /// Start recording (app: mic recording starts; server: audio delivery
  /// starts). The server opens a fresh file per BEGIN.
  static const int begin = 0x01;

  /// End the recording.
  static const int end = 0x02;

  /// Discard everything sent after BEGIN: the server stops and deletes the
  /// file (no END is sent after DROP).
  static const int drop = 0x03;

  /// Sample-rate negotiation: the payload (4 bytes, big endian, right
  /// after the type byte) carries the rate in Hz. Sent once the key check
  /// passes, so both sides capture/record/play at the same rate. The
  /// server applies it to the next recording (an open WAV keeps its rate).
  static const int rate = 0x04;
}

///
/// Data types (DATA frames, direction-agnostic).
///
abstract final class VaDataType {
  /// Mono 16-bit LE PCM at the negotiated sample rate (up: mic audio;
  /// down: audio to play). The rate is set by the RATE command.
  static const int pcm = 0x01;

  /// UTF-8 text (reserved — not used yet).
  static const int text = 0x02;
}

// -------------------------------------------------------------------- link

///
/// The encrypted TCP link between the app (client) and the PC (server).
///
/// [TcpCrypto] carries the AES128-CBC frames; every frame's plaintext is
/// exactly [packetSize] bytes — one self-contained message:
///
/// ```
/// CMD frame:  "CMD\0"(4) + type(1) + zero padding       -> 1024
/// DATA frame: "DATA"(4)  + type(1) + payload            -> 1024
/// ```
///
/// Receiving is chunked at 1024 as well, so every read is a complete
/// packet. A frame whose decrypted header is neither "CMD\0" nor "DATA"
/// means the shared key is wrong (the payload is then garbage): it is
/// dropped. The frame length field is in the clear, so framing never
/// desyncs — the two sides simply stop understanding each other.
///
/// The link runs for the lifetime of the Voice Assistant page: [start]
/// begins the connect loop (it keeps retrying every 3 s while the server
/// is unreachable or not configured yet), [stop] tears it down. PCM
/// payloads are delivered to [onAudio] (the app's speaker playback); a
/// received TEST command acks a [sendTest].
///
/// Every time a connection comes up the link automatically runs a key
/// check — it sends TEST and awaits the reply, which proves the shared
/// key (see [keyVerified], [keyChecking], [waitKeyVerified]). The UI only
/// calls the link "connected" once that check has passed.
///
class VaLink extends ChangeNotifier {
  VaLink(this.settings, {required this.onAudio, required this.onText});

  final VaSettings settings;
  final void Function(Uint8List pcm16le) onAudio;
  final void Function(
          String text, bool bold, int colorIdx, bool append)
      onText;

  /// The exact plaintext size of every frame (one message per frame).
  static const int packetSize = 1024;

  /// Max PCM bytes one DATA frame carries: 1024 - 4 (header) - 1 (type)
  /// - 1 (pad byte) = 1018 — 509 s16le samples, kept even so the sample
  /// boundaries stay aligned across packets.
  static const int pcmPayloadSize = packetSize - 5 - 1;

  TcpCrypto? _crypto;
  bool _running = false;

  // Connect-loop generation: [restart]/[stop] bump it so a previous
  // loop (possibly still mid-connect or in its retry sleep) notices it
  // has been superseded and exits without touching the new loop's
  // socket.
  int _loopGeneration = 0;

  /// True while a connection is up and the socket is still open.
  bool get isConnected => _crypto?.isOpen ?? false;

  /// PCM payload bytes sent on the current connection (the uplink audio —
  /// the DATA payloads only, not the wire bytes of the crypto link).
  /// Resets with each new connection.
  int _pcmTxBytes = 0;
  int get pcmTxBytes => _pcmTxBytes;

  /// PCM payload bytes received on the current connection (the downlink
  /// audio). Resets with each new connection.
  int _pcmRxBytes = 0;
  int get pcmRxBytes => _pcmRxBytes;

  /// Frames received with an unrecognizable header on the current
  /// connection (wrong key => garbage payload). Resets with each
  /// connection.
  int _badFrames = 0;
  int get badFrames => _badFrames;

  // ------------------------------------------------------- key verification
  //
  // Every new connection runs an automatic key check (see
  // [_onConnected]): the link sends TEST and awaits the peer's reply — a
  // reply proves the shared key, since the peer only answers frames it can
  // decrypt. "Connected" in the UI means verified; until the check passes
  // the link is up but unproven, and the check/connect failures are
  // surfaced (see [keyChecking], [lastConnectError]).

  bool _keyVerified = false;

  /// True once the current connection answered the automatic TEST (the
  /// shared key is proven). False right after a connect until the check
  /// completes, and after every disconnect.
  bool get keyVerified => _keyVerified && isConnected;

  bool _keyChecking = false;

  /// True while the current connection's automatic TEST is in flight.
  bool get keyChecking => _keyChecking && isConnected;

  /// The reason the most recent connect attempt failed (null while
  /// connected, and once a connection has come up).
  String? _lastConnectError;
  String? get lastConnectError => _lastConnectError;

  // Released when the current connection's key check finishes (or the
  // connection ends — see [_teardown]).
  Completer<bool>? _keyCheckDone;

  // The pending TEST reply (see [sendTest]).
  Completer<bool>? _testAck;

  // Waiters released when a connection comes up (see [waitConnected]).
  final List<Completer<void>> _connectWaiters = [];

  /// Starts the connect loop (a no-op if already running).
  void start() {
    if (_running) return;
    _running = true;
    _spawnLoop();
  }

  /// Tears down the current connection (if any) and, while the link is
  /// started, starts a fresh connect loop — used after the server
  /// settings (host / port / key) changed.
  Future<void> restart() async {
    _loopGeneration++;
    await _teardown();
    if (_running) {
      _spawnLoop();
    }
  }

  /// Stops the link. Any in-flight connect loop exits on its next check
  /// (the generation bump); the current connection is closed now.
  Future<void> stop() async {
    _running = false;
    _loopGeneration++;
    await _teardown();
  }

  // --------------------------------------------------------------- sending

  /// Sends a CMD frame ([type] one of [VaCmd]). An optional [payload] is
  /// placed right after the type byte (only [VaCmd.rate] uses one). Returns
  /// false when not connected (the caller simply drops it).
  Future<bool> sendCmd(int type, {Uint8List? payload}) async {
    final TcpCrypto? crypto = _crypto;
    if (crypto == null || !crypto.isOpen) return false;
    final Uint8List packet = Uint8List(packetSize);
    packet.setRange(0, 4, VaHeader.cmd);
    packet[4] = type;
    if (payload != null) {
      packet.setRange(5, 5 + payload.length, payload);
    }
    return crypto.sendFrame(packet);
  }

  /// Sends the RATE command carrying [sampleRate] (Hz, 4 bytes big endian)
  /// so the peer records/plays at the same rate.
  Future<bool> sendRate(int sampleRate) {
    final Uint8List payload = Uint8List(4);
    ByteData.sublistView(payload).setUint32(0, sampleRate, Endian.big);
    return sendCmd(VaCmd.rate, payload: payload);
  }

  /// Sends one PCM payload (<= [pcmPayloadSize] bytes) as a DATA frame.
  /// Returns false when not connected (the caller simply drops the frame).
  Future<bool> sendPcm(Uint8List pcm) async {
    final TcpCrypto? crypto = _crypto;
    if (crypto == null || !crypto.isOpen || pcm.length > pcmPayloadSize) {
      return false;
    }
    final Uint8List packet = Uint8List(packetSize);
    packet.setRange(0, 4, VaHeader.data);
    packet[4] = VaDataType.pcm;
    packet.setRange(5, 5 + pcm.length, pcm);
    // The last byte stays 0: padding (the receiver truncates odd payloads
    // back to whole samples).
    final bool ok = await crypto.sendFrame(packet);
    if (ok) _pcmTxBytes += pcm.length;
    return ok;
  }

  /// Sends the TEST command and awaits the peer's TEST reply: a reply
  /// proves the shared key (the peer only answers frames it can decrypt).
  /// Returns false when not connected or when no reply arrives in time.
  Future<bool> sendTest({Duration timeout = const Duration(seconds: 3)}) async {
    final TcpCrypto? crypto = _crypto;
    if (crypto == null || !crypto.isOpen) return false;
    final Completer<bool> ack = Completer<bool>();
    _testAck = ack;
    final bool sent = await sendCmd(VaCmd.test);
    if (!sent) {
      if (identical(_testAck, ack)) _testAck = null;
      return false;
    }
    try {
      return await ack.future.timeout(timeout, onTimeout: () => false);
    } finally {
      if (identical(_testAck, ack)) _testAck = null;
    }
  }

  /// Waits until the link is connected (immediately true when it already
  /// is). Returns false when it stays down for [timeout].
  Future<bool> waitConnected(
      {Duration timeout = const Duration(seconds: 5)}) async {
    if (isConnected) return true;
    final Completer<void> waiter = Completer<void>();
    _connectWaiters.add(waiter);
    try {
      await waiter.future.timeout(timeout);
      return isConnected;
    } on TimeoutException {
      return false;
    } finally {
      _connectWaiters.remove(waiter);
    }
  }

  /// Waits for the current connection's automatic key check to finish.
  /// Returns true only when the key is verified; false when the link is
  /// down, the check already failed, or [timeout] elapses.
  Future<bool> waitKeyVerified(
      {Duration timeout = const Duration(seconds: 4)}) async {
    if (keyVerified) return true;
    final Completer<bool>? done = _keyCheckDone;
    if (done == null || done.isCompleted) return false;
    try {
      return await done.future.timeout(timeout);
    } on TimeoutException {
      return false;
    }
  }

  // -------------------------------------------------------------- internals

  void _spawnLoop() {
    final int generation = ++_loopGeneration;
    _connectLoop(generation).catchError((Object e) {
      developer.log('VA link loop error: $e', name: _linkLogName);
    });
  }

  /// The connection just came up: reset the per-connection state, start
  /// the automatic key check, and release the [waitConnected] waiters.
  void _onConnected() {
    _badFrames = 0;
    _pcmTxBytes = 0;
    _pcmRxBytes = 0;
    _testAck = null;
    _keyVerified = false;
    _keyChecking = true;
    _lastConnectError = null;
    _keyCheckDone = Completer<bool>();
    final List<Completer<void>> waiters = List.of(_connectWaiters);
    _connectWaiters.clear();
    for (final w in waiters) {
      if (!w.isCompleted) w.complete();
    }
    _runKeyCheck();
  }

  /// The automatic key check of the current connection: send TEST and wait
  /// for the peer's reply (a wrong-key peer drops the frame and stays
  /// silent, so no reply means the keys differ).
  void _runKeyCheck() async {
    final Completer<bool>? done = _keyCheckDone;
    final bool ok = await sendTest(timeout: const Duration(seconds: 3));
    if (done != null && !done.isCompleted) done.complete(ok);
    if (identical(_keyCheckDone, done)) {
      _keyChecking = false;
      _keyVerified = ok;
      notifyListeners();
    }
    if (ok) {
      // The shared key is confirmed: negotiate the sample rate for this
      // connection. The server stores it and applies it to the next
      // recording (an open WAV keeps the rate it was opened with).
      unawaited(sendRate(settings.sampleRate));
    }
  }

  /// Connects, runs the receive loop, and on any failure waits a bit and
  /// tries again — until [stop]/[restart] supersede it, or until the
  /// settings become usable again.
  Future<void> _connectLoop(int generation) async {
    while (_running && generation == _loopGeneration) {
      final String host = settings.host.trim();
      final int port = settings.port;
      if (host.isEmpty ||
          port <= 0 ||
          port > 65535 ||
          (settings.key.isNotEmpty &&
              settings.key.length != VaSettings.keyLength)) {
        // Not configured yet: poll the settings at a low rate.
        await Future<void>.delayed(const Duration(seconds: 3));
        continue;
      }
      notifyListeners(); // connecting (page derives it: not connected)
      TcpCrypto? crypto;
      try {
        final Socket socket = await Socket.connect(host, port,
            timeout: const Duration(seconds: 5));
        if (generation != _loopGeneration) {
          // A newer loop took over while we were connecting.
          await socket.close();
          return;
        }
        crypto = TcpCrypto(
          socket,
          settings.keyBytes,
          maxFrameSize: packetSize,
        );
        _crypto = crypto;
        _onConnected();
        notifyListeners(); // connected
        developer.log('VA link connected to $host:$port', name: _linkLogName);
        await _receiveLoop(generation, crypto);
      } catch (e) {
        if (crypto != null) {
          _crypto = null;
          await crypto.close();
          developer.log('VA link dropped: $e', name: _linkLogName);
        } else {
          // The connect attempt itself failed (refused / timeout /
          // unreachable): remember why, for the settings status box.
          // Log only when the reason changes — a persistent outage would
          // otherwise print one line per retry (every 3 s).
          final String reason = _connectReason(e);
          if (reason != _lastConnectError) {
            developer.log('VA link connect failed: $reason', name: _linkLogName);
          }
          _lastConnectError = reason;
        }
      }
      if (generation != _loopGeneration) return;
      await _teardown();
      notifyListeners(); // disconnected
      await Future<void>.delayed(const Duration(seconds: 3));
    }
  }

  /// Reads encrypted frames until the socket closes or the loop is
  /// superseded. A recvFrame timeout (no data for a while) is not an
  /// error — the loop just continues.
  Future<void> _receiveLoop(int generation, TcpCrypto crypto) async {
    while (_running && generation == _loopGeneration && crypto.isOpen) {
      final Uint8List? frame = await crypto.recvFrame();
      if (frame == null) {
        continue; // read timeout: the link is still up
      }
      if (frame.length < 5) {
        _onBadFrame(frame.length);
        continue;
      }
      if (_hasHeader(frame, VaHeader.cmd)) {
        if (frame[4] == VaCmd.test) {
          // The peer's key check: ack it.
          final Completer<bool>? ack = _testAck;
          if (ack != null && !ack.isCompleted) ack.complete(true);
        }
        // The server sends no other commands yet.
      } else if (_hasHeader(frame, VaHeader.data)) {
        if (frame[4] == VaDataType.pcm) {
          var n = frame.length - 5;
          if (n % 2 != 0) n--; // drop the pad byte
          if (n > 0) {
            _pcmRxBytes += n;
            onAudio(frame.sublist(5, 5 + n));
          }
        } else if (frame[4] == VaDataType.text) {
          // UTF-8 text message: byte 5 = style (bit0=bold, bit1-2=colorIdx,
          // bit3=append — see below), bytes 6.. = UTF-8 payload.
          // Color index: 0=gray, 1=cyan, 2=white.
          // The frame is zero-PADDED to the fixed packet size (the framing
          // needs it), so the trailing NULs are stripped before decoding —
          // otherwise they render as notdef boxes (seen 2026-12-26).
          if (frame.length > 6) {
            int end = frame.length;
            while (end > 6 && frame[end - 1] == 0) {
              end--;
            }
            if (end > 6) {
              final int style = frame[5];
              final bool bold = (style & 1) != 0;
              final int colorIdx = (style >> 1) & 3;
              // bit3 = continuation: append the text to the LAST log
              // entry instead of starting a new one (streaming support;
              // the entry keeps the style of its first frame).
              final bool append = (style >> 3) & 1 != 0;
              final String text =
                  utf8.decode(frame.sublist(6, end), allowMalformed: true);
              onText(text, bold, colorIdx, append);
            }
          }
        }
      } else {
        // Header is neither "CMD\0" nor "DATA": the shared key differs, so
        // the decrypted payload is garbage — drop the frame (see the class
        // comment on why framing stays in sync).
        _onBadFrame(frame.length);
      }
    }
  }

  void _onBadFrame(int length) {
    _badFrames++;
    if (_badFrames == 1) {
      developer.log(
        'VA link: frame with unknown header ($length B) — wrong key? dropping',
        name: _linkLogName,
      );
    }
  }

  static bool _hasHeader(Uint8List frame, Uint8List header) {
    for (var i = 0; i < header.length; i++) {
      if (frame[i] != header[i]) return false;
    }
    return true;
  }

  Future<void> _teardown() async {
    final TcpCrypto? crypto = _crypto;
    _crypto = null;
    _keyChecking = false;
    _keyVerified = false;
    final Completer<bool>? done = _keyCheckDone;
    _keyCheckDone = null;
    if (done != null && !done.isCompleted) done.complete(false);
    if (crypto != null) {
      await crypto.close();
    }
  }

  /// A short, displayable reason for a failed connect attempt (the OS
  /// error when present, e.g. "Connection refused, errno = 10061").
  static String _connectReason(Object e) {
    if (e is SocketException) {
      final Object? os = e.osError?.message;
      if (os is String && os.isNotEmpty) return os;
      if (e.message.isNotEmpty) return e.message;
    }
    return e.toString();
  }
}

// ------------------------------------------------------------------ native

///
/// Dart side of the "hoozz.va_native" MethodChannel (VaNativePlugin.kt):
/// Silero VAD inference and the PCM playback behind the Voice Assistant
/// PC link.
///
class VaNative {
  static const MethodChannel _channel = MethodChannel('hoozz.va_native');

  /// Creates the VAD (loads the ONNX model from assets — takes a moment).
  Future<void> vadInit() => _channel.invokeMethod('vadInit');

  /// Destroys the VAD and releases the ONNX session.
  Future<void> vadClose() => _channel.invokeMethod('vadClose');

  /// Feeds one 1024-byte (512-sample) 16 kHz mono 16-bit LE frame and
  /// returns the smoothed speech decision.
  Future<bool> vadProcess(Uint8List frame) async {
    final bool? result = await _channel.invokeMethod<bool>('vadProcess', frame);
    return result ?? false;
  }

  /// Starts the streaming mono 16-bit player at [sampleRate] Hz.
  Future<void> playerInit(int sampleRate) =>
      _channel.invokeMethod('playerInit', sampleRate);

  /// Feeds one PCM chunk (blocking on the native side until the audio
  /// buffer has room — this back-pressures the receive loop).
  Future<void> playerWrite(Uint8List pcm) =>
      _channel.invokeMethod('playerWrite', pcm);

  /// Pauses and flushes the player (keeps it reusable).
  Future<void> playerStop() => _channel.invokeMethod('playerStop');

  /// Releases the player.
  Future<void> playerRelease() => _channel.invokeMethod('playerRelease');

  /// Whether the overlay permission (SYSTEM_ALERT_WINDOW) is granted —
  /// without it the "recording in the background" service is not started
  /// at all.
  Future<bool> overlayPermissionGranted() async {
    final bool? ok =
        await _channel.invokeMethod<bool>('overlayPermissionGranted');
    return ok ?? true;
  }

  /// Starts the "recording in the background" foreground service (the
  /// notification goes with it; it keeps the mic session alive while the
  /// app is in the background). Must be called while the app is in the
  /// foreground — Android 14+ rejects a microphone-type foreground
  /// service started from the background. Returns false when the overlay
  /// permission is not granted.
  Future<bool> startRecordingService() async {
    final bool? ok =
        await _channel.invokeMethod<bool>('startRecordingService');
    return ok ?? false;
  }

  /// Shows the floating "VA" icon (the service must already be running).
  Future<void> showRecordingOverlayIcon() =>
      _channel.invokeMethod('showRecordingOverlayIcon');

  /// Hides the floating "VA" icon (the service keeps running).
  Future<void> hideRecordingOverlayIcon() =>
      _channel.invokeMethod('hideRecordingOverlayIcon');

  /// Stops the foreground service (icon + notification).
  Future<void> stopRecordingService() =>
      _channel.invokeMethod('stopRecordingService');
}

// -------------------------------------------------------------------- page

/// Holographic "Voice Assistant" HUD driven by live mic audio.
///
/// Ported from the standalone android_vad_test app: the rings are pushed
/// out on each voice onset (noise-floor gated), the core pulses with the
/// speech energy, and the arcs/dash ring rotate at a constant,
/// voice-independent pace.
class VoiceAssistantPage extends StatefulWidget {
  const VoiceAssistantPage({super.key});

  @override
  State<VoiceAssistantPage> createState() => _VoiceAssistantPageState();
}

/// One expanding ripple ring. [progress] grows 0 -> 1; its speed follows
/// the current voice level, so rings surge outward on loud input and
/// drift slowly in silence. [strength] is the level captured at birth
/// and sets brightness.
class _Ripple {
  _Ripple({required this.strength});

  final double strength;
  double progress = 0.0;

  static const double minSpeed = 0.14; // progress/s in silence (~7s life)
  static const double maxSpeed = 0.55; // progress/s at full level (~1.8s life)
}

class _VoiceAssistantPageState extends State<VoiceAssistantPage>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  late final Ticker _ticker;
  final GlobalKey _paintKey = GlobalKey(); // HUD layer: repaint without rebuild
  final ScrollController _scrollCtrl = ScrollController();
  // Screen size as of the last frame: a change means a real rotation /
  // resize (re-center the ring); padding-only metrics changes (status bar)
  // must not yank the user's scroll position.
  Size _lastScreenSize = Size.zero;

  double _now = 0;
  double _prevT = 0;
  double _lastSpawn = -1;
  double _rawLevel = 0; // latest mic level 0..1 from the recorder
  double _playRaw = 0; // latest downlink chunk level 0..1 (decays between chunks)
  double _smooth = 0; // attack/release smoothed level driving the visuals
  final List<_Ripple> _ripples = [];

  // Shared by the (recreated) painter across rebuilds so steady readouts
  // are not re-laid out on every status change.
  final Map<String, TextPainter> _textCache = {};

  // Text messages received from the server (DATA/text frames): displayed
  // in the top band above the HUD. Each entry: (text, bold, colorIdx).
  final List<({String text, bool bold, int colorIdx})> _textLog = [];
  static const List<Color> _textColors = [
    Color(0x8AFFFFFF), // 0: light gray (default)
    Color(0xFF22D3EE), // 1: cyan (HUD accent)
    Color(0xFFFFFFFF), // 2: white (emphasis)
  ];
  final ScrollController _textScrollCtrl = ScrollController();

  void _onTextMessage(String text,
      {required bool bold,
      required int colorIdx,
      required bool append}) {
    setState(() {
      if (append && _textLog.isNotEmpty) {
        // Continuation frame (style bit3): append to the LAST entry
        // instead of starting a new one — the entry keeps the style of
        // its first frame. An empty log (continuation after a reconnect,
        // or everything dropped by the cap) falls back to a new entry.
        final last = _textLog.removeLast();
        _textLog.add((
          text: last.text + text,
          bold: last.bold,
          colorIdx: last.colorIdx,
        ));
      } else {
        _textLog.add((text: text, bold: bold, colorIdx: colorIdx));
        // Keep at most 50 messages (drop oldest).
        if (_textLog.length > 50) _textLog.removeAt(0);
      }
    });
    // Auto-scroll to bottom after the frame lays out.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_textScrollCtrl.hasClients) {
        _textScrollCtrl.jumpTo(_textScrollCtrl.position.maxScrollExtent);
      }
    });
  }

  // The mic session is opened once when the page is shown and kept open
  // until the page is disposed: the noise floor then adapts continuously
  // from the rolling window, so arming (press anywhere / switch) has no
  // per-press startup latency.
  AudioRecorder? _recorder;
  StreamSubscription<Amplitude>? _ampSub;
  StreamSubscription<Uint8List>? _streamSub;
  bool _micOpen = false; // stream open and data flowing
  bool _starting = false; // permission / stream bring-up in flight
  bool _micAec = true; // AEC value the current mic session was opened with
  int _micRate = VaSettings.defaultRate; // sample rate the session was opened with

  static const int _warmupChunks = 3; // per fresh mic stream (see _warmup)
  // Count of fresh-stream chunks still to drop: their buffers carry a
  // startup transient (the amplifier settling click) that would show up as
  // a spike on the wave line and leak into the uplink.
  int _warmup = 0;
  bool _permissionGranted = false;

  // Hold-mode interaction: the whole HUD is the button (press-and-hold
  // anywhere on the page to arm the assistant, not just the core —
  // user's request). [corePressed] is the physical press state;
  // [coreActive] eases 0 -> 1 while armed so the core's color fades
  // smoothly instead of snapping. In full mode the HUD is only an
  // indicator: it stays bright while the switch is on.
  bool _corePressed = false;
  double _coreActive = 0.0;
  bool _fullMode = false; // off: M — hold the core to record; on: F — record
                          // continuously until the page is left
  // Recording state: a BEGIN was sent and no END/DROP yet. The server
  // opens one WAV file per BEGIN (a dropped link means END — it finalizes
  // the file). File layout: with VAD off, the armed F-mode time is one
  // continuous file; with VAD on, each speech segment is its own file
  // (BEGIN on the segment's onset, END on its offset — see _drainTxBuf).
  bool _recording = false;
  // The VAD setting as last observed, so _onVaSettingsChanged can tell a
  // real toggle apart from other settings changes (host/port/key edits).
  bool? _lastVadEnabled;
  // The sample rate as last observed, so _onVaSettingsChanged can tell a
  // real rate change apart from other settings changes.
  int _lastRate = VaSettings.defaultRate;
  // The M-mode press point (content coordinates): the trash icon appears a
  // fixed distance below it; sliding the finger onto the icon and releasing
  // there sends DROP instead of END (discarding the recording).
  Offset _pressPos = Offset.zero;
  bool _trashHot = false; // the finger is on the trash icon now
  double _trashEase = 0.0; // 0 -> 1 emphasis (scale + color) of the icon
  // Uplink/downlink PCM-data rates (B/s) for the two readouts: only the
  // DATA payload bytes (the actual audio), not the wire bytes of the
  // crypto link. The readout refreshes every _rateWindow (200 ms — a
  // per-frame update made the numbers flicker). The per-window delta is
  // smoothed (time constant _rateTau): the mic delivers its audio in
  // bursts (a few 1018-byte payloads, then a bigger catch-up burst), so a
  // single 200 ms window swings well above/below the real rate — the
  // 1.5 s constant averages across several burst cycles, keeping the
  // readout steady (and letting it settle within ~4 s of a real change).
  // The readouts divide by 1024 for KB/s.
  double _upRate = 0;
  double _dnRate = 0;
  int _lastPcmUp = 0;
  int _lastPcmDn = 0;
  double _pcmUpPend = 0; // payload bytes accumulated since the last refresh
  double _pcmDnPend = 0;
  double _lastRateT = 0;
  static const double _rateWindow = 0.2; // readout refresh period (s)
  static const double _rateTau = 1.5; // smoothing time constant (s)
  static final double _rateK = 1 - math.exp(-_rateWindow / _rateTau);

  // ------------------------------------------------- PC link + VAD
  // The PC link (settings + connection) loads asynchronously in
  // _initSettings; both stay null until then (the gear button is a
  // no-op in the meantime).
  VaSettings? _vaSettings;
  VaLink? _link;
  final VaNative _native = VaNative();

  // VAD (Silero): created lazily on the first frame that needs it — the
  // ONNX session load takes a while, so arming stays zero-latency.
  bool _vadReady = false;
  bool _vadInitInFlight = false;
  bool _vadFailed = false; // init error: no per-frame retry

  // Downlink playback (PCM from the PC at the negotiated sample rate):
  // the AudioTrack starts lazily on the first received audio frame.
  bool _playerReady = false;
  // An init failure is session-fatal (a dead/blocked audio device):
  // without this flag every received chunk would retry playerInit — a
  // snackbar + native-error storm. The next page visit starts a fresh
  // session.
  bool _playerFailed = false;

  // Uplink pipeline: the mic stream delivers chunks of arbitrary size;
  // they are buffered in [_vadBuf] (at the negotiated capture rate). For
  // the VAD the same audio is resampled to 16 kHz into [_vadResBuf] (the
  // Silero model only accepts 8k/16k, and always sees 16 kHz here); the
  // drain feeds [_vadResBuf] to the VAD in its 1024-byte (512-sample,
  // 32 ms) frames and gates the matching [_vadBuf] bytes — consumed in
  // proportion so the two streams stay time-aligned. Approved bytes land
  // in [_txBuf] and are re-chunked into the 1018-byte (509-sample) DATA
  // payloads the link sends.
  final List<int> _vadBuf = [];
  final List<int> _vadResBuf = []; // resampled 16 kHz copy of [_vadBuf]
  final List<int> _txBuf = [];
  // Integer remainder for the proportional original-byte extraction: each
  // 32 ms VAD frame covers rate*0.064 original bytes; we accumulate
  // rate*8 per frame, take an EVEN byte count (sample-alignment of the
  // uplink stream — see _drainTxBuf) and carry whatever is left
  // (rem = pending - bytes*125, bounded at 249; average consumption
  // stays exactly rate*8/125, no floating-point drift).
  int _origByteRem = 0;
  // Resampling-grid cursor for _resampleTo16k: input samples absorbed into
  // the VAD's 16 kHz copy so far, so the copy's output grid continues
  // across mic chunks instead of restarting at zero phase per chunk. Reset
  // everywhere the copy is cleared (rate change / disarm / VAD-off drains):
  // the grid must start over together with the buffer's content.
  int _resInPos = 0;
  Future<void> _txChain = Future.value();

  // The two bottom HUD lines (both scroll right -> left at a steady pace):
  // the input wave stores one (time, level) sample per mic chunk; the
  // uplink line stores the bursts of sending — a run of sends at most
  // _uplinkGap apart is one segment (data in flight), so silence (VAD)
  // or a stalled link opens a gap.
  final List<double> _waveT = [];
  final List<double> _waveA = [];
  final List<List<double>> _uplinkBursts = []; // [start, end], seconds of _now
  static const double _lineAge = 8.5; // s of history (the band holds ~7.3 s)
  // Max gap between two sends that still belong to one running segment.
  // The mic delivers ~50-200 ms chunks (each burst of frames shares one
  // timestamp), so the threshold must exceed the chunk period; the VAD
  // min-silence (300 ms, plus detection latency) then opens real gaps.
  static const double _uplinkGap = 0.25;

  // "Armed" = the voice drives the HUD right now: full mode is always
  // armed; in M mode a press-and-hold anywhere on the HUD arms it.
  bool get _armed => _fullMode || _corePressed;

  // Voice gating state: only energy above the ambient noise floor drives
  // the visuals, so room noise stays flat and speech bulges the rings.
  final List<double> _dbWindow = []; // last ~2s of dB readings
  int _ampCount = 0;
  // The first 2s after the session opens calibrate the noise floor (the
  // window fills once); with the session open continuously afterwards the
  // rolling minimum keeps the floor fresh, so no re-calibration is needed.
  static const int _windowSize = 40; // 40 x 50ms = 2s
  static const double _voiceThresholdDb = 6.0; // above the floor
  static const double _voiceRangeDb = 25.0; // span mapped to 0..1

  @override
  void initState() {
    super.initState();
    // Watch for screen-size changes (rotation) to re-center the ring.
    WidgetsBinding.instance.addObserver(this);
    _ticker = createTicker(_onTick)..start();
    // The page is a fullscreen dark HUD (no AppBar), so the status bar
    // icons go light on the dark background. Restored in dispose().
    SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.light,
    ));

    // The mic opens as soon as the page is shown and stays open for the
    // page's lifetime (see _micOpen comment).
    _initMic();
    // The PC link (server settings + encrypted connection) comes up in
    // parallel; audio flows only while armed and connected.
    _initSettings();
    // Center the ring on the screen once the first frame is laid out
    // (a no-op in portrait, where the content exactly fills the screen).
    WidgetsBinding.instance.addPostFrameCallback((_) => _onScreenMayHaveResized());
  }

  @override
  void dispose() {
    _ticker.dispose();
    _closeMic();
    final VaSettings? settings = _vaSettings;
    if (settings != null) {
      settings.removeListener(_onVaSettingsChanged);
    }
    final VaLink? link = _link;
    _link = null;
    if (link != null) {
      if (_recording) {
        // Leaving the page ends the recording (the disconnect itself also
        // means END on the server side, which finalizes the file).
        unawaited(link.sendCmd(VaCmd.end));
      }
      link.removeListener(_onLinkChanged);
      unawaited(link.stop());
      link.dispose();
    }
    if (_playerReady) {
      unawaited(_native.playerRelease());
    }
    if (_vadReady) {
      unawaited(_native.vadClose());
    }
    // Back to the default (dark icons) used by the amber AppBars elsewhere.
    SystemChrome.setSystemUIOverlayStyle(
        const SystemUiOverlayStyle(statusBarIconBrightness: Brightness.dark));
    for (final p in _textCache.values) {
      p.dispose();
    }
    _textCache.clear();
    _scrollCtrl.dispose();
    _textScrollCtrl.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    // Any metrics change (rotation, status bar, ...): after the next frame,
    // re-center the ring if the screen size actually changed.
    WidgetsBinding.instance.addPostFrameCallback((_) => _onScreenMayHaveResized());
  }

  // Runs after the frame that follows a metrics change. If the screen size
  // changed (rotation / resize), re-center the ring on the screen;
  // padding-only changes (status bar height) are ignored so the user's
  // scroll position is not yanked.
  void _onScreenMayHaveResized() {
    if (!mounted) return;
    final Size screen = MediaQuery.of(context).size;
    if (screen == _lastScreenSize) return;
    _lastScreenSize = screen;
    _recenterScroll();
  }

  // Scrolls the content so the ring (at the content's vertical center) sits
  // at the screen's center. In portrait the content fills the screen and
  // this is a no-op; in landscape it keeps the ring centered and hides the
  // title above / status lines below, reachable by scrolling.
  void _recenterScroll() {
    if (!_scrollCtrl.hasClients) return;
    final pos = _scrollCtrl.position;
    final target = pos.maxScrollExtent / 2;
    if ((pos.pixels - target).abs() > 0.5) {
      pos.jumpTo(target);
    }
  }

  // ---------------------------------------------------------------- audio

  // Switch semantics (the top-right switch): on = F (full) mode —
  // continuous recording that runs until the switch is turned off again,
  // the page is left, or the link drops (each of those ends the recording
  // with END); off = M (manual) mode — hold the core to record. The mic
  // session itself is never stopped here — it is open for the page's
  // lifetime; the switch only changes what "armed" means.
  void _onFullModeChanged(bool value) {
    setState(() => _fullMode = value);
    if (value) {
      // VAD off: open the continuous raw-stream file now. VAD on: no file
      // yet — the first speech segment opens it (onset) and closes it
      // (offset); idle time carries no DATA and no open file.
      if (!(_vaSettings?.vadEnabled ?? false)) {
        _beginRecording();
      }
    } else {
      _endRecording(drop: false);
    }
    if (!_micOpen && !_starting) {
      _initMic(); // e.g. re-try after a failed start
    }
    unawaited(_syncBackgroundIndicator());
  }

  // -----------------------------------------------------------------
  // Recording lifecycle (BEGIN / END / DROP over the link).

  // Sends BEGIN when the link is up; a no-op otherwise (a connection that
  // comes up later — or the next segment onset — re-tries it).
  void _beginRecording() {
    if (_recording) return;
    final VaLink? link = _link;
    if (link == null || !link.isConnected) return;
    _recording = true;
    unawaited(link.sendCmd(VaCmd.begin));
  }

  void _endRecording({required bool drop}) {
    if (!_recording) return;
    _recording = false;
    final VaLink? link = _link;
    if (link != null) {
      unawaited(link.sendCmd(drop ? VaCmd.drop : VaCmd.end));
    }
  }

  // The trash icon sits a fixed distance below the M-mode press point (the
  // user slides the finger down onto it to drop the recording); near the
  // bottom edge it flips above the finger so it stays on screen.
  Offset _trashCenter() {
    final Size screen = MediaQuery.of(context).size;
    final double m = math.min(screen.width, screen.height);
    final double contentH = math.max(screen.height, 1.5 * m);
    final double offset = 0.24 * m;
    double y = _pressPos.dy + offset;
    if (y > contentH - 0.10 * m) {
      y = _pressPos.dy - offset;
    }
    return Offset(_pressPos.dx, y);
  }

  bool _fingerOnTrash(Offset finger) {
    final Size screen = MediaQuery.of(context).size;
    final double m = math.min(screen.width, screen.height);
    return (finger - _trashCenter()).distance <= 0.125 * m;
  }

  // Hold handling (M mode only): the entire HUD is the button — any
  // press on the page arms the assistant (the gesture area is the whole
  // scroll content; the top-bar controls sit above it and keep their own
  // taps). The press is driven by the PAN recognizer, not tap: a tap is
  // cancelled the moment the finger drifts past the touch slop (~18 px),
  // so holding with a slightly trembling finger would have released it;
  // a pan tracks the finger through the movement and ends only on
  // release (onPanCancel fires only when a scroll takes the gesture
  // away). Arming on press-down keeps the LISTENING response
  // zero-latency. In F mode the HUD is only a visual indicator — the
  // switch drives recording — so presses are ignored.
  void _onHudPressDown(DragDownDetails details) {
    if (_fullMode) return;
    _corePressed = true;
    _pressPos = details.localPosition;
    _trashHot = false;
    if (!_micOpen && !_starting) {
      _initMic(); // e.g. re-try after a denied permission or failed start
    }
    _beginRecording();
  }

  void _onHudPressUpdate(DragUpdateDetails details) {
    if (!_corePressed) return;
    _trashHot = _fingerOnTrash(details.localPosition);
  }

  void _onHudPressEnd(DragEndDetails details) =>
      _endHold(drop: _trashHot);

  void _onHudPressCancel() => _endHold(drop: false);

  void _endHold({required bool drop}) {
    // Disarms (the mic session keeps running in the background) and ends
    // the recording: DROP when the finger is released on the trash icon,
    // END otherwise.
    if (!_corePressed) return;
    _corePressed = false;
    _trashHot = false;
    _endRecording(drop: drop);
  }

  // Opens the mic session (permission + stream) and keeps it running for
  // the page's lifetime. Called from initState and re-tried on demand after
  // a failure (core press / switch on).
  Future<void> _initMic() async {
    if (_starting || _micOpen) return;
    _starting = true;
    final recorder = _recorder ??= AudioRecorder();
    try {
      // Permission is cached once granted (the app never loses it at
      // runtime); a denial stays false so the next attempt re-checks.
      if (!_permissionGranted) {
        final granted = await recorder.hasPermission();
        if (!mounted) {
          _starting = false;
          return;
        }
        _permissionGranted = granted;
        if (!granted) {
          _starting = false;
          _showError(AppLocalizations.of(context)!.vaPermissionDenied);
          return;
        }
      }
      _dbWindow.clear();
      _ampCount = 0;
      _ampSub = recorder
          .onAmplitudeChanged(const Duration(milliseconds: 50))
          .listen((amplitude) {
        final db = amplitude.current;
        // Gated digital-zero chunks report -Infinity dB. Let one through
        // and the floor math degenerates (NaN clamps to 1.0 = full-scale
        // "voice" -> constant ripples while idle). Zeros carry no level
        // info: drop them.
        if (!db.isFinite) return;
        _ampCount++;
        _dbWindow.add(db);
        if (_dbWindow.length > _windowSize) {
          _dbWindow.removeAt(0);
        }
        if (_ampCount < _windowSize) {
          _rawLevel = 0; // calibration: learn the noise floor first
          return;
        }
        // Noise floor = minimum of the last ~2s (syllable gaps expose it).
        // The session runs continuously, so the rolling minimum always
        // stays fresh — no re-calibration after the initial 2s. Gated
        // digital-zero chunks (-Infinity dB) are filtered out above, so
        // the window only ever holds finite levels.
        double floor = db;
        for (final v in _dbWindow) {
          if (v < floor) floor = v;
        }
        // Only energy above floor + threshold drives the rings.
        final excess = db - floor - _voiceThresholdDb;
        final v = (excess / _voiceRangeDb).clamp(0.0, 1.0);
        _rawLevel = v < 0.05 ? 0 : v;
      });
      // AEC on (default): capture via the platform voice-communication
      // pre-processor — the VOICE_COMMUNICATION source + AEC/NS/AGC effects
      // remove the speaker echo from the capture (the playback reference is
      // taken internally by the system), so the --echo loopback does not
      // self-oscillate through the speaker. Effect availability is
      // device-dependent; record_android logs when a requested effect is
      // unavailable. AEC off: plain mic source, no platform processing.
      final bool aec = _vaSettings?.aecEnabled ?? true;
      _micAec = aec;
      final int rate =
          _vaSettings?.sampleRate ?? VaSettings.defaultRate;
      _micRate = rate;
      final audioStream = await recorder.startStream(
        RecordConfig(
          encoder: AudioEncoder.pcm16bits,
          sampleRate: rate,
          numChannels: 1,
          echoCancel: aec,
          noiseSuppress: aec,
          autoGain: aec,
          androidConfig: aec
              ? const AndroidRecordConfig(
                  audioSource: AndroidAudioSource.voiceCommunication,
                )
              : const AndroidRecordConfig(
                  audioSource: AndroidAudioSource.mic,
                ),
        ),
      );
      if (!mounted) {
        // Page went away while the session was coming up: tear down.
        await _ampSub?.cancel();
        _ampSub = null;
        await recorder.dispose();
        _recorder = null;
        _starting = false;
        return;
      }
      _streamSub = audioStream.listen(
        _onAudioData,
        onError: (Object e) {
          // A dead stream kills the session; the next arm re-tries it.
          if (mounted) {
            _showError(AppLocalizations.of(context)!.vaStreamError('$e'));
          }
          _closeMic();
        },
      );
      _starting = false;
      _micOpen = true;
      _warmup = _warmupChunks;
      unawaited(_syncBackgroundIndicator());
    } catch (e) {
      // A failed start may leave the native session in a bad state: drop
      // the recorder so the next attempt starts from a fresh one.
      await recorder.dispose();
      _recorder = null;
      if (mounted) {
        _starting = false;
        _micOpen = false;
        _showError(AppLocalizations.of(context)!.vaStartFailed('$e'));
      }
    }
  }

  // Tears down the mic session. Used when the page is disposed, or when a
  // stream error kills the session (the next arm re-tries via _initMic).
  Future<void> _closeMic() async {
    _micOpen = false;
    _starting = false;
    _rawLevel = 0;
    await _ampSub?.cancel();
    await _streamSub?.cancel();
    _ampSub = null;
    _streamSub = null;
    final recorder = _recorder;
    _recorder = null;
    if (recorder != null) {
      try {
        await recorder.stop();
      } catch (_) {
        // Ignore errors when stopping an already-closed session.
      }
      await recorder.dispose();
    }
    unawaited(_syncBackgroundIndicator());
  }

  // Restarts the mic session after an AEC or sample-rate change: the native
  // capture config (source, effects, rate) is fixed at startStream, so the
  // session has to be torn down and reopened for the change to take effect.
  Future<void> _restartMicSession() async {
    await _closeMic();
    if (!mounted) return;
    await _initMic();
  }

  /// Error feedback (permission denied, stream failure, ...). The HUD has
  /// no dedicated status line, so a snackbar carries these messages.
  void _showError(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            message,
            style: const TextStyle(color: Color(0xFFFFB4A8)),
          ),
          backgroundColor: const Color(0xFF152230),
        ),
      );
  }

  // ------------------------------------------------------ PC link + VAD

  // Loads the settings, starts the link's connect loop, and listens for
  // settings changes (the VAD toggle applies immediately).
  Future<void> _initSettings() async {
    final VaSettings settings = await VaSettings.load();
    if (!mounted) return;
    _vaSettings = settings;
    _lastVadEnabled = settings.vadEnabled;
    _lastRate = settings.sampleRate;
    // The mic session may already be up (it opens in parallel with the
    // settings load) and used the default AEC=true / 16 kHz: reopen it if
    // the saved values differ.
    if (_micOpen &&
        (settings.aecEnabled != _micAec ||
            settings.sampleRate != _micRate)) {
      unawaited(_restartMicSession());
    }
    settings.addListener(_onVaSettingsChanged);
    final VaLink link = VaLink(settings,
        onAudio: _playAudio,
        onText: (text, bold, colorIdx, append) => _onTextMessage(text,
            bold: bold, colorIdx: colorIdx, append: append));
    _link = link;
    link.addListener(_onLinkChanged);
    link.start();
    setState(() {});
  }

  void _onVaSettingsChanged() {
    if (!mounted) return;
    setState(() {});
    final VaSettings? settings = _vaSettings;
    if (settings != null) {
      // AEC or sample-rate change: the native capture config (source,
      // effects, rate) is fixed at startStream, so restart the mic session
      // for the change to take effect. A closed session picks the new
      // value up on its next start.
      if (_micOpen &&
          (settings.aecEnabled != _micAec ||
              settings.sampleRate != _micRate)) {
        unawaited(_restartMicSession());
      }
      // VAD turned off: release the ONNX session (it re-inits lazily if
      // the user switches it back on; that also clears _vadFailed).
      if (!settings.vadEnabled) {
        if (_vadReady) {
          _vadReady = false;
          unawaited(_native.vadClose());
        }
        _vadFailed = false;
      }
      // A real VAD toggle (not a host/port/key edit) changes the file
      // layout, so the open file is finalized first:
      //   VAD on  -> the raw stream file is END-ed; from here on each
      //              speech segment is its own file (BEGIN on onset,
      //              END on offset — see _drainTxBuf).
      //   VAD off -> an open VAD segment is END-ed, then the continuous
      //              raw stream file is re-opened right away.
      // (M mode is a brief hold: the finger can't be on the HUD and on
      // the gear at once.)
      final bool? prevVad = _lastVadEnabled;
      _lastVadEnabled = settings.vadEnabled;
      if (settings.vadEnabled != prevVad && _fullMode) {
        if (_recording) {
          _endRecording(drop: false);
        }
        if (!settings.vadEnabled) {
          _beginRecording();
        }
      }
      // Sample-rate change: the capture rate is fixed at startStream (the
      // mic restart above) and the player at playerInit, so release the
      // player — the next downlink chunk re-inits it at the new rate. The
      // buffered mic bytes are at the old rate: drop them. RATE goes out
      // before any new BEGIN so the server stores the new rate and applies
      // it when it opens the next WAV; an open recording is finalized first
      // so the server keeps that WAV at its original rate (a rate change
      // mid-recording therefore lands on the next recording).
      final int prevRate = _lastRate;
      _lastRate = settings.sampleRate;
      if (settings.sampleRate != prevRate) {
        _vadBuf.clear();
        _vadResBuf.clear();
        _txBuf.clear();
        _origByteRem = 0;
        _resInPos = 0;
        if (_playerReady) {
          _playerReady = false;
          unawaited(_native.playerRelease());
        }
        final VaLink? rateLink = _link;
        if (rateLink != null && rateLink.isConnected) {
          unawaited(rateLink.sendRate(settings.sampleRate));
        }
        if (_recording) {
          _endRecording(drop: false);
          if (_fullMode && !settings.vadEnabled) {
            _beginRecording();
          }
        }
      }
    }
  }

  void _onLinkChanged() {
    final bool connected = _link?.isConnected ?? false;
    if (connected) {
      // A fresh connection while F mode is on (or while the user is holding
      // in M mode) re-opens the recording — the server opens one file per
      // BEGIN, so a reconnect after a drop records into a new file. With
      // VAD on there is no file to open: the next speech segment does.
      if (!_recording &&
          ((_fullMode && !(_vaSettings?.vadEnabled ?? false)) ||
              _corePressed)) {
        _beginRecording();
      }
    } else {
      // A drop means END (the server finalizes the file); if the link
      // comes back, the next _onLinkChanged sends a fresh BEGIN.
      _recording = false;
    }
    if (mounted) {
      setState(() {});
    }
    unawaited(_syncBackgroundIndicator());
  }

  /// Green while the link is up and its automatic key check (TEST)
  /// passed, amber while up but the key is not verified yet, dim when
  /// down (same semantics as the settings page's connection box).
  Color _linkColor(VaLink link) {
    if (!link.isConnected) return const Color(0xFF44607A);
    return link.keyVerified
        ? const Color(0xFF4ADE80)
        : const Color(0xFFFFB454);
  }

  void _openSettings() {
    final VaSettings? settings = _vaSettings;
    final VaLink? link = _link;
    if (settings == null || link == null) return; // still loading
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => VaSettingsPage(settings: settings, link: link),
      ),
    );
  }

  // The mic stream feeds the uplink: chunks are buffered at the capture
  // rate and, while armed, pass through the VAD (F mode + the VAD setting
  // on; M mode is always raw) and are sent as 1018-byte DATA payloads. For
  // the VAD the same audio is resampled to 16 kHz (the model only accepts
  // 8k/16k). With VAD on, each speech segment is its own recording file
  // (BEGIN on the smoothed onset, END on the offset); with VAD off, the
  // armed time is one continuous file. [_txChain] serializes the drains so
  // frames are processed (and VAD-fed) in order.
  void _onAudioData(Uint8List data) {
    if (_warmup > 0) {
      _warmup--;
      return; // fresh-stream startup transient (see _warmup)
    }
    // Input monitor for the wave line: one sample per chunk, armed or not
    // (the mic is open for the page's lifetime).
    _waveT.add(_now);
    _waveA.add(_chunkLevel(data));
    if (!_armed) return; // disarmed: drop, so no stale burst on re-arm
    // A rate change restarts the mic session (unawaited): chunks from the
    // closing session still carry the OLD capture rate. Drop them while
    // the setting differs from the rate the live session was opened with,
    // so only the new session's data reaches the buffers (the rate-change
    // handler clears them once more anyway).
    if (_vaSettings?.sampleRate != _micRate) return;
    _vadBuf.addAll(data);
    // Keep the resampled 16 kHz copy in sync with [_vadBuf] (a pass-through
    // copy at 16 kHz). The VAD consumes this; the uplink consumes [_vadBuf].
    _vadResBuf.addAll(_resampleTo16k(data, _micRate));
    // A drain error must not kill the chain (the next audio chunk would
    // never drain again) — log it and keep going.
    _txChain = _txChain.then((_) async {
      try {
        await _drainTxBuf();
      } catch (e) {
        developer.log('VA uplink drain error: $e', name: _logName);
      }
    });
  }

  // The chunk's RMS as a 0..1 level for the input wave line: speech sits
  // mid-scale, room noise stays a small wiggle above the baseline.
  double _chunkLevel(Uint8List pcm16le) {
    if (pcm16le.isEmpty) return 0;
    return (_pcmRms(pcm16le) / 1500).clamp(0.0, 1.0);
  }

  // RMS of a mono 16-bit LE frame in counts (0..32768), not the clamped wave
  // level. Used for the input-wave HUD level; the VAD energy gate lives
  // natively in SileroVad.isSpeech (it must run inference on every frame to
  // keep the native state machine in lockstep — see there).
  static int _pcmRms(Uint8List pcm16le) {
    var sum = 0;
    var n = 0;
    for (var i = 0; i + 1 < pcm16le.length; i += 2) {
      final raw = pcm16le[i] | (pcm16le[i + 1] << 8);
      final v = raw & 0x8000 == 0x8000 ? raw - 0x10000 : raw;
      sum += v * v;
      n++;
    }
    if (n == 0) return 0;
    return math.sqrt(sum / n).round();
  }

  /// Resamples mono 16-bit LE PCM from [rate] Hz down/up to 16 kHz with
  /// linear interpolation — used only for the VAD path (the Silero model
  /// accepts 8k/16k and always sees 16 kHz); the uplink keeps the original
  /// rate. At 16 kHz the input is returned unchanged. Mild aliasing on
  /// downsampling is acceptable for VAD.
  ///
  /// The output grid is CONTINUOUS across mic chunks ([_resInPos] is the
  /// stateful cursor): output sample m covers input position m*step of the
  /// one continuing stream, so whatever chunk sizes the recorder delivers,
  /// the copy's sample q always maps to original sample q*step. Resampling
  /// each chunk from its own zero phase and flooring its output count
  /// instead (the earlier form) dropped each chunk's fractional output slot
  /// (for chunks whose sample count is not a multiple of the step's
  /// denominator): the copy ran ahead of the original bytes by ~0.3 ms/s of
  /// session time, so the VAD's decisions referred to audio slightly newer
  /// than the bytes they gated — segment tails truncated by the accumulated
  /// drift. With the shared grid the drain's 1024:origBytes pairing stays
  /// exactly time-aligned at any chunk size.
  Uint8List _resampleTo16k(Uint8List pcm16le, int rate) {
    if (rate == VaSettings.defaultRate) return pcm16le;
    final int inSamples = pcm16le.length >> 1;
    if (inSamples == 0) return pcm16le;
    final double step = rate / 16000.0; // input samples per output sample
    // Output indices whose input position m*step falls inside this chunk,
    // [m0, m1): m1 of one chunk equals m0 of the next, so the grid neither
    // repeats nor skips a slot at any chunk boundary.
    final int m0 = (_resInPos / step).ceil();
    final int m1 = ((_resInPos + inSamples) / step).ceil();
    final int outSamples = m1 - m0;
    final int base = _resInPos;
    _resInPos += inSamples;
    if (outSamples <= 0) return Uint8List(0);
    final Uint8List out = Uint8List(outSamples * 2);
    final ByteData src = ByteData.sublistView(pcm16le);
    final ByteData dst = ByteData.sublistView(out);
    double pos = m0 * step; // input position of the first output sample
    for (int i = 0; i < outSamples; i++) {
      final double local = pos - base; // position inside this chunk
      final int i0 = local.floor();
      final double frac = local - i0;
      final int c0 = i0.clamp(0, inSamples - 1);
      final int c1 = (i0 + 1).clamp(0, inSamples - 1);
      final int s0 = src.getInt16(c0 * 2, Endian.little);
      final int s1 = src.getInt16(c1 * 2, Endian.little);
      final int sample = (s0 + (s1 - s0) * frac).round();
      dst.setInt16(i * 2, sample.clamp(-32768, 32767), Endian.little);
      pos += step;
    }
    return out;
  }

  Future<void> _drainTxBuf() async {
    // The VAD setting applies to F mode only (M mode is always raw).
    final bool useVad = _fullMode && (_vaSettings?.vadEnabled ?? false);
    // Set when a VAD segment ends mid-drain; the END is sent in step 3,
    // after the segment's bytes are flushed, so it lands on the wire last.
    var vadEndPending = false;
    // 1) Feed the VAD and collect the bytes to send into [_txBuf].
    //    Without VAD the mic bytes pass through raw. With VAD the
    //    resampled 16 kHz copy ([_vadResBuf]) drives the decisions while
    //    the original bytes ([_vadBuf], at the capture rate) are gated and
    //    sent; the two are consumed in proportion so they stay time
    //    aligned (one 32 ms frame covers rate*0.064 original bytes).
    if (!useVad) {
      // Raw pass-through: the resampled copy is not needed.
      _vadResBuf.clear();
      _origByteRem = 0;
      _resInPos = 0;
      while (_vadBuf.length >= 1024) {
        if (!_armed) {
          // Disarmed mid-drain (released / F switched off): drop everything
          // queued so nothing leaks past the END.
          _vadBuf.clear();
          _txBuf.clear();
          return;
        }
        _txBuf.addAll(_vadBuf.sublist(0, 1024));
        _vadBuf.removeRange(0, 1024);
      }
    } else {
      final int rate = _micRate; // capture rate of the buffered mic data
      while (_vadResBuf.length >= 1024) {
        if (!_armed) {
          // Disarmed mid-drain (released / F switched off): drop everything
          // queued so nothing leaks past the END.
          _vadBuf.clear();
          _vadResBuf.clear();
          _txBuf.clear();
          _origByteRem = 0;
          _resInPos = 0;
          return;
        }
        // Original bytes this 32 ms frame covers — exact integer math:
        // rate*8/125 per frame, the remainder carried to the next frame.
        // Quantized to an EVEN byte count: the uplink is a raw PCM16LE
        // byte stream, and slicing it at an odd offset misaligns every
        // later sample (lo/hi byte swap = noise-like full-scale garbage).
        // Rates whose rate*8/125 is not an integer (11025/22050/44100)
        // would otherwise alternate odd/even slices and corrupt whole
        // segments at random (verified on-device 2026-12-25: the
        // "garbage" bytes re-interpreted one byte shifted were the clean
        // speech all along). The lost byte goes back into the remainder
        // (bounded at 249), so the average consumption stays exactly
        // rate*8/125 with no drift.
        final int pending = _origByteRem + rate * 8;
        final int origBytes = (pending ~/ 125) & ~1;
        if (_vadBuf.length < origBytes) {
          break; // original data not buffered yet: wait for the next chunk
        }
        _origByteRem = pending - origBytes * 125;
        final Uint8List frame =
            Uint8List.fromList(_vadResBuf.sublist(0, 1024));
        _vadResBuf.removeRange(0, 1024);
        final Uint8List orig =
            Uint8List.fromList(_vadBuf.sublist(0, origBytes));
        _vadBuf.removeRange(0, origBytes);
        if (!_vadReady && !_vadFailed) {
          // Lazy init (the ONNX load takes a while); frames dropped while
          // it runs are a 32 ms gap at the start of the first segment —
          // acceptable.
          if (!_vadInitInFlight) {
            _vadInitInFlight = true;
            try {
              await _native.vadInit();
              _vadReady = true;
            } catch (e) {
              // Don't retry on every frame: give up until the page is
              // reopened (or the VAD is toggled off and back on).
              _vadFailed = true;
              if (mounted) {
                _showError(AppLocalizations.of(context)!.vaVadError('$e'));
              }
            } finally {
              _vadInitInFlight = false;
            }
          }
        }
        if (!_vadReady) {
          continue; // still initializing / failed: drop the frame
        }
        // The smoothed per-frame decision is the segment state: a true
        // frame while no file is open is the onset (open the segment's
        // file), a false frame while one is open is the offset (close it
        // once its bytes are out). The energy gate (frames below ~100 RMS
        // counts forced to silence, so dither-click latches cannot sustain
        // a segment) lives natively in SileroVad.isSpeech, which runs
        // inference on EVERY frame to keep its LSTM state and 50/300 ms
        // smoother in lockstep with this loop. Gating here instead would
        // freeze the native smoother, whose hysteresis then fires on the
        // first quiet frame after speech — the 1-2 KB fragment regression
        // verified on-device 2026-12-26.
        final bool speech = await _native.vadProcess(frame);
        if (speech) {
          if (!_recording) {
            _beginRecording(); // no-op while the link is down
          }
          _txBuf.addAll(orig);
        } else if (_recording) {
          vadEndPending = true;
        }
      }
    }
    // 2) Re-chunk into the 1018-byte (509-sample) DATA payloads the link
    //    sends.
    while (_txBuf.length >= VaLink.pcmPayloadSize) {
      if (!_armed) {
        _txBuf.clear();
        return;
      }
      final Uint8List payload =
          Uint8List.fromList(_txBuf.sublist(0, VaLink.pcmPayloadSize));
      _txBuf.removeRange(0, VaLink.pcmPayloadSize);
      final VaLink? link = _link;
      if (link == null || !link.isConnected) continue; // drop while down
      final bool ok = await link.sendPcm(payload);
      if (ok) {
        // The data line: a run of sends <= _uplinkGap apart is one
        // segment; a longer gap (VAD silence, link down) starts a new
        // one.
        final double t = _now;
        if (_uplinkBursts.isNotEmpty && t - _uplinkBursts.last[1] <= _uplinkGap) {
          _uplinkBursts.last[1] = t; // extend the running burst
        } else {
          _uplinkBursts.add([t, t]);
        }
      }
    }
    // 3) A VAD segment just ended: drop the <1018 B tail (trailing
    //    silence) and close the file — step 2 has already put all of the
    //    segment's bytes on the wire. The live setting is re-checked in
    //    case VAD was toggled off mid-drain (then the bytes belong to the
    //    freshly opened raw stream and the file stays open).
    if (vadEndPending &&
        _fullMode &&
        (_vaSettings?.vadEnabled ?? false)) {
      _txBuf.clear();
      _endRecording(drop: false);
    }
  }

  // Downlink: the PC's AUDIO payloads (mono 16-bit LE at the negotiated
  // sample rate) are fed to the streaming AudioTrack. The native write
  // blocks until the buffer has room, which back-pressures the link's
  // receive loop.
  Future<void> _playAudio(Uint8List pcm) async {
    // Downlink chunks feed the visuals too: the rings/line react to played
    // audio just like to the mic, so an --echo loopback (or any server
    // audio) radiates ripples even while the mic stays quiet.
    _playRaw = _chunkLevel(pcm);
    _waveT.add(_now);
    _waveA.add(_playRaw);
    if (!_playerReady) {
      if (_playerFailed) return; // see the _playerFailed comment
      try {
        await _native.playerInit(
            _vaSettings?.sampleRate ?? VaSettings.defaultRate);
        _playerReady = true;
      } catch (e) {
        _playerFailed = true;
        if (mounted) {
          _showError(AppLocalizations.of(context)!.vaPlayerError('$e'));
        }
        return;
      }
    }
    try {
      await _native.playerWrite(pcm);
    } catch (_) {
      // The link dropped mid-playback: the next chunk retries the write,
      // and a dead link will tear the player down in dispose.
    }
  }

  // ----------------------------------------------------------- animation

  void _onTick(Duration elapsed) {
    final t = elapsed.inMicroseconds / 1e6;
    final dt = (_prevT == 0 ? 0.016 : t - _prevT).clamp(0.0, 0.1);
    _prevT = t;
    _now = t;

    // Uplink/downlink PCM rate (see the field comment): accumulate the
    // payload deltas between refresh points; once _rateWindow has passed
    // the delta becomes the instant rate, smoothed into the readout. A
    // dropped link zeroes the pending bytes, which decays the readout.
    final VaLink? link = _link;
    if (link != null && link.isConnected) {
      final int upB = link.pcmTxBytes;
      final int dnB = link.pcmRxBytes;
      // A counter lower than the previous sample means a fresh connection:
      // the old delta is stale, keep only the new connection's bytes.
      final int dUp = upB >= _lastPcmUp ? upB - _lastPcmUp : upB;
      final int dDn = dnB >= _lastPcmDn ? dnB - _lastPcmDn : dnB;
      _lastPcmUp = upB;
      _lastPcmDn = dnB;
      _pcmUpPend += dUp;
      _pcmDnPend += dDn;
    } else {
      _lastPcmUp = 0;
      _lastPcmDn = 0;
      _pcmUpPend = 0;
      _pcmDnPend = 0;
    }
    if (t - _lastRateT >= _rateWindow) {
      final double dtw = t - _lastRateT;
      _lastRateT = t;
      if (dtw > 3 * _rateWindow) {
        // The window spans a long stall (the app was backgrounded: the
        // ticker pauses there but the link keeps sending, so the pending
        // bytes are stale) — drop them instead of smoothing in a false
        // low rate; the next window refreshes the readout.
        _pcmUpPend = 0;
        _pcmDnPend = 0;
      } else {
        final double instUp = _pcmUpPend / dtw;
        final double instDn = _pcmDnPend / dtw;
        _pcmUpPend = 0;
        _pcmDnPend = 0;
        _upRate += (instUp - _upRate) * _rateK;
        _dnRate += (instDn - _dnRate) * _rateK;
      }
    }

    // The mic runs continuously, but the mic visuals only react while armed
    // (core pressed in M mode, or the switch on in F mode). The downlink
    // level is NOT armed-gated: played audio radiates whenever it arrives.
    // The two are mixed (max) so input and output drive one contour.
    _playRaw *= math.exp(-dt / 0.25); // decay between chunks
    final target = math.max(_armed ? _rawLevel : 0, _playRaw);
    // Fast attack, slow release so the contour follows the voice.
    final rate = target > _smooth ? 0.55 : 0.12;
    _smooth += (target - _smooth) * rate;

    // Rings radiate while the voice (mic, armed only) or the played audio
    // stays above the gate, and the emission rate follows the level: a soft
    // murmur pushes out one ring every ~0.18 s, a loud sustained voice one
    // every ~0.09 s — the louder you speak, the denser the wavefront
    // (matching the core, which grows with the level). The cap keeps the HUD
    // from flooding. The mic gate is the lowest level the mic reports at all
    // (6 dB voice gate + 0.05 x the 25 dB scale ≈ 7.2 dB above the noise
    // floor), so even soft syllables trigger rings.
    const spawnThreshold = 0.05;
    const maxRipples = 12;
    final minGap = 0.18 - 0.09 * _smooth;
    final bool spawn = (_armed && _rawLevel >= spawnThreshold) ||
        _playRaw >= spawnThreshold;
    if (spawn &&
        _ripples.length < maxRipples &&
        t - _lastSpawn >= minGap) {
      _ripples.add(_Ripple(strength: _smooth));
      _lastSpawn = t;
    }

    // Ring expansion speed follows the current voice level: speech makes
    // the ripples race outward, silence lets them drift and fade.
    final speed = _Ripple.minSpeed +
        (_Ripple.maxSpeed - _Ripple.minSpeed) * _smooth;
    for (final r in _ripples) {
      r.progress += dt * speed;
    }
    _ripples.removeWhere((r) => r.progress >= 1.0);

    // Scroll history for the two bottom lines: drop what has run off the
    // left edge (the band holds ~7.3 s at the scroll pace).
    while (_waveT.isNotEmpty && t - _waveT.first > _lineAge) {
      _waveT.removeAt(0);
      _waveA.removeAt(0);
    }
    while (_uplinkBursts.isNotEmpty &&
        t - _uplinkBursts.last[1] > _lineAge) {
      _uplinkBursts.removeLast();
    }

    // Core button feedback: the core turns white while armed and eases back
    // to cyan at rest (smoothed like the rest of the HUD).
    final targetActive = _armed ? 1.0 : 0.0;
    _coreActive += (targetActive - _coreActive) * 0.35;

    // Trash icon (M-mode press): the emphasis (scale + color shift) eases
    // in while the finger sits on the icon and back once it leaves.
    final double trashTarget = (_corePressed && _trashHot) ? 1.0 : 0.0;
    _trashEase += (trashTarget - _trashEase) * 0.35;

    // Repaint only the HUD layer — no per-frame widget rebuild (that was
    // the remaining source of the standby stutter).
    final ro = _paintKey.currentContext?.findRenderObject();
    if (ro != null) {
      ro.markNeedsPaint();
    }
  }

  // The app went to the background (HOME / app switch). F mode keeps
  // recording while away (the session runs for the page's lifetime), so a
  // small floating icon marks it on top of the other apps — tapping the
  // icon (or the notification) returns to this app, which then hides it
  // on resume.
  //
  // The "recording in the background" foreground service (which keeps the
  // mic session alive in the background) is started only while the app is
  // in the foreground — Android 14+ rejects a microphone-type foreground
  // service started from the background (SecurityException: RECORD_AUDIO
  // is a foreground-only permission) — and the floating icon is shown
  // only while the app is in the background.
  bool _overlayServiceRunning = false;
  bool _appResumed = true;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (state == AppLifecycleState.paused) {
      _appResumed = false;
      if (_fullMode && _micOpen && (_link?.isConnected ?? false)) {
        unawaited(_showBackgroundIndicator());
      }
    } else if (state == AppLifecycleState.resumed) {
      _appResumed = true;
      unawaited(_hideBackgroundIndicator());
    }
  }

  /// Keeps the "recording in the background" foreground service in sync
  /// with the state (F mode + mic open + link up). Called from the
  /// foreground events that change any of those.
  Future<void> _syncBackgroundIndicator() async {
    final bool wanted =
        _fullMode && _micOpen && (_link?.isConnected ?? false);
    try {
      if (wanted && !_overlayServiceRunning) {
        if (!_appResumed) return; // picked up on resume
        final bool ok = await _native.startRecordingService();
        if (ok) {
          _overlayServiceRunning = true;
        } else if (mounted) {
          // Overlay permission missing: no indicator at all (neither icon
          // nor notification) — tell the user; it is shown again on every
          // later attempt, not just once.
          _showError(AppLocalizations.of(context)!.vaOverlayPermission);
        }
      } else if (!wanted && _overlayServiceRunning) {
        _overlayServiceRunning = false;
        await _native.stopRecordingService();
      }
    } catch (_) {
      // The channel is missing (shouldn't happen) — the recording itself
      // is unaffected, only the indicator may be absent/stale.
    }
  }

  /// Background transition: show the floating icon (or, when the service
  /// cannot run, hint about the missing permission — every time).
  Future<void> _showBackgroundIndicator() async {
    try {
      if (_overlayServiceRunning) {
        await _native.showRecordingOverlayIcon();
        return;
      }
      // Service not running: either the condition was met while the app
      // was already in the background (a microphone foreground service
      // cannot be started there — the icon is skipped this time, the
      // service is started on resume), or the overlay permission is
      // missing (hint again).
      final bool granted = await _native.overlayPermissionGranted();
      if (!granted && mounted) {
        _showError(AppLocalizations.of(context)!.vaOverlayPermission);
      }
    } catch (_) {
      // The channel is missing (shouldn't happen) — the recording itself
      // is unaffected, only the indicator is absent.
    }
  }

  /// Foreground return: hide the floating icon, and (re)start the service
  /// if the condition holds but it is not running yet (it was met while
  /// the app was in the background, where it could not be started).
  Future<void> _hideBackgroundIndicator() async {
    try {
      if (_overlayServiceRunning) {
        await _native.hideRecordingOverlayIcon();
      }
    } catch (_) {
      // The channel is missing (shouldn't happen) — the recording itself
      // is unaffected, only the indicator may be absent.
    }
    await _syncBackgroundIndicator();
  }

  // ----------------------------------------------------------------- view

  @override
  Widget build(BuildContext context) {
    // Fullscreen HUD: no AppBar. The body extends behind the status bar
    // (extendBody) and the back button + mode switch are overlaid in the
    // top corners, just below the status bar.
    final double topInset = MediaQuery.of(context).viewPadding.top;
    final Size screen = MediaQuery.of(context).size;
    // The HUD geometry (ring, text) is keyed to the screen's short side, so
    // it is identical in every orientation. The HUD cluster is bottom-
    // anchored; the band above it is reserved for the server text display.
    // The extra 1.5x height keeps landscape (short screen) scrollable
    // instead of clipping (canvas drawing fails silently — no overflow bars
    // to catch it).
    final double layoutM = math.min(screen.width, screen.height);
    final double contentHeight = math.max(screen.height, 1.5 * layoutM);

    return Scaffold(
      extendBody: true,
      body: Stack(
        fit: StackFit.expand,
        children: [
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: RadialGradient(
                center: Alignment.center,
                radius: 1.15,
                colors: [Color(0xFF081625), Color(0xFF020509)],
              ),
            ),
          ),
          SingleChildScrollView(
            controller: _scrollCtrl,
            child: SizedBox(
              height: contentHeight,
              width: double.infinity,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onPanDown: _onHudPressDown,
                onPanUpdate: _onHudPressUpdate,
                onPanEnd: _onHudPressEnd,
                onPanCancel: _onHudPressCancel,
                child: CustomPaint(
                  key: _paintKey,
                  painter: _VoiceAssistantPainter(this, layoutM),
                ),
              ),
            ),
          ),
          // Text message band: floats over the page background (transparent
          // fill — the user's call 2026-12-26; only a thin cyan border
          // marks it) above the HUD. Its bottom edge clears the HIGHEST
          // ring element (the outer tick tips at c.dy - rOuter - 0.022m =
          // screen.height - 1.147*layoutM) plus a 0.03m gap; landscape
          // gets a short top band instead of an inverted box. Always
          // visible (the user's call 2026-12-26: while disconnected the
          // empty band read as a layout hole) — until the first message
          // arrives it shows a dim placeholder line instead of the log.
          Positioned(
            top: topInset + 60,
            left: 24,
            right: 24,
            bottom: math.max(
                0,
                screen.height -
                    math.max(topInset + 160,
                        screen.height - 1.177 * layoutM)),
            child: Container(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: _cyan.withValues(alpha: 0.15),
                  width: 1,
                ),
              ),
              child: _textLog.isEmpty
                  ? Center(
                      child: Text(
                        'AWAITING SERVER TEXT',
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 12,
                          height: 1.3,
                          letterSpacing: 2,
                          color: _cyan.withValues(alpha: 0.5),
                        ),
                      ),
                    )
                  : ListView.builder(
                      controller: _textScrollCtrl,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 8),
                      itemCount: _textLog.length,
                      itemBuilder: (context, index) {
                        final entry = _textLog[index];
                        final color = _textColors[
                            entry.colorIdx.clamp(0, _textColors.length - 1)];
                        return Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: Text(
                            entry.text,
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 12,
                              height: 1.3,
                              color: color,
                              fontWeight: entry.bold
                                  ? FontWeight.w700
                                  : FontWeight.w400,
                            ),
                          ),
                        );
                      },
                    ),
            ),
          ),
          Positioned(
            top: topInset + 8,
            left: 4,
            right: 12,
            child: Row(
              children: [
                const BackButton(color: Colors.white),
                const Spacer(),
                // Recording mode: a standard Material switch with the mode
                // letter inside the track, centered in the half the thumb
                // isn't occupying: M (manual: press & hold anywhere on the
                // HUD) with the thumb on the left, F (full: continuous
                // recording until the page is left) on the right.
                //
                // M3 geometry: switch box 52x48, track 52x32 (centered),
                // thumb spans x 8..24 when off and x 24..48 when on — so
                // the empty halves are centered at x 38 (off) and x 12
                // (on), i.e. alignment 2*x/52 - 1 = +0.46 / -0.54.
                Stack(
                  alignment: Alignment.center,
                  children: [
                    Switch(
                      value: _fullMode,
                      onChanged: _onFullModeChanged,
                      // OFF = gray track + light gray thumb (user's spec);
                      // ON = deep teal track — reads as "active" while
                      // staying in the page's navy/cyan family (bright
                      // green clashed with the dark HUD). White thumb and
                      // letter in both states. No track outline (M3's
                      // default gray ring looked heavy on the dark HUD).
                      trackColor: WidgetStateProperty.resolveWith(
                        (states) => states.contains(WidgetState.selected)
                            ? const Color(0xFF0E7490)
                            : const Color(0xFF757575),
                      ),
                      trackOutlineColor:
                          WidgetStatePropertyAll(Colors.transparent),
                      thumbColor: WidgetStateProperty.resolveWith(
                        (states) => states.contains(WidgetState.selected)
                            ? Colors.white
                            : const Color(0xFFCCCCCC),
                      ),
                    ),
                    // Letter overlay. The SizedBox MUST match the M3 switch
                    // box (52x48): under the Stack's default loose fit a
                    // bare AnimatedAlign is sized to the Text and then
                    // centered by the Stack, silently ignoring its
                    // alignment (the letter ends up on top of the thumb).
                    // With an explicit size the AnimatedAlign fills the box
                    // and its alignment maps onto the track.
                    // IgnorePointer: the letter must not eat taps — every
                    // tap goes to the real Switch below.
                    IgnorePointer(
                      child: SizedBox(
                        width: 52,
                        height: 48,
                        child: AnimatedAlign(
                          duration: const Duration(milliseconds: 180),
                          curve: Curves.easeInOut,
                          alignment: _fullMode
                              ? const Alignment(-0.54, 0)
                              : const Alignment(0.46, 0),
                          child: Text(
                            _fullMode ? 'F' : 'M',
                            style: const TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w700,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(width: 12),
                // PC link status: green while the encrypted connection is
                // up AND its automatic key check (TEST) passed, amber while
                // up but the key is not verified yet, dim when down (the
                // settings page shows the detail).
                if (_link != null)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 8,
                        height: 8,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: _linkColor(_link!),
                        ),
                      ),
                      const SizedBox(width: 5),
                      Text(
                        AppLocalizations.of(context)!.vaLink,
                        style: TextStyle(
                          fontSize: 11,
                          fontFamily: 'monospace',
                          color: _linkColor(_link!),
                        ),
                      ),
                    ],
                  ),
                // PC link settings (the gear, right of the M/F switch).
                IconButton(
                  onPressed: _openSettings,
                  icon: const Icon(Icons.settings, color: Colors.white),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ------------------------------------------------------ Voice Assistant HUD

const Color _cyan = Color(0xFF35D6FF);
const Color _cyanBright = Color(0xFF7FE9FF);
const double _rad = math.pi / 180;

class _VoiceAssistantPainter extends CustomPainter {
  _VoiceAssistantPainter(this.home, this.layoutM);

  /// Live model. The painter object is recreated on widget rebuilds, but it
  /// always reads the state's current values at paint time.
  final _VoiceAssistantPageState home;

  // The screen's short side (passed from build): the ring and text are
  // sized off it, not off the canvas — the canvas is taller than the
  // screen when the page is scrollable (landscape).
  final double layoutM;

  // Cached geometry: the tick ring never moves, and the dashed ring is a
  // static path rotated with a canvas transform — both are rebuilt only
  // when the canvas size changes (previously 117 path ops per frame).
  Path? _tickPath;
  Path? _dashPath;
  // The trash-can glyph (M-mode DROP target), in base-radius units — see
  // _trashIcon.
  Path? _trashPath;
  double _geoM = -1;
  Offset _geoC = Offset.zero;

  @override
  void paint(Canvas canvas, Size size) {
    final m = layoutM;
    // The HUD cluster (ring + rate chips + wave/data lines, all keyed to
    // c) is bottom-anchored: its lowest element (the uplink data line at
    // c.dy + 0.615m) keeps a small margin above the canvas bottom; the
    // empty band above is reserved for the server text display.
    // (Was size.height / 2: title above the ring, status lines below.)
    final c = Offset(size.width / 2, size.height - 0.665 * m);

    final rOuter = 0.46 * m;
    final rSeg = 0.385 * m;
    final rDash = 0.315 * m;
    final rCoreHousing = 0.16 * m;
    final coreR = 0.09 * m * (1 + 0.55 * home._smooth);

    final now = home._now;
    final level = home._smooth;

    if (_geoM != m || _geoC != c) {
      _geoM = m;
      _geoC = c;
      final tickPath = Path();
      for (var i = 0; i < 72; i++) {
        final a = i * (2 * math.pi / 72);
        final long = i % 9 == 0;
        final len = (long ? 0.022 : 0.012) * m;
        final ca = math.cos(a);
        final sa = math.sin(a);
        tickPath.moveTo(c.dx + ca * rOuter, c.dy + sa * rOuter);
        tickPath.lineTo(c.dx + ca * (rOuter + len), c.dy + sa * (rOuter + len));
      }
      _tickPath = tickPath;
      final dashPath = Path();
      for (var i = 0; i < 45; i++) {
        // forceMoveTo: true keeps each dash an isolated subpath (no
        // connector lines between consecutive dashes).
        dashPath.arcTo(
          Rect.fromCircle(center: c, radius: rDash),
          i * 8.0 * _rad,
          3 * _rad,
          true,
        );
      }
      _dashPath = dashPath;
      _trashPath = _buildTrashPath(0.075 * m);
    }

    // --- crosshair ---------------------------------------------------
    final cross = Paint()
      ..color = _cyan.withValues(alpha: 0.10)
      ..strokeWidth = 1;
    final gap = 0.21 * m;
    canvas.drawLine(Offset(c.dx - rOuter, c.dy), Offset(c.dx - gap, c.dy), cross);
    canvas.drawLine(Offset(c.dx + gap, c.dy), Offset(c.dx + rOuter, c.dy), cross);
    canvas.drawLine(Offset(c.dx, c.dy - rOuter), Offset(c.dx, c.dy - gap), cross);
    canvas.drawLine(Offset(c.dx, c.dy + gap), Offset(c.dx, c.dy + rOuter), cross);

    // --- outer tick ring ----------------------------------------------
    // Static geometry (cached above); only the alpha follows the voice.
    final tickPaint = Paint()
      ..color = _cyan.withValues(alpha: 0.22 + 0.25 * level)
      ..strokeWidth = 1.4;
    canvas.drawPath(_tickPath!, tickPaint);

    // --- rotating segmented arcs ---------------------------------------
    final segPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.6
      ..strokeCap = StrokeCap.round
      ..color = _cyan.withValues(alpha: 0.55 + 0.35 * level);
    // Constant angular speed on purpose: multiplying the ever-growing
    // `now` by a voice-modulated speed made the arcs jump back and
    // forward ("晃来晃去"). The user wants a steady, voice-independent pace.
    final rot1 = now * 0.35;
    for (var i = 0; i < 3; i++) {
      canvas.drawArc(
        Rect.fromCircle(center: c, radius: rSeg),
        rot1 + i * (2 * math.pi / 3),
        100 * _rad,
        false,
        segPaint,
      );
    }

    // --- counter-rotating dashed ring ----------------------------------
    final dashPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2
      ..color = _cyan.withValues(alpha: 0.38);
    // Static dash geometry rotated with a transform (no per-frame path
    // rebuild); constant angular speed, voice-independent.
    final rot2 = -now * 0.22;
    canvas.save();
    canvas.translate(c.dx, c.dy);
    canvas.rotate(rot2);
    canvas.translate(-c.dx, -c.dy);
    canvas.drawPath(_dashPath!, dashPaint);
    canvas.restore();

    // --- expanding voice ripples ---------------------------------------
    // Each ring is born at the core housing and expands outward while
    // fading. Its speed and brightness follow the voice, so speech makes
    // the ripples surge outward and silence lets them drift slowly.
    for (final r in home._ripples) {
      final p = r.progress.clamp(0.0, 1.0);
      final eased = 1 - (1 - p) * (1 - p); // easeOutQuad
      final radius = rCoreHousing + (rOuter - rCoreHousing) * eased;
      final fade = 1 - p;
      final alpha = fade * (0.10 + 0.30 * (0.3 + 0.7 * r.strength));
      canvas.drawCircle(
        c,
        radius,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.2 + 2.5 * r.strength * fade
          ..color = _cyan.withValues(alpha: alpha),
      );
    }

    // --- input wave + uplink data lines (scroll right -> left) ----------
    // Upper line: the live mic level, one sample per ~32 ms chunk — its
    // shape is the voice. Lower line: uplink activity — a mark per 32 ms
    // chunk actually sent to the PC, so runs of segments are data in
    // flight and the gaps are silence (VAD) or a dropped link. New samples
    // enter at the right and scroll off the left at a steady,
    // voice-independent pace (both lines in sync).
    final lineX1 = c.dx + 0.44 * m;
    final lineW = 0.88 * m;
    final lineSpeed = 0.12 * m; // px/s
    final maxAge = lineW / lineSpeed;
    // The lines fade out toward both ends of the band; content scrolls
    // underneath (new samples fade in on the right, old ones fade out
    // on the left).
    final lineFadeRect = Rect.fromLTWH(lineX1 - lineW, 0, lineW, 1);

    if (home._waveT.length > 1) {
      final wave = Path();
      var started = false;
      for (var i = 0; i < home._waveT.length; i++) {
        final age = now - home._waveT[i];
        if (age > maxAge) continue; // ran off the left edge
        final x = lineX1 - age * lineSpeed;
        final y = c.dy + 0.545 * m - home._waveA[i] * 0.040 * m;
        if (started) {
          wave.lineTo(x, y);
        } else {
          wave.moveTo(x, y);
          started = true;
        }
      }
      if (started) {
        canvas.drawPath(
          wave,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.6
            ..strokeCap = StrokeCap.round
            ..shader = LinearGradient(
              colors: [
                _cyan.withValues(alpha: 0),
                _cyan.withValues(alpha: 0.55),
                _cyan.withValues(alpha: 0.55),
                _cyan.withValues(alpha: 0),
              ],
              stops: const [0.0, 0.12, 0.88, 1.0],
            ).createShader(lineFadeRect),
        );
      }
    }

    final bursts = home._uplinkBursts;
    if (bursts.isNotEmpty) {
      final data = Path();
      for (final b in bursts) {
        final double t0 = b[0]; // older end
        final double t1 = b[1]; // newer end
        if (now - t1 > maxAge) continue; // ran off the left edge
        final y = c.dy + 0.615 * m;
        data.moveTo(lineX1 - (now - t1) * lineSpeed, y);
        data.lineTo(lineX1 - (now - t0) * lineSpeed, y);
      }
      canvas.drawPath(
        data,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.6
          ..strokeCap = StrokeCap.round
          ..shader = LinearGradient(
            colors: [
              _cyanBright.withValues(alpha: 0),
              _cyanBright.withValues(alpha: 0.8),
              _cyanBright.withValues(alpha: 0.8),
              _cyanBright.withValues(alpha: 0),
            ],
            stops: const [0.0, 0.12, 0.88, 1.0],
          ).createShader(lineFadeRect),
      );
    }

    // --- core housing ring ---------------------------------------------
    canvas.drawCircle(
      c,
      rCoreHousing,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2
        ..color = _cyan.withValues(alpha: 0.35),
    );

    // --- energy core (hollow circle, thick edge — user's request) -------
    // Still pulses with the voice via coreR; bright highlight blue while
    // armed, and at rest the exact same color + alpha as the outer
    // segmented arcs (eased by home._coreActive).
    final coreColor = Color.lerp(
      _cyan.withValues(alpha: 0.55),
      _cyanBright,
      home._coreActive,
    )!;
    canvas.drawCircle(
      c,
      coreR,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.010 * m
        ..color = coreColor,
    );

    // --- trash icon (M-mode press: slide the finger onto it to DROP) ------
    // While holding in M mode the icon sits below the press point (above
    // it near the bottom edge). It eases up (scale + a warm color) while
    // the finger rests on it — releasing there sends DROP instead of END.
    if (home._corePressed) {
      _trashIcon(canvas, size.height, m);
    }

    // --- text readouts ----------------------------------------------------
    // Up/down PCM rate: a filled direction arrow (up = app -> PC, down =
    // PC -> app) plus the rate, one compact block per side.
    _bandReadout(
      canvas,
      home._upRate,
      Offset(c.dx - 0.27 * m, c.dy - 0.34 * m),
      m,
      up: true,
    );
    _bandReadout(
      canvas,
      home._dnRate,
      Offset(c.dx + 0.27 * m, c.dy - 0.34 * m),
      m,
      up: false,
    );
  }

  /// Up/down PCM rate readout: a filled direction arrow, a small gap,
  /// then "x.x KB/s" — one compact block centered at [center], with the
  /// same backplate as the other readouts behind the whole thing.
  /// [rate] is PCM payload bytes per second; [m] is the screen's short side.
  void _bandReadout(
    Canvas canvas,
    double rate,
    Offset center,
    double m, {
    required bool up,
  }) {
    final fontSize = 0.026 * m;
    final color = _cyan.withValues(alpha: 0.75);
    // The arrow is sized to the glyph cap height (~0.72 x fontSize for the
    // mono font), so it sits level with the numbers instead of towering
    // over them.
    final arrowH = 0.72 * fontSize;
    final arrowW = 0.6 * arrowH;
    final gap = 0.010 * m;
    final painter = _getPainter('${(rate / 1024).toStringAsFixed(1)} KB/s',
        fontSize, color, 0, true);
    final blockW = arrowW + gap + painter.width;
    final left = center.dx - blockW / 2;
    final pad = fontSize * 0.6;

    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(
          left - pad,
          center.dy - painter.height / 2 - pad,
          blockW + pad * 2,
          painter.height + pad * 2,
        ),
        Radius.circular(fontSize * 0.8),
      ),
      Paint()..color = const Color(0xB4020509),
    );

    // Filled arrow: triangular head (top/bottom) over a slim shaft.
    final ax = left + arrowW / 2;
    final ay = center.dy;
    final headY = 0.42 * arrowH;
    final path = Path();
    if (up) {
      path
        ..moveTo(ax, ay - arrowH / 2)
        ..lineTo(ax + arrowW / 2, ay - arrowH / 2 + headY)
        ..lineTo(ax + 0.13 * arrowW, ay - arrowH / 2 + headY)
        ..lineTo(ax + 0.13 * arrowW, ay + arrowH / 2)
        ..lineTo(ax - 0.13 * arrowW, ay + arrowH / 2)
        ..lineTo(ax - 0.13 * arrowW, ay - arrowH / 2 + headY)
        ..lineTo(ax - arrowW / 2, ay - arrowH / 2 + headY)
        ..close();
    } else {
      path
        ..moveTo(ax, ay + arrowH / 2)
        ..lineTo(ax + arrowW / 2, ay + arrowH / 2 - headY)
        ..lineTo(ax + 0.13 * arrowW, ay + arrowH / 2 - headY)
        ..lineTo(ax + 0.13 * arrowW, ay - arrowH / 2)
        ..lineTo(ax - 0.13 * arrowW, ay - arrowH / 2)
        ..lineTo(ax - 0.13 * arrowW, ay + arrowH / 2 - headY)
        ..lineTo(ax - arrowW / 2, ay + arrowH / 2 - headY)
        ..close();
    }
    canvas.drawPath(path, Paint()..color = _cyanBright.withValues(alpha: 0.85));

    painter.paint(
      canvas,
      Offset(left + arrowW + gap, center.dy - painter.height / 2),
    );
  }

  /// The M-mode DROP target: a trash-can icon on a dark backplate, centered
  /// a fixed distance below the press point (flipping above it near the
  /// bottom edge — the state's [_trashCenter] uses the same formula). The
  /// emphasis [home._trashEase] (0 at rest, 1 while the finger is on it)
  /// scales the icon up and shifts it from cyan to a warm "delete" orange.
  void _trashIcon(Canvas canvas, double canvasH, double m) {
    final double baseR = 0.075 * m;
    final double ease = home._trashEase;
    final double r = baseR * (1 + 0.35 * ease);
    final double offset = 0.24 * m;
    double y = home._pressPos.dy + offset;
    if (y > canvasH - 0.10 * m) {
      y = home._pressPos.dy - offset;
    }
    final Offset center = Offset(home._pressPos.dx, y);
    // Full-bright cyan at rest: the glyph sits on a dark backplate, so it
    // must read clearly the moment the M-mode press shows it.
    final Color iconColor = Color.lerp(_cyan, const Color(0xFFFF7A59), ease)!;

    canvas.drawCircle(
      center,
      r + 0.014 * m,
      Paint()..color = const Color(0xCC020509),
    );
    canvas.drawCircle(
      center,
      r,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.2
        ..color = iconColor.withValues(alpha: 0.95),
    );
    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.scale(r / baseR, r / baseR);
    canvas.drawPath(
      _trashPath!,
      Paint()
        ..style = PaintingStyle.stroke
        // In base-R units like the path coordinates (absolute px), not
        // raw px: at rest the glyph strokes ≈ 8.5 px wide.
        ..strokeWidth = 0.105 * baseR
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..color = iconColor,
    );
    canvas.restore();
  }

  /// The trash-can glyph in base-radius units (see [_trashIcon]): a lid bar
  /// with a small handle, a tapered body, and three inner ribs.
  static Path _buildTrashPath(double baseR) {
    final Path p = Path();
    // lid
    p.moveTo(-0.50 * baseR, -0.34 * baseR);
    p.lineTo(0.50 * baseR, -0.34 * baseR);
    // handle
    p.moveTo(-0.15 * baseR, -0.34 * baseR);
    p.lineTo(-0.15 * baseR, -0.52 * baseR);
    p.lineTo(0.15 * baseR, -0.52 * baseR);
    p.lineTo(0.15 * baseR, -0.34 * baseR);
    // body (tapered): left edge, bottom, right edge
    p.moveTo(-0.38 * baseR, -0.16 * baseR);
    p.lineTo(-0.28 * baseR, 0.52 * baseR);
    p.moveTo(0.38 * baseR, -0.16 * baseR);
    p.lineTo(0.28 * baseR, 0.52 * baseR);
    p.moveTo(-0.28 * baseR, 0.52 * baseR);
    p.lineTo(0.28 * baseR, 0.52 * baseR);
    // inner ribs
    p.moveTo(-0.12 * baseR, -0.02 * baseR);
    p.lineTo(-0.09 * baseR, 0.34 * baseR);
    p.moveTo(0.0, -0.02 * baseR);
    p.lineTo(0.0, 0.34 * baseR);
    p.moveTo(0.12 * baseR, -0.02 * baseR);
    p.lineTo(0.09 * baseR, 0.34 * baseR);
    return p;
  }

  /// Cached TextPainter (keyed by text + style); the bandwidth readouts
  /// look this up to lay the arrow next to the exact text width.
  TextPainter _getPainter(
    String text,
    double fontSize,
    Color color,
    double letterSpacing,
    bool mono,
  ) {
    final key =
        '$text|${fontSize.toStringAsFixed(2)}|${color.toARGB32()}|$letterSpacing|$mono';
    final cache = home._textCache;
    var painter = cache[key];
    if (painter == null) {
      painter = TextPainter(
        text: TextSpan(
          text: text,
          style: TextStyle(
            fontSize: fontSize,
            color: color,
            letterSpacing: letterSpacing,
            fontFamily: mono ? 'monospace' : null,
            fontWeight: FontWeight.w500,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      cache[key] = painter;
      // Bound the cache: the UPLINK/DOWNLINK readouts vary continuously
      // while the link is busy, so the map would otherwise grow without
      // limit over a long session. Dropping the oldest entry only re-costs
      // one layout.
      if (cache.length > 400) {
        cache.remove(cache.keys.first);
      }
    }
    return painter;
  }

  @override
  bool shouldRepaint(covariant _VoiceAssistantPainter oldDelegate) => true;
}

// -------------------------------------------------------- settings (page)

const Color _kFieldFill = Color(0xFF0E1B2A);
const Color _kFieldBorder = Color(0xFF1E3A52);
const Color _kLabel = Color(0xFF9FB8CC);
const Color _kError = Color(0xFFFF8A80);

/// Settings for the Voice Assistant PC link: the server address, the 16
/// byte AES key and the VAD toggle. Reached from the gear button in the
/// VA page's top bar (right of the M/F switch).
///
/// The VAD switch applies immediately; the server fields are applied by
/// the Save button: it validates, persists, restarts the link, and waits
/// for the link's automatic key check (the TEST the link sends on every
/// connect — a reply proves the shared key; with a wrong key the server
/// drops the frame and never answers). A passing check pops back to the
/// VA page; a failure keeps the settings on screen so the user can fix
/// them and re-save.
///
/// The connection box below shows the live link state: "connected" only
/// once the key check has passed, otherwise the reason — verifying, no
/// TEST reply, key mismatch (undecodable frames), or the failed connect
/// error — with the link retrying in the background.
class VaSettingsPage extends StatefulWidget {
  const VaSettingsPage({
    super.key,
    required this.settings,
    required this.link,
  });

  final VaSettings settings;
  final VaLink link;

  @override
  State<VaSettingsPage> createState() => _VaSettingsPageState();
}

class _VaSettingsPageState extends State<VaSettingsPage> {
  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();
  late final TextEditingController _hostCtrl;
  late final TextEditingController _portCtrl;
  late final TextEditingController _keyCtrl;
  bool _keyVisible = false;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _hostCtrl = TextEditingController(text: widget.settings.host);
    _portCtrl = TextEditingController(text: '${widget.settings.port}');
    _keyCtrl = TextEditingController(text: widget.settings.key);
    widget.link.addListener(_onLinkChanged);
  }

  @override
  void dispose() {
    widget.link.removeListener(_onLinkChanged);
    _hostCtrl.dispose();
    _portCtrl.dispose();
    _keyCtrl.dispose();
    super.dispose();
  }

  void _onLinkChanged() => setState(() {});

  InputDecoration _fieldDecoration(String label,
      {String? hint, Widget? suffixIcon}) {
    return InputDecoration(
      labelText: label,
      hintText: hint,
      suffixIcon: suffixIcon,
      labelStyle: const TextStyle(color: _kLabel),
      hintStyle: const TextStyle(color: Color(0xFF44607A)),
      filled: true,
      fillColor: _kFieldFill,
      border: const OutlineInputBorder(
        borderRadius: BorderRadius.all(Radius.circular(10)),
        borderSide: BorderSide(color: _kFieldBorder),
      ),
      enabledBorder: const OutlineInputBorder(
        borderRadius: BorderRadius.all(Radius.circular(10)),
        borderSide: BorderSide(color: _kFieldBorder),
      ),
      focusedBorder: const OutlineInputBorder(
        borderRadius: BorderRadius.all(Radius.circular(10)),
        borderSide: BorderSide(color: _cyan),
      ),
      errorBorder: const OutlineInputBorder(
        borderRadius: BorderRadius.all(Radius.circular(10)),
        borderSide: BorderSide(color: _kError),
      ),
      focusedErrorBorder: const OutlineInputBorder(
        borderRadius: BorderRadius.all(Radius.circular(10)),
        borderSide: BorderSide(color: _kError),
      ),
      errorStyle: const TextStyle(color: _kError, fontSize: 12),
    );
  }

  String? _validateHost(String? value) {
    if (value == null || value.trim().isEmpty) {
      return 'required';
    }
    return null;
  }

  String? _validatePort(String? value) {
    if (value == null) return null;
    final int? port = int.tryParse(value.trim());
    if (port == null || port <= 0 || port > 65535) {
      return '1-65535';
    }
    return null;
  }

  String? _validateKey(AppLocalizations l10n, String? value) {
    // An empty key is valid: it means the all-zero default (the server
    // uses the same default when started without a config file).
    if (value == null || value.isEmpty) return null;
    if (value.length != VaSettings.keyLength) {
      return l10n.vaKeyLength;
    }
    for (final int c in value.codeUnits) {
      if (c < 0x20 || c > 0x7e) {
        return l10n.vaKeyAscii;
      }
    }
    return null;
  }

  Future<void> _save() async {
    if (_saving) return;
    if (!_formKey.currentState!.validate()) return;
    setState(() => _saving = true);
    widget.settings
      ..host = _hostCtrl.text.trim()
      ..port = int.parse(_portCtrl.text.trim())
      ..key = _keyCtrl.text;
    await widget.settings.save();
    // Notify (the VA page re-reads the settings through its listener),
    // then restart the link with the new address/key.
    widget.settings.commit();
    await widget.link.restart();
    if (!mounted) return;

    // Verify the key (see the class doc): wait for the link, then for the
    // result of its automatic key check. A passing check pops back; a
    // failure keeps the settings so the user can fix them and re-save.
    final AppLocalizations l10n = AppLocalizations.of(context)!;
    final bool connected =
        await widget.link.waitConnected(timeout: const Duration(seconds: 5));
    if (!connected) {
      _saveError(l10n.vaConnectFailed);
      return;
    }
    final bool ok =
        await widget.link.waitKeyVerified(timeout: const Duration(seconds: 4));
    if (!ok) {
      _saveError(l10n.vaTestFailed);
      return;
    }
    if (!mounted) return;
    setState(() => _saving = false);
    Navigator.of(context).pop();
  }

  void _saveError(String message) {
    if (!mounted) return;
    setState(() => _saving = false);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            message,
            style: const TextStyle(color: Color(0xFFFFB4A8)),
          ),
          backgroundColor: const Color(0xFF152230),
        ),
      );
  }

  void _onVadChanged(bool value) {
    widget.settings
      ..vadEnabled = value
      ..commit()
      ..save();
    // Rebuild so the switch renders the new state (it is a controlled
    // widget: without a rebuild it would snap back to the old value).
    setState(() {});
  }

  void _onAecChanged(bool value) {
    widget.settings
      ..aecEnabled = value
      ..commit()
      ..save();
    // Same controlled-widget reason as _onVadChanged; the VA page listener
    // restarts the mic session so the native config follows the toggle.
    setState(() {});
  }

  void _onRateChanged(int value) {
    widget.settings
      ..sampleRate = value
      ..commit()
      ..save();
    // Same controlled-widget reason as _onVadChanged; the VA page listener
    // restarts the mic session, re-inits the player and re-sends RATE, so
    // the new rate takes effect (an open recording lands on the next one).
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final AppLocalizations l10n = AppLocalizations.of(context)!;
    final VaSettings settings = widget.settings;
    final VaLink link = widget.link;

    return Scaffold(
      extendBody: true,
      appBar: AppBar(
        backgroundColor: const Color(0xFF081625),
        foregroundColor: Colors.white,
        title: Text(l10n.vaSettingsTitle),
      ),
      body: DecoratedBox(
        decoration: const BoxDecoration(
          gradient: RadialGradient(
            center: Alignment.center,
            radius: 1.15,
            colors: [Color(0xFF081625), Color(0xFF020509)],
          ),
        ),
        child: Form(
          key: _formKey,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
            children: [
              _sectionLabel(l10n.vaServer),
              const SizedBox(height: 12),
              TextFormField(
                controller: _hostCtrl,
                style: const TextStyle(color: Colors.white),
                decoration: _fieldDecoration(
                  l10n.vaServerHost,
                  hint: l10n.vaHostHint,
                ),
                validator: _validateHost,
                onEditingComplete: _save,
              ),
              const SizedBox(height: 12),
              TextFormField(
                controller: _portCtrl,
                keyboardType: TextInputType.number,
                maxLength: 5,
                style: const TextStyle(color: Colors.white),
                decoration: _fieldDecoration(
                  l10n.vaServerPort,
                  hint: '8888',
                ),
                validator: _validatePort,
                onEditingComplete: _save,
              ),
              const SizedBox(height: 12),
              TextFormField(
                controller: _keyCtrl,
                obscureText: !_keyVisible,
                maxLength: VaSettings.keyLength,
                style: const TextStyle(
                  color: Colors.white,
                  fontFamily: 'monospace',
                ),
                decoration: _fieldDecoration(
                  l10n.vaKey,
                  hint: l10n.vaKeyHint,
                  suffixIcon: IconButton(
                    icon: Icon(
                      _keyVisible ? Icons.visibility_off : Icons.visibility,
                      color: _kLabel,
                    ),
                    onPressed: () {
                      setState(() => _keyVisible = !_keyVisible);
                    },
                  ),
                ),
                validator: (String? value) => _validateKey(l10n, value),
                onEditingComplete: _save,
              ),

              const SizedBox(height: 10),
              _sectionLabel(l10n.vaVad),
              SwitchListTile(
                value: settings.vadEnabled,
                onChanged: _onVadChanged,
                title: const Text(
                  'Silero VAD',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontFamily: 'Droid Sans Fallback',
                  ),
                ),
                activeColor: _cyan,
                secondary: const Icon(Icons.graphic_eq, color: _cyan),
              ),

              const SizedBox(height: 10),
              _sectionLabel(l10n.vaAecSection),
              SwitchListTile(
                value: settings.aecEnabled,
                onChanged: _onAecChanged,
                title: const Text(
                  'AEC',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontFamily: 'Droid Sans Fallback',
                  ),
                ),
                activeColor: _cyan,
                secondary: const Icon(Icons.surround_sound, color: _cyan),
              ),

              const SizedBox(height: 10),
              _sectionLabel(l10n.vaSampleRate),
              const SizedBox(height: 8),
              DropdownButtonFormField<int>(
                value: settings.sampleRate,
                decoration: const InputDecoration(
                  filled: true,
                  fillColor: _kFieldFill,
                  contentPadding:
                      EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.all(Radius.circular(10)),
                    borderSide: BorderSide(color: _kFieldBorder),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.all(Radius.circular(10)),
                    borderSide: BorderSide(color: _kFieldBorder),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.all(Radius.circular(10)),
                    borderSide: BorderSide(color: _cyan),
                  ),
                ),
                dropdownColor: _kFieldFill,
                borderRadius: BorderRadius.circular(10),
                icon: const Icon(Icons.arrow_drop_down,
                    color: _kLabel, size: 28),
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  fontFamily: 'Droid Sans Fallback',
                ),
                items: VaSettings.rateOptions
                    .map((int r) => DropdownMenuItem<int>(
                          value: r,
                          child: Text(
                            '$r Hz',
                            style: const TextStyle(color: Colors.white),
                          ),
                        ))
                    .toList(),
                onChanged: (int? v) {
                  if (v != null) _onRateChanged(v);
                },
              ),

              const SizedBox(height: 10),
              _sectionLabel(l10n.vaConnection),
              const SizedBox(height: 8),
              // Connection status: green only while the link is up AND the
              // automatic key check (TEST) passed — that is what "connected"
              // means here. Amber for every "up but unverified" state
              // (verifying, no TEST reply, key mismatch) and for a failed
              // connect attempt (with its reason); dim while connecting or
              // not configured.
              Container(
                width: double.infinity,
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                decoration: BoxDecoration(
                  color: _kFieldFill,
                  borderRadius: const BorderRadius.all(Radius.circular(10)),
                  border: Border.all(color: _kFieldBorder),
                ),
                child: Row(
                  children: [
                    Container(
                      width: 10,
                      height: 10,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: _statusColor(link, settings),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        _statusText(l10n, link, settings),
                        style: TextStyle(
                          color: _statusColor(link, settings),
                          fontSize: 14,
                          fontFamily: 'monospace',
                        ),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 24),
              SizedBox(
                width: double.infinity,
                height: 46,
                child: ElevatedButton(
                  onPressed: _saving ? null : _save,
                  child: Text(
                    _saving ? l10n.vaVerifying : l10n.vaSave,
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                      fontFamily: subFontFamily,
                      color: mainTextColor,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // Green only while connected AND key-verified; amber for every
  // "connected but unverified" or "connect failed" state; dim otherwise
  // (see the status box comment).
  Color _statusColor(VaLink link, VaSettings settings) {
    if (!settings.isConfigured) return _kLabel;
    if (link.keyVerified) return const Color(0xFF4ADE80);
    if (link.isConnected || link.lastConnectError != null) {
      return const Color(0xFFFFB454);
    }
    return _kLabel;
  }

  String _statusText(
      AppLocalizations l10n, VaLink link, VaSettings settings) {
    if (!settings.isConfigured) return l10n.vaNotConfigured;
    if (!link.isConnected) {
      final String? error = link.lastConnectError;
      return error == null
          ? l10n.vaConnecting
          : l10n.vaConnectFailedReason(error);
    }
    if (link.keyChecking) return l10n.vaVerifying;
    if (link.badFrames > 0) return l10n.vaKeyMismatch;
    if (link.keyVerified) {
      return l10n.vaConnected('${settings.host}:${settings.port}');
    }
    return l10n.vaKeyUnverified;
  }

  Widget _sectionLabel(String text) {
    return Align(
      alignment: Alignment.centerLeft,
      child: Text(
        text,
        style: const TextStyle(
          color: _cyan,
          fontSize: 13,
          letterSpacing: 2,
          fontWeight: FontWeight.w600,
          fontFamily: 'Droid Sans Fallback',
        ),
      ),
    );
  }
}
