// recolor.h — colour/brightness drift correction for a repaired (clean, single-chain) baseline JPEG.
//
//   jfix recolor <in.jpg> <ref.bin> <out.jpg> <min_step_levels|-1 for 1.5> [map.pgm|-] [first_error_mcu] [min_rows]
//   map: 255 fine, 128 still differs from the reference, 64 garbage smoothed over
//
// JPEG stores each block's average colour (DC) as a difference from the previous block, so damage can
// leave everything after it shifted by a constant: the picture is all there, but tinted or darker.
// Compared with the reference (the camera's own preview, in DC units), such a shift shows up as a step
// in (reference - image) along the scan order. We find those steps, measure each stretch's offset
// against the undamaged start of the image, and re-encode only the DC values; every other bit is copied.
// We also report how much of the result still disagrees with the reference (MISMATCH_PCT), so the app
// can be honest about photos that only look complete.

static int cmpf(const void *a, const void *b) { float x = *(const float *)a, y = *(const float *)b; return x < y ? -1 : x > y; }
static float medf(float *v, int n) { if (n <= 0) return 0; qsort(v, n, sizeof(float), cmpf); return n & 1 ? v[n/2] : 0.5f * (v[n/2-1] + v[n/2]); }

static float *RX[4];          // per MCU: mean(reference - image) per component, in that component's DC units
static float *WM[4];          // window medians
static double Tc[4];          // one "visible step" per component, in DC units
static int RNW;               // number of windows
enum { RWIN = 64, RK = 4 };   // window size (MCUs), minimum stretch on each side of a step (windows)
static int *cuts; static int ncuts, capcuts;

// mean of window medians over [a,b) via prefix sums
static double *PS[4];
static double wmean(int c, int a, int b) { return b > a ? (PS[c][b] - PS[c][a]) / (b - a) : 0; }

static void addcut(int k) { if (ncuts == capcuts) { capcuts = capcuts ? capcuts * 2 : 64; cuts = realloc(cuts, sizeof(int) * capcuts); } cuts[ncuts++] = k; }

// binary segmentation on window medians
static void segment(int a, int b, int depth) {
    if (b - a < 2 * RK || depth > 40) return;
    double bestS = 0; int bk = -1;
    for (int k = a + RK; k <= b - RK; k++) {
        double s = 0, sl = 0;
        for (int c = 0; c < ncomp; c++) {
            double d = fabs(wmean(c, a, k) - wmean(c, k, b)) / Tc[c];
            double dl = fabs(wmean(c, k - RK, k) - wmean(c, k, k + RK)) / Tc[c];   // the change must also be sharp locally
            if (d > s) s = d;
            if (dl > sl) sl = dl;
        }
        double sc = s < sl ? s : sl;
        if (sc > bestS) { bestS = sc; bk = k; }
    }
    if (bk < 0 || bestS < 1.0) return;
    addcut(bk);
    segment(a, bk, depth + 1); segment(bk, b, depth + 1);
}
static int cmpi(const void *a, const void *b) { return *(const int *)a - *(const int *)b; }

