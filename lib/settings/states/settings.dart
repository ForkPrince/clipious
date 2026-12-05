import 'dart:convert';

import 'package:awesome_notifications/awesome_notifications.dart';
import 'package:bloc/bloc.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:easy_debounce/easy_debounce.dart';
import 'package:feedback/feedback.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:clipious/l10n/generated/app_localizations.dart';
import 'package:freezed_annotation/freezed_annotation.dart';
import 'package:clipious/app/states/app.dart';
import 'package:clipious/workmanager.dart';
import 'package:locale_names/locale_names.dart';
import 'package:logging/logging.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../globals.dart';
import '../../home/models/db/home_layout.dart';
import '../../player/states/player.dart';
import '../../utils.dart';
import '../../utils/models/country.dart';
import '../models/db/settings.dart';

part 'settings.freezed.dart';

const String subtitleDefaultSize = '14';
const String searchHistoryDefaultLength = '12';
const skipSteps = [5, 10, 15, 20, 30, 60];
const defaultStep = 10;

enum EnableBackGroundNotificationResponse {
  ok,
  notificationsNotAllowed,
  needBatteryOptimization;
}

var _log = Logger('SettingsController');

class SettingsCubit extends Cubit<SettingsState> {
  final AppCubit appCubit;
  Future<void> _pendingSubtitleSize = Future<void>.value();

  SettingsCubit(super.initialState, this.appCubit) {
    onReady();
  }

  Future<void> onReady() async {
    await getPackageInfo();
    await _getSubscriptionNotification();
  }

  Future<void> toggleSponsorBlock(bool value) async {
    await setSponsorBlock(value);
  }

  Future<void> toggleForceLandscapeFullScreen(bool value) async {
    await setForceLandscapeFullScreen(value);
  }

  Future<void> toggleFillFullscreen(bool value) async {
    await setFillFullscreen(value);
  }

  Future<void> toggleDynamicTheme(bool value) async {
    await setUseDynamicTheme(value);
    updateApp();
  }

  Future<void> toggleDash(bool value) async {
    await setUseDash(value);
  }

  Future<void> toggleProxy(bool value) async {
    await setUseProxy(value);
  }

  Future<void> toggleAutoplayOnLoad(bool value) async {
    await setAutoplayVideoOnLoad(value);
  }

  Future<void> toggleReturnYoutubeDislike(bool value) async {
    await setUseReturnYoutubeDislike(value);
  }

  Future<void> toggleSearchHistory(bool value) async {
    await setUseSearchHistory(value);
    if (!value) {
      await db.clearSearchHistory();
    }
  }

  Future<void> toggleRememberPlaybackSpeed(bool value) async {
    await setRememberPlayBackSpeed(value);
  }

  Future<void> selectOnOpen(int index) async {
    await setOnOpen(index);
  }

  Future<void> selectCountry(String selected) async {
    setCountry(countryCodes.firstWhere((element) => element.name == selected,
        orElse: () => state.country));
  }

  void serverChanged() {
    emit(state.copyWith());
  }

  Future<void> toggleSslVerification(bool value) async {
    await setSkipSslVerification(value);
  }

  Future<void> getPackageInfo() async {
    emit(state.copyWith(packageInfo: packageInfo!));
  }

  Future<void> toggleBlackBackground(bool value) async {
    await setBlackBackground(value);
    appCubit.rebuildApp();
  }

  Future<void> changeSkipStep({required bool increase}) async {
    int index = skipSteps.indexOf(state.skipStep);
    if (increase) {
      if (index < skipSteps.length - 1) {
        await setSkipStep(skipSteps[index + 1]);
      }
    } else {
      if (index > 0) {
        await setSkipStep(skipSteps[index - 1]);
      }
    }
  }

  Future<void> changeSubtitleSize({required bool increase}) =>
      _updateSubtitleSize((current) =>
          increase ? current + 1 : (current - 1).clamp(1.0, double.infinity));

  Future<void> setSubtitleSize(int value) =>
      _updateSubtitleSize((_) => value < 1 ? 1 : value.toDouble());

  Future<void> toggleRememberSubtitles(bool value) async {
    await setRememberSubtitles(value);
  }

