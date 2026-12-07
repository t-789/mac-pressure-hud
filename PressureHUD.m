// PressureHUD — 贴边温度计：收起时显示内存压力/CPU/GPU 中的最大值，悬浮展开完整面板
//
// 数据来源（全部无特权、无 TCC 授权）：
//   内存压力  = 100 - sysctl("kern.memorystatus_level")        ← 内核口径的可用内存百分比
//   压力状态  = sysctl("kern.memorystatus_vm_pressure_level")   ← 1 正常 / 2 警告 / 4 紧急
//   CPU       = host_statistics(HOST_CPU_LOAD_INFO) 差值
//   GPU       = IOKit IOAccelerator → PerformanceStatistics["Device Utilization %"]
//
// 编译: ./build.sh

#import <Cocoa/Cocoa.h>
#import <mach/mach.h>
#import <mach/mach_host.h>
#import <sys/sysctl.h>
#import <IOKit/IOKitLib.h>

#pragma mark - 采样

typedef struct {
    double pressurePct;    // 0-100   内存压力
    int    pressureLevel;  // 1/2/4
    int    availPct;
    double usedGB;
    double totalGB;
    double compressedGB;
    double swapGB;
    double cpuPct;         // 0-100 全核
    double gpuPct;         // -1 表示读不到
    double gpuMemGB;
} Sample;

static int sysctl_int(const char *name) {
    int32_t v = 0; size_t sz = sizeof(v);
    return sysctlbyname(name, &v, &sz, NULL, 0) == 0 ? (int)v : -1;
}

static double readGPUPct(double *memGB) {
    double pct = -1; *memGB = 0;
    io_iterator_t it;
    if (IOServiceGetMatchingServices(kIOMainPortDefault,
                                     IOServiceMatching("IOAccelerator"), &it) != KERN_SUCCESS)
        return -1;
    io_object_t svc;
    while ((svc = IOIteratorNext(it))) {
        CFMutableDictionaryRef props = NULL;
        if (IORegistryEntryCreateCFProperties(svc, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS && props) {
            CFDictionaryRef perf = CFDictionaryGetValue(props, CFSTR("PerformanceStatistics"));
            if (perf) {
                CFNumberRef n = CFDictionaryGetValue(perf, CFSTR("Device Utilization %"));
                if (!n) n = CFDictionaryGetValue(perf, CFSTR("Renderer Utilization %")); // AMD 等降级
                CFNumberRef m = CFDictionaryGetValue(perf, CFSTR("In use system memory"));
                int p = -1; long long b = 0;
                if (n) CFNumberGetValue(n, kCFNumberIntType, &p);
                if (m) CFNumberGetValue(m, kCFNumberLongLongType, &b);
                if (n) { pct = p; *memGB = b / 1073741824.0; }
                CFRelease(props);
                if (n) break;
            }
            CFRelease(props);
        }
        IOObjectRelease(svc);
    }
    IOObjectRelease(it);
    return pct;
}

static Sample takeSample(void) {
    static host_cpu_load_info_data_t prev;
    static int primed = 0;
    Sample s = {0};

    host_cpu_load_info_data_t cur;
    mach_msg_type_number_t cnt = HOST_CPU_LOAD_INFO_COUNT;
    if (host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, (host_info_t)&cur, &cnt) == KERN_SUCCESS) {
        if (primed) {
            double du = cur.cpu_ticks[CPU_STATE_USER]   - prev.cpu_ticks[CPU_STATE_USER];
            double ds = cur.cpu_ticks[CPU_STATE_SYSTEM] - prev.cpu_ticks[CPU_STATE_SYSTEM];
            double di = cur.cpu_ticks[CPU_STATE_IDLE]   - prev.cpu_ticks[CPU_STATE_IDLE];
            double dn = cur.cpu_ticks[CPU_STATE_NICE]   - prev.cpu_ticks[CPU_STATE_NICE];
            double tot = du + ds + di + dn;
            s.cpuPct = tot > 0 ? (du + ds + dn) / tot * 100.0 : 0;
        }
        prev = cur; primed = 1;
    }

    vm_statistics64_data_t vm; mach_msg_type_number_t c2 = HOST_VM_INFO64_COUNT;
    if (host_statistics64(mach_host_self(), HOST_VM_INFO64, (host_info64_t)&vm, &c2) == KERN_SUCCESS) {
        double pg = vm_kernel_page_size / 1073741824.0;
        s.compressedGB = vm.compressor_page_count * pg;
        s.usedGB = (vm.wire_count + vm.compressor_page_count +
                    vm.internal_page_count - vm.purgeable_count) * pg;
    }
    int64_t total = 0; size_t ts = sizeof(total);
    if (sysctlbyname("hw.memsize", &total, &ts, NULL, 0) == 0)
        s.totalGB = total / 1073741824.0;

    s.pressureLevel = sysctl_int("kern.memorystatus_vm_pressure_level");
    s.availPct      = sysctl_int("kern.memorystatus_level");
    s.pressurePct   = s.availPct >= 0 ? 100.0 - s.availPct : 0;

    struct xsw_usage xu; size_t xs = sizeof(xu);
    if (sysctlbyname("vm.swapusage", &xu, &xs, NULL, 0) == 0)
        s.swapGB = xu.xsu_used / 1073741824.0;

    s.gpuPct = readGPUPct(&s.gpuMemGB);
    return s;
}

