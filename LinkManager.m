//
//  LinkManager.m
//  LinkManager
//

// Amazon Fling ships a device library only. The simulator does not compile discovery or launch.
#if !TARGET_OS_SIMULATOR

#import "LinkManager.h"

#import <AmazonFling/AmazonFling.h>
#import <CFNetwork/CFNetwork.h>
#import <UIKit/UIKit.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <net/if.h>
#import <ifaddrs.h>
#import <unistd.h>
#import <fcntl.h>
#import <objc/runtime.h>
#import <mach/mach.h>

static NSString * const kSSDPAddress = @"239.255.255.250";
static const uint16_t kSSDPPort = 1900;
static NSString * const kDIALServiceType = @"urn:dial-multiscreen-org:service:dial:1";
static NSTimeInterval const kRefreshInterval = 5.0;
static NSTimeInterval const kStaleTimeout = 1800.0;

@interface LinkDevice ()
@property (nonatomic, copy) NSString *modelName;
@property (nonatomic, copy) NSString *manufacturer;
// DIAL Application-URL, including the trailing slash
@property (nonatomic, copy) NSString *applicationURL;
@property (nonatomic, assign) NSTimeInterval lastSeen;
@property (nonatomic, assign) BOOL fromFling;
@end

@implementation LinkDevice
@end

@interface LinkXMLParser : NSObject <NSXMLParserDelegate>
@property (nonatomic, copy) NSString *currentElement;
@property (nonatomic, strong) NSMutableString *currentText;
@property (nonatomic, copy) NSString *friendlyName;
@property (nonatomic, copy) NSString *manufacturer;
@property (nonatomic, copy) NSString *modelName;
@property (nonatomic, copy) NSString *modelNumber;
@property (nonatomic, copy) NSString *udn;
@end

@implementation LinkXMLParser

- (void)parser:(NSXMLParser *)parser didStartElement:(NSString *)elementName namespaceURI:(NSString *)namespaceURI qualifiedName:(NSString *)qName attributes:(NSDictionary<NSString *,NSString *> *)attributeDict {
    self.currentElement = elementName.lowercaseString;
    self.currentText = [NSMutableString string];
}

- (void)parser:(NSXMLParser *)parser foundCharacters:(NSString *)string {
    [self.currentText appendString:string];
}

- (void)parser:(NSXMLParser *)parser didEndElement:(NSString *)elementName namespaceURI:(NSString *)namespaceURI qualifiedName:(NSString *)qName {
    NSString *value = [self.currentText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *key = elementName.lowercaseString;
    if ([key isEqualToString:@"friendlyname"]) {
        self.friendlyName = value;
    } else if ([key isEqualToString:@"manufacturer"]) {
        self.manufacturer = value;
    } else if ([key isEqualToString:@"modelname"]) {
        self.modelName = value;
    } else if ([key isEqualToString:@"modelnumber"]) {
        self.modelNumber = value;
    } else if ([key isEqualToString:@"udn"]) {
        self.udn = value;
    }
    self.currentText = nil;
}

@end

@interface LinkManager () <DiscoveryListener, InstallDiscoveryListener>
@property (nonatomic, copy, readwrite) NSArray<LinkDevice *> *discoveredDevices;
@property (nonatomic, strong) DiscoveryController *flingController;
@property (nonatomic, assign) BOOL flingReady;
@property (nonatomic, strong) InstallDiscoveryController *installController;
@property (nonatomic, assign) BOOL installReady;
@property (nonatomic, strong) NSMutableDictionary<NSString *, LinkDevice *> *deviceMap;
/// Keeps the DIAL address by device id and name. A later Fling report is a new object and has no address.
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *dialURLByKey;
@property (nonatomic, strong) NSMutableDictionary<NSString *, id<RemoteInstallService>> *installServices;
@property (nonatomic, strong) NSMutableSet<NSString *> *pendingLocations;
@property (nonatomic, strong) dispatch_queue_t socketQueue;
@property (nonatomic, assign) int searchSocket;
@property (nonatomic, assign) int multicastSocket;
@property (nonatomic, strong, nullable) dispatch_source_t readSource;
@property (nonatomic, strong, nullable) dispatch_source_t multicastReadSource;
@property (nonatomic, strong, nullable) dispatch_source_t refreshTimer;
@property (nonatomic, assign) BOOL sweeping;
// After an intentional scan stop, Fling's lost callback must not drop found devices from the list
@property (nonatomic, assign) BOOL keepingFoundDevices;
@property (nonatomic, assign) NSInteger launchToken;
// Invalidates install queries that have not returned when the page is left
@property (nonatomic, assign) NSInteger installQueryEpoch;
// While greater than 0, a Fling lost callback must not clear the category button
@property (nonatomic, assign) NSInteger installQueryCount;
@end

@implementation LinkManager

+ (instancetype)sharedManager {
    static LinkManager *manager = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        manager = [[LinkManager alloc] init];
    });
    return manager;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _discoveredDevices = @[];
        _deviceMap = [NSMutableDictionary dictionary];
        _dialURLByKey = [NSMutableDictionary dictionary];
        _installServices = [NSMutableDictionary dictionary];
        _pendingLocations = [NSMutableSet set];
        _socketQueue = dispatch_queue_create("com.castly.firetv.ssdp", DISPATCH_QUEUE_SERIAL);
        _searchSocket = -1;
        _multicastSocket = -1;
    }
    return self;
}

#pragma mark - Discovery

- (void)beginSweep {
    self.keepingFoundDevices = NO;
    // Fire TV does not answer SSDP. It shows up through Fling and the install service.
    // If the service type is missing from NSBonjourServices, the Bonjour run loop returns immediately and spins.
    [self startFlingDiscovery];
    [self startInstallDiscovery];
    if (self.sweeping) {
        dispatch_async(self.socketQueue, ^{
            [self sendSearch];
        });
        return;
    }
    self.sweeping = YES;
    dispatch_async(self.socketQueue, ^{
        [self openSockets];
        [self sendSearch];
        [self startRefreshTimer];
    });
}

- (void)endSweep {
    // Stop discovery only. close reports devices lost immediately, and that report must not clear the category button.
    self.keepingFoundDevices = YES;
    [self stopFlingDiscovery];
    if (!self.sweeping) {
        return;
    }
    self.sweeping = NO;
    self.launchToken += 1;
    dispatch_async(self.socketQueue, ^{
        if (self.refreshTimer) {
            dispatch_source_cancel(self.refreshTimer);
            self.refreshTimer = nil;
        }
        [self closeReadSource:&_readSource socket:&_searchSocket];
        [self closeReadSource:&_multicastReadSource socket:&_multicastSocket];
    });
    @synchronized (self.pendingLocations) {
        [self.pendingLocations removeAllObjects];
    }
}

