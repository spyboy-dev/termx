// SPDX-License-Identifier: GPL-2.0-or-later
// The guest runs gcam-agent.py (baked into the image): it probes the
// camera nodes, runs the camera test APK at boot, and serves the log
// on guest 127.0.0.1:8080, which the localhost proxy forwards to the
// phone's 127.0.0.1:8080. This panel polls that log, imports the
// user's own GCam APK through the Files picker and POSTs it to the
// agent, which launches it with the ATL wrapper. Nothing is
// downloaded; the APK stays on the device.
#import "TXGCamViewController.h"
#import "TerminalViewController.h"
#import "TXLog.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

static NSString* const kAgentBase = @"http://127.0.0.1:8080";

@interface TXGCamViewController () <UIDocumentPickerDelegate>
@property (nonatomic, strong) UITextView* logView;
@property (nonatomic, strong) UILabel* statusLabel;
@property (nonatomic, strong) NSTimer* pollTimer;
@property (nonatomic, copy) NSString* lastLog;
@property (nonatomic) BOOL bundledApkSent;
@end

@implementation TXGCamViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    self.title = @"GCam";

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    self.statusLabel.text = @"Waiting for guest agent…";
    self.statusLabel.numberOfLines = 2;

    UIButton* importButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [importButton setTitle:@"Import GCam APK" forState:UIControlStateNormal];
    [importButton addTarget:self action:@selector(importTapped) forControlEvents:UIControlEventTouchUpInside];
    UIButton* testButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [testButton setTitle:@"Run camera test" forState:UIControlStateNormal];
    [testButton addTarget:self action:@selector(testTapped) forControlEvents:UIControlEventTouchUpInside];
    UIButton* terminalButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [terminalButton setTitle:@"Terminal" forState:UIControlStateNormal];
    [terminalButton addTarget:self action:@selector(terminalTapped) forControlEvents:UIControlEventTouchUpInside];

    UIStackView* buttons = [[UIStackView alloc] initWithArrangedSubviews:@[importButton, testButton, terminalButton]];
    buttons.axis = UILayoutConstraintAxisHorizontal;
    buttons.distribution = UIStackViewDistributionFillEqually;

    self.logView = [[UITextView alloc] init];
    self.logView.editable = NO;
    self.logView.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    self.logView.backgroundColor = [UIColor secondarySystemBackgroundColor];

    UIStackView* stack = [[UIStackView alloc] initWithArrangedSubviews:@[self.statusLabel, buttons, self.logView]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];
    UILayoutGuide* safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:safe.topAnchor constant:16],
        [stack.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],
        [stack.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-16],
    ]];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self poll];
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:2.0 target:self
        selector:@selector(poll) userInfo:nil repeats:YES];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.pollTimer invalidate];
    self.pollTimer = nil;
}

// Bundled GCam APK (inside the IPA, nothing external): once the
// guest agent answers, send it over and the agent launches it.
// Sent once per app run; the agent keeps it in the guest.
- (void)sendBundledApkIfNeeded {
    if (self.bundledApkSent) return;
    NSString* path = [[NSBundle mainBundle] pathForResource:@"pixel-camera" ofType:@"apk"];
    if (!path) return;
    self.bundledApkSent = YES;
    self.statusLabel.text = @"Launching bundled GCam…";
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        // Feature splits first, so they are in the guest before GCam starts.
        NSString* splitsPath = [[NSBundle mainBundle]
            pathForResource:@"pixel-camera-splits" ofType:@"tar.gz"];
        if (splitsPath) {
            NSMutableURLRequest* splitsRequest = [NSMutableURLRequest
                requestWithURL:[NSURL URLWithString:[kAgentBase stringByAppendingString:@"/splits"]]];
            splitsRequest.HTTPMethod = @"POST";
            splitsRequest.HTTPBody = [NSData dataWithContentsOfFile:splitsPath];
            splitsRequest.timeoutInterval = 900;
            NSURLResponse* splitsResponse = nil;
            NSError* splitsError = nil;
            [NSURLConnection sendSynchronousRequest:splitsRequest
                returningResponse:&splitsResponse error:&splitsError];
            if (splitsError) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    self.bundledApkSent = NO;
                });
                return;
            }
        }
        NSData* data = [NSData dataWithContentsOfFile:path];
        NSMutableURLRequest* request = [NSMutableURLRequest
            requestWithURL:[NSURL URLWithString:[kAgentBase stringByAppendingString:@"/apk"]]];
        request.HTTPMethod = @"POST";
        request.HTTPBody = data;
        request.timeoutInterval = 600;
        [[[NSURLSession sharedSession] dataTaskWithRequest:request
            completionHandler:^(NSData* d, NSURLResponse* r, NSError* e) {
                if (e) dispatch_async(dispatch_get_main_queue(), ^{
                    self.bundledApkSent = NO; // agent not up yet; retry on next poll
                });
            }] resume];
    });
}