#pragma mark - 配色

static NSColor *pressureColor(double pct, int level) {
    if (level >= 4 || pct >= 88) return [NSColor colorWithSRGBRed:1.00 green:0.30 blue:0.28 alpha:1];
    if (level >= 2 || pct >= 70) return [NSColor colorWithSRGBRed:1.00 green:0.70 blue:0.18 alpha:1];
    return [NSColor colorWithSRGBRed:0.20 green:0.82 blue:0.45 alpha:1];
}
static NSColor *cpuColor(void) { return [NSColor colorWithSRGBRed:0.29 green:0.62 blue:1.00 alpha:1]; }
static NSColor *gpuColor(void) { return [NSColor colorWithSRGBRed:0.70 green:0.45 blue:1.00 alpha:1]; }

typedef enum {
    MetricMemory = 0,
    MetricCPU    = 1,
    MetricGPU    = 2
} DominantMetric;

typedef struct {
    DominantMetric metric;
    double pct;
} StripReading;

static StripReading dominantMetric(Sample s) {
    StripReading best = { MetricMemory, s.pressurePct };
    if (s.cpuPct > best.pct) {
        best.metric = MetricCPU;
        best.pct = s.cpuPct;
    }
    if (s.gpuPct >= 0 && s.gpuPct > best.pct) {
        best.metric = MetricGPU;
        best.pct = s.gpuPct;
    }
    return best;
}

static NSColor *stripColor(Sample s, DominantMetric metric) {
    switch (metric) {
        case MetricCPU:    return cpuColor();
        case MetricGPU:    return gpuColor();
        case MetricMemory:
        default:           return pressureColor(s.pressurePct, s.pressureLevel);
    }
}

#pragma mark - 常量

static const CGFloat kWExpanded = 288;   // 展开宽度
static const CGFloat kWStrip    = 42;    // 收起宽度（温度计）
static const CGFloat kH         = 96;    // 两种状态同高 —— 悬浮时鼠标不会"跑出"窗口
static const CGFloat kEdgeInset = 4;     // 离屏幕边缘的距离
static const CGFloat kPadX      = 14;

#pragma mark - 视图

@protocol HUDViewDelegate <NSObject>
- (void)hudMouseEntered;
- (void)hudMouseExited;
- (void)hudDragBegan;
- (void)hudDraggedBy:(NSPoint)delta;
- (void)hudDragEnded;
- (void)hudRightClicked:(NSEvent *)e;
@end

@interface HUDView : NSView
@property (nonatomic, weak)   id<HUDViewDelegate> delegate;
@property (nonatomic, assign) Sample sample;
@property (nonatomic, assign) BOOL hasSample;
@property (nonatomic, assign) BOOL expanded;
@property (nonatomic, assign) BOOL showDetail;
@property (nonatomic, assign) BOOL snapshotMode;
@property (nonatomic, strong) NSTrackingArea *tracker;
@end

@implementation HUDView

- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (BOOL)mouseDownCanMoveWindow { return NO; }

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (self.tracker) [self removeTrackingArea:self.tracker];
    // ActiveAlways：本 App 是 accessory，永远不会 key/active，必须用 Always
    NSTrackingAreaOptions o = NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways |
                              NSTrackingInVisibleRect;
    self.tracker = [[NSTrackingArea alloc] initWithRect:NSZeroRect options:o owner:self userInfo:nil];
    [self addTrackingArea:self.tracker];
}

- (void)mouseEntered:(NSEvent *)e { [self.delegate hudMouseEntered]; }
- (void)mouseExited:(NSEvent *)e  { [self.delegate hudMouseExited]; }

- (void)mouseDown:(NSEvent *)e    { [self.delegate hudDragBegan]; }
- (void)mouseDragged:(NSEvent *)e { [self.delegate hudDraggedBy:NSMakePoint(e.deltaX, e.deltaY)]; }
- (void)mouseUp:(NSEvent *)e      { [self.delegate hudDragEnded]; }
- (void)rightMouseDown:(NSEvent *)e { [self.delegate hudRightClicked:e]; }

- (NSString *)levelText {
    switch (_sample.pressureLevel) {
        case 1:  return @"正常";
        case 2:  return @"警告";
        case 4:  return @"紧急";
        default: return @"—";
    }
}

