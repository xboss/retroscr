#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <dispatch/dispatch.h>
#include <math.h>
#include <stdbool.h>
#include <unistd.h>
#include "bridge.h"

// AppKit state is main-thread-only. Capture and Metal rendering share one
// serial queue. Main-thread changes publish one atomic parameter snapshot.
@interface RSFrameSink : NSObject <SCStreamOutput>
@property (atomic) BOOL active;
@property (atomic) RSParams params;
@property (nonatomic, strong, readonly) dispatch_queue_t queue;
@property (nonatomic, copy) void (^visibilityChanged)(BOOL);
@property (nonatomic, copy) void (^failed)(NSString *);
- (instancetype)initWithDevice:(id<MTLDevice>)device
                        layer:(CAMetalLayer *)layer;
- (void)redraw;
@end

@implementation RSFrameSink {
    CAMetalLayer *_metalLayer;
    CVMetalTextureCacheRef _textureCache;
    CVPixelBufferRef _latest;
    RSRenderer *_renderer;
    BOOL _redrawPending;
    BOOL _visible;
    NSUInteger _consecutiveErrors;
}

- (instancetype)initWithDevice:(id<MTLDevice>)device
                        layer:(CAMetalLayer *)layer {
    self = [super init];
    if (!self) return nil;
    _metalLayer = layer;
    _queue = dispatch_queue_create("retroscr.capture", DISPATCH_QUEUE_SERIAL);
    if (CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, device, NULL,
                                  &_textureCache) != kCVReturnSuccess) {
        NSLog(@"retroscr: unable to create CVMetalTextureCache");
        return nil;
    }
    _renderer = rs_renderer_create((__bridge void *)device);
    if (!_renderer) return nil;
    _active = YES;
    return self;
}

- (void)dealloc {
    // No queue callback can be executing on an object being deallocated.
    if (_latest) CVPixelBufferRelease(_latest);
    if (_textureCache) CFRelease(_textureCache);
    rs_renderer_destroy(_renderer);
}

- (void)publishVisibility:(BOOL)visible {
    if (_visible == visible) return;
    _visible = visible;
    void (^callback)(BOOL) = self.visibilityChanged;
    if (callback) dispatch_async(dispatch_get_main_queue(), ^{ callback(visible); });
}

- (void)recordError:(NSString *)message {
    if (++_consecutiveErrors < 3) return;
    self.active = NO;
    [self publishVisibility:NO];
    void (^callback)(NSString *) = self.failed;
    if (callback) dispatch_async(dispatch_get_main_queue(), ^{ callback(message); });
}

- (void)renderLatest {
    if (!self.active || !_latest) return;
    @autoreleasepool {
        CVMetalTextureRef wrapped = NULL;
        CVReturn result = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, _textureCache, _latest, NULL,
            MTLPixelFormatBGRA8Unorm, CVPixelBufferGetWidth(_latest),
            CVPixelBufferGetHeight(_latest), 0, &wrapped);
        if (result != kCVReturnSuccess || !wrapped) {
            if (wrapped) CFRelease(wrapped);
            [self recordError:[NSString stringWithFormat:@"Metal texture error (%d)", (int)result]];
            return;
        }
        id<MTLTexture> texture = CVMetalTextureGetTexture(wrapped);
        RSParams params = self.params;
        int32_t drawn = texture ? rs_renderer_draw(
            _renderer, (__bridge void *)_metalLayer, (__bridge void *)texture,
            &params) : -1;
        // Rust waits for the command buffer before returning. The IOSurface,
        // pixel buffer and wrapper therefore outlive all GPU reads.
        CFRelease(wrapped);
        if (drawn < 0) {
            [self recordError:@"Metal rendering failed. See Console for details."];
        } else if (drawn > 0) {
            _consecutiveErrors = 0;
            if (self.active) [self publishVisibility:YES];
        }
        // A nil drawable may occur while the display is sleeping/occluded.
    }
}

