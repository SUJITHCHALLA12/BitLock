import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../security/secure_screen.dart';
import '../../security/watermark_overlay.dart';

/// Image viewer: renders a decrypted image.
///
/// DRAFT (Phase 2): small images arrive as already-decrypted [bytes]
/// held in memory and are never written to disk as plaintext. Large
/// images arrive as [file], a temp file the vault store decrypted
/// into app-private storage; the caller deletes it when the route
/// closes. When the route closes, the caller drops its reference so
/// the bytes can be reclaimed (best-effort clearing, the same
/// standard as the core).
class ImageViewerScreen extends StatelessWidget {
  /// Creates an image viewer for already-decrypted [bytes].
  const ImageViewerScreen({
    required this.title,
    required this.bytes,
    required this.watermarkLabel,
    super.key,
  }) : file = null;

  /// Creates an image viewer rendering from a decrypted temp [file]
  /// in app-private storage.
  const ImageViewerScreen.file({
    required this.title,
    required this.file,
    required this.watermarkLabel,
    super.key,
  }) : bytes = null;

  /// File name shown in the app bar.
  final String title;

  /// Decrypted image bytes, held in memory only. Null for the
  /// file-based constructor.
  final Uint8List? bytes;

  /// The decrypted temp file. Null for the bytes-based constructor.
  final File? file;

  /// Watermark text laid over the image.
  final String watermarkLabel;

  @override
  Widget build(BuildContext context) {
    final File? file = this.file;
    return Scaffold(
      appBar: AppBar(title: Text(title)),
      backgroundColor: Colors.black,
      body: SecureScreen(
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            InteractiveViewer(
              child: Center(
                child: file != null
                    ? Image.file(file, fit: BoxFit.contain)
                    : Image.memory(bytes!, fit: BoxFit.contain),
              ),
            ),
            WatermarkOverlay(label: watermarkLabel),
          ],
        ),
      ),
    );
  }
}
