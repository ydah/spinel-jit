/* jit.c -- what the walker learns about the methods of the program, for
   the JIT (docs/jit.md).

   Each method of a def (FX_M_DEF) counts its calls. With FLUXPINEL_PROFILE
   set to a path, each one also keeps the kinds of its arguments: a row
   for each combination, the most common FX_PROF_ROWS of them. At the exit
   of the process the rows go to that path as JSON, which `xpin profile`
   and `xpin promote` read. */

#include "fluxpinel.h"

static FxMethod *fx_table_get(const FxMethodTable *t, sp_sym name);   /* object.c */
static sp_RbVal fx_ivar_get(sp_RbVal self, sp_sym name);              /* object.c */
static void fx_ivar_set(sp_RbVal self, sp_sym name, sp_RbVal v);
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
  FX_T_COUNT,
  FX_T_KCLS   /* and up: an object of the class of the kernel with the id k - FX_T_KCLS */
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
  if (fx_kernel_cls(v.cls_id))
    return v.cls_id < 256 - FX_T_KCLS && fx_kernel_hooks.obj_cls_name ? FX_T_KCLS + (int)v.cls_id : FX_T_KERNEL_OBJ;
  return FX_T_OTHER;
}

/* The name of a kind: a class of the kernel has its own. */
static const char *fx_kind_name(int k) {
  return k >= FX_T_KCLS ? fx_kernel_hooks.obj_cls_name(k - FX_T_KCLS) : fx_type_names[k];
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

static int fx_prof_write(const char *path);

/* Writes the profile to the path of FLUXPINEL_PROFILE, at exit. A %p in
   the path is the id of the process, for the runs of a test suite. */
static void fx_prof_dump(void) {
  const char *spec = getenv("FLUXPINEL_PROFILE");
  if (!spec || !*spec) return;
  char path[4096];
  const char *pp = strstr(spec, "%p");
  if (pp) snprintf(path, sizeof path, "%.*s%ld%s", (int)(pp - spec), spec, (long)getpid(), pp + 2);
  else snprintf(path, sizeof path, "%s", spec);
  if (!fx_prof_write(path)) fprintf(stderr, "fluxpinel: cannot write the profile to %s\n", path);
}

/* The profile as JSON at path. A reader (xpin jitd) sees the whole file
   or none. */
static int fx_prof_write(const char *path) {
  char tmp[4200];
  snprintf(tmp, sizeof tmp, "%s.tmp", path);
  FILE *f = fopen(tmp, "w");
  if (!f) return 0;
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
        fx_json_str(f, fx_kind_name(r->key[k]));
      }
      fputs("],\"ret\":", f);
      if (r->ret == FX_T_COUNT) fputs("null", f);
      else fx_json_str(f, fx_kind_name(r->ret));
      fprintf(f, ",\"count\":%llu}", (unsigned long long)r->count);
    }
    fputs("]}", f);
  }
  fputs("\n]}\n", f);
  fclose(f);
  return !rename(tmp, path);
}

/* ---- the native variants of a method (layer 2, docs/jit.md) ----

   A unit of native variants is a module FxJit that spinel compiled: in
   the kernel of a host build (`xpin build` with jit = "static", make
   test-jit), or in a shared object of the cache of the JIT, which the
   host loads at start (FX_UNITS). FxJit.jit_table tells its variants:
   one line for each,

     file TAB line TAB name TAB owner TAB singleton TAB variant TAB kinds TAB deps TAB hash TAB block TAB frame

   kinds are the kinds of the arguments (fx_type_names), deps are the
   rows of the variants that the body calls, by their index in the unit,
   hash is the FNV-1a of the text of the def (0: any text), and block is
   1 for a variant that yields. A variant takes self first, then the
   arguments of the def: a call of a method that is not in the unit, a
   call on an object of the program, and an ivar go back to the walker
   (fx_api_jit_self, fx_api_jit_send, fx_api_jit_ivar). frame is 1 for a
   variant that calls the walker so: it runs in a frame of its method, and
   each call names its place in the source for the backtrace. A def of
   the program at that file and line, with that text, gets the variants
   (fx_jit_attach). A call with those kinds runs the variant with no
   walker lock; any other call walks the def. A new def of the name, or
   of a name that the body calls, takes the variant back
   (fx_jit_redefined). A def in a builtin class takes all of them back:
   spinel compiled its operators as C.

   The calls of a unit into Fluxpinel (Fluxpinel.jit_ok and jit_call) name
   a row by its id: the class id base of the unit (0 for the kernel) times
   FX_JIT_ID_STRIDE, plus its index in the unit. */

#include <dlfcn.h>
#include <dirent.h>
#include <sys/stat.h>

#define FX_JIT_VARIANTS 4
#define FX_JIT_UNITS 16
#define FX_JIT_ID_STRIDE 65536
#ifndef FX_JIT_ID
#define FX_JIT_ID "none"
#endif

