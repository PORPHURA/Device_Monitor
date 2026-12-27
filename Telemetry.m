#import "Localization.h"
#import "Telemetry.h"
#import <IOKit/IOKitLib.h>
#import <Network/Network.h>
#import <arpa/inet.h>
#import <ifaddrs.h>
#import <mach/mach.h>
#import <mach/host_info.h>
#import <mach/mach_host.h>
#import <mach/processor_info.h>
#import <net/if.h>
#import <sys/sysctl.h>
#import <math.h>
#import <os/lock.h>

NSNotificationName const TelemetryDidUpdate = @"TelemetryDidUpdate";

static BOOL HasLocalDevTunnelInterface(void) {
    struct ifaddrs *interfaces = NULL;
    if (getifaddrs(&interfaces)) return NO;
    BOOL found = NO;
    for (struct ifaddrs *item = interfaces; item; item = item->ifa_next) {
        if (!item->ifa_name || !item->ifa_addr || item->ifa_addr->sa_family != AF_INET || !(item->ifa_flags & IFF_UP)
            || strncmp(item->ifa_name, "utun", 4) != 0) continue;
        in_addr_t address = ((const struct sockaddr_in *)item->ifa_addr)->sin_addr.s_addr;
        if (address == inet_addr("10.7.1.1") || address == inet_addr("10.7.0.2")) {
            found = YES;
            break;
        }
    }
    freeifaddrs(interfaces);
    return found;
}

static NSNumber *Field(NSDictionary *fields, NSString *key) {
    id value = fields[key];
    return [value isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID()
        && isfinite([value doubleValue]) ? value : nil;
}

static NSNumber *Percent(NSDictionary *fields, NSString *key) {
    NSNumber *value = Field(fields, key);
    return value && value.doubleValue >= 0 && value.doubleValue <= 100 ? value : nil;
}

static NSDictionary<NSString *, NSNumber *> *CoreTypeCounts(void) {
    int levels = 0;
    size_t length = sizeof(levels);
    if (sysctlbyname("hw.nperflevels", &levels, &length, NULL, 0) || levels < 1 || levels > 8) return @{};
    NSMutableDictionary *counts = [NSMutableDictionary dictionary];
    NSDictionary *classes = @{@"super": @"S", @"performance": @"P", @"efficiency": @"E"};
    for (int level = 0; level < levels; level++) {
        char key[64], name[32] = {0};
        snprintf(key, sizeof(key), "hw.perflevel%d.name", level);
        length = sizeof(name) - 1;
        if (sysctlbyname(key, name, &length, NULL, 0)) continue;
        NSString *type = classes[[@(name) lowercaseString] ?: @""];
        if (!type) continue;
        int count = 0;
        snprintf(key, sizeof(key), "hw.perflevel%d.logicalcpu_max", level);
        length = sizeof(count);
        if (sysctlbyname(key, &count, &length, NULL, 0)) {
            snprintf(key, sizeof(key), "hw.perflevel%d.logicalcpu", level);
            length = sizeof(count);
            if (sysctlbyname(key, &count, &length, NULL, 0)) continue;
        }
        if (count <= 0) continue;
        counts[type] = @([counts[type] intValue] + count);
    }
    return counts;
}

static NSDictionary<NSString *, NSString *> *CoreTypesByID(NSDictionary *expected, NSUInteger total) {
    if (!expected.count || !total) return @{};
    io_registry_entry_t root = IORegistryEntryFromPath(MACH_PORT_NULL, "IODeviceTree:/cpus");
    if (!root) return @{};
    io_iterator_t children = IO_OBJECT_NULL;
    kern_return_t result = IORegistryEntryGetChildIterator(root, "IODeviceTree", &children);
    IOObjectRelease(root);
    if (result != KERN_SUCCESS) return @{};
    NSMutableDictionary *types = [NSMutableDictionary dictionary];
    NSMutableDictionary *seen = [NSMutableDictionary dictionary];
    io_registry_entry_t entry;
    while ((entry = IOIteratorNext(children))) {
        id idValue = CFBridgingRelease(IORegistryEntryCreateCFProperty(entry, CFSTR("logical-cpu-id"), kCFAllocatorDefault, 0));
        id cluster = CFBridgingRelease(IORegistryEntryCreateCFProperty(entry, CFSTR("cluster-type"), kCFAllocatorDefault, 0));
        IOObjectRelease(entry);
        uint32_t index = UINT32_MAX;
        if ([idValue isKindOfClass:NSNumber.class]) index = [idValue unsignedIntValue];
        else if ([idValue isKindOfClass:NSData.class] && [idValue length] == sizeof(index)) [idValue getBytes:&index length:sizeof(index)];
        NSString *type = [cluster isKindOfClass:NSString.class] ? cluster : nil;
        if ([cluster isKindOfClass:NSNumber.class]) {
            int character = [cluster intValue];
            if (character == 'P' || character == 'E' || character == 'S') type = [NSString stringWithFormat:@"%c", character];
        }
        if ([cluster isKindOfClass:NSData.class] && [cluster length] > 0 && [cluster length] <= 4) {
            const uint8_t *bytes = [cluster bytes];
            BOOL trailingZeros = YES;
            for (NSUInteger i = 1; i < [cluster length]; i++) trailingZeros &= bytes[i] == 0;
            if (trailingZeros && bytes[0] >= 'A' && bytes[0] <= 'Z') type = [NSString stringWithFormat:@"%c", bytes[0]];
        }
        NSString *key = [NSString stringWithFormat:@"%u", index];
        if (index >= total || !type || !expected[type] || types[key]) continue;
        types[key] = type;
        seen[type] = @([seen[type] unsignedIntegerValue] + 1);
    }
    IOObjectRelease(children);
    return types.count == total && [seen isEqualToDictionary:expected] ? types : @{};
}

static NSDictionary *VerifiedRemoteCoreTypes(NSDictionary *types, NSDictionary *expected, NSUInteger total) {
    if (!expected.count || types.count != total || !total) return nil;
    NSMutableDictionary *seen = [NSMutableDictionary dictionary];
    for (NSUInteger index = 0; index < total; index++) {
        id type = types[@(index).stringValue];
        if (![type isKindOfClass:NSString.class] || !expected[type]) return nil;
        seen[type] = @([seen[type] unsignedIntegerValue] + 1);
    }
    return [seen isEqualToDictionary:expected] ? types : nil;
}

// Only use drivers whose registry ancestry identifies Apple's internal storage.
static NSDictionary *InternalDiskCounters(void) {
    io_iterator_t iterator = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(MACH_PORT_NULL, IOServiceMatching("IOBlockStorageDriver"), &iterator) != KERN_SUCCESS) return nil;
    uint64_t read = 0, write = 0;
    BOOL found = NO;
    io_service_t driver;
    while ((driver = IOIteratorNext(iterator))) {
        io_registry_entry_t entry = driver;
        IOObjectRetain(entry);
        BOOL internal = NO;
        for (NSUInteger depth = 0; entry && depth < 10; depth++) {
            io_name_t name;
            if (IOObjectGetClass(entry, name) == KERN_SUCCESS &&
                (!strncmp(name, "AppleANS", 8) || !strcmp(name, "AppleEmbeddedNVMeController"))) internal = YES;
            io_registry_entry_t parent = IO_OBJECT_NULL;
            if (!internal) IORegistryEntryGetParentEntry(entry, "IOService", &parent);
            IOObjectRelease(entry);
            entry = parent;
        }
        if (entry) IOObjectRelease(entry);
        if (internal) {
            id stats = CFBridgingRelease(IORegistryEntryCreateCFProperty(driver, CFSTR("Statistics"), kCFAllocatorDefault, 0));
            if ([stats isKindOfClass:NSDictionary.class]) {
                NSNumber *r = Field(stats, @"Bytes (Read)"), *w = Field(stats, @"Bytes (Write)");
                if (r && w && r.doubleValue >= 0 && w.doubleValue >= 0) {
                    read += r.unsignedLongLongValue;
                    write += w.unsignedLongLongValue;
                    found = YES;
                }
            }
        }
        IOObjectRelease(driver);
    }
    IOObjectRelease(iterator);
    return found ? @{@"read": @(read), @"write": @(write)} : nil;
}