// ---------- 收起态：温度计 ----------
- (void)drawThermometer {
    CGFloat W = NSWidth(self.bounds), H = NSHeight(self.bounds);
    StripReading reading = dominantMetric(_sample);
    double r = _hasSample ? reading.pct / 100.0 : 0;
    r = MAX(0, MIN(1, r));
    NSColor *c = _hasSample ? stripColor(_sample, reading.metric)
                            : [NSColor colorWithCalibratedWhite:0.5 alpha:1];

    // 顶部数值
    NSString *num = _hasSample ? [NSString stringWithFormat:@"%.0f%%", reading.pct] : @"—";
    NSDictionary *nf = @{ NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightSemibold],
                          NSForegroundColorAttributeName: c };
    NSSize ns = [num sizeWithAttributes:nf];
    [num drawAtPoint:NSMakePoint((W - ns.width) / 2, 6) withAttributes:nf];

    // 管身
    CGFloat tubeW = 11;
    NSRect tube = NSMakeRect((W - tubeW) / 2, 27, tubeW, H - 27 - 9);
    NSBezierPath *tp = [NSBezierPath bezierPathWithRoundedRect:tube xRadius:tubeW / 2 yRadius:tubeW / 2];
    [[NSColor colorWithCalibratedWhite:1 alpha:0.16] setFill];
    [tp fill];

    // 水银柱：从底部往上
    [NSGraphicsContext saveGraphicsState];
    [tp addClip];
    CGFloat fh = tube.size.height * r;
    if (fh > 0) {
        NSRect fr = NSMakeRect(tube.origin.x, NSMaxY(tube) - fh, tube.size.width, fh);
        [c setFill];
        NSRectFill(fr);
    }
    [NSGraphicsContext restoreGraphicsState];

    // 刻度线：70% / 88% 两个告警阈值
    [[NSColor colorWithCalibratedWhite:1 alpha:0.35] setStroke];
    for (NSNumber *mark in @[@0.70, @0.88]) {
        CGFloat y = NSMaxY(tube) - tube.size.height * [mark doubleValue];
        NSBezierPath *l = [NSBezierPath bezierPath];
        l.lineWidth = 1;
        [l moveToPoint:NSMakePoint(NSMinX(tube) - 3.5, y)];
        [l lineToPoint:NSMakePoint(NSMaxX(tube) + 3.5, y)];
        [l stroke];
    }
}

// ---------- 展开态：三列读数 ----------
- (void)drawBarInRect:(NSRect)track ratio:(double)r color:(NSColor *)c {
    NSBezierPath *t = [NSBezierPath bezierPathWithRoundedRect:track xRadius:track.size.height / 2
                                                     yRadius:track.size.height / 2];
    [[NSColor colorWithCalibratedWhite:1 alpha:0.14] setFill];
    [t fill];
    if (r <= 0) return;
    if (r > 1) r = 1;
    NSRect f = track;
    f.size.width = MAX(track.size.height, track.size.width * r);
    NSBezierPath *b = [NSBezierPath bezierPathWithRoundedRect:f xRadius:f.size.height / 2
                                                     yRadius:f.size.height / 2];
    [c setFill];
    [b fill];
}

- (void)drawPanel {
    CGFloat W = NSWidth(self.bounds);
    NSString *memStr = _hasSample ? [NSString stringWithFormat:@"%.0f%%", _sample.pressurePct] : @"—";
    NSString *cpuStr = _hasSample ? [NSString stringWithFormat:@"%.1f%%", _sample.cpuPct] : @"—";
    NSString *gpuStr = (_hasSample && _sample.gpuPct >= 0) ? [NSString stringWithFormat:@"%.0f%%", _sample.gpuPct] : @"—";
    NSColor *mc = pressureColor(_sample.pressurePct, _sample.pressureLevel);
    NSColor *cc = cpuColor(), *gc = gpuColor();

    CGFloat colW = (W - 2 * kPadX - 2 * 10) / 3.0;
    NSDictionary *lbl = @{ NSFontAttributeName: [NSFont systemFontOfSize:10.5 weight:NSFontWeightMedium],
                           NSForegroundColorAttributeName: [NSColor colorWithCalibratedWhite:1 alpha:0.58] };
    NSDictionary *big = @{ NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:23 weight:NSFontWeightSemibold],
                           NSForegroundColorAttributeName: [NSColor whiteColor] };

    NSArray *labels = @[@"内存压力", @"CPU", @"GPU"];
    NSArray *vals   = @[memStr, cpuStr, gpuStr];
    NSArray *cols   = @[mc, cc, gc];
    NSArray *ratios = @[@(_sample.pressurePct / 100.0),
                        @(_sample.cpuPct / 100.0),
                        @(_sample.gpuPct >= 0 ? _sample.gpuPct / 100.0 : 0.0)];

    for (int i = 0; i < 3; i++) {
        CGFloat x = kPadX + (colW + 10) * i;
        [labels[i] drawAtPoint:NSMakePoint(x, 10) withAttributes:lbl];
        [vals[i] drawAtPoint:NSMakePoint(x, 26) withAttributes:big];
        CGFloat vw = [vals[i] sizeWithAttributes:big].width;
        NSBezierPath *dp = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(x + vw + 6, 30, 7, 7)];
        [cols[i] setFill];
        [dp fill];
        [self drawBarInRect:NSMakeRect(x, 63, colW, 4) ratio:[ratios[i] doubleValue] color:cols[i]];
    }

    if (_showDetail) {
        NSDictionary *fine = @{ NSFontAttributeName: [NSFont systemFontOfSize:10 weight:NSFontWeightRegular],
                                NSForegroundColorAttributeName: [NSColor colorWithCalibratedWhite:1 alpha:0.45] };
        NSString *left = [NSString stringWithFormat:@"压力%@ · 已用 %.1f/%.0fG",
                          [self levelText], _sample.usedGB, _sample.totalGB];
        NSString *right = [NSString stringWithFormat:@"压缩 %.1fG · 交换 %.1fG",
                           _sample.compressedGB, _sample.swapGB];
        [left drawAtPoint:NSMakePoint(kPadX, 78) withAttributes:fine];
        NSSize rs = [right sizeWithAttributes:fine];
        [right drawAtPoint:NSMakePoint(W - kPadX - rs.width, 78) withAttributes:fine];
    }
}

