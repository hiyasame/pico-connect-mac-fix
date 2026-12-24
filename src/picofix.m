// PICO Connect Mac Fix (v5.6) — Zero-disk-patch VideoToolbox & ScreenCaptureKit optimizer
//
// License: MIT
//
// What this dylib does (loaded into an isolated copy of ps_server via DYLD_INSERT_LIBRARIES):
//   1. Disables VideoToolbox RealTime mode (RealTime=false, clamped even when ps_server
//      tries to set true): fixes Apple AVE / VTEncoderXPCService's deterministic t=3.0s
//      down-clocking / slow-gear lock (4096x2304: 15.8 -> 12.16 ms; 3840x2176: 21.0 -> 8.8 ms).
//   2. Hidden AVE motion search tuning (MotionEstimationSearchMode=0: 192x96, CacheMode=0):
//      overrides Apple's slow default mode=4 (320x192, CacheMode=1), saving another
//      ~2.55 ms/frame on 4096x2304 (12.16 -> 9.61 ms, min 8.41 ms) and ~3.6 ms on 3840x2176
//      with 4x larger search range than mode=6 (96x64).
//   3. VideoToolbox speed tuning (6/6 properties): RealTime=false,
//      PrioritizeEncodingSpeedOverQuality=true, AllowFrameReordering=false,
//      MaximizePowerEfficiency=false, SpatialAdaptiveQPLevel=Disable,
//      MotionEstimationSearchMode=0. NEVER enables EnableLowLatencyRateControl
//      (halves 4K HEVC throughput on Apple Silicon).
//   4. Bitrate & color normalization: clamps 4K to 60/90 Mbps, <4K to 30/45 Mbps,
//      raises non-zero MaxKeyFrameInterval to 450, and normalizes tags to BT.709.
//   5. Native zero-copy ScreenCaptureKit 420v (PICOFIX_SCK=1, requires Screen Recording
//      permission; checks CGPreflightScreenCaptureAccess() without prompting):
//      replaces BGRA input with native 420v IOSurface (0.00 ms conversion),
//      showsCursor=0 (avoids double cursor since VR renders cursor separately),
//      queueDepth=3, explicit BT.709 colorMatrix/colorSpaceName.
//      Falls back automatically to Metal BGRA->420v compute pass (~0.5-1.5 ms) if denied.
//   6. Single active HW VTCompressionSession (PICOFIX_SINGLE_VT=1): returns an
//      un-prepared 64x64 dummy handle to ps_server and manages strictly ONE live
//      HW encoder across dual displays (debounced 80 ms on cursor focus switch,
//      ~10-30 ms recreate). Prevents Apple VTEncoderXPCService's dual-session throttle.
//   7. Optional queue-latch drain (PICOFIX_DRAIN=0 by default — ps_server requests an
//      IDR keyframe on FrameDropped, so enabling drain can trigger IDR storms).
//   8. Log spam suppression: invokes ps_base::LogWriter::SetOuputLogLevel(1) if present.
//
// Env knobs:
//   PICOFIX_DISABLE=1             Disable all overrides (telemetry still runs)
//   PICOFIX_VERBOSE=1             Log VT SetProperty keys + values
//   PICOFIX_LOG=<path>            Log file path (default /tmp/picofix_hook.log)
//   PICOFIX_REALTIME=0|1          Allow ps_server RealTime=true (default 0 -> force false)
//   PICOFIX_ME_MODE=<int>         MotionEstimationSearchMode (default 0=192x96 c0, -1=off)
//   PICOFIX_SINGLE_VT=0|1         Single active HW VTCompressionSession (default 1)
//   PICOFIX_SINGLE_DEBOUNCE_MS=N  Focus-switch debounce before recreate (default 80)
//   PICOFIX_SCK=0|1               Native ScreenCaptureKit 420v swap (default 0; wrapper sets 1)
//   PICOFIX_SCK_FPS=<int>         SCStream fps cap (default 90)
//   PICOFIX_SCK_CURSOR=0|1        Include cursor in SCStream (default 0)
//   PICOFIX_SCK_DEPTH=<2..8>      SCStream queueDepth (default 3)
//   PICOFIX_NV12=0|1              Metal BGRA->420v fallback conversion (default 1)
//   PICOFIX_SKIP_PS_METAL=0|1     Bypass ps_server VideoProcessMacOS Metal pass (default 1)
//   PICOFIX_DRAIN=0|1             Queue-latch drain (default 0; see note above)
//   PICOFIX_DRAIN_COOLDOWN_MS=N   Drain cooldown ms (default 500)
//   PICOFIX_MAX_RT_FPS=<int>      MaximumRealTimeFrameRate (default 90, 0=off)
//   PICOFIX_DISABLE_SAQP=0|1      SpatialAdaptiveQPLevel=Disable (default 1)
//   PICOFIX_MAX_AVG_KBPS=<int>    4K AverageBitRate cap in kbps (default 60000, 0=off)
//   PICOFIX_MAX_PEAK_KBPS=<int>   4K DataRateLimits cap in kbps (default 90000, 0=off)
//   PICOFIX_SEC_AVG_KBPS=<int>    <4K AverageBitRate cap in kbps (default 30000, 0=off)
//   PICOFIX_SEC_PEAK_KBPS=<int>   <4K DataRateLimits cap in kbps (default 45000, 0=off)
//   PICOFIX_BG_BUSY_FPS=<int>     Unfocused cap in non-single-vt mode (default 0=strict drop)
//   PICOFIX_BG_MAX_FPS=<int>      Unfocused cap when idle in non-single-vt mode (default 0)
//   PICOFIX_BG_BUSY_WIN_MS=<int>  Primary active hold window ms (default 400)
//   PICOFIX_BG_STRICT_DROP=0|1    Strict drop unfocused in non-single-vt mode (default 1)
//   PICOFIX_MIN_GOP=<int>         Raise non-zero MaxKeyFrameInterval (default 450, 0=off)
//   PICOFIX_LOG_LEVEL=<int>       ps_base log level (default 1=info, -1=keep debug)

#define _GNU_SOURCE
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#include <stdio.h>
#include <stdarg.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <unistd.h>
#include <pthread.h>
#include <dlfcn.h>
#include <time.h>
#include <sys/time.h>
#include <dispatch/dispatch.h>
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>
#include <VideoToolbox/VideoToolbox.h>


#define MAX_SESSIONS 32
#define TS_RING 64
#define BUSY_HIST 8
#define BUSY_WINDOW_MS 160.0
#define BUSY_MIN_FRAMES 4
#define DST_SRC_MAP_CAP 32
#define MAX_SCK_DISPLAYS 8

typedef struct {
    int64_t val;
    int32_t scale;
    double  t_ms;
    int     used;
} TsEntry;

typedef struct {
    CVPixelBufferRef dst;
    CVPixelBufferRef src; // retained
    double           t_ms;
} DstSrcEntry;

#define MAX_SAVED_PROPS 32

typedef struct {
    CFStringRef key;
    CFTypeRef   val;
} SavedProp;

typedef struct {
    VTCompressionSessionRef     s;       // Handle returned to ps_server (dummy 64x64 when g_single_vt=1)
    VTCompressionSessionRef     real_s;  // Active HW session when g_single_vt=1, else NULL
    CMVideoCodecType            codec_type;
    CFDictionaryRef             enc_spec;
    CFDictionaryRef             src_attrs;
    CFAllocatorRef              cda;
    SavedProp                   saved_props[MAX_SAVED_PROPS];
    int                         saved_prop_cnt;
    int                         prepared;
    int                         ever_encoded;
    VTCompressionOutputCallback orig_cb;
    void                       *orig_ref;
    int                         fixed;
    int                         w;
    int                         h;
    int64_t                     pixels;
    int                         is_primary;
    int                         logged_pixfmt;
    int                         prop_logs;
    int                         clamp_logs;
    double                      last_submit_ms;
    double                      submit_hist[BUSY_HIST];
    int                         submit_hpos;
    int                         in_flight;
    // Per-session NV12 pool
    CVPixelBufferPoolRef        nv12_pool;
    int                         pool_w;
    int                         pool_h;
    // Pure encode latency ring & 5s stats
    TsEntry                     ring[TS_RING];
    int                         ring_pos;
    double                      stat_start_ms;
    double                      lat_sum;
    double                      lat_min;
    double                      lat_max;
    double                      conv_sum;
    double                      conv_max;
    int                         stat_frames;
    int                         stat_skipped;
    int                         stat_idr;
    int                         stat_err;
    int                         stat_conv;
    int                         stat_pass;
    int                         stat_sck;
    int                         stat_skip_ps;
    int                         stat_drain;
    double                      ewma_enc_ms;
    int                         high_lat_streak;
    int                         drain_active;
    double                      last_drain_ms;
    uint64_t                    stat_bytes;
    int64_t                     stat_max_frame_bytes;
} SessionRec;

typedef struct {
    VTCompressionOutputCallback cb;
    void                       *orig_ref;
    void                       *frame_ref;
} DropTask;

static SessionRec       g_sessions[MAX_SESSIONS];
static pthread_mutex_t  g_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t  g_switch_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t  g_log_lock = PTHREAD_MUTEX_INITIALIZER;
static dispatch_queue_t g_drop_q = NULL;
static char             g_logpath[512];

static int g_single_vt          = 1;
static int g_single_debounce_ms = 80;
static int g_drain_enabled      = 0;
static int g_drain_cooldown_ms  = 500;
static int g_force_rt_off       = 1; // Force RealTime=false to eliminate Apple AVE 3s throttle
static int g_me_mode            = 0; // MotionEstimationSearchMode=0 (192x96, CacheMode=0)
static int g_active_slot        = -1;
static double g_last_switch_ms  = 0;

static int g_verbose       = 0;
static int g_enabled       = 1;
static int g_nv12          = 1;
static int g_skip_ps_metal = 1;
static int g_sck_enabled   = 0;
static int g_sck_fps       = 90;
static int g_sck_cursor    = 0;
static int g_sck_depth     = 3;
static int g_sck_preflight = 0;
static int g_max_rt_fps    = 90;
static int g_disable_saqp  = 1;
static int g_max_avg_kbps  = 60000;
static int g_max_peak_kbps = 90000;
static int g_sec_max_fps   = 0;
static int g_sec_busy_fps  = 0;
static int g_bg_busy_win_ms = 400;
static int g_bg_strict_drop = 1;
static int g_sec_avg_kbps  = 30000;
static int g_sec_peak_kbps = 45000;
static int g_min_gop       = 450;
static int g_log_level     = 1;

static double g_last_focus_poll_ms = 0;
static int    g_focused_slot = -1;
static int    g_focus_disp_pw = 0, g_focus_disp_ph = 0;
static double g_last_focus_switch_ms = 0;

// Metal BGRA -> 420v converter globals
static pthread_mutex_t             g_metal_lock = PTHREAD_MUTEX_INITIALIZER;
static int                         g_metal_state = 0; // 0=uninit, 1=ok, -1=failed
static id<MTLDevice>               g_mtl_dev = nil;
static id<MTLCommandQueue>         g_mtl_q = nil;
static id<MTLComputePipelineState> g_pso_1to1 = nil;
static id<MTLComputePipelineState> g_pso_scale = nil;
static CVMetalTextureCacheRef      g_tex_cache = NULL;

// Dummy 16x16 BGRA IOSurface for skipping ps_server's redundant VideoProcessMacOS pass
static pthread_mutex_t             g_dummy_lock = PTHREAD_MUTEX_INITIALIZER;
static CVPixelBufferRef            g_dummy_pb = NULL;
static DstSrcEntry                 g_dst_src[DST_SRC_MAP_CAP];
static __thread CVPixelBufferRef   tls_pending_src = NULL;
static __thread double             tls_pending_ms = 0;

static double now_ms(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return tv.tv_sec * 1000.0 + tv.tv_usec / 1000.0;
}

static FILE *logfile(void) {
    if (g_logpath[0] == 0) {
        const char *p = getenv("PICOFIX_LOG");
        snprintf(g_logpath, sizeof(g_logpath), "%s", (p && *p) ? p : "/tmp/picofix_hook.log");
    }
    return fopen(g_logpath, "a");
}

