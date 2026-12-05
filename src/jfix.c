// jfix — Photo Repair engine.
// Repairs baseline JPEGs (no restart markers) whose entropy-coded data has damaged regions.
// A DC reference grid (built from the file's embedded preview) is used to place every
// decodable stretch of data at its true position; AC data is copied bit-exactly, DC is
// re-encoded with corrected offsets, and truly lost blocks are interpolated.
//
//   jfix repair <in.jpg> <scan_end_hex|0> <ref.bin> <out.jpg> [map.pgm]
//   jfix check  <in.jpg>
//   jfix info   <in.jpg>
//   jfix planes <in.jpg> <out.bin>   full decode (continues past damage) to YCbCr planes
//   jfix recolor <in.jpg> <ref.bin> <out.jpg> <step> [map.pgm|-] [first_error_mcu]
//                                    colour-drift correction and reference check (see recolor.h)
// Machine-readable results are printed on stdout as KEY=VALUE lines; logs go to stderr.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <math.h>
#include <time.h>
static double nowSec(void) { struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts); return ts.tv_sec + ts.tv_nsec * 1e-9; }

typedef struct { int maxcode[18]; int valptr[17]; int mincode[17]; uint8_t vals[256];
                 int16_t look[1<<9]; uint8_t looklen[1<<9]; uint16_t ecode[256]; uint8_t elen[256]; int ok; } Huff;
static Huff HT[2][4];
static uint8_t *bb; static int64_t nbits;
static int W, Hh, ncomp, cH[4], cV[4], cQ[4], tdc[4], tac[4], dri, prec, sofType = -1;
static int qt0[4];
static int qtab[4][64]; // zigzag order
static int NB, bc[10], bx[10], by[10];
static int MX, MY, TOT, HMAX, VMAX;
static long sos;

static void fail(const char *why) { printf("UNSUPPORTED=%s\n", why); exit(3); }

static void build(Huff *h, const uint8_t *counts, const uint8_t *vals) {
    int code = 0, k = 0; memset(h, 0, sizeof *h); h->ok = 1;
    for (int l = 1; l <= 16; l++) {
        h->valptr[l] = k; h->mincode[l] = code;
        for (int i = 0; i < counts[l-1]; i++) {
            h->vals[k] = vals[k]; h->ecode[vals[k]] = code; h->elen[vals[k]] = l;
            if (l <= 9) { int sh = 9 - l; for (int j = 0; j < (1<<sh); j++) { h->look[(code<<sh)|j] = vals[k]; h->looklen[(code<<sh)|j] = l; } }
            k++; code++;
        }
        h->maxcode[l] = counts[l-1] ? code - 1 : -1;
        code <<= 1;
    }
}
static inline uint32_t peek16(int64_t p) {
    int64_t b = p >> 3; int s = p & 7;
    uint32_t v = ((uint32_t)bb[b]<<16) | ((uint32_t)bb[b+1]<<8) | bb[b+2];
    return (v >> (8 - s)) & 0xffff;
}
static inline int dsym(const Huff *h, int64_t *p) {
    uint32_t v = peek16(*p);
    int idx = v >> 7; if (h->looklen[idx]) { *p += h->looklen[idx]; return h->look[idx]; }
    for (int l = 10; l <= 16; l++) { int c = v >> (16 - l); if (h->maxcode[l] >= 0 && c <= h->maxcode[l] && c >= h->mincode[l]) { *p += l; return h->vals[h->valptr[l] + c - h->mincode[l]]; } }
    return -1;
}
static inline int ext(int64_t *p, int s) { if (!s) return 0; uint32_t v = peek16(*p) >> (16 - s); *p += s; if (v < (1u << (s-1))) return (int)v - (1<<s) + 1; return v; }

// ---- decoded MCU storage (grows) ----
static long NM, CAP;
static int64_t *Mstart; static int *Mchain; static uint16_t *Macoff, *Macl; static int32_t *Mrel; static int32_t *Moff; static int *place;
static void grow(void) {
    if (NM < CAP) return;
    CAP = CAP ? CAP * 2 : 1 << 16;
    Mstart = realloc(Mstart, sizeof(int64_t) * CAP); Mchain = realloc(Mchain, sizeof(int) * CAP);
    Macoff = realloc(Macoff, sizeof(uint16_t) * CAP * NB); Macl = realloc(Macl, sizeof(uint16_t) * CAP * NB);
    Mrel = realloc(Mrel, sizeof(int32_t) * CAP * NB);
    if (!Mstart || !Mchain || !Macoff || !Macl || !Mrel) { fprintf(stderr, "out of memory\n"); exit(2); }
}
static int dmcu(int64_t *p, int *dcd, uint16_t *aco, uint16_t *acl) {
    int64_t st = *p;
    for (int b = 0; b < NB; b++) {
        int c = bc[b];
        int s = dsym(&HT[0][tdc[c]], p); if (s < 0 || s > 11) return -1;
        dcd[b] = ext(p, s);
        int64_t a0 = *p;
        for (int k = 1; k < 64;) {
            int rs = dsym(&HT[1][tac[c]], p); if (rs < 0) return -2;
            int r = rs >> 4, sz = rs & 15;
            if (!sz) { if (r == 15) { k += 16; continue; } break; }
            k += r; if (k > 63) return -3; *p += sz; k++;
        }
        if (*p > nbits) return -4;
        if (a0 - st > 65535 || *p - a0 > 65535) return -5;
        aco[b] = (uint16_t)(a0 - st); acl[b] = (uint16_t)(*p - a0);
    }
    return 0;
}

