#include "paper_mupdf.h"

#include <mupdf/fitz.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct pm_engine {
    pthread_mutex_t mutexes[FZ_LOCK_MAX];
    fz_locks_context locks;
    fz_context *base_ctx;
};

struct pm_document {
    pm_engine *engine;
    fz_context *ctx;
    fz_document *doc;
    int page_count;
};

struct pm_display_list {
    fz_display_list *list;
    pm_size size;
    float origin_x;
    float origin_y;
};

static void copy_cstr(const char *src, char *dst, size_t cap) {
    if (!dst || cap == 0) {
        return;
    }
    if (!src) {
        dst[0] = '\0';
        return;
    }
    snprintf(dst, cap, "%s", src);
}

static void copy_fz_error(fz_context *ctx, char *err_buf, size_t err_cap) {
    if (!err_buf || err_cap == 0) {
        return;
    }
    const char *msg = ctx ? fz_caught_message(ctx) : "Unknown MuPDF error";
    copy_cstr(msg ? msg : "Unknown MuPDF error", err_buf, err_cap);
}

static void pm_lock_mutex(void *user, int lock) {
    pm_engine *engine = (pm_engine *)user;
    pthread_mutex_lock(&engine->mutexes[lock]);
}

static void pm_unlock_mutex(void *user, int lock) {
    pm_engine *engine = (pm_engine *)user;
    pthread_mutex_unlock(&engine->mutexes[lock]);
}

pm_engine *pm_engine_create(size_t max_store_bytes, char *err_buf, size_t err_cap) {
    pm_engine *engine = (pm_engine *)calloc(1, sizeof(pm_engine));
    if (!engine) {
        copy_cstr("Out of memory allocating pm_engine", err_buf, err_cap);
        return NULL;
    }

    for (int i = 0; i < FZ_LOCK_MAX; i++) {
        if (pthread_mutex_init(&engine->mutexes[i], NULL) != 0) {
            for (int j = 0; j < i; j++) {
                pthread_mutex_destroy(&engine->mutexes[j]);
            }
            free(engine);
            copy_cstr("Failed to initialize MuPDF pthread mutexes", err_buf, err_cap);
            return NULL;
        }
    }

    engine->locks.user = engine;
    engine->locks.lock = pm_lock_mutex;
    engine->locks.unlock = pm_unlock_mutex;

    size_t store_limit = max_store_bytes > 0 ? max_store_bytes : FZ_STORE_DEFAULT;
    engine->base_ctx = fz_new_context(NULL, &engine->locks, store_limit);
    if (!engine->base_ctx) {
        for (int i = 0; i < FZ_LOCK_MAX; i++) {
            pthread_mutex_destroy(&engine->mutexes[i]);
        }
        free(engine);
        copy_cstr("fz_new_context returned NULL", err_buf, err_cap);
        return NULL;
    }

    fz_try(engine->base_ctx) {
        fz_register_document_handlers(engine->base_ctx);
    }
    fz_catch(engine->base_ctx) {
        copy_fz_error(engine->base_ctx, err_buf, err_cap);
        fz_drop_context(engine->base_ctx);
        for (int i = 0; i < FZ_LOCK_MAX; i++) {
            pthread_mutex_destroy(&engine->mutexes[i]);
        }
        free(engine);
        return NULL;
    }

    return engine;
}

void pm_engine_destroy(pm_engine *engine) {
    if (!engine) {
        return;
    }
    if (engine->base_ctx) {
        fz_drop_context(engine->base_ctx);
        engine->base_ctx = NULL;
    }
    for (int i = 0; i < FZ_LOCK_MAX; i++) {
        pthread_mutex_destroy(&engine->mutexes[i]);
    }
    free(engine);
}

