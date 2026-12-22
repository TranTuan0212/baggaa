#ifndef LIVEVIEW_BRIDGING_HEADER_H
#define LIVEVIEW_BRIDGING_HEADER_H

#include <stddef.h>
#include <stdint.h>

void lv_sec_deny_attach(void);
int lv_sec_check_integrity(const char *runtime_bundle_id);
void lv_sec_get_url(char *out_buf, size_t max_len);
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
);

typedef struct LvIrWorkspace LvIrWorkspace;
LvIrWorkspace *lv_ir_ws_create(void);
void lv_ir_ws_destroy(LvIrWorkspace *ws);
void lv_ir_process_nv12(
    LvIrWorkspace *ws,
    const uint8_t *src_y, int src_y_stride,
    const uint8_t *src_uv, int src_uv_stride,
    uint8_t *dst_y, int dst_y_stride,
    uint8_t *dst_uv, int dst_uv_stride,
    int width, int height,
    int brightness, int ir_level, int sharpness
);
void lv_ir_process_nv12_scaled(
    LvIrWorkspace *ws,
    const uint8_t *src_y, int src_y_stride,
    const uint8_t *src_uv, int src_uv_stride,
    int src_w, int src_h,
    uint8_t *dst_y, int dst_y_stride,
    uint8_t *dst_uv, int dst_uv_stride,
    int dst_w, int dst_h,
    int brightness, int ir_level, int sharpness
);

#endif