  Future<void> changeSearchHistoryLimit({required bool increase}) async {
    if (increase) {
      if (state.searchHistoryLimit < 30) {
        await setSearchHistoryLimit(state.searchHistoryLimit + 1);
      }
    } else {
      if (state.searchHistoryLimit > 1) {
        await setSearchHistoryLimit(state.searchHistoryLimit - 1);
      }
    }
    if (!increase) {
      await db.clearExcessSearchHistory();
    }
  }

  Future<void> setHistoryLimit(int value) async {
    if (value > 30) return;
    final limit = value < 1 ? 1 : value;
    final previousLimit = state.searchHistoryLimit;
    await setSearchHistoryLimit(limit);

    if (limit < previousLimit) {
      await db.clearExcessSearchHistory();
    }
  }

  String getThemeLabel(AppLocalizations locals, ThemeMode theme) {
    switch (theme) {
      case ThemeMode.dark:
        return locals.themeDark;
      case ThemeMode.light:
        return locals.themeLight;
      case ThemeMode.system:
        return locals.followSystem;
    }
  }

  Future<void> setThemeMode(ThemeMode? theme) async {
    if (theme != null) {
      await _setThemeMode(theme);
    }
    updateApp();
  }

  Future<void> setLocale(
      List<Locale> locals, List<String> localStrings, String? locale) async {
    if (locale == null) {
      await db.deleteSetting(localeSettingName);
      _setLocale(null);
    } else {
      var selectedIndex = localStrings.indexOf(locale);

      Locale selectedLocale = locals[selectedIndex];

      String toSave = selectedLocale.languageCode;
      if (selectedLocale.scriptCode != null) {
        toSave += '_${selectedLocale.scriptCode}';
      }

      _setLocale(toSave);
    }
    updateApp();
  }

  void updateApp() {
    appCubit.rebuildApp();
  }

  Future<void> setShuffle(bool b) async {
    await setPlayerShuffleMode(b);
  }

  Future<void> setRepeatMode(PlayerRepeat repeat) async {
    await setPlayerRepeatMode(repeat);
  }

  void toggleShuffle() {
    setShuffle(!state.playerShuffleMode);
  }

  void setNextRepeatMode() {
    switch (state.playerRepeatMode) {
      case PlayerRepeat.noRepeat:
        setRepeatMode(PlayerRepeat.repeatAll);
        break;
      case PlayerRepeat.repeatAll:
        setRepeatMode(PlayerRepeat.repeatOne);
        break;
      case PlayerRepeat.repeatOne:
        setRepeatMode(PlayerRepeat.noRepeat);
        break;
    }
  }

  Future<void> setLastSubtitle(String s) async {
    await setLastSubtitles(s);
  }

  String? getLocaleDisplayName() {
    List<String>? localeString = state.locale?.split('_');
    Locale? l = localeString != null
        ? Locale.fromSubtags(
            languageCode: localeString[0],
            scriptCode: localeString.length >= 2 ? localeString[1] : null)
        : null;

    return l?.nativeDisplayLanguageScript;
  }

  Future<EnableBackGroundNotificationResponse> setBackgroundNotifications(
      bool b) async {
    if (!b) {
      await stopTasks();
      await _setBackgroundNotifications(b);
    } else {
      var isAllowed = await AwesomeNotifications().isNotificationAllowed();
      if (!isAllowed) {
        var allowed =
            await AwesomeNotifications().requestPermissionToSendNotifications();
        if (!allowed) {
          return EnableBackGroundNotificationResponse.notificationsNotAllowed;
        }
      }

      await _setBackgroundNotifications(b);
      await configureBackgroundService(this);
      await setupTasks(this);
      return EnableBackGroundNotificationResponse.ok;
    }

    return EnableBackGroundNotificationResponse.ok;
  }

  Future<void> setBackgroundCheckFrequency(int i) async {
    if (i > 0 && i <= 24) {
      await setBackgroundNotificationFrequency(i);
      EasyDebounce.debounce(
          'restarting-background-service', const Duration(seconds: 2), () {
        setupTasks(this);
      });
    }
  }

  void copySettingsAsJson(BuildContext context) {
    var encoder = const JsonEncoder.withIndent('    ');
    String json = encoder.convert(state.settings);
    Clipboard.setData(ClipboardData(text: json));
  }

