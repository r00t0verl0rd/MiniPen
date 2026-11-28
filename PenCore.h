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
static inline PenPoint map_pen(double x, double y, double w, double h, bool aspect, bool rotate) {
    double aw=15200.0, ah=9500.0;
    double px=rotate ? aw-x : x, py=rotate ? ah-y : y;
    double cw=aw, ch=ah;
    if (aspect && w>0 && h>0) {
        double ratio=w/h;
        if (aw/ah>ratio) cw=ah*ratio; else ch=aw/ratio;
    }
    return (PenPoint){clamp01((px-(aw-cw)/2)/cw),clamp01((py-(ah-ch)/2)/ch)};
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
#endif
