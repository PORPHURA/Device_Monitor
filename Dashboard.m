#import "Localization.h"
#import "Dashboard.h"
#import "Telemetry.h"
#import "Processes.h"
#import <math.h>

typedef NS_ENUM(NSUInteger, Resource) { CPU, GPU, Memory, Storage, Network, Battery, ResourceCount };
static NSString *const Missing = @"—";

static NSArray<NSString *> *Names(void) { return @[@"CPU", @"GPU", L(@"内存"), L(@"存储"), L(@"网络"), L(@"电池")]; }
static NSArray<NSString *> *Icons(void) { return @[@"cpu", @"square.stack.3d.up", @"memorychip", @"internaldrive", @"wifi", @"battery.75percent"]; }
static UIImage *SidebarIcon(Resource resource) {
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:15];
    UIImage *symbol = [UIImage systemImageNamed:Icons()[resource] withConfiguration:config];
    CGSize box = CGSizeMake(25, 22);
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:box];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGSize size = symbol.size;
        [symbol drawAtPoint:CGPointMake((box.width - size.width) / 2, (box.height - size.height) / 2)];
    }];
    return [image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}
static UIColor *ResourceColor(Resource resource) {
    return @[UIColor.systemBlueColor, UIColor.systemPurpleColor, UIColor.systemTealColor,
             UIColor.systemOrangeColor, UIColor.systemCyanColor, UIColor.systemGreenColor][resource];
}

static UILabel *Label(UIFontTextStyle style, UIColor *color) {
    UILabel *label = [[UILabel alloc] init];
    label.font = [UIFont preferredFontForTextStyle:style];
    label.adjustsFontForContentSizeCategory = YES;
    label.textColor = color;
    label.numberOfLines = 0;
    return label;
}

static UILabel *Reading(UIFontTextStyle style) {
    UILabel *label = Label(style, UIColor.labelColor);
    UIFont *font = [UIFont monospacedDigitSystemFontOfSize:label.font.pointSize weight:UIFontWeightSemibold];
    label.font = [[UIFontMetrics metricsForTextStyle:style] scaledFontForFont:font];
    return label;
}

static UIStackView *Stack(NSArray<UIView *> *views, UILayoutConstraintAxis axis, CGFloat spacing) {
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:views];
    stack.axis = axis;
    stack.spacing = spacing;
    return stack;
}

/// A hairline between two detail-field rows, spanning the full card width.
static UIView *FieldSeparator(void) {
    UIView *line = [UIView new];
    line.backgroundColor = UIColor.separatorColor;
    line.translatesAutoresizingMaskIntoConstraints = NO;
    [line.heightAnchor constraintEqualToConstant:1.0 / [UIScreen mainScreen].scale].active = YES;
    return line;
}

/// A hairline between two list entries, inset from the leading edge to match
/// the Settings app's separator style.
static UIView *SidebarSeparator(void) {
    UIView *line = [UIView new];
    line.backgroundColor = UIColor.separatorColor;
    line.translatesAutoresizingMaskIntoConstraints = NO;
    [line.heightAnchor constraintEqualToConstant:1.0 / [UIScreen mainScreen].scale].active = YES;
    UIStackView *wrapper = [[UIStackView alloc] initWithArrangedSubviews:@[line]];
    wrapper.axis = UILayoutConstraintAxisHorizontal;
    wrapper.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(0, 10, 0, 0);
    wrapper.layoutMarginsRelativeArrangement = YES;
    wrapper.translatesAutoresizingMaskIntoConstraints = NO;
    [wrapper.heightAnchor constraintEqualToConstant:1.0 / [UIScreen mainScreen].scale].active = YES;
    return wrapper;
}

static NSString *Number(NSNumber *value, double scale, NSUInteger digits, NSString *suffix) {
    if (!value) return Missing;
    return [NSString stringWithFormat:@"%.*f%@", (int)digits, value.doubleValue / scale, suffix];
}

static NSString *Capacity(NSNumber *amount, NSNumber *total) {
    return [NSString stringWithFormat:@"%@ / %@", Number(amount, 1e9, 1, @" GB"), Number(total, 1e9, 1, @" GB")];
}

static NSString *BatteryPower(NSNumber *power) {
    return power ? [NSString stringWithFormat:@"%+.1f W", power.doubleValue] : Missing;
}

static NSString *Thermal(NSDictionary *v) {
    NSNumber *state = v[@"thermal"];
    NSArray *labels = @[L(@"正常"), L(@"轻度升温"), L(@"严重"), L(@"临界")];
    return state && state.unsignedIntegerValue < labels.count ? labels[state.unsignedIntegerValue] : Missing;
}

static NSString *BatteryStatus(NSDictionary *v, BOOL capturing) {
    if (capturing && [v[@"batteryExternal"] boolValue]) {
        if ([v[@"batteryFullyCharged"] boolValue]) return L(@"已充满");
        if ([v[@"batteryCharging"] boolValue]) return L(@"充电中");
        if (v[@"batteryCharging"]) return L(@"已接电，未充电");
    }
    switch ([v[@"batteryState"] integerValue]) {
        case UIDeviceBatteryStateUnplugged: return L(@"未接电");
        case UIDeviceBatteryStateCharging: return L(@"充电中");
        case UIDeviceBatteryStateFull: return L(@"已充满");
        default: return Missing;
    }
}

static NSString *Pair(NSDictionary *v, NSString *first, NSString *second, double scale, NSString *unit, NSString *a, NSString *b) {
    return [NSString stringWithFormat:@"━ %@ %@  ┄ %@ %@", a, Number(v[first], scale, 3, unit), b, Number(v[second], scale, 3, unit)];
}

// The iOS 18 UIKit tab API is discovered at runtime when built with an older SDK.
@protocol ModernTab
- (instancetype)initWithTitle:(NSString *)title image:(UIImage *)image identifier:(NSString *)identifier
       viewControllerProvider:(UIViewController *(^)(id tab))provider;