- (void)redraw {
    // Coalesce rapid slider updates; each render reads the newest snapshot.
    // Reuse the latest buffer even when the desktop is completely static.
    @synchronized (self) {
        if (_redrawPending) return;
        _redrawPending = YES;
    }
    dispatch_async(self.queue, ^{
        @synchronized (self) { self->_redrawPending = NO; }
        [self renderLatest];
    });
}

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
        ofType:(SCStreamOutputType)type {
    (void)stream;
    if (type != SCStreamOutputTypeScreen || !self.active ||
        !CMSampleBufferIsValid(sampleBuffer)) return;
    @autoreleasepool {
        NSArray *attachments = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
        NSDictionary *info = attachments.firstObject;
        NSNumber *status = info[SCStreamFrameInfoStatus];
        if (!status) return;
        SCFrameStatus frameStatus = (SCFrameStatus)status.integerValue;
        if (frameStatus == SCFrameStatusBlank || frameStatus == SCFrameStatusSuspended ||
            frameStatus == SCFrameStatusStopped) {
            if (_latest) { CVPixelBufferRelease(_latest); _latest = NULL; }
            [self publishVisibility:NO];
            return;
        }
        if (frameStatus == SCFrameStatusIdle) {
            // Retry the last frame if the initial drawable was unavailable.
            if (!_visible) [self renderLatest];
            return;
        }
        if (frameStatus != SCFrameStatusComplete && frameStatus != SCFrameStatusStarted) return;
        CVPixelBufferRef buffer = CMSampleBufferGetImageBuffer(sampleBuffer);
        if (!buffer || CVPixelBufferGetPixelFormatType(buffer) != kCVPixelFormatType_32BGRA) return;
        CVPixelBufferRetain(buffer);
        if (_latest) CVPixelBufferRelease(_latest);
        _latest = buffer;
        [self renderLatest];
    }
}
@end

_Static_assert(sizeof(RSParams) == 32, "RSParams ABI mismatch");

enum { RSCustom = 5, RSParamCount = 6 };
static NSString *const RSSettingsKey = @"CRTSettings.v1";

// Slider values use human-readable percentages or physical pixels.
typedef struct {
    const char *key, *label, *suffix, *help;
    double minimum, maximum, scale, step;
    int decimals;
} RSParamSpec;
static const RSParamSpec kSpecs[RSParamCount] = {
    {"scanline", "Scanlines", "%", "Darkening between scanlines", 0, 100, 100, 0.5, 1},
    {"mask", "RGB mask", "%", "Strength of the RGB phosphor pattern", 0, 100, 100, 0.5, 1},
    {"curvature", "Curvature", "%", "Visual distortion; does not remap mouse clicks", 0, 25, 100, 0.5, 1},
    {"vignette", "Vignette", "%", "Darkening toward the screen corners", 0, 100, 100, 0.5, 1},
    {"period", "Scanline period", " px", "Distance between scanlines in physical pixels", 2, 12, 1, 0.5, 1},
    {"gain", "Brightness", "%", "Brightness multiplier; 100% is unchanged", 50, 200, 100, 1, 0},
};

static float RSGetParam(RSParams p, NSUInteger i) {
    switch (i) {
        case 0: return p.scanline; case 1: return p.mask;
        case 2: return p.curvature; case 3: return p.vignette;
        case 4: return p.period; case 5: return p.gain;
        default: return 0;
    }
}
static void RSSetParam(RSParams *p, NSUInteger i, float value) {
    switch (i) {
        case 0: p->scanline = value; break; case 1: p->mask = value; break;
        case 2: p->curvature = value; break; case 3: p->vignette = value; break;
        case 4: p->period = value; break; case 5: p->gain = value; break;
        default: break;
    }
}
static NSArray<NSString *> *RSEffectNames(void) {
    return @[@"Soft CRT", @"Classic CRT", @"Scanlines only", @"Curved CRT",
             @"Passthrough", @"Custom"];
}
static NSScreen *RSMainDisplay(void) {
    CGDirectDisplayID displayID = CGMainDisplayID();
    for (NSScreen *screen in NSScreen.screens) {
        if ([screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == displayID)
            return screen;
    }
    return nil;
}
static float RSBackingScale(void) {
    NSScreen *screen = RSMainDisplay();
    return screen ? (float)screen.backingScaleFactor : 2.0f;
}

typedef NS_ENUM(NSInteger, RSState) { RSOff, RSStarting, RSRunning, RSStopping };

@interface RSApp : NSObject <NSApplicationDelegate, SCStreamDelegate>
@property (nonatomic, strong) NSStatusItem *statusItem;
@property (nonatomic, strong) NSMenuItem *statusLine;
@property (nonatomic, strong) NSMenuItem *toggleItem;
@property (nonatomic, strong) NSArray<NSMenuItem *> *effectItems;
@property (nonatomic, strong) NSWindow *overlay;
@property (nonatomic, strong) RSFrameSink *sink;
@property (nonatomic, strong) SCStream *stream;
@property (nonatomic) RSState state;
@property (nonatomic) NSUInteger generation;
@property (nonatomic) BOOL hasRendered;
@property (nonatomic) uint32_t effect;
@property (nonatomic) RSParams params;
@property (nonatomic) RSParams customParams;
@property (nonatomic, strong) NSPanel *settingsPanel;
@property (nonatomic, strong) NSPopUpButton *presetPicker;
@property (nonatomic, strong) NSArray<NSSlider *> *sliders;
@property (nonatomic, strong) NSArray<NSTextField *> *valueLabels;
- (void)startCapture;
- (void)stopWithStatus:(NSString *)message;
@end

@implementation RSApp

- (NSMenuItem *)item:(NSString *)title action:(SEL)action {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:@""];
    item.target = self;
    return item;
}

