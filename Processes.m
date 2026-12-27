#import "Processes.h"
#import "Dashboard.h"
#import "Localization.h"
#import "Telemetry.h"
#import <math.h>

typedef NS_ENUM(NSInteger, ProcessMetric) {
    MetricCPU, MetricMemory, MetricDisk, MetricNetwork, MetricEnergy, MetricCPUTime,
    MetricUptime, MetricThreads, MetricResidentMemory, MetricWakeups, MetricUniqueID, ProcessMetricCount
};
static const NSInteger MetricName = -1;

static NSComparisonResult SortValues(id a, id b, BOOL descending) {
    if (!a || !b) return a ? NSOrderedAscending : b ? NSOrderedDescending : NSOrderedSame;
    if ([a isKindOfClass:NSString.class]) {
        return descending ? [b localizedStandardCompare:a] : [a localizedStandardCompare:b];
    }
    return descending ? [b compare:a] : [a compare:b];
}

// List metrics aligned with the Files app and the HIG lists-and-tables pattern:
// a 16pt screen edge inset, a 22pt disclosure column, and generous row padding.
static const CGFloat kScreenInset = 12;
static const CGFloat kDisclosureSize = 18;
static const CGFloat kTopLevelTextInset = kScreenInset + kDisclosureSize + 8;
static const CGFloat kIndentPerLevel = 16;
static const CGFloat kMetricWidth = 108;
static const CGFloat kMetricTrailing = 16;

static NSString *const ProcessKey = @"key";
static NSString *const ProcessName = @"name";
static NSString *const ProcessPID = @"pid";
static NSString *const ProcessCPU = @"cpuUsage";
static NSString *const ProcessMemory = @"physFootprint";
static NSString *const ProcessDiskRead = @"diskRead";
static NSString *const ProcessDiskWrite = @"diskWrite";

static NSArray<NSString *> *MetricTitles(void) {
    return @[L(@"CPU"), L(@"内存"), L(@"磁盘"), L(@"网络"), L(@"能耗"), L(@"CPU 时间"),
        L(@"已运行"), L(@"线程数"), L(@"驻留内存"), L(@"累计唤醒"), L(@"唯一 ID")];
}

static NSArray<NSString *> *MetricKeys(void) {
    return @[ProcessCPU, ProcessMemory, @"diskRate", @"networkRate", @"energyCost", @"cpuTime",
        @"procAge", @"threadCount", @"memResidentSize", @"intWakeups", @"uniqueID"];
}

static UIColor *MetricColor(NSInteger metric) {
    NSArray *chartColors = @[UIColor.systemBlueColor, UIColor.systemTealColor, UIColor.systemOrangeColor,
        UIColor.systemBlueColor, UIColor.systemGreenColor];
    return metric < (NSInteger)chartColors.count ? chartColors[metric] : UIColor.systemIndigoColor;
}

static double ProcessCPUDivisor(void) {
    return [NSUserDefaults.standardUserDefaults boolForKey:ProcessNormalizeCPUKey]
        ? MAX(1, NSProcessInfo.processInfo.activeProcessorCount) : 1;
}

static NSString *ProcessDuration(double nanoseconds);

static NSString *Reading(NSNumber *value, NSInteger metric) {
    if (![value isKindOfClass:NSNumber.class]) return nil;
    if (metric == MetricCPU) return [NSString stringWithFormat:@"%.1f%%", value.doubleValue / ProcessCPUDivisor()];
    if (metric == MetricMemory || metric == MetricResidentMemory) return [NSString stringWithFormat:@"%.2f GB", value.doubleValue / 1e9];
    if (metric == MetricCPUTime || metric == MetricUptime) return ProcessDuration(value.doubleValue);
    if (metric == MetricEnergy) return [NSString localizedStringWithFormat:@"%.1f", value.doubleValue];
    if (metric >= MetricThreads) return value.stringValue;
    return [NSString stringWithFormat:@"%.2f MB/s", value.doubleValue / 1e6];
}

static NSString *MetricReading(NSDictionary *row, NSInteger metric, BOOL compact) {
    if (metric != MetricDisk && metric != MetricNetwork) return Reading(row[MetricKeys()[metric]], metric);
    NSNumber *first = row[metric == MetricDisk ? ProcessDiskRead : @"netDown"];
    NSNumber *second = row[metric == MetricDisk ? ProcessDiskWrite : @"netUp"];
    if (!first && !second) return nil;
    if (compact) {
        NSString *a = first ? [NSString localizedStringWithFormat:@"%.2f", first.doubleValue / 1e6] : @"—";
        NSString *b = second ? [NSString localizedStringWithFormat:@"%.2f", second.doubleValue / 1e6] : @"—";
        return [NSString localizedStringWithFormat:@"%@ / %@", a, b];
    }
    return [NSString localizedStringWithFormat:@"%@ / %@", Reading(first, metric) ?: @"—", Reading(second, metric) ?: @"—"];
}

static NSString *ProcessTitle(NSDictionary *row) {
    return row[ProcessName] ?: L(@"未知进程");
}

// Expandable card: metric grid on wide cards, a segmented picker on narrow ones.
@interface ProcessCardController : UIViewController
- (instancetype)initWithRow:(NSDictionary *)row;
@end

@implementation ProcessCardController {
    NSDictionary *_row;
    UIScrollView *_scroll;
    NSArray<UIStackView *> *_metricRows;
    UISegmentedControl *_segmented;
    NSMutableArray<NSDictionary *> *_cells;
    NSDictionary *_lastLiveRow;
    NSDictionary *_lastGauges;
    NSDictionary<NSString *, UILabel *> *_metadata;
    BOOL _wide;
    NSInteger _selected;
}

- (instancetype)initWithRow:(NSDictionary *)row {
    if ((self = [super init])) _row = [row copy];
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = ProcessTitle(_row);
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
        target:self action:@selector(closeDetails)];
    _cells = [NSMutableArray array];
    _scroll = [[UIScrollView alloc] init];
    _scroll.translatesAutoresizingMaskIntoConstraints = NO;
    _scroll.alwaysBounceVertical = YES;
    [self.view addSubview:_scroll];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [_scroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [_scroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [_scroll.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [_scroll.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
    ]];
    _segmented = [[UISegmentedControl alloc] initWithItems:[MetricTitles() subarrayWithRange:NSMakeRange(0, MetricCPUTime)]];
    _segmented.selectedSegmentIndex = 0;
    [_segmented addTarget:self action:@selector(segmentChanged) forControlEvents:UIControlEventValueChanged];
    for (NSUInteger metric = 0; metric < MetricCPUTime; metric++) [_cells addObject:[self cellForMetric:metric]];
    UIStackView *top = [[UIStackView alloc] initWithArrangedSubviews:@[_cells[0][@"card"], _cells[1][@"card"], _cells[4][@"card"]]];
    UIStackView *bottom = [[UIStackView alloc] initWithArrangedSubviews:@[_cells[2][@"card"], _cells[3][@"card"]]];
    _metricRows = @[top, bottom];
    for (UIStackView *row in _metricRows) {
        row.spacing = 16;
        row.distribution = UIStackViewDistributionFillEqually;
    }
    UIStackView *content = [[UIStackView alloc] initWithArrangedSubviews:@[_segmented, top, bottom, [self metadataList]]];
    content.axis = UILayoutConstraintAxisVertical;
    content.spacing = 16;
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [_scroll addSubview:content];

    [NSLayoutConstraint activateConstraints:@[
        [content.leadingAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.leadingAnchor constant:16],
        [content.trailingAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.trailingAnchor constant:-16],
        [content.topAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.topAnchor constant:16],
        [content.bottomAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.bottomAnchor constant:-24],
        [content.widthAnchor constraintEqualToAnchor:_scroll.frameLayoutGuide.widthAnchor constant:-32],
    ]];

    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(telemetryChanged:) name:TelemetryDidUpdate object:nil];
    [self applyMetricVisibility];
    [self refreshValues];
}

- (void)closeDetails { [self dismissViewControllerAnimated:YES completion:nil]; }

- (UILabel *)diagnosticLabel:(UIFontTextStyle)style {
    UILabel *label = [UILabel new];
    label.font = [UIFont preferredFontForTextStyle:style];
    label.adjustsFontForContentSizeCategory = YES;
    label.numberOfLines = 0;
    return label;
}

