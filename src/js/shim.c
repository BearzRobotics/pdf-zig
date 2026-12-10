/* SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception */
/* The narrow way into QuickJS-ng that `pdf_js` uses (decision 0026). Only strings
   and bytes cross it; every JSValue stays here. `engine.zig` declares the same
   functions and types. */

#include <string.h>
#include "quickjs.h"

#define PZ_EXPORT __attribute__((visibility("hidden")))

typedef struct PzHost {
    void *opaque;
    /* The engine's memory. `usable_size` gives what was asked for. */
    void *(*calloc)(void *opaque, size_t count, size_t size);
    void *(*malloc)(void *opaque, size_t size);
    void (*free)(void *opaque, void *ptr);
    void *(*realloc)(void *opaque, void *ptr, size_t size);
    size_t (*usable_size)(const void *ptr);
    /* Nonzero ends the script that is running. */
    int (*interrupted)(void *opaque);
    /* The source of a module, ended by a zero byte, or NULL. */
    const char *(*source)(void *opaque, const char *name, size_t *len);
    /* A script calls its host. `args` is a JSON array. Zero means an error;
       `out` may be left NULL for no result, else is JSON, ended by a zero byte,
       and stays valid until the next call. */
    int (*call)(void *opaque, const char *name, size_t name_len,
                const char *args, size_t args_len,
                const char **out, size_t *out_len);
} PzHost;

typedef struct PzEngine {
    PzHost host;
    JSRuntime *rt;
    JSContext *ctx;
    /* The function the scripting layer gives to be called with events. */
    JSValue dispatch;
    /* The last result or error, held until the next call. */
    const char *text;
    int uncatchable;
} PzEngine;

static int pz_interrupt(JSContext *ctx, void *opaque)
{
    PzEngine *e = opaque;
    (void)ctx;
    return e->host.interrupted(e->host.opaque);
}

static void pz_release_text(PzEngine *e)
{
    if (e->text) {
        JS_FreeCString(e->ctx, e->text);
        e->text = NULL;
    }
}

/* `callExternalFunction(name, args)`. */
static JSValue pz_external(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv)
{
    PzEngine *e = JS_GetContextOpaque(ctx);
    const char *name = NULL, *args = NULL, *out = NULL;
    size_t name_len = 0, args_len = 0, out_len = 0;
    JSValue json, result = JS_UNDEFINED;
    (void)this_val;
    if (argc < 1)
        return JS_UNDEFINED;
    name = JS_ToCStringLen(ctx, &name_len, argv[0]);
    if (!name)
        return JS_EXCEPTION;
    json = argc > 1 ? JS_JSONStringify(ctx, argv[1], JS_UNDEFINED, JS_UNDEFINED) : JS_UNDEFINED;
    if (JS_IsException(json)) {
        JS_FreeCString(ctx, name);
        return JS_EXCEPTION;
    }
    if (!JS_IsUndefined(json)) {
        args = JS_ToCStringLen(ctx, &args_len, json);
        if (!args) {
            result = JS_EXCEPTION;
            goto done;
        }
    }
    if (!e->host.call(e->host.opaque, name, name_len, args ? args : "", args_len, &out, &out_len))
        result = JS_ThrowInternalError(ctx, "the host could not answer");
    else if (out)
        result = JS_ParseJSON(ctx, out, out_len, "<host>");
done:
    if (args)
        JS_FreeCString(ctx, args);
    JS_FreeValue(ctx, json);
    JS_FreeCString(ctx, name);
    return result;
}

static JSModuleDef *pz_load(JSContext *ctx, const char *name, void *opaque)
{
    PzEngine *e = opaque;
    size_t len = 0;
    const char *source = e->host.source(e->host.opaque, name, &len);
    JSValue compiled;
    JSModuleDef *def;
    if (!source) {
        JS_ThrowReferenceError(ctx, "no module %s", name);
        return NULL;
    }
    compiled = JS_Eval(ctx, source, len, name, JS_EVAL_TYPE_MODULE | JS_EVAL_FLAG_COMPILE_ONLY);
    if (JS_IsException(compiled))
        return NULL;
    def = JS_VALUE_GET_PTR(compiled);
    JS_FreeValue(ctx, compiled);
    return def;
}

PZ_EXPORT void pz_free(PzEngine *e)
{
    PzHost host = e->host;
    if (e->ctx) {
        pz_release_text(e);
        JS_FreeValue(e->ctx, e->dispatch);
        JS_FreeContext(e->ctx);
    }
    if (e->rt)
        JS_FreeRuntime(e->rt);
    host.free(host.opaque, e);
}

