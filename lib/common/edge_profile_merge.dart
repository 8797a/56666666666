import 'package:collection/collection.dart';
import 'package:yaml/yaml.dart';
import 'package:yaml_writer/yaml_writer.dart';

import 'proxy_hint.dart';

class EdgeProfileMergeException implements Exception {
  const EdgeProfileMergeException(this.message);

  final String message;

  @override
  String toString() => message;
}

class EdgeProfileSource {
  const EdgeProfileSource({required this.name, required this.content});

  final String name;
  final String content;
}

class EdgeProfileMergeResult {
  const EdgeProfileMergeResult({
    required this.content,
    required this.proxyCount,
    required this.groupCount,
    this.warnings = const [],
  });

  final String content;
  final int proxyCount;
  final int groupCount;
  final List<String> warnings;
}

const _reservedProxyNames = {
  'DIRECT',
  'REJECT',
  'REJECT-DROP',
  'PASS',
  'COMPATIBLE',
  'GLOBAL',
};

void validateEdgeProfileSource(EdgeProfileSource source) {
  _ParsedProfile.parse(source);
}

EdgeProfileMergeResult mergeEdgeProfiles(List<EdgeProfileSource> sources) {
  if (sources.isEmpty) {
    throw const EdgeProfileMergeException('No edge profiles were provided.');
  }

  final parsedSources = sources.map(_ParsedProfile.parse).toList();
  if (parsedSources.length == 1) {
    final parsed = parsedSources.single;
    final config = _withGlobalOnly(parsed.config);
    return EdgeProfileMergeResult(
      content: YamlWriter().convert(config),
      proxyCount: parsed.proxies.length,
      groupCount: 0,
    );
  }

  final config = _deepCopyMap(parsedSources.first.config);
  final warnings = <String>[];
  final allProxies = <Map<String, Object?>>[];
  final usedProxyNames = <String>{..._reservedProxyNames};
  final proxyNameMaps = <Map<String, String>>[];

  for (final parsed in parsedSources) {
    final nameMap = <String, String>{};
    for (final proxy in parsed.proxies) {
      final oldName = _asString(proxy['name']);
      final newName = _makeUniqueProxyName(
        oldName,
        parsed.source.name,
        usedProxyNames,
      );
      final proxyCopy = _deepCopyMap(proxy);
      proxyCopy['name'] = newName;
      allProxies.add(proxyCopy);
      if (oldName.isNotEmpty) {
        nameMap.putIfAbsent(oldName, () => newName);
      }
    }
    proxyNameMaps.add(nameMap);
  }

  final groupsByName = <String, Map<String, Object?>>{};
  final groupOrder = <String>[];
  for (var index = 0; index < parsedSources.length; index++) {
    final parsed = parsedSources[index];
    final nameMap = proxyNameMaps[index];
    for (final group in parsed.proxyGroups) {
      final mappedGroup = _mapGroupReferences(group, nameMap);
      final groupName = _asString(mappedGroup['name']);
      if (groupName.isEmpty) {
        warnings.add('Skipped a proxy group without a name.');
        continue;
      }
      final existing = groupsByName[groupName];
      if (existing == null) {
        groupsByName[groupName] = mappedGroup;
        groupOrder.add(groupName);
      } else {
        _mergeGroup(existing, mappedGroup);
      }
    }
  }

  _mergeProviders(config, parsedSources, warnings);

  var rules = config['rules'];
  var rulesSourceIndex = 0;
  if (rules is! List || rules.isEmpty) {
    for (var index = 0; index < parsedSources.length; index++) {
      final sourceRules = parsedSources[index].config['rules'];
      if (sourceRules is List && sourceRules.isNotEmpty) {
        rules = _deepCopyValue(sourceRules);
        rulesSourceIndex = index;
        break;
      }
    }
  }
  if (rules is List) {
    config['rules'] = _rewriteRuleTargets(
      rules,
      proxyNameMaps[rulesSourceIndex],
    );
  }

  final referencedProxyNames = <String>{};
  for (final groupName in groupOrder) {
    final proxies = groupsByName[groupName]?['proxies'];
    if (proxies is List) {
      referencedProxyNames.addAll(proxies.map((item) => item.toString()));
    }
  }
  final unreferencedProxyNames = allProxies
      .map((proxy) => _asString(proxy['name']))
      .where((name) => !referencedProxyNames.contains(name))
      .toList();
  if (unreferencedProxyNames.isNotEmpty) {
    final primaryGroupName = groupOrder.firstWhereOrNull((name) {
      final group = groupsByName[name];
      return group != null &&
          _asString(group['type']) == 'select' &&
          group['proxies'] is List;
    });
    if (primaryGroupName != null) {
      final proxies = (groupsByName[primaryGroupName]!['proxies'] as List)
          .toList();
      for (final name in unreferencedProxyNames) {
        if (!proxies.contains(name)) {
          proxies.add(name);
        }
      }
      groupsByName[primaryGroupName]!['proxies'] = proxies;
    } else {
      var fallbackGroupName = '⚡ 全部节点';
      var suffix = 2;
      while (groupsByName.containsKey(fallbackGroupName)) {
        fallbackGroupName = '⚡ 全部节点 $suffix';
        suffix++;
      }
      groupsByName[fallbackGroupName] = {
        'name': fallbackGroupName,
        'type': 'select',
        'proxies': [...unreferencedProxyNames, 'DIRECT'],
      };
      groupOrder.add(fallbackGroupName);
    }
  }

  config['proxies'] = allProxies;
  config['proxy-groups'] = groupOrder
      .map((name) => groupsByName[name])
      .nonNulls
      .toList();
  final normalizedConfig = _withGlobalOnly(config);

  return EdgeProfileMergeResult(
    content: YamlWriter().convert(normalizedConfig),
    proxyCount: allProxies.length,
    groupCount: 0,
    warnings: warnings,
  );
}