static int recolorMode(int argc, char **argv) {
    loadbits(lastEOI(DN));
    decodeAll(0);
    long NV = 0; while (NV < NM && NV < TOT && Mchain[NV] == 0) NV++;
    if (NV < TOT - 4L * MX || NV < MX) { printf("RECOLOR=skipped\n"); return 0; }
    long padded = TOT - NV;
    if (padded > 0) {   // data ends a little early (common in previews): repeat the row above for the last few blocks
        NM = NV;
        while (NM < TOT) {
            grow(); long u = NM - MX;
            Mstart[NM] = Mstart[u]; Mchain[NM] = 0;
            for (int b = 0; b < NB; b++) { Mrel[NM*NB+b] = Mrel[u*NB+b]; Macoff[NM*NB+b] = Macoff[u*NB+b]; Macl[NM*NB+b] = Macl[u*NB+b]; }
            NM++;
        }
    }
    if (readRef(argv[3])) return 1;
    // smallest colour step to correct, in pixel levels (0-255); a coarse reference (thumbnail) needs a bigger one
    double lev = atof(argv[5]); if (lev <= 0) lev = 1.5;
    if (getenv("JFIX_STEP") && *getenv("JFIX_STEP")) lev = atof(getenv("JFIX_STEP"));
    int nbc[4] = {0}; for (int b = 0; b < NB; b++) nbc[bc[b]]++;
    for (int c = 0; c < ncomp; c++) {
        int q = qtab[cQ[c]][0]; if (q < 1) q = 1;
        Tc[c] = lev * 8.0 / q;
        RX[c] = malloc(sizeof(float) * TOT);
    }
    for (int t = 0; t < TOT; t++) {
        double s[4] = {0};
        for (int b = 0; b < NB; b++) s[bc[b]] += refb(t, b) - Mrel[(long)t * NB + b];
        for (int c = 0; c < ncomp; c++) RX[c][t] = (float)(s[c] / nbc[c]);
    }
    // Steps are found first; the stretch at the very start of the scan comes before any damage (damage can
    // shift colours without breaking the data, so the decoder's first error isn't a safe anchor) and says
    // how the preview relates to this photo.
    float bias[4] = {0};
    float *tmpv = malloc(sizeof(float) * TOT);

    RNW = (TOT + RWIN - 1) / RWIN;
    for (int c = 0; c < ncomp; c++) {
        WM[c] = malloc(sizeof(float) * RNW); PS[c] = malloc(sizeof(double) * (RNW + 1)); PS[c][0] = 0;
        for (int k = 0; k < RNW; k++) {
            int a = k * RWIN, e = a + RWIN > TOT ? TOT : a + RWIN;
            memcpy(tmpv, RX[c] + a, sizeof(float) * (e - a)); WM[c][k] = medf(tmpv, e - a) - bias[c];
            PS[c][k + 1] = PS[c][k] + WM[c][k];
        }
    }
    ncuts = 0; if (!getenv("JFIX_NOFIX")) segment(0, RNW, 0);   // JFIX_NOFIX: measure only (test bench)
    qsort(cuts, ncuts, sizeof(int), cmpi);

    // refine each cut to the exact MCU, then level each stretch
    int nb = ncuts + 2; long *bnd = malloc(sizeof(long) * nb);
    bnd[0] = 0; bnd[nb - 1] = TOT;
    for (int i = 0; i < ncuts; i++) {
        int k = cuts[i];
        double L[4], Rr[4];
        for (int c = 0; c < ncomp; c++) { L[c] = wmean(c, k - RK, k); Rr[c] = wmean(c, k, k + RK); }
        long lo = (long)(k - 1) * RWIN, hi = (long)(k + 1) * RWIN; if (hi > TOT) hi = TOT;
        long bq = (long)k * RWIN; double bc0 = 1e30;
        // cost(q) = sum_{lo<=t<q} |x-L| + sum_{q<=t<hi} |x-R|, computed incrementally
        double cost = 0;
        for (long t = lo; t < hi; t++) for (int c = 0; c < ncomp; c++) cost += fabs(RX[c][t] - bias[c] - Rr[c]) / Tc[c];
        for (long q = lo; q <= hi; q++) {
            if (cost < bc0) { bc0 = cost; bq = q; }
            if (q < hi) for (int c = 0; c < ncomp; c++) cost += (fabs(RX[c][q] - bias[c] - L[c]) - fabs(RX[c][q] - bias[c] - Rr[c])) / Tc[c];
        }
        bnd[i + 1] = bq;
    }
    // merge neighbouring stretches whose offsets differ by less than one step (noise, not damage)
    for (int changed = 1; changed && nb > 2;) {
        changed = 0;
        double prev[4] = {0}; int havePrev = 0;
        for (int i = 0; i + 1 < nb; i++) {
            long a = bnd[i], e = bnd[i + 1]; double lv[4];
            for (int c = 0; c < ncomp; c++) { memcpy(tmpv, RX[c] + a, sizeof(float) * (e - a)); lv[c] = medf(tmpv, (int)(e - a)); }
            if (havePrev) {
                double mx = 0; for (int c = 0; c < ncomp; c++) { double r = fabs(lv[c] - prev[c]) / Tc[c]; if (r > mx) mx = r; }
                if (mx < 1.0) { memmove(&bnd[i], &bnd[i + 1], sizeof(long) * (nb - i - 1)); nb--; ncuts--; changed = 1; break; }
            }
            memcpy(prev, lv, sizeof lv); havePrev = 1;
        }
    }
    { long e = bnd[1] > bnd[0] ? bnd[1] : TOT;
      for (int c = 0; c < ncomp; c++) { memcpy(tmpv, RX[c], sizeof(float) * e); bias[c] = medf(tmpv, (int)e); } }
    // For data that decoded without any error, a shift is only believed when it covers several rows,
    // and there is no garbage to smooth.
    long minLen = argc > 8 ? atol(argv[8]) * (long)MX : 0;
    int *corr = calloc((size_t)TOT * 4, sizeof(int));
    long corrected = 0;
    for (int i = 0; i + 1 < nb; i++) {
        long a = bnd[i], e = bnd[i + 1]; if (e <= a) continue;
        double lv[4], mx = 0;
        for (int c = 0; c < ncomp; c++) { memcpy(tmpv, RX[c] + a, sizeof(float) * (e - a)); lv[c] = medf(tmpv, (int)(e - a)) - bias[c]; double r = fabs(lv[c]) / Tc[c]; if (r > mx) mx = r; }
        if (getenv("JFIX_DEBUG")) fprintf(stderr, "  stretch %ld-%ld (rows %ld-%ld): offset %.1f %.1f %.1f (x%.1f)\n", a, e, a / MX, e / MX, lv[0], lv[1], ncomp > 2 ? lv[2] : 0, mx);
        if (mx < 1.0 || a == 0) continue;      // the undamaged start is the anchor
        if (e - a < minLen) continue;          // clean data: only broad shifts are real
        for (long t = a; t < e; t++) for (int c = 0; c < ncomp; c++) corr[t * 4 + c] = (int)lround(lv[c]);
        corrected += e - a;
    }

    // Garbage at the damage points: right where the data broke, a few blocks (or a short misplaced strip)
    // decode to wrong content and show up as a thin line. Blocks there that clearly disagree with the
    // reference are replaced by a smooth fill from the rows above and below.
    uint8_t *junk = calloc((size_t)TOT, 1); long njunk = 0;
    #define RES(t) ({ double _m = 0; for (int _c = 0; _c < ncomp; _c++) { double _r = fabs(RX[_c][t] - bias[_c] - corr[(long)(t) * 4 + _c]) / Tc[_c]; if (_r > _m) _m = _r; } _m; })
    for (int i = 1; i + 1 < nb; i++) {
        long cb = bnd[i];
        for (long t = cb - MX; t < cb + MX; t++) if (t >= 0 && t < TOT && RES(t) > 3.0) junk[t] = 1;
    }
    for (int i = 0; i + 1 < nb; i++) {
        long a = bnd[i], e = bnd[i + 1]; if (a == 0 || e - a >= 2L * MX || e <= a) continue;
        long n = 0; for (long t = a; t < e; t++) tmpv[n++] = (float)RES(t);
        if (medf(tmpv, (int)n) > 2.0) for (long t = a; t < e; t++) junk[t] = 1;
    }
    if (minLen > 0) memset(junk, 0, (size_t)TOT);
    for (long t = 0; t < TOT; t++) njunk += junk[t];
    // Real garbage at damage points is a few thin lines. Much more means the reference itself can't be
    // trusted in detail, so leave the picture's own content alone.
    if (njunk > TOT / 66) { memset(junk, 0, (size_t)TOT); njunk = 0; }

    // what still disagrees with the reference: average over 4x4-MCU tiles, flag clear differences
    int TX = (MX + 3) / 4, TY = (MY + 3) / 4; long bad = 0, tiles = 0;
    float *score = malloc(sizeof(float) * (size_t)TX * TY);
    uint8_t *mm = malloc((size_t)TOT); memset(mm, 255, TOT);
    // The preview can sit a few pixels off the main image; a tile only counts as different when no
    // small shift (up to one block) of the reference explains it.
    for (int ty = 0; ty < TY; ty++) for (int tx = 0; tx < TX; tx++) {
        double im[4] = {0}; int n = 0;
        for (int y = ty * 4; y < ty * 4 + 4 && y < MY; y++) for (int x = tx * 4; x < tx * 4 + 4 && x < MX; x++) {
            long t = (long)y * MX + x; n++;
            for (int b = 0; b < NB; b++) im[bc[b]] += (double)(Mrel[t * NB + b] + corr[t * 4 + bc[b]]) / nbc[bc[b]];
        }
        double mx = 1e9;
        for (int dy = -1; dy <= 1; dy++) for (int dx = -1; dx <= 1; dx++) {
            double rf[4] = {0}; int m = 0, ok = 1;
            for (int y = ty * 4; y < ty * 4 + 4 && y < MY; y++) for (int x = tx * 4; x < tx * 4 + 4 && x < MX; x++) {
                int yy = y + dy, xx = x + dx; if (yy < 0 || yy >= MY || xx < 0 || xx >= MX) { ok = 0; break; }
                long t = (long)yy * MX + xx; m++;
                for (int b = 0; b < NB; b++) rf[bc[b]] += (double)refb((int)t, b) / nbc[bc[b]];
            }
            if (!ok || m != n) continue;
            double e = 0; for (int c = 0; c < ncomp; c++) { double r = fabs((rf[c] - im[c]) / n - bias[c]) / Tc[c]; if (r > e) e = r; }
            if (e < mx) mx = e;
        }
        if (mx == 1e9) mx = 0;
        score[ty * TX + tx] = (float)mx;
    }
    // Calibrate on the part before the first damage: if the preview already disagrees there (taken a moment
    // apart, different processing), only differences beyond that level count.
    long firstErr = argc > 7 ? atol(argv[7]) : -1;
    double thr = 6.0;
    long cr = firstErr > 0 ? (firstErr / MX) / 4 : 0;   // whole tile rows before the first damage
    int cleanRows = cr > TY ? TY : (int)cr;
    if (cleanRows >= 3) {
        for (;;) {
            long b0 = 0, n0 = (long)cleanRows * TX;
            for (long k = 0; k < n0; k++) if (score[k] > thr) b0++;
            if (b0 * 100 <= n0 || thr > 40) break;
            thr *= 1.5;
        }
    }
    for (int ty = 0; ty < TY; ty++) for (int tx = 0; tx < TX; tx++) {
        tiles++;
        if (score[ty * TX + tx] > thr) { bad++; for (int y = ty * 4; y < ty * 4 + 4 && y < MY; y++) for (int x = tx * 4; x < tx * 4 + 4 && x < MX; x++) mm[(long)y * MX + x] = 128; }
    }
    for (long t = 0; t < TOT; t++) if (junk[t]) mm[t] = 64;
    if (argc > 6 && strcmp(argv[6], "-")) { FILE *mp = fopen(argv[6], "wb"); if (mp) { fprintf(mp, "P5 %d %d 255\n", MX, MY); fwrite(mm, 1, TOT, mp); fclose(mp); } }

    // re-encode: corrected DC, AC copied bit-exactly
    ocap = nbits / 8 + (long)TOT * NB * 4 + 1024; ob = malloc(ocap); on = 0; acc = 0; an = 0;
    int pr[4] = {0};
    for (int t = 0; t < TOT; t++) {
        int ua = -1, ub = -1, ka = 0, kb = 0;
        if (junk[t]) {
            for (int k = 1; k <= 48; k++) { int u = t - k * MX; if (u < 0) break; if (!junk[u]) { ua = u; ka = k; break; } }
            for (int k = 1; k <= 48; k++) { int u = t + k * MX; if (u >= TOT) break; if (!junk[u]) { ub = u; kb = k; break; } }
        }
        for (int b = 0; b < NB; b++) {
            int c = bc[b]; int a;
            if (junk[t] && (ua >= 0 || ub >= 0)) {
                double A = ua >= 0 ? Mrel[(long)ua * NB + b] + corr[(long)ua * 4 + c] : 0, B = ub >= 0 ? Mrel[(long)ub * NB + b] + corr[(long)ub * 4 + c] : 0;
                a = (int)lround(ua >= 0 && ub >= 0 ? (A * kb + B * ka) / (ka + kb) : ua >= 0 ? A : B);
            } else a = Mrel[(long)t * NB + b] + corr[(long)t * 4 + c];
            if (a > 2047) a = 2047; if (a < -2048) a = -2048;
            putdc(c, a - pr[c]); pr[c] = a;
            if (junk[t] && (ua >= 0 || ub >= 0)) { Huff *h = &HT[1][tac[c]]; putbits(h->ecode[0], h->elen[0]); }
            else copybits(Mstart[t] + Macoff[(long)t * NB + b], Macl[(long)t * NB + b]);
        }
    }
    if (an) putbits(0x7F, 8 - an);
    FILE *o = fopen(argv[4], "wb"); if (!o) { perror(argv[4]); return 1; }
    fwrite(D, 1, sos, o); fwrite(ob, 1, on, o); fputc(0xFF, o); fputc(0xD9, o); fclose(o);
    printf("RECOLOR=ok\nPADDED_MCUS=%ld\nSTEPS=%d\nSMOOTHED_PCT=%.4f\nCORRECTED_PCT=%.3f\nMISMATCH_PCT=%.3f\nMISMATCH_LEVEL=%.1f\nBIAS=%.1f,%.1f,%.1f\n", padded, ncuts, 100.0 * njunk / TOT, 100.0 * corrected / TOT, 100.0 * bad / tiles, thr, bias[0], bias[1], ncomp > 2 ? bias[2] : 0);
    return 0;
}
