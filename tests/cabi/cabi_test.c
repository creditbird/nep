/*
 * C-ABI harness for libnep_core (RLFX v1).
 *
 * Happy path: every exported function is called with known inputs and the exact
 * result is checked. Fail-closed path: NULL descriptors, NULL pointers, oversized
 * lengths, overlapping buffers, invalid UTF-8 and out-of-range counts must return
 * status != 0 (or a documented negative domain code) without crashing the host,
 * and the library must keep working afterwards.
 *
 * Build: cc -O1 -Wall -Wextra -I build -o build/cabi_test tests/cabi/cabi_test.c \
 *            -L build -lnep_core -lm -Wl,-rpath,'$ORIGIN'
 */
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "nep_core.h"

static int g_checks = 0;
static int g_fail = 0;

#define CHECK(cond, ...)                                                \
  do {                                                                  \
    g_checks++;                                                         \
    if (!(cond)) {                                                      \
      g_fail++;                                                         \
      fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__);              \
      fprintf(stderr, __VA_ARGS__);                                     \
      fprintf(stderr, "\n");                                            \
    }                                                                   \
  } while (0)

static double bits_f64(uint64_t b) {
  double d;
  memcpy(&d, &b, sizeof d);
  return d;
}

static rul_slice_t ro(const void *p, size_t n) {
  rul_slice_t s = {p, n};
  return s;
}

static rul_slice_mut_t mut(void *p, size_t n) {
  rul_slice_mut_t s = {p, n};
  return s;
}

static void put_f64(unsigned char *dst, double v) {
  memcpy(dst, &v, 8);
}

/* ---------------------------------------------------------------- happy */

static void test_normalize(void) {
  const char *in = "Xin ch\xc3\xa0o Vi\xe1\xbb\x87t Nam \xc4\x90\xc6\xaf\xe1\xbb\xa2" "C";
  char out[128];
  memset(out, 0, sizeof out);
  rul_slice_t a = ro(in, strlen(in));
  rul_slice_mut_t b = mut(out, sizeof out);
  rul_abi_result_t r = nep_normalize_vi(&a, &b);
  CHECK(r.status == 0, "normalize status=%d", r.status);
  CHECK((int64_t)r.bits == 22, "normalize len=%lld", (long long)r.bits);
  CHECK(r.status == 0 && memcmp(out, "xin chao viet nam duoc", 22) == 0, "normalize text=%.22s", out);

  /* empty input is valid */
  rul_slice_t e = ro("", 0);
  r = nep_normalize_vi(&e, &b);
  CHECK(r.status == 0 && (int64_t)r.bits == 0, "normalize empty status=%d bits=%lld", r.status, (long long)r.bits);

  /* 4-byte UTF-8 (U+1F600) is valid and passes through */
  const char *emoji = "ok \xf0\x9f\x98\x80";
  rul_slice_t em = ro(emoji, strlen(emoji));
  r = nep_normalize_vi(&em, &b);
  CHECK(r.status == 0 && (int64_t)r.bits > 0, "normalize emoji status=%d", r.status);

  /* deterministic: same input twice gives the same bytes */
  char out2[128];
  rul_slice_mut_t b2 = mut(out2, sizeof out2);
  nep_normalize_vi(&a, &b);
  r = nep_normalize_vi(&a, &b2);
  CHECK(r.status == 0 && memcmp(out, out2, 22) == 0, "normalize deterministic");
}

static int64_t route(const char *s, int *status) {
  char scratch[512];
  rul_slice_t a = ro(s, strlen(s));
  rul_slice_mut_t b = mut(scratch, sizeof scratch);
  rul_abi_result_t r = nep_route_query(&a, &b);
  *status = r.status;
  return (int64_t)r.bits;
}

