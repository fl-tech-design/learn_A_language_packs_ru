// tools/build_packs.dart
//
// Build pipeline for the learn_A_language course packs (Ticket #108).
//
// Creates TWO ZIPs per course inside `build/dist/<level>/` (Ticket #168) and
// regenerates `manifest/manifest.json` with SHA-256 checksums and immutable
// GitHub-Release download URLs:
//   pack_<lang>_<level>.zip          TEXT pack (dictionaries + grammar)
//   pack_<lang>_<level>-audio.zip    AUDIO pack (`audio/<lang>/...`)
//
// Requirements: Dart SDK plus `zip` and `sha256sum` (Linux/macOS).
//
// Usage (from the repository root):
//   dart run tools/build_packs.dart
//
// ZIP layout (mirrors the app's paths, so extracted packs work unchanged):
//   pack.json
//   language_dict/<lang>_<category>/...          only this course's level
//                                                (flat layout, Ticket #125)
//   grammar/grammar_<lang>/...                   grammar of this level
//   audio/<lang>/...                             audio referenced by the level
//                                                (own pack)
//
// A course is language + CEFR level. The TEXT pack (`<lang>_<level>`) carries
// its dictionary files and grammar; the AUDIO pack (`<lang>_<level>_audio`)
// carries the audio files referenced by those dictionaries. The app needs the
// text pack for every role (mother tongue as well: translations + grammar) and
// the audio pack only for courses it actually plays. Audio files that are NOT
// referenced by any dictionary file of the language are assigned to the lowest
// level (A1), so no data is lost. Referenced audio files that are missing on
// disk are reported (build/missing-audio.txt) but do not block the release -
// the app treats a missing file as "no audio".

import 'dart:convert';
import 'dart:io';

/// Pack version. Bump for every content change. The matching GitHub Release
/// tag is `<level>-v<version>` (e.g. `a1-v1.8.0`); all download URLs derive
/// from it (immutable).
const String packVersion = '1.10.0';

/// Format version of `pack.json` and `manifest/v2/manifest.json`.
const int schemaVersion = 2;

/// All course languages in stable order.
const List<String> languageCodes = ['ru'];

/// CEFR level tokens (folder/file suffixes), lowest first.
const List<String> levelTokens = ['a1', 'a2', 'b1', 'b2', 'c1', 'c2'];

/// Minimum app version required to install these course packs.
///
/// `1.48.0` is the first app version that knows the separate audio pack
/// (`<lang>_<level>_audio`, Ticket #168) and reads the flat dictionary layout
/// (Ticket #125). Older versions would drop the audio or install packs without
/// usable dictionaries, so they are refused (Ticket #126).
const String minAppVersion = '1.48.0';

/// Base URL for the immutable release assets
/// (`<level>-v<version>/pack_<lang>_<level>.zip` per GitHub Release).
const String downloadUrlBase =
    'https://github.com/fl-tech-design/learn_A_language_packs_ru/releases/download';

const String licenseNote = 'Code: GPL-3.0-or-later; Content: CC-BY-SA-4.0; Audio: see NOTICE';

/// Top-level folder of all audio files inside the app data directory.
const String audioRoot = 'audio';

