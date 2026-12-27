#import "Localization.h"
#import "LocalDevice.h"
#import "Dashboard.h"
#import "MonitorPiP.h"
#import "Telemetry.h"
#import <BackgroundTasks/BackgroundTasks.h>
#import <UIKit/UIKit.h>
#import <UserNotifications/UserNotifications.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <math.h>
#import <objc/runtime.h>

// Look up continued processing at runtime so foreground sampling still works on older systems.
@protocol ProbeContinuedRequest
- (instancetype)initWithIdentifier:(NSString *)identifier title:(NSString *)title subtitle:(NSString *)subtitle;
@property(nonatomic) NSInteger strategy;
@end

@protocol ProbeContinuedTask <NSProgressReporting>
- (void)updateTitle:(NSString *)title subtitle:(NSString *)subtitle;
@end

typedef NS_ENUM(NSInteger, Operation) { PairDevice, CaptureGraphics, MonitorGraphics };
static NSString *const PairingNotification = @"GPUProbePairingCode";

@interface SamplingSlider : UISlider
@end

@implementation SamplingSlider
- (void)accessibilityIncrement {
    self.value = roundf(self.value) + 1;
    [self sendActionsForControlEvents:UIControlEventValueChanged];
}

- (void)accessibilityDecrement {
    self.value = roundf(self.value) - 1;
    [self sendActionsForControlEvents:UIControlEventValueChanged];
}
@end

static NSNumber *NumericField(NSDictionary *fields, NSString *key) {
    id value = fields[key];
    if (![value isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID()) return nil;
    return isfinite([value doubleValue]) && [value doubleValue] >= 0 ? value : nil;
}

static NSURL *LastCaptureURL(void) {
    return [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES]
            URLByAppendingPathComponent:@"GPUProbe-last-capture.json"];
}

@interface GPUController : UIViewController <UIDocumentPickerDelegate, UITableViewDataSource, UITableViewDelegate, UIPickerViewDataSource, UIPickerViewDelegate>
- (void)registerBackgroundTask;
- (void)activateMonitoring;
- (void)suspendMonitoring;
@end

@implementation GPUController {
    UILabel *_statusLabel;
    UILabel *_pairingLabel;
    UILabel *_backgroundLabel;
    UILabel *_vpnLabel;
    UIImageView *_pairingIndicator, *_backgroundIndicator, *_vpnIndicator;
    UIButton *_enableVPNButton;
    BOOL _vpnConnectionVerified;
    UIButton *_pairButton;
    UIButton *_importButton;
    UIButton *_captureButton;
    UIButton *_shareButton;
    NSString *_identifier;
    NSString *_backgroundStatus;
    BOOL _registered;
    BOOL _running;
    BOOL _requestingNotifications;
    BOOL _pairingNotificationsAllowed;
    BOOL _manualPending;
    NSString *_editingMetric;
    BOOL _restartForSamplingChange;
    UILabel *_intervalValue;
    BOOL _pairPending;
    MonitorPiP *_pip;
    UISwitch *_pipSwitch;
    UILabel *_pipStatus;
    UITableView *_metricTable;
    UIPickerView *_metricPicker;
    NSLayoutConstraint *_metricTableHeight;
    Operation _operation;
    LocalDevice *_session;
    BGTask<ProbeContinuedTask> *_backgroundTask;
    UIBackgroundTaskIdentifier _grace;
    NSMutableArray<NSDictionary *> *_records;
    NSInteger _backgroundSamples;
    NSUInteger _sampleCount;
    NSInteger _maximumRefreshRate;
    NSTimeInterval _captureStarted;
    NSTimeInterval _lastStatusUpdate;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    _grace = UIBackgroundTaskInvalid;
    self.title = L(@"设置");
    _pairingLabel = [self label:UIFontTextStyleFootnote];
    _pairingLabel.textColor = UIColor.secondaryLabelColor;
    _backgroundLabel = [self label:UIFontTextStyleFootnote];
    _backgroundLabel.textColor = UIColor.secondaryLabelColor;
    _vpnLabel = [self label:UIFontTextStyleFootnote];
    _vpnLabel.textColor = UIColor.secondaryLabelColor;
    _pairingIndicator = [[UIImageView alloc] init];
    _backgroundIndicator = [[UIImageView alloc] init];
    _vpnIndicator = [[UIImageView alloc] init];
    UIStackView *conditions = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self condition:L(@"配对") detail:_pairingLabel indicator:_pairingIndicator],
        [self condition:L(@"后台任务") detail:_backgroundLabel indicator:_backgroundIndicator],
        [self condition:@"LocalDevVPN" detail:_vpnLabel indicator:_vpnIndicator]
    ]];
    conditions.axis = UILayoutConstraintAxisVertical;
    conditions.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    conditions.layer.cornerRadius = 16;
    conditions.layer.masksToBounds = YES;
    _statusLabel = [self label:UIFontTextStyleFootnote];
    _statusLabel.textColor = UIColor.secondaryLabelColor;
    _statusLabel.text = L(@"完成本机配对并连接 LocalDevVPN 后，即可启动 60 秒采样。");
    UILabel *readiness = [self label:UIFontTextStyleFootnote];
    readiness.textColor = UIColor.secondaryLabelColor;
    readiness.text = L(@"三个条件都就绪后可使用完整功能。");
    UIStackView *prerequisiteFooter = [[UIStackView alloc] initWithArrangedSubviews:@[readiness, _statusLabel]];
    prerequisiteFooter.axis = UILayoutConstraintAxisVertical;
    prerequisiteFooter.spacing = 5;

    _enableVPNButton = [self button:L(@"开启 LocalDevVPN") action:@selector(enableLocalDevVPN) prominent:NO];
    _pairButton = [self button:L(@"在此 iPad 上配对") action:@selector(pair) prominent:NO];
    _importButton = [self button:L(@"导入现有本机配对文件") action:@selector(importPairing) prominent:NO];
    _captureButton = [self button:L(@"手动捕获 60 秒") action:@selector(capture) prominent:NO];
    _shareButton = [self button:L(@"导出最近一次采样") action:@selector(shareCapture) prominent:NO];

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self section:L(@"前置条件") rows:@[conditions, _enableVPNButton, _pairButton, _importButton] footer:prerequisiteFooter],
        [self backgroundSection],
        [self samplingSection],
        [self processSettingsSection],
        [self section:L(@"手动日志") rows:@[_captureButton, _shareButton] footer:nil],
        [self appVersionFooter]
    ]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 23;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    [self.view addSubview:scroll];
    [scroll addSubview:stack];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    UILayoutGuide *frame = scroll.frameLayoutGuide;
    UILayoutGuide *content = scroll.contentLayoutGuide;
    NSLayoutConstraint *width = [stack.widthAnchor constraintEqualToAnchor:frame.widthAnchor constant:-40];
    width.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        [scroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [scroll.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [content.widthAnchor constraintEqualToAnchor:frame.widthAnchor],
        [stack.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
        [stack.topAnchor constraintEqualToAnchor:content.topAnchor constant:28],
        [stack.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-28],
        [stack.widthAnchor constraintLessThanOrEqualToConstant:480],
        [stack.widthAnchor constraintLessThanOrEqualToAnchor:frame.widthAnchor constant:-40],
        width,
    ]];
    [self refreshActions];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(vpnTelemetryChanged:)
                                               name:TelemetryDidUpdate object:nil];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    _maximumRefreshRate = self.view.window.windowScene.screen.maximumFramesPerSecond;
    [self refreshVPNCondition];
}

