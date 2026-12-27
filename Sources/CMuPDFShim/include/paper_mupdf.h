#ifndef PAPER_MUPDF_H
#define PAPER_MUPDF_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct pm_engine pm_engine;
typedef struct pm_document pm_document;
typedef struct pm_display_list pm_display_list;
typedef struct pm_cancel_token pm_cancel_token;

typedef struct pm_size {
    float width;
    float height;
} pm_size;

typedef struct pm_rect {
    float x0;
    float y0;
    float x1;
    float y1;
} pm_rect;

typedef struct pm_bitmap {
    uint8_t *pixels;
    int width;
    int height;
    int stride;
} pm_bitmap;

typedef struct pm_outline_entry {
    int level;
    int page_index;
    char *title;
} pm_outline_entry;

typedef struct pm_search_hit {
    int page_index;
    pm_rect rect;
} pm_search_hit;

/// Selection snap granularity matching MuPDF's `FZ_SELECT_*`.
enum pm_select_mode {
    PM_SELECT_CHARS = 0,
    PM_SELECT_WORDS = 1,
    PM_SELECT_LINES = 2,
};

pm_engine *pm_engine_create(size_t max_store_bytes, char *err_buf, size_t err_cap);
void pm_engine_destroy(pm_engine *engine);

/// Thread-safe cooperative cancellation token backed by `fz_cookie.abort`.
pm_cancel_token *pm_cancel_token_create(void);
void pm_cancel_token_cancel(pm_cancel_token *token);
bool pm_cancel_token_is_cancelled(const pm_cancel_token *token);
void pm_cancel_token_destroy(pm_cancel_token *token);

pm_document *pm_document_open(pm_engine *engine, const char *path, char *err_buf, size_t err_cap);
void pm_document_close(pm_document *doc);

int pm_document_page_count(const pm_document *doc);
int pm_document_page_size(pm_document *doc, int page_index, pm_size *out_size, char *err_buf, size_t err_cap);
/// Batched fast page-size lookup using `pdf_lookup_page_obj` + `pdf_page_obj_transform` for PDFs
/// (skipping `fz_load_page` resource/annotation hydration across 500+ pages), with `fz_load_page` fallback for non-PDFs.
int pm_document_all_page_sizes(
    pm_document *doc,
    pm_size *out_sizes,
    size_t count,
    char *err_buf,
    size_t err_cap
);
int pm_document_title(pm_document *doc, char *out_buf, size_t out_cap);

int pm_document_load_outline(
    pm_document *doc,
    pm_outline_entry **out_entries,
    size_t *out_count,
    char *err_buf,
    size_t err_cap
);
void pm_outline_free(pm_outline_entry *entries, size_t count);

pm_display_list *pm_document_create_display_list(
    pm_document *doc,
    int page_index,
    char *err_buf,
    size_t err_cap
);
void pm_display_list_destroy(pm_engine *engine, pm_display_list *list);
pm_size pm_display_list_size(const pm_display_list *list);

/// Thread-safe: renders a sub-rect (in scaled pixel space) zero-copy into a BGRA8 premultiplied opaque bitmap
/// suitable for direct Apple Silicon CGImage creation.
int pm_render_display_list_tile(
    pm_engine *engine,
    const pm_display_list *list,
    float scale,
    int tile_x,
    int tile_y,
    int tile_w,
    int tile_h,
    bool invert_colors,
    pm_bitmap *out_bitmap,
    char *err_buf,
    size_t err_cap
);

/// Same as `pm_render_display_list_tile`, with cooperative mid-render abort via `cancel_token`.
/// Returns `1` if cancelled early, `0` on success, `-1` on error.
int pm_render_display_list_tile_cancellable(
    pm_engine *engine,
    const pm_display_list *list,
    float scale,
    int tile_x,
    int tile_y,
    int tile_w,
    int tile_h,
    bool invert_colors,
    pm_cancel_token *cancel_token,
    pm_bitmap *out_bitmap,
    char *err_buf,
    size_t err_cap
);

/// Single-page fast-path renderer for headless CLI `--render-page` and `--render-svg-batch`:
/// opens the file on a pooled cloned context, loads ONLY `page_index` (never scans all 600 page sizes),
/// and renders zero-copy into a BGRA8 bitmap.
int pm_render_single_page_file(
    pm_engine *engine,
    const char *path,
    int page_index,
    float dpi,
    bool has_crop,
    float crop_x0,
    float crop_y0,
    float crop_x1,
    float crop_y1,
    float max_dim,
    bool invert_colors,
    pm_bitmap *out_bitmap,
    int *out_page_count,
    char *err_buf,
    size_t err_cap
);

