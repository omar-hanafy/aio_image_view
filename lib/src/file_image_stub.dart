import 'dart:typed_data';
import 'package:flutter/painting.dart';

/// A browser cannot open a native file path.
ImageProvider<Object> fileImageProvider(String path, double scale) =>
    throw UnsupportedError('Local file paths are unavailable on the web.');

/// A browser cannot open a native SVG file path.
Future<Uint8List> readSvgFile(String path) =>
    throw UnsupportedError('Local file paths are unavailable on the web.');