Future<void> main() async {
  final root = Directory.current;
  if (!await Directory('${root.path}/tools').exists()) {
    stderr.writeln('ERROR: run this script from the repository root '
        '(missing tools/ in "${root.path}").');
    exitCode = 2;
    return;
  }

  final buildDir = Directory('${root.path}/build');
  if (await buildDir.exists()) await buildDir.delete(recursive: true);
  await buildDir.create(recursive: true);
  final outRoot = Directory('${buildDir.path}/dist');
  await outRoot.create(recursive: true);

  final manifestDir = Directory('${root.path}/manifest');
  await manifestDir.create(recursive: true);

  final packs = <Map<String, dynamic>>[];
  final sourceFiles = <String>{};

  /// Referenced audio files that do not exist on disk. These are reported
  /// (the app treats a missing file as "no audio") but do not block a release.
  final missingAudio = <String>[];

  // Relative path -> SHA-256. Detects the same path with differing content
  // across course packs (shared files must be byte-identical).
  final hashByPath = <String, String>{};

  for (final lang in languageCodes) {
    stdout.writeln('-- $lang');

    final dictByLevel = await _collectDictUnits(root, lang, sourceFiles);
    final audioFiles = await _listFiles(root, '$audioRoot/$lang');
    sourceFiles.addAll(audioFiles);
    final grammarFiles = await _listFiles(root, 'grammar/grammar_$lang');
    sourceFiles.addAll(grammarFiles);

    final levels = <String>{
      ...dictByLevel.keys,
      ...grammarFiles.map(_grammarLevelOf).whereType<String>(),
    }.toList()
      ..sort(_byLevel);

    if (levels.isEmpty) {
      if (audioFiles.isNotEmpty || grammarFiles.isNotEmpty) {
        _fail('$lang: audio/grammar content without any dictionary level');
      }
      stdout.writeln('  no content - skipped');
      continue;
    }
    final lowest = levels.first;

    final refsByLevel = <String, Set<String>>{};
    for (final lvl in levels) {
      final files = await _expandJsonFiles(root, dictByLevel[lvl] ?? const []);
      refsByLevel[lvl] = await _audioRefs(root, files);
    }

    final allRefs = refsByLevel.values.expand((s) => s).toSet();
    final missingRefs = <String>{};
    for (final ref in allRefs) {
      if (!ref.startsWith('$audioRoot/$lang/')) {
        _fail('$lang: audio reference points to another language: $ref');
      }
      if (!await File('${root.path}/$ref').exists()) missingRefs.add(ref);
    }
    if (missingRefs.isNotEmpty) {
      // The app plays nothing when a referenced file is missing (silent
      // fallback). Report it instead of blocking the whole release.
      missingAudio.addAll(missingRefs);
      final shown = (missingRefs.toList()..sort()).take(5).join(', ');
      stdout.writeln('  WARNING: ${missingRefs.length} referenced audio '
          'file(s) missing: $shown${missingRefs.length > 5 ? ', ...' : ''}');
    }
    final orphans = audioFiles.difference(allRefs);
    if (orphans.isNotEmpty) {
      stdout.writeln('  ${orphans.length} unreferenced audio file(s) -> $lowest');
      refsByLevel[lowest]!.addAll(orphans);
    }

    final grammarByLevel = <String, List<String>>{};
    for (final f in grammarFiles) {
      final lvl = _grammarLevelOf(f) ?? lowest;
      (grammarByLevel[lvl] ??= <String>[]).add(f);
    }

    for (final lvl in levels) {
      // Ticket #168: ZWEI Packs je Kurs - Text (Woerterbuecher + Grammatik) und
      // Audio. Die Muttersprachen-Rolle laedt nur das Text-Pack; ein Kurs-Klick
      // zieht das Audio-Pack mit.
      await _buildPack(
        root: root,
        buildDir: buildDir,
        outRoot: outRoot,
        lang: lang,
        level: lvl,
        isAudio: false,
        dictUnits: dictByLevel[lvl] ?? const <_DictUnit>[],
        grammarFiles: grammarByLevel[lvl] ?? const <String>[],
        audioFiles: const <String>[],
        hashByPath: hashByPath,
        packs: packs,
      );

      final audio = refsByLevel[lvl]!
          .where((ref) => !missingRefs.contains(ref))
          .toList()
        ..sort();
      if (audio.isNotEmpty) {
        await _buildPack(
          root: root,
          buildDir: buildDir,
          outRoot: outRoot,
          lang: lang,
          level: lvl,
          isAudio: true,
          dictUnits: const <_DictUnit>[],
          grammarFiles: const <String>[],
          audioFiles: audio,
          hashByPath: hashByPath,
          packs: packs,
        );
      }
    }
  }

  final missing = sourceFiles.difference(hashByPath.keys.toSet());
  if (missing.isNotEmpty) {
    _fail('${missing.length} source file(s) are in no course pack: '
        '${missing.take(10).join(', ')}');
  }

  missingAudio.sort();
  final reportFile = File('${buildDir.path}/missing-audio.txt');
  await reportFile.writeAsString(
      missingAudio.isEmpty ? '' : '${missingAudio.join('\n')}\n');
  if (missingAudio.isNotEmpty) {
    stdout.writeln('\nWARNING: ${missingAudio.length} referenced audio file(s) '
        'missing - see ${reportFile.path}');
  }

  final manifest = <String, dynamic>{
    'schema_version': schemaVersion,
    'version': packVersion,
    'packs': packs,
  };
  final manifestPath = '${manifestDir.path}/manifest.json';
  await File(manifestPath).writeAsString(
      const JsonEncoder.withIndent('  ').convert(manifest));

  final totalBytes =
      packs.fold<int>(0, (sum, p) => sum + (p['size_bytes'] as int));
  stdout.writeln('\nManifest written: $manifestPath (${packs.length} packs, '
      '${_human(totalBytes)} total)');
}

