#include "PenCore.h"
#include <assert.h>
#include <stdio.h>
static bool close_to(double a,double b) { return fabs(a-b)<1e-8; }
static bool decode_pen(unsigned id,const uint8_t *b,size_t n,Pen *p) {
    Pen samples[PEN_REPORT_SAMPLES];
    if (!decode_pen_report(id,b,n,samples)) return false;
    *p=samples[0]; return true;
}
static PenPoint map_pen(double x,double y,double w,double h,bool aspect,bool rotate) {
    return pen_map(pen_mapping(w,h,aspect,rotate),x,y);
}
static bool tip_down(Pen p, unsigned threshold, bool held) {
    return p.near && p.pressure>0 && p.pressure >= (held?pen_tip_hold(threshold):threshold);
}
int main(void) {
    _Static_assert(sizeof(Pen)==8,"Compact HID sample");
    Pen p;
    const uint8_t sample[]={0x81,0xe1,0x8a,0x1c,0x25,0x0e,0x60,0x07,0x06};
    assert(decode_pen(0x81,sample,sizeof sample,&p));
    assert(p.x==7306 && p.y==3621 && p.pressure==1888 && p.near && tip_down(p,1,false));
    assert(decode_pen(0x81,sample+1,sizeof sample-1,&p) && p.x==7306);
    assert(!decode_pen(0x80,sample,sizeof sample,&p));
    assert(!decode_pen(0x81,sample,3,&p));
    // Four chronological samples in a real-layout Bluetooth report.
    uint8_t report[46]={0x81};
    for (unsigned i=0;i<4;i++) {
        uint8_t *f=report+1+i*8;
        f[0]=0xe1; f[1]=(uint8_t)(10+i); f[3]=(uint8_t)(20+i); f[5]=(uint8_t)(30+i);
    }
    Pen batch[4];
    assert(decode_pen_report(0x81,report,sizeof report,batch)==4);
    for (unsigned i=0;i<4;i++) assert(batch[i].x==10+i && batch[i].y==20+i && batch[i].pressure==30+i && tip_down(batch[i],1,false));
    assert(decode_pen_report(0x81,report+1,45,batch)==4);
    uint8_t padded[360]={0};
    for (unsigned i=0;i<45;i++) padded[i]=report[i+1];
    assert(decode_pen_report(0x81,padded,sizeof padded,batch)==4);
    // USB: 24-bit X/Y, 16-bit pressure, both IOKit report conventions.
    uint8_t usb[192]={0x10,0x27,0x60,0x3b,0,0x1c,0x25,0,0xff,0x0f};
    assert(decode_usb_pen_report(0x10,usb,sizeof usb,batch)==1);
    assert(batch[0].near && batch[0].x==15200 && batch[0].y==9500 &&
           batch[0].pressure==4095 && batch[0].buttons==3);
    assert(decode_usb_pen_report(0x10,usb+1,191,batch)==1 && batch[0].x==15200);
    assert(decode_usb_pen_report(0x10,usb,64,batch)==1 && batch[0].pressure==4095);
    assert(decode_usb_pen_report(0x10,usb+1,63,batch)==1 && batch[0].buttons==3);
    assert(decode_usb_pen_report(0x10,usb,10,batch)==1);
    assert(decode_usb_pen_report(0x10,usb+1,9,batch)==1);
    assert(!decode_usb_pen_report(0x11,usb,sizeof usb,batch));
    assert(!decode_usb_pen_report(0x81,usb,sizeof usb,batch));
    assert(!decode_usb_pen_report(0x10,usb,8,batch));
    assert(!decode_usb_pen_report(0x10,NULL,sizeof usb,batch));
    assert(!decode_usb_pen_report(0x10,usb,sizeof usb,NULL));
    usb[4]=1;
    assert(!decode_usb_pen_report(0x10,usb,sizeof usb,batch));
    usb[4]=0; usb[7]=1;
    assert(!decode_usb_pen_report(0x10,usb,sizeof usb,batch));
    usb[7]=0; usb[9]=0x10;
    assert(!decode_usb_pen_report(0x10,usb,sizeof usb,batch));
    usb[9]=0; usb[8]=0; usb[1]=0x20;
    assert(decode_usb_pen_report(0x10,usb,sizeof usb,batch)==1 &&
           batch[0].near && batch[0].pressure==0 && batch[0].buttons==0);
    usb[1]=0x10; usb[8]=0xff;
    assert(decode_usb_pen_report(0x10,usb+1,191,batch)==1 &&
           !batch[0].near && batch[0].pressure==0 && batch[0].buttons==0);
    assert(pen_usb_product(0x0376) && pen_usb_product(0x03c5) &&
           !pen_usb_product(0x0377) && !pen_usb_product(0x0378));
    assert(pen_switch_source(false,false,false) && pen_switch_source(false,true,false));
    assert(pen_switch_source(true,false,true) && !pen_switch_source(true,true,false));
    assert(!pen_switch_source(true,true,true) && !pen_switch_source(true,false,false));
    // Battery is independent of valid pen frames, with or without a report ID.
    PenBattery battery;
    uint8_t power[46]={0x81}; power[45]=78;
    assert(decode_pen_battery(0x81,power,sizeof power,&battery) && battery.percent==78 && !battery.charging);
    assert(decode_pen_battery(0x81,power+1,45,&battery) && battery.percent==78 && !battery.charging);
    power[45]=0x80|65;
    assert(decode_pen_battery(0x81,power,46,&battery) && battery.percent==65 && battery.charging);
    uint8_t paddedPower[361]={0x81}; paddedPower[45]=power[45];
    assert(decode_pen_battery(0x81,paddedPower,361,&battery) && battery.percent==65 && battery.charging);
    assert(decode_pen_battery(0x81,paddedPower+1,360,&battery) && battery.percent==65 && battery.charging);
    uint8_t extra[64]={0x81}; extra[45]=42; extra[63]=99;
    assert(decode_pen_battery(0x81,extra,64,&battery) && battery.percent==42 && !battery.charging);
    extra[1]=0xe1;
    assert(decode_pen_battery(0x81,extra+1,63,&battery) && battery.percent==42);
    assert(decode_pen_battery(0x81,extra,47,&battery) && battery.percent==42);
    extra[45]=0xff;
    assert(!decode_pen_battery(0x81,extra,64,&battery));
    power[0]=0x80; power[45]=0;
    assert(decode_pen_battery(0x80,power,46,&battery) && battery.percent==0 && !battery.charging);
    power[45]=0x80|100;
    assert(decode_pen_battery(0x80,power,46,&battery) && battery.percent==100 && battery.charging);
    assert(!decode_pen_battery(0x81,power,46,&battery)); // mismatched ID
    assert(!decode_pen_battery(0x82,power,46,&battery));
    assert(!decode_pen_battery(0x80,power,44,&battery));
    assert(!decode_pen_battery(0x80,power,0,&battery));
    assert(!decode_pen_battery(0x80,NULL,46,&battery));
    assert(!decode_pen_battery(0x80,power,46,NULL));
    power[45]=101;
    assert(!decode_pen_battery(0x80,power,46,&battery) && battery.percent==100 && battery.charging);
    power[45]=0xff;
    assert(!decode_pen_battery(0x80,power,46,&battery));
    report[9]=0; // invalid middle frame: skip it, not the rest
    assert(decode_pen_report(0x81,report,46,batch)==3 && batch[1].x==12);
    report[25]=0x80; // valid proximity-out frame at end
    assert(decode_pen_report(0x81,report,46,batch)==3 && !batch[2].near && !tip_down(batch[2],1,false));
    report[9]=0xe1; report[10]=0xff; report[11]=0xff; // invalid X
    assert(decode_pen_report(0x81,report,46,batch)==3);
    assert(decode_pen_report(0x81,report,9,batch)==1);
    assert(decode_pen_report(0x81,report,3,batch)==0);
    assert(decode_pen_report(0x80,report,46,batch)==0);
    assert(tip_down(p,1,false)); assert(tip_down(p,1024,false));
    p.pressure=100; assert(!tip_down(p,120,false)); assert(tip_down(p,120,true));
    p.pressure=0; assert(!tip_down(p,1,true));
    assert(pen_tip_from_slider(0)==1 && pen_tip_from_slider(1)==PEN_TIP_MAX);
    assert(pen_tip_from_slider(-1)==1 && pen_tip_from_slider(2)==PEN_TIP_MAX);
    assert(pen_tip_from_slider(.25)==17 && pen_tip_from_slider(.5)==129);
    for (unsigned v=1;v<=PEN_TIP_MAX;v++) {
        assert(pen_tip_from_slider(pen_tip_to_slider(v))==v);
        unsigned hold=pen_tip_hold(v);
        assert(hold>=1 && hold<=v);
        p.near=true; p.pressure=v-1; assert(!tip_down(p,v,false));
        p.pressure=v; assert(tip_down(p,v,false));
        p.pressure=hold; assert(tip_down(p,v,true));
        p.pressure=hold-1; assert(!tip_down(p,v,true));
        p.near=false; p.pressure=4095; assert(!tip_down(p,v,true));
    }
    // Cached hold threshold and direct pressure comparison match the original gate.
    p.near=true;
    for (unsigned v=1;v<=PEN_TIP_MAX;v++) {
        unsigned hold=pen_tip_hold(v);
        for (unsigned raw=0;raw<=PEN_PRESSURE_MAX;raw++) {
            p.pressure=raw;
            assert((raw>=v)==tip_down(p,v,false));
            assert((raw>=hold)==tip_down(p,v,true));
        }
    }
    p.pressure=60;
    assert(!tip_down(p,100,false) && tip_down(p,100,true));
    p.pressure=59; assert(!tip_down(p,100,true));
    PenPoint q=map_pen(0,0,1920,1080,false,false); assert(q.x==0 && q.y==0);
    q=map_pen(15200,9500,1920,1080,false,false); assert(q.x==1 && q.y==1);
    q=map_pen(0,0,1920,1080,false,true); assert(q.x==1 && q.y==1);
    q=map_pen(7600,4750,1920,1080,true,false); assert(close_to(q.x,.5)&&close_to(q.y,.5));
    q=map_pen(0,4750,1080,1920,true,false); assert(q.x==0 && close_to(q.y,.5));
    q=map_pen(15200,4750,1080,1920,true,false); assert(q.x==1 && close_to(q.y,.5));
    q=map_pen(7600,0,1920,1080,true,false); assert(close_to(q.x,.5) && q.y==0);
    q=map_pen(7600,9500,1920,1080,true,false); assert(close_to(q.x,.5) && q.y==1);
    assert(shaped_pressure(0,0)==0 && shaped_pressure(4095,0)==1);
    assert(shaped_pressure(2048,1)>shaped_pressure(2048,0));
    assert(shaped_pressure(2048,2)<shaped_pressure(2048,0));
    assert(shaped_pressure(4096,2)==1);
    double table[PEN_PRESSURE_MAX+1];
    const double neutral[3]={.25,.5,.75};
    for (unsigned mode=0;mode<3;mode++) {
        pen_pressure_table(table,mode,neutral);
        for (unsigned i=0;i<=PEN_PRESSURE_MAX;i++) assert(table[i]==shaped_pressure(i,mode));
    }
    pen_pressure_table(table,PEN_CURVE_CUSTOM,neutral);
    for (unsigned i=0;i<=PEN_PRESSURE_MAX;i++) assert(close_to(table[i],i/(double)PEN_PRESSURE_MAX));
    const double custom[][3]={{.35,.5,.65},{0,0,1},{1,1,1},{0,0,0},{.9,.2,.1},{-.5,.3,2}};
    for (unsigned k=0;k<sizeof custom/sizeof custom[0];k++) {
        pen_pressure_table(table,PEN_CURVE_CUSTOM,custom[k]);
        assert(table[0]==0 && table[PEN_PRESSURE_MAX]==1);
        for (unsigned i=1;i<=PEN_PRESSURE_MAX;i++) {
            assert(table[i]>=table[i-1]-1e-12 && table[i]>=0 && table[i]<=1);
        }
        assert(pen_pressure_lookup(table,9999)==1);
    }
    pen_pressure_table(table,PEN_CURVE_CUSTOM,custom[0]);
    assert(fabs(table[1024]-.35)<.001 && fabs(table[2048]-.5)<.001 && fabs(table[3071]-.65)<.001);
    PenSmoother s;
    PenSample a={0,0,100}, b={100,0,300}, c={100,100,500};
    pen_smooth_begin(&s,a,0);
    PenSegment seg=pen_smooth_next(&s,b);
    assert(seg.end.x==100 && seg.end.y==0 && seg.end.pressure==300);
    PenSample mid=pen_segment_at(seg,.5);
    assert(close_to(mid.x,50) && close_to(mid.pressure,200));
    pen_smooth_begin(&s,a,1);
    seg=pen_smooth_next(&s,b);
    assert(close_to(seg.end.x,14) && seg.end.y==0 && seg.end.pressure==200);
    seg=pen_smooth_next(&s,c);
    assert(close_to(seg.start.x,14) && close_to(seg.control.x,28));
    assert(close_to(seg.end.x,38.08) && close_to(seg.end.y,14));
    assert(close_to(seg.end.pressure,400));
    seg=pen_smooth_finish(&s);
    assert(seg.end.x==100 && seg.end.y==100 && seg.end.pressure==500);
    mid=pen_segment_at(seg,1); assert(mid.x==100 && mid.y==100);
    pen_smooth_begin(&s,c,.55);
    seg=pen_smooth_finish(&s); assert(pen_same(seg.start,seg.end));
    // An identical alternating-jitter input must produce increasingly
    // smaller lateral deviations as strength rises.
    const double strengths[]={0,.25,.55,.75,1};
    double previous=1e9;
    for (unsigned k=0;k<5;k++) {
        pen_smooth_begin(&s,(PenSample){0,0,100},strengths[k]);
        double total=0;
        for (unsigned i=1;i<=40;i++) {
            PenSample raw={i*20.0,(i%2)?10:-10,100+i};
            seg=pen_smooth_next(&s,raw);
            assert(seg.end.x>=seg.start.x && seg.end.x<=raw.x);
            if (i>10) total+=fabs(seg.end.y);
            if (!k) assert(pen_same(seg.end,raw));
            assert(close_to(s.filtered.pressure,raw.pressure));
        }
        assert(total<previous);
        previous=total;
        PenSample last=s.raw;
        seg=pen_smooth_finish(&s);
        assert(pen_same(seg.end,last));
        assert(pen_same(s.output,last));
        seg=pen_smooth_finish(&s); assert(pen_same(seg.start,seg.end));
    }
    PenMapping map=pen_mapping(1920,1080,true,true);
    q=pen_map(map,7600,4750); assert(close_to(q.x,.5)&&close_to(q.y,.5));
    q=pen_map(map,0,0); assert(close_to(q.x,1)&&close_to(q.y,1));
    q=pen_map(map,15200,9500); assert(close_to(q.x,0)&&close_to(q.y,0));
    assert(pen_same(a,a) && !pen_same(a,b));
    PenSegment line={a,{50,0,200},b};
    PenPoint pa={0,0},pb={50,0},pc={100,0};
    assert(pen_segment_steps(pa,pb,pc,line,true,0)==1);
    pb=(PenPoint){50,8};
    assert(pen_segment_steps(pa,pb,pc,line,true,0)==3);
    assert(pen_segment_steps(pa,pb,pc,line,true,.55)==4);
    assert(pen_segment_steps(pa,pb,pc,line,true,1)==6);
    // Higher strength must increase sampling on curved geometry, not straight lines.
    assert(pen_segment_steps(pa,(PenPoint){50,0},pc,line,true,1)==1);
    for (unsigned i=0;i<=100;i++) {
        double strength=i/100.0;
        unsigned n=pen_segment_steps(pa,pb,pc,line,false,strength);
        assert(n>=3 && n<=8);
    }
    pb=(PenPoint){50,1000};
    assert(pen_segment_steps(pa,pb,pc,line,true,0)==8);
    pb=(PenPoint){50,0}; line.control.pressure=500;
    assert(pen_segment_steps(pa,pb,pc,line,false,0)==1);
    assert(pen_segment_steps(pa,pb,pc,line,true,0)==4);
    assert(pen_segment_steps(pa,pb,pc,line,true,1)==4);
    PenQueue fifo={0}; PenMotion popped;
    assert(!pen_queue_pop(&fifo,&popped));
    for (unsigned i=0;i<PEN_QUEUE_CAPACITY;i++)
        assert(pen_queue_push(&fifo,(PenMotion){{i,0,100},{i*2.0,42}}));
    assert(!pen_queue_push(&fifo,(PenMotion){b,{100,100}}));
    assert(pen_queue_pop(&fifo,&popped) && popped.sample.x==0 && popped.point.y==42);
    assert(pen_queue_push(&fifo,(PenMotion){{6,0,100},{12,42}}));
    for (unsigned i=1;i<=PEN_QUEUE_CAPACITY;i++)
        assert(pen_queue_pop(&fifo,&popped) && popped.sample.x==i && popped.point.x==i*2.0);
    assert(!pen_queue_pop(&fifo,&popped));
    for (unsigned i=0;i<=800;i++) {
        double error=i/10.0;
        PenPoint zero={0,0}, control={0,error};
        unsigned expected=(unsigned)fmin(8,fmax(1,ceil(sqrt(error))));
        assert(pen_segment_steps(zero,control,zero,line,false,0)==expected);
    }
    // Visual easing is monotone, bounded and reaches the exact target.
    const double intervals[]={1.0/120,1.0/60,1.0/30,.25};
    for (unsigned i=0;i<4;i++) {
        double v=0;
        for (unsigned j=0;j<240;j++) {
            double next=pen_meter_step(v,4095,intervals[i]);
            assert(next>=v && next<=4095); v=next;
        }
        assert(v==4095);
        for (unsigned j=0;j<240;j++) {
            double next=pen_meter_step(v,0,intervals[i]);
            assert(next<=v && next>=0); v=next;
        }
        assert(v==0);
    }
    assert(clamp01(NAN)==0 && clamp01(-1)==0 && clamp01(2)==1 && clamp01(.5)==.5);
    uint8_t frame[8]={0xe0,10,0,20,0,0,0,0};
    assert(decode_pen_frame(frame,&p) && p.buttons==0 && !tip_down(p,1,false));
    frame[0]=0xe2; assert(decode_pen_frame(frame,&p) && p.buttons==1 && !tip_down(p,1,false));
    frame[0]=0xe4; assert(decode_pen_frame(frame,&p) && p.buttons==2);
    frame[0]=0xe7; frame[5]=20; assert(decode_pen_frame(frame,&p) && p.buttons==3 && tip_down(p,1,false));
    frame[0]=0x86; assert(decode_pen_frame(frame,&p) && p.buttons==0 && !p.near && p.pressure==0);
    frame[1]=frame[2]=frame[3]=frame[4]=frame[5]=frame[6]=0xff;
    assert(decode_pen_frame(frame,&p) && p.x==65535 && p.y==65535 && p.pressure==0 && !p.near);
    frame[0]=0xe0; assert(!decode_pen_frame(frame,&p));
    assert(pen_action_from_pref(0)==PenActionNone);
    assert(pen_action_from_pref(1)==PenActionRight);
    assert(pen_action_from_pref(2)==PenActionMiddle);
    assert(pen_action_from_pref(7)==PenActionLeft);
    for (long removed=3;removed<=6;removed++) assert(pen_action_from_pref(removed)==PenActionNone);
    assert(pen_action_from_pref(-1)==PenActionNone && pen_action_from_pref(99)==PenActionNone);
    assert(pen_mouse_action(1,PenActionRight,PenActionNone,PenActionNone)==PenActionRight);
    assert(pen_mouse_action(2,PenActionRight,PenActionLeft,PenActionNone)==PenActionLeft);
    assert(pen_mouse_action(2,PenActionRight,PenActionNone,PenActionNone)==PenActionNone);
    assert(pen_mouse_action(3,PenActionRight,PenActionMiddle,PenActionMiddle)==PenActionMiddle);
    assert(pen_mouse_action(3,PenActionLeft,PenActionMiddle,PenActionLeft)==PenActionLeft);
    assert(pen_mouse_action(0,PenActionRight,PenActionMiddle,PenActionRight)==PenActionNone);
    assert(pen_adaptive_steps(8,0,0)==8);
    assert(pen_adaptive_steps(8,2,.003)==2);
    assert(pen_adaptive_steps(8,4,.001)==1);
    assert(pen_adaptive_steps(8,0,.009)==1);
    assert(pen_drain_budget(6,.001)==6);
    assert(pen_drain_budget(2,.007)==2);
    assert(pen_drain_budget(3,.002)==2);
    assert(pen_drain_budget(1,.001)==1);
    puts("Core tests passed"); return 0;
}
