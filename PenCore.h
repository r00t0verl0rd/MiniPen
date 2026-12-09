#ifndef PENFLOW_CORE_H
#define PENFLOW_CORE_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <math.h>

typedef struct { uint16_t x,y,pressure; bool near; uint8_t buttons; } Pen;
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
    if (!p->near) { p->pressure=0; p->buttons=0; }
    else {
        if (p->x>15200 || p->y>9500 || p->pressure>4095) return false;
        p->buttons=(b[0]>>1)&3u;
    }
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
/* CTL-4100WL USB: 056a:0376 / 056a:03c5, report 0x10.
 * LE24 X/Y, LE16 pressure. Reference: OpenTabletDriver CTL-4100WL
 * configuration and IntuosV2 report. Accept ID-prefixed or stripped reports.
 * Ignore pad IDs and trailing padding; bit 5 identifies usable proximity. */
static inline size_t decode_usb_pen_report(unsigned id, const uint8_t *b, size_t n,
                                           Pen out[PEN_REPORT_SAMPLES]) {
    if (id!=0x10 || !b || !out || n<9) return 0;
    /* Known stripped sizes; 0x10 can itself be a proximity-out status. */
    if (b[0]==0x10 && n!=9 && n!=63 && n!=191) { ++b; --n; }
    if (n<9) return 0;
    if (!(b[0]&0x20)) { out[0]=(Pen){0}; return 1; }
    unsigned x=b[1]|((unsigned)b[2]<<8)|((unsigned)b[3]<<16);
    unsigned y=b[4]|((unsigned)b[5]<<8)|((unsigned)b[6]<<16);
    unsigned pressure=b[7]|((unsigned)b[8]<<8);
    if (x>15200 || y>9500 || pressure>4095) return 0;
    out[0]=(Pen){(uint16_t)x,(uint16_t)y,(uint16_t)pressure,true,(uint8_t)((b[0]>>1)&3u)};
    return 1;
}
static inline bool pen_usb_product(unsigned product) {
    return product==0x0376 || product==0x03c5;
}
static inline bool pen_switch_source(bool activeHasPen, bool activeUSB, bool incomingUSB) {
    return !activeHasPen || (!activeUSB && incomingUSB);
}
/* Intuos S BT: byte 45 of the wire report (byte 44 without report ID).
 * Linux wacom_intuos_gen3_bt_battery: low seven bits are the percentage,
 * bit seven indicates charging. IOKit can append padding; the battery
 * byte is at a fixed offset, not the end of the callback buffer. */
typedef struct { uint8_t percent; bool charging; } PenBattery;
static inline bool decode_pen_battery(unsigned id, const uint8_t *b, size_t n, PenBattery *out) {
    if ((id!=0x80 && id!=0x81) || !b || !out || n<45) return false;
    size_t index;
    if (n==45 || n==360) index=44; // established stripped-ID conventions
    else if (b[0]==id) index=45; // complete wire report, possibly padded
    else if (n>46 && b[0]!=0x80 && b[0]!=0x81) index=44;
    else return false; // ambiguous or mismatched report header
    unsigned raw=b[index], percent=raw&0x7f;
    if (percent>100) return false;
    *out=(PenBattery){(uint8_t)percent,(raw&0x80)!=0};
    return true;
}
static inline double clamp01(double x) { return !(x>0.0)?0.0:x<1.0?x:1.0; }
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
enum { PEN_TIP_MAX=1024, PEN_PRESSURE_MAX=4095, PEN_CURVE_CUSTOM=3 };
/* Three adjustable output anchors at 25%, 50%, 75% of raw pressure.
 * Monotone cubic Hermite interpolation: no reversals or overshoot.
 * Build only when preferences change; the event path is a table lookup. */
static inline void pen_pressure_table(double table[PEN_PRESSURE_MAX+1],
                                      unsigned curve, const double anchors[3]) {
    if (curve!=PEN_CURVE_CUSTOM) {
        for (unsigned i=0;i<=PEN_PRESSURE_MAX;i++) table[i]=shaped_pressure(i,curve);
        return;
    }
    double y[5]={0,clamp01(anchors[0]),clamp01(anchors[1]),clamp01(anchors[2]),1};
    for (unsigned i=2;i<4;i++) if (y[i]<y[i-1]) y[i]=y[i-1];
    double d[4], slope[5];
    for (unsigned i=0;i<4;i++) d[i]=y[i+1]-y[i];
    slope[0]=d[0]; slope[4]=d[3];
    for (unsigned i=1;i<4;i++)
        slope[i]=(d[i-1]>0 && d[i]>0)?2*d[i-1]*d[i]/(d[i-1]+d[i]):0;
    for (unsigned i=0;i<PEN_PRESSURE_MAX;i++) {
        double x=4.0*i/PEN_PRESSURE_MAX;
        unsigned j=(unsigned)x;
        double u=x-j, u2=u*u, u3=u2*u;
        double v=(2*u3-3*u2+1)*y[j]+(u3-2*u2+u)*slope[j]
                 +(-2*u3+3*u2)*y[j+1]+(u3-u2)*slope[j+1];
        table[i]=fmin(y[j+1],fmax(y[j],v));
    }
    table[PEN_PRESSURE_MAX]=1;
}
static inline double pen_pressure_lookup(const double table[PEN_PRESSURE_MAX+1], unsigned raw) {
    return table[raw<=PEN_PRESSURE_MAX?raw:PEN_PRESSURE_MAX];
}
/* UI only: approach target without overshoot, then settle exactly.
 * The time-based step remains stable when a run-loop frame is late. */