@end

@protocol ModernTabController
- (void)setTabs:(NSArray *)tabs;
- (void)setSelectedTab:(id)tab;
@end

// Resolve these UIKit styles at runtime for iPadOS 17 compatibility.
@protocol TopScrollEdge
- (id)topEdgeEffect;
@end

@protocol ScrollEdgeStyle <NSObject>
+ (id)softStyle;
- (void)setStyle:(id)style;
@end

static BOOL EnableSoftTopEdge(UIScrollView *scroll) {
    Class styleClass = NSClassFromString(@"UIScrollEdgeEffectStyle");
    if (![styleClass respondsToSelector:@selector(softStyle)] ||
        ![scroll respondsToSelector:@selector(topEdgeEffect)]) return NO;
    id<ScrollEdgeStyle> effect = [(id<TopScrollEdge>)scroll topEdgeEffect];
    id style = [(Class<ScrollEdgeStyle>)styleClass softStyle];
    if (!style || ![effect respondsToSelector:@selector(setStyle:)]) return NO;
    [effect setStyle:style];
    return YES;
}

@implementation TrendView
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.opaque = NO;
        self.backgroundColor = UIColor.clearColor;
        self.contentMode = UIViewContentModeRedraw;
#if __IPHONE_OS_VERSION_MAX_ALLOWED >= 170000
        [self registerForTraitChanges:@[UITraitUserInterfaceStyle.class]
                           withTarget:self action:@selector(setNeedsDisplay)];
#endif
    }
    return self;
}

- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx || CGRectIsEmpty(self.bounds)) return;
    UIColor *background = [UIColor.secondarySystemGroupedBackgroundColor resolvedColorWithTraitCollection:self.traitCollection];
    CGContextSetFillColorWithColor(ctx, background.CGColor);
    CGContextFillRect(ctx, self.bounds);
    double newest = [self.samples.lastObject[@"uptime"] doubleValue];
    double oldest = newest - 60;
    BOOL hasSample = NO;
    double max = self.upper;
    NSArray *keys = self.secondary ? @[self.primary, self.secondary] : (self.primary ? @[self.primary] : @[]);
    for (NSDictionary *sample in self.samples) {
        if ([sample[@"uptime"] doubleValue] < oldest) continue;
        for (NSString *key in keys) {
            NSNumber *value = sample[key];
            if (value) { hasSample = YES; max = fmax(max, fabs(value.doubleValue)); }
        }
    }
    NSDictionary *attrs = @{NSFontAttributeName: [UIFont preferredFontForTextStyle:UIFontTextStyleCaption2], NSForegroundColorAttributeName: UIColor.secondaryLabelColor};
    max = fmax((self.axisScale ?: 1) * .001, max);
    double min = self.signedValues ? -max : 0;
    NSMutableArray<NSString *> *labels = [NSMutableArray array];
    CGFloat gutter = 3;
    if (self.showsAxes && (hasSample || self.upper > 0)) {
        for (NSUInteger i = 0; i <= 2; i++) {
            double value = max - (max - min) * i / 2;
            NSString *label = [NSString stringWithFormat:@"%.3g%@", value / (self.axisScale ?: 1), self.axisUnit ?: @""];
            [labels addObject:label];
            gutter = MAX(gutter, ceil([label sizeWithAttributes:attrs].width) + 7);
        }
    }
    CGRect area = self.showsAxes ? UIEdgeInsetsInsetRect(self.bounds, UIEdgeInsetsMake(12, gutter, 25, 16)) : CGRectInset(self.bounds, 3, 3);
    if (CGRectIsEmpty(area)) return;
    [UIColor.separatorColor setStroke];
    CGContextSetLineWidth(ctx, 0.5);
    for (NSUInteger i = 0; i <= 2; i++) {
        CGFloat y = CGRectGetMinY(area) + CGRectGetHeight(area) * i / 2;
        CGContextMoveToPoint(ctx, CGRectGetMinX(area), y);
        CGContextAddLineToPoint(ctx, CGRectGetMaxX(area), y);
    }
    CGContextStrokePath(ctx);
    if (self.showsAxes) {
        for (NSUInteger i = 0; i < labels.count; i++) {
            NSString *label = labels[i];
            CGSize size = [label sizeWithAttributes:attrs];
            CGFloat y = CGRectGetMinY(area) + CGRectGetHeight(area) * i / 2;
            [label drawAtPoint:CGPointMake(CGRectGetMinX(area) - size.width - 6, y - size.height / 2) withAttributes:attrs];
        }
        NSArray *ticks = @[L(@"−60 秒"), L(@"−30 秒"), L(@"现在")];
        for (NSUInteger i = 0; i < ticks.count; i++) {
            NSString *label = ticks[i];
            CGSize size = [label sizeWithAttributes:attrs];
            CGFloat x = CGRectGetMinX(area) + CGRectGetWidth(area) * i / 2;
            x = MAX(0, MIN(x - size.width / 2, self.bounds.size.width - size.width));
            [label drawAtPoint:CGPointMake(x, CGRectGetMaxY(area) + 5) withAttributes:attrs];
            [UIColor.separatorColor setStroke];
            CGContextMoveToPoint(ctx, CGRectGetMinX(area) + CGRectGetWidth(area) * i / 2, CGRectGetMaxY(area));
            CGContextAddLineToPoint(ctx, CGRectGetMinX(area) + CGRectGetWidth(area) * i / 2, CGRectGetMaxY(area) + 3);
            CGContextStrokePath(ctx);
        }
    }
    if (!hasSample) {
        NSString *label = self.emptyText ?: L(@"暂无数据");
        CGSize size = [label sizeWithAttributes:attrs];
        [label drawAtPoint:CGPointMake(CGRectGetMidX(area) - size.width / 2, CGRectGetMidY(area) - size.height / 2) withAttributes:attrs];
        return;
    }
    CGContextSetLineWidth(ctx, 2);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    [self.tintColor setStroke];
    [self.tintColor setFill];
    NSTimeInterval maxGap = Telemetry.shared.samplingInterval + 3;
    for (NSUInteger series = 0; series < keys.count; series++) {
        CGFloat dashes[] = {5, 4};
        CGContextSetLineDash(ctx, 0, dashes, series ? 2 : 0);
        CGContextBeginPath(ctx);
        NSTimeInterval prior = 0;
        BOOL drawing = NO;
        CGPoint last = CGPointZero;
        for (NSDictionary *sample in self.samples) {
            NSTimeInterval time = [sample[@"uptime"] doubleValue];
            NSNumber *value = sample[keys[series]];
            if (time < oldest) continue;
            if (!value) {
                if (!self.connectSparseSamples) drawing = NO;
                continue;
            }
            CGFloat x = CGRectGetMinX(area) + (time - oldest) / 60 * CGRectGetWidth(area);
            CGFloat y = CGRectGetMaxY(area) - (value.doubleValue - min) / (max - min) * CGRectGetHeight(area);
            if (drawing && time - prior < maxGap) CGContextAddLineToPoint(ctx, x, y);
            else CGContextMoveToPoint(ctx, x, y);
            last = CGPointMake(x, y);
            prior = time;
            drawing = YES;
        }
        CGContextStrokePath(ctx);
        if (drawing) CGContextFillEllipseInRect(ctx, CGRectMake(last.x - 2, last.y - 2, 4, 4));
    }
}
@end