static NSDictionary<NSString *, NSArray<NSNumber *> *> *InterfaceCounters(void) {
    // Darwin route.h defines RTM_IFINFO2; retail iOS SDKs omit that header.
    const uint8_t interfaceInfoMessage = 0x12;
    int query[] = { CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0 };
    size_t length = 0;
    if (sysctl(query, 6, NULL, &length, NULL, 0) || !length || length > 4 * 1024 * 1024) return nil;
    NSMutableData *buffer = [NSMutableData dataWithLength:length];
    if (sysctl(query, 6, buffer.mutableBytes, &length, NULL, 0)) return nil;
    NSMutableDictionary *counters = [NSMutableDictionary dictionary];
    const uint8_t *cursor = buffer.bytes;
    const uint8_t *end = cursor + length;
    while (end - cursor >= 4) {
        uint16_t messageLength;
        memcpy(&messageLength, cursor, sizeof(messageLength));
        if (messageLength < 4 || messageLength > end - cursor) break;
        if (cursor[3] == interfaceInfoMessage && messageLength >= sizeof(struct if_msghdr2)) {
            struct if_msghdr2 record;
            memcpy(&record, cursor, sizeof(record));
            char name[IF_NAMESIZE];
            if ((record.ifm_flags & IFF_UP) && if_indextoname(record.ifm_index, name)
                && (!strncmp(name, "en", 2) || !strncmp(name, "pdp_ip", 6))) {
                counters[@(name)] = @[@(record.ifm_data.ifi_ibytes), @(record.ifm_data.ifi_obytes)];
            }
        }
        cursor += messageLength;
    }
    return counters.count ? counters : nil;
}

@implementation Telemetry {
    dispatch_queue_t _queue;
    dispatch_source_t _timer;
    nw_path_monitor_t _path;
    NSMutableDictionary *_local;
    NSMutableDictionary *_remote;
    NSMutableDictionary *_graphics;
    NSMutableArray *_timeline;
    NSDictionary *_pathValues;
    NSDictionary *_volume;
    NSDictionary *_interfaces;
    NSArray<NSArray<NSNumber *> *> *_coreTicks;
    host_cpu_load_info_data_t _cpuTicks;
    NSArray<NSNumber *> *_diskCounters;
    NSDictionary *_localDiskCounters;
    NSDictionary *_remoteCoreTypes;
    NSTimeInterval _diskTime, _gpuTime, _batteryTime, _localTime, _volumeTime;
    BOOL _hasCPUTicks;
    BOOL _notificationQueued;
    os_unfair_lock _lock;
    NSArray<NSDictionary<NSString *, id> *> *_processes;
    NSDictionary<NSString *, NSDictionary *> *_processIndex;
    NSDictionary<NSString *, NSDictionary *> *_processCounters;
    NSTimeInterval _processTime;
    NSString *_processProbe;
    NSMutableDictionary<NSString *, NSMutableArray *> *_processHistory;
    NSMutableSet<NSString *> *_trackedProcesses;
    NSString *_detailKey;
    NSDictionary *_detailIdentity;
    uint64_t _detailGeneration;
    NSMutableDictionary *_gauges;
    NSMutableDictionary<NSString *, NSNumber *> *_gaugeTimes;
    NSDictionary<NSString *, NSDictionary *> *_visibleGaugeTargets;
    NSMutableDictionary *_tableGaugeCache;
}