  Future<void> saveSetting(SettingsValue settings) async {
    await db.saveSetting(settings);
    var newSettings = Map<String, SettingsValue>.from(state.settings);
    newSettings[settings.name] = settings;
    emit(state.copyWith(settings: newSettings));
  }

  Future<void> setSponsorBlock(bool b) async => await _set(useSponsorBlock, b);

  Future<void> setOnOpen(int i) async => await _set(onOpenSettingName, i);

  Future<void> setUseProxy(bool b) async => await _set(useProxySettingName, b);

  Future<void> setBlackBackground(bool b) async =>
      await _set(blackBackgroundSettingName, b);

  Future<void> setRememberSubtitles(bool b) async =>
      await _set(rememberLastSubtitle, b);

  Future<void> setRememberPlayBackSpeed(bool b) async =>
      await _set(remeberPlaybackSpeed, b);

  Future<void> setFillFullscreen(bool b) async => await _set(fillFullScreen, b);

  Future<void> setForceTvUi(bool b) async =>
      await _set(forceTvUiSettingName, b);

  Future<void> _setLocale(String? s) async {
    await _set(localeSettingName, s);
    await fileDb.setLocale(s);
  }

  Future<void> setSearchHistoryLimit(int b) async =>
      await _set(searchHistoryLimitSettingName, b);

  Future<void> setLastSpeed(double d) async =>
      await _set(lastSpeedSettingName, d);

  Future<void> setPlayerShuffleMode(bool b) async =>
      await _set(playerShuffle, b);

  Future<void> setPlayerRepeatMode(PlayerRepeat repeatMode) async =>
      await _set(playerRepeat, PlayerRepeat.values.indexOf(repeatMode));

  Future<void> setLastSubtitles(String s) async => await _set(lastSubtitle, s);

  Future<void> setPlayRecommendedNext(bool b) async =>
      await _set(playRecommendedNextSettingName, b);

  void setCountry(Country c) {
    String code = countryCodes
        .firstWhere((element) => element.name == c.name,
            orElse: () => state.country)
        .code;
    _set(browsingCountry, code);
  }

  Future<void> setUseDynamicTheme(bool b) async => await _set(dynamicTheme, b);

  Future<void> setUseDash(bool b) async => await _set(useDashSettingName, b);

  Future<void> setAutoplayVideoOnLoad(bool b) async =>
      await _set(playerAutoplayOnLoad, b);

  Future<void> setUseReturnYoutubeDislike(bool b) async =>
      await _set(useReturnYoutubeDislikeSettingName, b);

  Future<void> _updateSubtitleSize(double Function(double) update) {
    Future<void> save() async {
      if (isClosed) return;
      final size = update(state.subtitleSize);
      await _setSubtitleSize(size);
    }

    // All subtitle controls share ordering, including a reopened dialog.
    final saving = _pendingSubtitleSize.then((_) => save());
    _pendingSubtitleSize = saving.catchError((Object _) {});
    return saving;
  }

  Future<void> _setSubtitleSize(double d) async =>
      await _set(subtitleSizeSettingName, d);

  Future<void> setSkipSslVerification(bool b) async =>
      await _set(skipSslVerificationSettingName, b);

  Future<void> setForceLandscapeFullScreen(bool b) async =>
      await _set(lockOrientationFullScreen, b);

  Future<void> _setThemeMode(ThemeMode t) async =>
      await _set(themeModeSettingName, t.name);

  Future<void> setUseSearchHistory(bool b) async =>
      await _set(useSearchHistorySettingName, b);

  Future<void> setAppLayout(List<HomeDataSource> layout) async {
    var layoutToString = layout.map((e) => e.name).join(",");
    await _set(appLayoutSettingName, layoutToString);
  }

  Future<void> setNavigationBarLabelBehavior(
          NavigationDestinationLabelBehavior behavior) async =>
      await _set(navigationBarLabelBehaviorSettingName, behavior.name);

  Future<void> setDistractionFreeMode(bool b) async =>
      await _set(distractionFreeModeSettingName, b);

  Future<void> _setBackgroundNotifications(bool b) async =>
      await _set(backgroundNotificationsSettingName, b);

  Future<void> setBackgroundNotificationFrequency(int i) async =>
      await _set(backgroundCheckFrequency, i);

  Future<void> setSubtitlesBackground(bool b) async =>
      await _set(subtitleBackground, b);

