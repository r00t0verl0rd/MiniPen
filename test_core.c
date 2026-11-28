#include "PenCore.h"
#include <assert.h>
#include <stdio.h>
static bool close_to(double a,double b) { return fabs(a-b)<1e-8; }
int main(void) {
    Pen p;
    const uint8_t sample[]={0x81,0xe1,0x8a,0x1c,0x25,0x0e,0x60,0x07,0x06};
    assert(decode_pen(0x81,sample,sizeof sample,&p));
    assert(p.x==7306 && p.y==3621 && p.pressure==1888 && p.near && p.down);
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
    for (unsigned i=0;i<4;i++) assert(batch[i].x==10+i && batch[i].y==20+i && batch[i].pressure==30+i && batch[i].down);
    assert(decode_pen_report(0x81,report+1,45,batch)==4);
    uint8_t padded[360]={0};
    for (unsigned i=0;i<45;i++) padded[i]=report[i+1];
    assert(decode_pen_report(0x81,padded,sizeof padded,batch)==4);
    report[9]=0; // invalid middle frame: skip it, not the rest
    assert(decode_pen_report(0x81,report,46,batch)==3 && batch[1].x==12);
    report[25]=0x80; // valid proximity-out frame at end
    assert(decode_pen_report(0x81,report,46,batch)==3 && !batch[2].near && !batch[2].down);
    report[9]=0xe1; report[10]=0xff; report[11]=0xff; // invalid X
    assert(decode_pen_report(0x81,report,46,batch)==3);
    assert(decode_pen_report(0x81,report,9,batch)==1);
    assert(decode_pen_report(0x81,report,3,batch)==0);
    assert(decode_pen_report(0x80,report,46,batch)==0);
    assert(tip_down(p,1,false)); assert(tip_down(p,1024,false));
    p.pressure=100; assert(!tip_down(p,120,false)); assert(tip_down(p,120,true));
    p.pressure=0; assert(!tip_down(p,1,true));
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
    PenSmoother s;
    PenSample a={0,0,100}, b={100,0,300}, c={100,100,500};
    pen_smooth_begin(&s,a,0);
    PenSegment seg=pen_smooth_next(&s,b);
    assert(seg.end.x==100 && seg.end.y==0 && seg.end.pressure==300);
    pen_smooth_begin(&s,a,1);
    seg=pen_smooth_next(&s,b);
    assert(seg.start.x==0 && seg.end.x==50 && seg.end.pressure==200);
    seg=pen_smooth_next(&s,c);
    PenSample mid=pen_segment_at(seg,.5);
    assert(close_to(mid.x,87.5) && close_to(mid.y,12.5) && close_to(mid.pressure,300));
    assert(seg.start.x==50 && seg.end.x==100 && seg.end.y==50);
    seg=pen_smooth_finish(&s);
    assert(seg.end.x==100 && seg.end.y==100 && seg.end.pressure==500);
    mid=pen_segment_at(seg,1); assert(mid.x==100 && mid.y==100);
    pen_smooth_begin(&s,c,.55);
    seg=pen_smooth_finish(&s); assert(seg.start.x==seg.end.x && seg.start.y==seg.end.y);
    pen_smooth_begin(&s,a,.55);
    seg=pen_smooth_next(&s,b); assert(close_to(seg.end.x,72.5));
    PenMapping map=pen_mapping(1920,1080,true,true);
    q=pen_map(map,7600,4750); assert(close_to(q.x,.5)&&close_to(q.y,.5));
    q=pen_map(map,0,0); assert(close_to(q.x,1)&&close_to(q.y,1));
    q=pen_map(map,15200,9500); assert(close_to(q.x,0)&&close_to(q.y,0));
    assert(pen_same(a,a) && !pen_same(a,b));
    PenSegment line={a,{50,0,200},b};
    PenPoint pa={0,0},pb={50,0},pc={100,0};
    assert(pen_segment_steps(pa,pb,pc,line,true)==1);
    pb=(PenPoint){50,8};
    assert(pen_segment_steps(pa,pb,pc,line,true)==3);
    pb=(PenPoint){50,1000};
    assert(pen_segment_steps(pa,pb,pc,line,true)==8);
    pb=(PenPoint){50,0}; line.control.pressure=500;
    assert(pen_segment_steps(pa,pb,pc,line,false)==1);
    assert(pen_segment_steps(pa,pb,pc,line,true)==4);
    PenQueue fifo={0}; PenSample popped;
    assert(!pen_queue_pop(&fifo,&popped));
    for (unsigned i=0;i<PEN_QUEUE_CAPACITY;i++)
        assert(pen_queue_push(&fifo,(PenSample){i,0,100}));
    assert(!pen_queue_push(&fifo,b));
    assert(pen_queue_pop(&fifo,&popped) && popped.x==0);
    assert(pen_queue_push(&fifo,(PenSample){6,0,100}));
    for (unsigned i=1;i<=PEN_QUEUE_CAPACITY;i++)
        assert(pen_queue_pop(&fifo,&popped) && popped.x==i);
    assert(!pen_queue_pop(&fifo,&popped));
    uint8_t frame[8]={0xe0,10,0,20,0,0,0,0};
    assert(decode_pen_frame(frame,&p) && p.buttons==0 && !p.down);
    frame[0]=0xe2; assert(decode_pen_frame(frame,&p) && p.buttons==1 && !p.down);
    frame[0]=0xe4; assert(decode_pen_frame(frame,&p) && p.buttons==2);
    frame[0]=0xe7; frame[5]=20; assert(decode_pen_frame(frame,&p) && p.buttons==3 && p.down);
    frame[0]=0x86; assert(decode_pen_frame(frame,&p) && p.buttons==0 && !p.near);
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
    puts("Core tests passed"); return 0;
}
