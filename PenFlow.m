#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>
#import <IOKit/hid/IOHIDManager.h>
#import "PenCore.h"
#include <time.h>
#include <os/lock.h>
#include <dispatch/dispatch.h>
#include <string.h>

static inline double monotonicSeconds(void) {
    struct timespec now={0};
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (double)now.tv_sec + (double)now.tv_nsec * 1e-9;
}

static NSTimer *repeatTimer(id target, SEL action, double interval, double tolerance) {
    NSTimer *timer=[NSTimer timerWithTimeInterval:interval target:target selector:action userInfo:nil repeats:YES];
    timer.tolerance=tolerance;
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
    return timer;
}
static inline void setMouseDelta(CGEventRef e, CGPoint point, CGPoint previous) {
    CGEventSetIntegerValueField(e,kCGMouseEventDeltaX,llround(point.x-previous.x));
    CGEventSetIntegerValueField(e,kCGMouseEventDeltaY,llround(point.y-previous.y));
}
static NSString *const MainScreenKey = @"main";
static NSString *const PressureKeys[]={@"PressureLow",@"PressureMid",@"PressureHigh"};
static NSDictionary *defaultPrefs(void) {
    return @{@"Screen":MainScreenKey,@"Aspect":@NO,@"Rotate":@NO,@"Threshold":@1,@"NativePressure":@YES,@"Curve":@0,@"Smoothing":@0.55,@"DirectDelivery":@NO,@"SessionDelivery":@YES,@"PenButton1":@1,@"PenButton2":@2,@"PressureLow":@35,@"PressureMid":@50,@"PressureHigh":@65};
}
static NSString *screenKey(CGDirectDisplayID d) {
    CFUUIDRef uuid=CGDisplayCreateUUIDFromDisplayID(d);
    if (!uuid) return [NSString stringWithFormat:@"id:%u",d];
    NSString *s=CFBridgingRelease(CFUUIDCreateString(NULL,uuid)); CFRelease(uuid);
    return s ?: [NSString stringWithFormat:@"id:%u",d];
}
static CGDirectDisplayID screenID(NSScreen *s) {
    return [s.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
}

/* Raw diagnostics use direct values; visual meters share one on-demand clock. */
@interface PenPressureMeter : NSView
@property(nonatomic) unsigned value;
- (void)target:(unsigned)value;
- (BOOL)advance:(double)dt;
@end
@implementation PenPressureMeter {
    double _displayed;
}
@synthesize value=_value;
- (void)setValue:(unsigned)value {
    if (_value==value && _displayed==value) return;
    _value=value; _displayed=value; self.needsDisplay=YES;
}
- (void)target:(unsigned)value { _value=value; }
- (BOOL)advance:(double)dt {
    if (_displayed==_value) return NO;
    _displayed=pen_meter_step(_displayed,_value,dt);
    self.needsDisplay=YES;
    return _displayed!=_value;
}
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    NSRect track=self.bounds;
    CGFloat radius=track.size.height*.5;
    NSBezierPath *path=[NSBezierPath bezierPathWithRoundedRect:track xRadius:radius yRadius:radius];
    [NSColor.quaternaryLabelColor setFill]; [path fill];
    if (!_displayed) return;
    [NSGraphicsContext saveGraphicsState];
    [path addClip];
    [NSColor.controlAccentColor setFill];
    NSRectFill(NSMakeRect(0,0,track.size.width*_displayed/PEN_PRESSURE_MAX,track.size.height));
    [NSGraphicsContext restoreGraphicsState];
}
- (void)viewDidChangeEffectiveAppearance { [super viewDidChangeEffectiveAppearance]; self.needsDisplay=YES; }
@end

/* Preview uses the same lookup table as the final calibrated curve. */
@interface PenCurveView : NSView
- (void)showTable:(const double *)table;
@end
@implementation PenCurveView {
    double _points[129];
}
- (void)showTable:(const double *)table {
    for (unsigned i=0;i<=128;i++) _points[i]=table[i*PEN_PRESSURE_MAX/128];
    self.needsDisplay=YES;
}
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    NSRect rect=NSInsetRect(self.bounds,2,2);
    [NSColor.separatorColor setStroke];
    NSBezierPath *grid=[NSBezierPath bezierPath]; grid.lineWidth=.5;
    for (unsigned i=0;i<=4;i++) {
        CGFloat x=NSMinX(rect)+NSWidth(rect)*i/4, y=NSMinY(rect)+NSHeight(rect)*i/4;
        [grid moveToPoint:NSMakePoint(x,NSMinY(rect))]; [grid lineToPoint:NSMakePoint(x,NSMaxY(rect))];
        [grid moveToPoint:NSMakePoint(NSMinX(rect),y)]; [grid lineToPoint:NSMakePoint(NSMaxX(rect),y)];
    }
    [grid stroke];
    NSBezierPath *diagonal=[NSBezierPath bezierPath]; CGFloat dash[]={4,4};
    [diagonal setLineDash:dash count:2 phase:0];
    [diagonal moveToPoint:rect.origin]; [diagonal lineToPoint:NSMakePoint(NSMaxX(rect),NSMaxY(rect))];
    [NSColor.secondaryLabelColor setStroke]; [diagonal stroke];
    NSBezierPath *curve=[NSBezierPath bezierPath]; curve.lineWidth=2;
    [curve moveToPoint:rect.origin];
    for (unsigned i=1;i<=128;i++)
        [curve lineToPoint:NSMakePoint(NSMinX(rect)+NSWidth(rect)*i/128,NSMinY(rect)+NSHeight(rect)*_points[i])];
    [NSColor.controlAccentColor setStroke]; [curve stroke];
}
- (void)viewDidChangeEffectiveAppearance { [super viewDidChangeEffectiveAppearance]; self.needsDisplay=YES; }
@end

/* Lightweight appearance-aware card; no blur, shadows or animation. */
@interface PenCardView : NSView
@end
@implementation PenCardView
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    NSBezierPath *path=[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:8 yRadius:8];
    // Use tonal grouping instead of outlining every section.
    [[NSColor.labelColor colorWithAlphaComponent:.04] setFill]; [path fill];
}
- (void)viewDidChangeEffectiveAppearance { [super viewDidChangeEffectiveAppearance]; self.needsDisplay=YES; }
@end

/* One appearance-aware, fixed-size battery indicator; percent stays inside
 * the outline, even at 0% or while charging. No polling or animation here. */
@interface PenBatteryView : NSView
- (void)showBattery:(PenBattery)value known:(BOOL)known;
@end

@implementation PenBatteryView {
    PenBattery _battery;
    BOOL _known;
}
- (void)showBattery:(PenBattery)value known:(BOOL)known {
    if (_known==known && (!known ||
        (_battery.percent==value.percent && _battery.charging==value.charging))) return;
    _battery=value;
    _known=known;
    self.needsDisplay=YES;
}
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    NSRect body=NSMakeRect(1,4,NSWidth(self.bounds)-7,16);
    NSBezierPath *outline=[NSBezierPath bezierPathWithRoundedRect:body xRadius:4 yRadius:4];
    NSColor *tint=NSColor.secondaryLabelColor;
    if (_known) {
        if (_battery.charging) tint=NSColor.systemGreenColor;
        else if (_battery.percent<10) tint=NSColor.systemRedColor;
        else if (_battery.percent<20) tint=NSColor.systemOrangeColor;
        else tint=NSColor.labelColor;
    }
    [[tint colorWithAlphaComponent:.07] setFill]; [outline fill];
    if (_known && _battery.percent) {
        [NSGraphicsContext saveGraphicsState]; [outline addClip];
        [[tint colorWithAlphaComponent:.23] setFill];
        NSRectFill(NSMakeRect(NSMinX(body),NSMinY(body),NSWidth(body)*MIN(100u,(unsigned)_battery.percent)/100.0,NSHeight(body)));
        [NSGraphicsContext restoreGraphicsState];
    }
    [[tint colorWithAlphaComponent:.8] setStroke]; outline.lineWidth=1; [outline stroke];
    [[tint colorWithAlphaComponent:.8] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(NSMaxX(body)+2,9,3,6) xRadius:1 yRadius:1] fill];

    BOOL charging=_known && _battery.charging;
    if (charging) {
        NSBezierPath *bolt=[NSBezierPath bezierPath];
        [bolt moveToPoint:NSMakePoint(10,18)];
        [bolt lineToPoint:NSMakePoint(5,11)];
        [bolt lineToPoint:NSMakePoint(9,11)];
        [bolt lineToPoint:NSMakePoint(8,6)];
        [bolt lineToPoint:NSMakePoint(14,14)];
        [bolt lineToPoint:NSMakePoint(10,14)];
        [bolt closePath]; [tint setFill]; [bolt fill];
    }
    NSString *value=_known?[NSString stringWithFormat:@"%u%%",(unsigned)_battery.percent]:@"—";
    NSDictionary *attributes=@{NSFontAttributeName:[NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightSemibold],
        NSForegroundColorAttributeName:_known?NSColor.labelColor:NSColor.secondaryLabelColor};
    NSSize size=[value sizeWithAttributes:attributes];
    CGFloat centerX=NSMidX(body)+(charging?6:0);
    [value drawAtPoint:NSMakePoint(floor(centerX-size.width/2),
        floor(NSMidY(body)-size.height/2)) withAttributes:attributes];
}
- (void)viewDidChangeEffectiveAppearance { [super viewDidChangeEffectiveAppearance]; self.needsDisplay=YES; }
@end

/* Diagnostic canvas renders delivered AppKit mouse events, without applying
 * a second smoothing filter. Bounded history; no work when not drawing. */
@interface PenTestView : NSView
@property(nonatomic,readonly) NSUInteger received;
- (void)clear;
@end
@implementation PenTestView {
    NSBezierPath *_ink;
    NSUInteger _received, _points;
    BOOL _drawing;
    NSPoint _lastPoint;
}
- (NSUInteger)received { return _received; }
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self=[super initWithFrame:frame])) [self clear];
    return self;
}
- (BOOL)isFlipped { return YES; }
- (void)clear {
    _ink=[NSBezierPath bezierPath]; _ink.lineWidth=2.5;
    _ink.lineCapStyle=NSLineCapStyleRound; _ink.lineJoinStyle=NSLineJoinStyleRound;
    _received=0; _points=0; _drawing=NO; self.needsDisplay=YES;
}
- (void)mouseDown:(NSEvent *)e {
    if (_points>4096) [self clear];
    NSPoint p=[self convertPoint:e.locationInWindow fromView:nil];
    [_ink moveToPoint:p]; [_ink lineToPoint:p]; _drawing=YES; _lastPoint=p;
    if (++_points==1) self.needsDisplay=YES; // remove the empty-canvas hint
    else [self setNeedsDisplayInRect:NSMakeRect(p.x-4,p.y-4,8,8)];
}
- (void)mouseDragged:(NSEvent *)e {
    if (!_drawing || _points>=8192) return;
    NSPoint p=[self convertPoint:e.locationInWindow fromView:nil];
    [_ink lineToPoint:p]; ++_received; ++_points;
    [self setNeedsDisplayInRect:NSMakeRect(MIN(p.x,_lastPoint.x)-4,MIN(p.y,_lastPoint.y)-4,
        fabs(p.x-_lastPoint.x)+8,fabs(p.y-_lastPoint.y)+8)];
    _lastPoint=p;
}
- (void)mouseUp:(NSEvent *)e { (void)e; _drawing=NO; }
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    NSBezierPath *border=[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds,.5,.5) xRadius:8 yRadius:8];
    [NSColor.textBackgroundColor setFill]; [border fill];
    [[NSColor.separatorColor colorWithAlphaComponent:.28] setStroke]; border.lineWidth=.5; [border stroke];
    [NSGraphicsContext saveGraphicsState]; [border addClip];

    // Paint only visible grid dots on partial stroke invalidations.
    NSRect area=NSIntersectionRect(self.bounds,dirty);
    [[NSColor.labelColor colorWithAlphaComponent:.10] setFill];
    for (CGFloat y=ceil((NSMinY(area)-1)/12)*12; y<=NSMaxY(area)+1; y+=12)
        for (CGFloat x=ceil((NSMinX(area)-1)/12)*12; x<=NSMaxX(area)+1; x+=12)
            NSRectFill(NSMakeRect(x,y,1,1));

    if (!_points) {
        NSString *hint=@"Напишите слово или нарисуйте круг";
        NSDictionary *attributes=@{NSFontAttributeName:[NSFont systemFontOfSize:11],
            NSForegroundColorAttributeName:NSColor.secondaryLabelColor};
        NSSize size=[hint sizeWithAttributes:attributes];
        [hint drawAtPoint:NSMakePoint(floor((NSWidth(self.bounds)-size.width)/2),
            floor((NSHeight(self.bounds)-size.height)/2)) withAttributes:attributes];
    } else { [NSColor.labelColor setStroke]; [_ink stroke]; }
    [NSGraphicsContext restoreGraphicsState];
}
@end