NSString *const ProcessNormalizeCPUKey = @"NormalizeProcessCPU";

BOOL SameProcessInstance(NSDictionary *first, NSDictionary *second) {
    if (!first || !second) return NO;
    for (NSString *key in @[@"uniqueID", @"startAbsTime"]) {
        NSNumber *a = first[key], *b = second[key];
        if (a && b && (a.unsignedLongLongValue || b.unsignedLongLongValue)) return [a isEqual:b];
    }
    return first[@"name"] && [first[@"name"] isEqual:second[@"name"]];
}

+ (Telemetry *)shared {
    static Telemetry *store;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ store = [[Telemetry alloc] init]; });
    return store;
}

- (instancetype)init {
    if ((self = [super init])) {
        _queue = dispatch_queue_create("com.example.ipadosgpuprobe.telemetry", DISPATCH_QUEUE_SERIAL);
        _local = [NSMutableDictionary dictionary];
        _remote = [NSMutableDictionary dictionary];
        _graphics = [NSMutableDictionary dictionary];
        _timeline = [NSMutableArray array];
        _lock = OS_UNFAIR_LOCK_INIT;
        _processHistory = [NSMutableDictionary dictionary];
        _trackedProcesses = [NSMutableSet set];
        _gauges = [NSMutableDictionary dictionary];
        _gaugeTimes = [NSMutableDictionary dictionary];
        _tableGaugeCache = [NSMutableDictionary dictionary];
    }
    return self;
}

- (NSDictionary *)values {
    os_unfair_lock_lock(&_lock);
    NSMutableDictionary *values = [_local mutableCopy];
    [values addEntriesFromDictionary:_remote];
    if (_capturing && NSProcessInfo.processInfo.systemUptime - _diskTime > self.samplingInterval + 2) {
        [values removeObjectsForKeys:@[@"diskRead", @"diskWrite"]];
    }
    if (_local[@"diskRead"] && _local[@"diskWrite"]) {
        for (NSString *key in @[@"diskRead", @"diskWrite", @"diskSource"]) values[key] = _local[key];
    }
    [values addEntriesFromDictionary:_graphics];
    if (_pathValues) [values addEntriesFromDictionary:_pathValues];
    if (!values[@"coreTypesByID"] && _remoteCoreTypes) {
        values[@"coreTypesByID"] = VerifiedRemoteCoreTypes(_remoteCoreTypes, values[@"coreTypeCounts"],
                                                          [values[@"cores"] unsignedIntegerValue]);
        if (values[@"coreTypesByID"]) values[@"coreTypeProbe"] = @"matched-paired-ids";
    }
    os_unfair_lock_unlock(&_lock);
    return values;
}

- (NSArray *)history {
    os_unfair_lock_lock(&_lock);
    NSArray *copy = [_timeline copy];
    os_unfair_lock_unlock(&_lock);
    return copy;
}

- (void)start {
    if (_timer) return;
    UIDevice.currentDevice.batteryMonitoringEnabled = YES;
    _path = nw_path_monitor_create();
    nw_path_monitor_set_queue(_path, _queue);
    __weak Telemetry *weakSelf = self;
    nw_path_monitor_set_update_handler(_path, ^(nw_path_t path) {
        NSString *connection = nil;
        if (nw_path_get_status(path) == nw_path_status_satisfied) {
            if (nw_path_uses_interface_type(path, nw_interface_type_wifi)) connection = @"Wi‑Fi";
            else if (nw_path_uses_interface_type(path, nw_interface_type_wired)) connection = L(@"以太网");
            else if (nw_path_uses_interface_type(path, nw_interface_type_cellular)) connection = L(@"蜂窝网络");
            else connection = L(@"其他连接");
        }
        NSMutableArray *protocols = [NSMutableArray array];
        if (nw_path_has_ipv4(path)) [protocols addObject:@"IPv4"];
        if (nw_path_has_ipv6(path)) [protocols addObject:@"IPv6"];
        NSDictionary *result = @{@"connection": connection ?: L(@"未连接"), @"protocols": [protocols componentsJoinedByString:@" / "]};
        dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf updatePath:result]; });
    });
    nw_path_monitor_start(_path);
    _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _queue);
    [self updateSamplingTimer];
    dispatch_source_set_event_handler(_timer, ^{ [weakSelf tick]; });
    dispatch_resume(_timer);
}

+ (NSArray<NSNumber *> *)samplingIntervals {
    return @[@0.1, @0.5, @1, @2, @3, @4, @5];
}

- (NSTimeInterval)samplingInterval {
    NSTimeInterval interval = [NSUserDefaults.standardUserDefaults doubleForKey:@"MonitorSamplingInterval"];
    return [Telemetry.samplingIntervals containsObject:@(interval)] ? interval : 1.0;
}

