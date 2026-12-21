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

#endif