PZ_EXPORT PzEngine *pz_new(const PzHost *host, size_t memory_limit, size_t stack_limit)
{
    PzEngine *e = host->calloc(host->opaque, 1, sizeof(*e));
    JSMallocFunctions mf;
    JSValue global;
    if (!e)
        return NULL;
    e->host = *host;
    e->dispatch = JS_UNDEFINED;
    mf.js_calloc = host->calloc;
    mf.js_malloc = host->malloc;
    mf.js_free = host->free;
    mf.js_realloc = host->realloc;
    mf.js_malloc_usable_size = host->usable_size;
    e->rt = JS_NewRuntime2(&mf, host->opaque);
    if (!e->rt)
        goto fail;
    JS_SetMemoryLimit(e->rt, memory_limit);
    JS_SetMaxStackSize(e->rt, stack_limit);
    JS_SetInterruptHandler(e->rt, pz_interrupt, e);
    JS_SetModuleLoaderFunc(e->rt, NULL, pz_load, e);
    e->ctx = JS_NewContext(e->rt);
    if (!e->ctx)
        goto fail;
    JS_SetContextOpaque(e->ctx, e);
    global = JS_GetGlobalObject(e->ctx);
    if (JS_SetPropertyStr(e->ctx, global, "callExternalFunction",
                          JS_NewCFunction(e->ctx, pz_external, "callExternalFunction", 2)) < 0) {
        JS_FreeValue(e->ctx, global);
        goto fail;
    }
    JS_FreeValue(e->ctx, global);
    return e;
fail:
    pz_free(e);
    return NULL;
}

/* Keeps the pending exception's text. */
static int pz_fail(PzEngine *e)
{
    JSValue exception = JS_GetException(e->ctx);
    pz_release_text(e);
    e->uncatchable = JS_IsUncatchableError(exception);
    e->text = JS_ToCString(e->ctx, exception);
    if (!e->text) /* making the text failed too */
        JS_FreeValue(e->ctx, JS_GetException(e->ctx));
    JS_FreeValue(e->ctx, exception);
    return 0;
}

static int pz_jobs(PzEngine *e)
{
    JSContext *other;
    int ran;
    while ((ran = JS_ExecutePendingJob(e->rt, &other)) != 0)
        if (ran < 0)
            return pz_fail(e);
    return 1;
}

/* Runs `source`, ended by a zero byte, and keeps its value as text. */
PZ_EXPORT int pz_eval(PzEngine *e, const char *source, size_t len)
{
    JSValue value;
    JS_UpdateStackTop(e->rt);
    pz_release_text(e);
    value = JS_Eval(e->ctx, source, len, "<script>", JS_EVAL_TYPE_GLOBAL);
    if (JS_IsException(value))
        return pz_fail(e);
    e->text = JS_ToCString(e->ctx, value);
    JS_FreeValue(e->ctx, value);
    if (!e->text)
        return pz_fail(e);
    return pz_jobs(e);
}

/* Runs the module `source`, ended by a zero byte. */
PZ_EXPORT int pz_module(PzEngine *e, const char *name, const char *source, size_t len)
{
    JSValue value;
    int ok = 1;
    JS_UpdateStackTop(e->rt);
    pz_release_text(e);
    value = JS_Eval(e->ctx, source, len, name, JS_EVAL_TYPE_MODULE);
    if (JS_IsException(value))
        return pz_fail(e);
    if (!pz_jobs(e))
        ok = 0;
    else if (JS_PromiseState(e->ctx, value) == JS_PROMISE_REJECTED) {
        JS_Throw(e->ctx, JS_PromiseResult(e->ctx, value));
        ok = pz_fail(e);
    }
    JS_FreeValue(e->ctx, value);
    return ok;
}

/* Runs `source`, whose value is the function that takes events, and keeps it. */
PZ_EXPORT int pz_start(PzEngine *e, const char *source, size_t len)
{
    JSValue value;
    JS_UpdateStackTop(e->rt);
    pz_release_text(e);
    value = JS_Eval(e->ctx, source, len, "<start>", JS_EVAL_TYPE_GLOBAL);
    if (JS_IsException(value))
        return pz_fail(e);
    if (!JS_IsFunction(e->ctx, value)) {
        JS_FreeValue(e->ctx, value);
        JS_ThrowTypeError(e->ctx, "no function to dispatch with");
        return pz_fail(e);
    }
    JS_FreeValue(e->ctx, e->dispatch);
    e->dispatch = value;
    return pz_jobs(e);
}

/* Calls the kept function with a name and one value given as JSON, which ends
   in a zero byte. */
PZ_EXPORT int pz_dispatch(PzEngine *e, const char *name, size_t name_len, const char *json, size_t len)
{
    JSValue args[2], value;
    JS_UpdateStackTop(e->rt);
    pz_release_text(e);
    args[1] = JS_ParseJSON(e->ctx, json, len, "<event>");
    if (JS_IsException(args[1]))
        return pz_fail(e);
    args[0] = JS_NewStringLen(e->ctx, name, name_len);
    if (JS_IsException(args[0])) {
        JS_FreeValue(e->ctx, args[1]);
        return pz_fail(e);
    }
    value = JS_Call(e->ctx, e->dispatch, JS_UNDEFINED, 2, args);
    JS_FreeValue(e->ctx, args[0]);
    JS_FreeValue(e->ctx, args[1]);
    if (JS_IsException(value))
        return pz_fail(e);
    JS_FreeValue(e->ctx, value);
    return pz_jobs(e);
}

/* The last value or error as text, or NULL. */
PZ_EXPORT const char *pz_text(const PzEngine *e)
{
    return e->text;
}

/* Whether the last error was one a script cannot catch: it was interrupted. */
PZ_EXPORT int pz_interrupted(const PzEngine *e)
{
    return e->uncatchable;
}