- (void)setSamplingInterval:(NSTimeInterval)interval {
    if (![Telemetry.samplingIntervals containsObject:@(interval)]) return;
    [NSUserDefaults.standardUserDefaults setDouble:interval forKey:@"MonitorSamplingInterval"];
    [self updateSamplingTimer];
}

- (void)updateSamplingTimer {
    uint64_t period = (uint64_t)llround(self.samplingInterval * NSEC_PER_SEC);
    if (_timer) dispatch_source_set_timer(_timer, DISPATCH_TIME_NOW, period, MIN(period / 10, NSEC_PER_SEC / 5));
}

- (void)updatePath:(NSDictionary *)path {
    os_unfair_lock_lock(&_lock);
    _pathValues = path;
    os_unfair_lock_unlock(&_lock);
    [self publishSnapshot];
}

- (void)setCapturing:(BOOL)capturing {
    if (_capturing == capturing) return;
    _capturing = capturing;
    os_unfair_lock_lock(&_lock);
    _diskCounters = nil;
    _diskTime = 0;
    [_gauges removeAllObjects];
    [_gaugeTimes removeAllObjects];
    [_tableGaugeCache removeAllObjects];
    if (capturing) {
        [_graphics removeAllObjects];
        [_remote removeAllObjects];
        _gpuTime = 0;
        _batteryTime = 0;
    }
    os_unfair_lock_unlock(&_lock);
    [self publishSnapshot];
}

- (void)tick {
    __block BOOL shouldSample;
    dispatch_sync(dispatch_get_main_queue(), ^{
        shouldSample = UIApplication.sharedApplication.applicationState != UIApplicationStateBackground ||
            self.isCapturing || self.backgroundMonitoring;
    });
    if (!shouldSample) return;
    NSTimeInterval time = NSProcessInfo.processInfo.systemUptime;
    [self publishLocal:[self sampleLocalAt:time] time:time];
}

- (NSMutableDictionary *)sampleLocalAt:(NSTimeInterval)time {
    NSMutableDictionary *sample = [NSMutableDictionary dictionary];
    sample[@"localDevVPNInterface"] = @(HasLocalDevTunnelInterface());
    mach_port_t host = mach_host_self();
    processor_cpu_load_info_t ticks = NULL;
    natural_t cores = 0;
    mach_msg_type_number_t length = 0;
    if (host_processor_info(host, PROCESSOR_CPU_LOAD_INFO, &cores, (processor_info_array_t *)&ticks, &length) == KERN_SUCCESS) {
        NSMutableArray *next = [NSMutableArray arrayWithCapacity:cores];
        NSMutableArray *perCore = [NSMutableArray arrayWithCapacity:cores];
        uint64_t busyTicks = 0, allTicks = 0;
        for (natural_t core = 0; core < cores && core < length / CPU_STATE_MAX; core++) {
            NSMutableArray *coreTicks = [NSMutableArray arrayWithCapacity:CPU_STATE_MAX];
            uint64_t active = 0, total = 0;
            for (int state = 0; state < CPU_STATE_MAX; state++) {
                uint32_t value = ticks[core].cpu_ticks[state];
                [coreTicks addObject:@(value)];
                if (cores == _coreTicks.count && time - _localTime < self.samplingInterval + 3) {
                    uint32_t delta = value - _coreTicks[core][state].unsignedIntValue;
                    total += delta;
                    if (state != CPU_STATE_IDLE) active += delta;
                }
            }
            [next addObject:coreTicks];
            [perCore addObject:total ? @(100.0 * active / total) : NSNull.null];
            allTicks += total;
            busyTicks += active;
        }
        if (ticks) vm_deallocate(mach_task_self(), (vm_address_t)ticks, length * sizeof(integer_t));
        _coreTicks = next;
        sample[@"cores"] = @(cores);
        if (allTicks) {
            sample[@"cpu"] = @(100.0 * busyTicks / allTicks);
            sample[@"perCore"] = perCore;
        }
    }
    host_cpu_load_info_data_t load = {0};
    length = HOST_CPU_LOAD_INFO_COUNT;
    if (host_statistics(host, HOST_CPU_LOAD_INFO, (host_info_t)&load, &length) == KERN_SUCCESS) {
        if (_hasCPUTicks && time - _localTime < self.samplingInterval + 3) {
            uint64_t total = 0, idle = 0;
            for (NSUInteger state = 0; state < CPU_STATE_MAX; state++) {
                uint32_t delta = load.cpu_ticks[state] - _cpuTicks.cpu_ticks[state];
                total += delta;
                if (state == CPU_STATE_IDLE) idle = delta;
            }
            if (total) sample[@"cpu"] = @(100.0 * (total - idle) / total);
        }
        _cpuTicks = load;
        _hasCPUTicks = YES;
    } else {
        _hasCPUTicks = NO;
    }
    if (!sample[@"cores"]) sample[@"cores"] = @(NSProcessInfo.processInfo.processorCount);
    static NSDictionary *coreCounts, *coreTypes;
    static dispatch_once_t topology;
    dispatch_once(&topology, ^{
        coreCounts = CoreTypeCounts();
        coreTypes = CoreTypesByID(coreCounts, [sample[@"cores"] unsignedIntegerValue]);
    });
    if (coreCounts.count) sample[@"coreTypeCounts"] = coreCounts;
    if (coreTypes.count) sample[@"coreTypesByID"] = coreTypes;
    sample[@"coreTypeProbe"] = coreTypes.count ? @"matched-local-ids" : (coreCounts.count ? @"counts-only" : @"no-perf-levels");
    vm_statistics64_data_t stats = {0};
    length = HOST_VM_INFO64_COUNT;
    vm_size_t page = 0;
    uint64_t memory = NSProcessInfo.processInfo.physicalMemory;
    sample[@"memoryTotal"] = @(memory);
    if (host_page_size(host, &page) == KERN_SUCCESS && host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&stats, &length) == KERN_SUCCESS) {
        uint64_t resident = (uint64_t)stats.internal_page_count + stats.wire_count + stats.compressor_page_count;
        uint64_t used = resident > stats.purgeable_count ? (resident - stats.purgeable_count) * page : 0;
        sample[@"memoryUsed"] = @(MIN(memory, used));
        sample[@"memoryWired"] = @((uint64_t)stats.wire_count * page);
        sample[@"memoryCompressed"] = @((uint64_t)stats.compressor_page_count * page);
    }
    mach_port_deallocate(mach_task_self(), host);

    if (!_volume || time - _volumeTime >= 10) {
        NSURL *url = [NSURL fileURLWithPath:NSHomeDirectory() isDirectory:YES];
        _volume = [url resourceValuesForKeys:@[NSURLVolumeTotalCapacityKey, NSURLVolumeAvailableCapacityKey] error:NULL];
        _volumeTime = time;
    }
    sample[@"diskTotal"] = Field(_volume, NSURLVolumeTotalCapacityKey);
    sample[@"diskFree"] = Field(_volume, NSURLVolumeAvailableCapacityKey);
    NSDictionary *disk = InternalDiskCounters();
    double diskElapsed = time - _localTime;
    if (disk && _localDiskCounters && diskElapsed > 0 && diskElapsed < self.samplingInterval + 3 &&
        [disk[@"read"] compare:_localDiskCounters[@"read"]] >= 0 &&
        [disk[@"write"] compare:_localDiskCounters[@"write"]] >= 0) {
        sample[@"diskRead"] = @(([disk[@"read"] unsignedLongLongValue] - [_localDiskCounters[@"read"] unsignedLongLongValue]) / diskElapsed);
        sample[@"diskWrite"] = @(([disk[@"write"] unsignedLongLongValue] - [_localDiskCounters[@"write"] unsignedLongLongValue]) / diskElapsed);
        sample[@"diskSource"] = @"IOKit";
    }
    _localDiskCounters = disk;
    sample[@"thermal"] = @(NSProcessInfo.processInfo.thermalState);
    sample[@"lowPower"] = @(NSProcessInfo.processInfo.lowPowerModeEnabled);

    NSDictionary *interfaces = InterfaceCounters();
    NSTimeInterval elapsed = time - _localTime;
    if (interfaces.count && elapsed > 0 && elapsed < self.samplingInterval + 3) {
        double down = 0, up = 0;
        BOOL valid = NO;
        for (NSString *name in interfaces) {
            NSArray<NSNumber *> *prior = _interfaces[name], *next = interfaces[name];
            if (!prior) continue;
            uint64_t received = next[0].unsignedLongLongValue, beforeReceive = prior[0].unsignedLongLongValue;
            uint64_t sent = next[1].unsignedLongLongValue, beforeSend = prior[1].unsignedLongLongValue;
            if (received < beforeReceive || sent < beforeSend) continue;
            down += received - beforeReceive;
            up += sent - beforeSend;
            valid = YES;
        }
        if (valid) {
            sample[@"netDown"] = @(down / elapsed);
            sample[@"netUp"] = @(up / elapsed);
        }
    }
    _interfaces = interfaces;
    _localTime = time;
    return sample;
}

