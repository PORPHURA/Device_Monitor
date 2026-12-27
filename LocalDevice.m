#import "Localization.h"
#import "LocalDevice.h"
#import "Telemetry.h"
#import <idevice.h>
#import <arpa/inet.h>
#import <dns_sd.h>
#import <ifaddrs.h>
#import <mach/mach_time.h>
#import <math.h>
#import <poll.h>
#import <unistd.h>

struct GpuGraphics;
struct GpuFrameTrace;
struct MonitorExtras;
struct IdeviceFfiError *gpu_tunnel_connect(uint16_t, struct RpPairingFileHandle *,
                                          struct AdapterHandle **, struct RsdHandshakeHandle **);
struct IdeviceFfiError *gpu_dvt_connect(struct AdapterHandle *, struct RsdHandshakeHandle *,
                                       struct RemoteServerHandle **);
struct IdeviceFfiError *gpu_graphics_open(struct RemoteServerHandle *, struct GpuGraphics **);
struct IdeviceFfiError *gpu_graphics_next(struct GpuGraphics *, uint8_t **, size_t *);
void gpu_graphics_close(struct GpuGraphics *, bool);
struct IdeviceFfiError *gpu_counter_info(struct RemoteServerHandle *, uint8_t **, size_t *);
struct IdeviceFfiError *gpu_frame_open(struct RemoteServerHandle *, const uint8_t *, size_t,
                                      double, struct GpuFrameTrace **);
struct IdeviceFfiError *gpu_frame_poll(struct GpuFrameTrace *, double *);
void gpu_frame_close(struct GpuFrameTrace *);
struct MonitorExtras *monitor_extras_open(struct AdapterHandle *, struct RsdHandshakeHandle *, uint32_t);
struct IdeviceFfiError *monitor_extras_poll(struct MonitorExtras *, uint8_t **, size_t *);
void monitor_extras_close(struct MonitorExtras *);
void monitor_extras_track(struct MonitorExtras *, const uint32_t *, size_t, uint64_t);

static NSString *const HostName = @"iPad GPU Probe";
static NSString *const ErrorDomain = @"GPUProbe";
static const NSTimeInterval PairingDuration = 120;
static const NSTimeInterval SampleDuration = 60;

static NSError *ProbeError(NSString *message) {
    return [NSError errorWithDomain:ErrorDomain code:1 userInfo:@{NSLocalizedDescriptionKey: message}];
}

static NSError *LibraryError(struct IdeviceFfiError *error, NSString *stage) {
    if (!error) return nil;
    NSString *message = [NSString stringWithFormat:@"%@（%d/%d）", stage, error->code, error->sub_code];
    idevice_error_free(error);
    return ProbeError(message);
}

static NSURL *PairingURL(void) {
    // LiveContainer redirects the guest's HOME before launch. Foundation's
    // Application Support lookup can be cached by the host process.
    const char *home = getenv("HOME");
    const char *fixed = getenv("CFFIXED_USER_HOME");
    NSString *directory = NSHomeDirectory();
    if (home && fixed && home[0] == '/' && strcmp(home, fixed) == 0) {
        directory = [NSString stringWithUTF8String:home] ?: directory;
    }
    NSString *path = [directory stringByAppendingPathComponent:@"Library/Application Support/LocalDevelopmentPairing.plist"];
    return [NSURL fileURLWithPath:path isDirectory:NO];
}

static NSError *LoadPairing(struct RpPairingFileHandle **pairing) {
    NSURL *file = PairingURL();
    NSError *readError = nil;
    NSData *data = [NSData dataWithContentsOfURL:file options:0 error:&readError];
    if (!data) {
        if ([readError.domain isEqualToString:NSCocoaErrorDomain] &&
            (readError.code == NSFileReadNoSuchFileError || readError.code == NSFileNoSuchFileError)) {
            return ProbeError(L(@"当前数据容器没有配对记录。请确认 LiveContainer 选中了原来的数据容器。"));
        }
        return ProbeError([NSString stringWithFormat:L(@"当前容器的配对记录无法读取（%ld）。"), (long)readError.code]);
    }
    if (!data.length || data.length > 65536) return ProbeError(L(@"当前容器的配对记录大小无效。"));
    return LibraryError(rp_pairing_file_from_bytes(data.bytes, data.length, pairing), L(@"当前容器的配对记录格式无效"));
}

