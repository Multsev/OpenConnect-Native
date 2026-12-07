#import <Foundation/Foundation.h>
#import <SystemConfiguration/SystemConfiguration.h>
#import <openconnect.h>
#import <errno.h>
#import <fcntl.h>
#import <signal.h>
#import <stdarg.h>
#import <stdio.h>
#import <stdatomic.h>
#import <sys/stat.h>
#import <unistd.h>
#import <xpc/xpc.h>
#import <net/if.h>
#import <ifaddrs.h>
#import <netinet/in.h>
#import <sys/socket.h>
#import <arpa/inet.h>
#import "NetworkRouteMonitor.h"

typedef NS_ENUM(NSInteger, HelperMode) { HelperModeDiscover, HelperModeConnect };

@interface HelperSession : NSObject
@property struct openconnect_info *vpn;
@property HelperMode mode;
@property NSDictionary *request;
@property NSString *statusPath;
@property BOOL waitingForOTP;
@property (copy) NSString *pendingOTP;
@property BOOL passwordSubmitted;
@property BOOL otpSubmitted;
@property BOOL groupApplied;
@property BOOL authenticationRejected;
@property BOOL timedOut;
@property BOOL authenticationComplete;
@property (copy) NSString *gatewaySignal;
@property NSNumber *gatewayCode;
@property BOOL tunnelEstablished;
@property BOOL sessionFinished;
@property NSString *stage;
@property NSTimeInterval stageStartedAt;
@property NSMutableArray *stageEvents;
@property BOOL disconnectRequested;
@property NSTimeInterval deadline;
@property int commandFD;
@property NSDictionary *networkInfo;
@property NSDictionary *connectionDetails;
@property NSDictionary *trafficStats;
@property NSNumber *sessionExpiration;
@property NSNumber *idleTimeoutSeconds;
@property NSString *interfaceName;
@property BOOL systemConfigurationApplied;
@property dispatch_source_t statsTimer;
@property NSTimeInterval lastNetworkAudit;
@property NSTimeInterval lastNetworkRepair;
@property NSString *networkWarning;
- (void)auditNetworkConfiguration;
- (void)setConnectionStage:(NSString *)stage;
- (int)processForm:(struct oc_auth_form *)form;
- (void)writeState:(NSString *)state message:(NSString *)message groups:(NSArray *)groups;
- (BOOL)systemConfigurationIsReady;
- (BOOL)applyScopedSystemConfiguration;
- (void)removeScopedSystemConfiguration;
- (void)handleProgressMessage:(NSString *)message;
- (void)updateTrafficStats:(const struct oc_stats *)stats;
@end

static HelperSession *activeSession;
static dispatch_queue_t sessionQueue;
static atomic_bool sessionReserved = false;
static atomic_bool cancellationRequested = false;

static void ignoreBrokenPipe(void) {
    // libopenconnect and our command pipe must return EPIPE, not kill the daemon.
    signal(SIGPIPE, SIG_IGN);
}

static BOOL sendSessionCommand(HelperSession *session, char command) {
    if (!session) return NO;
    @synchronized (session) {
        if (session.sessionFinished || session.commandFD < 0) return NO;
        return write(session.commandFD, &command, 1) == 1;
    }
}

static NSString *stringValue(const char *value) {
    return value ? [NSString stringWithUTF8String:value] : @"";
}

// Select the active physical uplink in macOS service order. Resolve this for
// every socket so a reconnect follows Wi-Fi/Ethernet changes, including redirects.
static NSDictionary *physicalUplink(void) {
    NSDictionary *setup = CFBridgingRelease(SCDynamicStoreCopyValue(NULL, CFSTR("Setup:/Network/Global/IPv4")));
    for (NSString *service in setup[@"ServiceOrder"]) {
        NSString *key = [NSString stringWithFormat:@"State:/Network/Service/%@/IPv4", service];
        NSDictionary *state = CFBridgingRelease(SCDynamicStoreCopyValue(NULL, (__bridge CFStringRef)key));
        NSString *name = state[@"InterfaceName"];
        if (![name isKindOfClass:NSString.class] || ![name hasPrefix:@"en"] || ![state[@"Router"] length]) continue;
        unsigned int index = if_nametoindex(name.UTF8String);
        if (index) return state;
    }
    return nil;
}

static BOOL bindTransportSocket(int fd, unsigned int index) {
    if (!index) return YES; // No physical uplink: preserve the normal system route.
    struct sockaddr_storage address;
    socklen_t length = sizeof(address);
    if (getsockname(fd, (struct sockaddr *)&address, &length)) return NO;
    int level = address.ss_family == AF_INET ? IPPROTO_IP : IPPROTO_IPV6;
    int option = address.ss_family == AF_INET ? IP_BOUND_IF : IPV6_BOUND_IF;
    if (address.ss_family != AF_INET && address.ss_family != AF_INET6) return NO;
    if (setsockopt(fd, level, option, &index, sizeof(index))) return NO;
    // A competing Network Extension can select its virtual source address even
    // for a host route via Wi-Fi. Bind the matching uplink source as well.
    struct ifaddrs *interfaces = NULL;
    if (getifaddrs(&interfaces)) return NO;
    BOOL bound = NO;
    for (struct ifaddrs *item = interfaces; item; item = item->ifa_next) {
        if (!item->ifa_addr || item->ifa_addr->sa_family != address.ss_family ||
            if_nametoindex(item->ifa_name) != index) continue;
        if (bind(fd, item->ifa_addr, item->ifa_addr->sa_len) == 0) { bound = YES; break; }
    }
    freeifaddrs(interfaces);
    return bound;
}

static void protect_transport_socket(void *data, int fd) {
    // This affects only OpenConnect transport sockets, never another VPN's routes.
    NSString *name = physicalUplink()[@"InterfaceName"];
    if (!bindTransportSocket(fd, name ? if_nametoindex(name.UTF8String) : 0)) {
        HelperSession *session = (__bridge HelperSession *)data;
        session.gatewaySignal = @"interfaceBind";
        [session writeState:@"failed" message:@"Не удалось привязать соединение со шлюзом к внешнему интерфейсу" groups:@[]];
        shutdown(fd, SHUT_RDWR);
    }
}

static int process_auth_form(void *data, struct oc_auth_form *form) {
    return [(__bridge HelperSession *)data processForm:form];
}

static int validate_peer_certificate(void *data, const char *reason) {
    HelperSession *session = (__bridge HelperSession *)data;
    session.gatewaySignal = @"certificate";
    const char *hash = openconnect_get_peer_cert_hash(session.vpn);
    NSString *message = [NSString stringWithFormat:@"Server certificate validation failed (%s). Fingerprint: %s", reason ?: "unknown", hash ?: "unavailable"];
    [session writeState:@"failed" message:message groups:@[]];
    return -1;
}