Map<String, Object?> _withGlobalOnly(Map<String, Object?> config) {
  final normalized = _deepCopyMap(config);
  normalized.remove('proxy-groups');
  normalized.remove('sub-rules');
  normalized['mode'] = 'global';
  normalized['rules'] = ['MATCH,GLOBAL'];
  return normalized;
}

class _ParsedProfile {
  const _ParsedProfile({
    required this.source,
    required this.config,
    required this.proxies,
    required this.proxyGroups,
  });

  final EdgeProfileSource source;
  final Map<String, Object?> config;
  final List<Map<String, Object?>> proxies;
  final List<Map<String, Object?>> proxyGroups;

  factory _ParsedProfile.parse(EdgeProfileSource source) {
    final Object? decoded;
    try {
      decoded = loadYaml(source.content);
    } on YamlException catch (error) {
      throw EdgeProfileMergeException(
        'Edge "${source.name}" returned invalid YAML: ${error.message}',
      );
    }
    final config = _asStringMap(decoded);
    if (config == null) {
      throw EdgeProfileMergeException(
        'Edge "${source.name}" did not return a Clash configuration.',
      );
    }

    final proxiesRaw = config['proxies'];
    if (proxiesRaw is! List || proxiesRaw.isEmpty) {
      throw EdgeProfileMergeException(
        'Edge "${source.name}" returned no proxy nodes.',
      );
    }
    final proxies = <Map<String, Object?>>[];
    final realProxiesRaw = <Object?>[];
    for (final item in proxiesRaw) {
      final proxy = _asStringMap(item);
      if (proxy == null || _asString(proxy['name']).isEmpty) {
        throw EdgeProfileMergeException(
          'Edge "${source.name}" contains an invalid proxy node.',
        );
      }
      if (isProxyHintName(_asString(proxy['name']))) {
        continue;
      }
      proxies.add(proxy);
      realProxiesRaw.add(item);
    }
    if (proxies.isEmpty) {
      throw EdgeProfileMergeException(
        'Edge "${source.name}" returned no usable proxy nodes.',
      );
    }
    config['proxies'] = realProxiesRaw;

    final groupsRaw = config['proxy-groups'];
    final groups = <Map<String, Object?>>[];
    if (groupsRaw != null) {
      if (groupsRaw is! List) {
        throw EdgeProfileMergeException(
          'Edge "${source.name}" contains invalid proxy groups.',
        );
      }
      for (final item in groupsRaw) {
        final group = _asStringMap(item);
        if (group == null || _asString(group['name']).isEmpty) {
          throw EdgeProfileMergeException(
            'Edge "${source.name}" contains an invalid proxy group.',
          );
        }
        groups.add(group);
      }
    }

    return _ParsedProfile(
      source: source,
      config: config,
      proxies: proxies,
      proxyGroups: groups,
    );
  }
}

