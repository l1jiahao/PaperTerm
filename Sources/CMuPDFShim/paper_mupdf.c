#include "paper_mupdf.h"

#include <math.h>
#include <mupdf/fitz.h>
#include <mupdf/pdf.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(__aarch64__)
#include <arm_neon.h>
#endif

#define PM_CTX_POOL_CAP 8

struct pm_engine {
    pthread_mutex_t mutexes[FZ_LOCK_MAX];
    fz_locks_context locks;
    fz_context *base_ctx;
    pthread_mutex_t pool_lock;
    pthread_mutex_t icc_warm_lock;
    bool draw_icc_warmed;
    fz_context *ctx_pool[PM_CTX_POOL_CAP];
    int ctx_pool_count;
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
    pthread_mutex_t stext_lock;
    fz_stext_page *stext;
};

struct pm_cancel_token {
    fz_cookie cookie;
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
    // Always consume/clear `ctx->error.errcode` via `fz_convert_error` so pooled contexts never retain
    // unhandled error state or emit `warning: UNHANDLED EXCEPTION!` on stderr.
    const char *msg = ctx ? fz_convert_error(ctx, NULL) : "Unknown MuPDF error";
    if (!err_buf || err_cap == 0) {
        return;
    }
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

static fz_context *pm_acquire_ctx(pm_engine *engine) {
    if (!engine || !engine->base_ctx) {
        return NULL;
    }
    pthread_mutex_lock(&engine->pool_lock);
    if (engine->ctx_pool_count > 0) {
        fz_context *ctx = engine->ctx_pool[--engine->ctx_pool_count];
        pthread_mutex_unlock(&engine->pool_lock);
        return ctx;
    }
    pthread_mutex_unlock(&engine->pool_lock);
    return fz_clone_context(engine->base_ctx);
}

static void pm_release_ctx(pm_engine *engine, fz_context *ctx) {
    if (!ctx) {
        return;
    }
    if (engine) {
        pthread_mutex_lock(&engine->pool_lock);
        if (engine->ctx_pool_count < PM_CTX_POOL_CAP) {
            engine->ctx_pool[engine->ctx_pool_count++] = ctx;
            pthread_mutex_unlock(&engine->pool_lock);
            return;
        }
        pthread_mutex_unlock(&engine->pool_lock);
    }
    fz_drop_context(ctx);
}

static void pm_warm_colorspace_links(fz_context *ctx, fz_colorspace *cs) {
    if (!cs) {
        return;
    }
    if (fz_colorspace_is_indexed(ctx, cs)) {
        fz_colorspace *base = fz_base_colorspace(ctx, cs);
        if (base && base != cs) {
            pm_warm_colorspace_links(ctx, base);
        }
    }

    fz_colorspace *dst_spaces[2] = {
        fz_device_bgr(ctx),
        fz_device_rgb(ctx),
    };
    float src[FZ_MAX_COLORS] = {0};
    float dst[3] = {0};
    const fz_color_params param_sets[4] = {
        fz_default_color_params,
        {FZ_RI_RELATIVE_COLORIMETRIC, 0, 0, 0},
        {FZ_RI_PERCEPTUAL, 1, 0, 0},
        {FZ_RI_PERCEPTUAL, 0, 0, 0},
    };
    fz_try(ctx) {
        for (int i = 0; i < 4; i++) {
            fz_convert_color(ctx, cs, src, dst_spaces[0], dst, NULL, param_sets[i]);
        }
    }
    fz_catch(ctx) {
        fz_ignore_error(ctx);
    }

    // Exercise the exact 1x1 fz_draw_device solid-fill & 8-bit image path into BGRA8/RGBA8 (`alpha=1`)
    // across RelativeColorimetric and Perceptual intents (bp=1/0) so concurrent render workers hit
    // already-cached fz_icc_link entries in fz_store.
    fz_irect one_px = fz_make_irect(0, 0, 1, 1);
    for (int d = 0; d < 2; d++) {
        fz_colorspace *dst_cs = dst_spaces[d];
        fz_pixmap *dst_pix = NULL;
        fz_device *dev = NULL;
        fz_path *path = NULL;
        fz_var(dst_pix);
        fz_var(dev);
        fz_var(path);
        fz_try(ctx) {
            dst_pix = fz_new_pixmap_with_bbox(ctx, dst_cs, one_px, NULL, 1);
            fz_clear_pixmap_with_value(ctx, dst_pix, 0xff);
            dev = fz_new_draw_device(ctx, fz_identity, dst_pix);
            path = fz_new_path(ctx);
            fz_moveto(ctx, path, 0.0f, 0.0f);
            fz_lineto(ctx, path, 1.0f, 0.0f);
            fz_lineto(ctx, path, 1.0f, 1.0f);
            fz_lineto(ctx, path, 0.0f, 1.0f);
            fz_closepath(ctx, path);
            for (int i = 0; i < 4; i++) {
                fz_fill_path(ctx, dev, path, 0, fz_identity, cs, src, 1.0f, param_sets[i]);
            }

            if (!fz_colorspace_is_indexed(ctx, cs) && fz_colorspace_n(ctx, cs) > 0) {
                for (int alpha = 0; alpha <= 1; alpha++) {
                    fz_pixmap *src_pix = NULL;
                    fz_image *img = NULL;
                    fz_var(src_pix);
                    fz_var(img);
                    fz_try(ctx) {
                        src_pix = fz_new_pixmap_with_bbox(ctx, cs, one_px, NULL, alpha);
                        fz_clear_pixmap_with_value(ctx, src_pix, 0xff);
                        img = fz_new_image_from_pixmap(ctx, src_pix, NULL);
                        for (int i = 0; i < 4; i++) {
                            fz_fill_image(ctx, dev, img, fz_identity, 1.0f, param_sets[i]);
                        }
                    }
                    fz_always(ctx) {
                        fz_drop_image(ctx, img);
                        fz_drop_pixmap(ctx, src_pix);
                    }
                    fz_catch(ctx) {
                        fz_ignore_error(ctx);
                    }
                }
            }
            fz_close_device(ctx, dev);
        }
        fz_always(ctx) {
            fz_drop_path(ctx, path);
            fz_drop_device(ctx, dev);
            fz_drop_pixmap(ctx, dst_pix);
        }
        fz_catch(ctx) {
            fz_ignore_error(ctx);
        }
    }
}

static void pm_warm_engine_draw_icc_once(pm_engine *engine, fz_context *ctx) {
    if (!engine || !ctx) {
        return;
    }
    if (__atomic_load_n(&engine->draw_icc_warmed, __ATOMIC_ACQUIRE)) {
        return;
    }
    pthread_mutex_lock(&engine->icc_warm_lock);
    if (!engine->draw_icc_warmed) {
        pm_warm_colorspace_links(ctx, fz_device_gray(ctx));
        pm_warm_colorspace_links(ctx, fz_device_rgb(ctx));
        pm_warm_colorspace_links(ctx, fz_device_cmyk(ctx));
        __atomic_store_n(&engine->draw_icc_warmed, true, __ATOMIC_RELEASE);
    }
    pthread_mutex_unlock(&engine->icc_warm_lock);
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

    if (pthread_mutex_init(&engine->pool_lock, NULL) != 0) {
        for (int i = 0; i < FZ_LOCK_MAX; i++) {
            pthread_mutex_destroy(&engine->mutexes[i]);
        }
        free(engine);
        copy_cstr("Failed to initialize MuPDF context pool mutex", err_buf, err_cap);
        return NULL;
    }

    if (pthread_mutex_init(&engine->icc_warm_lock, NULL) != 0) {
        pthread_mutex_destroy(&engine->pool_lock);
        for (int i = 0; i < FZ_LOCK_MAX; i++) {
            pthread_mutex_destroy(&engine->mutexes[i]);
        }
        free(engine);
        copy_cstr("Failed to initialize MuPDF ICC warm mutex", err_buf, err_cap);
        return NULL;
    }

    engine->locks.user = engine;
    engine->locks.lock = pm_lock_mutex;
    engine->locks.unlock = pm_unlock_mutex;

    size_t store_limit = max_store_bytes > 0 ? max_store_bytes : FZ_STORE_DEFAULT;
    engine->base_ctx = fz_new_context(NULL, &engine->locks, store_limit);
    if (!engine->base_ctx) {
        pthread_mutex_destroy(&engine->icc_warm_lock);
        pthread_mutex_destroy(&engine->pool_lock);
        for (int i = 0; i < FZ_LOCK_MAX; i++) {
            pthread_mutex_destroy(&engine->mutexes[i]);
        }
        free(engine);
        copy_cstr("fz_new_context returned NULL", err_buf, err_cap);
        return NULL;
    }

    fz_try(engine->base_ctx) {
        fz_register_document_handlers(engine->base_ctx);
        // Lightweight default float color-link pre-warm; full 1x1 fz_draw_device ICC warm-up runs
        // lazily once on first display-list compilation so text-only extractor engines stay instant.
        fz_colorspace *bgr = fz_device_bgr(engine->base_ctx);
        float src_gray[1] = {0.0f};
        float src_rgb[3] = {0.0f, 0.0f, 0.0f};
        float src_cmyk[4] = {0.0f, 0.0f, 0.0f, 0.0f};
        float dst_bgr[3] = {0.0f, 0.0f, 0.0f};
        fz_convert_color(engine->base_ctx, fz_device_gray(engine->base_ctx), src_gray, bgr, dst_bgr, NULL, fz_default_color_params);
        fz_convert_color(engine->base_ctx, fz_device_rgb(engine->base_ctx), src_rgb, bgr, dst_bgr, NULL, fz_default_color_params);
        fz_convert_color(engine->base_ctx, fz_device_cmyk(engine->base_ctx), src_cmyk, bgr, dst_bgr, NULL, fz_default_color_params);
    }
    fz_catch(engine->base_ctx) {
        copy_fz_error(engine->base_ctx, err_buf, err_cap);
        fz_drop_context(engine->base_ctx);
        pthread_mutex_destroy(&engine->icc_warm_lock);
        pthread_mutex_destroy(&engine->pool_lock);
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
    pthread_mutex_lock(&engine->pool_lock);
    for (int i = 0; i < engine->ctx_pool_count; i++) {
        if (engine->ctx_pool[i]) {
            fz_drop_context(engine->ctx_pool[i]);
            engine->ctx_pool[i] = NULL;
        }
    }
    engine->ctx_pool_count = 0;
    pthread_mutex_unlock(&engine->pool_lock);

    if (engine->base_ctx) {
        fz_drop_context(engine->base_ctx);
        engine->base_ctx = NULL;
    }
    pthread_mutex_destroy(&engine->icc_warm_lock);
    pthread_mutex_destroy(&engine->pool_lock);
    for (int i = 0; i < FZ_LOCK_MAX; i++) {
        pthread_mutex_destroy(&engine->mutexes[i]);
    }
    free(engine);
}

pm_cancel_token *pm_cancel_token_create(void) {
    pm_cancel_token *token = (pm_cancel_token *)calloc(1, sizeof(pm_cancel_token));
    if (token) {
        token->cookie.progress_max = (size_t)-1;
    }
    return token;
}

void pm_cancel_token_cancel(pm_cancel_token *token) {
    if (!token) {
        return;
    }
    __atomic_store_n(&token->cookie.abort, 1, __ATOMIC_RELEASE);
}

bool pm_cancel_token_is_cancelled(const pm_cancel_token *token) {
    if (!token) {
        return false;
    }
    return __atomic_load_n(&token->cookie.abort, __ATOMIC_ACQUIRE) != 0;
}

void pm_cancel_token_destroy(pm_cancel_token *token) {
    free(token);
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
        pdf_document *pdf = pdf_specifics(doc->ctx, doc->doc);
        if (pdf) {
            pdf_obj *page_obj = pdf_lookup_page_obj(doc->ctx, pdf, page_index);
            fz_rect bounds = fz_empty_rect;
            fz_matrix ctm;
            pdf_page_obj_transform(doc->ctx, page_obj, &bounds, &ctm);
            out_size->width = bounds.x1 - bounds.x0;
            out_size->height = bounds.y1 - bounds.y0;
        } else {
            page = fz_load_page(doc->ctx, doc->doc, page_index);
            fz_rect bounds = fz_bound_page(doc->ctx, page);
            out_size->width = bounds.x1 - bounds.x0;
            out_size->height = bounds.y1 - bounds.y0;
        }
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

int pm_document_all_page_sizes(
    pm_document *doc,
    pm_size *out_sizes,
    size_t count,
    char *err_buf,
    size_t err_cap
) {
    if (!doc || (!out_sizes && count > 0)) {
        copy_cstr("Invalid arguments for pm_document_all_page_sizes", err_buf, err_cap);
        return -1;
    }
    int n = doc->page_count;
    if ((size_t)n > count) {
        n = (int)count;
    }
    if (n <= 0) {
        return 0;
    }

    pdf_document *pdf = pdf_specifics(doc->ctx, doc->doc);
    if (pdf) {
        for (int i = 0; i < n; i++) {
            out_sizes[i].width = 612.0f;
            out_sizes[i].height = 792.0f;
            fz_try(doc->ctx) {
                pdf_obj *page_obj = pdf_lookup_page_obj(doc->ctx, pdf, i);
                fz_rect bounds = fz_empty_rect;
                fz_matrix ctm;
                pdf_page_obj_transform(doc->ctx, page_obj, &bounds, &ctm);
                float w = bounds.x1 - bounds.x0;
                float h = bounds.y1 - bounds.y0;
                if (w > 0.0f && h > 0.0f) {
                    out_sizes[i].width = w;
                    out_sizes[i].height = h;
                }
            }
            fz_catch(doc->ctx) {
                fz_ignore_error(doc->ctx);
                // Keep default Letter size fallback for malformed individual page objects.
            }
        }
        return 0;
    }

    for (int i = 0; i < n; i++) {
        out_sizes[i].width = 612.0f;
        out_sizes[i].height = 792.0f;
        fz_page *page = NULL;
        fz_var(page);
        fz_try(doc->ctx) {
            page = fz_load_page(doc->ctx, doc->doc, i);
            fz_rect bounds = fz_bound_page(doc->ctx, page);
            float w = bounds.x1 - bounds.x0;
            float h = bounds.y1 - bounds.y0;
            if (w > 0.0f && h > 0.0f) {
                out_sizes[i].width = w;
                out_sizes[i].height = h;
            }
        }
        fz_always(doc->ctx) {
            fz_drop_page(doc->ctx, page);
        }
        fz_catch(doc->ctx) {
            fz_ignore_error(doc->ctx);
            // Keep default fallback.
        }
    }
    return 0;
}

int pm_document_title(pm_document *doc, char *out_buf, size_t out_cap) {
    if (!doc || !out_buf || out_cap == 0) {
        return 0;
    }
    out_buf[0] = '\0';
    int len = 0;
    fz_var(len);
    fz_try(doc->ctx) {
        len = fz_lookup_metadata(doc->ctx, doc->doc, FZ_META_INFO_TITLE, out_buf, (int)out_cap);
    }
    fz_catch(doc->ctx) {
        fz_ignore_error(doc->ctx);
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

static void pm_warm_colorspace_dict(fz_context *ctx, pdf_obj *cs_dict) {
    if (!pdf_is_dict(ctx, cs_dict)) {
        return;
    }
    int n = pdf_dict_len(ctx, cs_dict);
    for (int i = 0; i < n; i++) {
        pdf_obj *cs_obj = pdf_dict_get_val(ctx, cs_dict, i);
        if (!cs_obj) {
            continue;
        }
        fz_colorspace *cs = NULL;
        fz_var(cs);
        fz_try(ctx) {
            cs = pdf_load_colorspace(ctx, cs_obj);
            if (cs) {
                pm_warm_colorspace_links(ctx, cs);
            }
        }
        fz_always(ctx) {
            fz_drop_colorspace(ctx, cs);
        }
        fz_catch(ctx) {
            fz_ignore_error(ctx);
        }
    }
}

static void pm_warm_page_colorspaces(fz_context *ctx, fz_document *doc, int page_index) {
    pdf_document *pdf = pdf_specifics(ctx, doc);
    if (!pdf) {
        return;
    }
    fz_try(ctx) {
        pdf_obj *page_obj = pdf_lookup_page_obj(ctx, pdf, page_index);
        pdf_obj *resources = page_obj ? pdf_dict_get_inheritable(ctx, page_obj, PDF_NAME(Resources)) : NULL;
        pdf_obj *cs_dict = resources ? pdf_dict_get(ctx, resources, PDF_NAME(ColorSpace)) : NULL;
        pm_warm_colorspace_dict(ctx, cs_dict);

        // Also warm embedded image/form XObject colorspaces referenced by this page.
        pdf_obj *xobj_dict = resources ? pdf_dict_get(ctx, resources, PDF_NAME(XObject)) : NULL;
        if (pdf_is_dict(ctx, xobj_dict)) {
            int xn = pdf_dict_len(ctx, xobj_dict);
            for (int i = 0; i < xn; i++) {
                pdf_obj *xobj = pdf_dict_get_val(ctx, xobj_dict, i);
                if (!pdf_is_dict(ctx, xobj)) {
                    continue;
                }
                pdf_obj *img_cs = pdf_dict_get(ctx, xobj, PDF_NAME(ColorSpace));
                if (img_cs) {
                    fz_colorspace *cs = NULL;
                    fz_var(cs);
                    fz_try(ctx) {
                        cs = pdf_load_colorspace(ctx, img_cs);
                        if (cs) {
                            pm_warm_colorspace_links(ctx, cs);
                        }
                    }
                    fz_always(ctx) {
                        fz_drop_colorspace(ctx, cs);
                    }
                    fz_catch(ctx) {
                        fz_ignore_error(ctx);
                    }
                }
                pdf_obj *form_res = pdf_dict_get(ctx, xobj, PDF_NAME(Resources));
                if (pdf_is_dict(ctx, form_res)) {
                    pm_warm_colorspace_dict(ctx, pdf_dict_get(ctx, form_res, PDF_NAME(ColorSpace)));
                }
            }
        }
    }
    fz_catch(ctx) {
        fz_ignore_error(ctx);
    }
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

    // Pre-warm default engine draw ICC links once + embedded page/XObject ICC links serially
    // on the document actor before concurrent render workers execute this display list.
    pm_warm_engine_draw_icc_once(doc->engine, doc->ctx);
    pm_warm_page_colorspaces(doc->ctx, doc->doc, page_index);

    fz_page *page = NULL;
    fz_display_list *list = NULL;
    fz_device *dev = NULL;
    fz_rect bounds = fz_empty_rect;
    fz_var(page);
    fz_var(list);
    fz_var(dev);
    fz_var(bounds);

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

    if (pthread_mutex_init(&wrapped->stext_lock, NULL) != 0) {
        fz_drop_display_list(doc->ctx, list);
        free(wrapped);
        copy_cstr("Failed to initialize display list stext mutex", err_buf, err_cap);
        return NULL;
    }

    wrapped->list = list;
    wrapped->size.width = bounds.x1 - bounds.x0;
    wrapped->size.height = bounds.y1 - bounds.y0;
    wrapped->origin_x = bounds.x0;
    wrapped->origin_y = bounds.y0;
    wrapped->stext = NULL;
    return wrapped;
}

void pm_display_list_destroy(pm_engine *engine, pm_display_list *list) {
    if (!list) {
        return;
    }
    if (engine && engine->base_ctx) {
        fz_context *ctx = pm_acquire_ctx(engine);
        if (ctx) {
            if (list->stext) {
                fz_drop_stext_page(ctx, list->stext);
                list->stext = NULL;
            }
            if (list->list) {
                fz_drop_display_list(ctx, list->list);
                list->list = NULL;
            }
            pm_release_ctx(engine, ctx);
        }
    }
    pthread_mutex_destroy(&list->stext_lock);
    free(list);
}

pm_size pm_display_list_size(const pm_display_list *list) {
    pm_size zero = {0, 0};
    return list ? list->size : zero;
}

/// Caller MUST hold `list->stext_lock` and pass a valid cloned `ctx`.
/// Lazily constructs and caches an immutable `fz_stext_page` with `FZ_STEXT_CLIP | FZ_STEXT_DEHYPHENATE`.
static fz_stext_page *pm_display_list_get_stext_locked(fz_context *ctx, pm_display_list *list) {
    if (list->stext) {
        return list->stext;
    }
    fz_stext_options opts = {0};
    opts.flags = FZ_STEXT_CLIP | FZ_STEXT_DEHYPHENATE;
    list->stext = fz_new_stext_page_from_display_list(ctx, list->list, &opts);
    return list->stext;
}

static void pm_invert_rgba_luminance_scalar(uint8_t *rgba, size_t pixel_count) {
    uint8_t *p = rgba;
    for (size_t i = 0; i < pixel_count; i++, p += 4) {
        uint8_t c0 = p[0];
        uint8_t c1 = p[1];
        uint8_t c2 = p[2];
        uint8_t hi = c0 > c1 ? (c0 > c2 ? c0 : c2) : (c1 > c2 ? c1 : c2);
        uint8_t lo = c0 < c1 ? (c0 < c2 ? c0 : c2) : (c1 < c2 ? c1 : c2);
        // Exact unsigned rewrite of `k = 255 - hi - lo; c' = c + k` with zero signed overflow:
        // `c' = (255 - hi) + (c - lo)`, guaranteed within [0, 255] because lo <= c <= hi <= 255.
        uint8_t inv_hi = (uint8_t)(255u - hi);
        p[0] = (uint8_t)(inv_hi + (uint8_t)(c0 - lo));
        p[1] = (uint8_t)(inv_hi + (uint8_t)(c1 - lo));
        p[2] = (uint8_t)(inv_hi + (uint8_t)(c2 - lo));
    }
}

static void pm_invert_rgba_luminance_inplace(uint8_t *rgba, size_t pixel_count) {
    if (!rgba || pixel_count == 0) {
        return;
    }
#if defined(__aarch64__)
    const uint8x16_t v255 = vdupq_n_u8(255);
    size_t i = 0;
    size_t vec_end = pixel_count & ~(size_t)15;
    for (; i < vec_end; i += 16) {
        uint8_t *p = rgba + i * 4;
        uint8x16x4_t px = vld4q_u8(p);
        uint8x16_t c0 = px.val[0];
        uint8x16_t c1 = px.val[1];
        uint8x16_t c2 = px.val[2];
        uint8x16_t hi = vmaxq_u8(vmaxq_u8(c0, c1), c2);
        uint8x16_t lo = vminq_u8(vminq_u8(c0, c1), c2);
        uint8x16_t inv_hi = vsubq_u8(v255, hi);
        px.val[0] = vaddq_u8(inv_hi, vsubq_u8(c0, lo));
        px.val[1] = vaddq_u8(inv_hi, vsubq_u8(c1, lo));
        px.val[2] = vaddq_u8(inv_hi, vsubq_u8(c2, lo));
        // px.val[3] (alpha) preserved unchanged.
        vst4q_u8(p, px);
    }
    if (i < pixel_count) {
        pm_invert_rgba_luminance_scalar(rgba + i * 4, pixel_count - i);
    }
#else
    pm_invert_rgba_luminance_scalar(rgba, pixel_count);
#endif
}

static void pm_invert_rgba_premultiplied_scalar(uint8_t *rgba, size_t pixel_count) {
    uint8_t *p = rgba;
    for (size_t i = 0; i < pixel_count; i++, p += 4) {
        uint8_t c0 = p[0];
        uint8_t c1 = p[1];
        uint8_t c2 = p[2];
        uint8_t a = p[3];
        uint8_t hi = c0 > c1 ? (c0 > c2 ? c0 : c2) : (c1 > c2 ? c1 : c2);
        uint8_t lo = c0 < c1 ? (c0 < c2 ? c0 : c2) : (c1 < c2 ? c1 : c2);
        uint8_t inv_hi = a > hi ? (uint8_t)(a - hi) : 0u;
        uint16_t r0 = (uint16_t)inv_hi + (uint16_t)(c0 - lo);
        uint16_t r1 = (uint16_t)inv_hi + (uint16_t)(c1 - lo);
        uint16_t r2 = (uint16_t)inv_hi + (uint16_t)(c2 - lo);
        p[0] = (uint8_t)(r0 > a ? a : r0);
        p[1] = (uint8_t)(r1 > a ? a : r1);
        p[2] = (uint8_t)(r2 > a ? a : r2);
    }
}

static void pm_invert_rgba_premultiplied_inplace(uint8_t *rgba, size_t pixel_count) {
    if (!rgba || pixel_count == 0) {
        return;
    }
#if defined(__aarch64__)
    size_t i = 0;
    size_t vec_end = pixel_count & ~(size_t)15;
    for (; i < vec_end; i += 16) {
        uint8_t *p = rgba + i * 4;
        uint8x16x4_t px = vld4q_u8(p);
        uint8x16_t c0 = px.val[0];
        uint8x16_t c1 = px.val[1];
        uint8x16_t c2 = px.val[2];
        uint8x16_t alpha = px.val[3];
        uint8x16_t hi = vmaxq_u8(vmaxq_u8(c0, c1), c2);
        uint8x16_t lo = vminq_u8(vminq_u8(c0, c1), c2);
        uint8x16_t inv_hi = vqsubq_u8(alpha, hi);
        px.val[0] = vminq_u8(vqaddq_u8(inv_hi, vsubq_u8(c0, lo)), alpha);
        px.val[1] = vminq_u8(vqaddq_u8(inv_hi, vsubq_u8(c1, lo)), alpha);
        px.val[2] = vminq_u8(vqaddq_u8(inv_hi, vsubq_u8(c2, lo)), alpha);
        vst4q_u8(p, px);
    }
    if (i < pixel_count) {
        pm_invert_rgba_premultiplied_scalar(rgba + i * 4, pixel_count - i);
    }
#else
    pm_invert_rgba_premultiplied_scalar(rgba, pixel_count);
#endif
}

static void pm_invert_argb_scalar(uint8_t *argb, size_t pixel_count, bool premultiplied) {
    uint8_t *p = argb;
    for (size_t i = 0; i < pixel_count; i++, p += 4) {
        uint8_t limit = premultiplied ? p[0] : 255u;
        uint8_t c1 = p[1];
        uint8_t c2 = p[2];
        uint8_t c3 = p[3];
        uint8_t hi = c1 > c2 ? (c1 > c3 ? c1 : c3) : (c2 > c3 ? c2 : c3);
        uint8_t lo = c1 < c2 ? (c1 < c3 ? c1 : c3) : (c2 < c3 ? c2 : c3);
        uint8_t inv_hi = limit > hi ? (uint8_t)(limit - hi) : 0u;
        uint16_t r1 = (uint16_t)inv_hi + (uint16_t)(c1 - lo);
        uint16_t r2 = (uint16_t)inv_hi + (uint16_t)(c2 - lo);
        uint16_t r3 = (uint16_t)inv_hi + (uint16_t)(c3 - lo);
        p[1] = (uint8_t)(r1 > limit ? limit : r1);
        p[2] = (uint8_t)(r2 > limit ? limit : r2);
        p[3] = (uint8_t)(r3 > limit ? limit : r3);
    }
}

void pm_invert_rgba_buffer_inplace(uint8_t *rgba, size_t pixel_count) {
    pm_invert_rgba_luminance_inplace(rgba, pixel_count);
}

void pm_invert_rgba_premultiplied_buffer_inplace(uint8_t *rgba, size_t pixel_count) {
    pm_invert_rgba_premultiplied_inplace(rgba, pixel_count);
}

void pm_invert_argb_buffer_inplace(uint8_t *argb, size_t pixel_count, bool premultiplied) {
    if (!argb || pixel_count == 0) {
        return;
    }
#if defined(__aarch64__)
    const uint8x16_t v255 = vdupq_n_u8(255);
    size_t i = 0;
    size_t vec_end = pixel_count & ~(size_t)15;
    for (; i < vec_end; i += 16) {
        uint8_t *p = argb + i * 4;
        uint8x16x4_t px = vld4q_u8(p);
        uint8x16_t limit = premultiplied ? px.val[0] : v255;
        uint8x16_t c1 = px.val[1];
        uint8x16_t c2 = px.val[2];
        uint8x16_t c3 = px.val[3];
        uint8x16_t hi = vmaxq_u8(vmaxq_u8(c1, c2), c3);
        uint8x16_t lo = vminq_u8(vminq_u8(c1, c2), c3);
        uint8x16_t inv_hi = vqsubq_u8(limit, hi);
        px.val[1] = vminq_u8(vqaddq_u8(inv_hi, vsubq_u8(c1, lo)), limit);
        px.val[2] = vminq_u8(vqaddq_u8(inv_hi, vsubq_u8(c2, lo)), limit);
        px.val[3] = vminq_u8(vqaddq_u8(inv_hi, vsubq_u8(c3, lo)), limit);
        vst4q_u8(p, px);
    }
    if (i < pixel_count) {
        pm_invert_argb_scalar(argb + i * 4, pixel_count - i, premultiplied);
    }
#else
    pm_invert_argb_scalar(argb, pixel_count, premultiplied);
#endif
}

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
) {
    if (!engine || !list || !out_bitmap || scale <= 0.0f || tile_w <= 0 || tile_h <= 0) {
        copy_cstr("Invalid tile render arguments", err_buf, err_cap);
        return -1;
    }

    memset(out_bitmap, 0, sizeof(*out_bitmap));

    if (cancel_token && pm_cancel_token_is_cancelled(cancel_token)) {
        return 1;
    }

    size_t stride = (size_t)tile_w * 4;
    if (tile_h > 0 && stride > SIZE_MAX / (size_t)tile_h) {
        copy_cstr("Tile bitmap dimensions overflow", err_buf, err_cap);
        return -1;
    }
    size_t byte_count = stride * (size_t)tile_h;
    uint8_t *pixels = (uint8_t *)malloc(byte_count);
    if (!pixels) {
        copy_cstr("Out of memory allocating tile bitmap", err_buf, err_cap);
        return -1;
    }

    fz_context *ctx = pm_acquire_ctx(engine);
    if (!ctx) {
        free(pixels);
        copy_cstr("fz_clone_context returned NULL", err_buf, err_cap);
        return -1;
    }

    fz_pixmap *pix = NULL;
    fz_device *dev = NULL;
    bool was_cancelled = false;
    fz_var(pix);
    fz_var(dev);
    fz_var(pixels);
    fz_var(was_cancelled);

    fz_try(ctx) {
        fz_irect bbox = fz_make_irect(tile_x, tile_y, tile_x + tile_w, tile_y + tile_h);
        // Zero-copy Apple Silicon BGRA8 premultiplied opaque buffer: MuPDF draws directly into `pixels`.
        pix = fz_new_pixmap_with_bbox_and_data(ctx, fz_device_bgr(ctx), bbox, NULL, 1, pixels);
        fz_clear_pixmap_with_value(ctx, pix, 0xff);

        fz_matrix ctm = fz_concat(
            fz_translate(-list->origin_x, -list->origin_y),
            fz_scale(scale, scale)
        );
        fz_cookie *cookie = cancel_token ? &cancel_token->cookie : NULL;
        dev = fz_new_draw_device(ctx, fz_identity, pix);
        fz_run_display_list(ctx, list->list, dev, ctm, fz_rect_from_irect(bbox), cookie);
        fz_close_device(ctx, dev);

        if (cancel_token && pm_cancel_token_is_cancelled(cancel_token)) {
            was_cancelled = true;
        } else {
            if (invert_colors) {
                pm_invert_rgba_premultiplied_inplace(pixels, (size_t)pix->w * (size_t)pix->h);
            }
            out_bitmap->pixels = pixels;
            out_bitmap->width = pix->w;
            out_bitmap->height = pix->h;
            out_bitmap->stride = (int)pix->stride;
            pixels = NULL;
        }
    }
    fz_always(ctx) {
        fz_drop_device(ctx, dev);
        fz_drop_pixmap(ctx, pix);
    }
    fz_catch(ctx) {
        free(pixels);
        if (cancel_token && pm_cancel_token_is_cancelled(cancel_token)) {
            fz_ignore_error(ctx);
            pm_release_ctx(engine, ctx);
            return 1;
        }
        copy_fz_error(ctx, err_buf, err_cap);
        pm_release_ctx(engine, ctx);
        return -1;
    }

    pm_release_ctx(engine, ctx);
    if (was_cancelled) {
        free(pixels);
        return 1;
    }
    return 0;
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
    return pm_render_display_list_tile_cancellable(
        engine,
        list,
        scale,
        tile_x,
        tile_y,
        tile_w,
        tile_h,
        invert_colors,
        NULL,
        out_bitmap,
        err_buf,
        err_cap
    );
}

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
) {
    if (!engine || !path || !out_bitmap || dpi <= 0.0f || page_index < 0) {
        copy_cstr("Invalid single-page render arguments", err_buf, err_cap);
        return -1;
    }

    memset(out_bitmap, 0, sizeof(*out_bitmap));
    if (out_page_count) {
        *out_page_count = 0;
    }

    fz_context *ctx = pm_acquire_ctx(engine);
    if (!ctx) {
        copy_cstr("fz_clone_context returned NULL", err_buf, err_cap);
        return -1;
    }

    fz_document *doc = NULL;
    fz_page *page = NULL;
    fz_pixmap *pix = NULL;
    fz_device *dev = NULL;
    uint8_t *pixels = NULL;
    fz_var(doc);
    fz_var(page);
    fz_var(pix);
    fz_var(dev);
    fz_var(pixels);

    fz_try(ctx) {
        doc = fz_open_document(ctx, path);
        int count = fz_count_pages(ctx, doc);
        if (out_page_count) {
            *out_page_count = count;
        }
        if (page_index >= count) {
            fz_throw(ctx, FZ_ERROR_GENERIC, "Page %d out of range (1..%d)", page_index + 1, count);
        }

        page = fz_load_page(ctx, doc, page_index);
        fz_rect bounds = fz_bound_page(ctx, page);
        float page_w = bounds.x1 - bounds.x0;
        float page_h = bounds.y1 - bounds.y0;
        if (page_w <= 0.0f) {
            page_w = 1.0f;
        }
        if (page_h <= 0.0f) {
            page_h = 1.0f;
        }

        float scale = dpi / 72.0f;
        int tile_x = 0;
        int tile_y = 0;
        int tile_w = 1;
        int tile_h = 1;

        if (has_crop) {
            float x0 = crop_x0 < 0.0f ? 0.0f : (crop_x0 > 0.98f ? 0.98f : crop_x0);
            float y0 = crop_y0 < 0.0f ? 0.0f : (crop_y0 > 0.98f ? 0.98f : crop_y0);
            float x1 = crop_x1 < x0 + 0.02f ? x0 + 0.02f : (crop_x1 > 1.0f ? 1.0f : crop_x1);
            float y1 = crop_y1 < y0 + 0.02f ? y0 + 0.02f : (crop_y1 > 1.0f ? 1.0f : crop_y1);
            float crop_w = x1 - x0;
            float crop_h = y1 - y0;

            float raw_w = page_w * scale * crop_w;
            float raw_h = page_h * scale * crop_h;
            float raw_max = raw_w > raw_h ? raw_w : raw_h;
            if (max_dim > 0.0f && raw_max > max_dim) {
                scale *= max_dim / raw_max;
            }
            float scaled_w = page_w * scale;
            float scaled_h = page_h * scale;
            tile_x = (int)floorf(scaled_w * x0);
            tile_y = (int)floorf(scaled_h * y0);
            if (tile_x < 0) tile_x = 0;
            if (tile_y < 0) tile_y = 0;
            tile_w = (int)ceilf(scaled_w * crop_w);
            tile_h = (int)ceilf(scaled_h * crop_h);
        } else {
            float raw_w = page_w * scale;
            float raw_h = page_h * scale;
            float raw_max = raw_w > raw_h ? raw_w : raw_h;
            if (max_dim > 0.0f && raw_max > max_dim) {
                scale *= max_dim / raw_max;
            }
            tile_w = (int)ceilf(page_w * scale);
            tile_h = (int)ceilf(page_h * scale);
        }

        if (tile_w < 1) tile_w = 1;
        if (tile_h < 1) tile_h = 1;

        size_t stride = (size_t)tile_w * 4;
        if (stride > SIZE_MAX / (size_t)tile_h) {
            fz_throw(ctx, FZ_ERROR_GENERIC, "Rendered page bitmap dimensions overflow");
        }
        pixels = (uint8_t *)malloc(stride * (size_t)tile_h);
        if (!pixels) {
            fz_throw(ctx, FZ_ERROR_GENERIC, "Out of memory allocating rendered page bitmap");
        }

        fz_irect bbox = fz_make_irect(tile_x, tile_y, tile_x + tile_w, tile_y + tile_h);
        pix = fz_new_pixmap_with_bbox_and_data(ctx, fz_device_bgr(ctx), bbox, NULL, 1, pixels);
        fz_clear_pixmap_with_value(ctx, pix, 0xff);

        fz_matrix ctm = fz_concat(
            fz_translate(-bounds.x0, -bounds.y0),
            fz_scale(scale, scale)
        );
        dev = fz_new_draw_device(ctx, fz_identity, pix);
        fz_run_page(ctx, page, dev, ctm, NULL);
        fz_close_device(ctx, dev);

        if (invert_colors) {
            pm_invert_rgba_premultiplied_inplace(pixels, (size_t)pix->w * (size_t)pix->h);
        }

        out_bitmap->pixels = pixels;
        out_bitmap->width = pix->w;
        out_bitmap->height = pix->h;
        out_bitmap->stride = (int)pix->stride;
        pixels = NULL;
    }
    fz_always(ctx) {
        fz_drop_device(ctx, dev);
        fz_drop_pixmap(ctx, pix);
        fz_drop_page(ctx, page);
        fz_drop_document(ctx, doc);
    }
    fz_catch(ctx) {
        free(pixels);
        copy_fz_error(ctx, err_buf, err_cap);
        pm_release_ctx(engine, ctx);
        return -1;
    }

    pm_release_ctx(engine, ctx);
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

    fz_context *ctx = pm_acquire_ctx(engine);
    if (!ctx) {
        copy_cstr("fz_clone_context returned NULL", err_buf, err_cap);
        return -1;
    }

    pm_display_list *mutable_list = (pm_display_list *)list;
    fz_buffer *buf = NULL;
    char *result = NULL;
    fz_var(buf);
    fz_var(result);

    pthread_mutex_lock(&mutable_list->stext_lock);
    fz_try(ctx) {
        fz_stext_page *stext = pm_display_list_get_stext_locked(ctx, mutable_list);
        buf = fz_new_buffer_from_stext_page(ctx, stext);
        const char *str = fz_string_from_buffer(ctx, buf);
        result = strdup(str ? str : "");
        if (!result) {
            fz_throw(ctx, FZ_ERROR_GENERIC, "Out of memory duplicating extracted text");
        }
    }
    fz_always(ctx) {
        fz_drop_buffer(ctx, buf);
    }
    fz_catch(ctx) {
        pthread_mutex_unlock(&mutable_list->stext_lock);
        free(result);
        copy_fz_error(ctx, err_buf, err_cap);
        pm_release_ctx(engine, ctx);
        return -1;
    }
    pthread_mutex_unlock(&mutable_list->stext_lock);

    pm_release_ctx(engine, ctx);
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
        opts.flags = FZ_STEXT_CLIP | FZ_STEXT_DEHYPHENATE;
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

typedef struct search_hit_vec {
    pm_search_hit *items;
    size_t count;
    size_t capacity;
    int page_index;
    float origin_x;
    float origin_y;
    bool oom;
} search_hit_vec;

static int pm_search_callback(fz_context *ctx, void *opaque, int num_quads, fz_quad *hit_bbox) {
    (void)ctx;
    search_hit_vec *vec = (search_hit_vec *)opaque;
    if (!vec || num_quads <= 0 || !hit_bbox) {
        return 0;
    }
    const size_t max_hits_per_page = 16384;
    if (vec->count >= max_hits_per_page) {
        return 1;
    }

    // Merge quads belonging to the same match if multi-line or emit each quad cleanly.
    for (int i = 0; i < num_quads; i++) {
        if (vec->count >= max_hits_per_page) {
            return 1;
        }
        if (vec->count == vec->capacity) {
            size_t next_cap = vec->capacity == 0 ? 16 : vec->capacity * 2;
            if (next_cap > max_hits_per_page) {
                next_cap = max_hits_per_page;
            }
            pm_search_hit *next = (pm_search_hit *)realloc(vec->items, next_cap * sizeof(pm_search_hit));
            if (!next) {
                vec->oom = true;
                return 1;
            }
            vec->items = next;
            vec->capacity = next_cap;
        }
        fz_rect r = fz_rect_from_quad(hit_bbox[i]);
        vec->items[vec->count].page_index = vec->page_index;
        vec->items[vec->count].rect.x0 = r.x0 - vec->origin_x;
        vec->items[vec->count].rect.y0 = r.y0 - vec->origin_y;
        vec->items[vec->count].rect.x1 = r.x1 - vec->origin_x;
        vec->items[vec->count].rect.y1 = r.y1 - vec->origin_y;
        vec->count++;
    }
    return 0;
}

int pm_document_search_page(
    pm_document *doc,
    int page_index,
    const char *query,
    pm_search_hit **out_hits,
    size_t *out_count,
    char *err_buf,
    size_t err_cap
) {
    if (!doc || !doc->ctx || !doc->doc || !query || !out_hits || !out_count
        || page_index < 0 || page_index >= doc->page_count) {
        copy_cstr("Invalid document search page arguments", err_buf, err_cap);
        return -1;
    }
    *out_hits = NULL;
    *out_count = 0;
    if (query[0] == '\0') {
        return 0;
    }

    fz_page *page = NULL;
    fz_stext_page *stext = NULL;
    search_hit_vec vec = {0};
    vec.page_index = page_index;
    fz_var(page);
    fz_var(stext);

    fz_try(doc->ctx) {
        page = fz_load_page(doc->ctx, doc->doc, page_index);
        fz_rect bounds = fz_bound_page(doc->ctx, page);
        vec.origin_x = bounds.x0;
        vec.origin_y = bounds.y0;

        fz_stext_options opts = {0};
        opts.flags = FZ_STEXT_CLIP | FZ_STEXT_DEHYPHENATE;
        stext = fz_new_stext_page_from_page(doc->ctx, page, &opts);

        fz_search_stext_page_cb(doc->ctx, stext, query, pm_search_callback, &vec);
        if (vec.oom) {
            fz_throw(doc->ctx, FZ_ERROR_GENERIC, "Out of memory allocating search hits");
        }
    }
    fz_always(doc->ctx) {
        fz_drop_stext_page(doc->ctx, stext);
        fz_drop_page(doc->ctx, page);
    }
    fz_catch(doc->ctx) {
        free(vec.items);
        copy_fz_error(doc->ctx, err_buf, err_cap);
        return -1;
    }

    *out_hits = vec.items;
    *out_count = vec.count;
    return 0;
}

static int pm_collect_selection_quads_locked(
    fz_context *ctx,
    fz_stext_page *stext,
    fz_point p1,
    fz_point p2,
    float origin_x,
    float origin_y,
    pm_rect **out_rects,
    size_t *out_rect_count
) {
    int cap = 1024;
    const int max_cap = 16384;
    fz_quad *quads = NULL;
    int found = 0;

    while (1) {
        quads = (fz_quad *)fz_malloc_array(ctx, cap, fz_quad);
        found = fz_highlight_selection(ctx, stext, p1, p2, quads, cap);
        if (found < cap || cap >= max_cap) {
            break;
        }
        fz_free(ctx, quads);
        quads = NULL;
        cap *= 2;
        if (cap > max_cap) {
            cap = max_cap;
        }
    }

    pm_rect *rects = NULL;
    if (found > 0) {
        rects = (pm_rect *)malloc((size_t)found * sizeof(pm_rect));
        if (!rects) {
            fz_free(ctx, quads);
            fz_throw(ctx, FZ_ERROR_GENERIC, "Out of memory allocating selection rects");
        }
        for (int i = 0; i < found; i++) {
            fz_rect r = fz_rect_from_quad(quads[i]);
            rects[i].x0 = r.x0 - origin_x;
            rects[i].y0 = r.y0 - origin_y;
            rects[i].x1 = r.x1 - origin_x;
            rects[i].y1 = r.y1 - origin_y;
        }
    }
    fz_free(ctx, quads);
    *out_rects = rects;
    *out_rect_count = found > 0 ? (size_t)found : 0;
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

    fz_context *ctx = pm_acquire_ctx(engine);
    if (!ctx) {
        copy_cstr("fz_clone_context returned NULL", err_buf, err_cap);
        return -1;
    }

    pm_display_list *mutable_list = (pm_display_list *)list;
    char *fz_text = NULL;
    char *text_copy = NULL;
    pm_rect *rects = NULL;
    size_t rect_count = 0;
    fz_var(fz_text);
    fz_var(text_copy);
    fz_var(rects);
    fz_var(rect_count);

    pthread_mutex_lock(&mutable_list->stext_lock);
    fz_try(ctx) {
        fz_stext_page *stext = pm_display_list_get_stext_locked(ctx, mutable_list);

        fz_point p1 = fz_make_point(ax + list->origin_x, ay + list->origin_y);
        fz_point p2 = fz_make_point(bx + list->origin_x, by + list->origin_y);

        fz_text = fz_copy_selection(ctx, stext, p1, p2, 0);
        text_copy = strdup(fz_text ? fz_text : "");
        if (!text_copy) {
            fz_throw(ctx, FZ_ERROR_GENERIC, "Out of memory duplicating selection text");
        }

        pm_collect_selection_quads_locked(
            ctx, stext, p1, p2, list->origin_x, list->origin_y, &rects, &rect_count
        );
    }
    fz_always(ctx) {
        if (fz_text) {
            fz_free(ctx, fz_text);
        }
    }
    fz_catch(ctx) {
        pthread_mutex_unlock(&mutable_list->stext_lock);
        free(text_copy);
        free(rects);
        copy_fz_error(ctx, err_buf, err_cap);
        pm_release_ctx(engine, ctx);
        return -1;
    }
    pthread_mutex_unlock(&mutable_list->stext_lock);

    pm_release_ctx(engine, ctx);
    *out_utf8 = text_copy;
    *out_rects = rects;
    *out_rect_count = rect_count;
    return 0;
}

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
) {
    if (!engine || !list || !out_utf8 || !out_rects || !out_rect_count) {
        copy_cstr("Invalid snap selection arguments", err_buf, err_cap);
        return -1;
    }
    *out_utf8 = NULL;
    *out_rects = NULL;
    *out_rect_count = 0;

    int fz_mode = FZ_SELECT_WORDS;
    if (mode == PM_SELECT_CHARS) {
        fz_mode = FZ_SELECT_CHARS;
    } else if (mode == PM_SELECT_LINES) {
        fz_mode = FZ_SELECT_LINES;
    }

    fz_context *ctx = pm_acquire_ctx(engine);
    if (!ctx) {
        copy_cstr("fz_clone_context returned NULL", err_buf, err_cap);
        return -1;
    }

    pm_display_list *mutable_list = (pm_display_list *)list;
    char *fz_text = NULL;
    char *text_copy = NULL;
    pm_rect *rects = NULL;
    size_t rect_count = 0;
    fz_var(fz_text);
    fz_var(text_copy);
    fz_var(rects);
    fz_var(rect_count);

    pthread_mutex_lock(&mutable_list->stext_lock);
    fz_try(ctx) {
        fz_stext_page *stext = pm_display_list_get_stext_locked(ctx, mutable_list);

        fz_point p1 = fz_make_point(x + list->origin_x, y + list->origin_y);
        fz_point p2 = p1;
        (void)fz_snap_selection(ctx, stext, &p1, &p2, fz_mode);

        fz_text = fz_copy_selection(ctx, stext, p1, p2, 0);
        text_copy = strdup(fz_text ? fz_text : "");
        if (!text_copy) {
            fz_throw(ctx, FZ_ERROR_GENERIC, "Out of memory duplicating snapped selection text");
        }

        pm_collect_selection_quads_locked(
            ctx, stext, p1, p2, list->origin_x, list->origin_y, &rects, &rect_count
        );
    }
    fz_always(ctx) {
        if (fz_text) {
            fz_free(ctx, fz_text);
        }
    }
    fz_catch(ctx) {
        pthread_mutex_unlock(&mutable_list->stext_lock);
        free(text_copy);
        free(rects);
        copy_fz_error(ctx, err_buf, err_cap);
        pm_release_ctx(engine, ctx);
        return -1;
    }
    pthread_mutex_unlock(&mutable_list->stext_lock);

    pm_release_ctx(engine, ctx);
    *out_utf8 = text_copy;
    *out_rects = rects;
    *out_rect_count = rect_count;
    return 0;
}

static size_t pm_encode_utf8(int cp, char out[4]) {
    if (cp < 0 || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) {
        cp = 0xFFFD;
    }
    if (cp < 0x80) {
        out[0] = (char)cp;
        return 1;
    } else if (cp < 0x800) {
        out[0] = (char)(0xC0 | (cp >> 6));
        out[1] = (char)(0x80 | (cp & 0x3F));
        return 2;
    } else if (cp < 0x10000) {
        out[0] = (char)(0xE0 | (cp >> 12));
        out[1] = (char)(0x80 | ((cp >> 6) & 0x3F));
        out[2] = (char)(0x80 | (cp & 0x3F));
        return 3;
    } else {
        out[0] = (char)(0xF0 | (cp >> 18));
        out[1] = (char)(0x80 | ((cp >> 12) & 0x3F));
        out[2] = (char)(0x80 | ((cp >> 6) & 0x3F));
        out[3] = (char)(0x80 | (cp & 0x3F));
        return 4;
    }
}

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
) {
    if (!engine || !list || !out_line_utf8 || !out_char_rects || !out_char_count || !out_hit_char_index) {
        copy_cstr("Invalid extract line chars arguments", err_buf, err_cap);
        return -1;
    }
    *out_line_utf8 = NULL;
    *out_char_rects = NULL;
    *out_char_count = 0;
    *out_hit_char_index = -1;

    fz_context *ctx = pm_acquire_ctx(engine);
    if (!ctx) {
        copy_cstr("fz_clone_context returned NULL", err_buf, err_cap);
        return -1;
    }

    pm_display_list *mutable_list = (pm_display_list *)list;
    char *utf8 = NULL;
    pm_rect *rects = NULL;
    size_t char_count = 0;
    int hit_index = -1;
    fz_var(utf8);
    fz_var(rects);
    fz_var(char_count);
    fz_var(hit_index);

    pthread_mutex_lock(&mutable_list->stext_lock);
    fz_try(ctx) {
        fz_stext_page *stext = pm_display_list_get_stext_locked(ctx, mutable_list);
        float px = x + list->origin_x;
        float py = y + list->origin_y;

        fz_stext_line *best_line = NULL;
        float best_line_dist = 1e9f;

        for (fz_stext_block *block = stext->first_block; block != NULL; block = block->next) {
            if (block->type != FZ_STEXT_BLOCK_TEXT) {
                continue;
            }
            for (fz_stext_line *line = block->u.t.first_line; line != NULL; line = line->next) {
                fz_rect lb = line->bbox;
                if (fz_is_empty_rect(lb)) {
                    continue;
                }
                float dx = 0.0f;
                if (px < lb.x0) dx = lb.x0 - px;
                else if (px > lb.x1) dx = px - lb.x1;
                float dy = 0.0f;
                if (py < lb.y0) dy = lb.y0 - py;
                else if (py > lb.y1) dy = py - lb.y1;
                float dist = dx * dx + dy * dy;
                if (dist < best_line_dist && dx <= 8.0f && dy <= 8.0f) {
                    best_line_dist = dist;
                    best_line = line;
                }
            }
        }

        if (best_line) {
            size_t count = 0;
            for (fz_stext_char *ch = best_line->first_char; ch != NULL; ch = ch->next) {
                count++;
            }
            if (count > 0) {
                rects = (pm_rect *)malloc(count * sizeof(pm_rect));
                utf8 = (char *)malloc(count * 4 + 1);
                if (!rects || !utf8) {
                    fz_throw(ctx, FZ_ERROR_GENERIC, "Out of memory allocating line char buffer");
                }
                size_t utf8_len = 0;
                size_t idx = 0;
                float best_char_dist = 1e9f;
                for (fz_stext_char *ch = best_line->first_char; ch != NULL; ch = ch->next) {
                    fz_rect cr = fz_rect_from_quad(ch->quad);
                    rects[idx].x0 = cr.x0 - list->origin_x;
                    rects[idx].y0 = cr.y0 - list->origin_y;
                    rects[idx].x1 = cr.x1 - list->origin_x;
                    rects[idx].y1 = cr.y1 - list->origin_y;

                    float cx = (cr.x0 + cr.x1) * 0.5f;
                    float cy = (cr.y0 + cr.y1) * 0.5f;
                    float cd = (px - cx) * (px - cx) + (py - cy) * (py - cy);
                    if (cd < best_char_dist) {
                        best_char_dist = cd;
                        hit_index = (int)idx;
                    }

                    char enc[4];
                    size_t nbytes = pm_encode_utf8(ch->c, enc);
                    memcpy(utf8 + utf8_len, enc, nbytes);
                    utf8_len += nbytes;
                    idx++;
                }
                utf8[utf8_len] = '\0';
                char_count = count;
            }
        }
    }
    fz_catch(ctx) {
        pthread_mutex_unlock(&mutable_list->stext_lock);
        free(utf8);
        free(rects);
        copy_fz_error(ctx, err_buf, err_cap);
        pm_release_ctx(engine, ctx);
        return -1;
    }
    pthread_mutex_unlock(&mutable_list->stext_lock);

    pm_release_ctx(engine, ctx);
    *out_line_utf8 = utf8;
    *out_char_rects = rects;
    *out_char_count = char_count;
    *out_hit_char_index = hit_index;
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

    fz_context *ctx = pm_acquire_ctx(engine);
    if (!ctx) {
        copy_cstr("fz_clone_context returned NULL", err_buf, err_cap);
        return -1;
    }

    pm_display_list *mutable_list = (pm_display_list *)list;
    pm_rect *rects = NULL;
    size_t count = 0;
    size_t capacity = 0;
    fz_var(rects);
    fz_var(count);
    fz_var(capacity);

    pthread_mutex_lock(&mutable_list->stext_lock);
    fz_try(ctx) {
        fz_stext_page *stext = pm_display_list_get_stext_locked(ctx, mutable_list);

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
                    // Tightened from 1.45x/12pt to 1.25x/10.5pt so narrow 2-column Chinese gutters
                    // stay cleanly split while normal English word spacing (~0.3x) stays bridged.
                    float max_gap = ref_size * 1.25f;
                    if (max_gap < 10.5f) {
                        max_gap = 10.5f;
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
    fz_catch(ctx) {
        pthread_mutex_unlock(&mutable_list->stext_lock);
        free(rects);
        copy_fz_error(ctx, err_buf, err_cap);
        pm_release_ctx(engine, ctx);
        return -1;
    }
    pthread_mutex_unlock(&mutable_list->stext_lock);

    pm_release_ctx(engine, ctx);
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

    fz_context *ctx = pm_acquire_ctx(engine);
    if (!ctx) {
        copy_cstr("fz_clone_context returned NULL", err_buf, err_cap);
        return -1;
    }

    pm_display_list *mutable_list = (pm_display_list *)list;
    search_hit_vec vec = {0};
    vec.page_index = page_index;
    vec.origin_x = list->origin_x;
    vec.origin_y = list->origin_y;

    pthread_mutex_lock(&mutable_list->stext_lock);
    fz_try(ctx) {
        fz_stext_page *stext = pm_display_list_get_stext_locked(ctx, mutable_list);
        fz_search_stext_page_cb(ctx, stext, query, pm_search_callback, &vec);
        if (vec.oom) {
            fz_throw(ctx, FZ_ERROR_GENERIC, "Out of memory allocating search hits");
        }
    }
    fz_catch(ctx) {
        pthread_mutex_unlock(&mutable_list->stext_lock);
        free(vec.items);
        copy_fz_error(ctx, err_buf, err_cap);
        pm_release_ctx(engine, ctx);
        return -1;
    }
    pthread_mutex_unlock(&mutable_list->stext_lock);

    pm_release_ctx(engine, ctx);
    *out_hits = vec.items;
    *out_count = vec.count;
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
