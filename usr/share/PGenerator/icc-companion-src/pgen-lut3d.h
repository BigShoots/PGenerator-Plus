/* PGenerator+ Patch Companion: 3D LUT correction.
 *
 * Applies a .cube or madVR .3dlut to a patch the way a video renderer would,
 * so a series measured through the Companion shows what the LUT does to the
 * display. Both formats are applied in signal space: 0 is black and 1 is
 * white, whatever code range the patch is carried in.
 *
 * .cube (Resolve/Adobe): LUT_3D_SIZE N, optional DOMAIN_MIN/DOMAIN_MAX, N^3
 * "R G B" rows with red changing fastest. Input is mapped through the domain;
 * output values are signal levels. This matches PGenerator+'s own .cube
 * writer and its .cube -> madVR converter.
 *
 * madVR .3dlut ("3DLT" v1, as written by ArgyllCMS collink and by
 * PGenerator+): little-endian header, 2^bits nodes per axis (madVR uses 8
 * bits = 256), blue changing fastest and red slowest, each node stored B,G,R
 * as uint16. Input nodes are 8-bit codes interpreted through the parameter
 * block's Input_Range (16 235 = video levels, 0 255 = full); outputs are
 * code << 8 for Output_Range 16 235 and v * 65535 for 0 255. An optional
 * "cal1" trailer holds the GPU gamma ramps madVR loads with the LUT; it is
 * applied after the LUT on the full-range output value, as the video card
 * would.
 *
 * Header-only so it can be compiled into the Companion and into a standalone
 * test without the SDL application around it.
 */
#ifndef PGEN_LUT3D_H
#define PGEN_LUT3D_H

#include <ctype.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef PGEN_LUT3D_ALLOC
#define PGEN_LUT3D_ALLOC(size) malloc(size)
#define PGEN_LUT3D_FREE(pointer) free(pointer)
#endif

enum { PGEN_LUT3D_NONE = 0, PGEN_LUT3D_CUBE = 1, PGEN_LUT3D_MADVR = 2 };

typedef struct PgenLut3d {
    int format;            /* PGEN_LUT3D_CUBE or PGEN_LUT3D_MADVR */
    int size;              /* nodes per axis */
    float *cube;           /* .cube nodes, red fastest: ((b*N+g)*N+r)*3 */
    uint16_t *madvr;       /* madVR nodes, blue fastest, stored B,G,R */
    double domain_min[3];  /* .cube input domain */
    double domain_max[3];
    double in_lo, in_hi;   /* madVR input range in 8-bit codes */
    double out_lo, out_hi; /* madVR output range in 8-bit codes */
    bool out_tv;           /* madVR output is code << 8 (Output_Range 16 235) */
    bool pq;               /* declared PQ (Input_Transfer_Function PQ) */
    bool has_cal;          /* non-identity cal1 ramps present */
    uint16_t cal[3][256];  /* cal1 ramps, RGB order */
    char title[96];
} PgenLut3d;

static void pgen_lut3d_free(PgenLut3d *lut)
{
    if (!lut) return;
    if (lut->cube) PGEN_LUT3D_FREE(lut->cube);
    if (lut->madvr) PGEN_LUT3D_FREE(lut->madvr);
    memset(lut, 0, sizeof(*lut));
}

static void pgen_lut3d_set_error(char *error, size_t error_size, const char *message)
{
    if (error && error_size) {
        strncpy(error, message, error_size - 1);
        error[error_size - 1] = '\0';
    }
}