- (void)leaveSweep {
    // Leaving the page cancels an in-flight launch and any install query
    self.launchToken += 1;
    self.installQueryEpoch += 1;
    [self endSweep];
    [self stopInstallDiscovery];
    @synchronized (self.installServices) {
        [self.installServices removeAllObjects];
    }
    @synchronized (self.deviceMap) {
        [self.deviceMap removeAllObjects];
    }
    self.discoveredDevices = @[];
}

- (void)startFlingDiscovery {
    if (!self.flingController) {
        self.flingController = [[DiscoveryController alloc] init];
    }
    if (self.flingReady) {
        [self.flingController resume];
        return;
    }
    self.flingReady = YES;
    [self.flingController searchDefaultPlayerWithListener:self andEnableLogs:NO];
}

- (void)stopFlingDiscovery {
    if (!self.flingReady || !self.flingController) {
        return;
    }
    // close only, and keep the object. Dropping it and searching again starts another Bonjour thread.
    [self.flingController close];
}

- (void)startInstallDiscovery {
    if (!self.installController) {
        self.installController = [[InstallDiscoveryController alloc] init];
    }
    if (self.installReady) {
        [self.installController resume];
        return;
    }
    self.installReady = YES;
    [self.installController searchInstallServiceWithListener:self andEnableLogs:NO];
}

- (void)stopInstallDiscovery {
    if (!self.installReady || !self.installController) {
        return;
    }
    // close only, and keep the object. The next scan calls resume.
    [self.installController close];
}

- (void)deviceDiscovered:(id<RemoteMediaPlayer>)device {
    if (!device) {
        return;
    }
    NSString *name = [device name] ?: @"";
    NSString *identifier = [device uniqueIdentifier] ?: @"";
    LinkDevice *found = [[LinkDevice alloc] init];
    found.deviceId = identifier.length > 0 ? identifier : name;
    found.name = name.length > 0 ? name : @"Fire TV";
    found.manufacturer = @"Amazon";
    found.modelName = @"";
    NSString *ipv4 = [self routeIPv4FromObject:device];
    found.applicationURL = ipv4.length > 0 ? [NSString stringWithFormat:@"http://%@:8009/apps/", ipv4] : @"";
    found.ipAddress = ipv4 ?: @"";
    found.lastSeen = [NSDate date].timeIntervalSince1970;
    found.fromFling = YES;
    [self attachKnownAddressToDevice:found];
    [self upsertDevice:found];
}

- (void)deviceLost:(id<RemoteMediaPlayer>)device {
    // Asking whether the app is installed makes Fling report the device lost immediately. The TV is still there.
    if (self.keepingFoundDevices || self.installQueryCount > 0) {
        return;
    }
    NSString *identifier = [device uniqueIdentifier] ?: @"";
    if (identifier.length > 0) {
        [self removeDeviceId:identifier];
    }
}

- (void)discoveryFailure {
}

- (void)installServiceDiscovered:(id<RemoteInstallService>)device {
    if (!device) {
        return;
    }
    NSString *name = [device name] ?: @"";
    NSString *identifier = [self normalizedIdentifier:[device uniqueIdentifier]];
    if (identifier.length > 0) {
        @synchronized (self.installServices) {
            self.installServices[identifier] = device;
        }
    }
    NSString *ipv4 = [self routeIPv4FromObject:device];
    if (ipv4.length == 0) {
        return;
    }
    LinkDevice *found = [[LinkDevice alloc] init];
    found.deviceId = identifier.length > 0 ? identifier : ipv4;
    found.name = name.length > 0 ? name : @"Fire TV";
    found.manufacturer = @"Amazon";
    found.ipAddress = ipv4;
    found.applicationURL = [NSString stringWithFormat:@"http://%@:8009/apps/", ipv4];
    found.lastSeen = [NSDate date].timeIntervalSince1970;
    found.fromFling = NO;
    [self upsertDevice:found];
}

- (void)installServiceLost:(id<RemoteInstallService>)device {
    if (self.keepingFoundDevices || self.installQueryCount > 0) {
        return;
    }
    NSString *identifier = [self normalizedIdentifier:[device uniqueIdentifier]];
    if (identifier.length == 0) {
        return;
    }
    @synchronized (self.installServices) {
        [self.installServices removeObjectForKey:identifier];
    }
}

- (uintptr_t)pointerIvarNamed:(const char *)name ofObject:(id)object {
    Ivar ivar = class_getInstanceVariable([object class], name);
    if (!ivar) {
        return 0;
    }
    ptrdiff_t offset = ivar_getOffset(ivar);
    size_t instanceSize = class_getInstanceSize([object class]);
    if (offset < 0 || (size_t)offset + sizeof(uintptr_t) > instanceSize) {
        return 0;
    }
    uintptr_t raw = 0;
    memcpy(&raw, (uint8_t *)(__bridge void *)object + offset, sizeof(raw));
    return raw & 0x0000007fffffffffULL;
}

- (BOOL)readPointer:(uintptr_t *)out fromAddress:(uintptr_t)address {
    address &= 0x0000007fffffffffULL;
    if (out == NULL || address < 0x100000000ULL || (address % sizeof(uintptr_t)) != 0) {
        return NO;
    }
    uintptr_t value = 0;
    vm_size_t copied = 0;
    kern_return_t result = vm_read_overwrite(mach_task_self(),
                                             (vm_address_t)address,
                                             sizeof(value),
                                             (vm_address_t)&value,
                                             &copied);
    if (result != KERN_SUCCESS || copied != sizeof(value)) {
        return NO;
    }
    *out = value & 0x0000007fffffffffULL;
    return YES;
}

- (void)collectIPv4FromAddress:(uintptr_t)address length:(size_t)length into:(NSMutableOrderedSet<NSString *> *)found {
    if (address < 0x100000000ULL || length == 0 || length > 512) {
        return;
    }
    uint8_t buffer[512];
    vm_size_t copied = 0;
    kern_return_t result = vm_read_overwrite(mach_task_self(),
                                             (vm_address_t)address,
                                             length,
                                             (vm_address_t)buffer,
                                             &copied);
    if (result != KERN_SUCCESS || copied == 0) {
        return;
    }
    [self collectIPv4FromBytes:buffer length:copied into:found];
}

