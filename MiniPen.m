#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>
#import <IOKit/hid/IOHIDManager.h>
#import <ColorSync/ColorSync.h>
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
    unsigned threshold, pressure, curve, rawX, rawY;
    CGPoint lastPoint;
    CFAbsoluteTime lastPacket;
    NSString *selected;
    CGDirectDisplayID targetDisplay;
    CGRect targetBounds;
    NSString *hidError;
    NSWindow *window;
    NSPopUpButton *screens, *curveMenu;
    NSButton *enableBox, *aspectBox, *rotateBox, *nativeBox;
    NSSlider *tipSlider;
    NSTextField *tipValue, *statusLabel, *permissionLabel, *pressureLabel;
    NSProgressIndicator *pressureBar;
    NSStatusItem *statusItem;
    NSMenuItem *pauseItem;
    NSTimer *timer;
}
- (void)receive:(uint32_t)rid bytes:(uint8_t *)bytes length:(CFIndex)len;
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
- (void)send:(CGEventType)type point:(CGPoint)point {
    CGEventRef e=CGEventCreateMouseEvent(eventSource,type,point,kCGMouseButtonLeft);
    if (!e) return;
    if (nativePressure) {
        BOOL contact=(type==kCGEventLeftMouseDown || type==kCGEventLeftMouseDragged);
        double value=contact?shaped_pressure(pressure,curve):0;
        CGEventSetIntegerValueField(e,kCGMouseEventSubtype,kCGEventMouseSubtypeTabletPoint);
        CGEventSetIntegerValueField(e,kCGTabletEventDeviceID,PenDeviceID);
        CGEventSetIntegerValueField(e,kCGTabletEventPointX,rawX);
        CGEventSetIntegerValueField(e,kCGTabletEventPointY,rawY);
        CGEventSetIntegerValueField(e,kCGTabletEventPointButtons,contact?1:0);
        CGEventSetDoubleValueField(e,kCGTabletEventPointPressure,value);
        CGEventSetDoubleValueField(e,kCGMouseEventPressure,value);
    }
    CGEventPost(kCGHIDEventTap,e); CFRelease(e);
}
- (void)releasePen {
    if (pressed) { [self send:kCGEventLeftMouseUp point:lastPoint]; pressed=NO; }
    [self proximity:NO point:lastPoint];
}
- (void)deviceAttached { attached=YES; hidError=nil; [self refreshStatus]; }
- (void)deviceRemoved { attached=NO; pressure=0; lastPacket=0; [self releasePen]; [self refreshStatus]; }
- (void)receive:(uint32_t)rid bytes:(uint8_t *)bytes length:(CFIndex)len {
    Pen p;
    if (!decode_pen(rid,bytes,(size_t)len,&p)) return;
    attached=YES;
    lastPacket=CFAbsoluteTimeGetCurrent();
    pressure=p.near?p.pressure:0;
    if (!enabled || !permissionPost || !p.near || CGRectIsEmpty(targetBounds)) { [self releasePen]; return; }
    PenPoint pos=map_pen(p.x,p.y,targetBounds.size.width,targetBounds.size.height,aspect,rotate);
    CGPoint pt=CGPointMake(targetBounds.origin.x+(targetBounds.size.width-1)*pos.x,
                           targetBounds.origin.y+(targetBounds.size.height-1)*pos.y);
    rawX=p.x; rawY=p.y;
    [self proximity:YES point:pt];
    BOOL down=tip_down(p,threshold,pressed);
    if (down && !pressed) { [self send:kCGEventMouseMoved point:pt]; [self send:kCGEventLeftMouseDown point:pt]; }
    else if (!down && pressed) [self send:kCGEventLeftMouseUp point:pt];
    else [self send:down?kCGEventLeftMouseDragged:kCGEventMouseMoved point:pt];
    lastPoint=pt; pressed=down;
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
    statusLabel.stringValue=state; statusLabel.textColor=color;
    permissionLabel.stringValue=[NSString stringWithFormat:@"Курсор: %@  ·  Ввод: %@",permissionPost?@"разрешён":@"нет доступа",permissionListen?@"разрешён":@"проверьте доступ"];
    pauseItem.title=enabled?@"Приостановить перо":@"Включить перо";
    statusItem.button.toolTip=[NSString stringWithFormat:@"MiniPen — %@",state];
    pressureBar.doubleValue=pressure;
    pressureLabel.stringValue=[NSString stringWithFormat:@"%u / 4095",pressure];
}
- (void)poll:(NSTimer *)sender {
    (void)sender;
    if (CFAbsoluteTimeGetCurrent()-lastPacket>0.6) { [self releasePen]; pressure=0; }
    BOOL oldListen=permissionListen, oldPost=permissionPost;
    permissionPost=CGPreflightPostEventAccess(); permissionListen=CGPreflightListenEventAccess();
    if (oldPost && !permissionPost) [self releasePen];
    if (!oldListen && permissionListen && !attached) [self startHID];
    [self refreshStatus];
}
- (void)resolveTarget {
    [self releasePen]; targetDisplay=CGMainDisplayID();
    for (NSScreen *s in NSScreen.screens) {
        CGDirectDisplayID d=screenID(s);
        if ([selected isEqualToString:screenKey(d)]) { targetDisplay=d; break; }
    }
    targetBounds=CGDisplayBounds(targetDisplay);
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
    [d registerDefaults:@{@"Screen":MainScreenKey,@"Enabled":@YES,@"Aspect":@NO,@"Rotate":@NO,@"Threshold":@1,@"NativePressure":@YES,@"Curve":@0}];
    selected=[d stringForKey:@"Screen"] ?: MainScreenKey;
    enabled=[d boolForKey:@"Enabled"]; aspect=[d boolForKey:@"Aspect"]; rotate=[d boolForKey:@"Rotate"];
    nativePressure=[d boolForKey:@"NativePressure"]; curve=(unsigned)MAX(0,MIN(2,[d integerForKey:@"Curve"]));
    threshold=(unsigned)MAX(1,MIN(1024,[d integerForKey:@"Threshold"]));
}
- (void)savePrefs {
    NSUserDefaults *d=NSUserDefaults.standardUserDefaults;
    [d setObject:selected forKey:@"Screen"]; [d setBool:enabled forKey:@"Enabled"];
    [d setBool:aspect forKey:@"Aspect"]; [d setBool:rotate forKey:@"Rotate"]; [d setInteger:threshold forKey:@"Threshold"];
    [d setBool:nativePressure forKey:@"NativePressure"]; [d setInteger:curve forKey:@"Curve"];
}
- (void)syncControls {
    enableBox.state=enabled?NSControlStateValueOn:NSControlStateValueOff;
    aspectBox.state=aspect?NSControlStateValueOn:NSControlStateValueOff;
    rotateBox.state=rotate?NSControlStateValueOn:NSControlStateValueOff;
    nativeBox.state=nativePressure?NSControlStateValueOn:NSControlStateValueOff;
    [curveMenu selectItemAtIndex:curve]; curveMenu.enabled=nativePressure;
    tipSlider.integerValue=threshold; tipValue.stringValue=[NSString stringWithFormat:@"%u",threshold];
    [self refreshStatus];
}
- (void)changeScreen:(id)sender { (void)sender; selected=screens.selectedItem.representedObject ?: MainScreenKey; [self resolveTarget]; [self savePrefs]; }
- (void)changeEnabled:(id)sender { (void)sender; enabled=enableBox.state==NSControlStateValueOn; [self releasePen]; [self savePrefs]; [self refreshStatus]; }
- (void)toggleEnabled:(id)sender { (void)sender; enabled=!enabled; [self releasePen]; [self savePrefs]; [self syncControls]; }
- (void)changeMapping:(id)sender { (void)sender; [self releasePen]; aspect=aspectBox.state==NSControlStateValueOn; rotate=rotateBox.state==NSControlStateValueOn; [self savePrefs]; }
- (void)changeTip:(id)sender { (void)sender; threshold=(unsigned)tipSlider.integerValue; tipValue.stringValue=[NSString stringWithFormat:@"%u",threshold]; [self savePrefs]; }
- (void)changePressure:(id)sender { (void)sender; [self releasePen]; nativePressure=nativeBox.state==NSControlStateValueOn; curve=(unsigned)MAX(0,curveMenu.indexOfSelectedItem); [self savePrefs]; [self syncControls]; }
- (void)reset:(id)sender { (void)sender; [self releasePen]; selected=MainScreenKey; enabled=YES; aspect=NO; rotate=NO; threshold=1; nativePressure=YES; curve=0; [self savePrefs]; [self syncControls]; [self refreshScreens]; }
- (void)requestPermissions:(id)sender {
    (void)sender;
    if (!CGPreflightPostEventAccess()) CGRequestPostEventAccess();
    if (!CGPreflightListenEventAccess()) CGRequestListenEventAccess();
    [self poll:nil];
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
    window=[[NSWindow alloc] initWithContentRect:NSMakeRect(0,0,500,501) styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable backing:NSBackingStoreBuffered defer:NO];
    window.title=@"MiniPen — Wacom Intuos S"; window.releasedWhenClosed=NO; window.delegate=self;
    NSView *v=window.contentView;
    NSTextField *heading=[self label:@"Wacom Intuos S" frame:NSMakeRect(22,454,456,30) parent:v]; heading.font=[NSFont systemFontOfSize:22 weight:NSFontWeightSemibold];
    statusLabel=[self label:@"Ожидание планшета" frame:NSMakeRect(23,427,452,21) parent:v];
    enableBox=[self check:@"Включить управление пером" frame:NSMakeRect(20,394,460,24) action:@selector(changeEnabled:) parent:v];
    [self label:@"Монитор" frame:NSMakeRect(23,363,100,20) parent:v];
    screens=[[NSPopUpButton alloc] initWithFrame:NSMakeRect(125,355,353,32) pullsDown:NO]; screens.target=self; screens.action=@selector(changeScreen:); [v addSubview:screens];
    aspectBox=[self check:@"Сохранять пропорции (обрезать область планшета)" frame:NSMakeRect(20,325,460,24) action:@selector(changeMapping:) parent:v];
    rotateBox=[self check:@"Повернуть планшет на 180°" frame:NSMakeRect(20,295,460,24) action:@selector(changeMapping:) parent:v];
    [self label:@"Порог нажатия" frame:NSMakeRect(23,258,155,20) parent:v];
    tipSlider=[[NSSlider alloc] initWithFrame:NSMakeRect(175,254,250,27)]; tipSlider.minValue=1; tipSlider.maxValue=1024; tipSlider.continuous=YES; tipSlider.target=self; tipSlider.action=@selector(changeTip:); [v addSubview:tipSlider];
    tipValue=[self label:@"1" frame:NSMakeRect(430,258,47,20) parent:v]; tipValue.alignment=NSTextAlignmentRight;
    NSTextField *hint=[self label:@"Меньше — легче нажать. Больше — сильнее." frame:NSMakeRect(23,231,450,20) parent:v]; hint.font=[NSFont systemFontOfSize:11]; hint.textColor=NSColor.secondaryLabelColor;
    [self label:@"Сила нажатия" frame:NSMakeRect(23,198,135,20) parent:v];
    pressureBar=[[NSProgressIndicator alloc] initWithFrame:NSMakeRect(156,198,239,18)]; pressureBar.style=NSProgressIndicatorStyleBar; pressureBar.indeterminate=NO; pressureBar.minValue=0; pressureBar.maxValue=4095; [v addSubview:pressureBar];
    pressureLabel=[self label:@"0 / 4095" frame:NSMakeRect(400,198,77,20) parent:v]; pressureLabel.alignment=NSTextAlignmentRight; pressureLabel.font=[NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    nativeBox=[self check:@"Передавать силу нажатия в приложения" frame:NSMakeRect(20,157,460,24) action:@selector(changePressure:) parent:v];
    [self label:@"Кривая давления" frame:NSMakeRect(23,125,155,20) parent:v];
    curveMenu=[[NSPopUpButton alloc] initWithFrame:NSMakeRect(175,117,302,32) pullsDown:NO];
    [curveMenu addItemsWithTitles:@[@"Линейная",@"Мягкая",@"Жёсткая"]]; curveMenu.target=self; curveMenu.action=@selector(changePressure:); [v addSubview:curveMenu];
    permissionLabel=[self label:@"" frame:NSMakeRect(23,85,454,20) parent:v]; permissionLabel.font=[NSFont systemFontOfSize:12]; permissionLabel.textColor=NSColor.secondaryLabelColor;
    [self button:@"Разрешения…" frame:NSMakeRect(18,43,145,32) action:@selector(requestPermissions:) parent:v];
    [self button:@"Переподключить" frame:NSMakeRect(166,43,153,32) action:@selector(reconnect:) parent:v];
    [self button:@"Сбросить" frame:NSMakeRect(330,43,151,32) action:@selector(reset:) parent:v];
    NSTextField *foot=[self label:@"MiniPen 0.3 · Bluetooth · Закрытие окна не останавливает перо." frame:NSMakeRect(23,13,456,17) parent:v]; foot.font=[NSFont systemFontOfSize:11]; foot.textColor=NSColor.secondaryLabelColor;
    [window center];
}
- (void)showSettings:(id)sender { (void)sender; [NSApp activateIgnoringOtherApps:YES]; [window makeKeyAndOrderFront:nil]; }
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
    timer=[NSTimer timerWithTimeInterval:0.25 target:self selector:@selector(poll:) userInfo:nil repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
    [self showSettings:nil];
}
- (BOOL)applicationShouldHandleReopen:(NSApplication *)app hasVisibleWindows:(BOOL)flag { (void)app; (void)flag; [self showSettings:nil]; return YES; }
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender { (void)sender; return NO; }
- (void)applicationWillTerminate:(NSNotification *)n { (void)n; [timer invalidate]; [self stopHID]; if(eventSource) CFRelease(eventSource); [NSNotificationCenter.defaultCenter removeObserver:self]; }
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
