# Digia Engage SDK for iOS

[Digia Engage](https://www.digia.tech/) lets you publish in-app campaigns from the dashboard. For example, you can show a guide beside the checkout button or run a survey after a purchase.

Your app reports screens and events and provides space for inline content. You can then change the design, audience and timing of a campaign without releasing a new app version.

[Developer guides](https://www.digia.tech/docs/developer/) · [Dashboard](https://app.digia.tech/) · [Support](mailto:admin@digia.tech)

## Requirements

Swift 6 and Xcode 16 or later. The SDK links on iOS 15 and 16. Campaigns appear on iOS 17 or later.

## Installation

**Swift Package Manager**

Add the package to `Package.swift`.

```swift
dependencies: [
    .package(
        url: "https://github.com/Digia-Technology-Private-Limited/digia_engage_iOS.git",
        from: "4.8.0"
    ),
]
```

Then add `DigiaEngage` as a target dependency.

```swift
.target(
    name: "YourTarget",
    dependencies: [
        .product(name: "DigiaEngage", package: "digia_engage_ios"),
    ]
)
```

Or add it directly in Xcode via **File → Add Package Dependencies** and enter the repository URL.

**CocoaPods**

Add the [Digia spec repo](https://www.digia.tech/docs/developer/reference/ios-spec-repo/) before the public source at the top of your `Podfile`.

```ruby
source 'https://github.com/Digia-Technology-Private-Limited/digia-podspecs.git'
source 'https://cdn.cocoapods.org/'
```

Inside your app target, add `pod 'DigiaEngage', '~> 4.8.0'`. Run `pod install --repo-update`.

## Quick start

### Initialize the SDK

Copy the API key for your environment from the Digia dashboard. Initialize the SDK once when the app starts.

Call this from an async startup task and handle any initialization error in your app.

```swift
import DigiaEngage

try await Digia.initialize(DigiaConfig(apiKey: "YOUR_API_KEY"))
```

### Add the campaign host

Wrap your root SwiftUI view in `DigiaHost`. For UIKit, use `DigiaHostViewController` as the window’s root controller.

```swift
DigiaHost { ContentView() }
```

### Report screens and events

Report `Home` when the screen becomes visible. Skip this call if your navigation integration already reports the screen.

```swift
Digia.setCurrentScreen(name: "Home")
```

When a shopper adds a product to the cart, send the event with the item ID. Use the same event name in the campaign trigger.

```swift
Digia.trackEvent(name: "added_to_cart", properties: ["item_id": "sku-123"])
```

## Identity and rewards

### Identify a user

After login, pass the same user ID your backend uses. If verification is enabled, generate `userHash` on your server. Keep the signing secret out of your app. You can omit the hash when verification is off.

```swift
Digia.setUserId("user-123", userHash: userHash)
Digia.setUserAttributes(["plan": "gold"])
```

The SDK remembers the user across launches. After initialization, calling `setUserId` again for the same ID keeps the saved hash unless you supply a new one.

Clear the user on logout.

```swift
Digia.clearUserId()
```

### Open rewards

Call this from your rewards button while the user is signed in.

```swift
Digia.openRewards()
```

If your app handles incoming links, pass the link to `Digia.handleDeepLink(url, from: presenter)`. Continue with your own router when the SDK returns `false`.

## Inline content and guides

### Add a slot

Place a slot where a banner should appear on the home screen. Set the campaign’s placement key to `home_top`.

```swift
DigiaSlot("home_top")
```

### Anchor a guide

Wrap the checkout button and use `cart_checkout_button` as the guide step’s anchor key.

```swift
DigiaAnchor(anchorKey: "cart_checkout_button") { CheckoutButton() }
```

## Campaign actions

Use a custom key-value handler to run app code when someone taps a campaign button. Replace `handleCustomAction` with your own function.

```swift
Digia.setCustomKVHandler { payload in handleCustomAction(payload) }
```

For links, use `setDeepLinkHandler` or `setOpenURLHandler`. The app takes over each action you register. Pass `nil` to the setter to restore the default behavior.

## Launch splash

The SDK saves the splash campaign and its assets on the device for a later launch. If nothing is cached, the app opens without a splash.

The splash appears on a cold start on iOS 17 or later. If your app has its own loading screen, use `Digia.splash.beginAppLoading()` and call `finish()` on the returned handle when loading ends.

<details>
<summary>Launch timing and examples</summary>

The SDK installs the splash hook as the app loads. After `Digia.initialize`, it picks a splash
for the current user and saves its images, Lottie files and video for the next launch. Opening the
app from a deep link or notification can show the splash. Returning from the background does not.

- On an iPhone it stays in portrait while it shows, and your app turns to the device after. On iPad it
  follows the window.
- Cached videos play muted. They repeat when looping is enabled and hold their last frame otherwise. Playback leaves the user’s music uninterrupted.
- An alert from your own app draws below the splash.
- An app that holds its own launch screen, or loads for a while before its first screen, takes a handle
  so the splash stays visible until the app is ready.

```swift
let loading = Digia.splash.beginAppLoading()           // default wait cap is 10 s, never more
// The splash covers your launch screen, so hide yours at once when it shows; otherwise after loading:
if loading.isSplashShowing { hideMyLaunchScreen() }
Task {
    await loadSessionAndConfig()
    hideMyLaunchScreen()
    loading.finish()
}
Digia.splash.onDismissed { askForPermissions() }
```

The splash always stays for its own duration (counted from when its content shows), even if
`finish()` comes sooner or `maxWait` is shorter. Past that, it waits for `finish()`, but never longer
than `maxWait` after its first frame (`beginAppLoading(maxWait: 4)`, in seconds, default and at most 10). Several calls are fine and the lowest
`maxWait` wins. Call `beginAppLoading` as early as you can. It works before `Digia.initialize`. A
handle taken after the splash has left is not showing and its `finish()` does nothing. `onDismissed`
keeps one handler (a new call replaces it, `nil` clears it) and runs once, on the main thread, after the
splash closes or as soon as the SDK knows none will show (nothing
saved, iOS below 17). So prompts and onboarding placed there run on every launch. If the phase was
over before you set a handler, the first handler you set runs once.

Nudges, surveys and campaigns Digia triggers at app open wait until the splash has left, then run in
the order they arrived. Third-party splash libraries (for example a React Native splash module that
draws its own window above others) can cover the Digia splash. Hide them once
`isSplashShowing` turns true.

</details>

## Messaging integrations

If you use Digia to decide when campaigns appear, you can skip this step. To deliver campaigns through a customer engagement platform, follow its setup guide and install the matching plugin.

- [CleverTap](https://www.digia.tech/docs/developer/clevertap/)
- [MoEngage](https://www.digia.tech/docs/developer/moengage/)
- [WebEngage](https://www.digia.tech/docs/developer/webengage/)

After setting up CleverTap, register its plugin with Digia.

```swift
import DigiaEngageCleverTap

Digia.register(DigiaCleverTapPlugin())
```

## Test your integration

Create a test campaign for the `Home` screen with `added_to_cart` as its trigger. Open that screen on a test device and add an item. If the campaign does not appear, check the API key, audience and spelling of both names.

[Run the integration checks](https://www.digia.tech/docs/developer/digia-cep/test-your-integration/) · [Troubleshooting](https://www.digia.tech/docs/developer/digia-cep/troubleshooting/)

### Local Test Kit

In a debug build, call this before initialization to use a local mock server. The iOS simulator can use `localhost`.

```swift
try DigiaTestKit.overrideBaseUrl("http://localhost:9871")
```

Use an HTTP or HTTPS origin without a path, credentials, query or fragment. The SDK adds `/api/v1`. You cannot change the origin after initialization. Reserve `allowInRelease` for dedicated test builds.

## API reference

### Configuration

| Option | What it controls |
| --- | --- |
| `apiKey` | Connects the app to your Digia project. Required. |
| `environment` | Selects production or sandbox. Use the matching API key. |
| `logLevel` | Controls how much diagnostic information the SDK logs. |
| `fontFamily` | Uses a font family registered in your app for campaign text. |
| `themeMode` | Follows the system theme or selects light or dark mode. |
| `actionHandlers` | Routes campaign actions to your app. |

### Common methods

| Task | API |
| --- | --- |
| Start the SDK | `initialize` |
| Report activity | `setCurrentScreen`, `trackEvent` |
| Manage identity | `setUserId`, `setUserAttributes`, `clearUserId` |
| Open rewards or route a link | `openRewards`, `handleDeepLink` |
| Pause or resume campaigns | `setCampaignsSuppressed` |
| Remove inline content | `clearAllInlineContent` |
| Change the campaign theme | `setThemeMode` |
| Handle button actions | `setCustomKVHandler`, `setDeepLinkHandler`, `setOpenURLHandler` |
| Connect a messaging plugin | `register` |

<details>
<summary>Platform-specific options and examples</summary>

To request a campaign by key, pass the key from the dashboard. Targeting and frequency limits still apply.

```swift
Digia.triggerCampaign("welcome_tour")
```

To register handlers at startup, include them in your initial configuration.

```swift
try await Digia.initialize(
    DigiaConfig(
        apiKey: "YOUR_API_KEY",
        actionHandlers: DigiaActionHandlers(
            customKV: { payload in handleCustomAction(payload) },
            deepLink: { url in navigate(to: url) },
            openURL: { url in openInAppBrowser(url) }
        )
    )
)
```

Handlers can be replaced after initialization. Passing `nil` clears the override, so deep links
and URLs return to SDK handling while Custom KV returns to a no-op.

```swift
Digia.setCustomKVHandler { payload in handleCustomAction(payload) }
Digia.setCustomKVHandler(nil) // for example, when leaving the owning screen
```

**UIKit**

UIKit apps use views instead of SwiftUI's `DigiaHost` and `DigiaSlot`, with the same names as on Android.

Pass your root controller to `DigiaHostViewController` and make it the window’s root.

```swift
window.rootViewController = DigiaHostViewController(content: navigationController)
```

It draws campaigns above every screen you push, every tab and every split column, and lets touches through
to your views unless one is showing. Your screens keep their status bar style, home indicator and
orientation choices. `window.rootViewController` is then this controller. Reach yours through `content`.

If your app cannot change its window's root, add a `DigiaHostView` as the last, full-screen subview of
**each** screen's view instead. A host in one screen's view works only while that screen is on screen.

```swift
let host = DigiaHostView(frame: view.bounds)
host.autoresizingMask = [.flexibleWidth, .flexibleHeight]
view.addSubview(host) // last, so it draws on top
```

Do not add a `DigiaHostView` directly to the view of a `UINavigationController`, `UITabBarController`,
`UISplitViewController` or `UIPageViewController` (those treat a child controller as one of their own
screens), nor straight to a `UIWindow`. It draws nothing there and logs a warning.

Without a host, a campaign is accepted but never drawn, and is dropped as `timeout` after 15 seconds.

Show an inline campaign with a `DigiaSlotView`. Pin its position and width and let the content set the
height. It takes no space while its placement has no campaign.

```swift
let slot = DigiaSlotView()
slot.placementKey = "home_top" // or set it in Interface Builder
stack.addArrangedSubview(slot)
```

Report screens so campaigns can target them, either with `DigiaNavigationScreenObserver` as a
navigation controller's delegate (keep a strong reference to it) or with `digiaScreen("Home")` from
`viewDidAppear`.

**Sample App**

A sample app is included in `SampleApp/`. It links the local Swift package (`DigiaEngageSample.xcodeproj` → package at `..`). Open it in Xcode.

```bash
open SampleApp/DigiaEngageSample.xcodeproj
```

Select the **DigiaEngageSample** scheme and run on an iOS 17+ simulator (Xcode resolves package dependencies automatically).

</details>

## Documentation and support

- [Install and initialize the SDK](https://www.digia.tech/docs/developer/digia-cep/install-and-initialize/)
- [Add hosts, anchors and slots](https://www.digia.tech/docs/developer/digia-cep/add-the-ui-pieces/)
- [Report screens](https://www.digia.tech/docs/developer/digia-cep/report-screens/)
- [Track events](https://www.digia.tech/docs/developer/digia-cep/track-events/)
- [Identify and verify users](https://www.digia.tech/docs/developer/digia-cep/identify-users/)
- [Set up games and rewards](https://www.digia.tech/docs/developer/digia-cep/gamification/)

For integration help or licensing questions, email [admin@digia.tech](mailto:admin@digia.tech).

## License

[Business Source License 1.1](LICENSE)