- (NSString *)routeIPv4FromObject:(id)object {
    if (![object isKindOfClass:[NSObject class]]) {
        return nil;
    }
    uintptr_t endpoint = [self pointerIvarNamed:"realService" ofObject:object];
    if (endpoint < 0x100000000ULL) {
        return nil;
    }
    // Device starts at ServiceEndpoint+0x18. routes is the map at Device+0x110.
    uintptr_t device = endpoint + 0x18;
    uintptr_t node = 0;
    if (![self readPointer:&node fromAddress:device + 0x110]) {
        return nil;
    }
    uintptr_t end = device + 0x118;
    if (node == 0 || node == end) {
        return nil;
    }
    NSMutableOrderedSet<NSString *> *found = [NSMutableOrderedSet orderedSet];
    NSMutableSet<NSNumber *> *seen = [NSMutableSet set];
    NSInteger count = 0;
    while (node != 0 && node != end && count < 8 && ![seen containsObject:@(node)]) {
        if (!self.sweeping && !self.installReady && !self.flingReady) {
            break;
        }
        [seen addObject:@(node)];
        count += 1;
        [self collectIPv4FromAddress:node + 0x20 length:384 into:found];
        uintptr_t right = 0;
        [self readPointer:&right fromAddress:node + 8];
        if (right != 0 && right != end && ![seen containsObject:@(right)]) {
            node = right;
            uintptr_t left = 0;
            NSInteger guard = 0;
            while (guard < 8 && [self readPointer:&left fromAddress:node] && left != 0 && left != end && ![seen containsObject:@(left)]) {
                [seen addObject:@(node)];
                node = left;
                guard += 1;
            }
            continue;
        }
        uintptr_t parent = 0;
        if (![self readPointer:&parent fromAddress:node + 0x10]) {
            break;
        }
        // Walking parents without a limit loops forever. Also leave as soon as search has stopped.
        NSInteger var_parentGuard = 0;
        while (parent != 0 && parent != end && var_parentGuard < 8 && ![seen containsObject:@(parent)]) {
            if (!self.sweeping && !self.installReady && !self.flingReady) {
                parent = 0;
                break;
            }
            [seen addObject:@(parent)];
            var_parentGuard += 1;
            uintptr_t parentRight = 0;
            [self readPointer:&parentRight fromAddress:parent + 8];
            if (parentRight != node) {
                break;
            }
            node = parent;
            if (![self readPointer:&parent fromAddress:node + 0x10]) {
                parent = 0;
                break;
            }
        }
        node = parent;
    }
    return [self preferredIPv4FromCandidates:found.array];
}

- (void)collectIPv4FromBytes:(const uint8_t *)bytes length:(size_t)length into:(NSMutableOrderedSet<NSString *> *)found {
    size_t index = 0;
    while (index < length) {
        if (bytes[index] < '0' || bytes[index] > '9') {
            index += 1;
            continue;
        }
        size_t end = index;
        while (end < length && end - index < 16 && ((bytes[end] >= '0' && bytes[end] <= '9') || bytes[end] == '.')) {
            end += 1;
        }
        if (end - index >= 7) {
            char text[16] = {0};
            memcpy(text, bytes + index, end - index);
            struct in_addr address;
            if (inet_pton(AF_INET, text, &address) == 1) {
                [found addObject:[NSString stringWithUTF8String:text]];
            }
        }
        index = MAX(end, index + 1);
    }
}

- (NSString *)preferredIPv4FromCandidates:(NSArray<NSString *> *)candidates {
    struct in_addr localAddress;
    NSString *localText = nil;
    NSString *prefix = nil;
    if ([self lookupWiFiAddress:&localAddress mask:NULL name:NULL]) {
        char buffer[INET_ADDRSTRLEN] = {0};
        inet_ntop(AF_INET, &localAddress, buffer, sizeof(buffer));
        localText = [NSString stringWithUTF8String:buffer];
        NSArray<NSString *> *parts = [localText componentsSeparatedByString:@"."];
        if (parts.count == 4) {
            prefix = [NSString stringWithFormat:@"%@.%@.%@.", parts[0], parts[1], parts[2]];
        }
    }
    NSString *only = nil;
    for (NSString *candidate in candidates) {
        if (localText.length > 0 && [candidate isEqualToString:localText]) {
            continue;
        }
        if ([candidate hasPrefix:@"127."] || [candidate hasPrefix:@"0."] || [candidate hasPrefix:@"169.254."]) {
            continue;
        }
        if (prefix.length > 0 && [candidate hasPrefix:prefix]) {
            return candidate;
        }
        if (only == nil) {
            only = candidate;
        } else {
            only = @"";
        }
    }
    return only.length > 0 ? only : nil;
}

- (void)openSockets {
    if (self.searchSocket < 0) {
        self.searchSocket = [self createSocketWithPort:0 joinMulticast:NO bindToWiFi:YES];
        if (self.searchSocket >= 0) {
            self.readSource = [self readSourceForSocket:self.searchSocket];
        }
    }
    if (self.multicastSocket < 0) {
        self.multicastSocket = [self createSocketWithPort:kSSDPPort joinMulticast:YES bindToWiFi:NO];
        if (self.multicastSocket >= 0) {
            self.multicastReadSource = [self readSourceForSocket:self.multicastSocket];
        }
    }
}

- (int)createSocketWithPort:(uint16_t)port joinMulticast:(BOOL)joinMulticast bindToWiFi:(BOOL)bindToWiFi {
    int fd = socket(PF_INET, SOCK_DGRAM, 0);
    if (fd < 0) {
        return -1;
    }
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) {
        fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    }
    int yes = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, sizeof(yes));
    setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, sizeof(yes));
    unsigned char ttl = 4;
    setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, sizeof(ttl));

    struct in_addr wifiAddress;
    BOOL hasWiFi = [self lookupWiFiAddress:&wifiAddress mask:NULL name:NULL];
    if (hasWiFi) {
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &wifiAddress, sizeof(wifiAddress));
    }

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = (bindToWiFi && hasWiFi) ? wifiAddress.s_addr : htonl(INADDR_ANY);
    addr.sin_port = htons(port);
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        close(fd);
        return -1;
    }
    if (joinMulticast) {
        struct ip_mreq mreq;
        mreq.imr_multiaddr.s_addr = inet_addr(kSSDPAddress.UTF8String);
        mreq.imr_interface.s_addr = hasWiFi ? wifiAddress.s_addr : htonl(INADDR_ANY);
        if (setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &mreq, sizeof(mreq)) < 0) {
            close(fd);
            return -1;
        }
    }
    return fd;
}

- (BOOL)lookupWiFiAddress:(struct in_addr *)addressOut mask:(struct in_addr *)maskOut name:(NSString **)nameOut {
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) != 0) {
        return NO;
    }
    BOOL found = NO;
    for (struct ifaddrs *cursor = list; cursor != NULL; cursor = cursor->ifa_next) {
        if (cursor->ifa_addr == NULL || cursor->ifa_addr->sa_family != AF_INET) {
            continue;
        }
        if ((cursor->ifa_flags & IFF_UP) == 0 || (cursor->ifa_flags & IFF_LOOPBACK) != 0) {
            continue;
        }
        NSString *name = [NSString stringWithUTF8String:cursor->ifa_name ?: ""];
        if (![name hasPrefix:@"en"]) {
            continue;
        }
        *addressOut = ((struct sockaddr_in *)cursor->ifa_addr)->sin_addr;
        if (maskOut && cursor->ifa_netmask && cursor->ifa_netmask->sa_family == AF_INET) {
            *maskOut = ((struct sockaddr_in *)cursor->ifa_netmask)->sin_addr;
        }
        if (nameOut) {
            *nameOut = name;
        }
        found = YES;
        if ([name isEqualToString:@"en0"]) {
            break;
        }
    }
    freeifaddrs(list);
    return found;
}

