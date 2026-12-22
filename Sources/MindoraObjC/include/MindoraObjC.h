#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs `block` and returns the Objective-C exception it raised, or nil. Swift can't catch these:
/// AVFAudio raises them for a refused graph or a player started on a stopped engine, and one
/// unwinding through Swift frames leaves the process broken (the intro's sound, 2026-12-21).
FOUNDATION_EXPORT NSException *_Nullable MindoraCatchException(NS_NOESCAPE void (^block)(void));

NS_ASSUME_NONNULL_END