- (void)publishLocal:(NSMutableDictionary *)sample time:(NSTimeInterval)time {
    // UIDevice state is main-thread only; read it on main and merge into the sample.
    dispatch_sync(dispatch_get_main_queue(), ^{
        UIDevice *device = UIDevice.currentDevice;
        if (device.batteryLevel >= 0 && device.batteryLevel <= 1) sample[@"batteryLevel"] = @(device.batteryLevel * 100.0);
        sample[@"batteryState"] = @(device.batteryState);
    });
    os_unfair_lock_lock(&_lock);
    [_local setDictionary:sample];
    // Build the merged snapshot inline: [self values] would re-lock _lock and abort.
    NSMutableDictionary *record = [_local mutableCopy];
    [record addEntriesFromDictionary:_remote];
    [record addEntriesFromDictionary:_graphics];
    if (_pathValues) [record addEntriesFromDictionary:_pathValues];
    if (!_capturing || time - _gpuTime > self.samplingInterval + 2) [record removeObjectsForKeys:_graphics.allKeys];
    if (!_local[@"diskRead"] && (!_capturing || time - _diskTime > self.samplingInterval + 2)) [record removeObjectsForKeys:@[@"diskRead", @"diskWrite"]];
    if (!_capturing || time - _batteryTime > 10) [record removeObjectsForKeys:@[@"batteryPower", @"batteryTemperature"]];
    record[@"uptime"] = @(time);
    [_timeline addObject:record];
    while (_timeline.count > 611 || (time - [_timeline.firstObject[@"uptime"] doubleValue] > 61 && _timeline.count > 1)) {
        [_timeline removeObjectAtIndex:0];
    }
    os_unfair_lock_unlock(&_lock);
    [self publishSnapshot];
}