static void progress_callback(void *data, int level, const char *format, ...) {
    HelperSession *session = (__bridge HelperSession *)data;
    // Match library templates before interpolation. Never retain protocol text.
    if (format && !session.authenticationComplete && level <= PRG_INFO) {
        NSString *pattern = [NSString stringWithUTF8String:format];
        if ([pattern hasPrefix:@"getaddrinfo failed for host"]) session.gatewaySignal = @"dns";
        else if ([pattern hasPrefix:@"Failed to connect to %s%s%s:"]) session.gatewaySignal = @"tcp";
        else if ([pattern hasPrefix:@"SSL connection failure"]) session.gatewaySignal = @"tls";
        else if ([pattern hasPrefix:@"Error reading HTTP response"] ||
                 [pattern hasPrefix:@"Failed to parse HTTP response"]) session.gatewaySignal = @"http";
    }
    va_list arguments;
    va_start(arguments, format);
    char *rendered = NULL;
    int length = format ? vasprintf(&rendered, format, arguments) : -1;
    va_end(arguments);
    if (length >= 0 && rendered) {
        NSString *message = [[NSString alloc] initWithBytesNoCopy:rendered length:(NSUInteger)length encoding:NSUTF8StringEncoding freeWhenDone:YES];
        [(__bridge HelperSession *)data handleProgressMessage:message ?: @""];
    } else {
        free(rendered);
    }
}

static void stats_callback(void *data, const struct oc_stats *stats) {
    [(__bridge HelperSession *)data updateTrafficStats:stats];
}

static BOOL sessionWriteFailed(NSDictionary *payload, NSString *path, NSNumber *peerUID) {
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:payload format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
    if (!data) return YES;
    unlink(path.fileSystemRepresentation);
    int fd = open(path.fileSystemRepresentation, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY, 0600);
    if (fd < 0) return YES;
    const uint8_t *bytes = data.bytes;
    NSUInteger offset = 0;
    while (offset < data.length) {
        ssize_t written = write(fd, bytes + offset, data.length - offset);
        if (written < 0 && errno == EINTR) continue;
        if (written <= 0) break;
        offset += written;
    }
    BOOL failed = offset != data.length || (peerUID && fchown(fd, peerUID.unsignedIntValue, (gid_t)-1) != 0);
    if (close(fd) != 0) failed = YES;
    if (failed) unlink(path.fileSystemRepresentation);
    return failed;
}

@implementation HelperSession

- (void)setConnectionStage:(NSString *)stage {
    @synchronized (self) {
        if ([self.stage isEqualToString:stage]) return;
        self.stage = stage;
        self.stageStartedAt = NSDate.date.timeIntervalSince1970;
        self.deadline = self.stageStartedAt + ([stage isEqualToString:@"waitingOTP"] ? 60 : 45);
        if (!self.stageEvents) self.stageEvents = [NSMutableArray array];
        [self.stageEvents addObject:@{ @"stage": stage, @"time": @(self.stageStartedAt) }];
        if (self.stageEvents.count > 20) [self.stageEvents removeObjectAtIndex:0];
    }
}

- (void)writeState:(NSString *)state message:(NSString *)message groups:(NSArray *)groups {
    @synchronized (self) {
    NSMutableDictionary *payload = [@{
        @"state": state, @"message": ([state isEqualToString:@"connected"] && self.networkWarning.length) ? self.networkWarning : message, @"groups": groups,
        @"networkInfo": self.networkInfo ?: @{},
        @"connectionDetails": self.connectionDetails ?: @{},
        @"trafficStats": self.trafficStats ?: @{},
        @"progress": @{
            @"stage": self.stage ?: @"preparing",
            @"stageStartedAt": @(self.stageStartedAt),
            @"events": [self.stageEvents copy] ?: @[]
        }
    } mutableCopy];
    if (self.gatewayCode && [state isEqualToString:@"failed"]) {
        NSMutableDictionary *progress = [payload[@"progress"] mutableCopy];
        progress[@"gatewayCode"] = self.gatewayCode;
        progress[@"gatewaySignal"] = self.gatewaySignal ?: @"unknown";
        payload[@"progress"] = progress;
    }
    if (self.sessionExpiration) payload[@"sessionExpiration"] = self.sessionExpiration;
    if (self.idleTimeoutSeconds) payload[@"idleTimeoutSeconds"] = self.idleTimeoutSeconds;
    NSString *temporary = [self.statusPath stringByAppendingString:@".new"];
    if (sessionWriteFailed(payload, temporary, self.request[@"peerUID"])) return;
    rename(temporary.fileSystemRepresentation, self.statusPath.fileSystemRepresentation);
    }
}

- (NSArray *)valuesFromSplitList:(const struct oc_split_include *)item {
    NSMutableArray *values = [NSMutableArray array];
    for (; item; item = item->next) {
        NSString *value = stringValue(item->route);
        if (value.length && ![values containsObject:value]) [values addObject:value];
    }
    return values;
}

- (NSDictionary *)networkInfoFromVPN {
    const struct oc_ip_info *info = NULL;
    const struct oc_vpn_option *cstpOptions = NULL;
    const struct oc_vpn_option *dtlsOptions = NULL;
    if (openconnect_get_ip_info(self.vpn, &info, &cstpOptions, &dtlsOptions) || !info) return @{};
    NSMutableArray *domains = [[self valuesFromSplitList:info->split_dns] mutableCopy];
    NSString *defaultDomain = stringValue(info->domain);
    if (defaultDomain.length && ![domains containsObject:defaultDomain]) [domains addObject:defaultDomain];
    NSMutableArray *dnsServers = [NSMutableArray array];
    NSMutableArray *nbnsServers = [NSMutableArray array];
    for (int index = 0; index < 3; index++) {
        NSString *server = stringValue(info->dns[index]);
        if (server.length && ![dnsServers containsObject:server]) [dnsServers addObject:server];
        NSString *nbns = stringValue(info->nbns[index]);
        if (nbns.length && ![nbnsServers containsObject:nbns]) [nbnsServers addObject:nbns];
    }
    NSMutableArray *vpnAddresses = [NSMutableArray array];
    NSString *ipv4 = stringValue(info->addr);
    NSString *ipv6 = stringValue(info->addr6);
    if (ipv4.length) [vpnAddresses addObject:ipv4];
    if (ipv6.length) [vpnAddresses addObject:ipv6];
    NSMutableArray *vpnNetmasks = [NSMutableArray array];
    NSString *netmask = stringValue(info->netmask);
    NSString *netmask6 = stringValue(info->netmask6);
    if (netmask.length) [vpnNetmasks addObject:netmask];
    if (netmask6.length) [vpnNetmasks addObject:netmask6];
    NSString *proxyPAC = stringValue(info->proxy_pac);
    NSString *gatewayAddress = stringValue(info->gateway_addr);
    if (!gatewayAddress.length) gatewayAddress = stringValue(openconnect_get_hostname(self.vpn));
    NSString *interfaceName = stringValue(openconnect_get_ifname(self.vpn));

    self.connectionDetails = [self connectionDetailsFromCSTPOptions:cstpOptions dtlsOptions:dtlsOptions];
    return @{
        @"available": @YES,
        @"includedRoutes": [self valuesFromSplitList:info->split_includes],
        @"excludedRoutes": [self valuesFromSplitList:info->split_excludes],
        @"domains": domains, @"dnsServers": dnsServers, @"nbnsServers": nbnsServers,
        @"vpnAddresses": vpnAddresses, @"vpnNetmasks": vpnNetmasks,
        @"proxyPAC": proxyPAC, @"mtu": @(info->mtu),
        @"gatewayAddress": gatewayAddress, @"interfaceName": interfaceName
    };
}

