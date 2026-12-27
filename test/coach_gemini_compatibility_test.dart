import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:http/testing.dart';
import 'package:openstrap_edge/coach/coach_chat_completions.dart';
import 'package:openstrap_edge/coach/coach_config.dart';
import 'package:openstrap_edge/coach/coach_engine.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeRepo extends LocalRepository {
  @override
  Future<Map<String, dynamic>> getToday() async => {
    'status': {'today_day': '2026-12-27', 'overnight_state': 'ready'},
    'daily': {
      'readiness': {'value': 84, 'confidence': 0.95},
      'strain': {'value': 11.2, 'confidence': 0.95},
    },
    'sleep': {
      'duration_min': {'value': 455, 'confidence': 0.95},
    },
  };
}

class _RealHttpOverrides extends HttpOverrides {}

class _LoopbackClient extends http.BaseClient {
  _LoopbackClient(this.endpoint)
    : _inner = IOClient(_RealHttpOverrides().createHttpClient(null));

  final Uri endpoint;
  final http.Client _inner;
  final destinations = <Uri>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    destinations.add(request.url);
    final local =
        http.Request(request.method, endpoint.replace(path: request.url.path))
          ..headers.addAll(request.headers)
          ..bodyBytes = await request.finalize().toBytes();
    return _inner.send(local);
  }

  @override
  void close() => _inner.close();
}