  Future<void> setDearrow(bool b) async => await _set(dearrowSettingName, b);

  Future<void> setDearrowThumbnails(bool b) async =>
      await _set(dearrowThumbnailsSettingName, b);

  Future<void> setDearrowNormalizeTitles(bool b) async =>
      await _set(dearrowNormalizeTitlesSettingName, b);

  Future<void> setSkipStep(int s) async => await _set(skipStepSettingName, s);

  Future<void> setSkipExponentially(bool b) async =>
      await _set(skipExponentialSettingName, b);

  Future<void> setFullscreenOnRotate(bool b) async =>
      await _set(fullScreenOnLandscapeSettingName, b);

  Future<void> setScreenControls(bool b) async =>
      await _set(screenControlsSettingName, b);

  Future<void> setReturnYoutubeDislikeUrl(String url) async =>
      await _set(returnYoutubeDislikeUrlSettingName, url);

  Future<void> _set<T>(String name, T value) async {
    var settings = Map<String, SettingsValue>.from(state.settings);
    if (value == null) {
      await db.deleteSetting(name);
      settings.remove(name);
    } else {
      var settingsValue = SettingsValue(name, value.toString());
      settings[name] = settingsValue;
      await db.saveSetting(settingsValue);
    }

    emit(state.copyWith(settings: settings));
  }

  Future<void> setSubscriptionsNotifications(bool value) async {
    await fileDb.setSubscriptionNotifications(value);
    await _getSubscriptionNotification();
  }

  Future<void> _getSubscriptionNotification() async {
    emit(state.copyWith(
        subscriptionNotifications:
            await fileDb.getSubscriptionNotifications()));
  }

  Future<void> sendFeedBack(UserFeedback feedback) async {
    try {
      appCubit.setGlobalLoading(true);
      final deviceInfo = await DeviceInfoPlugin().androidInfo;
      final androidInfo = deviceInfo.version;

      final firstLine = feedback.text.split('\n')[0];

      String body =
          '**Runtime info:**\n[Device] Manufacturer: ${deviceInfo.manufacturer} / Brand: ${deviceInfo.brand} / Model: ${deviceInfo.model} / Hardware: ${deviceInfo.hardware}';
      body +=
          '\n[Android] Version: ${androidInfo.release}.${androidInfo.incremental} (${androidInfo.codename})';
      body +=
          '\n[Clipious] Version: ${state.packageInfo.version} Build: ${state.packageInfo.buildNumber}';

      body += '\n\n\n**Feedback:**\n${feedback.text}\n\n\n';

      String screenshotUrl =
          await service.uploadImageToImgur(base64Encode(feedback.screenshot));
      body += '\n**Screenshot:**\n![app screenshot]($screenshotUrl)';

      final url =
          'https://github.com/lamarios/clipious/issues/new?title=${Uri.encodeComponent('[App Feedback] $firstLine')}&body=${Uri.encodeComponent(body)}';
      await launchUrl(Uri.parse(url));
    } catch (err) {
      _log.severe("Issue while submitting feedback", err);
      rethrow;
    } finally {
      appCubit.setGlobalLoading(false);
    }
  }
}

@freezed
sealed class SettingsState with _$SettingsState {
  const factory SettingsState(
      {required Map<String, SettingsValue> settings,
      required PackageInfo packageInfo,
      @Default(false) subscriptionNotifications}) = _SettingsState;

  static SettingsState init() {
    PackageInfo packageInfo =
        PackageInfo(appName: '', packageName: '', version: '', buildNumber: '');
    var allSettings = db.getAllSettings();
    var settings = {for (var s in allSettings) s.name: s};

    return SettingsState(settings: settings, packageInfo: packageInfo);
  }

  //late Map<String, SettingsValue> settings;

  bool get sponsorBlock => _get(useSponsorBlock)?.value == 'true';

  int get onOpen => int.parse(_get(onOpenSettingName)?.value ?? '0');

  bool get useProxy => _get(useProxySettingName)?.value == 'true';

  bool get blackBackground => _get(blackBackgroundSettingName)?.value == 'true';

  bool get rememberSubtitles => _get(rememberLastSubtitle)?.value == 'true';

  bool get rememberPlayBackSpeed => _get(remeberPlaybackSpeed)?.value == 'true';

  bool get fillFullscreen => _get(fillFullScreen)?.value == 'true';