/// One dictionary unit of a course: a level directory (verbs) or a level file
/// (adjectives/nouns/functions/dialogues).
class _DictUnit {
  final String relPath;
  final bool isDir;

  const _DictUnit(this.relPath, this.isDir);
}

int _byLevel(String a, String b) =>
    levelTokens.indexOf(a).compareTo(levelTokens.indexOf(b));

String _lastSegment(String path) => path.split('/').last;

String _dirname(String relPath) {
  final i = relPath.lastIndexOf('/');
  return i < 0 ? '.' : relPath.substring(0, i);
}

String _rel(Directory root, FileSystemEntity entity) {
  final prefix = '${root.path}/';
  final path = entity.path.startsWith(prefix)
      ? entity.path.substring(prefix.length)
      : entity.path;
  return path.replaceAll('\\', '/');
}

/// All (non-hidden) files below [relDir], as root-relative `/`-paths.
Future<Set<String>> _listFiles(Directory root, String relDir) async {
  final dir = Directory('${root.path}/$relDir');
  if (!await dir.exists()) return <String>{};
  final result = <String>{};
  await for (final entity in dir.list(recursive: true, followLinks: false)) {
    if (entity is! File) continue;
    if (_lastSegment(entity.path).startsWith('.')) continue;
    result.add(_rel(root, entity));
  }
  return result;
}

/// Collects the dictionary units of [lang] by level and registers every
/// source file. Aborts on layouts without a valid level suffix.
///
/// Flat layout (Ticket #125): the category folders live directly below
/// `language_dict/` and carry the language prefix
/// (`language_dict/<lang>_<category>/`). The former redundant language folder
/// (`language_dict/<lang>/<lang>_<category>/`) is a hard error: the app since
/// 1.28.0 reads only the flat layout, so such a pack would install without any
/// usable dictionaries.
Future<Map<String, List<_DictUnit>>> _collectDictUnits(
    Directory root, String lang, Set<String> sourceFiles) async {
  final result = <String, List<_DictUnit>>{};
  final dictRoot = Directory('${root.path}/language_dict');
  if (!await dictRoot.exists()) return result;

  final categoryPrefix = '${lang}_';
  await for (final category in dictRoot.list(followLinks: false)) {
    final categoryName = _lastSegment(category.path);
    if (category is! Directory) {
      _fail('language_dict: unexpected entry $categoryName');
    }
    if (categoryName == lang) {
      _fail('language_dict/$lang: legacy double folder (Ticket #125) - '
          'category folders belong directly below language_dict/');
    }
    if (!categoryName.startsWith(categoryPrefix)) {
      _fail('language_dict: unexpected folder $categoryName '
          '(expected "${lang}_<category>")');
    }
    final categoryKey = categoryName.substring(categoryPrefix.length);
    if (categoryKey.isEmpty) {
      _fail('language_dict: folder without category name: $categoryName');
    }
    final levelPrefix = '${lang}_${categoryKey}_';

    await for (final entry in category.list(followLinks: false)) {
      final name = _lastSegment(entry.path);
      if (name.startsWith('.')) continue;

      if (entry is Directory) {
        final level = name.startsWith(levelPrefix)
            ? name.substring(levelPrefix.length)
            : null;
        if (level == null || !levelTokens.contains(level)) {
          _fail('language_dict/$categoryName: folder without valid '
              'level: $name');
        }
        final relPath = 'language_dict/$categoryName/$name';
        (result[level] ??= <_DictUnit>[]).add(_DictUnit(relPath, true));
        sourceFiles.addAll(await _listFiles(root, relPath));
        continue;
      }

      if (entry is! File) {
        _fail('language_dict/$categoryName: unexpected entry $name');
      }
      if (!name.endsWith('.json')) {
        _fail('language_dict/$categoryName: unexpected file $name');
      }
      final stem = name.substring(0, name.length - 5);
      final level = stem.startsWith(levelPrefix)
          ? stem.substring(levelPrefix.length)
          : null;
      if (level == null || !levelTokens.contains(level)) {
        _fail('language_dict/$categoryName: file without valid level: '
            '$name');
      }
      final relPath = 'language_dict/$categoryName/$name';
      (result[level] ??= <_DictUnit>[]).add(_DictUnit(relPath, false));
      sourceFiles.add(relPath);
    }
  }
  return result;
}