- (void)refreshMenu:(NSString *)message {
    self.statusLine.title = message;
    self.statusItem.button.toolTip = [@"retroscr: " stringByAppendingString:message];
    switch (self.state) {
        case RSOff:
            self.toggleItem.title = @"Enable overlay";
            self.toggleItem.enabled = YES;
            self.statusItem.button.title = @"RS";
            break;
        case RSStarting:
            self.toggleItem.title = @"Starting...";
            self.toggleItem.enabled = NO;
            self.statusItem.button.title = @"RS...";
            break;
        case RSRunning:
            self.toggleItem.title = @"Disable overlay";
            self.toggleItem.enabled = YES;
            self.statusItem.button.title = @"RS On";
            break;
        case RSStopping:
            self.toggleItem.title = @"Stopping...";
            self.toggleItem.enabled = NO;
            self.statusItem.button.title = @"RS...";
            break;
    }
    for (NSMenuItem *item in self.effectItems) {
        item.state = item.tag == (NSInteger)self.effect ? NSControlStateValueOn : NSControlStateValueOff;
    }
}

- (void)loadSettings {
    RSParams custom = rs_preset_params(0, RSBackingScale());
    NSDictionary *stored = [[NSUserDefaults standardUserDefaults] dictionaryForKey:RSSettingsKey];
    id selected = stored[@"preset"];
    NSInteger effect = [selected isKindOfClass:NSNumber.class] ? [selected integerValue] : 0;
    self.effect = effect >= 0 && effect <= RSCustom ? (uint32_t)effect : 0;
    id values = stored[@"custom"];
    if ([values isKindOfClass:NSDictionary.class]) {
        for (NSUInteger i = 0; i < RSParamCount; i++) {
            id value = values[@(kSpecs[i].key)];
            if ([value isKindOfClass:NSNumber.class]) RSSetParam(&custom, i, [value floatValue]);
        }
    }
    self.customParams = rs_sanitize_params(custom);
    self.params = self.effect == RSCustom ? self.customParams : rs_preset_params(self.effect, RSBackingScale());
}

- (void)saveSettings {
    NSMutableDictionary *custom = [NSMutableDictionary dictionary];
    RSParams params = self.customParams;
    for (NSUInteger i = 0; i < RSParamCount; i++) custom[@(kSpecs[i].key)] = @(RSGetParam(params, i));
    [[NSUserDefaults standardUserDefaults] setObject:@{@"preset": @(self.effect), @"custom": custom}
                                             forKey:RSSettingsKey];
}

- (void)syncSettingsUI {
    [self.presetPicker selectItemAtIndex:(NSInteger)self.effect];
    RSParams params = self.params;
    for (NSUInteger i = 0; i < self.sliders.count; i++) {
        const RSParamSpec *spec = &kSpecs[i];
        double value = RSGetParam(params, i) * spec->scale;
        self.sliders[i].doubleValue = value;
        self.valueLabels[i].stringValue = [NSString stringWithFormat:@"%.*f%s", spec->decimals, value, spec->suffix];
    }
}

- (void)applySettings {
    self.params = rs_sanitize_params(self.params);
    self.sink.params = self.params;
    [self.sink redraw];
    [self syncSettingsUI];
    [self refreshMenu:self.statusLine.title];
    [self saveSettings];
}

- (void)chooseEffect:(uint32_t)effect {
    if (effect > RSCustom) return;
    self.effect = effect;
    self.params = effect == RSCustom ? self.customParams : rs_preset_params(effect, RSBackingScale());
    [self applySettings];
}