// The input engine owns HID, all gesture state and event delivery on one
// high-priority thread. AppKit only reads a compact snapshot and sends settings.
typedef struct {
    BOOL permissionPost,nativePressure,aspect,rotate,directDelivery,sessionDelivery;
    unsigned threshold,curve;
    double pressureAnchors[3],smoothing,doubleClickInterval;
    PenAction buttonOne,buttonTwo;
    CGRect targetBounds;
} PenInputConfig;
typedef struct { CFIndex length; int first,b44,b45; BOOL valid; } PenBatteryReport;
typedef struct {
    BOOL attached,pressed,batteryKnown,batteryFromSystem,usbConnected;
    unsigned pressure,sideBits;
    unsigned long packetCount,sampleCount,sentCount,overflowCount,catchupCount;
    double lastPacket,reportTime,maxReportTime,maxQueueDelay;
    int32_t hidFailure;
    PenBattery battery;
    PenBatteryReport batteryReports[2];
    uint32_t lastHIDReportID;
    CFIndex lastHIDReportLength;
} PenInputSnapshot;
static NSTimer *inputTimer(id target, SEL action,double interval,double tolerance) {
    NSTimer *timer=[NSTimer timerWithTimeInterval:interval target:target selector:action userInfo:nil repeats:YES];
    timer.tolerance=tolerance;
    [NSRunLoop.currentRunLoop addTimer:timer forMode:NSDefaultRunLoopMode];
    return timer;
}
@interface PenInputEngine : NSObject {
    IOHIDManagerRef manager;
    CGEventSourceRef eventSource;
    NSThread *thread;
    CFRunLoopRef loop;
    dispatch_semaphore_t ready,finished;
    os_unfair_lock snapshotLock;
    PenInputSnapshot snapshot;
    BOOL attached,pressed,aspect,rotate,permissionPost,nativePressure,inProximity;
    unsigned threshold,strokeHold,pressure,curve,sideBits;
    double pressureAnchors[3],pressureTable[PEN_PRESSURE_MAX+1],doubleClickInterval;
    PenAction buttonOne,buttonTwo,heldMouse;
    BOOL suppressTip,sideArmed;
    CGPoint sidePoint;
    unsigned long packetCount,sampleCount,sentCount,overflowCount,catchupCount;
    PenQueue motionQueue;
    NSTimer *motionTimer,*watchdogTimer;
    CGPoint lastPoint;
    PenSmoother smoother;
    PenMapping mapping;
    double screenWidth,screenHeight,curvatureX,curvatureY;
    BOOL targetValid;
    PenSample hoverSample;
    BOOL hoverValid,directDelivery,sessionDelivery;
    int64_t strokeNumber,clickCount;
    CFTimeInterval previousClickTime;
    CGPoint previousClickPoint,postedPoint;
    BOOL postedPointValid;
    CGEventTimestamp postedTimestamp;
    double smoothing,lastPacket,reportTime,queueSince,maxReportTime,maxQueueDelay;
    double deliveryPressureUntil;
    CGRect targetBounds;
    int32_t hidFailure;
    PenBattery battery;
    BOOL batteryKnown,batteryFromSystem;
    IOHIDDeviceRef activeDevice;
    NSMutableSet *devices;
    BOOL usbConnected,activeHasPen;
    PenBatteryReport batteryReports[2];
    uint32_t lastHIDReportID;
    CFIndex lastHIDReportLength;
}
- (void)start;
- (void)shutdown;
- (BOOL)selfTest;
- (void)configure:(PenInputConfig)config;
- (void)reconnect;
- (void)poll;
- (PenInputSnapshot)snapshot;
- (void)receive:(uint32_t)rid bytes:(uint8_t *)bytes length:(CFIndex)len;
- (void)processPen:(Pen)p;
- (void)deviceAttached:(IOHIDDeviceRef)device;
- (void)deviceRemoved:(IOHIDDeviceRef)device;
- (void)receiveFromDevice:(IOHIDDeviceRef)device report:(uint32_t)rid bytes:(uint8_t *)bytes length:(CFIndex)len;
- (void)selectDevice:(IOHIDDeviceRef)device;
- (IOHIDDeviceRef)preferredDevice;
- (void)publishSnapshot;
- (void)startHID;
- (void)stopHID;
- (void)releasePen;
- (void)flushMotion;
- (void)readSystemBattery;
@end
static void matchCallback(void *ctx, IOReturn result, void *sender, IOHIDDeviceRef dev) {
    (void)sender;
    if (result==kIOReturnSuccess) [(__bridge PenInputEngine *)ctx deviceAttached:dev];
}
static void removeCallback(void *ctx, IOReturn result, void *sender, IOHIDDeviceRef dev) {
    (void)result; (void)sender; [(__bridge PenInputEngine *)ctx deviceRemoved:dev];
}
static void reportCallback(void *ctx, IOReturn result, void *sender, IOHIDReportType type, uint32_t rid, uint8_t *bytes, CFIndex len) {
    (void)type;
    if (result==kIOReturnSuccess && sender && len>0)
        [(__bridge PenInputEngine *)ctx receiveFromDevice:(IOHIDDeviceRef)sender report:rid bytes:bytes length:len];
}
static BOOL deviceUsesUSB(IOHIDDeviceRef device) {
    if (!device) return NO;
    CFTypeRef value=IOHIDDeviceGetProperty(device,CFSTR("ProductID"));
    int product=0;
    return value && CFGetTypeID(value)==CFNumberGetTypeID() &&
        CFNumberGetValue((CFNumberRef)value,kCFNumberIntType,&product) &&
        pen_usb_product((unsigned)product);
}
@implementation PenInputEngine
static const int64_t PenDeviceID=0x377056a;
- (instancetype)init {
    if ((self=[super init])) { snapshotLock=(os_unfair_lock)OS_UNFAIR_LOCK_INIT; ready=dispatch_semaphore_create(0); finished=dispatch_semaphore_create(0); }
    return self;
}
- (void)start {
    if (thread) return;
    thread=[[NSThread alloc] initWithTarget:self selector:@selector(runInput:) object:nil];
    thread.name=@"PenFlow.HID"; thread.qualityOfService=NSQualityOfServiceUserInteractive;
    [thread start];
    dispatch_semaphore_wait(ready,DISPATCH_TIME_FOREVER);
}
- (void)runInput:(id)unused {
    (void)unused;
    @autoreleasepool {
        loop=CFRunLoopGetCurrent(); CFRetain(loop);
        NSPort *port=[NSMachPort port];
        [NSRunLoop.currentRunLoop addPort:port forMode:NSDefaultRunLoopMode];
        eventSource=CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
        dispatch_semaphore_signal(ready);
        while (!NSThread.currentThread.cancelled) {
            @autoreleasepool { CFRunLoopRunInMode(kCFRunLoopDefaultMode,60,false); }
        }
        [self stopHID];
        if (eventSource) { CFRelease(eventSource); eventSource=NULL; }
        [NSRunLoop.currentRunLoop removePort:port forMode:NSDefaultRunLoopMode];
        dispatch_semaphore_signal(finished);
    }
}
- (void)submit:(dispatch_block_t)block {
    if (!loop) return;
    CFRunLoopPerformBlock(loop,kCFRunLoopDefaultMode,block);
    CFRunLoopWakeUp(loop);
}
- (void)shutdown {
    if (!loop) return;
    [self submit:^{ [self stopHID]; [NSThread.currentThread cancel]; CFRunLoopStop(CFRunLoopGetCurrent()); }];
    dispatch_semaphore_wait(finished,DISPATCH_TIME_FOREVER);
    CFRelease(loop); loop=NULL; thread=nil;
}
- (BOOL)selfTest {
    dispatch_semaphore_t done=dispatch_semaphore_create(0);
    __block BOOL ok=NO;
    [self submit:^{
        if (NSThread.isMainThread) { dispatch_semaphore_signal(done); return; }
        // Exercise the real decoder and worker timer without injecting input.
        uint8_t bytes[8]={0xe0,10,0,20,0,100,0,0};
        [self receive:0x81 bytes:bytes length:sizeof(bytes)];
        usbConnected=YES;
        uint8_t usb[10]={0x10,0x20,10,0,0,20,0,0,200,0};
        [self receive:0x10 bytes:usb length:sizeof(usb)];
        NSTimer *timer=[NSTimer timerWithTimeInterval:.002 repeats:NO block:^(NSTimer *unused) {
            (void)unused;
            PenInputSnapshot value=[self snapshot];
            ok=value.packetCount==2 && value.sampleCount==2 && value.pressure==200 && value.usbConnected && !value.pressed;
            dispatch_semaphore_signal(done);
        }];
        [NSRunLoop.currentRunLoop addTimer:timer forMode:NSDefaultRunLoopMode];
    }];
    return dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,3*NSEC_PER_SEC))==0 && ok;
}
- (void)configure:(PenInputConfig)config {
    [self submit:^{
        BOOL reset=permissionPost!=config.permissionPost || nativePressure!=config.nativePressure ||
            curve!=config.curve || memcmp(pressureAnchors,config.pressureAnchors,sizeof(pressureAnchors)) ||
            buttonOne!=config.buttonOne || buttonTwo!=config.buttonTwo ||
            aspect!=config.aspect || rotate!=config.rotate || sessionDelivery!=config.sessionDelivery ||
            !CGRectEqualToRect(targetBounds,config.targetBounds);
        if (reset) [self releasePen];
        else if (directDelivery!=config.directDelivery) [self flushMotion];
        permissionPost=config.permissionPost; nativePressure=config.nativePressure; curve=config.curve;
        memcpy(pressureAnchors,config.pressureAnchors,sizeof(pressureAnchors));
        if (reset) pen_pressure_table(pressureTable,curve,pressureAnchors);
        threshold=config.threshold; smoothing=config.smoothing; doubleClickInterval=config.doubleClickInterval;
        buttonOne=config.buttonOne; buttonTwo=config.buttonTwo; aspect=config.aspect; rotate=config.rotate;
        directDelivery=config.directDelivery; sessionDelivery=config.sessionDelivery; targetBounds=config.targetBounds;
        targetValid=!CGRectIsEmpty(targetBounds);
        screenWidth=targetBounds.size.width-1; screenHeight=targetBounds.size.height-1;
        mapping=pen_mapping(targetBounds.size.width,targetBounds.size.height,aspect,rotate);
        curvatureX=mapping.sx*screenWidth; curvatureY=mapping.sy*screenHeight;
        [self publishSnapshot];
    }];
}
- (void)reconnect { [self submit:^{ [self startHID]; }]; }
- (void)poll { [self submit:^{
    if (pressure && !lastPacket && monotonicSeconds()-reportTime>.6) pressure=0;
    [self readSystemBattery]; [self publishSnapshot];
}]; }
- (void)publishSnapshot {
    PenInputSnapshot next={0};
    next.attached=attached; next.pressed=pressed; next.pressure=pressure; next.sideBits=sideBits; next.usbConnected=usbConnected;
    next.packetCount=packetCount; next.sampleCount=sampleCount; next.sentCount=sentCount;
    next.overflowCount=overflowCount; next.catchupCount=catchupCount;
    next.lastPacket=lastPacket; next.reportTime=reportTime; next.hidFailure=hidFailure;
    next.maxReportTime=maxReportTime; next.maxQueueDelay=maxQueueDelay;
    next.battery=battery; next.batteryKnown=batteryKnown; next.batteryFromSystem=batteryFromSystem;
    memcpy(next.batteryReports,batteryReports,sizeof(batteryReports));
    next.lastHIDReportID=lastHIDReportID; next.lastHIDReportLength=lastHIDReportLength;
    os_unfair_lock_lock(&snapshotLock); snapshot=next; os_unfair_lock_unlock(&snapshotLock);
}
- (PenInputSnapshot)snapshot {
    os_unfair_lock_lock(&snapshotLock); PenInputSnapshot result=snapshot; os_unfair_lock_unlock(&snapshotLock);
    return result;
}
- (void)proximity:(BOOL)enter point:(CGPoint)point {
    if (!nativePressure || inProximity==enter) return;
    CGEventRef e=CGEventCreate(eventSource);
    if (!e) return;
    CGEventSetType(e,kCGEventTabletProximity);
    CGEventSetLocation(e,point);
    CGEventSetIntegerValueField(e,kCGTabletProximityEventEnterProximity,enter);
    CGEventSetIntegerValueField(e,kCGTabletProximityEventPointerType,NSPointingDeviceTypePen);
    CGEventSetIntegerValueField(e,kCGTabletProximityEventVendorID,0x056a);
    CGEventSetIntegerValueField(e,kCGTabletProximityEventTabletID,0x0377);
    CGEventSetIntegerValueField(e,kCGTabletProximityEventDeviceID,PenDeviceID);
    CGEventSetIntegerValueField(e,kCGTabletProximityEventCapabilityMask,0x447); // device, X/Y, buttons, pressure; no tilt
    CGEventPost(sessionDelivery?kCGSessionEventTap:kCGHIDEventTap,e); CFRelease(e);
    inProximity=enter;
}
- (void)postEvent:(CGEventType)type point:(CGPoint)point sample:(PenSample)sample {
    CGEventRef e=CGEventCreateMouseEvent(eventSource,type,point,kCGMouseButtonLeft);
    if (!e) return;
    // Keep a single mouse event number from down through drag to up.
    // Some applications/macOS versions use it to identify one continuous drag.
    if (type==kCGEventLeftMouseDown) {
        strokeNumber=(strokeNumber>=INT32_MAX)?1:strokeNumber+1;
        double now=monotonicSeconds();
        if (previousClickTime>0 && now-previousClickTime<=doubleClickInterval &&
            fabs(point.x-previousClickPoint.x)<=3 && fabs(point.y-previousClickPoint.y)<=3)
            clickCount=MIN(3,clickCount+1);
        else clickCount=1;
        previousClickTime=now; previousClickPoint=point;
    }
    if (type!=kCGEventMouseMoved) {
        CGEventSetIntegerValueField(e,kCGMouseEventNumber,strokeNumber);
        CGEventSetIntegerValueField(e,kCGMouseEventClickState,clickCount);
    }
    if (type==kCGEventLeftMouseDragged || type==kCGEventMouseMoved) {
        CGEventSetFlags(e,CGEventGetFlags(e)|kCGEventFlagMaskNonCoalesced);
        if (postedPointValid) setMouseDelta(e,point,postedPoint);
    }
    // Preserve monotonic event order even when multiple points share a tick.
    CGEventTimestamp timestamp=CGEventGetTimestamp(e);
    if (timestamp<=postedTimestamp) { timestamp=postedTimestamp+1; CGEventSetTimestamp(e,timestamp); }
    postedTimestamp=timestamp;
    if (nativePressure) {
        BOOL contact=(type==kCGEventLeftMouseDown || type==kCGEventLeftMouseDragged);
        double value=contact?pen_pressure_lookup(pressureTable,(unsigned)lround(sample.pressure)):0;
        CGEventSetIntegerValueField(e,kCGMouseEventSubtype,kCGEventMouseSubtypeTabletPoint);
        CGEventSetIntegerValueField(e,kCGTabletEventDeviceID,PenDeviceID);
        CGEventSetIntegerValueField(e,kCGTabletEventPointX,(int64_t)lround(sample.x));
        CGEventSetIntegerValueField(e,kCGTabletEventPointY,(int64_t)lround(sample.y));
        CGEventSetIntegerValueField(e,kCGTabletEventPointButtons,contact?1:0);
        CGEventSetDoubleValueField(e,kCGTabletEventPointPressure,value);
        CGEventSetDoubleValueField(e,kCGMouseEventPressure,value);
    }
    double postBegan=monotonicSeconds();
    CGEventPost(sessionDelivery?kCGSessionEventTap:kCGHIDEventTap,e); CFRelease(e);
    double postEnded=monotonicSeconds();
    // WindowServer can stall briefly when screen capture starts or stops.
    // Avoid amplifying a slow post into a burst of interpolated events.
    if (postEnded-postBegan>.002) deliveryPressureUntil=postEnded+.100;
    postedPoint=point; postedPointValid=YES;
    if (type==kCGEventLeftMouseDragged) ++sentCount;
}
- (void)postNextMotion {
    PenMotion p;
    if (pen_queue_pop(&motionQueue,&p)) {
        double now=monotonicSeconds();
        if (queueSince>0) maxQueueDelay=fmax(maxQueueDelay,now-queueSince);
        [self postEvent:kCGEventLeftMouseDragged point:CGPointMake(p.point.x,p.point.y) sample:p.sample];
        if (!motionQueue.count) queueSince=0;
    }
}
- (void)drainMotion:(NSTimer *)sender {
    (void)sender;
    double now=monotonicSeconds();
    unsigned budget=pen_drain_budget(motionQueue.count,queueSince>0?now-queueSince:0);
    while (budget-- && motionQueue.count) [self postNextMotion];
    if (!motionQueue.count) { [motionTimer invalidate]; motionTimer=nil; queueSince=0; }
    [self publishSnapshot];
}
- (void)flushMotion {
    if (!motionTimer && !motionQueue.count) return;
    [motionTimer invalidate]; motionTimer=nil;
    while (motionQueue.count) [self postNextMotion];
}
- (void)send:(CGEventType)type point:(CGPoint)point sample:(PenSample)sample {
    if (type!=kCGEventLeftMouseDragged || smoother.strength==0 || directDelivery) {
        if (motionTimer || motionQueue.count) [self flushMotion];
        [self postEvent:type point:point sample:sample]; return;
    }
    // Send the first event immediately. Spread subsequent events across
    // run-loop turns, but cap the backlog and never lose/reorder a point.
    if (!motionTimer) {
        [self postEvent:type point:point sample:sample];
        motionTimer=inputTimer(self,@selector(drainMotion:),.002,0);
        return;
    }
    if (motionQueue.count && queueSince>0 && monotonicSeconds()-queueSince>.008) {
        ++catchupCount; [self flushMotion];
        [self postEvent:type point:point sample:sample]; return;
    }
    PenMotion motion={sample,{point.x,point.y}};
    if (!motionQueue.count) queueSince=monotonicSeconds();
    if (!pen_queue_push(&motionQueue,motion)) {
        ++overflowCount; [self postNextMotion];
        (void)pen_queue_push(&motionQueue,motion);
    }
}
- (CGPoint)pointForSample:(PenSample)sample {
    PenPoint pos=pen_map(mapping,sample.x,sample.y);
    return CGPointMake(targetBounds.origin.x+screenWidth*pos.x,
                       targetBounds.origin.y+screenHeight*pos.y);
}
- (void)postSegment:(PenSegment)seg {
    if (pen_same(seg.start,seg.control) && pen_same(seg.control,seg.end)) return;
    // Use unclipped screen-scaled curvature so crossing a cropped edge
    // cannot hide a bend. Offsets and rotation signs cancel in the error.
    double sx=curvatureX, sy=curvatureY;
    PenPoint a={seg.start.x*sx,seg.start.y*sy};
    PenPoint b={seg.control.x*sx,seg.control.y*sy};
    PenPoint c={seg.end.x*sx,seg.end.y*sy};
    unsigned steps=pen_segment_steps(a,b,c,seg,nativePressure,smoother.strength);
    steps=pen_adaptive_steps(steps,motionQueue.count,queueSince>0?monotonicSeconds()-queueSince:0);
    double began=monotonicSeconds();
    if (began<deliveryPressureUntil || (reportTime>0 && began-reportTime>.004)) steps=1;
    double inv=1.0/steps;
    for (unsigned i=1;i<=steps;i++) {
        // Recheck after each post: retain the segment endpoint even if delivery
        // becomes slow mid-segment, but omit optional intermediate points.
        if (i<steps && (monotonicSeconds()<deliveryPressureUntil || monotonicSeconds()-began>.004)) i=steps;
        PenSample sample=i==steps?seg.end:pen_segment_at(seg,i*inv);
        lastPoint=[self pointForSample:sample];
        [self send:kCGEventLeftMouseDragged point:lastPoint sample:sample];
    }
}
- (void)finishTip {
    if (pressed) {
        if (smoother.strength>0) {
            PenSegment tail=pen_smooth_finish(&smoother);
            if (!pen_same(tail.start,tail.end)) [self postSegment:tail];
        }
        [self send:kCGEventLeftMouseUp point:lastPoint sample:smoother.raw];
        pressed=NO;
    }
    if (motionTimer || motionQueue.count) [self flushMotion];
}
- (void)postSide:(PenAction)action phase:(unsigned)phase point:(CGPoint)point {
    CGMouseButton button=action==PenActionLeft?kCGMouseButtonLeft:
        action==PenActionRight?kCGMouseButtonRight:kCGMouseButtonCenter;
    static const CGEventType types[][3]={
        {kCGEventLeftMouseDown,kCGEventLeftMouseDragged,kCGEventLeftMouseUp},
        {kCGEventRightMouseDown,kCGEventRightMouseDragged,kCGEventRightMouseUp},
        {kCGEventOtherMouseDown,kCGEventOtherMouseDragged,kCGEventOtherMouseUp}};
    CGEventType type=types[button][phase];
    CGEventRef e=CGEventCreateMouseEvent(eventSource,type,point,button);
    if (!e) return;
    // Tip and side-button strokes are mutually exclusive.
    if (phase==0) strokeNumber=strokeNumber>=INT32_MAX?1:strokeNumber+1;
    CGEventSetIntegerValueField(e,kCGMouseEventNumber,strokeNumber);
    CGEventSetIntegerValueField(e,kCGMouseEventButtonNumber,button);
    CGEventSetIntegerValueField(e,kCGMouseEventClickState,1);
    CGEventSetFlags(e,CGEventGetFlags(e)|kCGEventFlagMaskNonCoalesced);
    if (phase==1) setMouseDelta(e,point,sidePoint);
    CGEventPost(sessionDelivery?kCGSessionEventTap:kCGHIDEventTap,e); CFRelease(e);
    sidePoint=point; postedPoint=point; postedPointValid=YES;
}
- (void)releasePen {
    [watchdogTimer invalidate]; watchdogTimer=nil;
    hoverValid=NO; lastPacket=0;
    [self finishTip];
    if (heldMouse!=PenActionNone) [self postSide:heldMouse phase:2 point:sidePoint];
    heldMouse=PenActionNone; sideBits=0; suppressTip=NO;
    // Do not retrigger a held physical switch after a reset/reconfiguration.
    sideArmed=NO;
    [self proximity:NO point:lastPoint];
    postedPointValid=NO; queueSince=0;
}
- (void)resetBattery {
    if (activeDevice) { CFRelease(activeDevice); activeDevice=NULL; }
    for (unsigned i=0;i<2;i++) batteryReports[i].length=0;
    lastHIDReportLength=0;
    batteryKnown=NO; batteryFromSystem=NO; [self publishSnapshot];
}
- (void)readSystemBattery {
    if (!activeDevice || (batteryKnown && !batteryFromSystem)) return;
    // Optional real OS-provided percentage from this exact matched Wacom.
    // No Bluetooth requests and no use of the Mac's internal battery.
    CFTypeRef value=IOHIDDeviceGetProperty(activeDevice,CFSTR("BatteryPercent"));
    int percent=-1;
    if (!value || CFGetTypeID(value)!=CFNumberGetTypeID() ||
        !CFNumberGetValue((CFNumberRef)value,kCFNumberIntType,&percent) || percent<0 || percent>100) {
        if (batteryKnown && batteryFromSystem) {
            batteryKnown=NO; batteryFromSystem=NO; [self publishSnapshot];
        }
        return;
    }
    if (!batteryKnown || battery.percent!=(unsigned)percent) {
        battery=(PenBattery){(uint8_t)percent,false}; batteryKnown=YES; batteryFromSystem=YES;
        [self publishSnapshot];
    }
}
- (IOHIDDeviceRef)preferredDevice {
    IOHIDDeviceRef fallback=NULL;
    for (id object in devices) {
        IOHIDDeviceRef device=(__bridge IOHIDDeviceRef)object;
        if (deviceUsesUSB(device)) return device;
        if (!fallback) fallback=device;
    }
    return fallback;
}
- (void)selectDevice:(IOHIDDeviceRef)device {
    if (activeDevice==device) return;
    [self releasePen]; pressure=0; [self resetBattery];
    activeHasPen=NO; usbConnected=deviceUsesUSB(device);
    if (device) { activeDevice=device; CFRetain(activeDevice); }
    attached=device!=NULL;
    [self readSystemBattery]; [self publishSnapshot];
}
- (void)deviceAttached:(IOHIDDeviceRef)device {
    if (!device || !devices || [devices containsObject:(__bridge id)device]) return;
    [devices addObject:(__bridge id)device];
    if (deviceUsesUSB(device)) {
        // Enable tablet reporting mode on the vendor digitizer collection only.
        if (IOHIDDeviceConformsTo(device,0xff0d,1) || IOHIDDeviceConformsTo(device,0xff00,0x0a)) {
            const uint8_t mode[]={0x02,0x02};
            IOReturn rc=IOHIDDeviceSetReport(device,kIOHIDReportTypeFeature,0x02,mode,sizeof(mode));
            if (rc!=kIOReturnSuccess) NSLog(@"PenFlow: USB tablet-mode feature report: 0x%08x",(unsigned)rc);
        }
    }
    hidFailure=0;
    if (!activeDevice || (!activeHasPen && deviceUsesUSB(device) && !usbConnected))
        [self selectDevice:device];
    [self publishSnapshot];
}
- (void)deviceRemoved:(IOHIDDeviceRef)device {
    if (!device || !devices) return;
    [devices removeObject:(__bridge id)device];
    if (device==activeDevice) [self selectDevice:[self preferredDevice]];
}
- (void)receiveFromDevice:(IOHIDDeviceRef)device report:(uint32_t)rid bytes:(uint8_t *)bytes length:(CFIndex)len {
    if (!devices || ![devices containsObject:(__bridge id)device] || len<=0) return;
    if (device!=activeDevice) {
        BOOL incomingUSB=deviceUsesUSB(device);
        if (!pen_switch_source(activeHasPen,usbConnected,incomingUSB)) return;
        Pen samples[PEN_REPORT_SAMPLES];
        size_t count=incomingUSB?decode_usb_pen_report(rid,bytes,(size_t)len,samples):
            decode_pen_report(rid,bytes,(size_t)len,samples);
        if (!count) return;
        [self selectDevice:device];
    }
    [self receive:rid bytes:bytes length:len];
}
- (void)receive:(uint32_t)rid bytes:(uint8_t *)bytes length:(CFIndex)len {
    PenBattery reading;
    BOOL valid=!usbConnected && len>0 && decode_pen_battery(rid,bytes,(size_t)len,&reading);
    lastHIDReportID=rid; lastHIDReportLength=len;
    if (!usbConnected && bytes && len>0 && (rid==0x80 || rid==0x81)) {
        unsigned i=rid-0x80;
        batteryReports[i].length=len; batteryReports[i].first=bytes[0];
        batteryReports[i].b44=len>44?bytes[44]:-1;
        batteryReports[i].b45=len>45?bytes[45]:-1;
        batteryReports[i].valid=valid;
    }
    if (valid && (!batteryKnown || batteryFromSystem || battery.percent!=reading.percent || battery.charging!=reading.charging)) {
        battery=reading; batteryKnown=YES; batteryFromSystem=NO; [self publishSnapshot];
    }
    Pen samples[PEN_REPORT_SAMPLES];
    size_t count=usbConnected?decode_usb_pen_report(rid,bytes,(size_t)len,samples):
        decode_pen_report(rid,bytes,(size_t)len,samples);
    if (!count) { [self publishSnapshot]; return; }
    activeHasPen=YES;
    double began=monotonicSeconds();
    ++packetCount; sampleCount+=count;
    reportTime=began;
    @autoreleasepool {
        for (size_t i=0;i<count;i++) [self processPen:samples[i]];
    }
    maxReportTime=fmax(maxReportTime,monotonicSeconds()-began);
    [self publishSnapshot];
}
- (void)processPen:(Pen)p {
    attached=YES;
    pressure=p.pressure;
    if (!permissionPost || !p.near || !targetValid) {
        if (pressed || inProximity || watchdogTimer) [self releasePen];
        return;
    }
    lastPacket=reportTime;
    if (!watchdogTimer) watchdogTimer=inputTimer(self,@selector(watchdog:),.25,.025);
    PenSample sample={p.x,p.y,p.pressure};
    BOOL down=p.pressure >= (pressed?strokeHold:threshold);
    unsigned bits=p.buttons;
    if (!bits) sideArmed=YES;
    unsigned active=sideArmed?bits:0;
    BOOL sideChanged=active!=sideBits;
    sideBits=active;
    PenAction wanted=active?pen_mouse_action(active,buttonOne,buttonTwo,heldMouse):PenActionNone;
    // Hover repeats and smoothed strokes do not need raw screen mapping.
    if (!sideChanged && !down && !pressed && heldMouse==PenActionNone && !suppressTip &&
        hoverValid && pen_same(sample,hoverSample)) return;
    if (pressed && down && wanted==PenActionNone && heldMouse==PenActionNone && !suppressTip) {
        // Stationary samples still advance EMA; raw mode skips exact duplicates.
        if (smoother.strength>0) [self postSegment:pen_smooth_next(&smoother,sample)];
        else if (!pen_same(smoother.raw,sample)) {
            smoother.raw=sample;
            lastPoint=[self pointForSample:sample];
            [self send:kCGEventLeftMouseDragged point:lastPoint sample:sample];
        }
        return;
    }
    CGPoint pt=[self pointForSample:sample];
    if (wanted!=heldMouse) {
        [self finishTip];
        if (heldMouse!=PenActionNone) [self postSide:heldMouse phase:2 point:pt];
        heldMouse=wanted;
        if (heldMouse!=PenActionNone) {
            [self postSide:heldMouse phase:0 point:pt];
            suppressTip=YES;
        }
    } else if (heldMouse!=PenActionNone && !CGPointEqualToPoint(pt,sidePoint)) {
        [self postSide:heldMouse phase:1 point:pt];
    }
    if (heldMouse!=PenActionNone) { lastPoint=pt; hoverValid=NO; return; }
    if (suppressTip) {
        if (p.pressure==0) suppressTip=NO;
        down=NO;
    }
    if (!sideChanged && !down && !pressed && hoverValid && pen_same(sample,hoverSample)) return;
    [self proximity:YES point:pt];
    if (down) {
        strokeHold=pen_tip_hold(threshold);
        pen_smooth_begin(&smoother,sample,smoothing);
        [self send:kCGEventMouseMoved point:pt sample:sample];
        [self send:kCGEventLeftMouseDown point:pt sample:sample];
    } else {
        if (pressed) [self finishTip];
        [self send:kCGEventMouseMoved point:pt sample:sample];
    }
    lastPoint=pt;
    pressed=down;
    hoverValid=!down; if (hoverValid) hoverSample=sample;
}
- (void)stopHID {
    devices=nil;
    [self releasePen]; attached=NO; pressure=0; usbConnected=NO; activeHasPen=NO; [self resetBattery];
    if (manager) {
        IOHIDManagerUnscheduleFromRunLoop(manager,CFRunLoopGetCurrent(),kCFRunLoopCommonModes);
        IOHIDManagerClose(manager,kIOHIDOptionsTypeNone); CFRelease(manager); manager=NULL;
    }
}
- (void)startHID {
    [self stopHID]; hidFailure=0;
    manager=IOHIDManagerCreate(kCFAllocatorDefault,kIOHIDOptionsTypeNone);
    if (!manager) { hidFailure=-1; [self publishSnapshot]; return; }
    devices=[NSMutableSet set];
    NSArray *matching=@[@{@"VendorID":@0x056a,@"ProductID":@0x0377},
                        @{@"VendorID":@0x056a,@"ProductID":@0x0376},
                        @{@"VendorID":@0x056a,@"ProductID":@0x03c5}];
    IOHIDManagerSetDeviceMatchingMultiple(manager,(__bridge CFArrayRef)matching);
    IOHIDManagerRegisterDeviceMatchingCallback(manager,matchCallback,(__bridge void *)self);
    IOHIDManagerRegisterDeviceRemovalCallback(manager,removeCallback,(__bridge void *)self);
    IOHIDManagerRegisterInputReportCallback(manager,reportCallback,(__bridge void *)self);
    IOHIDManagerScheduleWithRunLoop(manager,CFRunLoopGetCurrent(),kCFRunLoopCommonModes);
    IOReturn rc=IOHIDManagerOpen(manager,kIOHIDOptionsTypeNone);
    if (rc!=kIOReturnSuccess) {
        hidFailure=(int32_t)rc; [self stopHID];
    }
    [self publishSnapshot];
}
- (void)watchdog:(NSTimer *)sender {
    (void)sender;
    if (monotonicSeconds()-lastPacket>0.6) {
        [self releasePen]; pressure=0; [self publishSnapshot];
    }
}
@end