static BOOL StorePairing(NSData *data, NSError **error) {
    NSURL *file = PairingURL();
    NSURL *directory = file.URLByDeletingLastPathComponent;
    if (![NSFileManager.defaultManager createDirectoryAtURL:directory withIntermediateDirectories:YES
                                                 attributes:nil error:error]) return NO;
    [directory setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:NULL];
    if (![data writeToURL:file options:NSDataWritingAtomic | NSDataWritingFileProtectionCompleteUntilFirstUserAuthentication
                    error:error]) return NO;
    [file setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:NULL];
    struct RpPairingFileHandle *check = NULL;
    NSError *verification = LoadPairing(&check);
    rp_pairing_file_free(check);
    if (verification && error) *error = verification;
    return verification == nil;
}

static id TakePlist(uint8_t *bytes, size_t length) {
    if (!bytes) return nil;
    NSData *data = [NSData dataWithBytes:bytes length:length];
    idevice_data_free(bytes, length);
    return [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable
                                                       format:NULL error:NULL];
}

static void ShowPIN(const char *value, void *context) {
    if (!value) return;
    PairingPIN pin = (__bridge PairingPIN)context;
    pin([NSString stringWithUTF8String:value]);
}

static void PairingAdvertised(DNSServiceRef ref, DNSServiceFlags flags, DNSServiceErrorType error,
                              const char *name, const char *type, const char *domain, void *context) {
    *(DNSServiceErrorType *)context = error;
}

static BOOL AddressBytes(const struct sockaddr *address, struct in6_addr *result) {
    if (!address) return NO;
    if (address->sa_family == AF_INET6) {
        *result = ((const struct sockaddr_in6 *)address)->sin6_addr;
        return YES;
    }
    if (address->sa_family != AF_INET) return NO;
    *result = (struct in6_addr){0};
    result->s6_addr[10] = result->s6_addr[11] = 0xff;
    memcpy(result->s6_addr + 12, &((const struct sockaddr_in *)address)->sin_addr, 4);
    return YES;
}

static BOOL IsLocalPeer(const struct sockaddr *peer) {
    struct ifaddrs *interfaces = NULL;
    struct in6_addr peerBytes;
    if (!AddressBytes(peer, &peerBytes) || getifaddrs(&interfaces) != 0) return NO;
    BOOL sameDevice = NO;
    for (struct ifaddrs *interface = interfaces; interface; interface = interface->ifa_next) {
        struct in6_addr interfaceBytes;
        if (AddressBytes(interface->ifa_addr, &interfaceBytes) &&
            memcmp(&peerBytes, &interfaceBytes, sizeof(peerBytes)) == 0) {
            sameDevice = YES;
            break;
        }
    }
    freeifaddrs(interfaces);
    return sameDevice;
}

// The tunnel always uses LocalDevVPN's on-device address. Bonjour only supplies the port.
struct PairingDiscovery {
    DNSServiceRef resolver;
    uint16_t port;
};

static void ResolvePairingPort(DNSServiceRef ref, DNSServiceFlags flags, uint32_t index,
                               DNSServiceErrorType error, const char *name, const char *host,
                               uint16_t port, uint16_t length, const unsigned char *txt, void *context) {
    if (!error) ((struct PairingDiscovery *)context)->port = ntohs(port);
}