static void logmsg(const char *fmt, ...) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct tm tm;
    localtime_r(&tv.tv_sec, &tm);
    pthread_mutex_lock(&g_log_lock);
    FILE *f = logfile();
    if (f) {
        fprintf(f, "[%02d:%02d:%02d.%03d] [%d] ",
                tm.tm_hour, tm.tm_min, tm.tm_sec, (int)(tv.tv_usec / 1000), (int)getpid());
        va_list ap;
        va_start(ap, fmt);
        vfprintf(f, fmt, ap);
        va_end(ap);
        fprintf(f, "\n");
        fclose(f);
    }
    pthread_mutex_unlock(&g_log_lock);
}

static int env_int(const char *name, int def) {
    const char *v = getenv(name);
    if (!v || !*v) return def;
    return atoi(v);
}

static void fmt_cf(CFTypeRef val, char *buf, size_t n) {
    if (!val) { snprintf(buf, n, "NULL"); return; }
    CFTypeID tid = CFGetTypeID(val);
    if (tid == CFBooleanGetTypeID()) {
        snprintf(buf, n, "%s", CFBooleanGetValue((CFBooleanRef)val) ? "true" : "false");
    } else if (tid == CFNumberGetTypeID()) {
        double d = 0;
        if (CFNumberIsFloatType((CFNumberRef)val)) {
            CFNumberGetValue((CFNumberRef)val, kCFNumberDoubleType, &d);
            snprintf(buf, n, "%.3f", d);
        } else {
            int64_t i = 0;
            CFNumberGetValue((CFNumberRef)val, kCFNumberSInt64Type, &i);
            snprintf(buf, n, "%lld", (long long)i);
        }
    } else if (tid == CFStringGetTypeID()) {
        CFStringGetCString((CFStringRef)val, buf, n, kCFStringEncodingUTF8);
    } else if (tid == CFArrayGetTypeID()) {
        CFArrayRef arr = (CFArrayRef)val;
        CFIndex cnt = CFArrayGetCount(arr);
        size_t off = (size_t)snprintf(buf, n, "[");
        for (CFIndex i = 0; i < cnt && off + 16 < n; i++) {
            char elem[64];
            fmt_cf(CFArrayGetValueAtIndex(arr, i), elem, sizeof(elem));
            off += (size_t)snprintf(buf + off, n - off, "%s%s", i ? ", " : "", elem);
        }
        if (off + 2 < n) snprintf(buf + off, n - off, "]");
    } else {
        snprintf(buf, n, "<CFTypeID %lu>", (unsigned long)tid);
    }
}

static void fmt_fourcc(OSType fc, char *buf) {
    buf[0] = (char)((fc >> 24) & 0xff);
    buf[1] = (char)((fc >> 16) & 0xff);
    buf[2] = (char)((fc >> 8) & 0xff);
    buf[3] = (char)(fc & 0xff);
    buf[4] = '\0';
}

// --- real function pointers -------------------------------------------------
static OSStatus (*real_Create)(CFAllocatorRef,int32_t,int32_t,CMVideoCodecType,CFDictionaryRef,CFDictionaryRef,CFAllocatorRef,VTCompressionOutputCallback,void*,VTCompressionSessionRef*);
static void     (*real_Prepare)(VTCompressionSessionRef);
static OSStatus (*real_EncodeFrame)(VTCompressionSessionRef,CVImageBufferRef,CMTime,CMTime,CFDictionaryRef,void*,VTEncodeInfoFlags*);
static void     (*real_Invalidate)(VTCompressionSessionRef);
static OSStatus (*real_SetProperty)(CFTypeRef,CFStringRef,CFTypeRef);
static OSStatus (*real_CopyProperty)(CFTypeRef,CFStringRef,CFAllocatorRef,void*);
static OSStatus (*real_CopySupportedProps)(CFTypeRef,CFDictionaryRef*);
static CVReturn (*real_CreateTexFromImage)(CFAllocatorRef,CVMetalTextureCacheRef,CVImageBufferRef,CFDictionaryRef,MTLPixelFormat,size_t,size_t,size_t,CVMetalTextureRef*);

// --- Native ScreenCaptureKit (420v) zero-copy capture engine ----------------
@interface PicofixSckCap : NSObject <SCStreamOutput, SCStreamDelegate>
@property (nonatomic, strong) SCStream *stream;
@property (nonatomic, assign) int w;
@property (nonatomic, assign) int h;
@property (nonatomic, assign) CGDirectDisplayID displayID;
@property (nonatomic, assign) int running;
@property (nonatomic, assign) int frames;
@property (nonatomic, assign) int logged_first;
@end

static pthread_mutex_t g_sck_lock = PTHREAD_MUTEX_INITIALIZER;
static PicofixSckCap  *g_sck_caps[MAX_SCK_DISPLAYS];
static CVPixelBufferRef g_sck_latest[MAX_SCK_DISPLAYS];
static int             g_sck_w[MAX_SCK_DISPLAYS];
static int             g_sck_h[MAX_SCK_DISPLAYS];

@implementation PicofixSckCap
- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sb ofType:(SCStreamOutputType)type {
    (void)stream;
    if (type != SCStreamOutputTypeScreen) return;
    CVImageBufferRef img = CMSampleBufferGetImageBuffer(sb);
    if (!img) return;
    if (!self.logged_first) {
        self.logged_first = 1;
        OSType pf = CVPixelBufferGetPixelFormatType(img);
        char fcs[5]; fmt_fourcc(pf, fcs);
        IOSurfaceRef surf = CVPixelBufferGetIOSurface(img);
        logmsg("SCK FIRST_FRAME displayID=%u %zux%zu pixfmt=%s(0x%08x) iosurface=%d",
               self.displayID, CVPixelBufferGetWidth(img), CVPixelBufferGetHeight(img),
               fcs, (unsigned)pf, surf ? 1 : 0);
    }
    CVPixelBufferRetain(img);
    pthread_mutex_lock(&g_sck_lock);
    for (int i = 0; i < MAX_SCK_DISPLAYS; i++) {
        if (g_sck_caps[i] == self) {
            if (g_sck_latest[i]) CVPixelBufferRelease(g_sck_latest[i]);
            g_sck_latest[i] = img;
            img = NULL;
            break;
        }
    }
    pthread_mutex_unlock(&g_sck_lock);
    if (img) CVPixelBufferRelease(img);
    self.frames++;
}
- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    (void)stream;
    self.running = 0;
    logmsg("SCK stream %dx%d stopped: %s", self.w, self.h, error ? error.localizedDescription.UTF8String : "ok");
}
@end

static void ensure_sck_for_size(int w, int h) {
    if (!g_sck_enabled || !g_sck_preflight || w <= 0 || h <= 0) return;
    w &= ~1; h &= ~1;
    pthread_mutex_lock(&g_sck_lock);
    for (int i = 0; i < MAX_SCK_DISPLAYS; i++) {
        if (g_sck_caps[i] && g_sck_w[i] == w && g_sck_h[i] == h) {
            pthread_mutex_unlock(&g_sck_lock);
            return;
        }
    }
    int slot = -1;
    for (int i = 0; i < MAX_SCK_DISPLAYS; i++) {
        if (!g_sck_caps[i]) { slot = i; break; }
    }
    if (slot < 0) { pthread_mutex_unlock(&g_sck_lock); return; }
    PicofixSckCap *cap = [PicofixSckCap new];
    cap.w = w; cap.h = h; cap.running = 1;
    g_sck_caps[slot] = cap;
    g_sck_w[slot] = w;
    g_sck_h[slot] = h;
    pthread_mutex_unlock(&g_sck_lock);

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            [SCShareableContent getShareableContentExcludingDesktopWindows:NO onScreenWindowsOnly:YES completionHandler:^(SCShareableContent *content, NSError *err) {
                if (err || !content || content.displays.count == 0) {
                    logmsg("SCK getShareableContent failed for %dx%d: %s", w, h, err ? err.localizedDescription.UTF8String : "no displays");
                    pthread_mutex_lock(&g_sck_lock);
                    if (g_sck_caps[slot] == cap) { g_sck_caps[slot] = nil; g_sck_w[slot] = 0; g_sck_h[slot] = 0; }
                    pthread_mutex_unlock(&g_sck_lock);
                    return;
                }
                SCDisplay *best = nil;
                int64_t bestDiff = INT64_MAX;
                for (SCDisplay *d in content.displays) {
                    CGDisplayModeRef m = CGDisplayCopyDisplayMode(d.displayID);
                    int pw = m ? (int)CGDisplayModeGetPixelWidth(m) : (int)d.width;
                    int ph = m ? (int)CGDisplayModeGetPixelHeight(m) : (int)d.height;
                    if (m) CGDisplayModeRelease(m);
                    int64_t diff = llabs((int64_t)pw - w) + llabs((int64_t)ph - h);
                    if (diff < bestDiff) { bestDiff = diff; best = d; }
                }
                if (!best) return;
                cap.displayID = best.displayID;
                SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:best excludingWindows:@[]];
                SCStreamConfiguration *cfg = [SCStreamConfiguration new];
                cfg.width = (size_t)w;
                cfg.height = (size_t)h;
                cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
                cfg.colorMatrix = kCGDisplayStreamYCbCrMatrix_ITU_R_709_2;
                cfg.colorSpaceName = kCGColorSpaceITUR_709;
                cfg.scalesToFit = YES;
                cfg.minimumFrameInterval = CMTimeMake(1, g_sck_fps > 0 ? g_sck_fps : 90);
                cfg.queueDepth = (g_sck_depth >= 2 && g_sck_depth <= 8) ? g_sck_depth : 3;
                cfg.showsCursor = g_sck_cursor ? YES : NO;
                cfg.capturesAudio = NO;
                SCStream *st = [[SCStream alloc] initWithFilter:filter configuration:cfg delegate:cap];
                dispatch_queue_t q = dispatch_queue_create("picofix.sck", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
                NSError *aerr = nil;
                [st addStreamOutput:cap type:SCStreamOutputTypeScreen sampleHandlerQueue:q error:&aerr];
                if (aerr) {
                    logmsg("SCK addStreamOutput failed %dx%d: %s", w, h, aerr.localizedDescription.UTF8String);
                    return;
                }
                cap.stream = st;
                [st startCaptureWithCompletionHandler:^(NSError *serr) {
                    if (serr) {
                        cap.running = 0;
                        logmsg("SCK startCapture failed %dx%d: %s", w, h, serr.localizedDescription.UTF8String);
                    } else {
                        logmsg("SCK 420v STARTED displayID=%u -> %dx%d @%dfps queueDepth=%ld showsCursor=%d BT.709",
                               best.displayID, w, h, g_sck_fps, (long)cfg.queueDepth, g_sck_cursor ? 1 : 0);
                    }
                }];
            }];
        }
    });
}

static CVPixelBufferRef acquire_sck_frame(int w, int h) {
    if (!g_sck_enabled || !g_sck_preflight) return NULL;
    w &= ~1; h &= ~1;
    CVPixelBufferRef out = NULL;
    pthread_mutex_lock(&g_sck_lock);
    for (int i = 0; i < MAX_SCK_DISPLAYS; i++) {
        if (g_sck_caps[i] && g_sck_w[i] == w && g_sck_h[i] == h && g_sck_latest[i]) {
            out = g_sck_latest[i];
            CVPixelBufferRetain(out);
            break;
        }
    }
    pthread_mutex_unlock(&g_sck_lock);
    return out;
}

static void stop_sck_for_size(int w, int h) {
    w &= ~1; h &= ~1;
    PicofixSckCap *cap = nil;
    pthread_mutex_lock(&g_sck_lock);
    for (int i = 0; i < MAX_SCK_DISPLAYS; i++) {
        if (g_sck_caps[i] && g_sck_w[i] == w && g_sck_h[i] == h) {
            cap = g_sck_caps[i];
            g_sck_caps[i] = nil;
            g_sck_w[i] = 0; g_sck_h[i] = 0;
            if (g_sck_latest[i]) { CVPixelBufferRelease(g_sck_latest[i]); g_sck_latest[i] = NULL; }
            break;
        }
    }
    pthread_mutex_unlock(&g_sck_lock);
    if (cap && cap.stream) {
        [cap.stream stopCaptureWithCompletionHandler:^(NSError *e) { (void)e; }];
    }
}