static inline double pen_meter_step(double current, double target, double dt) {
    double next=current+(target-current)*dt/(dt+.025);
    return fabs(target-next)<=1.0?target:next;
}
/* UI-only cubic scale: more slider travel for light contact, same raw range. */
static inline unsigned pen_tip_from_slider(double position) {
    double t=clamp01(position);
    return 1u+(unsigned)lround((PEN_TIP_MAX-1)*t*t*t);
}
static inline double pen_tip_to_slider(unsigned threshold) {
    return cbrt(clamp01(((double)threshold-1)/(PEN_TIP_MAX-1)));
}
/* Hysteresis: a stroke starts at threshold, and remains held down to 60%.
 * Zero pressure and leaving proximity always release the tip. */
static inline unsigned pen_tip_hold(unsigned threshold) {
    unsigned cutoff=threshold*3/5;
    return cutoff?cutoff:1;
}

/* Strength controls both spatial low-pass filtering and corner rounding.
 * No look-ahead: the current hardware sample is processed immediately.
 * At 100%, alpha=.28 (roughly 2.57 samples of EMA lag on a straight ramp),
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
    *s=(PenSmoother){p,p,p,k,1.0-.72*k*k,.5*k};
}
static inline PenSegment pen_smooth_next(PenSmoother *s, PenSample p) {
    if (s->strength==0) {
        PenSegment seg={s->output,pen_lerp(s->output,p,.5),p};
        s->raw=s->filtered=s->output=p;
        return seg;
    }
    PenSample f=s->filtered;
    PenSample next={f.x+(p.x-f.x)*s->alpha,f.y+(p.y-f.y)*s->alpha,p.pressure};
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
 * Tighten the spatial error from 0.5 to 0.125 screen point per axis
 * as smoothing increases. Pressure tolerance remains 16 raw units.
 * The existing hard cap of eight events still bounds work. */
static inline unsigned pen_segment_steps(PenPoint a, PenPoint b, PenPoint c,
                                         PenSegment seg, bool native_pressure, double strength) {
    double error=fmax(fabs((a.x-b.x)+(c.x-b.x)),
                      fabs((a.y-b.y)+(c.y-b.y)))*.5*(1.0+3.0*strength*strength);
    if (native_pressure)
        error=fmax(error,fabs((seg.start.pressure-seg.control.pressure)+
                              (seg.end.pressure-seg.control.pressure))/64.0);
    // Exact ceil(sqrt(error)) capped at eight, without sqrt/ceil.
    if (error<=16.0) {
        if (error<=4.0) return error<=1.0?1:2;
        return error<=9.0?3:4;
    }
    if (error<=36.0) return error<=25.0?5:6;
    return error<=49.0?7:8;
}
/* Fixed FIFO: no heap allocation, bounded pending motion. */
enum { PEN_QUEUE_CAPACITY=6 };
/* Skip only extra interpolation points when the motion queue is late.
 * Raw sample endpoints and button transitions are never discarded. */
static inline unsigned pen_adaptive_steps(unsigned steps,unsigned queued,double age) {
    if (queued>=4 || age>.008) return 1;
    if (queued>=2 || age>.004) return steps>2?2:steps;
    return steps;
}
static inline unsigned pen_drain_budget(unsigned queued,double age) {
    if (age>.006 || queued>=5) return queued;
    return queued>=3?2:1;
}
typedef struct { PenSample sample; PenPoint point; } PenMotion;
typedef struct { PenMotion samples[PEN_QUEUE_CAPACITY]; unsigned head,count; } PenQueue;
static inline bool pen_queue_push(PenQueue *q, PenMotion p) {
    if (q->count==PEN_QUEUE_CAPACITY) return false;
    q->samples[(q->head+q->count)%PEN_QUEUE_CAPACITY]=p; ++q->count;
    return true;
}
static inline bool pen_queue_pop(PenQueue *q, PenMotion *p) {
    if (!q->count) return false;
    *p=q->samples[q->head]; q->head=(q->head+1)%PEN_QUEUE_CAPACITY; --q->count;
    return true;
}
#endif
