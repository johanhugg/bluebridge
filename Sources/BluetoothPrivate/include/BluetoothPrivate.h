#import <CoreBluetooth/CoreBluetooth.h>

NS_ASSUME_NONNULL_BEGIN

@interface CBClassicPeer : CBPeer
@property (copy, nullable) void (^connectL2CAPCallback)(CBL2CAPChannel *_Nullable channel, NSInteger result);
- (NSInteger)state;
- (void)openL2CAPChannel:(uint16_t)psm;
@end

@interface CBClassicManager : CBManager
- (nullable CBClassicPeer *)retrievePeerWithAddress:(NSString *)address;
- (void)connectPeer:(CBPeer *)peer options:(NSDictionary *)options;
- (void)cancelPeerConnection:(CBPeer *)peer;
@end

CBClassicManager *_Nullable BTPMakeClassicManager(dispatch_queue_t queue);
BOOL BTPIsAuthorized(CBManager *manager);
void BTPMarkAuthorized(CBManager *manager);

NS_ASSUME_NONNULL_END
