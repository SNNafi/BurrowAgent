# BurrowAgent

In-app debug agent for **Burrow**, the macOS tool that browses, pulls, replaces, and deletes files inside an iOS app's data container on a physical device — the Simulator-style debugging experience for real hardware. BurrowAgent unlocks the operations Apple's `devicectl` can't do: **delete, move, mkdir, atomic replace, and live directory watching**, executed safely inside your own app.

Without the agent, Burrow can still browse, pull, and replace files (with a 5-second polling refresh). With it, you get the full experience — including listings that update themselves the moment your app writes a file.

## Installation

### Swift Package Manager

```swift
// Package.swift
.package(url: "https://github.com/SNNafi/BurrowAgent", from: "1.0.0")
```

Or in Xcode: **File → Add Package Dependencies…**, paste the repository URL, and link the `BurrowAgent` product to your app target.

### CocoaPods

```ruby
# Podfile — Debug-only is recommended: the agent is inert outside DEBUG
# anyway, but this keeps it out of release binaries entirely.
pod 'BurrowAgent', :configurations => ['Debug']
```

For **Flutter** apps, add that line to the Runner target in `ios/Podfile`, then `pod install`.


## How it works

Burrow writes command files into `tmp/.burrow/` in your app's container (via `devicectl copy to`) and rings a Darwin-notification doorbell. The agent — running inside your app — validates each command (paths must stay inside the container; system roots and stale commands are refused) and executes it with plain `FileManager`, then writes a result file back. Only public API is used; the full protocol is specified in the Burrow repository's SPEC.

The agent is compiled **only in DEBUG builds**. In release configurations the package compiles to an empty `start()` — nothing ships to the App Store.

## Integration

Add the package (local path or repo URL), link the `BurrowAgent` product to your app target, then call `start()` once at launch.

### SwiftUI

```swift
import SwiftUI
#if DEBUG
import BurrowAgent
#endif

@main
struct MyApp: App {
    init() {
        #if DEBUG
        BurrowAgent.start()
        #endif
    }

    var body: some Scene { WindowGroup { ContentView() } }
}
```

### UIKit

```swift
#if DEBUG
import BurrowAgent
#endif

func application(_ application: UIApplication,
                 didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
    #if DEBUG
    BurrowAgent.start()
    #endif
    return true
}
```

### Flutter

Add the package to the **Runner** Xcode project (File → Add Package Dependencies), then in `Runner/AppDelegate.swift`:

```swift
#if DEBUG
import BurrowAgent
#endif

@main
@objc class AppDelegate: FlutterAppDelegate {
    override func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        #if DEBUG
        BurrowAgent.start()
        #endif
        GeneratedPluginRegistrant.register(with: self)
        return super.application(application, didFinishLaunchingWithOptions: launchOptions)
    }
}
```

## Live refresh

When Burrow displays one of your app's directories, it asks the agent to **watch** it. The agent kqueue-monitors the directory and rings a Darwin doorbell whenever files are added, removed, or renamed — Burrow's listing updates by itself within ~1–2 s (the "Live" badge). One watcher at a time, auto-expiring 10 minutes after Burrow stops renewing it.

Limitation: in-place file growth (e.g. SQLite writing to an existing db) doesn't fire directory events; sizes catch up on the next change, navigation, or refresh.

## Behavior & guarantees

- **Idempotent** — calling `start()` twice is safe.
- **Zero idle overhead** — one Darwin observer plus a 2-second mailbox poll (a single directory stat) while the app runs.
- **Foreground required** — iOS suspends backgrounded apps; commands queued while suspended are drained on foreground, and anything older than 60 s is rejected as `expired` (a stale delete can never fire later).
- **Path safety** — commands are canonicalized and must stay inside the container; `Documents`, `Library`, `SystemData`, `tmp` roots and the mailbox itself are refused.
- **Debug only** — the implementation is wrapped in `#if DEBUG`; release builds contain no agent code.

## Requirements

iOS 15+ (the Burrow workflow itself requires iOS 17+ / CoreDevice), Xcode 16+.

## License

MIT — see [LICENSE](LICENSE).
