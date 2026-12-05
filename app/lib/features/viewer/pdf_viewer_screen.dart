import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:pdfx/pdfx.dart';

import '../../security/secure_screen.dart';
import '../../security/watermark_overlay.dart';

/// PDF viewer: controlled viewing of a decrypted PDF.
///
/// Small documents arrive as in-memory [bytes] and render through
/// `pdfx` (decision F5; MIT license confirmed 2026-10-17 and recorded
/// in `docs/DEPENDENCIES.md`) without a plaintext file ever touching
/// disk. Large documents arrive as [filePath]: a temp file the vault
/// store decrypted into app-private storage, which `pdfx` renders
/// from disk page by page; the caller deletes it when this route
/// closes. The route is wrapped in [SecureScreen], so FLAG_SECURE
/// blocks supported capture paths while the document is open.
class PdfViewerScreen extends StatefulWidget {
  /// Creates a PDF viewer for already-decrypted [bytes].
  const PdfViewerScreen({
    required this.title,
    required this.bytes,
    required this.watermarkLabel,
    super.key,
  }) : filePath = null;

  /// Creates a PDF viewer rendering from a decrypted temp [filePath]
  /// in app-private storage.
  const PdfViewerScreen.file({
    required this.title,
    required this.filePath,
    required this.watermarkLabel,
    super.key,
  }) : bytes = null;

  /// File name shown in the app bar.
  final String title;

  /// Decrypted PDF bytes, held in memory only. Null for the
  /// file-based constructor.
  final Uint8List? bytes;

  /// Path of the decrypted temp file. Null for the bytes-based
  /// constructor.
  final String? filePath;

  /// Watermark text laid over the pages.
  final String watermarkLabel;

  @override
  State<PdfViewerScreen> createState() => _PdfViewerScreenState();
}

class _PdfViewerScreenState extends State<PdfViewerScreen> {
  late final PdfControllerPinch _controller;

  @override
  void initState() {
    super.initState();
    final String? path = widget.filePath;
    _controller = PdfControllerPinch(
      document: path != null
          ? PdfDocument.openFile(path)
          : PdfDocument.openData(widget.bytes!),
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(widget.title)),
      body: SecureScreen(
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            PdfViewPinch(controller: _controller),
            WatermarkOverlay(label: widget.watermarkLabel),
          ],
        ),
      ),
    );
  }
}