- (void)drawRect:(NSRect)dirty {
    if (_snapshotMode) {
        NSBezierPath *bgp = [NSBezierPath bezierPathWithRoundedRect:self.bounds
                                                            xRadius:_expanded ? 14 : 10
                                                            yRadius:_expanded ? 14 : 10];
        [[NSColor colorWithSRGBRed:0.13 green:0.13 blue:0.15 alpha:1.0] setFill];
        [bgp fill];
    }
    if (_expanded) [self drawPanel];
    else           [self drawThermometer];
}
@end

#pragma mark - 控制器

@interface AppDelegate : NSObject <NSApplicationDelegate, HUDViewDelegate>
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) NSVisualEffectView *fx;
@property (nonatomic, strong) HUDView *view;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, strong) NSTimer *collapseTimer;

@property (nonatomic, assign) BOOL dockLeft;      // 吸附在左/右边
@property (nonatomic, assign) CGFloat originY;    // 竖直位置
@property (nonatomic, assign) BOOL expanded;
@property (nonatomic, assign) BOOL pinned;        // 单击固定展开
@property (nonatomic, assign) BOOL hovering;
@property (nonatomic, assign) BOOL suppressHover; // 拖拽刚结束，先别自动展开
@property (nonatomic, assign) BOOL dragging;

@property (nonatomic, assign) double expandedInterval;   // 展开时刷新间隔
@property (nonatomic, assign) double collapsedInterval;  // 收起（温度计）时刷新间隔
@property (nonatomic, assign) BOOL headlessTest;         // 自检时不真正显示窗口
@property (nonatomic, assign) BOOL showDetail;
@property (nonatomic, assign) BOOL showOverFullscreen;
@end

@implementation AppDelegate

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    self.expandedInterval  = [ud objectForKey:@"expandedInterval"]  ? [ud doubleForKey:@"expandedInterval"]  : 2.0;
    self.collapsedInterval = [ud objectForKey:@"collapsedInterval"] ? [ud doubleForKey:@"collapsedInterval"] : 5.0;
    self.dockLeft          = [ud boolForKey:@"dockLeft"];
    self.originY           = [ud objectForKey:@"originY"]    ? [ud doubleForKey:@"originY"]  : 90;
    self.showDetail        = [ud objectForKey:@"showDetail"] ? [ud boolForKey:@"showDetail"] : YES;
    self.showOverFullscreen= [ud objectForKey:@"fullscreen"] ? [ud boolForKey:@"fullscreen"] : YES;
    self.pinned            = [ud boolForKey:@"pinned"];
    self.expanded          = self.pinned;

    self.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, kWStrip, kH)
                                             styleMask:NSWindowStyleMaskBorderless
                                               backing:NSBackingStoreBuffered
                                                 defer:NO];
    self.window.opaque = NO;
    self.window.backgroundColor = [NSColor clearColor];
    self.window.hasShadow = YES;
    self.window.level = NSFloatingWindowLevel;
    [self applyCollectionBehavior];

    self.fx = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, kWStrip, kH)];
    self.fx.material = NSVisualEffectMaterialHUDWindow;
    self.fx.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    self.fx.state = NSVisualEffectStateActive;
    self.fx.wantsLayer = YES;
    self.fx.layer.cornerRadius = 10;
    self.fx.layer.masksToBounds = YES;
    self.window.contentView = self.fx;

    self.view = [[HUDView alloc] initWithFrame:NSMakeRect(0, 0, kWStrip, kH)];
    self.view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    self.view.delegate = self;
    self.view.expanded = self.expanded;
    self.view.showDetail = self.showDetail;
    [self.fx addSubview:self.view];

    [self applyFrameAnimated:NO];
    if (!self.headlessTest) [self.window orderFrontRegardless];
    [self restartTimer];

    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(screenChanged:)
        name:NSApplicationDidChangeScreenParametersNotification object:nil];
    [[[NSWorkspace sharedWorkspace] notificationCenter] addObserver:self selector:@selector(screenChanged:)
        name:NSWorkspaceDidWakeNotification object:nil];

    [self tick:nil];
}

#pragma mark 窗口几何

- (NSScreen *)targetScreen {
    NSScreen *best = nil; CGFloat bestArea = 0;
    for (NSScreen *s in [NSScreen screens]) {
        NSRect i = NSIntersectionRect(s.frame, self.window.frame);
        CGFloat a = i.size.width * i.size.height;
        if (a > bestArea) { bestArea = a; best = s; }
    }
    return best ?: [NSScreen mainScreen];
}

