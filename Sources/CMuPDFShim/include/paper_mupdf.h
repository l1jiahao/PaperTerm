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

pm_engine *pm_engine_create(size_t max_store_bytes, char *err_buf, size_t err_cap);
void pm_engine_destroy(pm_engine *engine);

pm_document *pm_document_open(pm_engine *engine, const char *path, char *err_buf, size_t err_cap);
void pm_document_close(pm_document *doc);

int pm_document_page_count(const pm_document *doc);
int pm_document_page_size(pm_document *doc, int page_index, pm_size *out_size, char *err_buf, size_t err_cap);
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

/// Thread-safe: clones an internal fz_context and renders a sub-rect (in scaled pixel space)
/// into a BGRA8 premultiplied opaque bitmap suitable for direct Apple Silicon CGImage creation.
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
void pm_bitmap_free(pm_bitmap *bitmap);

/// Thread-safe: extracts full UTF-8 text from an immutable page display list.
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

/// Thread-safe: computes native text selection and highlight quads between two page-space points.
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
