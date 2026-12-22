/*
 * Copyright (c) 2021-2022 Juan Francisco Loya
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation; either version 3 of the License, or
 * (at your option) any later version.

 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.

 * You should have received a copy of the GNU General Public License
 * along with this program.  If not, see <http://www.gnu.org/licenses/>.
 *
 * See the File README and COPYING for more detail about License
 *
*/


#pragma once

class RGB
{
public:
	int R;
	int G;
	int B;

	RGB(int r, int g, int b)
	{
		R = r;// * 0.8588235 + 16.0;
		G = g;// * 0.8588235 + 16.0;
		B = b;// * 0.8588235 + 16.0;
//		R = r * 0.856305 + 16.0 << (bits - 8);
//		G = g * 0.856305 + 16.0 << (bits - 8);
//		B = b * 0.856305 + 16.0 << (bits - 8);
	}

	bool Equals(RGB rgb)
	{
		return (R == rgb.R) && (G == rgb.G) && (B == rgb.B);
	}
};

class YCbCr
{
public:
	float Y;
	float Cb;
	float Cr;


	YCbCr(float y, float cb, float cr)
	{
		Y = y;
		Cb = cb;
		Cr = cr;
	}

	bool Equals(YCbCr ycbcr)
	{
		return (Y == ycbcr.Y) && (Cb == ycbcr.Cb) && (Cr == ycbcr.Cr);
	}
};

/*
 * Y'CbCr matrix selection.
 *
 * The colorimetry argument is avi_info.colorimetry: the conf value (0 Default,
 * 2 BT.709, 9 BT.2020) or, from the pattern port, a raw DRM "Colorimetry"
 * enum value. d and e are the Cb/Cr divisors 2*(1-Kb) and 2*(1-Kr).
 */
struct YCbCrCoeffs
{
	float Kr;
	float Kg;
	float Kb;
	float d;
	float e;
};

/* True when the value names no matrix, so the AVI InfoFrame carries No Data. */
static inline bool YCbCrColorimetryIsNoData(int colorimetry) {
	return colorimetry <= 0 || colorimetry > 10;
}

/*
 * The colorimetry whose matrix the encode must use. hdr_bt2020 is set when
 * the AVI InfoFrame is forced to BT.2020 (HDR10 and low-latency DV); an unset
 * colorimetry then follows the wire. Otherwise the sink applies the CTA-861
 * default for No Data: BT.601 (SMPTE 170M) for SD formats, i.e. fewer than
 * 720 active lines, BT.709 for HD and UHD. vactive <= 0 means unknown: HD.
 */
static inline int YCbCrEncodeColorimetry(int colorimetry, bool hdr_bt2020, int vactive) {
	if (!YCbCrColorimetryIsNoData(colorimetry))
		return colorimetry;
	if (hdr_bt2020)
		return 9;
	return (vactive > 0 && vactive < 720) ? 1 : 2;
}

static inline YCbCrCoeffs YCbCrCoeffsForColorimetry(int colorimetry) {
	/* 9 BT2020_RGB, 10 BT2020_YCC */
	if (colorimetry == 9 || colorimetry == 10) {
		YCbCrCoeffs k = { 0.2627f, 0.6780f, 0.0593f, 1.8814f, 1.4746f };
		return k;
	}
	/* 1 SMPTE_170M_YCC, 3 XVYCC_601, 5 SYCC_601, 6 OPYCC_601 */
	if (colorimetry == 1 || colorimetry == 3 || colorimetry == 5 || colorimetry == 6) {
		YCbCrCoeffs k = { 0.299f, 0.587f, 0.114f, 1.772f, 1.402f };
		return k;
	}
	/* 2 BT709_YCC, 4 XVYCC_709 and everything else */
	YCbCrCoeffs k = { 0.2126f, 0.7152f, 0.0722f, 1.8556f, 1.5748f };
	return k;
}

/*
 * Chroma scale scalar1/scalar2. YCbCr over HDMI is limited range unless the
 * range is explicitly Full (2); Default (0) is signalled as limited, so it
 * scales like Limited (1): 224/219. Full: 256/255.
 */
static inline void YCbCrChromaScale(int bits, int rgb_quant_range, int &scalar1, int &scalar2) {
	if (rgb_quant_range == 2) {
		scalar1 = 256 << (bits - 8);
		scalar2 = 255 << (bits - 8);
	} else {
		scalar1 = 224 << (bits - 8);
		scalar2 = 219 << (bits - 8);
	}
}

static YCbCr RGB2YCbCr(RGB rgb, int bits, int colorimetry, int rgb_quant_range) {
	YCbCrCoeffs k = YCbCrCoeffsForColorimetry(colorimetry);
	/* Full range 0-255: 256/255, Limited range: 224/219 */
	int scalar1;
	int scalar2;
	YCbCrChromaScale(bits, rgb_quant_range, scalar1, scalar2);
	int offset = 128 << (bits - 8);
	int R, G, B;
	float d = k.d, e = k.e;

	// Pattern values already arrive in the active draw depth selected by BITS.
	R = rgb.R;
	G = rgb.G;
	B = rgb.B;
	int Y = std::round((k.Kr * R + k.Kg * G + k.Kb * B));
	int Cb = std::round(((-k.Kr/d) * R - (k.Kg/d) * G + ((d/2)/d) * B)*scalar1/scalar2 + offset); // Chrominance Blue
	int Cr = std::round((((e/2)/e) * R - (k.Kg/e) * G - (k.Kb/e) * B)*scalar1/scalar2 + offset); // Chrominance Red

	// Keep each code inside the draw depth. A saturated full-range primary can
	// round to one past the maximum, and the framebuffer would wrap it to 0.
	int code_max = (1 << bits) - 1;
	Y = Y < 0 ? 0 : (Y > code_max ? code_max : Y);
	Cb = Cb < 0 ? 0 : (Cb > code_max ? code_max : Cb);
	Cr = Cr < 0 ? 0 : (Cr > code_max ? code_max : Cr);
	return YCbCr(Y, Cb, Cr);
}

static RGB YCbCrToRGB(YCbCr ycbcr, int bits, int colorimetry, int rgb_quant_range) {
	YCbCrCoeffs k = YCbCrCoeffsForColorimetry(colorimetry);
	/* Full range 0-255: 256/255, Limited range: 224/219 */
	int scalar1;
	int scalar2;
	YCbCrChromaScale(bits, rgb_quant_range, scalar1, scalar2);
	int offset = 128 << (bits - 8);
	float d = k.d, e = k.e;
	float r = ycbcr.Y + (ycbcr.Cr - offset) * scalar2/scalar1 * e;
	float g = ycbcr.Y + (ycbcr.Cb - offset) * scalar2/scalar1 * -k.Kb*d/k.Kg + (ycbcr.Cr - offset) * scalar2/scalar1 * -k.Kr*e/k.Kg;
	float b = ycbcr.Y + (ycbcr.Cb - offset) * scalar2/scalar1 * d;

	return RGB((int)r, (int)g, (int)b);
}