/// JSON files of the given units (recursive for level directories).
Future<Set<String>> _expandJsonFiles(
    Directory root, List<_DictUnit> units) async {
  final result = <String>{};
  for (final unit in units) {
    if (!unit.isDir) {
      result.add(unit.relPath);
      continue;
    }
    final dir = Directory('${root.path}/${unit.relPath}');
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! File) continue;
      final name = _lastSegment(entity.path);
      if (name.startsWith('.')) continue;
      if (!name.endsWith('.json')) {
        _fail('${unit.relPath}: unexpected file $name');
      }
      result.add('${unit.relPath}/$name');
    }
  }
  return result;
}

/// All `"audio/..."` string values inside the given dictionary JSON files.
Future<Set<String>> _audioRefs(
    Directory root, Set<String> jsonFiles) async {
  final pattern = RegExp(r'"(audio/[^"\\]+)"');
  final refs = <String>{};
  for (final rel in jsonFiles) {
    final content = await File('${root.path}/$rel').readAsString();
    for (final match in pattern.allMatches(content)) {
      refs.add(match.group(1)!);
    }
  }
  return refs;
}

/// CEFR level of a grammar file (`grammar_a2_de_en.json` -> `a2`), else null.
String? _grammarLevelOf(String relPath) {
  final name = _lastSegment(relPath);
  for (final level in levelTokens) {
    if (name.startsWith('grammar_${level}_')) return level;
  }
  return null;
}

/// Copies a dictionary unit into the stage, preserving the app-relative path.
/// Returns the app-relative paths of the copied files.
Future<List<String>> _copyDictUnit(
    Directory root, Directory stage, _DictUnit unit) async {
  final parent = Directory('${stage.path}/${_dirname(unit.relPath)}');
  await parent.create(recursive: true);
  await _run(['cp', '-r', '${root.path}/${unit.relPath}', parent.path]);
  if (unit.isDir) {
    return (await _listFiles(root, unit.relPath)).toList();
  }
  return [unit.relPath];
}

/// Copies files into the stage with `cp --parents` (keeps relative paths).
Future<void> _copyFiles(
    Directory root, Directory stage, List<String> relPaths) async {
  const chunkSize = 200;
  for (var start = 0; start < relPaths.length; start += chunkSize) {
    final end = start + chunkSize > relPaths.length
        ? relPaths.length
        : start + chunkSize;
    await _run(
      ['cp', '--parents', ...relPaths.sublist(start, end), stage.path],
      workingDirectory: root.path,
    );
  }
}

Future<String> _sha256File(String path) async =>
    (await _run(['sha256sum', path])).trim().split(' ').first;

Future<String> _run(List<String> cmd, {String? workingDirectory}) async {
  final result = await Process.run(cmd.first, cmd.sublist(1),
      workingDirectory: workingDirectory);
  if (result.exitCode != 0) {
    stderr.writeln('ERROR: ${cmd.join(' ')} failed with exit '
        '${result.exitCode}');
    stderr.writeln(result.stderr);
    exit(1);
  }
  return (result.stdout as String).trim();
}

Never _fail(String message) {
  stderr.writeln('ERROR: $message');
  exit(1);
}