- (void)applyFrameAnimated:(BOOL)animate {
    NSRect vf = [self targetScreen].visibleFrame;
    CGFloat w = self.expanded ? kWExpanded : kWStrip;
    CGFloat x = self.dockLeft ? NSMinX(vf) + kEdgeInset
                              : NSMaxX(vf) - w - kEdgeInset;
    CGFloat y = MAX(NSMinY(vf) + 4, MIN(self.originY, NSMaxY(vf) - kH - 4));
    self.originY = y;
    [self.window setFrame:NSMakeRect(x, y, w, kH) display:YES
                 animate:(animate && !self.headlessTest)];
}

- (void)applyExpandedState {
    BOOL want = self.pinned || (self.hovering && !self.suppressHover);
    if (want == self.expanded) return;
    double before = [self effectiveInterval];

    self.expanded = want;
    self.view.expanded = want;
    self.fx.layer.cornerRadius = want ? 14 : 10;
    [self applyFrameAnimated:YES];

    // 展开/收起会切换刷新频率（收起更省电），需要重建定时器
    if ([self effectiveInterval] != before) [self restartTimer];
    if (want) [self tick:nil];     // 展开瞬间立刻取一次，不留空面板

    [self.view setNeedsDisplay:YES];
    [self saveState];
}

- (void)saveState {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setDouble:self.originY   forKey:@"originY"];
    [ud setBool:self.dockLeft    forKey:@"dockLeft"];
    [ud setBool:self.pinned      forKey:@"pinned"];
    [ud setBool:self.showDetail  forKey:@"showDetail"];
    [ud setBool:self.showOverFullscreen forKey:@"fullscreen"];
    [ud setDouble:self.expandedInterval  forKey:@"expandedInterval"];
    [ud setDouble:self.collapsedInterval forKey:@"collapsedInterval"];
}

- (void)snapToNearestEdge {
    NSRect f = self.window.frame;
    NSRect vf = [self targetScreen].visibleFrame;
    self.dockLeft = NSMidX(f) < NSMidX(vf);
    [self applyFrameAnimated:YES];
    [self saveState];
}

- (void)applyCollectionBehavior {
    NSWindowCollectionBehavior b = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                   NSWindowCollectionBehaviorStationary |
                                   NSWindowCollectionBehaviorIgnoresCycle;
    if (self.showOverFullscreen) b |= NSWindowCollectionBehaviorFullScreenAuxiliary;
    self.window.collectionBehavior = b;
}

- (void)screenChanged:(NSNotification *)n { [self applyFrameAnimated:NO]; [self saveState]; }

#pragma mark HUDViewDelegate

- (void)hudMouseEntered {
    self.hovering = YES;
    [self.collapseTimer invalidate];
    self.collapseTimer = nil;
    [self applyExpandedState];   // 内部会在展开瞬间刷新一次
}

- (void)hudMouseExited {
    self.hovering = NO;
    self.suppressHover = NO;  // 离开后解除拖拽抑制
    if (self.pinned) return;
    [self.collapseTimer invalidate];
    // 留 0.3s 缓冲，避免鼠标划过边缘时闪缩
    self.collapseTimer = [NSTimer scheduledTimerWithTimeInterval:0.3
                                                          target:self
                                                        selector:@selector(collapseNow:)
                                                        userInfo:nil repeats:NO];
}

- (void)collapseNow:(NSTimer *)t { [self applyExpandedState]; }

- (void)hudDragBegan {
    self.dragging = YES;
    [self.collapseTimer invalidate];
    self.collapseTimer = nil;
}

- (void)hudDraggedBy:(NSPoint)delta {
    NSRect f = self.window.frame;
    f.origin.x += delta.x;
    f.origin.y -= delta.y;
    [self.window setFrame:f display:YES];
    self.originY = f.origin.y;
}

- (void)hudDragEnded {
    if (!self.dragging) {          // 没拖动 = 单击 → 切换固定展开
        self.pinned = !self.pinned;
        [self applyExpandedState];
        return;
    }
    self.dragging = NO;
    [self snapToNearestEdge];
    // 拖完不要立刻又因为鼠标还在上面而弹开
    self.suppressHover = YES;
    if (!self.pinned) {
        self.expanded = NO;
        self.view.expanded = NO;
        self.fx.layer.cornerRadius = 10;
        [self applyFrameAnimated:YES];
    }
    [self.view setNeedsDisplay:YES];
    [self saveState];
}

- (void)hudRightClicked:(NSEvent *)e { [self showMenu:e]; }

#pragma mark 菜单