- (NSString *)optionValueNamed:(NSString *)wanted inList:(const struct oc_vpn_option *)options {
    NSString *suffix = wanted.lowercaseString;
    for (const struct oc_vpn_option *option = options; option; option = option->next) {
        NSString *name = stringValue(option->option).lowercaseString;
        if ([name isEqualToString:suffix] || [name hasSuffix:[@"-" stringByAppendingString:suffix]]) {
            NSString *value = stringValue(option->value);
            return value.length ? value : nil;
        }
    }
    return nil;
}

- (void)setPositiveIntegerOption:(NSString *)name
                            key:(NSString *)key
                           list:(const struct oc_vpn_option *)options
                         result:(NSMutableDictionary *)result {
    NSString *value = [self optionValueNamed:name inList:options];
    NSInteger number = value.integerValue;
    if (number > 0) result[key] = @(number);
}

- (NSDictionary *)connectionDetailsFromCSTPOptions:(const struct oc_vpn_option *)cstpOptions
                                       dtlsOptions:(const struct oc_vpn_option *)dtlsOptions {
    NSMutableDictionary *result = [@{ @"available": @YES } mutableCopy];
    NSString *gatewayHost = stringValue(openconnect_get_dnsname(self.vpn));
    NSString *gatewayAddress = stringValue(openconnect_get_hostname(self.vpn));
    NSString *fingerprint = stringValue(openconnect_get_peer_cert_hash(self.vpn));
    if (gatewayHost.length) result[@"gatewayHost"] = gatewayHost;
    if (gatewayAddress.length) result[@"gatewayAddress"] = gatewayAddress;
    int port = openconnect_get_port(self.vpn);
    if (port > 0) result[@"gatewayPort"] = @(port);
    if (fingerprint.length) result[@"certificateFingerprint"] = fingerprint;

    [self setPositiveIntegerOption:@"Keepalive" key:@"keepaliveSeconds" list:cstpOptions result:result];
    [self setPositiveIntegerOption:@"DPD" key:@"dpdSeconds" list:cstpOptions result:result];
    [self setPositiveIntegerOption:@"Rekey-Time" key:@"rekeySeconds" list:cstpOptions result:result];
    NSString *rekeyMethod = [self optionValueNamed:@"Rekey-Method" inList:cstpOptions];
    if (rekeyMethod.length) result[@"rekeyMethod"] = rekeyMethod;

    // Some gateways only provide DPD/keepalive values in the DTLS option set.
    if (!result[@"keepaliveSeconds"]) [self setPositiveIntegerOption:@"Keepalive" key:@"keepaliveSeconds" list:dtlsOptions result:result];
    if (!result[@"dpdSeconds"]) [self setPositiveIntegerOption:@"DPD" key:@"dpdSeconds" list:dtlsOptions result:result];
    self.connectionDetails = result;
    [self refreshDynamicConnectionDetails];
    return self.connectionDetails;
}

- (void)refreshDynamicConnectionDetails {
    NSMutableDictionary *result = [self.connectionDetails mutableCopy] ?: [@{ @"available": @YES } mutableCopy];
    NSString *cstpCipher = stringValue(openconnect_get_cstp_cipher(self.vpn));
    NSString *dtlsCipher = stringValue(openconnect_get_dtls_cipher(self.vpn));
    NSString *cstpCompression = stringValue(openconnect_get_cstp_compression(self.vpn));
    NSString *dtlsCompression = stringValue(openconnect_get_dtls_compression(self.vpn));
    if (cstpCipher.length) result[@"cstpCipher"] = cstpCipher;
    if (dtlsCipher.length) result[@"dtlsCipher"] = dtlsCipher;
    if (cstpCompression.length) result[@"cstpCompression"] = cstpCompression;
    if (dtlsCompression.length) result[@"dtlsCompression"] = dtlsCompression;
    result[@"transport"] = dtlsCipher.length ? @"DTLS" : @"TLS";
    self.connectionDetails = result;
}

- (void)handleProgressMessage:(NSString *)message {
    if (!self.tunnelEstablished || !self.networkInfo) return;
    NSString *lowercase = message.lowercaseString;
    NSString *notice = nil;
    if ([lowercase containsString:@"reconnected"] || [lowercase containsString:@"reconnect successful"]) {
        notice = @"";
    } else if ([lowercase containsString:@"reconnect"] && ([lowercase containsString:@"fail"] || [lowercase containsString:@"unable"])) {
        notice = @"Не удалось восстановить соединение";
    } else if ([lowercase containsString:@"reconnect"]) {
        notice = @"Восстановление соединения…";
    } else if ([lowercase containsString:@"dtls"] && ([lowercase containsString:@"fail"] || [lowercase containsString:@"unable"])) {
        notice = @"UDP недоступен — используется TLS";
    } else if ([lowercase containsString:@"dtls connected"] || [lowercase containsString:@"dtls established"]) {
        notice = @"";
    } else {
        return;
    }
    [self refreshDynamicConnectionDetails];
    NSMutableDictionary *details = [self.connectionDetails mutableCopy];
    if (notice.length) details[@"notice"] = notice;
    else [details removeObjectForKey:@"notice"];
    self.connectionDetails = details;
    [self writeState:@"connected" message:@"VPN connected" groups:@[]];
}

- (void)updateTrafficStats:(const struct oc_stats *)stats {
    if (!stats || !self.tunnelEstablished || !self.networkInfo) return;
    self.trafficStats = @{
        @"receivedBytes": @(stats->rx_bytes), @"transmittedBytes": @(stats->tx_bytes),
        @"receivedPackets": @(stats->rx_pkts), @"transmittedPackets": @(stats->tx_pkts)
    };
    [self refreshDynamicConnectionDetails];
    [self writeState:@"connected" message:@"VPN connected" groups:@[]];
}