- (void)presetChanged:(NSPopUpButton *)sender {
    if (sender.indexOfSelectedItem >= 0) [self chooseEffect:(uint32_t)sender.indexOfSelectedItem];
}

- (void)sliderChanged:(NSSlider *)sender {
    if (sender.tag < 0 || sender.tag >= RSParamCount) return;
    NSUInteger i = (NSUInteger)sender.tag;
    const RSParamSpec *spec = &kSpecs[i];
    double value = round(sender.doubleValue / spec->step) * spec->step;
    RSParams params = self.params;
    RSSetParam(&params, i, (float)(value / spec->scale));
    self.customParams = rs_sanitize_params(params);
    self.effect = RSCustom;
    self.params = self.customParams;
    [self applySettings];
}

- (void)resetSettings:(id)sender {
    (void)sender;
    self.customParams = rs_preset_params(0, RSBackingScale());
    [self chooseEffect:0];
}

- (void)closeSettings:(id)sender {
    (void)sender;
    [self.settingsPanel orderOut:nil];
}

- (void)buildSettingsPanel {
    if (self.settingsPanel) return;
    const CGFloat width = 520, height = 354;
    NSPanel *panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, width, height)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
        backing:NSBackingStoreBuffered defer:NO];
    panel.title = @"retroscr Settings";
    panel.releasedWhenClosed = NO;
    panel.hidesOnDeactivate = NO;
    panel.floatingPanel = YES;
    panel.level = NSFloatingWindowLevel + 1; // Keep controls above the desktop shader.
    panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
    panel.sharingType = NSWindowSharingNone; // Best effort; SCK uses its explicit filter below.
    NSView *view = panel.contentView;
    NSTextField *presetLabel = [NSTextField labelWithString:@"Preset"];
    presetLabel.frame = NSMakeRect(24, 308, 130, 22);
    presetLabel.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
    [view addSubview:presetLabel];
    NSPopUpButton *picker = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(160, 305, 336, 28) pullsDown:NO];
    [picker addItemsWithTitles:RSEffectNames()];
    picker.target = self;
    picker.action = @selector(presetChanged:);
    [view addSubview:picker];
    self.presetPicker = picker;
    NSMutableArray<NSSlider *> *sliders = [NSMutableArray array];
    NSMutableArray<NSTextField *> *labels = [NSMutableArray array];
    for (NSUInteger i = 0; i < RSParamCount; i++) {
        const RSParamSpec *spec = &kSpecs[i];
        CGFloat y = 259 - i * 34;
        NSString *name = @(spec->label);
        NSTextField *label = [NSTextField labelWithString:name];
        label.frame = NSMakeRect(24, y + 2, 135, 20);
        [view addSubview:label];
        NSSlider *slider = [NSSlider sliderWithValue:spec->minimum minValue:spec->minimum
            maxValue:spec->maximum target:self action:@selector(sliderChanged:)];
        slider.frame = NSMakeRect(160, y, 252, 24);
        slider.tag = (NSInteger)i;
        slider.continuous = YES;
        slider.toolTip = @(spec->help);
        [slider setAccessibilityLabel:name];
        [view addSubview:slider];
        [sliders addObject:slider];
        NSTextField *value = [NSTextField labelWithString:@""];
        value.frame = NSMakeRect(420, y + 2, 76, 20);
        value.alignment = NSTextAlignmentRight;
        value.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
        value.textColor = NSColor.secondaryLabelColor;
        [view addSubview:value];
        [labels addObject:value];
    }
    self.sliders = sliders;
    self.valueLabels = labels;
    NSTextField *help = [NSTextField labelWithString:@"Changes apply immediately and are saved. Curvature distorts click alignment."];
    help.frame = NSMakeRect(24, 56, 472, 18);
    help.font = [NSFont systemFontOfSize:11];
    help.textColor = NSColor.secondaryLabelColor;
    [view addSubview:help];
    NSButton *reset = [NSButton buttonWithTitle:@"Restore Defaults" target:self action:@selector(resetSettings:)];
    reset.bezelStyle = NSBezelStyleRounded;
    reset.frame = NSMakeRect(24, 13, 150, 32);
    [view addSubview:reset];
    NSButton *done = [NSButton buttonWithTitle:@"Done" target:self action:@selector(closeSettings:)];
    done.bezelStyle = NSBezelStyleRounded;
    done.frame = NSMakeRect(406, 13, 90, 32);
    done.keyEquivalent = @"\r";
    [view addSubview:done];
    self.settingsPanel = panel;
    [panel center];
    [self syncSettingsUI];
}