- (UIView *)metadataList {
    NSArray *keys = @[@"uniqueID", @"procAge", @"cpuTime", @"threadCount", @"memResidentSize", @"intWakeups",
        @"netRxBytes", @"netTxBytes", @"netRxPackets", @"netTxPackets", @"energyCPU", @"energyGPU", @"energyNetwork", @"energyOverhead"];
    NSArray *names = @[L(@"进程唯一 ID"), L(@"已运行"), L(@"累计 CPU 时间"), L(@"线程数"), L(@"驻留内存"), L(@"累计唤醒"),
        L(@"接收总量"), L(@"发送总量"), L(@"接收包数"), L(@"发送包数"), L(@"CPU 能耗评分"), L(@"GPU 能耗评分"),
        L(@"网络能耗评分"), L(@"系统额外开销评分")];
    NSMutableDictionary *values = [NSMutableDictionary dictionary];
    UIStackView *list = [UIStackView new];
    list.axis = UILayoutConstraintAxisVertical;
    list.backgroundColor = UIColor.separatorColor;
    list.spacing = 1.0 / MAX(1, self.traitCollection.displayScale);
    list.layer.cornerRadius = 18;
    list.clipsToBounds = YES;
    for (NSUInteger index = 0; index < keys.count; index++) {
        UILabel *name = [self diagnosticLabel:UIFontTextStyleSubheadline];
        name.text = names[index];
        UILabel *value = [self diagnosticLabel:UIFontTextStyleSubheadline];
        value.textAlignment = NSTextAlignmentNatural;
        value.textColor = UIColor.secondaryLabelColor;
        [value setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[name, value]];
        row.alignment = UIStackViewAlignmentFirstBaseline;
        row.spacing = 12;
        row.layoutMargins = UIEdgeInsetsMake(10, 16, 10, 16);
        row.layoutMarginsRelativeArrangement = YES;
        row.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
        [list addArrangedSubview:row];
        values[keys[index]] = value;
    }
    _metadata = values;
    UILabel *footer = [self diagnosticLabel:UIFontTextStyleFootnote];
    footer.textColor = UIColor.secondaryLabelColor;
    footer.text = L(@"能耗影响和分项是调试仪表提供的无单位评分。");
    UIStackView *section = [[UIStackView alloc] initWithArrangedSubviews:@[list, footer]];
    section.axis = UILayoutConstraintAxisVertical;
    section.spacing = 8;
    return section;
}

static NSString *ProcessDuration(double nanoseconds) {
    double seconds = nanoseconds / 1e9;
    if (seconds < 60) return [NSString localizedStringWithFormat:L(@"%.2f 秒"), seconds];
    NSDateComponentsFormatter *format = [NSDateComponentsFormatter new];
    format.unitsStyle = NSDateComponentsFormatterUnitsStyleAbbreviated;
    format.allowedUnits = NSCalendarUnitDay | NSCalendarUnitHour | NSCalendarUnitMinute | NSCalendarUnitSecond;
    format.maximumUnitCount = 2;
    return [format stringFromTimeInterval:seconds] ?: @"—";
}

static NSString *GaugeStatus(NSDictionary *gauge) {
    NSString *status = gauge[@"status"];
    if (!status) return L(@"等待样本…");
    if ([status isEqualToString:@"noData"]) return L(@"设备未返回此读数");
    return L(@"调试仪表不可用");
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [Telemetry.shared trackProcess:_row[ProcessKey] identity:_row];
    [self refreshValues];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    [Telemetry.shared untrackProcess:_row[ProcessKey]];
}

- (NSDictionary *)cellForMetric:(NSInteger)metric {
    UIStackView *card = [[UIStackView alloc] init];
    card.axis = UILayoutConstraintAxisVertical;
    card.spacing = 8;
    card.layoutMargins = UIEdgeInsetsMake(14, 15, 14, 15);
    card.layoutMarginsRelativeArrangement = YES;
    card.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    card.layer.cornerRadius = 21;
    card.layer.cornerCurve = kCACornerCurveContinuous;

    UILabel *heading = [self diagnosticLabel:UIFontTextStyleHeadline];
    heading.text = metric == MetricEnergy ? L(@"能耗影响") : MetricTitles()[metric];
    UIImageView *icon = [[UIImageView alloc] initWithImage:
        [UIImage systemImageNamed:@[@"cpu", @"memorychip", @"internaldrive", @"arrow.up.arrow.down", @"bolt.circle"][metric]]];
    icon.tintColor = MetricColor(metric);
    icon.contentMode = UIViewContentModeScaleAspectFit;
    [icon.widthAnchor constraintEqualToConstant:22].active = YES;
    [icon.heightAnchor constraintEqualToConstant:22].active = YES;
    UIStackView *headingRow = [[UIStackView alloc] initWithArrangedSubviews:@[icon, heading]];
    headingRow.spacing = 8;
    headingRow.alignment = UIStackViewAlignmentCenter;
    [card addArrangedSubview:headingRow];

    TrendView *trend = [[TrendView alloc] init];
    trend.tintColor = MetricColor(metric);
    trend.primary = @[ProcessCPU, ProcessMemory, ProcessDiskRead, @"netDown", @"energyCost"][metric];
    trend.secondary = metric == MetricDisk ? ProcessDiskWrite : metric == MetricNetwork ? @"netUp" : nil;
    trend.axisScale = metric == MetricMemory ? 1e9 : trend.secondary ? 1e6 : 1;
    trend.axisUnit = metric == MetricCPU ? @"%" : metric == MetricMemory ? @" GB" : trend.secondary ? @" MB/s" : @"";
    trend.upper = metric == MetricCPU ? 100 : 0;
    trend.connectSparseSamples = YES;
    trend.emptyText = L(@"等待样本…");
    NSLayoutConstraint *height = [trend.heightAnchor constraintEqualToConstant:146];
    height.priority = UILayoutPriorityRequired - 1;
    height.active = YES;

    NSMutableDictionary *entry = [@{@"card": card, @"trend": trend, @"metric": @(metric), @"height": height} mutableCopy];
    if (trend.secondary) {
        UILabel *first = [self diagnosticLabel:UIFontTextStyleCaption1];
        UILabel *second = [self diagnosticLabel:UIFontTextStyleCaption1];
        first.textColor = second.textColor = UIColor.secondaryLabelColor;
        UIStackView *legend = [[UIStackView alloc] initWithArrangedSubviews:@[first, second]];
        legend.spacing = 7;
        legend.alignment = UIStackViewAlignmentFirstBaseline;
        legend.distribution = UIStackViewDistributionFillEqually;
        entry[@"first"] = first;
        entry[@"second"] = second;
        entry[@"legend"] = legend;
        [card addArrangedSubview:legend];
    } else {
        UILabel *value = [self diagnosticLabel:UIFontTextStyleTitle2];
        // Size follows the Title2 text style (Dynamic Type); monospaced digits keep
        // the reading from jittering as values change.
        UIFont *readingBase = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle2];
        value.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleTitle2]
            scaledFontForFont:[UIFont monospacedDigitSystemFontOfSize:readingBase.pointSize
            weight:UIFontWeightSemibold]];
        value.adjustsFontSizeToFitWidth = YES;
        value.minimumScaleFactor = 0.7;
        value.numberOfLines = 1;
        entry[@"value"] = value;
        [card addArrangedSubview:value];
    }
    [card setCustomSpacing:4 afterView:card.arrangedSubviews.lastObject];
    [card addArrangedSubview:trend];
    return entry;
}

static NSAttributedString *ProcessLegend(NSString *symbol, NSString *series, NSString *value, UIColor *color, UIFont *font) {
    NSString *text = [NSString localizedStringWithFormat:@"%@ %@ %@", symbol, series, value ?: @"—"];
    NSMutableAttributedString *legend = [[NSMutableAttributedString alloc] initWithString:text
        attributes:@{NSForegroundColorAttributeName: UIColor.secondaryLabelColor, NSFontAttributeName: font}];
    [legend addAttribute:NSForegroundColorAttributeName value:color range:[text rangeOfString:symbol]];
    return legend;
}

- (void)segmentChanged {
    _selected = _segmented.selectedSegmentIndex;
    [self applyMetricVisibility];
}