- (void)poll {
    NSURL* url = [NSURL URLWithString:[kAgentBase stringByAppendingString:@"/log"]];
    NSURLSessionDataTask* task = [[NSURLSession sharedSession] dataTaskWithURL:url
        completionHandler:^(NSData* data, NSURLResponse* response, NSError* error) {
            if (!data.length) return;
            dispatch_async(dispatch_get_main_queue(), ^{ [self sendBundledApkIfNeeded]; });
            NSString* log = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
            if (!log.length) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                if ([log isEqualToString:self.lastLog]) return;
                self.lastLog = log;
                self.logView.text = log;
                [self.logView scrollRangeToVisible:NSMakeRange(log.length, 0)];
                if ([log containsString:@"CAMTEST_MARKER DONE ok"])
                    self.statusLabel.text = @"Camera test passed";
                else if ([log containsString:@"cameras="])
                    self.statusLabel.text = @"Camera found, test running";
                else if ([log containsString:@"no camera nodes"])
                    self.statusLabel.text = @"No camera nodes in guest";
                else
                    self.statusLabel.text = @"Guest agent running";
            });
        }];
    [task resume];
}

- (void)importTapped {
    UTType* apk = [UTType typeWithFilenameExtension:@"apk"] ?: UTTypeData;
    UIDocumentPickerViewController* picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[apk, UTTypeData]];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController*)picker
    didPickDocumentsAtURLs:(NSArray<NSURL*>*)urls {
    NSURL* url = urls.firstObject;
    if (!url) return;
    self.statusLabel.text = @"Sending APK to guest…";
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL scoped = [url startAccessingSecurityScopedResource];
        NSData* data = [NSData dataWithContentsOfURL:url];
        if (scoped) [url stopAccessingSecurityScopedResource];
        if (!data.length) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.statusLabel.text = @"Could not read that file";
            });
            return;
        }
        TXLogEngine(@"GCam APK import: %@ (%lu bytes)", url.lastPathComponent,
                    (unsigned long)data.length);
        NSMutableURLRequest* request = [NSMutableURLRequest
            requestWithURL:[NSURL URLWithString:[kAgentBase stringByAppendingString:@"/apk"]]];
        request.HTTPMethod = @"POST";
        request.HTTPBody = data;
        request.timeoutInterval = 600;
        NSURLSessionDataTask* task = [[NSURLSession sharedSession] dataTaskWithRequest:request
            completionHandler:^(NSData* respData, NSURLResponse* response, NSError* error) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    self.statusLabel.text = error
                        ? [NSString stringWithFormat:@"Import failed: %@", error.localizedDescription]
                        : @"GCam launching in guest, watch the log";
                    [self poll];
                });
            }];
        [task resume];
    });
}

- (void)testTapped {
    NSMutableURLRequest* request = [NSMutableURLRequest
        requestWithURL:[NSURL URLWithString:[kAgentBase stringByAppendingString:@"/run-test"]]];
    request.HTTPMethod = @"POST";
    [[[NSURLSession sharedSession] dataTaskWithRequest:request
        completionHandler:^(NSData* d, NSURLResponse* r, NSError* e) {
            dispatch_async(dispatch_get_main_queue(), ^{ [self poll]; });
        }] resume];
    self.statusLabel.text = @"Camera test running";
}

- (void)terminalTapped {
    TerminalViewController* terminal = [[TerminalViewController alloc] init];
    terminal.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:terminal animated:YES completion:nil];
}

@end