#ifndef SP_EXT_METHOD_T
#define SP_EXT_METHOD_T 1
typedef sp_RbVal (*sp_ext_thunk)(sp_RbVal self, int argc, const sp_RbVal *argv);
typedef struct { const char *name; int argc; int owner; int singleton; sp_ext_thunk fn; int block; int kw; } sp_ext_method;
#endif
typedef const sp_ext_method *(*fx_ext_methods_fn)(int cls_id);
typedef int (*fx_ext_send_fn)(sp_RbVal recv, const char *name, int argc, const sp_RbVal *argv, sp_RbVal *out);

typedef struct {
  const char *file;
  int line;
  sp_sym name;
  const char *owner;
  int sdef;
  sp_ext_thunk fn;            /* the thunk of the variant, or NULL: no def gets the row */
  const char *variant;        /* its name in FxJit */
  int block;                  /* it yields: a call with a block goes through send_block */
  int frame;                  /* it calls the walker: it runs in a frame of its method */
  int unit;                   /* the index of its unit in fx_jit_units */
  int argc;
  uint8_t key[FX_PROF_ARGS];
  uint64_t hash;
  int *deps, ndeps;           /* by the index in fx_jit_rows */
  int attached;               /* a def of the program has the row */
  const FxMethod *method;     /* that def */
  int dead;                   /* a def took the row back */
} FxJitRow;

typedef struct {
  int base;                   /* the class id base of the unit; 0 for the kernel */
  int first, n;               /* its rows in fx_jit_rows */
  sp_RbVal mod;               /* the module FxJit of the unit; a GC root */
  fx_send_block_fn send_block;   /* the entry of a call with a block */
} FxJitUnit;

struct FxJitSet {
  int n;
  int rows[FX_JIT_VARIANTS];
};

static FxJitRow *fx_jit_rows;
static int fx_jit_nrows, fx_jit_cap;
static FxJitUnit fx_jit_units[FX_JIT_UNITS];
static int fx_jit_max_units = FX_JIT_UNITS;   /* FLUXPINEL_JIT_UNITS lowers it, for a test */
static int fx_jit_off;        /* a def in a builtin class: no variant runs */
static int fx_jit_force;      /* FLUXPINEL_JIT=force */
static unsigned long long fx_jit_ncalls;   /* the calls that ran a variant */

/* FLUXPINEL_JIT=force tells on stderr how many calls ran a variant. */
static int fx_jit_nunits;
static void fx_jit_report(void) {
  fprintf(stderr, "fluxpinel: jit: %llu calls ran a native variant (%d units)\n", fx_jit_ncalls, fx_jit_nunits);
}

static int fx_type_of_name(const char *s, size_t n) {
  for (int t = 0; t < FX_T_COUNT; t++)
    if (strlen(fx_type_names[t]) == n && !memcmp(fx_type_names[t], s, n)) return t;
  for (int id = 0; fx_kernel_hooks.obj_cls_name && id < 256 - FX_T_KCLS && fx_kernel_cls(id); id++) {
    const char *c = fx_kernel_hooks.obj_cls_name(id);
    if (!c || !*c) break;
    if (strlen(c) == n && !memcmp(c, s, n)) return FX_T_KCLS + id;
  }
  return FX_T_OTHER;
}

/* The next field of a line of the table, up to sep. */
static char *fx_jit_field(char **p, char sep) {
  char *s = *p, *e = strchr(s, sep);
  if (e) { *e = 0; *p = e + 1; } else *p = s + strlen(s);
  return s;
}

/* FNV-1a, 64 bits: the hash of the text of a def (lib/fluxpinel/xpin/jit.rb
   computes the same). */
static uint64_t fx_jit_fnv(const uint8_t *p, const uint8_t *e) {
  uint64_t h = 0xcbf29ce484222325ULL;
  for (; p < e; p++) h = (h ^ *p) * 0x100000001b3ULL;
  return h;
}

#ifdef FX_KERNEL
/* The thunk of the singleton method name of the class cls_id, from the
   table of --ext-class. */
static sp_ext_thunk fx_jit_thunk(fx_ext_methods_fn methods, int cls_id, const char *name, int argc) {
  const sp_ext_method *t = methods(cls_id);
  for (; t && t->name; t++)
    if (t->singleton && !t->block && !t->kw && t->argc == argc && !strcmp(t->name, name)) return t->fn;
  return NULL;
}