pm_document *pm_document_open(pm_engine *engine, const char *path, char *err_buf, size_t err_cap) {
    if (!engine || !path) {
        copy_cstr("Invalid engine or path", err_buf, err_cap);
        return NULL;
    }

    pm_document *doc = (pm_document *)calloc(1, sizeof(pm_document));
    if (!doc) {
        copy_cstr("Out of memory allocating pm_document", err_buf, err_cap);
        return NULL;
    }

    doc->engine = engine;
    doc->ctx = fz_clone_context(engine->base_ctx);
    if (!doc->ctx) {
        free(doc);
        copy_cstr("fz_clone_context returned NULL", err_buf, err_cap);
        return NULL;
    }

    fz_try(doc->ctx) {
        doc->doc = fz_open_document(doc->ctx, path);
        doc->page_count = fz_count_pages(doc->ctx, doc->doc);
    }
    fz_catch(doc->ctx) {
        copy_fz_error(doc->ctx, err_buf, err_cap);
        if (doc->doc) {
            fz_drop_document(doc->ctx, doc->doc);
        }
        fz_drop_context(doc->ctx);
        free(doc);
        return NULL;
    }

    return doc;
}

void pm_document_close(pm_document *doc) {
    if (!doc) {
        return;
    }
    if (doc->ctx && doc->doc) {
        fz_drop_document(doc->ctx, doc->doc);
        doc->doc = NULL;
    }
    if (doc->ctx) {
        fz_drop_context(doc->ctx);
        doc->ctx = NULL;
    }
    free(doc);
}

int pm_document_page_count(const pm_document *doc) {
    return doc ? doc->page_count : 0;
}

int pm_document_page_size(pm_document *doc, int page_index, pm_size *out_size, char *err_buf, size_t err_cap) {
    if (!doc || !out_size || page_index < 0 || page_index >= doc->page_count) {
        copy_cstr("Invalid page index or arguments", err_buf, err_cap);
        return -1;
    }

    fz_page *page = NULL;
    fz_var(page);

    fz_try(doc->ctx) {
        page = fz_load_page(doc->ctx, doc->doc, page_index);
        fz_rect bounds = fz_bound_page(doc->ctx, page);
        out_size->width = bounds.x1 - bounds.x0;
        out_size->height = bounds.y1 - bounds.y0;
    }
    fz_always(doc->ctx) {
        fz_drop_page(doc->ctx, page);
    }
    fz_catch(doc->ctx) {
        copy_fz_error(doc->ctx, err_buf, err_cap);
        return -1;
    }

    return 0;
}

int pm_document_title(pm_document *doc, char *out_buf, size_t out_cap) {
    if (!doc || !out_buf || out_cap == 0) {
        return 0;
    }
    out_buf[0] = '\0';
    int len = 0;
    fz_try(doc->ctx) {
        len = fz_lookup_metadata(doc->ctx, doc->doc, FZ_META_INFO_TITLE, out_buf, (int)out_cap);
    }
    fz_catch(doc->ctx) {
        out_buf[0] = '\0';
        return 0;
    }
    return len > 0 ? len : 0;
}

typedef struct outline_vec {
    pm_outline_entry *items;
    size_t count;
    size_t capacity;
} outline_vec;

static int outline_vec_push(outline_vec *vec, int level, int page_index, const char *title) {
    if (vec->count == vec->capacity) {
        size_t next_cap = vec->capacity == 0 ? 32 : vec->capacity * 2;
        pm_outline_entry *next = (pm_outline_entry *)realloc(vec->items, next_cap * sizeof(pm_outline_entry));
        if (!next) {
            return -1;
        }
        vec->items = next;
        vec->capacity = next_cap;
    }
    char *title_copy = strdup(title ? title : "");
    if (!title_copy) {
        return -1;
    }
    vec->items[vec->count].level = level;
    vec->items[vec->count].page_index = page_index;
    vec->items[vec->count].title = title_copy;
    vec->count++;
    return 0;
}

static int collect_outline_recursive(
    fz_context *ctx,
    fz_document *doc,
    const fz_outline *node,
    int level,
    outline_vec *vec
) {
    for (const fz_outline *cur = node; cur != NULL; cur = cur->next) {
        int page_idx = -1;
        if (cur->page.chapter >= 0 && cur->page.page >= 0) {
            page_idx = fz_page_number_from_location(ctx, doc, cur->page);
        } else if (cur->uri && cur->uri[0] != '\0') {
            fz_location loc = fz_resolve_link(ctx, doc, cur->uri, NULL, NULL);
            if (loc.chapter >= 0 && loc.page >= 0) {
                page_idx = fz_page_number_from_location(ctx, doc, loc);
            }
        }
        if (outline_vec_push(vec, level, page_idx, cur->title) != 0) {
            return -1;
        }
        if (cur->down) {
            if (collect_outline_recursive(ctx, doc, cur->down, level + 1, vec) != 0) {
                return -1;
            }
        }
    }
    return 0;
}