- (void)showMenu:(NSEvent *)e {
    NSMenu *m = [[NSMenu alloc] init];

    NSMenuItem *pin = [[NSMenuItem alloc] initWithTitle:@"固定展开" action:@selector(togglePin) keyEquivalent:@""];
    pin.target = self; pin.state = self.pinned ? NSControlStateValueOn : NSControlStateValueOff;
    [m addItem:pin];

    NSMenuItem *refresh = [[NSMenuItem alloc] initWithTitle:@"展开时刷新" action:nil keyEquivalent:@""];
    refresh.submenu = [self rateMenu:@[@[@0.5, @"0.5 秒"], @[@1.0, @"1 秒"], @[@2.0, @"2 秒"], @[@5.0, @"5 秒"]]
                             current:self.expandedInterval
                            selector:@selector(setExpandedRate:)];
    [m addItem:refresh];

    NSMenuItem *crefresh = [[NSMenuItem alloc] initWithTitle:@"收起时刷新" action:nil keyEquivalent:@""];
    crefresh.submenu = [self rateMenu:@[@[@2.0, @"2 秒"], @[@5.0, @"5 秒"], @[@10.0, @"10 秒"], @[@30.0, @"30 秒"]]
                              current:self.collapsedInterval
                             selector:@selector(setCollapsedRate:)];
    [m addItem:crefresh];

    NSMenuItem *d = [[NSMenuItem alloc] initWithTitle:@"显示详情行" action:@selector(toggleDetail) keyEquivalent:@""];
    d.target = self; d.state = self.showDetail ? NSControlStateValueOn : NSControlStateValueOff;
    [m addItem:d];

    NSMenuItem *fs = [[NSMenuItem alloc] initWithTitle:@"全屏应用之上也显示" action:@selector(toggleFullscreen) keyEquivalent:@""];
    fs.target = self; fs.state = self.showOverFullscreen ? NSControlStateValueOn : NSControlStateValueOff;
    [m addItem:fs];

    [m addItem:[NSMenuItem separatorItem]];
    NSMenuItem *side = [[NSMenuItem alloc] initWithTitle:(self.dockLeft ? @"移到屏幕右侧" : @"移到屏幕左侧")
                                                  action:@selector(flipSide) keyEquivalent:@""];
    side.target = self;
    [m addItem:side];

    [m addItem:[NSMenuItem separatorItem]];
    NSMenuItem *q = [[NSMenuItem alloc] initWithTitle:@"退出" action:@selector(quit) keyEquivalent:@""];
    q.target = self;
    [m addItem:q];

    [NSMenu popUpContextMenu:m withEvent:e forView:self.view];
}

- (NSMenu *)rateMenu:(NSArray *)opts current:(double)cur selector:(SEL)sel {
    NSMenu *sub = [[NSMenu alloc] init];
    for (NSArray *o in opts) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:o[1] action:sel keyEquivalent:@""];
        it.target = self; it.representedObject = o[0];
        if (fabs([o[0] doubleValue] - cur) < 0.01) it.state = NSControlStateValueOn;
        [sub addItem:it];
    }
    return sub;
}

- (void)togglePin { self.pinned = !self.pinned; [self applyExpandedState]; [self saveState]; }
- (void)flipSide { self.dockLeft = !self.dockLeft; [self applyFrameAnimated:YES]; [self saveState]; }
- (void)setExpandedRate:(NSMenuItem *)it {
    self.expandedInterval = [it.representedObject doubleValue];
    [self saveState];
    [self restartTimer];
}
- (void)setCollapsedRate:(NSMenuItem *)it {
    self.collapsedInterval = [it.representedObject doubleValue];
    [self saveState];
    [self restartTimer];
}
- (void)toggleDetail {
    self.showDetail = !self.showDetail;
    self.view.showDetail = self.showDetail;
    [self.view setNeedsDisplay:YES];
    [self saveState];
}
- (void)toggleFullscreen {
    self.showOverFullscreen = !self.showOverFullscreen;
    [self applyCollectionBehavior];
    [self saveState];
}

#pragma mark 采样

- (double)effectiveInterval {
    return self.expanded ? self.expandedInterval : self.collapsedInterval;
}

- (void)restartTimer {
    [self.timer invalidate];
    double iv = [self effectiveInterval];
    self.timer = [NSTimer scheduledTimerWithTimeInterval:iv
                                                  target:self selector:@selector(tick:)
                                                userInfo:nil repeats:YES];
    self.timer.tolerance = iv * 0.15;   // 允许系统合并唤醒，省电
    [[NSRunLoop currentRunLoop] addTimer:self.timer forMode:NSRunLoopCommonModes];
}

- (void)tick:(id)sender {
    // 首次必采；之后窗口被完全遮挡/息屏时跳过，零开销
    if (self.view.hasSample &&
        !(self.window.occlusionState & NSWindowOcclusionStateVisible)) return;
    self.view.sample = takeSample();
    self.view.hasSample = YES;
    [self.view setNeedsDisplay:YES];
}

- (void)quit { [NSApp terminate:nil]; }
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)a { return YES; }
@end

