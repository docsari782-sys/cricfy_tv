import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:cricket_guru/services/player_engine_controller.dart';

const _transportStreamFixtureUrl = 'http://10.0.2.2:8001/network-smoke.ts';

class _TransportStreamSender {
  _TransportStreamSender._(this._socket, this._bytes, this._port, this._rtp);

  final RawDatagramSocket _socket;
  final Uint8List _bytes;
  final int _port;
  final bool _rtp;
  Timer? _timer;
  int _offset = 0;
  int _sequence = 0;

  static Future<_TransportStreamSender> start({
    required int port,
    required bool rtp,
  }) async {
    final client = HttpClient();
    late final Uint8List fixtureBytes;
    try {
      final request = await client
          .getUrl(Uri.parse(_transportStreamFixtureUrl))
          .timeout(const Duration(seconds: 15));
      final response = await request.close().timeout(const Duration(seconds: 15));
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException(
          'Transport fixture HTTP status ${response.statusCode}',
          uri: Uri.parse(_transportStreamFixtureUrl),
        );
      }
      final builder = BytesBuilder(copy: false);
      await for (final chunk in response) {
        builder.add(chunk);
      }
      fixtureBytes = builder.takeBytes();
    } finally {
      client.close(force: true);
    }
    final socket = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    final sender = _TransportStreamSender._(
      socket,
      fixtureBytes,
      port,
      rtp,
    );
    if (sender._bytes.isEmpty || sender._bytes.length % 188 != 0) {
      socket.close();
      throw StateError('Generated MPEG-TS fixture is invalid.');
    }
    sender._timer = Timer.periodic(const Duration(milliseconds: 20), (_) {
      sender._sendNextPacket();
    });
    return sender;
  }

  void _sendNextPacket() {
    final remaining = _bytes.length - _offset;
    var payloadLength = remaining < 1316 ? remaining : 1316;
    payloadLength -= payloadLength % 188;
    if (payloadLength == 0) {
      _offset = 0;
      return;
    }
    final payload = Uint8List.sublistView(_bytes, _offset, _offset + payloadLength);
    if (_rtp) {
      final packet = Uint8List(12 + payload.length);
      packet[0] = 0x80;
      packet[1] = 33; // Static RTP payload type for MPEG-2 transport streams.
      final header = ByteData.sublistView(packet);
      header.setUint16(2, _sequence & 0xffff);
      header.setUint32(4, (_sequence * 3600) & 0xffffffff);
      header.setUint32(8, 0x43524755);
      packet.setRange(12, packet.length, payload);
      _socket.send(packet, InternetAddress.loopbackIPv4, _port);
    } else {
      _socket.send(payload, InternetAddress.loopbackIPv4, _port);
    }
    _offset += payloadLength;
    if (_offset >= _bytes.length) _offset = 0;
    _sequence++;
  }

  void dispose() {
    _timer?.cancel();
    _socket.close();
  }
}