// --- Dummy 16x16 BGRA texture + dst->src map (skips ps_server 37MB pass) ----
static CVPixelBufferRef get_dummy_pb(void) {
    pthread_mutex_lock(&g_dummy_lock);
    if (!g_dummy_pb) {
        int dw = 16, dh = 16;
        OSType pf = kCVPixelFormatType_32BGRA;
        CFNumberRef nw = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &dw);
        CFNumberRef nh = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &dh);
        CFNumberRef np = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &pf);
        CFMutableDictionaryRef io = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        CFMutableDictionaryRef a = CFDictionaryCreateMutable(kCFAllocatorDefault, 5, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        CFDictionarySetValue(a, kCVPixelBufferWidthKey, nw);
        CFDictionarySetValue(a, kCVPixelBufferHeightKey, nh);
        CFDictionarySetValue(a, kCVPixelBufferPixelFormatTypeKey, np);
        CFDictionarySetValue(a, kCVPixelBufferIOSurfacePropertiesKey, io);
        CFDictionarySetValue(a, kCVPixelBufferMetalCompatibilityKey, kCFBooleanTrue);
        CVPixelBufferCreate(kCFAllocatorDefault, dw, dh, pf, a, &g_dummy_pb);
        CFRelease(nw); CFRelease(nh); CFRelease(np); CFRelease(io); CFRelease(a);
    }
    CVPixelBufferRef p = g_dummy_pb;
    pthread_mutex_unlock(&g_dummy_lock);
    return p;
}

static void map_dst_src(CVPixelBufferRef dst, CVPixelBufferRef src) {
    if (!dst || !src || dst == src) return;
    double t = now_ms();
    CVPixelBufferRetain(src);
    pthread_mutex_lock(&g_dummy_lock);
    int slot = -1, oldest = 0;
    double oldest_t = 1e30;
    for (int i = 0; i < DST_SRC_MAP_CAP; i++) {
        if (g_dst_src[i].dst == dst) { slot = i; break; }
        if (!g_dst_src[i].dst && slot < 0) slot = i;
        if (g_dst_src[i].t_ms < oldest_t) { oldest_t = g_dst_src[i].t_ms; oldest = i; }
    }
    if (slot < 0) slot = oldest;
    if (g_dst_src[slot].src) CVPixelBufferRelease(g_dst_src[slot].src);
    g_dst_src[slot].dst = dst;
    g_dst_src[slot].src = src;
    g_dst_src[slot].t_ms = t;
    pthread_mutex_unlock(&g_dummy_lock);
}

static CVPixelBufferRef take_real_src(CVPixelBufferRef dst) {
    if (!dst) return NULL;
    CVPixelBufferRef src = NULL;
    pthread_mutex_lock(&g_dummy_lock);
    for (int i = 0; i < DST_SRC_MAP_CAP; i++) {
        if (g_dst_src[i].dst == dst) {
            src = g_dst_src[i].src;
            g_dst_src[i].dst = NULL;
            g_dst_src[i].src = NULL;
            g_dst_src[i].t_ms = 0;
            break;
        }
    }
    pthread_mutex_unlock(&g_dummy_lock);
    return src; // caller owns 1 retain
}

static CVReturn my_CreateTexFromImage(CFAllocatorRef alloc, CVMetalTextureCacheRef cache,
                                      CVImageBufferRef img, CFDictionaryRef attrs,
                                      MTLPixelFormat fmt, size_t width, size_t height,
                                      size_t planeIndex, CVMetalTextureRef *outTex) {
    // Only intercept ps_server's VideoProcessMacOS BGRA pass (our own Metal converter calls real_ directly)
    if (g_enabled && g_skip_ps_metal && g_nv12 && fmt == MTLPixelFormatBGRA8Unorm &&
        planeIndex == 0 && width >= 640 && height >= 480 && img) {
        CVPixelBufferRef dummy = get_dummy_pb();
        if (dummy) {
            double t = now_ms();
            if (!tls_pending_src || (t - tls_pending_ms) > 50.0) {
                // Call #1 of VideoProcessMacOS::Process -> src
                tls_pending_src = img;
                tls_pending_ms = t;
            } else {
                // Call #2 of VideoProcessMacOS::Process -> dst
                map_dst_src(img, tls_pending_src);
                tls_pending_src = NULL;
                tls_pending_ms = 0;
            }
            return real_CreateTexFromImage(alloc, cache, dummy, attrs, fmt, 16, 16, 0, outTex);
        }
    }
    return real_CreateTexFromImage(alloc, cache, img, attrs, fmt, width, height, planeIndex, outTex);
}

// --- ps_base log suppression ------------------------------------------------
static void suppress_ps_debug_logs(void) {
    if (g_log_level < 0) return;
    static int done = 0;
    if (done) return;
    done = 1;
    typedef void (*SetLogLevelFn)(int);
    SetLogLevelFn fn = (SetLogLevelFn)dlsym(RTLD_DEFAULT, "_ZN7ps_base9LogWriter16SetOuputLogLevelENS_8LogLevelE");
    if (fn) {
        fn(g_log_level);
        logmsg("ps_base::LogWriter::SetOuputLogLevel(%d) applied", g_log_level);
    }
}

static int setprop_raw(VTCompressionSessionRef s, CFStringRef key, CFTypeRef val, const char *name) {
    OSStatus e = real_SetProperty(s, key, val);
    if (g_verbose) logmsg("  set %s -> %d", name, (int)e);
    return e == noErr;
}

static int setprop_int(VTCompressionSessionRef s, CFStringRef key, int v, const char *name) {
    CFNumberRef n = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &v);
    int ok = setprop_raw(s, key, n, name);
    CFRelease(n);
    return ok;
}

static int setprop_double(VTCompressionSessionRef s, CFStringRef key, double v, const char *name) {
    CFNumberRef n = CFNumberCreate(kCFAllocatorDefault, kCFNumberDoubleType, &v);
    int ok = setprop_raw(s, key, n, name);
    CFRelease(n);
    return ok;
}

// --- Mouse-focus dynamic dual-screen arbitration (preserved from v3.2) ------
static void update_focus_by_cursor(double t) {
    int due = (t - g_last_focus_poll_ms) >= 50.0;
    if (due) g_last_focus_poll_ms = t;
    if (!due && g_focused_slot >= 0) return;

    CGEventRef ev = CGEventCreate(NULL);
    if (!ev) return;
    CGPoint pt = CGEventGetLocation(ev);
    CFRelease(ev);

    CGDirectDisplayID disp = 0;
    uint32_t dcnt = 0;
    if (CGGetDisplaysWithPoint(pt, 1, &disp, &dcnt) != kCGErrorSuccess || dcnt == 0) return;

    int pw = 0, ph = 0;
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(disp);
    if (mode) {
        pw = (int)CGDisplayModeGetPixelWidth(mode);
        ph = (int)CGDisplayModeGetPixelHeight(mode);
        CGDisplayModeRelease(mode);
    }
    if (pw <= 0 || ph <= 0) return;

    int new_slot = -1;
    int64_t best_diff = INT64_MAX;
    pthread_mutex_lock(&g_lock);
    for (int i = 0; i < MAX_SESSIONS; i++) {
        if (!g_sessions[i].s || g_sessions[i].w <= 0 || g_sessions[i].h <= 0) continue;
        int64_t diff = llabs((int64_t)g_sessions[i].w - pw) + llabs((int64_t)g_sessions[i].h - ph);
        if (diff < best_diff) { best_diff = diff; new_slot = i; }
    }
    if (new_slot >= 0 && new_slot != g_focused_slot) {
        g_focused_slot = new_slot;
        g_last_focus_switch_ms = t;
        g_focus_disp_pw = pw;
        g_focus_disp_ph = ph;
        for (int i = 0; i < MAX_SESSIONS; i++) {
            if (g_sessions[i].s) g_sessions[i].is_primary = (i == new_slot) ? 1 : 0;
        }
        int sw = g_sessions[new_slot].w, sh = g_sessions[new_slot].h;
        pthread_mutex_unlock(&g_lock);
        logmsg("FOCUS -> slot %d (%dx%d, display=%dx%d, cursor=%.0f,%.0f)",
               new_slot, sw, sh, pw, ph, pt.x, pt.y);
        return;
    }
    pthread_mutex_unlock(&g_lock);
}

static void recompute_roles_locked(void) {
    if (g_focused_slot >= 0 && g_focused_slot < MAX_SESSIONS && g_sessions[g_focused_slot].s) {
        for (int i = 0; i < MAX_SESSIONS; i++) {
            if (g_sessions[i].s) g_sessions[i].is_primary = (i == g_focused_slot) ? 1 : 0;
        }
        return;
    }
    int64_t best_px = -1;
    int best_i = -1;
    for (int i = 0; i < MAX_SESSIONS; i++) {
        if (g_sessions[i].s && g_sessions[i].pixels > best_px) {
            best_px = g_sessions[i].pixels;
            best_i = i;
        }
    }
    g_focused_slot = best_i;
    for (int i = 0; i < MAX_SESSIONS; i++) {
        if (g_sessions[i].s) g_sessions[i].is_primary = (i == best_i) ? 1 : 0;
    }
}

static void apply_fix(VTCompressionSessionRef s, int w, int h, int is_primary) {
    if (!s || !g_enabled) return;
    int ok = 0, total = 0;
    total++; ok += setprop_raw(s, kVTCompressionPropertyKey_RealTime,
                               g_force_rt_off ? kCFBooleanFalse : kCFBooleanTrue,
                               g_force_rt_off ? "RealTime=false" : "RealTime=true");
    total++; ok += setprop_raw(s, kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue, "PrioritizeEncodingSpeedOverQuality=true");
    total++; ok += setprop_raw(s, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse, "AllowFrameReordering=false");
    total++; ok += setprop_raw(s, kVTCompressionPropertyKey_MaximizePowerEfficiency, kCFBooleanFalse, "MaximizePowerEfficiency=false");
    if (!g_force_rt_off && g_max_rt_fps > 0) {
        total++; ok += setprop_double(s, kVTCompressionPropertyKey_MaximumRealTimeFrameRate, (double)g_max_rt_fps, "MaximumRealTimeFrameRate");
    }
    if (g_disable_saqp) {
        total++; ok += setprop_int(s, kVTCompressionPropertyKey_SpatialAdaptiveQPLevel, kVTQPModulationLevel_Disable, "SpatialAdaptiveQPLevel=Disable");
    }
    if (g_me_mode >= 0) {
        total++; ok += setprop_int(s, CFSTR("MotionEstimationSearchMode"), g_me_mode, "MotionEstimationSearchMode");
    }
    logmsg("applied speed hints to session %p (%dx%d role=%s rt_off=%d rt_fps=%d me=%d, %d/%d ok)",
           (void*)s, w, h, is_primary ? "PRIMARY" : "SECONDARY", g_force_rt_off, g_max_rt_fps, g_me_mode, ok, total);
}