int pm_document_load_outline(
    pm_document *doc,
    pm_outline_entry **out_entries,
    size_t *out_count,
    char *err_buf,
    size_t err_cap
) {
    if (!doc || !out_entries || !out_count) {
        copy_cstr("Invalid outline arguments", err_buf, err_cap);
        return -1;
    }
    *out_entries = NULL;
    *out_count = 0;

    fz_outline *root = NULL;
    fz_var(root);
    outline_vec vec = {0};

    fz_try(doc->ctx) {
        root = fz_load_outline(doc->ctx, doc->doc);
        if (root) {
            if (collect_outline_recursive(doc->ctx, doc->doc, root, 0, &vec) != 0) {
                fz_throw(doc->ctx, FZ_ERROR_GENERIC, "Out of memory collecting outline");
            }
        }
    }
    fz_always(doc->ctx) {
        fz_drop_outline(doc->ctx, root);
    }
    fz_catch(doc->ctx) {
        pm_outline_free(vec.items, vec.count);
        copy_fz_error(doc->ctx, err_buf, err_cap);
        return -1;
    }

    *out_entries = vec.items;
    *out_count = vec.count;
    return 0;
}

void pm_outline_free(pm_outline_entry *entries, size_t count) {
    if (!entries) {
        return;
    }
    for (size_t i = 0; i < count; i++) {
        free(entries[i].title);
    }
    free(entries);
}

pm_display_list *pm_document_create_display_list(
    pm_document *doc,
    int page_index,
    char *err_buf,
    size_t err_cap
) {
    if (!doc || page_index < 0 || page_index >= doc->page_count) {
        copy_cstr("Invalid page index for display list", err_buf, err_cap);
        return NULL;
    }

    fz_page *page = NULL;
    fz_display_list *list = NULL;
    fz_device *dev = NULL;
    fz_rect bounds = fz_empty_rect;
    fz_var(page);
    fz_var(list);
    fz_var(dev);

    fz_try(doc->ctx) {
        page = fz_load_page(doc->ctx, doc->doc, page_index);
        bounds = fz_bound_page(doc->ctx, page);
        list = fz_new_display_list(doc->ctx, bounds);
        dev = fz_new_list_device(doc->ctx, list);
        fz_run_page(doc->ctx, page, dev, fz_identity, NULL);
        fz_close_device(doc->ctx, dev);
    }
    fz_always(doc->ctx) {
        fz_drop_device(doc->ctx, dev);
        fz_drop_page(doc->ctx, page);
    }
    fz_catch(doc->ctx) {
        fz_drop_display_list(doc->ctx, list);
        copy_fz_error(doc->ctx, err_buf, err_cap);
        return NULL;
    }

    pm_display_list *wrapped = (pm_display_list *)calloc(1, sizeof(pm_display_list));
    if (!wrapped) {
        fz_drop_display_list(doc->ctx, list);
        copy_cstr("Out of memory allocating pm_display_list", err_buf, err_cap);
        return NULL;
    }

    wrapped->list = list;
    wrapped->size.width = bounds.x1 - bounds.x0;
    wrapped->size.height = bounds.y1 - bounds.y0;
    wrapped->origin_x = bounds.x0;
    wrapped->origin_y = bounds.y0;
    return wrapped;
}

void pm_display_list_destroy(pm_engine *engine, pm_display_list *list) {
    if (!list) {
        return;
    }
    if (engine && engine->base_ctx && list->list) {
        fz_context *ctx = fz_clone_context(engine->base_ctx);
        if (ctx) {
            fz_drop_display_list(ctx, list->list);
            fz_drop_context(ctx);
        }
    }
    free(list);
}