// ---- reference grid ----
static int16_t *R[4]; static int RW[4], RH[4];
static inline int refb(int t, int b) { int r = t / MX, col = t % MX, c = bc[b]; return R[c][(r * cV[c] + by[b]) * RW[c] + col * cH[c] + bx[b]]; }
static double fitS(long g, int n, int t, double *off, int step) {
    double s[4] = {0}; int cnt[4] = {0};
    if (t < 0 || t + n > TOT) return 1e9;
    for (int i = 0; i < n; i += step) for (int b = 0; b < NB; b++) { s[bc[b]] += refb(t+i, b) - Mrel[(g+i)*NB + b]; cnt[bc[b]]++; }
    for (int c = 0; c < ncomp; c++) off[c] = cnt[c] ? s[c] / cnt[c] : 0;
    double e = 0; int m = 0;
    for (int i = 0; i < n; i += step) for (int b = 0; b < NB; b++) { e += fabs(refb(t+i, b) - Mrel[(g+i)*NB + b] - off[bc[b]]); m++; }
    return e / m;
}
static double resid1(long g, int t, const int *off) {
    double e = 0;
    for (int b = 0; b < NB; b++) e += fabs(refb(t, b) - Mrel[g*NB + b] - off[bc[b]]);
    return e / NB;
}
static int hist[16384];
static int medianv(const int *v, int n) {
    memset(hist, 0, sizeof hist);
    for (int i = 0; i < n; i++) { int x = v[i] + 8192; if (x < 0) x = 0; if (x > 16383) x = 16383; hist[x]++; }
    int c = 0; for (int x = 0; x < 16384; x++) { c += hist[x]; if (c * 2 >= n) return x - 8192; }
    return 0;
}

// ---- bit writer ----
static uint8_t *ob; static long on, ocap; static uint32_t acc; static int an;
static inline void putbits(uint32_t v, int n) {
    while (n > 0) {
        int k = n > 16 ? 16 : n; n -= k;
        acc = (acc << k) | ((v >> n) & ((1u << k) - 1)); an += k;
        while (an >= 8) {
            if (on + 4 > ocap) { ocap *= 2; ob = realloc(ob, ocap); }
            uint8_t b = (acc >> (an - 8)) & 0xFF; an -= 8; ob[on++] = b; if (b == 0xFF) ob[on++] = 0;
        }
    }
}
static void putdc(int c, int diff) {
    int a = diff < 0 ? -diff : diff, s = 0; while (a) { s++; a >>= 1; }
    Huff *h = &HT[0][tdc[c]];
    if (s > 11 || !h->elen[s]) { // clamp to the largest category this table can code
        int ms = 11; while (ms > 0 && !h->elen[ms]) ms--;
        int lim = (1 << ms) - 1; diff = diff > lim ? lim : (diff < -lim ? -lim : diff);
        a = diff < 0 ? -diff : diff; s = 0; while (a) { s++; a >>= 1; }
    }
    putbits(h->ecode[s], h->elen[s]);
    if (s) putbits(diff < 0 ? (uint32_t)(diff + (1<<s) - 1) : (uint32_t)diff, s);
}
static void copybits(int64_t p, int n) { while (n > 0) { int k = n > 16 ? 16 : n; putbits(peek16(p) >> (16 - k), k); p += k; n -= k; } }
// one AC coefficient (run of zeros before it, value); returns 0 if this table can't code it
static int putac(int c, int run, int v) {
    int a = v < 0 ? -v : v, s = 0; while (a) { s++; a >>= 1; }
    if (!s || s > 10) return 0;
    Huff *h = &HT[1][tac[c]]; int rs = (run << 4) | s;
    if (!h->elen[rs]) return 0;
    putbits(h->ecode[rs], h->elen[rs]);
    putbits(v < 0 ? (uint32_t)(v + (1<<s) - 1) : (uint32_t)v, s);
    return 1;
}
static int fcmp(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return x < y ? -1 : x > y; }
// median of (reference - image) over the real blocks of row(u) within 12 MCUs of u's column
static double edgeOff(int u, int b, const int *smap) {
    int r = u / MX, col = u % MX, c = bc[b]; double v[25]; int n = 0;
    for (int x = col - 12; x <= col + 12; x++) {
        if (x < 0 || x >= MX) continue;
        int t = r * MX + x, sg = smap[t]; if (sg < 0) continue;
        v[n++] = refb(t, b) - (Mrel[(long)sg*NB+b] + Moff[(long)sg*4+c]);
    }
    if (!n) return refb(u, b) - (Mrel[(long)smap[u]*NB+b] + Moff[(long)smap[u]*4+c]);
    qsort(v, n, sizeof(double), fcmp); return n & 1 ? v[n/2] : 0.5 * (v[n/2-1] + v[n/2]);
}
static void puteob(int c) { Huff *h = &HT[1][tac[c]]; putbits(h->ecode[0], h->elen[0]); }

// ---- header parsing ----
static uint8_t *D; static long DN;