// Coalesce notifications from local and Instruments updates on the main queue.
- (void)publishSnapshot {
    os_unfair_lock_lock(&_lock);
    if (_notificationQueued) {
        os_unfair_lock_unlock(&_lock);
        return;
    }
    _notificationQueued = YES;
    os_unfair_lock_unlock(&_lock);
    dispatch_async(dispatch_get_main_queue(), ^{
        os_unfair_lock_lock(&self->_lock);
        self->_notificationQueued = NO;
        os_unfair_lock_unlock(&self->_lock);
        [NSNotificationCenter.defaultCenter postNotificationName:TelemetryDidUpdate object:self];
    });
}

- (void)recordGraphics:(NSDictionary *)fields frameRate:(NSNumber *)frameRate {
    os_unfair_lock_lock(&_lock);
    [_graphics removeAllObjects];
    _graphics[@"gpu"] = Percent(fields, @"Device Utilization %");
    _graphics[@"gpuRenderer"] = Percent(fields, @"Renderer Utilization %");
    _graphics[@"gpuTiler"] = Percent(fields, @"Tiler Utilization %");
    NSNumber *memory = Field(fields, @"In use system memory");
    if (memory && memory.doubleValue >= 0) _graphics[@"gpuMemory"] = memory;
    _graphics[@"gpuCompatFPS"] = Field(fields, @"CoreAnimationFramesPerSecond");
    _graphics[@"gpuFPS"] = isfinite(frameRate.doubleValue) && frameRate.doubleValue >= 0 ? frameRate : nil;
    _graphics[@"gpuDisplayFPS"] = _graphics[@"gpuFPS"] ?: _graphics[@"gpuCompatFPS"];
    _gpuTime = NSProcessInfo.processInfo.systemUptime;
    os_unfair_lock_unlock(&_lock);
    [self publishSnapshot];
}