- (void)applyMetricVisibility {
    _segmented.hidden = _wide;
    UIView *selected = _cells[_selected][@"card"];
    BOOL accessible = UIContentSizeCategoryIsAccessibilityCategory(self.traitCollection.preferredContentSizeCategory);
    for (NSDictionary *entry in _cells) {
        UIView *card = entry[@"card"];
        card.hidden = !_wide && card != selected;
        NSLayoutConstraint *height = entry[@"height"];
        height.constant = _wide ? 86 : 146;
        TrendView *trend = entry[@"trend"];
        trend.showsAxes = !_wide;
        UIStackView *legend = entry[@"legend"];
        legend.axis = accessible ? UILayoutConstraintAxisVertical : UILayoutConstraintAxisHorizontal;
        legend.alignment = accessible ? UIStackViewAlignmentFill : UIStackViewAlignmentFirstBaseline;
        [trend setNeedsDisplay];
    }
    for (UIStackView *row in _metricRows) row.hidden = !_wide && selected.superview != row;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    BOOL wide = _scroll.bounds.size.width >= 620 &&
        !UIContentSizeCategoryIsAccessibilityCategory(self.traitCollection.preferredContentSizeCategory);
    if (_wide != wide) {
        _wide = wide;
        [self applyMetricVisibility];
    }
}

- (void)telemetryChanged:(NSNotification *)notification {
    if (self.viewIfLoaded.window &&
        ([Telemetry.shared processForKey:_row[ProcessKey]] != _lastLiveRow ||
         ![[Telemetry.shared processGaugesForKey:_row[ProcessKey]] isEqualToDictionary:_lastGauges])) {
        [self refreshValues];
    }
}

- (void)refreshValues {
    if (!_cells.count) return;
    _lastLiveRow = [Telemetry.shared processForKey:_row[ProcessKey]];
    _lastGauges = [Telemetry.shared processGaugesForKey:_row[ProcessKey]];
    NSDictionary *live = _lastLiveRow;
    NSArray *history = [Telemetry.shared processHistoryForKey:_row[ProcessKey]];
    if (live && !SameProcessInstance(_row, live) && ![_row isEqualToDictionary:live]) {
        live = nil;
        history = @[];
    }
    NSDictionary *network = _lastGauges[@"processNetwork"], *energy = _lastGauges[@"processEnergy"];
    NSMutableDictionary *readings = [live mutableCopy] ?: [NSMutableDictionary dictionary];
    if (network) [readings addEntriesFromDictionary:network];
    if (energy) [readings addEntriesFromDictionary:energy];
    for (NSDictionary *entry in _cells) {
        NSInteger metric = [entry[@"metric"] integerValue];
        UILabel *valueLabel = entry[@"value"];
        TrendView *trend = entry[@"trend"];
        NSString *value = MetricReading(readings, metric, NO);
        if (!value && (metric == MetricNetwork || metric == MetricEnergy)) {
            NSDictionary *gauge = metric == MetricNetwork ? network : energy;
            trend.emptyText = [gauge[@"status"] isEqualToString:@"active"] ? L(@"等待样本…") : GaugeStatus(gauge);
        }
        if (trend.secondary) {
            BOOL disk = metric == MetricDisk;
            UILabel *first = entry[@"first"], *second = entry[@"second"];
            first.attributedText = ProcessLegend(@"━", disk ? L(@"读取") : L(@"下行"),
                Reading(readings[trend.primary], metric), trend.tintColor, first.font);
            second.attributedText = ProcessLegend(@"┄", disk ? L(@"写入") : L(@"上行"),
                Reading(readings[trend.secondary], metric), trend.tintColor, second.font);
        } else {
            valueLabel.text = value ?: @"—";
        }
        if (metric == MetricCPU) {
            double divisor = ProcessCPUDivisor();
            trend.upper = 100 * divisor;
            trend.axisScale = divisor;
        }
        trend.samples = history;
        [trend setNeedsDisplay];
    }
    for (NSString *key in _metadata) {
        NSNumber *number = readings[key];
        if (!number && [key isEqualToString:@"uniqueID"]) number = _row[key];
        NSString *value = number.stringValue;
        if (number && ([key isEqualToString:@"procAge"] || [key isEqualToString:@"cpuTime"])) value = ProcessDuration(number.doubleValue);
        if (number && [key isEqualToString:@"memResidentSize"]) value = Reading(number, MetricMemory);
        if (number && ([key isEqualToString:@"netRxBytes"] || [key isEqualToString:@"netTxBytes"])) {
            value = [NSString localizedStringWithFormat:@"%.2f MB", number.doubleValue / 1e6];
        }
        if (number && [key hasPrefix:@"energy"]) value = Reading(number, MetricEnergy);
        UILabel *label = _metadata[key];
        label.text = value ?: @"—";
        label.superview.hidden = !number && ![@[@"uniqueID", @"procAge", @"cpuTime"] containsObject:key];
    }
}
@end

// ---------------------------------------------------------------------------
// Outline-style process list, following the Apple HIG "Outline views" pattern:
// hierarchical data lives in the first column, parent containers carry a
// disclosure triangle, other columns show attributes, and column headings sort.
// ---------------------------------------------------------------------------

/// A node in the displayed hierarchy: either a group (parent) or a process.
@interface ProcessNode : NSObject
@property(nonatomic, strong) NSString *key;
@property(nonatomic, strong) NSString *title;
@property(nonatomic, strong) NSString *subtitle;
@property(nonatomic, assign) BOOL group;
@property(nonatomic, assign) NSUInteger depth;
@property(nonatomic, strong) NSDictionary *record;          // processes only
@property(nonatomic, strong) NSArray<ProcessNode *> *children;
@property(nonatomic, strong) NSDictionary *summary;         // groups only
@property(nonatomic, assign) BOOL expandedFlag;
@end

@implementation ProcessNode
@end

static UIView *ColumnDivider(UIView *container, UIView *column, CGFloat verticalInset) {
    UIView *line = [[UIView alloc] init];
    line.backgroundColor = UIColor.separatorColor;
    line.translatesAutoresizingMaskIntoConstraints = NO;
    [container addSubview:line];
    [NSLayoutConstraint activateConstraints:@[
        [line.leadingAnchor constraintEqualToAnchor:column.leadingAnchor],
        [line.topAnchor constraintEqualToAnchor:container.topAnchor constant:verticalInset],
        [line.bottomAnchor constraintEqualToAnchor:container.bottomAnchor constant:-verticalInset],
        [line.widthAnchor constraintEqualToConstant:1],
    ]];
    return line;
}

