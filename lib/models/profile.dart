import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/controller.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:freezed_annotation/freezed_annotation.dart';

import 'clash_config.dart';
import 'edge_subscription.dart';
import 'state.dart';

part 'generated/profile.freezed.dart';
part 'generated/profile.g.dart';

@freezed
abstract class SubscriptionInfo with _$SubscriptionInfo {
  const factory SubscriptionInfo({
    @Default(0) int upload,
    @Default(0) int download,
    @Default(0) int total,
    @Default(0) int expire,
    @Default(0) int dailyTraffic,
    @Default(0) int serverTime,
    @Default('') String planName,
  }) = _SubscriptionInfo;

  factory SubscriptionInfo.fromJson(Map<String, Object?> json) =>
      _$SubscriptionInfoFromJson(json);

  factory SubscriptionInfo.formHString(String? info) {
    if (info == null) return const SubscriptionInfo();
    final list = info.split(';');
    Map<String, int?> map = {};
    for (final i in list) {
      final keyValue = i.trim().split('=');
      map[keyValue[0]] = int.tryParse(keyValue[1]);
    }
    return SubscriptionInfo(
      upload: map['upload'] ?? 0,
      download: map['download'] ?? 0,
      total: map['total'] ?? 0,
      expire: map['expire'] ?? 0,
    );
  }

  factory SubscriptionInfo.fromHeaders({
    required String? userinfo,
    required String? planName,
    required String? dailyTraffic,
    required String? totalTraffic,
    required String? serverTime,
  }) {
    final info = SubscriptionInfo.formHString(userinfo);
    return info.copyWith(
      planName: Uri.decodeComponent(planName ?? ''),
      dailyTraffic: int.tryParse(dailyTraffic ?? '') ?? 0,
      total: int.tryParse(totalTraffic ?? '') ?? info.total,
      serverTime: int.tryParse(serverTime ?? '') ?? 0,
    );
  }
}

@freezed
abstract class Profile with _$Profile {
  const factory Profile({
    required int id,
    @Default('') String label,
    String? currentGroupName,
    @Default('') String url,
    DateTime? lastUpdateDate,
    required Duration autoUpdateDuration,
    SubscriptionInfo? subscriptionInfo,
    @Default(true) bool autoUpdate,
    @Default({}) Map<String, String> selectedMap,
    @Default({}) Set<String> unfoldSet,
    @Default(OverwriteType.standard) OverwriteType overwriteType,
    int? scriptId,
    int? order,
  }) = _Profile;

  factory Profile.fromJson(Map<String, Object?> json) =>
      _$ProfileFromJson(json);

  factory Profile.normal({String? label, String url = ''}) {
    final id = snowflake.id;
    return Profile(
      label: label ?? '',
      url: url,
      id: id,
      autoUpdateDuration: defaultUpdateDuration,
    );
  }
}

@freezed
abstract class ProfileRuleLink with _$ProfileRuleLink {
  const factory ProfileRuleLink({
    int? profileId,
    required int ruleId,
    RuleScene? scene,
    String? order,
  }) = _ProfileRuleLink;
}

extension ProfileRuleLinkExt on ProfileRuleLink {
  String get key {
    final splits = <String?>[
      profileId?.toString(),
      ruleId.toString(),
      scene?.name,
    ];
    return splits.where((item) => item != null).join('_');
  }
}

// @freezed
// abstract class Overwrite with _$Overwrite {
//   const factory Overwrite({
//     @Default(OverwriteType.standard) OverwriteType type,
//     @Default(StandardOverwrite()) StandardOverwrite standardOverwrite,
//     @Default(ScriptOverwrite()) ScriptOverwrite scriptOverwrite,
//   }) = _Overwrite;
//
//   factory Overwrite.fromJson(Map<String, Object?> json) =>
//       _$OverwriteFromJson(json);
// }

@freezed
abstract class StandardOverwrite with _$StandardOverwrite {
  const factory StandardOverwrite({
    @Default([]) List<Rule> addedRules,
    @Default([]) List<int> disabledRuleIds,
  }) = _StandardOverwrite;

  factory StandardOverwrite.fromJson(Map<String, Object?> json) =>
      _$StandardOverwriteFromJson(json);
}