- (void)recordDiagnostics:(NSDictionary *)fields {
    os_unfair_lock_lock(&_lock);
    if ([fields[@"processes"] isKindOfClass:NSDictionary.class]) {
        NSDictionary *sample = fields[@"processes"];
        NSMutableDictionary *rows = [NSMutableDictionary dictionaryWithCapacity:sample.count];
        NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
        NSTimeInterval interval = now - _processTime;
        BOOL canCalculateRates = interval > 0 && interval < self.samplingInterval + 3;
        [sample enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSDictionary *record, BOOL *stop) {
            if (![record isKindOfClass:NSDictionary.class]) return;
            NSMutableDictionary *row = [record mutableCopy];
            row[@"key"] = key;
            NSNumber *user = Field(record, @"cpuTotalUser"), *system = Field(record, @"cpuTotalSystem");
            if (user && system) row[@"cpuTime"] = @(user.doubleValue + system.doubleValue);
            NSDictionary *old = canCalculateRates ? self->_processCounters[key] : nil;
            if (SameProcessInstance(record, old)) {
                NSNumber *read = Field(record, @"diskBytesRead"), *oldRead = Field(old, @"diskBytesRead");
                NSNumber *write = Field(record, @"diskBytesWritten"), *oldWrite = Field(old, @"diskBytesWritten");
                if (read && oldRead && [read compare:oldRead] != NSOrderedAscending) {
                    row[@"diskRead"] = @((read.unsignedLongLongValue - oldRead.unsignedLongLongValue) / interval);
                }
                if (write && oldWrite && [write compare:oldWrite] != NSOrderedAscending) {
                    row[@"diskWrite"] = @((write.unsignedLongLongValue - oldWrite.unsignedLongLongValue) / interval);
                }
            }
            rows[key] = row;
        }];
        _processCounters = sample;
        _processIndex = [rows copy];
        _processes = rows.count ? rows.allValues : nil;
        _remote[@"processCount"] = @(rows.count);
        _processTime = now;
        for (NSString *key in _trackedProcesses) {
            NSDictionary *record = rows[key];
            if (!record || ([key isEqualToString:_detailKey] && !SameProcessInstance(record, _detailIdentity))) continue;
            NSMutableArray *history = _processHistory[key];
            NSMutableDictionary *point = [@{@"uptime": @(now)} mutableCopy];
            for (NSString *metric in @[@"cpuUsage", @"physFootprint", @"diskRead", @"diskWrite"]) {
                point[metric] = record[metric];
            }
            [history addObject:point];
            while (history.count > 611 || (history.count > 1 &&
                now - [history.firstObject[@"uptime"] doubleValue] > 61)) [history removeObjectAtIndex:0];
        }
    }
    for (NSString *key in @[@"processNetwork", @"processEnergy"]) {
        NSDictionary *batch = fields[key];
        if (![batch isKindOfClass:NSDictionary.class] || [batch[@"generation"] unsignedLongLongValue] != _detailGeneration ||
            ![batch[@"rows"] isKindOfClass:NSDictionary.class]) continue;
        NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
        [batch[@"rows"] enumerateKeysAndObjectsUsingBlock:^(NSString *pid, NSDictionary *record, BOOL *stop) {
            NSDictionary *identity = self->_detailKey ? ([pid isEqualToString:self->_detailKey] ? self->_detailIdentity : nil) :
                self->_visibleGaugeTargets[pid];
            if (![record isKindOfClass:NSDictionary.class] || !SameProcessInstance(identity, self->_processIndex[pid])) return;
            if (self->_detailKey) {
                self->_gauges[key] = record;
                self->_gaugeTimes[key] = @(now);
                self->_remote[[key stringByAppendingString:@"Status"]] = record[@"status"];
                NSMutableDictionary *point = [@{@"uptime": @(now)} mutableCopy];
                NSArray *metrics = [key isEqualToString:@"processNetwork"] ? @[@"netDown", @"netUp"] : @[@"energyCost"];
                for (NSString *metric in metrics) point[metric] = record[metric];
                if (point.count > 1) {
                    NSMutableArray *history = self->_processHistory[pid];
                    [history addObject:point];
                    while (history.count > 611) [history removeObjectAtIndex:0];
                }
            } else {
                NSMutableDictionary *current = [self->_tableGaugeCache[pid] mutableCopy] ?: [NSMutableDictionary dictionary];
                current[key] = @{@"sample": record, @"time": @(now)};
                self->_tableGaugeCache[pid] = current;
            }
        }];
    }
    if ([fields[@"processProbe"] isKindOfClass:NSString.class]) {
        _processProbe = [fields[@"processProbe"] copy];
        _remote[@"processProbe"] = _processProbe;
    }
    if ([fields[@"cpuRegistryTypes"] isKindOfClass:NSDictionary.class]) _remoteCoreTypes = fields[@"cpuRegistryTypes"];
    if ([fields[@"cpuRegistryProbe"] isKindOfClass:NSString.class]) _remote[@"cpuRegistryProbe"] = fields[@"cpuRegistryProbe"];
    if ([fields[@"diskProbe"] isKindOfClass:NSString.class]) _remote[@"diskProbe"] = fields[@"diskProbe"];
    if ([fields[@"sysmontapAttributes"] isKindOfClass:NSArray.class]) _remote[@"sysmontapAttributes"] = fields[@"sysmontapAttributes"];
    if ([fields[@"sysmontapRows"] isKindOfClass:NSArray.class]) _remote[@"sysmontapRows"] = fields[@"sysmontapRows"];
    if ([fields[@"sysmontapShapes"] isKindOfClass:NSArray.class]) _remote[@"sysmontapShapes"] = fields[@"sysmontapShapes"];
    if ([fields[@"sysmontapMessageShapes"] isKindOfClass:NSArray.class]) _remote[@"sysmontapMessageShapes"] = fields[@"sysmontapMessageShapes"];
    if ([fields[@"processAttributes"] isKindOfClass:NSArray.class]) _remote[@"processAttributes"] = fields[@"processAttributes"];
    if ([fields[@"processAppMatches"] isKindOfClass:NSNumber.class]) _remote[@"processAppMatches"] = fields[@"processAppMatches"];
    if ([fields[@"processShapeNotes"] isKindOfClass:NSArray.class]) _remote[@"processShapeNotes"] = fields[@"processShapeNotes"];
    if (fields[@"batteryTemperature"] || fields[@"batteryVoltage"] || fields[@"batteryCurrent"]) {
        _batteryTime = NSProcessInfo.processInfo.systemUptime;
    }
    NSDictionary *ranges = @{@"batteryTemperature": @[@(-40), @100], @"batteryVoltage": @[@0.1, @30],
        @"batteryCurrent": @[@(-30000), @30000], @"batteryCycles": @[@0, @100000],
        @"batteryDesign": @[@1, @30000], @"batteryFull": @[@1, @30000], @"batteryRemaining": @[@0, @30000]};
    for (NSString *key in ranges) {
        NSNumber *value = Field(fields, key);
        NSArray *range = ranges[key];
        if (value && value.doubleValue >= [range[0] doubleValue] && value.doubleValue <= [range[1] doubleValue]) _remote[key] = value;
    }
    for (NSString *key in @[@"batteryCharging", @"batteryExternal", @"batteryFullyCharged"]) {
        id flag = fields[key];
        if ([flag isKindOfClass:NSNumber.class]) _remote[key] = @([flag boolValue]);
    }
    NSNumber *voltage = Field(fields, @"batteryVoltage"), *current = Field(fields, @"batteryCurrent");
    if (voltage && current && [_remote[@"batteryVoltage"] isEqual:voltage] && [_remote[@"batteryCurrent"] isEqual:current]) {
        _remote[@"batteryPower"] = @(voltage.doubleValue * current.doubleValue / 1000.0);
    }
    NSNumber *read = Field(fields, @"diskReadBytes"), *write = Field(fields, @"diskWriteBytes");
    if (read && write && read.doubleValue >= 0 && write.doubleValue >= 0) {
        NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
        NSTimeInterval elapsed = now - _diskTime;
        if (_diskCounters && elapsed > 0 && elapsed < self.samplingInterval + 3 && [read compare:_diskCounters[0]] >= 0 && [write compare:_diskCounters[1]] >= 0) {
            _remote[@"diskRead"] = @((read.unsignedLongLongValue - _diskCounters[0].unsignedLongLongValue) / elapsed);
            _remote[@"diskWrite"] = @((write.unsignedLongLongValue - _diskCounters[1].unsignedLongLongValue) / elapsed);
            _remote[@"diskSource"] = @"Sysmontap";
        } else {
            [_remote removeObjectsForKeys:@[@"diskRead", @"diskWrite"]];
        }
        _diskCounters = @[read, write];
        _diskTime = now;
    }
    os_unfair_lock_unlock(&_lock);
    [self publishSnapshot];
}

- (NSArray<NSDictionary<NSString *, id> *> *)processes {
    os_unfair_lock_lock(&_lock);
    NSArray *copy = NSProcessInfo.processInfo.systemUptime - _processTime < self.samplingInterval + 3 ? _processes : nil;
    os_unfair_lock_unlock(&_lock);
    return copy;
}

- (NSString *)processProbe {
    os_unfair_lock_lock(&_lock);
    NSString *copy = _processes && NSProcessInfo.processInfo.systemUptime - _processTime >= self.samplingInterval + 3
        ? @"进程采样流已停止" : _processProbe;
    os_unfair_lock_unlock(&_lock);
    return copy;
}

