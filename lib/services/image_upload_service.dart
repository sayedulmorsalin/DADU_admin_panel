import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:intl/intl.dart';
import 'package:dadu_admin_panel/services/api_service.dart';

class ImageUploadService {
  final String _accessKey = dotenv.env['R2_ACCESS_KEY'] ?? '';
  final String _secretKey = dotenv.env['R2_SECRET_KEY'] ?? '';
  final String _bucketName = dotenv.env['R2_BUCKET_NAME'] ?? 'dadu';
  final String _accountId = dotenv.env['R2_ACCOUNT_ID'] ?? '';
  final String _publicBaseUrl = dotenv.env['R2_PUBLIC_BASE_URL'] ?? 'https://pub-6469d0a14b2b42a48390be0738ebb3b3.r2.dev';

  /// Upload two compressed versions
  Future<Map<String, String>> uploadCompressedImages(File originalImage) async {
    // Lightweight thumbnail version for fast grid/list previews (quality 30, 500x500)
    final bytes5 = await _compressImage(originalImage, 30, minWidth: 500, minHeight: 500);
    // High-resolution primary image (quality 88, 1440x1440) with clean details
    final bytes20 = await _compressImage(originalImage, 88, minWidth: 1440, minHeight: 1440);

    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final url5 = await _uploadToR2(bytes5, 'img5_$timestamp.jpg');
    final url20 = await _uploadToR2(bytes20, 'img20_$timestamp.jpg');

    return {'url5': url5, 'url20': url20};
  }

  /// Upload additional image with high resolution (quality 88)
  Future<String> uploadAdditionalImage(File image) async {
    final bytes = await _compressImage(image, 88, minWidth: 1440, minHeight: 1440);
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    return await _uploadToR2(bytes, 'img_ext_$timestamp.jpg');
  }

  /// Upload banner image with high resolution
  Future<String> uploadCompressedBannerImages(File originalImage) async {
    final bytes = await _compressImage(originalImage, 88, minWidth: 1600, minHeight: 900);
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    return await _uploadToR2(bytes, 'bnimg_$timestamp.jpg');
  }

  /// Upload chat image
  Future<String> uploadChatImage(File image) async {
    final urls = await ApiService().uploadMultipartFiles([image], folder: 'chat');
    if (urls.isNotEmpty) return urls.first;
    // Fallback to S3 direct upload if backend upload doesn't return URL
    final bytes = await _compressImage(image, 80, minWidth: 1080, minHeight: 1080);
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    return await _uploadToR2(bytes, 'chat_$timestamp.jpg');
  }

  /// Upload multiple chat images via Cloudflare Worker R2 endpoint
  Future<List<String>> uploadMultipleChatImages(List<File> images) async {
    if (images.isEmpty) return [];
    final urls = await ApiService().uploadMultipartFiles(images, folder: 'chat');
    if (urls.isNotEmpty) return urls;
    // Fallback to uploading individually
    final List<String> fallbackUrls = [];
    for (final img in images) {
      final url = await uploadChatImage(img);
      if (url.isNotEmpty) fallbackUrls.add(url);
    }
    return fallbackUrls;
  }

  /// Upload chat voice note via Cloudflare Worker R2 endpoint
  Future<String?> uploadVoiceNote(File voiceNoteFile) async {
    return await ApiService().uploadVoiceNote(voiceNoteFile);
  }

  /// Delete image
  Future<void> deleteImage(String imageUrl) async {
    final trimmed = imageUrl.trim();
    if (trimmed.isEmpty) return;

    // 1. Try deleting via Cloudflare Worker backend API endpoint
    try {
      final response = await ApiService().delete(
        '/images',
        body: {'imageUrl': trimmed},
      );
      if (response != null && response['success'] == true) {
        return;
      }
    } catch (_) {
      // Backend route error, continue to fallback
    }

    // 2. Fallback to direct S3 R2 DELETE
    try {
      final uri = Uri.parse(trimmed);
      if (uri.pathSegments.isEmpty) return;
      final objectKey = uri.pathSegments.where((s) => s.isNotEmpty).join('/');
      if (objectKey.isEmpty) return;
      await _deleteFromR2(objectKey);
    } catch (_) {
      // Direct R2 delete error
    }
  }

  /// Compress image with configurable resolution and quality
  Future<Uint8List> _compressImage(
    File file,
    int quality, {
    int minWidth = 1200,
    int minHeight = 1200,
  }) async {
    try {
      final result = await FlutterImageCompress.compressWithFile(
        file.absolute.path,
        quality: quality,
        minWidth: minWidth,
        minHeight: minHeight,
      );
      return result ?? await file.readAsBytes();
    } catch (_) {
      return await file.readAsBytes();
    }
  }