void _inspectSchemaNode(
  Object? node, {
  required String path,
  required List<String> listTypes,
  required List<String> emptyObjects,
}) {
  if (node is! Map) return;
  final rawType = node['type'];
  if (rawType is List) {
    listTypes.add('$path: $rawType');
  }
  if (rawType == 'object') {
    final props = node['properties'];
    if (props is! Map || props.isEmpty) {
      emptyObjects.add(path);
    } else {
      for (final entry in props.entries) {
        _inspectSchemaNode(
          entry.value,
          path: '$path.properties.${entry.key}',
          listTypes: listTypes,
          emptyObjects: emptyObjects,
        );
      }
    }
  }
  if (node['items'] is Map) {
    _inspectSchemaNode(
      node['items'],
      path: '$path.items',
      listTypes: listTypes,
      emptyObjects: emptyObjects,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  group('CoachEngine.isGeminiHost', () {
    test('accepts only generativelanguage.googleapis.com', () {
      expect(
        CoachEngine.isGeminiHost(
          'https://generativelanguage.googleapis.com/v1beta/openai',
        ),
        isTrue,
      );
      expect(
        CoachEngine.isGeminiHost(
          'https://generativelanguage.googleapis.com/v1beta/openai/',
        ),
        isTrue,
      );

      for (final nonGemini in [
        'https://evil-generativelanguage.googleapis.com/v1beta/openai',
        'https://generativelanguage.googleapis.com.evil.example/v1',
        'https://api.openai.com/v1',
        'https://openrouter.ai/api/v1',
        '',
      ]) {
        expect(
          CoachEngine.isGeminiHost(nonGemini),
          isFalse,
          reason: nonGemini.isEmpty ? '(empty)' : nonGemini,
        );
      }
    });
  });

  group('CoachEngine.geminiOmitsSampling', () {
    test('omits sampling for Gemini 3+, Gemini 4, and Gemini Helium family', () {
      for (final model in [
        'gemini-helium',
        'models/gemini-helium',
        'google/gemini-helium',
        'GEMINI-HELIUM',
        'gemini-helium-preview',
        'gemini-4-hydrogen',
        'gemini-4-neon',
        'gemini-4-carbon',
        'gemini-3.8-flash',
        'gemini-3.5-flash-lite',
        'gemini-3-flash-preview',
        'gemini-3',
      ]) {
        expect(
          CoachEngine.geminiOmitsSampling(model),
          isTrue,
          reason: model,
        );
      }
    });

    test('keeps sampling for Gemini 1.x/2.x, Gemma, and non-Gemini models', () {
      for (final model in [
        'gemini-2.5-flash',
        'gemini-2.5-pro',
        'gemini-2.0-flash',
        'gemini-1.5-pro',
        'gemma-3-27b-it',
        'gemma-4-31b-it',
        'gpt-4o',
        'claude-opus-4-8',
        '',
      ]) {
        expect(
          CoachEngine.geminiOmitsSampling(model),
          isFalse,
          reason: model.isEmpty ? '(empty)' : model,
        );
      }
    });
  });

  group('CoachEngine.fetchModels', () {
    test(
      'strips leading models/ prefix and deduplicates on Gemini OpenAI endpoint',
      () async {
        http.Request? captured;
        final client = MockClient((request) async {
          captured = request;
          return http.Response(
            jsonEncode({
              'data': [
                {'id': 'models/gemini-helium'},
                {'id': 'models/gemini-3.5-flash-lite'},
                {'id': 'gemini-helium'},
              ],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        });
        addTearDown(client.close);

        final models = await CoachEngine.fetchModels(
          'https://generativelanguage.googleapis.com/v1beta/openai',
          'AIzaSyListKey',
          api: CoachApi.chatCompletions,
          client: client,
        );

        expect(captured, isNotNull);
        expect(
          captured!.url.toString(),
          'https://generativelanguage.googleapis.com/v1beta/openai/models',
        );
        expect(captured!.headers['Authorization'], 'Bearer AIzaSyListKey');
        expect(models, ['gemini-3.5-flash-lite', 'gemini-helium']);
      },
    );

    test('preserves models/ prefix verbatim on non-Gemini hosts', () async {
      final client = MockClient(
        (_) async => http.Response(
          jsonEncode({
            'data': [
              {'id': 'models/custom-id'},
              {'id': 'plain-id'},
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        ),
      );
      addTearDown(client.close);

      final models = await CoachEngine.fetchModels(
        'https://gateway.example/v1',
        'sk-gateway',
        api: CoachApi.chatCompletions,
        client: client,
      );

      expect(models, ['models/custom-id', 'plain-id']);
    });
  });

  group('Gemini OpenAI-compat multi-turn tool loop & thought_signature safety', () {
    test(
      'normalizes model/tools/sampling and round-trips extra_content across tool calls',
      () async {
        const geminiBase =
            'https://generativelanguage.googleapis.com/v1beta/openai';
        final methods = <String>[];
        final paths = <String>[];
        final authHeaders = <String?>[];
        final bodies = <Map<String, dynamic>>[];

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        final subscription = server.listen((request) async {
          methods.add(request.method);
          paths.add(request.uri.path);
          authHeaders.add(request.headers.value('authorization'));
          final decoded =
              jsonDecode(await utf8.decoder.bind(request).join())
                  as Map<String, dynamic>;
          bodies.add(decoded);

          final payload = bodies.length == 1
              ? {
                  'id': 'chatcmpl-gemini-1',
                  'object': 'chat.completion',
                  'choices': [
                    {
                      'index': 0,
                      'finish_reason': 'tool_calls',
                      'message': {
                        'role': 'assistant',
                        'content': null,
                        'extra_content': {
                          'google': {'thought_signature': 'msg-sig-turn-1'},
                        },
                        'tool_calls': [
                          {
                            'id': 'call_get_today_1',
                            'type': 'function',
                            'extra_content': {
                              'google': {'thought_signature': 'sig-turn-1'},
                            },
                            'function': {
                              'name': 'get_today',
                              'arguments': '{}',
                            },
                          },
                        ],
                      },
                    },
                  ],
                }
              : {
                  'id': 'chatcmpl-gemini-2',
                  'object': 'chat.completion',
                  'choices': [
                    {
                      'index': 0,
                      'finish_reason': 'stop',
                      'message': {
                        'role': 'assistant',
                        'content':
                            'Your recovery is 84% with 11.2 strain today.',
                      },
                    },
                  ],
                };
          request.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(payload));
          await request.response.close();
        });
        addTearDown(subscription.cancel);

        final client = _LoopbackClient(
          Uri.parse('http://127.0.0.1:${server.port}'),
        );
        final config = CoachConfig();
        addTearDown(config.dispose);
        await config.save(
          baseUrl: geminiBase,
          api: CoachApi.chatCompletions,
          model: 'models/gemini-helium',
          apiKey: 'AIzaSyTestKey',
        );

        final engine = CoachEngine(
          config: config,
          api: _FakeRepo(),
          client: client,
        );
        addTearDown(engine.dispose);

        final items = <CoachItem>[];
        final statuses = <String?>[];
        await engine.send(
          'How is my recovery today?',
          onItem: items.add,
          onStatus: statuses.add,
          confirm: (_) async => fail('Read-only get_today must not confirm'),
        );

        expect(bodies, hasLength(2));
        expect(
          client.destinations,
          everyElement(Uri.parse('$geminiBase/chat/completions')),
        );
        expect(methods, ['POST', 'POST']);
        expect(paths, [
          '/v1beta/openai/chat/completions',
          '/v1beta/openai/chat/completions',
        ]);
        expect(authHeaders, ['Bearer AIzaSyTestKey', 'Bearer AIzaSyTestKey']);

        // Turn 1 assertions: model prefix stripped, sampling omitted, tools sanitized.
        final turn1 = bodies[0];
        expect(turn1['model'], 'gemini-helium');
        expect(turn1.containsKey('temperature'), isFalse);
        expect(turn1.containsKey('top_p'), isFalse);
        expect(turn1.containsKey('top_k'), isFalse);

        final tools = (turn1['tools'] as List).cast<Map<String, dynamic>>();
        expect(tools.length, greaterThanOrEqualTo(17));

        final listTypes = <String>[];
        final emptyObjects = <String>[];
        final byName = <String, Map<String, dynamic>>{};
        for (final tool in tools) {
          final fn = (tool['function'] as Map).cast<String, dynamic>();
          final name = fn['name'] as String;
          byName[name] = fn;
          if (fn.containsKey('parameters')) {
            _inspectSchemaNode(
              fn['parameters'],
              path: name,
              listTypes: listTypes,
              emptyObjects: emptyObjects,
            );
          }
        }
        expect(listTypes, isEmpty);
        expect(emptyObjects, isEmpty);

        // Specific tool schema regressions for Gemini protobuf Schema translator:
        expect(byName['get_today']!.containsKey('parameters'), isFalse);
        expect(byName['get_medications']!.containsKey('parameters'), isFalse);

        final plotValuesItems =
            (((byName['plot_chart']!['parameters'] as Map)['properties']
                            as Map)['series']
                        as Map)['items']
                    as Map;
        final plotItemSchema =
            (((plotValuesItems['properties'] as Map)['values'] as Map)['items']
                as Map);
        expect(plotItemSchema, {'type': 'number', 'nullable': true});

        final journalFieldsProps =
            ((((byName['log_journal_fields']!['parameters'] as Map)['properties']
                        as Map)['fields']
                    as Map)['properties']
                as Map);
        expect(
          journalFieldsProps.keys,
          containsAll([
            'mood',
            'sleep_quality',
            'energy',
            'stress',
            'soreness',
            'water_ml',
            'caffeine_mg',
            'alcohol_units',
            'screens_min',
            'weight_kg',
          ]),
        );

        final renderParams =
            (byName['render']!['parameters'] as Map).cast<String, dynamic>();
        expect(renderParams['required'], ['type']);
        final renderProps =
            (renderParams['properties'] as Map).cast<String, dynamic>();
        expect(
          renderProps.keys,
          containsAll([
            'type',
            'title',
            'unit',
            'note',
            'x_labels',
            'series',
            'segments',
            'zones',
            'value',
            'min',
            'max',
            'cards',
            'weeks',
            'columns',
            'rows',
          ]),
        );

        // Turn 2 assertions: thought_signature (extra_content) replayed without leaking _chat_api_base.
        final turn2 = bodies[1];
        final turn2Messages =
            (turn2['messages'] as List).cast<Map<String, dynamic>>();
        final replayedAssistant = turn2Messages.singleWhere(
          (m) => m['role'] == 'assistant' && m['tool_calls'] != null,
        );
        expect(replayedAssistant.containsKey('_chat_api_base'), isFalse);
        expect(replayedAssistant['extra_content'], {
          'google': {'thought_signature': 'msg-sig-turn-1'},
        });
        final replayedCall =
            ((replayedAssistant['tool_calls'] as List).single as Map)
                .cast<String, dynamic>();
        expect(replayedCall['extra_content'], {
          'google': {'thought_signature': 'sig-turn-1'},
        });

        final toolMsg = turn2Messages.last;
        expect(toolMsg['role'], 'tool');
        expect(toolMsg['tool_call_id'], 'call_get_today_1');
        expect(jsonDecode(toolMsg['content'] as String)['recovery'], 84);

        expect(items.map((i) => i.kind), [
          CoachItemKind.user,
          CoachItemKind.assistant,
        ]);
        expect(
          items.last.text,
          'Your recovery is 84% with 11.2 strain today.',
        );
        expect(statuses.last, isNull);
      },
    );

    test(
      'strips Gemini extra_content and _chat_api_base when replayed to a different apiBase',
      () async {
        const geminiBase =
            'https://generativelanguage.googleapis.com/v1beta/openai';
        const otherBase = 'https://openrouter.ai/api/v1';

        final assistant = CoachChatCompletions.reply(
          {
            'choices': [
              {
                'message': {
                  'role': 'assistant',
                  'content': 'Checking today.',
                  'extra_content': {
                    'google': {'thought_signature': 'msg-sig-only-gemini'},
                  },
                  'tool_calls': [
                    {
                      'id': 'call_1',
                      'type': 'function',
                      'extra_content': {
                        'google': {'thought_signature': 'call-sig-only-gemini'},
                      },
                      'function': {'name': 'get_today', 'arguments': '{}'},
                    },
                  ],
                },
              },
            ],
          },
          apiBase: geminiBase,
        );
        expect(assistant['_chat_api_base'], geminiBase);

        final conversation = {
          'model': 'google/gemini-helium',
          'temperature': 0.3,
          'top_p': 0.9,
          'top_k': 40,
          'messages': [
            {'role': 'user', 'content': 'Hi'},
            assistant,
            {
              'role': 'tool',
              'tool_call_id': 'call_1',
              'content': '{"recovery":84}',
            },
          ],
        };
        final snapshot = jsonDecode(jsonEncode(conversation));

        // Same apiBase keeps extra_content while stripping _chat_api_base.
        final sameOriginReq = CoachChatCompletions.request(
          conversation,
          apiBase: geminiBase,
        );
        final sameAssistant =
            (sameOriginReq['messages'] as List)[1] as Map<String, dynamic>;
        expect(sameAssistant.containsKey('_chat_api_base'), isFalse);
        expect(sameAssistant.containsKey('extra_content'), isTrue);
        expect(
          ((sameAssistant['tool_calls'] as List).single as Map).containsKey(
            'extra_content',
          ),
          isTrue,
        );

        // Switching CoachConfig to OpenRouter strips extra_content on the wire
        // and also omits sampling for google/gemini-helium without mutating caller maps.
        final config = CoachConfig();
        addTearDown(config.dispose);
        await config.save(
          baseUrl: otherBase,
          api: CoachApi.chatCompletions,
          model: 'google/gemini-helium',
          apiKey: 'sk-or-test',
        );

        Map<String, dynamic>? sentWire;
        final client = MockClient((request) async {
          sentWire = jsonDecode(request.body) as Map<String, dynamic>;
          return http.Response(
            jsonEncode({
              'choices': [
                {
                  'message': {'role': 'assistant', 'content': 'Done.'},
                },
              ],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        });
        addTearDown(client.close);

        final reply = await CoachEngine.postChat(
          config,
          conversation,
          client: client,
        );
        expect(reply['content'], 'Done.');
        expect(reply.containsKey('_chat_api_base'), isFalse);

        expect(sentWire, isNotNull);
        expect(sentWire!.containsKey('temperature'), isFalse);
        expect(sentWire!.containsKey('top_p'), isFalse);
        expect(sentWire!.containsKey('top_k'), isFalse);

        final crossAssistant =
            (sentWire!['messages'] as List)[1] as Map<String, dynamic>;
        expect(crossAssistant.containsKey('_chat_api_base'), isFalse);
        expect(crossAssistant.containsKey('extra_content'), isFalse);
        final crossCall =
            (crossAssistant['tool_calls'] as List).single
                as Map<String, dynamic>;
        expect(crossCall.containsKey('extra_content'), isFalse);
        expect(jsonEncode(sentWire), isNot(contains('thought_signature')));

        // Original history map was not mutated in place.
        expect(conversation, snapshot);
      },
    );
  });
}
