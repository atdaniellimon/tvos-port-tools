#import <Foundation/Foundation.h>

NSString *const CHHapticEventTypeHapticContinuous = @"CHHapticEventTypeHapticContinuous";

@interface CHHapticEngine : NSObject
+ (id)capabilitiesForHardware;
@end
@implementation CHHapticEngine
+ (id)capabilitiesForHardware { return nil; }
@end

@interface CHHapticEvent : NSObject
@end
@implementation CHHapticEvent
@end

@interface CHHapticPattern : NSObject
@end
@implementation CHHapticPattern
@end
NSString * const CHHapticDynamicParameterIDHapticIntensityControl = @"HapticIntensityControl";
NSString * const CHHapticDynamicParameterIDHapticSharpnessControl = @"HapticSharpnessControl";
NSString * const CHHapticEventParameterIDHapticIntensity = @"HapticIntensity";
NSString * const CHHapticEventParameterIDHapticSharpness = @"HapticSharpness";
@interface CHHapticDynamicParameter : NSObject @end
@implementation CHHapticDynamicParameter @end
@interface CHHapticEventParameter : NSObject @end
@implementation CHHapticEventParameter @end