/* Reads the table of the unit u (FxJit.jit_table) into rows. */
static void fx_jit_table(int u, fx_ext_send_fn send, fx_ext_methods_fn methods, int cls_id) {
  FxJitUnit *unit = &fx_jit_units[u];
  sp_RbVal t;
  unit->first = fx_jit_nrows;
  if (!send(unit->mod, "jit_table", 0, NULL, &t) || !fx_is_string(t)) return;
  char *text = strdup(sp_poly_recv_s(t, "jit_table")), *p = text;
  while (*p) {
    char *line = fx_jit_field(&p, '\n'), *q = line;
    if (!*line) continue;
    if (fx_jit_nrows == fx_jit_cap) {
      fx_jit_cap = fx_jit_cap ? fx_jit_cap * 2 : 64;
      fx_jit_rows = realloc(fx_jit_rows, sizeof *fx_jit_rows * (size_t)fx_jit_cap);
    }
    FxJitRow *r = &fx_jit_rows[fx_jit_nrows];
    memset(r, 0, sizeof *r);
    r->unit = u;
    r->file = fx_jit_field(&q, '\t');
    r->line = atoi(fx_jit_field(&q, '\t'));
    r->name = sp_sym_intern(fx_jit_field(&q, '\t'));
    r->owner = fx_jit_field(&q, '\t');
    r->sdef = atoi(fx_jit_field(&q, '\t'));
    const char *variant = r->variant = fx_jit_field(&q, '\t');
    char *kinds = fx_jit_field(&q, '\t');
    while (*kinds && r->argc < FX_PROF_ARGS) {
      char *kd = fx_jit_field(&kinds, ',');
      r->key[r->argc++] = (uint8_t)fx_type_of_name(kd, strlen(kd));
    }
    char *deps = fx_jit_field(&q, '\t');
    while (*deps) {
      r->deps = realloc(r->deps, sizeof *r->deps * (size_t)(r->ndeps + 1));
      r->deps[r->ndeps++] = unit->first + atoi(fx_jit_field(&deps, ','));
    }
    r->hash = strtoull(fx_jit_field(&q, '\t'), NULL, 16);
    r->block = atoi(fx_jit_field(&q, '\t'));
    r->frame = atoi(fx_jit_field(&q, '\t'));
    /* a row with no thunk stays, with no def, so the index of each row
       is the one that the calls of the unit pass to jit_ok and jit_call */
    r->fn = fx_jit_thunk(methods, cls_id, variant, r->argc + 1);
    fx_jit_nrows++;
  }
  unit->n = fx_jit_nrows - unit->first;
}

static int fx_jit_add_unit(int base, sp_RbVal mod, fx_send_block_fn send_block) {
  if (fx_jit_nunits == FX_JIT_UNITS) return -1;
  FxJitUnit *unit = &fx_jit_units[fx_jit_nunits];
  unit->base = base;
  unit->mod = mod;
  unit->send_block = send_block;
  _sp_gc_root_push((void **)((uintptr_t)&unit->mod | (uintptr_t)1));
  return fx_jit_nunits++;
}

static void fx_jit_attach(const FxClass *c, FxMethod *m, int singleton);

/* The rows of the unit u, for the defs that the program already has (a
   unit that loads after the start, layer 3). */
static __attribute__((unused)) void fx_jit_attach_defined(int u) {
  const FxJitUnit *unit = &fx_jit_units[u];
  for (int i = unit->first; i < unit->first + unit->n; i++) {
    FxJitRow *r = &fx_jit_rows[i];
    if (!r->fn || r->attached) continue;
    FxClass *k = r->sdef || strcmp(r->owner, "Object") ? fx_class_named(r->owner) : L.object;
    if (!k) continue;
    FxMethod *m = r->sdef ? fx_table_get(&k->smethods, r->name) : fx_table_get(&k->methods, r->name);
    if (m && m->kind == FX_M_DEF) fx_jit_attach(k, m, r->sdef);
  }
}

#endif

#if defined(FX_KERNEL) && defined(FX_UNITS)
/* The directory of the shared objects of this binary in the cache of the
   JIT: FLUXPINEL_JIT_CACHE, or $XDG_CACHE_HOME/fluxpinel/jit, or
   ~/.cache/fluxpinel/jit, and then the id of the kernel of the binary. */
static const char *fx_jit_cache_dir(void) {
  const char *top = getenv("FLUXPINEL_JIT_CACHE");
  if (top && *top) return sp_sprintf("%s/%s", top, FX_JIT_ID);
  const char *xdg = getenv("XDG_CACHE_HOME"), *home = getenv("HOME");
  if (xdg && *xdg) return sp_sprintf("%s/fluxpinel/jit/%s", xdg, FX_JIT_ID);
  if (home && *home) return sp_sprintf("%s/.cache/fluxpinel/jit/%s", home, FX_JIT_ID);
  return NULL;
}

/* A file of the cache loads only when its owner is the user and no other
   user can write it. */
static int fx_jit_safe(const char *path, int dir) {
  struct stat st;
  if (lstat(path, &st)) return 0;
  if (dir ? !S_ISDIR(st.st_mode) : !S_ISREG(st.st_mode)) return 0;
  return st.st_uid == getuid() && !(st.st_mode & 022);
}

static int fx_jit_root_ncls = -1;   /* the class ids of the root kernel: 0 up to this */