pm_size pm_display_list_size(const pm_display_list *list) {
    pm_size zero = {0, 0};
    return list ? list->size : zero;
}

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
) {
    if (!engine || !list || !out_bitmap || scale <= 0.0f || tile_w <= 0 || tile_h <= 0) {
        copy_cstr("Invalid tile render arguments", err_buf, err_cap);
        return -1;
    }

    memset(out_bitmap, 0, sizeof(*out_bitmap));

    fz_context *ctx = fz_clone_context(engine->base_ctx);
    if (!ctx) {
        copy_cstr("fz_clone_context returned NULL", err_buf, err_cap);
        return -1;
    }

    fz_pixmap *pix = NULL;
    fz_device *dev = NULL;
    uint8_t *pixels_copy = NULL;
    fz_var(pix);
    fz_var(dev);
    fz_var(pixels_copy);

    fz_try(ctx) {
        fz_irect bbox = fz_make_irect(tile_x, tile_y, tile_x + tile_w, tile_y + tile_h);
        // Native Apple Silicon BGRA8 premultiplied opaque buffer: zero channel swizzle for CGImage.
        pix = fz_new_pixmap_with_bbox(ctx, fz_device_bgr(ctx), bbox, NULL, 1);
        fz_clear_pixmap_with_value(ctx, pix, 0xff);

        fz_matrix ctm = fz_concat(
            fz_translate(-list->origin_x, -list->origin_y),
            fz_scale(scale, scale)
        );
        dev = fz_new_draw_device(ctx, fz_identity, pix);
        fz_run_display_list(ctx, list->list, dev, ctm, fz_rect_from_irect(bbox), NULL);
        fz_close_device(ctx, dev);

        if (invert_colors) {
            fz_invert_pixmap_luminance(ctx, pix);
        }

        size_t byte_count = (size_t)pix->stride * (size_t)pix->h;
        pixels_copy = (uint8_t *)malloc(byte_count);
        if (!pixels_copy) {
            fz_throw(ctx, FZ_ERROR_GENERIC, "Out of memory allocating tile bitmap");
        }
        memcpy(pixels_copy, pix->samples, byte_count);

        out_bitmap->pixels = pixels_copy;
        out_bitmap->width = pix->w;
        out_bitmap->height = pix->h;
        out_bitmap->stride = (int)pix->stride;
        pixels_copy = NULL;
    }
    fz_always(ctx) {
        fz_drop_device(ctx, dev);
        fz_drop_pixmap(ctx, pix);
    }
    fz_catch(ctx) {
        free(pixels_copy);
        copy_fz_error(ctx, err_buf, err_cap);
        fz_drop_context(ctx);
        return -1;
    }

    fz_drop_context(ctx);
    return 0;
}

void pm_bitmap_free(pm_bitmap *bitmap) {
    if (!bitmap) {
        return;
    }
    free(bitmap->pixels);
    bitmap->pixels = NULL;
    bitmap->width = 0;
    bitmap->height = 0;
    bitmap->stride = 0;
}

int pm_extract_text(
    pm_engine *engine,
    const pm_display_list *list,
    char **out_utf8,
    char *err_buf,
    size_t err_cap
) {
    if (!engine || !list || !out_utf8) {
        copy_cstr("Invalid extract text arguments", err_buf, err_cap);
        return -1;
    }
    *out_utf8 = NULL;

    fz_context *ctx = fz_clone_context(engine->base_ctx);
    if (!ctx) {
        copy_cstr("fz_clone_context returned NULL", err_buf, err_cap);
        return -1;
    }

    fz_stext_page *stext = NULL;
    fz_buffer *buf = NULL;
    char *result = NULL;
    fz_var(stext);
    fz_var(buf);
    fz_var(result);

    fz_try(ctx) {
        fz_stext_options opts = {0};
        stext = fz_new_stext_page_from_display_list(ctx, list->list, &opts);
        buf = fz_new_buffer_from_stext_page(ctx, stext);
        const char *str = fz_string_from_buffer(ctx, buf);
        result = strdup(str ? str : "");
        if (!result) {
            fz_throw(ctx, FZ_ERROR_GENERIC, "Out of memory duplicating extracted text");
        }
    }
    fz_always(ctx) {
        fz_drop_buffer(ctx, buf);
        fz_drop_stext_page(ctx, stext);
    }
    fz_catch(ctx) {
        free(result);
        copy_fz_error(ctx, err_buf, err_cap);
        fz_drop_context(ctx);
        return -1;
    }

    fz_drop_context(ctx);
    *out_utf8 = result;
    return 0;
}

