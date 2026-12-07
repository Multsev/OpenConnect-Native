// Exercise the real helper's cancellation branches without a VPN or credentials.
#define main openconnect_helper_main
#import "../Helper/OpenConnectHelper.m"
#undef main
#import <sys/wait.h>

int main(void) {
    @autoreleasepool {
        assert(validCorporateIPv4Route(@"10.0.0.0/8"));
        assert(validCorporateIPv4Route(@"10.0.0.1/32"));
        assert(!validCorporateIPv4Route(@"0.0.0.0/0"));
        assert(!validCorporateIPv4Route(@"10.0.0.0/33"));
        assert(!validCorporateIPv4Route(@"10.0.0.0/8;id"));
        assert(!validCorporateIPv4Route(@"::/0"));
        assert([routeInterface(@"127.0.0.1") isEqualToString:@"lo0"]);

        // Verify real macOS socket binding for both transports without authentication.
        unsigned int loopback = if_nametoindex("lo0");
        for (int socketType = SOCK_STREAM; socketType <= SOCK_DGRAM; socketType++) {
            for (int familyIndex = 0; familyIndex < 2; familyIndex++) {
                int family = familyIndex ? AF_INET6 : AF_INET;
                int fd = socket(family, socketType, 0);
                assert(fd >= 0);
                assert(bindTransportSocket(fd, loopback));
                unsigned int bound = 0;
                socklen_t size = sizeof(bound);
                assert(getsockopt(fd, familyIndex ? IPPROTO_IPV6 : IPPROTO_IP,
                                  familyIndex ? IPV6_BOUND_IF : IP_BOUND_IF, &bound, &size) == 0);
                assert(bound == loopback);
                close(fd);
            }
        }
        assert(!bindTransportSocket(-1, loopback));
        // Reproduce the actual terminating signal with a closed reader, then
        // verify the production signal policy turns it into a handled error.
        for (int protected = 0; protected < 2; protected++) {
            pid_t child = fork();
            assert(child >= 0);
            if (child == 0) {
                signal(SIGPIPE, SIG_DFL);
                if (protected) ignoreBrokenPipe();
                int pipeFD[2];
                assert(pipe(pipeFD) == 0);
                close(pipeFD[0]);
                HelperSession *broken = [HelperSession new];
                broken.commandFD = pipeFD[1];
                BOOL accepted = sendSessionCommand(broken, OC_CMD_CANCEL);
                _exit(!accepted && errno == EPIPE ? 0 : 1);
            }
            int status = 0;
            assert(waitpid(child, &status, 0) == child);
            if (protected) assert(WIFEXITED(status) && WEXITSTATUS(status) == 0);
            else assert(WIFSIGNALED(status) && WTERMSIG(status) == SIGPIPE);
        }
        ignoreBrokenPipe();
        puts("SIGPIPE reproduced; protected helper survives EPIPE.");
        NSString *directory = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        [NSFileManager.defaultManager createDirectoryAtPath:directory withIntermediateDirectories:NO attributes:nil error:nil];
        NSDictionary *request = @{
            @"mode": @"connect", @"gateway": @"https://invalid.example",
            @"statusPath": [directory stringByAppendingPathComponent:@"status.plist"],
            @"pidPath": [directory stringByAppendingPathComponent:@"pid"]
        };
        // A stop received after reservation but before session startup must
        // prevent all authentication/network work.
        atomic_store(&cancellationRequested, true);
        assert(runRequest(request) == 0);
        NSDictionary *snapshot = [NSDictionary dictionaryWithContentsOfFile:request[@"statusPath"]];
        assert([snapshot[@"state"] isEqualToString:@"disconnected"]);

        HelperSession *session = [HelperSession new];
        session.statusPath = request[@"statusPath"];
        session.request = @{@"attemptID": @"synthetic-attempt", @"peerUID": @(getuid())};
        session.waitingForOTP = YES;
        session.deadline = NSDate.date.timeIntervalSince1970 + 60;
        atomic_store(&cancellationRequested, false);
        assert(![session acceptOTP:@"fixture" attempt:@"old" uid:getuid()]);
        assert(![session acceptOTP:@"fixture" attempt:@"synthetic-attempt" uid:getuid()+1]);
        assert([session acceptOTP:@"fixture" attempt:@"synthetic-attempt" uid:getuid()]);
        assert(![session acceptOTP:@"duplicate" attempt:@"synthetic-attempt" uid:getuid()]);
        assert([[session waitForOTP] isEqual:@"fixture"]);
        assert(!session.pendingOTP && !session.waitingForOTP);
        assert(![session acceptOTP:@"late" attempt:@"synthetic-attempt" uid:getuid()]);
        session.otpSubmitted = NO;
        session.deadline = NSDate.date.timeIntervalSince1970 - 1;
        session.waitingForOTP = YES;
        assert(![session acceptOTP:@"expired" attempt:@"synthetic-attempt" uid:getuid()]);
        assert([session waitForOTP] == nil && session.timedOut && !session.pendingOTP);
        session.timedOut = NO;
        session.deadline = NSDate.date.timeIntervalSince1970 + 60;
        session.commandFD = -1;
        atomic_store(&cancellationRequested, false);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            atomic_store(&cancellationRequested, true);
        });
        NSTimeInterval started = NSDate.date.timeIntervalSince1970;
        assert([session waitForOTP] == nil);
        assert(NSDate.date.timeIntervalSince1970 - started < 2);
        assert(!session.timedOut);
        assert(!session.authenticationRejected);
        // Cancellation must be checked before even dereferencing an auth form.
        assert([session processForm:NULL] == OC_FORM_RESULT_CANCELLED);
        [session setConnectionStage:@"checkingOTP"];
        [session setConnectionStage:@"tlsTunnel"];
        [session writeState:@"connecting" message:@"TLS" groups:@[]];
        NSDictionary *diagnostics = [NSDictionary dictionaryWithContentsOfFile:session.statusPath][@"progress"];
        assert([diagnostics[@"stage"] isEqualToString:@"tlsTunnel"]);
        assert([diagnostics[@"events"] count] >= 2);
        NSSet *allowedKeys = [NSSet setWithArray:@[@"stage", @"stageStartedAt", @"events"]];
        assert([[NSSet setWithArray:[diagnostics allKeys]] isEqual:allowedKeys]);
        progress_callback((__bridge void *)session, PRG_ERR, "getaddrinfo failed for host '%s': %s", "private.example", "fixture");
        session.gatewayCode = @(-5);
        [session writeState:@"failed" message:@"fixture" groups:@[]];
        NSDictionary *failure = [NSDictionary dictionaryWithContentsOfFile:session.statusPath][@"progress"];
        assert([failure[@"gatewaySignal"] isEqual:@"dns"]);
        assert([failure[@"gatewayCode"] intValue] == -5);
        assert(![failure.description containsString:@"private.example"]);
        // The per-address TCP failure is informational even when it ends the exchange.
        progress_callback((__bridge void *)session, PRG_INFO, "Failed to connect to %s%s%s:%s: %s",
                          "", "private.example", "", "443", "Network is unreachable");
        progress_callback((__bridge void *)session, PRG_ERR, "Failed to connect to host %s", "private.example");
        assert([session.gatewaySignal isEqual:@"tcp"]);
        [NSFileManager.defaultManager removeItemAtPath:directory error:nil];
        puts("Helper cancellation verified: startup, OTP, authentication form.");
    }
    return 0;
}
