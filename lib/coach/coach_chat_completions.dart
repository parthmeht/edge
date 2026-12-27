/// Converts the Coach's canonical history to Chat Completions and back.
/// HTTP, tool execution, and persistence remain owned by CoachEngine.
class CoachChatCompletions {
  static Map<String, dynamic> request(
    Map<String, dynamic> body, {
    String? apiBase,
  }) {
    final messages = body['messages'];
    if (messages is! List || messages.any((message) => message is! Map)) {
      throw const FormatException('Invalid conversation messages.');
    }
    return {
      ...body,
      'messages': [
        for (final message in messages)
          _requestMessage(message as Map, apiBase: apiBase),
      ],
    };
  }

  static Map<String, dynamic> _requestMessage(
    Map message, {
    String? apiBase,
  }) {
    final origin = message['_chat_api_base'];
    final keepExtra = apiBase == null || origin == null || origin == apiBase;
    final copy = Map<String, dynamic>.from(message)
      ..remove('_responses_output')
      ..remove('_responses_model')
      ..remove('_responses_api_base')
      ..remove('_chat_api_base');
    if (!keepExtra) {
      copy.remove('extra_content');
      final calls = copy['tool_calls'];
      if (calls is List) {
        copy['tool_calls'] = [
          for (final call in calls)
            if (call is Map)
              (Map<String, dynamic>.from(call)..remove('extra_content'))
            else
              call,
        ];
      }
    }
    return copy;
  }

  static Map<String, dynamic> reply(
    Map<String, dynamic> response, {
    String? apiBase,
  }) {
    final choices = response['choices'];
    if (choices == null || (choices is List && choices.isEmpty)) {
      throw const FormatException('Empty response from provider.');
    }
    if (choices is! List || choices.first is! Map) {
      throw const FormatException('Unexpected response from provider.');
    }
    // Compatible proxies also return delta chunks and legacy text choices.
    final first = choices.first as Map;
    final message = first['message'] ?? first['delta'];
    if (message is Map) {
      final content = message['content'];
      final calls = message['tool_calls'];
      if ((content is String && content.trim().isNotEmpty) ||
          (calls is List && calls.isNotEmpty)) {
        final hasExtraContent = message['extra_content'] != null ||
            (calls is List &&
                calls.any(
                  (call) => call is Map && call['extra_content'] != null,
                ));
        final out = Map<String, dynamic>.from(message);
        if (calls is List) {
          out['tool_calls'] = [
            for (final call in calls)
              if (call is Map) Map<String, dynamic>.from(call) else call,
          ];
        }
        if (apiBase != null && hasExtraContent) {
          out['_chat_api_base'] = apiBase;
        }
        return out;
      }
      // Nothing to show: say so instead of a silent empty turn.
      final refusal = message['refusal'];
      if (refusal is String && refusal.trim().isNotEmpty) {
        throw FormatException(refusal.trim());
      }
      throw const FormatException('Empty response from provider.');
    }
    final text = first['text'];
    if (text is String) {
      if (text.trim().isEmpty) {
        throw const FormatException('Empty response from provider.');
      }
      return {'content': text};
    }
    throw const FormatException(
      'The provider sent a reply this app can’t read. Use a standard '
      'OpenAI-compatible /chat/completions endpoint; streaming-only ones '
      'don’t work.',
    );
  }
}
