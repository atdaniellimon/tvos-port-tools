#import <Foundation/Foundation.h>

@interface MXMetricManager : NSObject
+ (instancetype)sharedManager;
- (void)addSubscriber:(id)subscriber;
- (void)removeSubscriber:(id)subscriber;
@end

@implementation MXMetricManager
+ (instancetype)sharedManager { return nil; }
- (void)addSubscriber:(id)subscriber {}
- (void)removeSubscriber:(id)subscriber {}
@end
