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
    puts("Core tests passed"); return 0;
}