static int fx_jit_ncls(void) {
  if (fx_jit_root_ncls < 0) {
    fx_jit_root_ncls = 0;
    while (*sp_class_to_s((sp_Class){ fx_jit_root_ncls, NULL })) fx_jit_root_ncls++;
  }
  return fx_jit_root_ncls;
}

/* Loads the shared object path, a unit fxjitBASE that spinel compiled with
   --unit fxjitBASE --unit-base BASE, and reads its table. Answers the
   index of the unit, or -1. */
static int fx_jit_load_so(const char *path) {
  const char *slash = strrchr(path, '/'), *base_s = slash ? slash + 1 : path;
  int base = 0;
  if (sscanf(base_s, "fxjit%d.so", &base) != 1 || !fx_jit_safe(path, 0)) return -1;
  for (int u = 0; u < fx_jit_nunits; u++)
    if (fx_jit_units[u].base == base) return -1;
  if (base <= fx_jit_ncls() || fx_jit_nunits == FX_JIT_UNITS) {
    if (fx_jit_force) fprintf(stderr, "fluxpinel: jit: %s: class ids from %d meet the kernel's\n", path, base);
    return -1;
  }
  void *h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
  if (!h) {
    if (fx_jit_force) fprintf(stderr, "fluxpinel: jit: %s\n", dlerror());
    return -1;
  }
  char name[64];
  snprintf(name, sizeof name, "fxjit%d_init", base);
  void (*init)(void) = (void (*)(void))dlsym(h, name);
  snprintf(name, sizeof name, "fxjit%d_ext_methods", base);
  fx_ext_methods_fn methods = (fx_ext_methods_fn)dlsym(h, name);
  snprintf(name, sizeof name, "fxjit%d_ext_send", base);
  fx_ext_send_fn send = (fx_ext_send_fn)dlsym(h, name);
  snprintf(name, sizeof name, "fxjit%d_ext_send_block", base);
  fx_send_block_fn send_block = (fx_send_block_fn)dlsym(h, name);
  snprintf(name, sizeof name, "fxjit%d_class_to_s", base);
  const char *(*to_s)(sp_Class) = (const char *(*)(sp_Class))dlsym(h, name);
  if (!init || !methods || !send || !send_block || !to_s) return -1;
  /* The init of a unit sets the hooks of the runtime to its own, and
     passes on by class id only some of them (lib/sp_unit.c of spinel).
     The unit of the JIT has the module FxJit and no class that the
     program sees: the hooks of the kernel stay. */
#define FX_JIT_HOOKS(X) X(sp_class_cmp_fn) X(sp_class_is_module_fn) X(sp_class_kind_of_name_fn) \
  X(sp_class_le_id_fn) X(sp_json_sym_intern_fn) X(sp_stack_overflow_raise_fn) X(sp_sym_intern_n_fn) \
  X(sp_sym_name_fn) X(sp_user_exc_modules_fn)
#define FX_JIT_SAVE(h) __typeof__(h) saved_##h = h;
#define FX_JIT_RESTORE(h) h = saved_##h;
  FX_JIT_HOOKS(FX_JIT_SAVE)
  init();
  FX_JIT_HOOKS(FX_JIT_RESTORE)
  int cls = -1;
  for (int i = base; i < base + 64 && cls < 0; i++)
    if (!strcmp(to_s((sp_Class){ i, NULL }), "FxJit")) cls = i;
  if (cls < 0) return -1;
  int u = fx_jit_add_unit(base, sp_box_class((sp_Class){ cls, NULL }), send_block);
  if (u >= 0) fx_jit_table(u, send, methods, cls);
  return u;
}

/* The shared objects of the cache, in the order of their names. */
static void fx_jit_load_cache(void) {
  const char *dir = fx_jit_cache_dir();
  if (!dir || !fx_jit_safe(dir, 1)) return;
  struct dirent **names;
  int n = scandir(dir, &names, NULL, alphasort);
  for (int i = 0; i < n; i++) {
    const char *f = names[i]->d_name;
    size_t len = strlen(f);
    if (!strncmp(f, "fxjit", 5) && len > 3 && !strcmp(f + len - 3, ".so")) fx_jit_load_so(sp_sprintf("%s/%s", dir, f));
    free(names[i]);
  }
  if (n >= 0) free(names);
}
#endif

/* ---- layer 3: the compile while the program runs ----

   With jit = "online" (FX_JIT_ONLINE, or FLUXPINEL_JIT=online), a def
   that gets FLUXPINEL_JIT_HOT calls (1000 by default) and has no variant
   asks for a compile. Every 1024 calls the walker looks at the compile:
   when none runs, it writes the profile and starts the interpreter of the
   kit on lib/fluxpinel/xpin/jit_online.rb in a child process; when the
   child is done, it loads the unit of the child and gives its variants
   to the defs of the program. The walker does not wait for the child.

   Each compile has each hot method, so the newest unit is the whole of
   the cache (the compaction of the design). A unit that loaded stays:
   no dlclose, as a call can run in it. At FX_JIT_UNITS units, no compile
   starts. With no C compiler, the binary tells it once and goes on with
   the units it has (layer 2). */