- (void)openSettings:(id)sender {
    (void)sender;
    [self buildSettingsPanel];
    [self syncSettingsUI];
    [NSApp activateIgnoringOtherApps:YES];
    [self.settingsPanel makeKeyAndOrderFront:nil];
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    [self loadSettings];
    [self buildSettingsPanel];
    self.state = RSOff;
    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"retroscr"];
    menu.autoenablesItems = NO;
    self.statusLine = [self item:@"retroscr" action:NULL];
    self.statusLine.enabled = NO;
    [menu addItem:self.statusLine];
    self.toggleItem = [self item:@"Enable overlay" action:@selector(toggle:)];
    [menu addItem:self.toggleItem];
    [menu addItem:[NSMenuItem separatorItem]];
    NSMutableArray<NSMenuItem *> *effects = [NSMutableArray array];
    NSArray<NSString *> *names = RSEffectNames();
    for (NSUInteger index = 0; index < names.count; index++) {
        NSMenuItem *item = [self item:names[index] action:@selector(selectEffect:)];
        item.tag = (NSInteger)index;
        [effects addObject:item];
        [menu addItem:item];
    }
    self.effectItems = effects;
    [menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *settings = [self item:@"Settings..." action:@selector(openSettings:)];
    settings.keyEquivalent = @",";
    [menu addItem:settings];
    [menu addItem:[self item:@"Screen Recording Settings..." action:@selector(openPrivacy:)]];
    NSMenuItem *quit = [self item:@"Quit retroscr" action:@selector(quit:)];
    quit.keyEquivalent = @"q";
    [menu addItem:quit];
    self.statusItem.menu = menu;
    [self refreshMenu:@"Overlay disabled"];

    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(screenChanged:)
        name:NSApplicationDidChangeScreenParametersNotification object:nil];
    [[[NSWorkspace sharedWorkspace] notificationCenter] addObserver:self selector:@selector(screenChanged:)
        name:NSWorkspaceWillSleepNotification object:nil];
    [[[NSWorkspace sharedWorkspace] notificationCenter] addObserver:self selector:@selector(screenChanged:)
        name:NSWorkspaceSessionDidResignActiveNotification object:nil];

    // Launching the app explicitly enables the effect. Menu remains usable if
    // permission is denied. No Accessibility permission is requested.
    dispatch_async(dispatch_get_main_queue(), ^{ [self startCapture]; });
}

- (void)toggle:(id)sender {
    (void)sender;
    if (self.state == RSOff) [self startCapture];
    else if (self.state == RSRunning) [self stopWithStatus:@"Overlay disabled"];
}

- (void)selectEffect:(NSMenuItem *)sender {
    [self chooseEffect:(uint32_t)sender.tag];
}

- (void)openPrivacy:(id)sender {
    (void)sender;
    NSURL *url = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"];
    [[NSWorkspace sharedWorkspace] openURL:url];
}

- (void)quit:(id)sender {
    (void)sender;
    [NSApp terminate:nil];
}

- (void)screenChanged:(NSNotification *)note {
    (void)note;
    // These notifications normally arrive on the main thread; marshal anyway.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.state == RSRunning || self.state == RSStarting) {
            [self stopWithStatus:@"Display/session changed. Enable again."];
        }
    });
}