Map<String, Object?> _mapGroupReferences(
  Map<String, Object?> group,
  Map<String, String> nameMap,
) {
  final result = _deepCopyMap(group);
  final proxies = result['proxies'];
  if (proxies is List) {
    result['proxies'] = proxies.map((item) {
      final name = item.toString();
      return nameMap[name] ?? name;
    }).toList();
  }
  return result;
}

void _mergeGroup(Map<String, Object?> target, Map<String, Object?> source) {
  for (final key in ['proxies', 'use']) {
    final sourceList = source[key];
    if (sourceList is! List) continue;
    final targetList = target[key];
    if (targetList is List) {
      for (final item in sourceList) {
        if (!targetList.contains(item)) {
          targetList.add(item);
        }
      }
    } else {
      target[key] = _deepCopyValue(sourceList);
    }
  }
}

void _mergeProviders(
  Map<String, Object?> target,
  List<_ParsedProfile> sources,
  List<String> warnings,
) {
  for (final key in ['proxy-providers', 'rule-providers']) {
    final merged = <String, Object?>{};
    final targetValue = target[key];
    if (targetValue is Map) {
      merged.addAll(_deepCopyMap(targetValue));
    }
    for (final source in sources) {
      final providers = _asStringMap(source.config[key]);
      if (providers == null) continue;
      for (final entry in providers.entries) {
        if (merged.containsKey(entry.key)) {
          warnings.add('Kept the first "${entry.key}" entry from $key.');
          continue;
        }
        merged[entry.key] = entry.value;
      }
    }
    if (merged.isNotEmpty) {
      target[key] = merged;
    }
  }
}

List<Object?> _rewriteRuleTargets(
  List<Object?> rules,
  Map<String, String> nameMap,
) {
  return rules.map((rule) {
    if (rule is! String) return rule;
    final parts = rule.split(',');
    final type = parts.first.trim().toUpperCase();
    final targetIndex = type == 'MATCH' || type == 'FINAL' ? 1 : 2;
    if (parts.length <= targetIndex) return rule;
    final rawTarget = parts[targetIndex];
    final target = rawTarget.trim();
    final mapped = nameMap[target];
    if (mapped == null || mapped == target) return rule;
    parts[targetIndex] = rawTarget.replaceFirst(target, mapped);
    return parts.join(',');
  }).toList();
}

String _makeUniqueProxyName(
  String originalName,
  String sourceName,
  Set<String> usedNames,
) {
  final baseName = originalName.trim().isEmpty
      ? sourceName.trim().isEmpty
            ? 'Edge Node'
            : sourceName.trim()
      : originalName.trim();
  if (!usedNames.contains(baseName)) {
    usedNames.add(baseName);
    return baseName;
  }

  final suffix = sourceName.trim().isEmpty ? 'Edge' : sourceName.trim();
  var candidate = '$baseName · $suffix';
  var index = 2;
  while (usedNames.contains(candidate)) {
    candidate = '$baseName · $suffix $index';
    index++;
  }
  usedNames.add(candidate);
  return candidate;
}

Map<String, Object?>? _asStringMap(Object? value) {
  if (value is! Map) return null;
  final result = <String, Object?>{};
  for (final entry in value.entries) {
    result[entry.key.toString()] = _deepCopyValue(entry.value);
  }
  return result;
}

Map<String, Object?> _deepCopyMap(Map<dynamic, dynamic> value) {
  final result = <String, Object?>{};
  for (final entry in value.entries) {
    result[entry.key.toString()] = _deepCopyValue(entry.value);
  }
  return result;
}

Object? _deepCopyValue(Object? value) {
  if (value is Map) {
    return _deepCopyMap(value);
  }
  if (value is List) {
    return value.map(_deepCopyValue).toList();
  }
  return value;
}

String _asString(Object? value) => value?.toString().trim() ?? '';