- (UIView *)section:(NSString *)title rows:(NSArray<UIView *> *)rows footer:(UIView *)footer {
    // The title uses the same Body text style as the option rows, so it is never
    // smaller than its content; the bold trait carries the hierarchy instead of size.
    // Both the size and the weight come from the text style, so they follow the
    // user's Dynamic Type setting.
    UILabel *heading = [self label:UIFontTextStyleBody];
    heading.font = [self emphasizedFont:UIFontTextStyleBody];
    heading.text = title;
    heading.textColor = UIColor.secondaryLabelColor;
    heading.accessibilityTraits |= UIAccessibilityTraitHeader;
    UIStackView *headingRow = [[UIStackView alloc] initWithArrangedSubviews:@[heading]];
    headingRow.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(0, 14, 0, 14);
    headingRow.layoutMarginsRelativeArrangement = YES;
    NSMutableArray<UIView *> *separated = [NSMutableArray arrayWithCapacity:rows.count];
    for (NSUInteger index = 0; index < rows.count; index++) {
        [separated addObject:rows[index]];
        // A row marked with kNoSeparatorKey belongs to the same visual unit as the next
        // one, so no hairline goes between them.
        if (index + 1 < rows.count && objc_getAssociatedObject(rows[index], kNoSeparatorKey) == nil) {
            [separated addObject:[self rowSeparator]];
        }
    }
    UIStackView *group = [[UIStackView alloc] initWithArrangedSubviews:separated];
    group.axis = UILayoutConstraintAxisVertical;
    group.spacing = 1;
    group.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    group.layer.cornerRadius = 16;
    group.layer.masksToBounds = YES;
    UIStackView *section = [[UIStackView alloc] initWithArrangedSubviews:@[headingRow, group]];
    section.axis = UILayoutConstraintAxisVertical;
    section.spacing = 9;
    if (footer) [section addArrangedSubview:footer];
    return section;
}

/// Marks a row as belonging to the same visual unit as the row after it, so the section
/// helper omits the hairline between them.
static const void *kNoSeparatorKey = &kNoSeparatorKey;

