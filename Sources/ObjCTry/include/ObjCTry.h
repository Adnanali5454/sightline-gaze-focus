// Objective-C exception shim for Swift.
//
// AVFoundation reports misuse (an unsupported frame duration, a format the device does not have, mirroring
// set while auto-adjust is on, start/stop inside begin/commitConfiguration, ...) by raising Objective-C
// exceptions. Swift cannot catch those, so an uncaught one would terminate the app. Every AVFoundation
// mutator in Sightline runs inside `ObjCTry.perform { ... }`, which turns such an exception into a Swift
// error instead.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Error domain of errors produced from caught Objective-C exceptions.
FOUNDATION_EXPORT NSErrorDomain const ObjCTryErrorDomain;
/// userInfo key: the exception's `name` (NSString).
FOUNDATION_EXPORT NSString * const ObjCTryExceptionNameKey;
/// userInfo key: the exception's `reason` (NSString, may be absent).
FOUNDATION_EXPORT NSString * const ObjCTryExceptionReasonKey;

/// Runs a block and converts an Objective-C exception raised inside it into an `NSError`.
NS_SWIFT_NAME(ObjCTry)
@interface SLObjCTry : NSObject

/// Runs `block` synchronously. Returns NO and fills `error` (domain `ObjCTryErrorDomain`) if the block raised
/// an Objective-C exception; Swift imports this as `ObjCTry.perform(_:) throws`.
+ (BOOL)performBlock:(NS_NOESCAPE void (^)(void))block error:(NSError * _Nullable * _Nullable)error
    NS_SWIFT_NAME(perform(_:));

- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