// --- Metal BGRA -> 420v (NV12) compute shader -------------------------------
static const char *kBgToNv12MetalSrc =
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"constant half3 kY = half3(0.1825858h, 0.6142306h, 0.0620071h);\n"
"constant half3 kU = half3(-0.1006437h, -0.3385720h, 0.4392157h);\n"
"constant half3 kV = half3(0.4392157h, -0.3989422h, -0.0402735h);\n"
"constant half kOffY = 16.0h / 255.0h;\n"
"constant half kOffUV = 128.0h / 255.0h;\n"
"kernel void bgra_to_nv12_1to1(\n"
"    texture2d<half, access::read>  src   [[texture(0)]],\n"
"    texture2d<half, access::write> dstY  [[texture(1)]],\n"
"    texture2d<half, access::write> dstUV [[texture(2)]],\n"
"    uint2 gid [[thread_position_in_grid]])\n"
"{\n"
"    uint2 base = gid * 2u;\n"
"    uint w = dstY.get_width();\n"
"    uint h = dstY.get_height();\n"
"    if (base.x >= w || base.y >= h) return;\n"
"    uint x1 = min(base.x + 1u, w - 1u);\n"
"    uint y1 = min(base.y + 1u, h - 1u);\n"
"    half3 c00 = src.read(base).rgb;\n"
"    half3 c10 = src.read(uint2(x1, base.y)).rgb;\n"
"    half3 c01 = src.read(uint2(base.x, y1)).rgb;\n"
"    half3 c11 = src.read(uint2(x1, y1)).rgb;\n"
"    dstY.write(half4(dot(c00, kY) + kOffY, 0, 0, 1), base);\n"
"    dstY.write(half4(dot(c10, kY) + kOffY, 0, 0, 1), uint2(x1, base.y));\n"
"    dstY.write(half4(dot(c01, kY) + kOffY, 0, 0, 1), uint2(base.x, y1));\n"
"    dstY.write(half4(dot(c11, kY) + kOffY, 0, 0, 1), uint2(x1, y1));\n"
"    half3 avg = (c00 + c10 + c01 + c11) * 0.25h;\n"
"    dstUV.write(half4(dot(avg, kU) + kOffUV, dot(avg, kV) + kOffUV, 0, 1), gid);\n"
"}\n"
"kernel void bgra_to_nv12_scale(\n"
"    texture2d<half, access::sample> src   [[texture(0)]],\n"
"    texture2d<half, access::write>  dstY  [[texture(1)]],\n"
"    texture2d<half, access::write>  dstUV [[texture(2)]],\n"
"    uint2 gid [[thread_position_in_grid]])\n"
"{\n"
"    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);\n"
"    uint2 base = gid * 2u;\n"
"    uint w = dstY.get_width();\n"
"    uint h = dstY.get_height();\n"
"    if (base.x >= w || base.y >= h) return;\n"
"    uint x1 = min(base.x + 1u, w - 1u);\n"
"    uint y1 = min(base.y + 1u, h - 1u);\n"
"    float2 inv = float2(1.0f / float(w), 1.0f / float(h));\n"
"    half3 c00 = src.sample(s, (float2(base.x, base.y) + 0.5f) * inv).rgb;\n"
"    half3 c10 = src.sample(s, (float2(x1,     base.y) + 0.5f) * inv).rgb;\n"
"    half3 c01 = src.sample(s, (float2(base.x, y1    ) + 0.5f) * inv).rgb;\n"
"    half3 c11 = src.sample(s, (float2(x1,     y1    ) + 0.5f) * inv).rgb;\n"
"    dstY.write(half4(dot(c00, kY) + kOffY, 0, 0, 1), base);\n"
"    dstY.write(half4(dot(c10, kY) + kOffY, 0, 0, 1), uint2(x1, base.y));\n"
"    dstY.write(half4(dot(c01, kY) + kOffY, 0, 0, 1), uint2(base.x, y1));\n"
"    dstY.write(half4(dot(c11, kY) + kOffY, 0, 0, 1), uint2(x1, y1));\n"
"    half3 avg = (c00 + c10 + c01 + c11) * 0.25h;\n"
"    dstUV.write(half4(dot(avg, kU) + kOffUV, dot(avg, kV) + kOffUV, 0, 1), gid);\n"
"}\n";

static int ensure_metal_init(void) {
    pthread_mutex_lock(&g_metal_lock);
    if (g_metal_state != 0) {
        int r = g_metal_state;
        pthread_mutex_unlock(&g_metal_lock);
        return r == 1;
    }
    @autoreleasepool {
        g_mtl_dev = MTLCreateSystemDefaultDevice();
        if (!g_mtl_dev) {
            logmsg("METAL init failed: no device");
            g_metal_state = -1;
            pthread_mutex_unlock(&g_metal_lock);
            return 0;
        }
        g_mtl_q = [g_mtl_dev newCommandQueue];
        NSError *err = nil;
        id<MTLLibrary> lib = [g_mtl_dev newLibraryWithSource:[NSString stringWithUTF8String:kBgToNv12MetalSrc] options:nil error:&err];
        if (!lib) {
            logmsg("METAL shader compile failed: %s", err ? err.localizedDescription.UTF8String : "?");
            g_metal_state = -1;
            pthread_mutex_unlock(&g_metal_lock);
            return 0;
        }
        g_pso_1to1 = [g_mtl_dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"bgra_to_nv12_1to1"] error:&err];
        g_pso_scale = [g_mtl_dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"bgra_to_nv12_scale"] error:&err];
        if (!g_pso_1to1 || !g_pso_scale) {
            logmsg("METAL pipeline failed: %s", err ? err.localizedDescription.UTF8String : "?");
            g_metal_state = -1;
            pthread_mutex_unlock(&g_metal_lock);
            return 0;
        }
        CVReturn cr = CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, g_mtl_dev, NULL, &g_tex_cache);
        if (cr != kCVReturnSuccess || !g_tex_cache) {
            logmsg("METAL texture cache failed: %d", (int)cr);
            g_metal_state = -1;
            pthread_mutex_unlock(&g_metal_lock);
            return 0;
        }
        g_metal_state = 1;
        logmsg("METAL bgra->420v initialized on %s", g_mtl_dev.name.UTF8String);
    }
    pthread_mutex_unlock(&g_metal_lock);
    return 1;
}

static CVPixelBufferPoolRef make_nv12_pool(int w, int h) {
    int min_cnt = 4;
    OSType pf = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    CFNumberRef nmin = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &min_cnt);
    CFNumberRef nw = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &w);
    CFNumberRef nh = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &h);
    CFNumberRef np = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &pf);
    CFMutableDictionaryRef poolAttrs = CFDictionaryCreateMutable(kCFAllocatorDefault, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDictionarySetValue(poolAttrs, kCVPixelBufferPoolMinimumBufferCountKey, nmin);
    CFMutableDictionaryRef io = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFMutableDictionaryRef pbAttrs = CFDictionaryCreateMutable(kCFAllocatorDefault, 5, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDictionarySetValue(pbAttrs, kCVPixelBufferPixelFormatTypeKey, np);
    CFDictionarySetValue(pbAttrs, kCVPixelBufferWidthKey, nw);
    CFDictionarySetValue(pbAttrs, kCVPixelBufferHeightKey, nh);
    CFDictionarySetValue(pbAttrs, kCVPixelBufferIOSurfacePropertiesKey, io);
    CFDictionarySetValue(pbAttrs, kCVPixelBufferMetalCompatibilityKey, kCFBooleanTrue);
    CVPixelBufferPoolRef pool = NULL;
    CVReturn cr = CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs, pbAttrs, &pool);
    CFRelease(nmin); CFRelease(nw); CFRelease(nh); CFRelease(np);
    CFRelease(poolAttrs); CFRelease(io); CFRelease(pbAttrs);
    if (cr != kCVReturnSuccess) {
        logmsg("NV12 pool create %dx%d failed: %d", w, h, (int)cr);
        return NULL;
    }
    return pool;
}