static void MarkNoSeparatorFollowing(UIView *view) {
    objc_setAssociatedObject(view, kNoSeparatorKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

/// A hairline between two rows in a grouped card, inset from the leading edge the way
/// the Settings app insets its separators.
- (UIView *)rowSeparator {
    // A wrapper stack supplies the leading inset; the hairline itself sits inside it.
    UIView *line = [UIView new];
    line.backgroundColor = UIColor.separatorColor;
    line.translatesAutoresizingMaskIntoConstraints = NO;
    [line.heightAnchor constraintEqualToConstant:1.0 / [UIScreen mainScreen].scale].active = YES;
    UIStackView *wrapper = [[UIStackView alloc] initWithArrangedSubviews:@[line]];
    wrapper.axis = UILayoutConstraintAxisHorizontal;
    wrapper.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(0, 14, 0, 0);
    wrapper.layoutMarginsRelativeArrangement = YES;
    wrapper.translatesAutoresizingMaskIntoConstraints = NO;
    [wrapper.heightAnchor constraintEqualToConstant:1.0 / [UIScreen mainScreen].scale].active = YES;
    return wrapper;
}

/// App name and version, centered at the foot of the settings list in footnote type.
- (UIView *)appVersionFooter {
    NSDictionary *info = [[NSBundle mainBundle] infoDictionary];
    NSString *name = info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"] ?: @"GPUProbe";
    NSString *version = info[@"CFBundleShortVersionString"] ?: @"—";
    NSString *build = info[@"CFBundleVersion"] ?: @"—";
    UILabel *label = [self label:UIFontTextStyleFootnote];
    label.textColor = UIColor.secondaryLabelColor;
    label.textAlignment = NSTextAlignmentCenter;
    label.text = [NSString stringWithFormat:L(@"%@ · 版本 %@ (%@)"), name, version, build];
    UIStackView *footer = [[UIStackView alloc] initWithArrangedSubviews:@[label]];
    footer.axis = UILayoutConstraintAxisVertical;
    footer.translatesAutoresizingMaskIntoConstraints = NO;
    return footer;
}

static NSString *const AutoMonitoringKey = @"AutomaticRemoteMonitoring";

- (BOOL)automaticMonitoringEnabled {
    return [NSUserDefaults.standardUserDefaults objectForKey:AutoMonitoringKey] == nil ||
        [NSUserDefaults.standardUserDefaults boolForKey:AutoMonitoringKey];
}

- (UIView *)samplingSection {
    UILabel *title = [self label:UIFontTextStyleBody];
    title.text = L(@"采样间隔");
    _intervalValue = [self label:UIFontTextStyleBody];
    _intervalValue.textColor = UIColor.secondaryLabelColor;
    UIStackView *heading = [[UIStackView alloc] initWithArrangedSubviews:@[title, [UIView new], _intervalValue]];
    NSArray<NSNumber *> *intervals = Telemetry.samplingIntervals;
    UISlider *slider = [SamplingSlider new];
    slider.minimumValue = 0;
    slider.maximumValue = intervals.count - 1;
    slider.value = [intervals indexOfObject:@(Telemetry.shared.samplingInterval)];
    slider.accessibilityLabel = title.text;
    [self updateIntervalLabel:slider];
    [slider addTarget:self action:@selector(updateIntervalLabel:) forControlEvents:UIControlEventValueChanged];
    [slider addTarget:self action:@selector(commitInterval:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    NSMutableArray<UILabel *> *tickLabels = [NSMutableArray array];
    for (NSNumber *value in @[intervals.firstObject, intervals.lastObject]) {
        UILabel *tick = [self label:UIFontTextStyleCaption1];
        tick.text = [NSString localizedStringWithFormat:L(@"%g 秒"), value.doubleValue];
        tick.textColor = UIColor.secondaryLabelColor;
        tick.isAccessibilityElement = NO;
        [tickLabels addObject:tick];
    }
    UIStackView *ticks = [[UIStackView alloc] initWithArrangedSubviews:tickLabels];
    ticks.distribution = UIStackViewDistributionEqualSpacing;
    UILabel *automatic = [self label:UIFontTextStyleBody];
    automatic.text = L(@"自动连接 Instruments");
    UISwitch *toggle = [UISwitch new];
    toggle.on = [self automaticMonitoringEnabled];
    toggle.accessibilityLabel = automatic.text;
    [toggle addTarget:self action:@selector(automaticMonitoringChanged:) forControlEvents:UIControlEventValueChanged];
    UIStackView *toggleRow = [[UIStackView alloc] initWithArrangedSubviews:@[automatic, [UIView new], toggle]];
    toggleRow.alignment = UIStackViewAlignmentCenter;
    toggleRow.layoutMargins = UIEdgeInsetsMake(12, 14, 12, 14);
    toggleRow.layoutMarginsRelativeArrangement = YES;
    UIStackView *rows = [[UIStackView alloc] initWithArrangedSubviews:@[heading, slider, ticks]];
    rows.axis = UILayoutConstraintAxisVertical;
    rows.spacing = 8;
    rows.layoutMargins = UIEdgeInsetsMake(12, 14, 12, 14);
    rows.layoutMarginsRelativeArrangement = YES;
    // The toggle is its own row so the section helper can place a separator above it.
    UILabel *footer = [self label:UIFontTextStyleFootnote];
    footer.text = L(@"关闭自动连接后，本地指标仍会刷新。画中画和手动日志可按需连接 Instruments。");
    footer.textColor = UIColor.secondaryLabelColor;
    return [self section:L(@"采样") rows:@[rows, toggleRow] footer:footer];
}

- (void)updateIntervalLabel:(UISlider *)slider {
    NSTimeInterval interval = Telemetry.samplingIntervals[lroundf(slider.value)].doubleValue;
    _intervalValue.text = [NSString localizedStringWithFormat:L(@"%g 秒"), interval];
    slider.accessibilityValue = _intervalValue.text;
    if (!slider.tracking) [self commitInterval:slider];
}

- (void)commitInterval:(UISlider *)slider {
    slider.value = roundf(slider.value);
    NSTimeInterval interval = Telemetry.samplingIntervals[(NSUInteger)slider.value].doubleValue;
    if (Telemetry.shared.samplingInterval == interval) return;
    Telemetry.shared.samplingInterval = interval;
    if (_session && _operation == MonitorGraphics) {
        _restartForSamplingChange = YES;
        [_session cancel];
    }
}

- (UIView *)processSettingsSection {
    UILabel *name = [self label:UIFontTextStyleBody];
    name.text = L(@"按整机容量归一化 CPU");
    UISwitch *scale = [UISwitch new];
    scale.on = [NSUserDefaults.standardUserDefaults boolForKey:ProcessNormalizeCPUKey];
    scale.accessibilityLabel = name.text;
    [scale addTarget:self action:@selector(processCPUScaleChanged:) forControlEvents:UIControlEventValueChanged];
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[name, [UIView new], scale]];
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 8;
    row.layoutMargins = UIEdgeInsetsMake(12, 14, 12, 14);
    row.layoutMarginsRelativeArrangement = YES;
    UILabel *footer = [self label:UIFontTextStyleFootnote];
    footer.text = L(@"开启时，所有逻辑核心满载合计为 100%。关闭时，每个逻辑核心满载为 100%。");
    footer.textColor = UIColor.secondaryLabelColor;
    return [self section:L(@"进程") rows:@[row] footer:footer];
}

- (void)processCPUScaleChanged:(UISwitch *)toggle {
    [NSUserDefaults.standardUserDefaults setBool:toggle.isOn forKey:ProcessNormalizeCPUKey];
    [NSNotificationCenter.defaultCenter postNotificationName:TelemetryDidUpdate object:Telemetry.shared];
}

- (void)automaticMonitoringChanged:(UISwitch *)toggle {
    [NSUserDefaults.standardUserDefaults setBool:toggle.isOn forKey:AutoMonitoringKey];
    if (toggle.isOn) [self startAutomaticMonitor];
    else if (!_pip.isActive && _session && _operation == MonitorGraphics) [_session cancel];
}

- (UIView *)backgroundSection {
    _pip = [[MonitorPiP alloc] init];
    _pipSwitch = [[UISwitch alloc] init];
    _pipSwitch.accessibilityLabel = L(@"启用画中画");
    [_pipSwitch addTarget:self action:@selector(togglePiP) forControlEvents:UIControlEventValueChanged];
    UILabel *title = [self label:UIFontTextStyleBody];
    title.text = L(@"启用画中画");
    UIStackView *toggle = [[UIStackView alloc] initWithArrangedSubviews:@[title, _pipSwitch]];
    toggle.alignment = UIStackViewAlignmentCenter;
    toggle.layoutMargins = UIEdgeInsetsMake(8, 14, 8, 14);
    toggle.layoutMarginsRelativeArrangement = YES;
    _pipStatus = [self label:UIFontTextStyleFootnote];
    _pipStatus.textColor = UIColor.secondaryLabelColor;
    _pipStatus.text = L(@"添加或移除指标，拖动右侧手柄排序。关闭画中画后结束后台监看。");
    NSMutableArray *rows = [NSMutableArray arrayWithObjects:toggle, _pip.preview, nil];
    // The preview and the metric list read as one unit; suppress the line between them.
    MarkNoSeparatorFollowing(_pip.preview);
    NSLayoutConstraint *previewHeight = [_pip.preview.heightAnchor constraintEqualToConstant:124];
    previewHeight.priority = UILayoutPriorityDefaultHigh;
    previewHeight.active = YES;
    _metricTable = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    _metricTable.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    _metricTable.dataSource = self;
    _metricTable.delegate = self;
    _metricTable.scrollEnabled = NO;
    _metricTable.separatorStyle = UITableViewCellSeparatorStyleSingleLine;
    _metricTable.tableFooterView = [UIView new];
    _metricTable.sectionHeaderTopPadding = 0;
    _metricTable.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    _metricTable.editing = YES;
    _metricTable.allowsSelectionDuringEditing = YES;
    _metricTableHeight = [_metricTable.heightAnchor constraintEqualToConstant:0];
    _metricTableHeight.active = YES;
    [_metricTable registerClass:UITableViewCell.class forCellReuseIdentifier:@"PiPMetric"];
    [rows addObject:_metricTable];
    _metricPicker = [UIPickerView new];
    _metricPicker.dataSource = self;
    _metricPicker.delegate = self;
    _metricPicker.accessibilityLabel = L(@"选择画中画指标");
    [self updateMetricList];
    __weak GPUController *weakSelf = self;
    _pip.onState = ^(NSString *message) { [weakSelf pictureInPictureChanged:message]; };
    return [self section:L(@"后台模式") rows:rows footer:_pipStatus];
}

- (NSInteger)metricPickerRow {
    if (!_editingMetric) return NSNotFound;
    NSUInteger index = [_pip.metrics indexOfObject:_editingMetric];
    return index == NSNotFound ? NSNotFound : (NSInteger)index + 1;
}

- (NSInteger)metricIndexForRow:(NSInteger)row {
    NSInteger picker = [self metricPickerRow];
    return row == picker ? NSNotFound : row - (row > picker);
}

- (NSArray<NSString *> *)metricChoices {
    NSMutableArray *choices = [NSMutableArray array];
    for (NSString *key in MonitorPiP.metricKeys) {
        if ([key isEqualToString:_editingMetric] || ![_pip.metrics containsObject:key]) [choices addObject:key];
    }
    return choices;
}

static const CGFloat MetricPickerHeight = 162;

- (void)updateMetricList {
    CGFloat height = MAX(44, ceil([UIFont preferredFontForTextStyle:UIFontTextStyleBody].lineHeight) + 20);
    _metricTable.rowHeight = height;
    _metricTable.estimatedRowHeight = 0;
    BOOL pickerOpen = [self metricPickerRow] != NSNotFound;
    NSInteger rows = [self tableView:_metricTable numberOfRowsInSection:0];
    _metricTableHeight.constant = (rows - pickerOpen) * height + (pickerOpen ? MetricPickerHeight : 0);
    [_metricPicker reloadAllComponents];
    if (pickerOpen) {
        NSUInteger choice = [self.metricChoices indexOfObject:_editingMetric];
        if (choice != NSNotFound) [_metricPicker selectRow:choice inComponent:0 animated:NO];
    }
    [_metricTable reloadData];
}

- (NSInteger)numberOfComponentsInPickerView:(UIPickerView *)picker { return 1; }
- (NSInteger)pickerView:(UIPickerView *)picker numberOfRowsInComponent:(NSInteger)component { return self.metricChoices.count; }
- (NSString *)pickerView:(UIPickerView *)picker titleForRow:(NSInteger)row forComponent:(NSInteger)component {
    return [MonitorPiP titleForMetric:self.metricChoices[row]];
}

- (NSString *)previewMetric {
    NSInteger position = [_metricPicker selectedRowInComponent:0];
    NSArray *choices = self.metricChoices;
    return position >= 0 && position < (NSInteger)choices.count ? choices[position] : _editingMetric;
}

- (void)pickerView:(UIPickerView *)picker didSelectRow:(NSInteger)row inComponent:(NSInteger)component {
    NSInteger pickerRow = [self metricPickerRow];
    if (pickerRow == NSNotFound) return;
    NSIndexPath *edited = [NSIndexPath indexPathForRow:pickerRow - 1 inSection:0];
    UITableViewCell *cell = [_metricTable cellForRowAtIndexPath:edited];
    UIListContentConfiguration *content = (UIListContentConfiguration *)cell.contentConfiguration;
    content.text = [MonitorPiP titleForMetric:self.previewMetric];
    cell.contentConfiguration = content;
}

- (NSString *)finishMetricEdit {
    NSString *old = _editingMetric;
    if (!old) return nil;
    NSArray *choices = self.metricChoices;
    NSInteger choice = [_metricPicker selectedRowInComponent:0];
    NSUInteger index = [_pip.metrics indexOfObject:old];
    _editingMetric = nil;
    if (index == NSNotFound || choice < 0 || choice >= (NSInteger)choices.count) return old;
    NSMutableArray *metrics = [_pip.metrics mutableCopy];
    metrics[index] = choices[choice];
    if (![old isEqualToString:choices[choice]]) _pip.metrics = metrics;
    return choices[choice];
}

- (void)addNextMetric {
    [self finishMetricEdit];
    NSString *next = self.metricChoices.firstObject;
    if (next && _pip.metrics.count < MonitorPiPMaximumMetrics) {
        _pip.metrics = [_pip.metrics arrayByAddingObject:next];
    }
    [self updateMetricList];
}

- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    NSUInteger count = _pip.metrics.count;
    return count + (count < MonitorPiPMaximumMetrics) + ([self metricPickerRow] != NSNotFound);
}

- (CGFloat)tableView:(UITableView *)table heightForRowAtIndexPath:(NSIndexPath *)index {
    return index.row == [self metricPickerRow] ? MetricPickerHeight : table.rowHeight;
}

- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)index {
    NSInteger metricIndex = [self metricIndexForRow:index.row];
    if (metricIndex == NSNotFound) {
        UITableViewCell *cell = [table dequeueReusableCellWithIdentifier:@"PiPMetricPicker"] ?:
            [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"PiPMetricPicker"];
        cell.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        if (_metricPicker.superview != cell.contentView) {
            [_metricPicker removeFromSuperview];
            [cell.contentView addSubview:_metricPicker];
        }
        _metricPicker.frame = cell.contentView.bounds;
        _metricPicker.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        return cell;
    }
    UITableViewCell *cell = [table dequeueReusableCellWithIdentifier:@"PiPMetric" forIndexPath:index];
    BOOL adding = metricIndex == (NSInteger)_pip.metrics.count;
    UIListContentConfiguration *content = cell.defaultContentConfiguration;
    NSString *key = adding ? nil : _pip.metrics[metricIndex];
    BOOL editing = [key isEqualToString:_editingMetric];
    content.text = adding ? L(@"添加指标") : [MonitorPiP titleForMetric:editing ? self.previewMetric : key];
    cell.accessibilityHint = adding ? nil : editing ? L(@"确认并关闭选择器") : L(@"展开指标选择器");
    if (adding || editing) content.textProperties.color = _metricTable.tintColor;
    cell.contentConfiguration = content;
    cell.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.showsReorderControl = !adding && _pip.metrics.count > 1;
    return cell;
}

- (BOOL)tableView:(UITableView *)table canMoveRowAtIndexPath:(NSIndexPath *)index {
    NSInteger metric = [self metricIndexForRow:index.row];
    return _pip.metrics.count > 1 && metric < (NSInteger)_pip.metrics.count;
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)table editingStyleForRowAtIndexPath:(NSIndexPath *)index {
    NSInteger metric = [self metricIndexForRow:index.row];
    if (metric == NSNotFound) return UITableViewCellEditingStyleNone;
    if (metric == (NSInteger)_pip.metrics.count) return UITableViewCellEditingStyleInsert;
    return _pip.metrics.count > 1 ? UITableViewCellEditingStyleDelete : UITableViewCellEditingStyleNone;
}

- (BOOL)tableView:(UITableView *)table shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)index {
    return index.row != [self metricPickerRow];
}

- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)index {
    [table deselectRowAtIndexPath:index animated:YES];
    NSInteger metric = [self metricIndexForRow:index.row];
    if (metric == NSNotFound) return;
    if (metric == (NSInteger)_pip.metrics.count) {
        [self addNextMetric];
        return;
    }
    NSString *selected = _pip.metrics[metric];
    BOOL closing = [selected isEqualToString:_editingMetric];
    [self finishMetricEdit];
    if (!closing) _editingMetric = selected;
    [self updateMetricList];
}

- (NSIndexPath *)tableView:(UITableView *)table targetIndexPathForMoveFromRowAtIndexPath:(NSIndexPath *)source
       toProposedIndexPath:(NSIndexPath *)destination {
    NSInteger picker = [self metricPickerRow];
    NSInteger target = destination.row == picker ? picker - 1 : destination.row;
    NSInteger lastMetric = (NSInteger)_pip.metrics.count - 1 + (picker != NSNotFound);
    if (lastMetric == picker) lastMetric--;
    return [NSIndexPath indexPathForRow:MIN(target, lastMetric) inSection:source.section];
}

- (void)tableView:(UITableView *)table moveRowAtIndexPath:(NSIndexPath *)source toIndexPath:(NSIndexPath *)destination {
    NSInteger from = [self metricIndexForRow:source.row], to = [self metricIndexForRow:destination.row];
    if (from >= (NSInteger)_pip.metrics.count || to >= (NSInteger)_pip.metrics.count || from == to) return;
    NSMutableArray *metrics = [_pip.metrics mutableCopy];
    NSString *metric = metrics[from];
    [metrics removeObjectAtIndex:from];
    [metrics insertObject:metric atIndex:to];
    _pip.metrics = metrics;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self finishMetricEdit];
        [self updateMetricList];
    });
}