static void SetTrend(TrendView *trend, Resource resource, NSInteger mode, NSArray *history) {
    trend.tintColor = ResourceColor(resource);
    trend.samples = history;
    trend.secondary = nil;
    trend.signedValues = NO;
    trend.upper = 0;
    trend.axisScale = 1;
    trend.axisUnit = @"%";
    trend.emptyText = L(@"暂无样本");
    switch (resource) {
        case CPU: trend.primary = @"cpu"; trend.upper = 100; break;
        case GPU:
            trend.primary = @[@"gpu", @"gpuDisplayFPS", @"gpuMemory"][mode];
            trend.upper = mode == 0 ? 100 : (mode == 1 ? 120 : 0);
            trend.axisUnit = @[@"%", @" FPS", @" GB"][mode];
            trend.axisScale = mode == 2 ? 1e9 : 1.;
            trend.emptyText = L(@"等待图形服务");
            break;
        case Memory: trend.primary = @"memoryUsed"; trend.upper = [history.lastObject[@"memoryTotal"] doubleValue]; trend.axisScale = 1e9; trend.axisUnit = @" GB"; break;
        case Storage: trend.primary = @"diskRead"; trend.secondary = @"diskWrite"; trend.axisScale = 1e6; trend.axisUnit = @" MB/s"; trend.emptyText = L(@"暂无读写计数"); break;
        case Network: trend.primary = @"netDown"; trend.secondary = @"netUp"; trend.axisScale = 1e6; trend.axisUnit = @" MB/s"; break;
        case Battery:
            trend.primary = @[@"batteryLevel", @"batteryPower", @"batteryTemperature"][mode];
            trend.signedValues = mode == 1;
            trend.upper = mode == 0 ? 100 : (mode == 1 ? 5 : 40);
            trend.axisUnit = @[@"%", @" W", @" °C"][mode];
            break;
        default: break;
    }
    trend.isAccessibilityElement = YES;
    trend.accessibilityLabel = [NSString stringWithFormat:L(@"%@最近 60 秒趋势"), Names()[resource]];
    [trend setNeedsDisplay];
}

static NSArray<NSString *> *Summary(Resource resource, NSDictionary *v, BOOL capturing) {
    switch (resource) {
        case CPU: return @[Number(v[@"cpu"], 1, 0, @"%"), L(@"整机利用率")];
        case GPU: {
            NSNumber *fps = v[@"gpuDisplayFPS"];
            NSString *caption = fps ? Number(fps, 1, 1, @" FPS") : L(@"Instruments 采样");
            if (!capturing && v[@"gpu"]) caption = [caption stringByAppendingString:L(@" · 上次")];
            return @[Number(v[@"gpu"], 1, 0, @"%"), caption];
        }
        case Memory: return @[Number(v[@"memoryUsed"], 1e9, 1, @" GB"), [L(@"物理内存 ") stringByAppendingString:Number(v[@"memoryTotal"], 1e9, 1, @" GB")]];
        case Storage: return @[Number(v[@"diskFree"], 1e9, 1, @" GB"), L(@"可用容量")];
        case Network: return @[Number(v[@"netDown"], 1e6, 3, @" MB/s"), [L(@"下行 · ") stringByAppendingString:v[@"connection"] ?: Missing]];
        case Battery: return @[Number(v[@"batteryLevel"], 1, 0, @"%"), BatteryStatus(v, capturing)];
        default: return @[Missing, Missing];
    }
}

@interface ResourceCard : UIControl
@property(nonatomic) Resource resource;
- (instancetype)initWithResource:(Resource)resource;
- (void)refresh:(NSDictionary *)values history:(NSArray *)history capturing:(BOOL)capturing;
@end

@implementation ResourceCard {
    UILabel *_reading, *_caption, *_legend;
    TrendView *_chart;
    UIProgressView *_progress;
}