static CVPixelBufferRef convert_bgra_to_nv12(int idx, CVPixelBufferRef src, int target_w, int target_h, double *out_conv_ms) {
    if (!ensure_metal_init()) return NULL;
    size_t sw = CVPixelBufferGetWidth(src), sh = CVPixelBufferGetHeight(src);
    int dw = (target_w > 0 ? target_w : (int)sw) & ~1;
    int dh = (target_h > 0 ? target_h : (int)sh) & ~1;
    if (dw <= 0 || dh <= 0) return NULL;

    CVPixelBufferPoolRef pool = NULL;
    pthread_mutex_lock(&g_lock);
    SessionRec *r = &g_sessions[idx];
    if (r->nv12_pool && r->pool_w == dw && r->pool_h == dh) {
        pool = r->nv12_pool;
        CFRetain(pool);
    }
    pthread_mutex_unlock(&g_lock);

    if (!pool) {
        CVPixelBufferPoolRef np = make_nv12_pool(dw, dh);
        if (!np) return NULL;
        pthread_mutex_lock(&g_lock);
        r = &g_sessions[idx];
        if (r->nv12_pool) CFRelease(r->nv12_pool);
        r->nv12_pool = np;
        r->pool_w = dw;
        r->pool_h = dh;
        pool = np;
        CFRetain(pool);
        pthread_mutex_unlock(&g_lock);
    }

    CVPixelBufferRef dst = NULL;
    CVReturn cr = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dst);
    CFRelease(pool);
    if (cr != kCVReturnSuccess || !dst) return NULL;

    double t0 = now_ms();
    int ok = 0;
    @autoreleasepool {
        CVMetalTextureRef ts = NULL, ty = NULL, tuv = NULL;
        // Call real_CreateTexFromImage directly so we never recurse into our skip hook!
        CVReturn r1 = real_CreateTexFromImage(kCFAllocatorDefault, g_tex_cache, src, NULL, MTLPixelFormatBGRA8Unorm, sw, sh, 0, &ts);
        CVReturn r2 = real_CreateTexFromImage(kCFAllocatorDefault, g_tex_cache, dst, NULL, MTLPixelFormatR8Unorm, dw, dh, 0, &ty);
        CVReturn r3 = real_CreateTexFromImage(kCFAllocatorDefault, g_tex_cache, dst, NULL, MTLPixelFormatRG8Unorm, dw / 2, dh / 2, 1, &tuv);
        if (r1 == kCVReturnSuccess && r2 == kCVReturnSuccess && r3 == kCVReturnSuccess && ts && ty && tuv) {
            id<MTLComputePipelineState> pso = ((int)sw == dw && (int)sh == dh) ? g_pso_1to1 : g_pso_scale;
            id<MTLCommandBuffer> cb = [g_mtl_q commandBuffer];
            id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
            [enc setComputePipelineState:pso];
            [enc setTexture:CVMetalTextureGetTexture(ts) atIndex:0];
            [enc setTexture:CVMetalTextureGetTexture(ty) atIndex:1];
            [enc setTexture:CVMetalTextureGetTexture(tuv) atIndex:2];
            MTLSize tg = MTLSizeMake(16, 16, 1);
            MTLSize grid = MTLSizeMake((dw / 2 + 15) / 16, (dh / 2 + 15) / 16, 1);
            [enc dispatchThreadgroups:grid threadsPerThreadgroup:tg];
            [enc endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            ok = (cb.status == MTLCommandBufferStatusCompleted);
        }
        if (ts) CFRelease(ts);
        if (ty) CFRelease(ty);
        if (tuv) CFRelease(tuv);
    }
    double dt = now_ms() - t0;
    if (out_conv_ms) *out_conv_ms = dt;
    if (!ok) {
        CFRelease(dst);
        return NULL;
    }
    CVBufferSetAttachment(dst, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(dst, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(dst, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    return dst;
}

static void reset_stats_locked(SessionRec *r, double t) {
    r->stat_start_ms = t;
    r->lat_sum = 0; r->lat_min = 1e9; r->lat_max = 0;
    r->conv_sum = 0; r->conv_max = 0;
    r->stat_frames = 0; r->stat_skipped = 0; r->stat_idr = 0; r->stat_err = 0;
    r->stat_conv = 0; r->stat_pass = 0; r->stat_sck = 0; r->stat_skip_ps = 0; r->stat_drain = 0;
    r->stat_bytes = 0; r->stat_max_frame_bytes = 0;
}

static void save_prop_locked(SessionRec *r, CFStringRef key, CFTypeRef val) {
    if (!r || !key || !val) return;
    for (int k = 0; k < r->saved_prop_cnt; k++) {
        if (r->saved_props[k].key && CFEqual(r->saved_props[k].key, key)) {
            if (r->saved_props[k].val) CFRelease(r->saved_props[k].val);
            CFRetain(val);
            r->saved_props[k].val = val;
            return;
        }
    }
    if (r->saved_prop_cnt < MAX_SAVED_PROPS) {
        CFRetain(key);
        CFRetain(val);
        r->saved_props[r->saved_prop_cnt].key = key;
        r->saved_props[r->saved_prop_cnt].val = val;
        r->saved_prop_cnt++;
    }
}

static void free_session_resources_locked(SessionRec *r) {
    if (!r) return;
    if (r->enc_spec) { CFRelease(r->enc_spec); r->enc_spec = NULL; }
    if (r->src_attrs) { CFRelease(r->src_attrs); r->src_attrs = NULL; }
    for (int k = 0; k < r->saved_prop_cnt; k++) {
        if (r->saved_props[k].key) CFRelease(r->saved_props[k].key);
        if (r->saved_props[k].val) CFRelease(r->saved_props[k].val);
        r->saved_props[k].key = NULL;
        r->saved_props[k].val = NULL;
    }
    r->saved_prop_cnt = 0;
    if (r->nv12_pool) { CFRelease(r->nv12_pool); r->nv12_pool = NULL; }
}

static void remove_session(VTCompressionSessionRef s) {
    if (!s) return;
    int rw = 0, rh = 0;
    pthread_mutex_lock(&g_lock);
    for (int i = 0; i < MAX_SESSIONS; i++) {
        if (g_sessions[i].s == s) {
            rw = g_sessions[i].w; rh = g_sessions[i].h;
            free_session_resources_locked(&g_sessions[i]);
            memset(&g_sessions[i], 0, sizeof(SessionRec));
            if (g_active_slot == i) g_active_slot = -1;
            break;
        }
    }
    recompute_roles_locked();
    pthread_mutex_unlock(&g_lock);
    if (g_sck_enabled && rw > 0 && rh > 0) stop_sck_for_size(rw, rh);
}

static int find_idx_locked(VTCompressionSessionRef s) {
    for (int i = 0; i < MAX_SESSIONS; i++) {
        if (g_sessions[i].s == s) return i;
    }
    return -1;
}

static int find_or_add(VTCompressionSessionRef s) {
    double t = now_ms();
    pthread_mutex_lock(&g_lock);
    int idx = find_idx_locked(s);
    if (idx < 0) {
        for (int i = 0; i < MAX_SESSIONS; i++) {
            if (!g_sessions[i].s) {
                idx = i;
                memset(&g_sessions[idx], 0, sizeof(SessionRec));
                g_sessions[idx].s = s;
                g_sessions[idx].is_primary = 1;
                reset_stats_locked(&g_sessions[idx], t);
                break;
            }
        }
    }
    pthread_mutex_unlock(&g_lock);
    return idx;
}

static int is_keyframe_sb(CMSampleBufferRef sb) {
    CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sb, false);
    if (!atts || CFArrayGetCount(atts) == 0) return 1;
    CFDictionaryRef d = (CFDictionaryRef)CFArrayGetValueAtIndex(atts, 0);
    if (!d) return 1;
    CFBooleanRef not_sync = (CFBooleanRef)CFDictionaryGetValue(d, kCMSampleAttachmentKey_NotSync);
    return !not_sync || !CFBooleanGetValue(not_sync);
}

static int is_forced_keyframe(CFDictionaryRef props) {
    if (!props) return 0;
    CFBooleanRef fk = (CFBooleanRef)CFDictionaryGetValue(props, kVTEncodeFrameOptionKey_ForceKeyFrame);
    return fk && CFBooleanGetValue(fk);
}

static void emit_drop_async(void *ctx) {
    DropTask *dt = (DropTask *)ctx;
    if (dt->cb) dt->cb(dt->orig_ref, dt->frame_ref, noErr, kVTEncodeInfo_FrameDropped, NULL);
    free(dt);
}

static void my_output_cb(void *refcon, void *sourceFrameRefCon, OSStatus status, VTEncodeInfoFlags infoFlags, CMSampleBufferRef sb) {
    int idx = (int)(intptr_t)refcon;
    VTCompressionOutputCallback orig_cb = NULL;
    void *orig_ref = NULL;
    int emit = 0, w = 0, h = 0, is_p = 1, frames = 0, skipped = 0, idr = 0, errs = 0;
    int nconv = 0, npass = 0, nsck = 0, nskp = 0, ndrain = 0;
    double elapsed = 0, avg_lat = 0, min_lat = 0, max_lat = 0, avg_kbps = 0, max_kb = 0, conv_avg = 0, conv_max = 0;
    double t = now_ms();

    if (idx >= 0 && idx < MAX_SESSIONS) {
        pthread_mutex_lock(&g_lock);
        SessionRec *r = &g_sessions[idx];
        orig_cb = r->orig_cb;
        orig_ref = r->orig_ref;
        if (r->s) {
            if (r->in_flight > 0) r->in_flight--;
            if (status != noErr || !sb) {
                r->stat_err++;
            } else {
                CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);
                double lat = -1.0;
                for (int k = 0; k < TS_RING; k++) {
                    if (r->ring[k].used && r->ring[k].val == pts.value && r->ring[k].scale == pts.timescale) {
                        lat = t - r->ring[k].t_ms;
                        r->ring[k].used = 0;
                        break;
                    }
                }
                if (lat >= 0) {
                    r->lat_sum += lat;
                    if (lat < r->lat_min) r->lat_min = lat;
                    if (lat > r->lat_max) r->lat_max = lat;
                    r->ewma_enc_ms = (r->ewma_enc_ms <= 0) ? lat : (0.7 * r->ewma_enc_ms + 0.3 * lat);
                    if (lat > 16.5) r->high_lat_streak++;
                    else if (lat <= 14.0) r->high_lat_streak = 0;
                }
                if (r->drain_active && r->in_flight <= 0) r->drain_active = 0;
                size_t bytes = CMSampleBufferGetTotalSampleSize(sb);
                r->stat_bytes += bytes;
                if ((int64_t)bytes > r->stat_max_frame_bytes) r->stat_max_frame_bytes = (int64_t)bytes;
                if (is_keyframe_sb(sb)) r->stat_idr++;
                r->stat_frames++;
            }
            elapsed = t - r->stat_start_ms;
            if (elapsed >= 5000.0 && (r->stat_frames > 0 || r->stat_skipped > 0 || r->stat_err > 0)) {
                emit = 1;
                w = r->w; h = r->h; is_p = r->is_primary;
                frames = r->stat_frames; skipped = r->stat_skipped; idr = r->stat_idr; errs = r->stat_err;
                nconv = r->stat_conv; npass = r->stat_pass; nsck = r->stat_sck; nskp = r->stat_skip_ps; ndrain = r->stat_drain;
                conv_avg = nconv ? (r->conv_sum / nconv) : 0; conv_max = r->conv_max;
                avg_lat = frames ? (r->lat_sum / frames) : 0;
                min_lat = frames ? r->lat_min : 0;
                max_lat = r->lat_max;
                avg_kbps = (r->stat_bytes * 8.0) / elapsed;
                max_kb = r->stat_max_frame_bytes / 1024.0;
                reset_stats_locked(r, t);
            }
        }
        pthread_mutex_unlock(&g_lock);
    }

    if (emit) {
        logmsg("PURE_ENC %dx%d(%s) %.1fs: frames=%d skipped=%d idr=%d err=%d drain=%d skip_ps=%d sck=%d pass=%d conv=%d(%.2f/%.2fms) enc_ms avg=%.2f min=%.2f max=%.2f avg_kbps=%.0f max_frame_KB=%.1f",
               w, h, is_p ? "F" : "B", elapsed / 1000.0, frames, skipped, idr, errs, ndrain,
               nskp, nsck, npass, nconv, conv_avg, conv_max, avg_lat, min_lat, max_lat, avg_kbps, max_kb);
    }
    if (orig_cb) orig_cb(orig_ref, sourceFrameRefCon, status, infoFlags, sb);
}

// Caller MUST hold g_switch_lock and MUST NOT hold g_lock.
static VTCompressionSessionRef activate_slot_locked_switch(int slot, const char *reason) {
    if (slot < 0 || slot >= MAX_SESSIONS) return NULL;
    double t0 = now_ms();

    VTCompressionSessionRef old_sessions[MAX_SESSIONS];
    int old_cnt = 0;
    int w = 0, h = 0, prop_cnt = 0;
    CMVideoCodecType ct = 0;
    CFDictionaryRef es = NULL, sa = NULL;
    CFAllocatorRef cda = NULL;
    VTCompressionOutputCallback orig_cb = NULL;
    SavedProp props_copy[MAX_SAVED_PROPS];
    memset(props_copy, 0, sizeof(props_copy));

    pthread_mutex_lock(&g_lock);
    if (!g_sessions[slot].s) { pthread_mutex_unlock(&g_lock); return NULL; }
    if (g_sessions[slot].real_s) {
        VTCompressionSessionRef cur = g_sessions[slot].real_s;
        pthread_mutex_unlock(&g_lock);
        return cur;
    }
    for (int k = 0; k < MAX_SESSIONS; k++) {
        if (k != slot && g_sessions[k].real_s) {
            old_sessions[old_cnt++] = g_sessions[k].real_s;
            g_sessions[k].real_s = NULL;
            g_sessions[k].in_flight = 0;
        }
    }
    SessionRec *r = &g_sessions[slot];
    w = r->w; h = r->h; ct = r->codec_type; cda = r->cda; orig_cb = r->orig_cb;
    if (r->enc_spec) { CFRetain(r->enc_spec); es = r->enc_spec; }
    if (r->src_attrs) { CFRetain(r->src_attrs); sa = r->src_attrs; }
    prop_cnt = r->saved_prop_cnt;
    for (int k = 0; k < prop_cnt; k++) {
        props_copy[k].key = r->saved_props[k].key;
        props_copy[k].val = r->saved_props[k].val;
        if (props_copy[k].key) CFRetain(props_copy[k].key);
        if (props_copy[k].val) CFRetain(props_copy[k].val);
    }
    pthread_mutex_unlock(&g_lock);

    // Tear down any previous active HW session BEFORE creating the new one
    // so VTEncoderXPCService keeps strictly ONE live real-time HEVC session.
    for (int k = 0; k < old_cnt; k++) {
        real_Invalidate(old_sessions[k]);
        CFRelease(old_sessions[k]);
    }

    VTCompressionSessionRef new_s = NULL;
    VTCompressionOutputCallback use_cb = orig_cb ? my_output_cb : NULL;
    void *use_ref = orig_cb ? (void *)(intptr_t)slot : NULL;
    OSStatus st = real_Create(NULL, w, h, ct, es, sa, cda, use_cb, use_ref, &new_s);
    if (st == noErr && new_s) {
        for (int k = 0; k < prop_cnt; k++) {
            if (props_copy[k].key && props_copy[k].val) {
                real_SetProperty(new_s, props_copy[k].key, props_copy[k].val);
            }
        }
        apply_fix(new_s, w, h, 1);
        real_Prepare(new_s);

        pthread_mutex_lock(&g_lock);
        if (g_sessions[slot].s) {
            g_sessions[slot].real_s = new_s;
            g_sessions[slot].fixed = 1;
            g_sessions[slot].in_flight = 0;
            g_sessions[slot].ewma_enc_ms = 0;
            g_sessions[slot].high_lat_streak = 0;
            g_sessions[slot].drain_active = 0;
            g_active_slot = slot;
            g_last_switch_ms = now_ms();
        } else {
            pthread_mutex_unlock(&g_lock);
            real_Invalidate(new_s);
            CFRelease(new_s);
            new_s = NULL;
            pthread_mutex_lock(&g_lock);
        }
        pthread_mutex_unlock(&g_lock);
        logmsg("SINGLE_VT SWITCH -> slot %d (%dx%d, %s) recreate=%.1fms (props=%d, old_closed=%d)",
               slot, w, h, reason ? reason : "?", now_ms() - t0, prop_cnt, old_cnt);
    } else {
        logmsg("SINGLE_VT CREATE FAILED slot %d (%dx%d) st=%d", slot, w, h, (int)st);
    }

    for (int k = 0; k < prop_cnt; k++) {
        if (props_copy[k].key) CFRelease(props_copy[k].key);
        if (props_copy[k].val) CFRelease(props_copy[k].val);
    }
    if (es) CFRelease(es);
    if (sa) CFRelease(sa);
    return new_s;
}

static OSStatus my_Create(CFAllocatorRef a, int32_t w, int32_t h, CMVideoCodecType ct,
                          CFDictionaryRef es, CFDictionaryRef sa, CFAllocatorRef cda,
                          VTCompressionOutputCallback cb, void *ref, VTCompressionSessionRef *out) {
    suppress_ps_debug_logs();
    int slot = -1;
    pthread_mutex_lock(&g_lock);
    for (int i = 0; i < MAX_SESSIONS; i++) {
        if (!g_sessions[i].s) { slot = i; break; }
    }
    if (slot >= 0) {
        memset(&g_sessions[slot], 0, sizeof(SessionRec));
        g_sessions[slot].s = (VTCompressionSessionRef)(intptr_t)(slot + 1);
        g_sessions[slot].codec_type = ct;
        g_sessions[slot].cda = cda;
        if (es) g_sessions[slot].enc_spec = CFDictionaryCreateCopy(kCFAllocatorDefault, es);
        if (sa) g_sessions[slot].src_attrs = CFDictionaryCreateCopy(kCFAllocatorDefault, sa);
        g_sessions[slot].orig_cb = cb;
        g_sessions[slot].orig_ref = ref;
        g_sessions[slot].w = w;
        g_sessions[slot].h = h;
        g_sessions[slot].pixels = (int64_t)w * (int64_t)h;
        reset_stats_locked(&g_sessions[slot], now_ms());
    }
    pthread_mutex_unlock(&g_lock);

    OSStatus st;
    if (g_single_vt && g_enabled && slot >= 0 && cb) {
        // Return an un-prepared 64x64 dummy handle so ps_server holds a real CFTypeRef
        // while we manage strictly ONE live HW real_s across all displays.
        st = real_Create(a, 64, 64, ct, NULL, NULL, NULL, cb, ref, out);
    } else {
        VTCompressionOutputCallback use_cb = (slot >= 0 && cb) ? my_output_cb : cb;
        void *use_ref = (slot >= 0 && cb) ? (void*)(intptr_t)slot : ref;
        st = real_Create(a, w, h, ct, es, sa, cda, use_cb, use_ref, out);
    }

    if (st == noErr && out && *out) {
        int role_p = 1;
        int should_activate = 0;
        pthread_mutex_lock(&g_lock);
        for (int i = 0; i < MAX_SESSIONS; i++) {
            if (i != slot && g_sessions[i].s == *out) {
                free_session_resources_locked(&g_sessions[i]);
                memset(&g_sessions[i], 0, sizeof(SessionRec));
            }
        }
        if (slot >= 0) {
            g_sessions[slot].s = *out;
            g_sessions[slot].fixed = 0;
            recompute_roles_locked();
            role_p = g_sessions[slot].is_primary;
            if (g_single_vt && g_enabled && cb && g_active_slot < 0) should_activate = 1;
        }
        pthread_mutex_unlock(&g_lock);
        char fc[5]; fmt_fourcc((OSType)ct, fc);
        logmsg("CREATE %dx%d codec=%s -> %p (slot %d, role=%s, single_vt=%d)",
               w, h, fc, (void*)*out, slot, role_p ? "PRIMARY" : "SECONDARY", (g_single_vt && g_enabled && cb) ? 1 : 0);
        if (should_activate) {
            pthread_mutex_lock(&g_switch_lock);
            activate_slot_locked_switch(slot, "initial");
            pthread_mutex_unlock(&g_switch_lock);
        }
        if (g_sck_enabled && g_sck_preflight) ensure_sck_for_size(w, h);
    } else if (slot >= 0) {
        pthread_mutex_lock(&g_lock);
        free_session_resources_locked(&g_sessions[slot]);
        memset(&g_sessions[slot], 0, sizeof(SessionRec));
        recompute_roles_locked();
        pthread_mutex_unlock(&g_lock);
        logmsg("CREATE %dx%d failed st=%d", w, h, (int)st);
    }
    return st;
}

static void noop_barrier(void *ctx) { (void)ctx; }

static void my_Invalidate(VTCompressionSessionRef s) {
    if (g_verbose) logmsg("INVALIDATE %p", (void*)s);
    if (g_single_vt) {
        VTCompressionSessionRef old_real = NULL;
        pthread_mutex_lock(&g_switch_lock);
        pthread_mutex_lock(&g_lock);
        int idx = find_idx_locked(s);
        if (idx >= 0 && g_sessions[idx].real_s) {
            old_real = g_sessions[idx].real_s;
            g_sessions[idx].real_s = NULL;
            g_sessions[idx].in_flight = 0;
            if (g_active_slot == idx) g_active_slot = -1;
        }
        pthread_mutex_unlock(&g_lock);
        if (old_real) {
            real_Invalidate(old_real);
            CFRelease(old_real);
        }
        pthread_mutex_unlock(&g_switch_lock);
    }
    real_Invalidate(s);
    if (g_drop_q) dispatch_sync_f(g_drop_q, NULL, noop_barrier);
    remove_session(s);
}

static void my_Prepare(VTCompressionSessionRef s) {
    int i = find_or_add(s);
    int need = 0, w = 0, h = 0, is_p = 1;
    VTCompressionSessionRef target = s;
    if (i >= 0) {
        pthread_mutex_lock(&g_lock);
        g_sessions[i].prepared = 1;
        if (g_single_vt && g_enabled) {
            target = g_sessions[i].real_s;
        }
        if (target && !g_sessions[i].fixed) {
            g_sessions[i].fixed = 1;
            w = g_sessions[i].w; h = g_sessions[i].h; is_p = g_sessions[i].is_primary;
            need = 1;
        }
        pthread_mutex_unlock(&g_lock);
    }
    if (!target) return;
    if (need) apply_fix(target, w, h, is_p);
    real_Prepare(target);
}

static int session_is_busy_locked(const SessionRec *r, double t) {
    int cnt = 0;
    for (int j = 0; j < BUSY_HIST; j++) {
        if (r->submit_hist[j] > 0 && (t - r->submit_hist[j]) <= BUSY_WINDOW_MS) cnt++;
    }
    return cnt >= BUSY_MIN_FRAMES;
}

static OSStatus my_EncodeFrame(VTCompressionSessionRef s, CVImageBufferRef img, CMTime pts, CMTime dur,
                               CFDictionaryRef props, void *ref, VTEncodeInfoFlags *flags) {
    int i = find_or_add(s);
    int need = 0, w = 0, h = 0, is_p = 1, log_pf = 0, skip = 0;
    VTCompressionOutputCallback orig_cb = NULL;
    void *orig_ref = NULL;
    double t = now_ms();

    if (g_enabled) update_focus_by_cursor(t);

    if (g_enabled && g_single_vt) {
        pthread_mutex_lock(&g_switch_lock);
        int do_skip = 0, want_activate = 0;
        const char *act_reason = "focus";
        pthread_mutex_lock(&g_lock);
        if (i >= 0 && g_sessions[i].s == s) {
            SessionRec *r = &g_sessions[i];
            w = r->w; h = r->h; is_p = r->is_primary;
            double other_last = 0;
            for (int k = 0; k < MAX_SESSIONS; k++) {
                if (g_sessions[k].s && k != i && g_sessions[k].last_submit_ms > other_last) {
                    other_last = g_sessions[k].last_submit_ms;
                }
            }
            if (!r->is_primary) {
                if (r->ever_encoded == 0 && (other_last <= 0 || (t - other_last) > 120.0)) {
                    // One-time initial paint of secondary monitor when primary is calm
                    want_activate = (r->real_s == NULL);
                    act_reason = "initial_paint";
                } else {
                    do_skip = 1;
                }
            } else {
                if (r->real_s == NULL) {
                    if (g_active_slot < 0 || g_single_debounce_ms <= 0 ||
                        (t - g_last_focus_switch_ms) >= (double)g_single_debounce_ms) {
                        want_activate = 1;
                        act_reason = "focus";
                    } else {
                        do_skip = 1;
                    }
                } else if (g_drain_enabled && !is_forced_keyframe(props)) {
                    // Break VideoToolbox 2-frame pipeline queue latch (e.g. 4K stuck at 20.6ms / in_flight=1.6)
                    if (r->drain_active) {
                        if (r->in_flight <= 0 || (t - r->last_drain_ms) > 60.0) {
                            r->drain_active = 0;
                        } else {
                            do_skip = 1;
                        }
                    } else if ((t - r->last_drain_ms) >= (double)g_drain_cooldown_ms &&
                               ((r->in_flight >= 2 && r->ewma_enc_ms > 17.5) ||
                                (r->in_flight >= 1 && r->high_lat_streak >= 6))) {
                        r->drain_active = 1;
                        r->last_drain_ms = t;
                        r->high_lat_streak = 0;
                        r->stat_drain++;
                        do_skip = 1;
                    }
                }
            }
            if (do_skip && r->orig_cb) {
                r->stat_skipped++;
                orig_cb = r->orig_cb;
                orig_ref = r->orig_ref;
            }
        }
        pthread_mutex_unlock(&g_lock);

        if (do_skip) {
            pthread_mutex_unlock(&g_switch_lock);
            CVPixelBufferRef real_src_drop = NULL;
            if (g_skip_ps_metal && g_nv12 && img) real_src_drop = take_real_src(img);
            if (real_src_drop) CVPixelBufferRelease(real_src_drop);
            if (flags) *flags = kVTEncodeInfo_FrameDropped;
            DropTask *dt = (DropTask *)malloc(sizeof(DropTask));
            if (dt && g_drop_q) {
                dt->cb = orig_cb; dt->orig_ref = orig_ref; dt->frame_ref = ref;
                dispatch_async_f(g_drop_q, dt, emit_drop_async);
            } else {
                if (dt) free(dt);
                if (orig_cb) orig_cb(orig_ref, ref, noErr, kVTEncodeInfo_FrameDropped, NULL);
            }
            return noErr;
        }

        VTCompressionSessionRef target_s = NULL;
        if (want_activate) {
            target_s = activate_slot_locked_switch(i, act_reason);
        } else {
            pthread_mutex_lock(&g_lock);
            if (i >= 0 && g_sessions[i].s == s) target_s = g_sessions[i].real_s;
            pthread_mutex_unlock(&g_lock);
        }
        if (!target_s) {
            pthread_mutex_unlock(&g_switch_lock);
            if (flags) *flags = kVTEncodeInfo_FrameDropped;
            return noErr;
        }

        // Update stats & timestamps
        pthread_mutex_lock(&g_lock);
        if (i >= 0 && g_sessions[i].s == s) {
            SessionRec *r = &g_sessions[i];
            if (!r->logged_pixfmt && img) { r->logged_pixfmt = 1; log_pf = 1; }
            r->last_submit_ms = t;
            r->submit_hist[r->submit_hpos] = t;
            r->submit_hpos = (r->submit_hpos + 1) % BUSY_HIST;
            r->in_flight++;
            TsEntry *e = &r->ring[r->ring_pos];
            r->ring_pos = (r->ring_pos + 1) % TS_RING;
            e->val = pts.value; e->scale = pts.timescale; e->t_ms = t; e->used = 1;
        }
        pthread_mutex_unlock(&g_lock);

        CVPixelBufferRef real_src = NULL;
        if (g_skip_ps_metal && g_nv12 && img) {
            real_src = take_real_src(img);
            if (real_src && i >= 0) {
                pthread_mutex_lock(&g_lock);
                if (g_sessions[i].s == s) g_sessions[i].stat_skip_ps++;
                pthread_mutex_unlock(&g_lock);
            }
        }
        CVImageBufferRef effective_src = real_src ? real_src : img;
        if (log_pf && effective_src) {
            OSType pf = CVPixelBufferGetPixelFormatType(effective_src);
            size_t iw = CVPixelBufferGetWidth(effective_src), ih = CVPixelBufferGetHeight(effective_src);
            IOSurfaceRef surf = CVPixelBufferGetIOSurface(effective_src);
            char fcs[5]; fmt_fourcc(pf, fcs);
            logmsg("INPUT_FMT session=%p %dx%d buf=%zux%zu pixfmt=%s(0x%08x) iosurface=%d skip_ps=%d",
                   (void*)s, w, h, iw, ih, fcs, (unsigned)pf, surf ? 1 : 0, real_src ? 1 : 0);
        }

        CVImageBufferRef send_img = effective_src;
        CVPixelBufferRef sck_owned = NULL, nv12_owned = NULL;
        if (g_sck_enabled && g_sck_preflight && i >= 0 && w > 0 && h > 0) {
            sck_owned = acquire_sck_frame(w, h);
            if (sck_owned) {
                send_img = sck_owned;
                double t_now = now_ms();
                pthread_mutex_lock(&g_lock);
                SessionRec *rc = &g_sessions[i];
                if (rc->s == s) {
                    rc->stat_sck++;
                    for (int k = 0; k < TS_RING; k++) {
                        if (rc->ring[k].used && rc->ring[k].val == pts.value && rc->ring[k].scale == pts.timescale) {
                            rc->ring[k].t_ms = t_now; break;
                        }
                    }
                }
                pthread_mutex_unlock(&g_lock);
            }
        }
        if (!sck_owned && g_nv12 && i >= 0 && effective_src) {
            OSType pf = CVPixelBufferGetPixelFormatType(effective_src);
            int sw = (int)CVPixelBufferGetWidth(effective_src), sh = (int)CVPixelBufferGetHeight(effective_src);
            if (pf == kCVPixelFormatType_32BGRA) {
                double cms = 0;
                nv12_owned = convert_bgra_to_nv12(i, effective_src, w, h, &cms);
                if (nv12_owned) {
                    send_img = nv12_owned;
                    double t_after = now_ms();
                    pthread_mutex_lock(&g_lock);
                    SessionRec *rc = &g_sessions[i];
                    if (rc->s == s) {
                        rc->stat_conv++; rc->conv_sum += cms;
                        if (cms > rc->conv_max) rc->conv_max = cms;
                        for (int k = 0; k < TS_RING; k++) {
                            if (rc->ring[k].used && rc->ring[k].val == pts.value && rc->ring[k].scale == pts.timescale) {
                                rc->ring[k].t_ms = t_after; break;
                            }
                        }
                    }
                    pthread_mutex_unlock(&g_lock);
                }
            } else if (pf == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange && sw == w && sh == h) {
                pthread_mutex_lock(&g_lock);
                if (g_sessions[i].s == s) g_sessions[i].stat_pass++;
                pthread_mutex_unlock(&g_lock);
            }
        }

        OSStatus st = real_EncodeFrame(target_s, send_img, pts, dur, props, ref, flags);
        if (nv12_owned) CFRelease(nv12_owned);
        if (sck_owned) CVPixelBufferRelease(sck_owned);
        if (real_src) CVPixelBufferRelease(real_src);
        pthread_mutex_lock(&g_lock);
        if (i >= 0 && g_sessions[i].s == s) {
            if (st == noErr) g_sessions[i].ever_encoded = 1;
            else if (g_sessions[i].in_flight > 0) g_sessions[i].in_flight--;
        }
        pthread_mutex_unlock(&g_lock);
        pthread_mutex_unlock(&g_switch_lock);
        return st;
    }

    if (i >= 0) {
        int force_kf = is_forced_keyframe(props);
        pthread_mutex_lock(&g_lock);
        SessionRec *r = &g_sessions[i];
        if (!r->fixed) {
            r->fixed = 1;
            w = r->w; h = r->h; is_p = r->is_primary;
            need = 1;
        }
        w = r->w; h = r->h;
        if (!r->logged_pixfmt && img) { r->logged_pixfmt = 1; log_pf = 1; }

        // Strict non-overlapping dual-screen arbitration (v5.1):
        // Prevents BOTH displays from hitting VTEncoderXPCService concurrently and
        // triggering Apple's permanent slow-gear lock (4K min: 10.3ms -> 13.5ms).
        if (g_enabled && !force_kf && r->orig_cb) {
            int primary_active = 0;
            int other_inflight = 0;
            double other_last_submit = 0;
            for (int k = 0; k < MAX_SESSIONS; k++) {
                if (!g_sessions[k].s || k == i) continue;
                int fresh_inflight = (g_sessions[k].in_flight > 0 &&
                                      g_sessions[k].last_submit_ms > 0 &&
                                      (t - g_sessions[k].last_submit_ms) <= 200.0);
                if (fresh_inflight) {
                    other_inflight = 1;
                    if (g_sessions[k].last_submit_ms > other_last_submit)
                        other_last_submit = g_sessions[k].last_submit_ms;
                }
                if (g_sessions[k].is_primary) {
                    if (fresh_inflight) primary_active = 1;
                    else if (g_bg_busy_win_ms > 0 && g_sessions[k].last_submit_ms > 0 &&
                             (t - g_sessions[k].last_submit_ms) <= (double)g_bg_busy_win_ms) {
                        primary_active = 1;
                    } else if (session_is_busy_locked(&g_sessions[k], t)) {
                        primary_active = 1;
                    }
                }
            }
            if (!r->is_primary) {
                if (primary_active) {
                    if (g_bg_strict_drop && g_sec_busy_fps == 0) {
                        skip = 1;
                    } else if (other_inflight) {
                        skip = 1;
                    } else if (g_sec_busy_fps > 0) {
                        double min_gap_ms = 1000.0 / (double)g_sec_busy_fps;
                        if (r->last_submit_ms > 0 && (t - r->last_submit_ms) < min_gap_ms) skip = 1;
                    }
                } else if (g_sec_max_fps > 0) {
                    double min_gap_ms = 1000.0 / (double)g_sec_max_fps;
                    if (r->last_submit_ms > 0 && (t - r->last_submit_ms) < min_gap_ms) skip = 1;
                }
            } else if (other_inflight &&
                       ((t - g_last_focus_switch_ms) <= 120.0 || (t - other_last_submit) <= 120.0)) {
                // During focus handoff or wake-up from idle, wait for the other screen's in-flight frame to finish.
                skip = 1;
            }
            if (skip) {
                r->stat_skipped++;
                orig_cb = r->orig_cb;
                orig_ref = r->orig_ref;
            }
        }

        if (!skip) {
            r->last_submit_ms = t;
            r->submit_hist[r->submit_hpos] = t;
            r->submit_hpos = (r->submit_hpos + 1) % BUSY_HIST;
            r->in_flight++;
            TsEntry *e = &r->ring[r->ring_pos];
            r->ring_pos = (r->ring_pos + 1) % TS_RING;
            e->val = pts.value;
            e->scale = pts.timescale;
            e->t_ms = t;
            e->used = 1;
        }
        pthread_mutex_unlock(&g_lock);
    }

    // Pop real_src if we skipped ps_server's 37MB VideoProcessMacOS Metal pass
    CVPixelBufferRef real_src = NULL;
    if (g_enabled && g_skip_ps_metal && g_nv12 && img) {
        real_src = take_real_src(img);
        if (real_src && i >= 0) {
            pthread_mutex_lock(&g_lock);
            if (g_sessions[i].s == s) g_sessions[i].stat_skip_ps++;
            pthread_mutex_unlock(&g_lock);
        }
    }
    CVImageBufferRef effective_src = real_src ? real_src : img;

    if (log_pf && effective_src) {
        OSType pf = CVPixelBufferGetPixelFormatType(effective_src);
        size_t iw = CVPixelBufferGetWidth(effective_src), ih = CVPixelBufferGetHeight(effective_src);
        IOSurfaceRef surf = CVPixelBufferGetIOSurface(effective_src);
        char fcs[5]; fmt_fourcc(pf, fcs);
        logmsg("INPUT_FMT session=%p %dx%d buf=%zux%zu pixfmt=%s(0x%08x) iosurface=%d skip_ps=%d",
               (void*)s, w, h, iw, ih, fcs, (unsigned)pf, surf ? 1 : 0, real_src ? 1 : 0);
    }
    if (need) apply_fix(s, w, h, is_p);

    if (skip) {
        if (real_src) CVPixelBufferRelease(real_src);
        if (flags) *flags = kVTEncodeInfo_FrameDropped;
        DropTask *dt = (DropTask *)malloc(sizeof(DropTask));
        if (dt && g_drop_q) {
            dt->cb = orig_cb; dt->orig_ref = orig_ref; dt->frame_ref = ref;
            dispatch_async_f(g_drop_q, dt, emit_drop_async);
        } else {
            if (dt) free(dt);
            if (orig_cb) orig_cb(orig_ref, ref, noErr, kVTEncodeInfo_FrameDropped, NULL);
        }
        return noErr;
    }

    CVImageBufferRef send_img = effective_src;
    CVPixelBufferRef sck_owned = NULL;
    CVPixelBufferRef nv12_owned = NULL;

    // 1) Highest priority: native zero-copy ScreenCaptureKit 420v frame (0 Metal passes!)
    if (g_enabled && g_sck_enabled && g_sck_preflight && i >= 0 && w > 0 && h > 0) {
        sck_owned = acquire_sck_frame(w, h);
        if (sck_owned) {
            send_img = sck_owned;
            double t_now = now_ms();
            pthread_mutex_lock(&g_lock);
            SessionRec *rc = &g_sessions[i];
            if (rc->s == s) {
                rc->stat_sck++;
                for (int k = 0; k < TS_RING; k++) {
                    if (rc->ring[k].used && rc->ring[k].val == pts.value && rc->ring[k].scale == pts.timescale) {
                        rc->ring[k].t_ms = t_now;
                        break;
                    }
                }
            }
            pthread_mutex_unlock(&g_lock);
        }
    }

    // 2) Fallback / default: convert real_src BGRA -> 420v via Metal (0.48 ms) or passthrough 420v (0 ms)
    if (!sck_owned && g_enabled && g_nv12 && i >= 0 && effective_src) {
        OSType pf = CVPixelBufferGetPixelFormatType(effective_src);
        int sw = (int)CVPixelBufferGetWidth(effective_src), sh = (int)CVPixelBufferGetHeight(effective_src);
        if (pf == kCVPixelFormatType_32BGRA) {
            double cms = 0;
            nv12_owned = convert_bgra_to_nv12(i, effective_src, w, h, &cms);
            if (nv12_owned) {
                send_img = nv12_owned;
                double t_after = now_ms();
                pthread_mutex_lock(&g_lock);
                SessionRec *rc = &g_sessions[i];
                if (rc->s == s) {
                    rc->stat_conv++;
                    rc->conv_sum += cms;
                    if (cms > rc->conv_max) rc->conv_max = cms;
                    for (int k = 0; k < TS_RING; k++) {
                        if (rc->ring[k].used && rc->ring[k].val == pts.value && rc->ring[k].scale == pts.timescale) {
                            rc->ring[k].t_ms = t_after;
                            break;
                        }
                    }
                }
                pthread_mutex_unlock(&g_lock);
            }
        } else if (pf == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange && sw == w && sh == h) {
            pthread_mutex_lock(&g_lock);
            if (g_sessions[i].s == s) g_sessions[i].stat_pass++;
            pthread_mutex_unlock(&g_lock);
        }
    }

    OSStatus st = real_EncodeFrame(s, send_img, pts, dur, props, ref, flags);
    if (nv12_owned) CFRelease(nv12_owned);
    if (sck_owned) CVPixelBufferRelease(sck_owned);
    if (real_src) CVPixelBufferRelease(real_src);
    if (st != noErr && i >= 0) {
        pthread_mutex_lock(&g_lock);
        if (g_sessions[i].s == s && g_sessions[i].in_flight > 0) g_sessions[i].in_flight--;
        pthread_mutex_unlock(&g_lock);
    }
    return st;
}

static OSStatus my_SetProperty(CFTypeRef s, CFStringRef key, CFTypeRef val) {
    char kbuf[128] = "?", vbuf[160] = "?";
    if (key) CFStringGetCString(key, kbuf, sizeof(kbuf), kCFStringEncodingUTF8);
    fmt_cf(val, vbuf, sizeof(vbuf));

    int is_large = 1;
    pthread_mutex_lock(&g_lock);
    int idx0 = find_idx_locked((VTCompressionSessionRef)s);
    if (idx0 >= 0 && g_sessions[idx0].pixels > 0) is_large = (g_sessions[idx0].pixels >= 7000000LL);
    pthread_mutex_unlock(&g_lock);

    int avg_cap  = is_large ? g_max_avg_kbps  : g_sec_avg_kbps;
    int peak_cap = is_large ? g_max_peak_kbps : g_sec_peak_kbps;
    int is_p = is_large;

    CFTypeRef use_val = val;
    CFTypeRef owned = NULL;
    int clamped = 0;

    if (g_enabled && key && val) {
        if (avg_cap > 0 && CFEqual(key, kVTCompressionPropertyKey_AverageBitRate) && CFGetTypeID(val) == CFNumberGetTypeID()) {
            int64_t bps = 0;
            CFNumberGetValue((CFNumberRef)val, kCFNumberSInt64Type, &bps);
            int64_t cap = (int64_t)avg_cap * 1000LL;
            if (bps > cap) {
                int cap32 = (int)cap;
                owned = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &cap32);
                use_val = owned; clamped = 1;
            }
        } else if (peak_cap > 0 && CFEqual(key, kVTCompressionPropertyKey_DataRateLimits) && CFGetTypeID(val) == CFArrayGetTypeID()) {
            CFArrayRef arr = (CFArrayRef)val;
            if (CFArrayGetCount(arr) >= 2) {
                double bytes = 0, secs = 0;
                CFNumberGetValue((CFNumberRef)CFArrayGetValueAtIndex(arr, 0), kCFNumberDoubleType, &bytes);
                CFNumberGetValue((CFNumberRef)CFArrayGetValueAtIndex(arr, 1), kCFNumberDoubleType, &secs);
                double max_bps = (double)peak_cap * 1000.0;
                if (secs > 0 && (bytes * 8.0 / secs) > max_bps) {
                    int new_bytes = (int)(max_bps * secs / 8.0);
                    CFNumberRef nb = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &new_bytes);
                    CFNumberRef ns = CFNumberCreate(kCFAllocatorDefault, kCFNumberDoubleType, &secs);
                    const void *items[2] = { nb, ns };
                    owned = CFArrayCreate(kCFAllocatorDefault, items, 2, &kCFTypeArrayCallBacks);
                    CFRelease(nb); CFRelease(ns);
                    use_val = owned; clamped = 1;
                }
            }
        } else if (g_min_gop > 0 && CFEqual(key, kVTCompressionPropertyKey_MaxKeyFrameInterval) && CFGetTypeID(val) == CFNumberGetTypeID()) {
            int gop = 0;
            CFNumberGetValue((CFNumberRef)val, kCFNumberIntType, &gop);
            if (gop > 0 && gop < g_min_gop) {
                owned = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &g_min_gop);
                use_val = owned; clamped = 1;
            }
        } else if (g_force_rt_off && CFEqual(key, kVTCompressionPropertyKey_RealTime)) {
            if (val != kCFBooleanFalse) {
                use_val = kCFBooleanFalse; clamped = 1;
            }
        } else if (g_nv12 && CFEqual(key, kVTCompressionPropertyKey_ColorPrimaries)) {
            use_val = kCVImageBufferColorPrimaries_ITU_R_709_2; clamped = 1;
        } else if (g_nv12 && CFEqual(key, kVTCompressionPropertyKey_TransferFunction)) {
            use_val = kCVImageBufferTransferFunction_ITU_R_709_2; clamped = 1;
        } else if (g_nv12 && CFEqual(key, kVTCompressionPropertyKey_YCbCrMatrix)) {
            use_val = kCVImageBufferYCbCrMatrix_ITU_R_709_2;
        }
    }

    OSStatus e = noErr;
    VTCompressionSessionRef target = (VTCompressionSessionRef)s;
    if (g_enabled && g_single_vt) {
        pthread_mutex_lock(&g_switch_lock);
        pthread_mutex_lock(&g_lock);
        int idx_sv = find_idx_locked((VTCompressionSessionRef)s);
        if (idx_sv >= 0) {
            save_prop_locked(&g_sessions[idx_sv], key, use_val);
            target = g_sessions[idx_sv].real_s; // NULL if parked
        }
        pthread_mutex_unlock(&g_lock);
        if (target) e = real_SetProperty(target, key, use_val);
        pthread_mutex_unlock(&g_switch_lock);
    } else {
        e = real_SetProperty(s, key, use_val);
    }

    int should_log = 0;
    if (g_verbose) {
        pthread_mutex_lock(&g_lock);
        int idx = find_idx_locked((VTCompressionSessionRef)s);
        if (idx >= 0) {
            if (clamped) { if (g_sessions[idx].clamp_logs < 6) { g_sessions[idx].clamp_logs++; should_log = 1; } }
            else { if (g_sessions[idx].prop_logs < 24) { g_sessions[idx].prop_logs++; should_log = 1; } }
        } else should_log = 1;
        pthread_mutex_unlock(&g_lock);
    }
    if (should_log) {
        if (clamped) {
            char nvbuf[160]; fmt_cf(use_val, nvbuf, sizeof(nvbuf));
            logmsg("CLAMP %p(%s) %s: %s -> %s (status=%d)", (void*)s, is_p ? "P" : "S", kbuf, vbuf, nvbuf, (int)e);
        } else {
            logmsg("SET   %p(%s) %s = %s (status=%d)", (void*)s, is_p ? "P" : "S", kbuf, vbuf, (int)e);
        }
    }
    if (owned) CFRelease(owned);
    return e;
}