Future<void> _verifyPlayer(
  WidgetTester tester, {
  required String name,
  required String url,
  required PlayerEngineKind engine,
  Map<String, String> headers = const <String, String>{},
  int? datagramPort,
  bool rtp = false,
}) async {
  final controller = PlayerEngineController();
  _TransportStreamSender? sender;
  try {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          backgroundColor: Colors.black,
          body: Center(
            child: SizedBox(
              width: 320,
              height: 180,
              child: controller.buildPlayer(),
            ),
          ),
        ),
      ),
    );

    debugPrint('NETWORK_SMOKE_START $name');
    await tester.runAsync(() async {
      if (datagramPort != null) {
        sender = await _TransportStreamSender.start(
          port: datagramPort,
          rtp: rtp,
        );
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
      await controller
          .setupDataSource(PlayerDataSource(url, headers: headers, liveStream: true))
          .timeout(const Duration(seconds: 45));
    });
    // Allow the initialized native player widget to attach to its platform view
    // before reading its value or asserting playback state.
    await tester.pump();
    debugPrint('NETWORK_SMOKE_INITIALIZED $name');

    await tester.runAsync(() async {
      final deadline = DateTime.now().add(const Duration(seconds: 25));
      while (DateTime.now().isBefore(deadline)) {
        final dynamic value = controller.videoPlayerController?.value;
        if (value != null &&
            value.isInitialized == true &&
            value.isPlaying == true) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }

      final dynamic initial = controller.videoPlayerController?.value;
      expect(initial, isNotNull, reason: '$name: no player value was created');
      expect(initial.isInitialized, isTrue, reason: '$name: player did not initialize');
      expect(initial.isPlaying, isTrue, reason: '$name: playback did not start');
      expect(controller.engineKind, engine, reason: '$name: wrong playback engine');

      final Duration initialPosition = initial.position as Duration;
      await Future<void>.delayed(const Duration(seconds: 3));
      final dynamic later = controller.videoPlayerController?.value;
      expect(later.isPlaying, isTrue, reason: '$name: playback stopped');
      expect(
        (later.position as Duration) > initialPosition,
        isTrue,
        reason: '$name: stream position did not advance',
      );
    });
  } finally {
    sender?.dispose();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() => controller.disposePlayer());
    await tester.pump();
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  final cases = <({
    String name,
    String url,
    PlayerEngineKind engine,
    Map<String, String> headers,
  })>[
    (
      name: 'HTTP progressive MP4 uses ExoPlayer',
      url: 'http://10.0.2.2:8000/smoke.mp4',
      engine: PlayerEngineKind.exoPlayer,
      headers: const <String, String>{},
    ),
    (
      name: 'Third-party HTTP redirect MP4 uses ExoPlayer',
      url: 'http://10.0.2.2:8000/redirect.mp4',
      engine: PlayerEngineKind.exoPlayer,
      headers: const <String, String>{},
    ),
    (
      name: 'Third-party token header MP4 uses ExoPlayer',
      url: 'http://10.0.2.2:8000/protected.mp4',
      engine: PlayerEngineKind.exoPlayer,
      headers: const <String, String>{'X-Smoke-Token': 'cricket-guru-test'},
    ),
    (
      name: 'Third-party Referer and User-Agent MP4 uses ExoPlayer',
      url: 'http://10.0.2.2:8000/referer.mp4',
      engine: PlayerEngineKind.exoPlayer,
      headers: const <String, String>{
        'Referer': 'https://partner.example/watch',
        'User-Agent': 'CricketGuruSmoke/1.0',
      },
    ),
    (
      name: 'HLS uses ExoPlayer',
      url: 'http://10.0.2.2:8888/smoke/index.m3u8',
      engine: PlayerEngineKind.exoPlayer,
      headers: const <String, String>{},
    ),
    (
      name: 'RTSP uses ExoPlayer',
      url: 'rtsp://10.0.2.2:8554/smoke',
      engine: PlayerEngineKind.exoPlayer,
      headers: const <String, String>{},
    ),
    (
      name: 'RTMP uses LibVLC',
      url: 'rtmp://10.0.2.2:1935/smoke-rtmp',
      engine: PlayerEngineKind.libVlc,
      headers: const <String, String>{},
    ),
    (
      name: 'SRT uses LibVLC',
      url: 'srt://10.0.2.2:8890?streamid=read:smoke-srt',
      engine: PlayerEngineKind.libVlc,
      headers: const <String, String>{},
    ),
  ];

  for (final item in cases) {
    testWidgets(item.name, (tester) async {
      await _verifyPlayer(
        tester,
        name: item.name,
        url: item.url,
        engine: item.engine,
        headers: item.headers,
      );
    }, timeout: const Timeout(Duration(seconds: 90)));
  }

  testWidgets('UDP MPEG-TS uses LibVLC and advances', (tester) async {
    await _verifyPlayer(
      tester,
      name: 'UDP MPEG-TS',
      url: 'udp://@:1234',
      engine: PlayerEngineKind.libVlc,
      datagramPort: 1234,
    );
  }, timeout: const Timeout(Duration(minutes: 2)));

  testWidgets('RTP MPEG-TS uses LibVLC and advances', (tester) async {
    await _verifyPlayer(
      tester,
      name: 'RTP MPEG-TS',
      url: 'rtp://@:5004',
      engine: PlayerEngineKind.libVlc,
      datagramPort: 5004,
      rtp: true,
    );
  }, timeout: const Timeout(Duration(minutes: 2)));

  testWidgets('Android PiP native channel is available', (tester) async {
    const pip = MethodChannel('cricket_guru/pip');
    final supported = await pip.invokeMethod<bool>('isPictureInPictureSupported');
    expect(supported, isTrue);
    await pip.invokeMethod<void>(
      'setAutoEnterEnabled',
      <String, dynamic>{'enabled': true},
    );
    await pip.invokeMethod<void>(
      'setAutoEnterEnabled',
      <String, dynamic>{'enabled': false},
    );
  });
}
