import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/painting.dart';

/// The raster image provider for a native file.
ImageProvider<Object> fileImageProvider(String path, double scale) =>
    FileImage(File(path), scale: scale);

/// Reads the encoded contents of the native SVG file.
Future<Uint8List> readSvgFile(String path) => File(path).readAsBytes();
