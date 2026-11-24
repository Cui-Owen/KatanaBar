#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

APP_NAME="KatanaBar"
DIST_DIR="${ROOT_DIR}/dist"
APP_BUNDLE="${DIST_DIR}/${APP_NAME}.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
ICON_SRC="${ROOT_DIR}/Packaging/AppIconSource.png"

echo "[1/4] Building ${APP_NAME} (Release, arm64)..."
swift build -c release

BIN_PATH="$(swift build -c release --show-bin-path)/${APP_NAME}"

echo "[2/4] Assembling ${APP_BUNDLE}..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

cp "${BIN_PATH}" "${MACOS_DIR}/${APP_NAME}"
chmod +x "${MACOS_DIR}/${APP_NAME}"
cp "${ROOT_DIR}/Packaging/Info.plist" "${CONTENTS_DIR}/Info.plist"
# Localizations (zh-Hans source strings, en translations); the system language picks one.
cp -R "${ROOT_DIR}/Packaging/Localization/"*.lproj "${RESOURCES_DIR}/"

echo "[3/4] Generating AppIcon.icns and MenuBar retina icons from custom artwork..."
ICONSET_TMP="$(mktemp -d)/AppIcon.iconset"
mkdir -p "${ICONSET_TMP}"

python3 - "${ICON_SRC}" "${ICONSET_TMP}" "${RESOURCES_DIR}" <<'PY'
import sys
import numpy as np
from PIL import Image, ImageChops, ImageFilter

src_path, iconset_dir, res_dir = sys.argv[1], sys.argv[2], sys.argv[3]
src = Image.open(src_path).convert("RGBA")

# 1. Crop tightly around non-transparent silhouette for crisp small sizes
arr = np.array(src)
ys, xs = np.where(arr[:, :, 3] > 10)
x0, y0, x1, y1 = int(xs.min()), int(ys.min()), int(xs.max()), int(ys.max())
cropped = src.crop((x0, y0, x1 + 1, y1 + 1))

def make_square(im: Image.Image, pad_ratio: float = 0.06) -> Image.Image:
    w, h = im.size
    side = int(round(max(w, h) * (1.0 + 2.0 * pad_ratio)))
    canvas = Image.new("RGBA", (side, side), (0, 0, 0, 0))
    canvas.paste(im, ((side - w) // 2, (side - h) // 2), im)
    return canvas

def with_subtle_edge(im: Image.Image, out_px: int) -> Image.Image:
    sq = make_square(im, pad_ratio=0.06).resize((out_px, out_px), Image.Resampling.LANCZOS)
    # Add a subtle dark halo behind white silhouette so it stays legible on both light & dark macOS menu bars
    alpha = sq.split()[3]
    dilated = alpha.filter(ImageFilter.MaxFilter(3))
    shadow = Image.new("RGBA", (out_px, out_px), (20, 24, 30, 0))
    shadow_alpha = dilated.point(lambda a: min(int(a * 0.42), 115))
    shadow.putalpha(shadow_alpha)
    return Image.alpha_composite(shadow, sq)

def template_silhouette(im: Image.Image, out_px: int) -> Image.Image:
    # HIG: menu bar extras use black + clear template images so the system can tint them
    # for light/dark menu bars and the selected state. Solid face silhouette, features knocked out.
    alpha = im.split()[3]
    solid = alpha.point(lambda v: 255 if v > 128 else 0)
    dark = im.convert("L").point(lambda v: 255 if v < 128 else 0)
    features = ImageChops.multiply(dark, solid).filter(ImageFilter.MaxFilter(17))
    mask = ImageChops.subtract(solid, features)
    w, h = mask.size
    side = int(round(max(w, h) * 1.08))
    canvas = Image.new("L", (side, side), 0)
    canvas.paste(mask, ((side - w) // 2, (side - h) // 2))
    out = Image.new("RGBA", (out_px, out_px), (0, 0, 0, 255))
    out.putalpha(canvas.resize((out_px, out_px), Image.Resampling.LANCZOS))
    return out

# Menu bar icons (18pt @1x, @2x) and Popover header avatar (26pt @1x, @2x)
template_silhouette(cropped, 18).save(f"{res_dir}/MenuBarTemplate.png")
template_silhouette(cropped, 36).save(f"{res_dir}/MenuBarTemplate@2x.png")
with_subtle_edge(cropped, 18).save(f"{res_dir}/MenuBarIcon.png")
with_subtle_edge(cropped, 36).save(f"{res_dir}/MenuBarIcon@2x.png")
with_subtle_edge(cropped, 26).save(f"{res_dir}/HeaderAvatar.png")
with_subtle_edge(cropped, 52).save(f"{res_dir}/HeaderAvatar@2x.png")

# AppIcon.icns sizes (macOS standard squircle-friendly padded artwork)
app_sq = make_square(cropped, pad_ratio=0.10)
spec = [
    (16, "icon_16x16.png"),
    (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"),
    (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"),
    (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"),
    (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"),
    (1024, "icon_512x512@2x.png"),
]
for px, fname in spec:
    app_sq.resize((px, px), Image.Resampling.LANCZOS).save(f"{iconset_dir}/{fname}")
PY

iconutil -c icns "${ICONSET_TMP}" -o "${RESOURCES_DIR}/AppIcon.icns"
rm -rf "$(dirname "${ICONSET_TMP}")"

echo "[4/4] Ad-hoc signing ${APP_BUNDLE}..."
codesign --force --deep --sign - "${APP_BUNDLE}"

echo "Done: ${APP_BUNDLE}"
