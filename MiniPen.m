#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>
#import <IOKit/hid/IOHIDManager.h>
#import "PenCore.h"
#include <time.h>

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
    return @{@"Screen":MainScreenKey,@"Enabled":@YES,@"Aspect":@NO,@"Rotate":@NO,@"Threshold":@1,@"NativePressure":@YES,@"Curve":@0,@"Smoothing":@0.55,@"DirectDelivery":@NO,@"SessionDelivery":@YES,@"PenButton1":@1,@"PenButton2":@2,@"PressureLow":@35,@"PressureMid":@50,@"PressureHigh":@65};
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

/* A direct, non-animated meter: no interpolation or display timer. */
@interface PenPressureMeter : NSView
@property(nonatomic) unsigned value;
@end
@implementation PenPressureMeter
- (void)setValue:(unsigned)value {
    if (_value==value) return;
    _value=value;
    self.needsDisplay=YES;
}
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    NSRect track=self.bounds;
    CGFloat radius=track.size.height*.5;
    NSBezierPath *path=[NSBezierPath bezierPathWithRoundedRect:track xRadius:radius yRadius:radius];
    [NSColor.quaternaryLabelColor setFill]; [path fill];
    if (!_value) return;
    [NSGraphicsContext saveGraphicsState];
    [path addClip];
    [NSColor.controlAccentColor setFill];
    NSRectFill(NSMakeRect(0,0,track.size.width*_value/PEN_PRESSURE_MAX,track.size.height));
    [NSGraphicsContext restoreGraphicsState];
}
- (void)viewDidChangeEffectiveAppearance { [super viewDidChangeEffectiveAppearance]; self.needsDisplay=YES; }
@end

/* Lightweight appearance-aware card; no blur, shadows or animation. */
@interface PenCardView : NSView
@end
@implementation PenCardView
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    NSBezierPath *path=[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds,.5,.5) xRadius:13 yRadius:13];
    [NSColor.controlBackgroundColor setFill]; [path fill];
    [NSColor.separatorColor setStroke]; path.lineWidth=.75; [path stroke];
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
    NSBezierPath *border=[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds,.5,.5) xRadius:9 yRadius:9];
    [NSColor.textBackgroundColor setFill]; [border fill];
    [NSColor.separatorColor setStroke]; border.lineWidth=1; [border stroke];
    [NSGraphicsContext saveGraphicsState]; [border addClip];
    if (!_points) {
        NSString *hint=@"Напишите слово или нарисуйте круг";
        [hint drawAtPoint:NSMakePoint(14,14) withAttributes:@{NSFontAttributeName:[NSFont systemFontOfSize:13],NSForegroundColorAttributeName:NSColor.secondaryLabelColor}];
    } else { [NSColor.labelColor setStroke]; [_ink stroke]; }
    [NSGraphicsContext restoreGraphicsState];
}
@end

/* Layout metrics are shared by every settings card and popover.
 * Only preferred/minimum sizes are fixed; positions are constraint-driven. */
enum {
    LayoutGap=8, SectionGap=12, LayoutInset=16, LabelWidth=144, ValueWidth=52,
    SymbolSize=22, AppIconSize=52, MeterHeight=12, CanvasHeight=110,
    SwitchWidth=42, HeaderGap=4, DiagnosticValueWidth=90, ScreenMargin=50,
    WindowWidth=580, WindowMinWidth=560, WindowHeight=772, WindowMinHeight=320,
    CurveWidth=430, DiagnosticsWidth=490
};
@interface PenDocumentView : NSView
@end
@implementation PenDocumentView
- (BOOL)isFlipped { return YES; }
@end

