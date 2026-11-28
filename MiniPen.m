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

static NSString *const MainScreenKey = @"main";
static NSString *screenKey(CGDirectDisplayID d) {
    CFUUIDRef uuid=CGDisplayCreateUUIDFromDisplayID(d);
    if (!uuid) return [NSString stringWithFormat:@"id:%u",d];
    NSString *s=CFBridgingRelease(CFUUIDCreateString(NULL,uuid)); CFRelease(uuid);
    return s ?: [NSString stringWithFormat:@"id:%u",d];
}
static CGDirectDisplayID screenID(NSScreen *s) {
    return [s.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
}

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
    [_ink moveToPoint:p]; [_ink lineToPoint:p]; _drawing=YES; ++_points; self.needsDisplay=YES;
}
- (void)mouseDragged:(NSEvent *)e {
    if (!_drawing || _points>=8192) return;
    [_ink lineToPoint:[self convertPoint:e.locationInWindow fromView:nil]];
    ++_received; ++_points; self.needsDisplay=YES;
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

@interface MiniPen : NSObject <NSApplicationDelegate,NSWindowDelegate,NSPopoverDelegate> {
    IOHIDManagerRef manager;
    CGEventSourceRef eventSource;
    BOOL attached, enabled, pressed, aspect, rotate, permissionPost, permissionListen, nativePressure, inProximity;
    unsigned threshold, pressure, curve, sideBits;
    PenAction buttonOne, buttonTwo, heldMouse;
    BOOL suppressTip, sideArmed;
    int64_t sideEventNumber;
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
    double lastPacket, reportTime;
    NSString *selected;
    CGDirectDisplayID targetDisplay;
    CGRect targetBounds;
    NSString *hidError;
    NSWindow *window;
    NSPopUpButton *screens, *curveMenu;
    NSSwitch *enableBox, *aspectBox, *rotateBox, *nativeBox;
    NSMenuItem *directItem, *sessionItem;
    NSSegmentedControl *profileControl;
    NSPopover *diagnosticPopover;
    NSButton *moreButton;
    NSSlider *tipSlider, *smoothSlider;
    NSTextField *smoothValue, *diagnosticLabel;
    NSTextField *tipValue, *statusLabel, *permissionLabel, *pressureLabel;
    NSProgressIndicator *pressureBar;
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
        if (postedPointValid) {
            CGEventSetIntegerValueField(e,kCGMouseEventDeltaX,llround(point.x-postedPoint.x));
            CGEventSetIntegerValueField(e,kCGMouseEventDeltaY,llround(point.y-postedPoint.y));
        }
    }
    // Preserve monotonic event order even when multiple points share a tick.
    CGEventTimestamp timestamp=CGEventGetTimestamp(e);
    if (timestamp<=postedTimestamp) { timestamp=postedTimestamp+1; CGEventSetTimestamp(e,timestamp); }
    postedTimestamp=timestamp;
    if (nativePressure) {
        BOOL contact=(type==kCGEventLeftMouseDown || type==kCGEventLeftMouseDragged);
        double value=contact?shaped_pressure((unsigned)lround(sample.pressure),curve):0;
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
- (void)drainMotion:(NSTimer *)sender {
    (void)sender;
    PenMotion p;
    if (pen_queue_pop(&motionQueue,&p))
        [self postEvent:kCGEventLeftMouseDragged point:CGPointMake(p.point.x,p.point.y) sample:p.sample];
    if (!motionQueue.count) { [motionTimer invalidate]; motionTimer=nil; }
}
- (void)flushMotion {
    if (!motionTimer && !motionQueue.count) return;
    [motionTimer invalidate]; motionTimer=nil;
    PenMotion p;
    while (pen_queue_pop(&motionQueue,&p))
        [self postEvent:kCGEventLeftMouseDragged point:CGPointMake(p.point.x,p.point.y) sample:p.sample];
}
- (void)send:(CGEventType)type point:(CGPoint)point sample:(PenSample)sample {
    if (type!=kCGEventLeftMouseDragged || smoother.strength==0 || directDelivery) {
        [self flushMotion]; [self postEvent:type point:point sample:sample]; return;
    }
    // Send the first event immediately. Spread subsequent events across
    // run-loop turns, but cap the backlog and never lose/reorder a point.
    if (!motionTimer) {
        [self postEvent:type point:point sample:sample];
        motionTimer=[NSTimer timerWithTimeInterval:.003 target:self selector:@selector(drainMotion:) userInfo:nil repeats:YES];
        [NSRunLoop.mainRunLoop addTimer:motionTimer forMode:NSRunLoopCommonModes];
        return;
    }
    PenMotion motion={sample,{point.x,point.y}};
    if (!pen_queue_push(&motionQueue,motion)) {
        PenMotion oldest;
        if (pen_queue_pop(&motionQueue,&oldest)) {
            ++overflowCount;
            [self postEvent:type point:CGPointMake(oldest.point.x,oldest.point.y) sample:oldest.sample];
        }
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
    unsigned steps=pen_segment_steps(a,b,c,seg,nativePressure);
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
    CGEventType type=left?(phase==0?kCGEventLeftMouseDown:phase==1?kCGEventLeftMouseDragged:kCGEventLeftMouseUp):
        right?(phase==0?kCGEventRightMouseDown:phase==1?kCGEventRightMouseDragged:kCGEventRightMouseUp):
        (phase==0?kCGEventOtherMouseDown:phase==1?kCGEventOtherMouseDragged:kCGEventOtherMouseUp);
    CGEventRef e=CGEventCreateMouseEvent(eventSource,type,point,button);
    if (!e) return;
    if (phase==0) { strokeNumber=strokeNumber>=INT32_MAX?1:strokeNumber+1; sideEventNumber=strokeNumber; }
    CGEventSetIntegerValueField(e,kCGMouseEventNumber,sideEventNumber);
    CGEventSetIntegerValueField(e,kCGMouseEventButtonNumber,button);
    CGEventSetIntegerValueField(e,kCGMouseEventClickState,1);
    CGEventSetFlags(e,CGEventGetFlags(e)|kCGEventFlagMaskNonCoalesced);
    if (phase==1) {
        CGEventSetIntegerValueField(e,kCGMouseEventDeltaX,llround(point.x-sidePoint.x));
        CGEventSetIntegerValueField(e,kCGMouseEventDeltaY,llround(point.y-sidePoint.y));
    }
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
- (void)deviceRemoved { attached=NO; pressure=0; lastPacket=0; [self releasePen]; [self refreshStatus]; }
- (void)receive:(uint32_t)rid bytes:(uint8_t *)bytes length:(CFIndex)len {
    Pen samples[PEN_REPORT_SAMPLES];
    size_t count=decode_pen_report(rid,bytes,(size_t)len,samples);
    if (!count) return;
    ++packetCount; sampleCount+=count;
    // Timestamp once per report, not once per constituent sample.
    reportTime=monotonicSeconds();
    BOOL wasActive=lastPacket!=0;
    for (size_t i=0;i<count;i++) [self processPen:samples[i]];
    if (wasActive!=(lastPacket!=0)) [self refreshStatus];
}
- (void)processPen:(Pen)p {
    attached=YES;
    pressure=p.near?p.pressure:0;
    if (!enabled || !permissionPost || !p.near || !targetValid) {
        if (pressed || inProximity || watchdogTimer) [self releasePen];
        return;
    }
    lastPacket=reportTime;
    if (!watchdogTimer) {
        watchdogTimer=[NSTimer timerWithTimeInterval:.25 target:self selector:@selector(watchdog:) userInfo:nil repeats:YES];
        watchdogTimer.tolerance=.025;
        [NSRunLoop.mainRunLoop addTimer:watchdogTimer forMode:NSRunLoopCommonModes];
    }
    PenSample sample={p.x,p.y,p.pressure};
    BOOL down=tip_down(p,threshold,pressed);
    unsigned bits=p.buttons;
    if (!bits) sideArmed=YES;
    unsigned active=sideArmed?bits:0;
    BOOL sideChanged=active!=sideBits;
    sideBits=active;
    PenAction wanted=pen_mouse_action(active,buttonOne,buttonTwo,heldMouse);
    // Hover repeats and smoothed strokes do not need raw screen mapping.
    if (!sideChanged && !down && !pressed && heldMouse==PenActionNone &&
        !suppressTip && hoverValid && pen_same(sample,hoverSample)) return;
    if (pressed && down && wanted==PenActionNone && heldMouse==PenActionNone && !suppressTip && smoother.strength>0) {
        // Repeated stationary samples still advance the EMA.
        [self postSegment:pen_smooth_next(&smoother,sample)];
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
    if (down && !pressed) {
        // Snapshot the setting for this stroke so slider changes never jump mid-line.
        pen_smooth_begin(&smoother,sample,smoothing);
        [self send:kCGEventMouseMoved point:pt sample:sample];
        [self send:kCGEventLeftMouseDown point:pt sample:sample];
        lastPoint=pt;
    } else if (down) {
        if (smoother.strength>0) {
            [self postSegment:pen_smooth_next(&smoother,sample)];
        } else if (!pen_same(smoother.raw,sample)) {
            smoother.raw=smoother.filtered=smoother.output=sample;
            [self send:kCGEventLeftMouseDragged point:pt sample:sample];
            lastPoint=pt;
        }
    } else if (pressed) {
        [self finishTip];
        [self send:kCGEventMouseMoved point:pt sample:sample];
        lastPoint=pt;
    } else {
        [self send:kCGEventMouseMoved point:pt sample:sample];
        lastPoint=pt;
    }
    pressed=down;
    hoverValid=!down; if (hoverValid) hoverSample=sample;
}
- (void)stopHID {
    [self releasePen]; attached=NO; pressure=0; lastPacket=0;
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
    if (!diagnosticPopover.shown) return;
    static NSString *const buttonStates[]={@"Кнопки: 1 ○    2 ○",@"Кнопки: 1 ●    2 ○",@"Кнопки: 1 ○    2 ●",@"Кнопки: 1 ●    2 ●"};
    NSString *buttons=buttonStates[sideBits&3u];
    if (![buttonStatus.stringValue isEqualToString:buttons]) buttonStatus.stringValue=buttons;
    if (pressureBar.doubleValue!=pressure) {
        pressureBar.doubleValue=pressure;
        pressureLabel.stringValue=[NSString stringWithFormat:@"%u / 4095",pressure];
    }
}
- (void)refreshPermissionLabel {
    if (!diagnosticPopover.shown) return;
    permissionLabel.stringValue=[NSString stringWithFormat:@"Курсор: %@  ·  Ввод: %@",permissionPost?@"разрешён":@"нет доступа",permissionListen?@"разрешён":@"проверьте доступ"];
}
- (void)watchdog:(NSTimer *)sender {
    (void)sender;
    if (monotonicSeconds()-lastPacket>0.6) {
        [self releasePen]; pressure=0; lastPacket=0; [self refreshStatus];
    }
}
- (void)poll:(NSTimer *)sender {
    (void)sender;
    BOOL oldListen=permissionListen, oldPost=permissionPost;
    permissionPost=CGPreflightPostEventAccess(); permissionListen=CGPreflightListenEventAccess();
    if (oldPost && !permissionPost) [self releasePen];
    if (!oldListen && permissionListen && !attached) [self startHID];
    if (oldListen!=permissionListen || oldPost!=permissionPost) [self refreshPermissionLabel];
    [self refreshStatus];
    if (!uiTimer && window.isVisible) [self updateDiagnostics];
}
- (void)updateUI:(NSTimer *)sender {
    (void)sender; [self refreshStatus]; [self updateDiagnostics];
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
        diagnosticTime=now; diagnosticPackets=packetCount; diagnosticSamples=sampleCount;
        diagnosticSent=sentCount; diagnosticOverflow=overflowCount; diagnosticReceived=received;
    }
}
- (void)resolveTarget {
    [self releasePen]; targetDisplay=CGMainDisplayID();
    for (NSScreen *s in NSScreen.screens) {
        CGDirectDisplayID d=screenID(s);
        if ([selected isEqualToString:screenKey(d)]) { targetDisplay=d; break; }
    }
    targetBounds=CGDisplayBounds(targetDisplay);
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
    screens.lastItem.representedObject=MainScreenKey;
    NSInteger index=0;
    NSUInteger screenNumber=0;
    for (NSScreen *s in NSScreen.screens) {
        CGDirectDisplayID d=screenID(s);
        CGRect r=CGDisplayBounds(d);
        NSString *key=screenKey(d);
        NSString *label=[NSString stringWithFormat:@"%lu. %@ — %.0f × %.0f%@",(unsigned long)++screenNumber,s.localizedName,r.size.width,r.size.height,d==CGMainDisplayID()?@" (основной)":@""];
        [screens addItemWithTitle:label];
        screens.lastItem.representedObject=key;
        if ([selected isEqualToString:key]) index=screens.numberOfItems-1;
    }
    if (index==0 && ![selected isEqualToString:MainScreenKey]) {
        [screens addItemWithTitle:@"Выбранный недоступен → основной"];
        screens.lastItem.representedObject=selected; index=screens.numberOfItems-1;
    }
    [screens selectItemAtIndex:index]; [self resolveTarget];
}
- (void)screensChanged:(NSNotification *)n { (void)n; [self refreshScreens]; }
- (void)loadPrefs {
    NSUserDefaults *d=NSUserDefaults.standardUserDefaults;
    [d registerDefaults:@{@"Screen":MainScreenKey,@"Enabled":@YES,@"Aspect":@NO,@"Rotate":@NO,@"Threshold":@1,@"NativePressure":@YES,@"Curve":@0,@"Smoothing":@0.55,@"DirectDelivery":@NO,@"SessionDelivery":@YES,@"PenButton1":@1,@"PenButton2":@2}];
    selected=[d stringForKey:@"Screen"] ?: MainScreenKey;
    enabled=[d boolForKey:@"Enabled"]; aspect=[d boolForKey:@"Aspect"]; rotate=[d boolForKey:@"Rotate"];
    nativePressure=[d boolForKey:@"NativePressure"]; curve=(unsigned)MAX(0,MIN(2,[d integerForKey:@"Curve"]));
    threshold=(unsigned)MAX(1,MIN(1024,[d integerForKey:@"Threshold"]));
    smoothing=clamp01([d doubleForKey:@"Smoothing"]);
    directDelivery=[d boolForKey:@"DirectDelivery"];
    sessionDelivery=[d boolForKey:@"SessionDelivery"];
    buttonOne=pen_action_from_pref([d integerForKey:@"PenButton1"]);
    buttonTwo=pen_action_from_pref([d integerForKey:@"PenButton2"]);
}
- (void)savePrefs {
    NSUserDefaults *d=NSUserDefaults.standardUserDefaults;
    [d setObject:selected forKey:@"Screen"]; [d setBool:enabled forKey:@"Enabled"];
    [d setBool:aspect forKey:@"Aspect"]; [d setBool:rotate forKey:@"Rotate"]; [d setInteger:threshold forKey:@"Threshold"];
    [d setBool:nativePressure forKey:@"NativePressure"]; [d setInteger:curve forKey:@"Curve"]; [d setDouble:smoothing forKey:@"Smoothing"]; [d setBool:directDelivery forKey:@"DirectDelivery"]; [d setBool:sessionDelivery forKey:@"SessionDelivery"];
    [d setInteger:buttonOne forKey:@"PenButton1"]; [d setInteger:buttonTwo forKey:@"PenButton2"];
}
- (void)syncControls {
    enableBox.state=enabled?NSControlStateValueOn:NSControlStateValueOff;
    directItem.state=directDelivery?NSControlStateValueOn:NSControlStateValueOff;
    sessionItem.state=sessionDelivery?NSControlStateValueOn:NSControlStateValueOff;
    [buttonOneMenu selectItemWithTag:buttonOne]; [buttonTwoMenu selectItemWithTag:buttonTwo];
    [self syncProfile];
    aspectBox.state=aspect?NSControlStateValueOn:NSControlStateValueOff;
    rotateBox.state=rotate?NSControlStateValueOn:NSControlStateValueOff;
    nativeBox.state=nativePressure?NSControlStateValueOn:NSControlStateValueOff;
    [curveMenu selectItemAtIndex:curve]; curveMenu.enabled=nativePressure;
    tipSlider.integerValue=threshold; tipValue.stringValue=[NSString stringWithFormat:@"%u",threshold];
    smoothSlider.doubleValue=smoothing*100; smoothValue.stringValue=[NSString stringWithFormat:@"%.0f%%",smoothing*100];
    [self refreshStatus];
}
- (void)changeScreen:(id)sender { (void)sender; selected=screens.selectedItem.representedObject ?: MainScreenKey; [self resolveTarget]; [self savePrefs]; }
- (void)changeEnabled:(id)sender { (void)sender; enabled=enableBox.state==NSControlStateValueOn; [self releasePen]; [self savePrefs]; [self refreshStatus]; }
- (void)toggleEnabled:(id)sender { (void)sender; enabled=!enabled; [self releasePen]; [self savePrefs]; [self syncControls]; }
- (void)changeMapping:(id)sender { (void)sender; [self releasePen]; aspect=aspectBox.state==NSControlStateValueOn; rotate=rotateBox.state==NSControlStateValueOn; [self updateMapping]; [self savePrefs]; }
- (void)changeTip:(id)sender {
    (void)sender;
    unsigned value=(unsigned)tipSlider.integerValue; if (threshold==value) return;
    threshold=value; tipValue.stringValue=[NSString stringWithFormat:@"%u",threshold];
    [NSUserDefaults.standardUserDefaults setInteger:threshold forKey:@"Threshold"];
}
- (void)changeButtons:(id)sender {
    (void)sender; [self releasePen];
    buttonOne=pen_action_from_pref(buttonOneMenu.selectedItem.tag);
    buttonTwo=pen_action_from_pref(buttonTwoMenu.selectedItem.tag);
    [self savePrefs]; [self refreshStatus];
}
- (void)changeSession:(id)sender { (void)sender; [self releasePen]; sessionDelivery=!sessionDelivery; [self savePrefs]; [self syncControls]; }
- (void)changeDelivery:(id)sender { (void)sender; [self flushMotion]; directDelivery=!directDelivery; [self savePrefs]; [self syncControls]; }
- (void)changeSmoothing:(id)sender {
    (void)sender;
    double value=clamp01(smoothSlider.doubleValue/100); if (smoothing==value) return;
    smoothing=value; smoothValue.stringValue=[NSString stringWithFormat:@"%.0f%%",smoothing*100];
    [self syncProfile];
    [NSUserDefaults.standardUserDefaults setDouble:smoothing forKey:@"Smoothing"];
}
- (void)changePressure:(id)sender { (void)sender; [self releasePen]; nativePressure=nativeBox.state==NSControlStateValueOn; curve=(unsigned)MAX(0,curveMenu.indexOfSelectedItem); [self savePrefs]; [self syncControls]; }
- (void)reset:(id)sender { (void)sender; [self releasePen]; selected=MainScreenKey; enabled=YES; aspect=NO; rotate=NO; threshold=1; nativePressure=YES; curve=0; smoothing=.55; directDelivery=NO; sessionDelivery=YES; buttonOne=PenActionRight; buttonTwo=PenActionMiddle; [self savePrefs]; [self syncControls]; [self refreshScreens]; }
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
- (NSTextField *)label:(NSString *)s frame:(NSRect)f parent:(NSView *)v {
    NSTextField *t=[NSTextField labelWithString:s]; t.frame=f; [v addSubview:t]; return t;
}
- (NSButton *)button:(NSString *)s frame:(NSRect)f action:(SEL)a parent:(NSView *)v {
    NSButton *b=[NSButton buttonWithTitle:s target:self action:a]; b.frame=f; [v addSubview:b]; return b;
}
- (NSSwitch *)toggle:(NSString *)title frame:(NSRect)f action:(SEL)action parent:(NSView *)v {
    NSSwitch *control=[[NSSwitch alloc] initWithFrame:NSMakeRect(f.origin.x,f.origin.y,42,24)];
    control.controlSize=NSControlSizeSmall; control.target=self; control.action=action;
    [control setAccessibilityLabel:title]; [v addSubview:control];
    [self label:title frame:NSMakeRect(f.origin.x+47,f.origin.y+3,f.size.width-47,20) parent:v];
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
    NSImageView *image=[[NSImageView alloc] initWithFrame:NSMakeRect(16,rect.size.height-37,22,22)];
    image.image=[NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil];
    image.contentTintColor=NSColor.controlAccentColor; image.imageScaling=NSImageScaleProportionallyDown;
    [card addSubview:image];
    NSTextField *label=[self label:title frame:NSMakeRect(46,rect.size.height-37,350,24) parent:card];
    label.font=[NSFont systemFontOfSize:16 weight:NSFontWeightSemibold];
    return card;
}
- (NSPopUpButton *)popup:(NSRect)rect items:(NSArray<NSString *> *)items action:(SEL)action parent:(NSView *)parent {
    NSPopUpButton *popup=[[NSPopUpButton alloc] initWithFrame:rect pullsDown:NO];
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
    if (!uiTimer) {
        uiTimer=[NSTimer timerWithTimeInterval:.25 target:self selector:@selector(updateUI:) userInfo:nil repeats:YES];
        uiTimer.tolerance=.05;
        [NSRunLoop.mainRunLoop addTimer:uiTimer forMode:NSRunLoopCommonModes];
    }
}
- (void)about:(id)sender { (void)sender; [NSApp orderFrontStandardAboutPanel:nil]; }
- (void)showMore:(NSButton *)sender {
    [diagnosticPopover close]; [self syncControls];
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
    const CGFloat documentHeight=706, width=560;
    CGFloat height=MIN(documentHeight,MAX(320.0,NSScreen.mainScreen.visibleFrame.size.height-50.0));
    window=[[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,width,height) styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskMiniaturizable backing:NSBackingStoreBuffered defer:NO];
    window.title=@"MiniPen"; window.releasedWhenClosed=NO; window.delegate=self;
    NSScrollView *scroll=[[NSScrollView alloc] initWithFrame:window.contentView.bounds];
    scroll.autoresizingMask=NSViewWidthSizable|NSViewHeightSizable; scroll.hasVerticalScroller=YES; scroll.autohidesScrollers=YES; scroll.scrollerStyle=NSScrollerStyleOverlay; scroll.drawsBackground=NO;
    NSView *v=[[NSView alloc] initWithFrame:NSMakeRect(0,0,width,documentHeight)];
    scroll.documentView=v; window.contentView=scroll;

    NSImageView *appIcon=[[NSImageView alloc] initWithFrame:NSMakeRect(20,644,52,52)];
    appIcon.image=NSApp.applicationIconImage; appIcon.imageScaling=NSImageScaleProportionallyDown; [v addSubview:appIcon];
    NSTextField *heading=[self label:@"MiniPen" frame:NSMakeRect(82,670,240,28) parent:v];
    heading.font=[NSFont systemFontOfSize:25 weight:NSFontWeightBold];
    statusLabel=[self label:@"Ожидание планшета" frame:NSMakeRect(82,646,350,20) parent:v];
    statusLabel.font=[NSFont systemFontOfSize:12];
    enableBox=[self toggle:@"Перо" frame:NSMakeRect(397,674,105,24) action:@selector(changeEnabled:) parent:v];
    moreButton=[self button:@"⋯" frame:NSMakeRect(503,670,39,30) action:@selector(showMore:) parent:v];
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

    NSView *pen=[self card:NSMakeRect(18,420,524,212) title:@"Перо и письмо" symbol:@"pencil.tip" parent:v];
    [self label:@"Сглаживание" frame:NSMakeRect(18,141,148,20) parent:pen];
    smoothSlider=[[NSSlider alloc] initWithFrame:NSMakeRect(174,137,284,27)];
    smoothSlider.minValue=0; smoothSlider.maxValue=100; smoothSlider.continuous=YES; smoothSlider.toolTip=@"0% — исходные координаты. Чем выше значение, тем сильнее стабилизация траектории; на максимуме возможна небольшая задержка и округление деталей."; smoothSlider.target=self; smoothSlider.action=@selector(changeSmoothing:); [pen addSubview:smoothSlider];
    smoothValue=[self label:@"55%" frame:NSMakeRect(465,141,42,20) parent:pen]; smoothValue.alignment=NSTextAlignmentRight;
    profileControl=[NSSegmentedControl segmentedControlWithLabels:@[@"Точно",@"Письмо",@"Плавно"] trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(preset:)];
    profileControl.frame=NSMakeRect(174,104,333,28); [pen addSubview:profileControl];
    [self label:@"Профиль" frame:NSMakeRect(18,108,148,20) parent:pen];
    nativeBox=[self toggle:@"Сила нажатия" frame:NSMakeRect(18,72,210,24) action:@selector(changePressure:) parent:pen];
    curveMenu=[self popup:NSMakeRect(246,68,263,30) items:@[@"Линейная",@"Мягкая",@"Жёсткая"] action:@selector(changePressure:) parent:pen];
    [curveMenu setAccessibilityLabel:@"Кривая давления"];
    [self label:@"Порог касания" frame:NSMakeRect(18,39,148,20) parent:pen];
    tipSlider=[[NSSlider alloc] initWithFrame:NSMakeRect(174,35,284,27)];
    tipSlider.minValue=1; tipSlider.maxValue=1024; tipSlider.continuous=YES; tipSlider.target=self; tipSlider.action=@selector(changeTip:); [pen addSubview:tipSlider];
    tipValue=[self label:@"1" frame:NSMakeRect(465,39,42,20) parent:pen]; tipValue.alignment=NSTextAlignmentRight;
    NSTextField *hint=[self label:@"0% — без фильтра · 100% — стабилизация. Со следующего штриха." frame:NSMakeRect(18,13,488,17) parent:pen];
    hint.font=[NSFont systemFontOfSize:11]; hint.textColor=NSColor.secondaryLabelColor;

    NSView *buttons=[self card:NSMakeRect(18,300,524,108) title:@"Кнопки пера" symbol:@"computermouse" parent:v];
    [self label:@"Кнопка 1" frame:NSMakeRect(18,43,100,20) parent:buttons];
    [self label:@"Кнопка 2" frame:NSMakeRect(270,43,100,20) parent:buttons];
    buttonOneMenu=[self buttonMenu:NSMakeRect(15,9,242,30) parent:buttons];
    buttonTwoMenu=[self buttonMenu:NSMakeRect(267,9,242,30) parent:buttons];
    [buttonOneMenu setAccessibilityLabel:@"Кнопка пера 1"]; [buttonTwoMenu setAccessibilityLabel:@"Кнопка пера 2"];

    NSView *canvas=[self card:NSMakeRect(18,130,524,158) title:@"Проверка письма" symbol:@"scribble" parent:v];
    [self button:@"Очистить" frame:NSMakeRect(414,119,95,30) action:@selector(clearTest:) parent:canvas];
    testView=[[PenTestView alloc] initWithFrame:NSMakeRect(16,14,492,99)]; [canvas addSubview:testView];

    NSView *display=[self card:NSMakeRect(18,24,524,94) title:@"Экран" symbol:@"display" parent:v];
    screens=[self popup:NSMakeRect(174,52,335,30) items:@[] action:@selector(changeScreen:) parent:display];
    [screens setAccessibilityLabel:@"Монитор"];
    aspectBox=[self toggle:@"Сохранять пропорции" frame:NSMakeRect(18,15,250,24) action:@selector(changeMapping:) parent:display];
    rotateBox=[self toggle:@"Поворот на 180°" frame:NSMakeRect(270,15,239,24) action:@selector(changeMapping:) parent:display];
    NSTextField *foot=[self label:@"MiniPen 0.10 · Работает после закрытия окна" frame:NSMakeRect(22,4,515,16) parent:v];
    foot.font=[NSFont systemFontOfSize:10]; foot.textColor=NSColor.secondaryLabelColor;

    diagnosticPopover=[[NSPopover alloc] init]; diagnosticPopover.behavior=NSPopoverBehaviorTransient; diagnosticPopover.animates=NO; diagnosticPopover.delegate=self;
    NSViewController *dc=[[NSViewController alloc] init]; NSView *dv=[[NSView alloc] initWithFrame:NSMakeRect(0,0,490,164)]; dc.view=dv;
    diagnosticPopover.contentViewController=dc; diagnosticPopover.contentSize=dv.frame.size;
    NSTextField *dt=[self label:@"Диагностика" frame:NSMakeRect(15,133,460,22) parent:dv]; dt.font=[NSFont systemFontOfSize:15 weight:NSFontWeightSemibold];
    diagnosticLabel=[self label:@"HID: —" frame:NSMakeRect(15,108,460,18) parent:dv];
    deliveryLabel=[self label:@"События: —" frame:NSMakeRect(15,86,460,18) parent:dv];
    buttonStatus=[self label:@"Кнопки: 1 ○    2 ○" frame:NSMakeRect(15,64,460,18) parent:dv];
    pressureBar=[[NSProgressIndicator alloc] initWithFrame:NSMakeRect(15,40,360,12)]; pressureBar.style=NSProgressIndicatorStyleBar; pressureBar.indeterminate=NO; pressureBar.minValue=0; pressureBar.maxValue=4095; [dv addSubview:pressureBar];
    pressureLabel=[self label:@"0 / 4095" frame:NSMakeRect(380,37,95,18) parent:dv]; pressureLabel.alignment=NSTextAlignmentRight;
    permissionLabel=[self label:@"" frame:NSMakeRect(15,10,460,20) parent:dv];
    for (NSTextField *l in @[diagnosticLabel,deliveryLabel,buttonStatus,pressureLabel,permissionLabel]) { l.font=[NSFont systemFontOfSize:11]; l.textColor=NSColor.secondaryLabelColor; }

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
    [window makeKeyAndOrderFront:nil];
    if (!wasVisible || !diagnosticTime) {
        diagnosticTime=monotonicSeconds(); diagnosticPackets=packetCount; diagnosticSamples=sampleCount;
        diagnosticSent=sentCount; diagnosticOverflow=overflowCount; diagnosticReceived=testView.received;
    }
    [self poll:nil];
}
- (void)popoverDidClose:(NSNotification *)n {
    (void)n; [uiTimer invalidate]; uiTimer=nil;
}
- (void)windowWillClose:(NSNotification *)n {
    (void)n; [diagnosticPopover close]; [uiTimer invalidate]; uiTimer=nil;
}
- (void)makeMenu {
    statusItem=[NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    NSImage *img=[NSImage imageWithSystemSymbolName:@"pencil.tip" accessibilityDescription:@"MiniPen"];
    if (img) { img.template=YES; statusItem.button.image=img; } else statusItem.button.title=@"Pen";
    NSMenu *menu=[[NSMenu alloc] init];
    NSMenuItem *settings=[menu addItemWithTitle:@"Настройки MiniPen…" action:@selector(showSettings:) keyEquivalent:@""]; settings.target=self;
    pauseItem=[menu addItemWithTitle:@"Приостановить перо" action:@selector(toggleEnabled:) keyEquivalent:@""]; pauseItem.target=self;
    NSMenuItem *re=[menu addItemWithTitle:@"Переподключить" action:@selector(reconnect:) keyEquivalent:@""]; re.target=self;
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
    permissionTimer=[NSTimer timerWithTimeInterval:2.0 target:self selector:@selector(poll:) userInfo:nil repeats:YES];
    permissionTimer.tolerance=.25;
    [NSRunLoop.mainRunLoop addTimer:permissionTimer forMode:NSRunLoopCommonModes];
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
