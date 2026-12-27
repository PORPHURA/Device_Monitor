#import <UIKit/UIKit.h>

@interface TrendView : UIView
@property(nonatomic, copy) NSArray<NSDictionary *> *samples;
@property(nonatomic, copy) NSString *primary;
@property(nonatomic, copy) NSString *secondary;
@property(nonatomic) double upper;
@property(nonatomic) BOOL signedValues;
@property(nonatomic) BOOL showsAxes;
@property(nonatomic) BOOL connectSparseSamples;
@property(nonatomic) double axisScale;
@property(nonatomic, copy) NSString *axisUnit;
@property(nonatomic, copy) NSString *emptyText;
@end

@interface DashboardController : UITabBarController
- (instancetype)initWithSamplingController:(UIViewController *)samplingController;
@end
