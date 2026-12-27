#import <UIKit/UIKit.h>

extern const NSUInteger MonitorPiPMaximumMetrics;

@interface MonitorPiP : NSObject
@property(nonatomic, readonly) UIView *preview;
@property(nonatomic, readonly, getter=isEnabled) BOOL enabled;
@property(nonatomic, readonly, getter=isActive) BOOL active;
@property(nonatomic, readonly) NSDictionary *diagnostics;
@property(nonatomic, copy) NSArray<NSString *> *metrics;
@property(nonatomic, copy) void (^onState)(NSString *status);
+ (NSArray<NSString *> *)metricKeys;
+ (NSString *)titleForMetric:(NSString *)metric;
- (void)setRunning:(BOOL)running;
@end