int pm_document_extract_page_text(
    pm_document *doc,
    int page_index,
    char **out_utf8,
    char *err_buf,
    size_t err_cap
) {
    if (!doc || !doc->ctx || !doc->doc || !out_utf8 || page_index < 0 || page_index >= doc->page_count) {
        copy_cstr("Invalid document extract page text arguments", err_buf, err_cap);
        return -1;
    }
    *out_utf8 = NULL;

    fz_page *page = NULL;
    fz_stext_page *stext = NULL;
    fz_buffer *buf = NULL;
    char *result = NULL;
    fz_var(page);
    fz_var(stext);
    fz_var(buf);
    fz_var(result);

    fz_try(doc->ctx) {
        page = fz_load_page(doc->ctx, doc->doc, page_index);
        fz_stext_options opts = {0};
        opts.flags = FZ_STEXT_CLIP;
        stext = fz_new_stext_page_from_page(doc->ctx, page, &opts);
        buf = fz_new_buffer_from_stext_page(doc->ctx, stext);
        const char *str = fz_string_from_buffer(doc->ctx, buf);
        result = strdup(str ? str : "");
        if (!result) {
            fz_throw(doc->ctx, FZ_ERROR_GENERIC, "Out of memory duplicating extracted page text");
        }
    }
    fz_always(doc->ctx) {
        fz_drop_buffer(doc->ctx, buf);
        fz_drop_stext_page(doc->ctx, stext);
        fz_drop_page(doc->ctx, page);
    }
    fz_catch(doc->ctx) {
        free(result);
        copy_fz_error(doc->ctx, err_buf, err_cap);
        return -1;
    }

    *out_utf8 = result;
    return 0;
}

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
) {
    if (!engine || !list || !out_utf8 || !out_rects || !out_rect_count) {
        copy_cstr("Invalid select text arguments", err_buf, err_cap);
        return -1;
    }
    *out_utf8 = NULL;
    *out_rects = NULL;
    *out_rect_count = 0;

    fz_context *ctx = fz_clone_context(engine->base_ctx);
    if (!ctx) {
        copy_cstr("fz_clone_context returned NULL", err_buf, err_cap);
        return -1;
    }

    fz_stext_page *stext = NULL;
    char *fz_text = NULL;
    char *text_copy = NULL;
    pm_rect *rects = NULL;
    size_t rect_count = 0;
    fz_var(stext);
    fz_var(fz_text);
    fz_var(text_copy);
    fz_var(rects);
    fz_var(rect_count);

    fz_try(ctx) {
        fz_stext_options opts = {0};
        stext = fz_new_stext_page_from_display_list(ctx, list->list, &opts);

        fz_point p1 = fz_make_point(ax + list->origin_x, ay + list->origin_y);
        fz_point p2 = fz_make_point(bx + list->origin_x, by + list->origin_y);

        fz_text = fz_copy_selection(ctx, stext, p1, p2, 0);
        text_copy = strdup(fz_text ? fz_text : "");
        if (!text_copy) {
            fz_throw(ctx, FZ_ERROR_GENERIC, "Out of memory duplicating selection text");
        }

        const int max_quads = 1024;
        fz_quad *quads = (fz_quad *)fz_malloc_array(ctx, max_quads, fz_quad);
        int found = fz_highlight_selection(ctx, stext, p1, p2, quads, max_quads);
        if (found > 0) {
            rects = (pm_rect *)malloc((size_t)found * sizeof(pm_rect));
            if (!rects) {
                fz_free(ctx, quads);
                fz_throw(ctx, FZ_ERROR_GENERIC, "Out of memory allocating selection rects");
            }
            for (int i = 0; i < found; i++) {
                fz_rect r = fz_rect_from_quad(quads[i]);
                rects[i].x0 = r.x0 - list->origin_x;
                rects[i].y0 = r.y0 - list->origin_y;
                rects[i].x1 = r.x1 - list->origin_x;
                rects[i].y1 = r.y1 - list->origin_y;
            }
            rect_count = (size_t)found;
        }
        fz_free(ctx, quads);
    }
    fz_always(ctx) {
        if (fz_text) {
            fz_free(ctx, fz_text);
        }
        fz_drop_stext_page(ctx, stext);
    }
    fz_catch(ctx) {
        free(text_copy);
        free(rects);
        copy_fz_error(ctx, err_buf, err_cap);
        fz_drop_context(ctx);
        return -1;
    }

    fz_drop_context(ctx);
    *out_utf8 = text_copy;
    *out_rects = rects;
    *out_rect_count = rect_count;
    return 0;
}

