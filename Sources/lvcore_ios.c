#include "LiveView-Bridging-Header.h"
#include <CommonCrypto/CommonDigest.h>
#include <CommonCrypto/CommonHMAC.h>
#include <ctype.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <sys/types.h>
#include <unistd.h>

/* Proprietary & Copyright Notice (Legal Notice Only) */
__attribute__((used))
static const char kLvProprietaryNotice[] =
    "Copyright (c) 2026 LiveView / HoangKhoiCamera. All rights reserved. "
    "Unauthorized copying, decompilation, disassembly, or reverse engineering is strictly prohibited.";

/* Rolling XOR obfuscated constants (zero plaintext secrets in Mach-O __cstring) */
static const uint8_t K_URL[] = { 0x32, 0xf8, 0xac, 0x4e, 0xcd, 0x62, 0x23, 0xf5, 0xaa, 0xab, 0x81, 0x78, 0x01, 0xbb, 0x3c, 0x9d, 0xc3, 0x1f, 0x09, 0x03, 0xeb, 0xba, 0x7d, 0xa4, 0x7d, 0xda, 0x1c, 0x2f, 0x58, 0x25 };
static const uint8_t K_PKG[] = { 0x12, 0xcc, 0x82, 0x7b, 0xb9, 0x06, 0x55, 0x94, 0xaf, 0xb2, 0x92, 0x5a, 0x53, 0x94, 0x1f, 0x7b, 0xa4, 0xf2, 0x12 };
static const uint8_t K_M1[]  = { 0x09, 0x0c, 0x83, 0x13, 0x95, 0x02, 0x89, 0x89, 0xc3, 0xc4, 0xa6, 0xcf, 0x2c, 0x80, 0x01, 0xb3, 0xba, 0x6d, 0x72, 0x60, 0x45, 0x9b, 0xcf, 0x0c, 0x93, 0xaf, 0x6b, 0x4f, 0x21, 0x11, 0x77, 0xe0 };
static const uint8_t K_M2[]  = { 0xfb, 0xc2, 0x24, 0xcc, 0x4f, 0xf7, 0x43, 0x79, 0x57, 0x0a, 0x79, 0xe0, 0xe5, 0x5b, 0xfb, 0x59, 0x2b, 0x8e, 0xe5, 0xea, 0x9e, 0x00, 0xb9, 0xcd, 0xb3, 0x16, 0xef, 0x82, 0xc3, 0x9f, 0xeb, 0x29 };

static const uint8_t K_S_FRIDA[]   = { 0x22, 0x04, 0xab, 0x4c, 0xc9 };
static const uint8_t K_S_GADGET[]  = { 0x35, 0xf7, 0xb8, 0x53, 0xd6, 0x36, 0x64, 0xb7, 0xdc, 0xd8, 0xad };
static const uint8_t K_S_SSLKILL[] = { 0xc4, 0x9a, 0x59, 0xf0, 0x72, 0xd9, 0x05, 0x44, 0x68, 0x48, 0x49, 0x10, 0xab };
static const uint8_t K_S_CYCRIPT[] = { 0x7d, 0x29, 0xff, 0x70, 0xeb, 0x6c, 0xa4 };
static const uint8_t K_S_DYLD[]    = { 0x2f, 0xc4, 0xa5, 0x0b, 0x90, 0x20, 0x53, 0xb8, 0x96, 0x87, 0xa5, 0x78, 0x3b, 0xa8, 0x27, 0x51, 0xfa, 0xdf, 0x30, 0x3a, 0xcc };

static void lv_zero(void *ptr, size_t len) {
    volatile uint8_t *p = (volatile uint8_t *)ptr;
    while (len--) { *p++ = 0; }
}

__attribute__((noinline))
static void lv_decode_xor(const uint8_t *src, size_t len, uint8_t seed, char *dst, size_t dst_cap) {
    if (!dst || dst_cap == 0) return;
    volatile const uint8_t *vp = src;
    volatile uint8_t vs = seed;
    size_t n = (len < dst_cap - 1) ? len : (dst_cap - 1);
    for (size_t i = 0; i < n; ++i) {
        uint8_t k = (uint8_t)(((uint32_t)vs + i * 37u + ((i * i * 13u) & 0xFFu)) & 0xFFu);
        dst[i] = (char)(vp[i] ^ k);
    }
    dst[n] = '\0';
}

