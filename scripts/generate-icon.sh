#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: generate-icon.sh [--force] [--preview-png <png-path>] <output-icns-path>

Generate Reticle's flat geometric AppIcon.icns using a 2048x2048 supersampled
CoreGraphics Swift render, sips, and iconutil.
Skips regeneration when the output already exists and is newer than this script
unless --force or --preview-png is passed.
EOF
}

FORCE=0
OUT_PATH=""
PREVIEW_PNG=""

while [ $# -gt 0 ]; do
  case "$1" in
    --force)
      FORCE=1
      shift
      ;;
    --preview-png)
      if [ $# -lt 2 ]; then
        echo "Error: missing path after --preview-png" >&2
        usage >&2
        exit 2
      fi
      PREVIEW_PNG="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
    *)
      if [ -n "$OUT_PATH" ]; then
        echo "Unexpected extra argument: $1" >&2
        usage >&2
        exit 2
      fi
      OUT_PATH="$1"
      shift
      ;;
  esac
done

if [ -z "$OUT_PATH" ]; then
  echo "Error: missing <output-icns-path>" >&2
  usage >&2
  exit 2
fi

for tool in swift sips iconutil; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "Error: required tool '$tool' not found in PATH" >&2
    exit 1
  fi
done

if [ "$FORCE" -eq 0 ] && [ -z "$PREVIEW_PNG" ] && [ -s "$OUT_PATH" ] && [ "$OUT_PATH" -nt "${BASH_SOURCE[0]}" ]; then
  exit 0
fi

STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/reticle-icon.XXXXXX")"
cleanup() {
  rm -rf "$STAGE_DIR"
}
trap cleanup EXIT

ICONSET_DIR="$STAGE_DIR/AppIcon.iconset"
mkdir -p "$ICONSET_DIR"
HI_ICON="$STAGE_DIR/icon_2048.png"
BASE_ICON="$STAGE_DIR/icon_1024.png"
SWIFT_SRC="$STAGE_DIR/render_icon.swift"

cat > "$SWIFT_SRC" <<'SWIFT'
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: render_icon <output-png>\n", stderr)
    exit(2)
}

let outURL = URL(fileURLWithPath: CommandLine.arguments[1])
let pixelSize = 2048
let logicalSize: CGFloat = 1024.0
let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

guard let ctx = CGContext(
    data: nil,
    width: pixelSize,
    height: pixelSize,
    bitsPerComponent: 8,
    bytesPerRow: 0,
    space: colorSpace,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else {
    fputs("Failed to allocate CGContext\n", stderr)
    exit(1)
}

ctx.scaleBy(x: 2.0, y: 2.0)
ctx.interpolationQuality = .high
ctx.setShouldAntialias(true)
ctx.setAllowsAntialiasing(true)
ctx.clear(CGRect(x: 0, y: 0, width: logicalSize, height: logicalSize))

func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
    CGColor(colorSpace: colorSpace, components: [r / 255.0, g / 255.0, b / 255.0, a])!
}

func makeSuperellipsePath(center: CGPoint, width: CGFloat, height: CGFloat, n: CGFloat = 4.6, steps: Int = 256) -> CGMutablePath {
    let a = width / 2.0
    let b = height / 2.0
    let exp = 2.0 / n
    let path = CGMutablePath()
    for i in 0..<steps {
        let theta = (CGFloat(i) / CGFloat(steps)) * (.pi * 2.0)
        let cosT = cos(theta)
        let sinT = sin(theta)
        let x = center.x + a * (cosT >= 0 ? 1.0 : -1.0) * pow(abs(cosT), exp)
        let y = center.y + b * (sinT >= 0 ? 1.0 : -1.0) * pow(abs(sinT), exp)
        if i == 0 {
            path.move(to: CGPoint(x: x, y: y))
        } else {
            path.addLine(to: CGPoint(x: x, y: y))
        }
    }
    path.closeSubpath()
    return path
}

let obsidian = rgba(17, 18, 21, 1.0)
let keyline = rgba(37, 39, 46, 1.0)
let ivory = rgba(244, 245, 247, 1.0)
let quadTint = rgba(203, 224, 250, 1.0)
let hairline = rgba(17, 18, 21, 0.22)
let signalBlue = rgba(20, 124, 229, 1.0)

let center = CGPoint(x: 512.0, y: 512.0)
let bodyPath = makeSuperellipsePath(center: center, width: 824.0, height: 824.0, n: 4.6)

// Standard macOS exterior Dock shadow behind the flat matte squircle
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 28, color: rgba(0, 0, 0, 0.36))
ctx.addPath(bodyPath)
ctx.setFillColor(obsidian)
ctx.fillPath()
ctx.restoreGState()

// Flat obsidian tile + crisp flat keyline
ctx.saveGState()
ctx.addPath(bodyPath)
ctx.clip()
ctx.setFillColor(obsidian)
ctx.fill(CGRect(x: 0, y: 0, width: logicalSize, height: logicalSize))

let keylinePath = makeSuperellipsePath(center: center, width: 821.0, height: 821.0, n: 4.6)
ctx.addPath(keylinePath)
ctx.setStrokeColor(keyline)
ctx.setLineWidth(3.0)
ctx.strokePath()

// Solid ivory tangent-continuous 3/4-circle pointed character body (8x of 128x128 SVG)
let loupeCenter = CGPoint(x: 528.0, y: 496.0)
let outerR: CGFloat = 272.0
let tipR: CGFloat = 60.0
let leftX = loupeCenter.x - outerR
let topY = loupeCenter.y + outerR

