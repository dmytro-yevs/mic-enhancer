// Minimal declarations for the DeepFilterNet C API (vendor/DeepFilterNet/libDF/src/capi.rs).
#ifndef DEEP_FILTER_H
#define DEEP_FILTER_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct DFState DFState;

// Panics (aborts) if the model cannot be loaded, so validate the path first.
DFState *df_create(const char *path, float atten_lim, const char *log_level);
size_t   df_get_frame_length(DFState *st);
void     df_set_atten_lim(DFState *st, float lim_db);
void     df_set_post_filter_beta(DFState *st, float beta);
// Returns the local SNR estimate of the frame in dB.
float    df_process_frame(DFState *st, float *input, float *output);
void     df_free(DFState *st);

#ifdef __cplusplus
}
#endif

#endif