- (BOOL)systemConfigurationIsReady {
    NSString *interfaceName = stringValue(openconnect_get_ifname(self.vpn));
    if (!interfaceName.length) return NO;

    NSString *dnsKey = [NSString stringWithFormat:@"State:/Network/Service/%@/DNS", interfaceName];
    NSString *ipv4Key = [NSString stringWithFormat:@"State:/Network/Service/%@/IPv4", interfaceName];
    NSDictionary *dnsState = CFBridgingRelease(SCDynamicStoreCopyValue(NULL, (__bridge CFStringRef)dnsKey));
    NSDictionary *ipv4State = CFBridgingRelease(SCDynamicStoreCopyValue(NULL, (__bridge CFStringRef)ipv4Key));
    NSArray *activeDNS = [dnsState[@"ServerAddresses"] isKindOfClass:NSArray.class] ? dnsState[@"ServerAddresses"] : @[];
    NSArray *activeAddresses = [ipv4State[@"Addresses"] isKindOfClass:NSArray.class] ? ipv4State[@"Addresses"] : @[];
    NSArray *activeDomains = [dnsState[@"SupplementalMatchDomains"] isKindOfClass:NSArray.class] ? dnsState[@"SupplementalMatchDomains"] : @[];
    NSArray *expectedDNS = self.networkInfo[@"dnsServers"] ?: @[];
    NSArray *expectedAddresses = self.networkInfo[@"vpnAddresses"] ?: @[];
    NSArray *expectedDomains = self.networkInfo[@"domains"] ?: @[];

    for (NSString *server in expectedDNS) if (![activeDNS containsObject:server]) return NO;
    for (NSString *address in expectedAddresses) if (![activeAddresses containsObject:address]) return NO;
    for (NSString *domain in expectedDomains) if (![activeDomains containsObject:domain]) return NO;
    return expectedDNS.count == 0 || activeDNS.count > 0;
}

- (BOOL)applyScopedSystemConfiguration {
    self.interfaceName = stringValue(openconnect_get_ifname(self.vpn));
    if (!self.interfaceName.length) return NO;

    NSArray *dnsServers = self.networkInfo[@"dnsServers"] ?: @[];
    NSArray *domains = self.networkInfo[@"domains"] ?: @[];
    NSArray *vpnAddresses = self.networkInfo[@"vpnAddresses"] ?: @[];
    NSArray *includedRoutes = self.networkInfo[@"includedRoutes"] ?: @[];
    NSString *ipv4Address = nil;
    for (NSString *address in vpnAddresses) {
        if (![address containsString:@":"]) { ipv4Address = address; break; }
    }
    if (!ipv4Address.length) return NO;

    SCDynamicStoreRef store = SCDynamicStoreCreate(NULL, CFSTR("OpenConnect Native"), NULL, NULL);
    if (!store) return NO;
    NSString *dnsKey = [NSString stringWithFormat:@"State:/Network/Service/%@/DNS", self.interfaceName];
    NSString *ipv4Key = [NSString stringWithFormat:@"State:/Network/Service/%@/IPv4", self.interfaceName];

    NSMutableDictionary *dnsState = [NSMutableDictionary dictionary];
    if (dnsServers.count) dnsState[@"ServerAddresses"] = dnsServers;
    if (domains.count) {
        dnsState[@"DomainName"] = domains.firstObject;
        dnsState[@"SearchDomains"] = domains;
        dnsState[@"SupplementalMatchDomains"] = domains;
    }

    NSMutableDictionary *ipv4State = [@{
        @"Addresses": @[ipv4Address],
        @"SubnetMasks": @[@"255.255.255.255"],
        @"InterfaceName": self.interfaceName
    } mutableCopy];
    if (includedRoutes.count == 0) {
        ipv4State[@"Router"] = ipv4Address;
        ipv4State[@"OverridePrimary"] = @YES;
    } else if (domains.count == 0 && dnsServers.count) {
        // A split route without match domains still needs the VPN resolver to
        // become primary; otherwise there is no safe domain-based selection.
        ipv4State[@"OverridePrimary"] = @YES;
    }

    BOOL dnsApplied = dnsServers.count == 0 || SCDynamicStoreSetValue(
        store, (__bridge CFStringRef)dnsKey, (__bridge CFDictionaryRef)dnsState
    );
    BOOL ipv4Applied = SCDynamicStoreSetValue(
        store, (__bridge CFStringRef)ipv4Key, (__bridge CFDictionaryRef)ipv4State
    );
    CFRelease(store);
    self.systemConfigurationApplied = dnsApplied && ipv4Applied;
    return self.systemConfigurationApplied;
}

- (void)auditNetworkConfiguration {
    // Serialize with teardown; never touch a retired or reused interface.
    @synchronized (self) {
        if (!self.tunnelEstablished || self.sessionFinished || self.disconnectRequested ||
            !self.interfaceName.length || !if_nametoindex(self.interfaceName.UTF8String)) return;
        NSTimeInterval now = NSDate.date.timeIntervalSince1970;
        if (now - self.lastNetworkAudit < 15) return;
        self.lastNetworkAudit = now;
        BOOL canRepair = now - self.lastNetworkRepair >= 60;
        BOOL ready = [self systemConfigurationIsReady];
        if (!ready && canRepair) {
            self.lastNetworkRepair = now;
            ready = [self applyScopedSystemConfiguration] && [self systemConfigurationIsReady];
        }
        BOOL conflict = NO;
        NSDate *auditDeadline = [NSDate dateWithTimeIntervalSinceNow:3];
        for (NSString *route in self.networkInfo[@"includedRoutes"] ?: @[]) {
            if (auditDeadline.timeIntervalSinceNow <= 0) break;
            if (!validCorporateIPv4Route(route)) continue;
            // Exclusions need longest-prefix reconciliation; never override them.
            if ([self.networkInfo[@"excludedRoutes"] count]) continue;
            NSString *address = [route componentsSeparatedByString:@"/"].firstObject;
            if ([routeInterface(address) isEqualToString:self.interfaceName]) continue;
            // ADD can restore a missing route, but never replaces another VPN's entry.
            if (canRepair) {
                self.lastNetworkRepair = now;
                runRouteCommand(@[@"-n", @"add", @"-net", route, @"-interface", self.interfaceName]);
            }
            if (![routeInterface(address) isEqualToString:self.interfaceName]) conflict = YES;
        }
        self.networkWarning = !ready ? @"Корпоративная DNS-конфигурация VPN изменена и не восстановлена"
            : conflict ? @"Конфликт маршрутов: корпоративный трафик направлен вне VPN. Проверьте исключения другого VPN." : nil;
    }
}

