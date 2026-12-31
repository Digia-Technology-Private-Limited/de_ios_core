<picture>
  <source media="(prefers-color-scheme: dark)" srcset="https://www.digia.tech/docs/img/digia-logo-dark.svg">
  <img src="https://www.digia.tech/docs/img/digia-logo.svg" width="48" height="48" alt="Digia">
</picture>

# Digia Engage for iOS

Create in-app nudges, guides, surveys and inline content in the [Digia Engage dashboard](https://engage.digia.tech/). Once you integrate the SDK, your team can update campaigns without releasing a new app version.

[Documentation](https://www.digia.tech/docs/) · [Developer guides](https://www.digia.tech/docs/developer/) · [Support](mailto:admin@digia.tech)

## Choose how to launch campaigns

[Digia](https://www.digia.tech/docs/developer/digia-cep/) can decide who sees a campaign and when. If you already use [CleverTap](https://www.digia.tech/docs/developer/clevertap/), [MoEngage](https://www.digia.tech/docs/developer/moengage/) or [WebEngage](https://www.digia.tech/docs/developer/webengage/), follow its guide to keep using your existing audiences and triggers.

## Install the SDK

The SDK builds on iOS 15 and later. Campaigns appear on iOS 17 and later.

In Xcode, choose **File → Add Package Dependencies**, enter the URL below and add `DigiaEngage` to your app target.

```text
https://github.com/Digia-Technology-Private-Limited/digia_engage_iOS.git
```

If you use CocoaPods, follow the [Digia spec repo setup](https://www.digia.tech/docs/developer/reference/ios-spec-repo/).

## Initialize the SDK

Replace `YOUR_API_KEY` with your project’s API key. Initialize Digia once when your app starts.

```swift
import SwiftUI
import DigiaEngage

@main
struct MyApp: App {
    init() {
        Task {
            try? await Digia.initialize(DigiaConfig(apiKey: "YOUR_API_KEY"))
        }
    }

    var body: some Scene {
        WindowGroup {
            DigiaHost { RootView() }
        }
    }
}
```

In SwiftUI, wrap your root view in `DigiaHost`. For UIKit, use `DigiaHostViewController`.

## Test your first campaign

1. In the dashboard, create a nudge for your test audience.
2. Set **When it fires** to **App open** and publish the campaign.
3. Restart the app and check that the nudge appears.

Use **Live test** to preview the design. To check targeting and triggers, run the [integration checks](https://www.digia.tech/docs/developer/digia-cep/test-your-integration/) with a published campaign.

## Track an event

To trigger a campaign when a shopper adds an item to the cart, send this event after the item is added.

```swift
Digia.trackEvent(name: "add_to_cart", properties: ["product_id": "sku_8812", "price": 499])
```

Use the same event name in the dashboard. Names are case-sensitive.

## Next steps

- [Add inline slots and guide anchors](https://www.digia.tech/docs/developer/digia-cep/add-the-ui-pieces/)
- [Report screen changes](https://www.digia.tech/docs/developer/digia-cep/report-screens/)
- [Track events and properties](https://www.digia.tech/docs/developer/digia-cep/track-events/)
- [Identify users and verify their identity](https://www.digia.tech/docs/developer/digia-cep/identify-users/)
- [Set up games and rewards](https://www.digia.tech/docs/developer/digia-cep/gamification/)
- [Troubleshoot a campaign that didn’t appear](https://www.digia.tech/docs/developer/digia-cep/troubleshooting/)

## License

Copyright © 2026 Tinkerbox Technology Private Limited. Licensed under the [Business Source License 1.1](LICENSE).

---

Built with ❤️ by the Digia team