static void test_route(void) {
  int st = -99;
  int64_t v;
  v = route("what is the weather today", &st);
  CHECK(st == 0 && v == 0, "route hybrid st=%d v=%lld", st, (long long)v);
  v = route("\"order status\"", &st);
  CHECK(st == 0 && v == 1, "route quoted st=%d v=%lld", st, (long long)v);
  v = route("lien he an@example.com", &st);
  CHECK(st == 0 && v == 1, "route email st=%d v=%lld", st, (long long)v);
  v = route("H\xe1\xbb\x93i th\xc3\xa1ng tr\xc6\xb0\xe1\xbb\x9b" "c kh\xc3\xa1" "ch \xc4\x91\xe1\xbb\x95" "i \xc4\x91\xe1\xbb\x8b" "a ch\xe1\xbb\x89", &st);
  CHECK(st == 0 && v == 2, "route temporal vi st=%d v=%lld", st, (long long)v);
  v = route("what did I say last year", &st);
  CHECK(st == 0 && v == 2, "route temporal en st=%d v=%lld", st, (long long)v);

  /* scratch too small -> domain error -2 (status stays 0) */
  rul_slice_t a = ro("some longer query text", 22);
  char tiny[4];
  rul_slice_mut_t t = mut(tiny, sizeof tiny);
  rul_abi_result_t r = nep_route_query(&a, &t);
  CHECK(r.status == 0 && (int64_t)r.bits == -2, "route small scratch st=%d bits=%lld", r.status, (long long)r.bits);
}

static int64_t pii(const char *s, int *status) {
  rul_slice_t a = ro(s, strlen(s));
  rul_abi_result_t r = nep_check_pii(&a);
  *status = r.status;
  return (int64_t)r.bits;
}

static void test_pii(void) {
  int st = -99;
  int64_t v;
  v = pii("just a normal sentence about shipping", &st);
  CHECK(st == 0 && v == 0, "pii clean st=%d v=%lld", st, (long long)v);
  v = pii("token sk-abcdefghijklmnopqrstuvwx1234", &st);
  CHECK(st == 0 && (v & 1), "pii api key st=%d v=%lld", st, (long long)v);
  v = pii("card 4111 1111 1111 1111 exp", &st);
  CHECK(st == 0 && (v & 2), "pii card st=%d v=%lld", st, (long long)v);
  v = pii("my password: hunter2", &st);
  CHECK(st == 0 && (v & 4), "pii password st=%d v=%lld", st, (long long)v);

  rul_slice_t ok = ro("4111 1111 1111 1111", 19);
  rul_abi_result_t r = nep_check_luhn(&ok);
  CHECK(r.status == 0 && (int64_t)r.bits == 1, "luhn valid st=%d bits=%lld", r.status, (long long)r.bits);
  rul_slice_t bad = ro("4111 1111 1111 1112", 19);
  r = nep_check_luhn(&bad);
  CHECK(r.status == 0 && (int64_t)r.bits == 0, "luhn invalid st=%d bits=%lld", r.status, (long long)r.bits);
}

static void set_cand(int64_t *ids, double *sc, int i, int64_t id, int64_t tier, int64_t ac,
                     int64_t la, int64_t fts, int64_t vec, double s0, double fb) {
  ids[i * 8 + 0] = id;
  ids[i * 8 + 1] = tier;
  ids[i * 8 + 2] = ac;
  ids[i * 8 + 3] = la;
  ids[i * 8 + 4] = fts;
  ids[i * 8 + 5] = vec;
  sc[i * 4 + 0] = s0; /* cosine_sim input */
  sc[i * 4 + 2] = fb;
}