@interface PenFlow : NSObject <NSApplicationDelegate,NSWindowDelegate,NSPopoverDelegate> {
    PenInputEngine *input;
    NSTimer *inputUITimer;
    double maxReportTime,maxQueueDelay;
    unsigned long catchupCount;
    NSTextField *latencyLabel;
    BOOL attached, pressed, aspect, rotate, permissionPost, permissionListen, nativePressure, usbConnected;
    unsigned threshold, pressure, curve, sideBits;
    double pressureAnchors[3], pressureTable[PEN_PRESSURE_MAX+1];
    PenAction buttonOne, buttonTwo;
    NSPopUpButton *buttonOneMenu, *buttonTwoMenu;
    NSTextField *buttonStatus;
    unsigned long packetCount, sampleCount, sentCount, overflowCount;
    PenTestView *testView;
    NSTextField *deliveryLabel;
    unsigned long diagnosticSent, diagnosticOverflow;
    NSUInteger diagnosticReceived;
    double diagnosticTime;
    unsigned long diagnosticPackets, diagnosticSamples;
    BOOL directDelivery, sessionDelivery;
    double smoothing;
    double lastPacket;
    NSString *selected;
    CGRect targetBounds;
    NSString *hidError;
    NSWindow *window;
    NSPopUpButton *screens, *curveMenu;
    NSSwitch *aspectBox, *rotateBox, *nativeBox;
    NSMenuItem *directItem, *sessionItem;
    NSSegmentedControl *profileControl;
    NSPopover *diagnosticPopover, *curvePopover;
    NSButton *curveButton;
    NSSlider *curveSliders[3];
    NSTextField *curveValues[3];
    NSButton *moreButton;
    NSSlider *tipSlider, *smoothSlider;
    NSStepper *tipStepper;
    NSTextField *tipHint, *livePressureLabel;
    PenPressureMeter *livePressureBar, *previewBar;
    PenCurveView *curveGraph;
    NSTextField *previewLabel;
    double previewTable[PEN_PRESSURE_MAX+1], meterTime;
    NSTimer *meterTimer;
    NSString *meterState;
    NSTextField *smoothValue, *diagnosticLabel;
    NSTextField *tipValue, *statusLabel, *permissionLabel, *pressureLabel;
    PenPressureMeter *pressureBar;
    NSStatusItem *statusItem;
    NSMenuItem *batteryItem;
    PenBatteryView *batteryView;
    PenBattery battery;
    BOOL batteryKnown, batteryFromSystem;
    NSTextField *batteryDiag[2], *batterySourceLabel;
    struct { CFIndex length; int first, b44, b45; BOOL valid; } batteryReports[2];
    uint32_t lastHIDReportID;
    CFIndex lastHIDReportLength;
    NSTimer *permissionTimer, *uiTimer;
    NSString *shownState;
}
- (void)syncProfile;
- (void)updateDiagnostics;
- (void)updateMapping;
- (void)updatePressureMeter;
- (void)syncCurveEditor;
- (void)rebuildCurvePreview;
- (void)stopMeter;
- (void)changePressure:(id)sender;
- (void)syncTip;
- (void)updateTipLabels;
- (void)publishInputConfig;
- (void)readInputSnapshot;
@end