- (NSDictionary *)processForKey:(NSString *)key {
    if (!key.length) return nil;
    os_unfair_lock_lock(&_lock);
    NSDictionary *record = NSProcessInfo.processInfo.systemUptime - _processTime < self.samplingInterval + 3 ? _processIndex[key] : nil;
    os_unfair_lock_unlock(&_lock);
    return record;
}

- (void)trackProcess:(NSString *)key identity:(NSDictionary *)identity {
    if (!key.length) return;
    os_unfair_lock_lock(&_lock);
    [_trackedProcesses addObject:key];
    _detailKey = [key copy];
    _detailIdentity = [identity copy];
    _detailGeneration++;
    [_gauges removeAllObjects];
    [_gaugeTimes removeAllObjects];
    if (!_processHistory[key]) _processHistory[key] = [NSMutableArray array];
    os_unfair_lock_unlock(&_lock);
}

- (void)untrackProcess:(NSString *)key {
    if (!key.length) return;
    os_unfair_lock_lock(&_lock);
    [_trackedProcesses removeObject:key];
    [_processHistory removeObjectForKey:key];
    if ([_detailKey isEqualToString:key]) {
        _detailKey = nil;
        _detailIdentity = nil;
        _detailGeneration++;
        [_gauges removeAllObjects];
        [_gaugeTimes removeAllObjects];
    }
    os_unfair_lock_unlock(&_lock);
}

- (void)setVisibleGaugeProcesses:(NSArray<NSDictionary *> *)rows {
    NSMutableDictionary *targets = [NSMutableDictionary dictionary];
    for (NSDictionary *row in rows) {
        if ([row[@"pid"] unsignedIntValue] && row[@"key"]) targets[row[@"key"]] = row;
    }
    os_unfair_lock_lock(&_lock);
    BOOL changed = targets.count != _visibleGaugeTargets.count;
    for (NSString *pid in targets) {
        changed |= !SameProcessInstance(targets[pid], _visibleGaugeTargets[pid]);
    }
    if (changed) {
        for (NSString *pid in _tableGaugeCache.allKeys) {
            if (!SameProcessInstance(targets[pid], _visibleGaugeTargets[pid])) [_tableGaugeCache removeObjectForKey:pid];
        }
        _visibleGaugeTargets = targets;
        if (!_detailKey) _detailGeneration++;
    }
    os_unfair_lock_unlock(&_lock);
}

- (NSUInteger)copyGaugePIDs:(uint32_t *)pids capacity:(NSUInteger)capacity generation:(uint64_t *)generation {
    os_unfair_lock_lock(&_lock);
    *generation = _detailGeneration;
    NSUInteger count = 0;
    BOOL live = NSProcessInfo.processInfo.systemUptime - _processTime < self.samplingInterval + 3;
    if (live && capacity && _detailKey) {
        NSDictionary *current = _processIndex[_detailKey];
        if (SameProcessInstance(_detailIdentity, current) && [current[@"pid"] unsignedIntValue]) {
            pids[count++] = [current[@"pid"] unsignedIntValue];
        }
    } else if (live) {
        for (NSString *key in [_visibleGaugeTargets.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
            if (count == capacity) break;
            NSDictionary *current = _processIndex[key];
            if (SameProcessInstance(_visibleGaugeTargets[key], current)) pids[count++] = [current[@"pid"] unsignedIntValue];
        }
    }
    os_unfair_lock_unlock(&_lock);
    return count;
}

- (NSDictionary *)processTableGauges {
    os_unfair_lock_lock(&_lock);
    NSMutableDictionary *rows = [NSMutableDictionary dictionary];
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    NSTimeInterval lifetime = self.samplingInterval * 2 + 3;
    for (NSString *pid in _tableGaugeCache) {
        if (!SameProcessInstance(_visibleGaugeTargets[pid], _processIndex[pid])) continue;
        NSDictionary *entry = _tableGaugeCache[pid];
        NSMutableDictionary *fields = [NSMutableDictionary dictionary];
        for (NSString *provider in entry) {
            NSDictionary *reading = entry[provider];
            if (now - [reading[@"time"] doubleValue] <= lifetime) {
                [fields addEntriesFromDictionary:reading[@"sample"]];
            }
        }
        if (fields.count) rows[pid] = fields;
    }
    os_unfair_lock_unlock(&_lock);
    return rows;
}

- (NSDictionary *)processGaugesForKey:(NSString *)key {
    os_unfair_lock_lock(&_lock);
    NSMutableDictionary *values = [NSMutableDictionary dictionary];
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if ([_detailKey isEqualToString:key] && now - _processTime < self.samplingInterval + 3 &&
        SameProcessInstance(_detailIdentity, _processIndex[key])) {
        for (NSString *provider in _gauges) {
            NSString *status = _gauges[provider][@"status"];
            if (![status isEqualToString:@"active"] || now - [_gaugeTimes[provider] doubleValue] < self.samplingInterval + 4) {
                values[provider] = _gauges[provider];
            }
        }
    }
    os_unfair_lock_unlock(&_lock);
    return values;
}

- (NSArray<NSDictionary<NSString *, id> *> *)processHistoryForKey:(NSString *)key {
    os_unfair_lock_lock(&_lock);
    NSArray *copy = [_processHistory[key] copy];
    os_unfair_lock_unlock(&_lock);
    return copy;
}
@end