- (dispatch_source_t)readSourceForSocket:(int)fd {
    __weak typeof(self) weakSelf = self;
    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, self.socketQueue);
    dispatch_source_set_event_handler(source, ^{
        [weakSelf receiveFromSocket:fd];
    });
    __block int captured = fd;
    dispatch_source_set_cancel_handler(source, ^{
        if (captured >= 0) {
            close(captured);
        }
    });
    dispatch_resume(source);
    return source;
}

- (void)closeReadSource:(dispatch_source_t __strong *)source socket:(int *)socketFD {
    if (*source) {
        dispatch_source_cancel(*source);
        *source = nil;
    }
    *socketFD = -1;
}

- (void)startRefreshTimer {
    if (self.refreshTimer) {
        return;
    }
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.socketQueue);
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kRefreshInterval * NSEC_PER_SEC)),
                              (uint64_t)(kRefreshInterval * NSEC_PER_SEC),
                              (uint64_t)(0.2 * NSEC_PER_SEC));
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{
        [weakSelf pruneStaleDevices];
        [weakSelf sendSearch];
    });
    dispatch_resume(timer);
    self.refreshTimer = timer;
}

- (void)sendSearch {
    if (self.searchSocket < 0) {
        [self openSockets];
    }
    if (self.searchSocket < 0) {
        return;
    }
    [self sendSearchForTarget:kDIALServiceType];
}

- (void)sendSearchForTarget:(NSString *)target {
    NSString *host = [NSString stringWithFormat:@"%@:%u", kSSDPAddress, kSSDPPort];
    NSString *userAgent = [NSString stringWithFormat:@"%@/%@ UPnP/1.1 Castly/1.0",
                           UIDevice.currentDevice.systemName,
                           UIDevice.currentDevice.systemVersion];
    CFHTTPMessageRef request = CFHTTPMessageCreateRequest(kCFAllocatorDefault,
                                                          CFSTR("M-SEARCH"),
                                                          (__bridge CFURLRef)[NSURL URLWithString:@"*"],
                                                          kCFHTTPVersion1_1);
    CFHTTPMessageSetHeaderFieldValue(request, CFSTR("HOST"), (__bridge CFStringRef)host);
    CFHTTPMessageSetHeaderFieldValue(request, CFSTR("MAN"), CFSTR("\"ssdp:discover\""));
    CFHTTPMessageSetHeaderFieldValue(request, CFSTR("MX"), CFSTR("3"));
    CFHTTPMessageSetHeaderFieldValue(request, CFSTR("ST"), (__bridge CFStringRef)target);
    CFHTTPMessageSetHeaderFieldValue(request, CFSTR("USER-AGENT"), (__bridge CFStringRef)userAgent);
    NSData *payload = CFBridgingRelease(CFHTTPMessageCopySerializedMessage(request));
    CFRelease(request);
    if (payload.length == 0) {
        return;
    }

    struct in_addr wifiAddress;
    struct in_addr wifiMask;
    memset(&wifiAddress, 0, sizeof(wifiAddress));
    memset(&wifiMask, 0, sizeof(wifiMask));
    if (![self lookupWiFiAddress:&wifiAddress mask:&wifiMask name:NULL] || wifiMask.s_addr == 0) {
        return;
    }
    struct sockaddr_in dest;
    memset(&dest, 0, sizeof(dest));
    dest.sin_family = AF_INET;
    dest.sin_port = htons(kSSDPPort);
    dest.sin_addr.s_addr = (wifiAddress.s_addr & wifiMask.s_addr) | ~wifiMask.s_addr;
    sendto(self.searchSocket, payload.bytes, payload.length, 0, (struct sockaddr *)&dest, sizeof(dest));
}

- (void)receiveFromSocket:(int)fd {
    if (fd < 0) {
        return;
    }
    // A socket error keeps the readable event firing. Leaving the error unread spins this queue at 100%.
    int var_socketError = 0;
    socklen_t var_errorLength = sizeof(var_socketError);
    getsockopt(fd, SOL_SOCKET, SO_ERROR, &var_socketError, &var_errorLength);
    if (!self.sweeping) {
        return;
    }
    NSInteger var_count = 0;
    while (var_count < 32) {
        char buffer[65535];
        struct sockaddr_in sender;
        socklen_t senderLen = sizeof(sender);
        ssize_t length = recvfrom(fd, buffer, sizeof(buffer), MSG_DONTWAIT, (struct sockaddr *)&sender, &senderLen);
        if (length <= 0) {
            break;
        }
        var_count += 1;
        char addrBuffer[INET_ADDRSTRLEN] = {0};
        inet_ntop(AF_INET, &sender.sin_addr, addrBuffer, sizeof(addrBuffer));
        NSString *senderAddress = [NSString stringWithUTF8String:addrBuffer] ?: @"";
        NSData *data = [NSData dataWithBytes:buffer length:(NSUInteger)length];
        [self handleSSDP:data fromAddress:senderAddress];
    }
}

- (void)handleSSDP:(NSData *)data fromAddress:(NSString *)senderAddress {
    NSString *method = nil;
    NSDictionary *headers = nil;
    if (![self parseSSDP:data method:&method statusCode:NULL headers:&headers]) {
        return;
    }
    NSString *nts = [self headerValue:headers name:@"NTS"];
    NSString *usn = [self headerValue:headers name:@"USN"];
    NSString *serviceType = [method isEqualToString:@"NOTIFY"] ? [self headerValue:headers name:@"NT"] : [self headerValue:headers name:@"ST"];
    if ([method isEqualToString:@"M-SEARCH"]) {
        return;
    }
    BOOL dial = [serviceType rangeOfString:@"dial" options:NSCaseInsensitiveSearch].location != NSNotFound;
    BOOL root = [serviceType caseInsensitiveCompare:@"upnp:rootdevice"] == NSOrderedSame;
    BOOL deviceUUID = [serviceType.lowercaseString hasPrefix:@"uuid:"];
    if (!dial && !root && !deviceUUID) {
        return;
    }
    NSString *uuid = [self uuidFromUSN:usn];
    if (uuid.length == 0) {
        uuid = senderAddress;
    }
    if ([nts isEqualToString:@"ssdp:byebye"]) {
        [self removeDeviceId:uuid];
        return;
    }
    [self touchDeviceId:uuid address:senderAddress];
    if ([method isEqualToString:@"M-SEARCH"]) {
        return;
    }
    NSString *location = [self headerValue:headers name:@"LOCATION"];
    if (location.length == 0) {
        return;
    }
    [self loadLocation:location fallbackId:uuid];
}