static void test_scorer(void) {
  static int64_t ids[8 * 16];
  static double sc[4 * 16];
  int64_t topk[16];
  memset(ids, 0, sizeof ids);
  memset(sc, 0, sizeof sc);
  memset(topk, 0, sizeof topk);

  /* 4 decay tiers, Hebbian boost, EMA clamp, RRF==0 excluded, vec_rank backfill */
  const int64_t now = 10000000, old = 7408000;
  set_cand(ids, sc, 0, 100, 0, 0, old, 1, 1, 1.0, 0.5);
  set_cand(ids, sc, 1, 101, 1, 0, old, 1, 1, 1.0, 0.5);
  set_cand(ids, sc, 2, 102, 2, 0, old, 1, 1, 1.0, 0.5);
  set_cand(ids, sc, 3, 103, 3, 0, old, 1, 1, 1.0, 0.5);
  set_cand(ids, sc, 4, 104, 0, 10, old, 1, 1, 1.0, 1.5);
  set_cand(ids, sc, 5, 105, 0, 50, now, 0, 0, 8.0, 1.0);
  set_cand(ids, sc, 6, 106, 0, 0, now, 1, 35, 1.0, -0.5);

  rul_slice_mut_t i = mut(ids, sizeof ids);
  rul_slice_mut_t s = mut(sc, sizeof sc);
  rul_slice_mut_t k = mut(topk, sizeof topk);
  rul_abi_result_t r = nep_score_final(&i, &s, &k, 7, now, 10);
  CHECK(r.status == 0 && (int64_t)r.bits == 6, "score n st=%d bits=%lld", r.status, (long long)r.bits);
  const int64_t want[6] = {4, 0, 1, 2, 6, 3};
  for (int j = 0; j < 6; j++)
    CHECK(topk[j] == want[j], "score rank[%d]=%lld want %lld", j, (long long)topk[j], (long long)want[j]);
  CHECK(sc[5 * 4 + 3] == 0.0, "score excluded final=%g", sc[5 * 4 + 3]);
  CHECK(sc[0 * 4 + 3] > sc[1 * 4 + 3] && sc[1 * 4 + 3] > sc[2 * 4 + 3] && sc[2 * 4 + 3] > sc[3 * 4 + 3],
        "score tier decay order");

  /* NEP #78: created_at anchor (+6) and 1.15 Hebbian cap on episodic/working; durable preference */
  memset(ids, 0, sizeof ids);
  memset(sc, 0, sizeof sc);
  memset(topk, 0, sizeof topk);
  const int64_t old45 = now - 45 * 86400;
  const int64_t fresh1h = now - 3600;
  set_cand(ids, sc, 0, 300, 2, 100, now, 4, 0, 0.0, 0.5);
  ids[0 * 8 + 6] = old45;
  set_cand(ids, sc, 1, 301, 2, 1, fresh1h, 1, 0, 0.0, 0.5);
  ids[1 * 8 + 6] = fresh1h;
  set_cand(ids, sc, 2, 302, 2, 500, now, 4, 0, 0.0, 0.5);
  ids[2 * 8 + 6] = old45;
  set_cand(ids, sc, 3, 303, 1, 100, now, 4, 0, 0.0, 0.5);
  ids[3 * 8 + 6] = old45;
  r = nep_score_final(&i, &s, &k, 4, now, 4);
  CHECK(r.status == 0 && (int64_t)r.bits == 4 && topk[0] == 3 && topk[1] == 1 && topk[2] == 0 && topk[3] == 2,
        "nep78 order %lld %lld %lld %lld", (long long)topk[0], (long long)topk[1], (long long)topk[2], (long long)topk[3]);
  CHECK(sc[0 * 4 + 3] == sc[2 * 4 + 3], "nep78 episodic hebbian cap");

  /* preference stays above episodic when both are 365 days old */
  memset(ids, 0, sizeof ids);
  memset(sc, 0, sizeof sc);
  memset(topk, 0, sizeof topk);
  const int64_t year_now = 40000000, year_old = year_now - 365 * 86400;
  set_cand(ids, sc, 0, 400, 2, 0, year_old, 1, 0, 0.0, 0.5);
  ids[0 * 8 + 6] = year_old;
  set_cand(ids, sc, 1, 401, 1, 0, year_old, 1, 0, 0.0, 0.5);
  ids[1 * 8 + 6] = year_old;
  r = nep_score_final(&i, &s, &k, 2, year_now, 2);
  CHECK(r.status == 0 && (int64_t)r.bits == 2 && topk[0] == 1 && topk[1] == 0,
        "preference above episodic at 365d %lld %lld", (long long)topk[0], (long long)topk[1]);

  /* top_k_limit truncates */
  memset(ids, 0, sizeof ids);
  memset(sc, 0, sizeof sc);
  set_cand(ids, sc, 0, 100, 0, 0, old, 1, 1, 1.0, 0.5);
  set_cand(ids, sc, 4, 104, 0, 10, old, 1, 1, 1.0, 1.5);
  r = nep_score_final(&i, &s, &k, 7, now, 2);
  CHECK(r.status == 0 && (int64_t)r.bits == 2 && topk[0] == 4 && topk[1] == 0, "score limit 2");

  /* zero candidates */
  r = nep_score_final(&i, &s, &k, 0, now, 10);
  CHECK(r.status == 0 && (int64_t)r.bits == 0, "score zero st=%d bits=%lld", r.status, (long long)r.bits);

  /* assign_vec_ranks: reads the cosine from scores[i*4+0]; cutoff 0.0001, asc memory_id tie-break */
  memset(ids, 0, sizeof ids);
  memset(sc, 0, sizeof sc);
  ids[0 * 8] = 10; sc[0 * 4] = 0.9;
  ids[1 * 8] = 30; sc[1 * 4] = 0.5;
  ids[2 * 8] = 20; sc[2 * 4] = 0.5;
  ids[3 * 8] = 40; sc[3 * 4] = 0.0001;
  ids[4 * 8] = 50; sc[4 * 4] = -0.2;
  r = nep_assign_vec_ranks(&i, &s, 5);
  CHECK(r.status == 0 && (int64_t)r.bits == 3, "assign st=%d bits=%lld", r.status, (long long)r.bits);
  CHECK(ids[0 * 8 + 5] == 1 && ids[2 * 8 + 5] == 2 && ids[1 * 8 + 5] == 3 && ids[3 * 8 + 5] == 0 &&
            ids[4 * 8 + 5] == 0,
        "assign ranks %lld %lld %lld %lld %lld", (long long)ids[5], (long long)ids[13],
        (long long)ids[21], (long long)ids[29], (long long)ids[37]);
}