static bool pm_is_whitespace_codepoint(int c) {
    return c <= 0x20 || c == 0x7F || c == 0xA0 || c == 0x200B || c == 0xFEFF || c == 0x3000;
}

static int pm_append_rect(
    pm_rect **rects,
    size_t *count,
    size_t *capacity,
    fz_rect r,
    float origin_x,
    float origin_y
) {
    if (fz_is_empty_rect(r) || fz_is_infinite_rect(r)) {
        return 0;
    }
    if (*count == *capacity) {
        size_t next_cap = *capacity == 0 ? 64 : (*capacity) * 2;
        pm_rect *next = (pm_rect *)realloc(*rects, next_cap * sizeof(pm_rect));
        if (!next) {
            return -1;
        }
        *rects = next;
        *capacity = next_cap;
    }
    (*rects)[*count].x0 = r.x0 - origin_x;
    (*rects)[*count].y0 = r.y0 - origin_y;
    (*rects)[*count].x1 = r.x1 - origin_x;
    (*rects)[*count].y1 = r.y1 - origin_y;
    (*count)++;
    return 0;
}

int pm_extract_text_line_rects(
    pm_engine *engine,
    const pm_display_list *list,
    pm_rect **out_rects,
    size_t *out_rect_count,
    char *err_buf,
    size_t err_cap
) {
    if (!engine || !list || !out_rects || !out_rect_count) {
        copy_cstr("Invalid text line rects arguments", err_buf, err_cap);
        return -1;
    }
    *out_rects = NULL;
    *out_rect_count = 0;

    fz_context *ctx = fz_clone_context(engine->base_ctx);
    if (!ctx) {
        copy_cstr("fz_clone_context returned NULL", err_buf, err_cap);
        return -1;
    }

    fz_stext_page *stext = NULL;
    pm_rect *rects = NULL;
    size_t count = 0;
    size_t capacity = 0;
    fz_var(stext);
    fz_var(rects);
    fz_var(count);
    fz_var(capacity);

    fz_try(ctx) {
        fz_stext_options opts = {0};
        opts.flags = FZ_STEXT_CLIP;
        stext = fz_new_stext_page_from_display_list(ctx, list->list, &opts);

        for (fz_stext_block *block = stext->first_block; block != NULL; block = block->next) {
            if (block->type != FZ_STEXT_BLOCK_TEXT) {
                continue;
            }
            for (fz_stext_line *line = block->u.t.first_line; line != NULL; line = line->next) {
                // Split lines into contiguous non-whitespace glyph runs so wide column gutters,
                // sparse figure labels, and table gaps remain empty space for smart image selection.
                fz_rect seg = fz_empty_rect;
                bool has_seg = false;
                float seg_font_size = 0.0f;

                for (fz_stext_char *ch = line->first_char; ch != NULL; ch = ch->next) {
                    if (pm_is_whitespace_codepoint(ch->c)) {
                        continue;
                    }
                    fz_rect cr = fz_rect_from_quad(ch->quad);
                    if (fz_is_empty_rect(cr) || fz_is_infinite_rect(cr)) {
                        continue;
                    }
                    float char_size = ch->size > 1.0f ? ch->size : (cr.y1 - cr.y0);
                    if (!has_seg) {
                        seg = cr;
                        seg_font_size = char_size;
                        has_seg = true;
                        continue;
                    }

                    float ref_size = seg_font_size > char_size ? seg_font_size : char_size;
                    float max_gap = ref_size * 1.45f;
                    if (max_gap < 12.0f) {
                        max_gap = 12.0f;
                    }

                    float dx = 0.0f;
                    if (cr.x0 > seg.x1) {
                        dx = cr.x0 - seg.x1;
                    } else if (seg.x0 > cr.x1) {
                        dx = seg.x0 - cr.x1;
                    }

                    float dy = 0.0f;
                    if (cr.y0 > seg.y1) {
                        dy = cr.y0 - seg.y1;
                    } else if (seg.y0 > cr.y1) {
                        dy = seg.y0 - cr.y1;
                    }

                    if (dx > max_gap || dy > max_gap) {
                        if (pm_append_rect(&rects, &count, &capacity, seg, list->origin_x, list->origin_y) != 0) {
                            fz_throw(ctx, FZ_ERROR_GENERIC, "Out of memory collecting text line rects");
                        }
                        seg = cr;
                        seg_font_size = char_size;
                    } else {
                        seg = fz_union_rect(seg, cr);
                        if (char_size > seg_font_size) {
                            seg_font_size = char_size;
                        }
                    }
                }

                if (has_seg) {
                    if (pm_append_rect(&rects, &count, &capacity, seg, list->origin_x, list->origin_y) != 0) {
                        fz_throw(ctx, FZ_ERROR_GENERIC, "Out of memory collecting text line rects");
                    }
                }
            }
        }
    }
    fz_always(ctx) {
        fz_drop_stext_page(ctx, stext);
    }
    fz_catch(ctx) {
        free(rects);
        copy_fz_error(ctx, err_buf, err_cap);
        fz_drop_context(ctx);
        return -1;
    }

    fz_drop_context(ctx);
    *out_rects = rects;
    *out_rect_count = count;
    return 0;
}