static void FindPairingService(DNSServiceRef ref, DNSServiceFlags flags, uint32_t index,
                               DNSServiceErrorType error, const char *name, const char *type,
                               const char *domain, void *context) {
    struct PairingDiscovery *discovery = context;
    if (!error && (flags & kDNSServiceFlagsAdd) && !discovery->resolver) {
        DNSServiceResolve(&discovery->resolver, 0, index, name, type, domain, ResolvePairingPort, context);
    }
}

static uint16_t DiscoverPort(void) {
    DNSServiceRef browser = NULL;
    struct PairingDiscovery discovery = {0};
    if (DNSServiceBrowse(&browser, 0, 0, "_remotepairing._tcp", NULL, FindPairingService, &discovery)) {
        return 49152;
    }
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 2;
    while (!discovery.port && NSProcessInfo.processInfo.systemUptime < deadline) {
        DNSServiceRef next = discovery.resolver ?: browser;
        struct pollfd socket = { DNSServiceRefSockFD(next), POLLIN, 0 };
        if (poll(&socket, 1, 200) > 0 && DNSServiceProcessResult(next)) break;
    }
    if (discovery.resolver) DNSServiceRefDeallocate(discovery.resolver);
    DNSServiceRefDeallocate(browser);
    return discovery.port ?: 49152;
}

static struct GpuFrameTrace *OpenFrameTrace(struct AdapterHandle *adapter, struct RsdHandshakeHandle *rsd,
                                            struct RemoteServerHandle **server) {
    mach_timebase_info_data_t timebase = {0};
    if (mach_timebase_info(&timebase) != KERN_SUCCESS || !timebase.denom) return NULL;
    // Ask Instruments for the Core Animation event class only, with no call stack actions.
    NSDictionary *trigger = @{
        @"kdf2": [NSSet setWithObject:@0x31800000], @"tk": @3,
        @"ta": @[@[@0], @[@2]], @"uuid": NSUUID.UUID.UUIDString,
    };
    NSData *config = [NSKeyedArchiver archivedDataWithRootObject:@{@"tc": @[trigger], @"rp": @100,
        @"bm": @0, @"ur": @500} requiringSecureCoding:YES error:NULL];
    if (!config.length) return NULL;
    NSError *error = LibraryError(gpu_dvt_connect(adapter, rsd, server), L(@"无法打开帧事件通道"));
    if (error) return NULL;
    struct GpuFrameTrace *trace = NULL;
    double secondsPerTick = (double)timebase.numer / timebase.denom / 1e9;
    error = LibraryError(gpu_frame_open(*server, config.bytes, config.length, secondsPerTick, &trace),
                         L(@"无法开始帧事件采样"));
    if (error) return NULL;
    return trace;
}

@implementation LocalDevice {
    BOOL _canceled;
    int _pairingSocket;
}

- (instancetype)init {
    self = [super init];
    if (self) _pairingSocket = -1;
    return self;
}

+ (BOOL)hasPairing {
    struct RpPairingFileHandle *pairing = NULL;
    NSError *failure = LoadPairing(&pairing);
    rp_pairing_file_free(pairing);
    return failure == nil;
}

+ (NSString *)pairingStatus {
    struct RpPairingFileHandle *pairing = NULL;
    NSError *failure = LoadPairing(&pairing);
    rp_pairing_file_free(pairing);
    return failure.localizedDescription ?: L(@"当前容器的配对记录已读取");
}

+ (BOOL)importPairingFromURL:(NSURL *)URL error:(NSError **)error {
    BOOL scoped = [URL startAccessingSecurityScopedResource];
    NSData *data = [NSData dataWithContentsOfURL:URL options:NSDataReadingMappedIfSafe error:error];
    if (scoped) [URL stopAccessingSecurityScopedResource];
    if (!data) return NO;
    if (!data.length || data.length > 65536) {
        if (error) *error = ProbeError(L(@"请选择当前 iPad 的 Remote Pairing plist。"));
        return NO;
    }
    struct RpPairingFileHandle *pairing = NULL;
    NSError *invalid = LibraryError(rp_pairing_file_from_bytes(data.bytes, data.length, &pairing),
                                    L(@"无法识别 Remote Pairing 文件"));
    rp_pairing_file_free(pairing);
    if (invalid) {
        if (error) *error = invalid;
        return NO;
    }
    return StorePairing(data, error);
}