- (void)startCapture {
    if (self.state != RSOff) return;
    if (!CGPreflightScreenCaptureAccess() && !CGRequestScreenCaptureAccess()) {
        [self refreshMenu:@"Screen recording permission required"];
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"retroscr needs Screen Recording permission";
        alert.informativeText = @"Allow retroscr in System Settings > Privacy & Security > Screen & System Audio Recording (Screen Recording on older macOS), then quit and reopen the app.";
        [alert addButtonWithTitle:@"Open Settings"];
        [alert addButtonWithTitle:@"Later"];
        if ([alert runModal] == NSAlertFirstButtonReturn) [self openPrivacy:nil];
        return;
    }

    self.state = RSStarting;
    self.hasRendered = NO;
    NSUInteger token = ++self.generation;
    [self refreshMenu:@"Starting screen capture..."];

    CGDirectDisplayID displayID = CGMainDisplayID();
    NSScreen *screen = RSMainDisplay();
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (!screen || !device) {
        [self stopWithStatus:@"No main display or Metal device available"];
        return;
    }

    NSRect frame = screen.frame;
    CGFloat scale = screen.backingScaleFactor;
    if (self.effect != RSCustom) self.params = rs_preset_params(self.effect, (float)scale);
    [self syncSettingsUI];
    size_t width = (size_t)llround(frame.size.width * scale);
    size_t height = (size_t)llround(frame.size.height * scale);
    if (!width || !height) { [self stopWithStatus:@"Invalid display size"]; return; }

    // Create a nearly invisible, click-through window before enumerating SCK
    // content. That makes the window discoverable for exclusion without a flash.
    NSWindow *window = [[NSWindow alloc] initWithContentRect:frame
        styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO screen:screen];
    [window setFrame:frame display:NO];
    window.releasedWhenClosed = NO;
    window.level = NSFloatingWindowLevel;
    window.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
        NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorIgnoresCycle;
    window.ignoresMouseEvents = YES;
    window.hidesOnDeactivate = NO;
    window.hasShadow = NO;
    window.opaque = YES;
    window.backgroundColor = NSColor.blackColor;
    window.alphaValue = 0.01;
    window.title = @"retroscr overlay";

    CAMetalLayer *layer = [CAMetalLayer layer];
    layer.device = device;
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    layer.framebufferOnly = YES;
    layer.opaque = YES;
    layer.contentsScale = scale;
    layer.drawableSize = CGSizeMake(width, height);
    layer.maximumDrawableCount = 3;
    layer.allowsNextDrawableTimeout = YES;
    layer.displaySyncEnabled = YES;
    CGColorSpaceRef colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (colorSpace) { layer.colorspace = colorSpace; CGColorSpaceRelease(colorSpace); }
    NSView *view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, frame.size.width, frame.size.height)];
    layer.frame = view.bounds;
    // For a layer-hosting view, assign the custom layer before wantsLayer.
    view.layer = layer;
    view.wantsLayer = YES;
    window.contentView = view;
    self.overlay = window;
    [window orderFrontRegardless];

    RSFrameSink *sink = [[RSFrameSink alloc] initWithDevice:device layer:layer];
    if (!sink) { [self stopWithStatus:@"Unable to initialize Metal renderer"]; return; }
    sink.params = self.params;
    self.sink = sink;
    __weak typeof(self) weakSelf = self;
    sink.visibilityChanged = ^(BOOL visible) {
        RSApp *app = weakSelf;
        if (app && app.generation == token && (app.state == RSStarting || app.state == RSRunning)) {
            if (visible) app.hasRendered = YES;
            app.overlay.alphaValue = visible ? 1.0 : 0.01;
        }
    };
    sink.failed = ^(NSString *message) {
        RSApp *app = weakSelf;
        if (app && app.generation == token) [app stopWithStatus:message];
    };

    // Fail closed if SCK never starts or the layer never receives a drawable.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        RSApp *app = weakSelf;
        if (app && app.generation == token &&
            (app.state == RSStarting || (app.state == RSRunning && !app.hasRendered))) {
            [app stopWithStatus:@"No first frame received. Enable again or check permissions."];
        }
    });

    // Capture the desktop including Finder/Dock; explicitly exclude our own
    // process. Never fall back to capturing an unfiltered display.
    [SCShareableContent getShareableContentExcludingDesktopWindows:NO onScreenWindowsOnly:NO
        completionHandler:^(SCShareableContent *content, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            RSApp *app = weakSelf;
            if (!app || app.generation != token || app.state != RSStarting) return;
            if (error || !content) {
                [app stopWithStatus:error.localizedDescription ?: @"Unable to enumerate displays"];
                return;
            }
            SCDisplay *display = nil;
            for (SCDisplay *candidate in content.displays) {
                if (candidate.displayID == displayID) { display = candidate; break; }
            }
            if (!display) { [app stopWithStatus:@"Main display not found by ScreenCaptureKit"]; return; }

            NSMutableArray<SCRunningApplication *> *excludedApps = [NSMutableArray array];
            for (SCRunningApplication *candidate in content.applications) {
                if (candidate.processID == getpid()) [excludedApps addObject:candidate];
            }
            SCContentFilter *filter = nil;
            if (excludedApps.count) {
                filter = [[SCContentFilter alloc] initWithDisplay:display
                    excludingApplications:excludedApps exceptingWindows:@[]];
            } else {
                // Accessory apps may be absent from the application list. Match
                // the real overlay window ID rather than guessing by title.
                NSMutableArray<SCWindow *> *excludedWindows = [NSMutableArray array];
                BOOL excludedOverlay = NO;
                for (SCWindow *candidate in content.windows) {
                    BOOL isOverlay = candidate.windowID == (CGWindowID)app.overlay.windowNumber;
                    BOOL isSettings = candidate.windowID == (CGWindowID)app.settingsPanel.windowNumber;
                    if (isOverlay) excludedOverlay = YES;
                    if (isOverlay || isSettings || candidate.owningApplication.processID == getpid()) {
                        [excludedWindows addObject:candidate];
                    }
                }
                if (!excludedOverlay) {
                    [app stopWithStatus:@"Cannot exclude own window; capture refused"];
                    return;
                }
                filter = [[SCContentFilter alloc] initWithDisplay:display excludingWindows:excludedWindows];
            }

            SCStreamConfiguration *config = [[SCStreamConfiguration alloc] init];
            config.width = width;
            config.height = height;
            config.pixelFormat = kCVPixelFormatType_32BGRA;
            config.colorSpaceName = kCGColorSpaceSRGB;
            config.minimumFrameInterval = CMTimeMake(1, 60);
            config.queueDepth = 4;
            config.showsCursor = NO; // Actual system cursor remains sharp/live.
            config.capturesAudio = NO;
            SCStream *stream = [[SCStream alloc] initWithFilter:filter configuration:config delegate:app];
            NSError *outputError = nil;
            if (![stream addStreamOutput:sink type:SCStreamOutputTypeScreen
                      sampleHandlerQueue:sink.queue error:&outputError]) {
                [app stopWithStatus:outputError.localizedDescription ?: @"Unable to add screen output"];
                return;
            }
            app.stream = stream;
            [stream startCaptureWithCompletionHandler:^(NSError *startError) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    RSApp *current = weakSelf;
                    if (!current || current.generation != token || current.state != RSStarting) {
                        // A display change may have canceled this asynchronous start.
                        if (!startError) [stream stopCaptureWithCompletionHandler:^(NSError *lateError) {
                            (void)lateError;
                        }];
                        return;
                    }
                    if (startError) {
                        [current stopWithStatus:startError.localizedDescription];
                        return;
                    }
                    current.state = RSRunning;
                    [current refreshMenu:@"Main display / up to 60 FPS"];
                });
            }];
        });
    }];
}

