#include "LiveView-Bridging-Header.h"
#include <CommonCrypto/CommonDigest.h>
#include <CommonCrypto/CommonHMAC.h>
#include <ctype.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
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