- (BOOL)isCanceled {
    @synchronized (self) { return _canceled; }
}

- (void)cancel {
    @synchronized (self) {
        _canceled = YES;
        if (_pairingSocket >= 0) shutdown(_pairingSocket, SHUT_RDWR);
    }
}

- (BOOL)pairWithPIN:(PairingPIN)pin status:(ProbeStatus)status error:(NSError **)error {
    struct PairableHostHandle *host = NULL;
    struct RpPairingFileHandle *pairing = NULL;
    char *serviceName = NULL;
    uint8_t *txt = NULL;
    size_t txtLength = 0;
    DNSServiceRef advertisement = NULL;
    int listener = -1;
    int accepted = -1;
    NSError *failure = nil;
    BOOL saved = NO;
    DNSServiceErrorType registrationError = 0;
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + PairingDuration;

    failure = LibraryError(pairable_host_prepare(HostName.UTF8String, NULL, false, &host,
                                                 &serviceName, &txt, &txtLength, NULL), L(@"创建配对会话失败"));
    if (failure) goto done;
    {
        id values = TakePlist(txt, txtLength);
        txt = NULL;
        NSMutableDictionary *records = [NSMutableDictionary dictionary];
        if ([values isKindOfClass:NSDictionary.class]) {
            for (NSString *key in values) {
                id value = values[key];
                if ([value isKindOfClass:NSString.class]) records[key] = [value dataUsingEncoding:NSUTF8StringEncoding];
                if ([value isKindOfClass:NSData.class]) records[key] = value;
            }
        }
        NSData *TXTData = [NSNetService dataFromTXTRecordDictionary:records];
        struct sockaddr_in6 address = { .sin6_len = sizeof(address), .sin6_family = AF_INET6 };
        socklen_t addressLength = sizeof(address);
        int dualStack = 0;
        listener = socket(AF_INET6, SOCK_STREAM, 0);
        if (listener < 0 ||
            setsockopt(listener, IPPROTO_IPV6, IPV6_V6ONLY, &dualStack, sizeof(dualStack)) ||
            bind(listener, (struct sockaddr *)&address, sizeof(address)) ||
            listen(listener, 4) || getsockname(listener, (struct sockaddr *)&address, &addressLength)) {
            failure = ProbeError(L(@"无法打开本机配对端口。"));
            goto done;
        }
        registrationError = DNSServiceRegister(&advertisement, 0, 0, serviceName,
                                                "_remotepairing-pairable-host._tcp", NULL, NULL,
                                                address.sin6_port, (uint16_t)TXTData.length, TXTData.bytes,
                                                PairingAdvertised, &registrationError);
        if (registrationError) goto done;
    }

    status(L(@"等待配对。打开「设置 → 隐私与安全性 → 开发者模式」，选择 iPad GPU Probe。"));
    struct pollfd pending[] = {
        {listener, POLLIN, 0}, {DNSServiceRefSockFD(advertisement), POLLIN, 0}
    };
    while (![self isCanceled] && !registrationError && NSProcessInfo.processInfo.systemUptime < deadline) {
        if (poll(pending, 2, 200) <= 0) continue;
        if (pending[1].revents & POLLIN) {
            DNSServiceErrorType result = DNSServiceProcessResult(advertisement);
            if (result) registrationError = result;
        }
        if (pending[0].revents & POLLIN) {
            struct sockaddr_storage peer;
            socklen_t size = sizeof(peer);
            accepted = accept(listener, (struct sockaddr *)&peer, &size);
            if (accepted < 0) continue;
            if (IsLocalPeer((struct sockaddr *)&peer)) break;
            close(accepted);
            accepted = -1;
        }
    }
    if (accepted < 0 || registrationError || [self isCanceled]) goto done;
    @synchronized (self) {
        _pairingSocket = accepted;
        if (_canceled) shutdown(accepted, SHUT_RDWR);
    }
    {
        // Closing the TCP session also releases the duplicate socket used by idevice.
        NSTimeInterval remaining = MAX(0, deadline - NSProcessInfo.processInfo.systemUptime);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(remaining * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @synchronized (self) {
                if (self->_pairingSocket >= 0) shutdown(self->_pairingSocket, SHUT_RDWR);
            }
        });
        failure = LibraryError(pairable_host_accept_fd(host, accepted, ShowPIN, (__bridge void *)pin,
                                                     NULL, &pairing), L(@"本机配对未完成"));
    }
    if (!failure && pairing && ![self isCanceled]) {
        uint8_t *bytes = NULL;
        size_t length = 0;
        failure = LibraryError(rp_pairing_file_to_bytes(pairing, &bytes, &length), L(@"无法保存配对记录"));
        if (!failure && bytes) {
            saved = StorePairing([NSData dataWithBytes:bytes length:length], &failure);
            idevice_data_free(bytes, length);
        }
    }