// ---- header self-healing: recognise segments by their contents when the marker byte is damaged ----
static int headerFixes = 0;
static int isDHT(const uint8_t *seg, int L) {
    int q = 0; if (L < 2 + 17) return 0;
    while (q < L - 2) {
        if (q + 17 > L - 2) return 0;
        int tc = seg[q] >> 4, th = seg[q] & 15; if (tc > 1 || th > 3) return 0;
        int tot = 0; for (int j = 0; j < 16; j++) tot += seg[q+1+j];
        if (tot == 0 || tot > 256) return 0;
        q += 17 + tot;
    }
    return q == L - 2;
}
static int isDQT(const uint8_t *seg, int L) {
    int q = 0; if (L < 2 + 65) return 0;
    while (q < L - 2) { int pq = seg[q] >> 4, tq = seg[q] & 15; if (pq > 1 || tq > 3) return 0; q += pq ? 129 : 65; }
    return q == L - 2;
}
static int isSOF(const uint8_t *seg, int L) {
    if (L < 8) return 0; int n = seg[5];
    if (n < 1 || n > 4 || L != 8 + 3 * n) return 0;
    if (seg[0] != 8 && seg[0] != 12) return 0;
    int h = (seg[1]<<8)|seg[2], w = (seg[3]<<8)|seg[4]; if (!w || !h) return 0;
    for (int c = 0; c < n; c++) { int hv = seg[7+3*c]; if ((hv>>4) < 1 || (hv>>4) > 4 || (hv&15) < 1 || (hv&15) > 4 || seg[8+3*c] > 3) return 0; }
    return 1;
}
static int isSOS(const uint8_t *seg, int L) {
    int n = seg[0]; if (n < 1 || n > 4 || L != 6 + 2 * n) return 0;
    return seg[1 + 2*n] == 0 && seg[2 + 2*n] == 63 && seg[3 + 2*n] == 0;
}
/// Returns the marker this segment really is; fixes D in place when it differs.
static int healMarker(long i, int m, const uint8_t *seg, int L) {
    if (m >= 0xE0 && m <= 0xEF) return m;          // APPn: opaque blobs, trust them
    if (m == 0xFE || m == 0xDD) return m;
    int dht = isDHT(seg, L), dqt = isDQT(seg, L), sof = isSOF(seg, L), sos = isSOS(seg, L);
    int ok = (m == 0xC4 && dht) || (m == 0xDB && dqt) || (m == 0xDA && sos) ||
             (m >= 0xC0 && m <= 0xCF && m != 0xC4 && m != 0xC8 && m != 0xCC && sof);
    if (ok) return m;
    int guess = -1, n = dht + dqt + sof + sos;
    if (n == 1) guess = dht ? 0xC4 : dqt ? 0xDB : sof ? 0xC0 : 0xDA;
    if (guess < 0) return m;
    D[i+1] = (uint8_t)guess; headerFixes++;
    fprintf(stderr, "header: segment at %ld had marker FF%02X, repaired to FF%02X\n", i, m, guess);
    return guess;
}

static void parse(void) {
    if (DN < 4 || D[0] != 0xFF || D[1] != 0xD8) fail("not_a_jpeg");
    long i = 2;
    while (i + 4 <= DN) {
        if (D[i] != 0xFF) fail("broken_header");
        int m = D[i+1];
        if (m == 0xFF) { i++; continue; }
        int L = (D[i+2]<<8) | D[i+3]; const uint8_t *seg = D + i + 4;
        if (i + 2 + L > DN) fail("truncated_header");
        m = healMarker(i, m, seg, L);
        if (m == 0xC4) { int q = 0; while (q < L - 2) { int tc = seg[q]>>4, th = seg[q]&15; if (tc > 1 || th > 3) fail("bad_huffman_table"); int tot = 0; for (int j = 0; j < 16; j++) tot += seg[q+1+j]; build(&HT[tc][th], seg+q+1, seg+q+17); q += 17 + tot; } }
        else if (m == 0xDB) { int q = 0; while (q < L - 2) { int pq = seg[q]>>4, tq = seg[q]&15; qt0[tq & 3] = pq ? (seg[q+1]<<8 | seg[q+2]) : seg[q+1]; for (int z = 0; z < 64; z++) qtab[tq & 3][z] = pq ? (seg[q+1+2*z]<<8 | seg[q+2+2*z]) : seg[q+1+z]; q += pq ? 129 : 65; } }
        else if (m == 0xDD) { dri = (seg[0]<<8) | seg[1]; }
        else if (m >= 0xC0 && m <= 0xCF && m != 0xC4 && m != 0xC8 && m != 0xCC) {
            sofType = m - 0xC0;
            prec = seg[0]; Hh = (seg[1]<<8)|seg[2]; W = (seg[3]<<8)|seg[4]; ncomp = seg[5];
            if (ncomp < 1 || ncomp > 4) fail("bad_components");
            for (int c = 0; c < ncomp; c++) { cH[c] = seg[7+3*c]>>4; cV[c] = seg[7+3*c]&15; cQ[c] = seg[8+3*c] & 3; }
        }
        else if (m == 0xDA) {
            int ns = seg[0]; if (ns != ncomp) fail("non_interleaved_scan");
            for (int c = 0; c < ns; c++) { tdc[c] = seg[2+2*c]>>4; tac[c] = seg[2+2*c]&15; }
            sos = i + 2 + L; break;
        }
        i += 2 + L;
    }
    if (sofType < 0 || !sos) fail("no_image_data");
    if (sofType == 2 || sofType == 6 || sofType == 10 || sofType == 14) fail("progressive_jpeg");
    if (sofType != 0 && sofType != 1) fail("unusual_jpeg_type");
    if (prec != 8) fail("not_8bit");
    if (dri) fail("restart_markers");
    HMAX = VMAX = 1; for (int c = 0; c < ncomp; c++) { if (cH[c] > HMAX) HMAX = cH[c]; if (cV[c] > VMAX) VMAX = cV[c]; }
    if (ncomp == 1) { cH[0] = cV[0] = HMAX = VMAX = 1; }
    NB = 0;
    for (int c = 0; c < ncomp; c++) for (int v = 0; v < cV[c]; v++) for (int h = 0; h < cH[c]; h++) { if (NB >= 10) fail("bad_sampling"); bc[NB] = c; bx[NB] = h; by[NB] = v; NB++; }
    for (int c = 0; c < ncomp; c++) if (!HT[0][tdc[c]].ok || !HT[1][tac[c]].ok) fail("missing_huffman_table");
    MX = (W + 8*HMAX - 1) / (8*HMAX); MY = (Hh + 8*VMAX - 1) / (8*VMAX); TOT = MX * MY;
    for (int c = 0; c < ncomp; c++) { RW[c] = MX * cH[c]; RH[c] = MY * cV[c]; }
}
static long lastEOI(long upto) { for (long q = upto - 2; q > sos; q--) if (D[q] == 0xFF && D[q+1] == 0xD9) return q; return upto; }
static void loadbits(long end) {
    bb = malloc(end - sos + 16); long nb = 0;
    for (long q = sos; q < end; q++) { bb[nb++] = D[q]; if (D[q] == 0xFF && q + 1 < end && D[q+1] == 0x00) q++; }
    memset(bb + nb, 0xFF, 8); nbits = nb * 8;
}
static void decodeAll(int stopFirstErr) {
    int64_t p = 0; int chain = 0; int pred[4] = {0};
    int dcd[10]; uint16_t aco[10], acl[10];
    while (p < nbits - 16) {
        int64_t st = p;
        if (dmcu(&p, dcd, aco, acl) < 0) {
            if (stopFirstErr) { printf("FIRST_ERROR_MCU=%ld\n", NM); return; }
            p = ((st >> 3) + 1) << 3; chain++; memset(pred, 0, sizeof pred); continue;
        }
        grow();
        Mstart[NM] = st; Mchain[NM] = chain;
        for (int b = 0; b < NB; b++) { int c = bc[b]; pred[c] += dcd[b]; Mrel[NM*NB+b] = pred[c]; Macoff[NM*NB+b] = aco[b]; Macl[NM*NB+b] = acl[b]; }
        NM++;
        if (stopFirstErr && NM == TOT) { printf("FIRST_ERROR_MCU=-1\n"); return; }
    }
    if (stopFirstErr) printf("FIRST_ERROR_MCU=%ld\n", NM);
}


