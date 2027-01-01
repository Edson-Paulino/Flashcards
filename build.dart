/// Monta a lista de vídeos da imersão a partir dos canais de `channels.json`.
///
/// Uso: YOUTUBE_API_KEY=... dart build.dart [pasta de saída]
///
/// Só entram vídeos públicos, que tocam em outros apps e com legenda na língua.
/// Se algo der errado, para sem gravar: a lista anterior continua valendo.
library;

import 'dart:convert';
import 'dart:io';

/// Conferir a legenda custa 50 das 10.000 unidades diárias do YouTube.
const maxCaptionChecks = 150;

/// O YouTube não permite guardar dados por mais de 30 dias sem atualizar.
const keepDays = 29;
const recheckDays = 20;

Future<void> main(List<String> args) async {
  final key = Platform.environment['YOUTUBE_API_KEY'] ?? '';
  if (key.isEmpty) {
    stderr.writeln('Falta a chave em YOUTUBE_API_KEY.');
    exit(1);
  }
  final out = Directory(args.firstOrNull ?? 'out')..createSync(recursive: true);
  final config = jsonDecode(
    File('channels.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  final checkedFile = File('${out.path}/checked.json');
  final checked = checkedFile.existsSync()
      ? jsonDecode(checkedFile.readAsStringSync()) as Map<String, dynamic>
      : <String, dynamic>{};
  final api = YouTubeApi(key);
  final status = <String, dynamic>{};
  var failed = false;
  try {
    final lists = await buildCatalogs(
      config,
      checked: checked,
      get: api.get,
      now: DateTime.now().toUtc(),
      status: status,
    );
    for (final language in config.keys) {
      final videos = lists[language] ?? const <Json>[];
      final file = File('${out.path}/$language.json');
      final before = file.existsSync()
          ? (jsonDecode(file.readAsStringSync()) as List).length
          : 0;
      // Uma língua com problema fica com a lista anterior; as outras seguem.
      if (videos.isEmpty || videos.length < before / 2) {
        failed = true;
        ((status['errors'] ??= <String>[]) as List).add(
          '$language caiu de $before para ${videos.length}',
        );
        continue;
      }
      file.writeAsStringSync(const JsonEncoder.withIndent(' ').convert(videos));
    }
    checkedFile.writeAsStringSync(jsonEncode(checked));
  } finally {
    api.close();
  }
  final text = const JsonEncoder.withIndent(' ').convert(status);
  File('${out.path}/status.json').writeAsStringSync(text);
  stdout.writeln(text);
  if (failed || status['errors'] != null) exitCode = 1;
}

typedef Json = Map<String, dynamic>;
typedef ApiGet = Future<Json> Function(String path, Map<String, String> query);

class ApiException implements Exception {
  ApiException(this.status, this.reason);
  final int status;
  final String reason;
  bool get isQuota =>
      reason == 'quotaExceeded' ||
      reason == 'dailyLimitExceeded' ||
      reason == 'rateLimitExceeded';

  @override
  String toString() => 'YouTube respondeu $status ($reason)';
}

class YouTubeApi {
  YouTubeApi(this._key);
  final String _key;
  final _http = HttpClient()..connectionTimeout = const Duration(seconds: 15);

  Future<Json> get(String path, Map<String, String> query) async {
    final request = await _http.getUrl(
      Uri.https('www.googleapis.com', '/youtube/v3/$path', query),
    );
    // No cabeçalho, para a chave não aparecer em mensagens de erro.
    request.headers.set('X-Goog-Api-Key', _key);
    final response = await request.close().timeout(const Duration(seconds: 30));
    final text = await utf8.decodeStream(response);
    if (response.statusCode == 200) return jsonDecode(text) as Json;
    var reason = 'sem detalhe';
    try {
      final error = (jsonDecode(text) as Json)['error'] as Json;
      reason = ((error['errors'] as List).first as Json)['reason'] as String;
    } on Object {
      // Resposta fora do formato: fica só o código.
    }
    throw ApiException(response.statusCode, reason);
  }

  void close() => _http.close(force: true);
}

typedef _Found = ({Json video, bool track, String published});

/// Devolve a lista de cada língua e atualiza [checked], que lembra quais vídeos
/// já tiveram a legenda conferida: `{id: {'ok': bool, 'at': data}}`. Em
/// [status] fica um resumo do que houve em cada canal.
Future<Map<String, List<Json>>> buildCatalogs(
  Json config, {
  required Json checked,
  required ApiGet get,
  required DateTime now,
  Json? status,
}) async {
  final report = status ?? <String, dynamic>{};
  void error(String text) =>
      ((report['errors'] ??= <String>[]) as List).add(text);
  int age(String id) => now
      .difference(DateTime.parse((checked[id] as Json)['at'] as String))
      .inDays;
  bool ok(String id) => (checked[id] as Json?)?['ok'] == true;
  checked.removeWhere((id, _) => age(id) > keepDays);

  final found = <String, List<_Found>>{};
  for (final MapEntry(key: language, value: settings) in config.entries) {
    try {
      found[language] = await _readChannels(
        language,
        settings as Json,
        get,
        isChecked: ok,
        report: report[language] = <String, dynamic>{},
        onMissing: (handle) => error('$language: canal $handle não encontrado'),
      );
    } on ApiException catch (e) {
      // Chave inválida ou limite: as outras línguas também falhariam.
      if (e.status == 400 || e.isQuota) rethrow;
      error('$language: $e');
    }
  }

  // Ordem da conferência em cada língua: escolhidos à mão, os que vão vencer e
  // os novos. Entre os de mesma ordem, o mais recente primeiro.
  final pending = <String, List<(int, String)>>{};
  for (final MapEntry(key: language, value: videos) in found.entries) {
    final pinned = _pinned(config[language] as Json);
    final list = <(int, String)>[
      for (final f in videos)
        if (f.track)
          if (f.video['youtube'] as String case final id
              when checked[id] == null || age(id) >= recheckDays)
            (
              checked[id] == null
                  ? (pinned.containsKey(id) ? 0 : 2)
                  : (ok(id) ? 1 : 3),
              id,
            ),
    ];
    final order = {for (final (i, p) in list.indexed) p.$2: i};
    list.sort((a, b) {
      final byPriority = a.$1.compareTo(b.$1);
      return byPriority != 0 ? byPriority : order[a.$2]! - order[b.$2]!;
    });
    pending[language] = list;
  }
  final listed = {
    for (final MapEntry(key: language, value: videos) in found.entries)
      language: videos
          .where((f) => !f.track || ok(f.video['youtube'] as String))
          .length,
  };
  for (var left = maxCaptionChecks; left > 0; left--) {
    // Primeiro o que está para vencer; depois, a língua com menos vídeos.
    final waiting = pending.keys.where((l) => pending[l]!.isNotEmpty).toList()
      ..sort((a, b) {
        final urgent = (pending[a]!.first.$1 < 2 ? 0 : 1).compareTo(
          pending[b]!.first.$1 < 2 ? 0 : 1,
        );
        return urgent != 0 ? urgent : listed[a]!.compareTo(listed[b]!);
      });
    if (waiting.isEmpty) break;
    final language = waiting.first;
    final (_, id) = pending[language]!.removeAt(0);
    try {
      final had = ok(id);
      final has = await _hasCaptions(id, language.split('-').first, get);
      checked[id] = {'ok': has, 'at': now.toIso8601String()};
      if (has && !had) listed[language] = listed[language]! + 1;
    } on ApiException catch (e) {
      if (e.isQuota) break; // o resto fica para amanhã
      if (e.status != 403 && e.status != 404) rethrow;
    }
  }

  final result = <String, List<Json>>{};
  for (final MapEntry(key: language, value: videos) in found.entries) {
    result[language] = [
      for (final f in videos)
        if (!f.track || ok(f.video['youtube'] as String)) f.video,
    ];
    (report[language] as Json)['total'] = {
      'listed': result[language]!.length,
      'waiting': videos
          .where((f) => f.track && checked[f.video['youtube']] == null)
          .length,
    };
  }
  return result;
}

Map<String, String> _pinned(Json settings) =>
    ((settings['pinned'] ?? <String, dynamic>{}) as Json).cast();

/// Vídeos aproveitáveis dos canais de uma língua, do mais novo ao mais antigo.
Future<List<_Found>> _readChannels(
  String language,
  Json settings,
  ApiGet get, {
  required bool Function(String id) isChecked,
  required Json report,
  required void Function(String handle) onMissing,
}) async {
  final code = language.split('-').first;
  final pinned = _pinned(settings);
  final rules = [
    for (final r in settings['topics'] as List)
      (topic: (r as Json)['topic'] as String, words: _pattern(r['words'])),
  ];
  final found = <_Found>[];
  for (final c in settings['channels'] as List) {
    final channel = c as Json;
    final handle = channel['handle'] as String;
    final track = channel['captions'] == 'track';
    final max = channel['max'] as int? ?? settings['max'] as int?;
    final skip = _pattern([
      ...?channel['skip'] as List?,
      ...?settings['skip'] as List?,
    ]);
    final only = _pattern(channel['only']);
    final uploads = await _uploads(handle, get);
    if (uploads == null) {
      onMissing(handle);
      continue;
    }
    var read = 0;
    var kept = 0;
    var noCaptions = 0;
    final otherAudio = <String, int>{};
    await for (final v in _videos(uploads, get)) {
      read++;
      final snippet = v['snippet'] as Json;
      final title = snippet['title'] as String;
      final id = v['id'] as String;
      if (!_playable(v) ||
          (skip?.hasMatch(title) ?? false) ||
          !(only?.hasMatch(title) ?? true)) {
        continue;
      }
      final known = pinned.containsKey(id) || isChecked(id);
      // O próprio YouTube diz se há alguma legenda; só então vale conferir a
      // língua dela, que custa 50 vezes mais.
      if (track &&
          !known &&
          (v['contentDetails'] as Json)['caption'] != 'true') {
        noCaptions++;
        continue;
      }
      final audio = (snippet['defaultAudioLanguage'] as String?)?.toLowerCase();
      if (settings['audio'] == true &&
          !known &&
          audio != null &&
          audio != code &&
          !audio.startsWith('$code-')) {
        otherAudio[audio] = (otherAudio[audio] ?? 0) + 1;
        continue;
      }
      kept++;
      found.add((
        track: track,
        published: snippet['publishedAt'] as String,
        video: {
          'topic':
              pinned[id] ??
              rules.where((r) => r.words!.hasMatch(title)).firstOrNull?.topic ??
              channel['topic'],
          'youtube': id,
          'title': title,
          'author': snippet['channelTitle'],
          'channel': 'https://www.youtube.com/$handle',
          'thumbnail': 'https://i.ytimg.com/vi/$id/hqdefault.jpg',
          'captions': channel['captions'],
        },
      ));
      if (max != null && kept >= max) break;
    }
    report[handle] = {
      'read': read,
      'kept': kept,
      'noCaptions': noCaptions,
      if (otherAudio.isNotEmpty) 'otherAudio': otherAudio,
    };
  }
  return found..sort((a, b) => b.published.compareTo(a.published));
}

/// Palavras inteiras, sem diferenciar maiúsculas; nulo se não houver nenhuma.
RegExp? _pattern(Object? words) => words == null || (words as List).isEmpty
    ? null
    : RegExp(
        '(?<![\\p{L}])(${words.map((w) => RegExp.escape(w as String)).join('|')})(?![\\p{L}])',
        caseSensitive: false,
        unicode: true,
      );

/// Lista com todos os vídeos do canal, ou nulo se ele não existe.
Future<String?> _uploads(String handle, ApiGet get) async {
  final answer = await get('channels', {
    'part': 'contentDetails',
    'forHandle': handle,
  });
  final channel = (answer['items'] as List?)?.firstOrNull as Json?;
  if (channel == null) return null;
  final details = channel['contentDetails'] as Json;
  return (details['relatedPlaylists'] as Json)['uploads'] as String;
}

/// Vídeos do mais novo ao mais antigo, pedidos de 50 em 50 conforme o uso.
Stream<Json> _videos(String uploads, ApiGet get) async* {
  String? page;
  do {
    final answer = await get('playlistItems', {
      'part': 'contentDetails',
      'playlistId': uploads,
      'maxResults': '50',
      'pageToken': ?page,
    });
    final ids = {
      for (final item in answer['items'] as List)
        ((item as Json)['contentDetails'] as Json)['videoId'] as String,
    };
    if (ids.isNotEmpty) {
      final videos = await get('videos', {
        'part': 'snippet,status,contentDetails',
        'id': ids.join(','),
      });
      yield* Stream.fromIterable((videos['items'] as List).cast<Json>());
    }
    page = answer['nextPageToken'] as String?;
  } while (page != null);
}

/// Público, liberado para outros apps, já publicado, sem restrição de idade e
/// com dois minutos ou mais, para não entrarem os Shorts.
bool _playable(Json video) {
  final status = video['status'] as Json;
  final details = video['contentDetails'] as Json;
  return status['privacyStatus'] == 'public' &&
      status['embeddable'] == true &&
      (video['snippet'] as Json)['liveBroadcastContent'] == 'none' &&
      (details['contentRating'] as Json?)?['ytRating'] != 'ytAgeRestricted' &&
      secondsOf(details['duration'] as String? ?? '') >= 120;
}

/// Lê durações como `PT1H2M3S`.
int secondsOf(String duration) {
  final m = RegExp(r'^P(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?)?$')
      .firstMatch(duration);
  int part(int i) => int.parse(m?[i] ?? '0');
  return ((part(1) * 24 + part(2)) * 60 + part(3)) * 60 + part(4);
}

/// Legenda feita pelo canal; a automática do YouTube não conta.
Future<bool> _hasCaptions(String id, String code, ApiGet get) async {
  final answer = await get('captions', {'part': 'snippet', 'videoId': id});
  return (answer['items'] as List).any((c) {
    final snippet = (c as Json)['snippet'] as Json;
    final language = (snippet['language'] as String).toLowerCase();
    return (snippet['trackKind'] as String).toLowerCase() != 'asr' &&
        snippet['isDraft'] != true &&
        (language == code || language.startsWith('$code-'));
  });
}