done:
    if (advertisement) DNSServiceRefDeallocate(advertisement);
    @synchronized (self) {
        _pairingSocket = -1;
        if (accepted >= 0) close(accepted);
    }
    if (listener >= 0) close(listener);
    rp_pairing_file_free(pairing);
    pairable_host_free(host);
    if (serviceName) idevice_string_free(serviceName);
    if (txt) idevice_data_free(txt, txtLength);
    if (!saved && error) {
        if (registrationError) failure = ProbeError([NSString stringWithFormat:
            L(@"Bonjour 发布失败（%d）。请确认此 App 获得了本地网络权限。"), registrationError]);
        *error = failure ?: ProbeError([self isCanceled] ? L(@"配对已取消。") : L(@"配对超时。"));
    }
    return saved;
}

- (BOOL)sampleAtPort:(uint16_t)port continuous:(BOOL)continuous interval:(NSTimeInterval)interval connected:(dispatch_block_t)connected status:(ProbeStatus)status sample:(GraphicsSample)sample error:(NSError **)error {
    struct RpPairingFileHandle *pairing = NULL;
    struct AdapterHandle *adapter = NULL;
    struct RsdHandshakeHandle *rsd = NULL;
    struct RemoteServerHandle *server = NULL;
    struct RemoteServerHandle *frameServer = NULL;
    struct GpuGraphics *graphics = NULL;
    struct GpuFrameTrace *frameTrace = NULL;
    struct MonitorExtras *extras = NULL;
    BOOL received = NO;
    NSString *connectionError = L(@"配对记录已读取，但本机连接未建立。先确认 LocalDevVPN 和开发者模式");
    NSError *failure = LoadPairing(&pairing);
    if (failure) goto done;
    uint16_t selectedPort = port ?: DiscoverPort();
    status([NSString stringWithFormat:L(@"正在通过 LocalDevVPN 连接本机端口 %u…"), selectedPort]);
    failure = LibraryError(gpu_tunnel_connect(selectedPort, pairing, &adapter, &rsd), connectionError);
    if (failure && !port && selectedPort != 49152 && ![self isCanceled]) {
        status(L(@"自动发现的端口无法连接，正在试本机默认端口 49152…"));
        failure = LibraryError(gpu_tunnel_connect(49152, pairing, &adapter, &rsd), connectionError);
    }
    if (failure || [self isCanceled]) goto done;

    if (connected) connected();
    status(L(@"已连接本机，正在打开 Instruments 服务…"));
    failure = LibraryError(gpu_dvt_connect(adapter, rsd, &server),
                           L(@"Instruments 服务不可用。请检查设备的 Developer Disk Image"));
    if (failure || [self isCanceled]) goto done;
    {
        uint8_t *bytes = NULL;
        size_t length = 0;
        NSError *capabilityError = LibraryError(gpu_counter_info(server, &bytes, &length), L(@"Metal 计数器通道未响应"));
        id info = TakePlist(bytes, length);
        BOOL hasCapabilities = [info isKindOfClass:NSArray.class] || [info isKindOfClass:NSDictionary.class];
        status(hasCapabilities ? L(@"Metal 计数器服务响应。开始读取图形实时样本。")
                               : (capabilityError.localizedDescription ?: L(@"开始读取图形实时样本。")));
        remote_server_free(server);
        server = NULL;
    }
    if ([self isCanceled]) goto done;
    failure = LibraryError(gpu_dvt_connect(adapter, rsd, &server), L(@"无法重新打开 Instruments"));
    if (failure) goto done;
    failure = LibraryError(gpu_graphics_open(server, &graphics), L(@"无法启动 Instruments 图形采样"));
    if (failure) goto done;

    frameTrace = OpenFrameTrace(adapter, rsd, &frameServer);
    if (![self isCanceled]) extras = monitor_extras_open(adapter, rsd, (uint32_t)llround(interval * 1000));
    status(continuous ? L(@"自动监看中。切到后台时暂停。") : L(@"图形采样已启动。可切换到另一个 App，60 秒后回来查看。"));
    {
        NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + SampleDuration;
        NSTimeInterval nextPublish = 0;
        NSNumber *latestFrameRate = nil;
        while (![self isCanceled] && (continuous || NSProcessInfo.processInfo.systemUptime < deadline)) {
            @autoreleasepool {
                uint8_t *bytes = NULL;
                size_t length = 0;
                failure = LibraryError(gpu_graphics_next(graphics, &bytes, &length), L(@"读取实时图形样本失败"));
                id fields = TakePlist(bytes, length);
                if (failure) break;
                if ([fields isKindOfClass:NSDictionary.class]) {
                    NSNumber *frameRate = nil;
                    if (frameTrace) {
                        double rate = NAN;
                        struct IdeviceFfiError *traceError = gpu_frame_poll(frameTrace, &rate);
                        if (traceError) {
                            idevice_error_free(traceError);
                            gpu_frame_close(frameTrace);
                            frameTrace = NULL;
                            remote_server_free(frameServer);
                            frameServer = NULL;
                        } else if (isfinite(rate)) {
                            frameRate = @(rate);
                        }
                    }
                    received = YES;
                    if (frameRate) latestFrameRate = frameRate;
                    NSDictionary *diagnostics = nil;
                    if (extras) {
                        uint64_t generation = 0;
                        uint32_t pids[12];
                        NSUInteger count = [Telemetry.shared copyGaugePIDs:pids capacity:12 generation:&generation];
                        monitor_extras_track(extras, pids, count, generation);
                        uint8_t *result = NULL;
                        size_t size = 0;
                        struct IdeviceFfiError *problem = monitor_extras_poll(extras, &result, &size);
                        if (problem) idevice_error_free(problem);
                        id values = TakePlist(result, size);
                        if ([values isKindOfClass:NSDictionary.class]) diagnostics = values;
                    }
                    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
                    BOOL due = now >= nextPublish;
                    if (due) nextPublish = now + interval - MIN(0.12, interval / 10);
                    if (due || diagnostics) sample(due ? fields : nil, latestFrameRate, frameTrace != NULL, diagnostics);
                    if (due) latestFrameRate = nil;
                }
            }
        }
    }

done:
    monitor_extras_close(extras);
    gpu_frame_close(frameTrace);
    remote_server_free(frameServer);
    gpu_graphics_close(graphics, failure == nil);
    remote_server_free(server);
    rsd_handshake_free(rsd);
    adapter_free(adapter);
    rp_pairing_file_free(pairing);
    if (error && failure && ![self isCanceled]) *error = failure;
    return received;
}
@end