  String? get locale => _get(localeSettingName)?.value;

  int get searchHistoryLimit => int.parse(
      _get(searchHistoryLimitSettingName)?.value ?? searchHistoryDefaultLength);

  double get lastSpeed =>
      double.parse(_get(lastSpeedSettingName)?.value ?? "1.0");

  bool get playerShuffleMode => _get(playerShuffle)?.value == "true";

  PlayerRepeat get playerRepeatMode =>
      PlayerRepeat.values[int.parse(_get(playerRepeat)?.value ?? '0')];

  String get lastSubtitles => _get(lastSubtitle)?.value ?? '';

  bool get playRecommendedNext =>
      _get(playRecommendedNextSettingName)?.value == "true";

  Country get country =>
      getCountryFromCode(_get(browsingCountry)?.value ?? 'US');

  bool get useDynamicTheme => _get(dynamicTheme)?.value == 'true';

  bool get useDash => (_get(useDashSettingName)?.value ?? 'true') == 'true';

  bool get autoplayVideoOnLoad => _get(playerAutoplayOnLoad)?.value == 'true';

  bool get useReturnYoutubeDislike =>
      _get(useReturnYoutubeDislikeSettingName)?.value == 'true';

  String get returnYoutubeDislikeUrl =>
      _get(returnYoutubeDislikeUrlSettingName)?.value ?? '';

  double get subtitleSize =>
      double.parse(_get(subtitleSizeSettingName)?.value ?? subtitleDefaultSize);

  bool get skipSslVerification =>
      _get(skipSslVerificationSettingName)?.value == 'true';

  bool get forceLandscapeFullScreen =>
      _get(lockOrientationFullScreen)?.value == 'true';

  int get skipStep =>
      int.parse(_get(skipStepSettingName)?.value ?? defaultStep.toString());

  bool get skipExponentially =>
      (_get(skipExponentialSettingName)?.value ?? 'true') == 'true';

  ThemeMode get themeMode => ThemeMode.values.firstWhere(
      (element) => element.name == _get(themeModeSettingName)?.value,
      orElse: () => ThemeMode.system);

  bool get useSearchHistory =>
      (_get(useSearchHistorySettingName)?.value ?? 'true') == 'true';

  bool get screenControls =>
      (_get(screenControlsSettingName)?.value ?? 'true') == 'true';

  bool get forceTvUi =>
      (_get(forceTvUiSettingName)?.value ?? 'false') == 'true';

  List<HomeDataSource> get appLayout {
    var savedLayout = _get(appLayoutSettingName)?.value;
    // String? savedLayout;
    var defaultLayout = HomeDataSource.defaultSettings();
    return (savedLayout ?? defaultLayout.map((e) => e.name).join(","))
        .split(',')
        .where((element) => element.isNotEmpty)
        .map((e) =>
            HomeDataSource.values.firstWhere((element) => element.name == e))
        .toList();
  }

  NavigationDestinationLabelBehavior get navigationBarLabelBehavior =>
      NavigationDestinationLabelBehavior.values.firstWhere((e) =>
          e.name ==
          (_get(navigationBarLabelBehaviorSettingName)?.value ??
              NavigationDestinationLabelBehavior.onlyShowSelected.name));

  bool get distractionFreeMode =>
      _get(distractionFreeModeSettingName)?.value == "true";

  bool get backgroundNotifications =>
      _get(backgroundNotificationsSettingName)?.value == 'true';

  int get backgroundNotificationFrequency =>
      int.parse(_get(backgroundCheckFrequency)?.value ?? "1");

  bool get subtitlesBackground => _get(subtitleBackground)?.value == 'true';

  bool get dearrow => _get(dearrowSettingName)?.value == 'true';

  bool get dearrowThumbnails =>
      _get(dearrowThumbnailsSettingName)?.value == 'true';

  bool get dearrowNormalizeTitles =>
      _get(dearrowNormalizeTitlesSettingName)?.value == 'true';

  bool get fullscreenOnRotate =>
      (_get(fullScreenOnLandscapeSettingName)?.value ?? "true") == "true";

  SettingsValue? _get(String settingName) {
    if (settings.containsKey(settingName)) {
      return settings[settingName];
    } else {
      return null;
    }
  }

  const SettingsState._();
}
