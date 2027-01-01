// Flake Client: visual-only overlay mod for iOS (Metal).
#import <UIKit/UIKit.h>
#import <QuartzCore/CAMetalLayer.h>
#import <Metal/Metal.h>
#import <ReplayKit/ReplayKit.h>
#import <objc/runtime.h>
#include <stdatomic.h>

static atomic_int gFrames;
static BOOL gUnlock, gBlur;
static float gBlurAmount = 0.35f, gZoom = 2.0f;
static __weak CAMetalLayer *gLayer;

static void Swizzle(Class c, SEL sel, id (^make)(IMP orig)) {
    Method m = class_getInstanceMethod(c, sel);
    if (!m) return;
    IMP orig = method_getImplementation(m);
    IMP repl = imp_implementationWithBlock(make(orig));
    if (!class_addMethod(c, sel, repl, method_getTypeEncoding(m)))
        method_setImplementation(m, repl);
}

#pragma mark - Motion blur (blend the previous frame over the new one)
static id<MTLRenderPipelineState> gPipe;
static id<MTLTexture> gHistory;
static BOOL gHasHistory;

static NSString *const kShader = @
"#include <metal_stdlib>\nusing namespace metal;"
"struct V{float4 p [[position]];float2 uv;};"
"vertex V vs(uint i [[vertex_id]]){float2 u=float2((i<<1)&2,i&2);"
"V o;o.p=float4(u*float2(2,-2)+float2(-1,1),0,1);o.uv=u;return o;}"
"fragment float4 fs(V in [[stage_in]],texture2d<float> t [[texture(0)]],constant float &a [[buffer(0)]]){"
"constexpr sampler s;return float4(t.sample(s,in.uv).rgb,a);}";

static BOOL PrepareBlur(id<MTLTexture> t) {
    if (gHistory && gHistory.width == t.width && gHistory.height == t.height &&
        gHistory.pixelFormat == t.pixelFormat) return gPipe != nil;
    id<MTLDevice> dev = t.device;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:t.pixelFormat
        width:t.width height:t.height mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = MTLTextureUsageShaderRead;
    gHistory = [dev newTextureWithDescriptor:d];
    gHasHistory = NO;
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:kShader options:nil error:&err];
    if (!lib) { NSLog(@"[FlakeClient] %@", err); return NO; }
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    p.vertexFunction = [lib newFunctionWithName:@"vs"];
    p.fragmentFunction = [lib newFunctionWithName:@"fs"];
    MTLRenderPipelineColorAttachmentDescriptor *c = p.colorAttachments[0];
    c.pixelFormat = t.pixelFormat;
    c.blendingEnabled = YES;
    c.sourceRGBBlendFactor = c.sourceAlphaBlendFactor = MTLBlendFactorSourceAlpha;
    c.destinationRGBBlendFactor = c.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    gPipe = [dev newRenderPipelineStateWithDescriptor:p error:&err];
    return gPipe != nil;
}

