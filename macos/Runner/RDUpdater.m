#import "RDUpdater.h"

#import <Security/Security.h>
#import <Sparkle/Sparkle.h>

// Flutter requests a tag, never a URL, executable, public key or shell command.
// Repeat the version comparison here, including preview.9 -> preview-10.
static NSArray<NSNumber *> *RDVersion(NSString *tag) {
    if (![tag isKindOfClass:NSString.class] || tag.length > 52) return nil;
    NSString *pattern = @"\\Av(0|[1-9][0-9]{0,8})\\.(0|[1-9][0-9]{0,8})\\.(0|[1-9][0-9]{0,8})(?:-preview[.-]([1-9][0-9]{0,8}))?\\z";
    NSRegularExpression *parser = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:nil];
    NSTextCheckingResult *match = [parser firstMatchInString:tag options:0 range:NSMakeRange(0, tag.length)];
    if (!match) return nil;
    NSMutableArray *parts = [NSMutableArray array];
    for (NSUInteger index = 1; index <= 4; ++index) {
        NSRange range = [match rangeAtIndex:index];
        [parts addObject:range.location == NSNotFound ? @(NSIntegerMax) : @([tag substringWithRange:range].integerValue)];
    }
    return parts;
}

static BOOL RDNewer(NSString *target, NSString *current) {
    NSArray<NSNumber *> *a = RDVersion(target), *b = RDVersion(current);
    if (!a || !b) return NO;
    for (NSUInteger index = 0; index < a.count; ++index) {
        NSComparisonResult order = [a[index] compare:b[index]];
        if (order != NSOrderedSame) return order == NSOrderedDescending;
    }
    return NO;
}

static NSInteger RDBuild(NSString *number) {
    if (![number isKindOfClass:NSString.class] ||
        [number rangeOfString:@"\\A[1-9][0-9]{0,8}\\z" options:NSRegularExpressionSearch].location == NSNotFound) return 0;
    return number.integerValue;
}

static BOOL RDIsNotarized(void) {
    SecCodeRef running = NULL;
    SecRequirementRef requirement = NULL;
    CFStringRef rule = CFSTR("identifier \"dev.releasedeck.app\" and anchor apple generic and "
                            "certificate leaf[field.1.2.840.113635.100.6.1.13] exists and notarized");
    BOOL ok = SecCodeCopySelf(kSecCSDefaultFlags, &running) == errSecSuccess &&
        SecRequirementCreateWithString(rule, kSecCSDefaultFlags, &requirement) == errSecSuccess &&
        SecCodeCheckValidity(running, kSecCSDefaultFlags, requirement) == errSecSuccess;
    if (running) CFRelease(running);
    if (requirement) CFRelease(requirement);
    return ok;
}

@interface RDUpdater () <SPUUpdaterDelegate, SPUUserDriver>
@property(nonatomic, strong) SPUUpdater *engine;
@property(nonatomic, copy) NSString *tag;
@property(nonatomic, copy) NSString *phase;
@property(nonatomic) uint64_t expected;
@property(nonatomic) uint64_t received;
@property(nonatomic, copy) void (^stop)(void);
@property(nonatomic, copy) void (^decision)(SPUUserUpdateChoice);
@end

@implementation RDUpdater

- (NSString *)readiness:(NSString *)current {
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    NSString *key = info[@"SUPublicEDKey"];
    if (![key isKindOfClass:NSString.class] ||
        [[NSData alloc] initWithBase64EncodedString:key options:0].length != 32) return @"noKey";
    if (!RDVersion(current) || ![current isEqual:info[@"RDReleaseTag"]] ||
        !RDBuild(info[@"CFBundleVersion"])) return @"unversioned";
    if (![info[@"SURequireSignedFeed"] boolValue] || ![info[@"SUVerifyUpdateBeforeExtraction"] boolValue] ||
        ![info[@"SUEnableInstallerLauncherService"] boolValue] || !RDIsNotarized()) return @"untrusted";
    return @"ready";
}