static UIView *FrozenNameColumn(UIView *container, NSLayoutConstraint *__strong *width) {
    UIView *column = [UIView new];
    column.clipsToBounds = YES;
    column.translatesAutoresizingMaskIntoConstraints = NO;
    [container addSubview:column];
    *width = [column.widthAnchor constraintEqualToConstant:180];
    [NSLayoutConstraint activateConstraints:@[
        [column.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
        [column.topAnchor constraintEqualToAnchor:container.topAnchor],
        [column.bottomAnchor constraintEqualToAnchor:container.bottomAnchor],
        *width,
    ]];
    UIView *divider = [UIView new];
    divider.backgroundColor = UIColor.separatorColor;
    divider.userInteractionEnabled = NO;
    divider.translatesAutoresizingMaskIntoConstraints = NO;
    [column addSubview:divider];
    [NSLayoutConstraint activateConstraints:@[
        [divider.trailingAnchor constraintEqualToAnchor:column.trailingAnchor],
        [divider.topAnchor constraintEqualToAnchor:column.topAnchor],
        [divider.bottomAnchor constraintEqualToAnchor:column.bottomAnchor],
        [divider.widthAnchor constraintEqualToConstant:1],
    ]];
    return column;
}

@interface ProcessOutlineHeaderCell : UITableViewHeaderFooterView
@property(nonatomic, strong) UILabel *nameLabel;
@property(nonatomic, strong) NSArray<UILabel *> *metricLabels;
@property(nonatomic, copy) void (^onMetricTap)(NSInteger metric);
- (void)layoutColumnsWithFixedWidth:(CGFloat)fixedWidth metricWidth:(CGFloat)metricWidth count:(NSUInteger)count;
- (void)setFrozenColumnOffset:(CGFloat)offset;
- (void)setSortMetric:(NSInteger)metric descending:(BOOL)descending grouped:(BOOL)grouped;
@end

@implementation ProcessOutlineHeaderCell {
    NSMutableArray<NSLayoutConstraint *> *_metricConstraints;
    NSMutableArray<UIView *> *_dividers;
    UIView *_nameColumn;
    NSLayoutConstraint *_nameColumnWidth;
    CGFloat _frozenOffset;
}

- (instancetype)initWithReuseIdentifier:(NSString *)identifier {
    if ((self = [super initWithReuseIdentifier:identifier])) {
        _metricConstraints = [NSMutableArray array];
        _dividers = [NSMutableArray array];
        UIBackgroundConfiguration *background = UIBackgroundConfiguration.listPlainHeaderFooterConfiguration;
        background.backgroundColor = UIColor.systemGroupedBackgroundColor;
        self.backgroundConfiguration = background;
        _nameColumn = FrozenNameColumn(self.contentView, &_nameColumnWidth);
        _nameColumn.backgroundColor = UIColor.systemGroupedBackgroundColor;
        _nameLabel = [[UILabel alloc] init];
        _nameLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
        _nameLabel.adjustsFontForContentSizeCategory = YES;
        _nameLabel.accessibilityTraits |= UIAccessibilityTraitHeader;
        _nameLabel.accessibilityTraits |= UIAccessibilityTraitButton;
        _nameLabel.userInteractionEnabled = YES;
        [_nameLabel addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(metricTapped:)]];
        _nameLabel.textColor = UIColor.secondaryLabelColor;
        _nameLabel.text = L(@"进程");
        _nameLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _nameLabel.adjustsFontSizeToFitWidth = YES;
        _nameLabel.minimumScaleFactor = 0.8;
        [_nameColumn addSubview:_nameLabel];
        [NSLayoutConstraint activateConstraints:@[
            [_nameLabel.leadingAnchor constraintEqualToAnchor:_nameColumn.leadingAnchor constant:kScreenInset],
            [_nameLabel.trailingAnchor constraintEqualToAnchor:_nameColumn.trailingAnchor constant:-kScreenInset],
            [_nameLabel.centerYAnchor constraintEqualToAnchor:_nameColumn.centerYAnchor],
        ]];
        NSMutableArray *labels = [NSMutableArray array];
        for (NSUInteger metric = 0; metric < ProcessMetricCount; metric++) {
            UILabel *title = [[UILabel alloc] init];
            title.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
            title.adjustsFontForContentSizeCategory = YES;
            title.textColor = UIColor.secondaryLabelColor;
            title.textAlignment = NSTextAlignmentRight;
            title.adjustsFontSizeToFitWidth = YES;
            title.minimumScaleFactor = 0.8;
            title.text = MetricTitles()[metric];
            title.translatesAutoresizingMaskIntoConstraints = NO;
            [self.contentView addSubview:title];
            [title.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor].active = YES;
            NSLayoutConstraint *leading = [title.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor];
            NSLayoutConstraint *width = [title.widthAnchor constraintEqualToConstant:kMetricWidth - kMetricTrailing];
            leading.active = YES;
            width.active = YES;
            [_metricConstraints addObject:leading];
            [_metricConstraints addObject:width];
            [_dividers addObject:ColumnDivider(self.contentView, title, 8)];
            UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(metricTapped:)];
            [title addGestureRecognizer:tap];
            title.userInteractionEnabled = YES;
            [labels addObject:title];
        }
        _metricLabels = labels;
        [self.contentView bringSubviewToFront:_nameColumn];
    }
    return self;
}

- (void)metricTapped:(UITapGestureRecognizer *)gesture {
    UILabel *label = (UILabel *)gesture.view;
    if (label == _nameLabel) {
        if (_onMetricTap) _onMetricTap(MetricName);
        return;
    }
    NSUInteger index = [_metricLabels indexOfObject:label];
    if (index == NSNotFound || !_onMetricTap) return;
    _onMetricTap(index);
}

- (void)layoutColumnsWithFixedWidth:(CGFloat)fixedWidth metricWidth:(CGFloat)metricWidth count:(NSUInteger)count {
    _nameColumnWidth.constant = fixedWidth;
    for (NSUInteger index = 0; index < _metricLabels.count; index++) {
        _metricLabels[index].hidden = index >= count;
        _dividers[index].hidden = index == 0 || index >= count;
        _metricConstraints[index * 2].constant = fixedWidth + metricWidth * index;
        _metricConstraints[index * 2 + 1].constant = metricWidth - kMetricTrailing;
    }
}

- (void)setFrozenColumnOffset:(CGFloat)offset {
    CGFloat clamped = MAX(0, offset);
    if (_frozenOffset != clamped) {
        _frozenOffset = clamped;
        _nameColumn.transform = CGAffineTransformMakeTranslation(clamped, 0);
    }
}

- (void)setSortMetric:(NSInteger)metric descending:(BOOL)descending grouped:(BOOL)grouped {
    _nameLabel.text = grouped ? L(@"App 与服务") : L(@"进程");
    if (metric == MetricName) _nameLabel.text = [_nameLabel.text stringByAppendingString:descending ? @" ↓" : @" ↑"];
    _nameLabel.textColor = metric == MetricName ? self.tintColor : UIColor.secondaryLabelColor;
    NSArray *titles = MetricTitles();
    for (NSUInteger index = 0; index < _metricLabels.count; index++) {
        UILabel *label = _metricLabels[index];
        BOOL on = index == metric;
        NSString *title = titles[index];
        if (index == MetricDisk || index == MetricNetwork) {
            title = index == MetricDisk ? L(@"磁盘 R/W") : L(@"网络 ↓/↑");
            label.numberOfLines = 2;
            title = [title stringByAppendingString:@"\nMB/s"];
        }
        label.text = on ? [NSString stringWithFormat:@"%@ %@", title, descending ? @"↓" : @"↑"] : title;
        label.textColor = on ? MetricColor(index) : UIColor.secondaryLabelColor;
    }
}
@end

@interface ProcessOutlineCell : UITableViewCell
@property(nonatomic, strong) ProcessNode *node;
- (void)layoutColumnsWithFixedWidth:(CGFloat)fixedWidth metricWidth:(CGFloat)metricWidth count:(NSUInteger)count;
- (void)setFrozenColumnOffset:(CGFloat)offset;
- (void)applyNode:(ProcessNode *)node;
- (void)applyValuesToNode:(ProcessNode *)node;
- (void)setExpanded:(BOOL)expanded animated:(BOOL)animated;
@end