- (void)tableView:(UITableView *)table commitEditingStyle:(UITableViewCellEditingStyle)style forRowAtIndexPath:(NSIndexPath *)index {
    if (style == UITableViewCellEditingStyleInsert) {
        [self addNextMetric];
        return;
    }
    NSInteger metric = [self metricIndexForRow:index.row];
    if (style != UITableViewCellEditingStyleDelete || _pip.metrics.count <= 1 || metric >= (NSInteger)_pip.metrics.count) return;
    [self finishMetricEdit];
    NSMutableArray *metrics = [_pip.metrics mutableCopy];
    [metrics removeObjectAtIndex:metric];
    _pip.metrics = metrics;
    [self updateMetricList];
}

- (void)togglePiP { [_pip setRunning:_pipSwitch.isOn]; }

- (void)pictureInPictureChanged:(NSString *)status {
    _pipSwitch.on = _pip.isEnabled;
    Telemetry.shared.backgroundMonitoring = _pip.isActive;
    _pipStatus.text = status ?: L(@"添加或移除指标，拖动右侧手柄排序。关闭画中画后结束后台监看。");
    if (_pip.isActive) {
        [self startAutomaticMonitor];
    } else if (![self automaticMonitoringEnabled] || UIApplication.sharedApplication.applicationState == UIApplicationStateBackground) {
        [self suspendMonitoring];
    }
}

- (UIView *)condition:(NSString *)title detail:(UILabel *)detail indicator:(UIImageView *)indicator {
    UILabel *name = [self label:UIFontTextStyleHeadline];
    name.text = title;
    UIStackView *text = [[UIStackView alloc] initWithArrangedSubviews:@[name, detail]];
    text.axis = UILayoutConstraintAxisVertical;
    text.spacing = 3;
    indicator.contentMode = UIViewContentModeScaleAspectFit;
    [indicator.widthAnchor constraintEqualToConstant:23].active = YES;
    [indicator.heightAnchor constraintEqualToConstant:23].active = YES;
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[text, indicator]];
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 12;
    row.layoutMargins = UIEdgeInsetsMake(12, 14, 12, 14);
    row.layoutMarginsRelativeArrangement = YES;
    return row;
}

- (void)setIndicator:(UIImageView *)indicator ready:(BOOL)ready {
    indicator.image = [UIImage systemImageNamed:ready ? @"checkmark.circle.fill" : @"xmark.circle.fill"];
    indicator.tintColor = ready ? UIColor.systemGreenColor : UIColor.systemRedColor;
    indicator.isAccessibilityElement = YES;
    indicator.accessibilityLabel = ready ? L(@"就绪") : L(@"未就绪");
}

