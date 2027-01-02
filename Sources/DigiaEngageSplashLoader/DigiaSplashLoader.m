#import "DigiaSplashLoader.h"

/// Declared locally so no generated Swift header is needed. The call goes through the runtime, so
/// a missing or renamed Swift class means no splash hook and nothing else.
@interface DigiaEngageSplashBootstrap : NSObject
+ (void)installFromLoad;
@end

@implementation DigiaSplashLoader

+ (void)load {
    Class bootstrap = NSClassFromString(@"DigiaEngageSplashBootstrap");
    if (bootstrap != Nil && [bootstrap respondsToSelector:@selector(installFromLoad)]) {
        [bootstrap installFromLoad];
    }
}

@end