  /// Upload to Cloudflare R2
  Future<String> _uploadToR2(Uint8List bytes, String fileName) async {
    if (_accountId.isEmpty || _bucketName.isEmpty || _accessKey.isEmpty || _secretKey.isEmpty) {
      throw Exception("R2 credentials not configured. Please check your .env file.");
    }

    final endpoint =
        'https://$_accountId.r2.cloudflarestorage.com/$_bucketName/${Uri.encodeComponent(fileName)}';

    final date = DateFormat('yyyyMMdd').format(DateTime.now().toUtc());
    final datetime =
    DateFormat("yyyyMMdd'T'HHmmss'Z'").format(DateTime.now().toUtc());
    const region = "auto";

    final contentHash = sha256.convert(bytes).toString();

    final headers = {
      'Content-Type': 'image/jpeg',
      'x-amz-acl': 'public-read',
      'x-amz-content-sha256': contentHash,
      'x-amz-date': datetime,
    };

    final canonicalHeaders = [
      'host:$_accountId.r2.cloudflarestorage.com',
      'x-amz-acl:public-read',
      'x-amz-content-sha256:$contentHash',
      'x-amz-date:$datetime',
    ]..sort();

    final signedHeaders =
    canonicalHeaders.map((e) => e.split(':')[0]).join(';');

    final canonicalRequest = [
      'PUT',
      '/$_bucketName/${Uri.encodeComponent(fileName)}',
      '',
      canonicalHeaders.join('\n'),
      '',
      signedHeaders,
      contentHash,
    ].join('\n');

    final credentialScope = '$date/$region/s3/aws4_request';

    final stringToSign = [
      'AWS4-HMAC-SHA256',
      datetime,
      credentialScope,
      sha256.convert(utf8.encode(canonicalRequest)).toString(),
    ].join('\n');

    final signingKey = _getSignatureKey(_secretKey, date, region);
    final signature = _hmacSha256(signingKey, utf8.encode(stringToSign))
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join('');

    headers['Authorization'] =
    'AWS4-HMAC-SHA256 Credential=$_accessKey/$credentialScope, '
        'SignedHeaders=$signedHeaders, Signature=$signature';

    await ApiService().put(endpoint, headers: headers, body: bytes);

    return '$_publicBaseUrl/${Uri.encodeComponent(fileName)}';
  }

  /// Delete from Cloudflare R2
  Future<void> _deleteFromR2(String objectKey) async {
    if (_accountId.isEmpty || _bucketName.isEmpty || _accessKey.isEmpty || _secretKey.isEmpty) {
      return;
    }

    final endpoint =
        'https://$_accountId.r2.cloudflarestorage.com/$_bucketName/${Uri.encodeComponent(objectKey)}';

    final date = DateFormat('yyyyMMdd').format(DateTime.now().toUtc());
    final datetime =
        DateFormat("yyyyMMdd'T'HHmmss'Z'").format(DateTime.now().toUtc());
    const region = "auto";

    // SHA256 hash of empty string payload for DELETE requests
    const contentHash =
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855';

    final canonicalHeaders = [
      'host:$_accountId.r2.cloudflarestorage.com',
      'x-amz-content-sha256:$contentHash',
      'x-amz-date:$datetime',
    ]..sort();

    final signedHeaders =
        canonicalHeaders.map((e) => e.split(':')[0]).join(';');

    final canonicalRequest = [
      'DELETE',
      '/$_bucketName/${Uri.encodeComponent(objectKey)}',
      '',
      canonicalHeaders.join('\n'),
      '',
      signedHeaders,
      contentHash,
    ].join('\n');

    final credentialScope = '$date/$region/s3/aws4_request';

    final stringToSign = [
      'AWS4-HMAC-SHA256',
      datetime,
      credentialScope,
      sha256.convert(utf8.encode(canonicalRequest)).toString(),
    ].join('\n');

    final signingKey = _getSignatureKey(_secretKey, date, region);
    final signature = _hmacSha256(signingKey, utf8.encode(stringToSign))
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join('');

    final headers = {
      'x-amz-content-sha256': contentHash,
      'x-amz-date': datetime,
      'Authorization':
          'AWS4-HMAC-SHA256 Credential=$_accessKey/$credentialScope, '
              'SignedHeaders=$signedHeaders, Signature=$signature',
    };

    await ApiService().delete(endpoint, headers: headers);
  }

  List<int> _getSignatureKey(String key, String date, String region) {
    final kDate = _hmacSha256(utf8.encode('AWS4$key'), utf8.encode(date));
    final kRegion = _hmacSha256(kDate, utf8.encode(region));
    final kService = _hmacSha256(kRegion, utf8.encode('s3'));
    return _hmacSha256(kService, utf8.encode('aws4_request'));
  }

  List<int> _hmacSha256(List<int> key, List<int> data) {
    final hmac = Hmac(sha256, key);
    return hmac.convert(data).bytes;
  }
}