- (BOOL)parseSSDP:(NSData *)data method:(NSString **)methodOut statusCode:(NSInteger *)statusOut headers:(NSDictionary **)headersOut {
    if ([self parseSSDP:data asRequest:YES method:methodOut statusCode:statusOut headers:headersOut]) {
        return YES;
    }
    if ([self parseSSDP:data asRequest:NO method:methodOut statusCode:statusOut headers:headersOut]) {
        return YES;
    }
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (text.length == 0) {
        text = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    }
    if (text.length == 0) {
        return NO;
    }
    NSArray<NSString *> *lines = [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    if (lines.count == 0) {
        return NO;
    }
    NSString *start = [lines.firstObject stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSMutableDictionary *headers = [NSMutableDictionary dictionary];
    for (NSUInteger index = 1; index < lines.count; index++) {
        NSString *line = [lines[index] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (line.length == 0) {
            continue;
        }
        NSRange colon = [line rangeOfString:@":"];
        if (colon.location == NSNotFound) {
            continue;
        }
        NSString *name = [[line substringToIndex:colon.location] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        NSString *value = [[line substringFromIndex:colon.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (name.length > 0) {
            headers[name] = value;
        }
    }
    if (headers.count == 0) {
        return NO;
    }
    if (methodOut) {
        *methodOut = [[start componentsSeparatedByString:@" "] firstObject] ?: @"";
    }
    if (statusOut) {
        NSArray *parts = [start componentsSeparatedByString:@" "];
        *statusOut = parts.count > 1 ? [parts[1] integerValue] : 0;
    }
    if (headersOut) {
        *headersOut = headers;
    }
    return YES;
}

- (BOOL)parseSSDP:(NSData *)data asRequest:(BOOL)asRequest method:(NSString **)methodOut statusCode:(NSInteger *)statusOut headers:(NSDictionary **)headersOut {
    CFHTTPMessageRef message = CFHTTPMessageCreateEmpty(kCFAllocatorDefault, asRequest);
    CFHTTPMessageAppendBytes(message, data.bytes, data.length);
    BOOL complete = CFHTTPMessageIsHeaderComplete(message);
    if (!complete) {
        CFRelease(message);
        return NO;
    }
    if (methodOut) {
        *methodOut = CFBridgingRelease(CFHTTPMessageCopyRequestMethod(message));
    }
    if (statusOut) {
        *statusOut = CFHTTPMessageGetResponseStatusCode(message);
    }
    if (headersOut) {
        *headersOut = CFBridgingRelease(CFHTTPMessageCopyAllHeaderFields(message)) ?: @{};
    }
    CFRelease(message);
    return YES;
}

- (NSString *)headerValue:(NSDictionary *)headers name:(NSString *)name {
    for (NSString *key in headers) {
        if ([key caseInsensitiveCompare:name] == NSOrderedSame) {
            return [[NSString stringWithFormat:@"%@", headers[key]] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        }
    }
    return @"";
}

- (NSString *)uuidFromUSN:(NSString *)usn {
    if (usn.length == 0) {
        return @"";
    }
    NSString *value = usn.lowercaseString;
    if ([value hasPrefix:@"uuid:"]) {
        value = [value substringFromIndex:5];
    }
    NSRange split = [value rangeOfString:@"::"];
    if (split.location != NSNotFound) {
        value = [value substringToIndex:split.location];
    }
    return value;
}

- (void)loadLocation:(NSString *)location fallbackId:(NSString *)fallbackId {
    @synchronized (self.pendingLocations) {
        if ([self.pendingLocations containsObject:location]) {
            return;
        }
        [self.pendingLocations addObject:location];
    }
    NSURL *url = [NSURL URLWithString:location];
    if (!url) {
        @synchronized (self.pendingLocations) {
            [self.pendingLocations removeObject:location];
        }
        return;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.timeoutInterval = 5;
    request.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    __weak typeof(self) weakSelf = self;
    [[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        @synchronized (weakSelf.pendingLocations) {
            [weakSelf.pendingLocations removeObject:location];
        }
        if (error || data.length == 0 || !weakSelf.sweeping) {
            return;
        }
        NSString *applicationURL = [weakSelf applicationURLFromResponse:response];
        if (applicationURL.length == 0) {
            return;
        }
        LinkXMLParser *parserDelegate = [[LinkXMLParser alloc] init];
        NSXMLParser *parser = [[NSXMLParser alloc] initWithData:data];
        parser.delegate = parserDelegate;
        [parser parse];
        if (![weakSelf isFireTVWithName:parserDelegate.friendlyName
                              manufacturer:parserDelegate.manufacturer
                                 modelName:parserDelegate.modelName
                               modelNumber:parserDelegate.modelNumber]) {
            return;
        }
        LinkDevice *device = [[LinkDevice alloc] init];
        NSString *udn = [weakSelf uuidFromUSN:parserDelegate.udn];
        device.deviceId = udn.length > 0 ? udn : fallbackId;
        device.name = parserDelegate.friendlyName.length > 0 ? parserDelegate.friendlyName : @"Fire TV";
        device.modelName = parserDelegate.modelName ?: @"";
        device.manufacturer = parserDelegate.manufacturer ?: @"";
        device.applicationURL = applicationURL;
        device.ipAddress = url.host ?: @"";
        device.lastSeen = [NSDate date].timeIntervalSince1970;
        [weakSelf upsertDevice:device];
    }] resume];
}

- (NSString *)applicationURLFromResponse:(NSURLResponse *)response {
    if (![response isKindOfClass:[NSHTTPURLResponse class]]) {
        return @"";
    }
    NSDictionary *headers = [(NSHTTPURLResponse *)response allHeaderFields];
    NSString *value = nil;
    for (NSString *key in headers) {
        if ([key caseInsensitiveCompare:@"Application-URL"] == NSOrderedSame) {
            value = [NSString stringWithFormat:@"%@", headers[key]];
            break;
        }
    }
    value = [value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (value.length == 0) {
        return @"";
    }
    if (![value hasSuffix:@"/"]) {
        value = [value stringByAppendingString:@"/"];
    }
    return value;
}

- (BOOL)isFireTVWithName:(NSString *)name
               manufacturer:(NSString *)manufacturer
                  modelName:(NSString *)modelName
                modelNumber:(NSString *)modelNumber {
    NSString *metadata = [[NSString stringWithFormat:@"%@ %@ %@ %@",
                           name ?: @"", manufacturer ?: @"", modelName ?: @"", modelNumber ?: @""]
                          uppercaseString];
    if ([metadata containsString:@"AMAZON"] || [metadata containsString:@"FIRE TV"]) {
        return YES;
    }
    if ([[modelName uppercaseString] hasPrefix:@"AFT"] || [[modelNumber uppercaseString] hasPrefix:@"AFT"]) {
        return YES;
    }
    return NO;
}

- (LinkDevice *)deviceWithName:(NSString *)name excludingId:(NSString *)deviceId {
    NSString *target = [[name ?: @"" stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
    if (target.length == 0) {
        return nil;
    }
    for (LinkDevice *item in self.deviceMap.allValues) {
        if (deviceId.length > 0 && [item.deviceId isEqualToString:deviceId]) {
            continue;
        }
        NSString *current = [[item.name stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
        if ([current isEqualToString:target]) {
            return item;
        }
    }
    return nil;
}

- (NSString *)addressKeyForName:(NSString *)name {
    return [[name ?: @"" stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
}

- (void)rememberAddressForDevice:(LinkDevice *)device {
    if (device.applicationURL.length == 0) {
        return;
    }
    @synchronized (self.dialURLByKey) {
        if (device.deviceId.length > 0) {
            self.dialURLByKey[device.deviceId] = device.applicationURL;
        }
        NSString *nameKey = [self addressKeyForName:device.name];
        if (nameKey.length > 0) {
            self.dialURLByKey[nameKey] = device.applicationURL;
        }
    }
}

- (NSString *)rememberedAddressForDevice:(LinkDevice *)device {
    @synchronized (self.dialURLByKey) {
        if (device.deviceId.length > 0) {
            NSString *byId = self.dialURLByKey[device.deviceId];
            if (byId.length > 0) {
                return byId;
            }
        }
        NSString *nameKey = [self addressKeyForName:device.name];
        if (nameKey.length > 0) {
            return self.dialURLByKey[nameKey];
        }
    }
    return nil;
}

- (void)attachKnownAddressToDevice:(LinkDevice *)device {
    if (!device || device.applicationURL.length > 0) {
        [self rememberAddressForDevice:device];
        return;
    }
    NSString *url = nil;
    NSString *ip = nil;
    @synchronized (self.deviceMap) {
        LinkDevice *sameId = device.deviceId.length > 0 ? self.deviceMap[device.deviceId] : nil;
        if (sameId.applicationURL.length > 0) {
            url = sameId.applicationURL;
            ip = sameId.ipAddress;
        }
        if (url.length == 0) {
            LinkDevice *sameName = [self deviceWithName:device.name excludingId:device.deviceId];
            if (sameName.applicationURL.length > 0) {
                url = sameName.applicationURL;
                ip = sameName.ipAddress;
            }
        }
    }
    if (url.length == 0) {
        url = [self rememberedAddressForDevice:device];
    }
    if (url.length == 0) {
        return;
    }
    device.applicationURL = url;
    if (device.ipAddress.length == 0 && ip.length > 0) {
        device.ipAddress = ip;
    }
    [self rememberAddressForDevice:device];
}

- (LinkDevice *)deviceReadyForLaunch:(LinkDevice *)device {
    [self attachKnownAddressToDevice:device];
    return device;
}

- (void)upsertDevice:(LinkDevice *)device {
    if (device.deviceId.length == 0) {
        return;
    }
    @synchronized (self.deviceMap) {
        LinkDevice *existing = self.deviceMap[device.deviceId];
        if (!existing && device.ipAddress.length > 0) {
            for (LinkDevice *item in self.deviceMap.allValues) {
                if ([item.ipAddress isEqualToString:device.ipAddress]) {
                    existing = item;
                    break;
                }
            }
        }
        if (!existing) {
            LinkDevice *sameName = [self deviceWithName:device.name excludingId:device.deviceId];
            if (sameName.fromFling && device.applicationURL.length > 0) {
                sameName.applicationURL = device.applicationURL;
                sameName.ipAddress = device.ipAddress;
                if (device.modelName.length > 0) {
                    sameName.modelName = device.modelName;
                }
                sameName.lastSeen = device.lastSeen;
                existing = sameName;
            } else if (device.fromFling && sameName.applicationURL.length > 0) {
                device.applicationURL = sameName.applicationURL;
                device.ipAddress = sameName.ipAddress;
                if (sameName.modelName.length > 0) {
                    device.modelName = sameName.modelName;
                }
                [self.deviceMap removeObjectForKey:sameName.deviceId];
            }
        }
        if (existing) {
            existing.name = device.name.length > 0 ? device.name : existing.name;
            if (device.modelName.length > 0) {
                existing.modelName = device.modelName;
            }
            if (device.manufacturer.length > 0) {
                existing.manufacturer = device.manufacturer;
            }
            if (device.applicationURL.length > 0) {
                existing.applicationURL = device.applicationURL;
            }
            if (device.ipAddress.length > 0) {
                existing.ipAddress = device.ipAddress;
            }
            existing.fromFling = existing.fromFling || device.fromFling;
            existing.lastSeen = device.lastSeen;
        } else {
            self.deviceMap[device.deviceId] = device;
        }
        [self rememberAddressForDevice:existing ?: device];
        self.discoveredDevices = [self.deviceMap.allValues sortedArrayUsingComparator:^NSComparisonResult(LinkDevice *left, LinkDevice *right) {
            return [left.name caseInsensitiveCompare:right.name];
        }];
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([self.delegate respondsToSelector:@selector(linkManagerDidUpdateDevices:)]) {
            [self.delegate linkManagerDidUpdateDevices:self];
        }
    });
}

- (void)removeDeviceId:(NSString *)deviceId {
    @synchronized (self.deviceMap) {
        LinkDevice *existing = self.deviceMap[deviceId];
        if (!existing) {
            return;
        }
        [self rememberAddressForDevice:existing];
        [self.deviceMap removeObjectForKey:deviceId];
        self.discoveredDevices = self.deviceMap.allValues;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([self.delegate respondsToSelector:@selector(linkManagerDidUpdateDevices:)]) {
            [self.delegate linkManagerDidUpdateDevices:self];
        }
    });
}

- (void)touchDeviceId:(NSString *)deviceId address:(NSString *)address {
    @synchronized (self.deviceMap) {
        LinkDevice *existing = deviceId.length > 0 ? self.deviceMap[deviceId] : nil;
        if (!existing && address.length > 0) {
            for (LinkDevice *item in self.deviceMap.allValues) {
                if ([item.ipAddress isEqualToString:address]) {
                    existing = item;
                    break;
                }
            }
        }
        if (!existing) {
            return;
        }
        existing.lastSeen = [NSDate date].timeIntervalSince1970;
    }
}

- (void)pruneStaleDevices {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    NSMutableArray *removed = [NSMutableArray array];
    @synchronized (self.deviceMap) {
        for (NSString *key in self.deviceMap.allKeys) {
            LinkDevice *device = self.deviceMap[key];
            if (device.fromFling) {
                continue;
            }
            if (now - device.lastSeen > kStaleTimeout) {
                [removed addObject:key];
            }
        }
        if (removed.count == 0) {
            return;
        }
        [self.deviceMap removeObjectsForKeys:removed];
        self.discoveredDevices = self.deviceMap.allValues;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([self.delegate respondsToSelector:@selector(linkManagerDidUpdateDevices:)]) {
            [self.delegate linkManagerDidUpdateDevices:self];
        }
    });
}

#pragma mark - Launch

- (BOOL)hostReady:(LinkDevice *)device {
    return [self installServiceMatchingDevice:device] != nil;
}

// Query only. Do not launch, and do not start another install discovery. Wait briefly when the install service arrives after the device.
- (void)readPackage:(NSString *)appId
               host:(LinkDevice *)device
               done:(void (^)(BOOL, BOOL))done {
    appId = [appId stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (appId.length == 0 || !device) {
        if (done) {
            done(NO, NO);
        }
        return;
    }
    self.installQueryCount += 1;
    NSInteger var_epoch = self.installQueryEpoch;
    __weak typeof(self) weakSelf = self;
    __block BOOL var_closed = NO;
    void (^var_close)(BOOL, BOOL, BOOL) = ^(BOOL var_installed, BOOL var_known, BOOL var_notify) {
        if (var_closed) {
            return;
        }
        var_closed = YES;
        // The lost callback arrives after the query result, so allow removal a little later
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (weakSelf.installQueryCount > 0) {
                weakSelf.installQueryCount -= 1;
            }
        });
        if (var_notify && done) {
            done(var_installed, var_known);
        }
    };
    [self readPackage:appId host:device attempt:0 epoch:var_epoch completion:var_close];
}

- (void)readPackage:(NSString *)appId
                   host:(LinkDevice *)device
                    attempt:(NSInteger)attempt
                      epoch:(NSInteger)epoch
                 completion:(void (^)(BOOL, BOOL, BOOL))completion {
    if (epoch != self.installQueryEpoch) {
        if (completion) {
            completion(NO, NO, NO);
        }
        return;
    }
    id<RemoteInstallService> service = [self installServiceMatchingDevice:device];
    if (!service) {
        if (attempt >= 8) {
            if (completion) {
                completion(NO, NO, YES);
            }
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self readPackage:appId host:device attempt:attempt + 1 epoch:epoch completion:completion];
        });
        return;
    }
    [[service getInstalledPackageVersion:appId] continueWithBlock:^id(BFTask *task) {
        BOOL var_faulted = task.faulted || task.error != nil;
        NSString *var_version = [task.result isKindOfClass:[NSString class]] ? task.result : @"";
        dispatch_async(dispatch_get_main_queue(), ^{
            if (epoch != self.installQueryEpoch) {
                if (completion) {
                    completion(NO, NO, NO);
                }
                return;
            }
            if (var_faulted) {
                if (completion) {
                    completion(NO, NO, YES);
                }
                return;
            }
            if (var_version.length == 0 || [var_version isEqualToString:RIS_PACKAGE_NOT_INSTALLED]) {
                if (completion) {
                    completion(NO, YES, YES);
                }
                return;
            }
            if (completion) {
                completion(YES, YES, YES);
            }
        });
        return nil;
    }];
}

- (void)sendToHost:(LinkDevice *)device
           package:(NSString *)appId
             store:(NSString *)storeId
              link:(NSString *)deepLink
              done:(void (^)(LinkResult, NSString * _Nullable))done {
    self.launchToken += 1;
    NSInteger token = self.launchToken;
    appId = [appId stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    storeId = [storeId stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    device = [self deviceReadyForLaunch:device];
    if (appId.length == 0) {
        [self finishLaunch:LinkResultNotInstalled message:nil token:token completion:done];
        return;
    }
    [self findInstallServiceForDevice:device attempt:0 token:token completion:^(id<RemoteInstallService> service) {
        if (token != self.launchToken) {
            return;
        }
        if (!service) {
            [self finishLaunch:LinkResultNotInstalled message:nil token:token completion:done];
            return;
        }
        [self launchAfterPackageCheck:service device:device package:appId store:storeId link:deepLink token:token refresh:YES done:done];
    }];
}

// 查到已安装就发深链。电视端卸装再装后，旧安装服务会失败或仍报未安装，丢掉它再查一次
- (void)launchAfterPackageCheck:(id<RemoteInstallService>)service
                         device:(LinkDevice *)device
                        package:(NSString *)appId
                          store:(NSString *)storeId
                           link:(NSString *)deepLink
                          token:(NSInteger)token
                        refresh:(BOOL)refresh
                           done:(void (^)(LinkResult, NSString * _Nullable))done {
    [[service getInstalledPackageVersion:appId] continueWithBlock:^id(BFTask *task) {
        if (token != self.launchToken) {
            return nil;
        }
        BOOL var_faulted = task.faulted || task.error != nil;
        NSString *version = [task.result isKindOfClass:[NSString class]] ? task.result : @"";
        BOOL var_missing = version.length == 0 || [version isEqualToString:RIS_PACKAGE_NOT_INSTALLED];
        if (refresh && (var_faulted || var_missing)) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (token != self.launchToken) {
                    return;
                }
                [self dropInstallService:service];
                [self refreshInstallDiscovery];
                [self findInstallServiceForDevice:device attempt:0 token:token completion:^(id<RemoteInstallService> var_fresh) {
                    if (token != self.launchToken) {
                        return;
                    }
                    if (!var_fresh) {
                        [self finishLaunch:LinkResultNotInstalled message:nil token:token completion:done];
                        return;
                    }
                    [self launchAfterPackageCheck:var_fresh device:device package:appId store:storeId link:deepLink token:token refresh:NO done:done];
                }];
            });
            return nil;
        }
        if (var_faulted) {
            [self finishLaunch:LinkResultNotInstalled message:nil token:token completion:done];
            return nil;
        }
        if (var_missing) {
            [self openStoreForService:service storeId:storeId token:token completion:done];
            return nil;
        }
        [self launchInstalledDevice:device appId:appId deepLink:deepLink token:token attempt:0 completion:done];
        return nil;
    }];
}

// 丢掉已经失效的安装服务，避免下次还拿到同一个对象
- (void)dropInstallService:(id<RemoteInstallService>)service {
    if (!service) {
        return;
    }
    @synchronized (self.installServices) {
        NSArray<NSString *> *var_keys = self.installServices.allKeys;
        for (NSString *var_key in var_keys) {
            if (self.installServices[var_key] == service) {
                [self.installServices removeObjectForKey:var_key];
            }
        }
    }
}

// 关掉再恢复安装发现，让电视重新报一次当前服务
- (void)refreshInstallDiscovery {
    if (self.installController && self.installReady) {
        [self.installController close];
        [self.installController resume];
        return;
    }
    [self startInstallDiscovery];
}

- (void)findInstallServiceForDevice:(LinkDevice *)device
                            attempt:(NSInteger)attempt
                              token:(NSInteger)token
                         completion:(void (^)(id<RemoteInstallService>))completion {
    if (token != self.launchToken) {
        return;
    }
    id<RemoteInstallService> service = [self installServiceMatchingDevice:device];
    if (service) {
        completion(service);
        return;
    }
    if (attempt == 0) {
        // Start install discovery here if it was never started. If it was, resume.
        [self startInstallDiscovery];
    }
    if (attempt >= 20) {
        completion(nil);
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self findInstallServiceForDevice:device attempt:attempt + 1 token:token completion:completion];
    });
}

- (NSString *)normalizedIdentifier:(NSString *)value {
    NSString *normalized = [[value ?: @"" stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
    if ([normalized hasPrefix:@"uuid:"]) {
        normalized = [normalized substringFromIndex:5];
    }
    NSRange split = [normalized rangeOfString:@"::"];
    if (split.location != NSNotFound) {
        normalized = [normalized substringToIndex:split.location];
    }
    return normalized;
}

- (id<RemoteInstallService>)installServiceMatchingDevice:(LinkDevice *)device {
    NSString *deviceId = [self normalizedIdentifier:device.deviceId];
    NSString *targetName = [[device.name ?: @"" stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
    @synchronized (self.installServices) {
        if (deviceId.length > 0 && self.installServices[deviceId]) {
            return self.installServices[deviceId];
        }
        id<RemoteInstallService> match = nil;
        for (id<RemoteInstallService> service in self.installServices.allValues) {
            NSString *name = [[[service name] ?: @"" stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
            if (targetName.length == 0 || ![name isEqualToString:targetName]) {
                continue;
            }
            if (match && ![[self normalizedIdentifier:[match uniqueIdentifier]] isEqualToString:[self normalizedIdentifier:[service uniqueIdentifier]]]) {
                return nil;
            }
            match = service;
        }
        return match;
    }
}

- (void)openStoreForService:(id<RemoteInstallService>)service
                     storeId:(NSString *)storeId
                       token:(NSInteger)token
                  completion:(void (^)(LinkResult, NSString * _Nullable))completion {
    if (storeId.length == 0) {
        [self finishLaunch:LinkResultNotInstalled message:nil token:token completion:completion];
        return;
    }
    [[service installByASIN:storeId] continueWithBlock:^id(BFTask *task) {
        if (token != self.launchToken) {
            return nil;
        }
        if (task.faulted || task.error) {
            [self finishLaunch:LinkResultNotInstalled message:nil token:token completion:completion];
            return nil;
        }
        [self finishLaunch:LinkResultStoreOpened message:nil token:token completion:completion];
        return nil;
    }];
}

- (void)launchInstalledDevice:(LinkDevice *)device
                        appId:(NSString *)appId
                     deepLink:(NSString *)deepLink
                        token:(NSInteger)token
                      attempt:(NSInteger)attempt
                   completion:(void (^)(LinkResult, NSString * _Nullable))completion {
    if (token != self.launchToken) {
        return;
    }
    device = [self deviceReadyForLaunch:device];
    if (device.applicationURL.length == 0) {
        id<RemoteInstallService> service = [self installServiceMatchingDevice:device];
        NSString *ipv4 = [self routeIPv4FromObject:service];
        if (ipv4.length > 0) {
            device.applicationURL = [NSString stringWithFormat:@"http://%@:8009/apps/", ipv4];
            device.ipAddress = ipv4;
            [self rememberAddressForDevice:device];
        }
    }
    if (device.applicationURL.length == 0) {
        if (attempt < 10) {
            if (attempt == 0 && self.sweeping) {
                dispatch_async(self.socketQueue, ^{
                    [self sendSearch];
                });
            }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [self launchInstalledDevice:device appId:appId deepLink:deepLink token:token attempt:attempt + 1 completion:completion];
            });
            return;
        }
        [self finishLaunch:LinkResultFailed message:@"Cast address is not ready" token:token completion:completion];
        return;
    }
    NSURL *statusURL = [self appURLWithBase:device.applicationURL appId:appId];
    NSMutableURLRequest *statusRequest = [NSMutableURLRequest requestWithURL:statusURL];
    statusRequest.HTTPMethod = @"GET";
    statusRequest.timeoutInterval = 6;
    __weak typeof(self) weakSelf = self;
    [[[NSURLSession sharedSession] dataTaskWithRequest:statusRequest completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (token != weakSelf.launchToken) {
            return;
        }
        NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]] ? [(NSHTTPURLResponse *)response statusCode] : 0;
        if (status == 404) {
            [weakSelf finishLaunch:LinkResultNotInstalled message:nil token:token completion:completion];
            return;
        }
        if (error || status < 200 || status >= 300) {
            NSString *message = error.localizedDescription.length > 0 ? error.localizedDescription : @"Unable to check Fire TV app installation";
            [weakSelf finishLaunch:LinkResultFailed message:message token:token completion:completion];
            return;
        }
        [weakSelf postDeepLink:deepLink toURL:statusURL token:token completion:completion];
    }] resume];
}

- (void)postDeepLink:(NSString *)deepLink
                  toURL:(NSURL *)url
                  token:(NSInteger)token
             completion:(void (^)(LinkResult, NSString * _Nullable))completion {
    if (deepLink.length == 0) {
        [self finishLaunch:LinkResultFailed message:@"Invalid launch parameters" token:token completion:completion];
        return;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = @"POST";
    request.timeoutInterval = 8;
    [request setValue:@"text/plain; charset=utf-8" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = [deepLink dataUsingEncoding:NSUTF8StringEncoding];
    __weak typeof(self) weakSelf = self;
    [[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (token != weakSelf.launchToken) {
            return;
        }
        NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]] ? [(NSHTTPURLResponse *)response statusCode] : 0;
        if (error || status < 200 || status >= 300) {
            NSString *message = error.localizedDescription.length > 0 ? error.localizedDescription : @"Fire TV DIAL launch failed";
            [weakSelf finishLaunch:LinkResultFailed message:message token:token completion:completion];
            return;
        }
        [weakSelf finishLaunch:LinkResultSuccess message:nil token:token completion:completion];
    }] resume];
}

- (NSURL *)appURLWithBase:(NSString *)base appId:(NSString *)appId {
    NSString *encoded = [appId stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLPathAllowedCharacterSet]];
    NSString *absolute = [base stringByAppendingString:encoded ?: @""];
    return [NSURL URLWithString:absolute];
}

- (void)finishLaunch:(LinkResult)result
         message:(NSString *)message
           token:(NSInteger)token
      completion:(void (^)(LinkResult, NSString * _Nullable))completion {
    if (token != self.launchToken) {
        return;
    }
    // Leave install discovery running. Stop it when the page goes away so a retry can reuse the install service.
    if (!completion) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        if (token != self.launchToken) {
            return;
        }
        completion(result, message);
    });
}

@end

#endif
