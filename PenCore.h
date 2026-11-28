#ifndef MINIPEN_CORE_H
#define MINIPEN_CORE_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <math.h>

typedef struct { unsigned x,y,pressure; bool near, down; } Pen;
/* Same first-sample Bluetooth decoder as the tested MiniPen 0.1. */
static inline bool decode_pen(unsigned id, const uint8_t *b, size_t n, Pen *p) {
    if (id != 0x81 || !b || !p) return false;
    if (n >= 8 && b[0] == 0x81 && n != 360) { b++; n--; }
    if (n < 7) return false;
    p->near = (b[0] & 0x20) != 0;
    p->x = b[1] | ((unsigned)b[2]<<8);
    p->y = b[3] | ((unsigned)b[4]<<8);
    p->pressure = b[5] | ((unsigned)b[6]<<8);
    if (p->near && (p->x > 15200 || p->y > 9500 || p->pressure > 4095)) return false;
    p->down = p->near && p->pressure > 0;
    return true;
}
static inline double clamp01(double x) { return fmin(1.0, fmax(0.0, x)); }
/* 0 = linear, 1 = soft (lighter hand), 2 = firm. */
static inline double shaped_pressure(unsigned raw, unsigned curve) {
    double n=clamp01(raw/4095.0);
    if (curve==1) return sqrt(n);
    if (curve==2) return n*n;
    return n;
}
typedef struct { double x,y; } PenPoint;
/* Compute mapping only when the screen or settings change. */
typedef struct { double sx,sy,ox,oy; } PenMapping;
static inline PenMapping pen_mapping(double w, double h, bool aspect, bool rotate) {
    const double aw=15200.0, ah=9500.0;
    double cw=aw, ch=ah;
    if (aspect && w>0 && h>0) {
        double ratio=w/h;
        if (aw/ah>ratio) cw=ah*ratio; else ch=aw/ratio;
    }
    double dx=1.0/cw, dy=1.0/ch;
    return (PenMapping){rotate?-dx:dx,rotate?-dy:dy,
        (rotate?aw:0.0)*dx-(aw-cw)*.5*dx,
        (rotate?ah:0.0)*dy-(ah-ch)*.5*dy};
}
static inline PenPoint pen_map(PenMapping m, double x, double y) {
    return (PenPoint){clamp01(x*m.sx+m.ox),clamp01(y*m.sy+m.oy)};
}
static inline PenPoint map_pen(double x, double y, double w, double h, bool aspect, bool rotate) {
    return pen_map(pen_mapping(w,h,aspect,rotate),x,y);
}
static inline bool tip_down(Pen p, unsigned threshold, bool held) {
    if (!p.near || p.pressure==0) return false;
    unsigned cutoff=held ? (threshold*3)/4 : threshold;
    return p.pressure >= (cutoff ? cutoff : 1);
}

/* Streaming quadratic corner rounding. The endpoint trails the newest
 * sample by at most half a sample interval; flush it on pen-up.
 * Interpolate pressure with the same weights as position. */
typedef struct { double x,y,pressure; } PenSample;
typedef struct { PenSample raw, output; double strength; } PenSmoother;
typedef struct { PenSample start, control, end; } PenSegment;
static inline PenSample pen_lerp(PenSample a, PenSample b, double t) {
    return (PenSample){a.x+(b.x-a.x)*t,a.y+(b.y-a.y)*t,
                       a.pressure+(b.pressure-a.pressure)*t};
}
static inline void pen_smooth_begin(PenSmoother *s, PenSample p, double strength) {
    *s=(PenSmoother){p,p,clamp01(strength)};
}
static inline PenSegment pen_smooth_next(PenSmoother *s, PenSample p) {
    PenSegment seg={s->output,s->raw,pen_lerp(p,s->raw,s->strength*.5)};
    s->raw=p; s->output=seg.end;
    return seg;
}
static inline PenSegment pen_smooth_finish(PenSmoother *s) {
    PenSegment seg={s->output,pen_lerp(s->output,s->raw,.5),s->raw};
    s->output=s->raw;
    return seg;
}
static inline PenSample pen_segment_at(PenSegment seg, double t) {
    return pen_lerp(pen_lerp(seg.start,seg.control,t),
                    pen_lerp(seg.control,seg.end,t),t);
}
static inline bool pen_same(PenSample a, PenSample b) {
    return a.x==b.x && a.y==b.y && a.pressure==b.pressure;
}
/* For a quadratic curve the maximum deviation from a chord is
 * |start - 2*control + end| / (4*n*n) per coordinate.
 * Bound error to 0.5 screen point per axis and 16 raw pressure units,
 * unless the hard cap of eight events is reached. */
static inline unsigned pen_segment_steps(PenPoint a, PenPoint b, PenPoint c,
                                         PenSegment seg, bool native_pressure) {
    double error=fmax(fabs((a.x-b.x)+(c.x-b.x)),
                      fabs((a.y-b.y)+(c.y-b.y)))*.5;
    if (native_pressure)
        error=fmax(error,fabs((seg.start.pressure-seg.control.pressure)+
                              (seg.end.pressure-seg.control.pressure))/64.0);
    if (error<=1.0) return 1;
    if (error>=64.0) return 8;
    return (unsigned)ceil(sqrt(error));
}
#endif
