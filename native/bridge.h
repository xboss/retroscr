#ifndef RETROSCR_BRIDGE_H
#define RETROSCR_BRIDGE_H
#include <stdint.h>

typedef struct RSRenderer RSRenderer;
// ABI and field order match Rust Params and the MSL uniform struct.
typedef struct RSParams {
    float scanline;
    float mask;
    float curvature;
    float vignette;
    float period;
    float gain;
    float pad[2];
} RSParams;
RSParams rs_preset_params(uint32_t preset, float backing_scale);
RSParams rs_sanitize_params(RSParams value);
RSRenderer *rs_renderer_create(void *device);
int32_t rs_renderer_draw(RSRenderer *renderer, void *layer, void *texture,
                         const RSParams *params);
void rs_renderer_destroy(RSRenderer *renderer);
int32_t rs_run(void);
#endif