- (void)stopWithStatus:(NSString *)message {
    // Invalidate outstanding asynchronous start/visibility callbacks first.
    NSUInteger token = ++self.generation;
    RSFrameSink *sink = self.sink;
    SCStream *stream = self.stream;
    sink.active = NO;
    [self.overlay orderOut:nil];
    self.overlay = nil;
    self.sink = nil;
    self.stream = nil;
    if (!stream) {
        self.state = RSOff;
        [self refreshMenu:message];
        NSLog(@"retroscr: %@", message);
        return;
    }
    self.state = RSStopping;
    [self refreshMenu:@"Stopping screen capture..."];
    [stream stopCaptureWithCompletionHandler:^(NSError *error) {
        if (error) NSLog(@"retroscr stop: %@", error.localizedDescription);
        NSError *removeError = nil;
        if (sink) [stream removeStreamOutput:sink type:SCStreamOutputTypeScreen error:&removeError];
        // Keep stream and sink alive until the asynchronous stop finishes.
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.generation == token) {
                self.state = RSOff;
                [self refreshMenu:message];
                NSLog(@"retroscr: %@", message);
            }
        });
    }];
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.stream == stream) [self stopWithStatus:error.localizedDescription ?: @"Capture stopped"];
    });
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    (void)notification;
    self.generation++;
    self.sink.active = NO;
    [self.overlay orderOut:nil];
    // Process teardown also closes the SCK session. Never block the main loop
    // waiting on a callback during termination.
    [self.stream stopCaptureWithCompletionHandler:^(NSError *error) { (void)error; }];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [[[NSWorkspace sharedWorkspace] notificationCenter] removeObserver:self];
}
@end

int32_t rs_run(void) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        // NSApplication.delegate is weak; hold it for the lifetime of run().
        __attribute__((objc_precise_lifetime)) RSApp *delegate = [[RSApp alloc] init];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
