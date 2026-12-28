#import <Foundation/Foundation.h>

@interface MTLBlitPassDescriptor : NSObject
+ (instancetype)blitPassDescriptor;
@end
@implementation MTLBlitPassDescriptor
+ (instancetype)blitPassDescriptor { return [[self alloc] init]; }
@end

@interface MTLComputePassDescriptor : NSObject
+ (instancetype)computePassDescriptor;
@end
@implementation MTLComputePassDescriptor
+ (instancetype)computePassDescriptor { return [[self alloc] init]; }
@end
