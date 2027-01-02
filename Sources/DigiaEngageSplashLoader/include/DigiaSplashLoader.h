#import <Foundation/Foundation.h>

/// Starts Digia Engage's launch splash hook as the app's image loads.
///
/// Swift cannot define `+load`, and the hook has to be in place before `main`, so this tiny
/// Objective-C class does the one job. It finds the Swift side by name instead of importing it,
/// which keeps one source file working under Swift Package Manager, CocoaPods and the prebuilt
/// framework.
@interface DigiaSplashLoader : NSObject
@end