static void test_cosine(void) {
  double query[16], cand[16];
  unsigned char blob[1 + 8 * 4];
  rul_slice_mut_t q = mut(query, sizeof query);
  rul_slice_mut_t c = mut(cand, sizeof cand);
  rul_abi_result_t r;

  /* identical unit vectors -> 1.0 */
  memset(query, 0, sizeof query);
  query[0] = 2.0; /* query is L2-normalized in place by the library */
  blob[0] = 0x03;
  put_f64(blob + 1, 1.0);
  put_f64(blob + 9, 0.0);
  put_f64(blob + 17, 0.0);
  put_f64(blob + 25, 0.0);
  rul_slice_t b = ro(blob, sizeof blob);
  r = nep_cosine_blob(&b, &q, &c, 4);
  CHECK(r.status == 0 && fabs(bits_f64(r.bits) - 1.0) < 1e-12, "cosine same st=%d v=%g", r.status, bits_f64(r.bits));

  /* orthogonal -> 0.0 */
  memset(query, 0, sizeof query);
  query[1] = 1.0;
  r = nep_cosine_blob(&b, &q, &c, 4);
  CHECK(r.status == 0 && fabs(bits_f64(r.bits)) < 1e-12, "cosine orth st=%d v=%g", r.status, bits_f64(r.bits));

  /* 45 degrees -> sqrt(0.5) */
  memset(query, 0, sizeof query);
  query[0] = 1.0;
  query[1] = 1.0;
  r = nep_cosine_blob(&b, &q, &c, 4);
  CHECK(r.status == 0 && fabs(bits_f64(r.bits) - 0.70710678118654752) < 1e-12, "cosine 45 st=%d v=%g", r.status, bits_f64(r.bits));

  /* dimension mismatch -> -2.0 (domain error, no trap) */
  r = nep_cosine_blob(&b, &q, &c, 3);
  CHECK(r.status == 0 && bits_f64(r.bits) == -2.0, "cosine dim mismatch st=%d v=%g", r.status, bits_f64(r.bits));

  /* zero query -> 0.0 */
  memset(query, 0, sizeof query);
  r = nep_cosine_blob(&b, &q, &c, 4);
  CHECK(r.status == 0 && bits_f64(r.bits) == 0.0, "cosine zero query st=%d v=%g", r.status, bits_f64(r.bits));

  /* non-finite query -> error, no trap */
  memset(query, 0, sizeof query);
  query[0] = NAN;
  r = nep_cosine_blob(&b, &q, &c, 4);
  CHECK(r.status == 0 && bits_f64(r.bits) == -2.0, "cosine nan st=%d v=%g", r.status, bits_f64(r.bits));
}

static void test_scalars(void) {
  rul_abi_result_t r;
  r = nep_ema_update(0.5, 1.0, 1);
  CHECK(r.status == 0 && fabs(bits_f64(r.bits) - 0.65) < 1e-12, "ema explicit st=%d v=%g", r.status, bits_f64(r.bits));
  r = nep_ema_update(0.5, 1.0, 0);
  CHECK(r.status == 0 && fabs(bits_f64(r.bits) - 0.575) < 1e-12, "ema implicit st=%d v=%g", r.status, bits_f64(r.bits));
  r = nep_ema_update(NAN, 1.0, 1);
  CHECK(r.status == 0 && fabs(bits_f64(r.bits) - 0.65) < 1e-12, "ema nan w st=%d v=%g", r.status, bits_f64(r.bits));
  r = nep_ema_update(5.0, -3.0, 1);
  CHECK(r.status == 0 && bits_f64(r.bits) >= 0.0 && bits_f64(r.bits) <= 1.0, "ema clamp v=%g", bits_f64(r.bits));

  r = nep_check_valid_window(10, 20);
  CHECK(r.status == 0 && (int64_t)r.bits == 1, "window ok");
  r = nep_check_valid_window(20, 20);
  CHECK(r.status == 0 && (int64_t)r.bits == 1, "window equal");
  r = nep_check_valid_window(30, 20);
  CHECK(r.status == 0 && (int64_t)r.bits == 0, "window inverted");
}

