import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hfut_live/services/ai_quiz_service.dart';

void main() {
  group('AiQuizService protocol endpoints & headers', () {
    test('builds exact endpoints for all 4 protocols', () {
      expect(
        AiQuizService.buildEndpoint(
          'https://api.deepseek.com/v1',
          AiQuizProtocol.openai,
          'deepseek-reasoner',
        ),
        'https://api.deepseek.com/v1/chat/completions',
      );
      expect(
        AiQuizService.buildEndpoint(
          'https://api.openai.com/v1',
          AiQuizProtocol.openaiResponses,
          'o4-mini',
        ),
        'https://api.openai.com/v1/responses',
      );
      expect(
        AiQuizService.buildEndpoint(
          'https://api.anthropic.com/v1',
          AiQuizProtocol.anthropic,
          'claude-sonnet-4-20250514',
        ),
        'https://api.anthropic.com/v1/messages',
      );
      expect(
        AiQuizService.buildEndpoint(
          'https://generativelanguage.googleapis.com/v1beta',
          AiQuizProtocol.gemini,
          'gemini-2.5-flash',
        ),
        'https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent',
      );
    });

    test('sets protocol-specific auth headers', () {
      expect(
        AiQuizService.buildHeaders('sk-1', AiQuizProtocol.openai)['Authorization'],
        'Bearer sk-1',
      );
      final ant = AiQuizService.buildHeaders('ak-2', AiQuizProtocol.anthropic);
      expect(ant['x-api-key'], 'ak-2');
      expect(ant['anthropic-version'], '2023-06-01');
      expect(
        AiQuizService.buildHeaders('gk-3', AiQuizProtocol.gemini)['x-goog-api-key'],
        'gk-3',
      );
    });
  });

  group('AiQuizService multimodal payloads (text + PPT image)', () {
    final sampleImg = Uint8List.fromList([137, 80, 78, 71, 1, 2, 3, 4]);

    test('OpenAI Chat attaches image_url and handles reasoning models', () {
      final p1 = AiQuizService.buildPayload(
        protocol: AiQuizProtocol.openai,
        model: 'qwen3-vl-plus',
        systemPrompt: 'sys',
        promptText: '题干',
        imageBytes: sampleImg,
      );
      final userMsg = (p1['messages'] as List).last as Map;
      final parts = userMsg['content'] as List;
      expect(parts.length, 2);
      expect(parts[1]['type'], 'image_url');
      expect(p1['max_tokens'], 800);

      final p2 = AiQuizService.buildPayload(
        protocol: AiQuizProtocol.openai,
        model: 'o4-mini',
        systemPrompt: 'sys',
        promptText: '题干',
        reasoningEffort: 'medium',
      );
      expect(p2.containsKey('max_completion_tokens'), isTrue);
      expect(p2.containsKey('temperature'), isFalse);
      expect(p2['reasoning_effort'], 'medium');
    });

    test('OpenAI Responses attaches input_image and reasoning effort', () {
      final p = AiQuizService.buildPayload(
        protocol: AiQuizProtocol.openaiResponses,
        model: 'o4-mini',
        systemPrompt: 'sys',
        promptText: '题干',
        imageBytes: sampleImg,
        reasoningEffort: 'high',
      );
      expect(p['instructions'], 'sys');
      expect((p['reasoning'] as Map)['effort'], 'high');
      final content = ((p['input'] as List).first as Map)['content'] as List;
      expect(content[1]['type'], 'input_image');
    });

    test('Anthropic attaches base64 image block & thinking budget', () {
      final p = AiQuizService.buildPayload(
        protocol: AiQuizProtocol.anthropic,
        model: 'claude-sonnet-4-20250514',
        systemPrompt: 'sys',
        promptText: '题干',
        imageBytes: sampleImg,
        reasoningEffort: 'low',
      );
      final content = ((p['messages'] as List).first as Map)['content'] as List;
      expect(content.first['type'], 'image');
      expect((p['thinking'] as Map)['budget_tokens'], 1024);
      expect(p.containsKey('temperature'), isFalse);
    });

    test('Gemini attaches inlineData and thinkingConfig', () {
      final p = AiQuizService.buildPayload(
        protocol: AiQuizProtocol.gemini,
        model: 'gemini-2.5-flash',
        systemPrompt: 'sys',
        promptText: '题干',
        imageBytes: sampleImg,
        reasoningEffort: 'medium',
      );
      final parts = ((p['contents'] as List).first as Map)['parts'] as List;
      expect(parts.length, 2);
      expect(parts[1]['inlineData']['mimeType'], 'image/png');
      expect(
        (p['generationConfig'] as Map)['thinkingConfig']['thinkingBudget'],
        4096,
      );
    });
  });

  group('AiQuizService reply extraction, confidence & fallback', () {
    test('extracts replies from all 4 protocols', () {
      expect(
        AiQuizService.extractReply(AiQuizProtocol.openai, {
          'choices': [
            {
              'message': {'content': '推荐答案：A'},
            },
          ],
        }),
        '推荐答案：A',
      );
      expect(
        AiQuizService.extractReply(AiQuizProtocol.anthropic, {
          'content': [
            {'type': 'thinking', 'thinking': '内部思考'},
            {'type': 'text', 'text': '推荐答案：B'},
          ],
        }),
        '推荐答案：B',
      );
      expect(
        AiQuizService.extractReply(AiQuizProtocol.gemini, {
          'candidates': [
            {
              'content': {
                'parts': [
                  {'thought': true, 'text': 'draft'},
                  {'text': '推荐答案：C'},
                ],
              },
            },
          ],
        }),
        '推荐答案：C',
      );
      expect(
        AiQuizService.extractReply(AiQuizProtocol.openaiResponses, {
          'output_text': '推荐答案：A,C',
        }),
        '推荐答案：A,C',
      );
    });

    test('parses suggested answer, confidence, reasoning & Markdown export', () {
      const raw = '''
推荐答案：A、C
解析：由概率密度函数归一性可知 A 和 C 均成立。
预计耗时：2
置信度：高
''';
      final parsed = AiQuizService.extractAnswerAndReason(raw);
      expect(parsed.suggested, 'A,C');
      expect(parsed.explanation, '由概率密度函数归一性可知 A 和 C 均成立。');
      expect(parsed.estMinutes, 2.0);
      expect(AiQuizService.extractConfidence(raw), 'high');

      final res = AiQuizResult(
        ok: true,
        suggested: parsed.suggested,
        explanation: parsed.explanation,
        confidence: 'high',
        raw: raw,
        model: 'gemini-2.5-flash',
        protocol: AiQuizProtocol.gemini,
        usedImage: true,
      );
      final md = AiQuizService.exportMarkdown([(question: '测试题干', result: res)]);
      expect(md.contains('推荐答案'), isTrue);
      expect(md.contains('高置信度'), isTrue);
      expect(md.contains('含 PPT 识图'), isTrue);
    });

    test('auto-falls back to text-only when vision is unsupported', () async {
      var calls = 0;
      final dio = Dio();
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            calls++;
            if (calls == 1) {
              handler.resolve(
                Response<Map<String, dynamic>>(
                  requestOptions: options,
                  statusCode: 400,
                  data: {
                    'error': {'message': 'This model does not support image input'},
                  },
                ),
              );
            } else {
              handler.resolve(
                Response<Map<String, dynamic>>(
                  requestOptions: options,
                  statusCode: 200,
                  data: {
                    'choices': [
                      {
                        'message': {
                          'content': '推荐答案：B\n解析：按定义计算即可。\n置信度：高',
                        },
                      },
                    ],
                  },
                ),
              );
            }
          },
        ),
      );

      final svc = AiQuizService(dio: dio);
      final res = await svc.solve(
        config: const AiQuizConfig(
          protocol: AiQuizProtocol.openai,
          baseUrl: 'https://api.example.com/v1',
          model: 'deepseek-reasoner',
          apiKey: 'sk-test',
        ),
        questionText: '1+1=?\nA. 1\nB. 2',
        imageBytes: Uint8List.fromList([1, 2, 3, 4]),
      );
      expect(calls, 2);
      expect(res.ok, isTrue);
      expect(res.suggested, 'B');
      expect(res.usedImage, isFalse);
      expect(res.confidence, 'high');
    });
  });
}
