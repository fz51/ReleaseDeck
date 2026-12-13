// Standalone, ad-hoc, sandboxed test app. No test URL, ID or key enters Runner.
#import <Cocoa/Cocoa.h>
#import "RDUpdater.h"

static NSString *Root(void) {
    return NSBundle.mainBundle.infoDictionary[@"TestOrigin"];
}

static void Report(NSString *event) {
    fprintf(stderr, "fixture %d: %s\n", BUILD, event.UTF8String);
    NSURL *url = [NSURL URLWithString:[Root() stringByAppendingFormat:@"event/%@", event]];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [[[NSURLSession sharedSession] dataTaskWithURL:url completionHandler:
      ^(NSData *d, NSURLResponse *r, NSError *e) { dispatch_semaphore_signal(done); }] resume];
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
}

// Substitute only the offline distribution prerequisites and loopback origin.
// The actual archive, feed, version checks, Sparkle installation and UI driver
// are shared with ReleaseDeck.
@interface Fixture : RDUpdater
@end
@implementation Fixture
- (NSString *)readiness:(NSString *)current { return @"ready"; }
- (NSString *)releaseRoot { return Root(); }
@end

@interface Host : NSObject <NSApplicationDelegate>
@property(strong) Fixture *driver;
@property(copy) NSString *previous;
@end
@implementation Host
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    if (BUILD == 42) {
        Report([[prefs stringForKey:@"workspace"] isEqual:@"ops-before-update"] ? @"relaunched" : @"lost");
        [NSApp terminate:nil];
        return;
    }
    NSString *tag = info[@"RDReleaseTag"];
    NSDictionary *request = @{@"current":tag, @"target":@"v0.1.0-preview-10", @"size":info[@"TestSize"]};
    RDUpdater *production = [RDUpdater new];
    if (![[production begin:request] isEqual:@"untrusted"]) {
        Report(@"trust-failed");
        [NSApp terminate:nil];
        return;
    }
    _driver = [Fixture new];
    for (NSString *bad in @[@"v0.1.0-preview-8", @"v0.1.0-preview-9", @"v0.1.0-preview.9", @"../bad"]) {
        if (![[_driver begin:@{@"current":tag,@"target":bad,@"size":@1}] isEqual:@"invalid"]) {
            Report(@"version-failed");
            [NSApp terminate:nil];
            return;
        }
    }
    [prefs setObject:@"ops-before-update" forKey:@"workspace"];
    [prefs synchronize];
    Report(@"guarded");
    NSString *response = [_driver begin:request];
    if (![response isEqual:@"started"]) {
        Report(response);
        [NSApp terminate:nil];
        return;
    }
    [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *timer) {
        NSDictionary *state = [self.driver snapshot];
        NSString *phase = state[@"phase"];
        if (![phase isEqual:self.previous]) {
            self.previous = phase;
            Report(phase);
        }
        if ([phase isEqual:@"prepared"]) {
            [timer invalidate];
            NSString *mode = info[@"TestMode"];
            if ([mode isEqual:@"restart"]) {
                if (![self.driver restart]) Report(@"restart-failed");
            } else if ([mode isEqual:@"quit"]) {
                [NSApp terminate:nil];
            } else {
                if (![self.driver cancel]) Report(@"cancel-failed");
                // The Sparkle decision callback is dispatched asynchronously.
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                    Report(@"cancelled");
                    [NSApp terminate:nil];
                });
            }
        } else if ([@[@"rejected",@"failed",@"incompatible",@"cancelled"] containsObject:phase]) {
            [timer invalidate];
            [NSApp terminate:nil];
        }
    }];
}
@end

int main(void) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        Host *host = [Host new];
        app.delegate = host;
        [app run];
        (void)host;
    }
    return 0;
}