#pragma mark - main

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc > 1 && strcmp(argv[1], "--selftest") == 0) {
            takeSample();                 // 预热 CPU 差值
            sleep(1);
            Sample s = takeSample();
            printf("内存压力   : %.0f%%  (100 - kern.memorystatus_level=%d)\n", s.pressurePct, s.availPct);
            printf("压力状态   : level=%d\n", s.pressureLevel);
            printf("内存已用   : %.2f / %.2f GB   压缩 %.2f GB   交换 %.2f GB\n",
                   s.usedGB, s.totalGB, s.compressedGB, s.swapGB);
            printf("CPU        : %.1f%%\n", s.cpuPct);
            printf("GPU        : %s%.2f GB\n",
                   s.gpuPct >= 0 ? [[NSString stringWithFormat:@"%.0f%%  ", s.gpuPct] UTF8String] : "不可用 ",
                   s.gpuMemGB);
            return 0;
        }

        if (argc > 2 && strcmp(argv[1], "--snapshot") == 0) {
            NSString *dir = [NSString stringWithUTF8String:argv[2]];
            [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                     withIntermediateDirectories:YES attributes:nil error:NULL];
            [NSApplication sharedApplication];
            takeSample(); sleep(1);
            Sample real = takeSample();

            Sample hot = real;   // 仅用于预览配色分级
            hot.pressurePct = 91; hot.pressureLevel = 4; hot.availPct = 9;
            hot.compressedGB = 7.8; hot.swapGB = 3.4; hot.usedGB = 15.1;

            Sample warm = real;
            warm.pressurePct = 76; warm.pressureLevel = 2; warm.availPct = 24;
            if (warm.cpuPct >= warm.pressurePct) warm.cpuPct = 28;
            if (warm.gpuPct >= warm.pressurePct) warm.gpuPct = 12;

            Sample cpuHigh = real;
            cpuHigh.pressurePct = 42; cpuHigh.pressureLevel = 1; cpuHigh.availPct = 58;
            cpuHigh.cpuPct = 84.6; cpuHigh.gpuPct = 15;

            Sample gpuHigh = real;
            gpuHigh.pressurePct = 42; gpuHigh.pressureLevel = 1; gpuHigh.availPct = 58;
            gpuHigh.cpuPct = 24.3; gpuHigh.gpuPct = 92;

            NSArray *jobs = @[
                @[@"hud-strip.png",     @(kWStrip),    @(kH), @(NO),  @(NO),  @(0)],
                @[@"hud-strip-hot.png", @(kWStrip),    @(kH), @(NO),  @(NO),  @(2)],
                @[@"hud-strip-cpu.png", @(kWStrip),    @(kH), @(NO),  @(NO),  @(3)],
                @[@"hud-strip-gpu.png", @(kWStrip),    @(kH), @(NO),  @(NO),  @(4)],
                @[@"hud-panel.png",     @(kWExpanded), @(kH), @(YES), @(YES), @(0)],
                @[@"hud-panel-hot.png", @(kWExpanded), @(kH), @(YES), @(YES), @(1)],
            ];
            for (NSArray *j in jobs) {
                HUDView *v = [[HUDView alloc] initWithFrame:NSMakeRect(0, 0,
                                            [j[1] doubleValue], [j[2] doubleValue])];
                v.appearance   = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
                v.expanded     = [j[3] boolValue];
                v.showDetail   = [j[4] boolValue];
                v.snapshotMode = YES;
                int which = [j[5] intValue];
                Sample chosen = real;
                if (which == 1)      chosen = hot;
                else if (which == 2) chosen = warm;
                else if (which == 3) chosen = cpuHigh;
                else if (which == 4) chosen = gpuHigh;
                v.sample = chosen;
                v.hasSample = YES;
                NSBitmapImageRep *rep = [v bitmapImageRepForCachingDisplayInRect:v.bounds];
                [v cacheDisplayInRect:v.bounds toBitmapImageRep:rep];
                NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
                NSString *path = [dir stringByAppendingPathComponent:j[0]];
                [png writeToFile:path atomically:YES];
                printf("已写出 %s\n", [path UTF8String]);
            }
            return 0;
        }

        if (argc > 1 && strcmp(argv[1], "--uitest") == 0) {
            [NSApplication sharedApplication];
            AppDelegate *d = [[AppDelegate alloc] init];
            d.headlessTest = YES;               // 不真正上屏
            [d applicationDidFinishLaunching:
                [NSNotification notificationWithName:NSApplicationDidFinishLaunchingNotification
                                              object:nil]];

            NSRect vf = [d targetScreen].visibleFrame;
#define REPORT(tag) printf("%-14s 宽 %5.0f  高 %3.0f  刷新 %.1fs  dockLeft=%d  右边缘距屏幕 %4.0f\n", \
            tag, NSWidth(d.window.frame), NSHeight(d.window.frame), [d effectiveInterval], \
            d.dockLeft, NSMaxX(vf) - NSMaxX(d.window.frame))
            int fails = 0;
