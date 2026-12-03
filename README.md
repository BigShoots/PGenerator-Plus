<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="screenshots/logo-dark.png">
    <img src="screenshots/logo-light.png" alt="PGenerator+" width="420">
  </picture>
</p>

<p align="center">
  A free HDMI test pattern generator and display calibration tool for the Raspberry Pi 4 and 5.
</p>

<p align="center">
  <a href="https://github.com/BigShoots/PGenerator-Plus/releases/latest">Download</a> ·
  <a href="https://github.com/BigShoots/PGenerator-Plus/wiki">Documentation</a> ·
  <a href="https://github.com/BigShoots/PGenerator-Plus/issues">Report a problem</a>
</p>

---

PGenerator+ sends exact SDR, HDR10, HLG and Dolby Vision test patterns over HDMI. Use it as the pattern source for calibration software on your computer, or plug a USB meter into the Pi and measure and calibrate the display from a web page, with no computer software at all.

<p align="center">
  <img src="screenshots/calibration.png" alt="Greyscale measurements in the PGenerator+ web interface" width="860">
</p>

## What it does

- **Pattern generator** for Calman, ColourSpace, LightSpace, HCFR and DisplayCAL, with full control of resolution, bit depth, colour format and HDR metadata.
- **Measurements in the browser** with a USB colorimeter or spectrophotometer: greyscale, ColorChecker and saturation series with live ΔE, gamma and CIE charts, and reports.
- **Automatic calibration of LG TVs** in SDR, HDR10 and Dolby Vision: greyscale, 3D LUT and tone mapping, written straight to the TV. A queue can calibrate several picture modes unattended.
- **3D LUTs** for madVR, Resolve and LUT boxes, built from your measurements. PGenerator+ can measure through madVR's madTPG and load the LUT into madVR.
- **ICC display profiles** for Windows (including MHC2 and HDR), Linux and macOS, with the companion [ICC Tools](https://github.com/BigShoots/Pgenerator_Plus_ICC_Tools) for the computer.
- **Meter corrections:** more than 200 bundled CCSS profiles, and tools to create your own CCSS and CCMX.
- **Easy to reach:** Ethernet, Wi-Fi, its own Wi-Fi access point or Bluetooth, with updates installed from the web page.

## Get started

1. Download the image from the [latest release](https://github.com/BigShoots/PGenerator-Plus/releases/latest). One image works in the Raspberry Pi 4 and the Raspberry Pi 5.
2. Extract it with 7-Zip and write it to a microSD card or USB drive of 8 GB or more.
3. Connect the Pi to your display with HDMI and power it on. The display shows the addresses where the Pi can be reached.
4. Open `http://pgenerator.local` in a browser.

The [Installation](https://github.com/BigShoots/PGenerator-Plus/wiki/Installation) and [Connecting](https://github.com/BigShoots/PGenerator-Plus/wiki/Connecting) pages have the details.

## Documentation

Everything is in the [wiki](https://github.com/BigShoots/PGenerator-Plus/wiki).

| | |
| --- | --- |
| **Using it** | [Workflows](https://github.com/BigShoots/PGenerator-Plus/wiki/Workflows) · [Web interface tour](https://github.com/BigShoots/PGenerator-Plus/wiki/Web-UI-Tour) · [Output settings](https://github.com/BigShoots/PGenerator-Plus/wiki/Output-Settings) · [Calibration software](https://github.com/BigShoots/PGenerator-Plus/wiki/Calibration-Software) |
| **Measuring** | [Measuring with a meter](https://github.com/BigShoots/PGenerator-Plus/wiki/Measuring-with-a-Meter) · [Calibrating colour](https://github.com/BigShoots/PGenerator-Plus/wiki/Calibrating-Colour) · [Recommended settings](https://github.com/BigShoots/PGenerator-Plus/wiki/Recommended-Settings) · [Calibration settings](https://github.com/BigShoots/PGenerator-Plus/wiki/Calibration-Settings) · [Meter profiles](https://github.com/BigShoots/PGenerator-Plus/wiki/Meter-Profiles) |
| **LG TVs** | [LG TV control](https://github.com/BigShoots/PGenerator-Plus/wiki/LG-TV-Control) · [LG Auto Cal](https://github.com/BigShoots/PGenerator-Plus/wiki/LG-Auto-Cal) · [Automation](https://github.com/BigShoots/PGenerator-Plus/wiki/Automation) |
| **Profiles and LUTs** | [3D LUT](https://github.com/BigShoots/PGenerator-Plus/wiki/3D-LUT) · [Display Profiler](https://github.com/BigShoots/PGenerator-Plus/wiki/Display-Profiler) · [ICC Tools](https://github.com/BigShoots/PGenerator-Plus/wiki/ICC-Tools) · [madVR and madTPG](https://github.com/BigShoots/PGenerator-Plus/wiki/madVR-and-madTPG) |
| **Maintenance** | [System and updates](https://github.com/BigShoots/PGenerator-Plus/wiki/System-and-Updates) · [Troubleshooting](https://github.com/BigShoots/PGenerator-Plus/wiki/Troubleshooting) |
| **Technical** | [Architecture](https://github.com/BigShoots/PGenerator-Plus/wiki/Architecture) · [Configuration](https://github.com/BigShoots/PGenerator-Plus/wiki/Configuration) · [API reference](https://github.com/BigShoots/PGenerator-Plus/wiki/API-Reference) · [Building from source](https://github.com/BigShoots/PGenerator-Plus/wiki/Building-from-Source) |

## Requirements

- Raspberry Pi 4 or Raspberry Pi 5
- microSD card or USB drive, 8 GB or more
- For measuring and automatic calibration: a supported USB meter, such as a Calibrite or X-Rite i1Display Pro, an i1Pro, or a Datacolor SpyderX

## Credits and licence

PGenerator+ is built on [PGenerator](https://github.com/Biasiolo/PGenerator) by Riccardo Biasiotto. Measurements use [ArgyllCMS](https://www.argyllcms.com/). PGenerator+ is an independent project and is not affiliated with the makers of any calibration software or display.

Released under the [GNU General Public License v3.0](LICENSE).

If you would like to support development: [Buy Me a Coffee](https://buymeacoffee.com/bigshoots).
