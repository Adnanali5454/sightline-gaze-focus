#import "ObjCTry.h"

NSErrorDomain const ObjCTryErrorDomain = @"ObjCTryErrorDomain";
NSString * const ObjCTryExceptionNameKey = @"ObjCTryExceptionName";
NSString * const ObjCTryExceptionReasonKey = @"ObjCTryExceptionReason";

@implementation SLObjCTry

+ (BOOL)performBlock:(NS_NOESCAPE void (^)(void))block error:(NSError * _Nullable * _Nullable)error {
    @try {
        block();
        return YES;
    }
    @catch (NSException *exception) {
        if (error != NULL) {
            NSString *name = exception.name ?: @"NSException";
            NSString *reason = exception.reason ?: @"";
            NSMutableDictionary *info = [NSMutableDictionary dictionaryWithCapacity:3];
            info[ObjCTryExceptionNameKey] = name;
            info[ObjCTryExceptionReasonKey] = reason;
            info[NSLocalizedDescriptionKey] = [NSString stringWithFormat:@"%@: %@", name, reason];
            *error = [NSError errorWithDomain:ObjCTryErrorDomain code:1 userInfo:info];
        }
        return NO;
    }
}

@end