- (UILabel *)label:(UIFontTextStyle)style {
    UILabel *label = [[UILabel alloc] init];
    label.font = [UIFont preferredFontForTextStyle:style];
    label.adjustsFontForContentSizeCategory = YES;
    label.numberOfLines = 0;
    return label;
}

/// The given text style at its bold weight, still sized by the user's Dynamic Type
/// setting. Using the symbolic trait avoids hardcoding a point size anywhere.
- (UIFont *)emphasizedFont:(UIFontTextStyle)style {
    UIFont *base = [UIFont preferredFontForTextStyle:style];
    UIFontDescriptor *symbolic = [base.fontDescriptor fontDescriptorWithSymbolicTraits:UIFontDescriptorTraitBold];
    return [UIFont fontWithDescriptor:symbolic size:base.pointSize];
}

- (UIButton *)button:(NSString *)title action:(SEL)action prominent:(BOOL)prominent {
    UIButtonConfiguration *configuration = prominent ? UIButtonConfiguration.filledButtonConfiguration
                                                      : UIButtonConfiguration.plainButtonConfiguration;
    configuration.title = title;
    configuration.buttonSize = UIButtonConfigurationSizeLarge;
    UIButton *button = [UIButton buttonWithConfiguration:configuration primaryAction:nil];
    button.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeading;
    [button addTarget:self action:action forControlEvents:UIControlEventPrimaryActionTriggered];
    return button;
}

- (void)refreshActions {
    BOOL havePairing = LocalDevice.hasPairing;
    BOOL idle = !_session && !_requestingNotifications;
    BOOL automatic = _session && _operation == MonitorGraphics;
    _pairingLabel.text = LocalDevice.pairingStatus;
    _backgroundLabel.text = _backgroundStatus ?: L(@"正在检查后台任务");
    [self setIndicator:_pairingIndicator ready:havePairing];
    [self setIndicator:_backgroundIndicator ready:_registered];
    [self refreshVPNCondition];
    _pairButton.enabled = (idle || automatic) && !_pairPending && [NSProcessInfo.processInfo isOperatingSystemAtLeastVersion:(NSOperatingSystemVersion){27, 0, 0}];
    _importButton.enabled = idle || automatic;
    _captureButton.enabled = (idle || automatic) && havePairing && !_manualPending && !_pairPending;
    _shareButton.enabled = (idle || automatic) && !_manualPending && [NSFileManager.defaultManager fileExistsAtPath:LastCaptureURL().path];
}

- (void)vpnTelemetryChanged:(NSNotification *)notification {
    if (self.view.window) [self refreshVPNCondition];
}

- (void)refreshVPNCondition {
    NSNumber *interface = Telemetry.shared.values[@"localDevVPNInterface"];
    BOOL ready = _vpnConnectionVerified || interface.boolValue;
    _vpnLabel.text = _vpnConnectionVerified ? L(@"本机开发连接已验证") :
        (interface.boolValue ? L(@"已检测到本机开发隧道") :
         (interface ? L(@"未检测到本机开发隧道") : L(@"正在检查 LocalDevVPN")));
    [self setIndicator:_vpnIndicator ready:ready];
}

- (void)enableLocalDevVPN {
    _enableVPNButton.enabled = NO;
    __weak GPUController *weakSelf = self;
    [UIApplication.sharedApplication openURL:[NSURL URLWithString:@"localdevvpn://enable"]
                                     options:@{} completionHandler:^(BOOL opened) {
        dispatch_async(dispatch_get_main_queue(), ^{
            GPUController *controller = weakSelf;
            if (!controller) return;
            controller->_enableVPNButton.enabled = YES;
            if (!opened) controller->_statusLabel.text = L(@"无法打开 LocalDevVPN。请确认已安装支持开启链接的版本。");
        });
    }];
}

- (void)activateMonitoring {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self startAutomaticMonitor];
    });
}

- (void)suspendMonitoring {
    if (!_pip.isEnabled && _session && _operation == MonitorGraphics && !_pairPending && !_manualPending) [_session cancel];
}

- (void)startAutomaticMonitor {
    if (![self automaticMonitoringEnabled] && !_pip.isActive) return;
    if (_session || _requestingNotifications || !LocalDevice.hasPairing ||
        (UIApplication.sharedApplication.applicationState != UIApplicationStateActive && !_pip.isActive)) return;
    [self loadViewIfNeeded];
    [self requestOperation:MonitorGraphics];
}

- (void)registerBackgroundTask {
    _grace = UIBackgroundTaskInvalid;
    if (NSClassFromString(@"BGContinuedProcessingTaskRequest")) {
        _identifier = [NSBundle.mainBundle.bundleIdentifier stringByAppendingString:@".session.capture"];
        __weak GPUController *weakSelf = self;
        _registered = [BGTaskScheduler.sharedScheduler registerForTaskWithIdentifier:_identifier
                                 usingQueue:dispatch_get_main_queue() launchHandler:^(BGTask *task) {
            GPUController *controller = weakSelf;
            if (controller) {
                [controller handleBackgroundTask:(BGTask<ProbeContinuedTask> *)task];
            } else {
                [task setTaskCompletedWithSuccess:NO];
            }
        }];
    }
    _backgroundStatus = _registered ? L(@"后台任务已注册") : L(@"后台任务注册不可用");
}

- (void)handleBackgroundTask:(BGTask<ProbeContinuedTask> *)task {
    if (!_session || _running || ![task respondsToSelector:@selector(progress)]) {
        [task setTaskCompletedWithSuccess:NO];
        return;
    }
    _backgroundTask = task;
    _backgroundTask.progress.totalUnitCount = _operation == PairDevice ? 2 : 60;
    LocalDevice *session = _session;
    __weak GPUController *weakSelf = self;
    task.expirationHandler = ^{
        [session cancel];
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf stopForExpiration:session];
        });
    };
    _backgroundStatus = L(@"系统后台任务已启动");
    [self beginWork];
}