static int lv_contains_icase(const char *haystack, const char *needle) {
    if (!haystack || !needle || !needle[0]) return 0;
    size_t nlen = strlen(needle);
    for (const char *p = haystack; *p; ++p) {
        size_t j = 0;
        while (j < nlen && p[j] && tolower((unsigned char)p[j]) == tolower((unsigned char)needle[j])) {
            ++j;
        }
        if (j == nlen) return 1;
    }
    return 0;
}

static void lv_hex_lower(const uint8_t *in, size_t len, char *out) {
    static const char kHex[] = "0123456789abcdef";
    for (size_t i = 0; i < len; ++i) {
        out[i * 2]     = kHex[(in[i] >> 4) & 0x0F];
        out[i * 2 + 1] = kHex[in[i] & 0x0F];
    }
    out[len * 2] = '\0';
}

__attribute__((visibility("hidden")))
void lv_sec_deny_attach(void) {
#ifndef DEBUG
    typedef int (*ptrace_fn_t)(int, pid_t, caddr_t, int);
    void *handle = dlopen(NULL, RTLD_NOW);
    if (handle) {
        ptrace_fn_t fn = (ptrace_fn_t)dlsym(handle, "ptrace");
        if (fn) {
            fn(31 /* PT_DENY_ATTACH */, 0, 0, 0);
        }
        dlclose(handle);
    }
#endif
}

__attribute__((visibility("hidden")))
int lv_sec_check_integrity(const char *runtime_bundle_id) {
#ifdef DEBUG
    (void)runtime_bundle_id;
    return 0;
#else
    int flags = 0;

    /* 1) Check sysctl P_TRACED (active debugger attached) */
    struct kinfo_proc info;
    memset(&info, 0, sizeof(info));
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid() };
    size_t sz = sizeof(info);
    if (sysctl(mib, 4, &info, &sz, NULL, 0) == 0) {
        if ((info.kp_proc.p_flag & P_TRACED) != 0) {
            flags |= 1;
        }
    }

    /* 2) Scan loaded dylibs & DYLD_INSERT_LIBRARIES strictly for RE/hook tools (safe for TrollStore) */
    char s_frida[16], s_gadget[16], s_sslkill[20], s_cycript[16], s_dyld[32];
    lv_decode_xor(K_S_FRIDA,   sizeof(K_S_FRIDA),   0x44, s_frida,   sizeof(s_frida));
    lv_decode_xor(K_S_GADGET,  sizeof(K_S_GADGET),  0x53, s_gadget,  sizeof(s_gadget));
    lv_decode_xor(K_S_SSLKILL, sizeof(K_S_SSLKILL), 0xB7, s_sslkill, sizeof(s_sslkill));
    lv_decode_xor(K_S_CYCRIPT, sizeof(K_S_CYCRIPT), 0x1E, s_cycript, sizeof(s_cycript));
    lv_decode_xor(K_S_DYLD,    sizeof(K_S_DYLD),    0x6B, s_dyld,    sizeof(s_dyld));

    const char *env_dyld = getenv(s_dyld);
    if (env_dyld && (lv_contains_icase(env_dyld, s_frida) || lv_contains_icase(env_dyld, s_sslkill) || lv_contains_icase(env_dyld, s_cycript))) {
        flags |= 2;
    }

    uint32_t img_count = _dyld_image_count();
    for (uint32_t i = 0; i < img_count; ++i) {
        const char *name = _dyld_get_image_name(i);
        if (!name) continue;
        if (lv_contains_icase(name, s_gadget) ||
            lv_contains_icase(name, s_frida) ||
            lv_contains_icase(name, s_sslkill) ||
            lv_contains_icase(name, s_cycript)) {
            flags |= 2;
            break;
        }
    }

    /* 3) Verify Bundle Identifier starts with com.liveview.stream (ho tro ca TrollStore lan Sideloadly/AltStore noi duoi TeamID) */
    char expected_pkg[32];
    lv_decode_xor(K_PKG, sizeof(K_PKG), 0x71, expected_pkg, sizeof(expected_pkg));
    size_t exp_len = strlen(expected_pkg);
    if (!runtime_bundle_id || strncmp(runtime_bundle_id, expected_pkg, exp_len) != 0 ||
        (runtime_bundle_id[exp_len] != '\0' && runtime_bundle_id[exp_len] != '.')) {
        flags |= 4;
    }

    lv_zero(s_frida, sizeof(s_frida));
    lv_zero(s_gadget, sizeof(s_gadget));
    lv_zero(s_sslkill, sizeof(s_sslkill));
    lv_zero(s_cycript, sizeof(s_cycript));
    lv_zero(s_dyld, sizeof(s_dyld));
    lv_zero(expected_pkg, sizeof(expected_pkg));
    return flags;