#if defined(FX_KERNEL) && defined(FX_UNITS)
#include <spawn.h>
#include <sys/wait.h>
extern char **environ;

static int fx_jit_online;
static unsigned long long fx_jit_hot = 1000;
static int fx_jit_want;              /* a def got hot */
static pid_t fx_jit_child;
static int fx_jit_child_base;
static unsigned fx_jit_tick;

static void fx_mkdirs(const char *path) {
  char *p = strdup(path);
  for (char *q = p + 1; *q; q++)
    if (*q == '/') { *q = 0; mkdir(p, 0700); *q = '/'; }
  mkdir(p, 0700);
  free(p);
}

static void fx_jit_spawn(void) {
  const char *dir = fx_jit_cache_dir();
  if (!dir) return;
  fx_mkdirs(dir);
  if (!fx_jit_safe(dir, 1)) return;
  /* a base above the ones of the units that loaded and of the cache */
  int base = (fx_jit_ncls() / 64 + 1) * 64;
  for (int u = 0; u < fx_jit_nunits; u++)
    if (fx_jit_units[u].base >= base) base = fx_jit_units[u].base + 64;
  DIR *d = opendir(dir);
  for (struct dirent *e; d && (e = readdir(d));) {
    int b;
    if (sscanf(e->d_name, "fxjit%d.so", &b) == 1 && b >= base) base = b + 64;
  }
  if (d) closedir(d);
  const char *profile = sp_sprintf("%s/online%ld.json", dir, (long)getpid());
  if (!fx_prof_write(profile)) return;
  const char *kit = FX_KIT_CONF, *slash = strrchr(kit, '/');
  const char *interp = sp_sprintf("%.*s/fluxpinel", (int)(slash ? slash - kit : 1), slash ? kit : ".");
  char hot[32], b[32];
  snprintf(hot, sizeof hot, "%llu", fx_jit_hot);
  snprintf(b, sizeof b, "%d", base);
  char *argv[] = { (char *)interp, (char *)FX_LIB_DIR "/fluxpinel/xpin/jit_online.rb", (char *)kit,
                   (char *)profile, hot, b, (char *)dir, NULL };
  /* the child runs with no JIT and no profile, and its words go to a log */
  int n = 0;
  while (environ[n]) n++;
  char **env = calloc((size_t)n + 2, sizeof *env);
  int k = 0;
  for (int i = 0; i < n; i++)
    if (strncmp(environ[i], "FLUXPINEL_JIT=", 14) && strncmp(environ[i], "FLUXPINEL_PROFILE=", 18)) env[k++] = environ[i];
  env[k++] = (char *)"FLUXPINEL_JIT=off";
  posix_spawn_file_actions_t fa;
  posix_spawn_file_actions_init(&fa);
  posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0);
  posix_spawn_file_actions_addopen(&fa, 1, sp_sprintf("%s/online.log", dir), O_WRONLY | O_CREAT | O_TRUNC, 0600);
  posix_spawn_file_actions_adddup2(&fa, 1, 2);
  pid_t pid;
  if (!posix_spawn(&pid, interp, &fa, NULL, argv, env)) fx_jit_child = pid, fx_jit_child_base = base;
  posix_spawn_file_actions_destroy(&fa);
  free(env);
}

/* The first dlopen of a new file takes up to a second on macOS (the
   system checks the code), so a thread opens it first, away from the
   walker; the walker loads the unit when the thread is done. */
static char *fx_jit_warm_path;
static int fx_jit_warm_done;

static void *fx_jit_warm(void *path) {
  dlopen((const char *)path, RTLD_NOW | RTLD_LOCAL);
  __atomic_store_n(&fx_jit_warm_done, 1, __ATOMIC_RELEASE);
  return NULL;
}

/* The child is done: its unit is to load, or it had no C compiler. */
static void fx_jit_done(int status) {
  if (status == 3) {
    fprintf(stderr, "fluxpinel: jit: no C compiler; the variants of the cache run, and no more come\n");
    fx_jit_online = 0;
    return;
  }
  if (status) return;
  fx_jit_warm_path = strdup(sp_sprintf("%s/fxjit%d.so", fx_jit_cache_dir(), fx_jit_child_base));
  fx_jit_warm_done = 0;
  pthread_t t;
  if (pthread_create(&t, NULL, fx_jit_warm, fx_jit_warm_path)) fx_jit_warm_done = 1;
  else pthread_detach(t);
}

