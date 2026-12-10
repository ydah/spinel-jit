/* jit.c -- what the walker learns about the methods of the program, for
   the JIT (docs/jit.md).

   Each method of a def (FX_M_DEF) counts its calls. With FLUXPINEL_PROFILE
   set to a path, each one also keeps the kinds of its arguments: a row
   for each combination, the most common FX_PROF_ROWS of them. At the exit
   of the process the rows go to that path as JSON, which `xpin profile`
   and `xpin promote` read. */

#include "fluxpinel.h"

/* The kind of a value, for the rows of a method. The JIT compiles a
   method for one combination of kinds, so two values of one kind must
   be one type for spinel. */
enum {
  FX_T_OTHER, FX_T_NIL, FX_T_BOOL, FX_T_INT, FX_T_BIGINT, FX_T_FLOAT, FX_T_STRING, FX_T_SYMBOL,
  FX_T_ARY_INT, FX_T_ARY_FLT, FX_T_ARY_STR, FX_T_ARY_SYM, FX_T_ARY_PTR, FX_T_ARY_POLY,
  FX_T_HASH_STR_INT, FX_T_HASH_STR_STR, FX_T_HASH_INT_STR, FX_T_HASH_STR_POLY, FX_T_HASH_SYM_POLY,
  FX_T_HASH_POLY_POLY, FX_T_HASH_INT_INT, FX_T_RANGE, FX_T_PROC, FX_T_CLASS, FX_T_KERNEL_OBJ, FX_T_OBJ,
  FX_T_COUNT
};

/* The name of each kind in the JSON. A name with no parenthesis is also
   its RBS type. */
static const char *const fx_type_names[FX_T_COUNT] = {
  "(other)", "nil", "bool", "Integer", "(bignum)", "Float", "String", "Symbol",
  "Array[Integer]", "Array[Float]", "Array[String]", "Array[Symbol]", "(array of objects)", "Array[untyped]",
  "Hash[String, Integer]", "Hash[String, String]", "Hash[Integer, String]", "Hash[String, untyped]",
  "Hash[Symbol, untyped]", "Hash[untyped, untyped]", "Hash[Integer, Integer]", "(range)", "(proc)", "(class)",
  "(kernel object)", "(object)",
};

static int fx_jit_type(sp_RbVal v) {
  switch (v.tag) {
  case SP_TAG_NIL: return FX_T_NIL;
  case SP_TAG_BOOL: return FX_T_BOOL;
  case SP_TAG_INT: return FX_T_INT;
  case SP_TAG_BIGINT: return FX_T_BIGINT;
  case SP_TAG_FLT: return FX_T_FLOAT;
  case SP_TAG_SYM: return FX_T_SYMBOL;
  case SP_TAG_CLASS: return FX_T_CLASS;
  case SP_TAG_OBJ: break;
  default: return FX_T_OTHER;
  }
  switch (v.cls_id) {
  case SP_BUILTIN_STRBUF: return FX_T_STRING;
  case SP_BUILTIN_INT_ARRAY: return FX_T_ARY_INT;
  case SP_BUILTIN_FLT_ARRAY: return FX_T_ARY_FLT;
  case SP_BUILTIN_STR_ARRAY: return FX_T_ARY_STR;
  case SP_BUILTIN_SYM_ARRAY: return FX_T_ARY_SYM;
  case SP_BUILTIN_PTR_ARRAY: return FX_T_ARY_PTR;
  case SP_BUILTIN_POLY_ARRAY: return FX_T_ARY_POLY;
  case SP_BUILTIN_STR_INT_HASH: return FX_T_HASH_STR_INT;
  case SP_BUILTIN_STR_STR_HASH: return FX_T_HASH_STR_STR;
  case SP_BUILTIN_INT_STR_HASH: return FX_T_HASH_INT_STR;
  case SP_BUILTIN_STR_POLY_HASH: return FX_T_HASH_STR_POLY;
  case SP_BUILTIN_SYM_POLY_HASH: return FX_T_HASH_SYM_POLY;
  case SP_BUILTIN_POLY_POLY_HASH: return FX_T_HASH_POLY_POLY;
  case SP_BUILTIN_INT_INT_HASH: return FX_T_HASH_INT_INT;
  case SP_BUILTIN_RANGE: return FX_T_RANGE;
  case SP_BUILTIN_PROC: return FX_T_PROC;
  default: break;
  }
  if (v.cls_id >= FX_CLS_BASE) return FX_T_OBJ;
  if (fx_kernel_cls(v.cls_id)) return FX_T_KERNEL_OBJ;
  return FX_T_OTHER;
}

/* The key of a combination: the kinds of the arguments in order. Two
   calls with the same key have the same kinds. */
static void fx_jit_key(int argc, const sp_RbVal *argv, uint8_t *key) {
  for (int i = 0; i < argc && i < FX_PROF_ARGS; i++) key[i] = (uint8_t)fx_jit_type(argv[i]);
}

/* The rows of each method that the walker has called, while profiling. */
static int fx_prof_on = -1;   /* -1 before the first look at FLUXPINEL_PROFILE */
static FxMethod **fx_prof_methods;
static int fx_prof_n, fx_prof_cap;

static void fx_prof_dump(void);

static int fx_prof_enabled(void) {
  if (SP_LIKELY(fx_prof_on >= 0)) return fx_prof_on;
  const char *p = getenv("FLUXPINEL_PROFILE");
  fx_prof_on = p && *p;
  if (fx_prof_on) atexit(fx_prof_dump);
  return fx_prof_on;
}