- (void)removeScopedSystemConfiguration {
    if (!self.interfaceName.length) return;
    SCDynamicStoreRef store = SCDynamicStoreCreate(NULL, CFSTR("OpenConnect Native"), NULL, NULL);
    if (!store) return;
    NSString *dnsKey = [NSString stringWithFormat:@"State:/Network/Service/%@/DNS", self.interfaceName];
    NSString *ipv4Key = [NSString stringWithFormat:@"State:/Network/Service/%@/IPv4", self.interfaceName];
    SCDynamicStoreRemoveValue(store, (__bridge CFStringRef)dnsKey);
    SCDynamicStoreRemoveValue(store, (__bridge CFStringRef)ipv4Key);
    CFRelease(store);
    self.systemConfigurationApplied = NO;
}

- (NSArray *)groupsFromForm:(struct oc_auth_form *)form {
    NSMutableArray *groups = [NSMutableArray array];
    struct oc_form_opt_select *select = form->authgroup_opt;
    if (!select) return groups;
    for (int index = 0; index < select->nr_choices; index++) {
        struct oc_choice *choice = select->choices[index];
        if (!choice) continue;
        NSString *name = stringValue(choice->name);
        NSString *label = stringValue(choice->label);
        if (name.length) [groups addObject:@{ @"id": name, @"label": label.length ? label : name }];
    }
    return groups;
}

- (BOOL)isOTPOption:(struct oc_form_opt *)option form:(struct oc_auth_form *)form {
    NSString *formID = stringValue(form->auth_id).lowercaseString;
    NSString *name = stringValue(option->name).lowercaseString;
    NSString *label = stringValue(option->label).lowercaseString;
    if ([formID isEqualToString:@"challenge"] && [name isEqualToString:@"answer"]) return YES;
    NSString *hint = [NSString stringWithFormat:@"%@ %@", name, label];
    for (NSString *word in @[@"otp", @"token", @"passcode", @"code", @"answer", @"secondary"]) {
        if ([hint containsString:word]) return YES;
    }
    return option->type == OC_FORM_OPT_TOKEN || (self.passwordSubmitted && option->type == OC_FORM_OPT_PASSWORD);
}

- (BOOL)isUsernameOption:(struct oc_form_opt *)option form:(struct oc_auth_form *)form {
    NSString *formID = stringValue(form->auth_id).lowercaseString;
    NSString *name = stringValue(option->name).lowercaseString;
    if ([formID isEqualToString:@"main"] && [name isEqualToString:@"username"]) return YES;
    if (option->type != OC_FORM_OPT_TEXT) return NO;
    NSString *hint = [NSString stringWithFormat:@"%@ %@", name, stringValue(option->label).lowercaseString];
    for (NSString *word in @[@"user", @"login", @"логин", @"пользователь"]) {
        if ([hint containsString:word]) return YES;
    }
    return NO;
}

- (BOOL)isPasswordOption:(struct oc_form_opt *)option form:(struct oc_auth_form *)form {
    NSString *formID = stringValue(form->auth_id).lowercaseString;
    NSString *name = stringValue(option->name).lowercaseString;
    if ([formID isEqualToString:@"main"] && [name isEqualToString:@"password"]) return YES;
    return option->type == OC_FORM_OPT_PASSWORD && !self.passwordSubmitted;
}

- (BOOL)acceptOTP:(NSString *)value attempt:(NSString *)attempt uid:(uid_t)uid {
    @synchronized (self) {
        if (![value isKindOfClass:NSString.class] || !value.length || value.length > 256 ||
            ![self.request[@"attemptID"] isEqual:attempt] || ![self.request[@"peerUID"] isEqual:@(uid)] ||
            !self.waitingForOTP || self.pendingOTP || self.otpSubmitted || self.disconnectRequested ||
            atomic_load(&cancellationRequested) || NSDate.date.timeIntervalSince1970 >= self.deadline) return NO;
        self.pendingOTP = value;
        return YES;
    }
}

- (NSString *)waitForOTP {
    @synchronized (self) {
        if (self.otpSubmitted) return nil;
        self.waitingForOTP = YES;
    }
    [self setConnectionStage:@"waitingOTP"];
    [self writeState:@"otpRequired" message:@"Enter the one-time code" groups:@[]];
    while (!self.disconnectRequested && !atomic_load(&cancellationRequested)) {
        @synchronized (self) {
            if (NSDate.date.timeIntervalSince1970 >= self.deadline) { self.timedOut = YES; break; }
            if (self.pendingOTP) {
                NSString *value = self.pendingOTP;
                self.pendingOTP = nil;
                self.waitingForOTP = NO;
                self.otpSubmitted = YES;
                self.deadline = NSDate.date.timeIntervalSince1970 + 45;
                return value;
            }
        }
        usleep(50000);
    }
    @synchronized (self) {
        self.waitingForOTP = NO;
        self.pendingOTP = nil;
    }
    return nil;
}

- (int)processForm:(struct oc_auth_form *)form {
    if (self.disconnectRequested || atomic_load(&cancellationRequested)) return OC_FORM_RESULT_CANCELLED;
    NSArray *groups = [self groupsFromForm:form];
    if (self.mode == HelperModeDiscover) {
        [self writeState:@"groupsAvailable" message:groups.count ? @"Choose a VPN group" : @"No group selection is required" groups:groups];
        return OC_FORM_RESULT_CANCELLED;
    }
    if (form->error && (self.passwordSubmitted || self.otpSubmitted)) {
        self.authenticationRejected = YES;
        return OC_FORM_RESULT_ERR;
    }
    NSString *configuredGroup = self.request[@"group"] ?: @"";
    if (form->authgroup_opt && configuredGroup.length) {
        struct oc_choice *match = NULL;
        for (int index = 0; index < form->authgroup_opt->nr_choices; index++) {
            struct oc_choice *choice = form->authgroup_opt->choices[index];
            if ([stringValue(choice->name) caseInsensitiveCompare:configuredGroup] == NSOrderedSame ||
                [stringValue(choice->label) caseInsensitiveCompare:configuredGroup] == NSOrderedSame) {
                match = choice; break;
            }
        }
        if (!match) {
            [self writeState:@"failed" message:@"The saved VPN group is no longer offered by the gateway" groups:groups];
            return OC_FORM_RESULT_ERR;
        }
        openconnect_set_option_value(&form->authgroup_opt->form, match->name);
        if (!self.groupApplied) {
            self.groupApplied = YES;
            struct oc_choice *current = form->authgroup_selection >= 0 && form->authgroup_selection < form->authgroup_opt->nr_choices ? form->authgroup_opt->choices[form->authgroup_selection] : NULL;
            if (!current || strcmp(current->name, match->name)) return OC_FORM_RESULT_NEWGROUP;
        }
    }
    for (struct oc_form_opt *option = form->opts; option; option = option->next) {
        BOOL otpOption = [self isOTPOption:option form:form];
        if (!otpOption && ((option->flags & OC_FORM_OPT_IGNORE) || option->type == OC_FORM_OPT_HIDDEN)) continue;
        NSString *value = nil;
        if ([self isUsernameOption:option form:form]) {
            value = self.request[@"username"];
        } else if (otpOption) {
            value = [self waitForOTP];
            if (!value) { self.authenticationRejected = self.otpSubmitted; return OC_FORM_RESULT_ERR; }
        } else if ([self isPasswordOption:option form:form]) {
            if (self.passwordSubmitted) { self.authenticationRejected = YES; return OC_FORM_RESULT_ERR; }
            value = self.request[@"password"];
            self.passwordSubmitted = YES;
            self.deadline = NSDate.date.timeIntervalSince1970 + 45;
        } else if (option->type == OC_FORM_OPT_SELECT && !option->_value) {
            struct oc_form_opt_select *select = (struct oc_form_opt_select *)option;
            if (select->nr_choices) openconnect_set_option_value(option, select->choices[0]->name);
            continue;
        }
        if (value.length) openconnect_set_option_value(option, value.UTF8String);
        else if (option->type != OC_FORM_OPT_SELECT) {
            [self writeState:@"failed" message:@"The gateway requested an unsupported authentication field" groups:@[]];
            return OC_FORM_RESULT_ERR;
        }
    }
    [self setConnectionStage:self.otpSubmitted ? @"checkingOTP" : @"credentials"];
    [self writeState:@"authenticating" message:self.otpSubmitted ? @"Checking the one-time code" : @"Checking credentials" groups:@[]];
    return OC_FORM_RESULT_OK;
}
@end

