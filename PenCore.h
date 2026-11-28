#ifndef MINIPEN_CORE_H
#define MINIPEN_CORE_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <math.h>

typedef struct { unsigned x,y,pressure; bool near, down; unsigned buttons; } Pen;
/* Keep persisted IDs for mouse actions; old keyboard IDs 3–6 are invalid. */
typedef enum { PenActionNone=0, PenActionRight=1, PenActionMiddle=2, PenActionLeft=7 } PenAction;
static inline PenAction pen_action_from_pref(long value) {
    switch (value) {
        case PenActionRight: return PenActionRight;
        case PenActionMiddle: return PenActionMiddle;
        case PenActionLeft: return PenActionLeft;
        default: return PenActionNone;
    }
}
/* One mouse drag at a time; keep an existing held action if both are pressed. */
static inline PenAction pen_mouse_action(unsigned bits,PenAction a,PenAction b,PenAction held) {
    bool first=(bits&1u) && a!=PenActionNone;
    bool second=(bits&2u) && b!=PenActionNone;
    if ((first && a==held) || (second && b==held)) return held;
    return first?a:second?b:PenActionNone;
}
/* Intuos BT (056a:0377): four 8-byte pen records, then metadata.
 * macOS may supply the report ID separately and pad the report buffer.
 * Layout reference: Linux drivers/hid/wacom_wac.c, Intuos gen3 BT.
 * Only valid records are processed; never interpret metadata as pen data. */
enum { PEN_REPORT_SAMPLES=4, PEN_FRAME_BYTES=8 };
static inline bool decode_pen_frame(const uint8_t *b, Pen *p) {
    if (!(b[0]&0x80)) return false;
    p->near=(b[0]&0x60)==0x60;
    p->x=b[1]|((unsigned)b[2]<<8);
    p->y=b[3]|((unsigned)b[4]<<8);
    p->pressure=b[5]|((unsigned)b[6]<<8);
    if (p->near && (p->x>15200 || p->y>9500 || p->pressure>4095)) return false;
    p->buttons=p->near?((b[0]>>1)&3u):0;
    if (!p->near) p->pressure=0;
    p->down=p->near && p->pressure>0;
    return true;
}
static inline size_t decode_pen_report(unsigned id, const uint8_t *b, size_t n,
                                       Pen out[PEN_REPORT_SAMPLES]) {
    if (id!=0x81 || !b || !out) return 0;
    /* 45-byte payload / 46-byte wire report; preserve the observed
     * 360-byte macOS payload convention. A 361-byte buffer includes ID. */
    if (n>=8 && b[0]==0x81 && n!=45 && n!=360) { ++b; --n; }
    size_t frames=n/PEN_FRAME_BYTES;
    if (frames>PEN_REPORT_SAMPLES) frames=PEN_REPORT_SAMPLES;
    if (!frames && n>=7) frames=1; // legacy short single-sample report
    size_t count=0;
    for (size_t i=0;i<frames;i++) {
        Pen p;
        if (decode_pen_frame(b+i*PEN_FRAME_BYTES,&p)) out[count++]=p;
    }
    return count;
}
/* Retain a single-sample helper for existing unit tests/callers. */
static inline bool decode_pen(unsigned id,const uint8_t *b,size_t n,Pen *p) {
    Pen samples[PEN_REPORT_SAMPLES];
    if (!p || !decode_pen_report(id,b,n,samples)) return false;
    *p=samples[0]; return true;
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

/* Strength controls both spatial low-pass filtering and corner rounding.
 * No look-ahead: the current hardware sample is processed immediately.
 * At 100%, alpha=.35 (roughly 1.86 samples of EMA lag on a straight ramp),
 * plus .5 sample of corner rounding. At 0%, position and pressure bypass
 * the filter. Pressure is never passed through the position low-pass.
 * On pen-up, the final curve ends at the last actual contact sample. */
typedef struct { double x,y,pressure; } PenSample;
typedef struct { PenSample raw, filtered, output; double strength, alpha, rounding; } PenSmoother;
typedef struct { PenSample start, control, end; } PenSegment;
static inline PenSample pen_lerp(PenSample a, PenSample b, double t) {
    return (PenSample){a.x+(b.x-a.x)*t,a.y+(b.y-a.y)*t,
                       a.pressure+(b.pressure-a.pressure)*t};
}
static inline void pen_smooth_begin(PenSmoother *s, PenSample p, double strength) {
    double k=clamp01(strength);
    *s=(PenSmoother){p,p,p,k,1.0-.65*k*k,.5*k};
}
static inline PenSegment pen_smooth_next(PenSmoother *s, PenSample p) {
    if (s->strength==0) {
        PenSegment seg={s->output,pen_lerp(s->output,p,.5),p};
        s->raw=s->filtered=s->output=p;
        return seg;
    }
    PenSample next=pen_lerp(s->filtered,p,s->alpha);
    next.pressure=p.pressure;
    PenSegment seg={s->output,s->filtered,pen_lerp(next,s->filtered,s->rounding)};
    s->raw=p; s->filtered=next; s->output=seg.end;
    return seg;
}
static inline PenSegment pen_smooth_finish(PenSmoother *s) {
    // At full rounding the previous segment's end tangent and this
    // segment's start tangent are aligned. Do not lose the real endpoint.
    PenSegment seg={s->output,s->filtered,s->raw};
    s->filtered=s->output=s->raw;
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
/* Fixed FIFO: no heap allocation, bounded pending motion. */
enum { PEN_QUEUE_CAPACITY=6 };
typedef struct { PenSample samples[PEN_QUEUE_CAPACITY]; unsigned head,count; } PenQueue;
static inline bool pen_queue_push(PenQueue *q, PenSample p) {
    if (q->count==PEN_QUEUE_CAPACITY) return false;
    q->samples[(q->head+q->count)%PEN_QUEUE_CAPACITY]=p; ++q->count;
    return true;
}
static inline bool pen_queue_pop(PenQueue *q, PenSample *p) {
    if (!q->count) return false;
    *p=q->samples[q->head]; q->head=(q->head+1)%PEN_QUEUE_CAPACITY; --q->count;
    return true;
}
#endif