let loupePath = CGMutablePath()
loupePath.move(to: CGPoint(x: leftX, y: loupeCenter.y))
loupePath.addLine(to: CGPoint(x: leftX, y: topY - tipR))
loupePath.addArc(
    tangent1End: CGPoint(x: leftX, y: topY),
    tangent2End: CGPoint(x: leftX + tipR, y: topY),
    radius: tipR
)
loupePath.addLine(to: CGPoint(x: loupeCenter.x, y: topY))
loupePath.addArc(
    center: loupeCenter,
    radius: outerR,
    startAngle: .pi / 2.0,
    endAngle: .pi,
    clockwise: true
)
loupePath.closeSubpath()

// Clip reticle geometry and dark eyes directly inside the solid ivory body
ctx.saveGState()
ctx.addPath(loupePath)
ctx.clip()

ctx.setFillColor(ivory)
ctx.fill(CGRect(x: 224.0, y: 192.0, width: 608.0, height: 608.0))

// Upper-left target quadrant (x <= 432, y >= 504 in CG bottom-left coords; eye replaces dot)
let rx: CGFloat = 432.0
let ry: CGFloat = 504.0
ctx.setFillColor(quadTint)
ctx.fill(CGRect(x: 224.0, y: ry, width: rx - 224.0, height: 800.0 - ry))

// Integrated vertical and horizontal reticle crosshairs intersecting dead-center on left eye
ctx.setStrokeColor(hairline)
ctx.setLineWidth(12.0)
ctx.beginPath()
ctx.move(to: CGPoint(x: rx, y: 192.0))
ctx.addLine(to: CGPoint(x: rx, y: 800.0))
ctx.move(to: CGPoint(x: 224.0, y: ry))
ctx.addLine(to: CGPoint(x: 832.0, y: ry))
ctx.strokePath()

// Subtle ivory collar framing the colored left reticle eye
let eyeW: CGFloat = 51.2
let eyeH: CGFloat = 107.2
let eyeR: CGFloat = eyeW / 2.0
let collarPad: CGFloat = 12.8
let collarW: CGFloat = eyeW + collarPad * 2.0
let collarH: CGFloat = eyeH + collarPad * 2.0
let collarRect = CGRect(x: rx - collarW / 2.0, y: ry - collarH / 2.0, width: collarW, height: collarH)
ctx.setFillColor(ivory)
ctx.addPath(CGPath(roundedRect: collarRect, cornerWidth: collarW / 2.0, cornerHeight: collarW / 2.0, transform: nil))
ctx.fillPath()

// Signal Blue left capsule eye at the crosshair intersection + obsidian right capsule eye
let leftEyeRect = CGRect(x: rx - eyeW / 2.0, y: ry - eyeH / 2.0, width: eyeW, height: eyeH)
ctx.setFillColor(signalBlue)
ctx.addPath(CGPath(roundedRect: leftEyeRect, cornerWidth: eyeR, cornerHeight: eyeR, transform: nil))
ctx.fillPath()

let rightEyeX: CGFloat = 592.0
let rightEyeRect = CGRect(x: rightEyeX - eyeW / 2.0, y: ry - eyeH / 2.0, width: eyeW, height: eyeH)
ctx.setFillColor(obsidian)
ctx.addPath(CGPath(roundedRect: rightEyeRect, cornerWidth: eyeR, cornerHeight: eyeR, transform: nil))
ctx.fillPath()
ctx.restoreGState()

ctx.restoreGState()

guard let cgImage = ctx.makeImage(),
      let dest = CGImageDestinationCreateWithURL(outURL as CFURL, UTType.png.identifier as CFString, 1, nil) else {
    fputs("Failed to finalize PNG\n", stderr)
    exit(1)
}
CGImageDestinationAddImage(dest, cgImage, nil)
if !CGImageDestinationFinalize(dest) {
    fputs("Failed to write PNG\n", stderr)
    exit(1)
}
SWIFT

swift -module-cache-path "${CLANG_MODULE_CACHE_PATH:-/tmp/reticle-module-cache}" "$SWIFT_SRC" "$HI_ICON"
sips -z 1024 1024 "$HI_ICON" --out "$BASE_ICON" >/dev/null

if [ -n "$PREVIEW_PNG" ]; then
  mkdir -p "$(dirname "$PREVIEW_PNG")"
  cp -f "$BASE_ICON" "$PREVIEW_PNG"
fi

sips -z 16 16     "$HI_ICON" --out "$ICONSET_DIR/icon_16x16.png" >/dev/null
sips -z 32 32     "$HI_ICON" --out "$ICONSET_DIR/icon_16x16@2x.png" >/dev/null
sips -z 32 32     "$HI_ICON" --out "$ICONSET_DIR/icon_32x32.png" >/dev/null
sips -z 64 64     "$HI_ICON" --out "$ICONSET_DIR/icon_32x32@2x.png" >/dev/null
sips -z 128 128   "$HI_ICON" --out "$ICONSET_DIR/icon_128x128.png" >/dev/null
sips -z 256 256   "$HI_ICON" --out "$ICONSET_DIR/icon_128x128@2x.png" >/dev/null
sips -z 256 256   "$HI_ICON" --out "$ICONSET_DIR/icon_256x256.png" >/dev/null
sips -z 512 512   "$HI_ICON" --out "$ICONSET_DIR/icon_256x256@2x.png" >/dev/null
sips -z 512 512   "$HI_ICON" --out "$ICONSET_DIR/icon_512x512.png" >/dev/null
cp -f "$BASE_ICON" "$ICONSET_DIR/icon_512x512@2x.png"

iconutil -c icns "$ICONSET_DIR" -o "$STAGE_DIR/AppIcon.icns"

mkdir -p "$(dirname "$OUT_PATH")"
mv -f "$STAGE_DIR/AppIcon.icns" "$OUT_PATH"