/* The row of the kinds of argv in the profile of m, added when it is new.
   NULL when the method has too many combinations or arguments. */
static FxProfRow *fx_prof_args(FxMethod *m, int argc, const sp_RbVal *argv) {
  FxProfile *p = m->prof;
  if (!p) {
    p = m->prof = calloc(1, sizeof *p);
    if (fx_prof_n == fx_prof_cap) {
      fx_prof_cap = fx_prof_cap ? fx_prof_cap * 2 : 64;
      fx_prof_methods = realloc(fx_prof_methods, sizeof *fx_prof_methods * (size_t)fx_prof_cap);
    }
    fx_prof_methods[fx_prof_n++] = m;
  }
  if (argc > FX_PROF_ARGS) p->varied = 1;
  if (p->varied) return NULL;
  uint8_t key[FX_PROF_ARGS] = { 0 };
  fx_jit_key(argc, argv, key);
  for (int i = 0; i < p->nrows; i++) {
    FxProfRow *r = &p->rows[i];
    if (r->argc != argc || memcmp(r->key, key, (size_t)argc)) continue;
    r->count++;
    /* the rows stay in the order of their counts */
    while (i > 0 && p->rows[i - 1].count < r->count) {
      FxProfRow t = p->rows[i - 1];
      p->rows[i - 1] = *r;
      *r = t;
      r = &p->rows[--i];
    }
    return r;
  }
  if (p->nrows == FX_PROF_ROWS) {
    p->varied = 1;
    return NULL;
  }
  FxProfRow *r = &p->rows[p->nrows++];
  r->argc = (uint8_t)argc;
  memcpy(r->key, key, (size_t)argc);
  r->count = 1;
  r->ret = FX_T_COUNT;   /* no return yet */
  return r;
}

/* The kind of the value a call with argv returned. A row that returned
   two kinds has FX_T_OTHER. The row is found again: the calls in the
   body can move the rows. */
static void fx_prof_ret(FxMethod *m, int argc, const sp_RbVal *argv, sp_RbVal v) {
  FxProfile *p = m->prof;
  if (!p || p->varied) return;
  uint8_t key[FX_PROF_ARGS] = { 0 };
  fx_jit_key(argc, argv, key);
  FxProfRow *r = NULL;
  for (int i = 0; i < p->nrows && !r; i++)
    if (p->rows[i].argc == argc && !memcmp(p->rows[i].key, key, (size_t)argc)) r = &p->rows[i];
  if (!r) return;
  int t = fx_jit_type(v);
  if (r->ret == FX_T_COUNT) r->ret = (uint8_t)t;
  else if (r->ret != t) r->ret = FX_T_OTHER;
}

static void fx_json_str(FILE *f, const char *s) {
  fputc('"', f);
  for (; *s; s++) {
    unsigned char c = (unsigned char)*s;
    if (c == '"' || c == '\\') fprintf(f, "\\%c", c);
    else if (c < 0x20) fprintf(f, "\\u%04x", c);
    else fputc(c, f);
  }
  fputc('"', f);
}

/* Writes the profile to the path of FLUXPINEL_PROFILE, at exit. A %p in
   the path is the id of the process, for the runs of a test suite. */
static void fx_prof_dump(void) {
  const char *spec = getenv("FLUXPINEL_PROFILE");
  if (!spec || !*spec) return;
  char path[4096];
  const char *pp = strstr(spec, "%p");
  if (pp) snprintf(path, sizeof path, "%.*s%ld%s", (int)(pp - spec), spec, (long)getpid(), pp + 2);
  else snprintf(path, sizeof path, "%s", spec);
  FILE *f = fopen(path, "w");
  if (!f) {
    fprintf(stderr, "fluxpinel: cannot write the profile to %s\n", path);
    return;
  }
  fputs("{\"version\":1,\"methods\":[", f);
  for (int i = 0; i < fx_prof_n; i++) {
    const FxMethod *m = fx_prof_methods[i];
    const FxProfile *p = m->prof;
    const pm_def_node_t *def = m->def;
    const FxSource *s = fx_source_of((const pm_node_t *)def);
    fputs(i ? ",\n{" : "\n{", f);
    fputs("\"file\":", f);
    fx_json_str(f, s->real ? s->real : s->path);
    fprintf(f, ",\"line\":%d,\"name\":", fx_line((const pm_node_t *)def));
    fx_json_str(f, sp_sym_to_s(m->name));
    fputs(",\"owner\":", f);
    fx_json_str(f, m->owner && m->owner->name ? m->owner->name : "");
    fprintf(f, ",\"module\":%s,\"singleton\":%s,\"calls\":%llu,\"varied\":%s,\"rows\":[",
            m->owner && m->owner->is_module ? "true" : "false", m->sdef ? "true" : "false",
            (unsigned long long)m->calls, p->varied ? "true" : "false");
    for (int j = 0; j < p->nrows; j++) {
      const FxProfRow *r = &p->rows[j];
      fputs(j ? ",{\"args\":[" : "{\"args\":[", f);
      for (int k = 0; k < r->argc; k++) {
        if (k) fputc(',', f);
        fx_json_str(f, fx_type_names[r->key[k]]);
      }
      fputs("],\"ret\":", f);
      if (r->ret == FX_T_COUNT) fputs("null", f);
      else fx_json_str(f, fx_type_names[r->ret]);
      fprintf(f, ",\"count\":%llu}", (unsigned long long)r->count);
    }
    fputs("]}", f);
  }
  fputs("\n]}\n", f);
  fclose(f);
}
