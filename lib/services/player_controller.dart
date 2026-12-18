import 'package:flutter/widgets.dart';

import 'player_factory_stub.dart'
    if (dart.library.html) 'player_factory_web.dart'
    if (dart.library.io) 'player_factory_io.dart'
    as player_factory;

abstract class PlayerController {
  Duration get position;
  Duration get duration;
  Duration get buffered;
  bool get playing;
  bool get buffering;
  double get rate;
  double get volume;
  bool get muted;
  ValueNotifier<BoxFit> get videoFit;

  Stream<Duration> get positionStream;
  Stream<Duration> get durationStream;
  Stream<Duration> get bufferedStream;
  Stream<bool> get playingStream;
  Stream<bool> get bufferingStream;
  Stream<double> get rateStream;
  Stream<double> get volumeStream;
  Stream<bool> get mutedStream;
  Stream<bool> get completedStream;

  Future<void> open(String url, {String? audioUrl, bool play = true});
  Future<void> play();
  Future<void> pause();
  Future<void> seek(Duration position);
  Future<void> setRate(double rate);
  Future<void> setVolume(double volume);
  Future<void> setMuted(bool muted);
  Future<void> setVideoEnabled(bool enabled);
  Widget buildView(BuildContext context);
  Future<void> dispose();
}

// coverage:ignore-start
PlayerController createPlayerController() =>
    player_factory.createPlayerController();
// coverage:ignore-end
