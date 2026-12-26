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

typedef struct {
    int allowed;
    int apply_auto_tone;
    double auto_x[5];
    double auto_y[5];
    int apply_color;
    float norm_bright;
    float norm_contrast;
    float norm_sat;
    int apply_ir_curve;
    double ir_x[5];
    double ir_y[5];
    int apply_unsharp;
    float unsharp_radius;
    float unsharp_intensity;
    int apply_sharp;
    float sharp_val;
    float sharp_radius;
} LvImgFrameParams;

void lv_img_get_token(int token_id, char *out_buf, size_t max_len);
void lv_img_compute_params(
    const uint8_t *y_plane,
    int width,
    int height,
    int row_bytes,
    int brightness,
    int ir_level,
    int sharpness,
    const char *runtime_bundle_id,
    LvImgFrameParams *out_params
);

#endif