static void ApplyBlur(id<MTLCommandBuffer> cb, id drawable) {
    if (!gBlur) { gHasHistory = NO; return; }
    if (![drawable conformsToProtocol:@protocol(CAMetalDrawable)]) return;
    id<MTLTexture> t = [(id<CAMetalDrawable>)drawable texture];
    if (t.isFramebufferOnly || !PrepareBlur(t)) return;
    if (gHasHistory) {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = t;
        rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
        [e setRenderPipelineState:gPipe];
        [e setFragmentTexture:gHistory atIndex:0];
        [e setFragmentBytes:&gBlurAmount length:sizeof(float) atIndex:0];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [e endEncoding];
    }
    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
    [b copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
        sourceSize:MTLSizeMake(t.width, t.height, 1) toTexture:gHistory
        destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
    [b endEncoding];
    gHasHistory = YES;
}

#pragma mark - Hooks
static void InstallHooks(void) {
    Swizzle(CAMetalLayer.class, @selector(nextDrawable), ^id(IMP orig) {
        return ^id(CAMetalLayer *self_) {
            gLayer = self_;
            if (gBlur && self_.framebufferOnly) self_.framebufferOnly = NO;
            atomic_fetch_add(&gFrames, 1);
            return ((id (*)(id, SEL))orig)(self_, @selector(nextDrawable));
        };
    });

    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    Class cbc = [[[dev newCommandQueue] commandBuffer] class];
    SEL s1 = @selector(presentDrawable:);
    Swizzle(cbc, s1, ^id(IMP orig) {
        return ^(id self_, id d) { ApplyBlur(self_, d); ((void (*)(id, SEL, id))orig)(self_, s1, d); };
    });
    SEL s2 = @selector(presentDrawable:atTime:);
    Swizzle(cbc, s2, ^id(IMP orig) {
        return ^(id self_, id d, CFTimeInterval x) { ApplyBlur(self_, d); ((void (*)(id, SEL, id, CFTimeInterval))orig)(self_, s2, d, x); };
    });
    SEL s3 = @selector(presentDrawable:afterMinimumDuration:);
    Swizzle(cbc, s3, ^id(IMP orig) {
        return ^(id self_, id d, CFTimeInterval x) {
            ApplyBlur(self_, d);
            ((void (*)(id, SEL, id, CFTimeInterval))orig)(self_, s3, d, gUnlock ? 0 : x);
        };
    });

    SEL fps = @selector(setPreferredFramesPerSecond:);
    Swizzle(CADisplayLink.class, fps, ^id(IMP orig) {
        return ^(id self_, NSInteger v) {
            ((void (*)(id, SEL, NSInteger))orig)(self_, fps, gUnlock ? UIScreen.mainScreen.maximumFramesPerSecond : v);
        };
    });
    if (@available(iOS 15.0, *)) {
        SEL range = @selector(setPreferredFrameRateRange:);
        Swizzle(CADisplayLink.class, range, ^id(IMP orig) {
            return ^(id self_, CAFrameRateRange r) {
                float max = UIScreen.mainScreen.maximumFramesPerSecond;
                if (gUnlock) r = CAFrameRateRangeMake(max, max, max);
                ((void (*)(id, SEL, CAFrameRateRange))orig)(self_, range, r);
            };
        });
    }
}

static NSMutableArray<CADisplayLink *> *gLinks;

static void HookLinkCreation(void) {
    gLinks = [NSMutableArray new];
    SEL add = @selector(addToRunLoop:forMode:);
    Swizzle(CADisplayLink.class, add, ^id(IMP orig) {
        return ^(CADisplayLink *self_, NSRunLoop *l, NSRunLoopMode m) {
            @synchronized (gLinks) { if (![gLinks containsObject:self_]) [gLinks addObject:self_]; }
            ((void (*)(id, SEL, id, id))orig)(self_, add, l, m);
        };
    });
}

#pragma mark - UI
@interface FlakeHUD : NSObject <RPPreviewViewControllerDelegate>
@property UIButton *toggle, *zoomButton, *recordButton;
@property UILabel *fpsLabel, *crosshair;
@property UIView *panel;
@property BOOL zoomed;
@property CFTimeInterval last;
@end

@implementation FlakeHUD
- (UIWindow *)window {
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes)
        if ([s isKindOfClass:UIWindowScene.class])
            for (UIWindow *w in ((UIWindowScene *)s).windows)
                if (w.isKeyWindow) return w;
    return nil;
}
- (UIButton *)button:(NSString *)title action:(SEL)a {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    b.backgroundColor = [UIColor colorWithWhite:0 alpha:0.5];
    b.layer.cornerRadius = 8;
    [b addTarget:self action:a forControlEvents:UIControlEventTouchUpInside];
    return b;
}
- (UIStackView *)row:(NSString *)title control:(UIView *)c {
    UILabel *l = [UILabel new];
    l.text = title; l.textColor = UIColor.whiteColor;
    UIStackView *r = [[UIStackView alloc] initWithArrangedSubviews:@[l, c]];
    r.spacing = 10;
    return r;
}
- (UISwitch *)sw:(SEL)a on:(BOOL)on {
    UISwitch *s = [UISwitch new]; s.on = on;
    [s addTarget:self action:a forControlEvents:UIControlEventValueChanged];
    return s;
}
- (UISlider *)slider:(SEL)a min:(float)lo max:(float)hi value:(float)v {
    UISlider *s = [UISlider new];
    s.minimumValue = lo; s.maximumValue = hi; s.value = v;
    [s.widthAnchor constraintEqualToConstant:140].active = YES;
    [s addTarget:self action:a forControlEvents:UIControlEventValueChanged];
    return s;
}
- (void)start {
    UIWindow *w = [self window];
    if (!w) { [self performSelector:@selector(start) withObject:nil afterDelay:1]; return; }

    _toggle = [self button:@"FLAKE" action:@selector(togglePanel)];
    _zoomButton = [self button:@"ZOOM" action:@selector(toggleZoom)];
    _fpsLabel = [UILabel new];
    _fpsLabel.textColor = UIColor.greenColor;
    _fpsLabel.font = [UIFont monospacedDigitSystemFontOfSize:14 weight:UIFontWeightBold];
    _crosshair = [UILabel new];
    _crosshair.text = @"+"; _crosshair.textColor = UIColor.cyanColor;
    _crosshair.textAlignment = NSTextAlignmentCenter;
    _crosshair.font = [UIFont systemFontOfSize:24];
    _crosshair.hidden = YES;

    _recordButton = [self button:@"Start recording" action:@selector(record)];
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self row:@"FPS counter" control:[self sw:@selector(setCounter:) on:YES]],
        [self row:@"FPS unlock" control:[self sw:@selector(setUnlock:) on:NO]],
        [self row:@"Motion blur" control:[self sw:@selector(setBlur:) on:NO]],
        [self row:@"Blur strength" control:[self slider:@selector(setAmount:) min:0.1 max:0.7 value:gBlurAmount]],
        [self row:@"Zoom level" control:[self slider:@selector(setLevel:) min:1.25 max:5 value:gZoom]],
        [self row:@"Crosshair" control:[self sw:@selector(setCross:) on:NO]],
        _recordButton]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 8;
    stack.translatesAutoresizingMaskIntoConstraints = NO;

    UIScrollView *scroll = [UIScrollView new];
    scroll.backgroundColor = [UIColor colorWithWhite:0.1 alpha:0.92];
    scroll.layer.cornerRadius = 12;
    scroll.hidden = YES;
    [scroll addSubview:stack];
    UILayoutGuide *g = scroll.contentLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:g.topAnchor constant:12],
        [stack.bottomAnchor constraintEqualToAnchor:g.bottomAnchor constant:-12],
        [stack.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:12],
        [stack.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-12]]];
    _panel = scroll;

    for (UIView *v in @[_crosshair, _fpsLabel, _toggle, _zoomButton, _panel]) [w addSubview:v];
    _last = CACurrentMediaTime();
    [NSTimer scheduledTimerWithTimeInterval:0.5 target:self selector:@selector(tick) userInfo:nil repeats:YES];
    [self tick];
}
- (void)tick {
    UIWindow *w = [self window];
    if (!w) return;
    CFTimeInterval now = CACurrentMediaTime(), dt = now - _last;
    int n = atomic_exchange(&gFrames, 0);
    if (dt > 0.1) _fpsLabel.text = [NSString stringWithFormat:@"%.0f FPS", n / dt];
    _last = now;
    UIEdgeInsets s = w.safeAreaInsets;
    CGFloat W = w.bounds.size.width, H = w.bounds.size.height;
    _toggle.frame = CGRectMake(s.left + 8, s.top + 60, 64, 32);
    _fpsLabel.frame = CGRectMake(s.left + 80, s.top + 60, 90, 32);
    _zoomButton.frame = CGRectMake(W - s.right - 72, H * 0.35, 64, 40);
    _crosshair.frame = CGRectMake(W/2 - 15, H/2 - 15, 30, 30);
    _panel.frame = CGRectMake(s.left + 8, s.top + 98, 280, MIN(340, H - s.top - 106));
    for (UIView *v in @[_crosshair, _fpsLabel, _toggle, _zoomButton, _panel]) [w addSubview:v];
}
- (void)togglePanel { _panel.hidden = !_panel.hidden; }
- (void)applyZoom {
    id v = gLayer.delegate;
    if (![v isKindOfClass:UIView.class]) return;
    CGFloat z = _zoomed ? gZoom : 1;
    [UIView animateWithDuration:0.12 animations:^{ ((UIView *)v).transform = CGAffineTransformMakeScale(z, z); }];
}
- (void)toggleZoom { _zoomed = !_zoomed; [self applyZoom]; }
- (void)setLevel:(UISlider *)s { gZoom = s.value; [self applyZoom]; }
- (void)setCounter:(UISwitch *)s { _fpsLabel.alpha = s.on; }
- (void)setBlur:(UISwitch *)s { gBlur = s.on; }
- (void)setAmount:(UISlider *)s { gBlurAmount = s.value; }
- (void)setCross:(UISwitch *)s { _crosshair.hidden = !s.on; }
- (void)setUnlock:(UISwitch *)s {
    gUnlock = s.on;
    NSArray *links;
    @synchronized (gLinks) { links = [gLinks copy]; }
    // Turning off restores the usual 60.
    for (CADisplayLink *l in links) {
        if (@available(iOS 15.0, *)) l.preferredFrameRateRange = CAFrameRateRangeMake(60, 60, 60);
        else l.preferredFramesPerSecond = 60;
    }
}
- (void)record {
    RPScreenRecorder *r = RPScreenRecorder.sharedRecorder;
    if (!r.isRecording) {
        [r startRecordingWithHandler:^(NSError *e) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!e) [self.recordButton setTitle:@"Stop and save" forState:UIControlStateNormal];
            });
        }];
    } else {
        [r stopRecordingWithHandler:^(RPPreviewViewController *p, NSError *e) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self.recordButton setTitle:@"Start recording" forState:UIControlStateNormal];
                if (!p) return;
                p.previewControllerDelegate = self;
                p.modalPresentationStyle = UIModalPresentationFullScreen;
                [[self window].rootViewController presentViewController:p animated:YES completion:nil];
            });
        }];
    }
}
- (void)previewControllerDidFinish:(RPPreviewViewController *)p {
    [p dismissViewControllerAnimated:YES completion:nil];
}
@end

__attribute__((constructor)) static void FlakeClientInit(void) {
    HookLinkCreation();
    InstallHooks();
    static FlakeHUD *hud;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        hud = [FlakeHUD new];
        [hud start];
    });
}
