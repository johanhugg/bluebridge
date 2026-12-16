#import "BluetoothPrivate.h"
#import <objc/message.h>

CBClassicManager *BTPMakeClassicManager(dispatch_queue_t queue) {
    Class cls = NSClassFromString(@"CBClassicManager");
    SEL initializer = NSSelectorFromString(@"initWithQueue:options:");
    if (!cls || ![cls instancesRespondToSelector:initializer]) {
        return nil;
    }
    id instance = ((id (*)(id, SEL))objc_msgSend)(cls, @selector(alloc));
    return ((id (*)(id, SEL, id, id))objc_msgSend)(instance, initializer, queue, @{});
}

BOOL BTPIsAuthorized(CBManager *manager) {
    return [[manager valueForKey:@"tccApproved"] boolValue];
}

void BTPMarkAuthorized(CBManager *manager) {
    [manager setValue:@YES forKey:@"tccApproved"];
    [manager setValue:@YES forKey:@"tccComplete"];
}
