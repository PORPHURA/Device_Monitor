#import <Foundation/Foundation.h>

typedef void (^ProbeStatus)(NSString *message);
typedef void (^PairingPIN)(NSString *pin);
typedef void (^GraphicsSample)(NSDictionary *fields, NSNumber *frameEventFPS, BOOL frameTraceActive, NSDictionary *diagnostics);

@interface LocalDevice : NSObject
+ (BOOL)hasPairing;
+ (NSString *)pairingStatus;
+ (BOOL)importPairingFromURL:(NSURL *)URL error:(NSError **)error;
- (void)cancel;
- (BOOL)pairWithPIN:(PairingPIN)pin status:(ProbeStatus)status error:(NSError **)error;
- (BOOL)sampleAtPort:(uint16_t)port
          continuous:(BOOL)continuous
            interval:(NSTimeInterval)interval
            connected:(dispatch_block_t)connected
              status:(ProbeStatus)status
              sample:(GraphicsSample)sample
               error:(NSError **)error;
@end