- (instancetype)initWithResource:(Resource)resource {
    if ((self = [super initWithFrame:CGRectZero])) {
        self.resource = resource;
        self.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
        self.layer.cornerRadius = 21;
        self.layer.cornerCurve = kCACornerCurveContinuous;
        self.isAccessibilityElement = YES;
        self.accessibilityTraits = UIAccessibilityTraitButton;
        UIColor *accent = ResourceColor(resource);
        UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:Icons()[resource]]];
        icon.tintColor = accent;
        icon.contentMode = UIViewContentModeScaleAspectFit;
        [icon.widthAnchor constraintEqualToConstant:22].active = YES;
        [icon.heightAnchor constraintEqualToConstant:22].active = YES;
        UILabel *name = Label(UIFontTextStyleHeadline, UIColor.labelColor);
        name.text = Names()[resource];
        UIImageView *chevron = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chevron.right"]];
        chevron.tintColor = UIColor.tertiaryLabelColor;
        chevron.contentMode = UIViewContentModeScaleAspectFit;
        [chevron.widthAnchor constraintEqualToConstant:12].active = YES;
        [chevron.heightAnchor constraintEqualToConstant:14].active = YES;
        [chevron setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        UIStackView *heading = Stack(@[icon, name, chevron], UILayoutConstraintAxisHorizontal, 8);
        heading.alignment = UIStackViewAlignmentCenter;
        _reading = Reading(resource <= GPU ? UIFontTextStyleLargeTitle : UIFontTextStyleTitle2);
        _caption = Label(UIFontTextStyleFootnote, UIColor.secondaryLabelColor);
        UIStackView *stack = Stack(@[heading, _reading, _caption], UILayoutConstraintAxisVertical, 7);
        if (resource == Memory || resource == Battery) {
            _progress = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
            _progress.progressTintColor = accent;
            [stack addArrangedSubview:_progress];
        } else {
            if (resource == Storage || resource == Network) {
                _legend = Label(UIFontTextStyleCaption1, UIColor.secondaryLabelColor);
                [stack addArrangedSubview:_legend];
            }
            _chart = [[TrendView alloc] init];
            _chart.userInteractionEnabled = NO;
            [_chart.heightAnchor constraintEqualToConstant:resource <= GPU ? 65 : 38].active = YES;
            [stack addArrangedSubview:_chart];
        }
        stack.translatesAutoresizingMaskIntoConstraints = NO;
        stack.userInteractionEnabled = NO;
        [self addSubview:stack];
        [NSLayoutConstraint activateConstraints:@[
            [stack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:15],
            [stack.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-15],
            [stack.topAnchor constraintEqualToAnchor:self.topAnchor constant:14],
            [stack.bottomAnchor constraintLessThanOrEqualToAnchor:self.bottomAnchor constant:-14],
        ]];
    }
    return self;
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.backgroundColor = highlighted ? UIColor.tertiarySystemFillColor : UIColor.secondarySystemGroupedBackgroundColor;
}

- (void)refresh:(NSDictionary *)v history:(NSArray *)history capturing:(BOOL)capturing {
    NSArray *summary = Summary(self.resource, v, capturing);
    _reading.text = summary[0];
    _caption.text = summary[1];
    if (self.resource == Battery) _progress.progress = [v[@"batteryLevel"] floatValue] / 100;
    if (self.resource == Memory) _progress.progress = [v[@"memoryUsed"] doubleValue] / fmax(1, [v[@"memoryTotal"] doubleValue]);
    if (self.resource == Storage) _legend.text = Pair(v, @"diskRead", @"diskWrite", 1e6, @" MB/s", L(@"读"), L(@"写"));
    if (self.resource == Network) _legend.text = Pair(v, @"netDown", @"netUp", 1e6, @" MB/s", L(@"下行"), L(@"上行"));
    self.accessibilityLabel = Names()[self.resource];
    self.accessibilityValue = [@[summary[0], summary[1], _legend.text ?: @""] componentsJoinedByString:@"，"];
    if (_chart) SetTrend(_chart, self.resource, 0, history);
}
@end

@interface MonitorPage : UIViewController
@property(nonatomic) BOOL detail;
@property(nonatomic) Resource resource;
@property(nonatomic, copy) void (^openResource)(Resource);
@property(nonatomic, copy) dispatch_block_t openSampling;
@end

