// DigiaTry.m — leaf Objective-C exception trampoline for the crash shield.
//
// Compiled with ARC in every supported build (SPM, CocoaPods, xcodegen all
// default CLANG_ENABLE_OBJC_ARC to YES): the caught exception is retained for
// the handler's scope, so storing it into the out-param is safe.

#import "include/DigiaTry.h"

BOOL DigiaTry(void (NS_NOESCAPE ^body)(void), NSException * _Nullable * _Nullable error) {
    @try {
        body();
        return YES;
    } @catch (NSException *exception) {
        if (error != NULL) {
            *error = exception;
        }
        return NO;
    }
}
