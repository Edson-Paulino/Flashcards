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
  try {
    final lists = await buildCatalogs(
      config,
      checked: checked,
      get: api.get,
      now: DateTime.now().toUtc(),
      log: stdout.writeln,
    );
    for (final MapEntry(key: language, value: videos) in lists.entries) {
      final file = File('${out.path}/$language.json');
      final before = file.existsSync()
          ? (jsonDecode(file.readAsStringSync()) as List).length
          : 0;
      if (videos.isEmpty || videos.length < before / 2) {
        throw StateError('$language caiu de $before para ${videos.length}');
      }
    }
    for (final MapEntry(key: language, value: videos) in lists.entries) {
      File('${out.path}/$language.json')
          .writeAsStringSync(const JsonEncoder.withIndent(' ').convert(videos));
    }
    checkedFile.writeAsStringSync(jsonEncode(checked));
  } finally {
    api.close();
  }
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

/// Devolve a lista de cada língua e atualiza [checked], que lembra quais vídeos
/// já tiveram a legenda conferida: `{id: {'ok': bool, 'at': data}}`.
Future<Map<String, List<Json>>> buildCatalogs(
  Json config, {
  required Json checked,
  required ApiGet get,
  required DateTime now,
  void Function(String)? log,
}) async {
  int age(String id) => now
      .difference(DateTime.parse((checked[id] as Json)['at'] as String))
      .inDays;
  checked.removeWhere((id, _) => age(id) > keepDays);

  var checksLeft = maxCaptionChecks;
  final result = <String, List<Json>>{};
  for (final MapEntry(key: language, value: settings) in config.entries) {
    final code = language.split('-').first;
    final pinned = ((settings as Json)['pinned'] as Json)
        .cast<String, String>();
    final rules = [
      for (final r in settings['topics'] as List)
        (topic: (r as Json)['topic'] as String, words: _pattern(r['words'])),
    ];
    final found = <({Json video, bool track, String published})>[];
    for (final c in settings['channels'] as List) {
      final channel = c as Json;
      final skip = channel['skip'] == null ? null : _pattern(channel['skip']);
      final only = channel['only'] == null ? null : _pattern(channel['only']);
      final videos = await _channelVideos(channel['handle'] as String, get);
      var kept = 0;
      for (final v in videos) {
        final snippet = v['snippet'] as Json;
        final title = snippet['title'] as String;
        final id = v['id'] as String;
        if (!_playable(v) ||
            (skip?.hasMatch(title) ?? false) ||
            !(only?.hasMatch(title) ?? true)) {
          continue;
        }
        kept++;
        found.add((
          track: channel['captions'] == 'track',
          published: snippet['publishedAt'] as String,
          video: {
            'topic':
                pinned[id] ??
                rules
                    .where((r) => r.words.hasMatch(title))
                    .firstOrNull
                    ?.topic ??
                channel['topic'],
            'youtube': id,
            'title': title,
            'author': snippet['channelTitle'],
            'channel': 'https://www.youtube.com/${channel['handle']}',
            'thumbnail': 'https://i.ytimg.com/vi/$id/hqdefault.jpg',
            'captions': channel['captions'],
          },
        ));
      }
      log?.call('${channel['handle']}: $kept de ${videos.length} vídeos');
    }
    found.sort((a, b) => b.published.compareTo(a.published));

    // Ordem da conferência: escolhidos à mão, os que vão vencer e os novos.
    int priority(String id) => switch (checked[id]) {
      null => pinned.containsKey(id) ? 0 : 2,
      {'ok': true} => 1,
      _ => 3,
    };
    final pending =
        [
          for (final f in found)
            if (f.track)
              if (f.video['youtube'] as String case final id
                  when checked[id] == null || age(id) >= recheckDays)
                id,
        ].indexed.toList()..sort((a, b) {
          final byPriority = priority(a.$2).compareTo(priority(b.$2));
          return byPriority != 0 ? byPriority : a.$1.compareTo(b.$1);
        });
    for (final (_, id) in pending) {
      if (checksLeft == 0) break;
      checksLeft--;
      try {
        final ok = await _hasCaptions(id, code, get);
        checked[id] = {'ok': ok, 'at': now.toIso8601String()};
      } on ApiException catch (e) {
        if (e.isQuota) {
          checksLeft = 0; // o resto fica para amanhã
        } else if (e.status != 403 && e.status != 404) {
          rethrow;
        }
      }
    }
    result[language] = [
      for (final f in found)
        if (!f.track || (checked[f.video['youtube']] as Json?)?['ok'] == true)
          f.video,
    ];
    final waiting = found
        .where((f) => f.track && checked[f.video['youtube']] == null)
        .length;
    log?.call(
      '$language: ${result[language]!.length} vídeos na lista, '
      '$waiting ainda por conferir',
    );
  }
  return result;
}

/// Palavras inteiras, sem diferenciar maiúsculas.
RegExp _pattern(Object? words) => RegExp(
  '(?<![\\p{L}])(${(words! as List).map((w) => RegExp.escape(w as String)).join('|')})(?![\\p{L}])',
  caseSensitive: false,
  unicode: true,
);

Future<List<Json>> _channelVideos(String handle, ApiGet get) async {
  final channels =
      (await get('channels', {
            'part': 'contentDetails',
            'forHandle': handle,
          }))['items']
          as List?;
  if (channels == null || channels.isEmpty) {
    throw StateError('Canal não encontrado: $handle');
  }
  final details = (channels.first as Json)['contentDetails'] as Json;
  final uploads = (details['relatedPlaylists'] as Json)['uploads'] as String;
  final ids = <String>{};
  String? page;
  do {
    final answer = await get('playlistItems', {
      'part': 'contentDetails',
      'playlistId': uploads,
      'maxResults': '50',
      'pageToken': ?page,
    });
    for (final item in answer['items'] as List) {
      ids.add(((item as Json)['contentDetails'] as Json)['videoId'] as String);
    }
    page = answer['nextPageToken'] as String?;
  } while (page != null);

  final all = ids.toList();
  final videos = <Json>[];
  for (var i = 0; i < all.length; i += 50) {
    final answer = await get('videos', {
      'part': 'snippet,status,contentDetails',
      'id': all.skip(i).take(50).join(','),
    });
    videos.addAll((answer['items'] as List).cast<Json>());
  }
  return videos;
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