#endif
}

__attribute__((visibility("hidden")))
void lv_sec_get_url(char *out_buf, size_t max_len) {
    lv_decode_xor(K_URL, sizeof(K_URL), 0x5A, out_buf, max_len);
}

__attribute__((visibility("hidden")))
int lv_sec_sign_hmac(
    const char *method,
    const char *path,
    const char *ts,
    const char *nonce,
    const char *device_id,
    const char *bundle_id,
    const uint8_t *body,
    size_t body_len,
    char *out_hex
) {
    if (!method || !path || !ts || !nonce || !device_id || !bundle_id || !out_hex) return 0;

    /* 1) Derive key = SHA256(M1 + M2 + ":ios:" + canonical_pkg) de tuong thich Sideloadly/AltStore noi duoi TeamID */
    char m1[40], m2[40], canon_pkg[32], key_material[192];
    lv_decode_xor(K_M1, sizeof(K_M1), 0x3D, m1, sizeof(m1));
    lv_decode_xor(K_M2, sizeof(K_M2), 0xC9, m2, sizeof(m2));
    lv_decode_xor(K_PKG, sizeof(K_PKG), 0x71, canon_pkg, sizeof(canon_pkg));
    (void)bundle_id;
    int km_len = snprintf(key_material, sizeof(key_material), "%s%s:ios:%s", m1, m2, canon_pkg);
    if (km_len <= 0 || (size_t)km_len >= sizeof(key_material)) {
        lv_zero(m1, sizeof(m1));
        lv_zero(m2, sizeof(m2));
        lv_zero(canon_pkg, sizeof(canon_pkg));
        lv_zero(key_material, sizeof(key_material));
        return 0;
    }

    uint8_t derived_key[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(key_material, (CC_LONG)km_len, derived_key);
    lv_zero(m1, sizeof(m1));
    lv_zero(m2, sizeof(m2));
    lv_zero(canon_pkg, sizeof(canon_pkg));
    lv_zero(key_material, sizeof(key_material));

    /* 2) Compute body SHA-256 hex */
    uint8_t body_hash[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(body ? body : (const uint8_t *)"", (CC_LONG)body_len, body_hash);
    char body_hex[65];
    lv_hex_lower(body_hash, CC_SHA256_DIGEST_LENGTH, body_hex);

    /* 3) Build canonical string: METHOD\nPATH\nTS\nNONCE\nDEVICE_ID\nBODY_SHA256 */
    size_t cap = strlen(method) + strlen(path) + strlen(ts) + strlen(nonce) + strlen(device_id) + 80;
    char *canonical = (char *)malloc(cap);
    if (!canonical) {
        lv_zero(derived_key, sizeof(derived_key));
        return 0;
    }
    int c_len = snprintf(canonical, cap, "%s\n%s\n%s\n%s\n%s\n%s", method, path, ts, nonce, device_id, body_hex);
    if (c_len <= 0 || (size_t)c_len >= cap) {
        lv_zero(derived_key, sizeof(derived_key));
        free(canonical);
        return 0;
    }

    /* 4) Compute HMAC-SHA256 */
    uint8_t mac[CC_SHA256_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA256, derived_key, CC_SHA256_DIGEST_LENGTH, canonical, (size_t)c_len, mac);
    lv_hex_lower(mac, CC_SHA256_DIGEST_LENGTH, out_hex);

    lv_zero(derived_key, sizeof(derived_key));
    lv_zero(canonical, (size_t)c_len);
    free(canonical);
    return 1;
}

/* ============================================================================
 * 2-Scale Local IR Clarity + Balanced IR S-Curve (NV12 native, 1:1 with Android)
 * ============================================================================ */

struct LvIrWorkspace {
    int32_t *small_buf;
    int32_t *med_buf;
    int32_t *big_buf;
    int32_t *tmp_buf;
    int cap_dsize;

    uint8_t *scaled_y;
    int cap_scaled;

    int cached_sharp;
    int32_t big_lut[511];
    int32_t med_lut[511];
    int32_t fine_lut[511];

    int cached_bright;
    int cached_ir;
    uint8_t color_lut[256];
};

__attribute__((visibility("hidden")))
LvIrWorkspace *lv_ir_ws_create(void) {
    LvIrWorkspace *ws = (LvIrWorkspace *)calloc(1, sizeof(LvIrWorkspace));
    if (ws) {
        ws->cached_sharp = -1;
        ws->cached_bright = 9999;
        ws->cached_ir = -1;
    }
    return ws;
}

__attribute__((visibility("hidden")))
void lv_ir_ws_destroy(LvIrWorkspace *ws) {
    if (!ws) return;
    free(ws->small_buf);
    free(ws->med_buf);
    free(ws->big_buf);
    free(ws->tmp_buf);
    free(ws->scaled_y);
    free(ws);
}

static inline int lv_clamp_i(int v, int lo, int hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

static int lv_ir_ensure_bufs(LvIrWorkspace *ws, int dsize) {
    if (ws->cap_dsize >= dsize && ws->small_buf && ws->med_buf && ws->big_buf && ws->tmp_buf) {
        return 1;
    }
    free(ws->small_buf); ws->small_buf = NULL;
    free(ws->med_buf);   ws->med_buf = NULL;
    free(ws->big_buf);   ws->big_buf = NULL;
    free(ws->tmp_buf);   ws->tmp_buf = NULL;
    ws->cap_dsize = 0;

    size_t bytes = (size_t)dsize * sizeof(int32_t);
    ws->small_buf = (int32_t *)malloc(bytes);
    ws->med_buf   = (int32_t *)malloc(bytes);
    ws->big_buf   = (int32_t *)malloc(bytes);
    ws->tmp_buf   = (int32_t *)malloc(bytes);
    if (!ws->small_buf || !ws->med_buf || !ws->big_buf || !ws->tmp_buf) {
        free(ws->small_buf); ws->small_buf = NULL;
        free(ws->med_buf);   ws->med_buf = NULL;
        free(ws->big_buf);   ws->big_buf = NULL;
        free(ws->tmp_buf);   ws->tmp_buf = NULL;
        return 0;
    }
    ws->cap_dsize = dsize;
    return 1;
}

static void lv_ir_ensure_color_lut(LvIrWorkspace *ws, int brightness, int ir_level) {
    int b = lv_clamp_i(brightness, -150, 150);
    int ir = lv_clamp_i(ir_level, 0, 100);
    if (ws->cached_bright == b && ws->cached_ir == ir) return;
    ws->cached_bright = b;
    ws->cached_ir = ir;

    /* HDR Shadow-Lift khi ir > 0: nang sang ro vung toi xung quanh (15..90) ma KHONG lam chay trang day dia (175..235). */
    double t = (double)ir / 100.0;
    for (int i = 0; i < 256; ++i) {
        int val;
        if (ir > 0) {
            double x = (double)i / 255.0;
            double lifted = (x <= 0.0) ? 0.0 : ((x >= 1.0) ? 1.0 : (x + 0.55 * t * pow(x, 0.55) * pow(1.0 - x, 2.2)));
            val = (int)(lifted * 255.0 + (double)b + 0.5);
        } else {
            val = i + b;
        }
        ws->color_lut[i] = (uint8_t)lv_clamp_i(val, 0, 255);
    }
}

static void lv_ir_ensure_clarity_lut(LvIrWorkspace *ws, int sharpness) {
    int sh = lv_clamp_i(sharpness, 1, 100);
    if (ws->cached_sharp == sh) return;
    ws->cached_sharp = sh;

    /* Natural 3-Scale Crisp Clarity: doi xung diu tay, net sac cac vung duoi dia ma KHONG to den trang gat hay tao halo. */
    double s = (double)sh / 100.0;
    double dz_big = 1.5, cap_big = 22.0, g_big = 2.0 * s;
    double dz_med = 1.0, cap_med = 14.0, g_med = 2.2 * s;
    double dz_fine = 1.5, cap_fine = 10.0, g_fine = 0.8 * s;

    for (int d = -255; d <= 255; ++d) {
        double ad = (d < 0) ? -(double)d : (double)d;
        double sign = (d < 0) ? -1.0 : 1.0;

        int32_t v_big = 0;
        double a_big = ad - dz_big;
        if (a_big > 0.0) {
            double soft = cap_big * tanh(a_big / cap_big);
            v_big = (int32_t)(sign * soft * g_big);
        }
        ws->big_lut[d + 255] = v_big;

        int32_t v_med = 0;
        double a_med = ad - dz_med;
        if (a_med > 0.0) {
            double soft = cap_med * tanh(a_med / cap_med);
            v_med = (int32_t)(sign * soft * g_med);
        }
        ws->med_lut[d + 255] = v_med;

        int32_t v_fine = 0;
        double a_fine = ad - dz_fine;
        if (a_fine > 0.0) {
            double soft = cap_fine * tanh(a_fine / cap_fine);
            v_fine = (int32_t)(sign * soft * g_fine);
        }
        ws->fine_lut[d + 255] = v_fine;
    }
}

static void lv_separable_box_blur(
    const int32_t *src, int32_t *dst, int32_t *tmp,
    int w, int h, int radius
) {
    int r = (radius < 1) ? 1 : radius;
    int win = 2 * r + 1;
    int half_win = win >> 1;

    for (int y = 0; y < h; ++y) {
        const int32_t *srow = src + (size_t)y * (size_t)w;
        int32_t *trow = tmp + (size_t)y * (size_t)w;
        int32_t acc = srow[0] * (r + 1);
        for (int k = 1; k <= r; ++k) {
            acc += srow[(k < w) ? k : (w - 1)];
        }
        for (int x = 0; x < w; ++x) {
            trow[x] = (acc + half_win) / win;
            int add_x = x + r + 1;
            int rem_x = x - r;
            acc += srow[(add_x < w) ? add_x : (w - 1)];
            acc -= srow[(rem_x > 0) ? rem_x : 0];
        }
    }

    for (int x = 0; x < w; ++x) {
        int32_t acc = tmp[x] * (r + 1);
        for (int k = 1; k <= r; ++k) {
            int yy = (k < h) ? k : (h - 1);
            acc += tmp[(size_t)yy * (size_t)w + (size_t)x];
        }
        for (int y = 0; y < h; ++y) {
            dst[(size_t)y * (size_t)w + (size_t)x] = (acc + half_win) / win;
            int add_y = y + r + 1;
            int rem_y = y - r;
            acc += tmp[(size_t)((add_y < h) ? add_y : (h - 1)) * (size_t)w + (size_t)x];
            acc -= tmp[(size_t)((rem_y > 0) ? rem_y : 0) * (size_t)w + (size_t)x];
        }
    }
}

__attribute__((visibility("hidden")))
void lv_ir_process_nv12(
    LvIrWorkspace *ws,
    const uint8_t *src_y, int src_y_stride,
    const uint8_t *src_uv, int src_uv_stride,
    uint8_t *dst_y, int dst_y_stride,
    uint8_t *dst_uv, int dst_uv_stride,
    int width, int height,
    int brightness, int ir_level, int sharpness
) {
    if (!ws || !src_y || !dst_y || width <= 0 || height <= 0) return;

    /* 1) Handle UV chroma plane (pure 128 grayscale when IR filter > 0, copy original otherwise) */
    if (dst_uv) {
        int uv_h = height >> 1;
        size_t uv_bytes = (size_t)width;
        if (ir_level > 0) {
            for (int r = 0; r < uv_h; ++r) {
                memset(dst_uv + (size_t)r * (size_t)dst_uv_stride, 128, uv_bytes);
            }
        } else if (src_uv) {
            for (int r = 0; r < uv_h; ++r) {
                memcpy(
                    dst_uv + (size_t)r * (size_t)dst_uv_stride,
                    src_uv + (size_t)r * (size_t)src_uv_stride,
                    uv_bytes
                );
            }
        }
    }

    lv_ir_ensure_color_lut(ws, brightness, ir_level);
    const uint8_t *color_lut = ws->color_lut;

    /* Fast path when sharpness == 0: pure LUT pass on Y plane */
    if (sharpness <= 0 || width < 32 || height < 32) {
        for (int r = 0; r < height; ++r) {
            const uint8_t *srow = src_y + (size_t)r * (size_t)src_y_stride;
            uint8_t *drow = dst_y + (size_t)r * (size_t)dst_y_stride;
            for (int c = 0; c < width; ++c) {
                drow[c] = color_lut[srow[c]];
            }
        }
        return;
    }

    int short_side = (width < height) ? width : height;
    int scale_shift = (short_side >= 200) ? 2 : 1;
    int scale = 1 << scale_shift;
    int scale_mask = scale - 1;
    int dw = width >> scale_shift;
    int dh = height >> scale_shift;
    if (dw < 8) dw = 8;
    if (dh < 8) dh = 8;
    int dsize = dw * dh;

    if (!lv_ir_ensure_bufs(ws, dsize)) {
        for (int r = 0; r < height; ++r) {
            const uint8_t *srow = src_y + (size_t)r * (size_t)src_y_stride;
            uint8_t *drow = dst_y + (size_t)r * (size_t)dst_y_stride;
            for (int c = 0; c < width; ++c) drow[c] = color_lut[srow[c]];
        }
        return;
    }

    lv_ir_ensure_clarity_lut(ws, sharpness);
    int32_t *small_buf = ws->small_buf;
    int32_t *med_buf   = ws->med_buf;
    int32_t *big_buf   = ws->big_buf;
    int32_t *tmp_buf   = ws->tmp_buf;

    /* 2) Downscale Y plane (4x4 or 2x2) */
    int area_shift = scale_shift * 2;
    int half_area = 1 << (area_shift - 1);
    for (int sy = 0; sy < dh; ++sy) {
        int base_y = sy << scale_shift;
        int32_t *out_row = small_buf + (size_t)sy * (size_t)dw;
        for (int sx = 0; sx < dw; ++sx) {
            int base_x = sx << scale_shift;
            int32_t sum = 0;
            for (int dy = 0; dy < scale; ++dy) {
                const uint8_t *srow = src_y + (size_t)(base_y + dy) * (size_t)src_y_stride + base_x;
                for (int dx = 0; dx < scale; ++dx) {
                    sum += srow[dx];
                }
            }
            out_row[sx] = (sum + half_area) >> area_shift;
        }
    }

    /* 3) Two-scale local background estimation */
    int r_med = (short_side >= 900) ? 3 : 1;
    int r_big = (short_side >= 900) ? 6 : 4;
    lv_separable_box_blur(small_buf, med_buf, tmp_buf, dw, dh, r_med);
    lv_separable_box_blur(small_buf, big_buf, tmp_buf, dw, dh, r_big);
    lv_separable_box_blur(big_buf, small_buf, tmp_buf, dw, dh, r_big);

    /* 4) Fused HDR Shadow-Lift + Natural 3-Scale Crisp Clarity (khong S-curve gat) */
    const int32_t *big_lut  = ws->big_lut;
    const int32_t *med_lut  = ws->med_lut;
    const int32_t *fine_lut = ws->fine_lut;
    int max_dw = dw - 1;
    int max_dh = dh - 1;
    int last_row = height - 1;
    int last_col = width - 1;
    int interp_shift = scale_shift * 2;
    int interp_half = 1 << (interp_shift - 1);

    for (int r = 0; r < height; ++r) {
        const uint8_t *srow = src_y + (size_t)r * (size_t)src_y_stride;
        const uint8_t *srow_up = (r > 0) ? (srow - src_y_stride) : srow;
        const uint8_t *srow_dn = (r < last_row) ? (srow + src_y_stride) : srow;
        uint8_t *drow = dst_y + (size_t)r * (size_t)dst_y_stride;

        int y0 = r >> scale_shift;
        if (y0 > max_dh) y0 = max_dh;
        int y1 = (y0 < max_dh) ? (y0 + 1) : max_dh;
        int wy = r & scale_mask;
        int iwy = scale - wy;
        const int32_t *b_row0 = small_buf + (size_t)y0 * (size_t)dw;
        const int32_t *b_row1 = small_buf + (size_t)y1 * (size_t)dw;
        const int32_t *m_row0 = med_buf + (size_t)y0 * (size_t)dw;
        const int32_t *m_row1 = med_buf + (size_t)y1 * (size_t)dw;
        int inner_row = (r > 0 && r < last_row);

        for (int c = 0; c < width; ++c) {
            int center = srow[c];
            int y_clean = (inner_row && c > 0 && c < last_col)
                ? (((center << 2) + srow[c - 1] + srow[c + 1] + srow_up[c] + srow_dn[c] + 4) >> 3)
                : center;

            int x0 = c >> scale_shift;
            if (x0 > max_dw) x0 = max_dw;
            int x1 = (x0 < max_dw) ? (x0 + 1) : max_dw;
            int wx = c & scale_mask;
            int iwx = scale - wx;
            int w00 = iwx * iwy;
            int w10 = wx * iwy;
            int w01 = iwx * wy;
            int w11 = wx * wy;

            int b_big = (b_row0[x0] * w00 + b_row0[x1] * w10 + b_row1[x0] * w01 + b_row1[x1] * w11 + interp_half) >> interp_shift;
            int b_med = (m_row0[x0] * w00 + m_row0[x1] * w10 + m_row1[x0] * w01 + m_row1[x1] * w11 + interp_half) >> interp_shift;

            int y_base = color_lut[y_clean];
            int d_big  = lv_clamp_i(y_clean - b_big, -255, 255);
            int d_med  = lv_clamp_i(y_clean - b_med, -255, 255);
            int d_fine = lv_clamp_i(center - y_clean, -255, 255);
            drow[c] = (uint8_t)lv_clamp_i(y_base + big_lut[d_big + 255] + med_lut[d_med + 255] + fine_lut[d_fine + 255], 0, 255);
        }
    }
}

__attribute__((visibility("hidden")))
void lv_ir_process_nv12_scaled(
    LvIrWorkspace *ws,
    const uint8_t *src_y, int src_y_stride,
    const uint8_t *src_uv, int src_uv_stride,
    int src_w, int src_h,
    uint8_t *dst_y, int dst_y_stride,
    uint8_t *dst_uv, int dst_uv_stride,
    int dst_w, int dst_h,
    int brightness, int ir_level, int sharpness
) {
    if (!ws || !src_y || !dst_y || src_w <= 0 || src_h <= 0 || dst_w <= 0 || dst_h <= 0) return;

    if (src_w == dst_w && src_h == dst_h) {
        lv_ir_process_nv12(
            ws, src_y, src_y_stride, src_uv, src_uv_stride,
            dst_y, dst_y_stride, dst_uv, dst_uv_stride,
            dst_w, dst_h, brightness, ir_level, sharpness
        );
        return;
    }

    /* 1) Handle UV plane at destination resolution */
    if (dst_uv) {
        int dst_uv_h = dst_h >> 1;
        int dst_uv_w = dst_w >> 1;
        size_t dst_uv_bytes = (size_t)dst_w;
        if (ir_level > 0) {
            for (int r = 0; r < dst_uv_h; ++r) {
                memset(dst_uv + (size_t)r * (size_t)dst_uv_stride, 128, dst_uv_bytes);
            }
        } else if (src_uv) {
            int src_uv_h = src_h >> 1;
            int src_uv_w = src_w >> 1;
            for (int r = 0; r < dst_uv_h; ++r) {
                int sr = (int)(((int64_t)r * src_uv_h) / dst_uv_h);
                if (sr >= src_uv_h) sr = src_uv_h - 1;
                const uint8_t *srow = src_uv + (size_t)sr * (size_t)src_uv_stride;
                uint8_t *drow = dst_uv + (size_t)r * (size_t)dst_uv_stride;
                for (int c = 0; c < dst_uv_w; ++c) {
                    int sc = (int)(((int64_t)c * src_uv_w) / dst_uv_w);
                    if (sc >= src_uv_w) sc = src_uv_w - 1;
                    drow[c * 2]     = srow[sc * 2];
                    drow[c * 2 + 1] = srow[sc * 2 + 1];
                }
            }
        }
    }

    lv_ir_ensure_color_lut(ws, brightness, ir_level);
    const uint8_t *color_lut = ws->color_lut;

    int need_clarity = (sharpness > 0 && dst_w >= 32 && dst_h >= 32);
    uint8_t *scale_out = dst_y;
    int scale_stride = dst_y_stride;
    if (need_clarity) {
        int needed = dst_w * dst_h;
        if (ws->cap_scaled < needed || !ws->scaled_y) {
            free(ws->scaled_y);
            ws->scaled_y = (uint8_t *)malloc((size_t)needed);
            ws->cap_scaled = ws->scaled_y ? needed : 0;
        }
        if (ws->scaled_y) {
            scale_out = ws->scaled_y;
            scale_stride = dst_w;
        } else {
            need_clarity = 0;
        }
    }

    /* 2) Downscale Y plane: exact 2x2 box average (1920x1080 -> 960x540) or fixed-point bilinear (1440x1080 -> 960x720) */
    if (src_w == dst_w * 2 && src_h == dst_h * 2) {
        for (int r = 0; r < dst_h; ++r) {
            const uint8_t *s0 = src_y + (size_t)(r * 2) * (size_t)src_y_stride;
            const uint8_t *s1 = s0 + src_y_stride;
            uint8_t *dr = scale_out + (size_t)r * (size_t)scale_stride;
            for (int c = 0; c < dst_w; ++c) {
                int sc = c * 2;
                int avg = (s0[sc] + s0[sc + 1] + s1[sc] + s1[sc + 1] + 2) >> 2;
                dr[c] = need_clarity ? (uint8_t)avg : color_lut[avg];
            }
        }
    } else {
        uint32_t step_x = ((uint32_t)src_w << 16) / (uint32_t)dst_w;
        uint32_t step_y = ((uint32_t)src_h << 16) / (uint32_t)dst_h;
        int max_sx = src_w - 1;
        int max_sy = src_h - 1;
        for (int r = 0; r < dst_h; ++r) {
            uint32_t fy = (uint32_t)r * step_y;
            int y0 = (int)(fy >> 16);
            if (y0 > max_sy) y0 = max_sy;
            int y1 = (y0 < max_sy) ? (y0 + 1) : max_sy;
            int wy = (int)((fy >> 8) & 0xFF);
            int iwy = 256 - wy;
            const uint8_t *s0 = src_y + (size_t)y0 * (size_t)src_y_stride;
            const uint8_t *s1 = src_y + (size_t)y1 * (size_t)src_y_stride;
            uint8_t *dr = scale_out + (size_t)r * (size_t)scale_stride;
            uint32_t fx = 0;
            for (int c = 0; c < dst_w; ++c) {
                int x0 = (int)(fx >> 16);
                if (x0 > max_sx) x0 = max_sx;
                int x1 = (x0 < max_sx) ? (x0 + 1) : max_sx;
                int wx = (int)((fx >> 8) & 0xFF);
                int iwx = 256 - wx;
                int v = (s0[x0] * iwx * iwy + s0[x1] * wx * iwy + s1[x0] * iwx * wy + s1[x1] * wx * wy + 32768) >> 16;
                if (v < 0) v = 0;
                else if (v > 255) v = 255;
                dr[c] = need_clarity ? (uint8_t)v : color_lut[v];
                fx += step_x;
            }
        }
    }

    /* 3) Apply HDR Shadow-Lift + Natural 3-Scale Clarity directly on compact scaled Y buffer */
    if (need_clarity) {
        lv_ir_process_nv12(
            ws, ws->scaled_y, dst_w, NULL, 0,
            dst_y, dst_y_stride, NULL, 0,
            dst_w, dst_h, brightness, ir_level, sharpness
        );
    }
}
