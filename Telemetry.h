#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

extern NSNotificationName const TelemetryDidUpdate;
extern NSString *const ProcessNormalizeCPUKey;
BOOL SameProcessInstance(NSDictionary *first, NSDictionary *second);

@interface Telemetry : NSObject
@property(class, nonatomic, readonly) Telemetry *shared;
@property(nonatomic, readonly) NSDictionary<NSString *, id> *values;
@property(nonatomic, readonly) NSArray<NSDictionary<NSString *, id> *> *history;
// Latest per-process snapshot. Each entry carries a PID key.
@property(nonatomic, readonly, nullable) NSArray<NSDictionary<NSString *, id> *> *processes;
@property(nonatomic, readonly, nullable) NSString *processProbe;
// Records trend samples for one process while its detail card is open.
- (void)trackProcess:(NSString *)key identity:(NSDictionary *)identity;
- (void)untrackProcess:(NSString *)key;
- (nullable NSDictionary<NSString *, id> *)processForKey:(NSString *)key;
- (NSDictionary *)processGaugesForKey:(NSString *)key;
- (NSUInteger)copyGaugePIDs:(uint32_t *)pids capacity:(NSUInteger)capacity generation:(uint64_t *)generation;
- (void)setVisibleGaugeProcesses:(NSArray<NSDictionary *> *)rows;
- (NSDictionary *)processTableGauges;
- (NSArray<NSDictionary<NSString *, id> *> *)processHistoryForKey:(NSString *)key;
@property(nonatomic, getter=isCapturing) BOOL capturing;
@property(nonatomic) BOOL backgroundMonitoring;
@property(class, nonatomic, readonly) NSArray<NSNumber *> *samplingIntervals;
@property(nonatomic) NSTimeInterval samplingInterval;
- (void)start;
- (void)recordGraphics:(NSDictionary *)fields frameRate:(nullable NSNumber *)frameRate;
- (void)recordDiagnostics:(NSDictionary *)fields;
@end

NS_ASSUME_NONNULL_END
