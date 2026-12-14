import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hfut_live/services/classroom_answer.dart';

class _CaptureAdapter implements HttpClientAdapter {
  Map<String, dynamic>? body;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    body = Map<String, dynamic>.from(options.data as Map);
    return ResponseBody.fromString(
      jsonEncode({
        'choices': [
          {
            'message': {'content': 'A'},
          },
        ],
      }),
      200,
      headers: {
        Headers.contentTypeHeader: ['application/json; charset=utf-8'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  test('ClassroomAnswer 按传入的 imageMime 发送截图，不再硬编码 png', () async {
    final adapter = _CaptureAdapter();
    final answer = ClassroomAnswer(client: Dio()..httpClientAdapter = adapter);

    await answer.generate(
      apiKey: 'sk-test',
      input: '题干',
      png: Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3]),
      imageMime: 'image/jpeg',
    );

    final messages = adapter.body!['messages'] as List;
    final content = (messages.last as Map)['content'] as List;
    final imageUrl = (content.first as Map)['image_url'] as Map;
    expect(imageUrl['url'], startsWith('data:image/jpeg;base64,'));
    answer.close();
  });
}