static void stop_signal(int signalNumber) {
    (void)signalNumber;
    atomic_store(&cancellationRequested, true);

}

static NSString *installedRuntimeRoot(void) {
    NSString *executable = NSProcessInfo.processInfo.arguments.firstObject.stringByStandardizingPath;
    return [[executable stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
}

static NSString *installedContainerRoot(void) {
    NSString *root = installedRuntimeRoot();
    for (int index = 0; index < 3; index++) root = root.stringByDeletingLastPathComponent;
    return root;
}

static void scheduleTimeout(HelperSession *session) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        while (!session.sessionFinished) {
            if (atomic_load(&cancellationRequested)) {
                session.disconnectRequested = YES;
                sendSessionCommand(session, OC_CMD_CANCEL);
                return;
            }
            if (!session.tunnelEstablished && NSDate.date.timeIntervalSince1970 >= session.deadline) {
                session.timedOut = YES;
                [session writeState:@"failed" message:@"Истекло время ожидания на текущем этапе подключения" groups:@[]];
                sendSessionCommand(session, OC_CMD_CANCEL);
                return;
            }
            usleep(200000);
        }
    });
}

static void startStatsTimer(HelperSession *session) {
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    session.statsTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    dispatch_source_set_timer(
        session.statsTimer,
        dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
        NSEC_PER_SEC,
        NSEC_PER_MSEC * 100
    );
    __weak HelperSession *weakSession = session;
    dispatch_source_set_event_handler(session.statsTimer, ^{
        HelperSession *strongSession = weakSession;
        [strongSession auditNetworkConfiguration];
        sendSessionCommand(strongSession, OC_CMD_STATS);
    });
    dispatch_resume(session.statsTimer);
}

static BOOL removePreviousGatewayRoute(void) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:[installedRuntimeRoot() stringByAppendingPathComponent:@"vpnc-script"]];
    task.arguments = @[@"gateway-remove"];
    if (![task launchAndReturnError:nil]) return NO;
    [task waitUntilExit];
    return task.terminationStatus == 0;
}