- (void)pair {
    if (_session && _operation == MonitorGraphics) {
        _pairPending = YES;
        [_session cancel];
        [self refreshActions];
        return;
    }
    if (_session || _requestingNotifications) return;
    _requestingNotifications = YES;
    _statusLabel.text = L(@"允许通知后，验证码会直接显示在系统横幅上。");
    [self refreshActions];
    [UNUserNotificationCenter.currentNotificationCenter requestAuthorizationWithOptions:UNAuthorizationOptionAlert | UNAuthorizationOptionSound
        completionHandler:^(BOOL granted, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self->_requestingNotifications = NO;
                self->_pairingNotificationsAllowed = granted;
                [self requestOperation:PairDevice];
            });
        }];
}

- (void)capture {
    if (_session && _operation == MonitorGraphics) {
        _manualPending = YES;
        [_session cancel];
        [self refreshActions];
        return;
    }
    [self requestOperation:CaptureGraphics];
}

- (void)requestOperation:(Operation)operation {
    if (_session) return;
    _operation = operation;
    LocalDevice *session = [[LocalDevice alloc] init];
    _session = session;
    NSString *title = operation == PairDevice ? L(@"本机开发者配对") : L(@"iPad GPU 采样");
    if (_registered && operation == CaptureGraphics) {
        Class requestClass = NSClassFromString(@"BGContinuedProcessingTaskRequest");
        BGTaskRequest<ProbeContinuedRequest> *request = (BGTaskRequest<ProbeContinuedRequest> *)[(id<ProbeContinuedRequest>)[requestClass alloc]
            initWithIdentifier:_identifier title:title subtitle:L(@"正在准备")];
        request.strategy = 0; // BGContinuedProcessingTaskRequestSubmissionStrategyFail
        NSError *error = nil;
        if (request && [BGTaskScheduler.sharedScheduler submitTaskRequest:request error:&error]) {
            _statusLabel.text = L(@"等待系统启动任务…");
            [self refreshActions];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                if (self->_session == session && !self->_running) {
                    [BGTaskScheduler.sharedScheduler cancelTaskRequestWithIdentifier:self->_identifier];
                    self->_backgroundStatus = L(@"未收到后台启动回调");
                    [self beginWork];
                }
            });
            return;
        }
        _backgroundStatus = [NSString stringWithFormat:L(@"后台请求被拒绝（%ld）"), (long)error.code];
    }
    [self beginWork];
}

- (void)beginWork {
    LocalDevice *session = _session;
    _running = YES;
    if (!_backgroundTask && _operation != MonitorGraphics) {
        _grace = [UIApplication.sharedApplication beginBackgroundTaskWithName:@"GPU probe" expirationHandler:^{
            [session cancel];
            [self stopForExpiration:session];
        }];
    }
    [self refreshActions];
    Operation operation = _operation;
    _records = [NSMutableArray array];
    _captureStarted = 0;
    _backgroundSamples = 0;
    _sampleCount = 0;
    _lastStatusUpdate = 0;
    if (operation != PairDevice) {
        Telemetry.shared.capturing = YES;
    }
    ProbeStatus status = ^(NSString *message) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_session != session) return;
            self->_statusLabel.text = operation == PairDevice && !self->_pairingNotificationsAllowed
                ? [message stringByAppendingString:L(@"\n通知权限未开启。验证码会显示在此界面。")]
                : message;
        });
    };
    _statusLabel.text = operation == PairDevice ? L(@"正在准备本机配对…") : L(@"正在准备图形采样…");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        BOOL success;
        if (operation == PairDevice) {
            success = [session pairWithPIN:^(NSString *pin) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (self->_session == session) [self showPairingPIN:pin];
                });
            } status:status error:&error];
        } else {
            success = [session sampleAtPort:0 continuous:operation == MonitorGraphics interval:Telemetry.shared.samplingInterval connected:^{
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (self->_session != session) return;
                    self->_vpnConnectionVerified = YES;
                    [self refreshVPNCondition];
                });
            } status:status sample:^(NSDictionary *fields, NSNumber *frameRate, BOOL frameTraceActive, NSDictionary *diagnostics) {
                // Runs on the sampling queue: record off the main thread and
                // throttle the progress label to about once per second.
                NSDate *time = NSDate.date;
                if (diagnostics) [Telemetry.shared recordDiagnostics:diagnostics];
                if (!fields) return;
                [self recordSample:fields frameRate:frameRate traceActive:frameTraceActive at:time];
                NSTimeInterval now = time.timeIntervalSinceReferenceDate;
                if (now - self->_lastStatusUpdate >= 1.0) {
                    self->_lastStatusUpdate = now;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (self->_session != session) return;
                        self->_statusLabel.text = [NSString stringWithFormat:L(@"正在采样 · %lu 个样本"), (unsigned long)self->_sampleCount];
                    });
                }
            } error:&error];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_session == session) [self finish:success error:error];
        });
    });
}

- (void)showPairingPIN:(NSString *)pin {
    _statusLabel.text = [NSString stringWithFormat:L(@"验证码 %@。请在开发者模式的配对界面输入。"), pin];
    _backgroundTask.progress.completedUnitCount = 1;
    [_backgroundTask updateTitle:[NSString stringWithFormat:L(@"配对验证码 %@"), pin] subtitle:L(@"请在此 iPad 的开发者设置中输入")];
    if (_pairingNotificationsAllowed) {
        UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
        content.title = [NSString stringWithFormat:L(@"iPad GPU Probe 验证码 %@"), pin];
        content.body = L(@"在开发者模式的本机配对界面输入验证码。");
        content.sound = UNNotificationSound.defaultSound;
        UNNotificationRequest *notice = [UNNotificationRequest requestWithIdentifier:PairingNotification content:content trigger:nil];
        LocalDevice *session = _session;
        [UNUserNotificationCenter.currentNotificationCenter addNotificationRequest:notice withCompletionHandler:^(NSError *error) {
            if (!error) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self->_session == session) {
                    self->_statusLabel.text = [self->_statusLabel.text stringByAppendingString:L(@"\n系统未能显示通知。")];
                }
            });
        }];
    }
}