String _human(int bytes) {
  if (bytes >= 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  if (bytes >= 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '$bytes B';
}

/// Baut EIN Pack eines Kurses (Ticket #168).
///
/// [isAudio] = false: Text-Pack `<lang>_<level>` (Woerterbuecher + Grammatik).
/// [isAudio] = true:  Audio-Pack `<lang>_<level>_audio` (`audio/<lang>/...`).
///
/// Beide landen als eigenes ZIP in `build/dist/<level>/` und bekommen ihre
/// eigene Manifest-Zeile (eigene ID, Groesse, SHA-256, `min_app_version`).
Future<void> _buildPack({
  required Directory root,
  required Directory buildDir,
  required Directory outRoot,
  required String lang,
  required String level,
  required bool isAudio,
  required List<_DictUnit> dictUnits,
  required List<String> grammarFiles,
  required List<String> audioFiles,
  required Map<String, String> hashByPath,
  required List<Map<String, dynamic>> packs,
}) async {
  final stage = Directory(
      '${buildDir.path}/stage_${lang}_$level${isAudio ? '_audio' : ''}');
  await stage.create(recursive: true);
  final included = <String>{};

  if (isAudio) {
    await _copyFiles(root, stage, audioFiles);
    included.addAll(audioFiles);
  } else {
    for (final unit in dictUnits) {
      included.addAll(await _copyDictUnit(root, stage, unit));
    }
    await _copyFiles(root, stage, grammarFiles);
    included.addAll(grammarFiles);

    // Regression guard (Ticket #126): the app reads ONLY the flat layout
    // `language_dict/<lang>_<category>/...`. A pack containing
    // `language_dict/<lang>/...` would install "successfully" but stay empty,
    // so such a pack must never be built.
    for (final rel in included) {
      if (rel.startsWith('language_dict/$lang/')) {
        _fail('${lang}_$level: legacy dictionary path in pack: $rel');
      }
    }
  }

  final contents = <String>[
    if (await Directory('${stage.path}/language_dict').exists())
      'language_dict',
    if (await Directory('${stage.path}/grammar').exists()) 'grammar',
    if (await Directory('${stage.path}/$audioRoot').exists()) audioRoot,
  ];
  if (isAudio && !contents.contains(audioRoot)) {
    _fail('${lang}_$level: audio pack without audio/ directory');
  }
  if (!isAudio && contents.contains(audioRoot)) {
    _fail('${lang}_$level: text pack must not contain audio/');
  }

  final packId = isAudio ? '${lang}_${level}_audio' : '${lang}_$level';
  final packJson = <String, dynamic>{
    'id': packId,
    'lang': lang,
    'level': level,
    'version': packVersion,
    'schema_version': schemaVersion,
    'contents': contents,
    'license': licenseNote,
  };
  await File('${stage.path}/pack.json').writeAsString(
      const JsonEncoder.withIndent('  ').convert(packJson));

  for (final rel in included) {
    final sha = await _sha256File('${stage.path}/$rel');
    final previous = hashByPath[rel];
    if (previous != null && previous != sha) {
      _fail('path $rel differs between course packs');
    }
    hashByPath[rel] = sha;
  }

  final outDir = Directory('${outRoot.path}/$level');
  await outDir.create(recursive: true);
  final zipName =
      isAudio ? 'pack_${lang}_$level-audio.zip' : 'pack_${lang}_$level.zip';
  final zipPath = '${outDir.path}/$zipName';
  await _run(['zip', '-r', '-q', zipPath, '.'],
      workingDirectory: stage.path);
  final sha = (await _run(['sha256sum', zipPath])).trim().split(' ').first;
  final size = await File(zipPath).length();

  packs.add(<String, dynamic>{
    'id': packId,
    'lang': lang,
    'level': level,
    'version': packVersion,
    'url': '$downloadUrlBase/$level-v$packVersion/$zipName',
    'size_bytes': size,
    'sha256': sha,
    'min_app_version': minAppVersion,
    'contents': contents,
  });

  stdout.writeln('  -> packs_$lang/$zipName '
      '(${_human(size)}, ${included.length} files, sha256 $sha)');
  await stage.delete(recursive: true);
}
