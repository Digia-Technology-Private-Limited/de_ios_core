/// The gamification commands (`commands-gamification.yaml`). The iOS game runs a real `WKWebView` on the cached
/// skin (design §7.2 of `ai_docs/yaml/gamification-yaml-test-design.md`).
let yamlGamificationHandlers: [String: YamlHandler] = [
    "mockSkin": unsupported("mockSkin is not implemented yet"),
    "skinPage": unsupported("skinPage is not implemented yet"),
    "skinSend": unsupported("skinSend is not implemented yet"),
    "assertSkin": unsupported("assertSkin is not implemented yet"),
    "assertGame": unsupported("assertGame is not implemented yet"),
    "assertSkinCache": unsupported("assertSkinCache is not implemented yet"),
    "seedSkinCache": unsupported("seedSkinCache is not implemented yet"),
    "setGameDevice": unsupported("setGameDevice is not implemented yet"),
    "emitMotionSample": unsupported("emitMotionSample is not implemented yet"),
    "assertGameSensors": unsupported("assertGameSensors is not implemented yet"),
    "assertGamePrewarm": unsupported("assertGamePrewarm is not implemented yet"),
    "emitMemoryWarning": unsupported("emitMemoryWarning is not implemented yet"),
    "openRewards": unsupported("openRewards is not implemented yet"),
    "mockRewardsPage": unsupported("mockRewardsPage is not implemented yet"),
    "rewardsPageSend": unsupported("rewardsPageSend is not implemented yet"),
    "assertRewardsPage": unsupported("assertRewardsPage is not implemented yet"),
]