/* At each call of a def (walk.c), under the walker lock. */
static void fx_jit_poll(const FxMethod *m) {
  if (SP_UNLIKELY(m->calls == fx_jit_hot) && !m->jit) fx_jit_want = 1;
  if (SP_LIKELY(++fx_jit_tick & 1023)) return;
  if (fx_jit_warm_path) {
    if (!__atomic_load_n(&fx_jit_warm_done, __ATOMIC_ACQUIRE)) return;
    int u = fx_jit_load_so(fx_jit_warm_path);
    if (u >= 0) fx_jit_attach_defined(u);
    free(fx_jit_warm_path);
    fx_jit_warm_path = NULL;
  }
  if (fx_jit_child > 0) {
    int st = 0;
    pid_t r = waitpid(fx_jit_child, &st, WNOHANG);
    if (r == 0) return;
    fx_jit_child = 0;
    fx_jit_done(r > 0 && WIFEXITED(st) ? WEXITSTATUS(st) : 1);
  }
  if (fx_jit_want && fx_jit_online && fx_jit_nunits < fx_jit_max_units) {
    fx_jit_want = 0;
    fx_jit_spawn();
  }
}
#endif

/* Reads the tables of the units, after fx_host_init: FxJit of the kernel,
   then the shared objects of the cache. FLUXPINEL_JIT=off reads none, so
   the walker runs as with no JIT. */
static void fx_jit_init(void) {
#ifdef FX_KERNEL
#ifdef FX_UNITS
  /* xpin jit compile asks the binary for the id of its kernel, its class
     ids and its directory of the cache */
  if (getenv("FLUXPINEL_JIT_INFO")) {
    const char *dir = fx_jit_cache_dir();
    printf("%s\t%d\t%s\n", FX_JIT_ID, fx_jit_ncls(), dir ? dir : "");
    exit(0);
  }
#endif
  const char *mode = getenv("FLUXPINEL_JIT");
  if (mode && !strcmp(mode, "off")) return;
  fx_jit_force = mode && !strcmp(mode, "force");
  if (fx_jit_force) atexit(fx_jit_report);
  FxClass *k = NULL;
  for (int i = 0; i < L.nbuiltins && !k; i++)
    if (fx_kernel_cls(L.builtins[i]->cls_id) && !strcmp(L.builtins[i]->name, "FxJit")) k = L.builtins[i];
  if (k) {
    int u = fx_jit_add_unit(0, fx_class_box(k), sp_ext_send_block);
    fx_jit_table(u, sp_ext_send, sp_ext_methods, k->cls_id);
  }
#ifdef FX_UNITS
  fx_jit_load_cache();
#ifdef FX_JIT_ONLINE
  fx_jit_online = 1;
#endif
  if (mode && !strcmp(mode, "online")) fx_jit_online = 1;
  if (fx_jit_online) {
    const char *hot = getenv("FLUXPINEL_JIT_HOT");
    if (hot && atoll(hot) > 0) fx_jit_hot = (unsigned long long)atoll(hot);
    const char *units = getenv("FLUXPINEL_JIT_UNITS");
    if (units && atoi(units) > 0 && atoi(units) < FX_JIT_UNITS) fx_jit_max_units = atoi(units);
    fx_prof_enabled();
    fx_prof_on = 1;
  }
#endif
#endif
}

/* A def of the program: the variants of the rows of its file, line, name
   and text. */
static void fx_jit_attach(const FxClass *c, FxMethod *m, int singleton) {
  const pm_node_t *def = (const pm_node_t *)m->def;
  const FxSource *s = fx_source_of(def);
  const char *file = s->real ? s->real : s->path;
  int line = 0;
  uint64_t hash = 0;
  for (int i = 0; i < fx_jit_nrows; i++) {
    FxJitRow *r = &fx_jit_rows[i];
    if (!r->fn || r->name != m->name || r->sdef != singleton || strcmp(r->owner, c->name)) continue;
    if (!line) line = fx_line(def), hash = fx_jit_fnv(def->location.start, def->location.end);
    if (r->line != line || strcmp(r->file, file) || (r->hash && r->hash != hash)) continue;
    if (!m->jit) m->jit = calloc(1, sizeof *m->jit);
    if (m->jit->n == FX_JIT_VARIANTS) break;
    m->jit->rows[m->jit->n++] = i;
    r->attached = 1;
    r->method = m;
    r->dead = 0;
  }
}

/* A def of name in c, of any kind: the rows of another def of the name
   die, and the rows whose bodies call a dead row. */