// ---- full decode (used for the small embedded preview): continues past damage like libjpeg ----
static const int zz[64] = {0,1,8,16,9,2,3,10,17,24,32,25,18,11,4,5,12,19,26,33,40,48,41,34,27,20,13,6,7,14,21,28,35,42,49,56,57,50,43,36,29,22,15,23,30,37,44,51,58,59,52,45,38,31,39,46,53,60,61,54,47,55,62,63};
static int dblock(int64_t *p, int c, int *pred, int *coef) {
    memset(coef, 0, 64 * sizeof(int));
    int s = dsym(&HT[0][tdc[c]], p); if (s < 0 || s > 11) return -1;
    *pred += ext(p, s); coef[0] = *pred;
    for (int k = 1; k < 64;) {
        int rs = dsym(&HT[1][tac[c]], p); if (rs < 0) return -2;
        int r = rs >> 4, sz = rs & 15;
        if (!sz) { if (r == 15) { k += 16; continue; } break; }
        k += r; if (k > 63) return -3; coef[k] = ext(p, sz); k++;
    }
    return *p > nbits ? -4 : 0;
}
static void idct8(const int *coef, const int *q, uint8_t *out, int stride) {
    static double cs[8][8]; static int init = 0;
    if (!init) { for (int x = 0; x < 8; x++) for (int u = 0; u < 8; u++) cs[x][u] = (u ? 1.0 : M_SQRT1_2) * cos((2*x+1) * u * M_PI / 16) / 2; init = 1; }
    double F[64], T[64];
    for (int z = 0; z < 64; z++) F[zz[z]] = coef[z] * (double)q[z];
    for (int v = 0; v < 8; v++) for (int x = 0; x < 8; x++) { double a = 0; for (int u = 0; u < 8; u++) a += cs[x][u] * F[v*8+u]; T[v*8+x] = a; }
    for (int y = 0; y < 8; y++) for (int x = 0; x < 8; x++) { double a = 0; for (int v = 0; v < 8; v++) a += cs[y][v] * T[v*8+x];
        int val = (int)lround(a + 128); out[y*stride + x] = val < 0 ? 0 : val > 255 ? 255 : val; }
}
static int planesMode(const char *outPath) {
    loadbits(lastEOI(DN));
    decodeAll(0);
    long firstErr = -1; int nch = NM ? Mchain[NM-1] + 1 : 0;
    // place chains: first at the start, last anchored to the end of the image, middle ones in sequence
    int *tmap = malloc(sizeof(int) * TOT); for (int t = 0; t < TOT; t++) tmap[t] = -1;
    int *off = calloc((size_t)(NM + 1) * 4, sizeof(int));
    static int dv[4][20000];
    long cs = 0; int tnext = 0;
    while (cs < NM) {
        long ce = cs; while (ce < NM && Mchain[ce] == Mchain[cs]) ce++;
        long len = ce - cs; int first = Mchain[cs] == 0 && cs == 0, last = ce == NM;
        if (!first && firstErr < 0) firstErr = tnext;
        if (first || len >= 16) {
            int t0 = first ? 0 : last ? (int)(TOT - len) : tnext;
            if (t0 < tnext - 64) t0 = tnext; // never jump far backwards
            int oc[4] = {0};
            if (!first) {
                int nd[4] = {0};
                for (long q = cs; q < ce; q++) { int t = t0 + (int)(q - cs); if (t < MX || t >= TOT || tmap[t - MX] < 0) continue; int a = tmap[t - MX];
                    for (int bk = 0; bk < NB; bk++) { int c = bc[bk]; if (nd[c] < 20000) dv[c][nd[c]++] = Mrel[(long)a*NB+bk] + off[a*4+c] - Mrel[q*NB+bk]; } }
                for (int c = 0; c < ncomp; c++) if (nd[c] >= 8) oc[c] = medianv(dv[c], nd[c]);
            }
            for (long q = cs; q < ce; q++) { int t = t0 + (int)(q - cs); if (t >= 0 && t < TOT && tmap[t] < 0) { tmap[t] = (int)q; memcpy(&off[q*4], oc, sizeof oc); } }
            tnext = t0 + (int)len;
        }
        cs = ce;
    }
    int pw[4], ph[4]; uint8_t *P[4];
    for (int c = 0; c < ncomp; c++) { pw[c] = MX * cH[c] * 8; ph[c] = MY * cV[c] * 8; P[c] = malloc((size_t)pw[c] * ph[c]); memset(P[c], 128, (size_t)pw[c] * ph[c]); }
    int coef[64], missing = 0;
    for (int t = 0; t < TOT; t++) {
        int r0 = t / MX, c0 = t % MX, q = tmap[t];
        int64_t p = q >= 0 ? Mstart[q] : 0;
        for (int b = 0; b < NB; b++) {
            int c = bc[b]; int bxp = (c0 * cH[c] + bx[b]) * 8, byp = (r0 * cV[c] + by[b]) * 8;
            uint8_t *dst = P[c] + (size_t)byp * pw[c] + bxp;
            int dummy = 0;
            if (q >= 0 && dblock(&p, c, &dummy, coef) >= 0) { coef[0] = Mrel[(long)q*NB+b] + off[q*4+c]; idct8(coef, qtab[cQ[c]], dst, pw[c]); }
            else if (byp >= 8 * cV[c]) { for (int y = 0; y < 8; y++) memcpy(dst + (size_t)y * pw[c], dst - (size_t)(8 * cV[c] - y) * pw[c] + 0, 8); }
        }
        if (q < 0) missing++;
    }
    FILE *o = fopen(outPath, "wb"); if (!o) { perror(outPath); return 1; }
    int32_t hd[3] = {W, Hh, ncomp}; fwrite("PLNS", 1, 4, o); fwrite(hd, 4, 3, o);
    uint8_t *row = malloc(W);
    for (int c = 0; c < ncomp; c++) for (int y = 0; y < Hh; y++) {
        int sy = y * cV[c] / VMAX; for (int x = 0; x < W; x++) row[x] = P[c][(size_t)sy * pw[c] + x * cH[c] / HMAX];
        fwrite(row, 1, W, o);
    }
    fclose(o);
    printf("FIRST_ERROR_MCU=%ld\nCHAINS=%d\nMISSING_MCUS=%d\n", firstErr, nch, missing);
    return 0;
}