- (NSString *)releaseRoot {
    return @"https://github.com/fz51/ReleaseDeck/releases/download/";
}

- (NSString *)begin:(NSDictionary *)request {
    if (_engine.sessionInProgress || _decision || _stop) return @"busy";
    NSString *current = request[@"current"], *target = request[@"target"];
    NSNumber *size = request[@"size"];
    if (!RDNewer(target, current) || ![size isKindOfClass:NSNumber.class] ||
        size.longLongValue <= 0 || size.longLongValue > 512 * 1024 * 1024) return @"invalid";
    NSString *status = [self readiness:current];
    if (![status isEqual:@"ready"]) return status;
    _tag = target.copy;
    _expected = size.unsignedLongLongValue;
    _received = 0;
    _phase = @"checking";
    if (!_engine) {
        NSBundle *host = NSBundle.mainBundle;
        _engine = [[SPUUpdater alloc] initWithHostBundle:host applicationBundle:host userDriver:self delegate:self];
        // ReleaseDeck alone schedules checks. Never inherit a previous URL or
        // let the framework start a second check when a user has opted out.
        [_engine clearFeedURLFromUserDefaults];
        _engine.automaticallyChecksForUpdates = NO;
        _engine.sendsSystemProfile = NO;
        if (![_engine startUpdater:nil]) {
            _engine = nil;
            return @"unavailable";
        }
    }
    [_engine checkForUpdates];
    return @"started";
}

- (NSDictionary *)snapshot {
    return @{@"phase":_phase ?: @"idle", @"received":@(_received), @"canCancel":@(_stop != nil || _decision != nil)};
}

- (BOOL)cancel {
    if (_stop) {
        void (^stop)(void) = _stop;
        _stop = nil;
        _phase = @"cancelled";
        stop();
    } else if (_decision) {
        // At this stage Dismiss still installs on quit. Skip explicitly
        // cancels the staged installation, without skipping future checks.
        void (^reply)(SPUUserUpdateChoice) = _decision;
        _decision = nil;
        _phase = @"cancelled";
        reply(SPUUserUpdateChoiceSkip);
    } else {
        return NO;
    }
    return YES;
}

- (BOOL)restart {
    if (!_decision || ![_phase isEqual:@"prepared"]) return NO;
    void (^reply)(SPUUserUpdateChoice) = _decision;
    _decision = nil;
    _phase = @"installing";
    reply(SPUUserUpdateChoiceInstall);
    return YES;
}

- (NSString *)urlForName:(NSString *)name {
    return [NSString stringWithFormat:@"%@%@/%@", self.releaseRoot, _tag, name];
}

- (NSString *)feedURLStringForUpdater:(SPUUpdater *)updater {
    return [self urlForName:@"ReleaseDeck-macos.xml"];
}

- (BOOL)acceptsItem:(SUAppcastItem *)item {
    // Sparkle may allow degraded metadata for invalid feed signatures.
    // Deny it completely, even if a ZIP signature is otherwise usable.
    return item.signingValidationStatus == SPUAppcastSigningValidationStatusSucceeded &&
        [item.displayVersionString isEqual:_tag] &&
        RDBuild(item.versionString) > RDBuild(NSBundle.mainBundle.infoDictionary[@"CFBundleVersion"]) &&
        [item.fileURL.absoluteString isEqual:[self urlForName:@"ReleaseDeck-macos.zip"]] &&
        [item.installationType isEqual:@"application"] && item.contentLength == _expected &&
        !item.deltaUpdate && !item.informationOnlyUpdate && !item.majorUpgrade && !item.deltaUpdates.count;
}

- (BOOL)updater:(SPUUpdater *)updater shouldProceedWithUpdate:(SUAppcastItem *)item
    updateCheck:(SPUUpdateCheck)check error:(NSError **)error {
    if (check == SPUUpdateCheckUpdates && [self acceptsItem:item]) return YES;
    _phase = @"rejected";
    if (error) *error = [NSError errorWithDomain:@"dev.releasedeck.update" code:1
                                       userInfo:@{NSLocalizedDescriptionKey:@"Rejected macOS update"}];
    return NO;
}