@implementation ProcessOutlineCell {
    UILabel *_titleLabel, *_subtitleLabel;
    UIView *_disclosure;
    NSMutableArray<UILabel *> *_metricLabels;
    NSMutableArray<NSLayoutConstraint *> *_metricConstraints;
    NSMutableArray<UIView *> *_dividers;
    UIView *_nameColumn;
    NSLayoutConstraint *_nameColumnWidth;
    NSLayoutConstraint *_titleLeading;
    CGFloat _frozenOffset;
}

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)identifier {
    if ((self = [super initWithStyle:UITableViewCellStyleDefault reuseIdentifier:identifier])) {
        _metricLabels = [NSMutableArray array];
        _metricConstraints = [NSMutableArray array];
        _dividers = [NSMutableArray array];

        _nameColumn = FrozenNameColumn(self.contentView, &_nameColumnWidth);
        _disclosure = [[UIView alloc] init];
        _disclosure.userInteractionEnabled = NO;
        _disclosure.translatesAutoresizingMaskIntoConstraints = NO;
        [_nameColumn addSubview:_disclosure];
        [_disclosure.widthAnchor constraintEqualToConstant:kDisclosureSize].active = YES;
        [_disclosure.heightAnchor constraintEqualToConstant:kDisclosureSize].active = YES;
        [_disclosure.leadingAnchor constraintEqualToAnchor:_nameColumn.leadingAnchor constant:kScreenInset].active = YES;
        [_disclosure.centerYAnchor constraintEqualToAnchor:_nameColumn.centerYAnchor].active = YES;

        _titleLabel = [[UILabel alloc] init];
        _titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
        _titleLabel.adjustsFontForContentSizeCategory = YES;
        _titleLabel.textColor = UIColor.labelColor;
        // Center-truncated ellipsis keeps the start and end of long names visible,
        // per the HIG guidance for wide outline cells.
        _titleLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
        _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _subtitleLabel = [[UILabel alloc] init];
        _subtitleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption2];
        _subtitleLabel.adjustsFontForContentSizeCategory = YES;
        _subtitleLabel.textColor = UIColor.secondaryLabelColor;
        _subtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        [self.contentView addSubview:_subtitleLabel];

        UIStackView *names = [[UIStackView alloc] initWithArrangedSubviews:@[_titleLabel, _subtitleLabel]];
        names.axis = UILayoutConstraintAxisVertical;
        names.spacing = 1;
        names.translatesAutoresizingMaskIntoConstraints = NO;
        [_nameColumn addSubview:names];
        _titleLeading = [names.leadingAnchor constraintEqualToAnchor:_nameColumn.leadingAnchor constant:kTopLevelTextInset];
        [NSLayoutConstraint activateConstraints:@[
            _titleLeading,
            [names.centerYAnchor constraintEqualToAnchor:_nameColumn.centerYAnchor],
            [names.trailingAnchor constraintLessThanOrEqualToAnchor:_nameColumn.trailingAnchor constant:-4],
        ]];

        for (NSUInteger index = 0; index < ProcessMetricCount; index++) {
            UILabel *label = [[UILabel alloc] init];
            // Row metrics stay aligned in a column, so keep monospaced digits while
            // taking the size from the Footnote text style.
            UIFont *metricBase = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
            label.font = [UIFont monospacedDigitSystemFontOfSize:metricBase.pointSize
                weight:UIFontWeightRegular];
            label.adjustsFontForContentSizeCategory = YES;
            label.adjustsFontSizeToFitWidth = YES;
            label.minimumScaleFactor = 0.8;
            label.textAlignment = NSTextAlignmentRight;
            label.translatesAutoresizingMaskIntoConstraints = NO;
            [_metricLabels addObject:label];
            [self.contentView addSubview:label];
            [label.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor].active = YES;
            NSLayoutConstraint *leading = [label.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor];
            NSLayoutConstraint *width = [label.widthAnchor constraintEqualToConstant:kMetricWidth - kMetricTrailing];
            leading.active = YES;
            width.active = YES;
            [_metricConstraints addObject:leading];
            [_metricConstraints addObject:width];
            UIView *divider = ColumnDivider(self.contentView, label, 0);
            divider.alpha = 0.45;
            [_dividers addObject:divider];
        }
        [self.contentView bringSubviewToFront:_nameColumn];
        self.contentView.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
        _nameColumn.backgroundColor = self.contentView.backgroundColor;
        self.selectionStyle = UITableViewCellSelectionStyleDefault;
    }
    return self;
}

- (void)layoutColumnsWithFixedWidth:(CGFloat)fixedWidth metricWidth:(CGFloat)metricWidth count:(NSUInteger)count {
    _nameColumnWidth.constant = fixedWidth;
    // Top-level rows align with the header; children indent one step per level.
    CGFloat indent = kTopLevelTextInset + _node.depth * kIndentPerLevel;
    _titleLeading.constant = indent;
    for (NSUInteger index = 0; index < _metricLabels.count; index++) {
        _metricLabels[index].hidden = index >= count;
        _dividers[index].hidden = index == 0 || index >= count;
        _metricConstraints[index * 2].constant = fixedWidth + metricWidth * index;
        _metricConstraints[index * 2 + 1].constant = metricWidth - kMetricTrailing;
    }
}

- (void)setFrozenColumnOffset:(CGFloat)offset {
    // During rubber-band overscroll the content offset leaves the bounds; clamping
    // keeps the frozen name column pinned to the leading edge instead of sliding.
    CGFloat clamped = MAX(0, offset);
    if (_frozenOffset != clamped) {
        _frozenOffset = clamped;
        _nameColumn.transform = CGAffineTransformMakeTranslation(clamped, 0);
    }
}

- (void)applyNode:(ProcessNode *)node {
    _node = node;
    _titleLabel.text = node.title;
    _subtitleLabel.text = node.subtitle.length ? node.subtitle : nil;
    _subtitleLabel.hidden = !node.subtitle.length;

    // Parent containers get a disclosure chevron; leaves do not. One glyph is rotated
    // rather than swapped between two images, so the turn can be animated.
    _disclosure.hidden = !node.group;
    _disclosure.accessibilityLabel = node.group ? (node.expandedFlag ? L(@"收起") : L(@"展开")) : nil;
    if (node.group) {
        UIImageView *view = [_disclosure.subviews firstObject];
        if (!view) {
            view = [[UIImageView alloc] initWithFrame:CGRectMake(0, 0, kDisclosureSize, kDisclosureSize)];
            view.contentMode = UIViewContentModeCenter;
            view.tintColor = UIColor.tertiaryLabelColor;
            view.image = [UIImage systemImageNamed:@"chevron.right"];
            [_disclosure addSubview:view];
        }
        // Cancel any in-flight rotation and snap to the target angle: cell reuse must
        // not inherit a stale transform, and the turn is animated on toggle instead.
        [view.layer removeAllAnimations];
        view.transform = CGAffineTransformMakeRotation(node.expandedFlag ? M_PI_2 : 0);
    }

    [self applyValuesToNode:node];
}

/// Rotates the disclosure chevron to match the node's expansion state. Animated on
/// toggle so the turn reads as cause-and-effect rather than a snap.
- (void)setExpanded:(BOOL)expanded animated:(BOOL)animated {
    UIImageView *view = [_disclosure.subviews firstObject];
    if (!view) return;
    CGFloat angle = expanded ? M_PI_2 : 0;
    _disclosure.accessibilityLabel = expanded ? L(@"收起") : L(@"展开");
    if (!animated || UIAccessibilityIsReduceMotionEnabled()) {
        view.transform = CGAffineTransformMakeRotation(angle);
        return;
    }
    [UIView animateWithDuration:0.25 delay:0 options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionBeginFromCurrentState
        animations:^{ view.transform = CGAffineTransformMakeRotation(angle); }
        completion:nil];
}

/// Refreshes only the metric numbers and the accessibility summary. Safe to call on
/// every telemetry tick: it touches no constraints, no subviews, and no cell identity.
- (void)applyValuesToNode:(ProcessNode *)node {
    _node = node;
    NSDictionary *values = node.group ? node.summary : node.record;
    for (NSUInteger index = 0; index < _metricLabels.count; index++) {
        NSString *reading = MetricReading(values, index, YES);
        _metricLabels[index].text = reading ?: @"—";
        _metricLabels[index].textColor = reading ? UIColor.labelColor : UIColor.tertiaryLabelColor;
    }
    self.accessibilityLabel = [NSString stringWithFormat:L(@"%@，CPU %@，内存 %@"), node.title,
        Reading(values[ProcessCPU], MetricCPU) ?: @"—", Reading(values[ProcessMemory], MetricMemory) ?: @"—"];
    self.accessibilityTraits = node.group ? UIAccessibilityTraitButton : UIAccessibilityTraitNone;
}
@end

@interface ProcessMetricsScrollView : UIScrollView
@property(nonatomic) CGFloat frozenWidth;
@end

@implementation ProcessMetricsScrollView
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)recognizer {
    if (recognizer == self.panGestureRecognizer) {
        CGPoint position = [self.panGestureRecognizer locationInView:self];
        CGPoint movement = [self.panGestureRecognizer translationInView:self];
        CGPoint velocity = [self.panGestureRecognizer velocityInView:self];
        CGFloat start = position.x - movement.x - CGRectGetMinX(self.bounds);
        if (start < self.frozenWidth || fabs(velocity.x) < fabs(velocity.y)) return NO;
    }
    return [super gestureRecognizerShouldBegin:recognizer];
}
@end

@implementation ProcessesController {
    UITableView *_table;
    ProcessMetricsScrollView *_horizontal;
    NSDictionary *_tableGauges;
    BOOL _visiblePublicationQueued;
    BOOL _processPageActive;
    NSTimeInterval _nextVisibleRefresh;
    UILabel *_status;
    UISegmentedControl *_groupControl;
    NSArray<NSDictionary *> *_source;
    NSString *_lastStatus;
    NSArray<ProcessNode *> *_visible;
    NSMutableDictionary<NSString *, NSNumber *> *_expanded;
    NSString *_structureSignature;
    BOOL _structureValid;
    BOOL _updatingGroupRows;
    BOOL _pendingStructureRefresh;
    BOOL _grouped;
    BOOL _normalizedCPU;
    NSInteger _sortMetric;
    BOOL _sortDescending;
    CGFloat _fixedWidth, _metricWidth;
    NSUInteger _columnCount;
    NSString *_headerIdentifier, *_cellIdentifier;
}