static NSStackView *layoutStack(NSArray<NSView *> *views, BOOL vertical, CGFloat spacing) {
    for (NSView *view in views) view.translatesAutoresizingMaskIntoConstraints=NO;
    NSStackView *stack=[NSStackView stackViewWithViews:views];
    stack.translatesAutoresizingMaskIntoConstraints=NO;
    stack.orientation=vertical?NSUserInterfaceLayoutOrientationVertical:NSUserInterfaceLayoutOrientationHorizontal;
    stack.alignment=vertical?NSLayoutAttributeLeading:NSLayoutAttributeCenterY;
    stack.distribution=NSStackViewDistributionFill;
    stack.spacing=spacing;
    if (vertical)
        for (NSView *view in views)
            [view.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active=YES;
    return stack;
}
static NSStackView *column(NSArray<NSView *> *views) { return layoutStack(views,YES,LayoutGap); }
static NSStackView *row(NSArray<NSView *> *views) { return layoutStack(views,NO,LayoutGap); }
static void pinContent(NSView *parent, NSView *content, CGFloat inset) {
    content.translatesAutoresizingMaskIntoConstraints=NO;
    [parent addSubview:content];
    [NSLayoutConstraint activateConstraints:@[
        [content.leadingAnchor constraintEqualToAnchor:parent.leadingAnchor constant:inset],
        [content.trailingAnchor constraintEqualToAnchor:parent.trailingAnchor constant:-inset],
        [content.topAnchor constraintEqualToAnchor:parent.topAnchor constant:inset],
        [content.bottomAnchor constraintEqualToAnchor:parent.bottomAnchor constant:-inset]
    ]];
}
static void setWidth(NSView *view, CGFloat width) {
    view.translatesAutoresizingMaskIntoConstraints=NO;
    [view.widthAnchor constraintEqualToConstant:width].active=YES;
}
static void setHeight(NSView *view, CGFloat height) {
    view.translatesAutoresizingMaskIntoConstraints=NO;
    [view.heightAnchor constraintEqualToConstant:height].active=YES;
}
static void flexible(NSView *view) {
    [view setContentHuggingPriority:NSLayoutPriorityDefaultLow-1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    [view setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
}
static NSView *spacer(void) {
    NSView *view=[[NSView alloc] initWithFrame:NSZeroRect];
    view.translatesAutoresizingMaskIntoConstraints=NO;
    [view.widthAnchor constraintGreaterThanOrEqualToConstant:0].active=YES;
    setHeight(view,1);
    flexible(view);
    return view;
}

@interface MiniPen : NSObject <NSApplicationDelegate,NSWindowDelegate,NSPopoverDelegate> {
    IOHIDManagerRef manager;
    CGEventSourceRef eventSource;
    BOOL attached, enabled, pressed, aspect, rotate, permissionPost, permissionListen, nativePressure, inProximity;
    unsigned threshold, strokeThreshold, pressure, curve, sideBits;
    double pressureAnchors[3], pressureTable[PEN_PRESSURE_MAX+1];
    PenAction buttonOne, buttonTwo, heldMouse;
    BOOL suppressTip, sideArmed;
    CGPoint sidePoint;
    NSPopUpButton *buttonOneMenu, *buttonTwoMenu;
    NSTextField *buttonStatus;
    unsigned long packetCount, sampleCount, sentCount, overflowCount;
    PenQueue motionQueue;
    NSTimer *motionTimer;
    PenTestView *testView;
    NSTextField *deliveryLabel;
    unsigned long diagnosticSent, diagnosticOverflow;
    NSUInteger diagnosticReceived;
    double diagnosticTime;
    unsigned long diagnosticPackets, diagnosticSamples;
    CGPoint lastPoint;
    PenSmoother smoother;
    PenMapping mapping;
    double screenWidth, screenHeight, curvatureX, curvatureY;
    BOOL targetValid;
    PenSample hoverSample;
    BOOL hoverValid, directDelivery, sessionDelivery;
    int64_t strokeNumber, clickCount;
    CFTimeInterval previousClickTime;
    CGPoint previousClickPoint, postedPoint;
    BOOL postedPointValid;
    CGEventTimestamp postedTimestamp;
    double smoothing;
    double lastPacket, reportTime, lastMeterUpdate;
    NSString *selected;
    CGRect targetBounds;
    NSString *hidError;
    NSWindow *window;
    NSPopUpButton *screens, *curveMenu;
    NSSwitch *enableBox, *aspectBox, *rotateBox, *nativeBox;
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
    PenPressureMeter *livePressureBar;
    NSString *meterState;
    NSTextField *smoothValue, *diagnosticLabel;
    NSTextField *tipValue, *statusLabel, *permissionLabel, *pressureLabel;
    PenPressureMeter *pressureBar;
    NSStatusItem *statusItem;
    NSMenuItem *pauseItem;
    NSTimer *permissionTimer, *watchdogTimer, *uiTimer;
    NSString *shownState;
}
- (void)receive:(uint32_t)rid bytes:(uint8_t *)bytes length:(CFIndex)len;
- (void)processPen:(Pen)p;
- (void)syncProfile;
- (void)updateDiagnostics;
- (void)updateMapping;
- (void)updatePressureMeter;
- (void)syncCurveEditor;
- (void)changePressure:(id)sender;
- (void)syncTip;
- (void)updateTipLabels;
- (CGPoint)pointForSample:(PenSample)sample;
- (void)deviceAttached;
- (void)deviceRemoved;
@end

static void matchCallback(void *ctx, IOReturn result, void *sender, IOHIDDeviceRef dev) {
    (void)sender; (void)dev;
    if (result==kIOReturnSuccess) [(__bridge MiniPen *)ctx deviceAttached];
}
static void removeCallback(void *ctx, IOReturn result, void *sender, IOHIDDeviceRef dev) {
    (void)result; (void)sender; (void)dev; [(__bridge MiniPen *)ctx deviceRemoved];
}
static void reportCallback(void *ctx, IOReturn result, void *sender, IOHIDReportType type, uint32_t rid, uint8_t *bytes, CFIndex len) {
    (void)sender; (void)type;
    if (result==kIOReturnSuccess && len>0) [(__bridge MiniPen *)ctx receive:rid bytes:bytes length:len];
}

@implementation MiniPen
/* A stable synthetic tablet ID, shared by proximity and point events. */
static const int64_t PenDeviceID=0x377056a;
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
        if (previousClickTime>0 && now-previousClickTime<=NSEvent.doubleClickInterval &&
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
    CGEventPost(sessionDelivery?kCGSessionEventTap:kCGHIDEventTap,e); CFRelease(e);
    postedPoint=point; postedPointValid=YES;
    if (type==kCGEventLeftMouseDragged) ++sentCount;
}
- (void)postNextMotion {
    PenMotion p;
    if (pen_queue_pop(&motionQueue,&p))
        [self postEvent:kCGEventLeftMouseDragged point:CGPointMake(p.point.x,p.point.y) sample:p.sample];
}
- (void)drainMotion:(NSTimer *)sender {
    (void)sender; [self postNextMotion];
    if (!motionQueue.count) { [motionTimer invalidate]; motionTimer=nil; }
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
        motionTimer=repeatTimer(self,@selector(drainMotion:),.003,0);
        return;
    }
    PenMotion motion={sample,{point.x,point.y}};
    if (!pen_queue_push(&motionQueue,motion)) {
        ++overflowCount; [self postNextMotion];
        (void)pen_queue_push(&motionQueue,motion);
    }
}
- (CGPoint)pointForSample:(PenSample)sample {
    /* Keep fractional coordinates through the screen mapping. */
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
    double inv=1.0/steps;
    for (unsigned i=1;i<=steps;i++) {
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
    [self flushMotion];
}
- (void)postSide:(PenAction)action phase:(unsigned)phase point:(CGPoint)point {
    BOOL left=action==PenActionLeft, right=action==PenActionRight;
    CGMouseButton button=left?kCGMouseButtonLeft:right?kCGMouseButtonRight:kCGMouseButtonCenter;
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
    postedPointValid=NO;
}
- (void)deviceAttached { attached=YES; hidError=nil; [self refreshStatus]; }
- (void)deviceRemoved { attached=NO; pressure=0; [self releasePen]; [self refreshStatus]; }
- (void)receive:(uint32_t)rid bytes:(uint8_t *)bytes length:(CFIndex)len {
    Pen samples[PEN_REPORT_SAMPLES];
    size_t count=decode_pen_report(rid,bytes,(size_t)len,samples);
    if (!count) return;
    ++packetCount; sampleCount+=count;
    // Read the clock once per report. The live meter shares it; no UI timer.
    BOOL visible=window.isVisible && !window.isMiniaturized;
    if ((enabled && permissionPost && targetValid) || visible) {
        reportTime=monotonicSeconds();
    }
    BOOL wasActive=lastPacket!=0, wasPressed=pressed;
    unsigned oldPressure=pressure;
    for (size_t i=0;i<count;i++) [self processPen:samples[i]];
    if (wasActive!=(lastPacket!=0)) {
        if (visible) lastMeterUpdate=reportTime;
        [self refreshStatus];
    } else if (visible && (wasPressed!=pressed || (oldPressure!=0 && pressure==0) ||
                           reportTime-lastMeterUpdate>=1.0/30.0)) {
        lastMeterUpdate=reportTime; [self updatePressureMeter];
    }
}
- (void)processPen:(Pen)p {
    attached=YES;
    pressure=p.near?p.pressure:0;
    if (!enabled || !permissionPost || !p.near || !targetValid) {
        if (pressed || inProximity || watchdogTimer) [self releasePen];
        return;
    }
    lastPacket=reportTime;
    if (!watchdogTimer) watchdogTimer=repeatTimer(self,@selector(watchdog:),.25,.025);
    PenSample sample={p.x,p.y,p.pressure};
    BOOL down=tip_down(p,pressed?strokeThreshold:threshold,pressed);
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
            smoother.raw=smoother.filtered=smoother.output=sample;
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
    // Continuing tip strokes returned above; button transitions finish the tip.
    if (down) {
        strokeThreshold=threshold;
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
    [self releasePen]; attached=NO; pressure=0;
    if (manager) {
        IOHIDManagerUnscheduleFromRunLoop(manager,CFRunLoopGetMain(),kCFRunLoopCommonModes);
        IOHIDManagerClose(manager,kIOHIDOptionsTypeNone); CFRelease(manager); manager=NULL;
    }
}
- (void)startHID {
    [self stopHID]; hidError=nil;
    manager=IOHIDManagerCreate(kCFAllocatorDefault,kIOHIDOptionsTypeNone);
    if (!manager) { hidError=@"Не удалось создать HID-интерфейс"; [self refreshStatus]; return; }
    NSDictionary *matching=@{@"VendorID":@0x056a,@"ProductID":@0x0377};
    IOHIDManagerSetDeviceMatching(manager,(__bridge CFDictionaryRef)matching);
    IOHIDManagerRegisterDeviceMatchingCallback(manager,matchCallback,(__bridge void *)self);
    IOHIDManagerRegisterDeviceRemovalCallback(manager,removeCallback,(__bridge void *)self);
    IOHIDManagerRegisterInputReportCallback(manager,reportCallback,(__bridge void *)self);
    IOHIDManagerScheduleWithRunLoop(manager,CFRunLoopGetMain(),kCFRunLoopCommonModes);
    IOReturn rc=IOHIDManagerOpen(manager,kIOHIDOptionsTypeNone);
    if (rc!=kIOReturnSuccess) {
        hidError=[NSString stringWithFormat:@"HID: 0x%08x",(unsigned)rc]; [self stopHID];
    }
    [self refreshStatus];
}
- (void)refreshStatus {
    NSString *state;
    NSColor *color;
    if (hidError) { state=hidError; color=NSColor.systemRedColor; }
    else if (!attached) { state=@"Ожидание Bluetooth-планшета"; color=NSColor.secondaryLabelColor; }
    else if (!permissionPost) { state=@"Планшет найден · нужен доступ"; color=NSColor.systemOrangeColor; }
    else if (!enabled) { state=@"Планшет подключён · пауза"; color=NSColor.systemOrangeColor; }
    else if (lastPacket==0) { state=@"Планшет найден · поднесите перо"; color=NSColor.secondaryLabelColor; }
    else { state=@"Планшет подключён · активно"; color=NSColor.systemGreenColor; }
    if (![shownState isEqualToString:state]) {
        shownState=state;
        statusItem.button.toolTip=[NSString stringWithFormat:@"MiniPen — %@",state];
    }
    NSString *pause=enabled?@"Приостановить перо":@"Включить перо";
    if (![pauseItem.title isEqualToString:pause]) pauseItem.title=pause;
    if (!window.isVisible) return;
    if (![statusLabel.stringValue isEqualToString:state]) {
        statusLabel.stringValue=state; statusLabel.textColor=color;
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
    NSString *state=pressed?@"Касание":!enabled?@"Пауза":!permissionPost?@"Нет доступа":
        pressure==0?@"Нет касания":pressure<threshold?@"Ниже порога":@"Без штриха";
    unsigned mapped=(unsigned)lround(PEN_PRESSURE_MAX*pen_pressure_lookup(pressureTable,pressure));
    if (livePressureBar.value==mapped && meterState==state) return;
    livePressureBar.value=mapped;
    livePressureLabel.stringValue=[NSString stringWithFormat:@"%@ · %u / %u",state,mapped,PEN_PRESSURE_MAX];
    meterState=state;
}
- (void)refreshPermissionLabel {
    if (!diagnosticPopover.shown) return;
    permissionLabel.stringValue=[NSString stringWithFormat:@"Курсор: %@  ·  Ввод: %@",permissionPost?@"разрешён":@"нет доступа",permissionListen?@"разрешён":@"проверьте доступ"];
}
- (void)watchdog:(NSTimer *)sender {
    (void)sender;
    if (monotonicSeconds()-lastPacket>0.6) {
        [self releasePen]; pressure=0; [self refreshStatus];
    }
}
- (void)poll:(NSTimer *)sender {
    (void)sender;
    BOOL oldListen=permissionListen, oldPost=permissionPost;
    permissionPost=CGPreflightPostEventAccess(); permissionListen=CGPreflightListenEventAccess();
    if (oldPost && !permissionPost) [self releasePen];
    if (!oldListen && permissionListen && !attached) [self startHID];
    if (oldListen!=permissionListen || oldPost!=permissionPost) [self refreshPermissionLabel];
    // Also expire the raw reading when paused or permission is missing.
    if (pressure && !lastPacket && monotonicSeconds()-reportTime>.6) pressure=0;
    [self refreshStatus];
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
    [self releasePen];
    targetBounds=CGDisplayBounds((CGDirectDisplayID)screens.selectedItem.tag);
    [self updateMapping];
}
- (void)updateMapping {
    targetValid=!CGRectIsEmpty(targetBounds);
    screenWidth=targetBounds.size.width-1; screenHeight=targetBounds.size.height-1;
    mapping=pen_mapping(targetBounds.size.width,targetBounds.size.height,aspect,rotate);
    curvatureX=mapping.sx*screenWidth; curvatureY=mapping.sy*screenHeight;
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
    enabled=[d boolForKey:@"Enabled"]; aspect=[d boolForKey:@"Aspect"]; rotate=[d boolForKey:@"Rotate"];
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
    enableBox.state=enabled;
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
- (void)toggleEnabled:(id)sender {
    enabled=sender==enableBox?enableBox.state==NSControlStateValueOn:!enabled;
    [self releasePen]; enableBox.state=enabled;
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:@"Enabled"]; [self refreshStatus];
}
- (void)changeMapping:(id)sender { (void)sender; [self releasePen]; aspect=aspectBox.state==NSControlStateValueOn; rotate=rotateBox.state==NSControlStateValueOn; [self updateMapping]; NSUserDefaults *d=NSUserDefaults.standardUserDefaults; [d setBool:aspect forKey:@"Aspect"]; [d setBool:rotate forKey:@"Rotate"]; }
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
    threshold=value;
    // Do not snap the thumb while it is being dragged along the cubic scale.
    if (sender==tipSlider) [self updateTipLabels]; else [self syncTip];
    [self updatePressureMeter];
    [NSUserDefaults.standardUserDefaults setInteger:threshold forKey:@"Threshold"];
}
- (void)changeButtons:(id)sender {
    (void)sender; [self releasePen];
    buttonOne=pen_action_from_pref(buttonOneMenu.selectedItem.tag);
    buttonTwo=pen_action_from_pref(buttonTwoMenu.selectedItem.tag);
    NSUserDefaults *d=NSUserDefaults.standardUserDefaults;
    [d setInteger:buttonOne forKey:@"PenButton1"]; [d setInteger:buttonTwo forKey:@"PenButton2"];
    [self refreshStatus];
}
- (void)changeSession:(id)sender {
    (void)sender; [self releasePen]; sessionDelivery=!sessionDelivery; sessionItem.state=sessionDelivery;
    [NSUserDefaults.standardUserDefaults setBool:sessionDelivery forKey:@"SessionDelivery"]; [self refreshStatus];
}
- (void)changeDelivery:(id)sender {
    (void)sender; [self flushMotion]; directDelivery=!directDelivery; directItem.state=directDelivery;
    [NSUserDefaults.standardUserDefaults setBool:directDelivery forKey:@"DirectDelivery"]; [self refreshStatus];
}
- (void)changeSmoothing:(id)sender {
    (void)sender;
    double value=clamp01(smoothSlider.doubleValue/100); if (smoothing==value) return;
    smoothing=value; smoothValue.stringValue=[NSString stringWithFormat:@"%.0f%%",smoothing*100];
    [self syncProfile];
    [NSUserDefaults.standardUserDefaults setDouble:smoothing forKey:@"Smoothing"];
}
- (void)changePressure:(id)sender {
    (void)sender;
    BOOL nextNative=nativeBox.state==NSControlStateValueOn;
    unsigned nextCurve=(unsigned)MAX(0,curveMenu.indexOfSelectedItem);
    if (nativePressure==nextNative && curve==nextCurve) return;
    [self releasePen];
    NSUserDefaults *d=NSUserDefaults.standardUserDefaults;
    if (nativePressure!=nextNative) { nativePressure=nextNative; [d setBool:nativePressure forKey:@"NativePressure"]; }
    if (curve!=nextCurve) { curve=nextCurve; pen_pressure_table(pressureTable,curve,pressureAnchors); [d setInteger:curve forKey:@"Curve"]; }
    curveMenu.enabled=nativePressure; [self refreshStatus];
}
- (void)syncCurveEditor {
    for (unsigned i=0;i<3;i++)
        curveValues[i].stringValue=[NSString stringWithFormat:@"%ld%%",(long)curveSliders[i].integerValue];
}
- (void)editCurve:(id)sender {
    (void)sender;
    [diagnosticPopover close];
    for (unsigned i=0;i<3;i++) curveSliders[i].integerValue=(NSInteger)lround(pressureAnchors[i]*100);
    [self syncCurveEditor];
    [curvePopover showRelativeToRect:curveButton.bounds ofView:curveButton preferredEdge:NSRectEdgeMaxY];
}
- (void)adjustCurve:(NSSlider *)sender {
    NSInteger i=sender.tag;
    NSInteger lo=i>0?curveSliders[i-1].integerValue:0;
    NSInteger hi=i<2?curveSliders[i+1].integerValue:100;
    sender.integerValue=MAX(lo,MIN(hi,sender.integerValue));
    curveValues[i].stringValue=[NSString stringWithFormat:@"%ld%%",(long)sender.integerValue];
}
- (void)resetCurveEditor:(id)sender {
    (void)sender;
    for (unsigned i=0;i<3;i++) curveSliders[i].integerValue=25*(i+1);
    [self syncCurveEditor];
}
- (void)applyCurve:(id)sender {
    (void)sender; [self releasePen];
    NSUserDefaults *d=NSUserDefaults.standardUserDefaults;
    for (unsigned i=0;i<3;i++) {
        pressureAnchors[i]=curveSliders[i].integerValue/100.0;
        [d setInteger:curveSliders[i].integerValue forKey:PressureKeys[i]];
    }
    curve=PEN_CURVE_CUSTOM; [d setInteger:curve forKey:@"Curve"];
    pen_pressure_table(pressureTable,curve,pressureAnchors); [curveMenu selectItemAtIndex:curve];
    [curvePopover close]; [self refreshStatus];
}
- (void)reset:(id)sender {
    (void)sender; [curvePopover close]; [self releasePen];
    NSUserDefaults *d=NSUserDefaults.standardUserDefaults;
    NSDictionary *defaults=defaultPrefs();
    for (NSString *key in defaults) [d setObject:defaults[key] forKey:key];
    [self loadPrefs]; [self syncControls]; [self refreshScreens];
}
- (void)requestPermissions:(id)sender {
    (void)sender;
    if (!CGPreflightPostEventAccess()) CGRequestPostEventAccess();
    if (!CGPreflightListenEventAccess()) CGRequestListenEventAccess();
    [self poll:nil]; [self refreshPermissionLabel];
    NSAlert *alert=[[NSAlert alloc] init]; alert.messageText=@"Разрешения MiniPen";
    alert.informativeText=@"System Settings → Privacy & Security. Разрешите MiniPen управление курсором (Device Control and Data Access / Accessibility) и, если нужно, Input Monitoring. После изменений полностью закройте MiniPen и откройте его снова.";
    [alert addButtonWithTitle:@"OK"]; [alert beginSheetModalForWindow:window completionHandler:nil];
}
- (void)reconnect:(id)sender {
    (void)sender; permissionPost=CGPreflightPostEventAccess(); permissionListen=CGPreflightListenEventAccess();
    [self startHID]; [self refreshPermissionLabel];
}
- (NSTextField *)label:(NSString *)text {
    NSTextField *label=[NSTextField labelWithString:text];
    label.lineBreakMode=NSLineBreakByTruncatingTail;
    return label;
}
- (NSTextField *)caption:(NSString *)text {
    NSTextField *label=[self label:text];
    label.font=[NSFont systemFontOfSize:11]; label.textColor=NSColor.secondaryLabelColor;
    return label;
}
- (NSTextField *)heading:(NSString *)text {
    NSTextField *label=[self label:text];
    label.font=[NSFont systemFontOfSize:16 weight:NSFontWeightSemibold];
    return label;
}
- (NSTextField *)valueLabel:(NSString *)text {
    NSTextField *label=[self label:text];
    label.alignment=NSTextAlignmentRight;
    label.font=[NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
    setWidth(label,ValueWidth);
    return label;
}
- (NSStackView *)setting:(NSString *)title controls:(NSArray<NSView *> *)controls {
    NSTextField *label=[self label:title]; setWidth(label,LabelWidth);
    return row([@[(NSView *)label] arrayByAddingObjectsFromArray:controls]);
}
- (NSButton *)button:(NSString *)text action:(SEL)action {
    return [NSButton buttonWithTitle:text target:self action:action];
}
- (NSStackView *)toggle:(NSString *)title control:(NSSwitch *)control action:(SEL)action {
    control.controlSize=NSControlSizeSmall; control.target=self; control.action=action;
    [control setAccessibilityLabel:title]; setWidth(control,SwitchWidth);
    return row(@[control,[self label:title]]);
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
- (NSView *)card:(NSString *)title symbol:(NSString *)symbol trailing:(NSView *)trailing content:(NSArray<NSView *> *)content {
    NSImageView *image=[[NSImageView alloc] initWithFrame:NSZeroRect];
    image.image=[NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil];
    image.contentTintColor=NSColor.controlAccentColor; image.imageScaling=NSImageScaleProportionallyDown;
    setWidth(image,SymbolSize); setHeight(image,SymbolSize);
    NSArray<NSView *> *header=@[image,[self heading:title],spacer()];
    if (trailing) header=[header arrayByAddingObject:trailing];
    NSStackView *stack=column([@[row(header)] arrayByAddingObjectsFromArray:content]);
    stack.spacing=SectionGap;
    PenCardView *card=[[PenCardView alloc] initWithFrame:NSZeroRect];
    pinContent(card,stack,LayoutInset);
    return card;
}
- (NSSlider *)sliderMin:(double)min max:(double)max action:(SEL)action {
    NSSlider *slider=[[NSSlider alloc] initWithFrame:NSZeroRect];
    slider.minValue=min; slider.maxValue=max; slider.continuous=YES;
    slider.target=self; slider.action=action; flexible(slider);
    return slider;
}
- (PenPressureMeter *)meter:(NSString *)label tooltip:(NSString *)tip {
    PenPressureMeter *meter=[[PenPressureMeter alloc] initWithFrame:NSZeroRect];
    [meter setAccessibilityLabel:label]; meter.toolTip=tip;
    setHeight(meter,MeterHeight); flexible(meter);
    return meter;
}
- (NSPopover *)popover:(NSStackView *)content width:(CGFloat)width {
    NSPopover *p=[[NSPopover alloc] init]; p.behavior=NSPopoverBehaviorTransient; p.animates=NO;
    NSViewController *vc=[[NSViewController alloc] init];
    // Vertical rows determine the height; the popover supplies the preferred width.
    NSLayoutConstraint *measureWidth=[content.widthAnchor constraintEqualToConstant:width-2*LayoutInset];
    measureWidth.active=YES;
    CGFloat height=content.fittingSize.height+2*LayoutInset;
    measureWidth.active=NO;
    vc.view=[[NSView alloc] initWithFrame:NSMakeRect(0,0,width,height)];
    pinContent(vc.view,content,LayoutInset);
    p.contentViewController=vc; p.contentSize=vc.view.frame.size;
    return p;
}
- (NSPopUpButton *)popup:(NSArray<NSString *> *)items action:(SEL)action {
    NSPopUpButton *popup=[[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [popup addItemsWithTitles:items]; popup.target=self; popup.action=action;
    flexible(popup); return popup;
}
- (NSPopUpButton *)buttonMenu {
    NSPopUpButton *popup=[self popup:@[@"Нет действия",@"Левый клик",@"Правый клик",@"Средний клик"] action:@selector(changeButtons:)];
    const PenAction actions[]={PenActionNone,PenActionLeft,PenActionRight,PenActionMiddle};
    for (NSInteger i=0;i<4;i++) [popup itemAtIndex:i].tag=actions[i];
    return popup;
}
- (void)confirmReset:(id)sender {
    (void)sender;
    NSAlert *alert=[[NSAlert alloc] init]; alert.messageText=@"Сбросить настройки MiniPen?";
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
- (NSView *)makeHeader {
    NSImageView *icon=[[NSImageView alloc] initWithFrame:NSZeroRect];
    icon.image=NSApp.applicationIconImage; icon.imageScaling=NSImageScaleProportionallyDown;
    setWidth(icon,AppIconSize); setHeight(icon,AppIconSize);
    NSTextField *heading=[self label:@"MiniPen"];
    heading.font=[NSFont systemFontOfSize:25 weight:NSFontWeightBold];
    statusLabel=[self label:@"Ожидание планшета"]; statusLabel.font=[NSFont systemFontOfSize:12];
    flexible(statusLabel);
    NSStackView *titles=column(@[heading,statusLabel]); titles.spacing=HeaderGap; flexible(titles);
    enableBox=[[NSSwitch alloc] initWithFrame:NSZeroRect];
    moreButton=[self button:@"⋯" action:@selector(showMore:)];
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
    [self menuItem:@"О MiniPen" action:@selector(about:) symbol:@"info.circle" menu:more];
    moreButton.menu=more;
    return row(@[icon,titles,[self toggle:@"Перо" control:enableBox action:@selector(toggleEnabled:)],moreButton]);
}
- (NSView *)makePenCard {
    smoothSlider=[self sliderMin:0 max:100 action:@selector(changeSmoothing:)];
    smoothSlider.toolTip=@"0% — исходные координаты. 100% — усиленная стабилизация и более точное построение кривых. На максимуме возможны задержка и округление мелких деталей.";
    [smoothSlider setAccessibilityLabel:@"Сглаживание"];
    smoothValue=[self valueLabel:@"55%"];
    profileControl=[NSSegmentedControl segmentedControlWithLabels:@[@"Точно · 0%",@"Письмо · 55%",@"Плавно · 100%"] trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(preset:)];
    flexible(profileControl);
    nativeBox=[[NSSwitch alloc] initWithFrame:NSZeroRect];
    curveMenu=[self popup:@[@"Линейная",@"Мягкая",@"Жёсткая",@"Настраиваемая"] action:@selector(changePressure:)];
    [curveMenu setAccessibilityLabel:@"Кривая давления"];
    curveButton=[self button:@"Настроить…" action:@selector(editCurve:)];
    curveButton.toolTip=@"Калибровка реакции на лёгкое, среднее и сильное давление.";
    tipSlider=[self sliderMin:0 max:1 action:@selector(changeTip:)];
    tipSlider.toolTip=@"Нелинейная шкала 1–1024: больше места для лёгкого касания.";
    [tipSlider setAccessibilityLabel:@"Порог касания"];
    tipValue=[self valueLabel:@"1"];
    tipStepper=[[NSStepper alloc] initWithFrame:NSZeroRect];
    tipStepper.minValue=1; tipStepper.maxValue=PEN_TIP_MAX; tipStepper.increment=1;
    tipStepper.valueWraps=NO; tipStepper.target=self; tipStepper.action=@selector(changeTip:);
    tipStepper.toolTip=@"Изменить порог на один уровень"; [tipStepper setAccessibilityLabel:@"Точная настройка порога"];
    tipHint=[self caption:@""];
    livePressureLabel=[self label:@"Нет касания · 0 / 4095"];
    livePressureLabel.alignment=NSTextAlignmentRight;
    livePressureLabel.font=[NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
    livePressureLabel.textColor=NSColor.secondaryLabelColor;
    livePressureBar=[self meter:@"Давление после выбранной кривой"
        tooltip:@"Предпросмотр кривой; при отключённой передаче давления это значение не отправляется редактору. Исходные данные — в диагностике."];
    return [self card:@"Перо и письмо" symbol:@"pencil.tip" trailing:nil content:@[
        [self setting:@"Сглаживание" controls:@[smoothSlider,smoothValue]],
        [self setting:@"Профиль" controls:@[profileControl]],
        row(@[[self toggle:@"Сила нажатия" control:nativeBox action:@selector(changePressure:)],curveMenu,curveButton]),
        [self setting:@"Порог касания" controls:@[tipSlider,tipValue,tipStepper]],
        tipHint,
        row(@[[self label:@"Давление по кривой"],spacer(),livePressureLabel]),
        livePressureBar
    ]];
}
- (NSView *)makeCanvasCard {
    testView=[[PenTestView alloc] initWithFrame:NSZeroRect];
    setHeight(testView,CanvasHeight);
    return [self card:@"Проверка письма" symbol:@"scribble" trailing:[self button:@"Очистить" action:@selector(clearTest:)] content:@[testView]];
}
- (NSView *)makeButtonsCard {
    buttonOneMenu=[self buttonMenu]; buttonTwoMenu=[self buttonMenu];
    [buttonOneMenu setAccessibilityLabel:@"Кнопка пера 1"]; [buttonTwoMenu setAccessibilityLabel:@"Кнопка пера 2"];
    NSStackView *buttons=row(@[column(@[[self label:@"Кнопка 1"],buttonOneMenu]),
                               column(@[[self label:@"Кнопка 2"],buttonTwoMenu])]);
    buttons.distribution=NSStackViewDistributionFillEqually;
    return [self card:@"Кнопки пера" symbol:@"computermouse" trailing:nil content:@[buttons]];
}
- (NSView *)makeDisplayCard {
    screens=[self popup:@[] action:@selector(changeScreen:)];
    [screens setAccessibilityLabel:@"Монитор"];
    aspectBox=[[NSSwitch alloc] initWithFrame:NSZeroRect];
    rotateBox=[[NSSwitch alloc] initWithFrame:NSZeroRect];
    return [self card:@"Экран" symbol:@"display" trailing:nil content:@[
        [self setting:@"Монитор" controls:@[screens]],
        row(@[[self toggle:@"Сохранять пропорции" control:aspectBox action:@selector(changeMapping:)],
              spacer(),[self toggle:@"Поворот на 180°" control:rotateBox action:@selector(changeMapping:)]])
    ]];
}
- (void)makePopovers {
    NSTextField *hint=[self caption:@"Выходное давление при 25%, 50% и 75% входного."];
    NSMutableArray<NSView *> *items=[NSMutableArray arrayWithArray:@[[self heading:@"Калибровка давления"],hint]];
    NSArray<NSString *> *names=@[@"Лёгкое (25%)",@"Среднее (50%)",@"Сильное (75%)"];
    for (unsigned i=0;i<3;i++) {
        NSSlider *slider=[self sliderMin:0 max:100 action:@selector(adjustCurve:)];
        slider.tag=i; [slider setAccessibilityLabel:names[i]]; curveSliders[i]=slider;
        curveValues[i]=[self valueLabel:@"100%"];
        [items addObject:[self setting:names[i] controls:@[slider,curveValues[i]]]];
    }
    [items addObject:row(@[[self button:@"Линейная" action:@selector(resetCurveEditor:)],spacer(),
                           [self button:@"Применить" action:@selector(applyCurve:)]])];
    curvePopover=[self popover:column(items) width:CurveWidth];

    diagnosticLabel=[self caption:@"HID: —"]; deliveryLabel=[self caption:@"События: —"];
    buttonStatus=[self caption:@"Кнопки: 1 ○    2 ○"];
    pressureBar=[self meter:@"Исходное давление HID" tooltip:@"Исходное давление HID, до калибровки"];
    pressureLabel=[self caption:@"0 / 4095"]; pressureLabel.alignment=NSTextAlignmentRight;
    setWidth(pressureLabel,DiagnosticValueWidth);
    permissionLabel=[self caption:@""];
    diagnosticPopover=[self popover:column(@[[self heading:@"Диагностика"],diagnosticLabel,deliveryLabel,
        buttonStatus,row(@[pressureBar,pressureLabel]),permissionLabel]) width:DiagnosticsWidth];
    diagnosticPopover.delegate=self;
}
- (void)makeWindow {
    CGFloat height=MIN((CGFloat)WindowHeight,MAX((CGFloat)WindowMinHeight,NSScreen.mainScreen.visibleFrame.size.height-ScreenMargin));
    window=[[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,WindowWidth,height)
        styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskMiniaturizable|NSWindowStyleMaskResizable
        backing:NSBackingStoreBuffered defer:NO];
    window.title=@"MiniPen"; window.releasedWhenClosed=NO; window.delegate=self;
    window.contentMinSize=NSMakeSize(WindowMinWidth,WindowMinHeight);
    NSScrollView *scroll=[[NSScrollView alloc] initWithFrame:window.contentView.bounds];
    scroll.autoresizingMask=NSViewWidthSizable|NSViewHeightSizable;
    scroll.hasVerticalScroller=YES; scroll.autohidesScrollers=YES; scroll.scrollerStyle=NSScrollerStyleOverlay; scroll.drawsBackground=NO;
    window.contentView=scroll;
    PenDocumentView *document=[[PenDocumentView alloc] initWithFrame:scroll.contentView.bounds];
    scroll.documentView=document;
    document.translatesAutoresizingMaskIntoConstraints=NO;
    NSTextField *foot=[self caption:[NSString stringWithFormat:@"MiniPen %@ · Работает после закрытия окна",
        [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"]]];
    NSStackView *content=column(@[[self makeHeader],[self makePenCard],[self makeCanvasCard],
        [self makeButtonsCard],[self makeDisplayCard],foot]);
    content.spacing=SectionGap;
    pinContent(document,content,LayoutInset);
    NSClipView *clip=scroll.contentView;
    // Track viewport width, not height: the content determines scrollable height.
    [NSLayoutConstraint activateConstraints:@[
        [document.leadingAnchor constraintEqualToAnchor:clip.leadingAnchor],
        [document.topAnchor constraintEqualToAnchor:clip.topAnchor],
        [document.widthAnchor constraintEqualToAnchor:clip.widthAnchor]
    ]];
    [self makePopovers];
    [window.contentView layoutSubtreeIfNeeded];
    [scroll.contentView scrollToPoint:NSZeroPoint];
    [scroll reflectScrolledClipView:scroll.contentView];
    [window center];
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
    [window makeKeyAndOrderFront:nil];
    if (!wasVisible || !diagnosticTime) [self snapshotDiagnostics:monotonicSeconds() received:testView.received];
    [self poll:nil];
}
- (void)popoverDidClose:(NSNotification *)n {
    (void)n; [uiTimer invalidate]; uiTimer=nil;
}
- (void)windowWillClose:(NSNotification *)n {
    [curvePopover close]; [diagnosticPopover close]; [self popoverDidClose:n];
}
- (void)makeMenu {
    statusItem=[NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    NSImage *img=[NSImage imageWithSystemSymbolName:@"pencil.tip" accessibilityDescription:@"MiniPen"];
    if (img) { img.template=YES; statusItem.button.image=img; } else statusItem.button.title=@"Pen";
    NSMenu *menu=[[NSMenu alloc] init];
    [self menuItem:@"Настройки MiniPen…" action:@selector(showSettings:) symbol:nil menu:menu];
    pauseItem=[self menuItem:@"Приостановить перо" action:@selector(toggleEnabled:) symbol:nil menu:menu];
    [self menuItem:@"Переподключить" action:@selector(reconnect:) symbol:nil menu:menu];
    [menu addItem:NSMenuItem.separatorItem];
    NSMenuItem *quit=[menu addItemWithTitle:@"Выйти из MiniPen" action:@selector(terminate:) keyEquivalent:@"q"]; quit.target=NSApp;
    statusItem.menu=menu;
}
- (void)applicationDidFinishLaunching:(NSNotification *)n {
    (void)n; [self loadPrefs];
    // Only our own AppKit receiver: disable mouse-event merging for the diagnostic canvas.
    [NSEvent setMouseCoalescingEnabled:NO];
    permissionPost=CGPreflightPostEventAccess(); permissionListen=CGPreflightListenEventAccess();
    eventSource=CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
    [self makeWindow]; [self makeMenu]; [self syncControls]; [self refreshScreens];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(screensChanged:) name:NSApplicationDidChangeScreenParametersNotification object:nil];
    [self startHID];
    permissionTimer=repeatTimer(self,@selector(poll:),2,.25);
    [self showSettings:nil];
}
- (BOOL)applicationShouldHandleReopen:(NSApplication *)app hasVisibleWindows:(BOOL)flag { (void)app; (void)flag; [self showSettings:nil]; return YES; }
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender { (void)sender; return NO; }
- (void)applicationWillTerminate:(NSNotification *)n { (void)n; [permissionTimer invalidate]; [uiTimer invalidate]; [self stopHID]; if(eventSource) CFRelease(eventSource); [NSNotificationCenter.defaultCenter removeObserver:self]; }
@end

int main(void) {
    @autoreleasepool {
        NSApplication *app=NSApplication.sharedApplication;
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        __attribute__((objc_precise_lifetime)) MiniPen *delegate=[[MiniPen alloc] init]; app.delegate=delegate;
        [app run];
        (void)delegate;
    }
    return 0;
}
