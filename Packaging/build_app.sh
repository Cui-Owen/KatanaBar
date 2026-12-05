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
APP_ICON_SVG="${ROOT_DIR}/Packaging/AppIcon.svg"
MENUBAR_SVG="${ROOT_DIR}/Packaging/MenuBarTemplate.svg"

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
cp "${ROOT_DIR}/Plugins/wgq" "${RESOURCES_DIR}/wgq"
chmod +x "${RESOURCES_DIR}/wgq"

echo "[3/4] Generating AppIcon.icns and MenuBar retina icons from vector SVGs..."
ICONSET_TMP="$(mktemp -d)/AppIcon.iconset"
mkdir -p "${ICONSET_TMP}"

if command -v rsvg-convert >/dev/null 2>&1; then
    rsvg-convert -w 16   -h 16   "${MENUBAR_SVG}"  -o "${RESOURCES_DIR}/MenuBarTemplate.png"
    rsvg-convert -w 32   -h 32   "${MENUBAR_SVG}"  -o "${RESOURCES_DIR}/MenuBarTemplate@2x.png"
    rsvg-convert -w 18   -h 18   "${APP_ICON_SVG}" -o "${RESOURCES_DIR}/MenuBarIcon.png"
    rsvg-convert -w 36   -h 36   "${APP_ICON_SVG}" -o "${RESOURCES_DIR}/MenuBarIcon@2x.png"
    rsvg-convert -w 26   -h 26   "${APP_ICON_SVG}" -o "${RESOURCES_DIR}/HeaderAvatar.png"
    rsvg-convert -w 52   -h 52   "${APP_ICON_SVG}" -o "${RESOURCES_DIR}/HeaderAvatar@2x.png"

    for spec in \
        "16:icon_16x16.png" \
        "32:icon_16x16@2x.png" \
        "32:icon_32x32.png" \
        "64:icon_32x32@2x.png" \
        "128:icon_128x128.png" \
        "256:icon_128x128@2x.png" \
        "256:icon_256x256.png" \
        "512:icon_256x256@2x.png" \
        "512:icon_512x512.png" \
        "1024:icon_512x512@2x.png"
    do
        px="${spec%%:*}"
        fname="${spec#*:}"
        rsvg-convert -w "${px}" -h "${px}" "${APP_ICON_SVG}" -o "${ICONSET_TMP}/${fname}"
    done
else
    # Zero-dependency macOS CoreGraphics fallback matching Packaging/AppIcon.svg & MenuBarTemplate.svg
    swift - "${ICONSET_TMP}" "${RESOURCES_DIR}" <<'SWIFT'
import AppKit
import CoreGraphics
import Foundation

let iconsetDir = CommandLine.arguments[1]
let resDir = CommandLine.arguments[2]

let litCells: Set<Int> = [
    0, 3,       // Row 0
    4, 6,       // Row 1
    8, 9, 10,   // Row 2
    12, 15,     // Row 3
]

func savePNG(_ image: CGImage, to path: String) {
    let rep = NSBitmapImageRep(cgImage: image)
    guard let data = rep.representation(using: .png, properties: [:]) else {
        fatalError("Failed to encode PNG: \(path)")
    }
    try! data.write(to: URL(fileURLWithPath: path))
}

func makeContext(size: Int) -> CGContext {
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    // Flip to top-left origin to match SVG coordinates
    ctx.translateBy(x: 0, y: CGFloat(size))
    ctx.scaleBy(x: 1, y: -1)
    return ctx
}

func renderAppIcon(px: Int) -> CGImage {
    let ctx = makeContext(size: px)
    let s = CGFloat(px) / 1024.0
    ctx.scaleBy(x: s, y: s)

    let housingRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let housingPath = CGPath(roundedRect: housingRect, cornerWidth: 185, cornerHeight: 185, transform: nil)
    ctx.saveGState()
    ctx.addPath(housingPath)
    ctx.clip()
    let gradColors = [
        CGColor(red: 0x25/255.0, green: 0x28/255.0, blue: 0x30/255.0, alpha: 1),
        CGColor(red: 0x14/255.0, green: 0x16/255.0, blue: 0x1B/255.0, alpha: 1),
    ] as CFArray
    let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: gradColors, locations: [0, 1])!
    ctx.drawLinearGradient(grad, start: CGPoint(x: 512, y: 100), end: CGPoint(x: 512, y: 924), options: [])
    ctx.restoreGState()

    let yellow = CGColor(red: 1.0, green: 0xDC/255.0, blue: 0.0, alpha: 1.0)
    let idle = CGColor(red: 0x32/255.0, green: 0x36/255.0, blue: 0x40/255.0, alpha: 1.0)
    let coords: [CGFloat] = [252, 390, 528, 666]
    for row in 0..<4 {
        for col in 0..<4 {
            let idx = row * 4 + col
            let rect = CGRect(x: coords[col], y: coords[row], width: 106, height: 106)
            let p = CGPath(roundedRect: rect, cornerWidth: 26, cornerHeight: 26, transform: nil)
            ctx.setFillColor(litCells.contains(idx) ? yellow : idle)
            ctx.addPath(p)
            ctx.fillPath()
        }
    }
    return ctx.makeImage()!
}

func renderMenuBarTemplate(px: Int) -> CGImage {
    let ctx = makeContext(size: px)
    let s = CGFloat(px) / 32.0
    ctx.scaleBy(x: s, y: s)

    let active = CGColor(red: 0, green: 0, blue: 0, alpha: 1.0)
    let dim = CGColor(red: 0, green: 0, blue: 0, alpha: 0.30)
    let coords: [CGFloat] = [3, 10, 17, 24]
    for row in 0..<4 {
        for col in 0..<4 {
            let idx = row * 4 + col
            let rect = CGRect(x: coords[col], y: coords[row], width: 5, height: 5)
            let p = CGPath(roundedRect: rect, cornerWidth: 1.25, cornerHeight: 1.25, transform: nil)
            ctx.setFillColor(litCells.contains(idx) ? active : dim)
            ctx.addPath(p)
            ctx.fillPath()
        }
    }
    return ctx.makeImage()!
}

savePNG(renderMenuBarTemplate(px: 16), to: "\(resDir)/MenuBarTemplate.png")
savePNG(renderMenuBarTemplate(px: 32), to: "\(resDir)/MenuBarTemplate@2x.png")
savePNG(renderAppIcon(px: 18), to: "\(resDir)/MenuBarIcon.png")
savePNG(renderAppIcon(px: 36), to: "\(resDir)/MenuBarIcon@2x.png")
savePNG(renderAppIcon(px: 26), to: "\(resDir)/HeaderAvatar.png")
savePNG(renderAppIcon(px: 52), to: "\(resDir)/HeaderAvatar@2x.png")

let specs: [(Int, String)] = [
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
for (px, fname) in specs {
    savePNG(renderAppIcon(px: px), to: "\(iconsetDir)/\(fname)")
}
SWIFT
fi

iconutil -c icns "${ICONSET_TMP}" -o "${RESOURCES_DIR}/AppIcon.icns"
rm -rf "$(dirname "${ICONSET_TMP}")"

echo "[4/4] Ad-hoc signing ${APP_BUNDLE}..."
codesign --force --deep --sign - "${APP_BUNDLE}"

echo "Done: ${APP_BUNDLE}"