static const CGFloat kRowHeight = 56;

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = L(@"进程");
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"gearshape"]
        style:UIBarButtonItemStylePlain target:self action:@selector(showSettings)];
    self.navigationItem.rightBarButtonItem.accessibilityLabel = L(@"设置");
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    _visible = @[];
    _expanded = [NSMutableDictionary dictionary];
    _sortMetric = MetricCPU;
    _sortDescending = YES;
    _grouped = YES;
    _fixedWidth = 180;
    _metricWidth = kMetricWidth;
    _columnCount = ProcessMetricCount;
    _headerIdentifier = @"ProcessOutlineHeader";
    _cellIdentifier = @"ProcessOutlineCell";

    _table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    _table.translatesAutoresizingMaskIntoConstraints = NO;
    [_table registerClass:ProcessOutlineCell.class forCellReuseIdentifier:_cellIdentifier];
    [_table registerClass:ProcessOutlineHeaderCell.class forHeaderFooterViewReuseIdentifier:_headerIdentifier];
    _table.dataSource = self;
    _table.delegate = self;
    _table.rowHeight = kRowHeight;
    _table.sectionHeaderTopPadding = 0;
    _table.separatorStyle = UITableViewCellSeparatorStyleSingleLine;
    _table.separatorInset = UIEdgeInsetsZero;
    _table.cellLayoutMarginsFollowReadableWidth = NO;
    _table.alwaysBounceVertical = NO;
    _table.backgroundColor = UIColor.systemGroupedBackgroundColor;
    [self setContentScrollView:_table forEdge:NSDirectionalRectEdgeTop];
    _horizontal = [ProcessMetricsScrollView new];
    _horizontal.translatesAutoresizingMaskIntoConstraints = NO;
    _horizontal.directionalLockEnabled = YES;
    // Keep UIKit's default rubber-band overscroll; disabling bounces makes the
    // horizontal pan feel dead against the edges.
    _horizontal.bounces = YES;
    _horizontal.alwaysBounceHorizontal = NO;
    _horizontal.decelerationRate = UIScrollViewDecelerationRateNormal;
    _horizontal.frozenWidth = _fixedWidth;
    _horizontal.delegate = self;
    _horizontal.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [self.view addSubview:_horizontal];
    [_horizontal addSubview:_table];
    UILayoutGuide *horizontalFrame = _horizontal.frameLayoutGuide;
    UILayoutGuide *horizontalContent = _horizontal.contentLayoutGuide;
    NSLayoutConstraint *preferredWidth = [_table.widthAnchor constraintEqualToAnchor:horizontalFrame.widthAnchor];
    preferredWidth.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        [_table.leadingAnchor constraintEqualToAnchor:horizontalContent.leadingAnchor],
        [_table.trailingAnchor constraintEqualToAnchor:horizontalContent.trailingAnchor],
        [_table.topAnchor constraintEqualToAnchor:horizontalContent.topAnchor],
        [_table.bottomAnchor constraintEqualToAnchor:horizontalContent.bottomAnchor],
        [_table.heightAnchor constraintEqualToAnchor:horizontalFrame.heightAnchor],
        [_table.widthAnchor constraintGreaterThanOrEqualToAnchor:horizontalFrame.widthAnchor],
        [_table.widthAnchor constraintGreaterThanOrEqualToConstant:1450],
        preferredWidth,
    ]];

    // Grouping switch sits below the navigation bar as a compact, secondary control.
    _groupControl = [[UISegmentedControl alloc] initWithItems:@[L(@"按 App"), L(@"按进程")]];
    _groupControl.selectedSegmentIndex = 0;
    _groupControl.accessibilityLabel = L(@"分组方式");
    _groupControl.translatesAutoresizingMaskIntoConstraints = NO;
    [_groupControl addTarget:self action:@selector(groupChanged) forControlEvents:UIControlEventValueChanged];
    UIView *groupHeader = [UIView new];
    groupHeader.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:groupHeader];
    [groupHeader addSubview:_groupControl];

    _status = [[UILabel alloc] init];
    _status.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    _status.adjustsFontForContentSizeCategory = YES;
    _status.textColor = UIColor.secondaryLabelColor;
    _status.textAlignment = NSTextAlignmentCenter;
    _status.numberOfLines = 0;
    _status.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_status];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [groupHeader.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [groupHeader.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [groupHeader.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [_groupControl.topAnchor constraintEqualToAnchor:groupHeader.topAnchor constant:8],
        [_groupControl.bottomAnchor constraintEqualToAnchor:groupHeader.bottomAnchor constant:-8],
        [_groupControl.leadingAnchor constraintEqualToAnchor:groupHeader.leadingAnchor constant:kScreenInset],
        [_groupControl.trailingAnchor constraintLessThanOrEqualToAnchor:groupHeader.trailingAnchor constant:-kScreenInset],
        [_horizontal.topAnchor constraintEqualToAnchor:groupHeader.bottomAnchor],
        [_horizontal.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [_horizontal.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [_horizontal.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [_status.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:24],
        [_status.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-24],
        [_status.centerYAnchor constraintEqualToAnchor:_table.centerYAnchor],
    ]];

    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(telemetryChanged:) name:TelemetryDidUpdate object:nil];
    [self reloadFromTelemetry];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    _processPageActive = YES;
    _nextVisibleRefresh = 0;
    [self reloadFromTelemetry];
    [self publishVisibleProcesses];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    _processPageActive = NO;
    [Telemetry.shared setVisibleGaugeProcesses:@[]];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self updateDetailSize:self.presentedViewController];
    CGFloat textHeight = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline].lineHeight +
        [UIFont preferredFontForTextStyle:UIFontTextStyleCaption2].lineHeight;
    CGFloat rowHeight = MAX(kRowHeight, ceil(textHeight) + 14);
    if (_table.rowHeight != rowHeight) _table.rowHeight = rowHeight;
    CGFloat width = _table.bounds.size.width;
    if (width <= 0) return;
    NSUInteger count = ProcessMetricCount;
    CGFloat fixedWidth = MIN(300, MAX(145, floor(self.view.safeAreaLayoutGuide.layoutFrame.size.width * 0.25)));
    CGFloat metricWidth = MAX(kMetricTrailing, (width - fixedWidth) / count);
    if (fixedWidth == _fixedWidth && metricWidth == _metricWidth && count == _columnCount) return;
    _fixedWidth = fixedWidth;
    _metricWidth = metricWidth;
    _columnCount = count;
    _horizontal.frozenWidth = fixedWidth;
    _horizontal.horizontalScrollIndicatorInsets = UIEdgeInsetsMake(0, fixedWidth, 0, 0);
    if (_sortMetric >= (NSInteger)count) {
        _sortMetric = MetricCPU;
        _sortDescending = YES;
        [self refreshDisplayed];
    }
    for (UITableViewCell *cell in _table.visibleCells) {
        if ([cell isKindOfClass:ProcessOutlineCell.class]) {
            [(ProcessOutlineCell *)cell layoutColumnsWithFixedWidth:_fixedWidth metricWidth:_metricWidth count:_columnCount];
        }
    }
    ProcessOutlineHeaderCell *header = (ProcessOutlineHeaderCell *)[_table headerViewForSection:0];
    [header layoutColumnsWithFixedWidth:_fixedWidth metricWidth:_metricWidth count:_columnCount];
    [self updateFrozenColumns];
}

- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    if (scrollView == _horizontal) [self updateFrozenColumns];
}

- (void)updateFrozenColumns {
    CGFloat offset = _horizontal.contentOffset.x;
    for (ProcessOutlineCell *cell in _table.visibleCells) [cell setFrozenColumnOffset:offset];
    [(ProcessOutlineHeaderCell *)[_table headerViewForSection:0] setFrozenColumnOffset:offset];
}

- (void)showSettings { if (self.openSettings) self.openSettings(); }

- (void)groupChanged {
    _grouped = _groupControl.selectedSegmentIndex == 0;
    _structureValid = NO;
    _nextVisibleRefresh = 0;
    [self refreshDisplayed];
}