static void fx_jit_redefined(const FxClass *c, const FxMethod *m, int singleton) {
  if (!singleton && c->cls_id < 0 && c != L.object) fx_jit_off = 1;
  /* a variant calls the methods of the classes of the kernel in C */
  if (fx_kernel_cls(c->cls_id)) fx_jit_off = 1;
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

typedef struct {
  const FxJitRow *r;
  sp_RbVal *args;
  int argc;
  const FxBlock *blk;
} FxJitCall;

static sp_RbVal fx_jit_run(const void *p) {
  const FxJitCall *c = p;
  const FxJitUnit *unit = &fx_jit_units[c->r->unit];
  if (c->r->block && c->blk)
    return fx_extm_invoke_block(unit->mod, c->r->variant, c->argc, c->args, sp_box_nil(), c->blk, unit->send_block);
  sp_RbVal v = sp_box_nil(), mod = unit->mod;
  FX_UNLOCKED_ROOT(v = c->r->fn(mod, c->argc, c->args), SP_GC_ROOT_RBVAL(v));
  return v;
}

/* run(ctx) in a frame of m (walk.c) */
static sp_RbVal fx_jit_framed(const FxMethod *m, sp_RbVal self, const FxBlock *blk, sp_RbVal (*run)(const void *),
                              const void *ctx);

/* Runs the variant of m for the kinds of argv, when it has one that is
   live: *out gets the value, and the answer is 1. 0 leaves the call to
   the walker. The variant takes self before the arguments. */
static int fx_jit_try(const FxMethod *m, sp_RbVal self, int argc, sp_RbVal *argv, const FxBlock *blk, sp_RbVal *out) {
  if (fx_jit_off || argc > FX_PROF_ARGS || L.kwhash) return 0;
  uint8_t key[FX_PROF_ARGS] = { 0 };
  fx_jit_key(argc, argv, key);
  for (int i = 0; i < m->jit->n; i++) {
    const FxJitRow *r = &fx_jit_rows[m->jit->rows[i]];
    if (r->dead || r->argc != argc || memcmp(r->key, key, (size_t)argc)) continue;
    /* a block of C stops its call with a jump that native code does not
       take (fx_cblock_stop) */
    if (r->block && blk && (blk->cfn || !blk->node)) return 0;
    fx_jit_ncalls++;
    sp_RbVal args[FX_PROF_ARGS + 1];
    args[0] = self;
    memcpy(args + 1, argv, sizeof *argv * (size_t)argc);
    FxJitCall c = { r, args, argc + 1, blk };
    *out = r->frame ? fx_jit_framed(m, self, blk, fx_jit_run, &c) : fx_jit_run(&c);
    return 1;
  }
  return 0;
}

#ifdef FX_KERNEL
/* The row of the id that a unit passes, or NULL. */
static FxJitRow *fx_jit_row_of(sp_int id) {
  const int base = (int)(id / FX_JIT_ID_STRIDE), i = (int)(id % FX_JIT_ID_STRIDE);
  for (int u = 0; u < fx_jit_nunits; u++)
    if (fx_jit_units[u].base == base && i < fx_jit_units[u].n) return &fx_jit_rows[fx_jit_units[u].first + i];
  return NULL;
}

/* The calls of a variant into Fluxpinel (kernel/fluxpinel.rb): whether the
   row id still stands for the method of the program, and a call of that
   method by the walker when it does not. A body checks a row before it
   calls the variant of another method of the unit. */
sp_int fx_api_jit_ok(sp_int id) {
  const FxJitRow *r = fx_jit_row_of(id);
  return r && !fx_jit_off && r->attached && !r->dead;
}

static int fx_jit_args(sp_RbVal args, sp_RbVal *argv);
static sp_RbVal fx_jit_def_call(sp_RbVal self, sp_sym name, int argc, sp_RbVal *argv);
static FxFrame *fx_jit_frame(sp_int off);

static int fx_jit_args(sp_RbVal args, sp_RbVal *argv) {
  int argc = args.tag == SP_TAG_NIL ? 0 : (int)sp_poly_length(args);
  if (argc > FX_PROF_ARGS) argc = FX_PROF_ARGS;
  for (int j = 0; j < argc; j++) argv[j] = sp_poly_arr_get(args, j);
  return argc;
}

static sp_RbVal fx_call_self(FxFrame *f, const char *name, int argc, sp_RbVal *argv, const FxBlock *blk); /* walk.c */

/* The frame of the variant that calls the walker, with the place of the
   call in it (off: a byte offset in the file of the def); NULL when no
   variant with a frame is on top. */
static FxFrame *fx_jit_frame(sp_int off) {
  FxFrameStack *s = fx_fs();
  if (!s->depth || !s->tr[s->depth - 1].jit) return NULL;
  s->tr[s->depth - 1].jit_at = (int)off + 1;
  return s->tr[s->depth - 1].jit;
}

static sp_RbVal fx_jit_def_run(const void *p);
typedef struct {
  sp_int off;
  const void *d;
} FxJitAtCall;

static sp_RbVal fx_jit_at_run(const void *p) {
  const FxJitAtCall *a = p;
  fx_jit_frame(a->off);
  return fx_jit_def_run(a->d);
}

static sp_RbVal fx_jit_framed_at(const FxMethod *m, sp_RbVal self, sp_int off, const void *d) {
  FxJitAtCall a = { off, d };
  return fx_jit_framed(m, self, NULL, fx_jit_at_run, &a);
}

static sp_RbVal fx_jit_self_call(sp_RbVal self, const char *name, int argc, sp_RbVal *argv, sp_int off, int vcall) {
  FxFrame *f = fx_jit_frame(off);
  if (!f) return fx_send(self, name, argc, argv);
  L.vcall = vcall;
  return fx_call_self(f, name, argc, argv, NULL);
}

static sp_RbVal fx_jit_send_call(sp_RbVal recv, const char *name, int argc, sp_RbVal *argv, sp_int off) {
  fx_jit_frame(off);
  return fx_send(recv, name, argc, argv);
}

/* The method name of self, as a call with no receiver finds it. */
static sp_RbVal fx_jit_def_call(sp_RbVal self, sp_sym name, int argc, sp_RbVal *argv) {
  const FxMethod *m = NULL;
  if (self.tag == SP_TAG_CLASS && fx_class_value(self)) m = fx_find_smethod(fx_class_value(self), name);
  if (!m) m = fx_find_method(fx_lookup_class(self), name);
  if (m) return fx_invoke(m, self, argc, argv);
  return fx_send(self, sp_sym_to_s(name), argc, argv);
}

typedef struct {
  sp_RbVal self;
  sp_sym name;
  int argc;
  sp_RbVal *argv;
} FxJitDefCall;

static sp_RbVal fx_jit_def_run(const void *p) {
  const FxJitDefCall *d = p;
  return fx_jit_def_call(d->self, d->name, d->argc, d->argv);
}

/* The def of row id by the walker, when a def took the row back. self is
   the self of the callee, or nil for a call on a module of the unit. The
   call is in a frame of the def of the row of the caller, at off, as the
   walker has it. */
sp_RbVal fx_api_jit_call(sp_int id, sp_RbVal self, sp_RbVal args, sp_int caller, sp_RbVal cself, sp_int off) {
  SP_GC_ROOT_RBVAL(self);
  SP_GC_ROOT_RBVAL(args);
  SP_GC_ROOT_RBVAL(cself);
  sp_RbVal argv[FX_PROF_ARGS + 1];
  int argc = fx_jit_args(args, argv);
  const FxJitRow *r = fx_jit_row_of(id), *cr = fx_jit_row_of(caller);
  if (self.tag == SP_TAG_NIL) {
    FxClass *k = r->sdef || strcmp(r->owner, "Object") ? fx_class_named(r->owner) : L.object;
    self = !k ? sp_box_nil() : r->sdef ? fx_class_box(k) : L.main;
  }
  FxJitDefCall d = { self, r->name, argc, argv };
  sp_RbVal out;
  if (cr && cr->method && cr->method->def) {
    FX_LOCKED(out = fx_jit_framed_at(cr->method, cself, off, &d));
  } else {
    FX_LOCKED(out = fx_jit_def_run(&d));
  }
  return out;
}

/* A call with no receiver of a method that is not in the unit, as the
   walker makes it in the frame of the variant; vcall: it has no
   arguments and no parentheses. */
sp_RbVal fx_api_jit_self(sp_RbVal self, const char *name, sp_RbVal args, sp_int off, sp_int vcall) {
  SP_GC_ROOT_RBVAL(self);
  SP_GC_ROOT_RBVAL(args);
  sp_RbVal argv[FX_PROF_ARGS + 1];
  int argc = fx_jit_args(args, argv);
  sp_RbVal out;
  FX_LOCKED(out = fx_jit_self_call(self, name, argc, argv, off, (int)vcall));
  return out;
}

/* The place of a yield of a variant in its frame. */
sp_int fx_api_jit_at(sp_int off) {
  FX_LOCKED(fx_jit_frame(off));
  return 0;
}

/* A call on a value that can be an object of the program. */
sp_RbVal fx_api_jit_send(sp_RbVal recv, const char *name, sp_RbVal args, sp_int off) {
  SP_GC_ROOT_RBVAL(recv);
  SP_GC_ROOT_RBVAL(args);
  sp_RbVal argv[FX_PROF_ARGS + 1];
  int argc = fx_jit_args(args, argv);
  sp_RbVal out;
  FX_LOCKED(out = fx_jit_send_call(recv, name, argc, argv, off));
  return out;
}

/* An ivar of self, and its write. */
sp_RbVal fx_api_jit_ivar(sp_RbVal self, const char *name) {
  sp_RbVal out;
  FX_LOCKED(out = fx_ivar_get(self, sp_sym_intern(name)));
  return out;
}

sp_RbVal fx_api_jit_ivar_set(sp_RbVal self, const char *name, sp_RbVal v) {
  SP_GC_ROOT_RBVAL(v);
  FX_LOCKED(fx_ivar_set(self, sp_sym_intern(name), v));
  return v;
}
#endif