- (void)recordSample:(NSDictionary *)fields frameRate:(NSNumber *)frameRate
         traceActive:(BOOL)frameTraceActive at:(NSDate *)time {
    [Telemetry.shared recordGraphics:fields frameRate:frameRate];
    _sampleCount++;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (!_captureStarted) _captureStarted = now;
    BOOL background = UIApplication.sharedApplication.applicationState == UIApplicationStateBackground;
    if (background) _backgroundSamples++;
    if (_operation == CaptureGraphics && _records.count < 610) {
        NSMutableDictionary *numbers = [NSMutableDictionary dictionary];
        for (NSString *key in fields) {
            NSNumber *value = NumericField(fields, key);
            if (value) numbers[key] = value;
        }
        NSMutableDictionary *record = [@{@"unixSeconds": @(time.timeIntervalSince1970),
            @"background": @(background), @"fields": numbers, @"frameTraceActive": @(frameTraceActive),
            @"system": Telemetry.shared.values} mutableCopy];
        if (frameRate) record[@"frameEventFPS"] = frameRate;
        [_records addObject:record];
    }
    _backgroundTask.progress.completedUnitCount = MIN(60, (int64_t)(now - _captureStarted) + 1);
}

- (void)stopForExpiration:(LocalDevice *)session {
    if (_session != session) return;
    _statusLabel.text = L(@"系统已结束后台时间，正在关闭连接。");
    [self saveCapture];
    [self endBackground:NO];
}

- (void)endBackground:(BOOL)success {
    _backgroundTask.expirationHandler = nil;
    [_backgroundTask setTaskCompletedWithSuccess:success];
    _backgroundTask = nil;
    if (_grace != UIBackgroundTaskInvalid) {
        [UIApplication.sharedApplication endBackgroundTask:_grace];
        _grace = UIBackgroundTaskInvalid;
    }
}

- (NSError *)saveCapture {
    if (!_records.count) return nil;
    NSError *error = nil;
    NSMutableDictionary *capture = [@{@"source": @"Instruments Graphics", @"samples": _records} mutableCopy];
    if (_pip.diagnostics) capture[@"pictureInPicture"] = _pip.diagnostics;
    if (_maximumRefreshRate > 0) capture[@"displayMaximumHz"] = @(_maximumRefreshRate);
    NSData *data = [NSJSONSerialization dataWithJSONObject:capture
                                                    options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:&error];
    if (data) [data writeToURL:LastCaptureURL() options:NSDataWritingAtomic error:&error];
    return error;
}

- (void)finish:(BOOL)success error:(NSError *)error {
    Operation completed = _operation;
    BOOL restartImmediately = _restartForSamplingChange;
    _restartForSamplingChange = NO;
    _vpnConnectionVerified = NO;
    if (completed != PairDevice) Telemetry.shared.capturing = NO;
    UNUserNotificationCenter *notifications = UNUserNotificationCenter.currentNotificationCenter;
    [notifications removePendingNotificationRequestsWithIdentifiers:@[PairingNotification]];
    [notifications removeDeliveredNotificationsWithIdentifiers:@[PairingNotification]];
    NSError *saveError = [self saveCapture];
    error = error ?: saveError;
    if (error) {
        _statusLabel.text = error.localizedDescription;
    } else if (completed == MonitorGraphics) {
        _statusLabel.text = L(@"自动监看已断开，前台将重连。");
    } else if (success) {
        _statusLabel.text = _operation == PairDevice ? L(@"配对记录已写入并通过回读。连接 LocalDevVPN 后将自动验证连接。")
                                                   : L(@"采样结束，可导出最近一次记录。");
    } else {
        _statusLabel.text = L(@"会话已结束，本次暂无可用结果。");
    }
    [self endBackground:success && !error];
    _session = nil;
    _running = NO;
    [self refreshActions];
    if (_pairPending) {
        _pairPending = NO;
        [self pair];
    } else if (_manualPending) {
        _manualPending = NO;
        [self requestOperation:CaptureGraphics];
    } else {
        NSTimeInterval delay = completed == MonitorGraphics && !restartImmediately ? 8 : 0;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self startAutomaticMonitor];
        });
    }
}

- (void)importPairing {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[UTTypePropertyList] asCopy:NO];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)URLs {
    if (!URLs.firstObject) return;
    NSError *error = nil;
    if ([LocalDevice importPairingFromURL:URLs.firstObject error:&error]) {
        if (_session && _operation == MonitorGraphics) [_session cancel];
        _statusLabel.text = L(@"配对记录已导入并通过回读。连接 LocalDevVPN 后将自动验证连接。");
    } else {
        _statusLabel.text = error.localizedDescription ?: L(@"无法导入配对记录。");
    }
    [self refreshActions];
    [self startAutomaticMonitor];
}

- (void)shareCapture {
    UIActivityViewController *share = [[UIActivityViewController alloc]
        initWithActivityItems:@[LastCaptureURL()] applicationActivities:nil];
    share.popoverPresentationController.sourceView = _shareButton;
    share.popoverPresentationController.sourceRect = _shareButton.bounds;
    [self presentViewController:share animated:YES completion:nil];
}

@end

@interface GPUAppDelegate : UIResponder <UIApplicationDelegate, UNUserNotificationCenterDelegate>
@property(nonatomic, strong) GPUController *controller;
@end

@implementation GPUAppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    UNUserNotificationCenter.currentNotificationCenter.delegate = self;
    self.controller = [[GPUController alloc] init];
    [self.controller registerBackgroundTask];
    [Telemetry.shared start];
    return YES;
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
       willPresentNotification:(UNNotification *)notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions))completion {
    BOOL pairingCode = [notification.request.identifier isEqualToString:PairingNotification];
    completion(pairingCode ? (UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionSound) : UNNotificationPresentationOptionNone);
}
@end

@interface GPUSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end

@implementation GPUSceneDelegate
- (void)sceneDidBecomeActive:(UIScene *)scene {
    GPUAppDelegate *delegate = (GPUAppDelegate *)UIApplication.sharedApplication.delegate;
    [delegate.controller activateMonitoring];
}

- (void)sceneDidEnterBackground:(UIScene *)scene {
    GPUAppDelegate *delegate = (GPUAppDelegate *)UIApplication.sharedApplication.delegate;
    [delegate.controller suspendMonitoring];
}
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    if (![scene isKindOfClass:UIWindowScene.class]) return;
    GPUAppDelegate *delegate = (GPUAppDelegate *)UIApplication.sharedApplication.delegate;
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [[DashboardController alloc] initWithSamplingController:delegate.controller];
    [self.window makeKeyAndVisible];
}
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(GPUAppDelegate.class));
    }
}
