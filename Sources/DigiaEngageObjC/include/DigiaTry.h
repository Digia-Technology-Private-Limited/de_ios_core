// DigiaTry.h — leaf Objective-C exception trampoline for the crash shield.
//
// Exposes a single C function so Swift can catch an NSException raised by a
// *leaf* Foundation/UIKit/ObjC call. Swift has no `@try/@catch`; `try?` does
// NOT catch an ObjC exception (audit RC-4: the process aborts straight
// through it).
//
// Only call this around leaf calls — one Foundation/UIKit call into ObjC, no
// Swift logic around it. Unwinding an ObjC exception through Swift frames
// leaves Swift in an undefined state; catching at a leaf never unwinds one.
// See ObjCGuard (Swift side) for the call-site rules.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs `body`. Returns YES when it completed; on an ObjC exception returns NO
/// and stores the exception in `error` (null-tolerant). Only the exception
/// object crosses the boundary — the Swift side records just its name.
BOOL DigiaTry(void (NS_NOESCAPE ^)(void), NSException * _Nullable * _Nullable error);

NS_ASSUME_NONNULL_END