- (BOOL)updater:(SPUUpdater *)updater shouldDownloadReleaseNotesForUpdate:(SUAppcastItem *)item {
    return NO;
}

- (void)showUpdatePermissionRequest:(SPUUpdatePermissionRequest *)request reply:(void (^)(SUUpdatePermissionResponse *))reply {
    reply([[SUUpdatePermissionResponse alloc] initWithAutomaticUpdateChecks:NO sendSystemProfile:NO]);
}

- (void)showUserInitiatedUpdateCheckWithCancellation:(void (^)(void))cancellation {
    self.stop = cancellation;
}

- (void)showUpdateFoundWithAppcastItem:(SUAppcastItem *)item state:(SPUUserUpdateState *)state
    reply:(void (^)(SPUUserUpdateChoice))reply {
    self.stop = nil;
    // Resuming an existing installer with Install would immediately quit.
    if (![self acceptsItem:item] || !state.userInitiated || [_phase isEqual:@"cancelled"]) {
        if (![_phase isEqual:@"cancelled"]) _phase = @"rejected";
        reply(state.stage == SPUUserUpdateStageInstalling ? SPUUserUpdateChoiceSkip : SPUUserUpdateChoiceDismiss);
    } else if (state.stage == SPUUserUpdateStageInstalling) {
        [self showReadyToInstallAndRelaunch:reply];
    } else {
        reply(SPUUserUpdateChoiceInstall);
    }
}

- (void)showDownloadInitiatedWithCancellation:(void (^)(void))cancellation {
    self.stop = cancellation;
    _phase = @"downloading";
}

- (void)showDownloadDidReceiveExpectedContentLength:(uint64_t)length {
    if (length && length != _expected) {
        [self cancel];
        _phase = @"rejected";
    }
}

- (void)showDownloadDidReceiveDataOfLength:(uint64_t)length {
    if (length > _expected - _received) {
        [self cancel];
        _phase = @"rejected";
    } else {
        _received += length;
    }
}

- (void)showDownloadDidStartExtractingUpdate {
    self.stop = nil;
    _phase = @"verifying";
}

- (void)showExtractionReceivedProgress:(double)progress {}

- (void)showReadyToInstallAndRelaunch:(void (^)(SPUUserUpdateChoice))reply {
    // Only requested after opt-in to installation on normal exit. Hold the
    // decision for Cancel or a separate, explicit Restart. Never force quit.
    self.stop = nil;
    self.decision = reply;
    _phase = @"prepared";
}

- (void)showInstallingUpdateWithApplicationTerminated:(BOOL)terminated
    retryTerminatingApplication:(void (^)(void))retry {
    _phase = @"installing";
}

- (void)showUpdateReleaseNotesWithDownloadData:(SPUDownloadData *)data {}
- (void)showUpdateReleaseNotesFailedToDownloadWithError:(NSError *)error {}

- (void)showUpdateNotFoundWithError:(NSError *)error acknowledgement:(void (^)(void))acknowledgement {
    _phase = @"incompatible";
    acknowledgement();
}

- (void)showUpdaterError:(NSError *)error acknowledgement:(void (^)(void))acknowledgement {
    if (![_phase isEqual:@"rejected"] && ![_phase isEqual:@"cancelled"]) {
        _phase = (error.code == SUSignatureError || error.code == SUValidationError ||
                  error.code == SUDowngradeError) ? @"rejected" : @"failed";
    }
    acknowledgement();
}

- (void)showUpdateInstalledAndRelaunched:(BOOL)relaunched acknowledgement:(void (^)(void))acknowledgement {
    _phase = @"finished";
    acknowledgement();
}

- (void)dismissUpdateInstallation {
    self.stop = nil;
    self.decision = nil;
    if ([@[@"checking", @"verifying", @"downloading", @"prepared"] containsObject:_phase]) _phase = @"failed";
}

@end