@freezed
abstract class ScriptOverwrite with _$ScriptOverwrite {
  const factory ScriptOverwrite({int? scriptId}) = _ScriptOverwrite;

  factory ScriptOverwrite.fromJson(Map<String, Object?> json) =>
      _$ScriptOverwriteFromJson(json);
}

extension ProfilesExt on List<Profile> {
  Profile? getProfile(int? profileId) {
    final index = indexWhere((profile) => profile.id == profileId);
    return index == -1 ? null : this[index];
  }

  String _getLabel(String label, int id) {
    final realLabel = label.takeFirstValid([id.toString()]);
    final hasDup =
        indexWhere(
          (element) => element.label == realLabel && element.id != id,
        ) !=
        -1;
    if (hasDup) {
      return _getLabel(utils.getOverwriteLabel(realLabel), id);
    } else {
      return label;
    }
  }

  VM2<List<Profile>, Profile> copyAndAddProfile(Profile profile) {
    final List<Profile> profilesTemp = List.from(this);
    final index = profilesTemp.indexWhere(
      (element) => element.id == profile.id,
    );
    final updateProfile = profile.copyWith(
      label: _getLabel(profile.label, profile.id),
    );
    if (index == -1) {
      profilesTemp.add(updateProfile);
    } else {
      profilesTemp[index] = updateProfile;
    }
    return VM2(profilesTemp, updateProfile);
  }
}

extension ProfileExtension on Profile {
  ProfileType get type =>
      url.isEmpty == true ? ProfileType.file : ProfileType.url;

  bool get realAutoUpdate => url.isEmpty == true ? false : autoUpdate;

  String get realLabel => label.takeFirstValid([id.toString()]);

  String get fileName => '$id.yaml';

  String get updatingKey => 'profile_$id';

  Future<Profile?> checkAndUpdateAndCopy() async {
    final mFile = await _getFile(false);
    final isExists = await mFile.exists();
    if (isExists || url.isEmpty) {
      return null;
    }
    return update();
  }

  Future<File> _getFile([bool autoCreate = true]) async {
    final path = await appPath.getProfilePath(id.toString());
    final file = File(path);
    final isExists = await file.exists();
    if (!isExists && autoCreate) {
      return await file.create(recursive: true);
    }
    return file;
    // final oldPath = await appPath.getProfilePath(id);
    // final newPath = await appPath.getProfilePath(fileName);
    // final oldFile = oldPath == newPath ? null : File(oldPath);
    // final oldIsExists = await oldFile?.exists() ?? false;
    // if (oldIsExists) {
    //   return await oldFile!.rename(newPath);
    // }
    // final file = File(newPath);
    // final isExists = await file.exists();
    // if (!isExists && autoCreate) {
    //   return await file.create(recursive: true);
    // }
    // return file;
  }

  Future<File> get file async {
    return _getFile();
  }

  Future<Profile> update() async {
    final response = await request.getFileResponseForUrl(url);
    final responseData = response.data ?? Uint8List(0);
    if (responseData.isEmpty) {
      throw 'Subscription server returned an empty response.';
    }
    final body = utf8.decode(responseData, allowMalformed: true);
    if (EdgeSubscriptionManifest.looksLikeJson(
      body,
      response.headers.value('content-type'),
    )) {
      return await _updateFromEdgeSubscription(
        body,
        Uri.tryParse(url)?.queryParameters['token'],
      );
    }
    if (body.trimLeft().startsWith('<')) {
      throw 'Subscription server returned an HTML page instead of a Clash configuration.';
    }
    final disposition = response.headers.value('content-disposition');
    final userinfo = response.headers.value('subscription-userinfo');
    final subscriptionInfo = SubscriptionInfo.fromHeaders(
      userinfo: userinfo,
      planName: response.headers.value('x-plan-name'),
      dailyTraffic: response.headers.value('x-plan-daily-traffic'),
      totalTraffic: response.headers.value('x-plan-total-traffic'),
      serverTime: response.headers.value('x-plan-server-time'),
    );
    await planLimitController.saveFromSubscriptionInfo(
      subscriptionInfo,
      profileId: id,
    );
    return await copyWith(
      label: label.takeFirstValid([
        utils.getFileNameForDisposition(disposition),
        id.toString(),
      ]),
      subscriptionInfo: subscriptionInfo,
    ).saveFile(responseData);
  }

