/// Every command the driver can run. A new handler file is one line here.
/// Mirrors `handlers/all.dart`.
let yamlAllHandlers: [String: YamlHandler] = mergeYamlHandlers([
    yamlActionHandlers,
    yamlCaptureHandlers,
    yamlCoreHandlers,
    yamlDebugHandlers,
    yamlExposureHandlers,
    yamlGamificationHandlers,
    yamlHostHandlers,
    yamlImageHandlers,
    yamlNavigationHandlers,
    yamlNetworkHandlers,
    yamlObserveHandlers,
    yamlReelsHandlers,
    yamlSdkHandlers,
    yamlSplashCacheHandlers,
    yamlSplashChromeHandlers,
    yamlSplashHandlers,
    yamlSplashMediaHandlers,
    yamlStoryVideoHandlers,
    yamlUiAssertionHandlers,
    yamlUiHandlers,
])