- (void)telemetryChanged:(NSNotification *)notification {
    if (!self.isViewLoaded || !self.view.window) return;
    [self reloadFromTelemetry];
}

- (void)reloadFromTelemetry {
    // Keep telemetry from replacing cells while UIKit is animating their indexes.
    if (_updatingGroupRows) return;
    NSArray<NSDictionary *> *processes = Telemetry.shared.processes;
    _status.hidden = processes.count > 0;
    if (!processes.count) {
        NSString *status = L(Telemetry.shared.processProbe ?: @"等待进程数据…");
        if (![_lastStatus isEqualToString:status]) {
            _status.text = status;
            _lastStatus = status;
        }
    }
    BOOL normalized = ProcessCPUDivisor() > 1;
    NSDictionary *gauges = Telemetry.shared.processTableGauges;
    if (processes == _source && normalized == _normalizedCPU && [_tableGauges isEqualToDictionary:gauges]) return;
    _tableGauges = gauges;
    _normalizedCPU = normalized;
    _source = processes;
    [self refreshDisplayed];
}

/// A signature that captures everything affecting row identity, order, and grouping.
/// Metric values are deliberately excluded: they change every sample but never change
/// which rows exist or their order, so a matching signature means we can refresh the
/// visible cells' numbers in place instead of rebuilding the whole table.
- (NSString *)structureSignatureForSource:(NSArray *)source grouped:(BOOL)grouped {
    NSMutableString *signature = [NSMutableString stringWithCapacity:source.count * 12];
    [signature appendFormat:@"%ld|%d|%ld|%d|", (long)source.count, grouped, (long)_sortMetric, _sortDescending];
    for (NSDictionary *row in source) {
        [signature appendFormat:@",%@,%@,%@", row[ProcessKey],
            row[@"appGroupKey"] ?: @"", row[ProcessPID] ?: @""];
    }
    return signature;
}

/// Builds the flat, displayable node list from the hierarchy rules.
- (void)refreshDisplayed {
    if (_updatingGroupRows) {
        _pendingStructureRefresh = YES;
        return;
    }
    NSMutableArray *combined = [NSMutableArray arrayWithCapacity:_source.count];
    for (NSDictionary *row in _source) {
        NSMutableDictionary *record = [row mutableCopy];
        NSDictionary *gauge = _tableGauges[row[ProcessKey]];
        if (gauge) [record addEntriesFromDictionary:gauge];
        if (record[ProcessDiskRead] || record[ProcessDiskWrite]) {
            record[@"diskRate"] = @([record[ProcessDiskRead] doubleValue] + [record[ProcessDiskWrite] doubleValue]);
        }
        if (record[@"netDown"] || record[@"netUp"]) {
            record[@"networkRate"] = @([record[@"netDown"] doubleValue] + [record[@"netUp"] doubleValue]);
        }
        [combined addObject:record];
    }
    NSArray *rows = [self sortedRows:combined];

    // Fast path: when the row set, order, grouping, sort, and expansion are unchanged,
    // the existing node tree is still valid. Swap in the fresh records and refresh only
    // the visible cells' numbers — no node allocation, no reloadData.
    NSString *signature = [self structureSignatureForSource:rows grouped:_grouped];
    if (_structureValid && [_structureSignature isEqualToString:signature]) {
        NSMutableDictionary *byKey = [NSMutableDictionary dictionaryWithCapacity:rows.count];
        for (NSDictionary *row in rows) byKey[row[ProcessKey]] = row;
        for (ProcessNode *node in _visible) {
            NSDictionary *fresh = node.record ? byKey[node.key] : nil;
            if (node.record) {
                node.record = fresh ?: node.record;
            } else {
                // A group's summary aggregates every child, so swap in the fresh
                // child records and recompute the summary.
                for (ProcessNode *child in node.children) {
                    NSDictionary *value = byKey[child.key];
                    if (value) child.record = value;
                }
                node.summary = [self summaryForChildren:node.children];
            }
        }
        [self refreshVisibleValues];
        [self publishVisibleProcesses];
        return;
    }
    _structureSignature = signature;
    _structureValid = YES;

    NSMutableArray<ProcessNode *> *leaves = [NSMutableArray array];
    for (NSDictionary *row in rows) {
        ProcessNode *node = [[ProcessNode alloc] init];
        node.record = row;
        node.key = row[ProcessKey];
        node.title = ProcessTitle(row);
        NSNumber *pid = row[ProcessPID];
        node.subtitle = pid ? [NSString stringWithFormat:L(@"PID %@"), pid] : nil;
        [leaves addObject:node];
    }

    if (!_grouped) {
        _visible = leaves;
        [_table reloadData];
        [self layoutVisibleCells];
        [self publishVisibleProcesses];
        return;
    }

    static NSString *const otherProcesses = @"system";
    NSMutableDictionary<NSString *, NSMutableArray<ProcessNode *> *> *buckets = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *order = [NSMutableArray array];
    for (ProcessNode *leaf in leaves) {
        NSString *bucket = leaf.record[@"appGroupKey"] ?: otherProcesses;
        NSMutableArray *list = buckets[bucket];
        if (!list) { list = [NSMutableArray array]; buckets[bucket] = list; [order addObject:bucket]; }
        leaf.depth = 1;
        [list addObject:leaf];
    }

    // Traverse the already sorted children, then sort the groups by aggregate value.
    NSString *sortKey = _sortMetric == MetricName ? nil : MetricKeys()[_sortMetric];
    BOOL descending = _sortDescending;
    NSMutableArray<ProcessNode *> *parents = [NSMutableArray array];
    for (NSString *bucket in order) {
        NSArray<ProcessNode *> *children = buckets[bucket];
        ProcessNode *parent = [[ProcessNode alloc] init];
        parent.group = YES;
        parent.depth = 0;
        parent.key = [NSString stringWithFormat:@"group:%@", bucket];
        parent.children = children;
        parent.title = children[0].record[@"appGroupName"] ?: L(@"系统与其他进程");
        parent.subtitle = [NSString localizedStringWithFormat:L(@"%lu 个运行进程"), (unsigned long)children.count];
        parent.summary = [self summaryForChildren:children];
        NSNumber *flag = _expanded[parent.key];
        parent.expandedFlag = flag ? flag.boolValue : order.count == 1;
        [parents addObject:parent];
    }

    NSComparator parentComparator = ^NSComparisonResult(ProcessNode *a, ProcessNode *b) {
        NSComparisonResult result = SortValues(sortKey ? a.summary[sortKey] : a.title,
                                               sortKey ? b.summary[sortKey] : b.title, descending);
        return result == NSOrderedSame ? [a.key compare:b.key options:NSNumericSearch] : result;
    };
    [parents sortUsingComparator:parentComparator];

    NSMutableArray<ProcessNode *> *flat = [NSMutableArray array];
    for (ProcessNode *parent in parents) {
        [flat addObject:parent];
        if (parent.expandedFlag) [flat addObjectsFromArray:parent.children];
    }
    _visible = flat;
    [_table reloadData];
    [self layoutVisibleCells];
    [self publishVisibleProcesses];
}

- (NSDictionary *)summaryForChildren:(NSArray<ProcessNode *> *)children {
    if (children.count == 1) return children[0].record;
    NSMutableDictionary *summary = [NSMutableDictionary dictionary];
    NSArray *keys = @[ProcessCPU, ProcessMemory, ProcessDiskRead, ProcessDiskWrite, @"diskRate", @"cpuTime",
        @"netDown", @"netUp", @"networkRate", @"threadCount", @"memResidentSize", @"intWakeups"];
    for (NSString *key in keys) {
        NSUInteger available = 0;
        double sum = 0;
        for (ProcessNode *child in children) {
            NSNumber *value = child.record[key];
            if (!value) continue;
            sum += value.doubleValue;
            available++;
        }
        // A partially observed group would understate the network throughput.
        if (available && (![key hasPrefix:@"net"] || available == children.count)) summary[key] = @(sum);
    }
    return summary;
}