static int runRequest(NSDictionary *originalRequest) {
    NSMutableDictionary *request = [originalRequest mutableCopy];
    if (!request[@"vpncScript"]) request[@"vpncScript"] = [installedRuntimeRoot() stringByAppendingPathComponent:@"vpnc-script"];
    HelperSession *session = [HelperSession new];
    session.request = request;
    @synchronized (HelperSession.class) { activeSession = session; }
    session.statusPath = request[@"statusPath"];
    session.mode = [request[@"mode"] isEqualToString:@"discover"] ? HelperModeDiscover : HelperModeConnect;
    session.commandFD = -1;
    session.deadline = NSDate.date.timeIntervalSince1970 + 45;
    [[NSString stringWithFormat:@"%d\n", getpid()] writeToFile:request[@"pidPath"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    [session setConnectionStage:@"contacting"];
    [session writeState:@"authenticating" message:session.mode == HelperModeDiscover ? @"Loading VPN groups" : @"Contacting VPN gateway" groups:@[]];

    int result = 0;
    if (atomic_load(&cancellationRequested)) goto finished;
    if (request[@"peerUID"] && session.mode == HelperModeConnect && !removePreviousGatewayRoute()) {
        [session writeState:@"failed" message:@"Не удалось очистить маршрут предыдущего VPN-сеанса" groups:@[]];
        result = 81; goto finished;
    }
    if (openconnect_init_ssl()) { [session writeState:@"failed" message:@"Не удалось инициализировать TLS" groups:@[]]; result = 70; goto finished; }
    session.vpn = openconnect_vpninfo_new("AnyConnect", validate_peer_certificate, NULL, process_auth_form, progress_callback, (__bridge void *)session);
    if (!session.vpn) { [session writeState:@"failed" message:@"Не удалось создать VPN-контекст" groups:@[]]; result = 71; goto finished; }
    openconnect_set_stats_handler(session.vpn, stats_callback);
    openconnect_set_protect_socket_handler(session.vpn, protect_transport_socket);
    session.commandFD = openconnect_setup_cmd_pipe(session.vpn);
    if (session.commandFD < 0) { [session writeState:@"failed" message:@"Не удалось создать канал управления VPN" groups:@[]]; result = 79; goto finished; }
    scheduleTimeout(session);
    openconnect_set_protocol(session.vpn, "anyconnect");
    openconnect_set_xmlpost(session.vpn, 1);
    openconnect_set_pfs(session.vpn, 0);
    openconnect_set_reported_os(session.vpn, "mac-intel");
    if (openconnect_parse_url(session.vpn, [request[@"gateway"] UTF8String])) { [session writeState:@"failed" message:@"Недопустимый адрес VPN-шлюза" groups:@[]]; result = 72; goto finished; }
    int auth = openconnect_obtain_cookie(session.vpn);
    session.authenticationComplete = auth == 0;
    if (session.disconnectRequested || session.timedOut || atomic_load(&cancellationRequested)) goto finished;
    if (session.mode == HelperModeDiscover) goto finished;
    if (auth) {
        session.gatewayCode = @(auth);
        // A transport failure after sending OTP is not proof of rejected credentials.
        // Only an explicit rejected authentication form sets authenticationRejected.
        NSString *message = session.timedOut ? @"Authentication timed out" : (session.authenticationRejected ? @"The gateway rejected the credentials or one-time code; automatic retry is disabled" : [NSString stringWithFormat:@"Авторизация не завершена: ошибка обмена со шлюзом (код OpenConnect: %d)", auth]);
        [session writeState:session.authenticationRejected ? @"authenticationFailed" : @"failed" message:message groups:@[]];
        result = 73; goto finished;
    }
    [session setConnectionStage:@"tlsTunnel"];
    [session writeState:@"connecting" message:@"Создание TLS-туннеля" groups:@[]];
    int cstpResult = openconnect_make_cstp_connection(session.vpn);
    if (cstpResult) {
        [session writeState:@"failed" message:[NSString stringWithFormat:@"Не удалось создать TLS-туннель (код OpenConnect: %d)", cstpResult] groups:@[]];
        result = 74; goto finished;
    }
    time_t authExpiration = openconnect_get_auth_expiration(session.vpn);
    int idleTimeout = openconnect_get_idle_timeout(session.vpn);
    if (authExpiration > 0) session.sessionExpiration = @((long long)authExpiration);
    if (idleTimeout > 0) session.idleTimeoutSeconds = @(idleTimeout);
    session.networkInfo = [session networkInfoFromVPN];
    [session setConnectionStage:@"interface"];
    [session writeState:@"connecting" message:@"Создание интерфейса и маршрутов macOS" groups:@[]];
    if (openconnect_setup_tun_device(session.vpn, [request[@"vpncScript"] UTF8String], NULL)) {
        [session writeState:@"failed" message:@"Could not create the macOS VPN interface" groups:@[]];
        result = 75; goto finished;
    }
    [session setConnectionStage:@"dns"];
    [session writeState:@"connecting" message:@"Настройка корпоративного DNS" groups:@[]];
    if (![session applyScopedSystemConfiguration]) {
        [session writeState:@"failed" message:@"macOS не применила изолированную DNS-конфигурацию VPN" groups:@[]];
        result = 76; goto finished;
    }
    [session setConnectionStage:@"networkCheck"];
    [session writeState:@"connecting" message:@"Проверка адреса и DNS macOS" groups:@[]];
    BOOL configurationReady = NO;
    for (int check = 0; check < 20 && !configurationReady; check++) {
        configurationReady = [session systemConfigurationIsReady];
        if (!configurationReady) usleep(100000);
    }
    if (!configurationReady) {
        [session writeState:@"failed" message:@"macOS не применила VPN-адрес или корпоративные DNS" groups:@[]];
        result = 77; goto finished;
    }
    [session setConnectionStage:@"dtls"];
    [session writeState:@"connecting" message:@"Настройка UDP-транспорта DTLS" groups:@[]];
    openconnect_setup_dtls(session.vpn, 60);
    if (session.timedOut || session.disconnectRequested || atomic_load(&cancellationRequested)) goto finished;
    session.tunnelEstablished = YES;
    [session setConnectionStage:@"connected"];
    [session writeState:@"connected" message:@"VPN connected" groups:@[]];
    startStatsTimer(session);
    int mainloopResult = openconnect_mainloop(session.vpn, 300, RECONNECT_INTERVAL_MIN);
    if (session.disconnectRequested) {
        [session writeState:@"disconnected" message:@"VPN отключён пользователем" groups:@[]];
    } else if (session.sessionExpiration && NSDate.date.timeIntervalSince1970 >= session.sessionExpiration.doubleValue) {
        [session writeState:@"sessionExpired" message:@"Срок VPN-сеанса истёк" groups:@[]];
    } else {
        NSString *message = [NSString stringWithFormat:@"VPN-соединение прервано; автоматическое восстановление не удалось (код OpenConnect: %d)", mainloopResult];
        [session writeState:@"failed" message:message groups:@[]];
        result = mainloopResult ?: 78;
    }

finished:
    if (session.timedOut) {
        [session writeState:@"failed" message:@"Истекло время ожидания на текущем этапе подключения" groups:@[]];
        result = 80;
    }
    if (session.disconnectRequested || atomic_load(&cancellationRequested)) {
        [session writeState:@"disconnected" message:@"VPN отключён пользователем" groups:@[]];
        result = 0;
    }
    if (session.statsTimer) {
        dispatch_source_cancel(session.statsTimer);
        session.statsTimer = nil;
    }
    @synchronized (session) {
        session.sessionFinished = YES;
        session.commandFD = -1;
        if (session.vpn) openconnect_vpninfo_free(session.vpn);
        session.vpn = NULL;
    }
    [session removeScopedSystemConfiguration];
    session.vpn = NULL;
    @synchronized (HelperSession.class) { activeSession = nil; }
    NSNumber *peerUID = request[@"peerUID"];
    if (peerUID) {
        NSString *directory = [request[@"statusPath"] stringByDeletingLastPathComponent];
        chmod(directory.fileSystemRepresentation, 0700);
        chown(directory.fileSystemRepresentation, peerUID.unsignedIntValue, (gid_t)-1);
    }
    return result;
}

static BOOL matchesSessionPath(NSString *path, NSString *directory, NSString *filename) {
    if (![path isKindOfClass:NSString.class]) return NO;
    NSString *expected = [directory stringByAppendingPathComponent:filename].stringByStandardizingPath;
    return [path.stringByStandardizingPath isEqualToString:expected];
}

static BOOL validateRequest(NSDictionary *request, uid_t peerUID, NSString **errorMessage) {
    NSString *statusPath = request[@"statusPath"];
    if (![statusPath isKindOfClass:NSString.class]) return NO;
    NSString *directory = statusPath.stringByDeletingLastPathComponent.stringByStandardizingPath;
    struct stat info;
    if (!directory.length || lstat(directory.fileSystemRepresentation, &info) || !S_ISDIR(info.st_mode) || info.st_uid != peerUID || (info.st_mode & 0077)) {
        if (errorMessage) *errorMessage = @"Недопустимая папка VPN-сеанса";
        return NO;
    }
    if (!matchesSessionPath(statusPath, directory, @"status.plist") ||
        !matchesSessionPath(request[@"pidPath"], directory, @"pid")) {
        if (errorMessage) *errorMessage = @"Недопустимые пути VPN-сеанса";
        return NO;
    }
    struct stat existing;
    if (lstat(statusPath.fileSystemRepresentation, &existing) == 0 || errno != ENOENT ||
        lstat([request[@"pidPath"] fileSystemRepresentation], &existing) == 0 || errno != ENOENT) {
        if (errorMessage) *errorMessage = @"Недопустимые файлы VPN-сеанса";
        return NO;
    }
    NSString *mode = request[@"mode"];
    NSString *gateway = request[@"gateway"];
    if (![request[@"attemptID"] isKindOfClass:NSString.class] || ![[NSUUID alloc] initWithUUIDString:request[@"attemptID"]]) return NO;
    if ((!([mode isEqualToString:@"connect"] || [mode isEqualToString:@"discover"])) || ![gateway isKindOfClass:NSString.class] || !gateway.length) {
        if (errorMessage) *errorMessage = @"Недопустимый запрос VPN";
        return NO;
    }
    return YES;
}

static BOOL protectSessionDirectory(NSDictionary *request, uid_t peerUID) {
    NSString *directory = [request[@"statusPath"] stringByDeletingLastPathComponent].stringByStandardizingPath;
    int descriptor = open(directory.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    if (descriptor < 0) return NO;
    struct stat info;
    BOOL valid = fstat(descriptor, &info) == 0 && S_ISDIR(info.st_mode) && info.st_uid == peerUID && !(info.st_mode & 0077);
    if (valid) valid = fchown(descriptor, 0, 0) == 0 && fchmod(descriptor, 0711) == 0;
    close(descriptor);
    return valid;
}

static void sendReply(xpc_object_t event, BOOL accepted, NSString *message) {
    xpc_object_t reply = xpc_dictionary_create_reply(event);
    if (!reply) return;
    xpc_dictionary_set_bool(reply, "accepted", accepted);
    xpc_dictionary_set_string(reply, "message", message.UTF8String ?: "");
    xpc_connection_send_message(xpc_dictionary_get_remote_connection(event), reply);
}

static void handleMessage(xpc_connection_t peer, xpc_object_t event) {
    if (xpc_get_type(event) != XPC_TYPE_DICTIONARY) return;
    const char *rawCommand = xpc_dictionary_get_string(event, "command");
    NSString *command = rawCommand ? [NSString stringWithUTF8String:rawCommand] : @"";
    if ([command isEqualToString:@"ping"]) { sendReply(event, YES, @""); return; }
    if ([command isEqualToString:@"disconnect"]) {
        atomic_store(&cancellationRequested, true);
        HelperSession *session;
        @synchronized (HelperSession.class) { session = activeSession; }
        if (session) session.disconnectRequested = YES;
        sendSessionCommand(session, OC_CMD_CANCEL);
        // Acknowledge only after the session queue has restored DNS and
        // released the tunnel; this also covers cancellation before startup.
        dispatch_async(sessionQueue, ^{
            dispatch_async(dispatch_get_main_queue(), ^{ sendReply(event, YES, @""); });
        });
        return;
    }
    if (![command isEqualToString:@"connect"] && ![command isEqualToString:@"submitOTP"]) { sendReply(event, NO, @"Неизвестная команда"); return; }
    size_t length = 0;
    const void *bytes = xpc_dictionary_get_data(event, "payload", &length);
    NSData *data = bytes && length && length <= 65536 ? [NSData dataWithBytes:bytes length:length] : nil;
    id decoded = data ? [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:nil error:nil] : nil;
    NSDictionary *request = [decoded isKindOfClass:NSDictionary.class] ? decoded : nil;
    if ([command isEqualToString:@"submitOTP"]) {
        HelperSession *session;
        @synchronized (HelperSession.class) { session = activeSession; }
        BOOL accepted = [session acceptOTP:request[@"otp"] attempt:request[@"attemptID"] uid:xpc_connection_get_euid(peer)];
        sendReply(event, accepted, accepted ? @"" : @"Запрос одноразового кода уже недействителен");
        return;
    }
    NSString *validationError = nil;
    if (!request || !validateRequest(request, xpc_connection_get_euid(peer), &validationError)) {
        sendReply(event, NO, validationError ?: @"Повреждённый запрос VPN");
        return;
    }
    if (atomic_exchange(&sessionReserved, true)) { sendReply(event, NO, @"VPN-сеанс уже запущен"); return; }
    atomic_store(&cancellationRequested, false);
    uid_t peerUID = xpc_connection_get_euid(peer);
    if (!protectSessionDirectory(request, peerUID)) {
        atomic_store(&sessionReserved, false);
        sendReply(event, NO, @"Не удалось защитить папку VPN-сеанса");
        return;
    }
    NSMutableDictionary *safeRequest = [request mutableCopy];
    safeRequest[@"vpncScript"] = [installedRuntimeRoot() stringByAppendingPathComponent:@"vpnc-script"];
    safeRequest[@"peerUID"] = @(peerUID);
    sendReply(event, YES, @"");
    dispatch_async(sessionQueue, ^{
        runRequest(safeRequest);
        atomic_store(&sessionReserved, false);
    });
}

static int runDaemon(void) {
    NSString *requirementPath = [installedContainerRoot() stringByAppendingPathComponent:@"client-requirement.txt"];
    NSString *requirement = [NSString stringWithContentsOfFile:requirementPath encoding:NSUTF8StringEncoding error:nil];
    requirement = [requirement stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!requirement.length) return 76;
    sessionQueue = dispatch_queue_create("com.max.openconnectnative.helper.session", DISPATCH_QUEUE_SERIAL);
    xpc_connection_t listener = xpc_connection_create_mach_service("com.max.openconnectnative.helper", dispatch_get_main_queue(), XPC_CONNECTION_MACH_SERVICE_LISTENER);
    if (!listener) return 77;
    if (xpc_connection_set_peer_code_signing_requirement(listener, requirement.UTF8String)) return 78;
    xpc_connection_set_event_handler(listener, ^(xpc_object_t peerObject) {
        if (xpc_get_type(peerObject) != XPC_TYPE_CONNECTION) return;
        xpc_connection_t peer = (xpc_connection_t)peerObject;
        xpc_connection_set_event_handler(peer, ^(xpc_object_t event) { handleMessage(peer, event); });
        xpc_connection_activate(peer);
    });
    xpc_connection_activate(listener);
    dispatch_main();
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        ignoreBrokenPipe();
        signal(SIGINT, stop_signal);
        signal(SIGTERM, stop_signal);
        if (argc == 2 && strcmp(argv[1], "--uplink-router") == 0) {
            NSString *router = physicalUplink()[@"Router"];
            struct in_addr address;
            if (!router || inet_pton(AF_INET, router.UTF8String, &address) != 1) return 1;
            puts(router.UTF8String);
            return 0;
        }
        if (argc == 1) return runDaemon();
        if (argc != 2) return 64;
        NSString *requestPath = [NSString stringWithUTF8String:argv[1]];
        NSDictionary *request = [NSDictionary dictionaryWithContentsOfFile:requestPath];
        unlink(requestPath.fileSystemRepresentation);
        if (!request) return 65;
        return runRequest(request);
    }
}
