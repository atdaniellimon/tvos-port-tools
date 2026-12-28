#import <UIKit/UIKit.h>

@interface MFMessageComposeViewController : UIViewController
+ (BOOL)canSendText;
@end
@implementation MFMessageComposeViewController
+ (BOOL)canSendText { return NO; }
@end

@interface MFMailComposeViewController : UIViewController
+ (BOOL)canSendMail;
@end
@implementation MFMailComposeViewController
+ (BOOL)canSendMail { return NO; }
@end
