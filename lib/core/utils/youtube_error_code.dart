import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:itaaleem/core/utils/youtube_stream_resolver.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

/// The short, stable `error_code` of `POST /youtube/client-report` (≤ 60
/// characters) for a failed attempt.
///
/// [playabilityStatus] is what YouTube's player response said
/// (`LOGIN_REQUIRED`, `UNPLAYABLE`, ...), when there was one. Names are
/// literals, never `runtimeType`: release builds are obfuscated.
String youtubeErrorCode(Object error, {String? playabilityStatus}) {
  final status = playabilityStatus?.trim().toUpperCase() ?? '';
  final hasStatus =
      status != 'OK' && RegExp(r'^[A-Z][A-Z_]{0,59}$').hasMatch(status);

  switch (error) {
    case NoYoutubeStreamsException():
      return 'NO_STREAMS';
    case TimeoutException():
      return 'TIMEOUT';
    case DioException():
      final code = error.response?.statusCode;
      if (code != null) return 'HTTP_$code';
      return switch (error.type) {
        DioExceptionType.connectionTimeout ||
        DioExceptionType.sendTimeout ||
        DioExceptionType.receiveTimeout => 'TIMEOUT',
        DioExceptionType.connectionError => 'SocketException',
        _ => 'DioException',
      };
    case FatalFailureException():
      return 'HTTP_${error.statusCode}';
    case RequestLimitExceededException():
      return 'HTTP_429';
    case TransientFailureException():
      return 'HTTP_5XX';
    case VideoUnavailableException():
      // "does not contain any playable streams" after an OK response.
      return hasStatus ? status : 'NO_STREAMS';
    case VideoUnplayableException():
      return hasStatus ? status : 'UNPLAYABLE';
    case YoutubeExplodeException():
      // The manifest's own check of the first stream URL.
      return error.message.contains('returned 403')
          ? 'HTTP_403'
          : 'YoutubeExplodeException';
    case SocketException():
      return 'SocketException';
    case HandshakeException():
      return 'HandshakeException';
    case HttpException():
      return 'HttpException';
    case FormatException():
      return 'FormatException';
    case ArgumentError():
      return 'ArgumentError';
    case TypeError():
      return 'TypeError';
  }
  // package:http isn't a direct dependency; its toString() is a literal.
  final text = error.toString();
  if (text.startsWith('ClientException with SocketException')) {
    return 'SocketException';
  }
  if (text.startsWith('ClientException')) return 'ClientException';
  return 'UnknownError';
}