  Future<Profile> _updateFromEdgeSubscription(
    String body,
    String? token,
  ) async {
    final manifest = EdgeSubscriptionManifest.fromResponseText(
      body,
      token: token,
    );
    final subscriptionInfo = SubscriptionInfo(
      total: manifest.totalTrafficBytes,
      expire: manifest.planExpireAt,
      dailyTraffic: manifest.dailyTrafficBytes,
      serverTime: manifest.issuedAt,
      planName: manifest.planName.takeFirstValid([manifest.profileTitle]),
    );
    final sources = await _fetchEdgeProfiles(manifest.edges);
    final merged = mergeEdgeProfiles(sources);
    for (final warning in merged.warnings) {
      commonPrint.log(warning, logLevel: LogLevel.warning);
    }
    // 客户端本机优选：按节点名里的国家代码，换成同国家延迟最低的入口
    final optimized = await optimizeEdgeProfile(merged.content);
    for (final line in optimized.logs) {
      commonPrint.log(line, logLevel: LogLevel.info);
    }
    await planLimitController.saveFromSubscriptionInfo(
      subscriptionInfo,
      profileId: id,
    );
    final updateDuration = manifest.profileUpdateIntervalHours > 0
        ? Duration(hours: manifest.profileUpdateIntervalHours)
        : autoUpdateDuration;
    return await copyWith(
      label: label.takeFirstValid([manifest.profileTitle, id.toString()]),
      subscriptionInfo: subscriptionInfo,
      autoUpdateDuration: updateDuration,
    ).saveFile(Uint8List.fromList(utf8.encode(optimized.content)));
  }

  Future<List<EdgeProfileSource>> _fetchEdgeProfiles(
    List<EdgeSubscriptionEndpoint> edges,
  ) async {
    final results = await Future.wait(
      edges.map((edge) async {
        try {
          final response = await request.getEdgeProfileResponse(edge.url);
          final bytes = response.data;
          if (bytes == null || bytes.isEmpty) {
            return _EdgeFetchResult.failure(edge.label, 'empty response');
          }
          final source = EdgeProfileSource(
            name: edge.label,
            content: utf8.decode(bytes, allowMalformed: true),
          );
          validateEdgeProfileSource(source);
          return _EdgeFetchResult.success(source);
        } catch (e) {
          return _EdgeFetchResult.failure(edge.label, e.toString());
        }
      }),
    );
    final sources = results
        .where((result) => result.source != null)
        .map((result) => result.source!)
        .toList();
    final failures = results.where((result) => result.error != null).toList();
    for (final failure in failures) {
      commonPrint.log(
        'Edge "${failure.name}" failed: ${failure.error}',
        logLevel: LogLevel.warning,
      );
    }
    if (sources.isEmpty) {
      final details = failures
          .map((failure) => '- ${failure.name}: ${failure.error}')
          .join('\n');
      throw details.isEmpty
          ? 'All edge endpoints failed.'
          : 'All edge endpoints failed.\n$details';
    }
    return sources;
  }

  Future<Profile> saveFile(Uint8List bytes) async {
    final message = await coreController.validateConfigWithData(
      utf8.decode(bytes),
    );
    if (message.isNotEmpty) {
      throw message;
    }
    final mFile = await file;
    await writeEncryptedProfileFile(mFile, bytes);
    return copyWith(lastUpdateDate: DateTime.now());
  }

  Future<Profile> saveFileWithPath(String path) async {
    final bytes = await File(path).readAsBytes();
    final message = await coreController.validateConfigWithData(
      utf8.decode(bytes),
    );
    if (message.isNotEmpty) {
      throw message;
    }
    final mFile = await file;
    await writeEncryptedProfileFile(mFile, Uint8List.fromList(bytes));
    return copyWith(lastUpdateDate: DateTime.now());
  }
}

class _EdgeFetchResult {
  const _EdgeFetchResult._({required this.name, this.source, this.error});

  factory _EdgeFetchResult.success(EdgeProfileSource source) {
    return _EdgeFetchResult._(name: source.name, source: source);
  }

  factory _EdgeFetchResult.failure(String name, String error) {
    return _EdgeFetchResult._(name: name, error: error);
  }

  final String name;
  final EdgeProfileSource? source;
  final String? error;
}