/* ------------------------------------------------------------ fail-closed */

static void test_fail_closed(void) {
  char out[64];
  rul_slice_mut_t o = mut(out, sizeof out);
  rul_abi_result_t r;

  /* NULL descriptors */
  r = nep_normalize_vi(NULL, &o);
  CHECK(r.status == RUL_ABI_ERR_NULL_DESC, "null ro desc status=%d", r.status);
  rul_slice_t good = ro("abc", 3);
  r = nep_normalize_vi(&good, NULL);
  CHECK(r.status == RUL_ABI_ERR_NULL_DESC, "null mut desc status=%d", r.status);
  r = nep_check_pii(NULL);
  CHECK(r.status == RUL_ABI_ERR_NULL_DESC, "null pii desc status=%d", r.status);

  /* NULL pointer with non-zero length */
  rul_slice_t np = ro(NULL, 8);
  r = nep_normalize_vi(&np, &o);
  CHECK(r.status == RUL_ABI_ERR_BAD_PTR, "null ptr status=%d", r.status);
  r = nep_check_luhn(&np);
  CHECK(r.status == RUL_ABI_ERR_BAD_PTR, "null ptr luhn status=%d", r.status);
  rul_slice_mut_t nm = mut(NULL, 8);
  r = nep_normalize_vi(&good, &nm);
  CHECK(r.status == RUL_ABI_ERR_BAD_PTR, "null mut ptr status=%d", r.status);

  /* length above the 1 MiB region cap (rejected before any access) */
  rul_slice_t huge = ro(out, (size_t)1 << 40);
  r = nep_normalize_vi(&huge, &o);
  CHECK(r.status == RUL_ABI_ERR_BOUNDS, "huge len status=%d", r.status);
  rul_slice_t just_over = ro(out, (size_t)1048576 + 1);
  r = nep_check_pii(&just_over);
  CHECK(r.status == RUL_ABI_ERR_BOUNDS, "cap+1 status=%d", r.status);
  rul_slice_mut_t big_ids = mut(out, (size_t)65537 * 8);
  rul_slice_mut_t sc = mut(out, 64);
  r = nep_assign_vec_ranks(&big_ids, &sc, 1);
  CHECK(r.status < 0, "ids over cap status=%d", r.status);

  /* overlapping caller buffers */
  char shared[64];
  memset(shared, 'a', sizeof shared);
  rul_slice_t sro = ro(shared, 32);
  rul_slice_mut_t smu = mut(shared + 16, 32);
  r = nep_normalize_vi(&sro, &smu);
  CHECK(r.status == RUL_ABI_ERR_OVERLAP, "overlap status=%d", r.status);

  /* invalid UTF-8 -> fail-closed trap (status 70), never a crash */
  static const struct {
    const char *name;
    const char *bytes;
    size_t len;
  } bad[] = {
      {"stray continuation", "ab\x80z", 4},
      {"0xFF byte", "ab\xff\xfe", 4},
      {"truncated 2-byte", "a\xc3", 2},
      {"truncated 3-byte", "\xe1\xbb", 2},
      {"truncated 4-byte", "\xf0\x9f\x98", 3},
      {"overlong C0 AF", "\xc0\xaf", 2},
      {"overlong E0 80 80", "\xe0\x80\x80", 3},
      {"surrogate ED A0 80", "\xed\xa0\x80", 3},
      {"above U+10FFFF", "\xf4\x90\x80\x80", 4},
      {"bad continuation", "\xe1\x41\x41", 3},
  };
  for (size_t n = 0; n < sizeof bad / sizeof bad[0]; n++) {
    char scratch[64];
    rul_slice_t in = ro(bad[n].bytes, bad[n].len);
    rul_slice_mut_t so = mut(scratch, sizeof scratch);
    r = nep_normalize_vi(&in, &so);
    CHECK(r.status == RUL_TRAP_CONTRACT_FAILED && r.bits == 0, "normalize bad utf8 '%s' status=%d", bad[n].name, r.status);
    r = nep_route_query(&in, &so);
    CHECK(r.status == RUL_TRAP_CONTRACT_FAILED && r.bits == 0, "route bad utf8 '%s' status=%d", bad[n].name, r.status);
  }

  /* host still alive and the library still correct after every failure above */
  char scratch[64];
  rul_slice_t ok = ro("Vi\xe1\xbb\x87t", 6);
  rul_slice_mut_t so = mut(scratch, sizeof scratch);
  r = nep_normalize_vi(&ok, &so);
  CHECK(r.status == 0 && (int64_t)r.bits == 4 && memcmp(scratch, "viet", 4) == 0, "recovery normalize st=%d bits=%lld", r.status, (long long)r.bits);

  /* scorer: counts outside the buffers / caps are domain errors (-1), not crashes */
  int64_t ids[8 * 4];
  double scs[4 * 4];
  int64_t topk[4];
  memset(ids, 0, sizeof ids);
  memset(scs, 0, sizeof scs);
  rul_slice_mut_t i = mut(ids, sizeof ids);
  rul_slice_mut_t s = mut(scs, sizeof scs);
  rul_slice_mut_t k = mut(topk, sizeof topk);
  r = nep_score_final(&i, &s, &k, 5, 1000, 4); /* needs 5*8 ids, only 32 present */
  CHECK(r.status == 0 && (int64_t)r.bits == -1, "score n>buffer st=%d bits=%lld", r.status, (long long)r.bits);
  r = nep_score_final(&i, &s, &k, -1, 1000, 4);
  CHECK(r.status == 0 && (int64_t)r.bits == -1, "score n<0 st=%d bits=%lld", r.status, (long long)r.bits);
  r = nep_score_final(&i, &s, &k, 4, 1000, -1);
  CHECK(r.status == 0 && (int64_t)r.bits == -1, "score limit<0 st=%d bits=%lld", r.status, (long long)r.bits);
  r = nep_score_final(&i, &s, &k, 100000, 1000, 4);
  CHECK(r.status == 0 && (int64_t)r.bits == -1, "score n>cap st=%d bits=%lld", r.status, (long long)r.bits);
  r = nep_assign_vec_ranks(&i, &s, -3);
  CHECK(r.status == 0 && (int64_t)r.bits < 0, "assign n<0 st=%d bits=%lld", r.status, (long long)r.bits);

  /* guardrail: PII scan over a buffer that is all high bytes does not crash */
  unsigned char junk[256];
  memset(junk, 0xff, sizeof junk);
  rul_slice_t jk = ro(junk, sizeof junk);
  r = nep_check_pii(&jk);
  CHECK(r.status == 0 && (int64_t)r.bits == 0, "pii junk st=%d bits=%lld", r.status, (long long)r.bits);

  /* cosine: blob with an unknown tag and an oversized dimension are domain errors */
  double query[8] = {1, 0, 0, 0, 0, 0, 0, 0}, cand[8];
  rul_slice_mut_t q = mut(query, sizeof query);
  rul_slice_mut_t c = mut(cand, sizeof cand);
  unsigned char badblob[9] = {0x7e, 0, 0, 0, 0, 0, 0, 0, 0};
  rul_slice_t bb = ro(badblob, sizeof badblob);
  r = nep_cosine_blob(&bb, &q, &c, 4);
  CHECK(r.status == 0 && bits_f64(r.bits) == -2.0, "cosine bad tag st=%d v=%g", r.status, bits_f64(r.bits));
  r = nep_cosine_blob(&bb, &q, &c, 100000);
  CHECK(r.status == 0 && bits_f64(r.bits) == -2.0, "cosine dim cap st=%d v=%g", r.status, bits_f64(r.bits));
}

int main(void) {
  test_normalize();
  test_route();
  test_pii();
  test_scorer();
  test_cosine();
  test_scalars();
  test_fail_closed();

  if (g_fail != 0) {
    fprintf(stderr, "cabi_test: %d of %d checks FAILED\n", g_fail, g_checks);
    return 1;
  }
  printf("cabi_test: PASS (%d checks: happy path + fail-closed)\n", g_checks);
  return 0;
}