- (void)publishVisibleProcesses {
    if (!_processPageActive || _visiblePublicationQueued || CACurrentMediaTime() < _nextVisibleRefresh) return;
    _visiblePublicationQueued = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_visiblePublicationQueued = NO;
        if (!self->_processPageActive) return;
        NSMutableOrderedSet *rows = [NSMutableOrderedSet orderedSet];
        NSArray *indexes = [self->_table.indexPathsForVisibleRows sortedArrayUsingSelector:@selector(compare:)];
        if (!indexes.count) return;
        self->_nextVisibleRefresh = CACurrentMediaTime() + MAX(6, Telemetry.shared.samplingInterval * 3);
        for (NSIndexPath *index in indexes) {
            if (index.row >= self->_visible.count) continue;
            ProcessNode *node = self->_visible[index.row];
            if (node.record) [rows addObject:node.record];
            if (rows.count == 12) break;
        }
        // Use remaining capacity for collapsed groups whose full membership fits.
        for (NSIndexPath *index in indexes) {
            if (index.row >= self->_visible.count) continue;
            ProcessNode *node = self->_visible[index.row];
            if (node.expandedFlag || rows.count + node.children.count > 12) continue;
            for (ProcessNode *child in node.children) [rows addObject:child.record];
        }
        [Telemetry.shared setVisibleGaugeProcesses:rows.array];
    });
}

- (void)scrollViewDidEndDragging:(UIScrollView *)scrollView willDecelerate:(BOOL)decelerate {
    if (!decelerate) [self scrollViewDidEndDecelerating:scrollView];
}

- (void)scrollViewDidEndDecelerating:(UIScrollView *)scrollView {
    _nextVisibleRefresh = 0;
    [self publishVisibleProcesses];
}

- (NSArray *)sortedRows:(NSArray *)rows {
    NSString *key = _sortMetric == MetricName ? nil : MetricKeys()[_sortMetric];
    BOOL descending = _sortDescending;
    return [rows sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSComparisonResult result = SortValues(key ? a[key] : ProcessTitle(a), key ? b[key] : ProcessTitle(b), descending);
        return result == NSOrderedSame ? [a[ProcessKey] compare:b[ProcessKey] options:NSNumericSearch] : result;
    }];
}

- (void)sortToMetric:(NSInteger)metric {
    if (metric == _sortMetric) _sortDescending = !_sortDescending;
    else { _sortMetric = metric; _sortDescending = metric != MetricName; }
    _structureValid = NO;
    _nextVisibleRefresh = 0;
    [self refreshDisplayed];
}

- (void)layoutVisibleCells {
    for (UITableViewCell *cell in _table.visibleCells) {
        if ([cell isKindOfClass:ProcessOutlineCell.class]) {
            ProcessOutlineCell *row = (ProcessOutlineCell *)cell;
            [row layoutColumnsWithFixedWidth:_fixedWidth metricWidth:_metricWidth count:_columnCount];
        }
    }
}

/// Updates the metric numbers of the on-screen rows in place. Structure, order,
/// constraints, and cell identity are untouched, so this avoids a reloadData pass
/// (re-dequeue, re-applyNode, layout) on every 1 Hz telemetry tick.
- (void)refreshVisibleValues {
    NSArray<NSIndexPath *> *indexes = [_table.indexPathsForVisibleRows sortedArrayUsingSelector:@selector(compare:)];
    for (NSIndexPath *index in indexes) {
        if (index.row >= _visible.count) continue;
        UITableViewCell *cell = [_table cellForRowAtIndexPath:index];
        if (![cell isKindOfClass:ProcessOutlineCell.class]) continue;
        [(ProcessOutlineCell *)cell applyValuesToNode:_visible[index.row]];
    }
}

#pragma mark - Table data source

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return _visible.count;
}

- (nullable UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section {
    ProcessOutlineHeaderCell *header =
        (ProcessOutlineHeaderCell *)[tableView dequeueReusableHeaderFooterViewWithIdentifier:_headerIdentifier];
    if (!header) header = [[ProcessOutlineHeaderCell alloc] initWithReuseIdentifier:_headerIdentifier];
    __weak typeof(self) weakSelf = self;
    header.onMetricTap = ^(NSInteger metric) { [weakSelf sortToMetric:metric]; };
    [header layoutColumnsWithFixedWidth:_fixedWidth metricWidth:_metricWidth count:_columnCount];
    [header setFrozenColumnOffset:_horizontal.contentOffset.x];
    [header setSortMetric:_sortMetric descending:_sortDescending grouped:_grouped];
    return header;
}

- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section {
    return _visible.count ? MAX(44, ceil([UIFont preferredFontForTextStyle:UIFontTextStyleHeadline].lineHeight) + 16) : 0;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    ProcessOutlineCell *cell = [tableView dequeueReusableCellWithIdentifier:_cellIdentifier forIndexPath:indexPath];
    if (!cell) cell = [[ProcessOutlineCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:_cellIdentifier];
    ProcessNode *node = _visible[indexPath.row];
    [cell applyNode:node];
    [cell layoutColumnsWithFixedWidth:_fixedWidth metricWidth:_metricWidth count:_columnCount];
    [cell setFrozenColumnOffset:_horizontal.contentOffset.x];
    return cell;
}

#pragma mark - Table delegate

- (void)toggleGroup:(ProcessNode *)node atIndexPath:(NSIndexPath *)indexPath {
    BOOL expanded = !node.expandedFlag;
    NSRange childRows = NSMakeRange(indexPath.row + 1, node.children.count);
    NSMutableArray<NSIndexPath *> *paths = [NSMutableArray arrayWithCapacity:childRows.length];
    for (NSUInteger row = childRows.location; row < NSMaxRange(childRows); row++) {
        [paths addObject:[NSIndexPath indexPathForRow:row inSection:indexPath.section]];
    }
    NSIndexSet *indexes = [NSIndexSet indexSetWithIndexesInRange:childRows];
    NSMutableArray<ProcessNode *> *rows = [_visible mutableCopy];
    if (expanded) [rows insertObjects:node.children atIndexes:indexes];
    else [rows removeObjectsAtIndexes:indexes];

    BOOL animated = !UIAccessibilityIsReduceMotionEnabled();
    node.expandedFlag = expanded;
    _expanded[node.key] = @(expanded);
    ProcessOutlineCell *cell = (ProcessOutlineCell *)[_table cellForRowAtIndexPath:indexPath];
    _updatingGroupRows = YES;
    [cell setExpanded:expanded animated:animated];

    // Keep the parent cell and scroll position, changing only its contiguous child rows.
    [_table performBatchUpdates:^{
        self->_visible = rows;
        UITableViewRowAnimation animation = animated ? UITableViewRowAnimationFade : UITableViewRowAnimationNone;
        if (expanded) [self->_table insertRowsAtIndexPaths:paths withRowAnimation:animation];
        else [self->_table deleteRowsAtIndexPaths:paths withRowAnimation:animation];
    } completion:^(BOOL finished) {
        self->_updatingGroupRows = NO;
        self->_nextVisibleRefresh = 0;
        if (self->_pendingStructureRefresh) {
            self->_pendingStructureRefresh = NO;
            [self refreshDisplayed];
        } else {
            [self layoutVisibleCells];
            [self updateFrozenColumns];
            [self publishVisibleProcesses];
        }
    }];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:NO];
    if (_updatingGroupRows || indexPath.row >= _visible.count) return;
    ProcessNode *node = _visible[indexPath.row];
    if (node.group) {
        [self toggleGroup:node atIndexPath:indexPath];
        return;
    }
    if (node.record && !self.presentedViewController) {
        ProcessCardController *card = [[ProcessCardController alloc] initWithRow:node.record];
        UINavigationController *sheet = [[UINavigationController alloc] initWithRootViewController:card];
        sheet.modalPresentationStyle = UIModalPresentationFormSheet;
        sheet.sheetPresentationController.prefersPageSizing = NO;
        sheet.sheetPresentationController.prefersGrabberVisible = YES;
        [self updateDetailSize:sheet];
        [self presentViewController:sheet animated:YES completion:nil];
    }
}

- (void)updateDetailSize:(UIViewController *)sheet {
    if (!sheet) return;
    CGRect available = self.view.safeAreaLayoutGuide.layoutFrame;
    CGSize size = CGSizeMake(MIN(830, MAX(1, CGRectGetWidth(available) - 32)),
        MIN(630, MAX(1, CGRectGetHeight(available) - 24)));
    if (!CGSizeEqualToSize(sheet.preferredContentSize, size)) sheet.preferredContentSize = size;
}

@end
