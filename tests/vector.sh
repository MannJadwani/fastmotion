#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .work
dir=$(mktemp -d .work/vector-test-XXXXXXXX)
trap 'rm -rf "$dir"' EXIT
cat > "$dir/main.swift" <<'SWIFT'
import Foundation
import CoreImage
import CoreText

let gpu = VectorMetal { family, _, size in CTFontCreateWithName(family as CFString, size, nil) }!
let ctx = CIContext()
let size = CGSize(width: 96, height: 64)
func pixels(_ svg: String, _ matrix: CGAffineTransform = .identity) -> (Int, Int) -> [UInt8] {
    guard let img = gpu.render(svg: svg, size: size, matrix: matrix, viewport: size) else { fatalError(svg) }
    precondition(img.extent == CGRect(origin: .zero, size: size))
    var bytes = [UInt8](repeating: 0, count: 96 * 64 * 4)
    ctx.render(img, toBitmap: &bytes, rowBytes: 96 * 4, bounds: img.extent, format: .RGBA8,
               colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    return { x, y in
        let i = (y * 96 + x) * 4
        return Array(bytes[i..<(i + 4)])
    }
}
let red: [UInt8] = [255,0,0,255], blue: [UInt8] = [0,0,255,255], clear: [UInt8] = [0,0,0,0]
let shape = "M0 0H32V32H0Z M8 8h16v16h-16Z"
let holes = pixels("""
<svg><path d="\(shape)" fill="red"/>
<path d="\(shape)" transform="translate(40,0)" fill="blue" fill-rule="evenodd"/>
<path d="M0 44L32 44L32 56L0 56Z M8 46V54H24V46Z" fill="red"/></svg>
""")
precondition(holes(16,16) == red && holes(42,10) == blue && holes(56,16) == clear)
precondition(holes(16,50) == clear && holes(4,50) == red)
let transformed = pixels("""
<svg viewBox="0 0 48 32" style="overflow:visible">
<g transform="translate(18,4) rotate(90)"><g fill="red" transform="scale(2 1)">
<path d="M0 0L4 0L4 8L0 8Z"/></g></g></svg>
""", CGAffineTransform(translationX: 2, y: 1))
precondition(transformed(23,10) == red && transformed(21,10) == clear && transformed(23,25) == clear)
let ink = pixels("""
<svg><defs><clipPath id="edge"><rect x="10" y="4" width="30" height="20"/></clipPath></defs>
<g clip-path="url(#edge)"><path stroke="blue" fill="none" stroke-width="10"
 stroke-linejoin="round" stroke-linecap="round" d="M16 12L48 12"/></g>
<path d="M32 0h16v32h-16Z" fill="red" opacity="0.5"/></svg>
""")
precondition(ink(12,12) == blue && ink(10,12) == clear)
let mix = ink(34,12)
precondition((127...128).contains(mix[0]) && (127...128).contains(mix[2]) && mix[1] == 0 && mix[3] == 255)
precondition(ink(42,12) == [128,0,0,128] && ink(48,12) == clear)
let label = pixels("""
<svg><text x="48" y="40" font-family="Helvetica" font-size="26" font-weight="400" text-anchor="middle">HI</text>
<path d="M0 32H96V40H0Z" fill="red"/></svg>
""")
let letters = (0..<96).filter { x in (18..<32).contains { label(x,$0)[3] > 128 } }
precondition(letters.count >= 4 && letters.first! > 30 && letters.last! < 66 && label(44,35) == red)
for unsupported in ["<path d='M0 0Q2 3 4 5'/>", "<g opacity='.5'/>", "<path fill='url(#a)'/>",
                    "<filter/>", "<path stroke-dasharray='10'/>", "<g clip-path='url(#missing)'/>", "<g>"] {
    precondition(gpu.render(svg: "<svg>\(unsupported)</svg>", size: size, matrix: .identity, viewport: size) == nil)
}
print("Metal SVG tests passed for winding, transforms, clips, strokes, alpha, text and fallback")
SWIFT
swiftc Sources/VectorMetal.swift "$dir/main.swift" -o "$dir/test"
"$dir/test"
