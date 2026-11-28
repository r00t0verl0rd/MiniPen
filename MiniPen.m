#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>
#import <IOKit/hid/IOHIDManager.h>
#import "PenCore.h"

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

@interface MiniPen : NSObject <NSApplicationDelegate,NSWindowDelegate> {
    IOHIDManagerRef manager;
    CGEventSourceRef eventSource;
    BOOL attached, enabled, pressed, aspect, rotate, permissionPost, permissionListen, nativePressure, inProximity;
    unsigned threshold, pressure, curve;
    unsigned long packetCount, sampleCount;
    CFAbsoluteTime diagnosticTime;
    unsigned long diagnosticPackets, diagnosticSamples;
    CGPoint lastPoint;
    PenSmoother smoother;
    PenMapping mapping;
    PenSample hoverSample;
    BOOL hoverValid;
    double smoothing;
    CFAbsoluteTime lastPacket;
    NSString *selected;
    CGDirectDisplayID targetDisplay;
    CGRect targetBounds;
    NSString *hidError;
    NSWindow *window;
    NSPopUpButton *screens, *curveMenu;
    NSButton *enableBox, *aspectBox, *rotateBox, *nativeBox;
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
    CGEventPost(kCGHIDEventTap,e); CFRelease(e);
    inProximity=enter;
}
- (void)send:(CGEventType)type point:(CGPoint)point sample:(PenSample)sample {
    CGEventRef e=CGEventCreateMouseEvent(eventSource,type,point,kCGMouseButtonLeft);
    if (!e) return;
    if (type==kCGEventLeftMouseDragged)
        CGEventSetFlags(e,CGEventGetFlags(e)|kCGEventFlagMaskNonCoalesced);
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
    CGEventPost(kCGHIDEventTap,e); CFRelease(e);
}
- (CGPoint)pointForSample:(PenSample)sample {
    /* Keep fractional coordinates through the screen mapping. */
    PenPoint pos=pen_map(mapping,sample.x,sample.y);
    return CGPointMake(targetBounds.origin.x+(targetBounds.size.width-1)*pos.x,
                       targetBounds.origin.y+(targetBounds.size.height-1)*pos.y);
}
- (void)postSegment:(PenSegment)seg {
    if (pen_same(seg.start,seg.control) && pen_same(seg.control,seg.end)) return;
    // Use unclipped screen-scaled curvature so crossing a cropped edge
    // cannot hide a bend. Offsets and rotation signs cancel in the error.
    double sx=mapping.sx*(targetBounds.size.width-1);
    double sy=mapping.sy*(targetBounds.size.height-1);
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
- (void)releasePen {
    [watchdogTimer invalidate]; watchdogTimer=nil;
    hoverValid=NO; lastPacket=0;
    if (pressed) {
        if (smoother.strength>0) {
            PenSegment tail=pen_smooth_finish(&smoother);
            if (tail.start.x!=tail.end.x || tail.start.y!=tail.end.y ||
                tail.start.pressure!=tail.end.pressure) [self postSegment:tail];
        }
        [self send:kCGEventLeftMouseUp point:lastPoint sample:smoother.raw];
        pressed=NO;
    }
    [self proximity:NO point:lastPoint];
}
- (void)deviceAttached { attached=YES; hidError=nil; [self refreshStatus]; }
- (void)deviceRemoved { attached=NO; pressure=0; lastPacket=0; [self releasePen]; [self refreshStatus]; }
- (void)receive:(uint32_t)rid bytes:(uint8_t *)bytes length:(CFIndex)len {
    Pen samples[PEN_REPORT_SAMPLES];
    size_t count=decode_pen_report(rid,bytes,(size_t)len,samples);
    if (!count) return;
    ++packetCount; sampleCount+=count;
    // Process real hardware samples in order, not just the first frame.
    for (size_t i=0;i<count;i++) [self processPen:samples[i]];
}
- (void)processPen:(Pen)p {
    attached=YES;
    pressure=p.near?p.pressure:0;
    if (!enabled || !permissionPost || !p.near || CGRectIsEmpty(targetBounds)) {
        if (pressed || inProximity || watchdogTimer) [self releasePen];
        return;
    }
    lastPacket=CFAbsoluteTimeGetCurrent();
    if (!watchdogTimer) {
        watchdogTimer=[NSTimer timerWithTimeInterval:.25 target:self selector:@selector(watchdog:) userInfo:nil repeats:YES];
        [NSRunLoop.mainRunLoop addTimer:watchdogTimer forMode:NSRunLoopCommonModes];
    }
    PenSample sample={p.x,p.y,p.pressure};
    BOOL down=tip_down(p,threshold,pressed);
    if (!down && !pressed && hoverValid && pen_same(sample,hoverSample)) return;
    CGPoint pt=[self pointForSample:sample];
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
            smoother.raw=sample;
            [self send:kCGEventLeftMouseDragged point:pt sample:sample];
            lastPoint=pt;
        }
    } else if (pressed) {
        if (smoother.strength>0) {
            PenSegment tail=pen_smooth_finish(&smoother);
            if (tail.start.x!=tail.end.x || tail.start.y!=tail.end.y ||
                tail.start.pressure!=tail.end.pressure) [self postSegment:tail];
            [self send:kCGEventLeftMouseUp point:lastPoint sample:smoother.raw];
            [self send:kCGEventMouseMoved point:pt sample:sample];
        } else [self send:kCGEventLeftMouseUp point:pt sample:sample];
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
    // This text changes only when permissions change.
    if (pressureBar.doubleValue!=pressure) {
        pressureBar.doubleValue=pressure;
        pressureLabel.stringValue=[NSString stringWithFormat:@"%u / 4095",pressure];
    }
}
- (void)refreshPermissionLabel {
    if (!window.isVisible) return;
    permissionLabel.stringValue=[NSString stringWithFormat:@"Курсор: %@  ·  Ввод: %@",permissionPost?@"разрешён":@"нет доступа",permissionListen?@"разрешён":@"проверьте доступ"];
}
- (void)watchdog:(NSTimer *)sender {
    (void)sender;
    if (CFAbsoluteTimeGetCurrent()-lastPacket>0.6) {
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
}
- (void)updateUI:(NSTimer *)sender {
    (void)sender; [self refreshStatus];
    CFAbsoluteTime now=CFAbsoluteTimeGetCurrent();
    double elapsed=now-diagnosticTime;
    if (elapsed>=1.0) {
        diagnosticLabel.stringValue=[NSString stringWithFormat:@"HID: %.0f пак./с · %.0f точек/с",
            (packetCount-diagnosticPackets)/elapsed,(sampleCount-diagnosticSamples)/elapsed];
        diagnosticTime=now; diagnosticPackets=packetCount; diagnosticSamples=sampleCount;
    }
}
- (void)resolveTarget {
    [self releasePen]; targetDisplay=CGMainDisplayID();
    for (NSScreen *s in NSScreen.screens) {
        CGDirectDisplayID d=screenID(s);
        if ([selected isEqualToString:screenKey(d)]) { targetDisplay=d; break; }
    }
    targetBounds=CGDisplayBounds(targetDisplay);
    mapping=pen_mapping(targetBounds.size.width,targetBounds.size.height,aspect,rotate);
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
    [d registerDefaults:@{@"Screen":MainScreenKey,@"Enabled":@YES,@"Aspect":@NO,@"Rotate":@NO,@"Threshold":@1,@"NativePressure":@YES,@"Curve":@0,@"Smoothing":@0.55}];
    selected=[d stringForKey:@"Screen"] ?: MainScreenKey;
    enabled=[d boolForKey:@"Enabled"]; aspect=[d boolForKey:@"Aspect"]; rotate=[d boolForKey:@"Rotate"];
    nativePressure=[d boolForKey:@"NativePressure"]; curve=(unsigned)MAX(0,MIN(2,[d integerForKey:@"Curve"]));
    threshold=(unsigned)MAX(1,MIN(1024,[d integerForKey:@"Threshold"]));
    smoothing=clamp01([d doubleForKey:@"Smoothing"]);
}
- (void)savePrefs {
    NSUserDefaults *d=NSUserDefaults.standardUserDefaults;
    [d setObject:selected forKey:@"Screen"]; [d setBool:enabled forKey:@"Enabled"];
    [d setBool:aspect forKey:@"Aspect"]; [d setBool:rotate forKey:@"Rotate"]; [d setInteger:threshold forKey:@"Threshold"];
    [d setBool:nativePressure forKey:@"NativePressure"]; [d setInteger:curve forKey:@"Curve"]; [d setDouble:smoothing forKey:@"Smoothing"];
}
- (void)syncControls {
    enableBox.state=enabled?NSControlStateValueOn:NSControlStateValueOff;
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
- (void)changeMapping:(id)sender { (void)sender; [self releasePen]; aspect=aspectBox.state==NSControlStateValueOn; rotate=rotateBox.state==NSControlStateValueOn; mapping=pen_mapping(targetBounds.size.width,targetBounds.size.height,aspect,rotate); [self savePrefs]; }
- (void)changeTip:(id)sender { (void)sender; threshold=(unsigned)tipSlider.integerValue; tipValue.stringValue=[NSString stringWithFormat:@"%u",threshold]; [self savePrefs]; }
- (void)changeSmoothing:(id)sender { (void)sender; smoothing=clamp01(smoothSlider.doubleValue/100); smoothValue.stringValue=[NSString stringWithFormat:@"%.0f%%",smoothing*100]; [self savePrefs]; }
- (void)changePressure:(id)sender { (void)sender; [self releasePen]; nativePressure=nativeBox.state==NSControlStateValueOn; curve=(unsigned)MAX(0,curveMenu.indexOfSelectedItem); [self savePrefs]; [self syncControls]; }
- (void)reset:(id)sender { (void)sender; [self releasePen]; selected=MainScreenKey; enabled=YES; aspect=NO; rotate=NO; threshold=1; nativePressure=YES; curve=0; smoothing=.55; [self savePrefs]; [self syncControls]; [self refreshScreens]; }
- (void)requestPermissions:(id)sender {
    (void)sender;
    if (!CGPreflightPostEventAccess()) CGRequestPostEventAccess();
    if (!CGPreflightListenEventAccess()) CGRequestListenEventAccess();
    [self poll:nil]; [self refreshPermissionLabel];
    NSAlert *alert=[[NSAlert alloc] init]; alert.messageText=@"Разрешения MiniPen";
    alert.informativeText=@"System Settings → Privacy & Security. Разрешите MiniPen управление курсором (Device Control and Data Access / Accessibility) и, если нужно, Input Monitoring. После изменений полностью закройте MiniPen и откройте его снова.";
    [alert addButtonWithTitle:@"OK"]; [alert beginSheetModalForWindow:window completionHandler:nil];
}
- (void)reconnect:(id)sender { (void)sender; [self poll:nil]; [self startHID]; }
- (NSTextField *)label:(NSString *)s frame:(NSRect)f parent:(NSView *)v {
    NSTextField *t=[NSTextField labelWithString:s]; t.frame=f; [v addSubview:t]; return t;
}
- (NSButton *)button:(NSString *)s frame:(NSRect)f action:(SEL)a parent:(NSView *)v {
    NSButton *b=[NSButton buttonWithTitle:s target:self action:a]; b.frame=f; [v addSubview:b]; return b;
}
- (NSButton *)check:(NSString *)s frame:(NSRect)f action:(SEL)a parent:(NSView *)v {
    NSButton *b=[NSButton checkboxWithTitle:s target:self action:a]; b.frame=f; [v addSubview:b]; return b;
}
- (void)makeWindow {
    window=[[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,500,571) styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable backing:NSBackingStoreBuffered defer:NO];
    window.title=@"MiniPen — Wacom Intuos S"; window.releasedWhenClosed=NO; window.delegate=self;
    NSView *v=window.contentView;
    NSTextField *heading=[self label:@"Wacom Intuos S" frame:NSMakeRect(22,524,456,30) parent:v]; heading.font=[NSFont systemFontOfSize:22 weight:NSFontWeightSemibold];
    statusLabel=[self label:@"Ожидание планшета" frame:NSMakeRect(23,497,452,21) parent:v];
    enableBox=[self check:@"Включить управление пером" frame:NSMakeRect(20,464,460,24) action:@selector(changeEnabled:) parent:v];
    [self label:@"Монитор" frame:NSMakeRect(23,433,100,20) parent:v];
    screens=[[NSPopUpButton alloc] initWithFrame:NSMakeRect(125,425,353,32) pullsDown:NO]; screens.target=self; screens.action=@selector(changeScreen:); [v addSubview:screens];
    aspectBox=[self check:@"Сохранять пропорции (обрезать область планшета)" frame:NSMakeRect(20,395,460,24) action:@selector(changeMapping:) parent:v];
    rotateBox=[self check:@"Повернуть планшет на 180°" frame:NSMakeRect(20,365,460,24) action:@selector(changeMapping:) parent:v];
    [self label:@"Порог нажатия" frame:NSMakeRect(23,328,155,20) parent:v];
    tipSlider=[[NSSlider alloc] initWithFrame:NSMakeRect(175,324,250,27)]; tipSlider.minValue=1; tipSlider.maxValue=1024; tipSlider.continuous=YES; tipSlider.target=self; tipSlider.action=@selector(changeTip:); [v addSubview:tipSlider];
    tipValue=[self label:@"1" frame:NSMakeRect(430,328,47,20) parent:v]; tipValue.alignment=NSTextAlignmentRight;
    NSTextField *hint=[self label:@"Меньше — легче нажать. Больше — сильнее." frame:NSMakeRect(23,301,450,20) parent:v]; hint.font=[NSFont systemFontOfSize:11]; hint.textColor=NSColor.secondaryLabelColor;
    [self label:@"Сила нажатия" frame:NSMakeRect(23,268,135,20) parent:v];
    pressureBar=[[NSProgressIndicator alloc] initWithFrame:NSMakeRect(156,268,239,18)]; pressureBar.style=NSProgressIndicatorStyleBar; pressureBar.indeterminate=NO; pressureBar.minValue=0; pressureBar.maxValue=4095; [v addSubview:pressureBar];
    pressureLabel=[self label:@"0 / 4095" frame:NSMakeRect(400,268,77,20) parent:v]; pressureLabel.alignment=NSTextAlignmentRight; pressureLabel.font=[NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    nativeBox=[self check:@"Передавать силу нажатия в приложения" frame:NSMakeRect(20,227,460,24) action:@selector(changePressure:) parent:v];
    [self label:@"Кривая давления" frame:NSMakeRect(23,195,155,20) parent:v];
    curveMenu=[[NSPopUpButton alloc] initWithFrame:NSMakeRect(175,187,302,32) pullsDown:NO];
    [curveMenu addItemsWithTitles:@[@"Линейная",@"Мягкая",@"Жёсткая"]]; curveMenu.target=self; curveMenu.action=@selector(changePressure:); [v addSubview:curveMenu];
    [self label:@"Сглаживание" frame:NSMakeRect(23,151,155,20) parent:v];
    smoothSlider=[[NSSlider alloc] initWithFrame:NSMakeRect(175,147,250,27)]; smoothSlider.minValue=0; smoothSlider.maxValue=100; smoothSlider.continuous=YES; smoothSlider.target=self; smoothSlider.action=@selector(changeSmoothing:); [v addSubview:smoothSlider];
    smoothValue=[self label:@"55%" frame:NSMakeRect(430,151,47,20) parent:v]; smoothValue.alignment=NSTextAlignmentRight;
    NSTextField *smoothHint=[self label:@"0% — без обработки; больше — плавнее (со следующего штриха)." frame:NSMakeRect(23,122,454,20) parent:v]; smoothHint.font=[NSFont systemFontOfSize:11]; smoothHint.textColor=NSColor.secondaryLabelColor;
    permissionLabel=[self label:@"" frame:NSMakeRect(23,85,454,20) parent:v]; permissionLabel.font=[NSFont systemFontOfSize:12]; permissionLabel.textColor=NSColor.secondaryLabelColor;
    [self button:@"Разрешения…" frame:NSMakeRect(18,43,145,32) action:@selector(requestPermissions:) parent:v];
    [self button:@"Переподключить" frame:NSMakeRect(166,43,153,32) action:@selector(reconnect:) parent:v];
    [self button:@"Сбросить" frame:NSMakeRect(330,43,151,32) action:@selector(reset:) parent:v];
    NSTextField *foot=[self label:@"MiniPen 0.4 · Bluetooth" frame:NSMakeRect(23,13,185,17) parent:v]; foot.font=[NSFont systemFontOfSize:11]; foot.textColor=NSColor.secondaryLabelColor;
    diagnosticLabel=[self label:@"HID: —" frame:NSMakeRect(210,13,267,17) parent:v]; diagnosticLabel.font=[NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular]; diagnosticLabel.textColor=NSColor.secondaryLabelColor; diagnosticLabel.alignment=NSTextAlignmentRight;
    [window center];
}
- (void)showSettings:(id)sender {
    (void)sender; [NSApp activateIgnoringOtherApps:YES]; [window makeKeyAndOrderFront:nil];
    [self poll:nil]; [self refreshPermissionLabel]; [self refreshStatus];
    if (!uiTimer) {
        diagnosticTime=CFAbsoluteTimeGetCurrent(); diagnosticPackets=packetCount; diagnosticSamples=sampleCount;
        diagnosticLabel.stringValue=@"HID: —";
        uiTimer=[NSTimer timerWithTimeInterval:.25 target:self selector:@selector(updateUI:) userInfo:nil repeats:YES];
        uiTimer.tolerance=.05;
        [NSRunLoop.mainRunLoop addTimer:uiTimer forMode:NSRunLoopCommonModes];
    }
}
- (void)windowWillClose:(NSNotification *)n {
    (void)n; [uiTimer invalidate]; uiTimer=nil;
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