@implementation PenFlow
- (void)publishInputConfig {
    if (!input) return;
    PenInputConfig config={0};
    config.permissionPost=permissionPost; config.nativePressure=nativePressure;
    config.aspect=aspect; config.rotate=rotate; config.directDelivery=directDelivery; config.sessionDelivery=sessionDelivery;
    config.threshold=threshold; config.curve=curve; config.smoothing=smoothing;
    config.doubleClickInterval=NSEvent.doubleClickInterval;
    memcpy(config.pressureAnchors,pressureAnchors,sizeof(pressureAnchors));
    config.buttonOne=buttonOne; config.buttonTwo=buttonTwo; config.targetBounds=targetBounds;
    [input configure:config];
}
- (void)readInputSnapshot {
    if (!input) return;
    PenInputSnapshot next=[input snapshot];
    BOOL batteryChanged=batteryKnown!=next.batteryKnown || batteryFromSystem!=next.batteryFromSystem ||
        battery.percent!=next.battery.percent || battery.charging!=next.battery.charging;
    BOOL statusChanged=attached!=next.attached || usbConnected!=next.usbConnected || (lastPacket!=0)!=(next.lastPacket!=0);
    BOOL pressureChanged=pressure!=next.pressure || pressed!=next.pressed || sideBits!=next.sideBits;
    attached=next.attached; usbConnected=next.usbConnected; pressed=next.pressed; pressure=next.pressure; sideBits=next.sideBits;
    lastPacket=next.lastPacket;
    packetCount=next.packetCount; sampleCount=next.sampleCount; sentCount=next.sentCount; overflowCount=next.overflowCount;
    catchupCount=next.catchupCount; maxReportTime=next.maxReportTime; maxQueueDelay=next.maxQueueDelay;
    NSString *error=next.hidFailure==-1?@"Не удалось создать HID-интерфейс":next.hidFailure?[NSString stringWithFormat:@"HID: 0x%08x",(unsigned)next.hidFailure]:nil;
    if ((hidError!=nil)!=(error!=nil) || (error && ![hidError isEqualToString:error])) { hidError=error; statusChanged=YES; }
    battery=next.battery; batteryKnown=next.batteryKnown; batteryFromSystem=next.batteryFromSystem;
    memcpy(batteryReports,next.batteryReports,sizeof(batteryReports));
    lastHIDReportID=next.lastHIDReportID; lastHIDReportLength=next.lastHIDReportLength;
    if (batteryChanged) [self refreshBattery];
    if (statusChanged || (pressureChanged && window.isVisible && !window.isMiniaturized)) [self refreshStatus];
}
- (void)inputUITick:(NSTimer *)timer {
    (void)timer; [self readInputSnapshot];
}
- (void)startInputUITimer {
    [inputUITimer invalidate];
    BOOL visible=window.isVisible && !window.isMiniaturized;
    inputUITimer=repeatTimer(self,@selector(inputUITick:),visible?1.0/60.0:.25,visible?.002:.05);
}
- (void)startHID { [self publishInputConfig]; [input reconnect]; }
- (void)refreshBattery {
    NSString *description=@"Заряд планшета: нет данных";
    if (batteryKnown)
        description=[NSString stringWithFormat:@"Заряд планшета: %u%%%@",(unsigned)battery.percent,
            batteryFromSystem?@" · macOS (статус зарядки неизвестен)":battery.charging?@" · зарядка":@""];
    [batteryView showBattery:battery known:batteryKnown];
    if (![batteryView.toolTip isEqualToString:description]) {
        batteryView.toolTip=description;
        [batteryView setAccessibilityLabel:description];
    }
    if (![batteryItem.title isEqualToString:description]) batteryItem.title=description;
}
- (void)refreshStatus {
    NSString *state;
    NSColor *color;
    if (hidError) { state=hidError; color=NSColor.systemRedColor; }
    else if (!attached) { state=@"Ожидание планшета · USB / Bluetooth"; color=NSColor.secondaryLabelColor; }
    else {
        NSString *transport=usbConnected?@"USB":@"Bluetooth";
        if (!permissionPost) { state=[transport stringByAppendingString:@" · нужен доступ"]; color=NSColor.systemOrangeColor; }
        else if (lastPacket==0) { state=[transport stringByAppendingString:@" · поднесите перо"]; color=NSColor.secondaryLabelColor; }
        else { state=[transport stringByAppendingString:@" · активно"]; color=NSColor.systemGreenColor; }
    }
    if (![shownState isEqualToString:state]) {
        shownState=state;
        statusItem.button.toolTip=[NSString stringWithFormat:@"PenFlow — %@",state];
    }
    if (!window.isVisible) return;
    if (![statusLabel.stringValue isEqualToString:state]) {
        statusLabel.stringValue=state; statusLabel.textColor=color; statusLabel.toolTip=state;
    }
    [self updatePressureMeter];
    if (!diagnosticPopover.shown) return;
    static NSString *const buttonStates[]={@"Кнопки: 1 ○    2 ○",@"Кнопки: 1 ●    2 ○",@"Кнопки: 1 ○    2 ●",@"Кнопки: 1 ●    2 ●"};
    NSString *buttons=buttonStates[sideBits&3u];
    if (![buttonStatus.stringValue isEqualToString:buttons]) buttonStatus.stringValue=buttons;
    if (pressureBar.value!=pressure) {
        pressureBar.value=pressure;
        pressureLabel.stringValue=[NSString stringWithFormat:@"%u / 4095",pressure];
    }
}
- (void)updatePressureMeter {
    if (!window.isVisible || window.isMiniaturized) return;
    NSString *state=pressed?@"Касание":!permissionPost?@"Нет доступа":
        pressure==0?@"Нет касания":pressure<threshold?@"Ниже порога":@"Без штриха";
    unsigned mapped=(unsigned)lround(PEN_PRESSURE_MAX*pen_pressure_lookup(pressureTable,pressure));
    BOOL changed=livePressureBar.value!=mapped;
    if (changed) [livePressureBar target:mapped];
    if (changed || meterState!=state) {
        livePressureLabel.stringValue=[NSString stringWithFormat:@"%@ · %u / %u",state,mapped,PEN_PRESSURE_MAX];
        meterState=state;
    }
    if (curvePopover.shown) {
        unsigned preview=(unsigned)lround(PEN_PRESSURE_MAX*pen_pressure_lookup(previewTable,pressure));
        if (previewBar.value!=preview) {
            [previewBar target:preview];
            previewLabel.stringValue=[NSString stringWithFormat:@"Предпросмотр: %u / %u",preview,PEN_PRESSURE_MAX];
            changed=YES;
        }
    }
    if (changed && !meterTimer) {
        meterTime=monotonicSeconds();
        meterTimer=repeatTimer(self,@selector(animateMeters:),1.0/60.0,.002);
    }
}
- (void)stopMeter {
    [meterTimer invalidate]; meterTimer=nil;
    // Snap on hiding, so reopening never resumes stale animation.
    livePressureBar.value=livePressureBar.value;
    previewBar.value=previewBar.value;
}
- (void)animateMeters:(NSTimer *)sender {
    (void)sender;
    if (!window.isVisible || window.isMiniaturized) { [self stopMeter]; return; }
    [self updatePressureMeter];
    double now=monotonicSeconds(), dt=now-meterTime; meterTime=now;
    BOOL moving=[livePressureBar advance:dt];
    if (curvePopover.shown) moving=[previewBar advance:dt] || moving;
    if (!moving) [self stopMeter];
}
- (void)refreshPermissionLabel {
    if (!diagnosticPopover.shown) return;
    NSString *value=[NSString stringWithFormat:@"Курсор: %@  ·  Ввод: %@",permissionPost?@"разрешён":@"нет доступа",permissionListen?@"разрешён":@"проверьте доступ"];
    if (![permissionLabel.stringValue isEqualToString:value]) permissionLabel.stringValue=value;
}
- (void)poll:(NSTimer *)sender {
    (void)sender;
    BOOL oldListen=permissionListen, oldPost=permissionPost;
    permissionPost=CGPreflightPostEventAccess(); permissionListen=CGPreflightListenEventAccess();
    if (oldListen!=permissionListen || oldPost!=permissionPost) {
        [self publishInputConfig]; [self refreshPermissionLabel];
    }
    if (!oldListen && permissionListen && !attached) [self startHID];
    else [input poll];
    [self readInputSnapshot]; [self refreshStatus];
    if (!uiTimer && window.isVisible) [self updateDiagnostics];
}
- (void)updateUI:(NSTimer *)sender {
    (void)sender; [self refreshStatus]; [self updateDiagnostics];
}
- (void)snapshotDiagnostics:(double)now received:(NSUInteger)received {
    diagnosticTime=now; diagnosticPackets=packetCount; diagnosticSamples=sampleCount;
    diagnosticSent=sentCount; diagnosticOverflow=overflowCount; diagnosticReceived=received;
}
- (void)updateDiagnostics {
    if (diagnosticPopover.shown) {
        NSString *latency=[NSString stringWithFormat:@"Макс. обработка %.2f мс · очередь %.2f мс · догон: %lu",maxReportTime*1000,maxQueueDelay*1000,catchupCount];
        if (![latencyLabel.stringValue isEqualToString:latency]) latencyLabel.stringValue=latency;
        for (unsigned i=0;i<2;i++) {
            NSString *line;
            if (!batteryReports[i].length) line=[NSString stringWithFormat:@"0x%02X: нет отчётов",0x80+i];
            else {
                NSString *a=batteryReports[i].b44<0?@"—":[NSString stringWithFormat:@"%02X",(unsigned)batteryReports[i].b44];
                NSString *b=batteryReports[i].b45<0?@"—":[NSString stringWithFormat:@"%02X",(unsigned)batteryReports[i].b45];
                line=[NSString stringWithFormat:@"0x%02X: %ld байт · [0]=%02X [44]=%@ [45]=%@ · %@",0x80+i,(long)batteryReports[i].length,(unsigned)batteryReports[i].first,a,b,batteryReports[i].valid?@"OK":@"нет заряда"];
            }
            if (![batteryDiag[i].stringValue isEqualToString:line]) batteryDiag[i].stringValue=line;
        }
        NSString *source=batteryKnown?(batteryFromSystem?@"macOS":@"HID"):@"нет данных";
        NSString *line=lastHIDReportLength?[NSString stringWithFormat:@"Батарея: %@ · последний HID 0x%02X, %ld байт",source,lastHIDReportID,(long)lastHIDReportLength]:[NSString stringWithFormat:@"Батарея: %@ · HID ещё не получен",source];
        if (![batterySourceLabel.stringValue isEqualToString:line]) batterySourceLabel.stringValue=line;
    }
    double now=monotonicSeconds();
    double elapsed=now-diagnosticTime;
    if (elapsed>=1.0) {
        if (packetCount!=diagnosticPackets)
            diagnosticLabel.stringValue=[NSString stringWithFormat:@"Последний HID: %.0f пак./с · %.0f точек/с",
                (packetCount-diagnosticPackets)/elapsed,(sampleCount-diagnosticSamples)/elapsed];
        NSUInteger received=testView.received;
        NSUInteger delta=received>=diagnosticReceived?received-diagnosticReceived:received;
        if (sentCount!=diagnosticSent || delta)
            deliveryLabel.stringValue=[NSString stringWithFormat:@"Последние: отправлено %.0f/с · полотно %.0f/с · очередь %.0f/с",
                (sentCount-diagnosticSent)/elapsed,delta/elapsed,(overflowCount-diagnosticOverflow)/elapsed];
        [self snapshotDiagnostics:now received:received];
    }
}
- (void)resolveTarget {
    targetBounds=CGDisplayBounds((CGDirectDisplayID)screens.selectedItem.tag);
    [self updateMapping];
}
- (void)updateMapping {
    [self publishInputConfig];
}
- (void)refreshScreens {
    [screens removeAllItems];
    [screens addItemWithTitle:@"Основной монитор (автоматически)"];
    CGDirectDisplayID mainDisplay=CGMainDisplayID();
    screens.lastItem.representedObject=MainScreenKey; screens.lastItem.tag=mainDisplay;
    NSInteger index=0;
    NSUInteger screenNumber=0;
    for (NSScreen *s in NSScreen.screens) {
        CGDirectDisplayID d=screenID(s);
        CGRect r=CGDisplayBounds(d);
        NSString *key=screenKey(d);
        NSString *label=[NSString stringWithFormat:@"%lu. %@ — %.0f × %.0f%@",(unsigned long)++screenNumber,s.localizedName,r.size.width,r.size.height,d==mainDisplay?@" (основной)":@""];
        [screens addItemWithTitle:label];
        screens.lastItem.representedObject=key; screens.lastItem.tag=d;
        if ([selected isEqualToString:key]) index=screens.numberOfItems-1;
    }
    if (index==0 && ![selected isEqualToString:MainScreenKey]) {
        [screens addItemWithTitle:@"Выбранный недоступен → основной"];
        screens.lastItem.representedObject=selected; screens.lastItem.tag=mainDisplay; index=screens.numberOfItems-1;
    }
    [screens selectItemAtIndex:index]; [self resolveTarget];
}
- (void)screensChanged:(NSNotification *)n { (void)n; [self refreshScreens]; }
- (void)loadPrefs {
    NSUserDefaults *d=NSUserDefaults.standardUserDefaults;
    [d registerDefaults:defaultPrefs()];
    selected=[d stringForKey:@"Screen"] ?: MainScreenKey;
    aspect=[d boolForKey:@"Aspect"]; rotate=[d boolForKey:@"Rotate"];
    nativePressure=[d boolForKey:@"NativePressure"]; curve=(unsigned)MAX(0,MIN(PEN_CURVE_CUSTOM,[d integerForKey:@"Curve"]));
    double minimum=0;
    for (unsigned i=0;i<3;i++) {
        minimum=fmax(minimum,clamp01([d doubleForKey:PressureKeys[i]]/100));
        pressureAnchors[i]=minimum;
    }
    pen_pressure_table(pressureTable,curve,pressureAnchors);
    threshold=(unsigned)MAX(1,MIN(1024,[d integerForKey:@"Threshold"]));
    smoothing=clamp01([d doubleForKey:@"Smoothing"]);
    directDelivery=[d boolForKey:@"DirectDelivery"];
    sessionDelivery=[d boolForKey:@"SessionDelivery"];
    buttonOne=pen_action_from_pref([d integerForKey:@"PenButton1"]);
    buttonTwo=pen_action_from_pref([d integerForKey:@"PenButton2"]);
}
- (void)syncControls {
    directItem.state=directDelivery;
    sessionItem.state=sessionDelivery;
    [buttonOneMenu selectItemWithTag:buttonOne]; [buttonTwoMenu selectItemWithTag:buttonTwo];
    [self syncProfile];
    aspectBox.state=aspect;
    rotateBox.state=rotate;
    nativeBox.state=nativePressure;
    [curveMenu selectItemAtIndex:curve]; curveMenu.enabled=nativePressure;
    [self syncTip];
    smoothSlider.doubleValue=smoothing*100; smoothValue.stringValue=[NSString stringWithFormat:@"%.0f%%",smoothing*100];
    [self refreshStatus];
}
- (void)changeScreen:(id)sender { (void)sender; selected=screens.selectedItem.representedObject ?: MainScreenKey; [self resolveTarget]; [NSUserDefaults.standardUserDefaults setObject:selected forKey:@"Screen"]; }
- (void)changeMapping:(id)sender { (void)sender; aspect=aspectBox.state==NSControlStateValueOn; rotate=rotateBox.state==NSControlStateValueOn; [self updateMapping]; NSUserDefaults *d=NSUserDefaults.standardUserDefaults; [d setBool:aspect forKey:@"Aspect"]; [d setBool:rotate forKey:@"Rotate"]; }
- (void)syncTip {
    tipSlider.doubleValue=pen_tip_to_slider(threshold);
    [self updateTipLabels];
}
- (void)updateTipLabels {
    tipStepper.integerValue=threshold;
    tipValue.stringValue=[NSString stringWithFormat:@"%u",threshold];
    tipHint.stringValue=[NSString stringWithFormat:@"Начало от %u · удержание от %u · со следующего штриха",threshold,pen_tip_hold(threshold)];
}
- (void)changeTip:(id)sender {
    unsigned value=sender==tipStepper?(unsigned)tipStepper.integerValue:pen_tip_from_slider(tipSlider.doubleValue);
    if (threshold==value) return;
    threshold=value; [self publishInputConfig];
    // Do not snap the thumb while it is being dragged along the cubic scale.
    if (sender==tipSlider) [self updateTipLabels]; else [self syncTip];
    [self updatePressureMeter];
    [NSUserDefaults.standardUserDefaults setInteger:threshold forKey:@"Threshold"];
}
- (void)changeButtons:(id)sender {
    (void)sender; 
    buttonOne=pen_action_from_pref(buttonOneMenu.selectedItem.tag);
    buttonTwo=pen_action_from_pref(buttonTwoMenu.selectedItem.tag);
    [self publishInputConfig];
    NSUserDefaults *d=NSUserDefaults.standardUserDefaults;
    [d setInteger:buttonOne forKey:@"PenButton1"]; [d setInteger:buttonTwo forKey:@"PenButton2"];
    [self refreshStatus];
}
- (void)changeSession:(id)sender {
    (void)sender; sessionDelivery=!sessionDelivery; sessionItem.state=sessionDelivery; [self publishInputConfig];
    [NSUserDefaults.standardUserDefaults setBool:sessionDelivery forKey:@"SessionDelivery"]; [self refreshStatus];
}
- (void)changeDelivery:(id)sender {
    (void)sender; directDelivery=!directDelivery; directItem.state=directDelivery; [self publishInputConfig];
    [NSUserDefaults.standardUserDefaults setBool:directDelivery forKey:@"DirectDelivery"];
}
- (void)changeSmoothing:(id)sender {
    (void)sender;
    double value=clamp01(smoothSlider.doubleValue/100); if (smoothing==value) return;
    smoothing=value; [self publishInputConfig]; smoothValue.stringValue=[NSString stringWithFormat:@"%.0f%%",smoothing*100];
    [self syncProfile];
    [NSUserDefaults.standardUserDefaults setDouble:smoothing forKey:@"Smoothing"];
}
- (void)changePressure:(id)sender {
    (void)sender;
    BOOL nextNative=nativeBox.state==NSControlStateValueOn;
    unsigned nextCurve=(unsigned)MAX(0,curveMenu.indexOfSelectedItem);
    if (nativePressure==nextNative && curve==nextCurve) return;
    NSUserDefaults *d=NSUserDefaults.standardUserDefaults;
    if (nativePressure!=nextNative) { nativePressure=nextNative; [d setBool:nativePressure forKey:@"NativePressure"]; }
    if (curve!=nextCurve) { curve=nextCurve; pen_pressure_table(pressureTable,curve,pressureAnchors); [d setInteger:curve forKey:@"Curve"]; }
    curveMenu.enabled=nativePressure; [self publishInputConfig]; [self refreshStatus];
}
- (void)rebuildCurvePreview {
    double anchors[3];
    for (unsigned i=0;i<3;i++) anchors[i]=curveSliders[i].doubleValue/100;
    pen_pressure_table(previewTable,PEN_CURVE_CUSTOM,anchors);
    [curveGraph showTable:previewTable];
    [self updatePressureMeter];
}
- (void)syncCurveEditor {
    for (unsigned i=0;i<3;i++)
        curveValues[i].stringValue=[NSString stringWithFormat:@"%.1f%%",curveSliders[i].doubleValue];
    [self rebuildCurvePreview];
}
- (void)editCurve:(id)sender {
    (void)sender;
    [diagnosticPopover close];
    for (unsigned i=0;i<3;i++) curveSliders[i].doubleValue=pressureAnchors[i]*100;
    [self syncCurveEditor];
    unsigned initial=(unsigned)lround(PEN_PRESSURE_MAX*pen_pressure_lookup(previewTable,pressure));
    previewBar.value=initial;
    previewLabel.stringValue=[NSString stringWithFormat:@"Предпросмотр: %u / %u",initial,PEN_PRESSURE_MAX];
    [curvePopover showRelativeToRect:curveButton.bounds ofView:curveButton preferredEdge:NSRectEdgeMaxY];
    [self updatePressureMeter];
}
- (void)adjustCurve:(NSSlider *)sender {
    NSInteger i=sender.tag;
    double lo=i>0?curveSliders[i-1].doubleValue:0;
    double hi=i<2?curveSliders[i+1].doubleValue:100;
    double value=MAX(lo,MIN(hi,round(sender.doubleValue*10)/10));
    sender.doubleValue=value;
    curveValues[i].stringValue=[NSString stringWithFormat:@"%.1f%%",value];
    [self rebuildCurvePreview];
}
- (void)resetCurveEditor:(id)sender {
    (void)sender;
    for (unsigned i=0;i<3;i++) curveSliders[i].doubleValue=25*(i+1);
    [self syncCurveEditor];
}
- (void)applyCurve:(id)sender {
    (void)sender; 
    NSUserDefaults *d=NSUserDefaults.standardUserDefaults;
    for (unsigned i=0;i<3;i++) {
        pressureAnchors[i]=curveSliders[i].doubleValue/100.0;
        [d setDouble:curveSliders[i].doubleValue forKey:PressureKeys[i]];
    }
    curve=PEN_CURVE_CUSTOM; [d setInteger:curve forKey:@"Curve"];
    pen_pressure_table(pressureTable,curve,pressureAnchors); [curveMenu selectItemAtIndex:curve]; [self publishInputConfig];
    [curvePopover close]; [self refreshStatus];
}
- (void)reset:(id)sender {
    (void)sender; [curvePopover close]; 
    NSUserDefaults *d=NSUserDefaults.standardUserDefaults;
    NSDictionary *defaults=defaultPrefs();
    for (NSString *key in defaults) [d setObject:defaults[key] forKey:key];
    [self loadPrefs]; [self syncControls]; [self refreshScreens];
}
- (void)requestPermissions:(id)sender {
    (void)sender;
    if (!CGPreflightPostEventAccess()) CGRequestPostEventAccess();
    if (!CGPreflightListenEventAccess()) CGRequestListenEventAccess();
    [self poll:nil];
    NSAlert *alert=[[NSAlert alloc] init]; alert.messageText=@"Разрешения PenFlow";
    alert.informativeText=@"System Settings → Privacy & Security. Разрешите PenFlow управление курсором (Device Control and Data Access / Accessibility) и, если нужно, Input Monitoring. После изменений полностью закройте PenFlow и откройте его снова.";
    [alert addButtonWithTitle:@"OK"]; [alert beginSheetModalForWindow:window completionHandler:nil];
}
- (void)reconnect:(id)sender {
    (void)sender; permissionPost=CGPreflightPostEventAccess(); permissionListen=CGPreflightListenEventAccess();
    [self startHID]; [self refreshPermissionLabel];
}
- (NSTextField *)label:(NSString *)s frame:(NSRect)f parent:(NSView *)v {
    NSTextField *t=[NSTextField labelWithString:s]; t.font=[NSFont systemFontOfSize:12]; t.frame=f; [v addSubview:t]; return t;
}
- (NSButton *)button:(NSString *)s frame:(NSRect)f action:(SEL)a parent:(NSView *)v {
    NSButton *b=[NSButton buttonWithTitle:s target:self action:a];
    b.bezelStyle=NSBezelStyleRounded; b.controlSize=NSControlSizeSmall;
    b.font=[NSFont systemFontOfSize:11 weight:NSFontWeightMedium]; b.frame=f; [v addSubview:b]; return b;
}
- (NSSwitch *)toggle:(NSString *)title frame:(NSRect)f action:(SEL)action parent:(NSView *)v {
    // A 24 pt row with a fixed trailing switch column and an 8 pt gap.
    [self label:title frame:NSMakeRect(NSMinX(f),NSMinY(f)+4,NSWidth(f)-48,16) parent:v];
    NSSwitch *control=[[NSSwitch alloc] initWithFrame:NSMakeRect(NSMaxX(f)-40,NSMinY(f),40,24)];
    control.controlSize=NSControlSizeSmall; control.target=self; control.action=action;
    [control setAccessibilityLabel:title]; [v addSubview:control];
    return control;
}
- (void)clearTest:(id)sender { (void)sender; [testView clear]; diagnosticReceived=0; }
- (void)syncProfile {
    profileControl.selectedSegment=fabs(smoothing)<.00001?0:fabs(smoothing-.55)<.00001?1:fabs(smoothing-1)<.00001?2:-1;
}
- (void)preset:(NSSegmentedControl *)sender {
    NSInteger i=sender.selectedSegment; if (i<0 || i>2) return;
    smoothSlider.doubleValue=i==0?0:i==1?55:100;
    [self changeSmoothing:nil];
}
- (NSView *)card:(NSRect)rect title:(NSString *)title symbol:(NSString *)symbol parent:(NSView *)parent {
    PenCardView *card=[[PenCardView alloc] initWithFrame:rect];
    [parent addSubview:card];
    NSImageView *image=[[NSImageView alloc] initWithFrame:NSMakeRect(12,rect.size.height-28,16,16)];
    image.image=[NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil];
    image.contentTintColor=NSColor.secondaryLabelColor; image.imageScaling=NSImageScaleProportionallyDown;
    [card addSubview:image];
    NSTextField *label=[self label:title frame:NSMakeRect(36,rect.size.height-28,rect.size.width-48,16) parent:card];
    label.font=[NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
    NSRect titleFrame=label.frame; titleFrame.size.width=MIN(titleFrame.size.width,ceil(label.intrinsicContentSize.width/4)*4+4); label.frame=titleFrame;
    return card;
}
- (NSSlider *)slider:(NSRect)rect min:(double)min max:(double)max action:(SEL)action parent:(NSView *)parent {
    NSSlider *slider=[[NSSlider alloc] initWithFrame:rect];
    slider.controlSize=NSControlSizeSmall; slider.minValue=min; slider.maxValue=max; slider.continuous=YES;
    slider.target=self; slider.action=action; [parent addSubview:slider]; return slider;
}
- (PenPressureMeter *)meter:(NSRect)rect label:(NSString *)label tooltip:(NSString *)tip parent:(NSView *)parent {
    PenPressureMeter *meter=[[PenPressureMeter alloc] initWithFrame:rect];
    [meter setAccessibilityLabel:label]; meter.toolTip=tip; [parent addSubview:meter]; return meter;
}
- (NSPopover *)popoverWidth:(CGFloat)width height:(CGFloat)height {
    NSPopover *p=[[NSPopover alloc] init]; p.behavior=NSPopoverBehaviorTransient; p.animates=NO;
    NSViewController *vc=[[NSViewController alloc] init];
    vc.view=[[NSView alloc] initWithFrame:NSMakeRect(0,0,width,height)];
    p.contentViewController=vc; p.contentSize=vc.view.frame.size; return p;
}
- (NSPopUpButton *)popup:(NSRect)rect items:(NSArray<NSString *> *)items action:(SEL)action parent:(NSView *)parent {
    NSPopUpButton *popup=[[NSPopUpButton alloc] initWithFrame:rect pullsDown:NO];
    popup.controlSize=NSControlSizeSmall; popup.font=[NSFont systemFontOfSize:12];
    [popup addItemsWithTitles:items]; popup.target=self; popup.action=action; [parent addSubview:popup]; return popup;
}
- (NSPopUpButton *)buttonMenu:(NSRect)rect parent:(NSView *)parent {
    NSPopUpButton *popup=[self popup:rect items:@[@"Нет действия",@"Левый клик",@"Правый клик",@"Средний клик"] action:@selector(changeButtons:) parent:parent];
    const PenAction actions[]={PenActionNone,PenActionLeft,PenActionRight,PenActionMiddle};
    for (NSInteger i=0;i<4;i++) [popup itemAtIndex:i].tag=actions[i];
    return popup;
}
- (void)confirmReset:(id)sender {
    (void)sender;
    NSAlert *alert=[[NSAlert alloc] init]; alert.messageText=@"Сбросить настройки PenFlow?";
    alert.informativeText=@"Все параметры пера, кнопок и экрана вернутся к значениям по умолчанию.";
    [alert addButtonWithTitle:@"Сбросить"]; [alert addButtonWithTitle:@"Отмена"];
    [alert beginSheetModalForWindow:window completionHandler:^(NSModalResponse response) {
        if (response==NSAlertFirstButtonReturn) [self reset:nil];
    }];
}
- (void)showDiagnostics:(id)sender {
    (void)sender;
    if (diagnosticPopover.shown) { [diagnosticPopover close]; return; }
    [diagnosticPopover showRelativeToRect:moreButton.bounds ofView:moreButton preferredEdge:NSRectEdgeMaxY];
    [self refreshStatus]; [self refreshPermissionLabel]; [self updateDiagnostics];
    if (!uiTimer) uiTimer=repeatTimer(self,@selector(updateUI:),.25,.05);
}
- (void)about:(id)sender { (void)sender; [NSApp orderFrontStandardAboutPanel:nil]; }
- (void)showMore:(NSButton *)sender {
    [curvePopover close]; [diagnosticPopover close];
    NSMenu *menu=sender.menu;
    [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(0,0) inView:sender];
}
- (NSMenuItem *)menuItem:(NSString *)title action:(SEL)action symbol:(NSString *)symbol menu:(NSMenu *)menu {
    NSMenuItem *item=[menu addItemWithTitle:title action:action keyEquivalent:@""];
    item.target=self;
    if (symbol) item.image=[NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil];
    return item;
}
- (void)makeWindow {
    // Main window: 4 pt grid, 16 pt outer margin, 12 pt gutters/insets.
    // The native controls keep their own platform-specific drawing insets.
    const CGFloat margin=16, gap=12, inset=12;
    const CGFloat width=720;
    const CGFloat leftWidth=372, rightWidth=width-2*margin-gap-leftWidth;
    const CGFloat rightX=margin+leftWidth+gap;
    const CGFloat lowerY=margin, lowerHeight=128, upperHeight=256;
    const CGFloat upperY=lowerY+lowerHeight+gap;
    const CGFloat actionY=upperY+upperHeight+gap, actionHeight=24;
    const CGFloat documentHeight=actionY+actionHeight+margin;
    CGFloat height=MIN(documentHeight,MAX(320.0,NSScreen.mainScreen.visibleFrame.size.height-50.0));
    window=[[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,width,height) styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskMiniaturizable backing:NSBackingStoreBuffered defer:NO];
    window.title=@"PenFlow"; window.releasedWhenClosed=NO; window.delegate=self;
    NSScrollView *scroll=[[NSScrollView alloc] initWithFrame:window.contentView.bounds];
    scroll.autoresizingMask=NSViewWidthSizable|NSViewHeightSizable; scroll.hasVerticalScroller=YES; scroll.autohidesScrollers=YES; scroll.scrollerStyle=NSScrollerStyleOverlay; scroll.drawsBackground=NO;
    NSView *v=[[NSView alloc] initWithFrame:NSMakeRect(0,0,width,documentHeight)];
    scroll.documentView=v; window.contentView=scroll;

    // One compact status row: fixed-width controls, equal 12 pt gaps.
    // No duplicate application identity; the native title bar already names it.
    const CGFloat moreWidth=32, batteryWidth=64;
    const CGFloat moreX=width-margin-moreWidth;
    const CGFloat batteryX=moreX-gap-batteryWidth;
    const CGFloat labelY=actionY+(actionHeight-16)/2;
    statusLabel=[self label:@"Ожидание планшета · USB / Bluetooth" frame:NSMakeRect(margin,labelY,batteryX-gap-margin,16) parent:v];
    statusLabel.font=[NSFont systemFontOfSize:12]; statusLabel.textColor=NSColor.secondaryLabelColor;
    statusLabel.lineBreakMode=NSLineBreakByTruncatingTail;
    batteryView=[[PenBatteryView alloc] initWithFrame:NSMakeRect(batteryX,actionY,batteryWidth,actionHeight)];
    [batteryView setAccessibilityElement:YES];
    [batteryView setAccessibilityRole:NSAccessibilityImageRole];
    [v addSubview:batteryView];
    moreButton=[self button:@"⋯" frame:NSMakeRect(moreX,actionY,moreWidth,actionHeight) action:@selector(showMore:) parent:v];
    moreButton.toolTip=@"Дополнительные настройки"; [moreButton setAccessibilityLabel:@"Дополнительные настройки"];
    NSMenu *more=[[NSMenu alloc] initWithTitle:@"Дополнительно"]; more.autoenablesItems=NO;
    directItem=[self menuItem:@"Минимум задержки" action:@selector(changeDelivery:) symbol:@"bolt" menu:more];
    sessionItem=[self menuItem:@"Совместимость с ПО" action:@selector(changeSession:) symbol:@"cursorarrow" menu:more];
    [more addItem:NSMenuItem.separatorItem];
    [self menuItem:@"Диагностика…" action:@selector(showDiagnostics:) symbol:@"waveform.path" menu:more];
    [self menuItem:@"Разрешения…" action:@selector(requestPermissions:) symbol:@"lock.shield" menu:more];
    [self menuItem:@"Переподключить" action:@selector(reconnect:) symbol:@"arrow.triangle.2.circlepath" menu:more];
    [self menuItem:@"Сбросить настройки…" action:@selector(confirmReset:) symbol:@"arrow.counterclockwise" menu:more];
    [more addItem:NSMenuItem.separatorItem];
    [self menuItem:@"О PenFlow" action:@selector(about:) symbol:@"info.circle" menu:more];
    moreButton.menu=more;

    NSView *pen=[self card:NSMakeRect(margin,upperY,leftWidth,upperHeight) title:@"Перо и письмо" symbol:@"pencil.tip" parent:v];
    const CGFloat penInner=leftWidth-2*inset;
    [self label:@"Сглаживание" frame:NSMakeRect(inset,200,224,16) parent:pen];
    smoothSlider=[self slider:NSMakeRect(inset,176,penInner,20) min:0 max:100 action:@selector(changeSmoothing:) parent:pen];
    [smoothSlider setAccessibilityLabel:@"Сглаживание"];
    smoothSlider.toolTip=@"0% — исходные координаты. 100% — усиленная стабилизация и более точное построение кривых. На максимуме возможны задержка и округление мелких деталей.";
    smoothValue=[self label:@"55%" frame:NSMakeRect(leftWidth-inset-48,200,48,16) parent:pen];
    smoothValue.alignment=NSTextAlignmentRight; smoothValue.textColor=NSColor.secondaryLabelColor;
    smoothValue.font=[NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
    profileControl=[NSSegmentedControl segmentedControlWithLabels:@[@"Точно · 0%",@"Письмо · 55%",@"Плавно · 100%"] trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(preset:)];
    profileControl.controlSize=NSControlSizeSmall; profileControl.segmentStyle=NSSegmentStyleRounded;
    profileControl.font=[NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
    profileControl.frame=NSMakeRect(inset,148,penInner,24); [pen addSubview:profileControl];
    [profileControl setAccessibilityLabel:@"Профиль сглаживания"];
    nativeBox=[self toggle:@"Сила нажатия" frame:NSMakeRect(inset,120,penInner,24) action:@selector(changePressure:) parent:pen];
    curveMenu=[self popup:NSMakeRect(inset,92,penInner-112,24) items:@[@"Линейная",@"Мягкая",@"Жёсткая",@"Настраиваемая"] action:@selector(changePressure:) parent:pen];
    [curveMenu setAccessibilityLabel:@"Кривая давления"];
    curveButton=[self button:@"Настроить…" frame:NSMakeRect(leftWidth-inset-104,92,104,24) action:@selector(editCurve:) parent:pen];
    curveButton.toolTip=@"Калибровка реакции на лёгкое, среднее и сильное давление.";
    [self label:@"Порог касания" frame:NSMakeRect(inset,68,104,16) parent:pen];
    tipSlider=[self slider:NSMakeRect(124,64,156,24) min:0 max:1 action:@selector(changeTip:) parent:pen];
    tipSlider.toolTip=@"Нелинейная шкала 1–1024: больше места для лёгкого касания."; [tipSlider setAccessibilityLabel:@"Порог касания"];
    tipValue=[self label:@"1" frame:NSMakeRect(288,68,44,16) parent:pen]; tipValue.alignment=NSTextAlignmentRight;
    tipValue.font=[NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
    tipStepper=[[NSStepper alloc] initWithFrame:NSMakeRect(leftWidth-inset-20,64,20,24)];
    tipStepper.controlSize=NSControlSizeSmall; tipStepper.minValue=1; tipStepper.maxValue=PEN_TIP_MAX; tipStepper.increment=1;
    tipStepper.valueWraps=NO; tipStepper.target=self; tipStepper.action=@selector(changeTip:);
    tipStepper.toolTip=@"Изменить порог на один уровень"; [tipStepper setAccessibilityLabel:@"Точная настройка порога"]; [pen addSubview:tipStepper];
    tipHint=[self label:@"" frame:NSMakeRect(inset,44,penInner,16) parent:pen];
    tipHint.font=[NSFont systemFontOfSize:11]; tipHint.textColor=NSColor.secondaryLabelColor;

    NSTextField *pressureTitle=[self label:@"Давление по кривой" frame:NSMakeRect(inset,24,132,16) parent:pen];
    pressureTitle.font=[NSFont systemFontOfSize:11]; pressureTitle.textColor=NSColor.secondaryLabelColor;
    livePressureLabel=[self label:@"Нет касания · 0 / 4095" frame:NSMakeRect(152,24,208,16) parent:pen];
    livePressureLabel.alignment=NSTextAlignmentRight;
    livePressureLabel.font=[NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
    livePressureLabel.textColor=NSColor.secondaryLabelColor;
    livePressureBar=[self meter:NSMakeRect(inset,12,penInner,4) label:@"Давление после выбранной кривой"
        tooltip:@"Предпросмотр кривой; при отключённой передаче давления это значение не отправляется редактору. Исходные данные — в диагностике." parent:pen];

    curvePopover=[self popoverWidth:398 height:322];
    NSView *cv=curvePopover.contentViewController.view;
    NSTextField *ct=[self label:@"Калибровка давления" frame:NSMakeRect(12,294,374,20) parent:cv];
    ct.font=[NSFont systemFontOfSize:15 weight:NSFontWeightSemibold];
    NSTextField *ch=[self label:@"Выходное давление при 25%, 50% и 75% входного." frame:NSMakeRect(12,275,374,16) parent:cv];
    ch.font=[NSFont systemFontOfSize:11]; ch.textColor=NSColor.secondaryLabelColor;
    NSArray<NSString *> *names=@[@"Лёгкое (25%)",@"Среднее (50%)",@"Сильное (75%)"];
    for (unsigned i=0;i<3;i++) {
        CGFloat y=250-26*i;
        [self label:names[i] frame:NSMakeRect(12,y,122,18) parent:cv];
        NSSlider *sl=[self slider:NSMakeRect(136,y-2,183,22) min:0 max:100 action:@selector(adjustCurve:) parent:cv];
        sl.tag=i; [sl setAccessibilityLabel:names[i]]; curveSliders[i]=sl;
        curveValues[i]=[self label:@"" frame:NSMakeRect(325,y,61,18) parent:cv];
        curveValues[i].alignment=NSTextAlignmentRight;
    }
    curveGraph=[[PenCurveView alloc] initWithFrame:NSMakeRect(12,75,374,111)];
    [curveGraph setAccessibilityLabel:@"График кривой давления"]; [cv addSubview:curveGraph];
    previewLabel=[self label:@"Предпросмотр: 0 / 4095" frame:NSMakeRect(12,51,374,18) parent:cv];
    previewLabel.font=[NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
    previewBar=[self meter:NSMakeRect(12,41,374,7) label:@"Предпросмотр давления" tooltip:@"Пробная кривая, не отправляется в редактор до применения." parent:cv];
    [self button:@"Линейная" frame:NSMakeRect(12,8,100,24) action:@selector(resetCurveEditor:) parent:cv];
    [self button:@"Применить" frame:NSMakeRect(278,8,108,24) action:@selector(applyCurve:) parent:cv];

    const CGFloat rightInner=rightWidth-2*inset;
    NSView *canvas=[self card:NSMakeRect(rightX,upperY,rightWidth,upperHeight) title:@"Проверка письма" symbol:@"scribble" parent:v];
    [self button:@"Очистить" frame:NSMakeRect(rightWidth-inset-80,upperHeight-32,80,24) action:@selector(clearTest:) parent:canvas];
    testView=[[PenTestView alloc] initWithFrame:NSMakeRect(inset,inset,rightInner,upperHeight-40-inset)];
    [testView setAccessibilityLabel:@"Полотно проверки письма"]; [canvas addSubview:testView];

    NSView *buttons=[self card:NSMakeRect(margin,lowerY,leftWidth,lowerHeight) title:@"Кнопки пера" symbol:@"computermouse" parent:v];
    [self label:@"Кнопка 1" frame:NSMakeRect(inset,72,88,16) parent:buttons];
    [self label:@"Кнопка 2" frame:NSMakeRect(inset,44,88,16) parent:buttons];
    buttonOneMenu=[self buttonMenu:NSMakeRect(108,68,leftWidth-inset-108,24) parent:buttons];
    buttonTwoMenu=[self buttonMenu:NSMakeRect(108,40,leftWidth-inset-108,24) parent:buttons];
    [buttonOneMenu setAccessibilityLabel:@"Кнопка пера 1"]; [buttonTwoMenu setAccessibilityLabel:@"Кнопка пера 2"];

    NSView *display=[self card:NSMakeRect(rightX,lowerY,rightWidth,lowerHeight) title:@"Экран" symbol:@"display" parent:v];
    screens=[self popup:NSMakeRect(inset,68,rightInner,24) items:@[] action:@selector(changeScreen:) parent:display];
    [screens setAccessibilityLabel:@"Монитор"];
    aspectBox=[self toggle:@"Сохранять пропорции" frame:NSMakeRect(inset,40,rightInner,24) action:@selector(changeMapping:) parent:display];
    rotateBox=[self toggle:@"Поворот на 180°" frame:NSMakeRect(inset,12,rightInner,24) action:@selector(changeMapping:) parent:display];

    diagnosticPopover=[self popoverWidth:466 height:226]; diagnosticPopover.delegate=self;
    NSView *dv=diagnosticPopover.contentViewController.view;
    latencyLabel=[self label:@"Обработка: —" frame:NSMakeRect(12,178,442,17) parent:dv];
    NSTextField *dt=[self label:@"Диагностика" frame:NSMakeRect(12,200,442,20) parent:dv]; dt.font=[NSFont systemFontOfSize:15 weight:NSFontWeightSemibold];
    diagnosticLabel=[self label:@"HID: —" frame:NSMakeRect(12,157,442,17) parent:dv];
    deliveryLabel=[self label:@"События: —" frame:NSMakeRect(12,138,442,17) parent:dv];
    buttonStatus=[self label:@"Кнопки: 1 ○    2 ○" frame:NSMakeRect(12,119,442,17) parent:dv];
    pressureBar=[self meter:NSMakeRect(12,98,344,8) label:@"Исходное давление HID" tooltip:@"Исходное давление HID, до калибровки" parent:dv];
    pressureLabel=[self label:@"0 / 4095" frame:NSMakeRect(362,93,92,18) parent:dv]; pressureLabel.alignment=NSTextAlignmentRight;
    permissionLabel=[self label:@"" frame:NSMakeRect(12,69,442,18) parent:dv];
    batterySourceLabel=[self label:@"Батарея: нет данных" frame:NSMakeRect(12,48,442,17) parent:dv];
    batteryDiag[0]=[self label:@"0x80: нет отчётов" frame:NSMakeRect(12,29,442,17) parent:dv];
    batteryDiag[1]=[self label:@"0x81: нет отчётов" frame:NSMakeRect(12,10,442,17) parent:dv];
    for (NSTextField *l in @[latencyLabel,diagnosticLabel,deliveryLabel,buttonStatus,pressureLabel,permissionLabel,batterySourceLabel,batteryDiag[0],batteryDiag[1]]) { l.font=[NSFont systemFontOfSize:11]; l.textColor=NSColor.secondaryLabelColor; }

    [scroll.contentView scrollToPoint:NSMakePoint(0,MAX(0.0,documentHeight-scroll.contentView.bounds.size.height))];
    [scroll reflectScrolledClipView:scroll.contentView]; [window center];
}
- (void)showSettings:(id)sender {
    (void)sender;
    BOOL wasVisible=window.isVisible;
    if (@available(macOS 14.0, *)) {
        [NSApp activate];
    } else {
        // Required only for the supported macOS 12–13 deployment target.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [NSApp activateIgnoringOtherApps:YES];
#pragma clang diagnostic pop
    }
    [window makeKeyAndOrderFront:nil]; [self startInputUITimer];
    if (!wasVisible || !diagnosticTime) [self snapshotDiagnostics:monotonicSeconds() received:testView.received];
    [self poll:nil];
}
- (void)popoverDidClose:(NSNotification *)n {
    (void)n; [uiTimer invalidate]; uiTimer=nil;
}
- (void)windowWillClose:(NSNotification *)n {
    [self stopMeter]; [curvePopover close]; [diagnosticPopover close]; [self popoverDidClose:n];
    [inputUITimer invalidate]; inputUITimer=repeatTimer(self,@selector(inputUITick:),.25,.05);
}
- (void)windowDidMiniaturize:(NSNotification *)n { (void)n; [self stopMeter]; [self startInputUITimer]; }
- (void)windowDidDeminiaturize:(NSNotification *)n { (void)n; [self startInputUITimer]; [self refreshStatus]; }
- (void)makeMenu {
    statusItem=[NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    NSImage *img=[NSImage imageWithSystemSymbolName:@"pencil.tip" accessibilityDescription:@"PenFlow"];
    if (img) { img.template=YES; statusItem.button.image=img; } else statusItem.button.title=@"Pen";
    NSMenu *menu=[[NSMenu alloc] init];
    batteryItem=[[NSMenuItem alloc] initWithTitle:@"Заряд планшета: нет данных" action:NULL keyEquivalent:@""];
    batteryItem.enabled=NO; [menu addItem:batteryItem];
    [menu addItem:NSMenuItem.separatorItem];
    [self menuItem:@"Настройки PenFlow…" action:@selector(showSettings:) symbol:nil menu:menu];
    [self menuItem:@"Переподключить" action:@selector(reconnect:) symbol:nil menu:menu];
    [menu addItem:NSMenuItem.separatorItem];
    NSMenuItem *quit=[menu addItemWithTitle:@"Выйти из PenFlow" action:@selector(terminate:) keyEquivalent:@"q"]; quit.target=NSApp;
    statusItem.menu=menu;
    [self refreshBattery];
}
- (void)applicationDidFinishLaunching:(NSNotification *)n {
    (void)n; [self loadPrefs];
    // Only our own AppKit receiver: disable mouse-event merging for the diagnostic canvas.
    [NSEvent setMouseCoalescingEnabled:NO];
    permissionPost=CGPreflightPostEventAccess(); permissionListen=CGPreflightListenEventAccess();
    input=[[PenInputEngine alloc] init]; [input start];
    [self makeWindow]; [self makeMenu]; [self syncControls]; [self refreshScreens];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(screensChanged:) name:NSApplicationDidChangeScreenParametersNotification object:nil];
    [self startHID];
    permissionTimer=repeatTimer(self,@selector(poll:),2,.25);
    [self showSettings:nil];
}
- (BOOL)applicationShouldHandleReopen:(NSApplication *)app hasVisibleWindows:(BOOL)flag { (void)app; (void)flag; [self showSettings:nil]; return YES; }
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender { (void)sender; return NO; }
- (void)applicationWillTerminate:(NSNotification *)n { (void)n; [permissionTimer invalidate]; [uiTimer invalidate]; [inputUITimer invalidate]; [input shutdown]; [self stopMeter]; [NSNotificationCenter.defaultCenter removeObserver:self]; }
@end

int main(int argc,const char *argv[]) {
    @autoreleasepool {
        if (argc>1 && strcmp(argv[1],"--test-input")==0) {
            PenInputEngine *engine=[[PenInputEngine alloc] init];
            [engine start];
            BOOL ok=[engine selfTest];
            [engine shutdown];
            if (!ok) { fputs("Input worker regression failed\n",stderr); return 1; }
            puts("Input worker and timer regression passed"); return 0;
        }
        NSApplication *app=NSApplication.sharedApplication;
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        __attribute__((objc_precise_lifetime)) PenFlow *delegate=[[PenFlow alloc] init]; app.delegate=delegate;
        [app run];
        (void)delegate;
    }
    return 0;
}