#define DYLD_INTERPOSE(_replacement, _replacee) \
    __attribute__((used)) static struct { const void *replacement; const void *replacee; } \
    _interpose_##_replacee __attribute__((section("__DATA,__interpose"))) = \
    { (const void*)(unsigned long)&_replacement, (const void*)(unsigned long)&_replacee };

static OSStatus my_CopyProperty(CFTypeRef s, CFStringRef key, CFAllocatorRef alloc, void *outVal) {
    if (g_enabled && g_single_vt) {
        pthread_mutex_lock(&g_switch_lock);
        CFTypeRef target = s;
        pthread_mutex_lock(&g_lock);
        int idx = find_idx_locked((VTCompressionSessionRef)s);
        if (idx >= 0 && g_sessions[idx].real_s) target = g_sessions[idx].real_s;
        pthread_mutex_unlock(&g_lock);
        OSStatus st = real_CopyProperty(target, key, alloc, outVal);
        pthread_mutex_unlock(&g_switch_lock);
        return st;
    }
    return real_CopyProperty(s, key, alloc, outVal);
}

static OSStatus my_CopySupportedProps(CFTypeRef s, CFDictionaryRef *outDict) {
    if (g_enabled && g_single_vt) {
        pthread_mutex_lock(&g_switch_lock);
        CFTypeRef target = s;
        pthread_mutex_lock(&g_lock);
        int idx = find_idx_locked((VTCompressionSessionRef)s);
        if (idx >= 0 && g_sessions[idx].real_s) target = g_sessions[idx].real_s;
        pthread_mutex_unlock(&g_lock);
        OSStatus st = real_CopySupportedProps(target, outDict);
        pthread_mutex_unlock(&g_switch_lock);
        return st;
    }
    return real_CopySupportedProps(s, outDict);
}