#define CHECK(cond, msg) do { if (!(cond)) { printf("  ✗ %s\n", msg); fails++; } } while (0)

            printf("屏幕可视区 %.0f x %.0f\n\n", NSWidth(vf), NSHeight(vf));
            REPORT("初始(收起)");
            CHECK(fabs(NSWidth(d.window.frame) - 42) < 0.5, "收起宽度应为 42");
            CHECK(fabs(NSHeight(d.window.frame) - 96) < 0.5, "高度应恒为 96");
            CHECK(fabs([d effectiveInterval] - 5.0) < 0.01, "收起刷新应为 5s");
            CHECK(NSMaxX(vf) - NSMaxX(d.window.frame) < 5, "应收在屏幕右边缘");

            [d hudMouseEntered];
            REPORT("悬浮→展开");
            CHECK(fabs(NSWidth(d.window.frame) - 288) < 0.5, "展开宽度应为 288");
            CHECK(fabs(NSHeight(d.window.frame) - 96) < 0.5, "展开后高度必须仍为 96（防抖动关键）");
            CHECK(fabs([d effectiveInterval] - 2.0) < 0.01, "展开刷新应为 2s");
            CHECK(NSMaxX(vf) - NSMaxX(d.window.frame) < 5, "展开后仍贴右边缘");

            [d hudMouseExited];                 // 0.3s 后才真收起
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.6]];
            REPORT("移开→收起");
            CHECK(fabs(NSWidth(d.window.frame) - 42) < 0.5, "应自动收回 42");
            CHECK(fabs([d effectiveInterval] - 5.0) < 0.01, "收起后刷新应回到 5s");

            // 拖到屏幕左半边 → 应吸附到左边
            [d hudDragBegan];
            [d hudDraggedBy:NSMakePoint(-(NSWidth(vf) * 0.8), 0)];
            [d hudDragEnded];
            REPORT("拖到左半屏");
            CHECK(d.dockLeft == YES, "应吸附到左侧");
            CHECK(NSMinX(d.window.frame) - NSMinX(vf) < 5, "应贴左边缘");

            // 再拖回右半屏
            [d hudDragBegan];
            [d hudDraggedBy:NSMakePoint(NSWidth(vf) * 0.8, 0)];
            [d hudDragEnded];
            REPORT("拖回右半屏");
            CHECK(d.dockLeft == NO, "应吸附回右侧");

            // 固定展开后，鼠标移开不应收起
            [d togglePin];
            [d hudMouseExited];
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.6]];
            REPORT("固定展开");
            CHECK(fabs(NSWidth(d.window.frame) - 288) < 0.5, "固定后移开鼠标应保持展开");
            CHECK(fabs([d effectiveInterval] - 2.0) < 0.01, "固定展开时刷新应保持 2s");

            [d togglePin];
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
            REPORT("取消固定");

            // 收起态最大值选择与配色检查
            Sample sMem = { .pressurePct = 65, .pressureLevel = 1, .cpuPct = 40, .gpuPct = 20 };
            StripReading rMem = dominantMetric(sMem);
            CHECK(rMem.metric == MetricMemory && fabs(rMem.pct - 65) < 0.01, "内存最高时应显示内存压力");
            CHECK([stripColor(sMem, rMem.metric) isEqual:pressureColor(65, 1)], "内存压力应使用绿/黄/红分级色");

            Sample sMemWarn = { .pressurePct = 78, .pressureLevel = 2, .cpuPct = 50, .gpuPct = 30 };
            CHECK([stripColor(sMemWarn, dominantMetric(sMemWarn).metric) isEqual:pressureColor(78, 2)], "内存警告应使用黄色");

            Sample sMemCrit = { .pressurePct = 92, .pressureLevel = 4, .cpuPct = 50, .gpuPct = 30 };
            CHECK([stripColor(sMemCrit, dominantMetric(sMemCrit).metric) isEqual:pressureColor(92, 4)], "内存紧急应使用红色");

            Sample sCpu = { .pressurePct = 45, .pressureLevel = 1, .cpuPct = 82.5, .gpuPct = 60 };
            StripReading rCpu = dominantMetric(sCpu);
            CHECK(rCpu.metric == MetricCPU && fabs(rCpu.pct - 82.5) < 0.01, "CPU 最高时应显示 CPU");
            CHECK([stripColor(sCpu, rCpu.metric) isEqual:cpuColor()], "CPU 最高时应使用蓝色");

            Sample sGpu = { .pressurePct = 45, .pressureLevel = 1, .cpuPct = 60, .gpuPct = 91 };
            StripReading rGpu = dominantMetric(sGpu);
            CHECK(rGpu.metric == MetricGPU && fabs(rGpu.pct - 91) < 0.01, "GPU 最高时应显示 GPU");
            CHECK([stripColor(sGpu, rGpu.metric) isEqual:gpuColor()], "GPU 最高时应使用紫色");

            Sample sNoGpu = { .pressurePct = 0, .pressureLevel = 1, .cpuPct = 0, .gpuPct = -1 };
            StripReading rNoGpu = dominantMetric(sNoGpu);
            CHECK(rNoGpu.metric == MetricMemory && fabs(rNoGpu.pct - 0) < 0.01, "GPU 不可用(-1)时不应被选中");

            printf("\n%s  失败 %d 项\n", fails == 0 ? "全部通过 ✓" : "存在失败 ✗", fails);
            return fails == 0 ? 0 : 1;
        }

        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];  // 不进 Dock / Cmd-Tab
        AppDelegate *d = [[AppDelegate alloc] init];
        app.delegate = d;
        [app run];
    }
    return 0;
}
