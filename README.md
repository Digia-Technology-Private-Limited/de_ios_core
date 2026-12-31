# DigiaEngage iOS

[![License: BSL 1.1](https://img.shields.io/badge/License-BSL%201.1-blue.svg)](LICENSE)

Digia Engage is an iOS SDK for rendering server-driven, Digia-managed experiences inside host applications. It provides dynamic page rendering, slots, overlays, dialogs, toasts, action execution, and cached image loading for SwiftUI-based integrations.

## Requirements

|       | Minimum |
| ----- | ------- |
| iOS   | 15.0    |
| Swift | 6.0     |
| Xcode | 16.0    |

The SDK builds and links against a deployment target as low as iOS 15.0, but its functionality is active only on iOS 17.0 and above — on iOS 15 and 16 every entry point safely no-ops. Deploy to iOS 17.0+ if you need Digia Engage to render.

## Installation

### Swift Package Manager

Add the package to your `Package.swift`:

```swift
dependencies: [
    .package(
        url: "https://github.com/Digia-Technology-Private-Limited/digia_engage_iOS.git",
        from: "4.8.0"
    ),
]
```

Then add `DigiaEngage` as a target dependency:

```swift
.target(
    name: "YourTarget",
    dependencies: [
        .product(name: "DigiaEngage", package: "digia_engage_ios"),
    ]
)
```

Or add it directly in Xcode via **File → Add Package Dependencies** and enter the repository URL.

### CocoaPods

Add the [Digia spec repo](https://www.digia.tech/docs/developer/reference/ios-spec-repo/) before the public source at the top of your `Podfile`.

```ruby
source 'https://github.com/Digia-Technology-Private-Limited/digia-podspecs.git'
source 'https://cdn.cocoapods.org/'
```

Inside your app target, add `pod 'DigiaEngage', '~> 4.8.0'`. Run `pod install --repo-update`.

## Usage

### Initialize the SDK

```swift
import DigiaEngage

try await Digia.initialize(
    DigiaConfig(apiKey: "YOUR_API_KEY")
)
```

### Launch splash

A splash you design in the dashboard shows by itself on a normal cold start, before your first screen.
There is nothing to call: the SDK installs its hook as your app loads, with no code from you. The
splash is picked for the current user after `Digia.initialize`, saved on the device with its images,
Lottie files and video, and shown from that copy on the **next** launch. With nothing saved, nothing
shows. It also shows when the app was started by a deep link or a notification tap, and never when the
app comes back from the background.

- It needs iOS 17 or later. On older versions it does nothing.
- On an iPhone it stays in portrait while it shows, and your app turns to the device after. On iPad it
  follows the window.
- A video plays muted from the saved file and follows its own loop setting: with loop on it repeats,
  with loop off it plays once and keeps its last frame. It does not interrupt the user's music.
- An alert from your own app draws below the splash.
- An app that holds its own launch screen, or loads for a while before its first screen, takes a handle
  so the splash does not leave before the app is ready:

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
`maxWait` wins. Call `beginAppLoading` as early as you can; it works before `Digia.initialize`. A
handle taken after the splash has left is not showing and its `finish()` does nothing. `onDismissed`
keeps one handler (a new call replaces it, `nil` clears it) and runs once, on the main thread, after the
splash phase is over: after the splash leaves, or as soon as the SDK knows none will show (nothing
saved, iOS below 17). So prompts and onboarding placed there run on every launch. If the phase was
over before you set a handler, the first handler you set runs once.

Nudges, surveys and campaigns Digia triggers at app open wait until the splash has left, then run in
the order they arrived. Third-party splash libraries (for example a React Native splash module that
draws its own window above others) can cover or fight with this splash: hide them once
`isSplashShowing` turns true.

### Use the local Test Kit

Keep arbitrary hosts out of production configuration. A debug/noop harness can install a mock
server root before normal initialization; the root excludes `/api/v1`.

```swift
try DigiaTestKit.overrideBaseUrl("http://localhost:9871")
try await Digia.initialize(DigiaConfig(apiKey: "local-testkit"))
```

The value must be an HTTP(S) origin with no path, credentials, query, or fragment, and it
cannot change after initialization. A dedicated release-mode test build can pass
`allowInRelease: true`; ordinary production-distributed builds reject the override.

### Handle host actions

Register only the actions your app owns. When a handler is present, Digia Engage does not run its
default behavior for that action.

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

### Render an experience

```swift
import DigiaEngage
import SwiftUI

struct ContentView: View {
    var body: some View {
        DigiaHost {
            DUIFactory.shared.createInitialPage()
        }
    }
}
```

### Render a slot

```swift
DigiaSlot("hero-banner")
```

### UIKit

UIKit apps use views instead of SwiftUI's `DigiaHost` and `DigiaSlot`, with the same names as on Android.

Make `DigiaHostViewController` the window's root, holding your own root controller:

```swift
window.rootViewController = DigiaHostViewController(content: navigationController)
```

It draws campaigns above every screen you push, every tab and every split column, and lets touches through
to your views unless one is showing. Your screens keep their status bar style, home indicator and
orientation choices. `window.rootViewController` is then this controller; reach yours through `content`.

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
height; it takes no space while its placement has no campaign.

```swift
let slot = DigiaSlotView()
slot.placementKey = "hero-banner" // or set it in Interface Builder
stack.addArrangedSubview(slot)
```

Report screens so campaigns can target them, either with `DigiaNavigationScreenObserver` as a
navigation controller's delegate (keep a strong reference to it) or with `digiaScreen("Home")` from
`viewDidAppear`.

## Identity and rewards

After initialization, [identify the signed-in user](https://www.digia.tech/docs/developer/digia-cep/identify-users/).
If verification is enabled, obtain `userHash` from your backend.

```swift
Digia.setUserId("user-123", userHash: userHash)
```

Call `Digia.openRewards()` when the user selects [Rewards](https://www.digia.tech/docs/developer/digia-cep/gamification/).
On logout, call `Digia.clearUserId()`.

## Plugins

Digia Engage has a plugin architecture for CEP integrations.

```swift
Digia.register(YourCEPPlugin())
```

Available plugins:

- [DigiaEngageCleverTap](https://github.com/Digia-Technology-Private-Limited/digia_engage_clevertap_ios)

## Sample App

A sample app is included in `SampleApp/`. It links the local Swift package (`DigiaEngageSample.xcodeproj` → package at `..`). To run it:

```bash
open SampleApp/DigiaEngageSample.xcodeproj
```

Select the **DigiaEngageSample** scheme and run on an iOS 17+ simulator (Xcode resolves package dependencies automatically).

## License

[BSL 1.1](LICENSE) — Business Source License 1.1. Source available; production use requires a license from Digia Technology.

---

Built with ❤️ by the [Digia](https://digia.tech) team