@implementation MonitorPage {
    UIScrollView *_scroll;
    UIStackView *_content, *_grid, *_layout, *_sidebar, *_fields;
    NSArray<ResourceCard *> *_cards;
    NSArray<UIButton *> *_resourceButtons;
    UILabel *_status, *_name, *_value, *_chartLabel, *_batteryFootnote;
    UIView *_thermalDot;
    UISegmentedControl *_compactResources, *_trends;
    TrendView *_trend;
    NSInteger _columns;
    BOOL _compact;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.detail ? L(@"资源详情") : L(@"实时概览");
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    self.navigationItem.titleView = [[UIView alloc] initWithFrame:CGRectZero];
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"gearshape"]
        style:UIBarButtonItemStylePlain target:self action:@selector(showSampling)];
    self.navigationItem.rightBarButtonItem.accessibilityLabel = L(@"设置");
    _scroll = [[UIScrollView alloc] init];
    _scroll.translatesAutoresizingMaskIntoConstraints = NO;
    BOOL extendsUnderNavigation = EnableSoftTopEdge(_scroll);
    _scroll.contentInsetAdjustmentBehavior = extendsUnderNavigation
        ? UIScrollViewContentInsetAdjustmentAutomatic : UIScrollViewContentInsetAdjustmentNever;
    self.extendedLayoutIncludesOpaqueBars = extendsUnderNavigation;
    UILabel *heading = Label(UIFontTextStyleLargeTitle, UIColor.labelColor);
    UIFont *titleBase = [UIFont preferredFontForTextStyle:UIFontTextStyleLargeTitle];
    heading.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleLargeTitle]
        scaledFontForFont:[UIFont fontWithDescriptor:
            [titleBase.fontDescriptor fontDescriptorWithSymbolicTraits:UIFontDescriptorTraitBold]
            size:titleBase.pointSize]];
    heading.text = self.title;
    heading.accessibilityTraits |= UIAccessibilityTraitHeader;
    _status = Label(UIFontTextStyleFootnote, UIColor.secondaryLabelColor);
    _thermalDot = [[UIView alloc] init];
    _thermalDot.layer.cornerRadius = 3.5;
    [_thermalDot.widthAnchor constraintEqualToConstant:7].active = YES;
    [_thermalDot.heightAnchor constraintEqualToConstant:7].active = YES;
    UIStackView *thermal = Stack(@[_thermalDot, _status], UILayoutConstraintAxisHorizontal, 7);
    thermal.alignment = UIStackViewAlignmentCenter;
    _content = Stack(@[heading, thermal], UILayoutConstraintAxisVertical, 12);
    [_content setCustomSpacing:18 afterView:heading];
    _content.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_scroll];
    [_scroll addSubview:_content];
    if (extendsUnderNavigation) [self setContentScrollView:_scroll forEdge:NSDirectionalRectEdgeTop];
    UILayoutGuide *frame = _scroll.frameLayoutGuide;
    UILayoutGuide *content = _scroll.contentLayoutGuide;
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    NSLayoutYAxisAnchor *scrollTop = extendsUnderNavigation ? self.view.topAnchor : safe.topAnchor;
    CGFloat margin = 16;
    NSLayoutConstraint *preferred = [_content.widthAnchor constraintEqualToAnchor:frame.widthAnchor constant:-2 * margin];
    preferred.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        [_scroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor], [_scroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [_scroll.topAnchor constraintEqualToAnchor:scrollTop], [_scroll.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [content.widthAnchor constraintEqualToAnchor:frame.widthAnchor], [_content.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
        [_content.topAnchor constraintEqualToAnchor:content.topAnchor constant:12], [_content.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-20],
        [_content.widthAnchor constraintLessThanOrEqualToAnchor:frame.widthAnchor constant:-2 * margin],
        [_content.widthAnchor constraintLessThanOrEqualToConstant:1110], preferred,
    ]];
    if (self.detail) [self makeDetail]; else [self makeOverview];
    [self refresh];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(telemetryChanged:) name:TelemetryDidUpdate object:nil];
}

- (void)viewWillAppear:(BOOL)animated { [super viewWillAppear:animated]; [self refresh]; }
- (void)telemetryChanged:(NSNotification *)notification { if (self.view.window) [self refresh]; }
- (void)showSampling { if (self.openSampling) self.openSampling(); }

- (void)makeOverview {
    NSMutableArray *cards = [NSMutableArray array];
    for (Resource resource = 0; resource < ResourceCount; resource++) {
        ResourceCard *card = [[ResourceCard alloc] initWithResource:resource];
        [card addTarget:self action:@selector(cardTapped:) forControlEvents:UIControlEventTouchUpInside];
        [cards addObject:card];
    }
    _cards = cards;
    _grid = Stack(@[], UILayoutConstraintAxisVertical, 11);
    [_content addArrangedSubview:_grid];
}