void pm_bitmap_free(pm_bitmap *bitmap);

/// Fast ARM64 NEON (with clean scalar fallback) hue-preserving luminance inversion on 4-byte opaque/straight
/// RGBA/BGRA pixels (`k = 255 - max(r,g,b) - min(r,g,b); c' = c + k`, preserving byte 3 alpha).
void pm_invert_rgba_buffer_inplace(uint8_t *rgba, size_t pixel_count);

/// Fast ARM64 NEON (with clean scalar fallback) premultiplied-alpha hue-preserving luminance inversion on
/// 4-byte RGBA/BGRA pixels (`c' = min(a, max(0, a - max) + (c - min))`, preserving byte 3 alpha).
void pm_invert_rgba_premultiplied_buffer_inplace(uint8_t *rgba, size_t pixel_count);

/// Fast ARM64 NEON (with clean scalar fallback) hue-preserving luminance inversion on 4-byte ARGB/ABGR pixels
/// (alpha in byte 0, color in bytes 1..3), supporting both premultiplied and straight/opaque alpha.
void pm_invert_argb_buffer_inplace(uint8_t *argb, size_t pixel_count, bool premultiplied);

/// Thread-safe: extracts full UTF-8 text from an immutable page display list (reusing cached `fz_stext_page`).
int pm_extract_text(
    pm_engine *engine,
    const pm_display_list *list,
    char **out_utf8,
    char *err_buf,
    size_t err_cap
);

/// Extracts UTF-8 text directly from a page without compiling a full display list or decoding raster images.
/// Intended for an isolated background `pm_document` opened for indexing so indexing never contends with the viewer.
int pm_document_extract_page_text(
    pm_document *doc,
    int page_index,
    char **out_utf8,
    char *err_buf,
    size_t err_cap
);

/// Searches a page directly on an isolated `pm_document` without compiling a display list or touching viewer LRU.
int pm_document_search_page(
    pm_document *doc,
    int page_index,
    const char *query,
    pm_search_hit **out_hits,
    size_t *out_count,
    char *err_buf,
    size_t err_cap
);

/// Thread-safe: computes native text selection and highlight quads between two page-space points
/// (reusing cached `fz_stext_page` with dynamically grown quad buffers).
int pm_select_text(
    pm_engine *engine,
    const pm_display_list *list,
    float ax,
    float ay,
    float bx,
    float by,
    char **out_utf8,
    pm_rect **out_rects,
    size_t *out_rect_count,
    char *err_buf,
    size_t err_cap
);

/// Thread-safe: snaps a single click point to a word (`PM_SELECT_WORDS`) or line (`PM_SELECT_LINES`)
/// using MuPDF's `fz_snap_selection` on the cached `fz_stext_page`.
int pm_snap_selection(
    pm_engine *engine,
    const pm_display_list *list,
    float x,
    float y,
    int mode,
    char **out_utf8,
    pm_rect **out_rects,
    size_t *out_rect_count,
    char *err_buf,
    size_t err_cap
);

/// Thread-safe: returns the full text and per-Unicode-scalar bounding rects of the text line hit at `(x, y)`
/// plus the 0-based scalar index nearest `(x, y)`, enabling exact CJK word tokenization (`NLTokenizer`) on double-click.
int pm_extract_line_chars_at(
    pm_engine *engine,
    const pm_display_list *list,
    float x,
    float y,
    char **out_line_utf8,
    pm_rect **out_char_rects,
    size_t *out_char_count,
    int *out_hit_char_index,
    char *err_buf,
    size_t err_cap
);

/// Thread-safe: extracts page-space bounding rects of every text line for zero-jank hover I-beam hit-testing.
int pm_extract_text_line_rects(
    pm_engine *engine,
    const pm_display_list *list,
    pm_rect **out_rects,
    size_t *out_rect_count,
    char *err_buf,
    size_t err_cap
);

/// Thread-safe: searches a page display list for UTF-8 needle and returns page-space hit rects.
int pm_search_display_list(
    pm_engine *engine,
    const pm_display_list *list,
    int page_index,
    const char *query,
    pm_search_hit **out_hits,
    size_t *out_count,
    char *err_buf,
    size_t err_cap
);

void pm_string_free(char *str);
void pm_rects_free(pm_rect *rects);
void pm_search_hits_free(pm_search_hit *hits);

#ifdef __cplusplus
}
#endif

#endif