int pm_search_display_list(
    pm_engine *engine,
    const pm_display_list *list,
    int page_index,
    const char *query,
    pm_search_hit **out_hits,
    size_t *out_count,
    char *err_buf,
    size_t err_cap
) {
    if (!engine || !list || !query || !out_hits || !out_count) {
        copy_cstr("Invalid search arguments", err_buf, err_cap);
        return -1;
    }
    *out_hits = NULL;
    *out_count = 0;

    if (query[0] == '\0') {
        return 0;
    }

    fz_context *ctx = fz_clone_context(engine->base_ctx);
    if (!ctx) {
        copy_cstr("fz_clone_context returned NULL", err_buf, err_cap);
        return -1;
    }

    fz_stext_page *stext = NULL;
    pm_search_hit *hits = NULL;
    size_t hit_count = 0;
    fz_var(stext);
    fz_var(hits);
    fz_var(hit_count);

    fz_try(ctx) {
        fz_stext_options opts = {0};
        stext = fz_new_stext_page_from_display_list(ctx, list->list, &opts);

        const int max_quads = 512;
        fz_quad *quads = (fz_quad *)fz_malloc_array(ctx, max_quads, fz_quad);
        int found = fz_search_stext_page(ctx, stext, query, NULL, quads, max_quads);
        if (found > 0) {
            hits = (pm_search_hit *)malloc((size_t)found * sizeof(pm_search_hit));
            if (!hits) {
                fz_free(ctx, quads);
                fz_throw(ctx, FZ_ERROR_GENERIC, "Out of memory allocating search hits");
            }
            for (int i = 0; i < found; i++) {
                fz_rect r = fz_rect_from_quad(quads[i]);
                hits[i].page_index = page_index;
                hits[i].rect.x0 = r.x0 - list->origin_x;
                hits[i].rect.y0 = r.y0 - list->origin_y;
                hits[i].rect.x1 = r.x1 - list->origin_x;
                hits[i].rect.y1 = r.y1 - list->origin_y;
            }
            hit_count = (size_t)found;
        }
        fz_free(ctx, quads);
    }
    fz_always(ctx) {
        fz_drop_stext_page(ctx, stext);
    }
    fz_catch(ctx) {
        free(hits);
        copy_fz_error(ctx, err_buf, err_cap);
        fz_drop_context(ctx);
        return -1;
    }

    fz_drop_context(ctx);
    *out_hits = hits;
    *out_count = hit_count;
    return 0;
}

void pm_string_free(char *str) {
    free(str);
}

void pm_rects_free(pm_rect *rects) {
    free(rects);
}

void pm_search_hits_free(pm_search_hit *hits) {
    free(hits);
}
