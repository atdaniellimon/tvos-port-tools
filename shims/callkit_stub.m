#import <Foundation/Foundation.h>

NSString * const CXErrorDomainIncomingCall = @"com.apple.CallKit.error.incomingcall";
NSString * const CXErrorDomainRequestTransaction = @"com.apple.CallKit.error.requesttransaction";

@interface CXStubBase : NSObject @end
@implementation CXStubBase
- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel {
    return [NSMethodSignature signatureWithObjCTypes:"v@:"];
}
- (void)forwardInvocation:(NSInvocation *)inv {}
@end

@interface CXCallController : CXStubBase @end
@implementation CXCallController @end

@interface CXProviderConfiguration : CXStubBase @end
@implementation CXProviderConfiguration @end

@interface CXProvider : CXStubBase @end
@implementation CXProvider @end

@interface CXCallUpdate : CXStubBase @end
@implementation CXCallUpdate @end

@interface CXHandle : CXStubBase @end
@implementation CXHandle @end

@interface CXStartCallAction : CXStubBase @end
@implementation CXStartCallAction @end

@interface CXTransaction : CXStubBase @end
@implementation CXTransaction @end

@interface CXAnswerCallAction : CXStubBase @end
@implementation CXAnswerCallAction @end

@interface CXSetMutedCallAction : CXStubBase @end
@implementation CXSetMutedCallAction @end

@interface CXCall : CXStubBase @end
@implementation CXCall @end

@interface CXEndCallAction : CXStubBase @end
@implementation CXEndCallAction @end