- (void)makeDetail {
    NSMutableArray *buttons = [NSMutableArray array];
    for (Resource index = 0; index < ResourceCount; index++) {
        UIButtonConfiguration *config = UIButtonConfiguration.plainButtonConfiguration;
        config.title = Names()[index];
        config.image = SidebarIcon(index);
        config.imagePadding = 8;
        config.contentInsets = NSDirectionalEdgeInsetsMake(8, 10, 8, 10);
        config.baseForegroundColor = ResourceColor(index);
        UIButton *button = [UIButton buttonWithConfiguration:config primaryAction:nil];
        button.tag = index;
        button.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeading;
        [button.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
        [button addTarget:self action:@selector(resourceTapped:) forControlEvents:UIControlEventPrimaryActionTriggered];
        [buttons addObject:button];
    }
    _resourceButtons = buttons;
    NSMutableArray<UIView *> *separated = [NSMutableArray arrayWithCapacity:buttons.count];
    for (NSUInteger index = 0; index < buttons.count; index++) {
        [separated addObject:buttons[index]];
        if (index + 1 < buttons.count) [separated addObject:SidebarSeparator()];
    }
    _sidebar = Stack(separated, UILayoutConstraintAxisVertical, 1);
    _sidebar.layoutMargins = UIEdgeInsetsMake(7, 7, 7, 7);
    _sidebar.layoutMarginsRelativeArrangement = YES;
    _sidebar.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    _sidebar.layer.cornerRadius = 18;
    NSLayoutConstraint *sidebarWidth = [_sidebar.widthAnchor constraintEqualToConstant:155];
    sidebarWidth.priority = UILayoutPriorityDefaultHigh;
    sidebarWidth.active = YES;
    _compactResources = [[UISegmentedControl alloc] initWithItems:Names()];
    _compactResources.accessibilityLabel = L(@"资源");
    [_compactResources addTarget:self action:@selector(compactResourceTapped:) forControlEvents:UIControlEventValueChanged];
    [_content addArrangedSubview:_compactResources];
    _name = Label(UIFontTextStyleTitle2, UIColor.labelColor);
    _value = Reading(UIFontTextStyleLargeTitle);
    _chartLabel = Label(UIFontTextStyleFootnote, UIColor.secondaryLabelColor);
    _trends = [[UISegmentedControl alloc] init];
    _trends.accessibilityLabel = L(@"趋势指标");
    [_trends addTarget:self action:@selector(trendChanged) forControlEvents:UIControlEventValueChanged];
    _trend = [[TrendView alloc] init];
    _trend.showsAxes = YES;
    [_trend.heightAnchor constraintEqualToConstant:168].active = YES;
    _fields = Stack(@[], UILayoutConstraintAxisVertical, 0);
    UIStackView *body = Stack(@[_name, _value, _trends, _chartLabel, _trend, _fields], UILayoutConstraintAxisVertical, 9);
    [body setCustomSpacing:18 afterView:_trend];
    [body setCustomSpacing:14 afterView:_trends];
    [body setCustomSpacing:14 afterView:_chartLabel];
    body.layoutMargins = UIEdgeInsetsMake(15, 16, 15, 16);
    body.layoutMarginsRelativeArrangement = YES;
    body.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    body.layer.cornerRadius = 21;
    body.layer.cornerCurve = kCACornerCurveContinuous;
    _batteryFootnote = Label(UIFontTextStyleFootnote, UIColor.secondaryLabelColor);
    _batteryFootnote.text = L(@"系统状态栏百分比由 Apple 私有算法经非线性校准得出；此处显示为基于当前/满充容量的线性估算，二者可能存在约 1% 的偏差。");
    _batteryFootnote.hidden = YES;
    UIStackView *detailColumn = Stack(@[body, _batteryFootnote], UILayoutConstraintAxisVertical, 10);
    _layout = Stack(@[_sidebar, detailColumn], UILayoutConstraintAxisHorizontal, 12);
    _layout.alignment = UIStackViewAlignmentTop;
    [_content addArrangedSubview:_layout];
    [self updateResourceSelection];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat width = _scroll.bounds.size.width;
    BOOL largeText = UIContentSizeCategoryIsAccessibilityCategory(self.traitCollection.preferredContentSizeCategory);
    if (self.detail) {
        _compact = width < 620 || largeText;
        _sidebar.hidden = _compact;
        _compactResources.hidden = !_compact;
    } else {
        NSInteger columns = width >= 880 ? 4 : width >= 470 ? 2 : 1;
        if (largeText) columns = 1;
        if (_columns != columns) { _columns = columns; [self layoutCards]; }
    }
}

- (void)layoutCards {
    for (UIView *row in _grid.arrangedSubviews) [row removeFromSuperview];
    for (NSUInteger i = 0; i < ResourceCount;) {
        NSUInteger count = i < Memory ? MIN(2, _columns) : _columns;
        UIStackView *row = Stack([_cards subarrayWithRange:NSMakeRange(i, count)], UILayoutConstraintAxisHorizontal, 11);
        row.distribution = UIStackViewDistributionFillEqually;
        [_grid addArrangedSubview:row];
        i += count;
    }
}

- (void)cardTapped:(ResourceCard *)card { if (self.openResource) self.openResource(card.resource); }
- (void)resourceTapped:(UIButton *)button { self.resource = button.tag; }
- (void)compactResourceTapped:(UISegmentedControl *)selector { self.resource = selector.selectedSegmentIndex; }
- (void)trendChanged { [self refresh]; }

- (void)setResource:(Resource)resource {
    if (resource >= ResourceCount) return;
    _resource = resource;
    if (self.isViewLoaded) { [self updateResourceSelection]; [self refresh]; }
}

- (void)updateResourceSelection {
    _compactResources.selectedSegmentIndex = self.resource;
    for (UIButton *button in _resourceButtons) {
        BOOL selected = button.tag == self.resource;
        UIButtonConfiguration *config = button.configuration;
        config.background.backgroundColor = selected ? UIColor.tertiarySystemFillColor : UIColor.clearColor;
        button.configuration = config;
        button.accessibilityTraits = UIAccessibilityTraitButton | (selected ? UIAccessibilityTraitSelected : 0);
    }
    [_trends removeAllSegments];
    NSArray *modes = self.resource == GPU ? @[L(@"利用率"), L(@"帧率"), L(@"图形内存")] : self.resource == Battery ? @[L(@"电量"), L(@"净功率"), L(@"温度")] : @[];
    for (NSUInteger i = 0; i < modes.count; i++) [_trends insertSegmentWithTitle:modes[i] atIndex:i animated:NO];
    _trends.hidden = !modes.count;
    if (modes.count) _trends.selectedSegmentIndex = 0;
}

- (NSArray<NSArray<NSString *> *> *)details:(NSDictionary *)v {
    switch (self.resource) {
        case CPU: {
            NSMutableArray *rows = [NSMutableArray arrayWithObject:@[L(@"核心数"), Number(v[@"cores"], 1, 0, @"")]];
            NSMutableArray *groups = [NSMutableArray array];
            NSDictionary *counts = v[@"coreTypeCounts"];
            for (NSString *type in @[@"S", @"P", @"E"]) {
                if ([counts[type] unsignedIntegerValue]) [groups addObject:[NSString stringWithFormat:@"%@ %@",
                    counts[type], [type stringByAppendingString:@"-core"]]];
            }
            if (groups.count) [rows addObject:@[L(@"核心类型"), [groups componentsJoinedByString:@" · "]]];
            NSDictionary *types = v[@"coreTypesByID"];
            NSUInteger core = 0;
            for (id value in v[@"perCore"]) {
                NSString *reading = value == NSNull.null ? Missing : Number(value, 1, 0, @"%");
                NSString *type = types[[@(core) stringValue]];
                NSString *name = [NSString stringWithFormat:L(@"核心 %lu"), (unsigned long)++core];
                if (type) name = [name stringByAppendingFormat:@" (%@)", type];
                [rows addObject:@[name, reading]];
            }
            return rows;
        }
        case GPU: {
            NSInteger hz = self.view.window.windowScene.screen.maximumFramesPerSecond;
            return @[@[L(@"帧率"), Number(v[@"gpuDisplayFPS"], 1, 1, @" FPS")],
                @[L(@"屏幕最高刷新率"), Number(hz ? @(hz) : nil, 1, 0, @" Hz")],
                @[L(@"Renderer 利用率"), Number(v[@"gpuRenderer"], 1, 0, @"%")], @[L(@"Tiler 利用率"), Number(v[@"gpuTiler"], 1, 0, @"%")],
                @[L(@"图形内存（共享）"), Number(v[@"gpuMemory"], 1e9, 2, @" GB")]];
        }
        case Memory: return @[@[L(@"线驻留内存"), Number(v[@"memoryWired"], 1e9, 2, @" GB")],
            @[L(@"压缩器物理占用"), Number(v[@"memoryCompressed"], 1e9, 2, @" GB")], @[L(@"占用口径"), L(@"内部页 + 线驻留 + 压缩器 − 可清除页")]];
        case Storage: return @[@[L(@"卷总容量"), Number(v[@"diskTotal"], 1e9, 1, @" GB")], @[L(@"卷可用容量"), Number(v[@"diskFree"], 1e9, 1, @" GB")],
            @[L(@"整机读写计数"), v[@"diskRead"] ? (v[@"diskSource"] ?: @"Instruments") : (L(v[@"diskProbe"]) ?: L(@"等待连接 Instruments"))]];
        case Network: return @[@[L(@"连接类型"), v[@"connection"] ?: Missing], @[L(@"路由支持"), [v[@"protocols"] length] ? v[@"protocols"] : Missing],
            @[L(@"吞吐统计范围"), L(@"以太网、无线和蜂窝物理接口合计")]];
        case Battery: {
            NSNumber *full = v[@"batteryFull"], *design = v[@"batteryDesign"], *power = v[@"batteryPower"];
            NSNumber *health = full && design ? @(full.doubleValue / design.doubleValue * 100) : nil;
            NSMutableArray *rows = [NSMutableArray array];
            [rows addObject:@[L(@"低电量模式"), v[@"lowPower"] ? ([v[@"lowPower"] boolValue] ? L(@"开启") : L(@"关闭")) : Missing]];
            [rows addObject:@[L(@"净充放电功率"), BatteryPower(power)]];
            [rows addObject:@[L(@"电池温度"), Number(v[@"batteryTemperature"], 1, 1, @" °C")]];
            [rows addObject:@[L(@"电池电压"), Number(v[@"batteryVoltage"], 1, 2, @" V")]];
            [rows addObject:@[L(@"电池净电流"), Number(v[@"batteryCurrent"], 1, 0, @" mA")]];
            [rows addObject:@[L(@"设计容量"), Number(design, 1, 0, @" mAh")]];
            [rows addObject:@[L(@"当前满充容量"), Number(full, 1, 0, @" mAh")]];
            [rows addObject:@[L(@"当前剩余容量"), Number(v[@"batteryRemaining"], 1, 0, @" mAh")]];
            [rows addObject:@[L(@"健康度估算"), Number(health, 1, 0, @"%")]];
            [rows addObject:@[L(@"循环次数"), Number(v[@"batteryCycles"], 1, 0, L(@" 次"))]];
            [rows addObject:@[L(@"诊断读数"), power || design || v[@"batteryTemperature"] ? (Telemetry.shared.isCapturing ? L(@"配对诊断（实验）") : L(@"上次配对诊断（实验）")) : L(@"等待采样或设备未提供")]];
            return rows;
        }
        default: return @[];
    }
}

- (void)refresh {
    if (!self.isViewLoaded) return;
    Telemetry *telemetry = Telemetry.shared;
    NSDictionary *v = telemetry.values;
    NSArray *history = telemetry.history;
    BOOL capturing = telemetry.isCapturing;
    _status.text = [NSString stringWithFormat:L(@"系统热状态 · %@%@"), Thermal(v), capturing ? L(@"    性能采样中") : @""];
    NSNumber *thermalState = v[@"thermal"];
    NSArray *thermalColors = @[UIColor.systemGreenColor, UIColor.systemYellowColor, UIColor.systemOrangeColor, UIColor.systemRedColor];
    _thermalDot.backgroundColor = thermalState && thermalState.unsignedIntegerValue < thermalColors.count
        ? thermalColors[thermalState.unsignedIntegerValue] : UIColor.tertiaryLabelColor;
    if (!self.detail) {
        for (ResourceCard *card in _cards) [card refresh:v history:history capturing:capturing];
        return;
    }
    _name.text = Names()[self.resource];
    NSInteger mode = MAX(0, _trends.selectedSegmentIndex);
    _value.text = [self detailReading:v mode:mode capturing:capturing];
    _chartLabel.text = nil;
    if (self.resource == Storage) _chartLabel.text = Pair(v, @"diskRead", @"diskWrite", 1e6, @" MB/s", L(@"读取"), L(@"写入"));
    if (self.resource == Network) _chartLabel.text = Pair(v, @"netDown", @"netUp", 1e6, @" MB/s", L(@"下行"), L(@"上行"));
    if (self.resource == Battery && mode == 1) _chartLabel.text = L(@"电池净功率 · 正值充电，负值放电");
    _chartLabel.hidden = !_chartLabel.text.length;
    SetTrend(_trend, self.resource, mode, history);
    [self renderRows:[self details:v]];
    [self renderBatteryFootnote];
}

- (NSString *)detailReading:(NSDictionary *)v mode:(NSInteger)mode capturing:(BOOL)capturing {
    switch (self.resource) {
        case GPU:
            if (mode == 1) return Number(v[@"gpuDisplayFPS"], 1, 1, @" FPS");
            if (mode == 2) return Number(v[@"gpuMemory"], 1e9, 2, @" GB");
            break;
        case Memory: return Capacity(v[@"memoryUsed"], v[@"memoryTotal"]);
        case Storage: return Capacity(v[@"diskFree"], v[@"diskTotal"]);
        case Battery:
            if (mode == 1) return BatteryPower(v[@"batteryPower"]);
            if (mode == 2) return Number(v[@"batteryTemperature"], 1, 1, @" °C");
            return [NSString stringWithFormat:@"%@ %@", Number(v[@"batteryLevel"], 1, 0, @"%"), BatteryStatus(v, capturing)];
        default: break;
    }
    return Summary(self.resource, v, capturing)[0];
}

- (void)renderBatteryFootnote {
    _batteryFootnote.hidden = self.resource != Battery;
}

- (void)renderRows:(NSArray<NSArray<NSString *> *> *)rows {
    // Children alternate row / separator, so the count is 2n - 1. Existing rows are
    // reused by position; anything missing is created. Separators are cheap hairlines
    // and are recreated only when the row count changes.
    NSUInteger wanted = rows.count ? rows.count * 2 - 1 : 0;
    if (_fields.arrangedSubviews.count != wanted) {
        for (UIView *child in [_fields.arrangedSubviews copy]) [child removeFromSuperview];
        NSMutableArray<UIView *> *children = [NSMutableArray arrayWithCapacity:wanted];
        for (NSUInteger i = 0; i < rows.count; i++) {
            [children addObject:[self fieldRow]];
            if (i + 1 < rows.count) [children addObject:FieldSeparator()];
        }
        for (UIView *child in children) [_fields addArrangedSubview:child];
    }
    for (NSUInteger i = 0; i < rows.count; i++) {
        UIStackView *line = (UIStackView *)_fields.arrangedSubviews[i * 2];
        UILabel *name = (UILabel *)line.arrangedSubviews[0], *value = (UILabel *)line.arrangedSubviews[1];
        name.text = rows[i][0];
        value.text = rows[i][1];
    }
}

/// One name/value row in the detail field list.
- (UIStackView *)fieldRow {
    UILabel *name = Label(UIFontTextStyleFootnote, UIColor.secondaryLabelColor);
    UILabel *value = Label(UIFontTextStyleFootnote, UIColor.labelColor);
    value.textAlignment = NSTextAlignmentRight;
    [name setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView *line = Stack(@[name, value], UILayoutConstraintAxisHorizontal, 8);
    line.alignment = UIStackViewAlignmentFirstBaseline;
    line.layoutMargins = UIEdgeInsetsMake(6, 0, 6, 0);
    line.layoutMarginsRelativeArrangement = YES;
    return line;
}
@end

@implementation DashboardController {
    UIViewController *_samplingController;
    MonitorPage *_details;
    ProcessesController *_processes;
    id _detailsTab;
    id _processesTab;
}

- (instancetype)initWithSamplingController:(UIViewController *)samplingController {
    if ((self = [super initWithNibName:nil bundle:nil])) _samplingController = samplingController;
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    MonitorPage *overview = [[MonitorPage alloc] init];
    _details = [[MonitorPage alloc] init];
    _details.detail = YES;
    _details.resource = GPU;
    __weak DashboardController *weakSelf = self;
    overview.openResource = ^(Resource resource) { [weakSelf showResource:resource]; };
    overview.openSampling = ^{ [weakSelf showSampling]; };
    _details.openSampling = overview.openSampling;
    _processes = [[ProcessesController alloc] init];
    _processes.openSettings = overview.openSampling;
    UINavigationController *left = [[UINavigationController alloc] initWithRootViewController:overview];
    UINavigationController *right = [[UINavigationController alloc] initWithRootViewController:_details];
    UINavigationController *third = [[UINavigationController alloc] initWithRootViewController:_processes];
    UIImage *overviewIcon = [UIImage systemImageNamed:@"square.grid.2x2"];
    UIImage *detailsIcon = [UIImage systemImageNamed:@"chart.xyaxis.line"];
    UIImage *processesIcon = [UIImage systemImageNamed:@"list.bullet.rectangle"];
    Class tabClass = NSClassFromString(@"UITab");
    SEL initializer = @selector(initWithTitle:image:identifier:viewControllerProvider:);
    if ([tabClass instancesRespondToSelector:initializer] && [self respondsToSelector:@selector(setTabs:)] && [self respondsToSelector:@selector(setSelectedTab:)]) {
        id overviewTab = [(id<ModernTab>)[tabClass alloc] initWithTitle:L(@"概览") image:overviewIcon identifier:@"overview" viewControllerProvider:^UIViewController *(id tab) { return left; }];
        _detailsTab = [(id<ModernTab>)[tabClass alloc] initWithTitle:L(@"资源详情") image:detailsIcon identifier:@"details" viewControllerProvider:^UIViewController *(id tab) { return right; }];
        _processesTab = [(id<ModernTab>)[tabClass alloc] initWithTitle:L(@"进程") image:processesIcon identifier:@"processes" viewControllerProvider:^UIViewController *(id tab) { return third; }];
        if (overviewTab && _detailsTab && _processesTab) { [(id<ModernTabController>)self setTabs:@[overviewTab, _detailsTab, _processesTab]]; return; }
        _detailsTab = nil;
        _processesTab = nil;
    }
    left.tabBarItem = [[UITabBarItem alloc] initWithTitle:L(@"概览") image:overviewIcon tag:0];
    right.tabBarItem = [[UITabBarItem alloc] initWithTitle:L(@"资源详情") image:detailsIcon tag:1];
    third.tabBarItem = [[UITabBarItem alloc] initWithTitle:L(@"进程") image:processesIcon tag:2];
    self.viewControllers = @[left, right, third];
}

- (void)showResource:(Resource)resource {
    _details.resource = resource;
    if (_detailsTab) [(id<ModernTabController>)self setSelectedTab:_detailsTab];
    else self.selectedIndex = 1;
}

- (void)showSampling {
    if (self.presentedViewController) return;
    _samplingController.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(closeSampling)];
    UINavigationController *navigation = [[UINavigationController alloc] initWithRootViewController:_samplingController];
    navigation.modalPresentationStyle = UIModalPresentationFormSheet;
    [self presentViewController:navigation animated:YES completion:nil];
}

- (void)closeSampling { [self dismissViewControllerAnimated:YES completion:nil]; }
@end
