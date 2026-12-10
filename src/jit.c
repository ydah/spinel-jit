/* jit.c -- what the walker learns about the methods of the program, for
   the JIT (docs/jit.md).

   Each method of a def (FX_M_DEF) counts its calls. With FLUXPINEL_PROFILE
   set to a path, each one also keeps the kinds of its arguments: a row
   for each combination, the most common FX_PROF_ROWS of them. At the exit
   of the process the rows go to that path as JSON, which `xpin profile`
   and `xpin promote` read. */

#include "fluxpinel.h"

static FxMethod *fx_table_get(const FxMethodTable *t, sp_sym name);   /* object.c */
static __attribute__((noreturn)) void fx_no_method_args(sp_RbVal self, const char *name, int argc, sp_RbVal *argv,
                                                        int why);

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

/* ---- the native variants of a method (layer 2, docs/jit.md) ----

   A host build whose kernel has the module FxJit (made by `xpin build`
   with jit = "static", or by make test-jit) has a native variant of some
   methods of the program for some kinds of arguments. FxJit.jit_table
   tells them: one line for each variant,

     file TAB line TAB name TAB owner TAB singleton TAB variant TAB kinds TAB deps

   kinds are the kinds of the arguments (fx_type_names) and deps are the
   rows of the variants that the body calls, by their index. A def of the
   program at that file and line gets the variants (fx_jit_attach). A call
   with those kinds runs the variant with no walker lock; any other call
   walks the def. A new def of the name, or of a name that the body calls,
   takes the variant back (fx_jit_redefined). A def in a builtin class
   takes all of them back: spinel compiled its operators as C. */

#define FX_JIT_VARIANTS 4

typedef struct {
  const char *file;
  int line;
  sp_sym name;
  const char *owner;
  int sdef;
  const FxMethod *thunk;      /* the FX_M_EXTM of the variant in FxJit */
  int argc;
  uint8_t key[FX_PROF_ARGS];
  int *deps, ndeps;
  int attached;               /* a def of the program has the row */
  int dead;                   /* a def took the row back */
} FxJitRow;

struct FxJitSet {
  int n;
  int rows[FX_JIT_VARIANTS];
};

static FxJitRow *fx_jit_rows;
static int fx_jit_nrows;
static int fx_jit_off;        /* a def in a builtin class: no variant runs */
static sp_RbVal fx_jit_mod;   /* the module FxJit; a GC root */
static unsigned long long fx_jit_ncalls;   /* the calls that ran a variant */

/* FLUXPINEL_JIT=force tells on stderr how many calls ran a variant. */
static void fx_jit_report(void) {
  fprintf(stderr, "fluxpinel: jit: %llu calls ran a native variant\n", fx_jit_ncalls);
}

static int fx_type_of_name(const char *s, size_t n) {
  for (int t = 0; t < FX_T_COUNT; t++)
    if (strlen(fx_type_names[t]) == n && !memcmp(fx_type_names[t], s, n)) return t;
  return FX_T_OTHER;
}

/* The next field of a line of the table, up to sep. */
static char *fx_jit_field(char **p, char sep) {
  char *s = *p, *e = strchr(s, sep);
  if (e) { *e = 0; *p = e + 1; } else *p = s + strlen(s);
  return s;
}

/* Reads FxJit.jit_table, after fx_host_init. FLUXPINEL_JIT=off leaves the
   table unread, so the walker runs as with no FxJit. */
static void fx_jit_init(void) {
#ifdef FX_KERNEL
  const char *mode = getenv("FLUXPINEL_JIT");
  if (mode && !strcmp(mode, "off")) return;
  FxClass *k = NULL;
  for (int i = 0; i < L.nbuiltins && !k; i++)
    if (fx_kernel_cls(L.builtins[i]->cls_id) && !strcmp(L.builtins[i]->name, "FxJit")) k = L.builtins[i];
  if (!k) return;
  if (mode && !strcmp(mode, "force")) atexit(fx_jit_report);
  fx_jit_mod = fx_class_box(k);
  _sp_gc_root_push((void **)((uintptr_t)&fx_jit_mod | (uintptr_t)1));
  sp_RbVal t;
  if (!sp_ext_send(fx_jit_mod, "jit_table", 0, NULL, &t) || !fx_is_string(t)) return;
  char *text = strdup(sp_poly_recv_s(t, "jit_table")), *p = text;
  int cap = 0;
  while (*p) {
    char *line = fx_jit_field(&p, '\n'), *q = line;
    if (!*line) continue;
    if (fx_jit_nrows == cap) {
      cap = cap ? cap * 2 : 64;
      fx_jit_rows = realloc(fx_jit_rows, sizeof *fx_jit_rows * (size_t)cap);
    }
    FxJitRow *r = &fx_jit_rows[fx_jit_nrows];
    memset(r, 0, sizeof *r);
    r->file = fx_jit_field(&q, '\t');
    r->line = atoi(fx_jit_field(&q, '\t'));
    r->name = sp_sym_intern(fx_jit_field(&q, '\t'));
    r->owner = fx_jit_field(&q, '\t');
    r->sdef = atoi(fx_jit_field(&q, '\t'));
    r->thunk = fx_table_get(&k->smethods, sp_sym_intern(fx_jit_field(&q, '\t')));
    char *kinds = fx_jit_field(&q, '\t');
    while (*kinds && r->argc < FX_PROF_ARGS) {
      char *kd = fx_jit_field(&kinds, ',');
      r->key[r->argc++] = (uint8_t)fx_type_of_name(kd, strlen(kd));
    }
    char *deps = fx_jit_field(&q, '\t');
    while (*deps) {
      r->deps = realloc(r->deps, sizeof *r->deps * (size_t)(r->ndeps + 1));
      r->deps[r->ndeps++] = atoi(fx_jit_field(&deps, ','));
    }
    /* a row with no thunk stays, dead, so the index of each row is the one
       that the calls of the unit pass to jit_ok and jit_call */
    if (!r->thunk || r->thunk->kind != FX_M_EXTM) r->thunk = NULL;
    fx_jit_nrows++;
  }
#endif
}