static uint32_t pgen_lut3d_le32(const unsigned char *p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint16_t pgen_lut3d_le16(const unsigned char *p)
{
    return (uint16_t)(p[0] | (p[1] << 8));
}

/* Read the next line of a text buffer into line (NUL-terminated, trimmed of
 * leading space and trailing CR/LF/space). Returns false at the end. */
static bool pgen_lut3d_next_line(const char **cursor, const char *end, char *line, size_t line_size)
{
    const char *p = *cursor, *start, *stop;
    size_t length;
    if (p >= end) return false;
    start = p;
    while (p < end && *p != '\n' && *p != '\r') p++;
    stop = p;
    if (p < end && *p == '\r') p++;
    if (p < end && *p == '\n') p++;
    *cursor = p;
    while (start < stop && isspace((unsigned char)*start)) start++;
    while (stop > start && isspace((unsigned char)stop[-1])) stop--;
    length = (size_t)(stop - start);
    if (length >= line_size) length = line_size - 1;
    memcpy(line, start, length);
    line[length] = '\0';
    return true;
}

static bool pgen_lut3d_parse_cube(const char *text, size_t length, PgenLut3d *lut,
                                  char *error, size_t error_size)
{
    const char *cursor = text, *end = text + length;
    char line[512];
    size_t count = 0, expected = 0;
    lut->format = PGEN_LUT3D_CUBE;
    for (int c = 0; c < 3; c++) { lut->domain_min[c] = 0.0; lut->domain_max[c] = 1.0; }
    while (pgen_lut3d_next_line(&cursor, end, line, sizeof(line))) {
        double r, g, b;
        char extra;
        if (!line[0] || line[0] == '#') continue;
        if (isdigit((unsigned char)line[0]) || line[0] == '-' || line[0] == '+' || line[0] == '.') {
            if (sscanf(line, "%lf %lf %lf %c", &r, &g, &b, &extra) != 3 ||
                !isfinite(r) || !isfinite(g) || !isfinite(b)) {
                pgen_lut3d_set_error(error, error_size, "The .cube has a malformed data row");
                return false;
            }
            if (!lut->cube) {
                pgen_lut3d_set_error(error, error_size, "The .cube has data before LUT_3D_SIZE");
                return false;
            }
            if (count >= expected) {
                pgen_lut3d_set_error(error, error_size, "The .cube has more rows than LUT_3D_SIZE allows");
                return false;
            }
            lut->cube[count * 3 + 0] = (float)r;
            lut->cube[count * 3 + 1] = (float)g;
            lut->cube[count * 3 + 2] = (float)b;
            count++;
        } else if (!strncmp(line, "LUT_3D_SIZE", 11) && isspace((unsigned char)line[11])) {
            int size = atoi(line + 12);
            if (lut->cube || size < 2 || size > 256) {
                pgen_lut3d_set_error(error, error_size, "The .cube has an unsupported LUT_3D_SIZE");
                return false;
            }
            lut->size = size;
            expected = (size_t)size * (size_t)size * (size_t)size;
            lut->cube = (float *)PGEN_LUT3D_ALLOC(expected * 3 * sizeof(float));
            if (!lut->cube) {
                pgen_lut3d_set_error(error, error_size, "Not enough memory for the .cube");
                return false;
            }
        } else if (!strncmp(line, "LUT_1D_SIZE", 11)) {
            pgen_lut3d_set_error(error, error_size, "1D .cube LUTs are not supported");
            return false;
        } else if (!strncmp(line, "DOMAIN_MIN", 10) || !strncmp(line, "DOMAIN_MAX", 10)) {
            double *target = line[8] == 'I' ? lut->domain_min : lut->domain_max;
            if (sscanf(line + 10, "%lf %lf %lf", &target[0], &target[1], &target[2]) != 3) {
                pgen_lut3d_set_error(error, error_size, "The .cube has a malformed DOMAIN line");
                return false;
            }
        } else if (!strncmp(line, "TITLE", 5)) {
            const char *title = line + 5;
            size_t title_length;
            while (*title == ' ' || *title == '\t' || *title == '"') title++;
            strncpy(lut->title, title, sizeof(lut->title) - 1);
            lut->title[sizeof(lut->title) - 1] = '\0';
            title_length = strlen(lut->title);
            while (title_length && lut->title[title_length - 1] == '"') lut->title[--title_length] = '\0';
        }
        /* Other keywords (LUT_3D_INPUT_RANGE is not standard; comments and
         * vendor tags) are ignored, as PGenerator+'s own parser does. */
    }
    if (!lut->cube) {
        pgen_lut3d_set_error(error, error_size, "The .cube has no LUT_3D_SIZE");
        return false;
    }
    if (count != expected) {
        pgen_lut3d_set_error(error, error_size, "The .cube row count does not match LUT_3D_SIZE");
        return false;
    }
    for (int c = 0; c < 3; c++) {
        if (!(lut->domain_max[c] > lut->domain_min[c])) {
            pgen_lut3d_set_error(error, error_size, "The .cube DOMAIN_MAX must be above DOMAIN_MIN");
            return false;
        }
    }
    return true;
}

/* Find "Key a b" in the madVR parameter block (CRLF-separated text). */
static bool pgen_lut3d_param(const char *params, const char *key, char *value, size_t value_size)
{
    size_t key_length = strlen(key);
    const char *p = params;
    while (p && *p) {
        const char *line_end = strpbrk(p, "\r\n");
        size_t line_length = line_end ? (size_t)(line_end - p) : strlen(p);
        if (line_length > key_length && !strncmp(p, key, key_length) &&
            (p[key_length] == ' ' || p[key_length] == '\t')) {
            const char *v = p + key_length;
            size_t n;
            while (*v == ' ' || *v == '\t') v++;
            n = line_length - (size_t)(v - p);
            if (n >= value_size) n = value_size - 1;
            memcpy(value, v, n);
            value[n] = '\0';
            return true;
        }
        if (!line_end) break;
        p = line_end;
        while (*p == '\r' || *p == '\n') p++;
    }
    return false;
}

static bool pgen_lut3d_parse_madvr(const unsigned char *data, size_t length, PgenLut3d *lut,
                                   char *error, size_t error_size)
{
    uint32_t bits[3], in_encoding, out_bits, out_encoding, param_offset, param_size;
    uint32_t lut_offset, compression, compressed_size, uncompressed_size;
    size_t nodes, lut_bytes;
    char params[2048] = "", value[128];
    if (length < 96 || memcmp(data, "3DLT", 4)) {
        pgen_lut3d_set_error(error, error_size, "Not a madVR .3dlut (3DLT) file");
        return false;
    }
    if (pgen_lut3d_le32(data + 4) != 1) {
        pgen_lut3d_set_error(error, error_size, "Unsupported madVR .3dlut file version");
        return false;
    }
    for (int c = 0; c < 3; c++) bits[c] = pgen_lut3d_le32(data + 48 + 4 * c);
    in_encoding = pgen_lut3d_le32(data + 60);
    out_bits = pgen_lut3d_le32(data + 64);
    out_encoding = pgen_lut3d_le32(data + 68);
    param_offset = pgen_lut3d_le32(data + 72);
    param_size = pgen_lut3d_le32(data + 76);
    lut_offset = pgen_lut3d_le32(data + 80);
    compression = pgen_lut3d_le32(data + 84);
    compressed_size = pgen_lut3d_le32(data + 88);
    uncompressed_size = pgen_lut3d_le32(data + 92);
    if (bits[0] != bits[1] || bits[1] != bits[2] || bits[0] < 1 || bits[0] > 8) {
        pgen_lut3d_set_error(error, error_size, "Unsupported madVR .3dlut input bit depth");
        return false;
    }
    if (in_encoding != 0 || out_encoding != 0) {
        pgen_lut3d_set_error(error, error_size, "YCbCr madVR .3dlut files are not supported");
        return false;
    }
    if (out_bits != 16) {
        pgen_lut3d_set_error(error, error_size, "Unsupported madVR .3dlut output bit depth");
        return false;
    }
    if (compression != 0) {
        pgen_lut3d_set_error(error, error_size, "Compressed madVR .3dlut files are not supported");
        return false;
    }
    lut->size = 1 << bits[0];
    nodes = (size_t)lut->size * (size_t)lut->size * (size_t)lut->size;
    lut_bytes = nodes * 6;
    if (uncompressed_size != lut_bytes || compressed_size != lut_bytes ||
        lut_offset < 96 || (size_t)lut_offset > length || length - lut_offset < lut_bytes) {
        pgen_lut3d_set_error(error, error_size, "The madVR .3dlut is truncated or has an inconsistent header");
        return false;
    }
    if (param_size && param_offset >= 96 && (size_t)param_offset < length) {
        size_t n = param_size;
        if (n > length - param_offset) n = length - param_offset;
        if (n >= sizeof(params)) n = sizeof(params) - 1;
        memcpy(params, data + param_offset, n);
        params[n] = '\0';
    }
    lut->format = PGEN_LUT3D_MADVR;
    lut->in_lo = 0.0; lut->in_hi = 255.0;
    lut->out_lo = 0.0; lut->out_hi = 255.0;
    lut->out_tv = false;
    /* madVR files without range parameters predate them and are video
     * levels in and out, which is also what madVR assumes. */
    if (!pgen_lut3d_param(params, "Input_Range", value, sizeof(value)) ||
        sscanf(value, "%lf %lf", &lut->in_lo, &lut->in_hi) != 2) {
        lut->in_lo = 16.0; lut->in_hi = 235.0;
    }
    if (!pgen_lut3d_param(params, "Output_Range", value, sizeof(value)) ||
        sscanf(value, "%lf %lf", &lut->out_lo, &lut->out_hi) != 2) {
        lut->out_lo = 16.0; lut->out_hi = 235.0;
    }
    if (!(lut->in_hi > lut->in_lo) || !(lut->out_hi > lut->out_lo)) {
        pgen_lut3d_set_error(error, error_size, "The madVR .3dlut has an invalid Input_Range or Output_Range");
        return false;
    }
    lut->out_tv = !(lut->out_lo == 0.0 && lut->out_hi == 255.0);
    if (pgen_lut3d_param(params, "Input_Transfer_Function", value, sizeof(value)) &&
        !strncmp(value, "PQ", 2))
        lut->pq = true;
    lut->madvr = (uint16_t *)PGEN_LUT3D_ALLOC(nodes * 3 * sizeof(uint16_t));
    if (!lut->madvr) {
        pgen_lut3d_set_error(error, error_size, "Not enough memory for the madVR .3dlut");
        return false;
    }
    {
        const unsigned char *p = data + lut_offset;
        for (size_t i = 0; i < nodes * 3; i++) lut->madvr[i] = pgen_lut3d_le16(p + i * 2);
    }
    /* Optional cal1 trailer right after the LUT data. */
    {
        size_t cal_offset = (size_t)lut_offset + lut_bytes;
        if (length - cal_offset >= 16 + 3 * 256 * 2 && !memcmp(data + cal_offset, "cal1", 4) &&
            pgen_lut3d_le32(data + cal_offset + 8) == 256 &&
            pgen_lut3d_le32(data + cal_offset + 12) == 2) {
            const unsigned char *p = data + cal_offset + 16;
            bool identity = true;
            for (int c = 0; c < 3; c++) {
                for (int i = 0; i < 256; i++) {
                    uint16_t v = pgen_lut3d_le16(p + ((size_t)c * 256 + (size_t)i) * 2);
                    lut->cal[c][i] = v;
                    if (abs((int)v - i * 257) > 1) identity = false;
                }
            }
            lut->has_cal = !identity;
        }
    }
    return true;
}

/* Parse a LUT file already loaded in memory. The format is taken from the
 * content ("3DLT" magic) rather than the name. */
static bool pgen_lut3d_parse(const unsigned char *data, size_t length, PgenLut3d *lut,
                             char *error, size_t error_size)
{
    bool ok;
    memset(lut, 0, sizeof(*lut));
    if (!data || !length) {
        pgen_lut3d_set_error(error, error_size, "The LUT file is empty");
        return false;
    }
    if (length >= 4 && !memcmp(data, "3DLT", 4))
        ok = pgen_lut3d_parse_madvr(data, length, lut, error, error_size);
    else
        ok = pgen_lut3d_parse_cube((const char *)data, length, lut, error, error_size);
    if (!ok) pgen_lut3d_free(lut);
    return ok;
}

static double pgen_lut3d_clamp(double value, double lo, double hi)
{
    return value < lo ? lo : (value > hi ? hi : value);
}

/* Node value in signal units (0 black, 1 white) for lattice index (r,g,b). */
static void pgen_lut3d_node(const PgenLut3d *lut, int r, int g, int b, double out[3])
{
    int n = lut->size;
    if (lut->format == PGEN_LUT3D_CUBE) {
        const float *node = lut->cube + (((size_t)b * n + g) * n + r) * 3;
        out[0] = node[0]; out[1] = node[1]; out[2] = node[2];
    } else {
        const uint16_t *node = lut->madvr + (((size_t)r * n + g) * n + b) * 3;
        double span = lut->out_hi - lut->out_lo;
        for (int c = 0; c < 3; c++) {
            uint16_t raw = node[2 - c]; /* stored B,G,R */
            double code = lut->out_tv ? raw / 256.0 : raw * 255.0 / 65535.0;
            out[c] = (code - lut->out_lo) / span;
        }
    }
}

/* Apply the LUT to one colour in signal units (0 black, 1 white). Values
 * outside the LUT's input range are clamped to its edge, as a GPU texture
 * lookup would. Output is trilinear, matching PGenerator+'s converters. */
static void pgen_lut3d_apply_signal(const PgenLut3d *lut, const double in[3], double out[3])
{
    int lo[3], hi[3];
    double fraction[3], corner[3];
    int n = lut->size;
    for (int c = 0; c < 3; c++) {
        double x;
        if (lut->format == PGEN_LUT3D_CUBE) {
            x = (in[c] - lut->domain_min[c]) / (lut->domain_max[c] - lut->domain_min[c]);
            x = pgen_lut3d_clamp(x, 0.0, 1.0) * (n - 1);
        } else {
            double code = lut->in_lo + in[c] * (lut->in_hi - lut->in_lo);
            x = pgen_lut3d_clamp(code, 0.0, 255.0) * (n - 1) / 255.0;
        }
        lo[c] = (int)floor(x);
        if (lo[c] > n - 1) lo[c] = n - 1;
        hi[c] = lo[c] + 1 < n ? lo[c] + 1 : n - 1;
        fraction[c] = x - lo[c];
    }
    out[0] = out[1] = out[2] = 0.0;
    for (int corner_index = 0; corner_index < 8; corner_index++) {
        int r = (corner_index & 1) ? hi[0] : lo[0];
        int g = (corner_index & 2) ? hi[1] : lo[1];
        int b = (corner_index & 4) ? hi[2] : lo[2];
        double weight = ((corner_index & 1) ? fraction[0] : 1.0 - fraction[0]) *
                        ((corner_index & 2) ? fraction[1] : 1.0 - fraction[1]) *
                        ((corner_index & 4) ? fraction[2] : 1.0 - fraction[2]);
        if (weight == 0.0) continue;
        pgen_lut3d_node(lut, r, g, b, corner);
        out[0] += corner[0] * weight;
        out[1] += corner[1] * weight;
        out[2] += corner[2] * weight;
    }
}

/* Apply the madVR cal1 ramps to a full-range output value in 0..1. */
static double pgen_lut3d_apply_cal(const PgenLut3d *lut, int channel, double value)
{
    double x = pgen_lut3d_clamp(value, 0.0, 1.0) * 255.0;
    int lo = (int)floor(x), hi;
    double fraction;
    if (lo > 255) lo = 255;
    hi = lo < 255 ? lo + 1 : 255;
    fraction = x - lo;
    return (lut->cal[channel][lo] * (1.0 - fraction) + lut->cal[channel][hi] * fraction) / 65535.0;
}

/* Apply the LUT to a patch carried as normalized code values (code /
 * input_max). code_lo and code_hi are the normalized codes of black and
 * white for the patch's signal range, so the LUT sees signal levels whether
 * the patch is full or limited range, and its output goes back into the same
 * range. */
static void pgen_lut3d_apply_patch(const PgenLut3d *lut, double rgb[3], double code_lo, double code_hi)
{
    double span = code_hi - code_lo, in[3], out[3];
    if (!(span > 0.0)) return;
    for (int c = 0; c < 3; c++) in[c] = (rgb[c] - code_lo) / span;
    pgen_lut3d_apply_signal(lut, in, out);
    for (int c = 0; c < 3; c++) {
        double value = pgen_lut3d_clamp(code_lo + out[c] * span, 0.0, 1.0);
        if (lut->has_cal) value = pgen_lut3d_apply_cal(lut, c, value);
        rgb[c] = value;
    }
}

#endif