// reference: "JREF" int32 ncomp, per comp int32 w,h, then int16 data
static int readRef(const char *path) {
    FILE *f = fopen(path, "rb"); if (!f) { perror(path); return 1; }
    char mg[4]; int32_t rn; if (fread(mg, 1, 4, f) != 4 || memcmp(mg, "JREF", 4) || fread(&rn, 4, 1, f) != 1 || rn != ncomp) { fprintf(stderr, "bad reference\n"); return 1; }
    for (int c = 0; c < ncomp; c++) {
        int32_t wh[2]; if (fread(wh, 4, 2, f) != 2 || wh[0] != RW[c] || wh[1] != RH[c]) { fprintf(stderr, "reference size mismatch\n"); return 1; }
        R[c] = malloc(2L * RW[c] * RH[c]); if (fread(R[c], 2, (size_t)RW[c] * RH[c], f) != (size_t)RW[c] * RH[c]) { fprintf(stderr, "short reference\n"); return 1; }
    }
    fclose(f);
    return 0;
}

#include "recolor.h"

int main(int argc, char **argv) {
    if (argc < 3) { fprintf(stderr, "usage: jfix repair|check|info ...\n"); return 1; }
    FILE *f = fopen(argv[2], "rb"); if (!f) { perror(argv[2]); return 1; }
    fseek(f, 0, SEEK_END); DN = ftell(f); fseek(f, 0, SEEK_SET);
    D = malloc(DN + 16); if (fread(D, 1, DN, f) != (size_t)DN) { perror("read"); return 1; } fclose(f);
    memset(D + DN, 0, 16);
    parse();
    printf("WIDTH=%d\nHEIGHT=%d\nCOMPONENTS=%d\nMCU_X=%d\nMCU_Y=%d\nMCU_H=%d\nMCU_W=%d\nTOTAL_MCUS=%d\n", W, Hh, ncomp, MX, MY, 8*VMAX, 8*HMAX, TOT);
    for (int c = 0; c < ncomp; c++) printf("COMP%d=%d,%d,%d,%d\n", c, cH[c], cV[c], RW[c], RH[c]);
    printf("Q0=%d\nSOS=%ld\nHEADER_FIXED=%d\nPROGRESSIVE=0\n", qt0[cQ[0]], sos, headerFixes);
    if (!strcmp(argv[1], "info")) return 0;
    if (!strcmp(argv[1], "planes") && argc > 3) return planesMode(argv[3]);
    if (!strcmp(argv[1], "recolor") && argc > 4) return recolorMode(argc, argv);
    if (!strcmp(argv[1], "check")) { loadbits(lastEOI(DN)); decodeAll(1); return 0; }
    if (strcmp(argv[1], "repair") || argc < 6) { fprintf(stderr, "bad arguments\n"); return 1; }

    long end = strtol(argv[3], 0, 16); if (end <= sos || end > DN) end = lastEOI(DN);
    loadbits(end);
    if (readRef(argv[4])) return 1;

    decodeAll(0);
    int nchains = NM ? Mchain[NM-1] + 1 : 0;
    fprintf(stderr, "decoded %ld MCUs in %d chains (image has %d)\n", NM, nchains, TOT);
    if (getenv("JFIX_DEBUG")) { long cs = 0; while (cs < NM) { long ce = cs; while (ce < NM && Mchain[ce] == Mchain[cs]) ce++;
        fprintf(stderr, "  chain %d: %ld MCUs from byte %lld\n", Mchain[cs], ce - cs, (long long)(Mstart[cs] >> 3)); cs = ce; } }
    if (NM == 0) { printf("ERROR=no_decodable_data\n"); return 4; }

    // calibration on chain 0 (true position and offsets known)
    double bias[4] = {0}; int nbias = 0; double resids[64]; int nres = 0;
    for (long g0 = 0; g0 + 256 < NM && Mchain[g0+256] == 0 && g0 + 256 < TOT && nres < 64; g0 += 2048) {
        double off[4]; double e = fitS(g0, 256, (int)g0, off, 1);
        resids[nres++] = e;
        if (nres <= 30) { for (int c = 0; c < ncomp; c++) bias[c] += off[c]; nbias++; }
    }
    double GOOD;
    if (nres >= 3) {
        for (int a = 0; a < nres; a++) for (int b2 = a + 1; b2 < nres; b2++) if (resids[b2] < resids[a]) { double t = resids[a]; resids[a] = resids[b2]; resids[b2] = t; }
        { double q = qt0[cQ[0]] ? qt0[cQ[0]] : 1; GOOD = 3.0 * resids[nres / 2]; if (GOOD < 30.0 / q) GOOD = 30.0 / q; if (GOOD < 3) GOOD = 3;   /* coarse references (thumbnails) need more room */ }
    } else GOOD = 80.0 / (qt0[cQ[0]] ? qt0[cQ[0]] : 1);   // can't calibrate: be generous, the 0.7x runner-up test guards against false matches
    if (getenv("JFIX_GOOD") && *getenv("JFIX_GOOD")) GOOD = atof(getenv("JFIX_GOOD"));
    if (nbias >= 3) { for (int c = 0; c < ncomp; c++) bias[c] /= nbias; } else { for (int c = 0; c < ncomp; c++) bias[c] = 0; }
    fprintf(stderr, "threshold %.2f (median fit %.1f over %d pieces), preview bias %.1f %.1f %.1f\n", GOOD, nres ? resids[nres/2] : -1.0, nres, bias[0], bias[1], bias[2]);

    // placement
    place = malloc(sizeof(int) * NM); Moff = malloc(sizeof(int32_t) * NM * 4);
    int *smap = malloc(sizeof(int) * TOT);
    for (long g = 0; g < NM; g++) place[g] = -1;
    for (int t = 0; t < TOT; t++) smap[t] = -1;
    static int dv[4][20000];
    const int P = TOT >= 4096 ? 256 : 64;
    long g = 0; int tcont = 0; int ocont[4] = {0}, rcont[4] = {0}; int havecont = 1;
    long lastgood_g = -1; int lastgood_t = -1;
    double bitsPerMcu = (double)nbits / TOT;
    int nsegs = 0; int misses = 0;
#define SETPLACE(q, t, oc) do { place[q] = (t); memcpy(&Moff[(q)*4], oc, sizeof(int)*4); if ((t) >= 0 && (t) < TOT && smap[t] < 0) smap[t] = (int)(q); } while (0)
    double t0 = nowSec(), budget = getenv("JFIX_BUDGET") && *getenv("JFIX_BUDGET") ? atof(getenv("JFIX_BUDGET")) : 600.0;   // safety stop only: quality comes first
    int timedOut = 0;
    while (g < NM) {
        if (nowSec() - t0 > budget) { timedOut = 1; fprintf(stderr, "time budget reached at MCU %ld of %ld\n", g, NM); break; }
        long ce = g; while (ce < NM && Mchain[ce] == Mchain[g]) ce++;
        if (havecont) {
            long k = g; double win = 0; enum { WN = 8 }; double buf[WN]; int bi = 0, bn = 0; long lastok = g - 1;
            while (k < ce && tcont + (k - g) < TOT) {
                double r = resid1(k, tcont + (int)(k - g), rcont);
                if (bn == WN) win -= buf[bi]; else bn++;
                buf[bi] = r; win += r; bi = (bi + 1) % WN;
                if (bn == WN && win / WN > GOOD * 2.5) break;
                if (r <= GOOD * 3) lastok = k;
                k++;
            }
            int brokeEarly = k < ce && tcont + (k - g) < TOT;
            long upto = brokeEarly ? lastok - WN : lastok;
            for (long q = g; q <= upto; q++) SETPLACE(q, tcont + (int)(q - g), ocont);
            if (upto >= g) { lastgood_g = upto; lastgood_t = place[upto]; }
            havecont = 0;
            g = upto >= g ? upto + 1 : g + 1;
            if (g < ce && k >= ce) g = ce;
            continue;
        }
        if (ce - g < P) { g = ce; continue; }
        int tmin, tmax, est = -1, gapM = 0;
        if (lastgood_g < 0) { tmin = 0; tmax = TOT - P; }
        else {
            double gapbits = (double)(Mstart[g] - Mstart[lastgood_g]);
            gapM = (int)(gapbits / bitsPerMcu);
            est = lastgood_t + gapM;
            int span = (int)(gapbits / bitsPerMcu) * 2 + 3000;
            if (span > 40000) span = 40000;
            tmin = est - span; if (tmin < lastgood_t - 1500) tmin = lastgood_t - 1500; tmax = est + span;
            if (tmin < 0) tmin = 0; if (tmax > TOT - P) tmax = TOT - P;
        }
        // Two-level search: a cheap fit on every 8th MCU for every position, and the full fit only for
        // positions near the best cheap score so far (or where the byte count points).
        double best = 1e18, second = 1e18; int bt = -1; double boff[4] = {0};
        double bestC = 1e18, secondC = 1e18; int btC = -1;
        for (int t = tmin; t <= tmax; t++) {
            double off[4];
            double c = fitS(g, P, t, off, 8);
            if (c < bestC) { if (btC < 0 || abs(t - btC) > 4) secondC = bestC; bestC = c; btC = t; }
            else if (c < secondC && abs(t - btC) > 4) secondC = c;
            int nearEst = est >= 0 && abs(t - est) <= 24 + gapM / 8;      // always check where the byte count points
            if (!nearEst && (c > GOOD * 2 || c > bestC * 1.6 + 2)) continue;
            double e = fitS(g, P, t, off, 1);
            if (e < best) { if (bt < 0 || abs(t - bt) > 4) second = best; best = e; bt = t; memcpy(boff, off, sizeof off); }
            else if (e < second && abs(t - bt) > 4) second = e;
        }
        (void)secondC;   // competitive positions all get a full fit, so the runner-up comes from full fits only
        // accept a clear winner, or a good fit that also sits where the byte position predicts
        int agrees = est >= 0 && abs(bt - est) <= 24 + gapM / 8;
        if (bt >= 0 && best < GOOD && (best < 0.7 * second || (agrees && best <= second))) {
            int oc[4] = {0};
            int samechain = lastgood_g >= 0 && Mchain[lastgood_g] == Mchain[g] && bt == lastgood_t + (int)(g - lastgood_g);
            if (samechain) memcpy(oc, &Moff[lastgood_g*4], sizeof oc);
            else {
                int len = P; while (len < 8192 && g + len < ce && bt + len < TOT) len++;
                double o2[4]; fitS(g, len, bt, o2, 1);
                for (int c = 0; c < ncomp; c++) oc[c] = (int)lround(o2[c] - bias[c]);
                // prefer continuity with the real row directly above, when available
                int nd[4] = {0};
                for (long q = g; q < g + len && q < ce; q++) {
                    int t = bt + (int)(q - g), up = t - MX; if (up < 0 || smap[up] < 0) continue;
                    int a = smap[up];
                    for (int b = 0; b < NB; b++) { int c = bc[b]; if (nd[c] < 20000) dv[c][nd[c]++] = Mrel[a*NB+b] + Moff[a*4+c] - Mrel[q*NB+b]; }
                }
                int enough = 1; for (int c = 0; c < ncomp; c++) if (nd[c] < 64) enough = 0;
                if (enough) for (int c = 0; c < ncomp; c++) oc[c] = medianv(dv[c], nd[c]);
            }
            int rb[4]; for (int c = 0; c < 4; c++) rb[c] = (int)lround(boff[c]);
            long sg = g; int bad = 0;
            for (long q = g - 1; q >= 0 && Mchain[q] == Mchain[g] && bt - (g - q) >= 0; q--) {
                if (place[q] >= 0) break;
                if (resid1(q, bt - (int)(g - q), rb) > GOOD * 3) { if (++bad > 2) break; } else { bad = 0; sg = q; }
            }
            int t0 = bt - (int)(g - sg);
            fprintf(stderr, "  segment at byte ~%lld -> row %d col %d (fit %.1f vs %.1f)\n", (long long)(Mstart[sg] >> 3), t0 / MX, t0 % MX, best, second);
            for (long q = sg; q < g + P; q++) SETPLACE(q, t0 + (int)(q - sg), oc);
            lastgood_g = g + P - 1; lastgood_t = place[lastgood_g];
            tcont = lastgood_t + 1; memcpy(ocont, oc, sizeof oc); memcpy(rcont, rb, sizeof rb); havecont = 1;
            nsegs++; misses = 0;
            g = g + P;
        } else {
            if (getenv("JFIX_DEBUG") && misses < 6) fprintf(stderr, "  no anchor at mcu %ld (chain %d): best %.1f at t=%d, 2nd %.1f, window [%d,%d], GOOD %.1f\n", g, Mchain[g], best, bt, second, tmin, tmax, GOOD);
            misses++; g += misses > 8 ? P * 2 : P / 4;
        }
    }
    int miss = 0; for (int t = 0; t < TOT; t++) if (smap[t] < 0) miss++;
    int missRows = 0; for (int r = 0; r < MY; r++) for (int c = 0; c < MX; c++) if (smap[r*MX+c] < 0) { missRows++; break; }
    if (argc > 6) { FILE *mp = fopen(argv[6], "wb"); if (mp) { fprintf(mp, "P5 %d %d 255\n", MX, MY); for (int t = 0; t < TOT; t++) fputc(smap[t] < 0 ? 0 : 255, mp); fclose(mp); } }

    // encode
    ocap = nbits / 8 + (long)TOT * NB * 4 + 1024; ob = malloc(ocap); on = 0; acc = 0; an = 0;
    int pr[4] = {0};
    for (int t = 0; t < TOT; t++) {
        int s = smap[t];
        if (s >= 0) {
            for (int b = 0; b < NB; b++) {
                int c = bc[b]; int a = Mrel[s*NB+b] + Moff[s*4+c];
                putdc(c, a - pr[c]); pr[c] = a;
                copybits(Mstart[s] + Macoff[s*NB+b], Macl[s*NB+b]);
            }
        } else {
            int ua = -1, ub = -1, ka = 0, kb = 0;
            for (int k = 1; k <= 48; k++) { int u = t - k*MX; if (u < 0) break; if (smap[u] >= 0) { ua = u; ka = k; break; } }
            for (int k = 1; k <= 48; k++) { int u = t + k*MX; if (u >= TOT) break; if (smap[u] >= 0) { ub = u; kb = k; break; } }
            // Small gaps: blend the real rows around them. Larger holes: take the content from the reference
            // (the camera's preview) - its colour and shading per block - shifted to meet the real data at the
            // edges, instead of smearing the rows above and below into streaks.
            int small = ua >= 0 && ub >= 0 && ka + kb <= 3;
            for (int b = 0; b < NB; b++) {
                int c = bc[b]; double val;
                double A = ua >= 0 ? Mrel[smap[ua]*NB+b] + Moff[smap[ua]*4+c] : 0;
                double B = ub >= 0 ? Mrel[smap[ub]*NB+b] + Moff[smap[ub]*4+c] : 0;
                if (small) val = (A * kb + B * ka) / (ka + kb);
                else {
                    // how the reference relates to the real data at the hole's top and bottom edge, smoothed
                    // along the row so a coarse reference doesn't turn into stripes
                    double oa = ua >= 0 ? edgeOff(ua, b, smap) : bias[c], ob = ub >= 0 ? edgeOff(ub, b, smap) : bias[c];
                    double off = ua >= 0 && ub >= 0 ? (oa * kb + ob * ka) / (ka + kb) : ua >= 0 ? oa : ub >= 0 ? ob : bias[c];
                    val = refb(t, b) - off;
                }
                int a = (int)lround(val); if (a > 2047) a = 2047; if (a < -2048) a = -2048;
                putdc(c, a - pr[c]); pr[c] = a;
                if (!small) {
                    // shading inside the block from the reference's slope across neighbouring blocks
                    int r = t / MX, col = t % MX;
                    int gx0 = col * cH[c] + bx[b], gy0 = r * cV[c] + by[b];
                    int xl = gx0 > 0 ? gx0 - 1 : gx0, xr = gx0 + 1 < RW[c] ? gx0 + 1 : gx0;
                    int yu = gy0 > 0 ? gy0 - 1 : gy0, yd = gy0 + 1 < RH[c] ? gy0 + 1 : gy0;
                    double qd = qtab[cQ[c]][0];
                    double gxp = (xr > xl ? (R[c][gy0 * RW[c] + xr] - R[c][gy0 * RW[c] + xl]) / (double)(xr - xl) : 0) * qd / 64.0;   // levels per pixel
                    double gyp = (yd > yu ? (R[c][yd * RW[c] + gx0] - R[c][yu * RW[c] + gx0]) / (double)(yd - yu) : 0) * qd / 64.0;
                    int v1 = (int)lround(-18.23 * gxp / qtab[cQ[c]][1]), v2 = (int)lround(-18.23 * gyp / qtab[cQ[c]][2]);
                    int run = 0;
                    if (v1 && !putac(c, 0, v1)) v1 = 0;
                    if (!v1) run = 1;
                    if (v2) putac(c, run, v2);
                }
                puteob(c); // end of block
            }
        }
    }
    if (an) putbits(0x7F, 8 - an);
    FILE *o = fopen(argv[5], "wb"); if (!o) { perror(argv[5]); return 1; }
    fwrite(D, 1, sos, o); fwrite(ob, 1, on, o); fputc(0xFF, o); fputc(0xD9, o); fclose(o);
    printf("TIMED_OUT=%d\nCHAINS=%d\nSEGMENTS=%d\nMISSING_MCUS=%d\nMISSING_ROWS=%d\nMISSING_PCT=%.4f\nTHRESHOLD=%.2f\n", timedOut, nchains, nsegs, miss, missRows, 100.0 * miss / TOT, GOOD);
    return 0;
}