/* A def of the program: the variants of the rows of its file, line and
   name. */
static void fx_jit_attach(const FxClass *c, FxMethod *m, int singleton) {
  const FxSource *s = fx_source_of((const pm_node_t *)m->def);
  const char *file = s->real ? s->real : s->path;
  int line = 0;
  for (int i = 0; i < fx_jit_nrows; i++) {
    FxJitRow *r = &fx_jit_rows[i];
    if (!r->thunk || r->name != m->name || r->sdef != singleton || strcmp(r->owner, c->name)) continue;
    if (!line) line = fx_line((const pm_node_t *)m->def);
    if (r->line != line || strcmp(r->file, file)) continue;
    if (!m->jit) m->jit = calloc(1, sizeof *m->jit);
    if (m->jit->n == FX_JIT_VARIANTS) break;
    m->jit->rows[m->jit->n++] = i;
    r->attached = 1;
    r->dead = 0;
  }
}

/* A def of name in c, of any kind: the rows of another def of the name
   die, and the rows whose bodies call a dead row. */
static void fx_jit_redefined(const FxClass *c, const FxMethod *m, int singleton) {
  if (!singleton && c->cls_id < 0 && c != L.object) fx_jit_off = 1;
  int changed = 0;
  for (int i = 0; i < fx_jit_nrows; i++) {
    FxJitRow *r = &fx_jit_rows[i];
    if (r->dead || r->name != m->name || r->sdef != singleton || strcmp(r->owner, c->name)) continue;
    int mine = 0;
    for (int j = 0; m->jit && j < m->jit->n; j++) mine |= m->jit->rows[j] == i;
    if (!mine) r->dead = changed = 1;
  }
  while (changed) {
    changed = 0;
    for (int i = 0; i < fx_jit_nrows; i++)
      for (int j = 0; !fx_jit_rows[i].dead && j < fx_jit_rows[i].ndeps; j++)
        if (fx_jit_rows[fx_jit_rows[i].deps[j]].dead) fx_jit_rows[i].dead = changed = 1;
  }
}

/* Runs the variant of m for the kinds of argv, when it has one that is
   live: *out gets the value, and the answer is 1. 0 leaves the call to
   the walker. */
static int fx_jit_try(const FxMethod *m, int argc, sp_RbVal *argv, sp_RbVal *out) {
  if (fx_jit_off || argc > FX_PROF_ARGS || L.kwhash) return 0;
  uint8_t key[FX_PROF_ARGS] = { 0 };
  fx_jit_key(argc, argv, key);
  for (int i = 0; i < m->jit->n; i++) {
    const FxJitRow *r = &fx_jit_rows[m->jit->rows[i]];
    if (r->dead || r->argc != argc || memcmp(r->key, key, (size_t)argc)) continue;
    fx_jit_ncalls++;
    *out = fx_extm_invoke(r->thunk, fx_jit_mod, argc, argv, NULL);
    return 1;
  }
  return 0;
}

#ifdef FX_KERNEL
/* The calls of a variant into Fluxpinel (kernel/fluxpinel.rb): whether the
   row i still stands for the method of the program, and a call of that
   method by the walker when it does not. A body checks a row before it
   calls the variant of another method of the unit. */
sp_int fx_api_jit_ok(sp_int i) {
  const FxJitRow *r = &fx_jit_rows[i];
  return !fx_jit_off && r->attached && !r->dead;
}

/* the method of the program that row r stands for, by the walker */
static sp_RbVal fx_jit_walk(const FxJitRow *r, int argc, sp_RbVal *argv) {
  FxClass *k = r->sdef || strcmp(r->owner, "Object") ? fx_class_named(r->owner) : L.object;
  sp_RbVal self = !k ? sp_box_nil() : r->sdef ? fx_class_box(k) : L.main;
  const FxMethod *m = !k ? NULL : r->sdef ? fx_find_smethod(k, r->name) : fx_find_method(k, r->name);
  if (!m) fx_no_method_args(self, sp_sym_to_s(r->name), argc, argv, FX_MISS_METHOD);
  return fx_invoke(m, self, argc, argv);
}

sp_RbVal fx_api_jit_call(sp_int i, sp_RbVal args) {
  SP_GC_ROOT_RBVAL(args);
  int argc = (int)sp_poly_length(args);
  if (argc > FX_PROF_ARGS) argc = FX_PROF_ARGS;
  sp_RbVal argv[FX_PROF_ARGS + 1];
  for (int j = 0; j < argc; j++) argv[j] = sp_poly_arr_get(args, j);
  sp_RbVal out;
  FX_LOCKED(out = fx_jit_walk(&fx_jit_rows[i], argc, argv));
  return out;
}
#endif
