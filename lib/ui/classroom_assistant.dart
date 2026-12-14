import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_controller.dart';
import '../services/ai_quiz_service.dart';
import '../services/classroom_answer.dart';
import '../services/classroom_materials.dart';
import '../services/qr_notifier.dart';
import 'common.dart';

Future<void> showClassroomAnswer(
  BuildContext context,
  AppController app, {
  String question = '',
}) => showDialog<void>(
  context: context,
  builder: (_) => _AnswerDialog(app: app, question: question),
);

Future<void> showLivePptScanner(BuildContext context, AppController app) async {
  app.pptScanner.setVisible(true);
  try {
    await showDialog<void>(
      context: context,
      builder: (_) => _LiveCodeDialog(app: app),
    );
  } finally {
    app.pptScanner.setVisible(false);
  }
}

class _LiveCodeDialog extends StatelessWidget {
  final AppController app;
  const _LiveCodeDialog({required this.app});
  PptScanner get scanner => app.pptScanner;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: scanner,
    builder: (context, _) => _dialog(context),
  );

  Widget _dialog(BuildContext context) {
    final code = scanner.code;
    return AlertDialog(
      title: const Text('直播 PPT 扫码'),
      scrollable: true,
      content: SizedBox(
        width: 440,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: scanner.background,
              onChanged: app.setBackgroundScan,
              title: const Text('后台持续检测直播 PPT'),
              subtitle: const Text(
                '关闭此窗口后继续每 2 秒截一帧检测，并在「课程助手 → 扫签到」按策略自动提交',
              ),
            ),
            if (!app.playback.tiles.any(
              (tile) => tile.source.live && tile.source.isPpt,
            ))
              const Padding(
                padding: EdgeInsets.only(bottom: 8),
                child: Text('在课程详情点「播放 PPT 并扫码」，或在播放工作台打开直播的 PPT 通道。'),
              ),
            Text(code == null ? scanner.status : '用雨课堂或学习通官方客户端扫描当前二维码。'),
            if (code != null) ...[
              const SizedBox(height: 12),
              Image.memory(
                code.preview,
                height: 210,
                fit: BoxFit.contain,
                filterQuality: FilterQuality.none,
              ),
              const SizedBox(height: 12),
              SelectableText(code.text, maxLines: 3),
            ],
          ],
        ),
      ),
      actions: [
        if (code != null)
          TextButton.icon(
            onPressed: () => Clipboard.setData(ClipboardData(text: code.text)),
            icon: const Icon(Icons.copy_outlined),
            label: const Text('复制二维码内容'),
          ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}

class _AnswerDialog extends StatefulWidget {
  final AppController app;
  final String question;
  const _AnswerDialog({required this.app, required this.question});

  @override
  State<_AnswerDialog> createState() => _AnswerDialogState();
}

class _AnswerDialogState extends State<_AnswerDialog> {
  late final _input = TextEditingController(text: widget.question);
  final _quiz = AiQuizService();

  late AiQuizProtocol _protocol = widget.app.aiQuizConfig.protocol;
  late final _baseUrlCtrl = TextEditingController(
    text: widget.app.aiQuizConfig.baseUrl,
  );
  late final _modelCtrl = TextEditingController(
    text: widget.app.aiQuizConfig.model,
  );
  late final _apiKeyCtrl = TextEditingController(
    text: widget.app.aiQuizConfig.apiKey,
  );
  late String _effort = widget.app.aiQuizConfig.reasoningEffort;
  late bool _enableVision = widget.app.aiQuizConfig.enableVision;

  bool _showConfig = false;
  bool _testing = false;
  String _testHint = '';

  CancelToken? _request;
  Uint8List? _png;
  bool _capturing = false;
  bool _importing = false;
  List<String> _questions = const [];
  int _selectedQuestion = 0;
  AiQuizResult? _result;
  String _error = '';

  AiQuizConfig _currentConfig({String? fallbackKey}) => AiQuizConfig(
        protocol: _protocol,
        baseUrl: _baseUrlCtrl.text.trim(),
        model: _modelCtrl.text.trim(),
        apiKey: _apiKeyCtrl.text.trim().isNotEmpty
            ? _apiKeyCtrl.text.trim()
            : (fallbackKey ?? ''),
        reasoningEffort: _effort,
        enableVision: _enableVision,
      );

  Future<void> _saveConfig() async {
    await widget.app.saveAiQuizConfig(_currentConfig());
    if (mounted) toast(context, 'AI 随堂题配置已保存');
  }

  Future<void> _testConnection() async {
    setState(() {
      _testing = true;
      _testHint = '';
    });
    final fallback = _apiKeyCtrl.text.trim().isEmpty
        ? await widget.app.storage.secret('dashscope_key')
        : '';
    final res = await _quiz.testConnection(_currentConfig(fallbackKey: fallback));
    if (!mounted) return;
    setState(() {
      _testing = false;
      _testHint = res.ok ? '连通正常：${res.reply}' : '测试失败：${res.error}';
    });
  }

  Future<void> _importQuestions() async {
    setState(() {
      _importing = true;
      _error = '';
    });
    try {
      final json = await pickClassroomJson('导入课程助手题目');
      if (json == null || !mounted) return;
      final questions = await compute(courseHelperQuestions, json);
      if (questions.isEmpty) throw StateError('文件中没有找到可识别的文字题目。');
      if (!mounted) return;
      setState(() {
        _questions = questions;
        _selectQuestion(0);
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = switch (error) {
          StateError() => error.message,
          FormatException() => '文件不是有效的 JSON。',
          _ => '无法导入题目文件。',
        };
      });
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  void _selectQuestion(int index) {
    _selectedQuestion = index;
    _input.text = _questions[index];
    _png = null;
    _result = null;
    _error = '';
  }

  Future<void> _capture() async {
    setState(() {
      _capturing = true;
      _error = '';
    });
    final bytes = await captureLivePpt(widget.app.playback);
    if (!mounted) return;
    setState(() {
      _capturing = false;
      if (bytes == null) {
        _error = '没有可用的 PPT 帧。请先播放直播的 PPT 通道。';
      } else {
        _png = bytes;
      }
    });
  }

  Future<void> _generate() async {
    final token = CancelToken();
    setState(() {
      _request = token;
      _error = '';
      _result = null;
    });
    try {
      var key = _apiKeyCtrl.text.trim();
      if (key.isEmpty) {
        key = await widget.app.storage.secret('ai_quiz_api_key');
      }
      if (key.isEmpty) {
        key = await widget.app.storage.secret('dashscope_key');
      }
      if (!mounted || token.isCancelled) return;
      final cfg = _currentConfig(fallbackKey: key);
      final normalizedInput = _input.text.trim().isEmpty
          ? ''
          : classroomQuestion(_input.text);
      final res = await _quiz.solve(
        config: cfg,
        questionText: normalizedInput,
        imageBytes: _png,
        imageMime: 'image/png',
        cancelToken: token,
      );
      if (!mounted || token.isCancelled) return;
      setState(() {
        if (res.ok) {
          _result = res;
        } else {
          _error = res.hint.isNotEmpty ? '${res.error}\n${res.hint}' : res.error;
        }
      });
    } catch (error) {
      if (mounted && !token.isCancelled) {
        setState(
          () => _error = error is StateError ? error.message : '答题请求异常：$error',
        );
      }
    } finally {
      if (mounted) setState(() => _request = null);
    }
  }

  @override
  void dispose() {
    _request?.cancel();
    _quiz.close();
    _input.dispose();
    _baseUrlCtrl.dispose();
    _modelCtrl.dispose();
    _apiKeyCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final busy = _request != null;
    final preparing = _capturing || _importing;
    final png = _png;
    final res = _result;

    return AlertDialog(
      title: Row(
        children: [
          const Expanded(child: Text('课堂答题 · 多模态 AI')),
          TextButton.icon(
            onPressed: busy ? null : () => setState(() => _showConfig = !_showConfig),
            icon: Icon(_showConfig ? Icons.expand_less : Icons.tune, size: 17),
            label: Text(
              _showConfig ? '收起模型配置' : '${_protocol.id} · ${_modelCtrl.text}',
              style: const TextStyle(fontSize: 12),
            ),
          ),
        ],
      ),
      scrollable: true,
      content: SizedBox(
        width: 580,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_showConfig) ...[
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: p.canvas,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: p.lineColor),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final preset in AiQuizPreset.all)
                          ActionChip(
                            label: Text(preset.label, style: const TextStyle(fontSize: 11.5)),
                            onPressed: () => setState(() {
                              _protocol = preset.protocol;
                              _baseUrlCtrl.text = preset.baseUrl;
                              _modelCtrl.text = preset.model;
                            }),
                          ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    DropdownButtonFormField<AiQuizProtocol>(
                      key: ValueKey(_protocol),
                      initialValue: _protocol,
                      decoration: const InputDecoration(
                        labelText: '接口协议（支持 4 大协议）',
                        isDense: true,
                      ),
                      items: AiQuizProtocol.values
                          .map((v) => DropdownMenuItem(value: v, child: Text(v.label)))
                          .toList(),
                      onChanged: (v) {
                        if (v != null) setState(() => _protocol = v);
                      },
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          flex: 3,
                          child: TextField(
                            controller: _baseUrlCtrl,
                            decoration: const InputDecoration(
                              labelText: 'Base URL',
                              isDense: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          flex: 2,
                          child: TextField(
                            controller: _modelCtrl,
                            decoration: const InputDecoration(
                              labelText: '模型名称',
                              isDense: true,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          flex: 3,
                          child: TextField(
                            controller: _apiKeyCtrl,
                            obscureText: true,
                            decoration: const InputDecoration(
                              labelText: 'API Key（留空自动回退百炼 Key）',
                              isDense: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          flex: 2,
                          child: DropdownButtonFormField<String>(
                            key: ValueKey(_effort),
                            initialValue: _effort,
                            decoration: const InputDecoration(
                              labelText: '深度思考',
                              isDense: true,
                            ),
                            items: const [
                              DropdownMenuItem(value: '', child: Text('默认')),
                              DropdownMenuItem(value: 'low', child: Text('低 (1K)')),
                              DropdownMenuItem(value: 'medium', child: Text('中 (4K)')),
                              DropdownMenuItem(value: 'high', child: Text('高 (8K)')),
                            ],
                            onChanged: (v) => setState(() => _effort = v ?? ''),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        Expanded(
                          child: CheckboxListTile(
                            dense: true,
                            contentPadding: EdgeInsets.zero,
                            controlAffinity: ListTileControlAffinity.leading,
                            value: _enableVision,
                            onChanged: (v) => setState(() => _enableVision = v ?? true),
                            title: const Text('同时解析 PPT 图像（图文双保险）', style: TextStyle(fontSize: 12)),
                          ),
                        ),
                        TextButton(
                          onPressed: _testing ? null : _testConnection,
                          child: Text(_testing ? '测试中…' : '连通测试'),
                        ),
                        FilledButton.tonal(
                          onPressed: _saveConfig,
                          child: const Text('保存配置'),
                        ),
                      ],
                    ),
                    if (_testHint.isNotEmpty)
                      Text(
                        _testHint,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: _testHint.startsWith('连通正常')
                              ? p.successColor
                              : p.errorColor,
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
            ],
            if (_questions.length > 1)
              DropdownButton<int>(
                isExpanded: true,
                value: _selectedQuestion,
                onChanged: busy || preparing
                    ? null
                    : (index) {
                        if (index != null) {
                          setState(() => _selectQuestion(index));
                        }
                      },
                items: [
                  for (final (index, question) in _questions.indexed)
                    DropdownMenuItem(
                      value: index,
                      child: Text(
                        '${index + 1}. ${question.replaceAll('\n', ' ')}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
              ),
            TextField(
              controller: _input,
              enabled: !busy,
              minLines: 3,
              maxLines: 6,
              maxLength: 12000,
              decoration: const InputDecoration(
                labelText: '题目与选项',
                hintText: '粘贴题目文字或课程助手题目 JSON',
                counterText: '',
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                OutlinedButton.icon(
                  onPressed: busy || preparing ? null : _importQuestions,
                  icon: const Icon(Icons.file_open_outlined, size: 17),
                  label: Text(_importing ? '正在导入…' : '导入课程助手题目'),
                ),
                OutlinedButton.icon(
                  onPressed: busy || preparing ? null : _capture,
                  icon: const Icon(Icons.screenshot_monitor_outlined, size: 17),
                  label: Text(_capturing ? '正在截取…' : '截取当前 PPT'),
                ),
                if (png != null)
                  TextButton(
                    onPressed: busy || preparing
                        ? null
                        : () => setState(() => _png = null),
                    child: const Text('移除截图'),
                  ),
              ],
            ),
            if (png != null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Image.memory(png, height: 128, fit: BoxFit.contain),
              ),
            const SizedBox(height: 6),
            Text(
              '当前将通过 ${_protocol.id}（${_modelCtrl.text}）发送${png != null && _enableVision ? '题干 + PPT 截图' : '题干文字'}进行分析，仅供参考不自动提交。',
              style: TextStyle(fontSize: 11.5, color: p.mutedText),
            ),
            if (busy) const Padding(
              padding: EdgeInsets.only(top: 8),
              child: LinearProgressIndicator(),
            ),
            if (_error.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(_error, style: TextStyle(color: p.errorColor, fontSize: 12.5)),
            ],
            if (res != null) ...[
              const Divider(height: 24),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  const Text('建议答案', style: TextStyle(fontWeight: FontWeight.w600)),
                  if (res.suggested.isNotEmpty)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                      decoration: BoxDecoration(
                        color: p.accent.withValues(alpha: .15),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        res.suggested,
                        style: TextStyle(
                          color: p.accent,
                          fontWeight: FontWeight.w700,
                          fontSize: 13.5,
                        ),
                      ),
                    ),
                  if (res.confidenceLabel.isNotEmpty)
                    _confidenceBadge(p, res.confidence, res.confidenceLabel),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    decoration: BoxDecoration(
                      color: p.lineColor.withValues(alpha: .45),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      res.usedImage ? '文字 + PPT 识图' : '纯文字',
                      style: TextStyle(fontSize: 11, color: p.mutedText),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              SelectableText(
                res.explanation.isNotEmpty ? res.explanation : res.raw,
                style: const TextStyle(height: 1.55),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                children: [
                  TextButton.icon(
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: res.raw));
                      toast(context, '已复制解答全文');
                    },
                    icon: const Icon(Icons.copy_outlined, size: 16),
                    label: const Text('复制答案'),
                  ),
                  TextButton.icon(
                    onPressed: () {
                      Clipboard.setData(
                        ClipboardData(text: res.toMarkdown(question: _input.text)),
                      );
                      toast(context, '已复制 Markdown 解析');
                    },
                    icon: const Icon(Icons.description_outlined, size: 16),
                    label: const Text('导出 Markdown'),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: busy
              ? () => _request?.cancel()
              : () => Navigator.pop(context),
          child: Text(busy ? '取消生成' : '关闭'),
        ),
        FilledButton(
          onPressed: busy || preparing ? null : _generate,
          child: const Text('生成建议答案'),
        ),
      ],
    );
  }

  Widget _confidenceBadge(AppPalette p, String level, String label) {
    final color = switch (level) {
      'high' => p.successColor,
      'low' => p.errorColor,
      _ => p.accent,
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: .13),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: .35)),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }
}