DYLD_INTERPOSE(my_Create, VTCompressionSessionCreate)
DYLD_INTERPOSE(my_Prepare, VTCompressionSessionPrepareToEncodeFrames)
DYLD_INTERPOSE(my_EncodeFrame, VTCompressionSessionEncodeFrame)
DYLD_INTERPOSE(my_Invalidate, VTCompressionSessionInvalidate)
DYLD_INTERPOSE(my_SetProperty, VTSessionSetProperty)
DYLD_INTERPOSE(my_CopyProperty, VTSessionCopyProperty)
DYLD_INTERPOSE(my_CopySupportedProps, VTSessionCopySupportedPropertyDictionary)
DYLD_INTERPOSE(my_CreateTexFromImage, CVMetalTextureCacheCreateTextureFromImage)

__attribute__((constructor)) static void init_hook(void) {
    g_enabled       = getenv("PICOFIX_DISABLE") == NULL;
    g_verbose       = getenv("PICOFIX_VERBOSE") != NULL;
    g_nv12          = env_int("PICOFIX_NV12", 1);
    g_skip_ps_metal = env_int("PICOFIX_SKIP_PS_METAL", 1);
    g_single_vt     = env_int("PICOFIX_SINGLE_VT", 1);
    g_single_debounce_ms = env_int("PICOFIX_SINGLE_DEBOUNCE_MS", 80);
    g_drain_enabled = env_int("PICOFIX_DRAIN", 0);
    g_drain_cooldown_ms = env_int("PICOFIX_DRAIN_COOLDOWN_MS", 500);
    g_force_rt_off  = env_int("PICOFIX_REALTIME", 0) ? 0 : 1;
    g_me_mode       = env_int("PICOFIX_ME_MODE", 0);
    g_sck_enabled   = env_int("PICOFIX_SCK", 0);
    g_sck_fps       = env_int("PICOFIX_SCK_FPS", 90);
    g_sck_cursor    = env_int("PICOFIX_SCK_CURSOR", 0);
    g_sck_depth     = env_int("PICOFIX_SCK_DEPTH", 3);
    g_max_rt_fps    = env_int("PICOFIX_MAX_RT_FPS", 90);
    g_disable_saqp  = env_int("PICOFIX_DISABLE_SAQP", 1);
    g_max_avg_kbps  = env_int("PICOFIX_MAX_AVG_KBPS", 60000);
    g_max_peak_kbps = env_int("PICOFIX_MAX_PEAK_KBPS", 90000);
    g_sec_max_fps   = env_int("PICOFIX_BG_MAX_FPS", env_int("PICOFIX_SEC_MAX_FPS", 0));
    g_sec_busy_fps  = env_int("PICOFIX_BG_BUSY_FPS", env_int("PICOFIX_SEC_BUSY_FPS", 0));
    g_bg_busy_win_ms = env_int("PICOFIX_BG_BUSY_WIN_MS", 400);
    g_bg_strict_drop = env_int("PICOFIX_BG_STRICT_DROP", 1);
    g_sec_avg_kbps  = env_int("PICOFIX_SEC_AVG_KBPS", 30000);
    g_sec_peak_kbps = env_int("PICOFIX_SEC_PEAK_KBPS", 45000);
    g_min_gop       = env_int("PICOFIX_MIN_GOP", 450);
    g_log_level     = env_int("PICOFIX_LOG_LEVEL", 1);
    g_sck_preflight = CGPreflightScreenCaptureAccess() ? 1 : 0;
    g_drop_q        = dispatch_queue_create("picofix.drop_cb", DISPATCH_QUEUE_SERIAL);

    real_Create           = (typeof(real_Create))_interpose_VTCompressionSessionCreate.replacee;
    real_Prepare          = (typeof(real_Prepare))_interpose_VTCompressionSessionPrepareToEncodeFrames.replacee;
    real_EncodeFrame      = (typeof(real_EncodeFrame))_interpose_VTCompressionSessionEncodeFrame.replacee;
    real_Invalidate       = (typeof(real_Invalidate))_interpose_VTCompressionSessionInvalidate.replacee;
    real_SetProperty      = (typeof(real_SetProperty))_interpose_VTSessionSetProperty.replacee;
    real_CopyProperty     = (typeof(real_CopyProperty))_interpose_VTSessionCopyProperty.replacee;
    real_CopySupportedProps = (typeof(real_CopySupportedProps))_interpose_VTSessionCopySupportedPropertyDictionary.replacee;
    real_CreateTexFromImage = (typeof(real_CreateTexFromImage))_interpose_CVMetalTextureCacheCreateTextureFromImage.replacee;

    logmsg("picofix v5.6 loaded (rt-off+me0+single-vt+sck): en=%d rt_off=%d me=%d single_vt=%d(deb=%dms) drain=%d(cd=%dms) nv12=%d skip_ps_metal=%d sck=%d(preflight=%d,fps=%d,cur=%d,qd=%d) 4K(%dk/%dk) <4K(%dk/%dk) rt=%d saqp_off=%d loglvl=%d",
           g_enabled, g_force_rt_off, g_me_mode, g_single_vt, g_single_debounce_ms, g_drain_enabled, g_drain_cooldown_ms, g_nv12, g_skip_ps_metal, g_sck_enabled, g_sck_preflight, g_sck_fps, g_sck_cursor, g_sck_depth,
           g_max_avg_kbps, g_max_peak_kbps, g_sec_avg_kbps, g_sec_peak_kbps,
           g_max_rt_fps, g_disable_saqp, g_log_level);
}
